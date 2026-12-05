import Cocoa
import XCTest
@testable import HyprMac

final class TilingEngineVerifiedLayoutTests: XCTestCase {
    func testParkedOriginalUsesPositionSettleBeforePortraitSizing() {
        let window = makeWindow(id: 899)
        let tree = BSPTree()
        XCTAssertTrue(tree.insert(window, maxDepth: 2))
        let usable = CGRect(x: -1080, y: -96, width: 1080, height: 1890)
        let parked = CGRect(x: 3439, y: 1347, width: 1064, height: 900)
        let target = tree.layout(in: usable, gap: TilingConfig.defaultGap,
                                 padding: TilingConfig.defaultOuterPadding)[0].1
        var frame = parked
        var destinationReady = false
        var writes: [String] = []
        var now: TimeInterval = 0
        let engine = TilingEngine(displayManager: DisplayManager(), frameSizingIOFactory: { _, generation in
            FrameSizingIO(
                setMessagingTimeout: { _, _ in .success },
                writeSize: { _, size, _ in
                    writes.append("size")
                    frame.size = CGSize(width: size.width,
                                        height: destinationReady ? size.height : min(size.height, 1528))
                    return .success
                },
                writePosition: { _, position, _ in writes.append("position"); frame.origin = position; return .success },
                readPosition: { _, _ in (.success, frame.origin) },
                readSize: { _, _ in (.success, frame.size) },
                now: { now }, sleep: { now += $0; destinationReady = true },
                currentGeneration: generation)
        })
        let generation = engine.beginLayoutGeneration()

        let outcome = engine.applyVerifiedLayout(tree, in: usable, generation: generation,
                                                 originalFrames: [899: parked])

        guard case .accepted = outcome else { return XCTFail("expected reveal to accept, got \(outcome)") }
        XCTAssertEqual(frame, target)
        XCTAssertEqual(writes, ["position", "size", "size"])
    }

