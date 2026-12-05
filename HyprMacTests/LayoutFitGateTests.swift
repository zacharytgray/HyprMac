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

    /// the batch move keeps the leaf-only outlook until P3b. a layout
    /// restore moves windows through the batch outlook, so it must not take
    /// the user policy: a destination whose whole tree the user judge would
    /// refuse (a user pin, learned floors) still reads as fitting, as before
    func testTheBatchMoveOutlookStaysLeafOnlyInThisPhase() throws {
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
    /// 3 fits beside neither. a move's pass keeps today's pre-shape: 3 is
    /// left out by smart insert as before, and 1 and 2 go out side by side
    /// instead of the stack the judge would pick. this records the shipped
    /// behavior on purpose; it flips when the move gets its own gate (P3b)
    func testAMovePassWritesTheSameFramesAsBeforeTheGate() throws {
        let windows = seed([1, 2])
        floor(windows[0], CGSize(width: 800, height: 0))
        floor(windows[1], CGSize(width: 800, height: 0))
        let mover = makeWindow(id: 3)
        io.frames[3] = CGRect(x: 200, y: 200, width: 600, height: 500)
        let shape = tree()?.structuralFingerprint()

        let result = engine.keepingPreShape {
            engine.tileWindows(windows + [mover], onWorkspace: 1, screen: screen)
        }

        XCTAssertFalse(engine.isKeepingPreShape, "the scope ends with the call")
        XCTAssertEqual(result.refusedIDs, [3], "smart insert left the mover out, as before")
        let inner = rect.insetBy(dx: engine.outerPadding, dy: engine.outerPadding)
        for id in [CGWindowID(1), 2] {
            let first = try XCTUnwrap(io.sizesWritten(id).first, "\(id) was written")
            XCTAssertLessThan(first.width, inner.width - 100, "\(id) went out side by side")
        }
        XCTAssertEqual(tree()?.structuralFingerprint(), shape, "no pin was added")
        XCTAssertNotEqual(tree()?.root.splitOverride, .vertical)
    }

    /// a retest runs inside keepingPreShape, so it never re-asks: under its
    /// bypass the judge sees no floors and would only write the refused
    /// candidate again. 3 under 2 gets the candidate and the adjusted
    /// layout, then the rollback, as before the gate. the refusal is the
    /// adjusted pass's own: 3 kept its 450 floor in a 376 slot and hangs
    /// off the bottom
    func testARetestKeepsThePreShapeAndNeverWritesARefusedLayoutAgain() throws {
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
    override var frame: NSRect { NSRect(x: 0, y: 0, width: width, height: 1000) }
    override var visibleFrame: NSRect { frame }
}

/// Windows land where they are sent, except that a size below a window's
/// floor reads back at the floor, as a real app keeps it.
private final class FloorIO {
    var frames: [CGWindowID: CGRect] = [:]
    var floors: [CGWindowID: CGSize] = [:]
    private var sizes: [(CGWindowID, CGSize)] = []
    private(set) var positionWriteCount = 0
    private var now: TimeInterval = 0

    var sizeWriteCount: Int { sizes.count }
    func sizesWritten(_ id: CGWindowID) -> [CGSize] { sizes.filter { $0.0 == id }.map(\.1) }

    func io(_ generation: @escaping () -> UInt64) -> FrameSizingIO {
        FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { [self] id, size, _ in
                sizes.append((id, size))
                let floor = floors[id] ?? .zero
                frames[id]?.size = CGSize(width: max(size.width, floor.width), height: max(size.height, floor.height))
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
