import Cocoa
import XCTest
@testable import HyprMac

// the write gate judges a user action's whole tree with LayoutFit before any
// write. one that cannot fit is refused with nothing written, no glide and no
// unverified mark. synthetic screens, so none of this skips headless.

final class LayoutFitGateTests: XCTestCase {

    private let screen = GateTestScreen()
    private var io: FloorIO!
    private var engine: TilingEngine!
    private var glides: [[TeleportMove]] = []

    override func setUp() {
        io = FloorIO()
        let io = io!
        engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] in [screen] }),
                              frameSizingIOFactory: { _, generation in io.io(generation) })
        glides = []
        engine.onTeleportWillWrite = { [unowned self] in glides.append($0) }
    }

    private var rect: CGRect { engine.displayManager.cgRect(for: screen) }

    private func tree(_ workspace: Int = 1) -> BSPTree? {
        engine.existingTree(forWorkspace: workspace, screen: screen)
    }

    /// windows tiled on `workspace`, each standing on its tile
    @discardableResult
    private func seed(_ ids: [CGWindowID], workspace: Int = 1) -> [HyprWindow] {
        let windows = ids.map { makeWindow(id: $0) }
        for (window, frame) in engine.seedTree(windows, onWorkspace: workspace, screen: screen) {
            io.frames[window.windowID] = frame
        }
        return windows
    }

    /// an observed floor the memory knows and the fake app keeps
    private func floor(_ window: HyprWindow, _ size: CGSize) {
        window.observedMinSize = size
        window.minSizeProvenance = .observed
        engine.primeMinimumSizes([window])
        io.floors[window.windowID] = size
    }

    // MARK: - toggle

    /// two columns that cannot stack: the toggle is refused before writing
    func testKnownInfeasibleToggleWritesNothing() throws {
        let windows = seed([1, 2])
        floor(windows[0], CGSize(width: 0, height: 500))
        floor(windows[1], CGSize(width: 0, height: 600))
        let before = io.frames
        let pin = tree()?.root.splitOverride

        let outcome = engine.toggleSplit(windows[0], onWorkspace: 1, screen: screen)

        XCTAssertEqual(outcome, .refusedBeforeWriting(conflict: 2), "2 is furthest over its stacked slot")
        XCTAssertEqual(io.sizeWriteCount, 0)
        XCTAssertEqual(io.positionWriteCount, 0)
        XCTAssertEqual(io.frames, before)
        XCTAssertTrue(glides.isEmpty, "no glide for a toggle that won't happen")
        XCTAssertEqual(try XCTUnwrap(tree()).root.splitOverride, pin, "the split's pin was put back")
        XCTAssertEqual(tree()?.root.splitOverrideIsAutomatic, true, "the toggle's user pin is gone")
    }

    func testRefusedBeforeWritingNeitherPublishesNorMarks() {
        let windows = seed([1, 2])
        floor(windows[0], CGSize(width: 0, height: 500))
        floor(windows[1], CGSize(width: 0, height: 600))
        let before = tree()?.structuralFingerprint()

        _ = engine.toggleSplit(windows[0], onWorkspace: 1, screen: screen)

        XCTAssertTrue(engine.unverifiedLayouts.isEmpty, "nothing moved, so the key still speaks for its frames")
        XCTAssertEqual(tree()?.structuralFingerprint(), before)
        XCTAssertEqual(TilingEngine.failure(of: .refusedBeforeWriting(conflict: 2)), .noFittingSlot(2))
    }

    /// 1 | (2 / 3), the pair's axis read off its rect, not pinned
    private func seedPairOnTheRight() -> [HyprWindow] {
        let windows = seed([1, 2, 3])
        let root = tree()?.root
        XCTAssertEqual(root?.left?.window?.windowID, 1, "precondition: 1 | (2 / 3)")
        XCTAssertEqual(root?.right?.allWindows().map(\.windowID), [2, 3], "precondition: 1 | (2 / 3)")
        root?.right?.splitOverride = nil
        return windows
    }

    /// 1 | (2 / 3). The toggle stacks 1 over the pair, which would then sit
    /// side by side too wide for their floors. The pair's own axis is free,
    /// so it flips, and the toggle goes through.
    func testToggleThatFitsAfterAnAutomaticFlipIsAccepted() throws {
        let windows = seedPairOnTheRight()
        floor(windows[1], CGSize(width: 900, height: 0))
        floor(windows[2], CGSize(width: 900, height: 0))

        let outcome = engine.toggleSplit(windows[0], onWorkspace: 1, screen: screen)

        guard case .accepted = outcome else { return XCTFail("expected the toggle to land, got \(outcome)") }
        let root = try XCTUnwrap(tree()?.root)
        XCTAssertEqual(root.splitOverride, .vertical)
        XCTAssertFalse(root.splitOverrideIsAutomatic, "the toggle's pin is the user's")
        let pair = try XCTUnwrap(root.right)
        XCTAssertEqual(pair.splitOverride, .vertical, "the pair stacked")
        XCTAssertTrue(pair.splitOverrideIsAutomatic)
        let inner = rect.insetBy(dx: engine.outerPadding, dy: engine.outerPadding)
        XCTAssertEqual(io.frames[2]?.width ?? 0, inner.width, accuracy: 1)
        XCTAssertEqual(io.frames[3]?.width ?? 0, inner.width, accuracy: 1)
        XCTAssertEqual(io.frames[2]?.minX ?? 0, io.frames[3]?.minX ?? 1, accuracy: 1)
    }

    /// The gate adopted a tree whose automatic pin was chosen for this rect,
    /// so it is marked as laid out there: a later pass in the same
    /// orientation keeps the pin, and a turned rect still drops it.
    func testAReshapedTreeAdoptedAtTheGateKeepsItsRect() throws {
        let windows = seedPairOnTheRight()
        floor(windows[1], CGSize(width: 900, height: 0))
        floor(windows[2], CGSize(width: 900, height: 0))
        let portrait = CGRect(x: 0, y: 0, width: 1000, height: 1600)
        try XCTUnwrap(tree()).lastLayoutRect = portrait

        guard case .accepted = engine.toggleSplit(windows[0], onWorkspace: 1, screen: screen) else {
            return XCTFail("precondition: the toggle landed")
        }
        XCTAssertEqual(tree()?.lastLayoutRect, rect)

        let pass = engine.tileWindows(windows, onWorkspace: 1, screen: screen)
        XCTAssertNil(pass.failure, "precondition: the background pass was accepted")
        let pair = try XCTUnwrap(tree()?.root.right)
        XCTAssertEqual(pair.splitOverride, .vertical, "a pass on the same rect keeps the new pin")
        XCTAssertTrue(pair.splitOverrideIsAutomatic)

        let live = try XCTUnwrap(tree())
        live.dropAutomaticSplitOverrides(ifTurnedTo: portrait)
        XCTAssertNil(live.root.right?.splitOverride, "a turned rect drops it")
        XCTAssertEqual(live.root.splitOverride, .vertical, "the user's pin stays")
    }

    // MARK: - keyboard resize

    /// 1 grows to the right into 2's floor. The split stops where 2 keeps
    /// its floor, and nothing is written below it.
    func testResizeIntoAKnownFloorStopsAtTheFloor() throws {
        let windows = seed([1, 2])
        let start = try XCTUnwrap(io.frames[2]).width
        floor(windows[1], CGSize(width: start - 30, height: 0))

        let outcome = engine.resizeInDirection(windows[0], direction: .right, onWorkspace: 1, screen: screen)

        guard case .accepted = outcome else { return XCTFail("expected the resize to land, got \(String(describing: outcome))") }
        XCTAssertEqual(io.frames[2]?.width ?? 0, start - 30, accuracy: 1, "2 stopped at its floor")
        XCTAssertGreaterThan(io.frames[1]?.width ?? 0, start, "1 grew")
        XCTAssertTrue(io.sizesWritten(2).allSatisfy { $0.width >= start - 30 - 0.5 },
                      "no write below the floor: \(io.sizesWritten(2))")
        XCTAssertEqual(tree()?.root.userSetRatio, true)
    }

    /// 2 already stands at its floor: the split has no room to move, so the
    /// resize is refused before writing, naming 2
    func testResizeThatCannotMoveIsRefusedBeforeWriting() throws {
        let windows = seed([1, 2])
        let start = try XCTUnwrap(io.frames[2]).width
        floor(windows[1], CGSize(width: start, height: 0))
        let ratio = try XCTUnwrap(tree()).root.splitRatio

        let outcome = engine.resizeInDirection(windows[0], direction: .right, onWorkspace: 1, screen: screen)

        XCTAssertEqual(outcome, .refusedBeforeWriting(conflict: 2))
        XCTAssertEqual(io.sizeWriteCount, 0)
        XCTAssertEqual(tree()?.root.splitRatio, ratio)
        XCTAssertEqual(tree()?.root.userSetRatio, false, "the snapshot came back")
        XCTAssertTrue(engine.unverifiedLayouts.isEmpty)
    }

    /// 2 already stands under its floor. pressing right shrinks it more,
    /// so the judge would slide the split left, against the key: refused
    /// before writing instead
    func testResizeNeverMovesTheSplitAgainstTheKey() throws {
        let windows = seed([1, 2])
        let start = try XCTUnwrap(io.frames[2]).width
        floor(windows[1], CGSize(width: start + 100, height: 0))
        let ratio = try XCTUnwrap(tree()).root.splitRatio

        let outcome = engine.resizeInDirection(windows[0], direction: .right, onWorkspace: 1, screen: screen)

        XCTAssertEqual(outcome, .refusedBeforeWriting(conflict: 2))
        XCTAssertEqual(io.sizeWriteCount, 0)
        XCTAssertEqual(io.positionWriteCount, 0)
        XCTAssertEqual(tree()?.root.splitRatio, ratio)
    }

    /// 1 | (2 / 3), focus on 1. 2's width floor holds the root split, and
    /// 3 is over its slot on height, which the press doesn't touch. the
    /// shake goes on 2, the window that holds the split
    func testAStalledResizeShakesTheWindowThatHoldsTheSplit() throws {
        let windows = seedPairOnTheRight()
        floor(windows[1], CGSize(width: try XCTUnwrap(io.frames[2]).width, height: 0))
        floor(windows[2], CGSize(width: 0, height: 700))

        let outcome = engine.resizeInDirection(windows[0], direction: .right, onWorkspace: 1, screen: screen)

        XCTAssertEqual(outcome, .refusedBeforeWriting(conflict: 2))
        XCTAssertEqual(io.sizeWriteCount, 0)
    }

    /// the same tree with the root split clamped under a point: no floor
    /// holds it, so the shake goes on the focused window, not on 3
    func testAClampedResizeShakesTheFocusedWindow() throws {
        let windows = seedPairOnTheRight()
        floor(windows[2], CGSize(width: 0, height: 700))
        let live = try XCTUnwrap(tree())
        live.root.splitRatio = TilingConfig.maxRatio - 0.0003
        live.root.userSetRatio = true

        let outcome = engine.resizeInDirection(windows[0], direction: .right, onWorkspace: 1, screen: screen)

        XCTAssertEqual(outcome, .refusedBeforeWriting(conflict: 1))
        XCTAssertEqual(io.sizeWriteCount, 0)
    }

    /// 1 and 2 can't stand side by side, only stacked. a resize never
    /// flips the split it moves: the press is refused with the shake
    func testAResizeNeverFlipsTheSplitItMoves() throws {
        let windows = seed([1, 2])
        floor(windows[0], CGSize(width: 900, height: 0))
        floor(windows[1], CGSize(width: 900, height: 0))
        let pin = tree()?.root.splitOverride

        let outcome = engine.resizeInDirection(windows[0], direction: .right, onWorkspace: 1, screen: screen)

        XCTAssertEqual(outcome, .refusedBeforeWriting(conflict: 2))
        XCTAssertEqual(io.sizeWriteCount, 0)
        XCTAssertEqual(tree()?.root.splitOverride, pin, "the split keeps its axis")
    }

    /// 1 | (2 / (3 | 4)) toggled at the root leaves a chain no axis flip
    /// can fit. a 2x2 rebuild would, but a rebuild is the automatic
    /// policy's step: the toggle is refused and nothing is written
    func testUserPolicyNeverReachesTheRebuild() throws {
        let windows = seed([1, 2, 3, 4])
        let root = try XCTUnwrap(tree()?.root)
        XCTAssertEqual(root.left?.window?.windowID, 1, "precondition: a chain")
        XCTAssertEqual(root.right?.right?.allWindows().map(\.windowID), [3, 4], "precondition: a chain")
        for window in windows { floor(window, CGSize(width: 700, height: 450)) }
        let before = tree()?.structuralFingerprint()

        let outcome = engine.toggleSplit(windows[0], onWorkspace: 1, screen: screen)

        guard case .refusedBeforeWriting = outcome else { return XCTFail("expected a refusal, got \(outcome)") }
        XCTAssertEqual(io.sizeWriteCount, 0)
        XCTAssertEqual(io.positionWriteCount, 0)
        XCTAssertEqual(tree()?.structuralFingerprint(), before, "no rebuild reached the tree")
    }

    // MARK: - refusals start nothing

    func testARefusedToggleStartsNoLayoutGeneration() {
        let windows = seed([1, 2])
        floor(windows[0], CGSize(width: 0, height: 500))
        floor(windows[1], CGSize(width: 0, height: 600))
        let generation = engine.currentLayoutGeneration

        XCTAssertEqual(engine.toggleSplit(windows[0], onWorkspace: 1, screen: screen),
                       .refusedBeforeWriting(conflict: 2))
        XCTAssertEqual(engine.currentLayoutGeneration, generation, "a pass in flight is not cancelled for it")
    }

    func testARefusedResizeStartsNoLayoutGeneration() throws {
        let windows = seed([1, 2])
        floor(windows[1], CGSize(width: try XCTUnwrap(io.frames[2]).width, height: 0))
        let generation = engine.currentLayoutGeneration

        XCTAssertEqual(engine.resizeInDirection(windows[0], direction: .right, onWorkspace: 1, screen: screen),
                       .refusedBeforeWriting(conflict: 2))
        XCTAssertEqual(engine.currentLayoutGeneration, generation)
    }

    /// the clamp lets the split move under a point. that is not a silent
    /// no-op: the press is refused with the shake on the focused window
    func testAResizeThatMovesTheSplitUnderAPointIsRefused() throws {
        let windows = seed([1, 2])
        let live = try XCTUnwrap(tree())
        live.root.splitRatio = TilingConfig.maxRatio - 0.0003
        live.root.userSetRatio = true
        for (window, frame) in live.layout(in: rect, gap: engine.gapSize, padding: engine.outerPadding) {
            io.frames[window.windowID] = frame
        }
        let generation = engine.currentLayoutGeneration

        let outcome = engine.resizeInDirection(windows[0], direction: .right, onWorkspace: 1, screen: screen)

        XCTAssertEqual(outcome, .refusedBeforeWriting(conflict: 1))
        XCTAssertEqual(ActionDispatcher.refusalTarget(outcome, 1), 1)
        XCTAssertEqual(io.sizeWriteCount, 0)
        XCTAssertEqual(io.positionWriteCount, 0)
        XCTAssertEqual(engine.currentLayoutGeneration, generation)
    }

    /// a maximized member that does not stand exactly on its full frame: a
    /// refused toggle still writes nothing, not even the maximize's refill
    func testARefusedToggleWritesNothingWithAMaximizedMember() {
        let windows = seed([1, 2])
        guard case .maximized = engine.maximize(windows[0], onWorkspace: 1, screen: screen) else {
            return XCTFail("precondition: 1 is maximized")
        }
        floor(windows[0], CGSize(width: 0, height: 500))
        floor(windows[1], CGSize(width: 0, height: 600))
        io.frames[1]?.size.width -= 3
        let sizes = io.sizeWriteCount, positions = io.positionWriteCount

        let outcome = engine.toggleSplit(windows[0], onWorkspace: 1, screen: screen)

        guard case .refusedBeforeWriting = outcome else { return XCTFail("expected a refusal, got \(outcome)") }
        XCTAssertEqual(io.sizeWriteCount, sizes)
        XCTAssertEqual(io.positionWriteCount, positions)
        XCTAssertEqual(engine.maximizedWindowID(onWorkspace: 1, screen: screen), 1, "the maximize stands")
    }

    // MARK: - automatic callers

    /// the batch move keeps the leaf-only outlook. its callers, a layout
    /// restore and a relaunch, are automatic: a destination whose whole
    /// tree the user judge would refuse (a user pin, learned floors) still
    /// reads as fitting, as before, and the restore's own judge shapes it
    func testTheBatchMoveOutlookStaysLeafOnly() throws {
        let windows = seed([1, 2], workspace: 2)
        let root = try XCTUnwrap(tree(2)?.root)
        root.splitOverride = .horizontal
        root.splitOverrideIsAutomatic = false
        let incoming = makeWindow(id: 3)
        floor(windows[0], CGSize(width: 900, height: 700))
        floor(windows[1], CGSize(width: 600, height: 400))
        floor(incoming, CGSize(width: 750, height: 400))

        XCTAssertEqual(engine.projectedAdmissionOutlook(windows + [incoming], incoming: [3],
                                                        onWorkspace: 2, screen: screen), .fits)
        XCTAssertEqual(io.sizeWriteCount, 0)
    }

    /// 1 | 2 under the user's side-by-side pin, both too tall to stack.
    /// 3 fits beside neither and under neither, so it is the one left out.
    /// it never costs an incumbent its tile or the user's pin
    func testAnArrivalNeverFloatsOrReshapesTheIncumbents() throws {
        let windows = seed([1, 2])
        let root = try XCTUnwrap(tree()?.root)
        root.splitOverride = .horizontal
        root.splitOverrideIsAutomatic = false
        floor(windows[0], CGSize(width: 900, height: 900))
        floor(windows[1], CGSize(width: 650, height: 900))
        let arrival = makeWindow(id: 3)
        io.frames[3] = CGRect(x: 200, y: 200, width: 700, height: 500)
        floor(arrival, CGSize(width: 700, height: 400))

        let result = engine.tileWindows(windows + [arrival], onWorkspace: 1, screen: screen)

        XCTAssertTrue(result.refusedIDs.contains(3), "the arrival is the one refused")
        XCTAssertEqual(result.publishedIDs, [1, 2])
        XCTAssertEqual(tree()?.allWindows.map(\.windowID).sorted(), [1, 2])
        XCTAssertEqual(tree()?.root.splitOverride, .horizontal, "the user's pin stands")
        XCTAssertEqual(tree()?.root.splitOverrideIsAutomatic, false)
        XCTAssertTrue(io.sizesWritten(3).isEmpty, "the arrival was never written")
        XCTAssertEqual(io.frames[3], CGRect(x: 200, y: 200, width: 700, height: 500))
    }

    /// 3 fits 2's slot on its own but not the whole row: 1's floor and the
    /// user's side-by-side pin leave it no room. the gate drops 3 and keeps
    /// 1 | 2 as it was, so a boundary 1's leaf remembers for a reopen stays
    func testANewcomerOnlyDropKeepsTheIncumbentsSlotMemory() throws {
        let windows = seed([1, 2])
        let root = try XCTUnwrap(tree()?.root)
        root.splitOverride = .horizontal
        root.splitOverrideIsAutomatic = false
        let memory = try XCTUnwrap(root.left)
        memory.savedSplitRatio = 0.6
        memory.savedChildWasLeft = true
        floor(windows[0], CGSize(width: 900, height: 0))
        floor(windows[1], CGSize(width: 0, height: 400))
        let arrival = makeWindow(id: 3)
        io.frames[3] = CGRect(x: 200, y: 200, width: 700, height: 500)
        floor(arrival, CGSize(width: 750, height: 400))

        let result = engine.tileWindows(windows + [arrival], onWorkspace: 1, screen: screen)

        XCTAssertEqual(result.refusedIDs, [3])
        XCTAssertTrue(io.sizesWritten(3).isEmpty, "the gate dropped it, not the readback")
        let leaf = try XCTUnwrap(tree()?.root.left)
        XCTAssertEqual(leaf.window?.windowID, 1)
        XCTAssertEqual(leaf.savedSplitRatio, 0.6, "the reopen memory survives")
        XCTAssertEqual(leaf.savedChildWasLeft, true)
    }

    /// side by side holds both floors at the default gap, not at a wider
    /// one. the gap change's pass judges the incumbents again and stacks
    /// them before writing anything side by side
    func testAGapChangeRejudgesTheIncumbents() throws {
        let windows = seed([1, 2])
        floor(windows[0], CGSize(width: 780, height: 0))
        floor(windows[1], CGSize(width: 780, height: 0))

        engine.gapSize = 40
        let result = engine.tileWindows(windows, onWorkspace: 1, screen: screen)

        XCTAssertNil(result.failure)
        try assertStackedAtFullWidth()
    }

    /// the same key on a narrower screen: the incumbents no longer fit side
    /// by side, and the pass stacks them first
    func testASmallerRectOnTheSameKeyRejudgesTheIncumbents() throws {
        let windows = seed([1, 2])
        floor(windows[0], CGSize(width: 780, height: 0))
        floor(windows[1], CGSize(width: 780, height: 0))

        screen.width = 1500
        let result = engine.tileWindows(windows, onWorkspace: 1, screen: screen)

        XCTAssertNil(result.failure)
        try assertStackedAtFullWidth()
    }

    /// floors learned since 1 | 2 was laid out rule out side by side, and
    /// neither stands on its tile. a move's pass is judged like any other
    /// now: 1 and 2 go out stacked, never side by side, and 3, which smart
    /// insert finds no leaf for, is left out as before. flipped on purpose
    /// in P3b; the move's pre-shape scope wrote 1 and 2 side by side under
    /// their floors
    func testAMovePassIsJudgedBeforeItWrites() throws {
        let windows = seed([1, 2])
        floor(windows[0], CGSize(width: 800, height: 0))
        floor(windows[1], CGSize(width: 800, height: 0))
        io.frames[1] = CGRect(x: 100, y: 100, width: 820, height: 500)
        io.frames[2] = CGRect(x: 300, y: 300, width: 820, height: 500)
        let mover = makeWindow(id: 3)
        io.frames[3] = CGRect(x: 200, y: 200, width: 600, height: 500)

        let result = engine.tileWindows(windows + [mover], onWorkspace: 1, screen: screen)

        XCTAssertFalse(engine.isKeepingPreShape)
        XCTAssertEqual(result.refusedIDs, [3], "smart insert left the mover out, as before")
        XCTAssertNil(result.failure)
        try assertStackedAtFullWidth()
    }

    /// a retest never re-asks: under its bypass the judge sees no floors
    /// and would only write the refused candidate again. 3 under 2 gets the
    /// candidate and the adjusted layout, then the rollback, as before the
    /// gate. the refusal is the adjusted pass's own: 3 kept its 450 floor
    /// in a 376 slot and hangs off the bottom
    func testARetestNeverWritesARefusedLayoutAgain() throws {
        let windows = seed([1, 2])
        let arrival = makeWindow(id: 3)
        io.frames[3] = CGRect(x: 200, y: 200, width: 600, height: 500)
        io.floors[2] = CGSize(width: 0, height: 600)
        io.floors[3] = CGSize(width: 0, height: 450)

        let result = engine.revalidateAdmission(windows + [arrival], incoming: [3], onWorkspace: 1, screen: screen)

        XCTAssertFalse(result.published)
        // each pass writes the size twice, around the position
        XCTAssertEqual(io.sizesWritten(3), [
            CGSize(width: 788, height: 488), CGSize(width: 788, height: 488),   // candidate
            CGSize(width: 788, height: 376), CGSize(width: 788, height: 376),   // adjusted
            CGSize(width: 600, height: 500), CGSize(width: 600, height: 500)    // rollback
        ])
        XCTAssertEqual(result.failure, .outsideUsableFrame(3))
    }

    // MARK: - the press's retest

    /// the press sets 3's learned floor aside for its one retest. 3 keeps
    /// it for real, the adjusted pass cannot hold it, and the rollback puts
    /// every window back where it stood. nothing is left overlapping
    func testAPressRetestTheScreenRefusesRollsBackWithNoOverlap() throws {
        let windows = seed([1, 2])
        let arrival = makeWindow(id: 3)
        io.frames[3] = CGRect(x: 50, y: 200, width: 1500, height: 500)
        floor(arrival, CGSize(width: 1500, height: 0))
        let before = io.frames

        let result = engine.revalidateAdmission(windows + [arrival], incoming: [3], onWorkspace: 1,
                                                screen: screen, retest: .press)

        XCTAssertFalse(result.publishedIDs.contains(3))
        XCTAssertNotNil(result.failure)
        XCTAssertFalse(io.sizesWritten(3).isEmpty, "the press got its one visible retest")
        XCTAssertEqual(io.frames, before, "every window went back")
        XCTAssertEqual(tree()?.allWindows.map(\.windowID).sorted(), [1, 2])
        assertNoTileOverlap()
    }

    /// 2 stands parked off the screen. a press's retest would have to write
    /// it on screen to test it, and a rollback could not put it back, so the
    /// press is refused before anything is written
    func testAPressRetestNeverWritesAParkedTenant() throws {
        let windows = seed([1, 2])
        io.frames[2] = CGRect(x: 1595, y: 995, width: 788, height: 984)
        let arrival = makeWindow(id: 3)
        io.frames[3] = CGRect(x: 200, y: 200, width: 600, height: 500)
        floor(arrival, CGSize(width: 1500, height: 0))

        let result = engine.revalidateAdmission(windows + [arrival], incoming: [3], onWorkspace: 1,
                                                screen: screen, retest: .press)

        XCTAssertFalse(result.publishedIDs.contains(3))
        XCTAssertEqual(io.sizeWriteCount, 0, "nothing was written")
        XCTAssertEqual(io.positionWriteCount, 0)
        XCTAssertEqual(io.frames[2], CGRect(x: 1595, y: 995, width: 788, height: 984), "2 stays parked")
        XCTAssertTrue(glides.isEmpty)
    }

    /// a reveal carries a parked mover onto 1 and 2, parked too. every
    /// learned floor is set aside, since the reveal writes the tenants
    /// anyway. the apps keep their floors for real, no adjusted layout
    /// holds them, and the parked originals refuse the rollback. the follow-up asks again with what the
    /// refusal taught, so the screen ends with no tile over another
    func testARevealRetestWhoseRollbackIsRefusedEndsWithNoOverlap() throws {
        let windows = seed([1, 2])
        floor(windows[0], CGSize(width: 900, height: 200))
        floor(windows[1], CGSize(width: 900, height: 200))
        io.frames[1] = CGRect(x: 1595, y: 995, width: 900, height: 400)
        io.frames[2] = CGRect(x: 1596, y: 996, width: 900, height: 400)
        let arrival = makeWindow(id: 3)
        io.frames[3] = CGRect(x: 1597, y: 997, width: 600, height: 900)
        floor(arrival, CGSize(width: 0, height: 900))

        let result = engine.revalidateAdmission(windows + [arrival], incoming: [3], onWorkspace: 1,
                                                screen: screen, retest: .automatic)

        let inner = rect.insetBy(dx: engine.outerPadding, dy: engine.outerPadding)
        for id in try XCTUnwrap(tree()).allWindows.map(\.windowID) {
            let frame = try XCTUnwrap(io.frames[id])
            XCTAssertTrue(inner.insetBy(dx: -1, dy: -1).contains(frame), "\(id) is on the screen: \(frame)")
        }
        XCTAssertFalse(engine.unverifiedLayouts.contains { $0.workspace == 1 },
                       "never a degraded overlap: \(String(describing: result.failure))")
        assertNoTileOverlap()
    }

    /// 1 / 2 stacked on a hidden workspace, each really 1000x448, so they
    /// cannot sit side by side. 3 is moved there while it is hidden, with an
    /// app hint of 1000x0 and really 1000x448. the reveal retests it, the
    /// parked follow-up drops 3 and is accepted. the recovery floats 3 with
    /// a cause that names it, never `first=none` (reviewer probe)
    func testARevealThatRefusesTheMoverFloatsItWithACause() throws {
        screen.width = 1920
        screen.height = 970
        let windows = [makeWindow(id: 1), makeWindow(id: 2)]
        for window in windows {
            io.frames[window.windowID] = CGRect(x: 8, y: 8, width: 1904, height: 473)
            floor(window, CGSize(width: 1000, height: 448))
        }
        engine.tileWindows(windows, onWorkspace: 1, screen: screen)
        // hidden: parked in the corner
        let corner = CGPoint(x: rect.maxX - 1, y: rect.maxY - 1)
        io.frames[1]?.origin = corner
        io.frames[2]?.origin = corner
        let mover = makeWindow(id: 3)
        io.frames[3] = CGRect(origin: corner, size: CGSize(width: 1904, height: 954))
        io.floors[3] = CGSize(width: 1000, height: 448)
        mover.observedMinSize = CGSize(width: 1000, height: 0)
        mover.minSizeProvenance = .appHint
        engine.primeMinimumSizes([mover])
        let rig = wiredRecovery(windows + [mover])

        let result = engine.revalidateAdmission(windows + [mover], incoming: [3], onWorkspace: 1, screen: screen)
        rig.recovery.note(result)
        for _ in 0..<4 { rig.fire() }

        XCTAssertEqual(rig.floated, [3])
        let reason = try XCTUnwrap(rig.reasons.first)
        XCTAssertFalse(reason.contains("first=none"), "a float with no cause: \(reason)")
        XCTAssertTrue(reason.contains("first=noFittingSlot(3)"), "the cause names the mover: \(reason)")
        XCTAssertEqual(tree()?.allWindows.map(\.windowID).sorted(), [1, 2])
        assertNoTileOverlap()
    }

    /// 3's floor is 7 pt over the slot it gets, inside the old 10 pt rule
    /// and outside the fit's 5 pt slack. the retest is accepted, the floor
    /// comes down to what 3 took, and the next press needs no retest
    func testAnAcceptedRetestLowersTheStaleFloorForTheNextPress() throws {
        let windows = seed([1, 2])
        let arrival = makeWindow(id: 3)
        io.frames[3] = CGRect(x: 200, y: 200, width: 600, height: 500)
        arrival.observedMinSize = CGSize(width: 795, height: 0)
        arrival.minSizeProvenance = .observed
        engine.primeMinimumSizes([arrival])
        guard case .revalidatable = engine.admissionOutlook(arrival, onWorkspace: 1, screen: screen) else {
            return XCTFail("precondition: only 3's learned floor is in the way")
        }

        let result = engine.revalidateAdmission(windows + [arrival], incoming: [3], onWorkspace: 1,
                                                screen: screen, retest: .press)

        XCTAssertNil(result.failure)
        XCTAssertTrue(result.publishedIDs.contains(3))
        let floor = try XCTUnwrap(engine.knownMinimumSizes[3]?.size.width)
        XCTAssertLessThanOrEqual(floor, 789, "lowered to what 3 took")
        XCTAssertEqual(engine.admissionOutlook(arrival, onWorkspace: 1, screen: screen), .fits)
    }

    /// the swap's check passed, then 1's floor turned up while the swap
    /// asked about full screen. both sides are judged again before the
    /// glide, and the swap is refused with nothing glided or written
    func testASwapIsJudgedBeforeTheGlideAndWritesNothingWhenItCannotFit() throws {
        let windows = seed([1, 2, 3])
        engine.isInNativeFullScreen = { [unowned self] window in
            if window.windowID == 1, windows[0].minSizeProvenance != .observed {
                floor(windows[0], CGSize(width: 1590, height: 990))
            }
            return false
        }
        XCTAssertTrue(engine.canSwapWindows(windows[0], windows[2], onWorkspace: 1, screen: screen))
        let before = io.frames
        let shape = tree()?.structuralFingerprint()

        let outcome = engine.swapWindowsOutcome(windows[0], windows[2], onWorkspace: 1, screen: screen)

        XCTAssertEqual(outcome, .refusedBeforeWriting(conflict: 1))
        XCTAssertTrue(glides.isEmpty, "no glide")
        XCTAssertEqual(io.sizeWriteCount, 0)
        XCTAssertEqual(io.positionWriteCount, 0)
        XCTAssertEqual(io.frames, before)
        XCTAssertEqual(tree()?.structuralFingerprint(), shape, "both leaves went back")
    }

    /// the float→tile outlook and the insert split the same tile: the
    /// focused one, as the move's pass does (#79)
    func testFloatToTilePlacesTheWindowWhereTheOutlookJudgedIt() throws {
        let windows = seed([1, 2])
        engine.splitTargetSource = { 1 }
        let floater = makeWindow(id: 3)
        io.frames[3] = CGRect(x: 200, y: 200, width: 600, height: 500)
        XCTAssertEqual(engine.admissionOutlook(floater, onWorkspace: 1, screen: screen), .fits)

        let result = engine.forceInsertWindow(floater, toWorkspace: 1, on: screen)

        XCTAssertEqual(result, .inserted)
        let node = try XCTUnwrap(tree()?.root.find(floater))
        let parent = try XCTUnwrap(node.parent)
        XCTAssertEqual((parent.left === node ? parent.right : parent.left)?.window?.windowID, 1,
                       "3 split the focused tile, as judged")
        XCTAssertEqual(tree()?.allWindows.map(\.windowID).sorted(), [1, 2, 3])
        _ = windows
    }

    /// 3 fits 2's leaf on its own, but under the user's side-by-side pin 1
    /// and 2's floors leave no room for the row. the move outlook judges
    /// the whole tree, so it is not "fits". every learned floor is set
    /// aside for the retest, the tenants' too
    func testTheMoveOutlookJudgesTheWholeTree() throws {
        let windows = seed([1, 2])
        let root = try XCTUnwrap(tree()?.root)
        root.splitOverride = .horizontal
        root.splitOverrideIsAutomatic = false
        floor(windows[0], CGSize(width: 900, height: 0))
        floor(windows[1], CGSize(width: 700, height: 0))
        let mover = makeWindow(id: 3)

        guard case .revalidatable = engine.admissionOutlook(mover, onWorkspace: 1, screen: screen) else {
            return XCTFail("the whole tree does not fit on its learned floors")
        }
        XCTAssertEqual(io.sizeWriteCount, 0)
    }

    /// 1 | 2 stands at 0.8, the focused tile is 2 and 2's floor is 400
    /// wide. the outlook projects the insert as the pass does: a solved
    /// ratio resets, a ratio the user set holds. float→tile inserts into
    /// that same projection, so the window lands in the slot judged
    func testFloatToTilePlacesTheWindowInTheOutlooksProjection() throws {
        for userSet in [false, true] {
            setUp()
            let windows = seed([1, 2])
            let root = try XCTUnwrap(tree()?.root)
            root.splitRatio = 0.8
            root.userSetRatio = userSet
            engine.splitTargetSource = { 2 }
            let floater = makeWindow(id: 3)
            io.frames[3] = CGRect(x: 200, y: 200, width: 600, height: 500)
            floor(floater, CGSize(width: 0, height: 300))
            floor(windows[1], CGSize(width: 400, height: 0))
            XCTAssertEqual(engine.admissionOutlook(floater, onWorkspace: 1, screen: screen), .fits)

            XCTAssertEqual(engine.forceInsertWindow(floater, toWorkspace: 1, on: screen), .inserted)

            let node = try XCTUnwrap(tree()?.root.find(floater))
            let parent = try XCTUnwrap(node.parent)
            // at 0.8 2's tile is about 310 wide, under its floor: the pair
            // only fits there at the reset ratio
            XCTAssertEqual((parent.left === node ? parent.right : parent.left)?.window?.windowID,
                           userSet ? 1 : 2, "userSet=\(userSet): 3 went where the outlook put it")
            XCTAssertEqual(tree()?.root.userSetRatio, userSet)
        }
    }

    /// 3 stands parked off the screen and a learned floor buys the swap of
    /// 1 and 2 its retest. the retest would have to write 3 on screen, so
    /// the swap is refused before the glide, with nothing written
    func testASwapRetestWithAParkedTenantShowsNoGlideAndWritesNothing() throws {
        let windows = seed([1, 2, 3])
        // no ratio and no turned axis holds it beside two others
        floor(windows[0], CGSize(width: 1500, height: 900))
        io.frames[3] = CGRect(x: 1595, y: 995, width: 788, height: 488)
        engine.windowServerFrame = { [unowned self] in io.frames[$0] }
        XCTAssertTrue(engine.canSwapWindows(windows[0], windows[1], onWorkspace: 1, screen: screen))
        let before = io.frames

        let outcome = engine.swapWindowsOutcome(windows[0], windows[1], onWorkspace: 1, screen: screen)

        XCTAssertEqual(outcome, .refusedBeforeWriting(conflict: 3))
        XCTAssertTrue(glides.isEmpty, "no glide")
        XCTAssertEqual(io.sizeWriteCount, 0)
        XCTAssertEqual(io.positionWriteCount, 0)
        XCTAssertEqual(io.frames, before)
    }

    /// 1 | (2 / 3), pair axis automatic. 1 needs 600 high, 3 needs 450: the
    /// swap 1<->2 puts 1 over 3 in a stack no ratio holds; flipping the
    /// pair's automatic axis fits. reshape comes before a retest, so the
    /// first press goes through with no refused write (reviewer probe)
    func testASwapThatFitsOnlyByAFlipGoesThroughOnTheFirstPress() throws {
        let windows = seed([1, 2, 3])
        let root = tree()?.root
        XCTAssertEqual(root?.left?.window?.windowID, 1, "precondition: 1 | (2 / 3)")
        root?.right?.splitOverride = nil
        floor(windows[0], CGSize(width: 0, height: 600))
        floor(windows[2], CGSize(width: 0, height: 450))

        let outcome = engine.swapWindowsOutcome(windows[0], windows[1], onWorkspace: 1, screen: screen)

        guard case .accepted = outcome else { return XCTFail("refused on the first press: \(String(describing: outcome))") }
        for (id, floor) in [(CGWindowID(1), CGFloat(600)), (3, 450)] {
            XCTAssertTrue(io.sizesWritten(id).allSatisfy { $0.height >= floor - 5 },
                          "\(id) was never written under its floor: \(io.sizesWritten(id))")
        }
    }

    // MARK: - the policy is the attempt's

    /// 1 | 2 side by side, 2 parked, floors nobody knows yet. the toggle
    /// stacks them, both apps keep 600 high, and 2's parked original
    /// refuses the rollback. the parked follow-up keeps the user policy: it
    /// writes the tree from before the press, the toggle is refused and
    /// shakes, and the root keeps its pin (reviewer probe)
    func testAToggleWhoseRollbackIsRefusedGoesBackToTheTreeBeforeThePress() throws {
        let windows = seed([1, 2])
        let tiles = io.frames
        io.frames[2] = CGRect(x: 1595, y: 995, width: 788, height: 984)
        io.floors[1] = CGSize(width: 0, height: 600)
        io.floors[2] = CGSize(width: 0, height: 600)
        let pins = try userPins()
        let root = try XCTUnwrap(tree()?.root)
        let pin = (root.splitOverride, root.splitOverrideIsAutomatic)

        let outcome = engine.toggleSplit(windows[0], onWorkspace: 1, screen: screen)

        try assertRefusedAndShakes(outcome, focused: 1)
        XCTAssertEqual(tree()?.root.splitOverride, pin.0, "the root's pin is what it was before the press")
        XCTAssertEqual(tree()?.root.splitOverrideIsAutomatic, pin.1)
        XCTAssertEqual(try userPins(), pins)
        XCTAssertEqual(io.frames[1], tiles[1], "1 is back on its tile from before the press")
        XCTAssertEqual(io.frames[2], tiles[2], "2 took its tile from before the press")
        assertNoTileOverlap()
    }

    /// 1 | (2 / 3) at 0.4, the pair's axis free. resizing 1 left widens
    /// the pair past square, so it lies side by side, where 2 and 3 keep
    /// 700 wide each. no ratio holds that, 3's parked original refuses the
    /// rollback, and the follow-up writes the tree from before the press:
    /// the resize is refused and the user's ratio is back
    func testAResizeWhoseRollbackIsRefusedGoesBackToTheTreeBeforeThePress() throws {
        let windows = seedPairOnTheRight()
        let root = try XCTUnwrap(tree()?.root)
        root.splitRatio = 0.4
        root.userSetRatio = true
        XCTAssertNil(engine.tileWindows(windows, onWorkspace: 1, screen: screen).failure,
                     "precondition: 1 | (2 / 3) stands at 0.4")
        let tiles = io.frames
        io.frames[3] = CGRect(x: 1595, y: 995, width: 945, height: 488)
        io.floors[2] = CGSize(width: 700, height: 0)
        io.floors[3] = CGSize(width: 700, height: 0)
        let pins = try userPins()

        let outcome = try XCTUnwrap(engine.resizeInDirection(windows[0], direction: .left,
                                                             onWorkspace: 1, screen: screen))

        try assertRefusedAndShakes(outcome, focused: 1)
        XCTAssertEqual(tree()?.root.splitRatio ?? 0, 0.4, accuracy: 0.001, "the user's ratio is back")
        XCTAssertEqual(try userPins(), pins)
        for id in [CGWindowID(1), 2, 3] {
            XCTAssertEqual(io.frames[id], tiles[id], "\(id) stands on its tile from before the press")
        }
        assertNoTileOverlap()
    }

    /// 1 | (2 / 3) with the pair stacked by the user, 3 parked, floors
    /// nobody knows yet. swapping 1 and 2 puts 1 over 3, where 1 keeps 600
    /// high and 3 keeps 450: no ratio holds both. flipping the user's pin
    /// would, so the old follow-up did. now it writes the trees from before
    /// the press, and the swap is refused with the pin in place
    func testASwapWhoseRollbackIsRefusedNeverFlipsAUserPin() throws {
        let windows = seed([1, 2, 3])
        let pair = try XCTUnwrap(tree()?.root.right)
        pair.splitOverride = .vertical
        pair.splitOverrideIsAutomatic = false
        let tiles = io.frames
        io.frames[3] = CGRect(x: 1595, y: 995, width: 788, height: 488)
        io.floors[1] = CGSize(width: 0, height: 600)
        io.floors[3] = CGSize(width: 0, height: 450)
        let pins = try userPins()

        let outcome = try XCTUnwrap(engine.swapWindowsOutcome(windows[0], windows[1],
                                                              onWorkspace: 1, screen: screen))

        try assertRefusedAndShakes(outcome, focused: 1)
        XCTAssertEqual(try userPins(), pins, "the user's stacked pair is still stacked")
        XCTAssertEqual(tree()?.allWindows.map(\.windowID), [1, 2, 3], "both leaves went back")
        for id in [CGWindowID(1), 2, 3] {
            XCTAssertEqual(io.frames[id], tiles[id], "\(id) stands on its tile from before the press")
        }
        assertNoTileOverlap()
    }

    /// 1 | 2 pinned side by side by the user, 2 parked, floors nobody knows
    /// yet. 3 tiles beside 1, and 1 and 3 keep 600 high each. the first
    /// slot's rollback is refused by 2's parked original: the follow-up
    /// puts 1 | 2 back and 3 where it floated, never a reshaped tree. the
    /// second slot, beside 2, rolls back as usual
    func testAFloatToTileWhoseRollbackIsRefusedPutsTheTreeBack() throws {
        let windows = seed([1, 2])
        let root = try XCTUnwrap(tree()?.root)
        root.splitOverride = .horizontal
        root.splitOverrideIsAutomatic = false
        let tiles = io.frames
        engine.splitTargetSource = { 1 }
        io.frames[2] = CGRect(x: 1595, y: 995, width: 788, height: 984)
        let floater = makeWindow(id: 3)
        let floating = CGRect(x: 200, y: 200, width: 600, height: 700)
        io.frames[3] = floating
        for id in [CGWindowID(1), 2, 3] { io.floors[id] = CGSize(width: 0, height: 600) }
        let pins = try userPins()

        let result = engine.forceInsertWindow(floater, toWorkspace: 1, on: screen)

        guard case .failed(.layoutRejected) = result else {
            return XCTFail("a float→tile no slot holds is refused, got \(result)")
        }
        XCTAssertEqual(tree()?.allWindows.map(\.windowID), [1, 2])
        XCTAssertEqual(try userPins(), pins)
        XCTAssertEqual(io.frames[1], tiles[1])
        XCTAssertEqual(io.frames[2], tiles[2])
        XCTAssertEqual(io.frames[3], floating, "3 is back where it floated")
        assertNoTileOverlap()
        _ = windows
    }

    /// toggle, nothing parked, floors nobody knows yet. the user policy
    /// gets no re-ask: the stacked write is refused, the rollback runs, and
    /// the press shakes with the pin back
    func testAUserPassGetsNoReaskAndRollsBack() throws {
        let windows = seed([1, 2])
        let tiles = io.frames
        io.floors[1] = CGSize(width: 0, height: 600)
        io.floors[2] = CGSize(width: 0, height: 600)
        let pins = try userPins()

        let outcome = engine.toggleSplit(windows[0], onWorkspace: 1, screen: screen)

        try assertRefusedAndShakes(outcome, focused: 1)
        XCTAssertEqual(try userPins(), pins)
        XCTAssertTrue(io.sizesWritten(1).allSatisfy { $0.height < 600 || $0 == tiles[1]?.size },
                      "only the stacked candidate and the rollback: \(io.sizesWritten(1))")
        XCTAssertEqual(io.frames, tiles)
    }

    /// a move's press retest where 2 is on the screen but runs 20 pt past
    /// its right edge. a rollback could not put it back there, so the
    /// press is refused before anything is written
    func testAPressRetestNeverWritesATenantOffTheScreen() throws {
        let windows = seed([1, 2])
        io.frames[2] = CGRect(x: 832, y: 8, width: 788, height: 984)
        let arrival = makeWindow(id: 3)
        io.frames[3] = CGRect(x: 200, y: 200, width: 600, height: 500)
        floor(arrival, CGSize(width: 1500, height: 0))

        let result = engine.revalidateAdmission(windows + [arrival], incoming: [3], onWorkspace: 1,
                                                screen: screen, retest: .press)

        XCTAssertFalse(result.publishedIDs.contains(3))
        XCTAssertEqual(io.sizeWriteCount, 0, "nothing was written")
        XCTAssertEqual(io.positionWriteCount, 0)
        XCTAssertTrue(glides.isEmpty)
    }

    /// the control: an automatic pass keeps the automatic policy through
    /// its parked follow-up. 1 / 2 stacked on an automatic pin, 2 parked,
    /// and a reveal brings 3 in. every app keeps 600 high and the floors
    /// are set aside, so no stacked layout holds and the bypass leaves the
    /// re-ask nothing new. the parked follow-up asks again with the floors
    /// back, drops the automatic pin and is accepted
    func testAnAutomaticParkedFollowUpStillAsksAgainAndIsAccepted() throws {
        let windows = seed([1, 2])
        let root = try XCTUnwrap(tree()?.root)
        root.splitOverride = .vertical
        root.splitOverrideIsAutomatic = true
        io.frames[2] = CGRect(x: 1595, y: 995, width: 788, height: 984)
        let arrival = makeWindow(id: 3)
        io.frames[3] = CGRect(x: 1597, y: 997, width: 500, height: 500)
        for id in [CGWindowID(1), 2] { io.floors[id] = CGSize(width: 0, height: 600) }
        floor(arrival, CGSize(width: 0, height: 600))

        let result = engine.revalidateAdmission(windows + [arrival], incoming: [3], onWorkspace: 1,
                                                screen: screen, retest: .automatic)

        XCTAssertNil(result.failure, "the automatic follow-up was accepted")
        XCTAssertTrue(result.publishedIDs.contains(3))
        XCTAssertFalse(engine.unverifiedLayouts.contains { $0.workspace == 1 })
        XCTAssertNotEqual(tree()?.root.splitOverride, .vertical, "the automatic pin gave way")
        assertNoTileOverlap()
    }

    /// 1 | (2 / 3), the pair stacked by the user, 3 parked. 1 keeps
    /// 1000x600, so the swap's first write is refused, 3's parked original
    /// refuses the rollback, and even the tree from before the press cannot
    /// be written: 1 no longer fits its own column. the follow-up leaves 1
    /// out. the swap owns that drop: once its trees are back, 1 leaves them
    /// and the admission recovery floats it. the next press never touches
    /// it (reviewer probe: the drop used to leak into the next pass and
    /// take 1 out of the tree with nothing to float it)
    func testADropAfterAFailedPreActionWriteFloatsAndTheNextPressLeavesItAlone() throws {
        let windows = seed([1, 2, 3])
        let pair = try XCTUnwrap(tree()?.root.right)
        pair.splitOverride = .vertical
        pair.splitOverrideIsAutomatic = false
        io.frames[3] = CGRect(x: 1595, y: 995, width: 788, height: 488)
        io.floors[1] = CGSize(width: 1000, height: 600)
        io.floors[3] = CGSize(width: 0, height: 450)
        let recovery = wiredRecovery(windows)

        var outcome: TilingEngine.LayoutApplicationOutcome?
        let lines = loggedLines {
            outcome = engine.swapWindowsOutcome(windows[0], windows[1], onWorkspace: 1, screen: screen)
        }

        try assertRefusedAndShakes(try XCTUnwrap(outcome), focused: 1)
        XCTAssertTrue(lines.contains { $0.contains("source=parkedFollowUp verdict=cannotFit drop=[1]") },
                      "the tree from before the press could not be written, so the follow-up dropped 1: \(lines)")
        XCTAssertFalse(lines.contains { $0.contains("the tree from before the press is back") })
        XCTAssertEqual(tree()?.allWindows.map(\.windowID).sorted(), [2, 3], "1 left the tree")
        XCTAssertEqual(recovery.recovery.pendingWindowIDs, [1], "the drop went to the admission recovery")
        recovery.fire()
        XCTAssertEqual(recovery.floated, [1], "1 floats in place")

        io.floors[1] = .zero
        let writesTo1 = io.sizesWritten(1).count, frame1 = io.frames[1]
        let toggle = engine.toggleSplit(windows[1], onWorkspace: 1, screen: screen)

        guard case .accepted = toggle else { return XCTFail("the next press lands: \(toggle)") }
        XCTAssertEqual(io.sizesWritten(1).count, writesTo1, "the next press never writes 1")
        XCTAssertEqual(io.frames[1], frame1)
        XCTAssertEqual(tree()?.allWindows.map(\.windowID).sorted(), [2, 3])
        assertNoTileOverlap()
    }

    /// 1 is maximized on 1 | 2 and keeps at most 700 high, so it cannot
    /// fill the screen. the toggle's pass ends the maximize, and the
    /// maximize's end keeps the toggle's user policy
    func testTheEndOfAMaximizeKeepsTheUserPolicy() throws {
        let windows = seed([1, 2])
        guard case .maximized = engine.maximize(windows[0], onWorkspace: 1, screen: screen) else {
            return XCTFail("precondition: 1 is maximized")
        }
        io.caps[1] = CGSize(width: 1600, height: 700)
        io.frames[1]?.size.height = 700

        var outcome: TilingEngine.LayoutApplicationOutcome?
        let lines = loggedLines { outcome = engine.toggleSplit(windows[0], onWorkspace: 1, screen: screen) }

        XCTAssertTrue(lines.contains { $0.contains("maximize ended: 1") }, "reached the maximize's end: \(lines)")
        XCTAssertTrue(lines.contains { $0.contains("source=maximizeEnd policy=user") },
                      "the maximize's end is the toggle's pass: \(lines)")
        XCTAssertFalse(lines.contains { $0.contains("layout attempt:") && $0.contains("policy=automatic") })
        if case .accepted = try XCTUnwrap(outcome) {
            XCTAssertEqual(try userPins(), ["=vertical"], "only the toggle's own pin")
        } else {
            XCTAssertEqual(try userPins(), [])
        }
    }

    /// the toggle's first write to 2 times out the way a busy app does. the
    /// rollback verifies, and the timeout retry writes the toggle's own
    /// first layouts again: the user's tree, never another shape
    func testTheTimeoutRetryWritesTheUsersOwnTree() throws {
        let windows = seed([1, 2])
        io.slowFailures[2] = 1

        var outcome: TilingEngine.LayoutApplicationOutcome?
        let lines = loggedLines { outcome = engine.toggleSplit(windows[0], onWorkspace: 1, screen: screen) }

        XCTAssertTrue(lines.contains { $0.contains("verified layout AX timeout recovery:") },
                      "reached the timeout retry: \(lines)")
        XCTAssertFalse(lines.contains { $0.contains("layout attempt:") && $0.contains("policy=automatic") })
        guard case .accepted = try XCTUnwrap(outcome) else { return XCTFail("the retry lands: \(String(describing: outcome))") }
        XCTAssertEqual(try userPins(), ["=vertical"], "the toggle's pin, as pressed")
        XCTAssertEqual(io.frames[1]?.width ?? 0, rect.width - 2 * engine.outerPadding, accuracy: 1, "stacked")
    }

    /// a swap across screens: the left side takes 3, then the right side
    /// refuses 1 (1 keeps 1000 wide and 4 keeps 700, no ratio holds both).
    /// both trees go back, and the undo that lays them out keeps the user
    /// policy: the user's pins hold and the swap shakes
    func testTheUndoOfASwapAcrossScreensKeepsTheUserPolicy() throws {
        let side = SideGateScreen()
        let left = screen
        engine = TilingEngine(displayManager: DisplayManager(screenSource: { [left, side] in [left, side] as [NSScreen] }),
                              frameSizingIOFactory: { [io] _, generation in io!.io(generation) })
        let a = seed([1, 2])
        let windowsB = [makeWindow(id: 3), makeWindow(id: 4)]
        for (window, frame) in engine.seedTree(windowsB, onWorkspace: 2, screen: side) {
            io.frames[window.windowID] = frame
        }
        for key in [(1, left), (2, side as NSScreen)] {
            let root = try XCTUnwrap(engine.existingTree(forWorkspace: key.0, screen: key.1)?.root)
            root.splitOverride = .horizontal
            root.splitOverrideIsAutomatic = false
        }
        let tiles = io.frames
        io.floors[1] = CGSize(width: 1000, height: 0)
        io.floors[4] = CGSize(width: 700, height: 0)

        var outcome: TilingEngine.LayoutApplicationOutcome?
        let lines = loggedLines {
            outcome = engine.swapWindowsOutcome(a[0], onWorkspace: 1, screen: left,
                                                with: windowsB[0], onWorkspace: 2, screen: side)
        }

        XCTAssertTrue(lines.contains { $0.contains("source=swapUndo policy=user") }, "reached the undo: \(lines)")
        XCTAssertFalse(lines.contains { $0.contains("layout attempt:") && $0.contains("policy=automatic") })
        try assertRefusedAndShakes(try XCTUnwrap(outcome), focused: 1)
        XCTAssertEqual(engine.existingTree(forWorkspace: 1, screen: left)?.allWindows.map(\.windowID), [1, 2])
        XCTAssertEqual(engine.existingTree(forWorkspace: 2, screen: side)?.allWindows.map(\.windowID), [3, 4])
        for key in [(1, left), (2, side as NSScreen)] {
            let root = try XCTUnwrap(engine.existingTree(forWorkspace: key.0, screen: key.1)?.root)
            XCTAssertEqual(root.splitOverride, .horizontal)
            XCTAssertFalse(root.splitOverrideIsAutomatic, "ws\(key.0) keeps the user's pin")
        }
        // 1 keeps 1000 wide for real, so the undo's adjusted pass moves
        // the ratio under the user's pin to hold it
        XCTAssertEqual(io.frames[3], tiles[3], "3 is back on its tile")
        for (workspace, ids) in [(1, [CGWindowID(1), 2]), (2, [3, 4])] {
            let a = try XCTUnwrap(io.frames[ids[0]]), b = try XCTUnwrap(io.frames[ids[1]])
            XCTAssertTrue(a.insetBy(dx: 1, dy: 1).intersection(b.insetBy(dx: 1, dy: 1)).isEmpty,
                          "ws\(workspace): \(a) overlaps \(b)")
        }
    }

    /// an admission recovery wired to this engine: drops reach it as the
    /// engine routes them, and `fire` runs its turn
    private func wiredRecovery(_ windows: [HyprWindow]) -> RecoveryRig {
        let rig = RecoveryRig()
        let live = Dictionary(uniqueKeysWithValues: windows.map { ($0.windowID, $0) })
        let recovery = rig.recovery
        recovery.schedule = { [rig] _, body in rig.scheduled.append(body) }
        recovery.liveWindow = { live[$0] }
        recovery.workspaceFor = { live[$0] != nil ? 1 : nil }
        recovery.homeScreenForWorkspace = { [screen] _ in screen }
        recovery.isWorkspaceVisible = { _ in true }
        recovery.isReadable = { _ in true }
        recovery.isTiled = { [unowned self] id in tree()?.allWindows.contains { $0.windowID == id } == true }
        recovery.floatInPlace = { [rig] window, reason in
            rig.floated.append(window.windowID)
            rig.reasons.append(reason)
        }
        let engine = engine!
        engine.fitDropsQueued = { [unowned engine] in recovery.noteDropped(engine.takeFitDrops()) }
        engine.pendingRecoverySource = { recovery.pendingWindowIDs }
        return rig
    }

    /// every user pin in the tree, in walk order
    private func userPins() throws -> [String] {
        var pins: [String] = []
        func walk(_ node: BSPNode?, _ path: String) {
            guard let node, node.window == nil else { return }
            if let pin = node.splitOverride, !node.splitOverrideIsAutomatic { pins.append("\(path)=\(pin)") }
            walk(node.left, path + "L")
            walk(node.right, path + "R")
        }
        walk(try XCTUnwrap(tree()?.root), "")
        return pins
    }

    /// a refusal the key shakes for: never accepted
    private func assertRefusedAndShakes(_ outcome: TilingEngine.LayoutApplicationOutcome, focused: CGWindowID,
                                        file: StaticString = #filePath, line: UInt = #line) throws {
        if case .accepted = outcome {
            return XCTFail("a user action that cannot fit was accepted: \(outcome)", file: file, line: line)
        }
        XCTAssertNotNil(ActionDispatcher.refusalTarget(outcome, focused), "the press shakes: \(outcome)",
                        file: file, line: line)
    }

    private func assertNoTileOverlap(file: StaticString = #filePath, line: UInt = #line) {
        let ids = tree()?.allWindows.map(\.windowID) ?? []
        for (i, a) in ids.enumerated() {
            for b in ids.dropFirst(i + 1) {
                guard let fa = io.frames[a], let fb = io.frames[b] else { continue }
                let overlap = fa.insetBy(dx: 1, dy: 1).intersection(fb.insetBy(dx: 1, dy: 1))
                XCTAssertTrue(overlap.isNull || overlap.isEmpty, "\(a) \(fa) overlaps \(b) \(fb)",
                              file: file, line: line)
            }
        }
    }

    private func assertStackedAtFullWidth(file: StaticString = #filePath, line: UInt = #line) throws {
        let root = try XCTUnwrap(tree()?.root, file: file, line: line)
        XCTAssertEqual(root.splitOverride, .vertical, file: file, line: line)
        XCTAssertTrue(root.splitOverrideIsAutomatic, file: file, line: line)
        let inner = rect.insetBy(dx: engine.outerPadding, dy: engine.outerPadding)
        for id in [CGWindowID(1), 2] {
            XCTAssertEqual(io.frames[id]?.width ?? 0, inner.width, accuracy: 1, "\(id)", file: file, line: line)
            XCTAssertTrue(io.sizesWritten(id).allSatisfy { $0.width >= 780 },
                          "\(id) was never written side by side", file: file, line: line)
        }
    }
}