    // MacBook 15:28:06: Todoist revealed from the corner onto the portrait
    // took the move, kept its 1064 width and taught a 1064 floor. this pins
    // today's behavior so a later fix changes it on purpose
    func testParkedRevealThatKeepsItsOldWidthStillRecordsAnObservedFloor() {
        let todoist = makeWindow(id: 35441)
        let messages = makeWindow(id: 58541)
        let tree = BSPTree()
        XCTAssertTrue(tree.insert(todoist, maxDepth: 2))
        XCTAssertTrue(tree.insert(messages, maxDepth: 2))
        let usable = CGRect(x: -1080, y: 845, width: 1080, height: 949)
        let originals: [CGWindowID: CGRect] = [
            35441: CGRect(x: 3439, y: 1341, width: 1064, height: 933),
            58541: CGRect(x: 3439, y: 1341, width: 1064, height: 933),
        ]
        let targets = Dictionary(uniqueKeysWithValues: tree.layout(
            in: usable, gap: TilingConfig.defaultGap,
            padding: TilingConfig.defaultOuterPadding).map { ($0.0.windowID, $0.1) })
        XCTAssertEqual(targets[35441], CGRect(x: -1072, y: 853, width: 528, height: 933))
        var frames = originals
        var moved = Set<CGWindowID>()
        var now: TimeInterval = 0
        // every original is on no screen, so both windows move first
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [] }),
                                  frameSizingIOFactory: { _, generation in
            FrameSizingIO(
                setMessagingTimeout: { _, _ in .success },
                writeSize: { id, size, _ in
                    // todoist ignores a size once it has moved
                    if !(id == 35441 && moved.contains(id)) { frames[id]?.size = size }
                    return .success
                },
                writePosition: { id, position, _ in
                    frames[id]?.origin = position; moved.insert(id); return .success
                },
                readPosition: { id, _ in (.success, frames[id]?.origin) },
                readSize: { id, _ in (.success, frames[id]?.size) },
                now: { now }, sleep: { now += $0 },
                currentGeneration: generation)
        })

        _ = engine.applyVerifiedLayout(tree, in: usable, generation: engine.beginLayoutGeneration(),
                                       originalFrames: originals)

        let entry = engine.knownMinimumSizes[35441]
        XCTAssertEqual(entry?.provenance, .observed)
        XCTAssertEqual(entry?.size.width, 1064)
    }

    // MARK: - the fit gate, user policy

    /// two windows side by side in 1000x600 whose floors hold in no shape:
    /// side by side too wide, stacked too tall
    private func gateFixture(floors: [CGWindowID: CGSize], standing: Bool = false)
        -> (engine: TilingEngine, tree: BSPTree, rect: CGRect, frames: () -> [CGWindowID: CGRect],
            writes: () -> Int) {
        let windows = [makeWindow(id: 71), makeWindow(id: 72)]
        let tree = BSPTree()
        for window in windows { XCTAssertTrue(tree.insert(window, maxDepth: 2)) }
        let rect = CGRect(x: 0, y: 0, width: 1000, height: 600)
        let plain = tree.layout(in: rect, gap: TilingConfig.defaultGap, padding: TilingConfig.defaultOuterPadding)
        var frames = Dictionary(uniqueKeysWithValues: plain.map { window, frame in
            (window.windowID, standing ? frame : CGRect(x: frame.minX + 40, y: frame.minY + 40,
                                                        width: 300, height: 300))
        })
        var writes = 0
        var now: TimeInterval = 0
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [] }),
                                  frameSizingIOFactory: { _, generation in
            FrameSizingIO(
                setMessagingTimeout: { _, _ in .success },
                writeSize: { id, size, _ in writes += 1; frames[id]?.size = size; return .success },
                writePosition: { id, position, _ in writes += 1; frames[id]?.origin = position; return .success },
                readPosition: { id, _ in (.success, frames[id]?.origin) },
                readSize: { id, _ in (.success, frames[id]?.size) },
                now: { now }, sleep: { now += $0 },
                currentGeneration: generation)
        })
        for window in windows {
            guard let floor = floors[window.windowID] else { continue }
            window.observedMinSize = floor
            window.minSizeProvenance = .observed
        }
        engine.primeMinimumSizes(windows)
        return (engine, tree, rect, { frames }, { writes })
    }

    /// neither stacked nor side by side holds both floors, so the judge
    /// would drop an incumbent. the pass still writes
    func testAnAutomaticPassThatWouldDropAnIncumbentStillWrites() {
        let f = gateFixture(floors: [71: CGSize(width: 600, height: 400), 72: CGSize(width: 600, height: 400)])

        _ = f.engine.applyVerifiedLayout(f.tree, in: f.rect, generation: f.engine.beginLayoutGeneration())

        XCTAssertGreaterThan(f.writes(), 0)
    }

    func testTimeoutShapedReadFailureRecoversExactLayoutAfterVerifiedRollback() {
        let fixture = timeoutRecoveryFixture(mode: .readTimeout)

        let outcome = fixture.engine.applyVerifiedLayout(
            fixture.tree, in: fixture.usable, generation: fixture.generation,
            originalFrames: fixture.originals
        )

        guard case let .accepted(frames, progress) = outcome else {
            return XCTFail("expected relaxed retry to succeed, got \(outcome)")
        }
        XCTAssertEqual(frames, fixture.targets)
        XCTAssertEqual(fixture.trace.candidateApplications, 2)
        XCTAssertEqual(fixture.trace.restorationApplications, 1)
        XCTAssertEqual(progress.candidate.targetIDs, [901])
        XCTAssertTrue(progress.candidateVerified)
        XCTAssertEqual(fixture.window.cachedFrame, fixture.targets[901])
        XCTAssertNil(fixture.window.observedMinSize)
        XCTAssertNil(fixture.engine.knownMinimumSizes[901])
        XCTAssertEqual(fixture.trace.maximumTimeout, 0.25, accuracy: 0.001)
        XCTAssertLessThan(fixture.trace.elapsed, 1.5)
    }

    func testTimeoutShapedPositionFailureRecoversOnlyAfterRollback() {
        let fixture = timeoutRecoveryFixture(mode: .positionTimeout)

        let outcome = fixture.engine.applyVerifiedLayout(
            fixture.tree, in: fixture.usable, generation: fixture.generation,
            originalFrames: fixture.originals
        )

        guard case .accepted = outcome else {
            return XCTFail("expected relaxed retry to succeed, got \(outcome)")
        }
        XCTAssertEqual(fixture.trace.candidateApplications, 2)
        XCTAssertEqual(fixture.trace.restorationApplications, 1)
        XCTAssertEqual(fixture.trace.frames, fixture.targets)
    }

    /// the retry the timeout recovery runs is a pass like any other: what
    /// it reads back about a window's floor is kept, or the admission retry
    /// 250 ms later writes the same refused frames again
    func testTheTimeoutRecoveryRetryKeepsTheMinimaItObserves() {
        let fixture = timeoutRecoveryFixture(mode: .positionTimeout)
        let floor = fixture.targets[901]!.width + 200
        fixture.trace.minWidth = floor

        let outcome = fixture.engine.applyVerifiedLayout(
            fixture.tree, in: fixture.usable, generation: fixture.generation,
            originalFrames: fixture.originals
        )

        guard case .rejectedRestored = outcome else {
            return XCTFail("expected the retry to be refused on the floor, got \(outcome)")
        }
        XCTAssertEqual(fixture.trace.candidateApplications, 2)
        XCTAssertEqual(fixture.engine.knownMinimumSizes[901]?.size.width, floor)
    }

    func testFailedTimeoutRecoveryUsesOneRelaxedRollbackToExactOriginals() {
        let fixture = timeoutRecoveryFixture(mode: .recoveryFails)

        let outcome = fixture.engine.applyVerifiedLayout(
            fixture.tree, in: fixture.usable, generation: fixture.generation,
            originalFrames: fixture.originals
        )

        guard case let .rejectedRestored(reason, frames, _) = outcome else {
            return XCTFail("expected failed recovery to restore, got \(outcome)")
        }
        XCTAssertEqual(reason, .writeFailed(901, .cannotComplete))
        XCTAssertEqual(frames, fixture.originals)
        XCTAssertEqual(fixture.trace.candidateApplications, 2)
        XCTAssertEqual(fixture.trace.restorationApplications, 2)
        XCTAssertLessThanOrEqual(fixture.trace.candidateApplications, 2)
        XCTAssertNil(fixture.window.observedMinSize)
    }

    /// a known minimum moves the first layouts off the tree's 50/50. the
    /// timeout recovery's retry writes and verifies those layouts, so the
    /// tree has to publish their ratios too, or intended rects, drag
    /// targeting and the next layout go on with the old split
    func testTimeoutRecoveryPublishesTheRatiosItVerified() {
        let left = makeWindow(id: 951)
        let right = makeWindow(id: 952)
        let tree = BSPTree()
        XCTAssertTrue(tree.insert(left, maxDepth: 3))
        XCTAssertTrue(tree.insert(right, maxDepth: 3))
        XCTAssertEqual(tree.root.splitRatio, 0.5)
        let usable = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        let originals: [CGWindowID: CGRect] = [
            951: CGRect(x: 8, y: 8, width: 700, height: 900),
            952: CGRect(x: 800, y: 8, width: 700, height: 900)
        ]
        var frames = originals
        var now: TimeInterval = 0
        var timedOut = false
        var rightWrites = 0
        let engine = TilingEngine(displayManager: DisplayManager(), frameSizingIOFactory: { _, generation in
            FrameSizingIO(
                setMessagingTimeout: { _, _ in .success },
                writeSize: { id, size, _ in frames[id]?.size = size; return .success },
                writePosition: { id, position, timeout in
                    // the right window's first move to its tile hangs to
                    // the messaging timeout, once
                    if id == 952, position != originals[952]!.origin {
                        rightWrites += 1
                        if !timedOut {
                            timedOut = true
                            now += timeout * 0.95
                            return .cannotComplete
                        }
                    }
                    frames[id]?.origin = position
                    return .success
                },
                readPosition: { id, _ in (.success, frames[id]?.origin) },
                readSize: { id, _ in (.success, frames[id]?.size) },
                now: { now }, sleep: { now += $0 }, currentGeneration: generation)
        })
        left.observedMinSize = CGSize(width: 1000, height: 0)
        left.minSizeProvenance = .observed
        engine.primeMinimumSizes([left, right])
        let generation = engine.beginLayoutGeneration()

        let outcome = engine.applyVerifiedLayout(tree, in: usable, generation: generation,
                                                 originalFrames: originals)

        guard case let .accepted(actual, progress) = outcome else {
            return XCTFail("expected the relaxed retry to accept, got \(outcome)")
        }
        XCTAssertTrue(timedOut)
        XCTAssertEqual(rightWrites, 2, "the candidate and the relaxed retry")
        XCTAssertTrue(progress.candidateVerified)
        XCTAssertGreaterThanOrEqual(actual[951]?.width ?? 0, 1000)
        let published = Dictionary(uniqueKeysWithValues: tree.layout(
            in: usable, gap: TilingConfig.defaultGap, padding: TilingConfig.defaultOuterPadding
        ).map { ($0.0.windowID, $0.1) })
        XCTAssertEqual(published, actual)
        XCTAssertGreaterThan(tree.root.splitRatio, 0.5)
    }

    func testImmediateCannotCompleteDoesNotEnterTimeoutRecovery() {
        let fixture = timeoutRecoveryFixture(mode: .immediateReadFailure)

        let outcome = fixture.engine.applyVerifiedLayout(
            fixture.tree, in: fixture.usable, generation: fixture.generation,
            originalFrames: fixture.originals
        )

        guard case .rejectedRestored = outcome else {
            return XCTFail("expected ordinary rejection, got \(outcome)")
        }
        XCTAssertEqual(fixture.trace.candidateApplications, 1)
        XCTAssertEqual(fixture.trace.restorationApplications, 1)
        // only the rollback calls on the recovery's 250 ms (issue #99). the
        // candidate ran once, so no retry did
        XCTAssertEqual(fixture.trace.maximumTimeout, 0.25, accuracy: 0.001)
    }

    func testCleanupCannotCompleteDoesNotEnterTimeoutRecovery() {
        let fixture = timeoutRecoveryFixture(mode: .cleanupFailure)

        let outcome = fixture.engine.applyVerifiedLayout(
            fixture.tree, in: fixture.usable, generation: fixture.generation,
            originalFrames: fixture.originals
        )

        guard case .rejectedRestored = outcome else {
            return XCTFail("expected cleanup rejection, got \(outcome)")
        }
        XCTAssertEqual(fixture.trace.candidateApplications, 1)
        XCTAssertEqual(fixture.trace.restorationApplications, 1)
    }

    func testFailedFirstRollbackDoesNotEnterTimeoutRecovery() {
        let fixture = timeoutRecoveryFixture(mode: .rollbackFails)

        let outcome = fixture.engine.applyVerifiedLayout(
            fixture.tree, in: fixture.usable, generation: fixture.generation,
            originalFrames: fixture.originals
        )

        guard case .degraded = outcome else {
            return XCTFail("expected degraded rollback, got \(outcome)")
        }
        XCTAssertEqual(fixture.trace.candidateApplications, 1)
        XCTAssertEqual(fixture.trace.restorationApplications, 1)
    }

    func testSupersededTimeoutRecoveryDoesNotAttemptAnotherRollback() {
        let fixture = timeoutRecoveryFixture(mode: .readTimeout)
        fixture.trace.onSecondCandidate = { _ = fixture.engine.beginLayoutGeneration() }

        let outcome = fixture.engine.applyVerifiedLayout(
            fixture.tree, in: fixture.usable, generation: fixture.generation,
            originalFrames: fixture.originals
        )

        guard case let .degraded(reason, restoration, attempted, _, _) = outcome else {
            return XCTFail("expected superseded recovery, got \(outcome)")
        }
        XCTAssertEqual(reason, .superseded)
        XCTAssertNil(restoration)
        XCTAssertFalse(attempted)
        XCTAssertEqual(fixture.trace.candidateApplications, 2)
        XCTAssertEqual(fixture.trace.restorationApplications, 1)
    }

    func testCellQuantizedWindowTilesWithoutRestoringSiblings() {
        let first = makeWindow(id: 501)
        let second = makeWindow(id: 502)
        let tree = BSPTree()
        XCTAssertTrue(tree.insert(first, maxDepth: 3))
        XCTAssertTrue(tree.insert(second, maxDepth: 3))

        let usable = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let originals: [CGWindowID: CGRect] = [
            501: CGRect(x: 40, y: 40, width: 440, height: 620),
            502: CGRect(x: 520, y: 40, width: 440, height: 620)
        ]
        let trace = QuantizingSizingTrace(frames: originals, quantizedWindowID: 501)
        let engine = TilingEngine(
            displayManager: DisplayManager(),
            frameSizingIOFactory: { _, generation in trace.io(generation: generation) }
        )

        let generation = engine.beginLayoutGeneration()
        let outcome = engine.applyVerifiedLayout(tree, in: usable, generation: generation)

        guard case let .accepted(actualFrames, _) = outcome else {
            return XCTFail("expected accepted quantized layout, got \(outcome)")
        }
        let targets = Dictionary(uniqueKeysWithValues: tree.layout(
            in: usable, gap: engine.gapSize, padding: engine.outerPadding
        ).map { ($0.0.windowID, $0.1) })
        XCTAssertEqual(actualFrames[501]?.width, targets[501].map { $0.width - 6 })
        XCTAssertEqual(actualFrames[502], targets[502])
        XCTAssertEqual(trace.restorationStarts, 0)
    }

    func testCellRoundedUpWindowTilesWithoutRestoringSiblings() {
        let first = makeWindow(id: 511)
        let second = makeWindow(id: 512)
        let tree = BSPTree()
        XCTAssertTrue(tree.insert(first, maxDepth: 3))
        XCTAssertTrue(tree.insert(second, maxDepth: 3))

        let usable = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let originals: [CGWindowID: CGRect] = [
            511: CGRect(x: 40, y: 40, width: 440, height: 620),
            512: CGRect(x: 520, y: 40, width: 440, height: 620)
        ]
        // whole-cell rounding the other way: one point wider, eight taller
        let trace = QuantizingSizingTrace(frames: originals, quantizedWindowID: 511,
                                          quantizationDelta: CGSize(width: 1, height: 8))
        let engine = TilingEngine(
            displayManager: DisplayManager(),
            frameSizingIOFactory: { _, generation in trace.io(generation: generation) }
        )

        let generation = engine.beginLayoutGeneration()
        let outcome = engine.applyVerifiedLayout(tree, in: usable, generation: generation)

        guard case let .accepted(actualFrames, _) = outcome else {
            return XCTFail("expected accepted rounded-up layout, got \(outcome)")
        }
        let targets = Dictionary(uniqueKeysWithValues: tree.layout(
            in: usable, gap: engine.gapSize, padding: engine.outerPadding
        ).map { ($0.0.windowID, $0.1) })
        XCTAssertEqual(actualFrames[511]?.width, targets[511].map { $0.width + 1 })
        XCTAssertEqual(actualFrames[511]?.height, targets[511].map { $0.height + 8 })
        XCTAssertEqual(actualFrames[512], targets[512])
        XCTAssertEqual(trace.restorationStarts, 0)
        XCTAssertNil(first.observedMinSize)
        XCTAssertEqual(tree.allWindows.map(\.windowID).sorted(), [511, 512])
    }

    func testRoundedUpWindowThatReachesItsNeighbourIsNotPublished() {
        let first = makeWindow(id: 521)
        let second = makeWindow(id: 522)
        let tree = BSPTree()
        XCTAssertTrue(tree.insert(first, maxDepth: 3))
        XCTAssertTrue(tree.insert(second, maxDepth: 3))

        let usable = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let originals: [CGWindowID: CGRect] = [
            521: CGRect(x: 40, y: 40, width: 440, height: 620),
            522: CGRect(x: 520, y: 40, width: 440, height: 620)
        ]
        // 16 pt wider than asked: through the 8 pt gap and 8 pt into the
        // window next door, all of it inside the per-window size allowance
        let trace = QuantizingSizingTrace(frames: originals, quantizedWindowID: 521,
                                          quantizationDelta: CGSize(width: 16, height: 0))
        let engine = TilingEngine(
            displayManager: DisplayManager(),
            frameSizingIOFactory: { _, generation in trace.io(generation: generation) }
        )

        let generation = engine.beginLayoutGeneration()
        let outcome = engine.applyVerifiedLayout(tree, in: usable, generation: generation)

        guard case let .degraded(candidateReason, _, _, _, _) = outcome else {
            return XCTFail("expected the overlapping layout to be refused, got \(outcome)")
        }
        XCTAssertEqual(candidateReason, .overlap(521, 522))
        XCTAssertNil(first.observedMinSize, "an aggregate refusal is not a refused size")
        XCTAssertNil(second.observedMinSize)
    }

    func testAdjustedPassFailureRestoresOriginalFramesAndRatiosOnce() {
        let first = makeWindow(id: 1)
        let second = makeWindow(id: 2)
        let tree = BSPTree()
        XCTAssertTrue(tree.insert(first, maxDepth: 3))
        XCTAssertTrue(tree.insert(second, maxDepth: 3))

        let usable = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let originals: [CGWindowID: CGRect] = [
            1: CGRect(x: 40, y: 40, width: 440, height: 620),
            2: CGRect(x: 520, y: 40, width: 440, height: 620)
        ]
        let trace = SizingTrace(frames: originals)
        let engine = TilingEngine(
            displayManager: DisplayManager(),
            frameSizingIOFactory: { _, generation in trace.io(generation: generation) }
        )

        let initialRatio = tree.root.splitRatio
        let generation = engine.beginLayoutGeneration()
        let outcome = engine.applyVerifiedLayout(tree, in: usable, generation: generation)

        guard case .rejectedRestored = outcome else {
            return XCTFail("expected rejected layout with verified restoration, got \(outcome)")
        }
        XCTAssertEqual(tree.root.splitRatio, initialRatio, accuracy: 0.001)
        XCTAssertEqual(trace.frames, originals)
        XCTAssertEqual(trace.failedWrites, 1)
        XCTAssertEqual(trace.restoreApplications, 1)
    }

    func testDegradedOutcomeKeepsCandidateAndRestorationFailures() {
        let first = makeWindow(id: 1)
        let second = makeWindow(id: 2)
        let tree = BSPTree()
        XCTAssertTrue(tree.insert(first, maxDepth: 3))
        XCTAssertTrue(tree.insert(second, maxDepth: 3))

        let usable = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let trace = SizingTrace(frames: [
            1: CGRect(x: 40, y: 40, width: 440, height: 620),
            2: CGRect(x: 520, y: 40, width: 440, height: 620)
        ], restorationError: .notImplemented)
        let engine = TilingEngine(
            displayManager: DisplayManager(),
            frameSizingIOFactory: { _, generation in trace.io(generation: generation) }
        )

        let generation = engine.beginLayoutGeneration()
        let outcome = engine.applyVerifiedLayout(tree, in: usable, generation: generation)
        let reasons = degradedReasons(outcome)

        XCTAssertEqual(reasons.candidate, .writeFailed(1, .cannotComplete))
        XCTAssertEqual(reasons.restoration, .writeFailed(1, .notImplemented))
        XCTAssertTrue(reasons.attempted)
    }

    func testAcceptedLayoutCarriesCompleteWritesAndAStableReadback() {
        let first = makeWindow(id: 571)
        let second = makeWindow(id: 572)
        let tree = BSPTree()
        XCTAssertTrue(tree.insert(first, maxDepth: 3))
        XCTAssertTrue(tree.insert(second, maxDepth: 3))
        let engine = TilingEngine(displayManager: DisplayManager(),
                                  frameSizingIOFactory: acceptingFrameSizingIOFactory())

        let generation = engine.beginLayoutGeneration()
        let outcome = engine.applyVerifiedLayout(tree, in: CGRect(x: 0, y: 0, width: 1000, height: 700),
                                                 generation: generation)

        guard case let .accepted(_, progress) = outcome else {
            return XCTFail("expected accepted layout, got \(outcome)")
        }
        // this is what the publication gate reads
        XCTAssertEqual(Set(progress.candidate.targetIDs), [571, 572])
        XCTAssertEqual(progress.candidate.writesCompleted, [571, 572])
        XCTAssertTrue(progress.candidate.readbackComplete)
        XCTAssertTrue(progress.candidate.readbackStable)
        XCTAssertTrue(progress.candidateFullyWritten)
        XCTAssertNil(progress.restoration)
    }

    func testRestoredOverlappingOriginalsAreVerifiedAndReportedSeparately() {
        let first = makeWindow(id: 581)
        let second = makeWindow(id: 582)
        let tree = BSPTree()
        XCTAssertTrue(tree.insert(first, maxDepth: 3))
        XCTAssertTrue(tree.insert(second, maxDepth: 3))

        let usable = CGRect(x: 0, y: 0, width: 1000, height: 700)
        // both windows sit on the same spot, the way an untiled newcomer sits
        // over the incumbent it was admitted next to
        let stacked = CGRect(x: 40, y: 40, width: 400, height: 300)
        let trace = CappedSizingTrace(frames: [581: stacked, 582: stacked],
                                      cappedWindowID: 581,
                                      cap: CGSize(width: 400, height: 300))
        let engine = TilingEngine(
            displayManager: DisplayManager(),
            frameSizingIOFactory: { _, generation in trace.io(generation: generation) }
        )

        let generation = engine.beginLayoutGeneration()
        let outcome = engine.applyVerifiedLayout(tree, in: usable, generation: generation)

        guard case let .rejectedRestored(_, actualFrames, progress) = outcome else {
            return XCTFail("expected verified restoration, got \(outcome)")
        }
        XCTAssertEqual(actualFrames[581], stacked)
        XCTAssertEqual(actualFrames[582], stacked)
        XCTAssertEqual(progress.restorationOverlaps,
                       [FrameSizingOverlap(first: 581, second: 582)],
                       "the overlap is reported, not treated as a failed rollback")
        XCTAssertEqual(progress.restoration?.writesCompleted, [581, 582])
    }

    func testKeyboardSwapReturnsFalseAndRestoresTreeAfterUnknownRead() throws {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            throw XCTSkip("no NSScreen available — swap integration requires a display")
        }
        let first = makeWindow(id: 11)
        let second = makeWindow(id: 12)
        let trace = OneUnknownReadTrace()
        let engine = TilingEngine(
            displayManager: DisplayManager(),
            frameSizingIOFactory: { _, generation in trace.io(generation: generation) }
        )
        _ = engine.seedTree([first, second], onWorkspace: 1, screen: screen)
        let tree = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen))
        let originalOrder = tree.allWindows.map(\.windowID)
        trace.frames = Dictionary(uniqueKeysWithValues: tree.layout(
            in: engine.displayManager.cgRect(for: screen),
            gap: engine.gapSize,
            padding: engine.outerPadding
        ).map { ($0.0.windowID, $0.1) })

        let accepted = engine.swapWindows(first, second, onWorkspace: 1, screen: screen)

        XCTAssertFalse(accepted)
        XCTAssertEqual(tree.allWindows.map(\.windowID), originalOrder)
        XCTAssertEqual(trace.failedReads, 1)
        XCTAssertEqual(trace.restorationStarts, 1)
    }

    func testSwapReturnsFalseAndRestoresTreeAfterUnknownRead() throws {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            throw XCTSkip("no NSScreen available — swap requires a display")
        }
        let first = makeWindow(id: 21)
        let second = makeWindow(id: 22)
        let trace = OneUnknownReadTrace()
        let engine = TilingEngine(
            displayManager: DisplayManager(),
            frameSizingIOFactory: { _, generation in trace.io(generation: generation) }
        )
        _ = engine.seedTree([first, second], onWorkspace: 1, screen: screen)
        let tree = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen))
        let originalOrder = tree.allWindows.map(\.windowID)
        let originals = Dictionary(uniqueKeysWithValues: tree.layout(
            in: engine.displayManager.cgRect(for: screen),
            gap: engine.gapSize,
            padding: engine.outerPadding
        ).map { ($0.0.windowID, $0.1) })
        trace.frames = originals

        let accepted = engine.swapWindows(first, second, onWorkspace: 1, screen: screen)

        XCTAssertFalse(accepted)
        XCTAssertEqual(tree.allWindows.map(\.windowID), originalOrder)
        XCTAssertEqual(trace.frames, originals)
        XCTAssertEqual(trace.failedReads, 1)
        XCTAssertEqual(trace.restorationStarts, 1)
    }

    func testOrdinaryLayoutEntryPointsRestoreFramesAfterUnknownRead() throws {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            throw XCTSkip("ordinary layout integration requires a display")
        }
        let rect = CGRect(x: 30, y: 40, width: 900, height: 620)

        for entryPoint in OrdinaryEntryPoint.allCases {
            let first = makeWindow(id: entryPoint.baseID)
            let second = makeWindow(id: entryPoint.baseID + 1)
            let trace = OneUnknownReadTrace()
            let engine = TilingEngine(
                displayManager: DisplayManager(),
                frameSizingIOFactory: { _, generation in trace.io(generation: generation) }
            )
            let prepared = engine.seedTree([first, second], onWorkspace: 1, screen: screen)
            // a little off their slots: a layout the windows already stand
            // on is accepted from the capture and writes nothing
            let originals = Dictionary(uniqueKeysWithValues: prepared.map {
                ($0.0.windowID, $0.1.insetBy(dx: 5, dy: 5))
            })
            trace.frames = originals

            switch entryPoint {
            case .tileWindows:
                engine.tileWindows([first, second], onWorkspace: 1, screen: screen)
            case .tileScratchpad:
                _ = engine.tileScratchpad([first, second], id: .main, screen: screen, in: rect)
            case .tileWindowsWithNewcomer:
                let third = makeWindow(id: entryPoint.baseID + 2)
                trace.frames[third.windowID] = CGRect(x: 100, y: 100, width: 300, height: 300)
                engine.tileWindows([first, second, third], onWorkspace: 1, screen: screen)
            case .swapWindows:
                XCTAssertFalse(engine.swapWindows(first, second, onWorkspace: 1, screen: screen))
            }

            XCTAssertEqual(trace.frames.filter { originals[$0.key] != nil }, originals,
                           "\(entryPoint) must restore actual pre-write frames")
            XCTAssertEqual(trace.restorationStarts, 1,
                           "\(entryPoint) must perform one verified restoration")
        }
    }

    func testFailedDirectMutationsRestoreTreeStateAndFrames() throws {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            throw XCTSkip("direct mutation integration requires a display")
        }

        for mutation in DirectMutation.allCases {
            let first = makeWindow(id: mutation.baseID)
            let second = makeWindow(id: mutation.baseID + 1)
            let trace = OneUnknownReadTrace()
            let engine = TilingEngine(
                displayManager: DisplayManager(),
                frameSizingIOFactory: { _, generation in trace.io(generation: generation) }
            )
            let prepared = engine.seedTree([first, second], onWorkspace: 1, screen: screen)
            let tree = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen))
            let originals = Dictionary(uniqueKeysWithValues: prepared.map { ($0.0.windowID, $0.1) })
            trace.frames = originals
            let ratio = tree.root.splitRatio
            let userSetRatio = tree.root.userSetRatio
            let splitOverride = tree.root.splitOverride

            switch mutation {
            case .toggleSplit:
                engine.toggleSplit(first, onWorkspace: 1, screen: screen)
            case .resizeInDirection:
                engine.resizeInDirection(first, direction: .right, onWorkspace: 1, screen: screen)
            }

            XCTAssertEqual(tree.root.splitRatio, ratio, accuracy: 0.001, "\(mutation)")
            XCTAssertEqual(tree.root.userSetRatio, userSetRatio, "\(mutation)")
            XCTAssertEqual(tree.root.splitOverride, splitOverride, "\(mutation)")
            XCTAssertEqual(trace.frames, originals, "\(mutation)")
            XCTAssertEqual(trace.restorationStarts, 1, "\(mutation)")
        }
    }

    /// Every reentrant engine change that invalidates what a layout in
    /// flight was computed from must supersede it, and none of them may roll
    /// back to frames the change has already made stale. A force insert the
    /// tree refuses is the exception, and says why inline.
    func testReentrantStateChangesSupersedeActiveLayoutWithoutOldRollback() throws {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            throw XCTSkip("generation integration requires a display")
        }

        for change in ReentrantStateChange.allCases {
            let first = makeWindow(id: change.baseID)
            let second = makeWindow(id: change.baseID + 1)
            let trace = ReentrantMutationTrace()
            let engine = TilingEngine(
                displayManager: DisplayManager(),
                frameSizingIOFactory: { _, generation in trace.io(generation: generation) }
            )
            let prepared = engine.seedTree([first, second], onWorkspace: 1, screen: screen)
            // a little off the slots: the mutation fires on the first read
            // after a write, and a layout already in place writes nothing
            trace.frames = Dictionary(uniqueKeysWithValues: prepared.map {
                ($0.0.windowID, $0.1.insetBy(dx: 5, dy: 5))
            })
            if change == .forceInsertNoFit {
                engine.maxSplitsPerMonitor[screen.localizedName] = 0
            }
            trace.onFirstRead = {
                switch change {
                case .gap: engine.gapSize += 1
                case .padding: engine.outerPadding += 1
                case .removeWindow: engine.removeWindowID(second.windowID)
                case .display: engine.handleDisplayChange(currentScreens: [], homeScreenForWorkspace: { _ in nil })
                case .toggleSplit:
                    engine.toggleSplit(first, onWorkspace: 1, screen: screen)
                case .forceInsertNoFit:
                    _ = engine.forceInsertWindow(
                        makeWindow(id: change.baseID + 2), toWorkspace: 1, on: screen
                    )
                }
            }

            let accepted = engine.swapWindows(first, second, onWorkspace: 1, screen: screen)

            // a refused force insert is the one change that changes nothing:
            // the candidate is private and discarded and no generation is
            // spent, so the layout in flight is still describing the truth and is left to finish. Every other
            // change here mutates something the layout was computed from.
            XCTAssertEqual(accepted, change == .forceInsertNoFit,
                           "\(change) supersession")
            XCTAssertEqual(trace.restorationStarts, 0, "\(change) must not restore stale frames")
        }
    }

    func testHiddenOriginalsAreNotRestoredAfterUnknownCandidateRead() {
        assertHiddenOriginalsAreNotRestored(
            mode: .unknownRead,
            expectedReason: .readFailed(401, .cannotComplete)
        )
    }

    func testHiddenOriginalsAreNotRestoredAfterCandidateDeadline() {
        assertHiddenOriginalsAreNotRestored(
            mode: .deadline,
            expectedReason: .deadlineExceeded
        )
    }

    // a position that never lands on target no longer holds the size back
    // until the deadline. the settle budget runs out, the sizes go out, and
    // the readback refuses the frames
    func testHiddenOriginalsAreNotRestoredAfterKnownPositionRefusal() {
        let fixture = hiddenOriginalFixture(mode: .positionRefusal)

        let outcome = fixture.engine.applyVerifiedLayout(
            fixture.tree, in: fixture.usable, generation: fixture.generation
        )
        let reasons = degradedReasons(outcome)

        XCTAssertEqual(reasons.candidate, .geometryMismatch(401))
        XCTAssertEqual(reasons.restoration, .outsideUsableFrame(401))
        XCTAssertFalse(reasons.attempted, "the hidden original must not be restored")
        XCTAssertEqual(fixture.trace.sizeWriteCount, 4,
                       "each window was sized once its settle budget ran out")
        XCTAssertTrue(fixture.trace.hiddenPositionWrites.isEmpty)
        XCTAssertTrue(fixture.trace.frames.values.allSatisfy { fixture.usable.contains($0) },
                      "the candidate writes stay visible")
    }

    // MARK: - the no-fit outcome

    /// three parked tiles revealed side by side, where 1 and 2 cannot share
    /// the screen any way. the refusals teach the floors, the follow-up
    /// leaves out the fewest, and the tiles left do not overlap
    func testParkedRevealWhereNothingFitsDropsOneAndLeavesNoTileOverlap() {
        let rig = ParkedRevealRig([1: CGSize(width: 600, height: 500), 2: CGSize(width: 600, height: 500),
                                   3: CGSize(width: 200, height: 150)])

        _ = rig.reveal()

        let kept = rig.treeIDs
        XCTAssertEqual(kept.count, 2, "one window left out: \(kept)")
        XCTAssertTrue(kept.contains(3))
        XCTAssertFalse(kept.contains(1) && kept.contains(2), "1 and 2 never share the screen")
        XCTAssertTrue(rig.tileOverlaps().isEmpty, "no two tiles overlap: \(rig.tileFrames)")
    }

    /// side by side is refused, then the stacked re-ask is refused on 1's
    /// height. the parked originals refuse the rollback, and the follow-up
    /// asks again with that height: the stack it writes lands
    func testParkedRefusalReasksAndStacksWithinTheBudget() {
        let rig = ParkedRevealRig([1: CGSize(width: 600, height: 400), 2: CGSize(width: 600, height: 200)])

        var lines: [String] = []
        lines = loggedLines { _ = rig.reveal() }

        XCTAssertEqual(rig.treeIDs, [1, 2], "nothing dropped")
        XCTAssertTrue(rig.engine.unverifiedLayouts.isEmpty, "the follow-up's stack was accepted")
        XCTAssertEqual(rig.tree?.root.direction(for: rig.rect), .vertical)
        XCTAssertTrue(rig.tileOverlaps().isEmpty, "no two tiles overlap: \(rig.tileFrames)")
        XCTAssertTrue(lines.contains { $0.contains("source=parkedFollowUp") }, "the follow-up asked")
    }

    /// side by side is refused, and the stacked re-ask spends the budget
    /// on its last size write, so it times out unread. a timeout teaches
    /// nothing, so the follow-up does as next: nothing dropped, the key
    /// stays unverified, and the next pass fixes the frames
    func testParkedFollowUpAfterATimeoutDropsNothing() {
        let rig = ParkedRevealRig([1: CGSize(width: 600, height: 400), 2: CGSize(width: 600, height: 200)])
        rig.spendBudgetAfterSizeWrites = 8

        var lines: [String] = []
        lines = loggedLines { _ = rig.reveal() }

        XCTAssertEqual(rig.treeIDs, [1, 2], "nothing left out")
        XCTAssertFalse(rig.engine.unverifiedLayouts.isEmpty, "the key stays unverified for the next pass")
        XCTAssertFalse(lines.contains { $0.contains("source=parkedFollowUp") },
                       "the follow-up did not act: \(lines.filter { $0.hasPrefix("layout fit:") })")
    }

    /// the timeout above leaves the key unverified with both tiles. the
    /// next pass, with a budget to spend, writes a layout where no two
    /// tiles overlap and verifies it
    func testThePassAfterATimedOutFollowUpLeavesNoOverlap() {
        let rig = ParkedRevealRig([1: CGSize(width: 600, height: 400), 2: CGSize(width: 600, height: 200)])
        rig.spendBudgetAfterSizeWrites = 8
        _ = rig.reveal()
        XCTAssertFalse(rig.engine.unverifiedLayouts.isEmpty, "precondition: the timeout left it unverified")
        XCTAssertEqual(rig.treeIDs, [1, 2])

        rig.spendBudgetAfterSizeWrites = nil
        rig.sizesWritten = []
        _ = rig.reveal()

        XCTAssertFalse(rig.sizesWritten.isEmpty, "the next pass wrote the tiles")
        XCTAssertEqual(rig.treeIDs, [1, 2], "nothing left out")
        XCTAssertTrue(rig.tileOverlaps().isEmpty, "no two tiles overlap: \(rig.tileFrames)")
        XCTAssertTrue(rig.engine.unverifiedLayouts.isEmpty, "the next pass verified it")
    }

    /// side by side is refused and teaches the widths. the stacked re-ask
    /// fits every floor, but 1 lands 60 pt low wherever it is put, so the
    /// stack overlaps. the floors are not why, so the follow-up drops
    /// nothing and ends degraded, as next
    func testAParkedFollowUpDropsNothingForATileThatLandedInTheWrongSpot() {
        let rig = ParkedRevealRig([1: CGSize(width: 600, height: 400), 2: CGSize(width: 600, height: 200)])
        rig.landPosition = { id, p in id == 1 ? CGPoint(x: p.x, y: p.y + 60) : p }

        var lines: [String] = []
        lines = loggedLines { _ = rig.reveal() }

        XCTAssertFalse(rig.tileOverlaps().isEmpty, "precondition: the mis-land overlaps: \(rig.tileFrames)")
        XCTAssertEqual(rig.treeIDs, [1, 2], "nothing left out")
        XCTAssertFalse(lines.contains { $0.contains("source=parkedFollowUp verdict=cannotFit") },
                       "no drop: \(lines.filter { $0.hasPrefix("layout fit") })")
        XCTAssertFalse(rig.engine.unverifiedLayouts.isEmpty, "degraded, as next")
    }

    /// the recovery floats a dropped window 250 ms after its pass. a retile
    /// in between leaves it out and writes it nothing
    func testRetileWithin250msDoesNotWriteTheDroppedWindow() {
        let rig = ParkedRevealRig([1: CGSize(width: 600, height: 500), 2: CGSize(width: 600, height: 500),
                                   3: CGSize(width: 200, height: 150)])
        _ = rig.reveal()
        let dropped = Set(rig.windows.map(\.windowID)).subtracting(rig.treeIDs)
        XCTAssertEqual(dropped.count, 1, "precondition: the follow-up dropped one")
        rig.engine.pendingRecoverySource = { dropped }
        rig.sizesWritten = []

        _ = rig.reveal()

        XCTAssertTrue(rig.treeIDs.isDisjoint(with: dropped), "still out of the tree")
        XCTAssertFalse(rig.sizesWritten.contains { dropped.contains($0.0) },
                       "no write to the dropped window: \(rig.sizesWritten)")
    }

    /// 3 is maximized over 1 / 2 / 3, then the workspace is shown from the
    /// hide corner. 1 and 2 can't share the screen and nothing lands, so
    /// the parked follow-up drops one of them by its overlaps, still in the
    /// tree the pass holds. 3, now capped, refuses the full frame. the
    /// maximize-end pass lays out the rest without the drop and never
    /// writes it, and the drop goes to the admission recovery and floats
    func testAMaximizeEndAfterAParkedDropNeverWritesTheDroppedWindow() throws {
        let rig = ParkedRevealRig([1: CGSize(width: 600, height: 500), 2: CGSize(width: 600, height: 500),
                                   3: CGSize(width: 200, height: 150)])
        let three = try XCTUnwrap(rig.windows.first { $0.windowID == 3 })
        let parked = rig.frames
        XCTAssertEqual(rig.engine.maximize(three, onWorkspace: 1, screen: rig.screen), .maximized)
        rig.frames = parked
        rig.caps[3] = CGSize(width: 300, height: 300)
        // 1's floor is known, so once 2 teaches its own the floors are why
        // nothing fits and the follow-up may drop
        rig.knowFloor(1, width: 600, height: 500)
        // 1 lands 30 pt right wherever it is put, over 2, so the follow-up's
        // re-ask is not accepted either: its drop stays in the tree the
        // pass holds
        rig.landPosition = { id, p in id == 1 ? CGPoint(x: p.x + 30, y: p.y) : p }
        rig.sizesWritten = []

        var lines: [String] = []
        lines = loggedLines { _ = rig.reveal() }

        XCTAssertTrue(lines.contains { $0.contains("source=parkedFollowUp verdict=cannotFit") },
                      "the follow-up dropped: \(lines.filter { $0.hasPrefix("layout fit") })")
        XCTAssertTrue(lines.contains { $0.contains("maximize ended: 3 refused the full frame") },
                      "reached the maximize end: \(lines.filter { $0.contains("maximize") })")
        let dropped = Set(rig.windows.map(\.windowID)).subtracting(rig.treeIDs)
        XCTAssertEqual(dropped.count, 1, "one of 1 and 2 left out: \(rig.treeIDs)")
        XCTAssertFalse(dropped.contains(3))
        // the end pass's writes follow 3's last full-frame write
        let fill = rig.rect.insetBy(dx: rig.engine.outerPadding, dy: rig.engine.outerPadding).size
        let start = try XCTUnwrap(rig.sizesWritten.lastIndex { $0.0 == 3 && $0.1 == fill },
                                  "3 was asked for the full frame: \(rig.sizesWritten)")
        let endPass = rig.sizesWritten[(start + 1)...]
        XCTAssertFalse(endPass.isEmpty, "the end pass wrote the rest")
        XCTAssertFalse(endPass.contains { dropped.contains($0.0) }, "no write to the drop: \(Array(endPass))")
        XCTAssertNil(rig.engine.maximizedWindowID(onWorkspace: 1, screen: rig.screen))

        // the drop reaches the admission recovery, which floats it in place
        let recovery = AdmissionRecovery()
        var scheduled: [() -> Void] = []
        var floated: [(CGWindowID, String)] = []
        let live = Dictionary(uniqueKeysWithValues: rig.windows.map { ($0.windowID, $0) })
        recovery.schedule = { _, body in scheduled.append(body) }
        recovery.liveWindow = { live[$0] }
        recovery.workspaceFor = { live[$0] != nil ? 1 : nil }
        recovery.homeScreenForWorkspace = { [screen = rig.screen] _ in screen }
        recovery.isWorkspaceVisible = { _ in true }
        recovery.isReadable = { _ in true }
        recovery.isTiled = { id in rig.treeIDs.contains(id) }
        recovery.floatInPlace = { window, reason in floated.append((window.windowID, reason)) }
        recovery.noteDropped(rig.engine.takeFitDrops())
        scheduled.forEach { $0() }
        XCTAssertEqual(floated.map(\.0), Array(dropped))
        XCTAssertEqual(floated.map(\.1), [AdmissionRecovery.fitDropCause])
    }

    // MARK: - the gate's drops on every exit

    /// the gate drops 3, whose known floor is wider than the screen, before
    /// the first write. 1 lands 5 pt off wherever it is put, so nothing
    /// overlaps, and the parked originals refuse the rollback. 3 leaves the
    /// tree all the same instead of staying tiled in the hide corner
    func testAGateDropLeavesTheTreeWhenTheParkedFollowUpFindsNoOverlap() {
        let rig = ParkedRevealRig([1: .zero, 2: .zero, 3: .zero])
        rig.knowFloor(3, width: 1200)
        rig.landPosition = { id, p in id == 1 ? CGPoint(x: p.x + 5, y: p.y) : p }

        let result = rig.reveal()

        XCTAssertFalse(rig.treeIDs.contains(3), "3 left the tree: \(rig.treeIDs)")
        XCTAssertTrue(result.droppedIDs.contains(3), "and the caller hears of it: \(result.droppedIDs)")
        XCTAssertFalse(rig.sizesWritten.contains { $0.0 == 3 }, "3 was never written")
    }

    /// whichever way the attempt ends, the window the gate dropped before
    /// the first write is out of the tree, reported as dropped and never
    /// written. each case checks it reached the exit it names
    func testTheGatesDropIsAppliedOnEveryExitOfTheAttempt() {
        for exit in AttemptExit.allCases {
            let rig = ParkedRevealRig([1: .zero, 2: .zero, 3: .zero])
            rig.knowFloor(3, width: 1200)
            let standing: [CGWindowID: CGPoint] = [1: CGPoint(x: 100, y: 100), 2: CGPoint(x: 500, y: 100)]
            switch exit {
            case .accepted:
                break
            case .rejectedRestored:
                // on screen, and only the candidate's spot is off
                for (id, origin) in standing { rig.frames[id] = CGRect(origin: origin, size: CGSize(width: 300, height: 200)) }
                rig.landPosition = { id, p in
                    id == 1 && p != standing[1] ? CGPoint(x: p.x + 5, y: p.y) : p
                }
            case .degraded:
                // on screen, and the rollback lands off too
                for (id, origin) in standing { rig.frames[id] = CGRect(origin: origin, size: CGSize(width: 300, height: 200)) }
                rig.landPosition = { id, p in id == 1 ? CGPoint(x: p.x + 5, y: p.y) : p }
            case .parkedRefused:
                rig.landPosition = { id, p in id == 1 ? CGPoint(x: p.x + 5, y: p.y) : p }
            case .parkedDeadline:
                rig.spendBudgetAfterSizeWrites = 1
            case .superseded:
                rig.afterSizeWrite = { [unowned rig] count in
                    if count == 1 { _ = rig.engine.beginLayoutGeneration() }
                }
            case .keptUnverified:
                rig.jitter = [1]
            case .axRetryAccepted:
                rig.busyWrites = [1: 1]
            case .axRetryRefused:
                rig.busyWrites = [1: 1000]
            case .adjustedAccepted:
                // 2 needs 600 wide, which nobody knew
                rig.floors[2] = CGSize(width: 600, height: 0)
            case .reaskAccepted:
                // 2 needs 950 wide: no side by side holds it, stacked does
                rig.floors[2] = CGSize(width: 950, height: 300)
            case .parkedFollowUpAccepted:
                rig.floors[1] = CGSize(width: 600, height: 400)
                rig.floors[2] = CGSize(width: 600, height: 200)
            }

            var result: TilingEngine.AdmissionResult?
            let lines = loggedLines {
                result = exit == .keptUnverified
                    ? rig.engine.retryAdmission(rig.windows, onWorkspace: rig.workspace, screen: rig.screen,
                                                bypassingMinimaBefore: [:], keepingUnverifiedOnTimeout: true)
                    : rig.reveal()
            }

            XCTAssertTrue(exit.reached(lines, rig.engine), "\(exit) reached: \(lines.filter { $0.contains("verified layout") })")
            XCTAssertFalse(rig.treeIDs.contains(3), "\(exit): 3 left the tree: \(rig.treeIDs)")
            XCTAssertTrue(result?.droppedIDs.contains(3) == true, "\(exit): 3 reported dropped: \(result?.droppedIDs ?? [])")
            XCTAssertFalse(rig.sizesWritten.contains { $0.0 == 3 }, "\(exit): 3 never written")
            XCTAssertFalse(lines.contains { $0.hasPrefix("layout unplaced:") }, "\(exit): \(lines.filter { $0.hasPrefix("layout unplaced:") })")
            XCTAssertFalse(lines.contains { $0.hasPrefix("layout write of a fit drop refused") }, "\(exit)")
        }
    }

    /// the gate drops 3 on known floors. the first pass then teaches that
    /// 2 needs 950, and the re-ask judges again. it judges the gate's rest,
    /// so it can never keep 3, write it and then lose it again
    func testAReaskNeverBringsBackAGateDrop() {
        let rig = ParkedRevealRig([1: .zero, 2: .zero, 3: .zero])
        rig.knowFloor(2, width: 450, height: 400, real: CGSize(width: 950, height: 400))
        rig.knowFloor(3, width: 600, height: 400)
        rig.knowFloor(1, width: 0, height: 400)

        var result: TilingEngine.AdmissionResult?
        let lines = loggedLines { result = rig.reveal() }

        XCTAssertTrue(lines.contains { $0.contains("source=tile verdict=cannotFit drop=[3]") },
                      "precondition: the gate dropped 3: \(lines.filter { $0.hasPrefix("layout fit") })")
        XCTAssertFalse(rig.sizesWritten.contains { $0.0 == 3 }, "3 never written: \(rig.sizesWritten)")
        XCTAssertFalse(rig.treeIDs.contains(3))
        // the gate's drop of 3 is final; the write then teaches 2's real floor and the
        // re-ask drops 2 as well. fewest holds per judgment, not per pass
        XCTAssertEqual(result?.droppedIDs, [2, 3])
        XCTAssertEqual(rig.treeIDs, [1])
        XCTAssertTrue(rig.treeIDs.isDisjoint(with: result?.droppedIDs ?? []), "a drop is out of the tree")
        XCTAssertFalse(lines.contains { $0.contains("source=reask") && $0.contains("kept=[1, 3]") },
                       "the re-ask never sees 3")
        XCTAssertTrue(rig.tileOverlaps().isEmpty, "no two tiles overlap: \(rig.tileFrames)")
        XCTAssertFalse(lines.contains { $0.hasPrefix("layout write of a fit drop refused") })
    }

    // MARK: - the unplaced-member notice

    /// a plain accepted reveal places every member: no notice
    func testAnAcceptedPassLogsNoUnplacedMember() {
        let rig = ParkedRevealRig([1: .zero, 2: .zero])

        let lines = loggedLines { _ = rig.reveal() }

        XCTAssertTrue(rig.engine.unverifiedLayouts.isEmpty, "precondition: accepted")
        XCTAssertFalse(lines.contains { $0.hasPrefix("layout unplaced:") }, "\(lines)")
    }

    /// a pass that could not read its originals wrote nothing: no notice
    func testAnAttemptThatWroteNothingLogsNoUnplacedMember() {
        let rig = ParkedRevealRig([1: .zero, 2: .zero])
        rig.frames[2] = nil

        let lines = loggedLines { _ = rig.reveal() }

        XCTAssertTrue(rig.sizesWritten.isEmpty, "precondition: nothing written")
        XCTAssertTrue(lines.contains { $0.hasPrefix("verified layout degraded") }, "precondition: \(lines)")
        XCTAssertFalse(lines.contains { $0.hasPrefix("layout unplaced:") }, "\(lines)")
    }

    /// a member that joins the tree mid-attempt is in the tree when the
    /// attempt ends, but no layout of it placed the member: one notice
    /// names the source and the id
    func testAMemberNoLayoutPlacedIsNamedOnce() {
        let rig = ParkedRevealRig([1: .zero, 2: .zero])
        let tree = BSPTree()
        for window in rig.windows { _ = tree.insert(window) }
        let late = makeWindow(id: 9)
        rig.afterSizeWrite = { count in if count == 1 { _ = tree.insert(late) } }

        let lines = loggedLines {
            _ = rig.engine.applyVerifiedLayout(tree, in: rig.rect, generation: rig.engine.beginLayoutGeneration(),
                                               fitSource: "probe", fitScope: "ws=1 key=test")
        }

        let notices = lines.filter { $0.hasPrefix("layout unplaced:") }
        XCTAssertEqual(notices.count, 1, "\(lines)")
        XCTAssertTrue(notices.first?.contains("ws=1 key=test source=probe") == true, "\(notices)")
        XCTAssertTrue(notices.first?.contains("ids=[9]") == true, "\(notices)")
    }


    // MARK: - the fit gate, automatic policy

    /// known floors on the engine side, as earlier passes taught them
    private func knownFloors(_ floors: [CGWindowID: CGFloat], in tree: BSPTree, engine: TilingEngine,
                             provenance: MinSizeProvenance = .observed) {
        for window in tree.allWindows {
            guard let width = floors[window.windowID] else { continue }
            window.observedMinSize = CGSize(width: width, height: 0)
            window.minSizeProvenance = provenance
        }
        engine.primeMinimumSizes(tree.allWindows)
    }

    /// the bug's 15:58 shape: a parked pair revealed side by side, whose
    /// known floors only fit stacked. the gate stacks it before the first
    /// write, so no side-by-side frame ever goes out and nothing degrades
    func testRevealOfAKnownInfeasibleSplitStacksBeforeAnyWrite() throws {
        let floors: [CGWindowID: CGFloat] = [401: 400, 402: 600]
        let fixture = hiddenOriginalFixture(mode: .floors(floors))
        knownFloors(floors, in: fixture.tree, engine: fixture.engine)
        let inner = fixture.usable.insetBy(dx: fixture.engine.outerPadding, dy: fixture.engine.outerPadding)

        let outcome = fixture.engine.applyVerifiedLayout(fixture.tree, in: fixture.usable,
                                                         generation: fixture.generation)

        guard case .accepted = outcome else { return XCTFail("expected the stacked reveal to land, got \(outcome)") }
        XCTAssertFalse(fixture.trace.sizesWritten.isEmpty)
        XCTAssertTrue(fixture.trace.sizesWritten.allSatisfy { abs($0.1.width - inner.width) < 0.5 },
                      "every size written is already stacked: \(fixture.trace.sizesWritten)")
        XCTAssertEqual(fixture.tree.root.splitOverride, .vertical)
        XCTAssertTrue(fixture.tree.root.splitOverrideIsAutomatic)
        XCTAssertEqual(fixture.tree.lastLayoutRect, fixture.usable, "the pin was chosen for this rect")
        XCTAssertTrue(fixture.trace.hiddenPositionWrites.isEmpty)
    }

    /// seeded guesses never reshape: the saved side-by-side shape goes out
    /// as it is
    func testRevealWithOnlySeededFloorsWritesTheSavedShape() {
        let fixture = hiddenOriginalFixture(mode: .success)
        knownFloors([401: 400, 402: 600], in: fixture.tree, engine: fixture.engine, provenance: .seeded)
        let before = fixture.tree.structuralFingerprint()

        let outcome = fixture.engine.applyVerifiedLayout(fixture.tree, in: fixture.usable,
                                                         generation: fixture.generation)

        guard case .accepted = outcome else { return XCTFail("expected the saved shape to land, got \(outcome)") }
        XCTAssertEqual(fixture.trace.frames, fixture.targets)
        XCTAssertEqual(fixture.tree.structuralFingerprint(), before, "the shape and ratios are unchanged")
    }

    /// nothing is known before the reveal. the side-by-side candidate is
    /// refused and teaches both floors, the adjusted pass cannot hold them,
    /// and the re-ask stacks the pair. its later pass lands, and the tree
    /// takes the stacked root
    func testRefusalReaskReshapesAnIncumbentTree() throws {
        let fixture = hiddenOriginalFixture(mode: .floors([401: 600, 402: 600]))
        XCTAssertTrue(fixture.engine.knownMinimumSizes.isEmpty, "precondition: no floor known")
        let inner = fixture.usable.insetBy(dx: fixture.engine.outerPadding, dy: fixture.engine.outerPadding)
        let rootBefore = fixture.tree.root

        let outcome = fixture.engine.applyVerifiedLayout(fixture.tree, in: fixture.usable,
                                                         generation: fixture.generation)

        guard case .accepted = outcome else { return XCTFail("expected the re-ask to land, got \(outcome)") }
        XCTAssertTrue(fixture.trace.sizesWritten.contains { $0.1.width < 600 }, "the first pass went out side by side")
        XCTAssertEqual(fixture.engine.knownMinimumSizes[401]?.size.width, 600)
        XCTAssertEqual(fixture.engine.knownMinimumSizes[402]?.size.width, 600)
        XCTAssertFalse(fixture.tree.root === rootBefore, "the tree took the re-ask's root")
        XCTAssertEqual(fixture.tree.root.splitOverride, .vertical)
        XCTAssertTrue(fixture.tree.root.splitOverrideIsAutomatic)
        for id in [CGWindowID(401), 402] {
            XCTAssertEqual(fixture.trace.frames[id]?.width ?? 0, inner.width, accuracy: 0.5, "\(id)")
        }
    }

    /// 951's known floor rules out side by side, so the gate stacks the
    /// pair. 952's first move times out once. the root the gate judged is
    /// what the tree keeps, whichever retry lands it
    private func reshapedTimeoutFixture(arriving: Bool)
        -> (engine: TilingEngine, tree: BSPTree, usable: CGRect, originals: [CGWindowID: CGRect],
            frames: () -> [CGWindowID: CGRect], timedOut: () -> Bool) {
        let left = makeWindow(id: 951)
        let right = makeWindow(id: 952)
        let tree = BSPTree()
        XCTAssertTrue(tree.insert(left, maxDepth: 3))
        XCTAssertTrue(tree.insert(right, maxDepth: 3))
        let usable = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        // arriving: 952 stands off the rect, on the screen it came from
        let originals: [CGWindowID: CGRect] = [
            951: CGRect(x: 8, y: 8, width: 700, height: 900),
            952: CGRect(x: arriving ? 1700 : 800, y: 8, width: 700, height: 900)
        ]
        var frames = originals
        var now: TimeInterval = 0
        var timedOut = false
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [] }),
                                  frameSizingIOFactory: { _, generation in
            FrameSizingIO(
                setMessagingTimeout: { _, _ in .success },
                writeSize: { id, size, _ in frames[id]?.size = size; return .success },
                writePosition: { id, position, timeout in
                    if id == 952, position != originals[952]!.origin, !timedOut {
                        timedOut = true
                        now += timeout * 0.95
                        return .cannotComplete
                    }
                    frames[id]?.origin = position
                    return .success
                },
                readPosition: { id, _ in (.success, frames[id]?.origin) },
                readSize: { id, _ in (.success, frames[id]?.size) },
                now: { now }, sleep: { now += $0 }, currentGeneration: generation)
        })
        left.observedMinSize = CGSize(width: 1400, height: 0)
        left.minSizeProvenance = .observed
        engine.primeMinimumSizes([left, right])
        return (engine, tree, usable, originals, { frames }, { timedOut })
    }

    private func assertTookTheStackedRoot(_ tree: BSPTree, usable: CGRect, actual: [CGWindowID: CGRect],
                                          file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(tree.root.splitOverride, .vertical, file: file, line: line)
        XCTAssertTrue(tree.root.splitOverrideIsAutomatic, file: file, line: line)
        let published = Dictionary(uniqueKeysWithValues: tree.layout(
            in: usable, gap: TilingConfig.defaultGap, padding: TilingConfig.defaultOuterPadding
        ).map { ($0.0.windowID, $0.1) })
        XCTAssertEqual(published, actual, "the tree describes what landed", file: file, line: line)
    }

    /// 952 stands on the rect: the rollback runs, then the timeout
    /// recovery writes the stacked layout again and it lands
    func testReshapeSwapsTheRootOnTheTimeoutRecovery() {
        let f = reshapedTimeoutFixture(arriving: false)

        let outcome = f.engine.applyVerifiedLayout(f.tree, in: f.usable, generation: f.engine.beginLayoutGeneration(),
                                                   originalFrames: f.originals)

        guard case let .accepted(actual, _) = outcome else { return XCTFail("expected the recovery to land, got \(outcome)") }
        XCTAssertTrue(f.timedOut())
        assertTookTheStackedRoot(f.tree, usable: f.usable, actual: actual)
    }

    /// 952 arrives from off the rect: it is written again before any
    /// rollback, and that lands
    func testReshapeSwapsTheRootOnTheTimeoutRetry() {
        let f = reshapedTimeoutFixture(arriving: true)

        let outcome = f.engine.applyVerifiedLayout(f.tree, in: f.usable, generation: f.engine.beginLayoutGeneration(),
                                                   originalFrames: f.originals)

        guard case let .accepted(actual, _) = outcome else { return XCTFail("expected the retry to land, got \(outcome)") }
        XCTAssertTrue(f.timedOut())
        assertTookTheStackedRoot(f.tree, usable: f.usable, actual: actual)
    }

    func testHiddenOriginalsCanCompleteVerifiedReveal() {
        let fixture = hiddenOriginalFixture(mode: .success)

        let outcome = fixture.engine.applyVerifiedLayout(
            fixture.tree, in: fixture.usable, generation: fixture.generation
        )

        guard case .accepted = outcome else {
            return XCTFail("expected accepted reveal, got \(outcome)")
        }
        XCTAssertEqual(fixture.trace.frames, fixture.targets)
        XCTAssertTrue(fixture.trace.hiddenPositionWrites.isEmpty)
    }

    func testAdjustedPassLowersTheBoundToTheSizeItActuallyAccepted() {
        let first = makeWindow(id: 601)
        let second = makeWindow(id: 602)
        let tree = BSPTree()
        XCTAssertTrue(tree.insert(first, maxDepth: 3))
        XCTAssertTrue(tree.insert(second, maxDepth: 3))

        let usable = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let trace = TwoPassSizingTrace(frames: [
            601: CGRect(x: 40, y: 40, width: 440, height: 620),
            602: CGRect(x: 520, y: 40, width: 440, height: 620)
        ], conflictedWindowID: 601, candidateOvershoot: 100, adjustedUndershoot: 15)
        let engine = TilingEngine(
            displayManager: DisplayManager(),
            frameSizingIOFactory: { _, generation in trace.io(generation: generation) }
        )
        let candidateTargets = Dictionary(uniqueKeysWithValues: tree.layout(
            in: usable, gap: engine.gapSize, padding: engine.outerPadding
        ).map { ($0.0.windowID, $0.1) })
        let refusedWidth = candidateTargets[601]!.width + 100

        let generation = engine.beginLayoutGeneration()
        let outcome = engine.applyVerifiedLayout(tree, in: usable, generation: generation)

        guard case .accepted = outcome else {
            return XCTFail("expected the adjusted pass to be accepted, got \(outcome)")
        }
        let accepted = trace.frames[601]!.width
        XCTAssertLessThan(accepted, refusedWidth - TilingConfig.lowerMinSizeAcceptedDeltaPx,
                          "the fake must accept a width the candidate pass refused")
        XCTAssertEqual(first.observedMinSize?.width, accepted,
                       "the bound must follow the accepted readback, not the tile we asked for")
        XCTAssertEqual(first.observedMinSize?.height, 0,
                       "nothing refused a height, so the height stays unknown")
    }

    private func assertHiddenOriginalsAreNotRestored(
        mode: HiddenOriginalTrace.Mode,
        expectedReason: FrameSizingFailure
    ) {
        let fixture = hiddenOriginalFixture(mode: mode)

        let outcome = fixture.engine.applyVerifiedLayout(
            fixture.tree, in: fixture.usable, generation: fixture.generation
        )
        let reasons = degradedReasons(outcome)

        XCTAssertEqual(reasons.candidate, expectedReason)
        XCTAssertEqual(reasons.restoration, .outsideUsableFrame(401))
        XCTAssertFalse(reasons.attempted, "the pre-check must not have run restoration")
        XCTAssertTrue(fixture.trace.hiddenPositionWrites.isEmpty,
                      "invalid offscreen originals must be rejected before recovery writes")
        XCTAssertTrue(fixture.trace.frames.values.allSatisfy { fixture.usable.contains($0) },
                      "the completed candidate writes must remain visible")
    }

    private func hiddenOriginalFixture(
        mode: HiddenOriginalTrace.Mode
    ) -> (engine: TilingEngine, tree: BSPTree, trace: HiddenOriginalTrace,
          usable: CGRect, targets: [CGWindowID: CGRect], generation: UInt64) {
        let first = makeWindow(id: 401)
        let second = makeWindow(id: 402)
        let tree = BSPTree()
        XCTAssertTrue(tree.insert(first, maxDepth: 3))
        XCTAssertTrue(tree.insert(second, maxDepth: 3))

        let usable = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let hidden: [CGWindowID: CGRect] = [
            401: CGRect(x: 999, y: 699, width: 480, height: 620),
            402: CGRect(x: 999, y: 699, width: 480, height: 620)
        ]
        let trace = HiddenOriginalTrace(frames: hidden, hiddenFrames: hidden, mode: mode)
        // no screens, so the originals are on none and every write moves
        // first, whatever display the test host has
        let engine = TilingEngine(
            displayManager: DisplayManager(screenSource: { [] }),
            frameSizingIOFactory: { _, generation in trace.io(generation: generation) }
        )
        let targets = Dictionary(uniqueKeysWithValues: tree.layout(
            in: usable, gap: engine.gapSize, padding: engine.outerPadding
        ).map { ($0.0.windowID, $0.1) })
        let generation = engine.beginLayoutGeneration()
        return (engine, tree, trace, usable, targets, generation)
    }

}

