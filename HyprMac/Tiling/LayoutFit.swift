// The one judge of whether a tiling tree fits the rect it will be laid out
// in. Pure: no AX, no engine state. Its one log line is the `.fault` from
// `checked` when a tree it would return breaks a floor.

import Foundation

/// Judges a tree against its windows' floors. A tree whose layout already
/// meets every evidence floor in full comes back as it is. Any other goes
/// through three stages:
///
/// - A. `dropUnplaceable` (automatic policy): every window that fits nowhere
///   alone goes, newcomer or not.
/// - B. `shape`: the axes, pins, rebuild and drops, on evidence floors only,
///   down a ladder that stops at the first step that fits:
///   1. ratios only, with the axes as they are read now
///   2. flip unpinned and automatic-pinned axes. The user policy stops here
///      and refuses.
///   3. also flip user pins that block the fit
///   4. a dwindle rebuild by smart insert in floor order
///   5. drop windows one at a time, biggest evidence floor area first,
///      protected last, judging the rest with steps 1-3 after each
///
///   Stage A never empties the tree: when every window fits nowhere alone,
///   the one dropped last (incumbents after newcomers, protected last)
///   stays, overflowing, and `cannotFit` drops only the others. A lone
///   window comes back as `cannotFit` with nothing dropped.
///
///   When steps 1-2 fail with both newcomers and incumbents, every newcomer
///   goes (placement already judged them) and only the incumbents take
///   steps 3-5. A tree of only newcomers takes them whole.
/// - C. `settleRatios`: one ratio pass on that shape, and the only place a
///   guess is read.
///
/// **Floor rule.** Only evidence floors (`observed`, `appHint`) decide, and
/// only they choose axes, pins, the rebuild order and the drops. A seeded
/// floor, or a window with no `MinSizeMemory` entry, is a guess: it only
/// steers the value of a ratio that must move, and only when that leaves
/// every pin as the evidence alone has it. A zero floor (a bypass) never
/// counts. A window fits its slot when `floor <= slot + slack` on both axes,
/// with `TilingConfig.minSizeConflictSlackPx` as the one slack. "In full"
/// means with no slack.
///
/// **Ratios.** A ratio whose range holds its children's floors in full
/// stays. One that holds them only within the slack moves to the nearest
/// ratio that holds them in full. Any other moves to the nearest ratio that
/// fits, in full where it can, else within the slack, aimed at the guesses
/// where they leave a choice.
///
/// **Axes.** The layout is the shape that was judged. A split whose own
/// aspect would turn it in its final frame gets an automatic pin to its
/// judged axis: a split keeping its direction when a neighbor resizes is the
/// stable result the user expects, and the automatic pin keeps it.
///
/// **Geometry.** The model is `BSPNode.layout`'s. The rect is inset by
/// `padding` on every edge first, as `BSPTree.layout` does. A split of
/// extent `W` at ratio `r` gives the left or top child `W * r - gap / 2` and
/// the other `W * (1 - r) - gap / 2`. Ratios stay inside
/// `[TilingConfig.minRatio, TilingConfig.maxRatio]`.
///
/// **Tolerance.** `tolerance`, in points, is the one float allowance.
/// Stage A, stage B and the holds check allow it once. Stage C's ratio
/// ranges and the final check allow it twice, so stage C is always looser
/// than stage B: B compares in points and C in ratios, and at the edge they
/// round apart. Every tree returned as fitting passes `meetsEvidenceFloors`
/// on its real layout. A tree that does not is a bug: an assertion in Debug,
/// one `.fault` line, and in Release that candidate counts as not fitting
/// and the ladder goes on.
///
/// **Exactness.** Steps 1-3 are exact: when some choice of the free axes and
/// ratios fits, they find one. Steps 4 and 5 are not searches: the rebuild
/// tries one insert order, and the drops follow the drop order, so they can
/// drop more windows than needed.
enum LayoutFit {

    /// One window's floor, with where it came from.
    struct Floor: Equatable {
        var size: CGSize
        /// nil when `MinSizeMemory` has no entry: the `HyprWindow` mirror,
        /// a seeded guess
        var provenance: MinSizeProvenance?

        /// a bypassed window, or one with nothing known
        static let none = Floor(size: .zero, provenance: nil)

        /// observed or appHint, and above zero. only these decide fits,
        /// refusals and drops
        var isEvidence: Bool {
            (provenance == .observed || provenance == .appHint) && (size.width > 0 || size.height > 0)
        }
    }

