// Where a press can take hold of the lines between tiles. Near the spot
// where two stacked tiles meet it takes the whole line, and both resize.
// Anywhere else it takes the edge of the one tile it is closest to.

import Cocoa

/// What one edge of a tile can move.
struct EdgeGrip: Equatable {
    /// the line it is part of. nil at the screen's edge
    var whole: TiledDivider?
    /// the tile's edge alone. nil when the whole line is that, or nothing
    /// could fill the space
    var solo: TiledDivider?
    /// where tiles meet on the line
    var junctions: [CGFloat] = []
}

struct TileGrips: Equatable {
    struct Zone: Equatable {
        let rect: CGRect
        let divider: TiledDivider
    }
    /// outermost line first
    var zones: [Zone] = []
    var edges: [CGWindowID: [BSPTargetEdge: EdgeGrip]] = [:]

    mutating func add(_ other: TileGrips) {
        zones += other.zones
        edges.merge(other.edges) { first, _ in first }
    }
}

extension BSPTree {
    private enum Tuning {
        // apps start a resize up to 3.4 pt outside their edge and 2.7 inside,
        // measured on 30 drags. past that a press is a scroll bar's or a button's
        static let reach: CGFloat = 4
        /// half the length that moves the whole line, at most
        static let middle: CGFloat = 80
        /// how far past a tile the grip at the screen's edge goes
        static let outside: CGFloat = 12
        static let slack: CGFloat = 0.5
    }