private enum DirectMutation: CaseIterable {
    case toggleSplit, resizeInDirection

    var baseID: CGWindowID {
        switch self {
        case .toggleSplit: 211
        case .resizeInDirection: 221
        }
    }
}

private enum ReentrantStateChange: CaseIterable, Equatable {
    case gap, padding, removeWindow, display, toggleSplit, forceInsertNoFit

    var baseID: CGWindowID {
        switch self {
        case .gap: 301
        case .padding: 311
        case .removeWindow: 321
        case .display: 331
        case .toggleSplit: 341
        case .forceInsertNoFit: 351
        }
    }
}

private enum OrdinaryEntryPoint: CaseIterable {
    case tileWindows, tileScratchpad, tileWindowsWithNewcomer, swapWindows

    var baseID: CGWindowID {
        switch self {
        case .tileWindows: 101
        case .tileScratchpad: 111
        case .tileWindowsWithNewcomer: 121
        case .swapWindows: 131
        }
    }
}

/// pairs whose frames share more than a point each way
private func overlappingPairs(_ frames: [CGWindowID: CGRect]) -> [(CGWindowID, CGWindowID)] {
    let ids = frames.keys.sorted()
    var pairs: [(CGWindowID, CGWindowID)] = []
    for (i, a) in ids.enumerated() {
        for b in ids[(i + 1)...] {
            let shared = frames[a]!.intersection(frames[b]!)
            if !shared.isNull, shared.width > 1, shared.height > 1 { pairs.append((a, b)) }
        }
    }
    return pairs
}

