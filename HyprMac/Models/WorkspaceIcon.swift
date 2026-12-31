// The optional icon of a workspace: an emoji, an SF Symbol, an installed
// app's icon or a picture. config.json keeps it as one string: the emoji
// itself, or "symbol:", "app:" or "image:" and a name.

import AppKit

enum WorkspaceIcon: Equatable, Hashable {
    case emoji(String)
    case symbol(String)
    /// an app's icon, by bundle ID
    case app(String)
    /// a picture's file name in `WorkspacePictures.directory`
    case image(String)

    private static let symbolPrefix = "symbol:"
    private static let appPrefix = "app:"
    private static let imagePrefix = "image:"

    /// nil for anything that is no icon.
    init?(saved: String) {
        if saved.hasPrefix(Self.symbolPrefix) {
            let name = String(saved.dropFirst(Self.symbolPrefix.count))
            guard Self.isSymbolName(name) else { return nil }
            self = .symbol(name)
        } else if saved.hasPrefix(Self.appPrefix) {
            let bundleID = String(saved.dropFirst(Self.appPrefix.count))
            guard Self.isBundleID(bundleID) else { return nil }
            self = .app(bundleID)
        } else if saved.hasPrefix(Self.imagePrefix) {
            let name = String(saved.dropFirst(Self.imagePrefix.count))
            guard WorkspacePictures.isFileName(name) else { return nil }
            self = .image(name)
        } else {
            guard saved.count == 1, let character = saved.first, Self.isEmoji(character) else { return nil }
            self = .emoji(saved)
        }
    }

    var saved: String {
        switch self {
        case .emoji(let emoji): return emoji
        case .symbol(let name): return Self.symbolPrefix + name
        case .app(let bundleID): return Self.appPrefix + bundleID
        case .image(let name): return Self.imagePrefix + name
        }
    }

    /// A synced config can name a symbol, an app or a picture this Mac doesn't
    /// have. It stays saved, and nothing is drawn for it.
    var isAvailable: Bool {
        switch self {
        case .emoji: return true
        case .symbol(let name): return Self.symbolExists(name)
        case .app, .image: return picture != nil
        }
    }

    /// Drawn in the text's color. The rest keep their own colors.
    var isSingleColor: Bool {
        switch self {
        case .symbol: return true
        case .image(let name): return WorkspacePictures.isGlyph(name)
        case .emoji, .app: return false
        }
    }

    // kept for the run: the menu bar draws them on every update
    private static let pictures = NSCache<NSString, NSImage>()

    /// The app's icon or the picture. nil for the other kinds, and for one
    /// this Mac doesn't have.
    var picture: NSImage? {
        if let kept = Self.pictures.object(forKey: saved as NSString) { return kept }
        let image: NSImage?
        switch self {
        case .emoji, .symbol:
            return nil
        case .app(let bundleID):
            image = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
                .map { NSWorkspace.shared.icon(forFile: $0.path) }
        case .image(let name):
            image = NSImage(contentsOf: WorkspacePictures.directory.appendingPathComponent(name))
            image?.isTemplate = isSingleColor
        }
        if let image { Self.pictures.setObject(image, forKey: saved as NSString) }
        return image
    }

    private static let glyphs = NSCache<NSString, NSImage>()

    /// An icon with its own colors as a plain shape to draw in one color.
    /// nil for a single-color one, and for one this Mac can't draw.
    var glyph: NSImage? {
        guard !isSingleColor else { return nil }
        if let kept = Self.glyphs.object(forKey: saved as NSString) { return kept }
        let source: NSImage?
        if case .emoji(let emoji) = self {
            let text = NSAttributedString(string: emoji, attributes: [.font: NSFont.systemFont(ofSize: 100)])
            source = NSImage(size: text.size(), flipped: false) { text.draw(in: $0); return true }
        } else {
            source = picture
        }
        guard let glyph = source.flatMap(WorkspaceIconGlyph.make(from:)) else { return nil }
        Self.glyphs.setObject(glyph, forKey: saved as NSString)
        return glyph
    }

    /// What to draw for `workspace`: nil with icons off, none set, or one this
    /// Mac can't draw.
    static func shown(for workspace: Int, icons: [String: String], enabled: Bool) -> WorkspaceIcon? {
        guard enabled, let icon = icons[String(workspace)].flatMap(WorkspaceIcon.init(saved:)),
              icon.isAvailable else { return nil }
        return icon
    }

