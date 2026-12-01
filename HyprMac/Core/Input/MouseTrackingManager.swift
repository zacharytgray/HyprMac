// Focus-follows-mouse plus menu and popup suppression and
// refocus-under-cursor recovery. Throttled at the configured hover rate
// with a short-TTL window-list cache so the global mouseMoved handler stays cheap.

import Cocoa

/// A press the drag state still holds with no button physically down: the
/// mouse-up never reached HyprMac. The release can also just be queued
/// behind the check, so a press counts as stale only when two checks at
/// least `confirmAfter` apart both find the button up.
struct StalePressCheck {
    static let confirmAfter: CFTimeInterval = 0.25
    private var upSince: CFAbsoluteTime?

    /// A new press starts the count over.
    mutating func reset() { upSince = nil }

    mutating func isStale(pressHeld: Bool, physicalDown: Bool, now: CFAbsoluteTime) -> Bool {
        guard pressHeld, !physicalDown else {
            upSince = nil
            return false
        }
        guard let since = upSince else {
            upSince = now
            return false
        }
        guard now - since >= Self.confirmAfter else { return false }
        upSince = nil
        return true
    }
}

/// Which screen the cursor is on, for the mouse-move monitor. The compact
/// menu bar badge follows the cursor's screen while nothing has focus. A
/// move schedules one check `delay` later and later moves ride on it, so
/// the screen is read at most four times a second and the check always
/// sees where the cursor stopped.
struct CursorScreenWatch {
    static let delay: TimeInterval = 0.25
    private(set) var checkScheduled = false
    private var lastScreen: Int?

    /// a move: true when the caller should schedule the check
    mutating func noteMove() -> Bool {
        guard !checkScheduled else { return false }
        checkScheduled = true
        return true
    }

    /// the scheduled check found `screen`: true when it changed
    mutating func check(screen: Int) -> Bool {
        checkScheduled = false
        guard screen != lastScreen else { return false }
        lastScreen = screen
        return true
    }
}

/// Mouse-driven focus controller for focus-follows-mouse (FFM).
///
/// `handleMouseMove` fires on every `NSMouseMoved` event, so the hot
/// path is built around early exits. The eligibility check
/// (`isFFMEligible`) gates on the FFM toggle, mouse button state, menu
/// tracking, dock activation, and the
/// `mouse-focus` suppression key. After eligibility, a configurable throttle
/// caps resolve work, and a short-TTL window-list cache avoids a
/// `CGWindowListCopyWindowInfo` query on every event.
///
/// A popup-level window of the frontmost app (an open menu, including
/// Chrome's bookmark folders) pauses hover focus everywhere, and a raised
/// window of the frontmost app under the cursor is never hit-tested
/// through. Either would otherwise focus the window below and close it.
///
/// `refocusUnderCursor` is a separate path used when the previously
/// focused window vanishes mid-flight — it re-derives focus from the
/// current cursor position without going through the FFM gates. It asks
/// the same window-list hit test as hover, so the two cannot name
/// different windows for one pointer position.
///
/// Threading: main-thread only.
class MouseTrackingManager {

    /// Tunables for the fallback throttle and the menu bar dead zone.
    private enum Tuning {
        // used until WindowManager injects the saved hover response rate
        static let throttleInterval: CFAbsoluteTime = 0.008
        // menu bar dead zone in CG (top-left) coords. focus changes inside
        // this band would compete with menu-bar interaction.
        static let menuBarDeadZonePx: CGFloat = 25
    }

    // window-list cache age. dedupes bursts of NSMouseMoved events; short
    // enough that windows reshuffling under a stationary cursor still
    // re-resolve within ~80ms.
    static let windowListMaxAge: CFAbsoluteTime = 0.08
    // a menu-level window open this long is part of the app, not a menu.
    // stop treating it as a popup so one odd app cannot freeze FFM or the
    // other popup guards.
    static let popupPauseLimit: CFAbsoluteTime = 30
    // hover refused for one reason this long gets a notice line, so a stuck
    // gate shows in `log show` without a debug stream.
    static let blockedNoticeAfter: CFAbsoluteTime = 5

