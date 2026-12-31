// Resizing one tile of a stack. A line with several tiles on one side is one
// split, so moving it resizes them all. These rewrites regroup the tree so
// that one tile's edge can move while the tile stacked with it stays.
//
// - Rows that line up on both sides of the line become splits of their own
//   (`splitRow`), with every frame kept. The tile's row then slides.
// - Otherwise nothing could fill the space beside the tile at an arbitrary
//   width. It goes in steps (`stepped`): out over the tiles beside the
//   stack, which make room, or back to a line in the next tile of the
//   stack, whose other half grows to fill the gap.

import Foundation

extension BSPTargetEdge {
    init(axis: SplitDirection, isFar: Bool) {
        self = axis == .horizontal ? (isFar ? .right : .left) : (isFar ? .bottom : .top)
    }
    /// the axis a split must have for its line to be this edge
    var axis: SplitDirection { self == .left || self == .right ? .horizontal : .vertical }
    /// right or bottom
    var isFar: Bool { self == .right || self == .bottom }
}

private extension SplitDirection {
    var other: SplitDirection { self == .horizontal ? .vertical : .horizontal }
    func low(_ rect: CGRect) -> CGFloat { self == .horizontal ? rect.minX : rect.minY }
    func high(_ rect: CGRect) -> CGFloat { self == .horizontal ? rect.maxX : rect.maxY }
    func length(_ rect: CGRect) -> CGFloat { high(rect) - low(rect) }
    /// `rect` from `low` to `high` on this axis
    func span(_ rect: CGRect, _ low: CGFloat, _ high: CGFloat) -> CGRect {
        self == .horizontal ? CGRect(x: low, y: rect.minY, width: high - low, height: rect.height)
            : CGRect(x: rect.minX, y: low, width: rect.width, height: high - low)
    }
}

/// A subtree and the rect it is laid out in.
private struct Part {
    let node: BSPNode
    let rect: CGRect

    func cut(gap: CGFloat) -> (near: Part, far: Part)? {
        guard let left = node.left, let right = node.right else { return nil }
        let axis = node.direction(for: rect)
        let line = axis.low(rect) + axis.length(rect) * node.splitRatio
        return (Part(node: left, rect: axis.span(rect, axis.low(rect), line - gap / 2)),
                Part(node: right, rect: axis.span(rect, line + gap / 2, axis.high(rect))))
    }

    /// what lies side by side on `axis`, however the splits nest
    func parts(_ axis: SplitDirection, gap: CGFloat) -> [Part] {
        guard node.direction(for: rect) == axis, let (near, far) = cut(gap: gap) else { return [self] }
        return near.parts(axis, gap: gap) + far.parts(axis, gap: gap)
    }

    /// Every split keeps the axis it has now, whatever shape its rect gets.
    func pinAxes(gap: CGFloat) {
        guard let (near, far) = cut(gap: gap) else { return }
        if node.splitOverride == nil {
            node.splitOverride = node.direction(for: rect)
            node.splitOverrideIsAutomatic = true
        }
        near.pinAxes(gap: gap)
        far.pinAxes(gap: gap)
    }

    /// `parts` side by side on `axis`, each where its rect says.
    static func joined(_ parts: [Part], _ axis: SplitDirection) -> Part {
        guard parts.count > 1 else { return parts[0] }
        let rect = parts.dropFirst().reduce(parts[0].rect) { $0.union($1.rect) }
        func ratio(_ index: Int) -> CGFloat {
            let line = (axis.high(parts[index - 1].rect) + axis.low(parts[index].rect)) / 2
            return (line - axis.low(rect)) / axis.length(rect)
        }
        // the most even split, so the ratio stays inside its bounds
        let index = (1..<parts.count).min { abs(ratio($0) - 0.5) < abs(ratio($1) - 0.5) }!
        let node = BSPNode()
        node.left = joined(Array(parts[..<index]), axis).node
        node.right = joined(Array(parts[index...]), axis).node
        node.left?.parent = node
        node.right?.parent = node
        node.splitRatio = ratio(index)
        node.userSetRatio = abs(node.splitRatio - TilingConfig.defaultRatio) > 0.0005
        node.splitOverride = axis
        return Part(node: node, rect: rect)
    }

    func resized(_ rect: CGRect) -> Part { Part(node: node, rect: rect) }
}