/// how a verified-layout attempt ended, and how a test sees that it did
private enum AttemptExit: CaseIterable {
    case accepted, rejectedRestored, degraded, parkedRefused, parkedDeadline, superseded
    case keptUnverified, axRetryAccepted, axRetryRefused
    case adjustedAccepted, reaskAccepted, parkedFollowUpAccepted

    func reached(_ lines: [String], _ engine: TilingEngine) -> Bool {
        let verdicts = lines.filter { $0.hasPrefix("verified layout") }
        let accepted = engine.unverifiedLayouts.isEmpty
        switch self {
        case .accepted:
            return verdicts.isEmpty && accepted && !lines.contains { $0.contains("phase=adjusted") }
        case .keptUnverified: return verdicts.contains { $0.hasPrefix("verified layout kept unverified") }
        case .axRetryAccepted:
            return verdicts.contains { $0.hasPrefix("verified layout AX timeout retry accepted") } && accepted
        case .axRetryRefused: return verdicts.contains { $0.hasPrefix("verified layout AX timeout retry refused") }
        case .adjustedAccepted:
            return accepted && lines.contains { $0.contains("phase=adjusted") && $0.contains("verdict=accepted") }
                && !lines.contains { $0.contains("source=reask") }
        case .reaskAccepted: return accepted && lines.contains { $0.hasPrefix("layout fit re-ask accepted") }
        case .parkedFollowUpAccepted:
            return accepted && lines.contains { $0.hasPrefix("layout fit parked follow-up accepted") }
        case .rejectedRestored: return verdicts.contains { $0.hasPrefix("verified layout rejected and restored") }
        case .degraded: return verdicts.contains { $0.contains("degraded") && $0.contains("attempted=true") }
        case .parkedRefused:
            return verdicts.contains { $0.contains("restoration=outsideUsableFrame") && $0.contains("attempted=false") }
        case .parkedDeadline: return verdicts.contains { $0.contains("degraded: candidate=deadlineExceeded") }
        case .superseded: return verdicts.contains { $0.contains("superseded") }
        }
    }
}

