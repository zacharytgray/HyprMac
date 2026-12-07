import Cocoa
import XCTest
@testable import HyprMac

// each scratchpad has its own trees. tiling one must never touch another's,
// and every path that re-lays a scratchpad tree keeps to its region.

private final class LeftScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 0, y: 0, width: 1600, height: 1000) }
    override var visibleFrame: NSRect { frame }
}

private final class RightScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 1600, y: 0, width: 1600, height: 1000) }
    override var visibleFrame: NSRect { frame }
}

final class ScratchpadIDTreeTests: XCTestCase {
    private var left: LeftScreen!
    private var right: RightScreen!
    private var engine: TilingEngine!
    private let custom = ScratchpadID(workspace: ScratchpadID.firstCustom)!
    private let leftRegion = CGRect(x: 200, y: 150, width: 1200, height: 700)
    private let rightRegion = CGRect(x: 1800, y: 150, width: 1200, height: 700)

    override func setUp() {
        let left = LeftScreen(), right = RightScreen()
        self.left = left
        self.right = right
        engine = TilingEngine(displayManager: DisplayManager(screenSource: { [left, right] }),
                              frameSizingIOFactory: acceptingFrameSizingIOFactory())
    }

    private func ids(_ id: ScratchpadID, _ screen: NSScreen) -> Set<CGWindowID> {
        Set(engine.windowIDs(inTreeForWorkspace: id.workspace, screen: screen))
    }

    func testTwoScratchpadTreesOnOneScreenStaySeparate() {
        XCTAssertTrue(engine.tileScratchpad([makeWindow(id: 1), makeWindow(id: 2)], id: .main,
                                            screen: left, in: leftRegion).isEmpty)
        XCTAssertTrue(engine.tileScratchpad([makeWindow(id: 3)], id: custom,
                                            screen: left, in: leftRegion).isEmpty)

        XCTAssertEqual(ids(.main, left), [1, 2])
        XCTAssertEqual(ids(custom, left), [3])
        XCTAssertEqual(Set(engine.scratchpadTileRects(id: .main, screen: left, in: leftRegion).keys), [1, 2])
        XCTAssertEqual(Set(engine.scratchpadTileRects(id: custom, screen: left, in: leftRegion).keys), [3])
    }

    // TE:2953. the move to another monitor drops only the moving
    // scratchpad's old tree
    func testShowingMainOnAnotherScreenKeepsACustomTree() {
        engine.tileScratchpad([makeWindow(id: 1)], id: .main, screen: left, in: leftRegion)
        engine.tileScratchpad([makeWindow(id: 3)], id: custom, screen: left, in: leftRegion)

        engine.tileScratchpad([makeWindow(id: 1)], id: .main, screen: right, in: rightRegion)

        XCTAssertNil(engine.existingTree(forWorkspace: ScratchpadID.main.workspace, screen: left),
                     "main's old tree goes with the move")
        XCTAssertEqual(ids(.main, right), [1])
        XCTAssertEqual(ids(custom, left), [3], "the custom tree is not main's to drop")
    }

    func testShowingACustomOneOnAnotherScreenKeepsMainsTree() {
        engine.tileScratchpad([makeWindow(id: 1)], id: .main, screen: left, in: leftRegion)
        engine.tileScratchpad([makeWindow(id: 3)], id: custom, screen: left, in: leftRegion)

        engine.tileScratchpad([makeWindow(id: 3)], id: custom, screen: right, in: rightRegion)

        XCTAssertNil(engine.existingTree(forWorkspace: custom.workspace, screen: left))
        XCTAssertEqual(ids(custom, right), [3])
        XCTAssertEqual(ids(.main, left), [1])
    }

    // TE:2967. a swap inside a custom layer stays in its region
    func testASwapInsideACustomLayerStaysInItsRegion() {
        let a = makeWindow(id: 5), b = makeWindow(id: 6)
        XCTAssertTrue(engine.tileScratchpad([a, b], id: custom, screen: left, in: leftRegion).isEmpty)
        let before = engine.scratchpadTileRects(id: custom, screen: left, in: leftRegion)

        XCTAssertTrue(engine.swapWindows(a, b, onWorkspace: custom.workspace, screen: left))

        let after = engine.intendedTileRects()
        XCTAssertEqual(after[5], before[6])
        XCTAssertEqual(after[6], before[5])
        for (id, r) in after {
            XCTAssertTrue(leftRegion.insetBy(dx: -1, dy: -1).contains(r), "window \(id) at \(r)")
        }
    }
}
