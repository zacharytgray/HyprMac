// The last windows that background apps opened. A password prompt from such
// an app holds the keyboard while it is open, so HyprMac's keys often only
// work once it has closed, and by then the window server has forgotten it.

import AppKit

/// Fed by the window list tick (`UnseenWindowWatch`). Kept in memory, a few
/// apps and a few minutes. Nothing about a window's content is read.
struct BackgroundWindowHistory {
    struct App: Equatable {
        let bundleID: String
        let name: String
    }

    struct Entry: Equatable {
        let app: App
        var openedAt: TimeInterval
        /// nil while one of the app's windows is still on screen
        var closedAt: TimeInterval?
        fileprivate(set) var windowIDs: Set<CGWindowID>
    }

    static let maxApps = 5
    static let keptFor: TimeInterval = 10 * 60
    /// A window can still be fading in or tiny at its first tick.
    static let looks = 6
    /// The Dock, the menu bar, menus and overlays sit at 20 and up.
    static let layers = 0..<20

    /// Parts of macOS that open windows all day and never ask for anything,
    /// and the prompts with a row of their own in Settings.
    static let leftOut: Set<String> = FocusedDisplayMover.systemBundleIDs.union([
        "com.apple.controlcenter", "com.apple.dock", "com.apple.loginwindow", "com.apple.notificationcenterui",
        "com.apple.screencaptureui", "com.apple.Spotlight", "com.apple.systemuiserver",
        "com.apple.TextInputMenuAgent", "com.apple.TextInputSwitcher", "com.apple.WindowManager",
    ])

    private var entries: [Entry] = []
    /// on-screen ids already decided. nil before the first tick
    private var settled: Set<CGWindowID>?
    private var looked: [CGWindowID: Int] = [:]

    /// One tick. `app` is nil for a regular app, or one without a bundle id.
    /// What is on screen at the first tick was there before and isn't noted.
    mutating func tick(listed: [CGWindowID], now: TimeInterval, displays: () -> [CGRect],
                       describe: ([CGWindowID]) -> [StackedWindow], app: (pid_t) -> App?) {
        let present = Set(listed)
        guard var settled else { self.settled = present; return }
        settled.formIntersection(present)
        looked = looked.filter { present.contains($0.key) }
        for index in entries.indices where entries[index].closedAt == nil {
            entries[index].windowIDs.formIntersection(present)
            if entries[index].windowIDs.isEmpty { entries[index].closedAt = now }
        }
        let fresh = listed.filter { $0 != 0 && !settled.contains($0) }
        if !fresh.isEmpty {
            let described = describe(fresh)
            settled.formUnion(Set(fresh).subtracting(described.map(\.windowID)))
            let screens = displays()
            for window in described {
                let id = window.windowID
                guard Self.layers.contains(window.layer), let app = app(window.ownerPID),
                      !Self.leftOut.contains(app.bundleID) else {
                    settled.insert(id)
                    continue
                }
                if Self.couldBePrompt(window, displays: screens) {
                    settled.insert(id)
                    note(id, of: app, now: now)
                } else {
                    looked[id, default: 0] += 1
                    if looked[id] == Self.looks { settled.insert(id) }
                }
            }
        }
        self.settled = settled
    }

    private mutating func note(_ id: CGWindowID, of app: App, now: TimeInterval) {
        var ids: Set<CGWindowID> = [id]
        if let index = entries.firstIndex(where: { $0.app.bundleID == app.bundleID }) {
            ids.formUnion(entries.remove(at: index).windowIDs)
        }
        entries.insert(Entry(app: app, openedAt: now, closedAt: nil, windowIDs: ids), at: 0)
        entries = Array(entries.prefix(Self.maxApps))
    }

    /// Newest first.
    func recent(now: TimeInterval) -> [Entry] {
        entries.filter { entry in entry.closedAt.map { now - $0 <= Self.keptFor } ?? true }
    }

    /// Visible, not a sliver, and not a sheet over a whole display.
    static func couldBePrompt(_ window: StackedWindow, displays: [CGRect]) -> Bool {
        guard window.alpha > 0, let bounds = window.bounds,
              min(bounds.width, bounds.height) >= FocusedDisplayMover.minimumSide else { return false }
        return !displays.contains { bounds.width >= $0.width && bounds.height >= $0.height * 0.9 }
    }

    static func backgroundApp(_ pid: pid_t) -> App? {
        guard pid != getpid(), let app = NSRunningApplication(processIdentifier: pid),
              app.activationPolicy != .regular, let id = app.bundleIdentifier else { return nil }
        return App(bundleID: id, name: app.localizedName ?? id)
    }
}
