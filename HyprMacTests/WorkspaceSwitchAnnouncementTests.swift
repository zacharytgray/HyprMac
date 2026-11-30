import XCTest
import Cocoa
@testable import HyprMac

// pins when WorkspaceOrchestrator announces a switch. the switch HUD hangs off
// onWillSwitch, so the announcement has to leave before the hide/retile/focus
// pass, not after it — off onDidSwitch the panel cannot paint until the main
// thread stops writing AX, which is most of a second on Tahoe. the AX sweep
// is not recorded here, so what these tests can pin is the announcement's
// position among the seams that surround it: after the cursor screen is read,
// before the retile, and with the same screen onDidSwitch will report.
//
// driving a real switch warps the cursor to the middle of the screen, since
// no seeded window is ever visible to AX here. harmless on a test host.

final class WorkspaceSwitchAnnouncementTests: XCTestCase {

    private var displayManager: DisplayManager!
    private var workspaceManager: WorkspaceManager!
    private var orchestrator: WorkspaceOrchestrator!
    private var screen: NSScreen!
    private var events: [String] = []
    private var retileWindows: [HyprWindow]??
    private var willScreen: NSScreen?
    private var didScreen: NSScreen?
    private var visible: Int!
    private var hidden: Int!
    private var suppressions: SuppressionRegistry!

    override func setUpWithError() throws {
        let dm = DisplayManager()
        guard let primary = dm.screens.first else {
            throw XCTSkip("no NSScreen available — test requires a display")
        }
        screen = primary
        displayManager = dm
        workspaceManager = WorkspaceManager(displayManager: displayManager)
        let focusBorder = FocusBorder()
        suppressions = SuppressionRegistry()
        orchestrator = WorkspaceOrchestrator(
            workspaceManager: workspaceManager,
            tilingEngine: TilingEngine(displayManager: displayManager),
            accessibility: AccessibilityManager(),
            displayManager: displayManager,
            cursorManager: CursorManager(),
            stateCache: WindowStateCache(),
            focusController: FocusStateController(focusBorder: focusBorder),
            focusBorder: focusBorder,
            dimmingOverlay: DimmingOverlay(),
            suppressions: suppressions,
            revalidation: MinimaRevalidation())
        orchestrator.screenUnderCursor = { [weak self] in
            self?.events.append("cursor-screen")
            return self?.screen
        }
        orchestrator.tileAllVisibleSpaces = { [weak self] windows in
            self?.events.append("retile")
            self?.retileWindows = .some(windows)
        }
        orchestrator.onWillSwitch = { [weak self] workspace, screen in
            self?.events.append("will:\(workspace)")
            self?.willScreen = screen
        }
        orchestrator.onDidSwitch = { [weak self] workspace, screen in
            self?.events.append("did:\(workspace)")
            self?.didScreen = screen
        }

        visible = workspaceManager.workspaceForScreen(screen)
        let others = workspaceManager.workspacesAnchoredTo(screen).filter { $0 != visible }.sorted()
        try XCTSkipIf(others.isEmpty, "needs another workspace anchored to this screen")
        hidden = others[0]
    }

    /// the switch walked AX for its bookkeeping and the reveal walked again,
    /// with the switched screen empty in between; the reveal takes the
    /// switch's walk
    func testTheRevealTakesTheSwitchsWalk() throws {
        let walk = [makeWindow(id: 4201)]
        orchestrator.allWindows = { walk }

        orchestrator.switchWorkspace(hidden)

        XCTAssertEqual(retileWindows??.map(\.windowID), [4201], "the retile got the switch's own walk")
    }

    func testTheSwitchIsAnnouncedBeforeTheRetile() throws {
        orchestrator.switchWorkspace(hidden)

        XCTAssertEqual(events, ["cursor-screen", "will:\(hidden!)", "retile", "did:\(hidden!)"],
                       "the announcement leaves before the pass that hides and retiles")
        XCTAssertTrue(willScreen === workspaceManager.homeScreenForWorkspace(hidden),
                      "the destination's home screen, resolved without reading AX")
        XCTAssertTrue(willScreen === didScreen,
                      "the early announcement names the screen the switch lands on")
    }

    func testSwitchingToTheWorkspaceAlreadyUpStillAnnouncesIt() throws {
        orchestrator.switchWorkspace(visible)

        // pressing the chord for the workspace already showing hides and
        // retiles nothing, but it still announces — the flash is the answer
        // to "which workspace am I on", and it has always answered here.
        XCTAssertEqual(events, ["cursor-screen", "will:\(visible!)", "did:\(visible!)"])
        XCTAssertTrue(willScreen === didScreen)
    }

    func testAWorkspaceOutOfRangeIsAnnouncedOnTheCursorScreen() throws {
        let outOfRange = (Constants.workspaceRange.upperBound + 1)

        orchestrator.switchWorkspace(outOfRange)

        XCTAssertEqual(events.first, "cursor-screen")
        XCTAssertEqual(events.filter { $0.hasPrefix("will:") }, ["will:\(outOfRange)"])
        XCTAssertNil(workspaceManager.homeScreenForWorkspace(outOfRange))
        XCTAssertTrue(willScreen === screen, "no home screen to fall back from, so the cursor's")
        XCTAssertTrue(willScreen === didScreen)
    }

    /// B10: every display off or unplugged. the switch reads no screen and
    /// stops there: no announcement, no retile, no hold on the polls
    func testASwitchWithNoScreenDoesNothing() throws {
        orchestrator.screenUnderCursor = { [weak self] in
            self?.events.append("cursor-screen")
            return nil
        }

        orchestrator.switchWorkspace(hidden)

        XCTAssertEqual(events, ["cursor-screen"])
        XCTAssertFalse(suppressions.isSuppressed(.workspaceTransition), "no hold armed for a switch that never ran")
    }
}
