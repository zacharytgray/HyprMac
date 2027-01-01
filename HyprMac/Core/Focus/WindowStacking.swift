// What the window server says about stacking: the frontmost app's popup
// windows, a pointer hit-test that stops at them, which floaters sit above
// or below a tile, and what covers each floater. Everything here is pure
// over a decoded CGWindowList so the rules can be tested with an injected
// list.

import Cocoa

/// One on-screen window as `CGWindowListCopyWindowInfo` reports it.
/// Lists come front to back.
struct StackedWindow: Equatable {
    let windowID: CGWindowID
    let ownerPID: pid_t
    let layer: Int
    let bounds: CGRect?
    let alpha: CGFloat

    init(windowID: CGWindowID, ownerPID: pid_t, layer: Int = 0,
         bounds: CGRect?, alpha: CGFloat = 1) {
        self.windowID = windowID
        self.ownerPID = ownerPID
        self.layer = layer
        self.bounds = bounds
        self.alpha = alpha
    }

    init?(info: [String: Any]) {
        guard let number = Self.int(info[kCGWindowNumber as String]) else { return nil }
        windowID = CGWindowID(truncatingIfNeeded: number)
        ownerPID = pid_t(truncatingIfNeeded: Self.int(info[kCGWindowOwnerPID as String]) ?? 0)
        layer = Self.int(info[kCGWindowLayer as String]) ?? 0
        if let raw = info[kCGWindowBounds as String] as? NSDictionary {
            bounds = CGRect(dictionaryRepresentation: raw as CFDictionary)
        } else {
            bounds = nil
        }
        alpha = (info[kCGWindowAlpha as String] as? NSNumber).map { CGFloat($0.doubleValue) } ?? 1
    }

    // the list hands back NSNumber; tests hand back plain swift ints
    private static func int(_ value: Any?) -> Int? {
        switch value {
        case let v as Int: return v
        case let v as UInt32: return Int(v)
        case let v as Int32: return Int(v)
        case let v as NSNumber: return v.intValue
        default: return nil
        }
    }

    var isVisible: Bool {
        guard alpha > 0.01, let bounds else { return false }
        return bounds.width > 1 && bounds.height > 1
    }
}

enum WindowStacking {
    static let dockLayer = Int(CGWindowLevelForKey(.dockWindow))
    static let mainMenuLayer = Int(CGWindowLevelForKey(.mainMenuWindow))
    static let statusLayer = Int(CGWindowLevelForKey(.statusWindow))
    static let popUpMenuLayer = Int(CGWindowLevelForKey(.popUpMenuWindow))
    static let screenSaverLayer = Int(CGWindowLevelForKey(.screenSaverWindow))
    static let floatingLayer = Int(CGWindowLevelForKey(.floatingWindow))

    /// Layers a managed floater can sit on. AppKit puts a floating panel
    /// (a Quick Look preview, an inspector) at the floating level while its
    /// app is active and drops it to layer 0 when the app deactivates, so
    /// both count. Only windows HyprMac manages as floaters are asked about;
    /// an unmanaged floating-level window stays out of every floater rule.
    static func isFloaterLayer(_ layer: Int) -> Bool {
        layer == 0 || layer == floatingLayer
    }

    /// Layers a floater may keep its stand-in's picture on. The floater
    /// layers, and the modal panel layer: a prompt sits there while its app
    /// is active, above every tile, and drops to layer 0 the moment another
    /// app is clicked. Its picture must be ready by then.
    static func keepsPicture(onLayer layer: Int) -> Bool {
        isFloaterLayer(layer) || layer == WindowAdmissionFilter.modalPanelLayer
    }

    /// Layers that mean "a menu is open". NSMenu draws at the pop-up menu
    /// level, and so do Chrome's own menu windows (bookmark-bar folders):
    /// chromium's NativeWidgetMac maps a TYPE_MENU widget to
    /// kCGPopUpMenuWindowLevel. Overlays and help tags sit just above it.
    static let popupLayers = popUpMenuLayer..<screenSaverLayer