    enum Policy: String {
        /// a user's own action: toggle, resize, swap, a move onto a visible
        /// workspace, float→tile, tiled drag. steps 1-2. never flips a user
        /// pin, never rebuilds, never drops
        case user
        /// every background pass and publish point, and the batch move (a
        /// layout restore, a relaunch handoff): the full ladder
        case automatic
    }

    struct Request {
        /// judged on `tree.allWindows`, held members included
        var tree: BSPTree
        /// the layout rect, before padding
        var rect: CGRect
        var gap: CGFloat
        var padding: CGFloat
        var policy: Policy
        /// the engine builds this through `minimumSize(for:)` and
        /// `minSizes.entry(for:)`, so a bypassed window reads `Floor.none`
        var floor: (HyprWindow) -> Floor
        /// for the rebuild step
        var maxDepth: Int = TilingConfig.defaultMaxDepth
        /// smart insert's pass 0, for the rebuild step
        var minSlotDimension: CGFloat = TilingConfig.minSlotDimension
        /// the focused window: dropped last in step 5
        var protectedIDs: Set<CGWindowID> = []
        /// windows arriving in this pass. when steps 1-2 fail beside
        /// incumbents, they go before any user pin gives way
        var newcomerIDs: Set<CGWindowID> = []
    }

    enum Reshape: String {
        case flippedAxes, droppedUserPins, rebuilt
    }

    enum Verdict {
        /// fits, ratios maybe moved and axes maybe pinned. the tree is the
        /// input itself only when it already held in full; else a copy
        case fits(BSPTree)
        case reshaped(BSPTree, how: Reshape)
        /// nothing fits all of them. drop these, in the order dropped; `rest`
        /// fits without them, unless it is one window that fits nowhere
        /// alone: the last window is never dropped
        case cannotFit(drop: [CGWindowID], rest: BSPTree)
        /// user policy only: no fitting shape within steps 1-2. names the
        /// window furthest over its slot
        case refused(conflict: CGWindowID)

        /// the tree to lay out. nil for a refusal
        var tree: BSPTree? {
            switch self {
            case .fits(let tree), .reshaped(let tree, _): return tree
            case .cannotFit(_, let rest): return rest
            case .refused: return nil
            }
        }
    }

    /// the one slack every verdict uses
    static let slack = TilingConfig.minSizeConflictSlackPx
    /// float noise only, in points. the slack is the real allowance
    static let tolerance: CGFloat = 0.001

    static func judge(_ request: Request) -> Verdict {
        let fit = Context(rect: request.rect, gap: request.gap, padding: request.padding,
                          maxDepth: request.maxDepth, minSlotDimension: request.minSlotDimension,
                          floors: Dictionary(request.tree.allWindows.map { ($0.windowID, request.floor($0)) },
                                             uniquingKeysWith: { first, _ in first }))
        return fit.judge(request.tree, policy: request.policy,
                         newcomers: request.newcomerIDs, protected: request.protectedIDs)
    }

    /// Up to this many tiles on screen, `chooseDrops` tries every set.
    /// Past it, the greedy pick.
    static let exactDropLimit = 8

    /// The fewest windows to leave out so no two of `frames` overlap, for
    /// tiles a pass wrote and could not put back. Frames are clipped to the
    /// rect. Empty when nothing overlaps.
    ///
    /// Up to `exactDropLimit` tiles the search is exact: the smallest set
    /// wins, then the one with the fewest protected windows, then the fewest
    /// unprotected incumbents, then the judge's own drop order. Past the
    /// limit it is greedy and may leave out one more than it needs:
    /// newcomers first, then unprotected incumbents, then protected ones,
    /// and within a tier the window with the most overlaps.
    static func chooseDrops(_ request: Request, frames: [CGWindowID: CGRect]) -> [CGWindowID] {
        let fit = Context(rect: request.rect, gap: request.gap, padding: request.padding,
                          maxDepth: request.maxDepth, minSlotDimension: request.minSlotDimension,
                          floors: Dictionary(request.tree.allWindows.map { ($0.windowID, request.floor($0)) },
                                             uniquingKeysWith: { first, _ in first }))
        let rank = Dictionary(fit.ordered(request.tree.allWindows).enumerated().map { ($1, $0) },
                              uniquingKeysWith: { first, _ in first })
        var left = frames.compactMapValues { frame -> CGRect? in
            let clipped = frame.intersection(request.rect)
            return clipped.isNull || clipped.isEmpty ? nil : clipped
        }
        func tier(_ id: CGWindowID) -> Int {
            request.newcomerIDs.contains(id) ? 0 : request.protectedIDs.contains(id) ? 2 : 1
        }
        if left.count <= exactDropLimit {
            return exactDrops(left, tier: tier, rank: { rank[$0] ?? Int.max })
        }
        var drop: [CGWindowID] = []
        while true {
            let counts = left.mapValues { frame in left.values.filter { overlaps(frame, $0) }.count - 1 }
            let candidates = counts.filter { $0.value > 0 }.map(\.key)
            guard let next = candidates.min(by: { a, b in
                if tier(a) != tier(b) { return tier(a) < tier(b) }
                if counts[a]! != counts[b]! { return counts[a]! > counts[b]! }
                return (rank[a] ?? Int.max, a) < (rank[b] ?? Int.max, b)
            }) else { return drop }
            drop.append(next)
            left.removeValue(forKey: next)
        }
    }

