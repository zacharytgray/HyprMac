import Cocoa
import XCTest
@testable import HyprMac

// a display with tiling off has no workspace. with the cursor there, the
// focus resolver asked for one anyway: workspaceForScreen reinitialized the
// monitors on every press and answered ws1, so a tile of another display
// counted as the cursor's. focus-monitor and directional focus put the
// cursor there all the time now.

private final class WideScreen: SyntheticScreen {
    let bounds: NSRect
    let name: String

    init(x: CGFloat, name: String) {
        bounds = NSRect(x: x, y: 0, width: 2000, height: 1200)
        self.name = name
        super.init()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var frame: NSRect { bounds }
    override var visibleFrame: NSRect { bounds }
    override var localizedName: String { name }
}

/// counts the monitor reinit a missing workspace triggers
private final class CountingWorkspaces: WorkspaceManager {
    var reinits = 0
    override func initializeMonitors() {
        reinits += 1
        super.initializeMonitors()
    }
}

private final class PickedAX: AccessibilityManager {
    var focused: HyprWindow?
    override func getFocusedWindow() -> HyprWindow? { focused }
}

/// a window that stands where the test put it, with no AX read
private final class PlacedWindow: HyprWindow {
    let rect: CGRect
    init(id: CGWindowID, rect: CGRect) {
        self.rect = rect
        let pid = pid_t(70000 + Int(id))
        super.init(element: AXUIElementCreateApplication(pid), windowID: id, ownerPID: pid)
    }
    override var frame: CGRect? { rect }
    // a resizable window, not in full screen, with no app to ask
    override var isSizeSettable: Bool? { nil }
    override var fullScreenState: Bool? { false }
}

private final class StillCursor: CursorManager {
    var warps: [CGWindowID] = []
    override func warpToCenter(of window: HyprWindow) { warps.append(window.windowID) }
    override func warp(to point: CGPoint) {}
}

private final class UntiledRig {
    let screens: [WideScreen]
    let displayManager: DisplayManager
    let workspaceManager: CountingWorkspaces
    let cache = WindowStateCache()
    let ax = PickedAX()
    let focusController: FocusStateController
    let resolver: FocusResolver
    let dispatcher: ActionDispatcher
    let brackets = FocusBrackets()
    let engine: TilingEngine
    let floating: FloatingWindowController
    var maximizeChanges: [(screen: String, isOn: Bool)] = []
    var warps: [CGPoint] = []
    var routed: [CGWindowID] = []
    var bordered: [CGWindowID] = []
    var focused: [CGWindowID] = []
    var shakes: [CGWindowID] = []
    var cursor = NSPoint.zero
    var frontPID: pid_t?
    /// the window list, front to back
    var stack: [PlacedWindow] = []

