// What the workspace icon picker finds: symbols, apps and emoji in one
// search, cut down to some of them only when asked.

import AppKit

struct WorkspaceIconSearch: Equatable {
    enum Kind: String, CaseIterable {
        case symbols = "Symbols", apps = "Apps", emoji = "Emoji"
    }

    var query = ""
    /// The kinds to search. Empty is all of them.
    private(set) var filter: Set<Kind> = []

    init(query: String = "", filter: Set<Kind> = []) {
        self.query = query
        self.filter = filter.count == Kind.allCases.count ? [] : filter
    }

    func includes(_ kind: Kind) -> Bool { filter.isEmpty || filter.contains(kind) }

    /// Picking every kind is the same as picking none: everything.
    mutating func toggle(_ kind: Kind) {
        filter.formSymmetricDifference([kind])
        if filter.count == Kind.allCases.count { filter = [] }
    }

    mutating func searchEverything() { filter = [] }

    var symbols: [String] { includes(.symbols) ? WorkspaceSymbols.matches(query) : [] }
    var emoji: [WorkspaceEmoji] { includes(.emoji) ? WorkspaceEmoji.matches(query) : [] }
    func apps(in all: [InstalledApp]) -> [InstalledApp] {
        includes(.apps) ? InstalledApp.matches(all, query: query) : []
    }
}

/// The emoji of one character that this Mac can draw, with their Unicode
/// names. Flags and skin tones are several characters: those are pasted or
/// come from the system's emoji viewer.
struct WorkspaceEmoji: Equatable, Identifiable {
    let emoji: String
    let name: String
    var id: String { emoji }

    static let all: [WorkspaceEmoji] = {
        let font = CTFontCreateWithName("AppleColorEmoji" as CFString, 16, nil)
        return (0x203C...0x1FAFF).compactMap { value in
            guard let scalar = Unicode.Scalar(UInt32(value)) else { return nil }
            let properties = scalar.properties
            guard properties.isEmoji, !properties.isEmojiModifier,
                  !(0x1F1E6...0x1F1FF).contains(value), let name = properties.name else { return nil }
            let units = Array(String(scalar).utf16)
            var glyphs = [CGGlyph](repeating: 0, count: units.count)
            guard CTFontGetGlyphsForCharacters(font, units, &glyphs, units.count) else { return nil }
            return WorkspaceEmoji(emoji: properties.isEmojiPresentation ? String(scalar) : "\(scalar)\u{FE0F}",
                                  name: name.lowercased())
        }
        // the arrows and signs at the low end go last
        .sorted { ($0.emoji.unicodeScalars.first!.value >= 0x1F300 ? 0 : 1)
            < ($1.emoji.unicodeScalars.first!.value >= 0x1F300 ? 0 : 1) }
    }()

    /// Every word of `query` begins a word of the name.
    static func matches(_ query: String) -> [WorkspaceEmoji] {
        let words = query.lowercased().split(separator: " ")
        guard !words.isEmpty else { return all }
        return all.filter { emoji in
            let named = emoji.name.split { $0 == " " || $0 == "-" }
            return words.allSatisfy { word in named.contains { $0.hasPrefix(word) } }
        }
    }
}
