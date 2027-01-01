// Moves a new window to the display with focus. Its app picks the display
// itself, and often that is the main one, wherever the request came from.

import Cocoa

/// For the windows a float rule says open on the display in use
/// (`UserConfig.opensOnFocusedDisplay`), and macOS's password prompts when
/// `passwordPromptsOnFocusedDisplay` is on. Only a window's frame is set,
/// never its content read.
///
/// macOS shows its prompts from apps that are never regular, so discovery
/// doesn't watch them, and waiting for a poll would show a regular app's
/// window jump. So this keeps its own observer on each app. The
/// window-created event comes just before the window is on screen. An app
/// can place its window after that, so the position is checked a few more
/// times.
///
/// Threading: main-thread only.
final class FocusedDisplayMover {
    /// The apps macOS asks for a password with.
    static let systemBundleIDs: Set<String> = [
        "com.apple.SecurityAgent",
        // the sheet with Touch ID
        "com.apple.LocalAuthentication.UIAgent",
    ]
    /// When a new window's position is checked, after its event.
    static let checks: [TimeInterval] = [0, 0.05, 0.2, 0.5]
    /// An app that just started doesn't take an observer yet.
    static let attachRetry: TimeInterval = 0.1
    static let attachTries = 20
    /// What an app opened before its observer was in place still counts as
    /// new this long after its launch.
    static let launchWindow: TimeInterval = 10
    /// Helpers keep tiny windows of their own.
    static let minimumSide: CGFloat = 80

    /// The full frames of all displays, and the one a new window belongs on. nil
    /// leaves it where it is. Core Graphics coordinates.
    var displays: () -> [CGRect] = { [] }
    var target: () -> CGRect? = { nil }
    /// Whether this window is one to move. Asked at each check: a title can
    /// arrive late.
    var covers: (_ bundleID: String, _ title: () -> String?) -> Bool = { _, _ in false }

    // test seams
    var bundleIDOf: (AXUIElement) -> String? = FocusedDisplayMover.readBundleID
    var titleOf: (AXUIElement) -> String? = FocusedDisplayMover.readTitle
    var frameOf: (AXUIElement) -> CGRect? = FocusedDisplayMover.readFrame
    var move: (AXUIElement, CGPoint) -> AXError = FocusedDisplayMover.setPosition
    var schedule: (TimeInterval, @escaping () -> Void) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private(set) var watchedBundleIDs: Set<String> = []
    private var isOn: Bool { !watchedBundleIDs.isEmpty }
    private var observation: NSKeyValueObservation?
    private var observers: [pid_t: AXObserver] = [:]
    private var attaching: Set<pid_t> = []

    // the callback holds this object unretained
    deinit { observers.values.forEach(Self.removeSource) }

    /// The apps to watch. None lets everything go.
    func setWatched(_ bundleIDs: Set<String>) {
        mainThreadOnly()
        guard bundleIDs != watchedBundleIDs else { return }
        watchedBundleIDs = bundleIDs
        guard isOn else {
            observation = nil
            observers.values.forEach(Self.removeSource)
            observers = [:]
            attaching = []
            return
        }
        // sees background apps, which the launch notification leaves out
        observation = observation ?? NSWorkspace.shared.observe(\.runningApplications, options: []) { [weak self] _, _ in
            DispatchQueue.main.async { self?.watchApps() }
        }
        watchApps()
    }

    private func watchApps() {
        guard isOn else { return }
        let pids = Set(NSWorkspace.shared.runningApplications
            .filter { watchedBundleIDs.contains($0.bundleIdentifier ?? "") }
            .map(\.processIdentifier))
        for (pid, observer) in observers where !pids.contains(pid) {
            Self.removeSource(observer)
            observers[pid] = nil
        }
        attaching.formIntersection(pids)
        for pid in pids where observers[pid] == nil && attaching.insert(pid).inserted {
            attach(pid, triesLeft: Self.attachTries)
        }
    }

