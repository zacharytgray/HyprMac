import Cocoa

struct FrameReadbackPoller {
    struct Conflict {
        let window: HyprWindow
        let allocated: CGRect
        let actual: CGSize
    }

    /// One window's evidence that it refused to shrink. Only produced when
    /// every guard in `learningRefusal` is satisfied, so a consumer may
    /// treat it as a constraint the app actually imposed.
    struct Observation {
        let window: HyprWindow
        let target: CGSize
        let actual: CGSize
        let widthConflict: Bool
        let heightConflict: Bool
        /// the window moved before it was sized: revealed from the hide
        /// corner or crossing from a screen too small. its refusal may be
        /// the crossing's, so it stays this window's and never becomes the
        /// app's hint (issue #43)
        var positionFirst = false
        /// a position-first window that also came up more than the
        /// undershoot tolerance short on the axis it did not refuse. it may
        /// not have settled, so the floor it teaches is provisional: it
        /// counts like any floor until the window takes a size below it.
        /// Orca, parked, then written 1064x1874 onto the portrait display,
        /// read back 1096x1429 and took 1064 on the retry 250 ms later.
        /// a refused axis still at its length from before the write counts
        /// too: Outlook, parked at 2544 and written 1268 wide, read back
        /// 2544 and took 2158 on the retry
        var unsettled = false
        /// the size the window stood at before the pass wrote it, when the
        /// caller handed the originals over
        var preWriteSize: CGSize?
    }

    /// One window's evidence that it keeps its own size on an axis: it moved
    /// where it was told and took the other axis, and on this one it stayed
    /// exactly as long as it was before the write. Same guards as
    /// `Observation`.
    struct FixedSizeObservation {
        let window: HyprWindow
        let axis: FixedSize.Axis
        let length: CGFloat
        let target: CGSize
        /// false when the other axis was already on target, so it can't show
        /// the app took the write. only a repeat counts then
        var proven = true
    }

    /// Why a window's apparent oversize teaches nothing. Each case is a
    /// reason the readback cannot be read as "this app refused to be that
    /// small", whatever the numbers say.
    enum LearningRefusal: String {
        /// a rollback to the original frames is not a tiling target
        case restorationPhase
        /// accepted geometry, or an attempt that gave up before a verdict
        case notRejected
        /// a write, cleanup or read error, or any other failure that is not
        /// a geometric refusal: the frames say nothing about size
        case ioFailure
        /// not all three setters returned success for this window
        case writesIncomplete
        /// a target went unread, or nothing settled
        case readbackIncomplete
        /// the window is not where it was told to go, so its size is stale
        case originMismatch
    }

    struct Result {
        let verdict: FrameSizingAttempt.Verdict
        let actualFrames: [CGWindowID: CGRect]
        let conflicts: [Conflict]
        let observations: [Observation]
        let accepted: [(HyprWindow, CGSize)]
        var progress = FrameSizingAttempt.Progress()
        var fixedSizes: [FixedSizeObservation] = []
        /// restored originals that overlap each other. restoration only,
        /// and a diagnostic rather than a failure — see
        /// `FrameSizingConfiguration.correspondenceOnly`.
        var overlaps: [FrameSizingOverlap] = []
    }

    private let configuration: FrameSizingConfiguration
    private let generation: () -> UInt64
    private let ioFactory: ([CGWindowID: HyprWindow], @escaping () -> UInt64) -> FrameSizingIO

    init(configuration: FrameSizingConfiguration = FrameSizingConfiguration(),
         generation: @escaping () -> UInt64 = { 0 },
         ioFactory: @escaping ([CGWindowID: HyprWindow], @escaping () -> UInt64) -> FrameSizingIO = FrameSizingIO.accessibility) {
        self.configuration = configuration
        self.generation = generation
        self.ioFactory = ioFactory
    }

    /// The same poller with the scale-change budget, for a pass that moves a
    /// window onto a screen with a different backing scale factor.
    func withScaleChangeBudget() -> FrameReadbackPoller {
        FrameReadbackPoller(configuration: configuration.withScaleChangeBudget,
                            generation: generation, ioFactory: ioFactory)
    }

    var deadline: TimeInterval { configuration.deadline }

    /// The clock its passes run on, the io's own, so a budget measured
    /// across passes spends the same time they do.
    var now: TimeInterval { ioFactory([:], generation).now() }

    /// Wait on the io's own clock, so a budget measured across passes
    /// counts the wait.
    func pause(_ interval: TimeInterval) { ioFactory([:], generation).sleep(interval) }