    /// side by side, 2000 pt each. tiling on the left display, off on the rest
    init(names: [String] = ["Left", "Right"]) {
        let screens = names.enumerated().map { WideScreen(x: CGFloat($0.offset) * 2000, name: $0.element) }
        self.screens = screens
        displayManager = DisplayManager(screenSource: { screens })
        workspaceManager = CountingWorkspaces(displayManager: displayManager)
        workspaceManager.disabledMonitors = Set(names.dropFirst())
        workspaceManager.initializeMonitors()
        workspaceManager.reinits = 0
        let border = FocusBorder()
        focusController = FocusStateController(focusBorder: border)
        engine = TilingEngine(displayManager: displayManager)
        let suppressions = SuppressionRegistry()
        let scratchpad = ScratchpadController(
            workspaceManager: workspaceManager, stateCache: cache, accessibility: ax,
            displayManager: displayManager, tilingEngine: engine,
            focusController: focusController, focusBorder: border,
            suppressions: suppressions)
        let router = TiledFocusRouter()
        resolver = FocusResolver(
            displayManager: displayManager, workspaceManager: workspaceManager,
            stateCache: cache, accessibility: ax, focusController: focusController,
            focusBorder: border, scratchpad: scratchpad, suppressions: suppressions,
            tiledFocusRouter: router)
        let cursorManager = StillCursor()
        let orchestrator = WorkspaceOrchestrator(
            workspaceManager: workspaceManager, tilingEngine: engine,
            accessibility: ax, displayManager: displayManager,
            cursorManager: cursorManager, stateCache: cache,
            focusController: focusController, focusBorder: border,
            dimmingOverlay: DimmingOverlay(), suppressions: suppressions,
            revalidation: MinimaRevalidation())
        floating = FloatingWindowController(
            stateCache: cache, suppressions: suppressions,
            workspaceManager: workspaceManager, tilingEngine: engine,
            displayManager: displayManager, accessibility: ax,
            cursorManager: cursorManager, focusController: focusController,
            focusBorder: border, dimmingOverlay: DimmingOverlay())
        dispatcher = ActionDispatcher(
            stateCache: cache, accessibility: ax,
            displayManager: displayManager, cursorManager: cursorManager,
            workspaceManager: workspaceManager, tilingEngine: engine,
            focusController: focusController, focusBorder: border,
            keybindOverlay: KeybindOverlayController(), appLauncher: AppLauncherManager(),
            workspaceOrchestrator: orchestrator, floatingController: floating,
            config: UserConfig())
        brackets.primaryScreenHeight = 1200
        orchestrator.focusBrackets = brackets
        orchestrator.warpCursor = { [unowned self] in warps.append($0) }

        router.usualFocus = { [unowned self] window, _ in routed.append(window.windowID) }
        resolver.updateFocusBorder = { [unowned self] in bordered.append($0.windowID) }
        resolver.frontmostPID = { [unowned self] in frontPID }
        resolver.listedWindows = { [unowned self] in listed }
        displayManager.mouseLocation = { [unowned self] in cursor }
        dispatcher.currentFocusedWindow = { [unowned self] in resolver.currentFocusedWindow() }
        dispatcher.screenUnderCursor = { [unowned self] in displayManager.screenUnderCursor() }
        dispatcher.windowList = { [unowned self] in listed }
        dispatcher.updateFocusBorder = { [unowned self] in bordered.append($0.windowID) }
        dispatcher.focusWindow = { [unowned self] window, _ in focused.append(window.windowID) }
        dispatcher.layoutRefused = { [unowned self] id, _, _ in shakes.append(id) }
        dispatcher.onFloaterMaximizeChanged = { [unowned self] in maximizeChanges.append(($0.localizedName, $1)) }
    }

    var listed: [StackedWindow] {
        stack.map { StackedWindow(windowID: $0.windowID, ownerPID: $0.ownerPID, bounds: $0.rect) }
    }

    var leftWorkspace: Int { workspaceManager.workspaceForScreen(screens[0]) }

    /// a tile on the left display, its left or right half
    func tile(_ id: CGWindowID, right: Bool) -> PlacedWindow {
        let w = PlacedWindow(id: id, rect: CGRect(x: right ? 1000 : 0, y: 0, width: 1000, height: 1200))
        cache.cachedWindows[id] = w
        cache.tiledPositions[id] = w.rect
        workspaceManager.assignWindow(id, toWorkspace: leftWorkspace)
        stack.append(w)
        return w
    }

    /// a floater on a display with tiling off. it has no workspace there
    func floater(_ id: CGWindowID, at rect: CGRect) -> PlacedWindow {
        let w = PlacedWindow(id: id, rect: rect)
        cache.cachedWindows[id] = w
        cache.floatingWindowIDs.insert(id)
        stack.insert(w, at: 0)
        return w
    }

    func cursor(onScreen index: Int) {
        let frame = screens[index].frame
        cursor = NSPoint(x: frame.midX, y: frame.midY)
    }
}

final class UntiledDisplayFocusTests: XCTestCase {
    private var rig: UntiledRig!
    // a and b tile the left display, f and g float on the right one
    private var a: PlacedWindow!
    private var b: PlacedWindow!
    private var f: PlacedWindow!
    private var g: PlacedWindow!

    override func setUp() {
        super.setUp()
        rig = UntiledRig()
        a = rig.tile(1, right: false)
        b = rig.tile(2, right: true)
        f = rig.floater(10, at: CGRect(x: 2400, y: 200, width: 800, height: 600))
        g = rig.floater(11, at: CGRect(x: 3000, y: 300, width: 600, height: 400))
        rig.workspaceManager.reinits = 0
    }

    // MARK: resolver

    func testCursorOnUntiledDisplayNeverReinitializesTheMonitors() {
        rig.cursor(onScreen: 1)
        rig.focusController.recordFocus(f.windowID, reason: "test")

        _ = rig.resolver.currentFocusedWindow()
        rig.resolver.ensureFocus()

        XCTAssertEqual(rig.workspaceManager.reinits, 0)
    }

