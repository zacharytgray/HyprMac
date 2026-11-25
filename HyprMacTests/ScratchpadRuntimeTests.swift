import Cocoa
import XCTest
@testable import HyprMac

// several scratchpads at runtime: one layer up at a time, a show swaps, a
// custom scratchpad releases windows its apps left, and focus never goes
// back to a parked window. AX is faked so no real window is touched.

private final class RuntimeScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 0, y: 0, width: 2400, height: 1600) }
    override var visibleFrame: NSRect { frame }
}

/// Records raises into a shared log, so the tests can read the order.
private final class RuntimeWindow: HyprWindow {
    let log: (String) -> Void
    init(id: CGWindowID, log: @escaping (String) -> Void = { _ in }) {
        self.log = log
        let pid = pid_t(97000 + Int(id))
        super.init(element: AXUIElementCreateApplication(pid), windowID: id, ownerPID: pid)
    }
    override var frame: CGRect? { CGRect(x: 100, y: 100, width: 800, height: 600) }
    override func raise() { log("raise \(windowID)") }
    override func setPositionOnly(_ point: CGPoint) -> AXError {
        log("park \(windowID)")
        return .success
    }
}

/// Answers the AX walk with the test's windows only.
private final class RuntimeAX: AccessibilityManager {
    var windows: [HyprWindow] = []
    override func getAllWindows() -> [HyprWindow] { windows }
}

final class ScratchpadRuntimeTests: XCTestCase {
    private var screen: RuntimeScreen!
    private var workspaces: WorkspaceManager!
    private var cache: WindowStateCache!
    private var engine: TilingEngine!
    private var ax: RuntimeAX!
    private var focus: FocusStateController!
    private var scratchpad: ScratchpadController!
    private var events: [String] = []
    private var refocusedUnderCursor = 0
    private let custom = ScratchpadID(workspace: ScratchpadID.firstCustom)!
    private let other = ScratchpadID(workspace: ScratchpadID.firstCustom + 1)!

    override func setUp() {
        super.setUp()
        let screen = RuntimeScreen()
        self.screen = screen
        let display = DisplayManager(screenSource: { [screen] })
        workspaces = WorkspaceManager(displayManager: display)
        workspaces.initializeMonitors()
        cache = WindowStateCache()
        engine = TilingEngine(displayManager: display)
        ax = RuntimeAX()
        let border = FocusBorder()
        focus = FocusStateController(focusBorder: border)
        scratchpad = ScratchpadController(
            workspaceManager: workspaces, stateCache: cache, accessibility: ax,
            displayManager: display, tilingEngine: engine,
            focusController: focus, focusBorder: border,
            suppressions: SuppressionRegistry())
        scratchpad.screenUnderCursor = { [screen] in screen }
        scratchpad.raiseScrim = { [weak self] in self?.events.append("scrim") }
        scratchpad.refocusUnderCursor = { [weak self] in self?.refocusedUnderCursor += 1 }
        events = []
        refocusedUnderCursor = 0
    }

    private var workspace: Int { workspaces.workspaceForScreen(screen) }

    /// A floating window, known to the cache and the AX walk, on `workspace`.
    @discardableResult
    private func window(_ id: CGWindowID, on workspace: Int, floating: Bool = true) -> RuntimeWindow {
        let w = RuntimeWindow(id: id) { [weak self] in self?.events.append($0) }
        workspaces.assignWindow(id, toWorkspace: workspace)
        cache.cachedWindows[id] = w
        cache.windowOwners[id] = w.ownerPID
        if floating { cache.setFloating(true, window: w) }
        ax.windows.append(w)
        return w
    }

    // MARK: - one layer up at a time

