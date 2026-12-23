import Cocoa
import XCTest
@testable import HyprMac

// two screens, each showing a workspace. focus on one workspace's second
// window, switch to the workspace already showing on the other screen, and
// switch back: focus used to land on the first tile. the already-showing
// path only kept the window that still had focus, and the other screen's
// window had it by then. each workspace now remembers the window focus
// left it from, whatever moved focus away.
//
// the controls: a round trip through a hidden workspace on the same screen,
// and through an empty one on the other screen, already came back right.

final class CrossDisplayFocusMemoryTests: XCTestCase {
    private var left: MemoryScreen!
    private var right: MemoryScreen!
    private var workspaceManager: WorkspaceManager!
    private var stateCache: WindowStateCache!
    private var focus: FocusStateController!
    private var orchestrator: WorkspaceOrchestrator!
    private var windows: [HyprWindow] = []
    /// showing on the left screen
    private var a: Int!
    /// showing on the right screen
    private var b: Int!
    /// hidden, home on the right screen
    private var c: Int!
    /// hidden, home on the left screen
    private var d: Int!

    override func setUpWithError() throws {
        let left = MemoryScreen(x: 0)
        let right = MemoryScreen(x: 1600)
        self.left = left
        self.right = right
        let display = DisplayManager(screenSource: { [left, right] })
        workspaceManager = WorkspaceManager(displayManager: display)
        workspaceManager.initializeMonitors()
        stateCache = WindowStateCache()
        let border = FocusBorder()
        focus = FocusStateController(focusBorder: border)
        orchestrator = WorkspaceOrchestrator(
            workspaceManager: workspaceManager,
            tilingEngine: TilingEngine(displayManager: display),
            accessibility: AccessibilityManager(), displayManager: display,
            cursorManager: CursorManager(), stateCache: stateCache,
            focusController: focus, focusBorder: border,
            dimmingOverlay: DimmingOverlay(), suppressions: SuppressionRegistry(),
            revalidation: MinimaRevalidation())
        orchestrator.screenUnderCursor = { [unowned self] in self.left }
        orchestrator.allWindows = { [unowned self] in self.windows }
        orchestrator.keepsCursorOnSwitch = { true }

        a = workspaceManager.workspaceForScreen(left)
        b = workspaceManager.workspaceForScreen(right)
        try XCTSkipIf(a == b, "needs a workspace showing on each screen")
        let hiddenRight = workspaceManager.workspacesAnchoredTo(right).filter { $0 != b }.sorted()
        let hiddenLeft = workspaceManager.workspacesAnchoredTo(left).filter { $0 != a }.sorted()
        try XCTSkipIf(hiddenRight.isEmpty || hiddenLeft.isEmpty, "needs a hidden workspace on each screen")
        c = hiddenRight[0]
        d = hiddenLeft[0]
    }

    private func window(_ id: CGWindowID, on workspace: Int, floating: Bool = false) -> HyprWindow {
        let window = MemoryWindow(id: id)
        workspaceManager.assignWindow(id, toWorkspace: workspace)
        stateCache.windowOwners[id] = window.ownerPID
        if floating {
            stateCache.floatingWindowIDs.insert(id)
            window.isFloating = true
        }
        windows.append(window)
        return window
    }

    // the report: A's second tile, over to B on the other screen, back to A
    func testReturningToTheWorkspaceShowingOnTheOtherScreenFocusesTheTileItLeft() {
        _ = window(7401, on: a)
        let second = window(7402, on: a)
        let firstB = window(7403, on: b)
        focus.recordFocus(second.windowID, reason: "test")

        orchestrator.switchWorkspace(b)
        XCTAssertEqual(focus.lastFocusedID, firstB.windowID, "B has no memory yet: its first tile")
        orchestrator.switchWorkspace(a)

        XCTAssertEqual(focus.lastFocusedID, second.windowID)
        XCTAssertNil(orchestrator.departedFocusedTile[a], "used once")
    }

    // both workspaces keep their own window over several round trips
    func testEachWorkspaceKeepsItsOwnWindowOverRepeatedRoundTrips() {
        _ = window(7411, on: a)
        let secondA = window(7412, on: a)
        _ = window(7413, on: b)
        let secondB = window(7414, on: b)
        focus.recordFocus(secondA.windowID, reason: "test")
        orchestrator.switchWorkspace(b)
        focus.recordFocus(secondB.windowID, reason: "focusInDirection")

        for _ in 0..<3 {
            orchestrator.switchWorkspace(a)
            XCTAssertEqual(focus.lastFocusedID, secondA.windowID)
            orchestrator.switchWorkspace(b)
            XCTAssertEqual(focus.lastFocusedID, secondB.windowID)
        }
    }

    // a floater focused on A comes back in front, not the first tile
    func testReturningFocusesTheFloaterItLeft() {
        _ = window(7421, on: a)
        let floater = window(7422, on: a, floating: true)
        _ = window(7423, on: b)
        focus.recordFocus(floater.windowID, reason: "test")

        orchestrator.switchWorkspace(b)
        orchestrator.switchWorkspace(a)

        XCTAssertEqual(focus.lastFocusedID, floater.windowID)
    }

    // focus crossed to B by the mouse or a direction key, not a switch
    func testFocusThatCrossedScreensWithoutASwitchStillComesBack() {
        _ = window(7431, on: a)
        let second = window(7432, on: a)
        let onB = window(7433, on: b)
        focus.recordFocus(second.windowID, reason: "test")
        focus.recordFocus(onB.windowID, reason: "ffm-topmost")

        orchestrator.switchWorkspace(a)

        XCTAssertEqual(focus.lastFocusedID, second.windowID)
    }