private extension BSPNode {
    /// Take the place of this node under its parent.
    func become(_ other: BSPNode) {
        window = other.window
        left = other.left
        right = other.right
        left?.parent = self
        right?.parent = self
        splitRatio = other.splitRatio
        userSetRatio = other.userSetRatio
        splitOverride = other.splitOverride
        splitOverrideIsAutomatic = other.splitOverrideIsAutomatic
        savedSplitRatio = other.savedSplitRatio
        savedChildWasLeft = other.savedChildWasLeft
        savedSplitOverride = other.savedSplitOverride
        savedSplitOverrideIsAutomatic = other.savedSplitOverrideIsAutomatic
        pendingSplitRatio = other.pendingSplitRatio
        pendingSplitOverride = other.pendingSplitOverride
        pendingSplitOverrideIsAutomatic = other.pendingSplitOverrideIsAutomatic
    }
}

/// Where a tile sits in the stack its edge shares a line with.
private struct StackSpot {
    static let slack: CGFloat = 0.5

    let edge: BSPTargetEdge
    let gap: CGFloat
    /// the stack, and what is in it across the edge's axis
    let stack: Part
    let items: [Part]
    /// the item that ends in the tile at this edge
    let index: Int
    /// the item is the tile alone
    let isTile: Bool
    /// what the stack lies in on the edge's axis, nil when the edge is the
    /// screen's
    let row: Part?
    let columns: [Part]
    let column: Int

    var axis: SplitDirection { edge.axis }
    var across: SplitDirection { edge.axis.other }
    var item: Part { items[index] }
    /// on the edge's side of the stack, nearest first
    var beside: [Part] {
        edge.isFar ? Array(columns.dropFirst(column + 1)) : columns.prefix(max(column, 0)).reversed()
    }
    func edgePosition(_ part: Part) -> CGFloat { edge.isFar ? axis.high(part.rect) : axis.low(part.rect) }

    init?(_ id: CGWindowID, _ edge: BSPTargetEdge, root: Part, gap: CGFloat) {
        guard let window = root.node.allWindows().first(where: { $0.windowID == id }) else { return nil }
        var path = [root]
        while let (near, far) = path[path.count - 1].cut(gap: gap) {
            path.append(near.node.find(window) != nil ? near : far)
        }
        func axisOf(_ index: Int) -> SplitDirection { path[index].node.direction(for: path[index].rect) }
        var item = path.count - 1
        while item > 0, axisOf(item - 1) == edge.axis {
            let parent = path[item - 1].node
            // the tile is all there is on this side of the line
            guard (edge.isFar ? parent.right : parent.left) === path[item].node else { return nil }
            item -= 1
        }
        guard item > 0 else { return nil }
        var stack = item - 1
        while stack > 0, axisOf(stack - 1) != edge.axis { stack -= 1 }
        self.edge = edge
        self.gap = gap
        self.stack = path[stack]
        items = path[stack].parts(edge.axis.other, gap: gap)
        guard let index = items.firstIndex(where: { $0.node === path[item].node }) else { return nil }
        self.index = index
        isTile = item == path.count - 1
        var row = stack
        while row > 0, axisOf(row - 1) == edge.axis { row -= 1 }
        self.row = row < stack ? path[row] : nil
        columns = row < stack ? path[row].parts(edge.axis, gap: gap) : []
        column = columns.firstIndex { $0.node === path[stack].node } ?? -1
    }

    /// The part of the stack around the tile whose ends are also ends on the
    /// other side of the line, nil when that is all of it.
    var alignedRow: (low: CGFloat, high: CGFloat)? {
        guard let next = beside.first else { return nil }
        let far = next.parts(across, gap: gap)
        let starts = items.map { across.low($0.rect) }.filter { low in
            far.contains { abs(across.low($0.rect) - low) < Self.slack }
        }
        let ends = items.map { across.high($0.rect) }.filter { high in
            far.contains { abs(across.high($0.rect) - high) < Self.slack }
        }
        guard let low = starts.filter({ $0 <= across.low(item.rect) + Self.slack }).max(),
              let high = ends.filter({ $0 >= across.high(item.rect) - Self.slack }).min(),
              low > across.low(stack.rect) + Self.slack || high < across.high(stack.rect) - Self.slack else {
            return nil
        }
        return (low, high)
    }

    func isInside(_ part: Part, _ low: CGFloat, _ high: CGFloat) -> Bool {
        across.low(part.rect) > low - Self.slack && across.high(part.rect) < high + Self.slack
    }

    /// The next tile of the stack with lines the edge can go back to.
    var neighbour: (index: Int, parts: [Part])? {
        guard isTile else { return nil }
        for next in [index + 1, index - 1] where items.indices.contains(next) {
            let parts = items[next].parts(axis, gap: gap)
            if parts.count > 1 { return (next, parts) }
        }
        return nil
    }

