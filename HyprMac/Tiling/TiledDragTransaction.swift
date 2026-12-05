import Cocoa

struct TiledDragContext: Equatable {
    let workspace: Int
    let physicalDisplayID: CGDirectDisplayID
    let usableFrame: CGRect
    let gap: CGFloat
    let padding: CGFloat
    let maxDepth: Int
    let memberIDs: Set<CGWindowID>
    let floatingIDs: Set<CGWindowID>
    let fingerprint: BSPTree.StructuralFingerprint
    // what a rollback verifies against. it covers the unpadded screen too:
    // tiles laid out before a padding change still stand in the old strip.
    // nil means usableFrame
    var restorationFrame: CGRect? = nil
}

enum TiledDragMode {
    case insert(targetID: CGWindowID, edge: BSPTargetEdge)
    case swap(targetID: CGWindowID)
    case resize(frame: CGRect)
    /// released over another monitor. only the engine can resolve that
    /// screen's tree, so the pointer travels as it was.
    case crossMonitor(pointer: CGPoint, swapRequested: Bool)
}

enum TiledDragRejection: Equatable, Error {
    case notTiled
    case floating
    case invalidTarget
    case maxDepthExceeded
    case noTarget
    /// `LayoutFit` found no fitting shape for an evidence floor, the
    /// drag's own axes held
    case noRoom
}

enum TiledDragFailure: Equatable {
    case preflight(TiledDragRejection)
    case sizing(FrameSizingFailure)

    /// the failure with raw AX codes, for logs
    var trace: String {
        switch self {
        case let .preflight(rejection): return "preflight(\(rejection))"
        case let .sizing(failure): return "sizing(\(failure.trace))"
        }
    }
}

/// What a tiled drag did to the dragged window.
enum TiledDragGesture: String, Equatable {
    /// nothing a point or more: a press that selected text, say
    case unmoved
    case move
    /// a manual resize from an edge or corner
    case resize
}

enum TiledDragCaptureResult {
    case captured(TiledDragSnapshot)
    case ineligible(TiledDragRejection)
    case unknown(FrameSizingFailure)
}

enum TiledDragDropOutcome {
    case ignored
    /// `progress` says what the accepted attempt actually did, so the
    /// engine can apply the same publication gate the tiling trees use.
    case committed(candidate: BSPTree, actualFrames: [CGWindowID: CGRect],
                   progress: FrameSizingProgressReport)
    case rejectedRestored(reason: TiledDragFailure, actualFrames: [CGWindowID: CGRect])
    /// `progress` is nil when nothing knows what was written — provenance
    /// the cache policy cannot narrow with, so it falls back to clearing
    /// every member.
    case degraded(candidateReason: TiledDragFailure?, restorationReason: FrameSizingFailure?,
                  actualFrames: [CGWindowID: CGRect],
                  progress: FrameSizingProgressReport?)
    case superseded
    /// a drop that reached another monitor's tree. the inner outcome is
    /// committed, rejectedRestored or degraded, over both trees' members;
    /// its candidate is the source tree's.
    indirect case acrossTrees(TiledDragDropOutcome, TiledDragCrossTree)
}

/// What a drop onto another monitor's tree did beyond the source tree.
struct TiledDragCrossTree {
    /// the release screen's tree as it stood when the drop started
    let target: TiledDragContext
    /// the release screen's new tree. set on a commit only
    let targetCandidate: BSPTree?
    /// the workspace each window belongs to after a commit: the dragged one
    /// on the release screen's, a swapped one on the source's. empty
    /// otherwise, because membership changes only on a commit
    let moves: [CGWindowID: Int]
}

/// The release screen's tree for a drop onto another monitor, and how to
/// tell it is still the one on screen. `tree` is an empty stand-in when that
/// workspace has no tree yet.
struct TiledDragCrossTarget {
    let tree: BSPTree
    let context: TiledDragContext
    let currentContext: () -> TiledDragContext?
}

/// One drop's time on the main thread. Once it is spent, a call that times
/// out gets no longer try; the plain attempts and rollbacks still run. The
/// worst case with every retry was over ten seconds.
final class TiledDragBudget {
    static let defaultLimit: TimeInterval = 2.5

    let limit: TimeInterval
    private var startedAt: TimeInterval?

    init(limit: TimeInterval = TiledDragBudget.defaultLimit) {
        self.limit = limit
    }

    /// The drop began at `now`. Only the first call counts.
    func start(at now: TimeInterval) {
        if startedAt == nil { startedAt = now }
    }

    func allowsRecovery(at now: TimeInterval) -> Bool {
        start(at: now)
        return now - (startedAt ?? now) < limit
    }
}

struct TiledDragTransaction {
    typealias IOFactory = ([CGWindowID: HyprWindow], @escaping () -> UInt64) -> FrameSizingIO

    let ioFactory: IOFactory
    /// each window's floor for `LayoutFit`, with its provenance. the engine
    /// passes the drag's own closure, which sets a borrowed app hint aside
    let floor: (HyprWindow) -> LayoutFit.Floor
    /// shared by every attempt of the drop this transaction runs
    let budget: TiledDragBudget

    init(ioFactory: @escaping IOFactory,
         floor: @escaping (HyprWindow) -> LayoutFit.Floor = { _ in .none },
         budget: TiledDragBudget = TiledDragBudget()) {
        self.ioFactory = ioFactory
        self.floor = floor
        self.budget = budget
    }

    /// A sizing transaction for this drop: one longer try for a call that
    /// times out, while the drop's budget lasts.
    private func sizing(_ attempt: FrameSizingAttempt) -> FrameSizingTransaction {
        let budget = self.budget
        return FrameSizingTransaction(attempt: attempt, recoversTimeouts: true,
                                      recoveryAllowed: { budget.allowsRecovery(at: attempt.io.now()) })
    }

