// What the menu bar and the Settings sidebar say about a pending update, when a downloaded update
// may install on its own, and how the updater's windows stay above the
// tiles. No Sparkle here, so the debug variant and the tests build it.

import Cocoa

/// An update the menu bar should point at.
enum UpdateNotice: Equatable {
    /// a scheduled check found it; the update window waits for a click
    case available(version: String)
    /// downloaded. installs on quit, on a click, or once the Mac is idle
    case ready(version: String)

    var version: String {
        switch self {
        case .available(let version), .ready(let version): return version
        }
    }
}

/// Bridge between the updater and the menu bar views, like `MenuBarState`.
final class UpdateState: ObservableObject {
    static let shared = UpdateState()
    @Published var notice: UpdateNotice?
}

// MARK: - beta channel

/// The "Get beta updates" switch and what a version string says about
/// betas. A per-Mac preference beside Sparkle's own settings, not a config
/// key. Beta items in the appcast carry `<sparkle:channel>beta</sparkle:channel>`,
/// and Sparkle offers them only while `allowedChannels` holds "beta".
///
/// A beta reads "0.30.0-beta.1". Its build number is worked out from the
/// version (`buildNumber(for:)`, the same sum as `scripts/release.sh`), so
/// a final always outranks its betas and a stable hotfix never outranks
/// the next beta.
///
/// Threading: main-thread only.
final class UpdateChannel: ObservableObject {
    static let shared = UpdateChannel()

    static let betaUpdatesKey = "HyprMacBetaUpdates"
    static let betaChannel = "beta"
    /// GitHub's latest release skips prereleases, so this is always stable
    static let stableDownloadURL = URL(string: "https://github.com/zacharytgray/HyprMac/releases/latest/download/HyprMac.dmg")!

    private let defaults: UserDefaults
    let runningVersion: String
    /// set by `UpdateController`, which resets Sparkle's cycle so the next
    /// check uses the new channels
    var onChange: (() -> Void)?

    init(defaults: UserDefaults = .standard,
         runningVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "") {
        self.defaults = defaults
        self.runningVersion = runningVersion
    }

    var isBetaBuild: Bool { Self.isBeta(runningVersion) }

    /// What the user chose, else on for a beta build and off for a final.
    var getsBetaUpdates: Bool {
        get { defaults.object(forKey: Self.betaUpdatesKey) as? Bool ?? isBetaBuild }
        set {
            objectWillChange.send()
            defaults.set(newValue, forKey: Self.betaUpdatesKey)
            hyprLog(.notice, .lifecycle, "update: beta updates \(newValue ? "on" : "off")")
            onChange?()
        }
    }

    /// Sparkle always adds the default channel, where stable items sit.
    var allowedChannels: Set<String> {
        getsBetaUpdates ? [Self.betaChannel] : []
    }

    /// Someone running a beta chose betas by installing one, from the beta
    /// cask or a prerelease. Writing it down keeps them on the beta channel
    /// after the final arrives. A choice already made stays.
    func adoptBetaBuild() {
        guard isBetaBuild, defaults.object(forKey: Self.betaUpdatesKey) == nil else { return }
        defaults.set(true, forKey: Self.betaUpdatesKey)
    }