    func testShowingAnotherScratchpadSwapsTheLayers() {
        window(1, on: ScratchpadID.main.workspace)
        window(2, on: custom.workspace)
        scratchpad.show(.main)
        XCTAssertTrue(scratchpad.isSummoned(1))

        scratchpad.show(custom)

        XCTAssertEqual(scratchpad.activeID, custom)
        XCTAssertTrue(scratchpad.isSummoned(2))
        XCTAssertFalse(scratchpad.isSummoned(1), "main parked")
        XCTAssertNotNil(workspaces.savedFloatingFrame(for: 1), "main's member saved its frame on the way out")
        XCTAssertEqual(scratchpad.scratchpad(of: 1), .main, "membership is untouched")
    }

    func testTheScrimGoesUpBeforeTheMembersOnAShow() {
        window(1, on: ScratchpadID.main.workspace)
        events = []

        scratchpad.show(.main)

        let scrim = events.firstIndex(of: "scrim")
        let raise = events.firstIndex(of: "raise 1")
        XCTAssertNotNil(scrim)
        XCTAssertNotNil(raise)
        XCTAssertLessThan(scrim ?? .max, raise ?? .min)
    }

    // the layer that is up parks only after the new one is raised, and the
    // scrim, already above the tiles, is not raised over it again. no frame
    // shows the scrim with nothing lit on it
    func testASwapParksTheOldLayerOnlyAfterTheNewOneIsRaised() {
        window(1, on: ScratchpadID.main.workspace)
        window(2, on: custom.workspace)
        scratchpad.show(.main)
        events = []

        scratchpad.show(custom)

        let raise = events.firstIndex(of: "raise 2")
        let park = events.firstIndex(of: "park 1")
        XCTAssertNotNil(raise)
        XCTAssertNotNil(park)
        XCTAssertLessThan(raise ?? .max, park ?? .min)
        XCTAssertFalse(events.contains("scrim"), "the scrim stays where it is through a swap")
        XCTAssertFalse(events.contains("raise 1"), "the parked layer is not raised")
    }

    func testAnEmptyScratchpadLeavesTheLayerThatIsUp() {
        window(1, on: ScratchpadID.main.workspace)
        scratchpad.show(.main)

        scratchpad.show(custom)

        XCTAssertEqual(scratchpad.activeID, .main)
        XCTAssertTrue(scratchpad.isSummoned(1))
    }

    func testMainsToggleWithACustomLayerUpSwapsToMain() {
        window(1, on: ScratchpadID.main.workspace)
        window(2, on: custom.workspace)
        scratchpad.show(custom)

        scratchpad.toggle(.main)

        XCTAssertEqual(scratchpad.activeID, .main)
        XCTAssertTrue(scratchpad.isSummoned(1))
        XCTAssertFalse(scratchpad.isSummoned(2))

        scratchpad.toggle(.main)
        XCTAssertNil(scratchpad.activeID, "a second press puts main away")
    }

    func testANewWindowOfACustomScratchpadsAppSwapsToIt() {
        window(1, on: ScratchpadID.main.workspace)
        scratchpad.show(.main)
        let fresh = window(3, on: workspace)

        scratchpad.adoptPinned(fresh, into: custom, summon: true)

        XCTAssertEqual(scratchpad.activeID, custom)
        XCTAssertTrue(scratchpad.isSummoned(3))
        XCTAssertFalse(scratchpad.isSummoned(1))
    }

    func testAMemberGoingHomeWithoutASummonLeavesTheLayerUp() {
        let mover = window(1, on: ScratchpadID.main.workspace)
        window(2, on: ScratchpadID.main.workspace)
        scratchpad.show(.main)

        scratchpad.adoptPinned(mover, into: custom, summon: false)

        XCTAssertEqual(scratchpad.activeID, .main)
        XCTAssertFalse(scratchpad.isSummoned(1), "parked in its own scratchpad")
        XCTAssertTrue(scratchpad.isSummoned(2))
        XCTAssertEqual(scratchpad.scratchpad(of: 1), custom)
    }

