import XCTest
@testable import HyprMac

// issue #124: focus the next or previous tile, wrapping, in the tree's leaf
// order. ActionDispatcher.cycleTarget is the pick; the candidates come from
// the tree in that order (swapCandidates keeps it).

final class FocusCycleTests: XCTestCase {

    private func dwindle(_ ids: [CGWindowID]) -> BSPTree {
        let tree = BSPTree()
        for id in ids { XCTAssertTrue(tree.insert(makeWindow(id: id))) }
        return tree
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

    func testNextWalksTheLeafOrderAndWraps() {
        let order = dwindle([1, 2, 3, 4]).allWindows.map(\.windowID)
        XCTAssertEqual(order, [1, 2, 3, 4])
        XCTAssertEqual(walk(order, from: 1, step: 1, presses: 5), [2, 3, 4, 1, 2])
    }

    func testPreviousWalksBackAndWraps() {
        let order = dwindle([1, 2, 3, 4]).allWindows.map(\.windowID)
        XCTAssertEqual(walk(order, from: 1, step: -1, presses: 5), [4, 3, 2, 1, 4])
    }

    func testThreeTilesBothWays() {
        let order = dwindle([7, 8, 9]).allWindows.map(\.windowID)
        XCTAssertEqual(walk(order, from: 8, step: 1, presses: 3), [9, 7, 8])
        XCTAssertEqual(walk(order, from: 8, step: -1, presses: 3), [7, 9, 8])
    }

    // the order follows the tree, not window ids or insertion order
    func testOrderFollowsTheTreeAfterASwap() {
        let tree = dwindle([1, 2, 3])
        let first = tree.allWindows[0], last = tree.allWindows[2]
        tree.swap(first, last)
        let order = tree.allWindows.map(\.windowID)
        XCTAssertEqual(order, [3, 2, 1])
        XCTAssertEqual(walk(order, from: 3, step: 1, presses: 3), [2, 1, 3])
    }

    // dwindle's leaf order reads left half, then top right, then on around
    func testDwindleLeafOrderRunsRoughlyClockwise() {
        let tree = dwindle([1, 2, 3])
        let rects = Dictionary(uniqueKeysWithValues: tree.layout(
            in: CGRect(x: 0, y: 0, width: 1200, height: 800), gap: 0, padding: 0)
            .map { ($0.0.windowID, $0.1) })
        // 1 holds the left half; 2 and 3 split the right half top to bottom
        XCTAssertLessThan(rects[1]!.midX, rects[2]!.midX)
        XCTAssertEqual(rects[2]!.minX, rects[3]!.minX)
        XCTAssertLessThan(rects[2]!.minY, rects[3]!.minY)
    }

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

    func testNoDefaultKeys() {
        XCTAssertFalse(Keybind.defaults.contains { if case .cycleWindowFocus = $0.action { return true }; return false })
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