    /// Where the tile's edge can go, itself not included.
    var steps: [CGFloat] {
        var out: [CGFloat] = []
        if items.count > 1, index == 0 || index == items.count - 1 { out += beside.map(edgePosition) }
        if let parts = neighbour?.parts {
            out += edge.isFar ? parts.dropLast().map(edgePosition) : parts.dropFirst().map(edgePosition)
        }
        return out.sorted()
    }

    /// `parts` in the order they have on screen, given the stack's first
    private func ordered(_ first: [Part], _ rest: [Part]) -> [Part] { edge.isFar ? first + rest : rest + first }

    func splitRow() -> Bool {
        guard let (low, high) = alignedRow, let row, let next = beside.first else { return false }
        let far = next.parts(across, gap: gap)
        func pair(_ keep: (Part) -> Bool) -> Part? {
            let near = items.filter(keep), other = far.filter(keep)
            guard !near.isEmpty, !other.isEmpty else { return nil }
            return .joined(ordered([.joined(near, across)], [.joined(other, across)]), axis)
        }
        let rows = [pair { across.high($0.rect) < low + Self.slack },
                    pair { isInside($0, low, high) },
                    pair { across.low($0.rect) > high - Self.slack }].compactMap { $0 }
        replaceColumns(taking: 1, with: .joined(rows, across), in: row)
        return true
    }

    /// The stack and the next `count` columns become `part`.
    private func replaceColumns(taking count: Int, with part: Part, in row: Part) {
        var columns = columns
        columns.replaceSubrange(edge.isFar ? column...column + count : column - count...column, with: [part])
        row.node.become(Part.joined(columns, axis).node)
    }

    func step(to position: CGFloat) -> Bool {
        let now = edgePosition(item)
        guard abs(position - now) > Self.slack else { return false }
        return (position > now) == edge.isFar ? stepOut(to: position) : stepBack(to: position)
    }

    private func stepOut(to position: CGFloat) -> Bool {
        guard let row, items.count > 1, index == 0 || index == items.count - 1,
              let last = beside.firstIndex(where: { abs(edgePosition($0) - position) < 1 }) else { return false }
        let covered = Array(beside[...last])
        let rest = Part.joined(items.enumerated().filter { $0.offset != index }.map(\.element), across)
        let low = across.low(rest.rect), high = across.high(rest.rect)
        let below = Part.joined(ordered([rest], (edge.isFar ? covered : covered.reversed())
            .map { $0.resized(across.span($0.rect, low, high)) }), axis)
        let wide = item.resized(axis.span(item.rect, axis.low(below.rect), axis.high(below.rect)))
        Self.keepInnerLines(item, in: wide.rect, edge: edge, gap: gap)
        replaceColumns(taking: covered.count,
                       with: .joined(index == 0 ? [wide, below] : [below, wide], across), in: row)
        return true
    }

    private func stepBack(to position: CGFloat) -> Bool {
        guard let (next, parts) = neighbour,
              let line = parts.firstIndex(where: { abs(edgePosition($0) - position) < 1 }) else { return false }
        let kept = Array(edge.isFar ? parts[...line] : parts[line...])
        let growing = Array(edge.isFar ? parts[(line + 1)...] : parts[..<line])
        let under = Part.joined(kept, axis)
        let tile = item.resized(axis.span(item.rect, axis.low(under.rect), axis.high(under.rect)))
        let column = Part.joined(next > index ? [tile, under] : [under, tile], across)
        let low = across.low(column.rect), high = across.high(column.rect)
        let pair = Part.joined(ordered([column], growing.map { $0.resized(across.span($0.rect, low, high)) }), axis)
        var items = items
        items.replaceSubrange(min(index, next)...max(index, next), with: [pair])
        stack.node.become(Part.joined(items, across).node)
        return true
    }

    /// `part` gets wider only at the tile's end: the lines before it stay.
    private static func keepInnerLines(_ part: Part, in rect: CGRect, edge: BSPTargetEdge, gap: CGFloat) {
        let axis = edge.axis
        guard part.node.direction(for: part.rect) == axis, let (near, far) = part.cut(gap: gap) else { return }
        let line = axis.high(near.rect) + gap / 2
        part.node.splitRatio = (line - axis.low(rect)) / axis.length(rect)
        part.node.userSetRatio = true
        if edge.isFar {
            keepInnerLines(far, in: axis.span(rect, line + gap / 2, axis.high(rect)), edge: edge, gap: gap)
        } else {
            keepInnerLines(near, in: axis.span(rect, axis.low(rect), line - gap / 2), edge: edge, gap: gap)
        }
    }
}