    /// Sparkle never goes back a version. Turn betas off, so the copy
    /// downloaded here doesn't move on to the next beta, and fetch the
    /// latest stable DMG in the browser.
    func downloadStable(open: (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        getsBetaUpdates = false
        open(Self.stableDownloadURL)
    }

    // MARK: versions

    /// "0.30.0-beta.1" and nothing looser.
    static func isBeta(_ version: String) -> Bool {
        parse(version)?.beta != nil
    }

    /// "0.30.0" for every beta of 0.30.0 and for the final. What's New
    /// shows once per base version.
    static func baseVersion(_ version: String) -> String {
        guard let range = version.range(of: "-beta.") else { return version }
        return String(version[..<range.lowerBound])
    }

    /// major·1,000,000 + minor·10,000 + patch·100 + stage, where stage is
    /// the beta number (1–98) or 99 for a final. nil for anything else.
    static func buildNumber(for version: String) -> Int? {
        guard let v = parse(version) else { return nil }
        return v.major * 1_000_000 + v.minor * 10_000 + v.patch * 100 + (v.beta ?? 99)
    }

    private static func parse(_ version: String) -> (major: Int, minor: Int, patch: Int, beta: Int?)? {
        // digits only, no leading zeros, as release.sh accepts
        func number(_ text: Substring) -> Int? {
            guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(text), String(value) == text else { return nil }
            return value
        }
        let halves = version.components(separatedBy: "-beta.")
        guard halves.count <= 2 else { return nil }
        let parts = halves[0].split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let major = number(parts[0]), let minor = number(parts[1]),
              let patch = number(parts[2]), minor < 100, patch < 100 else { return nil }
        guard halves.count == 2 else { return (major, minor, patch, nil) }
        guard let beta = number(Substring(halves[1])), (1...98).contains(beta) else { return nil }
        return (major, minor, patch, beta)
    }
}

// MARK: - update rows

/// Text and state for the update rows in the menu and the Settings
/// sidebar. Both read the same notice and run `UpdateController.activate()`.
enum UpdatePresentation {
    /// the update row at the bottom of the Settings sidebar
    struct SidebarRow: Equatable {
        let title: String
        /// second line, or nil
        let detail: String?
        let icon: String
        /// cyan icon and heavier title
        let highlighted: Bool
        let enabled: Bool
    }

    /// the version under the logo, with the build when it adds something.
    /// a build worked out from the version adds nothing
    static func versionLabel(version: String, build: String?) -> String {
        guard let build, !build.isEmpty, build != version,
              build != UpdateChannel.buildNumber(for: version).map(String.init) else { return "v\(version)" }
        return "v\(version) (\(build))"
    }

    /// A pending update replaces the check. A session that holds a
    /// downloaded update keeps Sparkle's `canCheckForUpdates` false, so
    /// "Checking…" shows only when there is no notice.
    static func sidebarRow(for notice: UpdateNotice?, canCheckForUpdates: Bool) -> SidebarRow {
        let enabled = canActivate(notice: notice, canCheckForUpdates: canCheckForUpdates)
        switch notice {
        case nil:
            return SidebarRow(title: "Check for Updates", detail: canCheckForUpdates ? nil : "Checking…",
                              icon: "arrow.down.circle", highlighted: false, enabled: enabled)
        case .available(let version):
            return SidebarRow(title: "Show Update", detail: "HyprMac \(version) is available",
                              icon: "arrow.down.circle.fill", highlighted: true, enabled: enabled)
        case .ready(let version):
            return SidebarRow(title: "Restart to Update", detail: "HyprMac \(version) is ready to install",
                              icon: "arrow.clockwise.circle.fill", highlighted: true, enabled: enabled)
        }
    }

    /// Whether `UpdateController.activate()` can run. A downloaded update
    /// always installs; anything else is a Sparkle check.
    static func canActivate(notice: UpdateNotice?, canCheckForUpdates: Bool) -> Bool {
        if case .ready = notice { return true }
        return canCheckForUpdates
    }
}

// MARK: - idle install

/// What the Mac is doing, as far as an unattended relaunch cares.
struct IdleInstallConditions: Equatable {
    /// seconds since the last key, click, scroll or pointer move
    var idleSeconds: TimeInterval
    /// locked, at the login window, or switched to another user
    var screenLocked: Bool
    var displayAsleep: Bool
    var fullscreenInFront: Bool
}

/// Decides when a downloaded update may relaunch HyprMac with nobody watching.
///
/// Idle means no keyboard or pointer input for five minutes. A keep-awake
/// tool does not count as someone watching, so display-sleep assertions are
/// not read: they would hold updates back for everyone who runs one.
///
/// The relaunch must run before the display sleeps or the screen locks:
/// behind either one AX lists only part of the desk, and a launch would
/// lay out what it could see. macOS turns the display off after ten
/// minutes on power by default, which is why the wait is five.
enum IdleInstallPolicy {
    static let idleThreshold: TimeInterval = 5 * 60
    /// `defaults write` this many seconds to test with a shorter wait
    static let thresholdDefaultsKey = "updateIdleInstallSeconds"