    func capture(pointer: CGPoint, tree: BSPTree, context: TiledDragContext,
                 occludingWindows: [HyprWindow], generation: UInt64,
                 currentContext: @escaping () -> TiledDragContext?,
                 onCapturedFrames: ([CGWindowID: CGRect]) -> Void = { _ in })
        -> TiledDragCaptureResult {
        guard pointer.x.isFinite, pointer.y.isFinite else { return .ineligible(.noTarget) }
        guard currentContext() == context,
              tree.structuralFingerprint() == context.fingerprint else {
            return .unknown(.superseded)
        }
        guard context.floatingIDs.isDisjoint(with: context.memberIDs) else {
            return .ineligible(.floating)
        }
        let tiledWindows = tree.allWindows
        let windows = tiledWindows + occludingWindows
        var seen = Set<CGWindowID>()
        for window in windows where !seen.insert(window.windowID).inserted {
            return .unknown(.duplicateWindowID(window.windowID))
        }
        let tiledIDs = Set(tiledWindows.map(\.windowID))
        guard tiledIDs == context.memberIDs else { return .ineligible(.notTiled) }
        let byID = Dictionary(uniqueKeysWithValues: windows.map { ($0.windowID, $0) })
        let io = ioFactory(byID) {
            guard currentContext() == context,
                  tree.structuralFingerprint() == context.fingerprint else {
                return generation &+ 1
            }
            return generation
        }
        let ids = windows.map(\.windowID)
        // reads every window one after another, so its deadline grows per window
        let captured = FrameSizingAttempt(io: io, configuration: FrameReadbackPoller.captureConfiguration(
            FrameSizingConfiguration(), for: ids.count))
            .captureFrames(windowIDs: ids, generation: generation)
        guard case .accepted = captured.verdict,
              captured.actualFrames.count == ids.count else {
            return .unknown(captured.verdict.failure ?? .windowUnavailable(ids.first ?? 0))
        }
        guard currentContext() == context,
              tree.structuralFingerprint() == context.fingerprint else {
            return .unknown(.superseded)
        }
        onCapturedFrames(captured.actualFrames)
        guard currentContext() == context,
              tree.structuralFingerprint() == context.fingerprint else {
            return .unknown(.superseded)
        }
        var tiledHits = tiledWindows.filter {
            captured.actualFrames[$0.windowID]?.contains(pointer) == true
        }
        let occluded = occludingWindows.contains {
            captured.actualFrames[$0.windowID]?.contains(pointer) == true
        }
        let originals = captured.actualFrames.filter { tiledIDs.contains($0.key) }
        // a resize can start in the gap, just outside the tile's edge
        if tiledHits.isEmpty, !occluded,
           let near = TiledDragTargetResolver.nearest(
               pointer: pointer, slots: originals,
               within: TiledDragSnapshot.outsideBand(gap: context.gap)) {
            tiledHits = tiledWindows.filter { $0.windowID == near }
        }
        guard tiledHits.count == 1, !occluded, let dragged = tiledHits.first else {
            return .ineligible(.noTarget)
        }
        return .captured(TiledDragSnapshot(
            draggedID: dragged.windowID,
            sourceTree: tree,
            originalTree: tree.deepClone(),
            context: context,
            originalFrames: originals,
            generation: generation,
            pressPoint: pointer
        ))
    }

    func capture(draggedID: CGWindowID, tree: BSPTree, context: TiledDragContext,
                 generation: UInt64,
                 currentContext: @escaping () -> TiledDragContext?) -> TiledDragCaptureResult {
        guard currentContext() == context,
              tree.structuralFingerprint() == context.fingerprint else {
            return .unknown(.superseded)
        }
        guard !context.floatingIDs.contains(draggedID) else {
            return .ineligible(.floating)
        }
        let windows = tree.allWindows
        let ids = windows.map(\.windowID)
        var seen = Set<CGWindowID>()
        for id in ids where !seen.insert(id).inserted {
            return .unknown(.duplicateWindowID(id))
        }
        let memberIDs = Set(ids)
        guard memberIDs == context.memberIDs, memberIDs.contains(draggedID) else {
            return .ineligible(.notTiled)
        }
        let byID = Dictionary(uniqueKeysWithValues: windows.map { ($0.windowID, $0) })
        let io = ioFactory(byID) {
            guard currentContext() == context,
                  tree.structuralFingerprint() == context.fingerprint else {
                return generation &+ 1
            }
            return generation
        }
        // reads every window one after another, so its deadline grows per window
        let captured = FrameSizingAttempt(io: io, configuration: FrameReadbackPoller.captureConfiguration(
            FrameSizingConfiguration(), for: ids.count))
            .captureFrames(windowIDs: ids, generation: generation)
        guard case .accepted = captured.verdict,
              captured.actualFrames.count == ids.count else {
            let failure: FrameSizingFailure
            switch captured.verdict {
            case .accepted:
                failure = .windowUnavailable(draggedID)
            case let .rejected(reason), let .unknown(reason):
                failure = reason
            }
            return .unknown(failure)
        }
        return .captured(TiledDragSnapshot(
            draggedID: draggedID,
            sourceTree: tree,
            originalTree: tree.deepClone(),
            context: context,
            originalFrames: captured.actualFrames,
            generation: generation
        ))
    }

