// The line between two sides of a split, for a drag that moves the split
// itself rather than one window's edge.

import Cocoa

struct TiledDivider: Equatable {
    let workspace: Int
    /// `.horizontal` splits put their sides left and right, so the line moves in x
    let axis: SplitDirection
    /// the gap between the sides, global CG
    let gapRect: CGRect
    /// the whole split, both sides and the gap
    let extent: CGRect
    /// a tile on the near (left or top) side whose edge is this line. the
    /// drop is written as that tile's resize
    let leafID: CGWindowID
    let memberIDs: Set<CGWindowID>
    /// where the line may stand, by the minimums known now. always holds
    /// `position`
    let range: ClosedRange<CGFloat>

    var position: CGFloat { axis == .horizontal ? gapRect.midX : gapRect.midY }
    /// where both sides are the same size
    var middle: CGFloat { axis == .horizontal ? extent.midX : extent.midY }
    var gap: CGFloat { axis == .horizontal ? gapRect.width : gapRect.height }

    func along(_ point: CGPoint) -> CGFloat { axis == .horizontal ? point.x : point.y }

    func clamped(_ position: CGFloat) -> CGFloat { min(max(position, range.lowerBound), range.upperBound) }

    /// The gap plus `reach` over each side.
    func grabRect(reach: CGFloat) -> CGRect {
        axis == .horizontal ? gapRect.insetBy(dx: -reach, dy: 0) : gapRect.insetBy(dx: 0, dy: -reach)
    }

    /// Both sides with the line at `position`.
    func sides(at position: CGFloat) -> (near: CGRect, far: CGRect) {
        let half = gap / 2
        var near = extent, far = extent
        switch axis {
        case .horizontal:
            near.size.width = position - half - extent.minX
            far.origin.x = position + half
            far.size.width = extent.maxX - far.minX
        case .vertical:
            near.size.height = position - half - extent.minY
            far.origin.y = position + half
            far.size.height = extent.maxY - far.minY
        }
        return (near, far)
    }

    /// `frame` with the edge that is this line moved to `position`.
    func resized(_ frame: CGRect, to position: CGFloat) -> CGRect {
        var frame = frame
        switch axis {
        case .horizontal: frame.size.width = position - gap / 2 - frame.minX
        case .vertical: frame.size.height = position - gap / 2 - frame.minY
        }
        return frame
    }
}

extension BSPTree {
    /// Every split's line, outermost first.
    func dividers(workspace: Int, in rect: CGRect, gap: CGFloat, padding: CGFloat,
                  minimumSize: (HyprWindow) -> CGSize) -> [TiledDivider] {
        let half = gap / 2

        /// the shortest `node` can be along `axis` with its own splits' ratios kept
        func shortest(_ node: BSPNode, _ rect: CGRect, _ axis: SplitDirection) -> CGFloat {
            guard let left = node.left, let right = node.right else {
                guard let window = node.window else { return 0 }
                let size = minimumSize(window)
                return axis == .horizontal ? size.width : size.height
            }
            let direction = node.direction(for: rect)
            let (nearRect, farRect) = cut(rect, node.splitRatio, direction)
            let near = shortest(left, nearRect, axis), far = shortest(right, farRect, axis)
            guard direction == axis else { return max(near, far) }
            return max((near + half) / node.splitRatio, (far + half) / (1 - node.splitRatio))
        }

        func cut(_ rect: CGRect, _ ratio: CGFloat, _ axis: SplitDirection) -> (CGRect, CGRect) {
            var near = rect, far = rect
            switch axis {
            case .horizontal:
                let mid = rect.minX + rect.width * ratio
                near.size.width = mid - half - rect.minX
                far.origin.x = mid + half
                far.size.width = rect.maxX - far.minX
            case .vertical:
                let mid = rect.minY + rect.height * ratio
                near.size.height = mid - half - rect.minY
                far.origin.y = mid + half
                far.size.height = rect.maxY - far.minY
            }
            return (near, far)
        }

        /// a leaf of `node` that touches its far edge on `axis`
        func edgeLeaf(_ node: BSPNode, _ rect: CGRect, _ axis: SplitDirection) -> HyprWindow? {
            guard let left = node.left, let right = node.right else { return node.window }
            let direction = node.direction(for: rect)
            let (nearRect, farRect) = cut(rect, node.splitRatio, direction)
            return direction == axis ? edgeLeaf(right, farRect, axis) : edgeLeaf(left, nearRect, axis)
        }

        var out: [TiledDivider] = []
        func walk(_ node: BSPNode, _ rect: CGRect) {
            guard let left = node.left, let right = node.right else { return }
            let axis = node.direction(for: rect)
            let (nearRect, farRect) = cut(rect, node.splitRatio, axis)
            if let leaf = edgeLeaf(left, nearRect, axis) {
                let start = axis == .horizontal ? rect.minX : rect.minY
                let length = axis == .horizontal ? rect.width : rect.height
                let now = start + length * node.splitRatio
                let low = max(start + shortest(left, nearRect, axis) + half,
                              start + length * TilingConfig.minRatio)
                let high = min(start + length - shortest(right, farRect, axis) - half,
                               start + length * TilingConfig.maxRatio)
                let gapRect = axis == .horizontal
                    ? CGRect(x: now - half, y: rect.minY, width: gap, height: rect.height)
                    : CGRect(x: rect.minX, y: now - half, width: rect.width, height: gap)
                // a side already under its minimum gives nothing more, and
                // the line may still go back
                out.append(TiledDivider(workspace: workspace, axis: axis, gapRect: gapRect, extent: rect,
                                        leafID: leaf.windowID, memberIDs: Set(node.allWindows().map(\.windowID)),
                                        range: min(low, now)...max(high, now)))
            }
            walk(left, nearRect)
            walk(right, farRect)
        }
        walk(root, rect.insetBy(dx: padding, dy: padding))
        return out
    }