    private func attach(_ pid: pid_t, triesLeft: Int) {
        guard isOn, attaching.contains(pid) else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, AccessibilityManager.discoveryMessagingTimeout)
        var created: AXObserver?
        var error = AXObserverCreate(pid, windowCreated, &created)
        if error == .success, let created {
            error = AXObserverAddNotification(created, app, kAXWindowCreatedNotification as CFString,
                                              Unmanaged.passUnretained(self).toOpaque())
            if error == .success {
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
                observers[pid] = created
            }
        }
        guard error != .success else {
            attaching.remove(pid)
            // one that opened before the observer was in place. an app that
            // was only busy keeps its open windows where they are
            var windows: AnyObject?
            if let launched = NSRunningApplication(processIdentifier: pid)?.launchDate,
               Date().timeIntervalSince(launched) < Self.launchWindow, triesLeft < Self.attachTries,
               AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) == .success {
                (windows as? [AXUIElement] ?? []).forEach(windowOpened)
            }
            return
        }
        guard triesLeft > 1 else {
            attaching.remove(pid)
            hyprLog(.notice, .lifecycle, "display in use: can't watch pid \(pid), error \(error.rawValue)")
            return
        }
        schedule(Self.attachRetry) { [weak self] in self?.attach(pid, triesLeft: triesLeft - 1) }
    }

    /// The display is settled now: the window itself can take focus next.
    func windowOpened(_ window: AXUIElement) {
        guard let target = target() else { return }
        for delay in Self.checks {
            if delay == 0 { place(window, on: target) } else {
                schedule(delay) { [weak self] in self?.place(window, on: target) }
            }
        }
    }

    private func place(_ window: AXUIElement, on target: CGRect) {
        guard let frame = frameOf(window), min(frame.width, frame.height) >= Self.minimumSide,
              let origin = Self.origin(of: frame, on: target, displays: displays()),
              let bundleID = bundleIDOf(window), covers(bundleID, { self.titleOf(window) }) else { return }
        let error = move(window, origin)
        hyprLog(.notice, .lifecycle, "display in use: moved \(bundleID) from (\(Int(frame.minX)),\(Int(frame.minY)))"
                + " to (\(Int(origin.x)),\(Int(origin.y)))" + (error == .success ? "" : ", error \(error.rawValue)"))
    }

    /// The same place on `target` as `frame` has on its own display: the
    /// middle stays the middle. nil when it is on `target` already, or on no
    /// display.
    static func origin(of frame: CGRect, on target: CGRect, displays: [CGRect]) -> CGPoint? {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        guard !target.contains(center), let home = displays.first(where: { $0.contains(center) }) else { return nil }
        func along(_ value: CGFloat, _ from: ClosedRange<CGFloat>, _ to: ClosedRange<CGFloat>, _ side: CGFloat) -> CGFloat {
            let part = (value - from.lowerBound) / (from.upperBound - from.lowerBound)
            let start = to.lowerBound + part * (to.upperBound - to.lowerBound) - side / 2
            // a small display can't always fit the same place
            return max(min(start, to.upperBound - side), to.lowerBound).rounded()
        }
        return CGPoint(x: along(center.x, home.minX...home.maxX, target.minX...target.maxX, frame.width),
                       y: along(center.y, home.minY...home.maxY, target.minY...target.maxY, frame.height))
    }

    // MARK: accessibility

    private static func readFrame(_ window: AXUIElement) -> CGRect? {
        AXUIElementSetMessagingTimeout(window, AccessibilityManager.discoveryMessagingTimeout)
        var position: AnyObject?, size: AnyObject?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &size) == .success,
              let position, let size else { return nil }
        var frame = CGRect.zero
        AXValueGetValue(position as! AXValue, .cgPoint, &frame.origin)
        AXValueGetValue(size as! AXValue, .cgSize, &frame.size)
        return frame
    }

    private static func readBundleID(_ window: AXUIElement) -> String? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(window, &pid) == .success else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }

    private static func readTitle(_ window: AXUIElement) -> String? {
        var title: AnyObject?
        AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &title)
        return title as? String
    }

    private static func setPosition(_ window: AXUIElement, _ origin: CGPoint) -> AXError {
        var origin = origin
        guard let value = AXValueCreate(.cgPoint, &origin) else { return .failure }
        return AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
    }

    private static func removeSource(_ observer: AXObserver) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }
}

// a C callback can't capture. it runs on main, where the source was added
private func windowCreated(_ observer: AXObserver, _ window: AXUIElement, _ notification: CFString,
                           _ refcon: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    Unmanaged<FocusedDisplayMover>.fromOpaque(refcon).takeUnretainedValue().windowOpened(window)
}