    // state
    // set by HIToolbox begin/end notifications — true for both menu bar menus
    // and native right-click context menus (NSMenu). other code paths read this
    // to skip focus-stealing operations while a menu is open.
    var menuTracking = false
    var dockIsActive = false

    private var lastHandleTime: CFAbsoluteTime = 0
    // last time menuTrackingBegan was called. used by the watchdog to clear
    // a stuck menuTracking flag — Tahoe sometimes drops the end notification,
    // which would otherwise kill FFM until the next begin/end cycle.
    private var menuTrackingStart: CFAbsoluteTime = 0
    // hard ceiling on how long menuTracking can stay true without an explicit
    // end notification. real menus get dismissed by mouseDown anyway, so this
    // is just a safety net for the dropped-notification case.
    private static let menuTrackingMaxAge: CFAbsoluteTime = 5.0

    // dependencies injected by WindowManager
    var isFocusFollowsMouseEnabled: () -> Bool = { false }
    var isMouseButtonDown: () -> Bool = { false }
    var isPhysicalButtonDown: () -> Bool = { NSEvent.pressedMouseButtons != 0 }
    // the press state says down but no button is held. drops that state
    var onStalePress: () -> Void = {}
    var primaryScreenHeight: () -> CGFloat = { 0 }
    var mouseLocationNS: () -> CGPoint = { NSEvent.mouseLocation }
    var now: () -> CFAbsoluteTime = { CFAbsoluteTimeGetCurrent() }
    // test seam: replaces the window-list hit test (and its popup check)
    var resolveTopmostWindowID: ((CGPoint) -> CGWindowID?)?
    // front-to-back on-screen windows. read through the TTL cache below.
    var readWindowList: () -> [StackedWindow]? = { WindowStacking.onScreen() }
    var frontmostPID: () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    var ownPID: pid_t = getpid()
    var screenAt: (CGPoint) -> NSScreen? = { _ in nil }
    // the window the window server would give a click at a CG point
    var mouseTargetAt: ((CGPoint) -> CGWindowID)?
    var floatingWindowIDs: () -> Set<CGWindowID> = { [] }
    // floaters that are an app's pop-up (WindowStateCache.popupWindowIDs)
    var isPopupWindow: (CGWindowID) -> Bool = { _ in false }
    // the modal pop-up of the window's app that holds it, if one is up
    var modalHolder: (HyprWindow) -> HyprWindow? = { _ in nil }
    var isWindowVisible: (CGWindowID) -> Bool = { _ in false }
    var cachedWindow: (CGWindowID) -> HyprWindow? = { _ in nil }
    var tiledPositions: () -> [CGWindowID: CGRect] = { [:] }
    var onFocusForFFM: (HyprWindow) -> Void = { _ in }
    // a normal-layer window on top under the pointer that hover does not
    // manage. discovery may never have seen it: an app that posts no AX
    // event when it opens a window. called on every such move; the
    // receiver rate-limits
    var onUnmanagedTopmost: (StackedWindow) -> Void = { _ in }
    // the floater whose stand-in panel is under a CG point. the hit test
    // skips our own windows, so without this hover reaches the tile below
    var standInFloaterAt: (CGPoint) -> CGWindowID? = { _ in nil }
    var onUpdateFocusBorder: (HyprWindow) -> Void = { _ in }
    // routed to `SuppressionKey.mouseFocus` by WindowManager
    var isMouseFocusSuppressed: () -> Bool = { false }
    /// A HyprMac panel the pointer may be over (the menu bar panel, an
    /// overlay) is open. The hit test skips our own windows, so without
    /// this the window under the panel takes focus, and its synthetic click.
    var isOwnUIOpen: () -> Bool = { false }
    // minimum spacing between eligible checks. skipped events are not replayed.
    // WindowManager derives this from the user-configured response rate.
    var hoverThrottleInterval: () -> CFAbsoluteTime = { Tuning.throttleInterval }
    // routed to FocusStateController by WindowManager (canonical "last focused" id)
    var lastFocusedID: () -> CGWindowID = { 0 }
    var recordFocus: (CGWindowID, String) -> Void = { _, _ in }

