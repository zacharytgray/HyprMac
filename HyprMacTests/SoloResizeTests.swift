import XCTest
@testable import HyprMac

/// One tile of a stack resized alone, and which spots take it alone.
final class SoloResizeTests: XCTestCase {
    private let rect = CGRect(x: 0, y: 0, width: 1208, height: 808)
    private let gap: CGFloat = 8

    private indirect enum Shape {
        case tile(CGWindowID)
        case row(Shape, Shape, CGFloat = 0.5)
        case stack(Shape, Shape, CGFloat = 0.5)
    }

    private func tree(_ shape: Shape) -> BSPTree {
        func node(_ shape: Shape) -> BSPNode {
            let node = BSPNode()
            func split(_ a: Shape, _ b: Shape, _ ratio: CGFloat, _ axis: SplitDirection) {
                node.left = self.tree(a).root
                node.right = self.tree(b).root
                node.left?.parent = node
                node.right?.parent = node
                node.splitRatio = ratio
                node.userSetRatio = true
                node.splitOverride = axis
            }
            switch shape {
            case let .tile(id): node.window = makeWindow(id: id)
            case let .row(a, b, ratio): split(a, b, ratio, .horizontal)
            case let .stack(a, b, ratio): split(a, b, ratio, .vertical)
            }
            return node
        }
        let tree = BSPTree()
        tree.root = node(shape)
        return tree
    }

    private func frames(_ tree: BSPTree) -> [CGWindowID: CGRect] {
        Dictionary(uniqueKeysWithValues: tree.layout(in: rect, gap: gap, padding: 0).map { ($0.0.windowID, $0.1) })
    }

    private func grips(_ tree: BSPTree, _ minimums: [CGWindowID: CGSize] = [:]) -> TileGrips {
        tree.grips(workspace: 1, in: rect, gap: gap, padding: 0, maxDepth: 4) { minimums[$0.windowID] ?? .zero }
    }

    private func drag(_ tree: BSPTree, _ id: CGWindowID, _ edge: BSPTargetEdge, by: CGFloat) throws -> BSPTree {
        let solo = try XCTUnwrap(grips(tree).edges[id]?[edge]?.solo, "\(id) \(edge) has no edge of its own")
        let delta = edge.axis == .horizontal ? CGSize(width: by, height: 0) : CGSize(width: 0, height: by)
        return try XCTUnwrap(tree.resized(TileResize(solo, slot: frames(tree)[id]!), by: delta, in: rect,
                                          gap: gap, padding: 0, maxDepth: 4)).candidate
    }

    private func assertSame(_ a: CGRect?, _ b: CGRect?, _ message: String = "", line: UInt = #line) {
        guard let a, let b else { return XCTFail("missing " + message, line: line) }
        for (x, y) in [(a.minX, b.minX), (a.maxX, b.maxX), (a.minY, b.minY), (a.maxY, b.maxY)] {
            XCTAssertEqual(x, y, accuracy: 0.01, message, line: line)
        }
    }

    /// no overlap, no hole
    private func assertFills(_ tree: BSPTree, line: UInt = #line) {
        let all = Array(frames(tree).values)
        for (index, a) in all.enumerated() {
            for b in all[(index + 1)...] { XCTAssertFalse(a.insetBy(dx: 1, dy: 1).intersects(b), line: line) }
            XCTAssertTrue(rect.insetBy(dx: -0.01, dy: -0.01).contains(a), line: line)
        }
    }

    // MARK: - out to the full width and back

    func testAStackedTileTakesTheFullWidthOnceItIsDraggedAThirdOfTheWay() throws {
        // [1 / 2] | 3
        let tree = tree(.row(.stack(.tile(1), .tile(2), 0.4), .tile(3), 0.6))
        let before = frames(tree)
        let third = (before[3]!.maxX - before[1]!.maxX) / 3
        XCTAssertEqual(frames(try drag(tree, 1, .right, by: third - 2)), before, "not far enough: nothing moves")
        let wide = try drag(tree, 1, .right, by: third + 2)
        let after = frames(wide)
        assertFills(wide)
        XCTAssertEqual(after[1]!.width, rect.width, accuracy: 0.01)
        XCTAssertEqual(after[1]!.height, before[1]!.height, accuracy: 0.01)
        assertSame(after[2], before[2], "the tile stacked with it stays")
        XCTAssertEqual(after[3]!.minX, before[3]!.minX, accuracy: 0.01)
        XCTAssertEqual(after[3]!.minY, before[2]!.minY, accuracy: 0.01, "3 makes room")

        // and back: 3 grows up to fill what 1 gives
        let back = try drag(wide, 1, .right, by: -third - 2)
        for id in [1, 2, 3] as [CGWindowID] { assertSame(frames(back)[id], before[id], "\(id)") }
    }