    /// The same poller with its deadline capped at `remaining`, what is
    /// left of the attempt's whole budget. Every budget this pass may grow
    /// by stays under the cap too.
    func withRemainingBudget(_ remaining: TimeInterval) -> FrameReadbackPoller {
        var capped = configuration
        capped.deadlineCap = remaining
        capped.deadline = min(configuration.deadline, remaining)
        return FrameReadbackPoller(configuration: capped, generation: generation, ioFactory: ioFactory)
    }

    /// A candidate pass. `originalFrames` are the frames the caller captured
    /// just before; with them a layout every window already stands on is
    /// accepted from the capture, without a write or a wait.
    func applyLayout(_ layouts: [(HyprWindow, CGRect)], usableFrame: CGRect,
                     gap: CGFloat, generation requestedGeneration: UInt64,
                     originalFrames: [CGWindowID: CGRect]? = nil) -> Result {
        applyLayout(layouts, usableFrame: usableFrame, gap: gap,
                    generation: requestedGeneration, configuration: configuration,
                    phase: .candidate, originalFrames: originalFrames)
    }

    /// A candidate pass where `positionFirstWindowIDs` move before they are
    /// sized: windows revealed from the hide corner, or crossing from a
    /// screen too small for their target. See `positionSettleWindowIDs`.
    func applyWorkspaceReveal(_ layouts: [(HyprWindow, CGRect)],
                              positionFirstWindowIDs: Set<CGWindowID>,
                              firstReadWindowIDs: Set<CGWindowID> = [],
                              stagingOrigins: [CGWindowID: CGPoint] = [:],
                              crossingSizes: [CGWindowID: CGSize] = [:],
                              inPlaceStagingOrigins: [CGWindowID: CGPoint] = [:],
                              usableFrame: CGRect, gap: CGFloat,
                              generation requestedGeneration: UInt64,
                              originalFrames: [CGWindowID: CGRect]? = nil) -> Result {
        var revealConfiguration = configuration
        revealConfiguration.positionSettleWindowIDs = positionFirstWindowIDs
        revealConfiguration.positionSettleFirstReadWindowIDs = firstReadWindowIDs
        revealConfiguration.stagingOrigins = stagingOrigins
        revealConfiguration.crossingSizes = crossingSizes
        revealConfiguration.inPlaceStagingOrigins = inPlaceStagingOrigins
        return applyLayout(layouts, usableFrame: usableFrame, gap: gap,
                           generation: requestedGeneration, configuration: revealConfiguration,
                           phase: .candidate, originalFrames: originalFrames)
    }

    /// `positionFirstWindowIDs`, `stagingOrigins`, `crossingSizes` and
    /// `inPlaceStagingOrigins` are windows going back to another screen, written the way a crossing
    /// candidate is: see `applyWorkspaceReveal`.
    func applyRestoration(_ layouts: [(HyprWindow, CGRect)], usableFrame: CGRect,
                          gap: CGFloat, generation requestedGeneration: UInt64,
                          positionFirstWindowIDs: Set<CGWindowID> = [],
                          stagingOrigins: [CGWindowID: CGPoint] = [:],
                          crossingSizes: [CGWindowID: CGSize] = [:],
                          inPlaceStagingOrigins: [CGWindowID: CGPoint] = [:]) -> Result {
        var strictConfiguration = configuration.restorationStrict
        strictConfiguration.positionSettleWindowIDs = positionFirstWindowIDs
        strictConfiguration.stagingOrigins = stagingOrigins
        strictConfiguration.crossingSizes = crossingSizes
        strictConfiguration.inPlaceStagingOrigins = inPlaceStagingOrigins
        // the rollback is the safety net: a refused candidate is undone by
        // it, and a rollback that fails leaves the candidate's frames under
        // the old tree. it returns as soon as its frames read back stable,
        // so the larger cap costs the happy path nothing.
        // its calls get the recovery's timeout too: a rollback runs right
        // after a write that timed out, while the app is still carrying it
        // out, and on 100 ms it timed out on the same window (issue #99)
        let recovery = strictConfiguration.withTimeoutRecoveryBudget
        strictConfiguration.deadline = max(strictConfiguration.deadline, recovery.deadline)
        strictConfiguration.perCallTimeout = recovery.perCallTimeout
        strictConfiguration.maximumAttempts = max(
            strictConfiguration.maximumAttempts,
            Int((strictConfiguration.deadline / strictConfiguration.pollInterval).rounded(.up)))
        return applyLayout(layouts, usableFrame: usableFrame, gap: gap,
                           generation: requestedGeneration, configuration: strictConfiguration,
                           phase: .restoration)
    }