private final class ParkedRevealScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 0, y: 0, width: 1000, height: 700) }
    override var visibleFrame: NSRect { frame }
}

/// A workspace shown from the hide corner: its tiles, seeded in a tree on
/// a 1000x700 screen, stand parked past the screen's far corner. Every
/// write lands, but a size under a window's floor reads back at the floor,
/// as a real app keeps it. Nothing is known about the floors beforehand.
private final class ParkedRevealRig {
    let screen = ParkedRevealScreen()
    let engine: TilingEngine
    let windows: [HyprWindow]
    let workspace = 1
    var frames: [CGWindowID: CGRect] = [:]
    var floors: [CGWindowID: CGSize]
    /// the largest size a window takes, as an app with a maximum keeps it
    var caps: [CGWindowID: CGSize] = [:]
    var sizesWritten: [(CGWindowID, CGSize)] = []
    /// after this many size writes the clock jumps past the pass budget
    var spendBudgetAfterSizeWrites: Int?
    /// where a position write lands instead, as an app that nudges itself
    var landPosition: ((CGWindowID, CGPoint) -> CGPoint)?
    /// runs after every size write, with the count so far
    var afterSizeWrite: ((Int) -> Void)?
    /// how many more writes to a window time out, as a busy app's do
    var busyWrites: [CGWindowID: Int] = [:]
    /// windows whose position never reads the same twice
    var jitter: Set<CGWindowID> = []
    private var jitterFlip = false
    private var now: TimeInterval = 0

