// macOS 27 draws a standard alert in a second window. This table lets the
// rest of HyprMac see the pair as the one window AX reports.

import Cocoa

/// The windows macOS 27 draws standard alerts (`NSAlert`) in.
///
/// AX and `_AXUIElementGetWindow` name the alert's own window. The window
/// server never shows that one: what is on screen is a second window of the
/// same app, its host, the same distance larger on all four sides (75 pt on
/// macOS 27.2, room for the shadow). AX does not list the host. The two move
/// together and change layer together. Read on 27.2 with Finder's Empty Trash
/// prompt and a test app; open and save panels and plain panels have no host.
///
/// Everything keyed by window id uses the alert's own id. The host's
/// entry in a window list is turned into the alert's as the list is read
/// (`WindowStacking.decode`, `onScreenIDs`), id and frame both. Only
/// screen capture and the window server's mouse target deal in the host.
///
/// Threading: any thread; the mouse-down tap reads window lists on its own.
final class AlertHosts {
    static let shared = AlertHosts()

    struct Host: Equatable {
        let id: CGWindowID
        /// how far the host reaches past the alert on every side
        let margin: CGFloat
    }

    /// Corner radius macOS 27 draws an alert with, in points.
    static let cornerRadius: CGFloat = 26

    private let lock = NSLock()
    private var hosts: [CGWindowID: Host] = [:]
    private var alerts: [CGWindowID: CGWindowID] = [:]

    /// The largest margin that still counts as a host.
    static let maxMargin: CGFloat = 150
    /// The smallest: a window of the alert's own size is no host.
    static let minMargin: CGFloat = 8

    /// The window `alert` is drawn in, or nil when none fits: same app, same
    /// layer, visible, and larger by one margin on all four sides.
    /// - Parameter named: ids AX gives the app's windows. Those are windows
    ///   of their own, never a host.
    static func host(of alert: StackedWindow, among windows: [StackedWindow],
                     named: Set<CGWindowID>) -> Host? {
        guard let frame = alert.bounds, frame.width > 1, frame.height > 1 else { return nil }
        for window in windows where window.ownerPID == alert.ownerPID && window.layer == alert.layer
            && window.windowID != alert.windowID && window.isVisible && !named.contains(window.windowID) {
            guard let outer = window.bounds else { continue }
            let margin = frame.minX - outer.minX
            let sides = [frame.minY - outer.minY, outer.maxX - frame.maxX, outer.maxY - frame.maxY]
            guard (minMargin...maxMargin).contains(margin),
                  sides.allSatisfy({ abs($0 - margin) <= 1 }) else { continue }
            return Host(id: window.windowID, margin: margin)
        }
        return nil
    }

    func record(_ host: Host, for alert: CGWindowID) {
        lock.lock()
        defer { lock.unlock() }
        if let old = hosts[alert] { alerts[old.id] = nil }
        if let other = alerts[host.id] { hosts[other] = nil }
        hosts[alert] = host
        alerts[host.id] = alert
    }

    /// Forget pairs whose host the window server no longer has.
    func prune(isAlive: (CGWindowID) -> Bool) {
        lock.lock()
        let known = hosts
        lock.unlock()
        let gone = known.filter { !isAlive($0.value.id) }
        guard !gone.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        for (alert, host) in gone where hosts[alert] == host {
            hosts[alert] = nil
            alerts[host.id] = nil
        }
    }

    func host(of alert: CGWindowID) -> Host? {
        lock.lock()
        defer { lock.unlock() }
        return hosts[alert]
    }

    /// The alert `id` hosts, else `id` itself.
    func managedID(_ id: CGWindowID) -> CGWindowID {
        lock.lock()
        defer { lock.unlock() }
        return alerts[id] ?? id
    }

    /// A window-list entry as the rest of HyprMac sees it: a host becomes
    /// its alert, with the alert's frame. Any other window is unchanged.
    func managed(_ window: StackedWindow) -> StackedWindow {
        let id = managedID(window.windowID)
        guard id != window.windowID, let margin = host(of: id)?.margin else { return window }
        return StackedWindow(windowID: id, ownerPID: window.ownerPID, layer: window.layer,
                             bounds: window.bounds?.insetBy(dx: margin, dy: margin), alpha: window.alpha)
    }
}
