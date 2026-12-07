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
            icon: "tray.2",
            title: "Custom Scratchpads",
            description: "Give an app its own scratchpad and key. The key opens the app and shows or hides its windows. Key recorders now say what holds a taken key.",
            tint: .magenta,
            action: setUpScratchpad()
        ),
        WhatsNewFeature(
            icon: "hand.draw",
            title: "Trackpad Swipe",
            description: "Swipe three fingers sideways on the trackpad. A quick flick switches workspaces, and a slower swipe opens the overview to pick one. Settings → Mouse turns it off, flips the direction, and flags macOS gestures that clash.",
            credit: "gtkatakura"
        ),
        WhatsNewFeature(
            icon: "testtube.2",
            title: "Experimental Switches",
            description: "Two changes to try: focus returns to the window you left on a workspace, and Hypr+Shift+arrow swaps across monitors. On in betas.",
            credit: "nasrullo-m and gtkatakura",
            action: openExperimental()
        ),
        WhatsNewFeature(
            icon: "arrow.clockwise",
            title: "Focus Next and Previous",
            description: "Hypr+] and Hypr+[ move focus clockwise or back through the tiles on a workspace. A default key you delete now stays deleted, and Restore Default Keys in Settings → Keys brings it back."
        ),
        WhatsNewFeature(
            icon: "menubar.rectangle",
            title: "Menu Bar Numbers",
            description: "The Full style shows plain numbers, and an S in a square marks the scratchpad. Floating windows have no marks. Window rules moved to Hypr+I.",
            credit: "nasrullo-m"
        ),
        WhatsNewFeature(
            icon: "wrench.and.screwdriver",
            title: "Fixes",
            description: "The color swatches open the color picker again, broken since 0.28.0. The Hypr corner brackets leave the old window at once. A launching app no longer freezes HyprMac. Open and Save panels float where the app puts them, so the tiles stay put. Dialogs, alerts, palettes and About This Mac float in front of the tiles too.",
            credit: "Amin-El-Sayed"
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
    /// Opens Settings → Advanced at the Experimental card. Never done: the
    /// switches are on in betas already, so the button only shows them.
    static func openExperimental(open: @escaping () -> Void = {
                                     SettingsWindow.show(.advanced, at: .experimental)
                                 }) -> WhatsNewAction {
        WhatsNewAction(
            title: "Show Switches",
            doneTitle: "Shown",
            isDone: { false },
            perform: {
                hyprLog(.notice, .lifecycle, "what's new: opened settings at experimental")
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