    private struct FocusTarget {
        let windowID: CGWindowID
        let window: HyprWindow
        let reason: String
    }

    // the popup that last paused hover focus, so the pause logs once
    private var pausedByPopupID: CGWindowID = 0
    // when each open popup was first seen, and which ones outlived the limit
    private var popupFirstSeen: [CGWindowID: CFAbsoluteTime] = [:]
    private var ignoredStalePopupIDs: Set<CGWindowID> = []
    // why hover is refusing right now, since when, and whether that was logged
    private var blocked: (reason: String, since: CFAbsoluteTime, logged: Bool)?
    private var blockedThisMove = false
    var blockedReason: String? { blocked?.reason }

    /// The window list put one tile under the pointer and `tiledPositions`
    /// put its rect somewhere else: the cache is stale.
    struct CacheDisagreement: Equatable {
        let stackID: CGWindowID
        /// the tiles whose cached rect holds the pointer
        let cachedIDs: [CGWindowID]
    }
    /// the last one `refocusUnderCursor` saw, so it logs once while it lasts
    private(set) var cacheDisagreement: CacheDisagreement?

    /// Entry point for FFM. Called from the global `NSMouseMoved`
    /// monitor on every event; gates and throttles before doing real
    /// work, then resolves a focus target and applies it.
    func handleMouseMove() {
        mainThreadOnly()
        guard isFFMEligible() else { return }

        // throttle: cap the resolve rate. note this records lastHandleTime
        // even when we end up bailing on the dead-zone check below, so any
        // pass through the eligibility gate consumes the throttle window.
        let currentTime = now()
        if currentTime - lastHandleTime < hoverThrottleInterval() { return }
        lastHandleTime = currentTime

        let mouseNS = mouseLocationNS()
        let cgY = primaryScreenHeight() - mouseNS.y
        let cgPoint = CGPoint(x: mouseNS.x, y: cgY)

        if isInMenuBarDeadZone(cgPoint) { return }

        blockedThisMove = false
        let target = determineFocusTarget(at: cgPoint)
        if !blockedThisMove { clearBlocked() }
        guard let target, !isHeldByModal(target.window) else { return }
        recordFocus(target.windowID, target.reason)
        onFocusForFFM(target.window)
    }

    /// Its app's modal dialog has the keyboard: hover would only land on the
    /// dialog, and hover never focuses a pop-up. Nothing is recorded either.
    private func isHeldByModal(_ window: HyprWindow) -> Bool {
        guard let holder = modalHolder(window) else { return false }
        hyprLog(.debug, .mouse, "ffm-bail: \(window.windowID) held by modal \(holder.windowID)")
        return true
    }