    func grips(workspace: Int, in rect: CGRect, gap: CGFloat, padding: CGFloat, maxDepth: Int,
               minimumSize: (HyprWindow) -> CGSize) -> TileGrips {
        let lines = dividers(workspace: workspace, in: rect, gap: gap, padding: padding, minimumSize: minimumSize)
        let slots = Dictionary(layout(in: rect, gap: gap, padding: padding).map { ($0.0.windowID, $0.1) },
                               uniquingKeysWith: { first, _ in first })
        let ids = allWindows.map(\.windowID)
        var out = TileGrips()

        func span(_ rect: CGRect, _ axis: SplitDirection) -> ClosedRange<CGFloat> {
            axis == .horizontal ? rect.minY...max(rect.minY, rect.maxY) : rect.minX...max(rect.minX, rect.maxX)
        }
        /// the tiles whose edge is `line`, on one side
        func tiles(_ line: TiledDivider, isFar: Bool) -> [CGWindowID] {
            ids.filter { id in
                guard line.memberIDs.contains(id), let slot = slots[id] else { return false }
                let (edge, side) = line.axis == .horizontal
                    ? (isFar ? slot.maxX : slot.minX, isFar ? line.gapRect.minX : line.gapRect.maxX)
                    : (isFar ? slot.maxY : slot.minY, isFar ? line.gapRect.minY : line.gapRect.maxY)
                return abs(edge - side) < Tuning.slack
            }.sorted { span(slots[$0]!, line.axis).lowerBound < span(slots[$1]!, line.axis).lowerBound }
        }
        /// lines end to end at one position, seen as one line
        func run(of line: TiledDivider) -> [TiledDivider] {
            let level = lines.filter { $0.axis == line.axis && abs($0.position - line.position) < Tuning.slack }
                .sorted { span($0.gapRect, $0.axis).lowerBound < span($1.gapRect, $1.axis).lowerBound }
            guard var first = level.firstIndex(of: line) else { return [line] }
            var last = first
            func meets(_ a: Int, _ b: Int) -> Bool {
                abs(span(level[a].gapRect, line.axis).upperBound + gap
                    - span(level[b].gapRect, line.axis).lowerBound) < 1
            }
            while first > 0, meets(first - 1, first) { first -= 1 }
            while last + 1 < level.count, meets(last, last + 1) { last += 1 }
            return Array(level[first...last])
        }
        func stepping(_ id: CGWindowID, _ edge: BSPTargetEdge, line: TiledDivider?) -> TiledDivider? {
            let steps = self.steps(of: id, edge: edge, in: rect, gap: gap, padding: padding, maxDepth: maxDepth)
            guard !steps.isEmpty, let slot = slots[id] else { return nil }
            let far: CGFloat = edge.isFar ? 1 : -1
            let at: CGFloat
            var gapRect = slot
            switch edge.axis {
            case .horizontal:
                at = (edge.isFar ? slot.maxX : slot.minX) + far * gap / 2
                gapRect.origin.x = at - gap / 2
                gapRect.size.width = gap
            case .vertical:
                at = (edge.isFar ? slot.maxY : slot.minY) + far * gap / 2
                gapRect.origin.y = at - gap / 2
                gapRect.size.height = gap
            }
            let stops = steps.map { $0 + far * gap / 2 }
            return TiledDivider(workspace: workspace, axis: edge.axis, gapRect: gapRect,
                                extent: line?.extent ?? rect.insetBy(dx: padding, dy: padding), leafID: id,
                                memberIDs: line?.memberIDs ?? Set(ids),
                                range: min(at, stops.min()!)...max(at, stops.max()!),
                                solo: .init(id: id, edge: edge, steps: stops))
        }
        func alone(_ id: CGWindowID, _ edge: BSPTargetEdge, line: TiledDivider, isWhole: Bool) -> TiledDivider? {
            if tiles(line, isFar: edge.isFar) == [id] {
                guard !isWhole else { return nil }
                var own = line
                own.solo = .init(id: id, edge: edge)
                return own
            }
            if let row = splitRow(of: id, edge: edge, in: rect, gap: gap, padding: padding, maxDepth: maxDepth),
               !row.sharesLine(id, edge: edge, in: rect, gap: gap, padding: padding), let slot = slots[id],
               var own = row.dividers(workspace: workspace, in: rect, gap: gap, padding: padding,
                                      minimumSize: minimumSize).last(where: {
                   $0.axis == edge.axis && $0.memberIDs.contains(id) && abs($0.position - line.position) < 1
                       && span($0.gapRect, edge.axis).overlaps(span(slot, edge.axis))
               }) {
                own.solo = .init(id: id, edge: edge, needsRow: true)
                return own
            }
            return stepping(id, edge, line: line)
        }

        var seen: [TiledDivider] = []
        for line in lines where !seen.contains(line) {
            let run = run(of: line)
            seen += run
            let axis = line.axis
            let near = run.flatMap { line in tiles(line, isFar: true).map { (id: $0, line: line) } }
            let far = run.flatMap { line in tiles(line, isFar: false).map { (id: $0, line: line) } }
            // where neighbours on either side meet, and how much of the line
            // around it moves both
            var junctions: [(at: CGFloat, reach: CGFloat)] = []
            for side in [near, far] {
                for (a, b) in zip(side, side.dropFirst()) {
                    let first = span(slots[a.id]!, axis), second = span(slots[b.id]!, axis)
                    let at = (first.upperBound + second.lowerBound) / 2
                    let reach = min(Tuning.middle, min(first.upperBound - first.lowerBound,
                                                       second.upperBound - second.lowerBound) / 4)
                    if let same = junctions.firstIndex(where: { abs($0.at - at) < 1 }) {
                        junctions[same].reach = min(junctions[same].reach, reach)
                    } else {
                        junctions.append((at, reach))
                    }
                }
            }
            let ends = span(run[0].gapRect, axis).lowerBound...span(run[run.count - 1].gapRect, axis).upperBound
            func knob(near position: CGFloat) -> ClosedRange<CGFloat>? {
                junctions.min { abs($0.at - position) < abs($1.at - position) }.map { $0.at - $0.reach...$0.at + $0.reach }
            }
            func whole(_ line: TiledDivider) -> TiledDivider {
                guard !junctions.isEmpty else { return line }
                let partners = run.filter { $0 != line }
                let low = run.map(\.range.lowerBound).max()!, high = run.map(\.range.upperBound).min()!
                return TiledDivider(workspace: workspace, axis: axis, gapRect: line.gapRect, extent: line.extent,
                                    leafID: line.leafID,
                                    memberIDs: run.reduce(into: []) { $0.formUnion($1.memberIDs) },
                                    range: min(low, line.position)...max(high, line.position),
                                    partners: partners, bar: ends)
            }
            var solos: [CGWindowID: TiledDivider] = [:]
            for (side, isFar) in [(near, true), (far, false)] {
                for (id, line) in side {
                    let edge = BSPTargetEdge(axis: axis, isFar: isFar), slot = span(slots[id]!, axis)
                    var solo = alone(id, edge, line: line, isWhole: run.count == 1)
                    solo?.bar = slot
                    solo?.knob = knob(near: (slot.lowerBound + slot.upperBound) / 2)
                    solos[id] = solo
                    var all = whole(line)
                    all.knob = knob(near: (slot.lowerBound + slot.upperBound) / 2)
                    out.edges[id, default: [:]][edge] = EdgeGrip(
                        whole: all, solo: solo,
                        junctions: junctions.map(\.at).filter { slot.lowerBound - gap...slot.upperBound + gap ~= $0 })
                }
            }
            guard !junctions.isEmpty else {
                out.zones.append(.init(rect: line.grabRect(reach: Tuning.reach), divider: line))
                continue
            }
            func zone(_ part: ClosedRange<CGFloat>, half isFar: Bool? = nil, _ divider: TiledDivider) {
                let across = line.grabRect(reach: Tuning.reach)
                var rect = axis == .horizontal
                    ? CGRect(x: across.minX, y: part.lowerBound, width: across.width, height: part.upperBound - part.lowerBound)
                    : CGRect(x: part.lowerBound, y: across.minY, width: part.upperBound - part.lowerBound, height: across.height)
                if let isFar {
                    if axis == .horizontal {
                        rect.size.width /= 2
                        if isFar { rect.origin.x += rect.width }
                    } else {
                        rect.size.height /= 2
                        if isFar { rect.origin.y += rect.height }
                    }
                }
                out.zones.append(.init(rect: rect, divider: divider))
            }
            for a in near {
                for b in far {
                    let first = span(slots[a.id]!, axis), second = span(slots[b.id]!, axis)
                    let low = max(first.lowerBound, second.lowerBound), high = min(first.upperBound, second.upperBound)
                    guard high - low > 1 else { continue }
                    switch (solos[a.id], solos[b.id]) {
                    case let (one?, other?) where !one.solo!.steps.isEmpty || !other.solo!.steps.isEmpty:
                        zone(low...high, half: false, one)
                        zone(low...high, half: true, other)
                    case let (one?, _), let (nil, one?):
                        zone(low...high, one)
                    case (nil, nil):
                        zone(low...high, out.edges[a.id]![BSPTargetEdge(axis: axis, isFar: true)]!.whole!)
                    }
                }
            }
            // over the tiles' own zones: a later one wins
            for (at, reach) in junctions {
                let owner = run.first { span($0.gapRect, axis).upperBound + gap >= at } ?? line
                var both = whole(owner)
                both.knob = at - reach...at + reach
                zone(at - reach...at + reach, both)
            }
        }

        // a tile that fills the screen's width or height has no line there,
        // and can still go back to one in the tile next to it
        for id in ids {
            guard let slot = slots[id] else { continue }
            for edge in BSPTargetEdge.allCases where out.edges[id]?[edge] == nil {
                guard var solo = stepping(id, edge, line: nil) else { continue }
                solo.bar = span(slot, edge.axis)
                out.edges[id, default: [:]][edge] = EdgeGrip(solo: solo)
                let depth = Tuning.reach + min(padding, Tuning.outside)
                let zone: CGRect
                switch edge {
                case .left: zone = CGRect(x: slot.minX + Tuning.reach - depth, y: slot.minY, width: depth, height: slot.height)
                case .right: zone = CGRect(x: slot.maxX - Tuning.reach, y: slot.minY, width: depth, height: slot.height)
                case .top: zone = CGRect(x: slot.minX, y: slot.minY + Tuning.reach - depth, width: slot.width, height: depth)
                case .bottom: zone = CGRect(x: slot.minX, y: slot.maxY - Tuning.reach, width: slot.width, height: depth)
                }
                out.zones.insert(.init(rect: zone, divider: solo), at: 0)
            }
        }
        return out
    }
}