    func testEveryEdgeOfAStackBehavesTheSame() throws {
        // 1 | [2 / 3], with 3 out to the left
        let right = tree(.row(.tile(1), .stack(.tile(2), .tile(3))))
        let a = frames(try drag(right, 3, .left, by: -400))
        XCTAssertEqual(a[3]!.width, rect.width, accuracy: 0.01)
        assertSame(a[2], frames(right)[2])
        XCTAssertEqual(a[1]!.maxY, a[2]!.maxY, accuracy: 0.01)
        // [1 | 2] over 3, with 1 down
        let top = tree(.stack(.row(.tile(1), .tile(2)), .tile(3)))
        let b = frames(try drag(top, 1, .bottom, by: 300))
        XCTAssertEqual(b[1]!.height, rect.height, accuracy: 0.01)
        assertSame(b[2], frames(top)[2])
        XCTAssertEqual(b[3]!.minX, b[2]!.minX, accuracy: 0.01)
        // 1 over [2 | 3], with 3 up
        let bottom = tree(.stack(.tile(1), .row(.tile(2), .tile(3))))
        let c = frames(try drag(bottom, 3, .top, by: -300))
        XCTAssertEqual(c[3]!.height, rect.height, accuracy: 0.01)
        assertSame(c[2], frames(bottom)[2])
    }

    func testAFullWidthTileGoesBackToTheLineInTheTileNextToItFromEitherSide() throws {
        let tree = tree(.stack(.tile(1), .row(.tile(2), .tile(3), 0.3)))
        let before = frames(tree)
        let left = frames(try drag(tree, 1, .right, by: -500))
        XCTAssertEqual(left[1]!.maxX, before[2]!.maxX, accuracy: 0.01)
        XCTAssertEqual(left[3]!.height, rect.height, accuracy: 0.01)
        assertSame(left[2], before[2])
        let right = frames(try drag(tree, 1, .left, by: 300))
        XCTAssertEqual(right[1]!.minX, before[3]!.minX, accuracy: 0.01)
        XCTAssertEqual(right[2]!.height, rect.height, accuracy: 0.01)
        assertSame(right[3], before[3])
    }

    func testATileStepsOverOneColumnAtATime() throws {
        // [1 / 2] | 3 | 4
        let tree = tree(.row(.stack(.tile(1), .tile(2)), .row(.tile(3), .tile(4))))
        let before = frames(tree)
        let steps = try XCTUnwrap(grips(tree).edges[1]?[.right]?.solo?.solo?.steps)
        XCTAssertEqual(steps.count, 2)
        let one = frames(try drag(tree, 1, .right, by: 150))
        XCTAssertEqual(one[1]!.maxX, before[3]!.maxX, accuracy: 0.01)
        assertSame(one[4], before[4])
        let two = frames(try drag(tree, 1, .right, by: 600))
        XCTAssertEqual(two[1]!.maxX, rect.maxX, accuracy: 0.01)
        XCTAssertEqual(two[4]!.minY, before[2]!.minY, accuracy: 0.01)
    }

    func testATileBesideAnotherInItsStackKeepsThatOnesWidth() throws {
        // [[1 | 2] / 3] | 4: 2 goes out over 4
        let tree = tree(.row(.stack(.row(.tile(1), .tile(2)), .tile(3)), .tile(4)))
        let before = frames(tree), after = frames(try drag(tree, 2, .right, by: 500))
        assertSame(after[1], before[1])
        XCTAssertEqual(after[2]!.maxX, rect.maxX, accuracy: 0.01)
        assertSame(after[3], before[3])
    }