    /// `true` when FFM should react to the current mouse event.
    ///
    /// Each guard exists for a specific reason: `isMouseButtonDown`
    /// skips drags, `menuTracking` and
    /// `dockIsActive` skip transient OS UI that would race with focus
    /// changes, and `isMouseFocusSuppressed` honors the post-action quiet window
    /// owned by ``SuppressionKey.mouseFocus``.
    private func isFFMEligible() -> Bool {
        guard isFocusFollowsMouseEnabled() else { return false }
        // with the scratchpad up, hover moves focus between its members like
        // any workspace. the window closures only offer members then, so the
        // scrimmed background never takes focus.
        if isMouseButtonDown() {
            if isPhysicalButtonDown() {
                noteBlocked("mouse button down")
                hyprLog(.debug, .mouse, "ffm-bail: mouseButtonDown")
                return false
            }
            // a mouse-up never reached us. the next real click would clear this,
            // and until then hover and window polling both stand down
            hyprLog(.notice, .mouse, "press state stuck with no button held — clearing")
            onStalePress()
        }
        if menuTracking {
            // watchdog: HIToolbox sometimes drops endMenuTrackingNotification on
            // Tahoe, leaving menuTracking latched and FFM dead until the next
            // menu cycle. force-clear after the max age so a dropped notification
            // doesn't permanently kill hover focus.
            let age = now() - menuTrackingStart
            if age > Self.menuTrackingMaxAge {
                hyprLog(.notice, .mouse, "menuTracking stuck for \(String(format: "%.1f", age))s — force-clearing")
                menuTracking = false
            } else {
                noteBlocked("menu tracking")
                hyprLog(.debug, .mouse, "ffm-bail: menuTracking (age=\(String(format: "%.1f", age))s)")
                return false
            }
        }
        if dockIsActive {
            noteBlocked("dock active")
            hyprLog(.debug, .mouse, "ffm-bail: dockIsActive")
            return false
        }
        if isOwnUIOpen() {
            noteBlocked("HyprMac panel open")
            hyprLog(.debug, .mouse, "ffm-bail: HyprMac panel open")
            return false
        }
        if isMouseFocusSuppressed() {
            noteBlocked("mouse focus suppressed")
            hyprLog(.debug, .mouse, "ffm-bail: mouse-focus suppressed")
            return false
        }
        return true
    }

    /// Records why hover refused this move. One unchanged reason held for
    /// `blockedNoticeAfter` logs once at notice level.
    private func noteBlocked(_ reason: String) {
        blockedThisMove = true
        let time = now()
        if blocked?.reason != reason { clearBlocked(); blocked = (reason, time, false) }
        guard let current = blocked, !current.logged,
              time - current.since >= Self.blockedNoticeAfter else { return }
        blocked?.logged = true
        hyprLog(.notice, .mouse, "ffm blocked \(Int(time - current.since))s: \(reason)")
    }

    private func clearBlocked() {
        if let current = blocked, current.logged {
            hyprLog(.notice, .mouse, "ffm unblocked after \(Int(now() - current.since))s: \(current.reason)")
        }
        blocked = nil
    }

    /// `true` when `cgPoint` is in the menu-bar dead zone — focus
    /// changes that fired here would compete with menu interaction.
    ///
    /// The dead zone is anchored to the cursor's local screen, not the
    /// primary screen. Without this, a monitor stacked above the primary
    /// produces `cgY < 0` everywhere and FFM is dead across its full
    /// height — the bug from the multi-monitor FFM investigation.
    private func isInMenuBarDeadZone(_ cgPoint: CGPoint) -> Bool {
        guard let screen = screenAt(cgPoint) else {
            // fall back to the primary-anchored check
            return cgPoint.y < Tuning.menuBarDeadZonePx
        }
        // screen.frame is in NS (bottom-left). its top edge in CG (top-left) is
        // primaryH - (origin.y + height).
        let screenTopCG = primaryScreenHeight() - (screen.frame.origin.y + screen.frame.height)
        return cgPoint.y - screenTopCG < Tuning.menuBarDeadZonePx
    }