    /// Windows the base deadline is sized for, and what each one past that
    /// adds. One deadline covered every setter and every readback sample of
    /// the whole key, so a workspace of eight healthy windows ran out of it
    /// on ordinary IPC latency and rolled back. Each window past the base
    /// gets two stable samples of its position and size at a slow app's
    /// read speed. At 80 ms, eight windows at 25 ms a read needed 0.8 s for
    /// two samples and had 0.76 s, so a pass timed out after a good capture.
    static let windowsInBaseBudget = 3
    static let slowReadCost: TimeInterval = 0.025
    static let perWindowBudget: TimeInterval = 2 * 2 * slowReadCost

    /// `configuration` with its deadline grown for `count` targets, and by
    /// the position settle each of the `positionFirst` targets may spend
    /// before its size goes out, and the sample limit grown with it. A
    /// reveal of two parked windows used to spend the whole base deadline
    /// in its write phase with both settles succeeding, time out before a
    /// single readback, roll the incumbent back over them, and get the same
    /// layout accepted by the recovery's retry a quarter second later.
    static func scaled(_ configuration: FrameSizingConfiguration, for count: Int,
                       positionFirst: Int = 0) -> FrameSizingConfiguration {
        let extra = Double(max(0, count - windowsInBaseBudget)) * perWindowBudget
            + Double(max(0, positionFirst)) * configuration.positionSettleBudget
        guard extra > 0 else { return configuration }
        var scaled = configuration
        scaled.deadline = configuration.capped(configuration.deadline + extra)
        // the settle cap is a third of the deadline; grown with it, three
        // settles that all hit their cap would eat the whole grown deadline
        // before a size or a readback. each settle keeps the cap it was
        // budgeted for
        scaled.positionSettleBudgetOverride = configuration.positionSettleBudget
        scaled.maximumAttempts = max(configuration.maximumAttempts,
                                     Int((scaled.deadline / configuration.pollInterval).rounded(.up)))
        return scaled
    }

    private func applyLayout(_ layouts: [(HyprWindow, CGRect)], usableFrame: CGRect,
                             gap: CGFloat, generation requestedGeneration: UInt64,
                             configuration baseConfiguration: FrameSizingConfiguration,
                             phase: FrameSizingPhase,
                             originalFrames: [CGWindowID: CGRect]? = nil) -> Result {
        let ids = layouts.map { $0.0.windowID }
        // a staged position-first window settles twice: see the writes
        let positionFirst = ids.filter { baseConfiguration.positionSettleWindowIDs.contains($0) }.count
            + ids.filter {
                baseConfiguration.positionSettleWindowIDs.contains($0)
                    && baseConfiguration.stagingOrigins[$0] != nil
            }.count
        let configuration = Self.scaled(baseConfiguration, for: layouts.count,
                                        positionFirst: positionFirst)
        let unstarted = FrameSizingAttempt.Progress(phase: phase, generation: requestedGeneration,
                                                    targetIDs: ids)
        guard generation() == requestedGeneration else {
            return Result(verdict: .unknown(.superseded), actualFrames: [:],
                          conflicts: [], observations: [], accepted: [], progress: unstarted)
        }
        guard !layouts.isEmpty else {
            return Result(verdict: .accepted, actualFrames: [:], conflicts: [],
                          observations: [], accepted: [], progress: unstarted)
        }
        if let duplicate = ids.first(where: { id in ids.filter { $0 == id }.count > 1 }) {
            return Result(verdict: .rejected(.duplicateWindowID(duplicate)),
                          actualFrames: [:], conflicts: [],
                          observations: [], accepted: [], progress: unstarted)
        }
        let windows = Dictionary(uniqueKeysWithValues: layouts.map { ($0.0.windowID, $0.0) })
        let attempt = FrameSizingAttempt(
            io: ioFactory(windows, generation),
            configuration: configuration
        )
        let targets = layouts.map { FrameSizingAttempt.Target(windowID: $0.0.windowID, frame: $0.1) }
        // a layout every window already stands on, within a point: the
        // capture that produced the originals is the first readback, a second
        // read has to agree with it, and then nothing is written and nothing
        // is waited for. the cached frames stay, since nothing moved
        if let originalFrames,
           let inPlace = attempt.alreadyApplied(targets: targets, originalFrames: originalFrames,
                                                usableFrame: usableFrame, gap: gap,
                                                generation: requestedGeneration),
           Self.standsStill(attempt.captureFrames(windowIDs: ids, generation: requestedGeneration),
                            as: originalFrames) {
            hyprLog(.debug, .tiling, "frame attempt: phase=\(phase.rawValue) gen=\(requestedGeneration) "
                    + "wids=\(ids) verdict=accepted in place — every window is already on its"
                    + " target in two reads, nothing written")
            return classify(inPlace, layouts: layouts, configuration: configuration)
        }
        if generation() == requestedGeneration {
            for (window, _) in layouts { window.cachedFrame = nil }
        }
        let raw = attempt.apply(
            targets: targets,
            usableFrame: usableFrame, gap: gap, generation: requestedGeneration,
            phase: phase
        )
        return classify(raw, layouts: layouts, configuration: configuration,
                        originalFrames: originalFrames ?? [:])
    }