    /// On-screen windows, front to back. `nil` when the list is unavailable.
    static func onScreen() -> [StackedWindow]? {
        guard let raw = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return nil }
        return decode(raw)
    }

    /// On-screen window ids, front to back, with no descriptions. About a
    /// fifth of `onScreen()`'s cost (0.1 ms of CPU for 20 windows on the
    /// hub). nil when the call is missing or fails.
    static func onScreenIDs() -> [CGWindowID]? {
        guard let create = listCreate,
              let array = create(CGWindowListOption([.optionOnScreenOnly, .excludeDesktopElements]).rawValue,
                                 kCGNullWindowID)?.takeRetainedValue() else { return nil }
        return (0..<CFArrayGetCount(array)).map {
            AlertHosts.shared.managedID(
                CGWindowID(truncatingIfNeeded: UInt(bitPattern: CFArrayGetValueAtIndex(array, $0))))
        }
    }

    // CGWindowListCreate is public C but not imported into swift. it hands
    // back raw ids in a +1 array. looked up once, so a missing one costs nothing
    private typealias ListCreate = @convention(c) (UInt32, CGWindowID) -> Unmanaged<CFArray>?
    private static let listCreate: ListCreate? = {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreate")
            .map { unsafeBitCast($0, to: ListCreate.self) }
    }()

    /// These windows as the window list describes them, any layer. Ids the
    /// window server no longer has are left out.
    static func describe(_ ids: [CGWindowID]) -> [StackedWindow] {
        var pointers = ids.filter { $0 != 0 }.map { UnsafeRawPointer(bitPattern: UInt($0)) }
        guard !pointers.isEmpty,
              let array = CFArrayCreate(kCFAllocatorDefault, &pointers, pointers.count, nil),
              let list = CGWindowListCreateDescriptionFromArray(array) as? [[String: Any]] else { return [] }
        return decode(list)
    }

    /// One window's frame from the window list. A dragged window's frame is
    /// current here, where AX reports it about 100 ms late.
    static func bounds(of id: CGWindowID) -> CGRect? {
        var id = UnsafeRawPointer(bitPattern: UInt(id))
        guard let ids = CFArrayCreate(kCFAllocatorDefault, &id, 1, nil),
              let list = CGWindowListCreateDescriptionFromArray(ids) as? [[String: Any]],
              let raw = list.first?[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: raw as CFDictionary)
    }

    /// The live CG layer of each id the window server still has. One
    /// read for all of them. A modal dialog's layer changes with its app:
    /// 8 while the app is active, 0 when it is not.
    static func layers(of ids: [CGWindowID]) -> [CGWindowID: Int] {
        var out: [CGWindowID: Int] = [:]
        for window in describe(ids) { out[window.windowID] = window.layer }
        return out
    }

    /// The window an alert is drawn in comes back as the alert (`AlertHosts`).
    static func decode(_ raw: [[String: Any]]) -> [StackedWindow] {
        raw.compactMap(StackedWindow.init(info:)).map(AlertHosts.shared.managed)
    }

    /// Whether the window server still has `id`, off screen, while `pid`
    /// has another ordinary window off screen. That is how the background
    /// tabs of a native tab group look: ordered out, not destroyed. A
    /// minimized window or one on another Space counts as the other one
    /// too, so this is a hint that a tab switch may be under way, no proof.
    static func isOrderedOut(_ id: CGWindowID, besideAnotherOf pid: pid_t) -> Bool {
        guard let raw = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return false }
        return isOrderedOut(id, besideAnotherOf: pid, in: raw)
    }

    static func isOrderedOut(_ id: CGWindowID, besideAnotherOf pid: pid_t, in raw: [[String: Any]]) -> Bool {
        var found = false, another = false
        for info in raw where (info[kCGWindowIsOnscreen as String] as? Bool) != true {
            guard let window = StackedWindow(info: info), window.ownerPID == pid, window.layer == 0 else { continue }
            if window.windowID == id {
                found = true
            } else if let bounds = window.bounds, bounds.width >= 100, bounds.height >= 100 {
                another = true
            }
        }
        return found && another
    }

    /// The frontmost app's popup-level window, when one is on screen.
    ///
    /// Only the frontmost app counts. Other apps' high windows (notification
    /// banners, other status menus, our own panels) must not freeze focus.
    static func openPopup(in windows: [StackedWindow], frontmostPID: pid_t?,
                          ownPID: pid_t) -> StackedWindow? {
        openPopups(in: windows, frontmostPID: frontmostPID, ownPID: ownPID).first
    }

    /// Every popup-level window of the frontmost app, front to back.
    static func openPopups(in windows: [StackedWindow], frontmostPID: pid_t?,
                           ownPID: pid_t) -> [StackedWindow] {
        guard let frontmostPID, frontmostPID != ownPID else { return [] }
        return windows.filter {
            $0.ownerPID == frontmostPID && popupLayers.contains($0.layer) && $0.isVisible
        }
    }

    /// A raised window the frontmost app owns: floating panels, menus,
    /// overlays. Never the Dock, the menu bar, status items, or the
    /// screen saver and above.
    static func isAppRaisedLayer(_ layer: Int) -> Bool {
        layer > 0 && layer < screenSaverLayer
            && layer != dockLayer && layer != mainMenuLayer && layer != statusLayer
    }

    enum Hit: Equatable {
        /// the first normal-layer window under the point, or a managed
        /// floater at the floating level
        case window(CGWindowID)
        /// a raised window of the frontmost app is under the point.
        /// hovering it must not reach the window below.
        case blocked(StackedWindow)
        case none
    }

    /// Front-to-back hit test at `point` (CG coordinates).
    ///
    /// Our own windows and invisible windows are skipped. Other apps'
    /// raised windows are skipped too, so a click-through
    /// overlay cannot kill focus-follows-mouse. A managed floater raised
    /// to the floating level is a hit on that floater, whichever app is in
    /// front; any other raised window of the frontmost app blocks, unless
    /// it is click-through. `mouseTarget` is the window the window server
    /// would give a click at the point. When that sits below a raised window,
    /// the raised one takes no mouse and is skipped too. Dia leaves a
    /// display-sized one up, and it froze hover whenever Dia was in front.
    static func hitTest(_ point: CGPoint, in windows: [StackedWindow],
                        frontmostPID: pid_t?, ownPID: pid_t,
                        managedFloaters: Set<CGWindowID> = [],
                        mouseTarget: ((CGPoint) -> CGWindowID)? = nil) -> Hit {
        for (index, window) in windows.enumerated() {
            guard window.ownerPID != ownPID, window.alpha > 0.01,
                  let bounds = window.bounds, bounds.contains(point) else { continue }
            if window.layer == 0 {
                return window.windowID == 0 ? .none : .window(window.windowID)
            }
            if window.layer == floatingLayer, managedFloaters.contains(window.windowID) {
                return .window(window.windowID)
            }
            if let frontmostPID, window.ownerPID == frontmostPID,
               isAppRaisedLayer(window.layer) {
                if let target = mouseTarget?(point),
                   windows[(index + 1)...].contains(where: { $0.windowID == target }) {
                    continue
                }
                return .blocked(window)
            }
        }
        return .none
    }

    /// One of our own windows that takes the click at `point`, such as
    /// Settings or the Colors panel. The tile under it is not what the
    /// pointer is on. Our click-through chrome (borders, dim) is never the
    /// mouse target, so it is never returned. The window server is asked
    /// only when one of our windows covers the point.
    static func ownWindow(at point: CGPoint, in windows: [StackedWindow], ownPID: pid_t,
                          mouseTarget: ((CGPoint) -> CGWindowID)?) -> StackedWindow? {
        guard let mouseTarget,
              windows.contains(where: {
                  $0.ownerPID == ownPID && $0.alpha > 0.01 && ($0.bounds?.contains(point) ?? false)
              }) else { return nil }
        let target = mouseTarget(point)
        return windows.first { $0.windowID == target && $0.ownerPID == ownPID }
    }

    /// The floater a press at `point` lands on, with its window-list frame:
    /// the window the hit test finds there, when that is one of
    /// `floaterIDs`. Where two floaters overlap, the front one is pressed;
    /// a floater under a tile is not.
    static func pressedFloater(at point: CGPoint, in windows: [StackedWindow],
                               floaterIDs: Set<CGWindowID>, frontmostPID: pid_t?, ownPID: pid_t,
                               mouseTarget: ((CGPoint) -> CGWindowID)? = nil)
        -> (id: CGWindowID, frame: CGRect)? {
        guard case .window(let id) = hitTest(point, in: windows, frontmostPID: frontmostPID,
                                             ownPID: ownPID, managedFloaters: floaterIDs,
                                             mouseTarget: mouseTarget),
              floaterIDs.contains(id),
              let frame = windows.first(where: { $0.windowID == id })?.bounds else { return nil }
        return (id, frame)
    }

    /// Smallest overlap, in points on each axis, that counts as covering.
    /// Tiles sit a gap apart, so a touching edge is not an overlap.
    static let minOverlap: CGFloat = 4

    static func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
        let shared = a.intersection(b)
        return !shared.isNull && shared.width >= minOverlap && shared.height >= minOverlap
    }

    /// Whether the app has a window HyprMac doesn't manage in front of its own
    /// tile. Tooltips and Chrome's link status bubble are under the minimum size.
    static func hasUnmanagedWindow(over tile: CGWindowID, pid: pid_t, managed: Set<CGWindowID>,
                                   in windows: [StackedWindow]) -> Bool {
        windows.prefix { $0.windowID != tile }.contains {
            $0.layer == 0 && $0.ownerPID == pid && $0.isVisible && !managed.contains($0.windowID)
                && min($0.bounds?.width ?? 0, $0.bounds?.height ?? 0) >= 40
        }
    }

    /// Floaters stacked above `target` that overlap it, front to back. A
    /// floater at the floating level is above every normal window; it is
    /// still at risk, because activating the tile's app drops it to layer 0.
    static func floaters(above target: CGWindowID, among floaterIDs: Set<CGWindowID>,
                         in windows: [StackedWindow]) -> [StackedWindow] {
        guard let targetIndex = windows.firstIndex(where: { $0.windowID == target }),
              let targetFrame = windows[targetIndex].bounds else { return [] }
        return windows[..<targetIndex].filter {
            floaterIDs.contains($0.windowID) && isFloaterLayer($0.layer)
                && ($0.bounds.map { overlaps($0, targetFrame) } ?? false)
        }
    }

    /// Visible floaters stacked below `target` that it overlaps, front to
    /// back. After a click on a tile, these are the floaters it buried.
    static func floaters(below target: CGWindowID, among floaterIDs: Set<CGWindowID>,
                         in windows: [StackedWindow]) -> [StackedWindow] {
        guard let targetIndex = windows.firstIndex(where: { $0.windowID == target }),
              let targetFrame = windows[targetIndex].bounds else { return [] }
        return windows[(targetIndex + 1)...].filter {
            floaterIDs.contains($0.windowID) && isFloaterLayer($0.layer) && $0.isVisible
                && ($0.bounds.map { overlaps($0, targetFrame) } ?? false)
        }
    }

    /// For each floater, the frames in `covers` stacked above it that touch
    /// it, front to back.
    ///
    /// The dim cuts a floater's hole only where the floater is in front, so
    /// these come back out of the hole. A floater the list does not show
    /// gets no entry and keeps its whole hole, and so does a
    /// floater at the floating level, which is above every layer-0 window.
    /// Covers count only on layer 0.
    static func occluders(ofFloaters floaterFrames: [CGWindowID: CGRect],
                          covers: [CGWindowID: CGRect],
                          in windows: [StackedWindow]) -> [CGWindowID: [CGRect]] {
        var depth: [CGWindowID: (index: Int, layer: Int)] = [:]
        for (index, window) in windows.enumerated()
        where isFloaterLayer(window.layer) && depth[window.windowID] == nil {
            depth[window.windowID] = (index, window.layer)
        }
        var result: [CGWindowID: [CGRect]] = [:]
        for (floater, frame) in floaterFrames {
            guard let entry = depth[floater], entry.layer == 0 else { continue }
            let floaterDepth = entry.index
            let above = covers.compactMap { id, rect -> (Int, CGRect)? in
                guard id != floater, let cover = depth[id], cover.layer == 0,
                      cover.index < floaterDepth,
                      !rect.intersection(frame).isEmpty else { return nil }
                return (cover.index, rect)
            }
            if !above.isEmpty {
                result[floater] = above.sorted { $0.0 < $1.0 }.map(\.1)
            }
        }
        return result
    }

    /// `rect` minus `cover`, as up to four strips.
    static func subtract(_ cover: CGRect, from rect: CGRect) -> [CGRect] {
        let hole = rect.intersection(cover)
        guard !hole.isNull, hole.width > 0, hole.height > 0 else { return [rect] }
        var strips: [CGRect] = []
        if hole.minY > rect.minY {
            strips.append(CGRect(x: rect.minX, y: rect.minY,
                                 width: rect.width, height: hole.minY - rect.minY))
        }
        if hole.maxY < rect.maxY {
            strips.append(CGRect(x: rect.minX, y: hole.maxY,
                                 width: rect.width, height: rect.maxY - hole.maxY))
        }
        if hole.minX > rect.minX {
            strips.append(CGRect(x: rect.minX, y: hole.minY,
                                 width: hole.minX - rect.minX, height: hole.height))
        }
        if hole.maxX < rect.maxX {
            strips.append(CGRect(x: hole.maxX, y: hole.minY,
                                 width: rect.maxX - hole.maxX, height: hole.height))
        }
        return strips
    }
}