private final class GateTestScreen: SyntheticScreen {
    /// a test may narrow it, as a resolution change does under the same key
    var width: CGFloat = 1600
    var height: CGFloat = 1000
    override var frame: NSRect { NSRect(x: 0, y: 0, width: width, height: height) }
    override var visibleFrame: NSRect { frame }
}

/// Windows land where they are sent, except that a size below a window's
/// floor reads back at the floor, as a real app keeps it.
private final class RecoveryRig {
    let recovery = AdmissionRecovery()
    var scheduled: [() -> Void] = []
    var floated: [CGWindowID] = []
    var reasons: [String] = []
    func fire() {
        let due = scheduled
        scheduled = []
        due.forEach { $0() }
    }
}

/// a second screen beside the first, for a swap across screens
private final class SideGateScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 1600, y: 0, width: 1600, height: 1000) }
    override var visibleFrame: NSRect { frame }
}

private final class FloorIO {
    var frames: [CGWindowID: CGRect] = [:]
    var floors: [CGWindowID: CGSize] = [:]
    /// the largest size a window takes, as an app with a maximum keeps it
    var caps: [CGWindowID: CGSize] = [:]
    /// size writes that answer -25204 after the call's whole timeout, as a
    /// busy app does, before the window takes writes again
    var slowFailures: [CGWindowID: Int] = [:]
    private var sizes: [(CGWindowID, CGSize)] = []
    private(set) var positionWriteCount = 0
    private var now: TimeInterval = 0

    var sizeWriteCount: Int { sizes.count }
    func sizesWritten(_ id: CGWindowID) -> [CGSize] { sizes.filter { $0.0 == id }.map(\.1) }

    func io(_ generation: @escaping () -> UInt64) -> FrameSizingIO {
        FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { [self] id, size, timeout in
                sizes.append((id, size))
                if let left = slowFailures[id], left > 0 {
                    slowFailures[id] = left - 1
                    now += timeout
                    return .cannotComplete
                }
                let floor = floors[id] ?? .zero
                let cap = caps[id] ?? CGSize(width: CGFloat.greatestFiniteMagnitude,
                                             height: CGFloat.greatestFiniteMagnitude)
                frames[id]?.size = CGSize(width: min(max(size.width, floor.width), cap.width),
                                          height: min(max(size.height, floor.height), cap.height))
                return .success
            },
            writePosition: { [self] id, position, _ in
                positionWriteCount += 1
                frames[id]?.origin = position
                return .success
            },
            readPosition: { [self] id, _ in (.success, frames[id]?.origin) },
            readSize: { [self] id, _ in (.success, frames[id]?.size) },
            now: { [self] in now }, sleep: { [self] in now += $0 },
            currentGeneration: generation)
    }
}