    func drop(_ snapshot: TiledDragSnapshot, mode: TiledDragMode?,
              currentContext: @escaping () -> TiledDragContext?) -> TiledDragDropOutcome {
        guard isCurrent(snapshot, currentContext: currentContext) else { return .superseded }
        let windows = snapshot.sourceTree.allWindows
        let byID = Dictionary(uniqueKeysWithValues: windows.map { ($0.windowID, $0) })
        let io = ioFactory(byID) {
            isCurrent(snapshot, currentContext: currentContext)
                ? snapshot.generation : snapshot.generation &+ 1
        }
        let attempt = FrameSizingAttempt(io: io)
        budget.start(at: io.now())

        guard let mode else {
            return restore(snapshot, reason: .preflight(.noTarget), attempt: attempt)
        }
        let built: BSPTree
        switch sameTreeCandidate(snapshot, mode: mode) {
        case let .success(tree): built = tree
        case let .failure(rejection):
            return restore(snapshot, reason: .preflight(rejection), attempt: attempt)
        }
        let candidate: BSPTree
        let resizing: Bool
        if case .resize = mode { resizing = true } else { resizing = false }
        // a resize moves ratios only, never an axis
        switch fit(built, context: snapshot.context, turnsAxes: !resizing) {
        case let .fits(tree): candidate = tree
        case let .noRoom(window, min, slot):
            hyprLog(.notice, .tiling, "tiled drag: no room for \(window) min=\(min) slot=\(slot)")
            return restore(snapshot, reason: .preflight(.noRoom), attempt: attempt)
        }
        if resizing, resizeHeldAtAFloor(snapshot, built: built, fitted: candidate) {
            hyprLog(.notice, .tiling, "tiled drag: no room for resize of \(snapshot.draggedID) "
                    + "— a floor holds the split where it was")
            return restore(snapshot, reason: .preflight(.noRoom), attempt: attempt)
        }
        let layouts = candidate.layout(in: snapshot.context.usableFrame, gap: snapshot.context.gap,
                                       padding: snapshot.context.padding)
        guard valid(layouts, context: snapshot.context, attempt: attempt) else {
            return restore(snapshot, reason: .preflight(.invalidTarget), attempt: attempt)
        }
        guard isCurrent(snapshot, currentContext: currentContext) else { return .superseded }
        let transaction = sizing(attempt)
        let result = transaction.apply(
            targets: layouts.map { .init(windowID: $0.0.windowID, frame: $0.1) },
            originalFrames: snapshot.originalFrames,
            usableFrame: snapshot.context.usableFrame,
            restorationUsableFrame: snapshot.context.restorationFrame,
            gap: snapshot.context.gap,
            generation: snapshot.generation
        )
        switch result.outcome {
        case let .accepted(actualFrames):
            guard isCurrent(snapshot, currentContext: currentContext) else { return .superseded }
            return .committed(candidate: candidate, actualFrames: actualFrames,
                              progress: result.progress)
        case let .rejectedRestored(reason, actualFrames):
            return .rejectedRestored(reason: .sizing(reason), actualFrames: actualFrames)
        case let .degraded(candidateReason, restorationReason, actualFrames):
            if candidateReason == .superseded, restorationReason == nil { return .superseded }
            return .degraded(candidateReason: .sizing(candidateReason),
                             restorationReason: restorationReason,
                             actualFrames: actualFrames,
                             progress: result.progress)
        }
    }

    /// `moved`, when given, takes a plain move in place of the same-tree
    /// drop, with the frame the dragged window was read at. A resize, an
    /// unmoved window and a failed read go the ordinary way.
    func dropRelease(_ snapshot: TiledDragSnapshot, mode: TiledDragMode?,
                     currentContext: @escaping () -> TiledDragContext?,
                     moved: ((CGRect) -> TiledDragDropOutcome)? = nil)
        -> TiledDragDropOutcome {
        guard isCurrent(snapshot, currentContext: currentContext) else { return .superseded }
        let windows = snapshot.sourceTree.allWindows
        let byID = Dictionary(uniqueKeysWithValues: windows.map { ($0.windowID, $0) })
        let io = ioFactory(byID) {
            isCurrent(snapshot, currentContext: currentContext)
                ? snapshot.generation : snapshot.generation &+ 1
        }
        let attempt = FrameSizingAttempt(io: io)
        budget.start(at: io.now())
        let classified = sizing(attempt).capture(windowIDs: [snapshot.draggedID], generation: snapshot.generation)
        guard case .accepted = classified.verdict,
              let frame = classified.actualFrames[snapshot.draggedID] else {
            let failure: FrameSizingFailure
            switch classified.verdict {
            case .accepted: failure = .windowUnavailable(snapshot.draggedID)
            case let .rejected(reason), let .unknown(reason): failure = reason
            }
            if failure == .superseded { return .superseded }
            hyprLog(.notice, .tiling, "tiled drag settle read failed: dragged=\(snapshot.draggedID) "
                    + "reason=\(failure.trace) — restoring")
            return restore(snapshot, reason: .sizing(failure), attempt: attempt)
        }
        guard isCurrent(snapshot, currentContext: currentContext) else { return .superseded }
        let original = snapshot.originalFrames[snapshot.draggedID]
        // the same rule the live preview applies as the drag goes
        let gesture = snapshot.gesture(to: frame)
        let resized = gesture == .resize
        let unchanged = gesture == .unmoved
        let centeredOnSource = snapshot.context.usableFrame.contains(CGPoint(x: frame.midX,
                                                                             y: frame.midY))
        let decision: String
        if resized, mode == nil, !centeredOnSource {
            decision = "resize off the source tiles — restore"
        } else if unchanged {
            decision = "unmoved — ignored"
        } else if resized {
            decision = "resize — same-tree resize"
        } else if moved != nil {
            decision = "move — across monitors"
        } else {
            decision = mode == nil ? "move — no target, restore" : "move — same-tree drop"
        }
        let press = snapshot.pressPoint.map { "cg(\(Self.traced($0.x)),\(Self.traced($0.y)))" } ?? "none"
        let edges = snapshot.pressedEdges.map { edges in
            "[" + BSPTargetEdge.allCases.filter(edges.contains).map { "\($0)" }.joined(separator: ",") + "]"
        } ?? "unknown"
        // how far each grabbed edge's opposite moved; a resize holds them all
        let drift = "[" + snapshot.oppositeEdgeDrift(to: frame)
            .map { "\($0.edge):\(Self.traced($0.drift))" }.joined(separator: ",") + "]"
        // every plain click lands here unmoved. that goes to the trace tier
        hyprLog(unchanged ? .debug : .notice, .tiling, "tiled drag settle read: dragged=\(snapshot.draggedID) "
                + "original=\(original.map(Self.traced) ?? "none") read=\(Self.traced(frame)) "
                + "dw=\(original.map { Self.traced(frame.width - $0.width) } ?? "?") "
                + "dh=\(original.map { Self.traced(frame.height - $0.height) } ?? "?") "
                + "press=\(press) pressEdges=\(edges) oppositeDrift=\(drift) "
                + "gesture=\(gesture.rawValue) centerOnSource=\(centeredOnSource) "
                + "decision=\(decision)")
        if resized, mode == nil, !centeredOnSource {
            return restore(snapshot, reason: .preflight(.noTarget), attempt: attempt)
        }
        if unchanged { return .ignored }
        let outcome: TiledDragDropOutcome
        if !resized, let moved {
            outcome = moved(frame)
        } else {
            outcome = drop(snapshot, mode: resized ? .resize(frame: frame) : mode,
                           currentContext: currentContext)
        }
        guard isCurrent(snapshot, currentContext: currentContext) else { return .superseded }
        return outcome
    }

