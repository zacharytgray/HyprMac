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
    /// set when only one tile's edge moves, not the whole line
    var solo: Solo?
    /// other splits on the same line that move with this one
    var partners: [TiledDivider] = []
    /// what lights up along the line, where there is a choice to show
    var bar: ClosedRange<CGFloat>?
    /// the spot that moves the whole line
    var knob: ClosedRange<CGFloat>?

    struct Solo: Equatable {
        let id: CGWindowID
        let edge: BSPTargetEdge
        /// where the line can go. empty when it slides
        var steps: [CGFloat] = []
        /// the tile's row gets a split of its own first
        var needsRow = false
    }

    /// part of a step to travel before it is taken
    static let stepShare: CGFloat = 1 / 3

    var position: CGFloat { axis == .horizontal ? gapRect.midX : gapRect.midY }
    /// where both sides are the same size
    var middle: CGFloat { axis == .horizontal ? extent.midX : extent.midY }
    var gap: CGFloat { axis == .horizontal ? gapRect.width : gapRect.height }

    func along(_ point: CGPoint) -> CGFloat { axis == .horizontal ? point.x : point.y }
    func along(_ delta: CGSize) -> CGFloat { axis == .horizontal ? delta.width : delta.height }

    /// the coordinate along the line itself
    func lengthwise(_ point: CGPoint) -> CGFloat { axis == .horizontal ? point.y : point.x }

    /// Where the line stands for a pointer at `position`: inside its range,
    /// or on the last step taken.
    func clamped(_ position: CGFloat) -> CGFloat {
        guard let steps = solo?.steps, !steps.isEmpty else {
            return min(max(position, range.lowerBound), range.upperBound)
        }
        var line = self.position
        let forward = position > line
        for step in forward ? steps : steps.reversed() where forward ? step > self.position : step < self.position {
            let taken = line + (step - line) * Self.stepShare
            guard forward ? position >= taken : position <= taken else { break }
            line = step
        }
        return line
    }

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

    /// `frame`, on the near side, with the edge that is this line moved to `position`.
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

    /// The tree `resize` was pressed on, regrouped where a tile's row needs a
    /// split of its own, and the tree let go at `delta`. The first has every
    /// frame where it was and the same nodes as the second, unless `stepped`.
    /// nil when the tile is gone or its row no longer lines up.
    func resized(_ resize: TileResize, by delta: CGSize, in rect: CGRect, gap: CGFloat, padding: CGFloat,
                 maxDepth: Int) -> (base: BSPTree, candidate: BSPTree, stepped: Bool)? {
        let edges = resize.edges(by: delta)
        var base = deepClone()
        for edge in edges {
            guard let solo = edge.divider.solo, solo.needsRow else { continue }
            guard let row = base.splitRow(of: solo.id, edge: solo.edge, in: rect, gap: gap,
                                          padding: padding, maxDepth: maxDepth) else { return nil }
            base = row
        }
        let slots = Dictionary(base.layout(in: rect, gap: gap, padding: padding).map { ($0.0.windowID, ($0.0, $0.1)) },
                               uniquingKeysWith: { first, _ in first })
        guard let (window, slot) = slots[resize.windowID] else { return nil }
        var candidate = base.deepClone()
        candidate.applyResizeDelta(for: window, newFrame: resize.resized(slot, by: delta, steps: false).frame,
                                   in: rect, gap: gap, padding: padding, before: slot)
        for edge in edges {
            let line = edge.divider.clamped(edge.divider.position + edge.divider.along(delta))
            for partner in edge.divider.partners {
                guard let (window, slot) = slots[partner.leafID] else { continue }
                candidate.applyResizeDelta(for: window, newFrame: partner.resized(slot, to: line),
                                           in: rect, gap: gap, padding: padding, before: slot)
            }
        }
        var stepped = false
        for edge in edges {
            let divider = edge.divider
            guard let solo = divider.solo, !solo.steps.isEmpty else { continue }
            let line = divider.clamped(divider.position + divider.along(delta))
            guard line != divider.position else { continue }
            guard let next = candidate.stepped(solo.id, edge: solo.edge,
                                               to: line + (solo.edge.isFar ? -1 : 1) * divider.gap / 2,
                                               in: rect, gap: gap, padding: padding, maxDepth: maxDepth) else { return nil }
            candidate = next
            stepped = true
        }
        return (base, candidate, stepped)
    }

    /// Every tile the drop of `resize` would give another frame, and always
    /// the tile it was pressed in. Built the way the drop builds it, so a
    /// tile stacked with the pressed one moves here too. `minimumSize` keeps
    /// a step the drop would refuse from showing.
    func resizedFrames(_ resize: TileResize, by delta: CGSize, in rect: CGRect, gap: CGFloat, padding: CGFloat,
                       maxDepth: Int = .max,
                       minimumSize: (HyprWindow) -> CGSize = { _ in .zero }) -> [CGWindowID: CGRect] {
        func frames(_ tree: BSPTree) -> [CGWindowID: CGRect] {
            Dictionary(tree.layout(in: rect, gap: gap, padding: padding).map { ($0.0.windowID, $0.1) },
                       uniquingKeysWith: { first, _ in first })
        }
        let before = frames(self)
        guard let slot = before[resize.windowID] else { return [:] }
        guard let (_, candidate, stepped) = resized(resize, by: delta, in: rect, gap: gap, padding: padding,
                                                    maxDepth: maxDepth) else { return [resize.windowID: slot] }
        if stepped {
            func short(_ slack: CGFloat) -> [(window: HyprWindow, actual: CGSize)] {
                candidate.layout(in: rect, gap: gap, padding: padding).compactMap { window, frame in
                    let size = minimumSize(window)
                    return size.width > frame.width + slack || size.height > frame.height + slack
                        ? (window, size) : nil
                }
            }
            candidate.adjustForMinSizes(short(TilingConfig.minSizeConflictSlackPx), in: rect, gap: gap, padding: padding)
            guard short(TilingConfig.frameToleranceXPx).isEmpty else { return [resize.windowID: slot] }
        }
        return frames(candidate).filter { id, frame in
            guard id != resize.windowID, let old = before[id] else { return true }
            return max(abs(old.minX - frame.minX), abs(old.maxX - frame.maxX),
                       abs(old.minY - frame.minY), abs(old.maxY - frame.maxY)) > 0.01
        }
    }
}

