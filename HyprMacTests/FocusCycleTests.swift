import XCTest
@testable import HyprMac

// issue #124: focus the next or previous tile, wrapping. the order runs
// clockwise around the tiling area from the top-left tile
// (ActionDispatcher.clockwiseOrder); cycleTarget steps along it.

final class FocusCycleTests: XCTestCase {

    private let screen = CGRect(x: 0, y: 25, width: 1920, height: 1055)

    private func order(_ tiles: [(CGWindowID, CGRect)]) -> [CGWindowID] {
        ActionDispatcher.clockwiseOrder(tiles.map { (id: $0.0, rect: Optional($0.1)) })
    }

    private func dwindleOrder(_ ids: [CGWindowID]) -> [CGWindowID] {
        let tree = BSPTree()
        for id in ids { XCTAssertTrue(tree.insert(makeWindow(id: id))) }
        return order(tree.layout(in: screen, gap: 8, padding: 8).map { ($0.0.windowID, $0.1) })
    }

    private func walk(_ order: [CGWindowID], from start: CGWindowID, step: Int, presses: Int) -> [CGWindowID] {
        var current = start
        var seen: [CGWindowID] = []
        for _ in 0..<presses {
            guard let next = ActionDispatcher.cycleTarget(in: order, from: current, step: step) else { break }
            seen.append(next)
            current = next
        }
        return seen
    }

    // MARK: - clockwise order

    // the hub layout from the live check: a new window split the focused
    // tile, so the tree's leaf order (T1, T3, T2) ran counterclockwise
    func testTopLeftBottomLeftRightGoesClockwise() {
        let t1: CGWindowID = 19227, t2: CGWindowID = 19233, t3: CGWindowID = 19234
        let tiles: [(CGWindowID, CGRect)] = [
            (t1, CGRect(x: 8, y: 33, width: 948, height: 473)),    // top left
            (t3, CGRect(x: 8, y: 514, width: 948, height: 473)),   // bottom left
            (t2, CGRect(x: 964, y: 33, width: 948, height: 954)),  // right
        ]
        let cycle = order(tiles)
        XCTAssertEqual(cycle, [t1, t2, t3], "top left, right, bottom left")
        XCTAssertEqual(walk(cycle, from: t1, step: 1, presses: 4), [t2, t3, t1, t2])
        XCTAssertEqual(walk(cycle, from: t1, step: -1, presses: 4), [t3, t2, t1, t3])
    }

    func testFourTileDwindleGoesClockwise() {
        // 1 left half, 2 top right, 3 bottom right's left, 4 bottom right's right
        let cycle = dwindleOrder([1, 2, 3, 4])
        XCTAssertEqual(cycle, [1, 2, 4, 3])
        XCTAssertEqual(walk(cycle, from: 1, step: 1, presses: 5), [2, 4, 3, 1, 2])
        XCTAssertEqual(walk(cycle, from: 1, step: -1, presses: 5), [3, 4, 2, 1, 3])
    }

    func testThreeTileDwindleGoesClockwise() {
        // 1 left half, 2 top right, 3 bottom right
        let cycle = dwindleOrder([7, 8, 9])
        XCTAssertEqual(cycle, [7, 8, 9])
        XCTAssertEqual(walk(cycle, from: 8, step: 1, presses: 3), [9, 7, 8])
        XCTAssertEqual(walk(cycle, from: 8, step: -1, presses: 3), [7, 9, 8])
    }

    func testGridGoesClockwiseFromTopLeft() {
        let tiles: [(CGWindowID, CGRect)] = [
            (4, CGRect(x: 0, y: 500, width: 500, height: 500)),    // bottom left
            (3, CGRect(x: 500, y: 500, width: 500, height: 500)),  // bottom right
            (2, CGRect(x: 500, y: 0, width: 500, height: 500)),    // top right
            (1, CGRect(x: 0, y: 0, width: 500, height: 500)),      // top left
        ]
        XCTAssertEqual(order(tiles), [1, 2, 3, 4])
    }

    // the order is the screen's, so it moves with a swap
    func testOrderFollowsTheScreenAfterASwap() {
        let tree = BSPTree()
        for id: CGWindowID in [1, 2, 3] { tree.insert(makeWindow(id: id)) }
        tree.swap(tree.allWindows[0], tree.allWindows[2])
        let cycle = order(tree.layout(in: screen, gap: 8, padding: 8).map { ($0.0.windowID, $0.1) })
        XCTAssertEqual(cycle, [3, 2, 1])
    }

    // three columns: the middle and right centers sit on one ray from the
    // center, so the window id decides, whatever order the tiles come in
    func testEqualAnglesBreakByWindowID() {
        let left = (CGWindowID(9), CGRect(x: 0, y: 0, width: 300, height: 600))
        let middle = (CGWindowID(7), CGRect(x: 300, y: 0, width: 300, height: 600))
        let right = (CGWindowID(5), CGRect(x: 600, y: 0, width: 300, height: 600))
        XCTAssertEqual(order([left, middle, right]), [9, 5, 7])
        XCTAssertEqual(order([right, middle, left]), [9, 5, 7])
        XCTAssertEqual(order([middle, left, right]), [9, 5, 7])
    }