    /// Whether a second read found every window exactly where the first
    /// one did. Two stable reads are what the verdict asks of a written
    /// frame; a layout taken as standing gets the same.
    static func standsStill(_ again: FrameSizingAttempt.Result, as first: [CGWindowID: CGRect]) -> Bool {
        guard case .accepted = again.verdict else { return false }
        return first.allSatisfy { again.actualFrames[$0.key] == $0.value }
    }

    /// The most a capture's deadline grows to, however many windows it
    /// reads: the whole budget of the forward passes it comes before.
    static let captureDeadlineCap: TimeInterval = PassBudget.total

    /// `configuration` for a capture of `count` windows. A capture reads
    /// every window's position and size one after another, so its deadline
    /// grows per window the way a pass's does. On the base 0.36 s, eight
    /// windows at 25 ms a read ran out before a single write, and every
    /// retry ran out the same way.
    static func captureConfiguration(_ configuration: FrameSizingConfiguration,
                                     for count: Int) -> FrameSizingConfiguration {
        var bounded = configuration
        let cap = max(configuration.deadline, captureDeadlineCap)
        bounded.deadlineCap = configuration.deadlineCap.map { min($0, cap) } ?? cap
        return scaled(bounded, for: count)
    }

    func captureFrames(_ windows: [HyprWindow], generation requestedGeneration: UInt64) -> FrameSizingAttempt.Result {
        var seen = Set<CGWindowID>()
        for window in windows where !seen.insert(window.windowID).inserted {
            return FrameSizingAttempt.Result(verdict: .unknown(.duplicateWindowID(window.windowID)),
                                             actualFrames: [:])
        }
        let windowMap = Dictionary(uniqueKeysWithValues: windows.map { ($0.windowID, $0) })
        return FrameSizingAttempt(io: ioFactory(windowMap, generation),
                                  configuration: Self.captureConfiguration(configuration, for: windows.count))
            .captureFrames(windowIDs: windows.map(\.windowID), generation: requestedGeneration)
    }

    @discardableResult
    func applyFinal(_ layouts: [(HyprWindow, CGRect)], usableFrame: CGRect,
                    gap: CGFloat, generation requestedGeneration: UInt64) -> Result {
        applyLayout(layouts, usableFrame: usableFrame, gap: gap,
                    generation: requestedGeneration, configuration: configuration,
                    phase: .adjusted)
    }

