// The small images the menu bar draws for icons that aren't symbols. An app's
// icon can take 100 ms to decode and convert, and the label redraws on every
// focus change, so each is made once, off the main thread, and kept.

import AppKit

/// Main thread only, but for `make`.
final class WorkspaceIconImages {
    static let shared = WorkspaceIconImages()

    struct Key: Hashable {
        let icon: WorkspaceIcon
        let inBarColor: Bool
    }

    struct Entry {
        let image: NSImage
        /// drawn in the text's color
        let isSingleColor: Bool
    }

    // nil for one that can't be drawn. not an NSCache: that may drop what is
    // still in use. a user has ten icons and a few dozen apps at most
    private var entries: [Key: Entry?] = [:]
    private var pending: Set<Key> = []
    private let work: (@escaping () -> Void) -> Void
    private let make: (Key) -> Entry?

    init(work: @escaping (@escaping () -> Void) -> Void = { block in
            DispatchQueue.global(qos: .userInitiated).async(execute: block)
         },
         make: @escaping (Key) -> Entry? = WorkspaceIconImages.make) {
        self.work = work
        self.make = make
    }

    /// The image, made now if it has to be.
    func entry(_ icon: WorkspaceIcon, inBarColor: Bool) -> Entry? {
        let key = Key(icon: icon, inBarColor: inBarColor)
        if let kept = entries[key] { return kept }
        let entry = make(key)
        entries[key] = .some(entry)
        return entry
    }

    /// The icons that can be drawn at once. The rest are made in the
    /// background, and `onReady` runs on the main thread when they are.
    func ready(_ icons: Set<WorkspaceIcon>, inBarColor: Bool, onReady: @escaping () -> Void) -> Set<WorkspaceIcon> {
        let missing = icons.map { Key(icon: $0, inBarColor: inBarColor) }.filter {
            if case .symbol = $0.icon { return false }
            return entries[$0] == nil
        }
        let new = missing.filter { pending.insert($0).inserted }
        if !new.isEmpty {
            let make = make
            work { [weak self] in
                let start = ProcessInfo.processInfo.systemUptime
                let made = new.map { ($0, make($0)) }
                let took = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
                hyprLog(.debug, .lifecycle, "menu bar icons: \(made.count) prepared in \(took)ms")
                DispatchQueue.main.async {
                    guard let self else { return }
                    for (key, entry) in made {
                        self.entries[key] = .some(entry)
                        self.pending.remove(key)
                    }
                    onReady()
                }
            }
        }
        return icons.subtracting(missing.map(\.icon))
    }

    /// nil for a symbol, which AppKit draws, and for one this Mac can't draw.
    static func make(_ key: Key) -> Entry? {
        guard let source = source(of: key.icon) else { return nil }
        if key.icon.isSingleColor { return flat(source).map { Entry(image: $0, isSingleColor: true) } }
        if key.inBarColor, let glyph = WorkspaceIconGlyph.make(from: source) {
            return Entry(image: glyph, isSingleColor: true)
        }
        return flat(source).map { Entry(image: $0, isSingleColor: false) }
    }

    private static func source(of icon: WorkspaceIcon) -> NSImage? {
        guard case .emoji(let emoji) = icon else { return icon.picture }
        let text = NSAttributedString(string: emoji, attributes: [.font: NSFont.systemFont(ofSize: 100)])
        return NSImage(size: text.size(), flipped: false) { text.draw(in: $0); return true }
    }

    // one bitmap, enough for the largest menu bar icon at 2x. an app's icon
    // holds many sizes and decodes them again for each new use
    private static func flat(_ image: NSImage) -> NSImage? {
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let scale = 64 / max(image.size.width, image.size.height)
        let size = NSSize(width: max((image.size.width * scale).rounded(), 1),
                          height: max((image.size.height * scale).rounded(), 1))
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        image.draw(in: NSRect(origin: .zero, size: size))
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        let flat = NSImage(size: size)
        flat.addRepresentation(bitmap)
        return flat
    }
}
