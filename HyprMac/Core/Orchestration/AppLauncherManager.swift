// Launches an app by bundle ID, or activates and unminimizes its
// existing windows if it is already running.

import Cocoa

/// Launch-or-focus helper for the `Action.launchApp` keybind.
///
/// Resolves an app by bundle identifier and routes through one of three
/// paths: already running with windows → activate; already running
/// with no windows → reopen the app (so `applicationOpenUntitledFile`
/// can fire); not running → launch via `NSWorkspace.openApplication`.
class AppLauncherManager {
    /// Bring the app to the foreground, opening a window if needed.
    /// No-op when the bundle ID does not resolve to an installed app.
    func launchOrFocus(bundleID: String) {
        // if already running, unhide/unminimize and activate
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
            if app.isHidden {
                app.unhide()
            }

            // unminimize any minimized windows
            let windows = Self.axWindows(of: app.processIdentifier)
            for window in windows where Self.isMinimized(window) {
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, false as CFTypeRef)
            }

            if windows.isEmpty {
                // no windows — re-open the app to trigger a new window
                open(bundleID: bundleID)
            } else {
                // windows exist, just activate
                app.activate(options: [.activateAllWindows])
            }
            return
        }

        // otherwise launch it
        open(bundleID: bundleID)
    }

    /// A custom scratchpad's key: give the app one window back. It never
    /// activates all of the app's windows; the scratchpad layer does its
    /// own raising.
    func revive(bundleID: String, state: ScratchpadAppState) {
        let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        switch state {
        case .onScreen:
            return
        case .notRunning, .windowless:
            // on a running app this sends "reopen", and the app opens a window
            open(bundleID: bundleID)
        case .appHidden:
            app?.unhide()
        case .minimized:
            guard let app else { return }
            if let window = Self.axWindows(of: app.processIdentifier).first(where: Self.isMinimized) {
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, false as CFTypeRef)
            }
        }
        hyprLog(.notice, .lifecycle, "scratchpad key: revive \(bundleID) (\(state))")
    }

    /// How many of the app's AX windows are minimized.
    static func minimizedWindowCount(pid: pid_t) -> Int {
        axWindows(of: pid).filter(isMinimized).count
    }

    private func open(bundleID: String) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            hyprLog(.debug, .lifecycle, "app not found: \(bundleID)")
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: .init()) { _, error in
            if let error = error {
                hyprLog(.debug, .lifecycle, "failed to launch \(bundleID): \(error)")
            }
        }
    }

    private static func axWindows(of pid: pid_t) -> [AXUIElement] {
        let appRef = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appRef, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else { return [] }
        return windows
    }

    private static func isMinimized(_ window: AXUIElement) -> Bool {
        var minimized: CFTypeRef?
        return AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimized) == .success
            && (minimized as? Bool) == true
    }
}
