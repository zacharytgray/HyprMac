import XCTest
@testable import HyprMac

final class TiledDividerTests: XCTestCase {
    private let rect = CGRect(x: 0, y: 0, width: 1208, height: 808)

    private func tree(_ count: Int) -> BSPTree {
        let tree = BSPTree()
        for id in 1...count { tree.insert(makeWindow(id: CGWindowID(id))) }
        return tree
    }

    private func dividers(_ tree: BSPTree, _ minimums: [CGWindowID: CGSize] = [:]) -> [TiledDivider] {
        tree.dividers(workspace: 1, in: rect, gap: 8, padding: 0) { minimums[$0.windowID] ?? .zero }
    }

    private func grips(_ tree: BSPTree, _ minimums: [CGWindowID: CGSize] = [:]) -> TileGrips {
        tree.grips(workspace: 1, in: rect, gap: 8, padding: 0, maxDepth: 3) { minimums[$0.windowID] ?? .zero }
    }

    func testEverySplitHasALineBetweenItsSides() {
        let tree = tree(3)
        let lines = dividers(tree)
        let frames = Dictionary(uniqueKeysWithValues: tree.layout(in: rect, gap: 8, padding: 0)
            .map { ($0.0.windowID, $0.1) })
        XCTAssertEqual(lines.map(\.axis), [.horizontal, .vertical])
        XCTAssertEqual(lines[0].gapRect.minX, frames[1]!.maxX)
        XCTAssertEqual(lines[0].gapRect.maxX, frames[2]!.minX)
        XCTAssertEqual(lines[1].gapRect.minY, frames[2]!.maxY)
        XCTAssertEqual(lines[1].gapRect.width, frames[2]!.width, "only as long as its own split")
        XCTAssertEqual(lines.map(\.leafID), [1, 2])
        XCTAssertEqual(lines[1].memberIDs, [2, 3])
    }

    func testTheLineStopsAtEitherSidesMinimum() {
        let line = dividers(tree(2), [1: CGSize(width: 300, height: 0), 2: CGSize(width: 450, height: 0)])[0]
        XCTAssertEqual(line.sides(at: line.clamped(-5000)).near.width, 300)
        XCTAssertEqual(line.sides(at: line.clamped(5000)).far.width, 450)
        XCTAssertEqual(line.clamped(line.position), line.position)
    }

    func testAMinimumDeeperInTheTreeStopsTheOuterLine() {
        let tree = tree(3)
        let outer = dividers(tree, [3: CGSize(width: 500, height: 0)])[0]
        XCTAssertEqual(outer.sides(at: outer.clamped(5000)).far.width, 500)
        // side by side in the far half: 3 gets its width only from twice as much
        tree.root.right!.splitOverride = .horizontal
        let split = dividers(tree, [3: CGSize(width: 250, height: 0)])[0]
        XCTAssertEqual(split.sides(at: split.clamped(5000)).far.width, 508)
    }

    func testMovingTheLeafsEdgeToTheLineGivesTheRatioItShows() {
        let tree = tree(3)
        for line in dividers(tree) {
            let candidate = tree.deepClone()
            let leaf = candidate.allWindows.first { $0.windowID == line.leafID }!
            let before = candidate.layout(in: rect, gap: 8, padding: 0).first { $0.0 == leaf }!.1
            let target = line.position + 90
            candidate.applyResizeDelta(for: leaf, newFrame: line.resized(before, to: target), in: rect,
                                       gap: 8, padding: 0, before: before)
            let moved = dividers(candidate).first { $0.leafID == line.leafID && $0.axis == line.axis }!
            XCTAssertEqual(moved.position, target, accuracy: 0.01)
        }
    }

    // MARK: - a resize from inside a tile

    func testAPressInsideATileMovesTheNearestEdgesThatAreDividers() throws {
        // [1 | [2 / 3]]
        let tree = tree(3)
        let edges = grips(tree, [1: CGSize(width: 500, height: 0)]).edges
        let slots = Dictionary(uniqueKeysWithValues: tree.layout(in: rect, gap: 8, padding: 0)
            .map { ($0.0.windowID, $0.1) })
        // 3's right and bottom edges are the screen's, so its left and top
        // move. near where it meets 2, its left edge is the whole line
        let slot = slots[3]!
        let corner = try XCTUnwrap(TileResize(windowID: 3, slot: slot,
                                              press: CGPoint(x: slot.maxX - 5, y: slot.minY + 5), grips: edges[3]!))
        let (frame, atLimit) = corner.resized(slot, by: CGSize(width: -40, height: -30))
        XCTAssertEqual(frame, CGRect(x: slot.minX - 40, y: slot.minY - 30,
                                     width: slot.width + 40, height: slot.height + 30))
        XCTAssertFalse(atLimit)
        let far = corner.resized(slot, by: CGSize(width: -400, height: 0))
        XCTAssertTrue(far.atLimit)
        XCTAssertEqual(far.frame.minX - 8, 500, "1 keeps its minimum")
        // 1 has only its right edge
        let side = try XCTUnwrap(TileResize(windowID: 1, slot: slots[1]!, press: CGPoint(x: 5, y: rect.midY), grips: edges[1]!))
        XCTAssertEqual(side.horizontal?.isFar, true)
        XCTAssertEqual(side.vertical?.divider.solo?.steps.count, 1, "its bottom can go up to the line between 2 and 3")
        XCTAssertNil(TileResize(windowID: 9, slot: rect, press: .zero, grips: [:]))
    }