    func testFocusedWindowOnTheUntiledDisplayIsTheCurrentOne() {
        rig.cursor(onScreen: 1)
        rig.focusController.recordFocus(g.windowID, reason: "test")

        XCTAssertEqual(rig.resolver.currentFocusedWindow()?.windowID, g.windowID)
    }

    func testTileOfAnotherDisplayIsNotTheCurrentOne() {
        // the old ws1 fallback made the left display's tile count here
        rig.focusController.recordFocus(f.windowID, reason: "test")
        rig.focusController.recordFocus(a.windowID, reason: "test")
        rig.cursor(onScreen: 1)

        XCTAssertEqual(rig.resolver.currentFocusedWindow()?.windowID, f.windowID,
                       "the window focused there last")
        XCTAssertEqual(rig.workspaceManager.reinits, 0)
    }

    func testAXFocusOnTheDisplayBeatsRecency() {
        rig.focusController.recordFocus(f.windowID, reason: "test")
        rig.focusController.recordFocus(a.windowID, reason: "test")
        rig.ax.focused = g
        rig.cursor(onScreen: 1)

        XCTAssertEqual(rig.resolver.currentFocusedWindow()?.windowID, g.windowID)
    }

    func testFrontmostWhenNothingWasFocusedThere() {
        rig.focusController.recordFocus(a.windowID, reason: "test")
        rig.cursor(onScreen: 1)

        // g went on the list last, so it is in front
        XCTAssertEqual(rig.resolver.currentFocusedWindow()?.windowID, g.windowID)
    }

    func testEnsureFocusTakesWhatTheUntiledDisplayShows() {
        rig.focusController.recordFocus(f.windowID, reason: "test")
        rig.focusController.recordFocus(a.windowID, reason: "test")
        rig.cursor(onScreen: 1)

        rig.resolver.ensureFocus()

        XCTAssertEqual(rig.focusController.lastFocusedID, f.windowID)
        XCTAssertEqual(rig.routed, [f.windowID])
        XCTAssertEqual(rig.bordered.last, f.windowID)
        XCTAssertEqual(rig.workspaceManager.reinits, 0)
    }

    func testEnsureFocusOnAnEmptyUntiledDisplayDoesNothing() {
        rig.cache.cachedWindows[f.windowID] = nil
        rig.cache.cachedWindows[g.windowID] = nil
        rig.focusController.recordFocus(a.windowID, reason: "test")
        rig.cursor(onScreen: 1)

        rig.resolver.ensureFocus()

        XCTAssertEqual(rig.focusController.lastFocusedID, a.windowID)
        XCTAssertTrue(rig.routed.isEmpty, "no ws1 fallback onto the other display")
        XCTAssertEqual(rig.workspaceManager.reinits, 0)
    }

    func testTiledDisplayStillResolvesItsWorkspace() {
        rig.focusController.recordFocus(b.windowID, reason: "test")
        rig.cursor(onScreen: 0)

        XCTAssertEqual(rig.resolver.currentFocusedWindow()?.windowID, b.windowID)
        rig.focusController.recordFocus(f.windowID, reason: "test")
        // a floater counts on any display, as before
        XCTAssertEqual(rig.resolver.currentFocusedWindow()?.windowID, f.windowID)
        XCTAssertEqual(rig.workspaceManager.reinits, 0)
    }

    // MARK: actions from an untiled display

    /// two displays with tiling off. a floats on the cursor's, b on the
    /// other, each its own app. a was focused, then Cmd-Tab brought b
    /// forward and the pointer stayed on a's display
    private func cmdTabToTheOtherUntiledDisplay() -> (a: PlacedWindow, b: PlacedWindow, tile: PlacedWindow) {
        rig = UntiledRig(names: ["Left", "Right", "Far"])
        let tile = rig.tile(1, right: true)
        let a = rig.floater(20, at: CGRect(x: 2400, y: 200, width: 800, height: 600))
        let b = rig.floater(30, at: CGRect(x: 4400, y: 200, width: 800, height: 600))
        rig.focusController.recordFocus(a.windowID, reason: "test")
        rig.cursor(onScreen: 1)
        rig.ax.focused = b
        rig.frontPID = b.ownerPID
        // the bare Hypr press adopts the app in front
        rig.resolver.ensureFocus()
        rig.workspaceManager.reinits = 0
        return (a, b, tile)
    }

