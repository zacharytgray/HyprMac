// One window's identity and AX-driven controls. Wraps an
// `AXUIElement` and its stable `CGWindowID`; everything else
// (`frame`, `position`, `size`, `focus`, `setFrame`) is built on AX
// gets/sets. Also calls the SkyLight private APIs (declared in
// PrivateAPI/SkyLightFunctions.swift) for focus-without-raise.

import Cocoa

private let kCPSUserGenerated: UInt32 = 0x200

/// One window managed by HyprMac, identified by its stable
/// `CGWindowID` and backed by an `AXUIElement`.
///
/// Owns the resize-move-resize pattern (`setFrame`), the focus operations (`focus`,
/// `focusWithoutRaise`), and `observedMinSize`, this instance's mirror of
/// `MinSizeMemory`. A live handle, not a value: `frame`, `size`, `position` and
/// `title` are AX calls, and every walk builds new instances. The trees and
/// `cachedWindows` keep an instance across walks; `wasRecreated(as:)` says
/// when one of those has gone dead and must be replaced.
///
/// Threading: main-thread only. AX calls block briefly while the OS
/// round-trips to the owning app.
class HyprWindow: Equatable, Hashable {
    let element: AXUIElement
    let windowID: CGWindowID
    let ownerPID: pid_t

    /// This instance's mirror of `floatingWindowIDs`, stamped before a pass.
    /// A fresh walk object says `false` until stamped.
    var isFloating: Bool = false

    /// Most recent AX frame read by `getAllWindows`, or the frame a layout
    /// pass read back. Lets `updatePositionCache` skip redundant AX reads.
    /// Cleared by writes on this instance; other instances of the window
    /// keep theirs, so `adoptNewerCachedFrame` settles which one is current.
    var cachedFrame: CGRect? {
        didSet {
            Self.frameStampCounter &+= 1
            cachedFrameStamp = Self.frameStampCounter
        }
    }

    /// Order of the last `cachedFrame` set or clear across every instance.
    /// 0 means never set.
    private(set) var cachedFrameStamp: UInt64 = 0
    private static var frameStampCounter: UInt64 = 0

    /// Take `other`'s cached frame when it was set after this one's.
    ///
    /// A walk stamps its own objects, and a layout pass that follows writes
    /// and reads back through the tree's objects. The walk's frame is then
    /// the one from before the write. A cleared frame is taken too, so the
    /// next reader asks AX instead of trusting the old one.
    func adoptNewerCachedFrame(from other: HyprWindow?) {
        guard let other, other !== self, other.cachedFrameStamp > cachedFrameStamp else { return }
        cachedFrame = other.cachedFrame
    }

    /// Known lower bound on the window's resizable size. Seeded from
    /// `AXMinimumSize` (or a per-bundle-id heuristic when AX does not
    /// expose one), then refined whenever readback witnesses an
    /// app's refusal to shrink past a tighter bound.
    var observedMinSize: CGSize?

    /// What kind of evidence `observedMinSize` is. A window starts out with
    /// a hint at best, so this stays `.seeded` until `MinSizeMemory` mirrors
    /// a bound the app actually refused to shrink below.
    var minSizeProvenance: MinSizeProvenance = .seeded

    /// The owning app's bundle identifier, as discovery read it. Min-size
    /// hints are keyed by app, so one Outlook window's floor can spare the
    /// next Outlook window the same probe.
    var bundleID: String?

    /// `true` for a Quick Look preview panel admitted by
    /// `WindowAdmissionFilter`. The panel belongs to whichever app opened
    /// it and always floats (`FloatingAdmissionPolicy`).
    var isQuickLookPanel = false

    /// What `WindowAdmissionFilter` read off a pop-up: a dialog, alert,
    /// palette, or any window of an app that is not regular. A pop-up always
    /// floats and never tiles by a rule.
    struct PopUp: Equatable {
        let subrole: String?
        /// `AXModal` at admission. A modal window holds its app: macOS keeps
        /// it key over the app's other windows until it closes
        let isModal: Bool
        /// the CG layer it was admitted from
        let layer: Int

        /// a palette or modal dialog: above the normal layer while its app
        /// is active
        var staysAbove: Bool {
            isModal || layer != 0 || subrole == "AXFloatingWindow" || subrole == "AXSystemFloatingWindow"
        }
    }

    /// Set by the walk for a window admitted as a pop-up; nil for a
    /// standard window and a Quick Look panel.
    var popUp: PopUp?
    var isPopUpWindow: Bool { popUp != nil }

