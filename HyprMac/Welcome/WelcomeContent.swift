// Data tables for the Welcome / Tour window.

import SwiftUI

// MARK: - what's new feature list
// Update this array before each release with features from git log;
// see docs/release.md for the workflow.

/// Accent used for a changelog row's icon tile.
enum WhatsNewTint {
    case cyan   // default
    case magenta // floating / scratchpad features
}

/// One row in the "What's New" page: icon, title, description, tint.
struct WhatsNewFeature {
    let icon: String
    let title: String
    let description: String
    var tint: WhatsNewTint = .cyan
    /// github handle of an outside contributor, shown under the description
    var credit: String? = nil
    /// a button on the row, for a new setting that's off by default
    var action: WhatsNewAction? = nil
}

/// A row's button. Once `isDone`, the row shows `doneTitle` in its place,
/// and `doneDetail` under the description.
struct WhatsNewAction {
    let title: String
    let doneTitle: String
    let isDone: () -> Bool
    let perform: () -> Void
    var doneDetail: (() -> AnyView)? = nil
}

enum WhatsNewFeatures {
    // update this before each release — see docs/release.md
    static let current: [WhatsNewFeature] = [
        WhatsNewFeature(
            icon: "arrow.right.square",
            title: "Go With the Window You Send",
            description: "Hypr+Shift+a number now takes you to that workspace with the window. To stay where you are, as before, turn it off in Settings → Workspaces → Sending windows."
        ),
        WhatsNewFeature(
            icon: "display.2",
            title: "Focus Across Monitors",
            description: "Hypr+Shift+[ and Hypr+Shift+] move focus to the monitor on the left or right, to the window you used last there. Hypr+arrow now reaches monitors with tiling off."
        ),
        WhatsNewFeature(
            icon: "square.on.square",
            title: "Float a Whole Workspace",
            description: "Hypr+L floats every window on the workspace where it is, and new windows float too. Press it again to tile them all.",
            tint: .magenta
        ),
        WhatsNewFeature(
            icon: "number.square",
            title: "Hide the Switch HUD",
            description: "Settings → Appearance → Overlays can turn off the workspace number shown when you switch."
        ),
        WhatsNewFeature(
            icon: "macwindow.on.rectangle",
            title: "Floating Window Borders",
            description: "Settings → Appearance → Windows can show or hide the outline on floating windows.",
            tint: .magenta
        ),
    ]
}

extension WhatsNewFeatures {
    /// Turns on Keep floating windows in front. The switch asks macOS for
    /// Screen Recording as it goes on; the row then shows the grant.
    static func keepFloatersInFront(config: UserConfig = .shared,
                                    access: ScreenRecordingAccess = .shared) -> WhatsNewAction {
        WhatsNewAction(
            title: "Turn On",
            doneTitle: "On",
            isDone: { config.keepFloatingWindowsInFront },
            perform: {
                hyprLog(.notice, .lifecycle, "what's new: keep floating windows in front turned on")
                config.keepFloatingWindowsInFront = true
            },
            doneDetail: { AnyView(WhatsNewScreenRecordingStatus(access: access)) })
    }
}

extension WhatsNewFeatures {
    /// Opens Settings → Workspaces at the scratchpads. Done once one exists.
    static func setUpScratchpad(config: UserConfig = .shared,
                                open: @escaping () -> Void = {
                                    SettingsWindow.show(.workspaces, at: .scratchpads)
                                }) -> WhatsNewAction {
        WhatsNewAction(
            title: "Set One Up",
            doneTitle: "Set Up",
            isDone: { !config.scratchpads.isEmpty },
            perform: {
                hyprLog(.notice, .lifecycle, "what's new: opened settings at scratchpads")
                open()
            })
    }
}

extension WhatsNewFeatures {
    /// Turns on Get beta updates. The updater resets its cycle and may
    /// find a beta right away. Off again in Settings → General → Updates.
    static func getBetaUpdates(channel: UpdateChannel = .shared) -> WhatsNewAction {
        WhatsNewAction(
            title: "Turn On",
            doneTitle: "On",
            isDone: { channel.getsBetaUpdates },
            perform: {
                hyprLog(.notice, .lifecycle, "what's new: beta updates turned on")
                channel.getsBetaUpdates = true
            },
            doneDetail: {
                AnyView(Text("Turn them off in Settings → General → Updates.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.hyprTextPrimary.opacity(0.5)))
            })
    }
}

enum WelcomeContent {
    static let productURL = URL(string: "https://hyprmac.app/")!

    static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }
}