    static func symbolExists(_ name: String) -> Bool {
        isSymbolName(name) && NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
    }

    /// The last emoji in typed or pasted text, so a second one replaces the first.
    static func lastEmoji(in text: String) -> String? {
        text.last(where: isEmoji).map(String.init)
    }

    private static func isBundleID(_ id: String) -> Bool {
        !id.isEmpty && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) }
    }

    private static func isSymbolName(_ name: String) -> Bool {
        !name.isEmpty && name.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == ".") }
    }

    // digits, # and * count as emoji to Unicode. they are drawn as one only
    // with the emoji variation selector after them, as is an old symbol like ❤
    private static func isEmoji(_ character: Character) -> Bool {
        let scalars = character.unicodeScalars
        guard let first = scalars.first, first.properties.isEmoji else { return false }
        return first.properties.isEmojiPresentation || scalars.contains { $0.value == 0xFE0F }
    }
}

/// The symbols the icon picker lists. All are in macOS 13.
enum WorkspaceSymbols {
    static let all: [(name: String, keywords: String)] = [
        ("globe", "web browser internet"), ("safari", "web browser compass"),
        ("envelope", "mail email"), ("message", "chat text bubble"),
        ("bubble.left.and.bubble.right", "chat talk conversation"), ("phone", "call"),
        ("video", "call meeting camera"), ("calendar", "date schedule meeting"),
        ("checklist", "todo tasks list"), ("note.text", "notes"),
        ("doc.text", "document writing file"), ("folder", "files finder"),
        ("terminal", "shell console code"), ("chevron.left.forwardslash.chevron.right", "code programming development"),
        ("hammer", "build tools"), ("wrench.and.screwdriver", "tools repair settings"),
        ("gearshape", "settings system"), ("ladybug", "bug debug test"),
        ("cpu", "computer chip ai"), ("server.rack", "server hosting"),
        ("network", "internet connection"), ("cloud", "weather online storage"),
        ("lock", "security private"), ("key", "password security"),
        ("book", "reading"), ("books.vertical", "library reading reference"),
        ("graduationcap", "school study learning"), ("pencil", "write edit"),
        ("paintbrush", "design art"), ("paintpalette", "design art color"),
        ("photo", "picture image"), ("camera", "photo picture"),
        ("film", "movie video"), ("music.note", "audio song"),
        ("headphones", "music audio"), ("mic", "record audio podcast"),
        ("gamecontroller", "games play"), ("tv", "video watch"),
        ("display", "monitor screen"), ("laptopcomputer", "computer mac"),
        ("briefcase", "work office job"), ("building.2", "office company work"),
        ("house", "home personal"), ("person", "personal user"),
        ("person.2", "team people social"), ("cart", "shopping store"),
        ("creditcard", "money payment bank"), ("dollarsign.circle", "money finance"),
        ("chart.bar", "data analytics report"), ("chart.line.uptrend.xyaxis", "data stocks finance"),
        ("tablecells", "spreadsheet excel numbers"), ("newspaper", "news reading"),
        ("map", "travel location"), ("airplane", "travel flight"),
        ("heart", "favorite health"), ("star", "favorite"),
        ("flag", "important"), ("bookmark", "saved reading"),
        ("tag", "label"), ("bell", "alert notification"),
        ("clock", "time"), ("lightbulb", "idea"),
        ("bolt", "power fast energy"), ("flame", "fire hot"),
        ("leaf", "nature plant"), ("cup.and.saucer", "coffee tea break"),
        ("moon", "night"), ("sun.max", "day light"),
        ("sparkles", "ai magic new"), ("puzzlepiece", "extension plugin game"),
        ("shippingbox", "package box delivery"), ("magnifyingglass", "search research"),
    ]

    /// The list cut to `query`. A full symbol name that isn't listed comes
    /// first, so any symbol on this Mac can be picked.
    static func matches(_ query: String) -> [String] {
        let words = query.lowercased().split(separator: " ")
        guard !words.isEmpty else { return all.map(\.name) }
        let listed = all.filter { symbol in
            words.allSatisfy { symbol.name.contains($0) || symbol.keywords.contains($0) }
        }.map(\.name)
        let typed = query.lowercased().trimmingCharacters(in: .whitespaces)
        guard !listed.contains(typed), WorkspaceIcon.symbolExists(typed) else { return listed }
        return [typed] + listed
    }
}
