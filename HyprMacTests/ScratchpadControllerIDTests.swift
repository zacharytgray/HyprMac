import Cocoa
import XCTest
@testable import HyprMac

// the controller keeps each scratchpad's members apart and acts only on the
// layer that is up. only main exists for users; these pin the ID plumbing
// a second scratchpad will rely on.

private final class IDScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 0, y: 0, width: 2400, height: 1600) }
    override var visibleFrame: NSRect { frame }
}

private final class IDWindow: HyprWindow {
    init(id: CGWindowID) {
        let pid = pid_t(98000 + Int(id))
        super.init(element: AXUIElementCreateApplication(pid), windowID: id, ownerPID: pid)
    }
    override var frame: CGRect? { CGRect(x: 100, y: 100, width: 800, height: 600) }
}

final class ScratchpadControllerIDTests: XCTestCase {
    private var screen: IDScreen!
    private var workspaces: WorkspaceManager!
    private var cache: WindowStateCache!
    private var engine: TilingEngine!
    private var scratchpad: ScratchpadController!
    private let custom = ScratchpadID(workspace: ScratchpadID.firstCustom)!

    override func setUp() {
        super.setUp()
        let screen = IDScreen()
        self.screen = screen
        let display = DisplayManager(screenSource: { [screen] })
        workspaces = WorkspaceManager(displayManager: display)
        workspaces.initializeMonitors()
        cache = WindowStateCache()
        engine = TilingEngine(displayManager: display)
        let border = FocusBorder()
        scratchpad = ScratchpadController(
            workspaceManager: workspaces, stateCache: cache, accessibility: AccessibilityManager(),
            displayManager: display, tilingEngine: engine,
            focusController: FocusStateController(focusBorder: border), focusBorder: border,
            suppressions: SuppressionRegistry())
        scratchpad.screenUnderCursor = { [screen] in screen }
    }

    func testMembersAreKeptPerScratchpad() {
        workspaces.assignWindow(1, toWorkspace: ScratchpadID.main.workspace)
        workspaces.assignWindow(2, toWorkspace: custom.workspace)
        workspaces.assignWindow(3, toWorkspace: 4)

        XCTAssertEqual(scratchpad.members(of: .main), [1])
        XCTAssertEqual(scratchpad.members(of: custom), [2])
        XCTAssertEqual(scratchpad.allMembers, [1, 2])
        XCTAssertEqual(scratchpad.scratchpad(of: 1), .main)
        XCTAssertEqual(scratchpad.scratchpad(of: 2), custom)
        XCTAssertNil(scratchpad.scratchpad(of: 3))
        XCTAssertTrue(scratchpad.contains(2), "in any scratchpad")
        XCTAssertFalse(scratchpad.contains(3))
    }

    func testTheLayerKnowsWhichScratchpadIsUp() {
        XCTAssertNil(scratchpad.activeID)
        XCTAssertNil(scratchpad.visibleLayer)
        workspaces.visibleScratchpad = custom
        XCTAssertEqual(scratchpad.activeID, custom)
        XCTAssertEqual(scratchpad.visibleLayer?.id, custom)
        XCTAssertTrue(scratchpad.isVisible)
    }

    func testOnlyTheActiveScratchpadsAppsKeepTheLayer() {
        workspaces.assignWindow(1, toWorkspace: ScratchpadID.main.workspace)
        workspaces.assignWindow(2, toWorkspace: custom.workspace)
        cache.windowOwners = [1: 501, 2: 502]
        XCTAssertFalse(scratchpad.ownsPID(501), "no layer is up")

        workspaces.visibleScratchpad = .main
        XCTAssertTrue(scratchpad.ownsPID(501))
        XCTAssertFalse(scratchpad.ownsPID(502), "its window is in a scratchpad that is down")
    }

    func testAdoptingIntoAnotherScratchpadLeavesTheOldTree() {
        let window = IDWindow(id: 7), other = IDWindow(id: 8)
        workspaces.assignWindow(7, toWorkspace: ScratchpadID.main.workspace)
        workspaces.assignWindow(8, toWorkspace: ScratchpadID.main.workspace)
        engine.seedTree([window, other], onWorkspace: ScratchpadID.main.workspace, screen: screen)
        scratchpad.tileNewMembers = true

        scratchpad.adoptPinned(window, into: custom, summon: false)

        XCTAssertEqual(scratchpad.scratchpad(of: 7), custom)
        XCTAssertEqual(engine.windowIDs(inTreeForWorkspace: ScratchpadID.main.workspace, screen: screen), [8])
        XCTAssertFalse(cache.floatingWindowIDs.contains(7), "parks as a tiled member")

        // already there: a second adopt changes nothing
        scratchpad.tileNewMembers = false
        scratchpad.adoptPinned(window, into: custom, summon: false)
        XCTAssertFalse(cache.floatingWindowIDs.contains(7))
    }

    func testShowIsRefusedWhileAnotherLayerIsUp() {
        workspaces.assignWindow(2, toWorkspace: custom.workspace)
        workspaces.visibleScratchpad = .main

        scratchpad.show(custom)
        XCTAssertEqual(workspaces.visibleScratchpad, .main)

        scratchpad.toggle(custom)
        XCTAssertEqual(workspaces.visibleScratchpad, .main, "a toggle of the other one shows, so it is refused too")
    }

    func testAToggleOfTheLayerThatIsUpHidesIt() {
        workspaces.visibleScratchpad = custom
        scratchpad.toggle(custom)
        XCTAssertNil(workspaces.visibleScratchpad)
    }

    func testAReturningMemberOfAScratchpadThatIsDownStaysParked() {
        let back = IDWindow(id: 9)
        workspaces.assignWindow(9, toWorkspace: custom.workspace)
        workspaces.assignWindow(1, toWorkspace: ScratchpadID.main.workspace)
        workspaces.visibleScratchpad = .main

        scratchpad.noteDiscovery(goneIDs: [], returned: [back])

        XCTAssertFalse(scratchpad.isSummoned(9))
        XCTAssertEqual(workspaces.visibleScratchpad, .main)
    }
}
