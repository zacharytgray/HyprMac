// Per-app window rules. A rule pins an app to its home, a workspace or a
// scratchpad: every new window of that app opens there, and Retile All moves
// the app's open windows back.

import Foundation

/// One app-to-workspace pin, keyed by bundle id. Settings keeps one rule per
/// app; a hand-edited config with two resolves to the first.
struct WindowRule: Codable, Equatable, Identifiable {
    var id: String { bundleID }

    let bundleID: String
    /// 1–10, or a scratchpad's number (`ScratchpadID.workspace`)
    var workspace: Int
}

/// Where an app lives: a workspace or a scratchpad. An app has at most one
/// rule, so at most one home.
enum AppHome: Equatable {
    case workspace(Int)
    case scratchpad(ScratchpadID)
}

extension WindowRule {
    /// 1–10 is a workspace, a scratchpad's number is that scratchpad, and
    /// anything else (a hand-edit) is no home. Builds before scratchpad pins
    /// read a scratchpad's number as a workspace outside 1–10, which pins
    /// nothing.
    var home: AppHome? {
        if Constants.workspaceRange.contains(workspace) { return .workspace(workspace) }
        return ScratchpadID(workspace: workspace).map(AppHome.scratchpad)
    }

    /// The home the rules give this app, nil when none does.
    static func home(forBundleID bundleID: String?, in rules: [WindowRule]) -> AppHome? {
        guard let bundleID else { return nil }
        return rules.first(where: { $0.bundleID == bundleID })?.home
    }

    /// Workspace the rules pin this app to, or nil when none does. A rule
    /// naming a workspace outside 1–10 (a hand-edit) pins nothing.
    static func pinnedWorkspace(forBundleID bundleID: String?, in rules: [WindowRule]) -> Int? {
        guard case .workspace(let workspace) = home(forBundleID: bundleID, in: rules) else { return nil }
        return workspace
    }

    /// New workspace-1 rules for the apps picked in Settings. Apps that already
    /// have a rule, or appear twice in the pick, get one rule at most.
    static func newRules(forBundleIDs bundleIDs: [String], existing rules: [WindowRule]) -> [WindowRule] {
        var seen = Set(rules.map(\.bundleID))
        return bundleIDs.filter { seen.insert($0).inserted }
            .map { WindowRule(bundleID: $0, workspace: 1) }
    }
}