    /// Every tile the drop of `resize` would give another frame, and always
    /// the tile it was pressed in. Written the way the drop writes it, so a
    /// tile stacked with the pressed one moves here too.
    func resizedFrames(_ resize: TileResize, by delta: CGSize, in rect: CGRect,
                       gap: CGFloat, padding: CGFloat) -> [CGWindowID: CGRect] {
        func frames(_ tree: BSPTree) -> [CGWindowID: CGRect] {
            Dictionary(tree.layout(in: rect, gap: gap, padding: padding).map { ($0.0.windowID, $0.1) },
                       uniquingKeysWith: { first, _ in first })
        }
        let before = frames(self), candidate = deepClone()
        guard let slot = before[resize.windowID],
              let leaf = candidate.allWindows.first(where: { $0.windowID == resize.windowID }) else { return [:] }
        candidate.applyResizeDelta(for: leaf, newFrame: resize.resized(slot, by: delta).frame,
                                   in: rect, gap: gap, padding: padding, before: slot)
        return frames(candidate).filter { $0.key == resize.windowID || $0.value != before[$0.key] }
    }
}

/// A resize from anywhere inside a tile: the edges nearest the press move,
/// where a divider is on them.
struct TileResize: Equatable {
    struct Edge: Equatable {
        let divider: TiledDivider
        /// the line is this tile's right or bottom edge
        let isFar: Bool
    }
    let windowID: CGWindowID
    let workspace: Int
    let slot: CGRect
    let horizontal: Edge?
    let vertical: Edge?

    /// nil when no edge of the tile is a divider.
    init?(windowID: CGWindowID, slot: CGRect, press: CGPoint, dividers: [TiledDivider]) {
        func edge(_ axis: SplitDirection) -> Edge? {
            func line(far: Bool) -> Edge? {
                dividers.first { divider in
                    guard divider.axis == axis, divider.memberIDs.contains(windowID) else { return false }
                    let (tile, side) = axis == .horizontal
                        ? (far ? slot.maxX : slot.minX, far ? divider.gapRect.minX : divider.gapRect.maxX)
                        : (far ? slot.maxY : slot.minY, far ? divider.gapRect.minY : divider.gapRect.maxY)
                    return abs(tile - side) < 0.5
                }.map { Edge(divider: $0, isFar: far) }
            }
            let nearFar = axis == .horizontal ? press.x >= slot.midX : press.y >= slot.midY
            return line(far: nearFar) ?? line(far: !nearFar)
        }
        horizontal = edge(.horizontal)
        vertical = edge(.vertical)
        guard let workspace = (horizontal ?? vertical)?.divider.workspace else { return nil }
        self.windowID = windowID
        self.workspace = workspace
        self.slot = slot
    }

    /// `frame` with the pointer `delta` from the press, stopped at the
    /// minimums known, and whether anything was stopped.
    func resized(_ frame: CGRect, by delta: CGSize) -> (frame: CGRect, atLimit: Bool) {
        var minX = frame.minX, maxX = frame.maxX, minY = frame.minY, maxY = frame.maxY
        var atLimit = false
        func moved(_ edge: Edge, _ by: CGFloat) -> CGFloat {
            let line = edge.divider.position, stopped = edge.divider.clamped(line + by)
            if abs(stopped - line - by) > 0.5 { atLimit = true }
            return stopped - line
        }
        if let horizontal {
            let by = moved(horizontal, delta.width)
            if horizontal.isFar { maxX += by } else { minX += by }
        }
        if let vertical {
            let by = moved(vertical, delta.height)
            if vertical.isFar { maxY += by } else { minY += by }
        }
        return (CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY), atLimit)
    }
}