    /// Resolve which window should receive focus for `cgPoint`, or `nil`
    /// when no change is appropriate.
    ///
    /// Returns `nil` for the common no-change cases: cursor over the already-focused
    /// window, cursor over an unmanaged normal-layer overlay (popover,
    /// autocomplete panel), an open popup of the frontmost app anywhere on
    /// screen, a raised panel of the frontmost app under the cursor, or no
    /// managed window at all.
    private func determineFocusTarget(at cgPoint: CGPoint) -> FocusTarget? {
        // snapshot closures once per move event
        let floating = floatingWindowIDs()
        let managed = tiledPositions()

        // over a stand-in: hovering it is hovering its floater
        if let stoodIn = standInFloaterAt(cgPoint) {
            guard stoodIn != lastFocusedID(), let target = cachedWindow(stoodIn) else { return nil }
            return FocusTarget(windowID: stoodIn, window: target, reason: "ffm-stand-in")
        }

        let hit = hover(at: cgPoint)
        switch hit {
        case .blocked(let raised):
            // over an open menu or a panel of the frontmost app, or over
            // Settings or another window of ours. the window below is not
            // the target, and focusing it would close the menu.
            noteBlocked("raised window \(raised.windowID) pid=\(raised.ownerPID) layer=\(raised.layer)")
            hyprLog(.debug, .mouse, "ffm-bail: over raised window \(raised.windowID) layer=\(raised.layer)")
            return nil
        case .window(let topmostID):
            // an app's pop-up, such as Outlook's color grid: focusing it
            // closes it (#114). like an unmanaged popover, it blocks the
            // window below and takes no focus
            if floating.contains(topmostID), isPopupWindow(topmostID) {
                noteBlocked("pop-up \(topmostID) on top")
                hyprLog(.debug, .mouse, "ffm-bail: topmost \(topmostID) is a pop-up")
                return nil
            }
            // focus the physical floater, including a sibling of the current tile
            if floating.contains(topmostID), isWindowVisible(topmostID) {
                guard topmostID != lastFocusedID(), let target = cachedWindow(topmostID) else { return nil }
                return FocusTarget(windowID: topmostID, window: target, reason: "ffm-topmost-floating")
            }

            if managed[topmostID] != nil {
                guard topmostID != lastFocusedID() else { return nil }
                guard let target = cachedWindow(topmostID) else {
                    hyprLog(.debug, .mouse, "ffm-bail: topmost \(topmostID) in managed but cachedWindow nil")
                    return nil
                }
                return FocusTarget(windowID: topmostID, window: target, reason: "ffm-topmost")
            }

            // an unmanaged normal-layer window is above the tiled window
            // here, such as a popover or autocomplete panel.
            noteBlocked("unmanaged window \(topmostID) on top")
            if !floating.contains(topmostID),
               let window = stackedWindows()?.first(where: { $0.windowID == topmostID }), window.layer == 0 {
                onUnmanagedTopmost(window)
            }
            hyprLog(.debug, .mouse, "ffm-bail: topmost \(topmostID) not in managed (managed.count=\(managed.count), cached=\(cachedWindow(topmostID) != nil), floating=\(floating.contains(topmostID)))")
            return nil
        case .none:
            break
        }

        // fast path: cursor still inside the last-focused window's rect.
        // O(1) check that short-circuits before walking every floater + tile.
        // huge win during normal mouse movement (cursor stays in one window).
        let lastID = lastFocusedID()
        if lastID != 0,
           let lastRect = managed[lastID],
           lastRect.contains(cgPoint) {
            return nil
        }

        // CG topmost returned nothing but a floater may still cover the
        // point at the AX-frame level (e.g. transparent regions where CG
        // hit-test passes through). don't refocus the tile underneath.
        for wid in floating {
            guard isWindowVisible(wid),
                  let w = cachedWindow(wid), let frame = w.frame else { continue }
            if frame.contains(cgPoint) { return nil }
        }

        for (wid, rect) in managed {
            if rect.contains(cgPoint) {
                guard wid != lastFocusedID() else { return nil }
                guard let target = cachedWindow(wid) else { return nil }
                return FocusTarget(windowID: wid, window: target, reason: "ffm-managed")
            }
        }
        return nil
    }

