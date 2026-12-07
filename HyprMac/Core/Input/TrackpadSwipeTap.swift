// A three-finger horizontal swipe on the trackpad opens the workspace
// overview on the display that has focus. While the fingers stay down,
// sideways movement walks the selection; lifting opens the selected
// workspace. `SwipePicker` holds the feel; `SwipeDirection` (Settings, next
// to the switch) says which way the fingers walk the cards. A listen-only
// event tap hears the raw touch events (`NSEvent.EventType.gesture`), so it
// never delays input. It needs only the Accessibility grant HyprMac already
// has: macOS treats an app with Accessibility as having Input Monitoring.
//
// Installed only while the switch in Settings → Mouse is on and HyprMac
// runs; pause and quit remove it. With macOS three-finger drag on, a swipe
// does nothing. Other three-finger swipes (macOS full-screen apps or page
// swipes, BetterTouchTool) can't be blocked from a listen-only tap, so both
// fire; Settings shows a note for the macOS ones.

import Cocoa

/// The macOS trackpad gestures that also use three fingers. System
/// Settings writes the built-in trackpad's domain and the Magic Trackpad's
/// domain together; a gesture counts as on when either says so.
struct TrackpadGestureSettings: Equatable {
    enum HorizontalSwipe: Equatable {
        case off
        /// Swipe between pages, with three fingers
        case pages
        /// Swipe between full-screen applications, with three fingers
        case fullScreenApps
    }

    var threeFingerDrag: Bool
    var threeFingerHorizontal: HorizontalSwipe

    static let domains = ["com.apple.AppleMultitouchTrackpad",
                          "com.apple.driver.AppleBluetoothMultitouch.trackpad"]

    /// `value(domain, key)` reads one preference. An unset horizontal swipe
    /// is the macOS default, three fingers between full-screen apps.
    static func read(_ value: (String, String) -> Any?) -> TrackpadGestureSettings {
        let drag = domains.contains { (value($0, "TrackpadThreeFingerDrag") as? NSNumber)?.boolValue == true }
        let swipes = domains.compactMap { (value($0, "TrackpadThreeFingerHorizSwipeGesture") as? NSNumber)?.intValue }
        let horizontal: HorizontalSwipe
        if swipes.isEmpty || swipes.contains(2) {
            horizontal = .fullScreenApps
        } else if swipes.contains(1) {
            horizontal = .pages
        } else {
            horizontal = .off
        }
        // three-finger drag takes the horizontal swipe over in macOS
        return TrackpadGestureSettings(threeFingerDrag: drag,
                                       threeFingerHorizontal: drag ? .off : horizontal)
    }

    /// Fresh from disk: System Settings may have changed them since the
    /// last read.
    static func current() -> TrackpadGestureSettings {
        for domain in domains { CFPreferencesAppSynchronize(domain as CFString) }
        return read { domain, key in CFPreferencesCopyAppValue(key as CFString, domain as CFString) }
    }

    /// One line for the Settings row, nil with no conflict.
    var note: String? {
        if threeFingerDrag {
            return "Three-finger drag is on, so the swipe does nothing. Turn it off in Accessibility → Pointer Control → Trackpad Options."
        }
        switch threeFingerHorizontal {
        case .off: return nil
        case .pages: return "macOS also swipes between pages with three fingers, so both happen. Set it to two fingers in Trackpad → More Gestures."
        case .fullScreenApps: return "macOS also swipes between full-screen apps with three fingers, so both happen. Set it to four fingers in Trackpad → More Gestures."
        }
    }

    /// The pane the note points at.
    var settingsURL: URL {
        threeFingerDrag
            ? URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?Pointer")!
            : URL(string: "x-apple.systempreferences:com.apple.Trackpad-Settings.extension")!
    }
}