    func testCmdTabbedFloaterOnAnotherUntiledDisplayIsWhatActionsResolve() {
        let (a, b, _) = cmdTabToTheOtherUntiledDisplay()
        XCTAssertEqual(rig.focusController.lastFocusedID, b.windowID)
        XCTAssertFalse(rig.routed.contains(a.windowID))

        // Hypr+W, Hypr+T, Hypr+F all start here
        XCTAssertEqual(rig.resolver.currentFocusedWindow()?.windowID, b.windowID)
        rig.resolver.ensureFocus()
        XCTAssertEqual(rig.focusController.lastFocusedID, b.windowID, "a second bare press keeps it")
        XCTAssertEqual(rig.workspaceManager.reinits, 0)
    }

    func testFocusMoveStartsFromTheCmdTabbedFloater() {
        let (a, _, tile) = cmdTabToTheOtherUntiledDisplay()

        rig.dispatcher.dispatch(.focusDirection(.left))

        // from b on the far display, left is a's display; from a it was the tile
        XCTAssertEqual(rig.focused, [a.windowID])
        XCTAssertFalse(rig.focused.contains(tile.windowID))
    }

    func testFocusLeftLeavesTheUntiledDisplayFromWhatItShows() {
        // focus last on a, then the cursor went over to the right display
        rig.focusController.recordFocus(f.windowID, reason: "test")
        rig.focusController.recordFocus(a.windowID, reason: "test")
        rig.cursor(onScreen: 1)

        rig.dispatcher.dispatch(.focusDirection(.left))

        XCTAssertEqual(rig.focused, [b.windowID], "from f, the nearest tile to the left")
        XCTAssertEqual(rig.workspaceManager.reinits, 0)
    }

    func testFocusMonitorLeftLandsOnTheTileFocusedThereLast() {
        rig.focusController.recordFocus(a.windowID, reason: "test")
        rig.focusController.recordFocus(b.windowID, reason: "test")
        rig.focusController.recordFocus(f.windowID, reason: "test")
        rig.cursor(onScreen: 1)

        rig.dispatcher.dispatch(.focusMonitor(.left))

        XCTAssertEqual(rig.focused, [b.windowID])
        XCTAssertEqual(rig.workspaceManager.reinits, 0)
    }

    func testFocusMonitorRightWithNoMonitorShakesTheWindowThere() {
        rig.focusController.recordFocus(g.windowID, reason: "test")
        rig.cursor(onScreen: 1)

        rig.dispatcher.dispatch(.focusMonitor(.right))

        XCTAssertTrue(rig.focused.isEmpty)
        XCTAssertEqual(rig.shakes, [g.windowID])
        XCTAssertEqual(rig.workspaceManager.reinits, 0)
    }

    func testFocusMonitorOntoAnEmptyDisplayDropsTheBrackets() {
        rig.focusController.recordFocus(b.windowID, reason: "test")
        rig.brackets.show(around: b.rect, windowID: b.windowID)
        rig.cache.cachedWindows[f.windowID] = nil
        rig.cache.cachedWindows[g.windowID] = nil
        rig.stack.removeAll { $0 === f || $0 === g }
        rig.cursor(onScreen: 0)

        rig.dispatcher.dispatch(.focusMonitor(.right))

        XCTAssertTrue(rig.focused.isEmpty)
        XCTAssertEqual(rig.warps.count, 1, "the cursor goes to the empty display")
        XCTAssertFalse(rig.brackets.isVisible)
    }

    func testFocusMonitorWithNoMonitorAndNoWindowStillShakes() {
        rig.cache.cachedWindows[f.windowID] = nil
        rig.cache.cachedWindows[g.windowID] = nil
        rig.focusController.recordFocus(a.windowID, reason: "test")
        rig.cursor(onScreen: 1)

        rig.dispatcher.dispatch(.focusMonitor(.right))

        XCTAssertEqual(rig.shakes, [0], "the flash at the cursor")
    }

    func testCycleWorkspaceOnAnEmptyUntiledDisplayStillShakes() {
        rig.cache.cachedWindows[f.windowID] = nil
        rig.cache.cachedWindows[g.windowID] = nil
        rig.focusController.recordFocus(a.windowID, reason: "test")
        rig.cursor(onScreen: 1)

        rig.dispatcher.dispatch(.cycleWorkspace(1))

        XCTAssertEqual(rig.shakes, [0])
    }

    // MARK: keys on a floater of an untiled display