    init(_ floors: [CGWindowID: CGSize]) {
        self.floors = floors
        windows = floors.keys.sorted().map { makeWindow(id: $0) }
        var io: ((@escaping () -> UInt64) -> FrameSizingIO)?
        let screen = self.screen
        engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                              frameSizingIOFactory: { _, generation in io!(generation) })
        for window in windows {
            frames[window.windowID] = CGRect(x: 999, y: 699, width: 480, height: 400)
        }
        io = { [unowned self] generation in
            FrameSizingIO(
                setMessagingTimeout: { _, _ in .success },
                writeSize: { [unowned self] id, size, timeout in
                    if busy(id, timeout) { return .cannotComplete }
                    sizesWritten.append((id, size))
                    let floor = self.floors[id] ?? .zero
                    let cap = caps[id] ?? CGSize(width: CGFloat.greatestFiniteMagnitude,
                                                 height: CGFloat.greatestFiniteMagnitude)
                    frames[id]?.size = CGSize(width: min(max(size.width, floor.width), cap.width),
                                              height: min(max(size.height, floor.height), cap.height))
                    if let spend = spendBudgetAfterSizeWrites, sizesWritten.count == spend {
                        now += PassBudget.total - PassBudget.floor / 2
                    }
                    afterSizeWrite?(sizesWritten.count)
                    return .success
                },
                writePosition: { [unowned self] id, position, timeout in
                    if busy(id, timeout) { return .cannotComplete }
                    frames[id]?.origin = landPosition?(id, position) ?? position
                    return .success
                },
                readPosition: { [unowned self] id, _ in
                    guard jitter.contains(id), let origin = frames[id]?.origin else { return (.success, frames[id]?.origin) }
                    jitterFlip.toggle()
                    return (.success, CGPoint(x: origin.x + (jitterFlip ? 3 : 0), y: origin.y))
                },
                readSize: { [unowned self] id, _ in (.success, frames[id]?.size) },
                now: { [unowned self] in now },
                sleep: { [unowned self] in now += $0 },
                currentGeneration: generation)
        }
        _ = engine.seedTree(windows, onWorkspace: workspace, screen: screen)
    }

    /// a write to a busy window spends its whole timeout and fails
    private func busy(_ id: CGWindowID, _ timeout: TimeInterval) -> Bool {
        guard let left = busyWrites[id], left > 0 else { return false }
        busyWrites[id] = left - 1
        now += timeout
        return true
    }

    var rect: CGRect { engine.displayManager.cgRect(for: screen) }
    var tree: BSPTree? { engine.existingTree(forWorkspace: workspace, screen: screen) }
    var treeIDs: Set<CGWindowID> { Set(tree?.allWindows.map(\.windowID) ?? []) }
    /// where each window of the tree stands now
    var tileFrames: [CGWindowID: CGRect] { frames.filter { treeIDs.contains($0.key) } }

    func reveal() -> TilingEngine.AdmissionResult {
        engine.tileWindows(windows, onWorkspace: workspace, screen: screen)
    }

    func tileOverlaps() -> [(CGWindowID, CGWindowID)] { overlappingPairs(tileFrames) }

    /// a floor an earlier pass taught the engine, so the gate knows it.
    /// `real` is what the app holds, when the engine's floor is stale
    func knowFloor(_ id: CGWindowID, width: CGFloat, height: CGFloat = 0, real: CGSize? = nil) {
        floors[id] = real ?? CGSize(width: width, height: max(height, floors[id]?.height ?? 0))
        let window = windows.first { $0.windowID == id }!
        window.observedMinSize = CGSize(width: width, height: height)
        window.minSizeProvenance = .observed
        engine.primeMinimumSizes(windows)
    }
}

private func degradedReasons(
    _ outcome: TilingEngine.LayoutApplicationOutcome
) -> (candidate: FrameSizingFailure?, restoration: FrameSizingFailure?, attempted: Bool) {
    guard case let .degraded(candidateReason, restorationReason, attempted, _, _) = outcome else {
        return (nil, nil, false)
    }
    return (candidateReason, restorationReason, attempted)
}

private struct TimeoutRecoveryFixture {
    let window: HyprWindow
    let tree: BSPTree
    let engine: TilingEngine
    let trace: TimeoutRecoveryTrace
    let usable: CGRect
    let originals: [CGWindowID: CGRect]
    let targets: [CGWindowID: CGRect]
    let generation: UInt64
}

private func timeoutRecoveryFixture(
    mode: TimeoutRecoveryTrace.Mode
) -> TimeoutRecoveryFixture {
    let window = makeWindow(id: 901)
    let tree = BSPTree()
    XCTAssertTrue(tree.insert(window, maxDepth: 2))
    let usable = CGRect(x: -1080, y: -96, width: 1080, height: 1890)
    let originals: [CGWindowID: CGRect] = [
        901: CGRect(x: -648, y: -88, width: 640, height: 933)
    ]
    let targets = Dictionary(uniqueKeysWithValues: tree.layout(
        in: usable, gap: TilingConfig.defaultGap, padding: TilingConfig.defaultOuterPadding
    ).map { ($0.0.windowID, $0.1) })
    let trace = TimeoutRecoveryTrace(frames: originals, original: originals[901]!,
                                     target: targets[901]!, mode: mode)
    let engine = TilingEngine(
        displayManager: DisplayManager(),
        frameSizingIOFactory: { _, generation in trace.io(generation: generation) }
    )
    let generation = engine.beginLayoutGeneration()
    return TimeoutRecoveryFixture(window: window, tree: tree, engine: engine, trace: trace,
                                  usable: usable, originals: originals, targets: targets,
                                  generation: generation)
}

private final class TimeoutRecoveryTrace {
    enum Mode: Equatable {
        case readTimeout
        case positionTimeout
        case recoveryFails
        case immediateReadFailure
        case cleanupFailure
        case rollbackFails
    }

    var frames: [CGWindowID: CGRect]
    var candidateApplications = 0
    var restorationApplications = 0
    var maximumTimeout: TimeInterval = 0
    /// a floor the window answers for the candidate's size, the way a
    /// min-size app refuses a slot; the rollback to its original is honoured
    var minWidth: CGFloat?
    var elapsed: TimeInterval { now }
    var onSecondCandidate: (() -> Void)?
    private var now: TimeInterval = 0
    /// time spent before the attempt, by earlier rounds sharing its budget
    func advance(by interval: TimeInterval) { now += interval }
    private let original: CGRect
    private let target: CGRect
    private let mode: Mode
    private var initialReadFailed = false

    init(frames: [CGWindowID: CGRect], original: CGRect, target: CGRect, mode: Mode) {
        self.frames = frames
        self.original = original
        self.target = target
        self.mode = mode
    }

    func io(generation: @escaping () -> UInt64) -> FrameSizingIO {
        FrameSizingIO(
            setMessagingTimeout: { [self] _, timeout in
                maximumTimeout = max(maximumTimeout, timeout)
                return .success
            },
            writeSize: { [self] id, size, timeout in
                maximumTimeout = max(maximumTimeout, timeout)
                var frame = frames[id] ?? .zero
                frame.size = size
                if let minWidth, size == target.size { frame.size.width = max(size.width, minWidth) }
                frames[id] = frame
                return .success
            },
            writePosition: { [self] id, position, timeout in
                maximumTimeout = max(maximumTimeout, timeout)
                if position == target.origin {
                    candidateApplications += 1
                    if candidateApplications == 2 { onSecondCandidate?() }
                    if mode == .positionTimeout && candidateApplications == 1
                        || mode == .recoveryFails && candidateApplications == 2 {
                        now += timeout * 0.95
                        return .cannotComplete
                    }
                } else if position == original.origin {
                    restorationApplications += 1
                    if mode == .rollbackFails && restorationApplications == 1 {
                        return .notImplemented
                    }
                }
                var frame = frames[id] ?? .zero
                frame.origin = position
                frames[id] = frame
                return .success
            },
            readPosition: { [self] id, timeout in
                maximumTimeout = max(maximumTimeout, timeout)
                if mode == .readTimeout, frames[id]?.origin == target.origin {
                    let latency: TimeInterval = 0.15
                    now += min(timeout, latency)
                    return timeout < latency
                        ? (.cannotComplete, nil) : (.success, frames[id]?.origin)
                }
                if !initialReadFailed, candidateApplications == 1,
                   restorationApplications == 0,
                   mode == .recoveryFails || mode == .immediateReadFailure
                        || mode == .rollbackFails {
                    initialReadFailed = true
                    if mode != .immediateReadFailure { now += timeout * 0.95 }
                    return (.cannotComplete, nil)
                }
                return (.success, frames[id]?.origin)
            },
            readSize: { [self] id, timeout in
                maximumTimeout = max(maximumTimeout, timeout)
                return (.success, frames[id]?.size)
            },
            now: { [self] in now },
            sleep: { [self] interval in now += interval },
            currentGeneration: generation,
            endFrameWrite: { [self] token, _, _ in
                if mode == .cleanupFailure, candidateApplications == 1,
                   restorationApplications == 0 {
                    return .failed(.cannotComplete)
                }
                return .restored
            }
        )
    }
}

private final class SizingTrace {
    var frames: [CGWindowID: CGRect]
    var now: TimeInterval = 0
    var sizeWrites = 0
    var failedWrites = 0
    var restoreApplications = 0
    private var currentTargets: [CGWindowID: CGRect] = [:]
    private let restorationError: AXError?

    init(frames: [CGWindowID: CGRect], restorationError: AXError? = nil) {
        self.frames = frames
        self.restorationError = restorationError
    }

    func io(generation: @escaping () -> UInt64) -> FrameSizingIO {
        return FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { [self] id, size, _ in
                sizeWrites += 1
                // two windows consume four size writes in pass 1. Fail the first
                // write of the adjusted pass, then allow one restoration pass.
                if sizeWrites == 5 {
                    failedWrites += 1
                    return .cannotComplete
                }
                if sizeWrites == 6 {
                    restoreApplications += 1
                    if let restorationError { return restorationError }
                }
                var frame = frames[id] ?? .zero
                frame.size = size
                frames[id] = frame
                currentTargets[id] = frame
                return .success
            },
            writePosition: { [self] id, position, _ in
                var frame = frames[id] ?? .zero
                frame.origin = position
                frames[id] = frame
                currentTargets[id] = frame
                return .success
            },
            readPosition: { [self] id, _ in (.success, frames[id]?.origin) },
            readSize: { [self] id, _ in
                guard var size = frames[id]?.size else { return (.invalidUIElement, nil) }
                // Pass 1 settles with window 1 wider than its allocation. That
                // gives the engine one actionable minimum-size conflict.
                if sizeWrites == 4, id == 1 { size.width += 100 }
                return (.success, size)
            },
            now: { [self] in now },
            sleep: { [self] interval in now += interval },
            currentGeneration: generation
        )
    }
}

/// One window refuses the candidate tile by `candidateOvershoot` points of
/// width, then accepts the adjusted tile `adjustedUndershoot` points short
/// of what it was asked for. Everything lands at the origin it was given.
private final class TwoPassSizingTrace {
    var frames: [CGWindowID: CGRect]
    private var now: TimeInterval = 0
    private let conflictedWindowID: CGWindowID
    private let candidateOvershoot: CGFloat
    private let adjustedUndershoot: CGFloat
    private var hasWritten = false
    private var sawRead = false
    private var pass = 1