    private func classify(_ raw: FrameSizingAttempt.Result,
                          layouts: [(HyprWindow, CGRect)],
                          configuration: FrameSizingConfiguration,
                          originalFrames: [CGWindowID: CGRect] = [:]) -> Result {
        var conflicts: [Conflict] = []
        var observations: [Observation] = []
        var accepted: [(HyprWindow, CGSize)] = []
        var fixedSizes: [FixedSizeObservation] = []
        let phase = raw.progress.phase
        for (window, target) in layouts {
            guard let actual = raw.actualFrames[window.windowID] else { continue }
            if case .unknown = raw.verdict { continue }
            window.cachedFrame = actual
            // a rollback writes the frames the windows already had, so
            // nothing it reads back is evidence about a tiling target
            if phase == .restoration { continue }
            // cell rounding is not a min-size floor, so it must not teach
            // one. the boundary is the candidate overshoot tolerance
            // whatever configuration this pass ran under.
            let learnWidth = actual.width > target.width + self.configuration.sizeOvershootTolerance
            let learnHeight = actual.height > target.height + self.configuration.sizeOvershootTolerance
            // a window that rounds up by less than that passes its own match
            // and can still fail the pair or the screen: a terminal a cell
            // wider than its slot eats the gap. that pass gets the adjusted
            // layout, with room for the rounding, or the key rolled back and
            // rolled back again on every retile. the rounding is still not a
            // floor, so it teaches nothing.
            var aggregateRejection = false
            if case let .rejected(failure) = raw.verdict {
                switch failure {
                case .overlap, .gapViolation, .outsideUsableFrame: aggregateRejection = true
                default: break
                }
            }
            let adjustThreshold = aggregateRejection
                ? configuration.aggregateSafetySlack : self.configuration.sizeOvershootTolerance
            let widthConflict = actual.width > target.width + adjustThreshold
            let heightConflict = actual.height > target.height + adjustThreshold
            if widthConflict || heightConflict, case .rejected = raw.verdict {
                let refusal = Self.learningRefusal(windowID: window.windowID,
                                                   target: target, actual: actual,
                                                   verdict: raw.verdict, progress: raw.progress,
                                                   positionTolerance: configuration.positionTolerance)
                if refusal == nil {
                    conflicts.append(Conflict(window: window, allocated: target, actual: actual.size))
                    if learnWidth || learnHeight {
                        let positionFirst = configuration.positionSettleWindowIDs.contains(window.windowID)
                        let undershoot = self.configuration.sizeUndershootTolerance
                        let shortWidth = actual.width < target.width - undershoot
                        let shortHeight = actual.height < target.height - undershoot
                        let preWriteSize = originalFrames[window.windowID]?.size
                        let kept = Self.keptPreWriteAxes(before: preWriteSize, actual: actual.size,
                                                         widthConflict: learnWidth,
                                                         heightConflict: learnHeight)
                        observations.append(Observation(window: window, target: target.size,
                                                        actual: actual.size,
                                                        widthConflict: learnWidth,
                                                        heightConflict: learnHeight,
                                                        positionFirst: positionFirst,
                                                        unsettled: positionFirst
                                                            && ((learnWidth && shortHeight)
                                                                || (learnHeight && shortWidth)
                                                                || kept.width || kept.height),
                                                        preWriteSize: preWriteSize))
                    }
                }
                hyprLog(.debug, .tiling, "min evidence: wid=\(window.windowID) "
                        + "phase=\(phase.rawValue) "
                        + "target=\(Self.size(target.size)) actual=\(Self.size(actual.size)) "
                        + "axis=\(Self.axis(width: widthConflict, height: heightConflict)) "
                        + "written=\(raw.progress.possiblyWritten.contains(window.windowID)) "
                        + "complete=\(raw.progress.writesCompleted.contains(window.windowID)) "
                        + "stable=\(raw.progress.readbackStable) "
                        + "learn=\(refusal == nil) refused=\(refusal?.rawValue ?? "none") "
                        + "source=readback")
            } else if raw.verdict == .accepted {
                accepted.append((window, actual.size))
            }
            // a window moved before it was sized stood parked, maybe shrunk to
            // the corner screen, so its old length is not its own (issue #43)
            if case .rejected = raw.verdict, let original = originalFrames[window.windowID],
               !configuration.positionSettleWindowIDs.contains(window.windowID),
               Self.learningRefusal(windowID: window.windowID, target: target, actual: actual,
                                    verdict: raw.verdict, progress: raw.progress,
                                    positionTolerance: configuration.positionTolerance) == nil {
                let tolerance = self.configuration.sizeUndershootTolerance
                let proven = Self.fixedAxis(original: original.size, target: target.size,
                                            actual: actual.size, tolerance: tolerance)
                let axis = proven ?? Self.unprovenFixedAxis(original: original, target: target,
                                                            actual: actual, tolerance: tolerance)
                if let axis {
                    fixedSizes.append(FixedSizeObservation(
                        window: window, axis: axis,
                        length: axis == .width ? actual.width : actual.height, target: target.size,
                        proven: proven != nil))
                }
            }
        }
        return Result(verdict: raw.verdict, actualFrames: raw.actualFrames,
                      conflicts: conflicts, observations: observations,
                      accepted: accepted, progress: raw.progress, fixedSizes: fixedSizes,
                      overlaps: raw.overlaps)
    }