extension BSPTree {
    private func top(in rect: CGRect, padding: CGFloat) -> Part {
        Part(node: root, rect: rect.insetBy(dx: padding, dy: padding))
    }

    private func isWithin(_ maxDepth: Int) -> Bool {
        root.allLeavesRightToLeft().allSatisfy { $0.depth <= maxDepth }
    }

    private func slots(in rect: CGRect, gap: CGFloat, padding: CGFloat) -> [CGWindowID: CGRect] {
        Dictionary(layout(in: rect, gap: gap, padding: padding).map { ($0.0.windowID, $0.1) },
                   uniquingKeysWith: { first, _ in first })
    }

    /// A clone with the tile's row on a line of its own and every frame where
    /// it is. nil when the rows do not line up, or a ratio or `maxDepth`
    /// cannot hold them.
    func splitRow(of id: CGWindowID, edge: BSPTargetEdge, in rect: CGRect,
                  gap: CGFloat, padding: CGFloat, maxDepth: Int) -> BSPTree? {
        let copy = deepClone(), top = copy.top(in: rect, padding: padding)
        top.pinAxes(gap: gap)
        guard let spot = StackSpot(id, edge, root: top, gap: gap), spot.splitRow(),
              copy.isWithin(maxDepth) else { return nil }
        let before = slots(in: rect, gap: gap, padding: padding)
        let after = copy.slots(in: rect, gap: gap, padding: padding)
        let same = before.count == after.count && before.allSatisfy { id, frame in
            guard let now = after[id] else { return false }
            return max(abs(now.minX - frame.minX), abs(now.maxX - frame.maxX),
                       abs(now.minY - frame.minY), abs(now.maxY - frame.maxY)) < 1
        }
        return same ? copy : nil
    }

    /// The positions the tile's edge can step to while the rest of its stack
    /// keeps its size on that axis. Empty when it shares no line.
    func steps(of id: CGWindowID, edge: BSPTargetEdge, in rect: CGRect,
               gap: CGFloat, padding: CGFloat, maxDepth: Int) -> [CGFloat] {
        let tree = splitRow(of: id, edge: edge, in: rect, gap: gap, padding: padding, maxDepth: maxDepth) ?? self
        guard let spot = StackSpot(id, edge, root: tree.top(in: rect, padding: padding), gap: gap) else { return [] }
        return spot.steps.filter {
            stepped(id, edge: edge, to: $0, in: rect, gap: gap, padding: padding, maxDepth: maxDepth) != nil
        }
    }

    /// A clone with the tile's edge at one of its `steps`, and its other
    /// edges where they were. nil when a ratio's bounds would put it
    /// somewhere else.
    func stepped(_ id: CGWindowID, edge: BSPTargetEdge, to position: CGFloat, in rect: CGRect,
                 gap: CGFloat, padding: CGFloat, maxDepth: Int) -> BSPTree? {
        let copy = splitRow(of: id, edge: edge, in: rect, gap: gap, padding: padding, maxDepth: maxDepth)
            ?? deepClone()
        let top = copy.top(in: rect, padding: padding)
        top.pinAxes(gap: gap)
        guard let spot = StackSpot(id, edge, root: top, gap: gap), spot.step(to: position),
              copy.isWithin(maxDepth),
              Set(copy.allWindows.map(\.windowID)) == Set(allWindows.map(\.windowID)),
              let old = slots(in: rect, gap: gap, padding: padding)[id],
              let new = copy.slots(in: rect, gap: gap, padding: padding)[id] else { return nil }
        let wanted: [CGFloat] = [edge == .left ? position : old.minX, edge == .right ? position : old.maxX,
                                 edge == .top ? position : old.minY, edge == .bottom ? position : old.maxY]
        let landed = zip(wanted, [new.minX, new.maxX, new.minY, new.maxY]).allSatisfy { abs($0 - $1) < 1 }
        return landed ? copy : nil
    }

    /// Whether the tile's edge is only part of its line.
    func sharesLine(_ id: CGWindowID, edge: BSPTargetEdge, in rect: CGRect, gap: CGFloat, padding: CGFloat) -> Bool {
        StackSpot(id, edge, root: top(in: rect, padding: padding), gap: gap) != nil
    }
}