    /// Whether AX still calls this window modal. One read; a closed window
    /// answers no.
    var isStillModal: Bool {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXModalAttribute as CFString, &value) == .success else {
            return false
        }
        return (value as? NSNumber)?.boolValue ?? false
    }

    /// The modal pop-up that holds this window's app, if one is up. Set once
    /// by `WindowManager`. While one is up macOS gives the keyboard to it
    /// and to no other window of the app, so HyprMac writes no focus, main
    /// or raise to the others: an AX raise there makes the other window
    /// main and key under the modal session.
    static var modalHolder: ((HyprWindow) -> HyprWindow?)?

    /// Leave a focus of this window to macOS when its app's modal pop-up
    /// holds it: activate the app when it is not active, as a click on the
    /// window would, and macOS puts its modal window in front.
    /// - Returns: true when the caller must do nothing more.
    private func leftToModal(_ what: String) -> Bool {
        guard let holder = Self.modalHolder?(self) else { return false }
        let app = NSRunningApplication(processIdentifier: ownerPID)
        let active = app?.isActive ?? false
        if !active {
            Self.activationObserver?(ownerPID)
            app?.activate(options: [.activateIgnoringOtherApps])
        }
        hyprLog(.notice, .focus, "\(what)(\(windowID)) left to macOS: modal \(holder.windowID) holds pid \(ownerPID)"
                + (active ? "" : "; app activated"))
        return true
    }

    /// AppKit's identifiers for `NSOpenPanel` and `NSSavePanel`. They are
    /// not localized and the panel reports subrole `AXStandardWindow`, so
    /// this is the only sign a tiled window is the system file panel.
    static let filePanelIdentifiers: Set<String> = ["open-panel", "save-panel"]

    /// `true` for an app's open or save panel. Read the first time
    /// something asks, usually admission. Kept once the app has answered.
    /// A busy app reads as no and is asked again.
    var isFilePanel: Bool {
        get {
            if let filePanelAnswer { return filePanelAnswer }
            var value: AnyObject?
            let error = AXUIElementCopyAttributeValue(element, kAXIdentifierAttribute as CFString, &value)
            let read = Self.filePanelRead(error, value: value)
            if read.kept { filePanelAnswer = read.answer }
            return read.answer
        }
        set { filePanelAnswer = newValue }
    }
    private var filePanelAnswer: Bool?

    /// What an identifier read says about a file panel, and whether the
    /// answer is kept. Any answer but success, -25205 or -25212 (a busy app
    /// too) reads as no and is not kept.
    static func filePanelRead(_ error: AXError, value: AnyObject?) -> (answer: Bool, kept: Bool) {
        switch AXFault.classify(error, .read) {
        case .none:
            return ((value as? String).map(filePanelIdentifiers.contains) ?? false, true)
        case .unsupported:
            return (false, true)
        default:
            return (false, false)
        }
    }

    init(element: AXUIElement, windowID: CGWindowID, ownerPID: pid_t) {
        self.element = element
        self.windowID = windowID
        self.ownerPID = ownerPID
    }

    /// `true` when `walked` is this window on a different AX element: the
    /// app re-created the element and kept the window id. Ordering a window
    /// out and straight back in does it. The old element answers
    /// `invalidUIElement` from then on, so an object built on it can no
    /// longer focus, read or move the window.
    func wasRecreated(as walked: HyprWindow) -> Bool {
        walked !== self && walked.windowID == windowID && walked.ownerPID == ownerPID
            && !CFEqual(element, walked.element)
    }

    /// Take over what was stamped on `old`, the object this one replaces.
    /// Minima and the bundle id are only filled in: a fresh walk has
    /// usually set them already.
    func inheritMirrors(from old: HyprWindow) {
        isFloating = old.isFloating
        if observedMinSize == nil {
            observedMinSize = old.observedMinSize
            minSizeProvenance = old.minSizeProvenance
        }
        if bundleID == nil { bundleID = old.bundleID }
        if popUp == nil { popUp = old.popUp }
    }

    var title: String? {
        var value: AnyObject?
        AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &value)
        return value as? String
    }

    /// Whether the window has a close button. nil when the app did not answer.
    var hasCloseButton: Bool? {
        var value: AnyObject?
        let error = AXUIElementCopyAttributeValue(element, kAXCloseButtonAttribute as CFString, &value)
        return Self.closeButtonAnswer(error, value: value)
    }

    /// What a close-button read says. nil when the app did not answer.
    static func closeButtonAnswer(_ error: AXError, value: AnyObject?) -> Bool? {
        switch AXFault.classify(error, .read) {
        case .none: return value != nil
        case .unsupported: return false
        default: return nil
        }
    }

    /// What the float and tile rules say about this window, nil when none
    /// covers it. The title is read only if a rule needs it.
    func floatingVerdict(_ book: FloatingRuleBook) -> FloatingRuleVerdict? {
        let bundleID = self.bundleID
            ?? NSRunningApplication(processIdentifier: ownerPID)?.bundleIdentifier
        return book.verdict(bundleID: bundleID, title: { self.title })
    }

    /// `true` when the window is in macOS native fullscreen mode (green
    /// button, Cmd-Ctrl-F, browser HTML5 fullscreen, etc.). HyprMac hides
    /// its chrome (focus border, dim mask, floating outlines) while a
    /// fullscreen window is frontmost so it doesn't draw over a movie or
    /// fullscreen app.
    var isFullscreen: Bool { fullScreenState ?? false }

    /// Like `isFullscreen`, but nil when the read could not complete: a busy
    /// app that did not answer in time. A window with no such attribute
    /// (the Finder desktop) answers no.
    var fullScreenState: Bool? {
        var value: AnyObject?
        let err = AXUIElementCopyAttributeValue(element, "AXFullScreen" as CFString, &value)
        return Self.fullScreenAnswer(err, value: value)
    }

    /// What an `AXFullScreen` read says. nil when the app did not answer.
    static func fullScreenAnswer(_ err: AXError, value: AnyObject?) -> Bool? {
        let fault = AXFault.classify(err, .read)
        if fault == .busy { return nil }
        guard fault == .none, let n = value as? NSNumber else { return false }
        return n.boolValue
    }

    /// Set `observedMinSize` from `AXMinimumSize` (or per-bundle-id
    /// fallback) when AX exposes a usable value. No-op when neither
    /// source produces one — `MinSizeMemory` will learn from readback
    /// later.
    ///
    /// Both sources are hints, so both are marked `.seeded`: nothing here
    /// has watched the app refuse anything.
    func seedMinimumSize(bundleIdentifier: String?) {
        // the one place discovery hands us the app's identity
        bundleID = bundleIdentifier
        if let axSize = axMinimumSize() {
            observedMinSize = axSize
            minSizeProvenance = .seeded
            return
        }

        if let bundleIdentifier,
           let heuristic = Self.heuristicMinimumSizes[bundleIdentifier] {
            observedMinSize = heuristic
            minSizeProvenance = .seeded
        }
    }

    /// `AXMinimumSize`/`AXMinSize` when the app exposes a usable one.
    /// Most do not — `MinSizeMemory` learns the real floor from readback.
    func axMinimumSize() -> CGSize? {
        for attribute in ["AXMinimumSize", "AXMinSize"] {
            var value: AnyObject?
            guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
                  let value,
                  CFGetTypeID(value) == AXValueGetTypeID() else { continue }

            let axValue = value as! AXValue
            guard AXValueGetType(axValue) == .cgSize else { continue }

            var size = CGSize.zero
            guard AXValueGetValue(axValue, .cgSize, &size) else { continue }
            guard size.width > 0, size.height > 0,
                  size.width.isFinite, size.height.isFinite else { continue }
            return size
        }

        return nil
    }

    /// Whether the owning app allows Accessibility clients to resize this
    /// window. `nil` means AX could not answer, so callers must avoid
    /// classifying a temporarily unresponsive app as permanently floating.
    var isSizeSettable: Bool? {
        var settable = DarwinBoolean(false)
        let result = AXUIElementIsAttributeSettable(
            element, kAXSizeAttribute as CFString, &settable
        )
        guard result == .success else { return nil }
        return settable.boolValue
    }

    /// Whether HyprMac can give this window another size: AX lets the
    /// size be set, and the app did not declare one fixed size
    /// (`DeclaredSizeLimits.isFixedSize`). nil when AX could not answer.
    /// Admission, Hypr+T, rules and maximize all ask this one.
    var isResizable: Bool? {
        Self.isResizable(sizeSettable: isSizeSettable, declared: { DeclaredSizeLimits.read(windowID) })
    }

    /// The declared limits are read only when AX says yes, so a window AX
    /// can't size, or an app that did not answer, costs no SkyLight call.
    static func isResizable(sizeSettable: Bool?, declared: () -> DeclaredSizeLimits?) -> Bool? {
        guard sizeSettable == true else { return sizeSettable }
        return declared()?.isFixedSize != true
    }

    private static let heuristicMinimumSizes: [String: CGSize] = [
        "com.apple.Safari": CGSize(width: 420, height: 300),
        "com.google.Chrome": CGSize(width: 500, height: 340),
        // dia refuses anything under 500x446, on both axes
        "company.thebrowser.dia": CGSize(width: 500, height: 446),
        "com.apple.finder": CGSize(width: 420, height: 300),
        "com.apple.Terminal": CGSize(width: 400, height: 260),
        "com.anthropic.claudefordesktop": CGSize(width: 600, height: 420),
        "com.apple.MobileSMS": CGSize(width: 520, height: 360),
        "com.apple.FaceTime": CGSize(width: 620, height: 460),
        "com.spotify.client": CGSize(width: 640, height: 420),
        "com.tinyspeck.slackmacgap": CGSize(width: 560, height: 380),
        "com.apple.dt.Xcode": CGSize(width: 700, height: 450),
    ]

    var frame: CGRect? {
        guard let pos = position, let sz = size else { return nil }
        return CGRect(origin: pos, size: sz)
    }

    var position: CGPoint? {
        get {
            readPosition().1
        }
        set {
            guard var point = newValue,
                  let val = AXValueCreate(.cgPoint, &point) else { return }
            AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, val)
        }
    }

    var size: CGSize? {
        get {
            readSize().1
        }
        set {
            guard var size = newValue,
                  let val = AXValueCreate(.cgSize, &size) else { return }
            AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, val)
        }
    }

    func setMessagingTimeout(_ timeout: TimeInterval) -> AXError {
        AXUIElementSetMessagingTimeout(element, Float(timeout))
    }

    /// Whether the last position write took the window to another display,
    /// or may have: a window that never refused a write is not looked up.
    /// The next size write uses it up.
    private var crossedDisplays = false

    func writePosition(_ point: CGPoint) -> AXError {
        var point = point
        guard let value = AXValueCreate(.cgPoint, &point) else { return .illegalArgument }
        cachedFrame = nil
        crossedDisplays = !FrameSuspects.shared.contains(FrameSuspects.Key(pid: ownerPID, windowID: windowID))
            || Self.crossesDisplays(from: WindowStacking.bounds(of: windowID), to: point,
                                    displays: Self.displayBounds())
        let error = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
        // recorded when the answer returns, as a size write's is, so a
        // caller that stops on its deadline cannot lose it
        if Self.isRefusedWrite(error) {
            FrameSuspects.shared.mark(FrameSuspects.Key(pid: ownerPID, windowID: windowID))
        }
        return error
    }

    func writeSize(_ size: CGSize) -> AXError {
        let crossed = crossedDisplays
        crossedDisplays = false
        let error = setSize(size)
        // the resend below can hide this answer behind a success code. the
        // window gave it all the same, so it is marked by identity, not on
        // this wrapper: a fresh walk builds another wrapper for the window
        if Self.isRefusedWrite(error) {
            FrameSuspects.shared.mark(FrameSuspects.Key(pid: ownerPID, windowID: windowID))
        }
        guard Self.isRefusedWrite(error) else { return error }
        // the reads here are the window server's, about 0.2 ms each and no
        // call into the app. an AX read would wait on the app again, outside
        // the attempt's timeout bookkeeping
        if Self.needsNoResend(server: WindowStacking.bounds(of: windowID)?.size, size, crossedDisplays: crossed) {
            hyprLog(.debug, .tiling, "size write refused: wid=\(windowID) pid=\(ownerPID)"
                    + " size=\(Int(size.width))x\(Int(size.height)) — the window has it, nothing resent")
            return error
        }
        let resent = Self.resendRefusedSize(size, write: setSize)
        hyprLog(.notice, .tiling, "size write refused: wid=\(windowID) pid=\(ownerPID)"
                + " size=\(Int(size.width))x\(Int(size.height)) — resent after a 1pt nudge: \(resent.rawValue)"
                + " server=\(Self.traced(WindowStacking.bounds(of: windowID)))")
        return resent
    }

    /// A frame write the window turned down: -25205. Dia answers it
    /// whether or not the write landed.
    static func isRefusedWrite(_ error: AXError) -> Bool {
        AXFault.classify(error, .write) == .refused
    }

    private static func traced(_ rect: CGRect?) -> String {
        rect.map { "(\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width)),\(Int($0.height)))" } ?? "unread"
    }

    private func setSize(_ size: CGSize) -> AXError {
        var size = size
        guard let value = AXValueCreate(.cgSize, &size) else { return .illegalArgument }
        cachedFrame = nil
        return AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
    }

    /// Some apps report the size they were last asked for, not the size the
    /// window has, and refuse a write equal to it with -25205 without
    /// resizing. Seen live with Dia: AX said 1496x839 while the window server
    /// had 688x446, so the grow into a closed neighbour's slot never landed.
    /// A size one point narrower is a real change; the target after it is
    /// one too.
    ///
    /// The target follows a refused nudge as well. Gemini answers every size
    /// write with -25205 and carries it out, so stopping there left its
    /// window a point narrower than its tile, and a point more with each
    /// rollback. Any other answer ends it: the app did not answer, the
    /// window is gone, access was denied, or an error nobody knows.
    static func resendRefusedSize(_ size: CGSize, write: (CGSize) -> AXError) -> AXError {
        let nudge = write(CGSize(width: max(size.width - 1, 1), height: size.height))
        switch AXFault.classify(nudge, .write) {
        case .none, .refused: return write(size)
        default: return nudge
        }
    }

    /// Whether a refused size write is left at that: the window server shows
    /// the size. Not right after a move to another display. macOS may have
    /// cut the window there, the server can still show the size from before,
    /// and Dia does nothing for a size it was asked for last.
    static func needsNoResend(server: CGSize?, _ wanted: CGSize, crossedDisplays: Bool) -> Bool {
        guard let server, !crossedDisplays else { return false }
        return hasSize(server, wanted)
    }

    /// Whether moving a window from `frame` to `point` changes its display.
    /// A parked window stands on none, so a reveal is no crossing. An
    /// unknown frame counts as one.
    static func crossesDisplays(from frame: CGRect?, to point: CGPoint, displays: [CGRect]) -> Bool {
        guard let frame else { return true }
        let standing = displays.filter { frame.isSubstantiallyVisible(on: $0) }
        return !standing.isEmpty && !standing.contains { $0.contains(point) }
    }

    private static func displayBounds() -> [CGRect] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetActiveDisplayList(UInt32(ids.count), &ids, &count)
        return ids.prefix(Int(count)).map(CGDisplayBounds)
    }

    /// Whether a window of `actual` size has the size it was asked for. The
    /// window server deals in whole points, a slot can end on a half.
    static func hasSize(_ actual: CGSize, _ wanted: CGSize) -> Bool {
        abs(actual.width - wanted.width) < 1 && abs(actual.height - wanted.height) < 1
    }

    func readPosition() -> (AXError, CGPoint?) {
        var value: AnyObject?
        let error = AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &value)
        return AXFrameValueDecoder.point(error: error, value: value)
    }

    func readSize() -> (AXError, CGSize?) {
        var value: AnyObject?
        let error = AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &value)
        return AXFrameValueDecoder.size(error: error, value: value)
    }

    func beginFrameWrite(timeout: TimeInterval,
                         checkpoint: () -> FrameSizingFailure?) -> AXFrameWriteBatch.BeginResult {
        AXFrameWriteBatch.accessibility.begin(ownerPID: ownerPID, timeout: timeout,
                                              checkpoint: checkpoint)
    }

    /// Apply `rect` to the window using the resize-move-resize
    /// pattern.
    ///
    /// macOS clamps resize against the current screen's bounds, so a
    /// naive set on a cross-monitor move ends up clamped at the source
    /// screen's edge. Three steps:
    /// 1. Resize to target (may be clamped by source screen).
    /// 2. Move to target position (now on destination screen).
    /// 3. Resize again (now unclamped by destination's bounds).
    ///
    /// Same-screen tile updates pass `crossMonitor: false` so step 3
    /// is skipped — one AX call saved per window per retile.
    func setFrame(_ rect: CGRect, crossMonitor: Bool = true) {
        cachedFrame = nil
        withEnhancedUIDisabled {
            size = rect.size
            position = rect.origin
            if crossMonitor { size = rect.size }
        }
    }

    /// Move (without resizing) under the same EnhancedUI guard as
    /// `setFrame`. Used by the hide path so macOS doesn't animate or
    /// reposition the parked window — animations cause apps to snap
    /// to nearby monitors and become half-visible.
    @discardableResult
    func setPositionOnly(_ point: CGPoint) -> AXError {
        cachedFrame = nil
        var rc: AXError = .success
        withEnhancedUIDisabled {
            rc = writePosition(point)
        }
        return rc
    }

    /// Disable `AXEnhancedUserInterface` on the owning app for the
    /// duration of `block`, then restore it. Matches yabai's
    /// `AX_ENHANCED_UI_WORKAROUND` and AeroSpace's `disableAnimations`.
    /// On Sequoia+ and especially Tahoe, leaving EnhancedUI on causes
    /// macOS to animate / clamp / reposition AX writes, making them
    /// arrive as something other than what we asked for.
    private func withEnhancedUIDisabled(_ block: () -> Void) {
        let appElement = AXUIElementCreateApplication(ownerPID)
        var prevValue: CFTypeRef?
        let prevRC = AXUIElementCopyAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, &prevValue)
        let wasEnhanced = (prevRC == .success && (prevValue as? Bool) == true)
        if wasEnhanced {
            AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
        }
        block()
        if wasEnhanced {
            AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
    }

    var center: CGPoint? {
        guard let f = frame else { return nil }
        return CGPoint(x: f.midX, y: f.midY)
    }

    /// Where the window server draws the window, for the chrome and the
    /// pointer only. Writes and readback stay on `frame`.
    ///
    /// Some windows stop updating their AX frame. CARROT Weather's
    /// SceneWindow keeps its first centered position after every drag,
    /// while the window list follows the real window. Both use global
    /// top-left CG coordinates, so no conversion. `listed` is a window-list
    /// snapshot by id; nil asks the window server about this one window.
    /// A window the list lacks falls back to AX.
    ///
    /// AX is asked only when the list has no usable frame. Hover focus and
    /// the switch warp call this right after activating the app, when its
    /// AX answers are slowest. The disagreement log samples AX later, off
    /// the caller's path (`sampleFrameDisagreement`).
    func onScreenFrame(listed: [CGWindowID: CGRect]? = nil) -> CGRect? {
        let server = listed.map { $0[windowID] } ?? windowServerFrame
        guard Self.isUsableServerFrame(server) else { return frame }
        sampleFrameDisagreement()
        return server
    }

    var onScreenCenter: CGPoint? {
        guard let f = onScreenFrame() else { return nil }
        return CGPoint(x: f.midX, y: f.midY)
    }

    /// This one window's bounds from the window list.
    var windowServerFrame: CGRect? {
        WindowStacking.bounds(of: windowID)
    }

    /// The window-list frame when it has one, else the AX frame.
    static func onScreenFrame(server: CGRect?, ax: CGRect?) -> CGRect? {
        isUsableServerFrame(server) ? server : ax
    }

    /// An empty or missing list entry is no frame.
    static func isUsableServerFrame(_ server: CGRect?) -> Bool {
        guard let server else { return false }
        return server.width > 1 && server.height > 1
    }

    /// Points either frame may be off by before the two count as apart.
    static let frameDisagreementTolerance: CGFloat = 4
    static let frameDisagreementLogInterval: CFAbsoluteTime = 30
    private static var frameDisagreementLogged: [CGWindowID: CFAbsoluteTime] = [:]

    static func framesDisagree(_ a: CGRect, _ b: CGRect) -> Bool {
        let t = frameDisagreementTolerance
        return abs(a.minX - b.minX) > t || abs(a.minY - b.minY) > t
            || abs(a.width - b.width) > t || abs(a.height - b.height) > t
    }

    private static var frameDisagreementSampled: [CGWindowID: CFAbsoluteTime] = [:]

    /// Whether `id` is due an AX frame read for the disagreement log: at
    /// most once per window per log interval.
    static func frameDisagreementSampleDue(_ id: CGWindowID, now: CFAbsoluteTime) -> Bool {
        if let last = frameDisagreementSampled[id], now - last < frameDisagreementLogInterval { return false }
        if frameDisagreementSampled.count > 64 {
            frameDisagreementSampled = frameDisagreementSampled.filter { now - $0.value < frameDisagreementLogInterval }
        }
        frameDisagreementSampled[id] = now
        return true
    }

    // diagnostic only. reads both frames on a later main-loop turn, so the
    // focus or warp that asked never waits on the app
    private func sampleFrameDisagreement() {
        guard Self.frameDisagreementSampleDue(windowID, now: CFAbsoluteTimeGetCurrent()) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            Self.noteFrameDisagreement(self.windowID, server: self.windowServerFrame, ax: self.frame)
        }
    }

    // one line per window per interval, so a stale AX frame shows in the log
    private static func noteFrameDisagreement(_ id: CGWindowID, server: CGRect?, ax: CGRect?) {
        guard let server, let ax, framesDisagree(server, ax) else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if let last = frameDisagreementLogged[id], now - last < frameDisagreementLogInterval { return }
        if frameDisagreementLogged.count > 64 {
            frameDisagreementLogged = frameDisagreementLogged.filter { now - $0.value < frameDisagreementLogInterval }
        }
        frameDisagreementLogged[id] = now
        hyprLog(.notice, .border, "frame disagreement: wid=\(id) ax=\(ax) windowList=\(server)"
                + "; chrome and pointer follow the window list")
    }

    /// Raise z-order only — no keyboard focus, no app activation.
    /// Used when stacking several windows (scratchpad show) where only
    /// the final one should take focus.
    func raise() {
        if leftToModal("raise") { return }
        Self.activationObserver?(ownerPID)
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
    }

    /// Told the owner pid before every focus, raise or activation HyprMac
    /// asks a window for, on every path, so the app activation that may
    /// follow is known to be HyprMac's own and not the user's. Set once by
    /// `WindowManager`.
    static var activationObserver: ((pid_t) -> Void)?

    /// How long after `activate()` the diagnostic asks whether the app is
    /// active. `NSRunningApplication.isActive` is updated from the
    /// workspace notification on the main run loop, so it lags the
    /// activation by however long the main thread is busy.
    static let activationCheckDelay: TimeInterval = 0.1
    static var activationCheckMS: Int { Int((activationCheckDelay * 1000).rounded()) }

    /// Make this the app's main window without raising or activating, so
    /// a later activation brings this window forward and not another one.
    func makeMain() {
        if Self.modalHolder?(self) != nil { return }
        AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
    }

    /// Which window the queued re-assert in `focus()` still speaks for.
    /// main thread
    static var reassert = FocusReassert()

    /// Bring this window forward and give it keyboard focus, raising
    /// it above the other windows of its app and activating the app
    /// itself if it is not already frontmost.
    ///
    /// Performs the AX raise + main + focused triple, then activates
    /// the app and re-asserts focus 50 ms later — single-pass focus
    /// is unreliable when the app was not already active because the
    /// AX writes can race the activation.
    func focus() {
        if leftToModal("focus") { return }
        Self.activationObserver?(ownerPID)
        let app = NSRunningApplication(processIdentifier: ownerPID)
        let alreadyActive = app?.isActive ?? false
        let wid = windowID

        Self.reassert.requested(wid)

        let raiseRC = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        let mainRC = AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
        let focRC = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        hyprLog(.debug, .focus, "focus(\(wid)) ax raise=\(raiseRC.rawValue) main=\(mainRC.rawValue) focused=\(focRC.rawValue) alreadyActive=\(alreadyActive)")

        if !alreadyActive {
            // .activateIgnoringOtherApps is the legacy option but still functions on Tahoe;
            // empty-options activate() is silently dropped from non-keyboard contexts.
            app?.activate(options: [.activateIgnoringOtherApps])
            // macOS 27 drops that activate from an inactive accessory app, so
            // the window gets AX focus while keys still go to the old app.
            // SkyLight fronts the process the way focusWithoutRaise does.
            if let sl = makeFrontAndKeyWithoutRaise() {
                hyprLog(.debug, .focus, "focus(\(wid)) \(sl)")
            }
            // verify activation actually flipped — if not, log it. isActive
            // follows the workspace notification, which lands well after
            // 10 ms when the main thread is busy with the frame writes that
            // follow a focus; asked that early it said "dropped" on nearly
            // every focus that then went through.
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.activationCheckDelay) { [weak app] in
                let nowActive = app?.isActive ?? false
                if !nowActive {
                    hyprLog(.debug, .focus, "focus(\(wid)) activate dropped — app still inactive \(Self.activationCheckMS)ms after activate()")
                } else {
                    hyprLog(.debug, .focus, "focus(\(wid)) activate ok — app flipped active")
                }
            }
            let el = element
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                // a busy main thread runs this late, after focus went on to
                // another window or the workspace was left again
                guard Self.reassert.stands(for: wid) else {
                    hyprLog(.debug, .focus, "focus(\(wid)) re-assert dropped — focus has moved on")
                    return
                }
                let r2 = AXUIElementPerformAction(el, kAXRaiseAction as CFString)
                let m2 = AXUIElementSetAttributeValue(el, kAXMainAttribute as CFString, kCFBooleanTrue)
                let f2 = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                hyprLog(.debug, .focus, "focus(\(wid)) re-assert raise=\(r2.rawValue) main=\(m2.rawValue) focused=\(f2.rawValue)")
            }
        }
    }

    /// Give this window keyboard focus, activating its app when needed.
    ///
    /// Despite the name this can raise. The kAXMain write makes this the
    /// app's main window, and `NSRunningApplication.activate` brings the
    /// app's main and key windows forward, so a tile covered by a floater
    /// ends up above it.
    func focusWithoutRaise() {
        if leftToModal("focusWithoutRaise") { return }
        Self.activationObserver?(ownerPID)
        let wid = windowID
        Self.reassert.moved(to: wid)

        // window-level AX: doesn't raise on its own — kAXRaiseAction is what raises.
        let mainRC = AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
        let focRC = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)

        // process-level: activate the owning app so keystrokes route here.
        // .activateIgnoringOtherApps is deprecated but still works on Tahoe; empty-options
        // activate() is silently dropped when invoked from a mouse-move context in a
        // .accessory app, which manifests as "FFM stops keeping up with the cursor".
        let app = NSRunningApplication(processIdentifier: ownerPID)
        let wasActive = app?.isActive ?? false
        if let app, !wasActive {
            app.activate(options: [.activateIgnoringOtherApps])
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.activationCheckDelay) { [weak app] in
                let nowActive = app?.isActive ?? false
                if !nowActive {
                    hyprLog(.debug, .focus, "focusWithoutRaise(\(wid)) activate dropped — app still inactive \(Self.activationCheckMS)ms after activate()")
                }
            }
        }

        guard let sl = makeFrontAndKeyWithoutRaise() else { return }
        hyprLog(.debug, .focus, "focusWithoutRaise(\(wid)) ax main=\(mainRC.rawValue) focused=\(focRC.rawValue) wasActive=\(wasActive) \(sl)")
    }

    /// Front the owning process and make this window key, with no AX
    /// writes, no `activate()` and no click. This is yabai's
    /// focus-without-raise: `_SLPSSetFrontProcessWithOptions` with the
    /// window id, then the two key-window event records.
    ///
    /// Returns the SkyLight result codes for the log, or `nil` when the
    /// process has no PSN.
    @discardableResult
    func makeFrontAndKeyWithoutRaise() -> String? {
        if leftToModal("makeFrontAndKey") { return nil }
        guard var psn = processSerialNumber() else { return nil }
        let setFrontRC = _SLPSSetFrontProcessWithOptions(&psn, UInt32(windowID), kCPSUserGenerated)

        // byte layout matches yabai's window_manager_make_key_window.
        var bytes = [UInt8](repeating: 0, count: 0xf8)
        bytes[0x04] = 0xF8
        bytes[0x08] = 0x01
        bytes[0x3a] = 0x10
        var widBytes = UInt32(windowID)
        withUnsafeBytes(of: &widBytes) { src in
            for i in 0..<4 { bytes[0x3c + i] = src[i] }
        }
        for i in 0..<0x10 { bytes[0x20 + i] = 0xFF }
        let post1RC = SLPSPostEventRecordTo(&psn, &bytes[0])

        bytes[0x08] = 0x02
        let post2RC = SLPSPostEventRecordTo(&psn, &bytes[0])
        return "sl front=\(setFrontRC.rawValue) post1=\(post1RC.rawValue) post2=\(post2RC.rawValue)"
    }

    private func processSerialNumber() -> ProcessSerialNumber? {
        var psn = ProcessSerialNumber()
        guard GetProcessForPID(ownerPID, &psn) == noErr else {
            hyprLog(.notice, .focus, "makeFrontAndKey(\(windowID)) GetProcessForPID failed")
            return nil
        }
        return psn
    }

    /// Force OS keyboard focus by delivering a synthesized leftMouseDown/Up
    /// directly to the owning process. Used when AX writes + SkyLight + activate()
    /// are all silently rejected by Tahoe's `.accessory`-app activation gate.
    ///
    /// `CGEventPostToPid` routes the event into the target process's queue without
    /// going through the global event tap, so the visible cursor does not move and
    /// the OS treats the event as if a real user click landed inside the target's
    /// title bar — the one thing observed to reliably move keyboard focus on Tahoe.
    /// Title-bar coordinate (`midX`, `minY + 4`) avoids window controls and any
    /// in-content button. A bare down+up does not start a drag.
    /// the last synthetic focus click, for the missed-Hypr line. main thread
    static var lastSyntheticClick: (at: TimeInterval, windowID: CGWindowID, pid: pid_t)?

    func focusViaSyntheticClick() {
        // a click on a window a modal holds only beeps
        if Self.modalHolder?(self) != nil { return }
        Self.activationObserver?(ownerPID)
        // the title bar where it is drawn: a stale AX frame aims the click elsewhere
        guard let frame = onScreenFrame() else {
            hyprLog(.notice, .focus, "focusViaSyntheticClick(\(windowID)) no frame")
            return
        }
        let target = CGPoint(x: frame.midX, y: frame.minY + 4)
        guard let down = CGEvent(mouseEventSource: nil,
                                 mouseType: .leftMouseDown,
                                 mouseCursorPosition: target,
                                 mouseButton: .left),
              let up = CGEvent(mouseEventSource: nil,
                               mouseType: .leftMouseUp,
                               mouseCursorPosition: target,
                               mouseButton: .left) else {
            hyprLog(.notice, .focus, "focusViaSyntheticClick(\(windowID)) CGEvent create failed")
            return
        }
        // postToPid: deliver to the app's queue without touching the global cursor
        down.postToPid(ownerPID)
        up.postToPid(ownerPID)
        Self.lastSyntheticClick = (ProcessInfo.processInfo.systemUptime, windowID, ownerPID)
        hyprLog(.debug, .focus, "focusViaSyntheticClick(\(windowID)) posted at (\(Int(target.x)),\(Int(target.y)))")
    }

    static func == (lhs: HyprWindow, rhs: HyprWindow) -> Bool {
        lhs.windowID == rhs.windowID
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(windowID)
    }
}

/// The window `HyprWindow.focus()` was last asked for, until focus goes to
/// another one. `focus()` writes raise, main and focused a second time 50 ms
/// later, because the app's activation can undo the first. Those writes are
/// right only while nothing else has taken focus: the user's click, hover, a
/// second switch.
struct FocusReassert {
    private var windowID: CGWindowID = 0

    mutating func requested(_ id: CGWindowID) { windowID = id }

    /// Focus is on `id` now, whoever moved it.
    mutating func moved(to id: CGWindowID) {
        if id != windowID { windowID = 0 }
    }

    func stands(for id: CGWindowID) -> Bool { id != 0 && id == windowID }
}
