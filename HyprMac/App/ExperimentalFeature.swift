import Foundation

/// A change to existing behavior (focus, placement, tiling) that ships
/// behind a switch in Settings → Advanced → Experimental.
///
/// Default: on in a beta build, off in the first stable of the version that
/// brought it, then on for everyone from the next minor version. The user's
/// choice is stored only once they flip the switch.
struct ExperimentalFeature: Identifiable, Equatable {
    /// part of the defaults key; never rename one that shipped
    let id: String
    let title: String
    /// one sentence for the card row
    let summary: String
    let icon: String
    /// "0.30": the minor version the switch first shipped in
    let introducedIn: String

    var defaultsKey: String { "HyprMacExperimental." + id }

    /// "New in 0.30" on the card row
    var tag: String { "New in " + introducedIn }

    /// Coming back to a workspace focuses the tile you left there, and
    /// pressing the key for the workspace you're on keeps focus where it is.
    /// Off, a switch focuses the first tile. #116
    static let returnToLeftWindow = ExperimentalFeature(
        id: "returnToLeftWindow",
        title: "Return to the window you left",
        summary: "Coming back to a workspace focuses the window you left there, not the first one.",
        icon: "arrow.uturn.backward",
        introducedIn: "0.30")

    /// Hypr+Shift+arrow at a screen's edge swaps with the next monitor's
    /// nearest tile. Off, the edge stays a wall. #118
    static let swapAcrossMonitors = ExperimentalFeature(
        id: "swapAcrossMonitors",
        title: "Swap across monitors",
        summary: "At a screen's edge, Hypr+Shift+arrow swaps the window with the nearest one on the next monitor.",
        icon: "rectangle.2.swap",
        introducedIn: "0.30")

    /// An app's Open and Save panels float where the app put them instead
    /// of taking a tile. Off, they tile like any other window. A title tile
    /// rule for the app still tiles one.
    static let floatFilePanels = ExperimentalFeature(
        id: "floatFilePanels",
        title: "Float Open and Save panels",
        summary: "An app's Open and Save panels float where the app puts them instead of taking a tile.",
        icon: "folder",
        introducedIn: "0.30")

    /// Every switch. The card and the checks both read this list.
    static let all: [ExperimentalFeature] = [returnToLeftWindow, swapAcrossMonitors, floatFilePanels]
}

/// The switches' stored state. A per-Mac preference in UserDefaults, not a
/// config key, like Get beta updates.
///
/// Threading: main-thread only.
final class ExperimentalSettings: ObservableObject {
    static let shared = ExperimentalSettings()

    let features: [ExperimentalFeature]
    let runningVersion: String
    private let defaults: UserDefaults

    init(features: [ExperimentalFeature] = ExperimentalFeature.all,
         defaults: UserDefaults = .standard,
         runningVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "") {
        self.features = features
        self.defaults = defaults
        self.runningVersion = runningVersion
    }

    /// What the user chose, else the default for this build.
    func isOn(_ feature: ExperimentalFeature) -> Bool {
        defaults.object(forKey: feature.defaultsKey) as? Bool
            ?? Self.defaultIsOn(feature, runningVersion: runningVersion)
    }

    func set(_ feature: ExperimentalFeature, on: Bool) {
        objectWillChange.send()
        defaults.set(on, forKey: feature.defaultsKey)
        hyprLog(.notice, .lifecycle, "experimental: \(feature.id) \(on ? "on" : "off")")
    }

    /// On in any beta. In a final, off while it is still the version that
    /// brought the switch, on from the next minor version. Off for a
    /// version that doesn't parse.
    static func defaultIsOn(_ feature: ExperimentalFeature, runningVersion: String) -> Bool {
        if UpdateChannel.isBeta(runningVersion) { return true }
        guard let running = minorVersion(of: runningVersion),
              let introduced = minorVersion(of: feature.introducedIn) else { return false }
        return running > introduced
    }

    /// (major, minor) of "0.30.1", "0.30.0-beta.2" or "0.30"
    static func minorVersion(of version: String) -> (Int, Int)? {
        let parts = UpdateChannel.baseVersion(version).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3,
              let major = Int(parts[0]), let minor = Int(parts[1]) else { return nil }
        return (major, minor)
    }
}