    func testTheLastMemberGoingHomeDropsTheLayer() {
        let mover = window(1, on: ScratchpadID.main.workspace)
        scratchpad.show(.main)

        scratchpad.adoptPinned(mover, into: custom, summon: false)

        XCTAssertNil(scratchpad.activeID)
        XCTAssertEqual(refocusedUnderCursor, 1)
    }

    // MARK: - focus restore

    func testPuttingTheLayerAwayFocusesTheWindowFromBefore() {
        window(5, on: workspace)
        focus.recordFocus(5, reason: "test")
        window(1, on: ScratchpadID.main.workspace)
        scratchpad.show(.main)

        scratchpad.hide(reason: .toggle)

        XCTAssertEqual(focus.lastFocusedID, 5)
        XCTAssertEqual(refocusedUnderCursor, 0)
    }

    func testASwapKeepsTheWindowFromBeforeTheFirstLayer() {
        window(5, on: workspace)
        focus.recordFocus(5, reason: "test")
        window(1, on: ScratchpadID.main.workspace)
        window(2, on: custom.workspace)
        scratchpad.show(.main)
        XCTAssertEqual(focus.lastFocusedID, 1, "the layer took focus")

        scratchpad.show(custom)
        scratchpad.hide(reason: .toggle)

        XCTAssertEqual(focus.lastFocusedID, 5, "not main's member, which is parked")
    }

    func testFocusNeverGoesBackToAParkedWindow() {
        let before = window(5, on: workspace)
        focus.recordFocus(5, reason: "test")
        window(1, on: ScratchpadID.main.workspace)
        scratchpad.show(.main)
        // the window focused before the show went into a scratchpad since
        scratchpad.adoptPinned(before, into: custom, summon: false)

        scratchpad.hide(reason: .toggle)

        XCTAssertNotEqual(focus.lastFocusedID, 5)
        XCTAssertEqual(refocusedUnderCursor, 1, "focus goes under the cursor instead")
    }

    // MARK: - MRU per scratchpad

    func testEachScratchpadKeepsItsOwnRecentOrder() {
        window(1, on: custom.workspace)
        window(2, on: custom.workspace)
        window(3, on: other.workspace)
        window(4, on: other.workspace)
        scratchpad.noteFocus(2)
        scratchpad.noteFocus(4)
        scratchpad.noteFocus(3)

        scratchpad.show(custom)
        XCTAssertEqual(scratchpad.focusTarget?.windowID, 2, "3 was focused last, but it is in the other one")
        scratchpad.show(other)
        XCTAssertEqual(scratchpad.focusTarget?.windowID, 3)
    }

    // MARK: - homes

    func testAWindowWhoseAppLeftACustomScratchpadIsReleased() {
        let stray = RuntimeWindow(id: 7), stays = RuntimeWindow(id: 8)
        for w in [stray, stays] {
            workspaces.assignWindow(w.windowID, toWorkspace: custom.workspace)
            cache.cachedWindows[w.windowID] = w
        }
        engine.seedTree([stray, stays], onWorkspace: custom.workspace, screen: screen)
        workspaces.setSavedFloatingFrame(CGRect(x: 10, y: 10, width: 400, height: 300), for: 7)
        scratchpad.homeScratchpad = { [custom] id in id == 8 ? custom : nil }

        scratchpad.reconcileHomes()

        XCTAssertEqual(workspaces.workspaceFor(7), workspace, "onto the workspace under the cursor")
        XCTAssertFalse(cache.floatingWindowIDs.contains(7), "it tiles there")
        XCTAssertNil(workspaces.savedFloatingFrame(for: 7))
        XCTAssertEqual(engine.windowIDs(inTreeForWorkspace: custom.workspace, screen: screen), [8],
                       "out of the scratchpad's tree, which the stale-member sweep never visits")
        XCTAssertEqual(scratchpad.scratchpad(of: 8), custom)
    }

