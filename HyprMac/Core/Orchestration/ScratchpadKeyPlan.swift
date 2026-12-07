// Pure decisions for custom scratchpads: what a scratchpad's key does, where
// Hypr+Shift+S sends the focused window, and which app activations keep a
// layer up. No AppKit state here, so each is a table test.

import Foundation

/// Where one app of a scratchpad stands when its key is pressed.
enum ScratchpadAppState: Equatable {
    /// a window HyprMac tracks that is not hidden, parked ones included
    case onScreen
    case notRunning
    /// Cmd-H
    case appHidden
    /// has windows, every one minimized
    case minimized
    /// running with no usable window: all closed, or none HyprMac tracks
    case windowless

    /// The state from what the caller read. A hidden app counts as hidden
    /// before anything the cache says, since its windows are not usable.
    static func classify(isRunning: Bool, isHidden: Bool, hasTrackedWindow: Bool,
                         minimizedWindowCount: Int) -> ScratchpadAppState {
        guard isRunning else { return .notRunning }
        if isHidden { return .appHidden }
        if hasTrackedWindow { return .onScreen }
        return minimizedWindowCount > 0 ? .minimized : .windowless
    }
}

/// What a custom scratchpad's key does. Each app is left with a window on
/// screen: an app that has none is revived (launched, reopened, unhidden or
/// un-minimized), one window per app.
enum ScratchpadKeyPlan: Equatable {
    /// the layer is up: put it away, launch nothing
    case putAway
    /// the scratchpad has no apps
    case noApps
    /// an app has a window: bring back strays and show now; the rest are
    /// revived and join when their windows arrive
    case summonNow(revive: [String])
    /// nothing to show yet: revive, and show when the first window arrives
    case reviveAndWait(revive: [String])

    static func plan(isUp: Bool, apps: [(bundleID: String, state: ScratchpadAppState)]) -> ScratchpadKeyPlan {
        if isUp { return .putAway }
        guard !apps.isEmpty else { return .noApps }
        let revive = apps.filter { $0.state != .onScreen }.map(\.bundleID)
        return apps.contains { $0.state == .onScreen } ? .summonNow(revive: revive) : .reviveAndWait(revive: revive)
    }
}

/// Hypr+Shift+S. A symmetric toggle: in goes to the app's home
/// scratchpad, or main when it has none; out goes to the workspace under
/// the window.
enum ScratchpadSend: Equatable {
    case enter(ScratchpadID)
    /// to the workspace under the window
    case eject
    /// from the layer that is up to the app's own scratchpad, parked
    case goHome(ScratchpadID)
    /// a parked member: already where it belongs
    case refuse

    enum Location: Equatable {
        case workspace
        case scratchpad(ScratchpadID)
    }

    /// `home` is where the window rules put the window's app.
    static func plan(location: Location, isSummoned: Bool, home: AppHome?) -> ScratchpadSend {
        // only a custom home claims the window. main, a workspace pin and
        // no home all keep today's Shift+S
        let ownHome: ScratchpadID? = {
            guard case .scratchpad(let id)? = home, id.ownsWholeApps else { return nil }
            return id
        }()
        switch location {
        case .workspace:
            return .enter(ownHome ?? .main)
        case .scratchpad(let current):
            guard isSummoned else { return .refuse }
            if case .scratchpad(let home)? = home, home != current { return .goHome(home) }
            return .eject
        }
    }
}

/// Whether an app activation keeps the layer that is up.
enum ScratchpadActivation {
    /// A member's app keeps any layer. A custom scratchpad also keeps its
    /// layer for its other apps, which may still be launching and own no
    /// window in it yet. Main has no app list: anything else dismisses it
    /// past the show grace, as before.
    static func keepsLayer(ownsMember: Bool, bundleID: String?, active: ScratchpadID,
                           activeApps: Set<String>) -> Bool {
        if ownsMember { return true }
        guard active.ownsWholeApps, let bundleID else { return false }
        return activeApps.contains(bundleID)
    }
}

/// Whether a mouse-down can dismiss the layer that is up.
enum ScratchpadPress {
    /// A press from before the show never puts the layer away. While the
    /// main thread is stuck in a slow AX walk, the Dock click that brought
    /// the layer up reaches the mouse-down monitor after the activation it
    /// caused. Both times are seconds since boot, the clock NSEvent
    /// timestamps use. A posted event with no time is taken as new.
    static func predatesShow(pressedAt: TimeInterval, shownAt: TimeInterval) -> Bool {
        pressedAt > 0 && pressedAt < shownAt
    }
}