    enum Wait: String, Equatable, CaseIterable {
        case inUse = "the Mac is in use"
        case locked = "the screen is locked"
        case displayAsleep = "the display is asleep"
        case fullscreen = "a fullscreen app is in front"
    }

    /// `nil` means install now.
    static func wait(_ conditions: IdleInstallConditions,
                     threshold: TimeInterval = idleThreshold) -> Wait? {
        if conditions.screenLocked { return .locked }
        if conditions.displayAsleep { return .displayAsleep }
        if conditions.fullscreenInFront { return .fullscreen }
        if conditions.idleSeconds < threshold { return .inUse }
        return nil
    }

    static func threshold(defaults: UserDefaults = .standard) -> TimeInterval {
        let override = defaults.double(forKey: thresholdDefaultsKey)
        return override > 0 ? override : idleThreshold
    }
}

extension IdleInstallConditions {
    /// Read the live values. `fullscreenInFront` comes from the window
    /// manager, which already asks AX about the front window.
    static func current(fullscreenInFront: Bool) -> IdleInstallConditions {
        // hardware events only, so HyprMac's own warps and clicks don't count
        let anyInput = CGEventType(rawValue: ~0)!
        let idle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyInput)
        let session = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
        let locked = (session["CGSSessionScreenIsLocked"] as? Bool ?? false)
            || !(session[kCGSessionOnConsoleKey as String] as? Bool ?? true)
        return IdleInstallConditions(
            idleSeconds: idle,
            screenLocked: locked,
            displayAsleep: CGDisplayIsAsleep(CGMainDisplayID()) != 0,
            fullscreenInFront: fullscreenInFront)
    }
}

// MARK: - updater windows

/// Keeps the updater's windows (update available, release notes, download
/// progress, relaunch prompt) above the tiles.
///
/// They get the level Settings and the overlays use. That level is above
/// every tile and floater, and it is outside the layers discovery reads,
/// so the tiler never sees them. A scheduled check shows its window
/// without making HyprMac active, so the window is also ordered front by
/// hand; left alone it opens behind the focused tile.
enum UpdateWindows {
    static let sparkleBundleID = "org.sparkle-project.Sparkle"

    /// Whether the updater owns `window`: its controller, delegate or own
    /// class comes from the Sparkle framework.
    static func isUpdateWindow(_ window: NSWindow,
                               bundleID: (AnyClass) -> String? = { Bundle(for: $0).bundleIdentifier }) -> Bool {
        let owners: [AnyObject?] = [window.windowController, window.delegate, window]
        return owners.contains { owner in
            owner.map { bundleID(type(of: $0)) == sparkleBundleID } ?? false
        }
    }

    /// Lift one window to the interface level. A window already above it
    /// (a modal alert) keeps its level.
    static func float(_ window: NSWindow, bringForward: Bool) {
        if window.level.rawValue < Constants.interfaceWindowLevel.rawValue {
            window.level = Constants.interfaceWindowLevel
        }
        if bringForward && window.isVisible {
            window.orderFrontRegardless()
        }
    }

    /// Lift every updater window in `windows`.
    /// - Returns: how many were found.
    @discardableResult
    static func floatAll(in windows: [NSWindow], bringForward: Bool,
                         bundleID: (AnyClass) -> String? = { Bundle(for: $0).bundleIdentifier }) -> Int {
        let ours = windows.filter { isUpdateWindow($0, bundleID: bundleID) }
        ours.forEach { float($0, bringForward: bringForward) }
        return ours.count
    }
}