    /// Re-derive focus from the current cursor position after a window
    /// vanishes mid-flight.
    ///
    /// Bypasses the FFM eligibility gates — this is invoked from
    /// `ActionDispatcher.applyChanges` when `focusedWindowGone` fires.
    /// When the cursor is not over any tiled window the border is left
    /// alone so `ensureFocusInvariant` can pick a fallback target on
    /// the next pass.
    /// `afterMouseUp` is the refocus that follows a click by 200 ms; it
    /// honours the quiet window after a keyboard action, since a click on a
    /// menu or the Dock used to refocus the tile under the cursor through
    /// it. The other callers run right after a keyboard action themselves
    /// (a window hidden, a scratchpad toggle) and must not be gated by it,
    /// or a send-to-scratchpad left focus on the window it had just parked.
    /// `evenIfRecorded` focuses the window under the pointer even when the
    /// record already names it: hover recorded it while Universal Control
    /// held the keyboard and its front switch waited (`UniversalControlHold`).
    func refocusUnderCursor(afterMouseUp: Bool = false, evenIfRecorded: Bool = false) {
        mainThreadOnly()
        // the synthetic click in focusForFFM would close an open menu
        if let popup = openPopup(maxAge: 0) {
            hyprLog(.notice, .mouse, "refocus under cursor skipped: popup wid=\(popup.windowID) "
                    + "pid=\(popup.ownerPID) layer=\(popup.layer)")
            return
        }
        // the same gates the live hover path honours: a native menu, a Dock
        // popup, and, after a mouse-up only, the moment after a keyboard
        // action. a click on a menu or the Dock used to refocus the tile
        // under the cursor through them
        guard !menuTracking, !dockIsActive, !isOwnUIOpen() else { return }
        if afterMouseUp, isMouseFocusSuppressed() { return }
        let mouseNS = mouseLocationNS()
        let cgY = primaryScreenHeight() - mouseNS.y
        let cgPoint = CGPoint(x: mouseNS.x, y: cgY)
        let lastID = lastFocusedID()
        // a stand-in covers the tile below; only hovering it moves focus
        if standInFloaterAt(cgPoint) != nil { return }

        // the window list first, as hover does. the cached rects below can
        // be stale, and a refocus from them fought hover over two tiles on
        // every click (the 2026-11-20 focus loop)
        switch stackHit(at: cgPoint) {
        case .blocked:
            // a panel of the frontmost app. the window below is not the target
            return
        case .window(let topmostID):
            // a floater on top: refocusing the tile below would pull it above.
            // an app's pop-up stops here too, not at the unmanaged branch
            // below: refocusing the tile under it would close it (#114)
            if floatingWindowIDs().contains(topmostID), isWindowVisible(topmostID) { return }
            let cached = tiledPositions()
            if let rect = cached[topmostID] {
                noteCacheAgreement(stackID: topmostID, rect: rect, cached: cached, at: cgPoint)
                // already focused: a refocus would re-fire the synthetic
                // click and flash the border on every click in the window
                guard topmostID != lastID || evenIfRecorded, let target = cachedWindow(topmostID) else { return }
                refocus(target)
                return
            }
            // not a window HyprMac tiles: a popover, or a closing window
            // still in the list. the cached rects decide
        case .none:
            break
        }

        // already-focused fast path: cursor is still over the last-focused
        // tile and that tile still exists — no refocus needed. when the
        // previously-focused window is gone, tiledPositions won't contain
        // its ID, the guard falls through, and a fallback is picked below.
        if !evenIfRecorded, lastID != 0, let lastRect = tiledPositions()[lastID], lastRect.contains(cgPoint) {
            return
        }

        // bail if cursor is over a visible floater — refocusing the tile below
        // would pull the tile above the floater (the synthetic click in
        // focusForFFM raises the clicked window's app). matches the same guard
        // determineFocusTarget uses on the live FFM path.
        for wid in floatingWindowIDs() where isWindowVisible(wid) {
            if let f = cachedWindow(wid)?.frame, f.contains(cgPoint) { return }
        }

        for (wid, rect) in tiledPositions() {
            if rect.contains(cgPoint), let target = cachedWindow(wid) {
                refocus(target)
                return
            }
        }
        // cursor not over any tiled window: the menu bar, the Dock, the
        // desktop, a window HyprMac does not manage. focus stays where it
        // was. clearing it here blanked the dim for a moment and sent the
        // next hover over the old tile through the slow path with a
        // synthetic click
    }