    /// A plain move released over another monitor's tree. The dragged window
    /// leaves the source tree and joins `target` beside the tile nearest the
    /// release point, trades places with that tile on a swap, or becomes the
    /// root of an empty tree. Both candidates are private clones and both are
    /// verified, the release screen first. Any failure puts both trees'
    /// captured originals back and verifies them.
    ///
    /// The release screen's originals are read here, before anything is
    /// written. `releaseFrame` is where the drag left the dragged window.
    /// `crossing` decides, per screen, how the windows that cross onto it
    /// take their frames (see `TilingEngine.crossingWrites`).
    func dropAcrossTrees(
        _ snapshot: TiledDragSnapshot, into target: TiledDragCrossTarget,
        pointer: CGPoint, swapRequested: Bool, releaseFrame: CGRect,
        currentContext: @escaping () -> TiledDragContext?,
        configuration: FrameSizingConfiguration = FrameSizingConfiguration(),
        crossing: ([CGWindowID: CGRect], [(HyprWindow, CGRect)], CGRect) -> CrossingWrites
            = { _, _, _ in CrossingWrites() }
    ) -> TiledDragDropOutcome {
        let isCurrent = {
            self.isCurrent(snapshot, currentContext: currentContext)
                && target.currentContext() == target.context
                && target.tree.structuralFingerprint() == target.context.fingerprint
        }
        guard isCurrent() else { return .superseded }
        let sourceWindows = snapshot.sourceTree.allWindows
        let targetWindows = target.tree.allWindows
        let byID = Dictionary((sourceWindows + targetWindows).map { ($0.windowID, $0) },
                              uniquingKeysWith: { first, _ in first })
        let io = ioFactory(byID) {
            isCurrent() ? snapshot.generation : snapshot.generation &+ 1
        }
        let attempt = FrameSizingAttempt(io: io, configuration: configuration)
        budget.start(at: io.now())
        let targetIDs = targetWindows.map(\.windowID)
        guard byID.count == sourceWindows.count + targetWindows.count,
              Set(targetIDs) == target.context.memberIDs,
              target.context.floatingIDs.isDisjoint(with: target.context.memberIDs),
              let dragged = sourceWindows.first(where: { $0.windowID == snapshot.draggedID }) else {
            return restore(snapshot, reason: .preflight(.invalidTarget), attempt: attempt)
        }

        // the read gets a deadline grown per window, within this drop's cap
        let captureAttempt = FrameSizingAttempt(io: io, configuration: FrameReadbackPoller.captureConfiguration(
            configuration, for: targetIDs.count))
        let captured = sizing(captureAttempt).capture(windowIDs: targetIDs, generation: snapshot.generation)
        guard case .accepted = captured.verdict, captured.actualFrames.count == targetIDs.count else {
            let failure = captured.verdict.failure
                ?? .windowUnavailable(targetIDs.first ?? snapshot.draggedID)
            if failure == .superseded { return .superseded }
            hyprLog(.notice, .tiling, "tiled drag across monitors: release screen read failed "
                    + "reason=\(failure.trace) — restoring the source")
            // nothing was written over there, so only the source goes back
            return restore(snapshot, reason: .sizing(failure), attempt: attempt)
        }
        let targetOriginals = captured.actualFrames
        let untouched = TiledDragCrossTree(target: target.context, targetCandidate: nil, moves: [:])
        func restoreBoth(_ reason: TiledDragFailure,
                         candidate: FrameSizingAttempt.Progress? = nil) -> TiledDragDropOutcome {
            restoreAcross(snapshot, target: target, targetOriginals: targetOriginals,
                          reason: reason, attempt: attempt, candidate: candidate, cross: untouched)
        }

        // a refusal before the first write puts back only the source: the
        // release screen was read, never written. the target comes from the
        // tree's own slots, as the live preview's does, not the frames read
        var hit: TiledDragTarget?
        if !targetIDs.isEmpty {
            let slots = TiledDropPlanner.slots(of: target.tree, in: target.context.usableFrame,
                                               gap: target.context.gap,
                                               padding: target.context.padding)
            hit = TiledDropPlanner.otherMonitorTarget(pointer: pointer, slots: slots)
            hyprLog(.notice, .tiling, "tiled drag across monitors targets: dragged=\(dragged.windowID) "
                    + "point=cg(\(Self.traced(pointer.x)),\(Self.traced(pointer.y))) "
                    + "tiles=[\(TiledDragTargetResolver.trace(pointer: pointer, slots: slots))] "
                    + "chosen=\(hit.map { "\($0.windowID) \($0.edge)" } ?? "none")")
            guard hit != nil else {
                return restore(snapshot, reason: .preflight(.noTarget), attempt: attempt)
            }
        }
        let built: CrossCandidates
        switch crossCandidates(snapshot, into: target, hit: hit, swap: swapRequested) {
        case let .success(value): built = value
        case let .failure(rejection):
            hyprLog(.notice, .tiling, "tiled drag across monitors: dragged=\(dragged.windowID) "
                    + "ws\(snapshot.context.workspace) → ws\(target.context.workspace) "
                    + "refused: \(rejection)")
            return restore(snapshot, reason: .preflight(rejection), attempt: attempt)
        }
        hyprLog(.notice, .tiling, "tiled drag across monitors: dragged=\(dragged.windowID) "
                + "ws\(snapshot.context.workspace) → ws\(target.context.workspace) "
                + "placement=\(built.placement)")
        let moves = built.moves
        let sourceCandidate: BSPTree
        let targetCandidate: BSPTree
        let sourceLayouts: [(HyprWindow, CGRect)]
        let targetLayouts: [(HyprWindow, CGRect)]
        switch crossLayouts(built, snapshot: snapshot, target: target, attempt: attempt) {
        case let .fitted(source, arriving):
            sourceCandidate = source.tree
            targetCandidate = arriving.tree
            sourceLayouts = source.layouts
            targetLayouts = arriving.layouts
        case let .noRoom(window, min, slot):
            hyprLog(.notice, .tiling, "tiled drag across monitors: no room for \(window) "
                    + "min=\(min) slot=\(slot)")
            return restore(snapshot, reason: .preflight(.noRoom), attempt: attempt)
        case .invalid:
            return restore(snapshot, reason: .preflight(.invalidTarget), attempt: attempt)
        }
        guard isCurrent() else { return .superseded }

        // where each window stands before the writes: its original, and the
        // dragged one wherever the drag left it
        var standing = snapshot.originalFrames.merging(targetOriginals) { first, _ in first }
        standing[dragged.windowID] = releaseFrame
        var progress: FrameSizingAttempt.Progress?
        var frames: [CGWindowID: CGRect] = [:]
        var failure: FrameSizingFailure?
        for (layouts, context) in [(targetLayouts, target.context), (sourceLayouts, snapshot.context)] {
            var screenAttempt = attempt
            let writes = crossing(standing, layouts, context.usableFrame)
            screenAttempt.configuration.positionSettleWindowIDs = writes.positionFirst
            screenAttempt.configuration.stagingOrigins = writes.staging
            screenAttempt.configuration.crossingSizes = writes.crossingSizes
            screenAttempt.configuration.inPlaceStagingOrigins = writes.inPlaceStaging
            let result = sizing(screenAttempt)
                .candidate(targets: layouts.map { .init(windowID: $0.0.windowID, frame: $0.1) },
                           usableFrame: context.usableFrame, gap: context.gap,
                           generation: snapshot.generation)
            progress = progress.map { Self.merged($0, result.progress) } ?? result.progress
            frames.merge(result.actualFrames) { _, read in read }
            failure = result.verdict.failure
            if failure != nil { break }
        }
        let candidateProgress = progress ?? FrameSizingAttempt.Progress()
        // accepted frames the setters did not all confirm cannot publish. the
        // dragged window may already stand on the release screen, so put both
        // trees back rather than leave membership claiming the source
        if failure == nil, let unverified = Self.unverifiedCommit(candidateProgress) {
            hyprLog(.notice, .tiling, "tiled drag across monitors accepted but not fully written: "
                    + "\(unverified.trace) — restoring both trees")
            guard isCurrent() else { return .superseded }
            return restoreBoth(.sizing(unverified), candidate: candidateProgress)
        }
        guard let reason = failure else {
            guard isCurrent() else { return .superseded }
            return .acrossTrees(
                .committed(candidate: sourceCandidate, actualFrames: frames,
                           progress: FrameSizingProgressReport(candidate: candidateProgress)),
                TiledDragCrossTree(target: target.context, targetCandidate: targetCandidate,
                                   moves: moves))
        }
        // a newer operation owns the geometry now; write nothing over it
        if reason == .superseded { return .superseded }
        guard isCurrent() else {
            return .acrossTrees(.degraded(candidateReason: .sizing(reason), restorationReason: nil,
                                          actualFrames: frames,
                                          progress: FrameSizingProgressReport(candidate: candidateProgress)),
                                untouched)
        }
        return restoreBoth(.sizing(reason), candidate: candidateProgress)
    }

