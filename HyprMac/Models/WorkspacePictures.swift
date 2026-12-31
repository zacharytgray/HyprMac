// Pictures picked as workspace icons. Each is copied into HyprMac's folder
// as a small PNG, so the original can move or go.

import AppKit
import CryptoKit

/// What the menu bar shows for a workspace that has an icon.
enum MenuBarIconMode: String, Codable, CaseIterable {
    case icon, iconAndNumber, number

    var displayName: String {
        switch self {
        case .icon: return "Icon"
        case .iconAndNumber: return "Both"
        case .number: return "Number"
        }
    }
}

enum WorkspacePictures {
    enum ImportError: LocalizedError {
        case tooLarge, unreadable, notSaved

        var errorDescription: String? {
            switch self {
            case .tooLarge: return "That file is over 20 MB. Pick a smaller one."
            case .unreadable: return "HyprMac can't read a picture from that file."
            case .notSaved: return "The picture couldn't be saved."
            }
        }
    }

    /// Per Mac: only config.json syncs over iCloud.
    static let directory = ConfigStore.configDir.appendingPathComponent("workspace-icons", isDirectory: true)
    static let pixels = 256
    static let maximumBytes = 20_000_000
    private static let glyphPrefix = "glyph-"
    private static let picturePrefix = "picture-"

    /// Only names `add` makes, so a hand edit can't point outside the folder.
    static func isFileName(_ name: String) -> Bool {
        guard name.hasSuffix(".png"),
              let prefix = [glyphPrefix, picturePrefix].first(where: name.hasPrefix) else { return false }
        let digest = name.dropFirst(prefix.count).dropLast(4)
        return digest.count == 32 && digest.allSatisfy { "0123456789abcdef".contains($0) }
    }

    /// A black or white drawing, which would vanish on a background of its
    /// own shade. It takes the text's color instead, like a symbol.
    static func isGlyph(_ name: String) -> Bool { name.hasPrefix(glyphPrefix) }

    /// Copies the picture at `url` and returns its file name. The name comes
    /// from the contents, so the same picture is kept once.
    static func add(_ url: URL, to directory: URL = directory) throws -> String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size <= maximumBytes else { throw ImportError.tooLarge }
        guard let image = NSImage(contentsOf: url), let bitmap = square(image),
              let isGlyph = isSingleShade(bitmap),
              let png = bitmap.representation(using: .png, properties: [:]) else { throw ImportError.unreadable }
        let digest = SHA256.hash(data: png).prefix(16).map { String(format: "%02x", $0) }.joined()
        let name = (isGlyph ? glyphPrefix : picturePrefix) + digest + ".png"
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try png.write(to: directory.appendingPathComponent(name), options: .atomic)
        } catch {
            hyprLog(.warning, .config, "workspace picture not saved: \(error)")
            throw ImportError.notSaved
        }
        return name
    }

    // the whole picture, centered in a clear square
    private static func square(_ image: NSImage) -> NSBitmapImageRep? {
        guard image.size.width > 0, image.size.height > 0,
              let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        let side = CGFloat(pixels)
        let scale = side / max(image.size.width, image.size.height)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        image.draw(in: NSRect(x: (side - size.width) / 2, y: (side - size.height) / 2,
                              width: size.width, height: size.height))
        return bitmap
    }

    // nil when nothing is drawn. a picture with no clear part is a photo or a
    // tile, not a drawing, whatever its shade
    private static func isSingleShade(_ bitmap: NSBitmapImageRep) -> Bool? {
        guard let data = bitmap.bitmapData else { return nil }
        var solid = 0, clear = 0
        var dark = true, light = true
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                let pixel = data + y * bitmap.bytesPerRow + x * 4
                let alpha = Int(pixel[3])
                if alpha < 16 { clear += 1; continue }
                solid += 1
                // stored premultiplied. faint edge pixels round too coarsely to judge
                guard alpha > 128 else { continue }
                let channels = (0..<3).map { Int(pixel[$0]) * 255 / alpha }
                if channels.max()! > 60 { dark = false }
                if channels.min()! < 235 { light = false }
            }
        }
        guard solid > 0 else { return nil }
        return (dark || light) && clear > 0
    }
}