    private func refocus(_ target: HyprWindow) {
        if isHeldByModal(target) { return }
        recordFocus(target.windowID, "refocus-under-cursor")
        if isFocusFollowsMouseEnabled() {
            onFocusForFFM(target)
        } else {
            onUpdateFocusBorder(target)
        }
    }

    /// Says once when the tile the window list has under the pointer is not
    /// where `tiledPositions` has it. The refocus follows the list either
    /// way; the line names a stale cache while it lasts.
    private func noteCacheAgreement(stackID: CGWindowID, rect: CGRect,
                                    cached: [CGWindowID: CGRect], at point: CGPoint) {
        guard !rect.contains(point) else {
            cacheDisagreement = nil
            return
        }
        let found = CacheDisagreement(
            stackID: stackID,
            cachedIDs: cached.filter { $0.value.contains(point) }.keys.sorted())
        guard found != cacheDisagreement else { return }
        cacheDisagreement = found
        hyprLog(.notice, .mouse, "refocus under cursor: window list has tile \(stackID) at "
                + "(\(Int(point.x)),\(Int(point.y))), cached rect \(rect) does not hold the point, "
                + "cache names \(found.cachedIDs) — stale layout cache, following the window list")
    }

    /// Short-TTL cache of the window list. `CGWindowListCopyWindowInfo` is
    /// expensive enough to dominate the FFM hot path without this. Mouse
    /// presses invalidate it, since a click is what opens a menu.
    private var windowListCache: (windows: [StackedWindow], time: CFAbsoluteTime)?

    func invalidateWindowListCache() {
        windowListCache = nil
    }

    /// On-screen windows, front to back, no older than `maxAge`.
    func stackedWindows(maxAge: CFAbsoluteTime = MouseTrackingManager.windowListMaxAge) -> [StackedWindow]? {
        let now = now()
        if let cache = windowListCache, now - cache.time < maxAge {
            return cache.windows
        }
        guard let windows = readWindowList() else { return nil }
        windowListCache = (windows, now)
        return windows
    }

    /// The frontmost app's open popup-level window, if any.
    func openPopup(maxAge: CFAbsoluteTime = MouseTrackingManager.windowListMaxAge) -> StackedWindow? {
        guard let windows = stackedWindows(maxAge: maxAge) else { return nil }
        return livePopup(in: windows, frontmostPID: frontmostPID())
    }

    /// The frontmost app's open popup in `windows`, skipping any that has
    /// been open longer than `popupPauseLimit`. Every popup guard asks
    /// through here, so they agree on what counts.
    func livePopup(in windows: [StackedWindow], frontmostPID front: pid_t?) -> StackedWindow? {
        let popups = WindowStacking.openPopups(in: windows, frontmostPID: front, ownPID: ownPID)
        let time = now()
        let ids = Set(popups.map(\.windowID))
        popupFirstSeen = popupFirstSeen.filter { ids.contains($0.key) }
        ignoredStalePopupIDs.formIntersection(ids)
        for popup in popups {
            let firstSeen = popupFirstSeen[popup.windowID] ?? time
            popupFirstSeen[popup.windowID] = firstSeen
            if time - firstSeen < Self.popupPauseLimit { return popup }
            if ignoredStalePopupIDs.insert(popup.windowID).inserted {
                hyprLog(.notice, .mouse, "ignoring popup \(popup.windowID) pid=\(popup.ownerPID) "
                        + "layer=\(popup.layer): open \(Int(Self.popupPauseLimit))s, treated as part of the app")
            }
        }
        return nil
    }