    /// The source tree after a same-tree `mode`, within Max Splits, or why
    /// the drop refuses it. The drop and its preview both build it here.
    private func sameTreeCandidate(_ snapshot: TiledDragSnapshot,
                                   mode: TiledDragMode) -> Result<BSPTree, TiledDragRejection> {
        let targetID: CGWindowID?
        switch mode {
        case let .insert(id, _), let .swap(id): targetID = id
        case .resize, .crossMonitor: targetID = nil
        }
        guard targetID.map({ $0 != snapshot.draggedID
            && snapshot.context.memberIDs.contains($0) }) ?? true else {
            return .failure(.invalidTarget)
        }

        let candidate: BSPTree?
        switch mode {
        case let .insert(targetID, edge):
            candidate = snapshot.originalTree.candidateTree(
                draggedID: snapshot.draggedID, targetID: targetID,
                edge: edge, maxDepth: snapshot.context.maxDepth)
        case let .swap(targetID):
            let clone = snapshot.originalTree.deepClone()
            guard let dragged = clone.allWindows.first(where: { $0.windowID == snapshot.draggedID }),
                  let target = clone.allWindows.first(where: { $0.windowID == targetID }) else {
                return .failure(.invalidTarget)
            }
            clone.swap(dragged, target)
            candidate = clone
        case let .resize(frame):
            let clone = snapshot.originalTree.deepClone()
            guard let dragged = clone.allWindows.first(where: {
                $0.windowID == snapshot.draggedID
            }) else {
                return .failure(.invalidTarget)
            }
            clone.applyResizeDelta(for: dragged, newFrame: frame,
                                   in: snapshot.context.usableFrame,
                                   gap: snapshot.context.gap,
                                   padding: snapshot.context.padding)
            candidate = clone
        case .crossMonitor:
            // another screen's tree is the engine's to resolve
            return .failure(.noTarget)
        }
        guard let candidate else { return .failure(.maxDepthExceeded) }
        guard candidate.root.allLeavesRightToLeft().allSatisfy({
            $0.depth <= snapshot.context.maxDepth
        }) else {
            return .failure(.maxDepthExceeded)
        }
        return .success(candidate)
    }