    func testAReleasedNeverTileWindowStaysFloating() {
        window(7, on: custom.workspace)
        scratchpad.isNeverTile = { _ in true }

        scratchpad.reconcileHomes()

        XCTAssertEqual(workspaces.workspaceFor(7), workspace)
        XCTAssertTrue(cache.floatingWindowIDs.contains(7))
    }

    func testAHiddenWindowIsReleasedToo() {
        window(7, on: custom.workspace)
        cache.hiddenWindowIDs.insert(7)

        scratchpad.reconcileHomes()

        XCTAssertEqual(workspaces.workspaceFor(7), workspace,
                       "a ghost left behind would come back parked, with no key to bring it")
    }

    func testMainIsNeverReconciled() {
        window(1, on: ScratchpadID.main.workspace)
        scratchpad.reconcileHomes()
        XCTAssertEqual(scratchpad.scratchpad(of: 1), .main)
    }

    func testAnAppThatStillLivesThereChangesNothing() {
        window(1, on: custom.workspace)
        window(2, on: other.workspace)
        scratchpad.homeScratchpad = { [custom, other] id in id == 1 ? custom : other }
        var retiles = 0
        scratchpad.retile = { prepare, completion in retiles += 1; prepare?(); completion?() }

        scratchpad.reconcileHomes()

        XCTAssertEqual(scratchpad.scratchpad(of: 1), custom)
        XCTAssertEqual(scratchpad.scratchpad(of: 2), other)
        XCTAssertEqual(retiles, 0)
    }

    func testAnAppMovedToAnotherScratchpadTakesItsWindowsThere() {
        window(1, on: custom.workspace)
        window(2, on: custom.workspace, floating: false)
        scratchpad.homeScratchpad = { [other] _ in other }
        var retiles = 0
        scratchpad.retile = { prepare, completion in retiles += 1; prepare?(); completion?() }

        scratchpad.reconcileHomes()

        XCTAssertEqual(scratchpad.scratchpad(of: 1), other, "moved, not released")
        XCTAssertEqual(scratchpad.scratchpad(of: 2), other)
        XCTAssertNil(scratchpad.activeID, "parked: the move brings nothing up")
        XCTAssertEqual(retiles, 0, "no workspace changed")
    }

    func testAnAppMovedIntoTheLayerThatIsUpJoinsIt() {
        window(1, on: custom.workspace)
        window(2, on: other.workspace)
        scratchpad.show(other)
        scratchpad.homeScratchpad = { [other] _ in other }

        scratchpad.reconcileHomes()

        XCTAssertEqual(scratchpad.activeID, other)
        XCTAssertTrue(scratchpad.isSummoned(1), "on screen in the layer it now lives in")
    }

    func testAMovedHiddenWindowKeepsItsStateAndChangesScratchpad() {
        window(1, on: custom.workspace)
        cache.hiddenWindowIDs.insert(1)
        scratchpad.homeScratchpad = { [other] _ in other }

        scratchpad.reconcileHomes()

        XCTAssertEqual(scratchpad.scratchpad(of: 1), other)
        XCTAssertTrue(cache.floatingWindowIDs.contains(1))
    }

    func testTheLayerLosingAWindowIsPutAwayFirst() {
        window(1, on: custom.workspace)
        window(2, on: custom.workspace)
        scratchpad.homeScratchpad = { [custom] id in id == 2 ? custom : nil }
        scratchpad.show(custom)

        scratchpad.reconcileHomes()

        XCTAssertNil(scratchpad.activeID)
        XCTAssertEqual(workspaces.workspaceFor(1), workspace)
        XCTAssertEqual(scratchpad.scratchpad(of: 2), custom)
    }

    func testAnotherLayerStaysUpWhileADownOneIsReconciled() {
        window(1, on: ScratchpadID.main.workspace)
        window(2, on: custom.workspace)
        scratchpad.show(.main)

        scratchpad.reconcileHomes()

        XCTAssertEqual(scratchpad.activeID, .main)
        XCTAssertEqual(workspaces.workspaceFor(2), workspace)
    }
}
