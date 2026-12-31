// Turns an icon with its own colors into a plain shape for the menu bar,
// where macOS picks the color: white on a dark bar, black on a light one.

import AppKit

enum WorkspaceIconGlyph {
    private static let pixels = 256

    /// A template image cut to what is drawn. An app icon's tile is dropped
    /// and what stands out from it is kept. Anything else keeps its outline,
    /// its darker parts fainter. nil when nothing is drawn.
    static func make(from image: NSImage) -> NSImage? {
        guard let source = Pixels(image, side: pixels), let box = source.box(above: 0.5) else { return nil }
        let isTile = source.fillsTile(box)
        var shape = isTile ? tileShape(source, box) : nil
        // too little or nearly all of the tile stands out: no shape to show
        if let found = shape, !(0.005...0.9).contains(found.reduce(0, +) / Double(box.width * box.height)) { shape = nil }
        return template(shape ?? shadedShape(source))
    }

    private static func smooth(_ value: Double, _ low: Double, _ high: Double) -> Double {
        let t = min(max((value - low) / (high - low), 0), 1)
        return t * t * (3 - 2 * t)
    }

    // the tile's color is read in each row near both edges, so one that
    // changes from top to bottom is still background
    private static func tileShape(_ source: Pixels, _ box: Box) -> [Double] {
        let side = source.side
        var distance = [Double](repeating: 0, count: side * side)
        let inset = max(box.width / 12, 2)
        let topInset = box.height / 5
        for y in box.minY...box.maxY {
            // the corners are round, so the end rows take the color of a row further in
            let row = min(max(y, box.minY + topInset), box.maxY - topInset)
            let left = source.color(box.minX + inset, row), right = source.color(box.maxX - inset, row)
            for x in box.minX...box.maxX where source.alpha[y * side + x] > 0.5 {
                let t = Double(x - box.minX) / Double(max(box.width - 1, 1))
                let color = source.color(x, y)
                let gap = (0..<3).map { color[$0] - (left[$0] * (1 - t) + right[$0] * t) }
                distance[y * side + x] = sqrt(gap.map { $0 * $0 }.reduce(0, +) / 3)
            }
        }
        // the tile's rim has a highlight or a line of its own, round corners included
        let rim = max(box.width / 14, 2)
        func isInside(_ x: Int, _ y: Int) -> Bool {
            (0..<side).contains(x) && (0..<side).contains(y) && source.alpha[y * side + x] > 0.5
        }
        for y in 0..<side {
            for x in 0..<side where distance[y * side + x] > 0 {
                let isRim = [-rim, 0, rim].contains { dy in
                    [-rim, 0, rim].contains { dx in !isInside(x + dx, y + dy) }
                }
                if isRim { distance[y * side + x] = 0 }
            }
        }
        let strong = distance.filter { $0 > 0.08 }.sorted()
        guard !strong.isEmpty else { return distance }
        let top = strong[Int(Double(strong.count - 1) * 0.9)]
        return distance.map { smooth($0, top * 0.2, top * 0.65) }
    }

    private static func shadedShape(_ source: Pixels) -> [Double] {
        let count = source.side * source.side
        let light = (0..<count).map { i in
            0.299 * source.rgb[i * 3] + 0.587 * source.rgb[i * 3 + 1] + 0.114 * source.rgb[i * 3 + 2]
        }
        let solid = (0..<count).filter { source.alpha[$0] > 0.5 }.map { light[$0] }.sorted()
        guard !solid.isEmpty else { return source.alpha }
        let low = solid[solid.count / 20], high = solid[solid.count * 19 / 20]
        // one shade all over is one solid shape
        guard high - low > 0.15 else { return source.alpha }
        return (0..<count).map { i in
            source.alpha[i] * (0.3 + 0.7 * min(max((light[i] - low) / (high - low), 0), 1))
        }
    }

    private static func template(_ shape: [Double]) -> NSImage? {
        let side = pixels
        guard let box = Box(side: side, where: { shape[$0] > 0.1 }),
              let bitmap = Pixels.bitmap(width: box.width, height: box.height), let data = bitmap.bitmapData else { return nil }
        for y in 0..<box.height {
            for x in 0..<box.width {
                let pixel = data + y * bitmap.bytesPerRow + x * 4
                pixel[0] = 0; pixel[1] = 0; pixel[2] = 0
                pixel[3] = UInt8((min(max(shape[(y + box.minY) * side + x + box.minX], 0), 1) * 255).rounded())
            }
        }
        let image = NSImage(size: NSSize(width: box.width, height: box.height))
        image.addRepresentation(bitmap)
        image.isTemplate = true
        return image
    }

    private struct Box {
        var minX: Int, minY: Int, maxX: Int, maxY: Int
        var width: Int { maxX - minX + 1 }
        var height: Int { maxY - minY + 1 }

        init?(side: Int, where isDrawn: (Int) -> Bool) {
            var box = (side, side, -1, -1)
            for y in 0..<side {
                for x in 0..<side where isDrawn(y * side + x) {
                    box = (min(box.0, x), min(box.1, y), max(box.2, x), max(box.3, y))
                }
            }
            guard box.2 >= 0 else { return nil }
            (minX, minY, maxX, maxY) = box
        }
    }

    /// The image in a clear square, top row first, colors not premultiplied.
    private struct Pixels {
        let side: Int
        var rgb: [Double], alpha: [Double]

        static func bitmap(width: Int, height: Int) -> NSBitmapImageRep? {
            NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        }

        init?(_ image: NSImage, side: Int) {
            guard image.size.width > 0, image.size.height > 0, let bitmap = Self.bitmap(width: side, height: side),
                  let context = NSGraphicsContext(bitmapImageRep: bitmap), let data = bitmap.bitmapData else { return nil }
            let scale = CGFloat(side) / max(image.size.width, image.size.height)
            let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            context.imageInterpolation = .high
            image.draw(in: NSRect(x: (CGFloat(side) - size.width) / 2, y: (CGFloat(side) - size.height) / 2,
                                  width: size.width, height: size.height))
            context.flushGraphics()
            NSGraphicsContext.restoreGraphicsState()
            self.side = side
            rgb = [Double](repeating: 0, count: side * side * 3)
            alpha = [Double](repeating: 0, count: side * side)
            for y in 0..<side {
                for x in 0..<side {
                    let pixel = data + y * bitmap.bytesPerRow + x * 4, i = y * side + x
                    guard pixel[3] > 0 else { continue }
                    alpha[i] = Double(pixel[3]) / 255
                    for c in 0..<3 { rgb[i * 3 + c] = min(Double(pixel[c]) / Double(pixel[3]), 1) }
                }
            }
        }

        func color(_ x: Int, _ y: Int) -> [Double] {
            let i = (y * side + x) * 3
            return [rgb[i], rgb[i + 1], rgb[i + 2]]
        }

        func box(above limit: Double) -> Box? { Box(side: side) { alpha[$0] > limit } }

        /// About square, and full but for round corners. A circle is not.
        func fillsTile(_ box: Box) -> Bool {
            guard abs(box.width - box.height) <= box.width / 12 else { return false }
            let filled = alpha.filter { $0 > 0.5 }.count
            return Double(filled) / Double(box.width * box.height) > 0.88
        }
    }
}
