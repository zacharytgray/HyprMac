// The rules behind the Scratchpads cards and the Pin apps picker in the
// Workspaces tab. Both read the same `config.windowRules`, so an app pinned
// in one shows in the other. Pure, so tests can feed lists.

import Foundation

enum ScratchpadSettings {
    /// The apps whose one home is `scratchpad`, in rule order. A hand edit
    /// can hold two rules for one app; the first wins, as everywhere else.
    static func apps(in scratchpad: ScratchpadID, rules: [WindowRule]) -> [String] {
        var seen = Set<String>()
        return rules.compactMap { rule in
            guard seen.insert(rule.bundleID).inserted else { return nil }
            return rule.home == .scratchpad(scratchpad) ? rule.bundleID : nil
        }
    }

    /// The "opens on" choices: main, each custom scratchpad by name, a
    /// divider (nil), then workspaces 1–10.
    static func homeOptions(scratchpads: [ScratchpadDefinition],
                            workspaceNames: [String: String]) -> [(value: Int, label: String)?] {
        var options: [(value: Int, label: String)?] = [(ScratchpadID.main.workspace, "Main scratchpad")]
        options += scratchpads.map { ($0.id, $0.name) }
        options.append(nil)
        options += Constants.workspaceRange.map { ($0, UserConfig.workspaceDisplayName($0, names: workspaceNames)) }
        return options
    }

    /// A home as Settings text reads it: "Workspace 3", "the main
    /// scratchpad", "Terminal".
    static func homeName(_ home: AppHome, scratchpads: [ScratchpadDefinition],
                         workspaceNames: [String: String]) -> String {
        switch home {
        case .workspace(let number):
            return UserConfig.workspaceDisplayName(number, names: workspaceNames)
        case .scratchpad(let id) where id.isMain:
            return "the main scratchpad"
        case .scratchpad(let id):
            return name(of: id.workspace, in: scratchpads)
        }
    }

    /// A custom scratchpad's name, or its default when the list lacks it.
    static func name(of id: Int, in scratchpads: [ScratchpadDefinition]) -> String {
        scratchpads.first { $0.id == id }?.name ?? ScratchpadDefinition.defaultName(for: id)
    }

    /// What adding apps to a card does. Apps with no home are added at once.
    /// Apps already home elsewhere wait for the user: an app has one home,
    /// and a silent move would change a pin behind their back.
    struct AddPlan: Equatable {
        var add: [String] = []
        var move: [Move] = []

        struct Move: Equatable {
            let bundleID: String
            let from: AppHome
        }
    }

    static func planAdding(_ bundleIDs: [String], to target: AppHome, rules: [WindowRule]) -> AddPlan {
        var plan = AddPlan()
        var seen = Set<String>()
        for bundleID in bundleIDs where seen.insert(bundleID).inserted {
            switch WindowRule.home(forBundleID: bundleID, in: rules) {
            case nil: plan.add.append(bundleID)
            case target?: continue
            case let other?: plan.move.append(.init(bundleID: bundleID, from: other))
            }
        }
        return plan
    }

    /// The question before a move: "Slack is pinned to Workspace 3. Move it
    /// to Terminal?" `apps` pairs each app's name with its current home's.
    static func moveQuestion(apps: [(name: String, home: String)], to target: String) -> String {
        guard apps.count > 1 else {
            guard let app = apps.first else { return "" }
            return "\(app.name) is pinned to \(app.home). Move it to \(target)?"
        }
        return "\(listed(apps.map(\.name))) are pinned elsewhere. Move them to \(target)?"
    }

    /// "Slack: Workspace 3" lines under a question about several apps.
    static func moveDetail(apps: [(name: String, home: String)]) -> String? {
        guard apps.count > 1 else { return nil }
        return apps.map { "\($0.name): \($0.home)" }.joined(separator: "\n")
    }

    static func deleteQuestion(name: String) -> String { "Delete \(name)?" }

    /// What else a delete takes with it. nil when it has no apps and no key.
    static func deleteDetail(hasApps: Bool, hasKey: Bool) -> String? {
        switch (hasApps, hasKey) {
        case (true, true):   return "Its windows go back to your workspaces, its apps are unpinned and its key is removed."
        case (true, false):  return "Its windows go back to your workspaces and its apps are unpinned."
        case (false, true):  return "Its key is removed."
        case (false, false): return nil
        }
    }

    /// "Slack and Notes", "Slack, Notes and Mail"
    static func listed(_ names: [String]) -> String {
        guard names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
    }
}