    func testMaximizeIsStillRefusedOnTheUntiledDisplay() {
        // nothing fills a display with tiling off (canFill), since Hypr+F
        // became maximize. the refusal now asks no workspace first
        rig.focusController.recordFocus(f.windowID, reason: "test")
        rig.cursor(onScreen: 1)

        rig.dispatcher.dispatch(.toggleMaximize)

        XCTAssertFalse(rig.floating.isMaximized(f.windowID))
        XCTAssertTrue(rig.maximizeChanges.isEmpty)
        XCTAssertEqual(rig.workspaceManager.reinits, 0)
    }

    func testFloatToggleSplitAndCycleAskNoWorkspace() {
        rig.focusController.recordFocus(f.windowID, reason: "test")
        rig.cursor(onScreen: 1)

        rig.dispatcher.dispatch(.toggleFloating)
        rig.dispatcher.dispatch(.toggleSplit)
        rig.dispatcher.dispatch(.cycleWindowFocus(1))
        // the cursor on the tiled display changes nothing: f has no tree to cycle
        rig.cursor(onScreen: 0)
        rig.dispatcher.dispatch(.cycleWindowFocus(1))

        XCTAssertTrue(rig.cache.floatingWindowIDs.contains(f.windowID))
        XCTAssertTrue(rig.focused.isEmpty)
        XCTAssertEqual(rig.workspaceManager.reinits, 0)
    }

    func testCycleWorkspaceOnAnUntiledDisplayShakesAndSwitchesNothing() {
        rig.focusController.recordFocus(f.windowID, reason: "test")
        rig.cursor(onScreen: 1)
        let before = rig.leftWorkspace

        rig.dispatcher.dispatch(.cycleWorkspace(1))

        XCTAssertEqual(rig.shakes, [f.windowID])
        XCTAssertEqual(rig.leftWorkspace, before)
        XCTAssertEqual(rig.workspaceManager.reinits, 0)
    }
}

final class UntiledDisplayResolutionTests: XCTestCase {
    private let windows: [CGWindowID: HyprWindow] = Dictionary(uniqueKeysWithValues: ([1, 2, 3, 4] as [CGWindowID]).map {
        ($0, HyprWindow(element: AXUIElementCreateApplication(0), windowID: $0, ownerPID: 0))
    })

    private func resolve(border: CGWindowID? = nil, last: CGWindowID = 0, shown: Set<CGWindowID>,
                         elsewhere: Set<CGWindowID> = [], recent: [CGWindowID] = [], front: [CGWindowID]? = nil,
                         ax: CGWindowID? = nil) -> FocusResolution.Resolved? {
        FocusResolution.resolveOnUntiledDisplay(
            borderID: border, lastFocusedID: last, shown: shown,
            isSelectable: { shown.contains($0) || elsewhere.contains($0) },
            recent: recent, frontToBack: front, cachedWindow: { windows[$0] },
            axFocused: { ax.flatMap { windows[$0] } })
    }

    func testBorderShownThereWins() {
        let r = resolve(border: 2, last: 3, shown: [2, 3], ax: 3)
        XCTAssertEqual(r?.source, .border)
        XCTAssertEqual(r?.window.windowID, 2)
    }

    func testNothingOffTheDisplayCounts() {
        let r = resolve(border: 1, last: 1, shown: [2, 3], recent: [1, 3], front: [2, 3], ax: 4)
        XCTAssertEqual(r?.source, .shownOnDisplay)
        XCTAssertEqual(r?.window.windowID, 3)
    }

    func testAXShownThereBeatsRecency() {
        let r = resolve(last: 1, shown: [2, 3], recent: [1, 3], ax: 2)
        XCTAssertEqual(r?.source, .accessibility)
        XCTAssertEqual(r?.window.windowID, 2)
    }

    func testSelectableWindowElsewhereCounts() {
        // a floater on another display, or a held activation
        let r = resolve(border: 1, shown: [2], elsewhere: [1])
        XCTAssertEqual(r?.source, .border)
        XCTAssertEqual(r?.window.windowID, 1)
    }

    func testFrontmostWithNoRecency() {
        XCTAssertEqual(resolve(shown: [2, 3], front: [4, 3, 2])?.window.windowID, 3)
    }

    func testEmptyDisplayResolvesNothing() {
        XCTAssertNil(resolve(border: 1, last: 1, shown: [], recent: [1], ax: 1))
    }
}
