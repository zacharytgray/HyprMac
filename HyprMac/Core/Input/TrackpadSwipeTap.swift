// A three-finger horizontal swipe on the trackpad cycles workspaces on the
// display that has focus. With natural scrolling on, fingers left go to the
// next workspace; off, the swipe turns around. A listen-only event tap hears
// the raw touch events (`NSEvent.EventType.gesture`), so it never delays
// input. It needs only the Accessibility grant HyprMac already has: macOS
// treats an app with Accessibility as having Input Monitoring.
//
// Installed only while the switch in Settings → Mouse is on and HyprMac
// runs; pause and quit remove it. With macOS three-finger drag on, a swipe
// does nothing. Other three-finger swipes (macOS full-screen apps or page
// swipes, BetterTouchTool) can't be blocked from a listen-only tap, so both
// fire; Settings shows a note for the macOS ones.

import Cocoa

/// Turns touch snapshots into at most one workspace step per swipe. A
/// touch sequence runs from the first finger down to every finger up, and
/// it steps at most once: after a step, or once a fourth finger lands,
/// nothing more happens until every finger is up.
struct SwipeTracker {
    /// fraction of the trackpad's width the fingers travel before a swipe
    /// counts
    static let threshold: CGFloat = 0.12
    /// a step this soon after the last one is dropped. covers a touch
    /// sequence that ends for a frame mid-swipe
    static let rearmDelay: TimeInterval = 0.3

    private enum Phase {
        case idle
        case tracking(start: CGPoint)
        case spent
    }

    private var phase = Phase.idle
    private var lastStep: TimeInterval = -.infinity

    /// `points` are the normalized positions (0...1) of the non-resting
    /// fingers on the trackpad now; `time` is the event's timestamp in
    /// seconds. Returns +1 (fingers moved left), -1 (right) or nil.
    mutating func feed(_ points: [CGPoint], at time: TimeInterval) -> Int? {
        // every finger up: the next touch can step again
        guard !points.isEmpty else {
            phase = .idle
            return nil
        }
        if case .spent = phase { return nil }
        // four or more fingers belong to another gesture, for this whole touch
        guard points.count <= 3 else {
            phase = .spent
            return nil
        }
        // fewer than three: not a swipe yet, or one lifted before the step.
        // three again starts over from where the fingers are
        guard points.count == 3 else {
            phase = .idle
            return nil
        }
        let center = CGPoint(x: points.map(\.x).reduce(0, +) / 3,
                             y: points.map(\.y).reduce(0, +) / 3)
        guard case .tracking(let start) = phase else {
            phase = .tracking(start: center)
            return nil
        }
        let dx = center.x - start.x, dy = center.y - start.y
        guard abs(dx) >= Self.threshold, abs(dx) > abs(dy) else { return nil }
        phase = .spent
        guard time - lastStep >= Self.rearmDelay else { return nil }
        lastStep = time
        return dx < 0 ? 1 : -1
    }
}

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
    /// main thread: +1 next workspace, -1 previous, already turned for
    /// the user's scroll direction
    var onSwipe: (Int) -> Void = { _ in }
    /// read once per step, not per touch event
    var gestureSettings: () -> TrackpadGestureSettings = { .current() }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var tracker = SwipeTracker()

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
    }

    func stop() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(tap)
        self.tap = nil
        source = nil
        tracker = SwipeTracker()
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
        guard let fingers = tracker.feed(points, at: ns.timestamp) else { return }
        if gestureSettings().threeFingerDrag {
            hyprLog(.debug, .mouse, "trackpad swipe ignored: three-finger drag is on")
            return
        }
        let natural = Self.naturalScrolling()
        hyprLog(.debug, .mouse, "trackpad swipe \(fingers > 0 ? "left" : "right") natural=\(natural)")
        onSwipe(natural ? fingers : -fingers)
    }

    /// System Settings → Trackpad → Natural scrolling. Unset means on, the
    /// macOS default. Off turns the swipe around, the way it turns scrolling.
    static func naturalScrolling(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: "com.apple.swipescrolldirection") as? Bool ?? true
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