/// A resize of one tile's edges, from a press inside it or on its line.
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

    /// The edges nearest the press, where they can move. Within a quarter of
    /// the tile from where it meets the next one the whole line moves,
    /// anywhere else the tile alone. nil when no edge can.
    init?(windowID: CGWindowID, slot: CGRect, press: CGPoint, grips: [BSPTargetEdge: EdgeGrip]) {
        func edge(_ axis: SplitDirection) -> Edge? {
            let isFar = axis == .horizontal ? press.x >= slot.midX : press.y >= slot.midY
            let (along, reach) = axis == .horizontal ? (press.y, slot.height / 4) : (press.x, slot.width / 4)
            for far in [isFar, !isFar] {
                guard let grip = grips[BSPTargetEdge(axis: axis, isFar: far)] else { continue }
                let isMiddle = grip.junctions.contains { abs(along - $0) <= reach }
                guard let divider = isMiddle ? grip.whole ?? grip.solo : grip.solo ?? grip.whole else { continue }
                return Edge(divider: divider, isFar: far)
            }
            return nil
        }
        horizontal = edge(.horizontal)
        vertical = edge(.vertical)
        guard let workspace = (horizontal ?? vertical)?.divider.workspace else { return nil }
        self.windowID = windowID
        self.workspace = workspace
        self.slot = slot
    }

    /// A drag of the line itself.
    init(_ divider: TiledDivider, slot: CGRect) {
        let edge = Edge(divider: divider, isFar: divider.solo?.edge.isFar ?? true)
        windowID = divider.solo?.id ?? divider.leafID
        workspace = divider.workspace
        self.slot = slot
        horizontal = divider.axis == .horizontal ? edge : nil
        vertical = divider.axis == .vertical ? edge : nil
    }

    /// The edges that move. A tile whose neighbours stay cannot leave a line
    /// on both axes, so then it is the one dragged further.
    func edges(by delta: CGSize) -> [Edge] {
        guard let horizontal, let vertical, horizontal.divider.solo != nil,
              vertical.divider.solo != nil else {
            return [horizontal, vertical].compactMap { $0 }
        }
        return [abs(delta.width) >= abs(delta.height) ? horizontal : vertical]
    }

    /// `frame` with the pointer `delta` from the press, stopped at the
    /// minimums known, and whether anything was stopped. An edge that goes
    /// in steps stays where it is until one is taken, or with `steps` false.
    func resized(_ frame: CGRect, by delta: CGSize, steps: Bool = true) -> (frame: CGRect, atLimit: Bool) {
        var frame = frame, atLimit = false
        for edge in edges(by: delta) {
            let divider = edge.divider, line = divider.position, by = divider.along(delta)
            let isStepped = divider.solo.map { !$0.steps.isEmpty } ?? false
            guard steps || !isStepped else { continue }
            let stopped = divider.clamped(line + by)
            if isStepped ? stopped == line && abs(by) > 0.5 : abs(stopped - line - by) > 0.5 { atLimit = true }
            frame = Self.moving(edge, of: frame, by: stopped - line)
        }
        return (frame, atLimit)
    }

    /// The tile stretched to the pointer, while its only edge waits for a
    /// step. nil otherwise.
    func waiting(by delta: CGSize) -> CGRect? {
        guard horizontal == nil || vertical == nil, let edge = horizontal ?? vertical,
              edge.divider.solo?.steps.isEmpty == false else { return nil }
        let line = edge.divider.position, by = edge.divider.along(delta)
        guard edge.divider.clamped(line + by) == line else { return nil }
        let range = edge.divider.range
        return Self.moving(edge, of: slot, by: min(max(line + by, range.lowerBound), range.upperBound) - line)
    }

    private static func moving(_ edge: Edge, of frame: CGRect, by: CGFloat) -> CGRect {
        var minX = frame.minX, maxX = frame.maxX, minY = frame.minY, maxY = frame.maxY
        switch (edge.divider.axis, edge.isFar) {
        case (.horizontal, true): maxX += by
        case (.horizontal, false): minX += by
        case (.vertical, true): maxY += by
        case (.vertical, false): minY += by
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