    /// every set of tiles, smallest first: at most 2^8 of them
    private static func exactDrops(_ frames: [CGWindowID: CGRect], tier: (CGWindowID) -> Int,
                                   rank: (CGWindowID) -> Int) -> [CGWindowID] {
        let ids = frames.keys.sorted()
        var pairs: [(Int, Int)] = []
        for i in ids.indices {
            for j in ids.indices where j > i && overlaps(frames[ids[i]]!, frames[ids[j]]!) { pairs.append((i, j)) }
        }
        guard !pairs.isEmpty else { return [] }
        func cost(_ set: [CGWindowID]) -> [Int] {
            let protected = set.filter { tier($0) == 2 }.count
            let incumbents = set.filter { tier($0) == 1 }.count
            let ranks: [Int] = set.map(rank).sorted()
            let order: [Int] = set.map { Int($0) }
            return [set.count, protected, incumbents] + ranks + order
        }
        var best: (cost: [Int], set: [CGWindowID])?
        for mask in 1..<(1 << ids.count) {
            guard pairs.allSatisfy({ mask & (1 << $0.0) != 0 || mask & (1 << $0.1) != 0 }) else { continue }
            let set = ids.indices.filter { mask & (1 << $0) != 0 }.map { ids[$0] }
            let c = cost(set)
            if best == nil || c.lexicographicallyPrecedes(best!.cost) { best = (c, set) }
        }
        return (best?.set ?? []).sorted { (tier($0), rank($0), $0) < (tier($1), rank($1), $1) }
    }