    init(frames: [CGWindowID: CGRect], conflictedWindowID: CGWindowID,
         candidateOvershoot: CGFloat, adjustedUndershoot: CGFloat) {
        self.frames = frames
        self.conflictedWindowID = conflictedWindowID
        self.candidateOvershoot = candidateOvershoot
        self.adjustedUndershoot = adjustedUndershoot
    }

    func io(generation: @escaping () -> UInt64) -> FrameSizingIO {
        FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { [self] id, size, _ in
                // a write after a readback means the next pass has started
                if sawRead { pass += 1; sawRead = false }
                hasWritten = true
                var frame = frames[id] ?? .zero
                frame.size = size
                if id == conflictedWindowID {
                    frame.size.width += pass == 1 ? candidateOvershoot : -adjustedUndershoot
                }
                frames[id] = frame
                return .success
            },
            writePosition: { [self] id, position, _ in
                var frame = frames[id] ?? .zero
                frame.origin = position
                frames[id] = frame
                return .success
            },
            readPosition: { [self] id, _ in
                if hasWritten { sawRead = true }
                return (.success, frames[id]?.origin)
            },
            readSize: { [self] id, _ in (.success, frames[id]?.size) },
            now: { [self] in now },
            sleep: { [self] interval in now += interval },
            currentGeneration: generation
        )
    }
}

private final class QuantizingSizingTrace {
    var frames: [CGWindowID: CGRect]
    var restorationStarts = 0
    private var now: TimeInterval = 0
    private var hasWritten = false
    private var candidateWasRead = false
    private let quantizedWindowID: CGWindowID
    private let quantizationDelta: CGSize

    init(frames: [CGWindowID: CGRect], quantizedWindowID: CGWindowID,
         quantizationDelta: CGSize = CGSize(width: -6, height: 0)) {
        self.frames = frames
        self.quantizedWindowID = quantizedWindowID
        self.quantizationDelta = quantizationDelta
    }

    func io(generation: @escaping () -> UInt64) -> FrameSizingIO {
        FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { [self] id, size, _ in
                if candidateWasRead { restorationStarts += 1 }
                hasWritten = true
                var frame = frames[id] ?? .zero
                frame.size = size
                if id == quantizedWindowID {
                    frame.size.width += quantizationDelta.width
                    frame.size.height += quantizationDelta.height
                }
                frames[id] = frame
                return .success
            },
            writePosition: { [self] id, position, _ in
                var frame = frames[id] ?? .zero
                frame.origin = position
                frames[id] = frame
                return .success
            },
            readPosition: { [self] id, _ in
                if hasWritten { candidateWasRead = true }
                return (.success, frames[id]?.origin)
            },
            readSize: { [self] id, _ in (.success, frames[id]?.size) },
            now: { [self] in now },
            sleep: { [self] interval in now += interval },
            currentGeneration: generation
        )
    }
}

private final class OneUnknownReadTrace {
    var frames: [CGWindowID: CGRect] = [:]
    var now: TimeInterval = 0
    var failedReads = 0
    var restorationStarts = 0
    private var hasWritten = false
    private var didFail = false
    private var countedRestoration = false

    func io(generation: @escaping () -> UInt64) -> FrameSizingIO {
        FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { [self] id, size, _ in
                if didFail && !countedRestoration {
                    restorationStarts += 1
                    countedRestoration = true
                }
                hasWritten = true
                var frame = frames[id] ?? .zero
                frame.size = size
                frames[id] = frame
                return .success
            },
            writePosition: { [self] id, position, _ in
                var frame = frames[id] ?? .zero
                frame.origin = position
                frames[id] = frame
                return .success
            },
            readPosition: { [self] id, _ in
                if hasWritten && !didFail {
                    didFail = true
                    failedReads += 1
                    return (.cannotComplete, nil)
                }
                return (.success, frames[id]?.origin)
            },
            readSize: { [self] id, _ in (.success, frames[id]?.size) },
            now: { [self] in now },
            sleep: { [self] interval in now += interval },
            currentGeneration: generation
        )
    }
}

private final class HiddenOriginalTrace {
    enum Mode: Equatable {
        case success
        case unknownRead
        case deadline
        case positionRefusal
        /// every write lands, but a width under a window's floor reads back
        /// at the floor, as a real app keeps it
        case floors([CGWindowID: CGFloat])
    }

    var frames: [CGWindowID: CGRect]
    var hiddenPositionWrites: [(CGWindowID, CGPoint)] = []
    private var now: TimeInterval = 0
    private(set) var sizeWriteCount = 0
    private(set) var sizesWritten: [(CGWindowID, CGSize)] = []
    private var failedRead = false
    private let hiddenFrames: [CGWindowID: CGRect]
    private let mode: Mode

    init(frames: [CGWindowID: CGRect], hiddenFrames: [CGWindowID: CGRect], mode: Mode) {
        self.frames = frames
        self.hiddenFrames = hiddenFrames
        self.mode = mode
    }

    func io(generation: @escaping () -> UInt64) -> FrameSizingIO {
        FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { [self] id, size, _ in
                sizeWriteCount += 1
                sizesWritten.append((id, size))
                var frame = frames[id] ?? .zero
                frame.size = size
                if case let .floors(floors) = mode { frame.size.width = max(size.width, floors[id] ?? 0) }
                frames[id] = frame
                if mode == .deadline, sizeWriteCount == 4 { now = 1 }
                return .success
            },
            writePosition: { [self] id, position, _ in
                if hiddenFrames[id]?.origin == position {
                    hiddenPositionWrites.append((id, position))
                }
                var frame = frames[id] ?? .zero
                frame.origin = mode == .positionRefusal
                    ? CGPoint(x: position.x + 5, y: position.y)
                    : position
                frames[id] = frame
                return .success
            },
            readPosition: { [self] id, _ in
                if mode == .unknownRead, sizeWriteCount >= 4, !failedRead {
                    failedRead = true
                    return (.cannotComplete, nil)
                }
                return (.success, frames[id]?.origin)
            },
            readSize: { [self] id, _ in (.success, frames[id]?.size) },
            now: { [self] in now },
            sleep: { [self] interval in now += interval },
            currentGeneration: generation
        )
    }
}

private final class ReentrantMutationTrace {
    var frames: [CGWindowID: CGRect] = [:]
    var now: TimeInterval = 0
    var restorationStarts = 0
    var onFirstRead: (() -> Void)?
    private var hasWritten = false
    private var didMutate = false
    private var staleGenerations: Set<UInt64> = []

    func io(generation: @escaping () -> UInt64) -> FrameSizingIO {
        let operationGeneration = generation()
        return FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { [self] id, size, _ in
                if didMutate, staleGenerations.contains(operationGeneration) {
                    restorationStarts += 1
                }
                hasWritten = true
                var frame = frames[id] ?? .zero
                frame.size = size
                frames[id] = frame
                return .success
            },
            writePosition: { [self] id, position, _ in
                var frame = frames[id] ?? .zero
                frame.origin = position
                frames[id] = frame
                return .success
            },
            readPosition: { [self] id, _ in
                if hasWritten && !didMutate {
                    didMutate = true
                    staleGenerations.insert(operationGeneration)
                    onFirstRead?()
                }
                return (.success, frames[id]?.origin)
            },
            readSize: { [self] id, _ in (.success, frames[id]?.size) },
            now: { [self] in now },
            sleep: { [self] interval in now += interval },
            currentGeneration: generation
        )
    }
}

/// Writes always land, except that one window refuses to grow past a cap.
/// The candidate therefore reads back short of its target while every
/// original still fits, so the restoration pass writes each window back
/// exactly where it was.
private final class CappedSizingTrace {
    var frames: [CGWindowID: CGRect]
    private var now: TimeInterval = 0
    private let cappedWindowID: CGWindowID
    private let cap: CGSize

    init(frames: [CGWindowID: CGRect], cappedWindowID: CGWindowID, cap: CGSize) {
        self.frames = frames
        self.cappedWindowID = cappedWindowID
        self.cap = cap
    }

    func io(generation: @escaping () -> UInt64) -> FrameSizingIO {
        FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { [self] id, size, _ in
                var frame = frames[id] ?? .zero
                frame.size = id == cappedWindowID
                    ? CGSize(width: min(size.width, cap.width), height: min(size.height, cap.height))
                    : size
                frames[id] = frame
                return .success
            },
            writePosition: { [self] id, position, _ in
                var frame = frames[id] ?? .zero
                frame.origin = position
                frames[id] = frame
                return .success
            },
            readPosition: { [self] id, _ in (.success, frames[id]?.origin) },
            readSize: { [self] id, _ in (.success, frames[id]?.size) },
            now: { [self] in now },
            sleep: { [self] interval in now += interval },
            currentGeneration: generation
        )
    }
}

/// The attempt's main-thread budget, on the passes' own virtual clock.
final class TilingEnginePassBudgetTests: XCTestCase {
    private let usable = CGRect(x: 0, y: 0, width: 1600, height: 1000)

    private func fixture(_ count: Int) -> (engine: TilingEngine, tree: BSPTree, trace: SlowAppTrace,
                                           originals: [CGWindowID: CGRect]) {
        let tree = BSPTree()
        var originals: [CGWindowID: CGRect] = [:]
        for index in 0..<count {
            let window = makeWindow(id: CGWindowID(1101 + index))
            XCTAssertTrue(tree.insert(window, maxDepth: count))
            originals[window.windowID] = CGRect(x: 40 + 20 * index, y: 40 + 20 * index, width: 400, height: 300)
        }
        let trace = SlowAppTrace(frames: originals)
        // a screen well past the rect, so no target hangs off it and nothing
        // is staged in place: the setter counts below would otherwise follow
        // the host's screen and Dock
        let screen = RoomyTestScreen()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        return (engine, tree, trace, originals)
    }

    /// a hung app can spend the whole budget inside the candidate. the
    /// rollback after it still gets its own 0.75 s, not the 0.25 s the
    /// budget would leave it, so it puts every window back instead of
    /// stopping mid-write
    func testARollbackAfterACandidateThatSpentTheBudgetRestoresEveryWindow() {
        let (engine, tree, trace, originals) = fixture(3)
        trace.firstWriteCost = PassBudget.total + 0.1
        // nine setters at 50 ms: past the floor, inside the rollback's own
        trace.setterCost = 0.05

        let outcome = engine.applyVerifiedLayout(tree, in: usable, generation: engine.beginLayoutGeneration(),
                                                 originalFrames: originals)

        guard case .rejectedRestored(reason: .deadlineExceeded, _, _) = outcome else {
            return XCTFail("expected a complete rollback, got \(outcome)")
        }
        XCTAssertEqual(trace.frames, originals, "every window is back")
        XCTAssertGreaterThan(trace.now, PassBudget.total, "the candidate spent the budget")
    }

    /// the candidate and its rollback leave less than the floor of the
    /// budget, so the timeout recovery's retry does not start: no setter
    /// past the rollback's, and the refusal stands restored
    func testOnceTheBudgetIsSpentTheTimeoutRetryDoesNotStart() {
        let (engine, tree, trace, originals) = fixture(8)
        // 24 setters at 25 ms and a read that times out at 100 ms: 0.7 s,
        // inside the candidate's 0.86 s. the rollback's 24 at 45 ms and a
        // settle take 1.11 s of its 1.25 s, leaving 0.19 s
        trace.setterCost = 0.025
        trace.afterTimeoutSetterCost = 0.045

        let outcome = engine.applyVerifiedLayout(tree, in: usable, generation: engine.beginLayoutGeneration(),
                                                 originalFrames: originals)

        guard case let .rejectedRestored(reason, _, _) = outcome else {
            return XCTFail("expected the candidate's refusal, restored, got \(outcome)")
        }
        XCTAssertTrue(reason.isDirectCannotComplete, "\(reason)")
        XCTAssertEqual(trace.setters, 48, "the candidate's 24 and the rollback's 24, no retry")
        XCTAssertEqual(trace.frames, originals)
        XCTAssertLessThan(trace.now, PassBudget.total)
    }

    /// the admission recovery's narrowing rounds share one budget. an
    /// attempt inside it finds what the earlier rounds spent, so the
    /// timeout retry it would get on a budget of its own does not start;
    /// its rollback still runs, on its own deadline
    func testAnAttemptInASharedBudgetFindsWhatEarlierRoundsSpent() {
        let fixture = timeoutRecoveryFixture(mode: .readTimeout)

        let outcome = fixture.engine.sharingOnePassBudget { () -> TilingEngine.LayoutApplicationOutcome in
            fixture.trace.advance(by: PassBudget.total - 0.1)
            XCTAssertFalse(fixture.engine.passBudgetLeft)
            return fixture.engine.applyVerifiedLayout(fixture.tree, in: fixture.usable,
                                                      generation: fixture.generation,
                                                      originalFrames: fixture.originals)
        }

        guard case .rejectedRestored = outcome else {
            return XCTFail("expected the refusal restored without a retry, got \(outcome)")
        }
        XCTAssertEqual(fixture.trace.candidateApplications, 1, "no timeout retry")
        XCTAssertEqual(fixture.trace.restorationApplications, 1)
        XCTAssertEqual(fixture.trace.frames, fixture.originals)
        XCTAssertTrue(fixture.engine.passBudgetLeft, "outside it, every attempt starts its own")
    }
}

/// An app on a virtual clock that answers each setter in `setterCost`.
/// `firstWriteCost` is a hung first write that answers late. With
/// `afterTimeoutSetterCost` set, the first position read times out at its
/// messaging timeout, and every setter after it costs that instead.
private final class SlowAppTrace {
    var frames: [CGWindowID: CGRect]
    var now: TimeInterval = 0
    var setterCost: TimeInterval = 0
    var firstWriteCost: TimeInterval?
    var afterTimeoutSetterCost: TimeInterval?
    private(set) var setters = 0
    private var timedOut = false