    /// Where the dragged window lands for `plan`, from the same candidates
    /// and layouts the drop builds, without a single AX call. nil when the
    /// drop would restore. `target` is the release screen's side for an
    /// `.otherMonitor` plan.
    func previewFrame(_ snapshot: TiledDragSnapshot, plan: TiledDropPlan, swap: Bool,
                      target: TiledDragCrossTarget?) -> CGRect? {
        // frame checks only; nothing here reads or writes a window
        let attempt = FrameSizingAttempt(io: ioFactory([:]) { snapshot.generation })
        let layouts: [(HyprWindow, CGRect)]
        switch plan {
        case .none:
            return nil
        case let .sameTree(hit):
            let mode: TiledDragMode = swap
                ? .swap(targetID: hit.windowID) : .insert(targetID: hit.windowID, edge: hit.edge)
            guard case let .success(built) = sameTreeCandidate(snapshot, mode: mode),
                  case let .fits(candidate) = fit(built, context: snapshot.context, logs: false) else {
                return nil
            }
            layouts = candidate.layout(in: snapshot.context.usableFrame, gap: snapshot.context.gap,
                                       padding: snapshot.context.padding)
            guard valid(layouts, context: snapshot.context, attempt: attempt) else { return nil }
        case let .otherMonitor(hit):
            guard let target,
                  case let .success(built) = crossCandidates(snapshot, into: target, hit: hit,
                                                             swap: swap),
                  case let .fitted(_, arriving) = crossLayouts(built, snapshot: snapshot,
                                                               target: target, attempt: attempt,
                                                               logs: false) else { return nil }
            layouts = arriving.layouts
        }
        return layouts.first { $0.0.windowID == snapshot.draggedID }?.1
    }

    private struct CrossCandidates {
        let source: BSPTree
        let target: BSPTree
        let moves: [CGWindowID: Int]
        let placement: String
    }

    /// Both trees after a drop onto another monitor's tree, within each
    /// screen's Max Splits and with every member accounted for, or why the
    /// drop refuses them. A nil `hit` is an empty tree taking its root. The
    /// drop and its preview both build them here.
    private func crossCandidates(_ snapshot: TiledDragSnapshot, into target: TiledDragCrossTarget,
                                 hit: TiledDragTarget?,
                                 swap: Bool) -> Result<CrossCandidates, TiledDragRejection> {
        guard let dragged = snapshot.sourceTree.allWindows.first(where: {
            $0.windowID == snapshot.draggedID
        }) else { return .failure(.invalidTarget) }
        var moves: [CGWindowID: Int] = [dragged.windowID: target.context.workspace]
        let sourceCandidate: BSPTree?
        let targetCandidate: BSPTree?
        // why a nil target candidate is refused
        var refusal = TiledDragRejection.invalidTarget
        let placement: String
        if let hit {
            if swap {
                guard let swapped = target.tree.allWindows.first(where: {
                    $0.windowID == hit.windowID
                }) else { return .failure(.invalidTarget) }
                sourceCandidate = snapshot.originalTree.candidateTree(replacing: dragged.windowID,
                                                                      with: swapped)
                targetCandidate = target.tree.candidateTree(replacing: swapped.windowID, with: dragged)
                moves[swapped.windowID] = snapshot.context.workspace
                placement = "swap with \(swapped.windowID)"
            } else {
                sourceCandidate = snapshot.originalTree.candidateTree(removing: dragged.windowID)
                targetCandidate = target.tree.candidateTree(inserting: dragged, beside: hit.windowID,
                                                            edge: hit.edge,
                                                            maxDepth: target.context.maxDepth)
                refusal = .maxDepthExceeded
                placement = "\(hit.edge) of \(hit.windowID)"
            }
        } else {
            sourceCandidate = snapshot.originalTree.candidateTree(removing: dragged.windowID)
            targetCandidate = target.tree.candidateTree(rootedAt: dragged)
            placement = "root"
        }
        guard let sourceCandidate else { return .failure(.invalidTarget) }
        guard let targetCandidate else { return .failure(refusal) }
        // max splits holds for both screens, including a limit lowered
        // under an existing tree
        guard sourceCandidate.root.allLeavesRightToLeft().allSatisfy({
            $0.depth <= snapshot.context.maxDepth
        }), targetCandidate.root.allLeavesRightToLeft().allSatisfy({
            $0.depth <= target.context.maxDepth
        }) else {
            return .failure(.maxDepthExceeded)
        }
        let staying = Set(sourceCandidate.allWindows.map(\.windowID))
        let arriving = Set(targetCandidate.allWindows.map(\.windowID))
        guard staying.isDisjoint(with: arriving),
              staying.union(arriving) == snapshot.context.memberIDs.union(target.context.memberIDs),
              arriving.contains(dragged.windowID) else {
            return .failure(.invalidTarget)
        }
        return .success(CrossCandidates(source: sourceCandidate, target: targetCandidate,
                                        moves: moves, placement: placement))
    }

