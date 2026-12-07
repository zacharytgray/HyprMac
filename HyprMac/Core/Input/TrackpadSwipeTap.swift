// A three-finger horizontal swipe on the trackpad cycles workspaces. With
// natural scrolling on, fingers left go to the next workspace; off, the
// swipe turns around. A listen-only event tap hears the raw
// touch events (`NSEvent.EventType.gesture`), so it never delays input and
// needs only the Accessibility grant HyprMac already has. macOS's own
// three-finger swipe between full-screen apps must move to four fingers
// or be off, or both fire.
//
// Installed while HyprMac runs; it acts only while the switch in
// Settings → Mouse is on.

import Cocoa

/// Turns touch snapshots into at most one workspace step per swipe.
struct SwipeTracker {
    /// fraction of the trackpad's width the fingers travel before a swipe
    /// counts. shortcut: one fixed value, add a setting if users ask
    static let threshold: CGFloat = 0.12

    private var startX: CGFloat?
    private var startY: CGFloat = 0
    private var fired = false

    /// `points` are the normalized positions (0...1) of the fingers on the
    /// trackpad now. Returns +1 (fingers moved left), -1 (right) or nil.
    mutating func feed(_ points: [CGPoint]) -> Int? {
        guard points.count == 3 else {
            // a finger lifted or landed: the swipe is over
            startX = nil
            fired = false
            return nil
        }
        let x = points.map(\.x).reduce(0, +) / 3
        let y = points.map(\.y).reduce(0, +) / 3
        guard let startX else {
            self.startX = x
            startY = y
            return nil
        }
        guard !fired else { return nil }
        let dx = x - startX, dy = y - startY
        guard abs(dx) >= Self.threshold, abs(dx) > abs(dy) else { return nil }
        fired = true
        return dx < 0 ? 1 : -1
    }
}

final class TrackpadSwipeTap {
    /// main thread: whether a swipe should act now
    var isEnabled: () -> Bool = { false }
    /// main thread: +1 next workspace, -1 previous, already turned for
    /// the user's scroll direction
    var onSwipe: (Int) -> Void = { _ in }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var tracker = SwipeTracker()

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
    }

    func stop() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(tap)
        self.tap = nil
        source = nil
        tracker = SwipeTracker()
    }

    fileprivate func reenable() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
    }

    fileprivate func handle(_ event: CGEvent) {
        guard isEnabled(), let ns = NSEvent(cgEvent: event) else { return }
        let points = ns.touches(matching: .touching, in: nil)
            .filter { !$0.isResting }
            .map(\.normalizedPosition)
        guard let fingers = tracker.feed(points) else { return }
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
