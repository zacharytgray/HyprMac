// A custom scratchpad in config.json. It is three facts, each kept in the
// list that already owns that kind of fact:
//
// - that it exists, and its name: `config.scratchpads` (this type)
// - its apps: `config.windowRules`, a rule whose workspace is its ID
// - its key: `config.keybinds`, a `toggleCustomScratchpad(id)` bind
//
// Main (Hypr+S) is not listed here. It always exists.

import Foundation

/// One custom scratchpad. Array order is display order.
struct ScratchpadDefinition: Codable, Equatable, Identifiable {
    /// `ScratchpadID.workspace`, 101 and up
    let id: Int
    var name: String

    /// What an empty name saves as.
    static let blankName = "Scratchpad"

    /// The name a new scratchpad gets, and the one `reconcile` rebuilds for
    /// an ID whose definition an older build dropped.
    static func defaultName(for id: Int) -> String {
        "Scratchpad \(id - ScratchpadID.firstCustom + 1)"
    }

    /// The name as saved: trimmed, and never empty.
    static func savedName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? blankName : trimmed
    }
}

/// Pure rules over the three lists. No state, so tests and every load share them.
enum ScratchpadConfig {
    /// The custom IDs the rules and keybinds name, in order.
    static func referencedIDs(rules: [WindowRule], keybinds: [Keybind]) -> [Int] {
        var ids = Set(rules.map(\.workspace).filter { $0 >= ScratchpadID.firstCustom })
        for bind in keybinds {
            if case .toggleCustomScratchpad(let id) = bind.action { ids.insert(id) }
        }
        return ids.sorted()
    }

    /// Every custom ID a rule or keybind names gets a definition. An older
    /// build drops `scratchpads` on save but keeps the rules, so its apps
    /// come back here as "Scratchpad N" with no key. Run on every load.
    /// Nothing points at a scratchpad that does not exist after it.
    static func reconcile(definitions: [ScratchpadDefinition], rules: [WindowRule],
                          keybinds: [Keybind]) -> [ScratchpadDefinition] {
        let known = Set(definitions.map(\.id))
        let missing = referencedIDs(rules: rules, keybinds: keybinds).filter { !known.contains($0) }
        guard !missing.isEmpty else { return definitions }
        hyprLog(.notice, .config, "rebuilt scratchpads with no definition: \(missing)")
        return definitions + missing.map { ScratchpadDefinition(id: $0, name: ScratchpadDefinition.defaultName(for: $0)) }
    }

    /// The ID a new scratchpad gets: one past every custom ID in use, so an
    /// ID a rule or keybind still names is never reused.
    static func nextID(definitions: [ScratchpadDefinition], rules: [WindowRule],
                       keybinds: [Keybind]) -> Int {
        let used = definitions.map(\.id) + referencedIDs(rules: rules, keybinds: keybinds)
        return max(ScratchpadID.firstCustom - 1, used.max() ?? 0) + 1
    }

    /// Whether `bind` is the key of a custom scratchpad.
    static func isScratchpadKey(_ bind: Keybind) -> Bool {
        if case .toggleCustomScratchpad = bind.action { return true }
        return false
    }
}