    /// one screen's judged tree and its layout
    private struct Fitted {
        let tree: BSPTree
        let layouts: [(HyprWindow, CGRect)]
    }

    private enum CrossLayouts {
        case fitted(source: Fitted, target: Fitted)
        /// `LayoutFit` refused one of the two trees: this window, its
        /// floor, and its slot in the tree as built
        case noRoom(CGWindowID, CGSize, CGSize)
        case invalid
    }

    /// Both screens' trees for `built`, each judged by `LayoutFit` as any
    /// drop is, the release screen first. Nothing is written until both fit.
    private func crossLayouts(_ built: CrossCandidates, snapshot: TiledDragSnapshot,
                              target: TiledDragCrossTarget, attempt: FrameSizingAttempt,
                              logs: Bool = true) -> CrossLayouts {
        var judged: [Fitted] = []
        for (tree, context) in [(built.target, target.context), (built.source, snapshot.context)] {
            switch fit(tree, context: context, logs: logs) {
            case let .fits(fitted):
                judged.append(Fitted(tree: fitted, layouts: fitted.layout(in: context.usableFrame,
                                                                          gap: context.gap,
                                                                          padding: context.padding)))
            case let .noRoom(window, min, slot):
                return .noRoom(window, min, slot)
            }
        }
        let (arriving, source) = (judged[0], judged[1])
        guard valid(source.layouts, memberIDs: Set(source.tree.allWindows.map(\.windowID)),
                    usableFrame: snapshot.context.usableFrame, gap: snapshot.context.gap,
                    attempt: attempt),
              valid(arriving.layouts, memberIDs: Set(arriving.tree.allWindows.map(\.windowID)),
                    usableFrame: target.context.usableFrame, gap: target.context.gap,
                    attempt: attempt) else { return .invalid }
        return .fitted(source: source, target: arriving)
    }

    private func isCurrent(_ snapshot: TiledDragSnapshot,
                           currentContext: () -> TiledDragContext?) -> Bool {
        currentContext() == snapshot.context
            && snapshot.sourceTree.structuralFingerprint() == snapshot.context.fingerprint
    }

    private func restore(_ snapshot: TiledDragSnapshot, reason: TiledDragFailure,
                         attempt: FrameSizingAttempt) -> TiledDragDropOutcome {
        let result = sizing(attempt).restore(
            originalFrames: snapshot.originalFrames,
            usableFrame: snapshot.context.restorationFrame ?? snapshot.context.usableFrame,
            gap: snapshot.context.gap,
            generation: snapshot.generation
        )
        switch result.verdict {
        case .accepted:
            return .rejectedRestored(reason: reason, actualFrames: result.actualFrames)
        case let .rejected(failure), let .unknown(failure):
            if failure == .superseded { return .superseded }
            // nothing ran a candidate here, so the only writes on record
            // are the rollback's own
            return .degraded(candidateReason: reason,
                             restorationReason: failure,
                             actualFrames: result.actualFrames,
                             progress: FrameSizingProgressReport(
                                restoration: result.progress,
                                restorationOverlaps: result.overlaps))
        }
    }

    /// Both trees back where they were: the source's originals, the dragged
    /// window's among them, then the release screen's. Each is verified
    /// against its own screen. Superseded work writes nothing more.
    private func restoreAcross(_ snapshot: TiledDragSnapshot, target: TiledDragCrossTarget,
                               targetOriginals: [CGWindowID: CGRect], reason: TiledDragFailure,
                               attempt: FrameSizingAttempt,
                               candidate: FrameSizingAttempt.Progress?,
                               cross: TiledDragCrossTree) -> TiledDragDropOutcome {
        let restorer = sizing(attempt)
        let source = restorer.restore(originalFrames: snapshot.originalFrames,
                                      usableFrame: snapshot.context.restorationFrame
                                          ?? snapshot.context.usableFrame,
                                      gap: snapshot.context.gap,
                                      generation: snapshot.generation)
        if source.verdict.failure == .superseded { return .superseded }
        let arriving = restorer.restore(originalFrames: targetOriginals,
                                        usableFrame: target.context.restorationFrame
                                            ?? target.context.usableFrame,
                                        gap: target.context.gap,
                                        generation: snapshot.generation)
        if arriving.verdict.failure == .superseded { return .superseded }
        let frames = source.actualFrames.merging(arriving.actualFrames) { first, _ in first }
        guard let failure = source.verdict.failure ?? arriving.verdict.failure else {
            return .acrossTrees(.rejectedRestored(reason: reason, actualFrames: frames), cross)
        }
        return .acrossTrees(.degraded(
            candidateReason: reason, restorationReason: failure, actualFrames: frames,
            progress: FrameSizingProgressReport(
                candidate: candidate ?? FrameSizingAttempt.Progress(),
                restoration: Self.merged(source.progress, arriving.progress),
                restorationOverlaps: source.overlaps + arriving.overlaps)), cross)
    }

    private enum Fit {
        /// the tree to write: `tree` itself when it already holds, else a
        /// copy with ratios moved or free axes flipped
        case fits(BSPTree)
        /// the window `LayoutFit` names, its floor, and its slot in `tree`
        /// as built. zero sizes when there is no slot to name
        case noRoom(CGWindowID, CGSize, CGSize)
    }