    func testTheMiddleTileOfAStackHasNoEdgeOfItsOwn() throws {
        let tree = tree(.row(.stack(.tile(1), .stack(.tile(2), .tile(3))), .tile(4)))
        let edges = grips(tree).edges
        XCTAssertNil(edges[2]?[.right]?.solo, "nothing could fill both sides of it")
        XCTAssertNotNil(edges[2]?[.right]?.whole)
        XCTAssertNotNil(edges[1]?[.right]?.solo)
        XCTAssertNotNil(edges[3]?[.right]?.solo)
    }

    // MARK: - rows that line up

    func testInATwoByTwoOnlyTheTilesRowMoves() throws {
        for shape in [Shape.row(.stack(.tile(1), .tile(2)), .stack(.tile(3), .tile(4))),
                      .stack(.row(.tile(1), .tile(3)), .row(.tile(2), .tile(4)))] {
            let tree = tree(shape), before = frames(tree)
            let wide = frames(try drag(tree, 1, .right, by: 130))
            XCTAssertEqual(wide[1]!.maxX, before[1]!.maxX + 130, accuracy: 0.01)
            XCTAssertEqual(wide[3]!.minX, before[3]!.minX + 130, accuracy: 0.01)
            assertSame(wide[2], before[2])
            assertSame(wide[4], before[4])
            let tall = frames(try drag(tree, 4, .top, by: -90))
            XCTAssertEqual(tall[4]!.minY, before[4]!.minY - 90, accuracy: 0.01)
            assertSame(tall[1], before[1])
            assertSame(tall[2], before[2])
        }
    }

    func testNearTheMiddleBothRowsMoveHoweverTheTreeGroupsThem() throws {
        for shape in [Shape.row(.stack(.tile(1), .tile(2)), .stack(.tile(3), .tile(4))),
                      .stack(.row(.tile(1), .tile(3)), .row(.tile(2), .tile(4)))] {
            let tree = tree(shape), before = frames(tree), slot = before[1]!
            // the corner where all four meet moves both ways
            let press = CGPoint(x: slot.maxX - 5, y: slot.maxY - 5)
            let resize = try XCTUnwrap(TileResize(windowID: 1, slot: slot, press: press, grips: grips(tree).edges[1]!))
            let after = tree.resizedFrames(resize, by: CGSize(width: 60, height: 40), in: rect, gap: gap, padding: 0)
            for id in [1, 2] as [CGWindowID] { XCTAssertEqual(after[id]!.maxX, slot.maxX + 60, accuracy: 0.01) }
            for id in [1, 3] as [CGWindowID] { XCTAssertEqual(after[id]!.maxY, slot.maxY + 40, accuracy: 0.01) }
        }
    }

    func testTwoEdgesThatBothRegroupMoveOneAtATime() throws {
        let tree = tree(.row(.stack(.tile(1), .tile(2)), .stack(.tile(3), .tile(4))))
        let slot = frames(tree)[1]!
        let resize = try XCTUnwrap(TileResize(windowID: 1, slot: slot, press: CGPoint(x: slot.midX, y: slot.midY),
                                              grips: grips(tree).edges[1]!))
        let after = tree.resizedFrames(resize, by: CGSize(width: 90, height: 20), in: rect, gap: gap, padding: 0)
        assertSame(after[1], CGRect(x: 0, y: 0, width: slot.width + 90, height: slot.height))
        XCTAssertEqual(Set(after.keys), [1, 3])
    }

    // MARK: - where a press takes hold

    func testTheHandleTakesTheWholeLineOnlyNearWhereTheTilesMeet() throws {
        let tree = tree(.row(.stack(.tile(1), .tile(2)), .tile(3)))
        let slot = frames(tree)[1]!
        let zones = grips(tree).zones
        func grip(_ y: CGFloat) -> TiledDivider? {
            zones.last { $0.rect.contains(CGPoint(x: slot.maxX + gap / 2, y: y)) }?.divider
        }
        XCTAssertEqual(grip(60)?.solo?.id, 1)
        XCTAssertNil(try XCTUnwrap(grip(slot.maxY - 50)).solo)
        XCTAssertNil(try XCTUnwrap(grip(slot.maxY + 50)).solo)
        XCTAssertEqual(grip(760)?.solo?.id, 2)
        XCTAssertEqual(grip(60)?.bar, slot.minY...slot.maxY, "the bar is as long as what moves")
        XCTAssertEqual(grip(slot.maxY)?.bar, rect.minY...rect.maxY)
        XCTAssertEqual(grip(slot.maxY)?.knob, grip(60)?.knob)
    }