    /// shared area wider and taller than a point
    private static func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
        let shared = a.intersection(b)
        return !shared.isNull && shared.width > 1 && shared.height > 1
    }

    /// The least size `node`'s subtree needs with each split on the axis
    /// `direction` gives it. `floor` is the raw floor; the slack comes off.
    static func minimumExtent(_ node: BSPNode, direction: (BSPNode) -> SplitDirection,
                              gap: CGFloat, floor: (HyprWindow) -> CGSize) -> CGSize {
        extent(of: node, direction: direction, gap: gap, floor: floor, slack: slack)
    }

    /// Step 1 and stage C alone, with every floor in `floor` counted as
    /// evidence. nil when the axes as they are cannot fit.
    static func solveRatios(_ tree: BSPTree, in rect: CGRect, gap: CGFloat, padding: CGFloat,
                            floor: (HyprWindow) -> CGSize) -> BSPTree? {
        let fit = Context(rect: rect, gap: gap, padding: padding, maxDepth: TilingConfig.defaultMaxDepth,
                          minSlotDimension: TilingConfig.minSlotDimension,
                          floors: Dictionary(tree.allWindows.map {
                              ($0.windowID, Floor(size: floor($0), provenance: .observed))
                          }, uniquingKeysWith: { first, _ in first }))
        if fit.holdsInFull(tree) { return tree }
        let axes = fit.currentAxes(tree)
        guard fit.fits(tree, on: axes) else { return nil }
        return fit.checked(fit.settleRatios(tree, axes: axes))
    }

    /// Whether `tree`, laid out for real, gives every window with an
    /// evidence floor at least that floor less the slack and twice the
    /// tolerance.
    static func meetsEvidenceFloors(_ tree: BSPTree, in rect: CGRect, gap: CGFloat, padding: CGFloat,
                                    floor: (HyprWindow) -> Floor) -> Bool {
        tree.layout(in: rect, gap: gap, padding: padding).allSatisfy { window, slot in
            let floor = floor(window)
            guard floor.isEvidence else { return true }
            return floor.size.width <= slot.width + slack + 2 * tolerance
                && floor.size.height <= slot.height + slack + 2 * tolerance
        }
    }

    /// Whether every window already stands on its layout: within `tolerance`
    /// of position and size. The pure half of
    /// `FrameSizingAttempt.alreadyApplied`. False for no layouts or a
    /// window with no original.
    static func standsOn(_ layouts: [(HyprWindow, CGRect)], originals: [CGWindowID: CGRect],
                         tolerance: CGFloat) -> Bool {
        guard !layouts.isEmpty else { return false }
        return layouts.allSatisfy { window, target in
            guard let original = originals[window.windowID] else { return false }
            return abs(original.minX - target.minX) <= tolerance
                && abs(original.minY - target.minY) <= tolerance
                && abs(original.width - target.width) <= tolerance
                && abs(original.height - target.height) <= tolerance
        }
    }

    // MARK: - geometry

    /// the two child rects, exactly as `BSPNode.layout` cuts them
    private static func children(of rect: CGRect, direction: SplitDirection, ratio: CGFloat,
                                 gap: CGFloat) -> (CGRect, CGRect) {
        let halfGap = gap / 2
        switch direction {
        case .horizontal:
            let mid = rect.origin.x + rect.width * ratio
            return (CGRect(x: rect.origin.x, y: rect.origin.y,
                           width: mid - rect.origin.x - halfGap, height: rect.height),
                    CGRect(x: mid + halfGap, y: rect.origin.y,
                           width: rect.maxX - mid - halfGap, height: rect.height))
        case .vertical:
            let mid = rect.origin.y + rect.height * ratio
            return (CGRect(x: rect.origin.x, y: rect.origin.y,
                           width: rect.width, height: mid - rect.origin.y - halfGap),
                    CGRect(x: rect.origin.x, y: mid + halfGap,
                           width: rect.width, height: rect.maxY - mid - halfGap))
        }
    }

    /// the least span a split needs along its axis for children needing `a`
    /// and `b`: both plus the gap, and neither side past its ratio bound
    private static func combined(_ a: CGFloat, _ b: CGFloat, gap: CGFloat) -> CGFloat {
        max(a + b + gap,
            (a + gap / 2) / TilingConfig.maxRatio,
            (b + gap / 2) / (1 - TilingConfig.minRatio))
    }

    private static func isUserPin(_ node: BSPNode) -> Bool {
        node.splitOverride != nil && !node.splitOverrideIsAutomatic
    }

    /// the splits under `node`, top down
    private static func splits(_ node: BSPNode) -> [BSPNode] {
        guard node.window == nil, let left = node.left, let right = node.right else { return [] }
        return [node] + splits(left) + splits(right)
    }

    private static func extent(of node: BSPNode, direction: (BSPNode) -> SplitDirection, gap: CGFloat,
                               floor: (HyprWindow) -> CGSize, slack: CGFloat) -> CGSize {
        if let window = node.window {
            let raw = floor(window)
            return CGSize(width: max(0, raw.width - slack), height: max(0, raw.height - slack))
        }
        guard let left = node.left, let right = node.right else { return .zero }
        let a = extent(of: left, direction: direction, gap: gap, floor: floor, slack: slack)
        let b = extent(of: right, direction: direction, gap: gap, floor: floor, slack: slack)
        switch direction(node) {
        case .horizontal:
            return CGSize(width: combined(a.width, b.width, gap: gap), height: max(a.height, b.height))
        case .vertical:
            return CGSize(width: max(a.width, b.width), height: combined(a.height, b.height, gap: gap))
        }
    }

    /// Every least size the subtree can take over the axes `axes` allows: a
    /// pareto front, width rising, height falling. Joining two fronts on one
    /// axis gives one point per cross size of either side, so nothing is cut.
    private static func curve(_ node: BSPNode, gap: CGFloat, floor: (HyprWindow) -> CGSize,
                              axes: (BSPNode) -> [SplitDirection]) -> [CGSize] {
        if let window = node.window {
            let raw = floor(window)
            return [CGSize(width: max(0, raw.width - slack), height: max(0, raw.height - slack))]
        }
        guard let left = node.left, let right = node.right else { return [] }
        let a = curve(left, gap: gap, floor: floor, axes: axes)
        let b = curve(right, gap: gap, floor: floor, axes: axes)
        var front: [CGSize] = []
        for axis in axes(node) {
            // swap the axes so the join is always side by side
            let swapped = axis == .vertical
            let joined = sideBySide(swapped ? transposed(a) : a, swapped ? transposed(b) : b, gap: gap)
            front = merged(front, swapped ? transposed(joined) : joined)
        }
        return front
    }

    /// Two fronts side by side: widths add, the height is the larger. One
    /// point per height of either side, built in one merge from the short end.
    private static func sideBySide(_ a: [CGSize], _ b: [CGSize], gap: CGFloat) -> [CGSize] {
        var i = a.count - 1, j = b.count - 1
        var widthA = CGFloat.infinity, widthB = CGFloat.infinity
        var widestFirst: [CGSize] = []
        while i >= 0 || j >= 0 {
            let height = min(i >= 0 ? a[i].height : .infinity, j >= 0 ? b[j].height : .infinity)
            while i >= 0, a[i].height <= height { widthA = min(widthA, a[i].width); i -= 1 }
            while j >= 0, b[j].height <= height { widthB = min(widthB, b[j].width); j -= 1 }
            guard widthA.isFinite, widthB.isFinite else { continue }
            let width = combined(widthA, widthB, gap: gap)
            if let last = widestFirst.last, last.width <= width { continue }
            widestFirst.append(CGSize(width: width, height: height))
        }
        return widestFirst.reversed()
    }

    private static func transposed(_ front: [CGSize]) -> [CGSize] {
        front.reversed().map { CGSize(width: $0.height, height: $0.width) }
    }

    /// the points of two fronts that neither beats
    private static func merged(_ a: [CGSize], _ b: [CGSize]) -> [CGSize] {
        var i = 0, j = 0
        var front: [CGSize] = []
        while i < a.count || j < b.count {
            let takeA = j >= b.count || (i < a.count && (a[i].width, a[i].height) <= (b[j].width, b[j].height))
            let point = takeA ? a[i] : b[j]
            if takeA { i += 1 } else { j += 1 }
            if let last = front.last, last.height <= point.height { continue }
            front.append(point)
        }
        return front
    }

    /// a copy of `tree` without these windows, each removed as a close
    /// removes it: the sibling is promoted
    private static func without(_ ids: [CGWindowID], from tree: BSPTree) -> BSPTree {
        guard !ids.isEmpty else { return tree }
        let result = tree.deepClone()
        for window in result.allWindows where ids.contains(window.windowID) { result.remove(window) }
        result.root.pruneEmptyNodes()
        return result
    }

    // MARK: - one request's floors

    /// stage B's shape with stage C's ratios, and what stage B did
    private struct Shape {
        var tree: BSPTree
        var how: Reshape?
        var dropped: [CGWindowID] = []
    }

    private struct Context {
        let rect: CGRect
        let gap: CGFloat
        let padding: CGFloat
        let maxDepth: Int
        let minSlotDimension: CGFloat
        let floors: [CGWindowID: Floor]

        var inner: CGRect { rect.insetBy(dx: padding, dy: padding) }

        func evidence(_ window: HyprWindow) -> CGSize {
            guard let floor = floors[window.windowID], floor.isEvidence else { return .zero }
            return floor.size
        }

        func fits(_ size: CGSize, in frame: CGRect, slack: CGFloat) -> Bool {
            size.width <= frame.width + slack + LayoutFit.tolerance
                && size.height <= frame.height + slack + LayoutFit.tolerance
        }

        func holdsInFull(_ tree: BSPTree) -> Bool {
            tree.layout(in: rect, gap: gap, padding: padding).allSatisfy { window, slot in
                fits(evidence(window), in: slot, slack: 0)
            }
        }

        /// each split's axis as `layout` reads it at the current ratios
        func currentAxes(_ tree: BSPTree) -> [ObjectIdentifier: SplitDirection] {
            var result: [ObjectIdentifier: SplitDirection] = [:]
            func walk(_ node: BSPNode, _ frame: CGRect) {
                guard node.window == nil, let left = node.left, let right = node.right else { return }
                let axis = node.direction(for: frame)
                result[ObjectIdentifier(node)] = axis
                let (first, second) = LayoutFit.children(of: frame, direction: axis, ratio: node.splitRatio, gap: gap)
                walk(left, first)
                walk(right, second)
            }
            walk(tree.root, inner)
            return result
        }

        /// some ratios fit the evidence floors, within the slack, on these axes
        func fits(_ tree: BSPTree, on axes: [ObjectIdentifier: SplitDirection]) -> Bool {
            let need = LayoutFit.extent(of: tree.root, direction: { axes[ObjectIdentifier($0)] ?? .horizontal },
                                        gap: gap, floor: evidence, slack: LayoutFit.slack)
            return fits(need, in: inner, slack: 0)
        }

        /// Steps 1-3: the axes to judge, or nil when none fit. Top down, each
        /// free split keeps its axis when a fit remains with it, else flips,
        /// user pins first so one gives way only when nothing else makes room.
        /// When the axes as they are fit, none moves.
        func chosenAxes(_ tree: BSPTree, freeingUserPins: Bool) -> [ObjectIdentifier: SplitDirection]? {
            var axes = currentAxes(tree)
            let nodes = LayoutFit.splits(tree.root)
            let free = nodes.filter { freeingUserPins || !LayoutFit.isUserPin($0) }
            var open = Set(free.map(ObjectIdentifier.init))
            func fitsSomehow() -> Bool {
                let points = LayoutFit.curve(tree.root, gap: gap, floor: evidence) { node in
                    let id = ObjectIdentifier(node)
                    return open.contains(id) ? [.horizontal, .vertical] : [axes[id] ?? .horizontal]
                }
                return points.isEmpty || points.contains { fits($0, in: inner, slack: 0) }
            }
            guard fitsSomehow() else { return nil }
            for node in free.filter(LayoutFit.isUserPin) + free.filter({ !LayoutFit.isUserPin($0) }) {
                let id = ObjectIdentifier(node)
                open.remove(id)
                if !fitsSomehow(), let now = axes[id] { axes[id] = now == .horizontal ? .vertical : .horizontal }
            }
            return axes
        }

        /// what choosing `axes` did to `tree`: nil when no axis moved
        func how(_ tree: BSPTree, _ axes: [ObjectIdentifier: SplitDirection]) -> Reshape? {
            let current = currentAxes(tree)
            let flipped = LayoutFit.splits(tree.root).filter { axes[ObjectIdentifier($0)] != current[ObjectIdentifier($0)] }
            if flipped.isEmpty { return nil }
            return flipped.contains(where: LayoutFit.isUserPin) ? .droppedUserPins : .flippedAxes
        }

        /// biggest evidence floor area first, then the larger sides, then the higher id
        func ordered(_ windows: [HyprWindow]) -> [CGWindowID] {
            windows.sorted { lhs, rhs in
                let left = evidence(lhs), right = evidence(rhs)
                if left.width * left.height != right.width * right.height {
                    return left.width * left.height > right.width * right.height
                }
                if left.width + left.height != right.width + right.height {
                    return left.width + left.height > right.width + right.height
                }
                return lhs.windowID > rhs.windowID
            }.map(\.windowID)
        }

        func judge(_ tree: BSPTree, policy: Policy, newcomers: Set<CGWindowID>,
                   protected: Set<CGWindowID>) -> Verdict {
            // the common case returns here with no clone
            if holdsInFull(tree) { return .fits(tree) }
            let (unplaceable, rest) = policy == .automatic ? dropUnplaceable(tree) : ([], tree)
            if rest.allWindows.isEmpty {
                // never the last window: a lone tile overlaps nothing, so
                // floating it serves nothing. the one protected last stays,
                // overflowing, and the rest go
                let windows = tree.allWindows
                let order = ordered(windows.filter { newcomers.contains($0.windowID) })
                    + ordered(windows.filter { !newcomers.contains($0.windowID) && !protected.contains($0.windowID) })
                    + ordered(windows.filter { !newcomers.contains($0.windowID) && protected.contains($0.windowID) })
                let leaving = Array(order.dropLast())
                return .cannotFit(drop: leaving, rest: LayoutFit.without(leaving, from: tree))
            }
            let settle = { (tree: BSPTree, axes: [ObjectIdentifier: SplitDirection]) in
                checked(settleRatios(tree, axes: axes))
            }
            guard let shape = shape(rest, policy: policy, newcomers: newcomers, protected: protected,
                                    settle: settle) else {
                return .refused(conflict: biggestOverflow(tree))
            }
            let drop = unplaceable + shape.dropped
            if !drop.isEmpty { return .cannotFit(drop: drop, rest: shape.tree) }
            guard let how = shape.how else { return .fits(shape.tree) }
            return .reshaped(shape.tree, how: how)
        }

        // MARK: - stage A

        /// Stage A. Drops every window whose evidence floor is past the
        /// padded rect, plus the slack, on either axis: it fits nowhere alone.
        /// Newcomer, incumbent or protected alike.
        ///
        /// Invariant: every window left fits alone.
        func dropUnplaceable(_ tree: BSPTree) -> (drop: [CGWindowID], rest: BSPTree) {
            let drop = ordered(tree.allWindows.filter { !fits(evidence($0), in: inner, slack: LayoutFit.slack) })
            return (drop, LayoutFit.without(drop, from: tree))
        }

        // MARK: - stage B

        /// Stage B. The shape on evidence floors alone: the ladder in the
        /// type's header. `settle` is stage C and the floor check; a step
        /// whose shape it turns down counts as not fitting. nil only when the
        /// user policy finds no fit within steps 1-2.
        ///
        /// Invariant: the shape, settled, holds every evidence floor within
        /// the slack and the tolerance, and it keeps at least one window when every
        /// window fits alone.
        func shape(_ tree: BSPTree, policy: Policy, newcomers: Set<CGWindowID>,
                   protected: Set<CGWindowID>,
                   settle: (BSPTree, [ObjectIdentifier: SplitDirection]) -> BSPTree?) -> Shape? {
            // steps 1-2
            if let axes = chosenAxes(tree, freeingUserPins: false), let settled = settle(tree, axes) {
                return Shape(tree: settled, how: how(tree, axes))
            }
            guard policy == .automatic else { return nil }
            // placement already judged the newcomers. a tree of only
            // newcomers is an empty key's, and takes the ladder whole
            let windows = tree.allWindows
            let arriving = windows.filter { newcomers.contains($0.windowID) }
            let dropped = arriving.count < windows.count ? ordered(arriving) : []
            let incumbents = LayoutFit.without(dropped, from: tree)
            // step 3
            if let axes = chosenAxes(incumbents, freeingUserPins: true), let settled = settle(incumbents, axes) {
                return Shape(tree: settled, how: how(incumbents, axes), dropped: dropped)
            }
            // step 4
            if let fresh = rebuilt(incumbents), let axes = chosenAxes(fresh, freeingUserPins: false),
               let settled = settle(fresh, axes) {
                return Shape(tree: settled, how: .rebuilt, dropped: dropped)
            }
            // step 5. one window left fits alone, so the loop returns
            let staying = incumbents.allWindows
            let order = ordered(staying.filter { !protected.contains($0.windowID) })
                + ordered(staying.filter { protected.contains($0.windowID) })
            for count in 1...order.count {
                let rest = LayoutFit.without(Array(order.prefix(count)), from: incumbents)
                if let axes = chosenAxes(rest, freeingUserPins: true), let settled = settle(rest, axes) {
                    return Shape(tree: settled, how: nil, dropped: dropped + order.prefix(count))
                }
            }
            return Shape(tree: BSPTree(), how: nil, dropped: dropped + order)
        }

        /// Step 4: a fresh dwindle tree of every window, inserted by smart
        /// insert on the evidence floors, widest first, then tallest, then
        /// in tree order.
        func rebuilt(_ tree: BSPTree) -> BSPTree? {
            let windows = tree.allWindows
            guard windows.count > 1 else { return nil }
            let ordered = windows.enumerated().sorted { lhs, rhs in
                let left = evidence(lhs.element), right = evidence(rhs.element)
                if left.width != right.width { return left.width > right.width }
                if left.height != right.height { return left.height > right.height }
                return lhs.offset < rhs.offset
            }.map(\.element)
            let engine = LayoutEngine(gapSize: gap, outerPadding: padding, minSlotDimension: minSlotDimension)
            let fresh = BSPTree()
            for window in ordered {
                guard engine.smartInsertFitting(window, into: fresh, maxDepth: maxDepth, rect: rect, logging: false,
                                                minimumSize: { $0.map(evidence) ?? .zero })
                else { return nil }
            }
            return fresh
        }

        // MARK: - stage C

        /// Stage C, the only place a guess is read. One ratio pass, top down,
        /// on the shape stage B judged, by the ratio rule in the type's
        /// header. Then a split whose own axis in its final frame is not the
        /// judged one gets an automatic pin to it. The ratios aimed at the
        /// guesses are kept only when they leave every pin as the evidence
        /// alone does.
        ///
        /// Invariant: the layout is the judged shape, and it meets every
        /// evidence floor within the slack and the tolerance. `checked`
        /// confirms it on every tree returned.
        func settleRatios(_ tree: BSPTree, axes: [ObjectIdentifier: SplitDirection]) -> BSPTree {
            let plain = settled(tree, axes: axes, guessing: false)
            guard floors.values.contains(where: { !$0.isEvidence && $0.size != .zero }) else { return plain }
            let aimed = settled(tree, axes: axes, guessing: true)
            let pins = { (tree: BSPTree) in
                LayoutFit.splits(tree.root).map { "\(String(describing: $0.splitOverride)) \($0.splitOverrideIsAutomatic)" }
            }
            return pins(aimed) == pins(plain) ? aimed : plain
        }

        /// every floor, guesses included
        func guess(_ window: HyprWindow) -> CGSize { floors[window.windowID]?.size ?? .zero }

        func settled(_ tree: BSPTree, axes: [ObjectIdentifier: SplitDirection], guessing: Bool) -> BSPTree {
            let axis: (BSPNode) -> SplitDirection = { axes[ObjectIdentifier($0)] ?? .horizontal }
            let result = tree.deepClone()
            // any automatic pin here was chosen for this rect
            result.lastLayoutRect = rect
            func walk(_ original: BSPNode, _ copy: BSPNode, _ frame: CGRect) {
                guard original.window == nil, let left = original.left, let right = original.right,
                      let copyLeft = copy.left, let copyRight = copy.right else { return }
                let along = axis(original)
                let span = along == .horizontal ? frame.width : frame.height
                let noise = span > 0 ? LayoutFit.tolerance / span : 0
                // the ratios that give both children their extents on these
                // floors, raw. `hi` can sit below `lo` by twice the noise
                func bounds(_ floor: (HyprWindow) -> CGSize, slack: CGFloat) -> (lo: CGFloat, hi: CGFloat)? {
                    let a = LayoutFit.extent(of: left, direction: axis, gap: gap, floor: floor, slack: slack)
                    let b = LayoutFit.extent(of: right, direction: axis, gap: gap, floor: floor, slack: slack)
                    let lo = max(TilingConfig.minRatio, ((along == .horizontal ? a.width : a.height) + gap / 2) / span)
                    let hi = min(TilingConfig.maxRatio, 1 - ((along == .horizontal ? b.width : b.height) + gap / 2) / span)
                    return span > 0 && lo <= hi + 2 * noise ? (lo, hi) : nil
                }
                func range(_ floor: (HyprWindow) -> CGSize, slack: CGFloat) -> ClosedRange<CGFloat>? {
                    bounds(floor, slack: slack).map { $0.lo...max($0.lo, $0.hi) }
                }
                var ratio = original.splitRatio
                // against the raw bounds, so a ratio past a one-point range moves
                let holds = { (bounds: (lo: CGFloat, hi: CGFloat)?) in
                    bounds.map { ratio >= $0.lo - noise && ratio <= $0.hi + noise } ?? false
                }
                let full = range(evidence, slack: 0), tight = range(evidence, slack: LayoutFit.slack)
                if holds(bounds(evidence, slack: 0)) {
                    // holds the full floors: stays
                } else if holds(bounds(evidence, slack: LayoutFit.slack)) {
                    // holds within the slack: only toward the full floors
                    if let full { ratio = ratio.clamped(to: full) }
                } else if let target = (guessing ? range(guess, slack: 0) : nil) ?? full ?? tight {
                    // the guesses' range lies inside the full one
                    ratio = ratio.clamped(to: target)
                }
                copy.splitRatio = ratio
                if copy.direction(for: frame) != along {
                    copy.splitOverride = along
                    copy.splitOverrideIsAutomatic = true
                }
                let (first, second) = LayoutFit.children(of: frame, direction: along, ratio: ratio, gap: gap)
                walk(left, copyLeft, first)
                walk(right, copyRight, second)
            }
            walk(tree.root, result.root, inner)
            return result
        }

        // MARK: - end of stage C

        /// `tree` when it meets every evidence floor on its real layout. A
        /// breach is a bug here: it asserts in Debug, logs one fault, and the
        /// caller treats the candidate as not fitting
        func checked(_ tree: BSPTree) -> BSPTree? {
            if LayoutFit.meetsEvidenceFloors(tree, in: rect, gap: gap, padding: padding,
                                             floor: { Floor(size: self.evidence($0), provenance: .observed) }) {
                return tree
            }
            let ids = tree.allWindows.map(\.windowID)
            hyprLog(.fault, .tiling, "layout fit: a tree judged to fit breaks an evidence floor, windows \(ids)")
            assertionFailure("layout fit: a tree judged to fit breaks an evidence floor")
            return nil
        }

        /// the window furthest over its slot on the tree as it stands
        func biggestOverflow(_ tree: BSPTree) -> CGWindowID {
            var worst: (id: CGWindowID, by: CGFloat)?
            for (window, slot) in tree.layout(in: rect, gap: gap, padding: padding) {
                let floor = evidence(window)
                let by = max(floor.width - LayoutFit.slack - slot.width,
                             floor.height - LayoutFit.slack - slot.height)
                if by > 0, by > (worst?.by ?? 0) { worst = (window.windowID, by) }
            }
            return worst?.id ?? tree.allWindows.first?.windowID ?? 0
        }
    }
}

private extension CGFloat {
    func clamped(to range: ClosedRange<CGFloat>) -> CGFloat {
        Swift.min(range.upperBound, Swift.max(range.lowerBound, self))
    }
}