    func testEveryTileTheDropChangesIsShown() throws {
        // [1 | [2 / 3]]
        let tree = tree(3)
        let slots = Dictionary(uniqueKeysWithValues: tree.layout(in: rect, gap: 8, padding: 0)
            .map { ($0.0.windowID, $0.1) })
        let slot = slots[3]!
        let resize = try XCTUnwrap(TileResize(windowID: 3, slot: slot, press: slot.origin, grips: grips(tree).edges[3]!))
        func shown(_ dx: CGFloat, _ dy: CGFloat) -> [CGWindowID: CGRect] {
            tree.resizedFrames(resize, by: CGSize(width: dx, height: dy), in: rect, gap: 8, padding: 0)
        }
        let sideways = shown(-100, 0)
        XCTAssertEqual(Set(sideways.keys), [1, 2, 3])
        for id in [2, 3] as [CGWindowID] {
            XCTAssertEqual(sideways[id]!.minX, slots[id]!.minX - 100, accuracy: 0.01, "the stack moves as one")
            XCTAssertEqual(sideways[id]!.height, slots[id]!.height, accuracy: 0.01)
        }
        XCTAssertEqual(sideways[1]!.maxX, slots[1]!.maxX - 100, accuracy: 0.01)
        XCTAssertEqual(Set(shown(0, 60).keys), [2, 3], "1 keeps its frame, so it has no outline")
        XCTAssertEqual(shown(0, 0), [3: slot])
        XCTAssertEqual(tree.layout(in: rect, gap: 8, padding: 0).first { $0.0.windowID == 3 }!.1, slot,
                       "the live tree is untouched")
    }

    func testAHeightRefusedLaterKeepsTheWidthKnownBefore() {
        let width = TiledDragController.remembering(nil, refused: CGSize(width: 740, height: 0))
        XCTAssertEqual(width, CGSize(width: 740, height: 0))
        XCTAssertEqual(TiledDragController.remembering(width, refused: CGSize(width: 0, height: 384)),
                       CGSize(width: 740, height: 384))
        XCTAssertEqual(TiledDragController.remembering(width, refused: CGSize(width: 700, height: 0)).width, 700)
    }

    // MARK: - the press

    func testADragAcrossTheLineIsOursAndKeepsWhereItWasGrabbed() {
        let line = dividers(tree(2))[0]
        let start = CGPoint(x: line.position + 6, y: 100)
        var press = DividerPress()
        XCTAssertEqual(press.down(at: start, on: line), .hold)
        XCTAssertEqual(press.drag(to: CGPoint(x: start.x + 1, y: 100)), .hold)
        XCTAssertEqual(press.drag(to: CGPoint(x: start.x + 5, y: 101)), .begin(line, line.position + 5))
        XCTAssertEqual(press.drag(to: CGPoint(x: start.x + 40, y: 300)), .move(line.position + 40))
        XCTAssertEqual(press.up(at: CGPoint(x: start.x + 41, y: 300)), .end(line.position + 41))
        XCTAssertTrue(press.isIdle)
    }

    func testAClickAndADragAlongTheLineGoBackToTheApp() {
        let line = dividers(tree(2))[0]
        let start = CGPoint(x: line.position, y: 100)
        var press = DividerPress()
        _ = press.down(at: start, on: line)
        XCTAssertEqual(press.up(at: start), .giveBack)
        _ = press.down(at: start, on: line)
        XCTAssertEqual(press.drag(to: CGPoint(x: start.x + 1, y: 108)), .giveBack)
        XCTAssertEqual(press.drag(to: CGPoint(x: start.x + 90, y: 108)), .pass, "it stays the app's")
        XCTAssertEqual(press.up(at: start), .pass)
        XCTAssertEqual(press.down(at: start, on: nil), .pass)
    }

    func testADoubleClickEvensTheSidesAndNeverReachesTheApp() {
        let line = dividers(tree(2))[0]
        let start = CGPoint(x: line.position, y: 100)
        var press = DividerPress()
        XCTAssertEqual(press.down(at: start, on: line, clicks: 1), .hold)
        XCTAssertEqual(press.up(at: start), .giveBack, "the first click is still the app's")
        XCTAssertEqual(press.down(at: start, on: line, clicks: 2), .hold)
        XCTAssertEqual(press.drag(to: CGPoint(x: start.x, y: 108)), .hold, "along the line it stays held")
        XCTAssertEqual(press.up(at: start), .even(line))
        XCTAssertTrue(press.isIdle)
        // a second press that moves across the line is a drag like any other
        _ = press.down(at: start, on: line, clicks: 2)
        XCTAssertEqual(press.drag(to: CGPoint(x: start.x + 5, y: 100)), .begin(line, line.position + 5))
    }

    func testTheMiddleLeavesBothSidesTheSameSizeOrStopsAtAMinimum() {
        let tree = tree(3)
        tree.root.splitRatio = 0.7
        tree.root.right!.splitRatio = 0.3
        for line in dividers(tree) {
            let sides = line.sides(at: line.clamped(line.middle))
            XCTAssertEqual(sides.near.size, sides.far.size)
        }
        let line = dividers(tree, [1: CGSize(width: 700, height: 0)])[0]
        XCTAssertEqual(line.sides(at: line.clamped(line.middle)).near.width, 700)
    }
}