    func testARightDragTakesTheWholeLineOnlyNearWhereTheTilesMeet() throws {
        let tree = tree(.row(.stack(.tile(1), .tile(2)), .tile(3)))
        let slot = frames(tree)[1]!, edges = grips(tree).edges[1]!
        func solo(_ y: CGFloat) throws -> CGWindowID? {
            try XCTUnwrap(TileResize(windowID: 1, slot: slot, press: CGPoint(x: slot.maxX - 40, y: y), grips: edges))
                .horizontal?.divider.solo?.id
        }
        XCTAssertEqual(try solo(100), 1)
        XCTAssertNil(try solo(slot.maxY - 60))
    }

    func testTwoTilesKeepTheirPlainLine() {
        let tree = tree(.row(.tile(1), .tile(2)))
        let grips = grips(tree)
        XCTAssertEqual(grips.zones.count, 1)
        XCTAssertNil(grips.zones[0].divider.bar)
        XCTAssertNil(grips.zones[0].divider.solo)
        XCTAssertNil(grips.edges[1]?[.right]?.solo)
    }

    func testAStepTheMinimumsRuleOutIsNotShown() throws {
        let tree = tree(.row(.stack(.tile(1), .tile(2)), .tile(3)))
        let solo = try XCTUnwrap(grips(tree).edges[1]?[.right]?.solo)
        let slot = frames(tree)[1]!
        let shown = tree.resizedFrames(TileResize(solo, slot: slot), by: CGSize(width: 500, height: 0), in: rect,
                                       gap: gap, padding: 0) { $0.windowID == 3 ? CGSize(width: 0, height: 780) : .zero }
        XCTAssertEqual(shown, [1: slot])
    }

    // MARK: - any tree

    /// Every edge of every tile in random trees: a row split keeps each
    /// frame, a step fills the screen, and the tile's edge ends where the
    /// drag says.
    func testRandomTreesNeverLoseATileOrLeaveAHole() throws {
        var seed: UInt64 = 7
        func random(_ below: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(below))
        }
        var next: CGWindowID = 0
        func shape(_ depth: Int) -> Shape {
            guard depth > 0, random(5) > 0 else { next += 1; return .tile(next) }
            let ratio: CGFloat = [0.5, 0.5, 0.35, 0.6][random(4)]
            return random(2) == 0 ? .row(shape(depth - 1), shape(depth - 1), ratio)
                : .stack(shape(depth - 1), shape(depth - 1), ratio)
        }
        var steps = 0, slides = 0
        for _ in 0..<150 {
            next = 0
            let tree = tree(shape(3)), before = frames(tree)
            for (id, edges) in grips(tree).edges {
                for (edge, grip) in edges {
                    guard let solo = grip.solo else { continue }
                    let moves = solo.solo!.steps.isEmpty ? [solo.position + 15] : solo.solo!.steps
                    for to in moves {
                        let after = try drag(tree, id, edge, by: to - solo.position)
                        assertFills(after)
                        XCTAssertEqual(Set(frames(after).keys), Set(before.keys))
                        let slot = frames(after)[id]!
                        let at = edge == .left ? slot.minX : edge == .right ? slot.maxX : edge == .top ? slot.minY : slot.maxY
                        XCTAssertEqual(at, to - (edge.isFar ? 1 : -1) * gap / 2, accuracy: 1)
                        let area = frames(after).values.reduce(0) { $0 + ($1.width + gap) * ($1.height + gap) }
                        XCTAssertEqual(area, (rect.width + gap) * (rect.height + gap), accuracy: 50)
                        if solo.solo!.steps.isEmpty { slides += 1 } else { steps += 1 }
                    }
                }
            }
        }
        XCTAssertGreaterThan(steps, 100)
        XCTAssertGreaterThan(slides, 20)
    }
}