final class TrackpadSwipeTap {
    /// main thread. steps are already turned for the user's swipe
    /// direction: positive walks to the next workspace. `.open` returns
    /// false when the overview didn't open, and the touch is dropped
    var onOpen: () -> Bool = { false }
    var onSelect: (Int) -> Void = { _ in }
    var onCommit: (Int) -> Void = { _ in }
    var onCancel: () -> Void = {}
    /// read once per swipe, not per touch event
    var gestureSettings: () -> TrackpadGestureSettings = { .current() }
    var swipeDirection: () -> SwipeDirection = { .natural }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var picker = SwipePicker()
    /// the swipe in progress opened the overview; nil between swipes
    private var direction: Int?
    #if DEBUG
    private var debugEventObserver: NSObjectProtocol?
    #endif

    var isInstalled: Bool { tap != nil }

    func start() {
        guard tap == nil else { return }
        let mask = CGEventMask(1) << CGEventMask(NSEvent.EventType.gesture.rawValue)
        let refcon = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .listenOnly, eventsOfInterest: mask,
                                          callback: trackpadSwipeCallback, userInfo: refcon) else {
            hyprLog(.notice, .mouse, "trackpad swipe tap could not be created")
            return
        }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = source
        // preflight never prompts. a tap that exists with it false shows
        // the gesture tap needs no Input Monitoring
        hyprLog(.notice, .mouse, "trackpad swipe tap on, listen preflight=\(CGPreflightListenEventAccess())")
        #if DEBUG
        // live checks on a Mac with no trackpad: stands in for the picker.
        // userInfo event is open, select, commit or cancel; steps is the
        // picker's (positive is fingers left). debug builds only
        debugEventObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.zachgray.HyprMac.debug.swipeEvent"), object: nil, queue: .main
        ) { [weak self] note in
            let steps = (note.userInfo?["steps"] as? NSNumber)?.intValue
                ?? Int(note.userInfo?["steps"] as? String ?? "") ?? 0
            let event: SwipePicker.Event?
            switch note.userInfo?["event"] as? String {
            case "open": event = .open
            case "select": event = .select(steps)
            case "commit": event = .commit(steps)
            case "cancel": event = .cancel
            default: event = nil
            }
            hyprLog(.notice, .mouse, "debug: stand-in swipe \(event.map { "\($0)" } ?? "unknown")")
            if let event { self?.deliver(event) }
        }
        #endif
    }

    func stop() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(tap)
        #if DEBUG
        if let debugEventObserver { DistributedNotificationCenter.default().removeObserver(debugEventObserver) }
        debugEventObserver = nil
        #endif
        self.tap = nil
        source = nil
        picker = SwipePicker()
        // pause or the switch mid-swipe: the overview goes with the tap
        if direction != nil { onCancel() }
        direction = nil
        hyprLog(.notice, .mouse, "trackpad swipe tap off")
    }

    fileprivate func reenable() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
    }

    fileprivate func handle(_ event: CGEvent) {
        guard let ns = NSEvent(cgEvent: event) else { return }
        let points = ns.touches(matching: .touching, in: nil)
            .filter { !$0.isResting }
            .map(\.normalizedPosition)
        guard let event = picker.feed(points, at: ns.timestamp) else { return }
        deliver(event)
    }

    private func deliver(_ event: SwipePicker.Event) {
        switch event {
        case .open:
            if gestureSettings().threeFingerDrag {
                hyprLog(.debug, .mouse, "trackpad swipe ignored: three-finger drag is on")
                return
            }
            let chosen = swipeDirection()
            guard onOpen() else { return }
            direction = chosen.sign
            hyprLog(.debug, .mouse, "trackpad swipe opened the overview direction=\(chosen.rawValue)")
        case .select(let steps):
            guard let direction else { return }
            onSelect(steps * direction)
        case .commit(let steps):
            guard let direction else { return }
            self.direction = nil
            hyprLog(.debug, .mouse, "trackpad swipe lifted at \(steps * direction)")
            onCommit(steps * direction)
        case .cancel:
            guard direction != nil else { return }
            direction = nil
            hyprLog(.debug, .mouse, "trackpad swipe cancelled: a fourth finger")
            onCancel()
        }
    }
}

private func trackpadSwipeCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                                   refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<TrackpadSwipeTap>.fromOpaque(refcon).takeUnretainedValue()
    switch type {
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
        tap.reenable()
    default:
        tap.handle(event)
    }
    return Unmanaged.passUnretained(event)
}