    // the top-left tile leads even when it isn't first in the tree
    func testStartIsTheTopLeftTile() {
        let tiles: [(CGWindowID, CGRect)] = [
            (2, CGRect(x: 960, y: 0, width: 960, height: 1000)),
            (1, CGRect(x: 0, y: 0, width: 960, height: 1000)),
        ]
        XCTAssertEqual(order(tiles), [1, 2])
    }

    func testATileWithNoRectGoesLast() {
        let tiles: [(id: CGWindowID, rect: CGRect?)] = [
            (id: 8, rect: nil),
            (id: 2, rect: CGRect(x: 960, y: 0, width: 960, height: 1000)),
            (id: 6, rect: nil),
            (id: 1, rect: CGRect(x: 0, y: 0, width: 960, height: 1000)),
        ]
        XCTAssertEqual(ActionDispatcher.clockwiseOrder(tiles), [1, 2, 6, 8])
    }

    func testNoTilesIsEmpty() {
        XCTAssertEqual(ActionDispatcher.clockwiseOrder([]), [])
    }

    // MARK: - stepping

    func testSingleTileIsANoOp() {
        XCTAssertNil(ActionDispatcher.cycleTarget(in: [5], from: 5, step: 1))
        XCTAssertNil(ActionDispatcher.cycleTarget(in: [5], from: 5, step: -1))
    }

    func testEmptyWorkspaceIsANoOp() {
        XCTAssertNil(ActionDispatcher.cycleTarget(in: [], from: nil, step: 1))
        XCTAssertNil(ActionDispatcher.cycleTarget(in: [], from: 5, step: -1))
    }

    // a focused floater is not in the cycle: next enters at the first tile,
    // previous at the last
    func testAFocusedFloaterEntersTheCycleAtItsEnds() {
        let order: [CGWindowID] = [1, 2, 3]
        XCTAssertEqual(ActionDispatcher.cycleTarget(in: order, from: 99, step: 1), 1)
        XCTAssertEqual(ActionDispatcher.cycleTarget(in: order, from: 99, step: -1), 3)
        XCTAssertEqual(ActionDispatcher.cycleTarget(in: order, from: nil, step: 1), 1)
        // one tile with a floater focused still lands on the tile
        XCTAssertEqual(ActionDispatcher.cycleTarget(in: [4], from: 99, step: 1), 4)
    }

    func testZeroStepIsANoOp() {
        XCTAssertNil(ActionDispatcher.cycleTarget(in: [1, 2], from: 1, step: 0))
    }

    // MARK: - wiring

    func testTheCycleGlidesAndKeepsAdmissionRecovery() {
        for action: Action in [.cycleWindowFocus(1), .cycleWindowFocus(-1)] {
            XCTAssertTrue(TeleportPlanner.animates(action))
            XCTAssertFalse(ActionPolicy.cancelsPendingRecovery(action))
            XCTAssertFalse(ActionPolicy.endsMaximize(action))
            XCTAssertNil(ScratchpadActionRoute.route(for: action))
            XCTAssertEqual(KeybindCategory.from(action), .focusNav)
            XCTAssertFalse(WindowManager.actionTouchesWindow(action))
        }
    }

    func testDefaultKeysAreHyprBrackets() {
        let binds = Keybind.defaults.filter { if case .cycleWindowFocus = $0.action { return true }; return false }
        XCTAssertEqual(binds, [Keybind(keyCode: 30, modifiers: .hypr, action: .cycleWindowFocus(1)),
                               Keybind(keyCode: 33, modifiers: .hypr, action: .cycleWindowFocus(-1))])
        XCTAssertEqual(binds.map(\.chordText), ["Hypr+]", "Hypr+["])
    }

    func testRowTitles() {
        XCTAssertEqual(Keybind(keyCode: 126, modifiers: .hypr, action: .cycleWindowFocus(1)).actionDescription(scratchpads: []),
                       "Focus Next Window")
        XCTAssertEqual(Keybind(keyCode: 125, modifiers: .hypr, action: .cycleWindowFocus(-1)).actionDescription(scratchpads: []),
                       "Focus Previous Window")
    }

    @MainActor
    func testTheEditorBuildsAndLoadsBothDirections() {
        let vm = KeybindEditorViewModel()
        XCTAssertTrue(vm.pickerChoices.contains(.focusNextWindow))
        XCTAssertTrue(vm.pickerChoices.contains(.focusPreviousWindow))
        vm.recordedKeyCode = 126
        vm.selectedAction = .focusNextWindow
        XCTAssertEqual(vm.buildKeybind().action, .cycleWindowFocus(1))
        vm.selectedAction = .focusPreviousWindow
        XCTAssertEqual(vm.buildKeybind().action, .cycleWindowFocus(-1))

        let loaded = KeybindEditorViewModel()
        loaded.load(Keybind(keyCode: 125, modifiers: .hypr, action: .cycleWindowFocus(-1)))
        XCTAssertEqual(loaded.selectedAction, .focusPreviousWindow)
        loaded.load(Keybind(keyCode: 126, modifiers: .hypr, action: .cycleWindowFocus(1)))
        XCTAssertEqual(loaded.selectedAction, .focusNextWindow)
    }
}