    /// Pointer hit test at `point` (CG coordinates) against the cached list.
    func hitTest(at point: CGPoint, maxAge: CFAbsoluteTime = MouseTrackingManager.windowListMaxAge) -> WindowStacking.Hit {
        guard let windows = stackedWindows(maxAge: maxAge) else { return .none }
        if let own = ownWindowHit(at: point, in: windows) { return .blocked(own) }
        return WindowStacking.hitTest(point, in: windows, frontmostPID: frontmostPID(), ownPID: ownPID,
                                      managedFloaters: floatingWindowIDs(), mouseTarget: mouseTargetAt)
    }

    /// Settings, the Colors panel or another window of ours under the
    /// pointer. Hover and clicks stop there, so the tile below it doesn't
    /// take focus and pull HyprMac out of the front. A stand-in is left to
    /// its own path: it stands for its floater.
    private func ownWindowHit(at point: CGPoint, in windows: [StackedWindow]) -> StackedWindow? {
        guard standInFloaterAt(point) == nil else { return nil }
        return WindowStacking.ownWindow(at: point, in: windows, ownPID: ownPID, mouseTarget: mouseTargetAt)
    }

    /// The hit test `refocusUnderCursor` shares with hover, through the
    /// same test seam. Its caller has already ruled out an open popup.
    private func stackHit(at point: CGPoint) -> WindowStacking.Hit {
        if let resolve = resolveTopmostWindowID {
            return resolve(point).map { .window($0) } ?? .none
        }
        return hitTest(at: point)
    }

    /// What hover focus should see at `point`. An open popup of the
    /// frontmost app blocks every point, not just the ones it covers:
    /// the menu stays open while the pointer wanders, as it does natively.
    private func hover(at point: CGPoint) -> WindowStacking.Hit {
        if let resolve = resolveTopmostWindowID {
            return resolve(point).map { .window($0) } ?? .none
        }
        guard let windows = stackedWindows() else { return .none }
        let front = frontmostPID()
        if let popup = livePopup(in: windows, frontmostPID: front) {
            if popup.windowID != pausedByPopupID {
                pausedByPopupID = popup.windowID
                hyprLog(.notice, .mouse, "ffm paused: popup wid=\(popup.windowID) pid=\(popup.ownerPID) "
                        + "layer=\(popup.layer) bounds=\(popup.bounds.map { "\($0)" } ?? "nil")")
            }
            return .blocked(popup)
        }
        if pausedByPopupID != 0 {
            hyprLog(.notice, .mouse, "ffm resumed: popup \(pausedByPopupID) gone")
            pausedByPopupID = 0
        }
        if let own = ownWindowHit(at: point, in: windows) { return .blocked(own) }
        return WindowStacking.hitTest(point, in: windows, frontmostPID: front, ownPID: ownPID,
                                      managedFloaters: floatingWindowIDs(), mouseTarget: mouseTargetAt)
    }

    /// Called when a menu (app menu or right-click context menu) opens.
    /// Sets the suppression flag so FFM stops reacting; deliberately
    /// leaves the focus border intact, since hiding it would clear
    /// `trackedWindowID` and cause `ensureFocusInvariant` to re-assert
    /// focus and dismiss the menu. The border drawing on top while the
    /// menu is open is harmless — the menu is at a higher window level.
    func menuTrackingBegan() {
        mainThreadOnly()
        menuTracking = true
        menuTrackingStart = now()
    }

    /// Called when the menu closes. Refreshes the focus border on the
    /// last-focused window so its rect tracks any motion that happened
    /// during the menu's lifetime.
    func menuTrackingEnded() {
        mainThreadOnly()
        menuTracking = false
        if let w = cachedWindow(lastFocusedID()) {
            onUpdateFocusBorder(w)
        }
    }
}