    /// The axis a window kept at its own length while it took the other:
    /// short of the target on it by more than `tolerance`, within a point of
    /// where it was before the write, and on target on the other axis after
    /// really moving there. A window still catching up has not taken the
    /// other axis yet, and one that stops short wherever it is asked (the
    /// portrait Terminal) does not stay at its old length, so neither is one.
    /// A kept length where the other axis was already on target, so it can't
    /// have moved there: a Screen Sharing window opened 850 wide in an 850 slot,
    /// locked to its aspect ratio, stays 530 tall in a 1300 tall slot. The move
    /// to its target origin shows the app is answering. A slow app could still
    /// catch up, so this only counts when the retry shows it again.
    static func unprovenFixedAxis(original: CGRect, target: CGRect, actual: CGRect,
                                  tolerance: CGFloat) -> FixedSize.Axis? {
        guard hypot(actual.minX - original.minX, actual.minY - original.minY) > tolerance else { return nil }
        func kept(_ original: CGFloat, _ target: CGFloat, _ actual: CGFloat) -> Bool {
            actual < target - tolerance && abs(actual - original) <= 1
        }
        if kept(original.width, target.width, actual.width),
           abs(actual.height - target.height) <= tolerance { return .width }
        if kept(original.height, target.height, actual.height),
           abs(actual.width - target.width) <= tolerance { return .height }
        return nil
    }

    /// The refused axes whose readback is, within a point, the size the
    /// window had before the write: the same rule `fixedAxis` uses. A floor
    /// taught on such an axis may be the old size and not the app's, so a
    /// position-first window's is provisional (`Observation.unsettled`).
    static func keptPreWriteAxes(before: CGSize?, actual: CGSize, widthConflict: Bool,
                                 heightConflict: Bool) -> (width: Bool, height: Bool) {
        guard let before else { return (false, false) }
        return (widthConflict && abs(actual.width - before.width) <= 1,
                heightConflict && abs(actual.height - before.height) <= 1)
    }

    static func fixedAxis(original: CGSize, target: CGSize, actual: CGSize,
                          tolerance: CGFloat) -> FixedSize.Axis? {
        func kept(_ original: CGFloat, _ target: CGFloat, _ actual: CGFloat) -> Bool {
            actual < target - tolerance && abs(actual - original) <= 1
        }
        func took(_ original: CGFloat, _ target: CGFloat, _ actual: CGFloat) -> Bool {
            abs(original - target) > tolerance && abs(actual - target) <= tolerance
        }
        if kept(original.width, target.width, actual.width),
           took(original.height, target.height, actual.height) { return .width }
        if kept(original.height, target.height, actual.height),
           took(original.width, target.width, actual.width) { return .height }
        return nil
    }

    /// Whether this window's oversize may teach a minimum, and if not, why
    /// not. Nil means the evidence is good: this window's setters all
    /// returned success, every target read back and settled, the window is
    /// at the origin it was given, and the attempt ended in a geometric
    /// refusal rather than an I/O error.
    ///
    /// The verdict is judged per window. An aggregate rejection names one
    /// id, but another window in the same pass can still have refused its
    /// own size, and a window whose own evidence fails a guard is skipped
    /// without silencing the rest.
    static func learningRefusal(windowID: CGWindowID, target: CGRect, actual: CGRect,
                                verdict: FrameSizingAttempt.Verdict,
                                progress: FrameSizingAttempt.Progress,
                                positionTolerance: CGFloat) -> LearningRefusal? {
        if progress.phase == .restoration { return .restorationPhase }
        guard case let .rejected(failure) = verdict else { return .notRejected }
        switch failure {
        case .noFittingSlot, .writeFailed, .readFailed, .cleanupFailed, .windowUnavailable,
             .duplicateWindowID, .invalidFrame, .superseded, .deadlineExceeded,
             .attemptsExhausted:
            return .ioFailure
        case .geometryMismatch, .outsideUsableFrame, .overlap, .gapViolation:
            break
        }
        guard progress.writesCompleted.contains(windowID) else { return .writesIncomplete }
        guard progress.readbackComplete, progress.readbackStable else { return .readbackIncomplete }
        guard abs(actual.minX - target.minX) <= positionTolerance,
              abs(actual.minY - target.minY) <= positionTolerance else { return .originMismatch }
        return nil
    }

    static func axis(width: Bool, height: Bool) -> String {
        switch (width, height) {
        case (true, true): return "width+height"
        case (true, false): return "width"
        case (false, true): return "height"
        case (false, false): return "none"
        }
    }

    private static func size(_ size: CGSize) -> String {
        String(format: "%gx%g", Double(size.width), Double(size.height))
    }

}
