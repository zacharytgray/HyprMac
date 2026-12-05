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

    /// automatic callers keep the leaf-only outlook until P4. a layout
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
}

private final class GateTestScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 0, y: 0, width: 1600, height: 1000) }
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