    /// `tree` judged by `LayoutFit` in `context` with the user policy, the
    /// rule every user action shares: ratios first, then free axes. The
    /// drag's own split is a user pin, so it never flips, and the user
    /// policy never drops a window. Only evidence floors refuse; a seeded
    /// one only steers a ratio that must move. `tree` is not changed. The
    /// live preview asks on every pointer move, so it passes `logs: false`.
    /// `turnsAxes: false` stops at step 1, ratios only, for a resize.
    private func fit(_ tree: BSPTree, context: TiledDragContext, logs: Bool = true,
                     turnsAxes: Bool = true) -> Fit {
        let verdict = LayoutFit.judge(LayoutFit.Request(
            tree: tree, rect: context.usableFrame, gap: context.gap, padding: context.padding,
            policy: .user, floor: floor, maxDepth: context.maxDepth))
        let slots = tree.layout(in: context.usableFrame, gap: context.gap, padding: context.padding)
        let conflict: CGWindowID?
        switch verdict {
        case let .fits(fitted):
            return .fits(fitted)
        case let .reshaped(reshaped, how):
            guard turnsAxes else {
                // the window furthest over its slot as built
                conflict = slots.max { overflow($0) < overflow($1) }?.0.windowID
                break
            }
            if logs {
                hyprLog(.notice, .tiling, "tiled drag: layout fit reshaped(\(how.rawValue)) "
                        + "ws\(context.workspace) windows=\(tree.allWindows.map(\.windowID))")
            }
            return .fits(reshaped)
        case let .refused(id):
            conflict = id
        case let .cannotFit(drop, _):
            // unreachable: the user policy never drops, and a drag never
            // floats a window. refuse if it ever comes
            assertionFailure("tiled drag: the user policy returned cannotFit")
            conflict = drop.first
        }
        // a refusal with no slot to name still refuses
        guard let id = conflict, case let (window, slot)? = slots.first(where: { $0.0.windowID == id }) else {
            return .noRoom(conflict ?? 0, .zero, .zero)
        }
        return .noRoom(id, floor(window).size, slot.size)
    }

    /// how far `slot`'s window's floor overflows it, on its worse axis
    private func overflow(_ slot: (HyprWindow, CGRect)) -> CGFloat {
        let min = floor(slot.0).size
        return Swift.max(min.width - slot.1.width, min.height - slot.1.height)
    }

    /// A resize the fit pulled all the way back: the user moved the dragged
    /// window's edge, and the fitted tree puts it back on its pre-drag slot
    /// within a point. A floor holds the split, so nothing would move.
    private func resizeHeldAtAFloor(_ snapshot: TiledDragSnapshot, built: BSPTree,
                                    fitted: BSPTree) -> Bool {
        let context = snapshot.context
        func slot(_ tree: BSPTree) -> CGRect? {
            tree.layout(in: context.usableFrame, gap: context.gap, padding: context.padding)
                .first { $0.0.windowID == snapshot.draggedID }?.1
        }
        guard let before = slot(snapshot.originalTree), let asked = slot(built),
              let given = slot(fitted) else { return false }
        func same(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.minX - b.minX) < 1 && abs(a.minY - b.minY) < 1
                && abs(a.maxX - b.maxX) < 1 && abs(a.maxY - b.maxY) < 1
        }
        return !same(asked, before) && same(given, before)
    }

    private func valid(_ layouts: [(HyprWindow, CGRect)], context: TiledDragContext,
                       attempt: FrameSizingAttempt) -> Bool {
        valid(layouts, memberIDs: context.memberIDs, usableFrame: context.usableFrame,
              gap: context.gap, attempt: attempt)
    }

    private func valid(_ layouts: [(HyprWindow, CGRect)], memberIDs: Set<CGWindowID>,
                       usableFrame: CGRect, gap: CGFloat,
                       attempt: FrameSizingAttempt) -> Bool {
        guard layouts.count == memberIDs.count,
              Set(layouts.map { $0.0.windowID }) == memberIDs else { return false }
        for (_, frame) in layouts {
            guard frame.origin.x.isFinite, frame.origin.y.isFinite,
                  frame.size.width.isFinite, frame.size.height.isFinite,
                  frame.size.width > 0, frame.size.height > 0 else { return false }
        }
        let targets = layouts.map {
            FrameSizingAttempt.Target(windowID: $0.0.windowID, frame: $0.1)
        }
        let frames = Dictionary(uniqueKeysWithValues: layouts.map { ($0.0.windowID, $0.1) })
        return attempt.validateFrames(targets: targets, actualFrames: frames,
                                      usableFrame: usableFrame,
                                      gap: gap).verdict == .accepted
    }

    private static func traced(_ value: CGFloat) -> String {
        String(format: "%g", Double(value))
    }

    private static func traced(_ rect: CGRect) -> String {
        "(\(traced(rect.minX)),\(traced(rect.minY)),\(traced(rect.width)),\(traced(rect.height)))"
    }

    /// Why accepted frames may not publish: a target whose setters did not
    /// all return success, or a readback that was not complete and stable.
    /// nil when the progress can publish. `FrameSizingAttempt` does not
    /// accept either today; this holds the drop to the same gate the trees use.
    static func unverifiedCommit(_ progress: FrameSizingAttempt.Progress) -> FrameSizingFailure? {
        guard !FrameSizingProgressReport(candidate: progress).candidateVerified else { return nil }
        if let unwritten = progress.targetIDs.first(where: { !progress.writesCompleted.contains($0) }) {
            return .writeFailed(unwritten, .failure)
        }
        return .attemptsExhausted
    }

    /// Two screens' attempts read as one: every target, every write, and a
    /// readback that is complete and stable only if both were.
    private static func merged(_ first: FrameSizingAttempt.Progress,
                               _ second: FrameSizingAttempt.Progress) -> FrameSizingAttempt.Progress {
        var both = first
        both.targetIDs += second.targetIDs
        both.possiblyWritten.formUnion(second.possiblyWritten)
        both.writesCompleted.formUnion(second.writesCompleted)
        both.timeoutShapedCannotComplete = first.timeoutShapedCannotComplete
            || second.timeoutShapedCannotComplete
        both.readbackComplete = first.readbackComplete && second.readbackComplete
        both.readbackStable = first.readbackStable && second.readbackStable
        return both
    }
}