    init(frames: [CGWindowID: CGRect]) {
        self.frames = frames
    }

    func io(_ generation: @escaping () -> UInt64) -> FrameSizingIO {
        FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { [self] id, size, _ in
                spend()
                frames[id]?.size = size
                return .success
            },
            writePosition: { [self] id, position, _ in
                spend()
                frames[id]?.origin = position
                return .success
            },
            readPosition: { [self] id, timeout in
                if afterTimeoutSetterCost != nil, !timedOut {
                    timedOut = true
                    now += timeout
                    return (.cannotComplete, nil)
                }
                return (.success, frames[id]?.origin)
            },
            readSize: { [self] id, _ in (.success, frames[id]?.size) },
            now: { [self] in now },
            sleep: { [self] interval in now += interval },
            currentGeneration: generation
        )
    }

    private func spend() {
        setters += 1
        if let cost = firstWriteCost {
            firstWriteCost = nil
            now += cost
        } else {
            now += timedOut ? afterTimeoutSetterCost ?? setterCost : setterCost
        }
    }
}

/// Issue #99: an app slow to answer a size write that narrows it. Telegram
/// took 100–251 ms for those. The call times out at 100 ms, the app still
/// carries the write out, and it answers nothing else until it has.
final class TilingEngineSlowWriteRollbackTests: XCTestCase {
    private let usable = CGRect(x: 0, y: 0, width: 1600, height: 1000)

    /// the candidate's narrowing write to the slow window times out, so the
    /// pass stops before the window after it. the rollback opens that
    /// window's writes while the app is still busy with the late size. on
    /// the 100 ms call timeout that also times out and the layout is left
    /// degraded, half-applied. on the recovery budget's 250 ms the rollback
    /// waits the app out and verifies, and the timeout retry lays the whole
    /// layout out
    func testARollbackOutwaitsTheWriteItIsUndoing() {
        let tree = BSPTree()
        let windows = [makeWindow(id: 9901), makeWindow(id: 9902), makeWindow(id: 9903)]
        for window in windows { XCTAssertTrue(tree.insert(window, maxDepth: 3)) }
        let originals: [CGWindowID: CGRect] = [
            9901: CGRect(x: 8, y: 8, width: 788, height: 984),
            9902: CGRect(x: 400, y: 8, width: 1192, height: 984),
            9903: CGRect(x: 820, y: 30, width: 760, height: 900)
        ]
        let trace = BusyAppTrace(frames: originals, slowWindowID: 9902, narrowingCost: 0.22)
        let screen = StagingTestScreen()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let targets = Dictionary(uniqueKeysWithValues: tree.layout(
            in: usable, gap: engine.gapSize, padding: engine.outerPadding
        ).map { ($0.0.windowID, $0.1) })
        XCTAssertLessThan(targets[9902]!.width, originals[9902]!.width, "the slow window narrows")

        let outcome = engine.applyVerifiedLayout(tree, in: usable, generation: engine.beginLayoutGeneration(),
                                                 originalFrames: originals)

        guard case .accepted = outcome else {
            return XCTFail("expected the timeout retry to lay the layout out, got \(outcome)")
        }
        XCTAssertEqual(trace.frames, targets, "every window on its target, the one after the slow one too")
        XCTAssertGreaterThanOrEqual(trace.restorationTimeout, 0.25,
                                    "the rollback calls on the recovery budget's timeout")
    }
}

/// One slow app on a virtual clock. A size write that narrows `slowWindowID`
/// keeps its app busy for `narrowingCost`. A call to that window waits for
/// the app; one that would wait past its timeout answers -25204 at the
/// timeout and still lands when the app gets to it. Other windows answer at
/// once.
private final class BusyAppTrace {
    var frames: [CGWindowID: CGRect]
    private(set) var restorationTimeout: TimeInterval = 0
    private var now: TimeInterval = 0
    private var busyUntil: TimeInterval = 0
    private var pending: [(at: TimeInterval, id: CGWindowID, size: CGSize)] = []
    private let originals: [CGWindowID: CGRect]
    private let slowWindowID: CGWindowID
    private let narrowingCost: TimeInterval

    init(frames: [CGWindowID: CGRect], slowWindowID: CGWindowID, narrowingCost: TimeInterval) {
        self.frames = frames
        self.originals = frames
        self.slowWindowID = slowWindowID
        self.narrowingCost = narrowingCost
    }

    private func land() {
        for change in pending where change.at <= now { frames[change.id]?.size = change.size }
        pending.removeAll { $0.at <= now }
    }

    /// waits for the app, then spends `cost`. false when that runs past
    /// `timeout`: the caller gets -25204 at the timeout, the work still
    /// happens
    private func call(_ id: CGWindowID, timeout: TimeInterval, cost: TimeInterval = 0) -> (Bool, TimeInterval) {
        land()
        guard id == slowWindowID else { return (true, now) }
        let start = max(now, busyUntil)
        let done = start + cost
        busyUntil = done
        if done - now > timeout {
            now += timeout
            land()
            return (false, done)
        }
        now = done
        land()
        return (true, done)
    }

    func io(_ generation: @escaping () -> UInt64) -> FrameSizingIO {
        var io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { [self] id, size, timeout in
                let narrowing = size.width < (frames[id]?.width ?? 0) - 1
                let (answered, at) = call(id, timeout: timeout, cost: narrowing ? narrowingCost : 0)
                if answered { frames[id]?.size = size } else { pending.append((at, id, size)) }
                return answered ? .success : .cannotComplete
            },
            writePosition: { [self] id, position, timeout in
                if position == originals[id]?.origin { restorationTimeout = max(restorationTimeout, timeout) }
                let (answered, _) = call(id, timeout: timeout)
                if answered { frames[id]?.origin = position }
                return answered ? .success : .cannotComplete
            },
            readPosition: { [self] id, timeout in
                let (answered, _) = call(id, timeout: timeout)
                return answered ? (.success, frames[id]?.origin) : (.cannotComplete, nil)
            },
            readSize: { [self] id, timeout in
                let (answered, _) = call(id, timeout: timeout)
                return answered ? (.success, frames[id]?.size) : (.cannotComplete, nil)
            },
            now: { [self] in now },
            sleep: { [self] interval in now += interval; land() },
            currentGeneration: generation
        )
        // opening a window's writes reads its enhanced-UI flag: an AX call
        // like any other, and the one dex157's rollback timed out on
        io.beginFrameWrite = { [self] id, timeout, _ in
            let (answered, _) = call(id, timeout: timeout)
            return answered ? .ready(.noop(windowID: id)) : .failed(.cannotComplete)
        }
        return io
    }
}

/// Issue #99, part 2: a size written where a window stands is clamped at the
/// screen's edge (AppKit does this to any window, seen on the hub), and an
/// app like Telegram takes 32 pt off its height when a size write carries it
/// across its layout switch. In the plain order the crossing write is the
/// last one, so nothing puts the 32 pt back.
final class TilingEngineInPlaceStagingTests: XCTestCase {
    private let usable = CGRect(x: 0, y: 0, width: 1600, height: 1000)

    private func fixture() -> (engine: TilingEngine, tree: BSPTree, trace: ClampingAppTrace,
                               originals: [CGWindowID: CGRect], targets: [CGWindowID: CGRect]) {
        let tree = BSPTree()
        for id in [CGWindowID(9911), 9912, 9913] { XCTAssertTrue(tree.insert(makeWindow(id: id), maxDepth: 3)) }
        let screen = StagingTestScreen()
        var trace: ClampingAppTrace!
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        // the stack is the target; the two right windows start as columns
        let targets = Dictionary(uniqueKeysWithValues: tree.layout(
            in: usable, gap: engine.gapSize, padding: engine.outerPadding
        ).map { ($0.0.windowID, $0.1) })
        let top = targets[9912]!, bottom = targets[9913]!
        XCTAssertEqual(top.minX, bottom.minX, "a stack on the right")
        let column = (top.width - engine.gapSize) / 2
        let originals: [CGWindowID: CGRect] = [
            9911: targets[9911]!,
            9912: CGRect(x: top.minX, y: top.minY, width: column, height: bottom.maxY - top.minY),
            9913: CGRect(x: top.maxX - column, y: top.minY, width: column, height: bottom.maxY - top.minY)
        ]
        trace = ClampingAppTrace(frames: originals, screen: usable, switchWindowID: 9913, switchWidth: 600)
        return (engine, tree, trace, originals, targets)
    }

    /// back to a stack: the right column's target hangs off the screen from
    /// where it stands, so it moves first, takes the crossing write there and
    /// gets its height back from the last size
    func testAWindowWhoseTargetHangsOffFromWhereItStandsIsStagedAndLands() {
        let (engine, tree, trace, originals, targets) = fixture()

        let outcome = engine.applyVerifiedLayout(tree, in: usable, generation: engine.beginLayoutGeneration(),
                                                 originalFrames: originals)

        guard case .accepted = outcome else {
            return XCTFail("expected the staged write to land, got \(outcome)")
        }
        XCTAssertEqual(trace.frames, targets)
        XCTAssertEqual(trace.writes[9913], ["position", "size", "position", "size"], "staged: moved first")
        XCTAssertEqual(trace.writes[9912], ["size", "position", "size"], "fits from where it stands")
    }

    /// the window before it times out, so the layout is rolled back and
    /// retried on the longer budget. the rollback put the column back where
    /// its target hangs off again, so the retry stages it too
    func testTheTimeoutRetryStagesAsTheFirstPassDid() {
        let (engine, tree, trace, originals, targets) = fixture()
        trace.slowFirstSize = (9912, 0.15)

        let outcome = engine.applyVerifiedLayout(tree, in: usable, generation: engine.beginLayoutGeneration(),
                                                 originalFrames: originals)

        guard case .accepted = outcome else {
            return XCTFail("expected the timeout retry to land, got \(outcome)")
        }
        XCTAssertEqual(trace.frames, targets)
        // the rollback writes it first, in place: it fits from there
        XCTAssertEqual(trace.writes[9913], ["size", "position", "size", "position", "size", "position", "size"],
                       "rolled back in place, then the retry staged it")
    }
}

private final class StagingTestScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 0, y: 0, width: 1600, height: 1000) }
    override var visibleFrame: NSRect { frame }
}

private final class RoomyTestScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 0, y: 0, width: 2560, height: 1440) }
    override var visibleFrame: NSRect { frame }
}

/// Windows on a virtual clock that clamp a size at the screen's right and
/// bottom edges from where they stand. `switchWindowID` loses 32 pt of height,
/// bottom edge kept, when a size write takes it from under `switchWidth` to
/// at least that. `slowFirstSize` makes one window's first size write busy
/// its app for that long: past the call's timeout it answers -25204 and
/// lands late, and every call to that window waits for it.
private final class ClampingAppTrace {
    var frames: [CGWindowID: CGRect]
    var slowFirstSize: (CGWindowID, TimeInterval)?
    private(set) var writes: [CGWindowID: [String]] = [:]
    private var now: TimeInterval = 0
    private var busyUntil: [CGWindowID: TimeInterval] = [:]
    private var pending: [(at: TimeInterval, id: CGWindowID, size: CGSize)] = []
    private let screen: CGRect
    private let switchWindowID: CGWindowID
    private let switchWidth: CGFloat

    init(frames: [CGWindowID: CGRect], screen: CGRect, switchWindowID: CGWindowID, switchWidth: CGFloat) {
        self.frames = frames
        self.screen = screen
        self.switchWindowID = switchWindowID
        self.switchWidth = switchWidth
    }

    private func land() {
        for change in pending where change.at <= now { resize(change.id, to: change.size) }
        pending.removeAll { $0.at <= now }
    }

    private func resize(_ id: CGWindowID, to size: CGSize) {
        guard var frame = frames[id] else { return }
        let before = frame.width
        frame.size = CGSize(width: min(size.width, screen.maxX - frame.minX),
                            height: min(size.height, screen.maxY - frame.minY))
        if id == switchWindowID, before < switchWidth, frame.width >= switchWidth {
            frame.origin.y += 32
            frame.size.height -= 32
        }
        frames[id] = frame
    }

    /// waits for the window's app, then spends `cost`. false when that runs
    /// past `timeout`
    private func call(_ id: CGWindowID, timeout: TimeInterval, cost: TimeInterval = 0) -> (Bool, TimeInterval) {
        land()
        let done = max(now, busyUntil[id] ?? 0) + cost
        busyUntil[id] = done
        if done - now > timeout {
            now += timeout
            land()
            return (false, done)
        }
        now = done
        land()
        return (true, done)
    }

    func io(_ generation: @escaping () -> UInt64) -> FrameSizingIO {
        var io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { [self] id, size, timeout in
                writes[id, default: []].append("size")
                var cost: TimeInterval = 0
                if let (slow, slowCost) = slowFirstSize, slow == id {
                    cost = slowCost
                    slowFirstSize = nil
                }
                let (answered, at) = call(id, timeout: timeout, cost: cost)
                if answered { resize(id, to: size) } else { pending.append((at, id, size)) }
                return answered ? .success : .cannotComplete
            },
            writePosition: { [self] id, position, timeout in
                writes[id, default: []].append("position")
                let (answered, _) = call(id, timeout: timeout)
                if answered { frames[id]?.origin = position }
                return answered ? .success : .cannotComplete
            },
            readPosition: { [self] id, timeout in
                let (answered, _) = call(id, timeout: timeout)
                return answered ? (.success, frames[id]?.origin) : (.cannotComplete, nil)
            },
            readSize: { [self] id, timeout in
                let (answered, _) = call(id, timeout: timeout)
                return answered ? (.success, frames[id]?.size) : (.cannotComplete, nil)
            },
            now: { [self] in now },
            sleep: { [self] interval in now += interval; land() },
            currentGeneration: generation
        )
        io.beginFrameWrite = { [self] id, timeout, _ in
            let (answered, _) = call(id, timeout: timeout)
            return answered ? .ready(.noop(windowID: id)) : .failed(.cannotComplete)
        }
        return io
    }
}