    // focus came back to A on its own, onto another window: the window that
    // has focus now wins over the one remembered
    func testTheWindowFocusedNowWinsOverAnOlderMemory() {
        let first = window(7441, on: a)
        let second = window(7442, on: a)
        _ = window(7443, on: b)
        focus.recordFocus(second.windowID, reason: "test")
        orchestrator.switchWorkspace(b)
        focus.recordFocus(first.windowID, reason: "ffm-topmost")

        orchestrator.switchWorkspace(a)

        XCTAssertEqual(focus.lastFocusedID, first.windowID)
    }

    // control: pressing the key for the workspace focus is on keeps it
    func testPressingTheKeyForTheFocusedWorkspaceKeepsItsWindow() {
        _ = window(7451, on: a)
        let second = window(7452, on: a)
        _ = window(7453, on: b)
        focus.recordFocus(second.windowID, reason: "test")

        orchestrator.switchWorkspace(a)

        XCTAssertEqual(focus.lastFocusedID, second.windowID)
    }

    // control: a hidden workspace on the same screen and back
    func testARoundTripThroughAHiddenWorkspaceOnTheSameScreenStillWorks() {
        _ = window(7461, on: a)
        let second = window(7462, on: a)
        let onD = window(7463, on: d)
        focus.recordFocus(second.windowID, reason: "test")

        orchestrator.switchWorkspace(d)
        XCTAssertEqual(focus.lastFocusedID, onD.windowID)
        orchestrator.switchWorkspace(a)

        XCTAssertEqual(focus.lastFocusedID, second.windowID)
    }

    // control: an empty hidden workspace on the other screen and back.
    // nothing there takes focus, so A's window still has it
    func testARoundTripThroughAnEmptyWorkspaceOnTheOtherScreenStillWorks() {
        _ = window(7471, on: a)
        let second = window(7472, on: a)
        _ = window(7473, on: b)
        focus.recordFocus(second.windowID, reason: "test")

        orchestrator.switchWorkspace(c)
        XCTAssertEqual(workspaceManager.workspaceForScreen(right), c)
        orchestrator.switchWorkspace(a)

        XCTAssertEqual(focus.lastFocusedID, second.windowID)
    }

    // a hidden workspace on the other screen with a window in it takes
    // focus there, the same way B does
    func testARoundTripThroughAFilledWorkspaceOnTheOtherScreenComesBack() {
        _ = window(7481, on: a)
        let second = window(7482, on: a)
        let onC = window(7483, on: c)
        focus.recordFocus(second.windowID, reason: "test")

        orchestrator.switchWorkspace(c)
        XCTAssertEqual(focus.lastFocusedID, onC.windowID)
        orchestrator.switchWorkspace(a)

        XCTAssertEqual(focus.lastFocusedID, second.windowID)
    }

    // a remembered window that has since left the workspace is not picked
    func testAWindowThatLeftTheWorkspaceIsNotPicked() {
        let first = window(7491, on: a)
        let second = window(7492, on: a)
        _ = window(7493, on: b)
        focus.recordFocus(second.windowID, reason: "test")
        orchestrator.switchWorkspace(b)
        workspaceManager.assignWindow(second.windowID, toWorkspace: d)

        orchestrator.switchWorkspace(a)

        XCTAssertEqual(focus.lastFocusedID, first.windowID)
    }
}

private final class MemoryScreen: SyntheticScreen {
    private let x: CGFloat
    init(x: CGFloat) {
        self.x = x
        super.init()
    }
    override var frame: NSRect { CGRect(x: x, y: 0, width: 1600, height: 1000) }
    override var visibleFrame: NSRect { frame }
}

private final class MemoryWindow: HyprWindow {
    init(id: CGWindowID) {
        super.init(element: AXUIElementCreateApplication(9878), windowID: id, ownerPID: 9878)
    }
    override var title: String? { "memory" }
    override func readPosition() -> (AXError, CGPoint?) { (.success, CGPoint(x: 100, y: 100)) }
    override func readSize() -> (AXError, CGSize?) { (.success, CGSize(width: 600, height: 400)) }
    override func writePosition(_ point: CGPoint) -> AXError { .success }
}

/// sending the focused window to a hidden workspace hands focus to one that stays
final class RefocusAfterMoveTests: XCTestCase {
    func testFocusGoesToTheTileFocusedLastNotTheLowestID() {
        // 10 is the oldest window, 30 was in use just before 20 was sent away
        XCTAssertEqual(WorkspaceOrchestrator.refocusPick(among: [10, 30], floating: [], recent: [20, 30, 10]), 30)
    }

    func testATileComesBeforeAFloaterFocusedMoreRecently() {
        XCTAssertEqual(WorkspaceOrchestrator.refocusPick(among: [10, 30], floating: [30], recent: [20, 30]), 10)
        XCTAssertEqual(WorkspaceOrchestrator.refocusPick(among: [30, 40], floating: [30, 40], recent: [20, 40]), 40)
    }

    func testWindowsNeverFocusedFallBackToTheLowestID() {
        XCTAssertEqual(WorkspaceOrchestrator.refocusPick(among: [30, 10], floating: [], recent: [20]), 10)
        XCTAssertNil(WorkspaceOrchestrator.refocusPick(among: [], floating: [], recent: [20]))
    }
}
