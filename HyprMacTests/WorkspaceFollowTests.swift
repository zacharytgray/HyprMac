import Cocoa
import XCTest
@testable import HyprMac

// pins where focus and the cursor land when a move follows its window.
// ensureFocus picks from the screen under the cursor, so a follow that warps
// to the window's live frame while that frame still reads the source screen
// hands the next Hypr press to a tile on the wrong monitor. the warp has to
// aim at the destination.
//
// also pins move-and-follow (Hypr+Ctrl+Shift+N): the move goes through the
// same checks as Hypr+Shift+N, then switches to the destination with the
// moved window focused. a refused move never switches. Hypr+Shift+N follows
// too unless the setting is off.

private final class FollowScreen: SyntheticScreen {
    let bounds: NSRect
    let name: String

    init(x: CGFloat, name: String) {
        bounds = NSRect(x: x, y: 0, width: 2400, height: 1600)
        self.name = name
        super.init()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var frame: NSRect { bounds }
    override var visibleFrame: NSRect { bounds }
    override var localizedName: String { name }
}

/// a window whose live AX frame is whatever the test says, like one whose
/// frame reads have not caught up with the layout yet
private final class StuckWindow: HyprWindow {
    var live: CGRect

    init(id: CGWindowID, live: CGRect) {
        self.live = live
        let pid = pid_t(95000 + Int(id))
        super.init(element: AXUIElementCreateApplication(pid), windowID: id, ownerPID: pid)
    }

    override var frame: CGRect? { live }
}

/// two side-by-side screens, fake windows, and frame i/o that takes every
/// write unless the window is told to ignore them
private final class FollowRig {
    let screens: [FollowScreen]
    let displayManager: DisplayManager
    let workspaceManager: WorkspaceManager
    let engine: TilingEngine
    let cache = WindowStateCache()
    let focusController: FocusStateController
    let orchestrator: WorkspaceOrchestrator
    var frames: [CGWindowID: CGRect] = [:]
    // windows that take every write and never move, so their layout fails
    var ignoresWrites: Set<CGWindowID> = []
    /// the smallest size a window takes, as an app keeps its minimum
    var floors: [CGWindowID: CGSize] = [:]
    var windows: [CGWindowID: HyprWindow] = [:]
    var focused: HyprWindow?
    var warps: [CGPoint] = []
    var bordered: [CGWindowID] = []
    var announced: [String] = []
    /// every size the engine wrote, in order
    var sizeWrites: [(CGWindowID, CGSize)] = []
    private var clock: TimeInterval = 0

    init() {
        let screens = [FollowScreen(x: 0, name: "Follow 0"), FollowScreen(x: 2400, name: "Follow 1")]
        self.screens = screens
        displayManager = DisplayManager(screenSource: { screens })
        workspaceManager = WorkspaceManager(displayManager: displayManager)
        workspaceManager.initializeMonitors()
        var io: ((@escaping () -> UInt64) -> FrameSizingIO)?
        engine = TilingEngine(displayManager: displayManager,
                              frameSizingIOFactory: { _, generation in io!(generation) })
        let focusBorder = FocusBorder()
        focusController = FocusStateController(focusBorder: focusBorder)
        let revalidation = MinimaRevalidation()
        orchestrator = WorkspaceOrchestrator(
            workspaceManager: workspaceManager,
            tilingEngine: engine,
            accessibility: AccessibilityManager(),
            displayManager: displayManager,
            cursorManager: CursorManager(),
            stateCache: cache,
            focusController: focusController,
            focusBorder: focusBorder,
            dimmingOverlay: DimmingOverlay(),
            suppressions: SuppressionRegistry(),
            revalidation: revalidation)
        revalidation.workspaceFor = { [workspaceManager] in workspaceManager.workspaceFor($0) }
        io = { [unowned self] generation in self.frameIO(generation) }
        orchestrator.currentFocusedWindow = { [unowned self] in self.focused }
        orchestrator.allWindows = { [unowned self] in self.windows.values.sorted { $0.windowID < $1.windowID } }
        orchestrator.tileAllVisibleSpaces = { [unowned self] _ in self.retileVisible() }
        orchestrator.retile = { [unowned self] prepare, completion in
            prepare?()
            self.retileVisible()
            completion?()
        }
        orchestrator.screenUnderCursor = { [unowned self] in self.screens[0] }
        orchestrator.warpCursor = { [unowned self] in self.warps.append($0) }
        orchestrator.updateFocusBorder = { [unowned self] in self.bordered.append($0.windowID) }
        orchestrator.onWillSwitch = { [unowned self] workspace, screen in
            self.announced.append("will:\(workspace)@\(screen.localizedName)")
        }
        orchestrator.onDidSwitch = { [unowned self] workspace, screen in
            self.announced.append("did:\(workspace)@\(screen.localizedName)")
        }
    }

    /// the dispatcher a key press goes through, on this rig's orchestrator
    func dispatcher(config: UserConfig) -> ActionDispatcher {
        let border = FocusBorder()
        let accessibility = AccessibilityManager()
        let cursorManager = CursorManager()
        let floating = FloatingWindowController(
            stateCache: cache, suppressions: SuppressionRegistry(),
            workspaceManager: workspaceManager, tilingEngine: engine,
            displayManager: displayManager, accessibility: accessibility,
            cursorManager: cursorManager, focusController: focusController,
            focusBorder: border, dimmingOverlay: DimmingOverlay())
        return ActionDispatcher(
            stateCache: cache, accessibility: accessibility,
            displayManager: displayManager, cursorManager: cursorManager,
            workspaceManager: workspaceManager, tilingEngine: engine,
            focusController: focusController, focusBorder: border,
            keybindOverlay: KeybindOverlayController(), appLauncher: AppLauncherManager(),
            workspaceOrchestrator: orchestrator, floatingController: floating,
            config: config)
    }

    private func frameIO(_ generation: @escaping () -> UInt64) -> FrameSizingIO {
        FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { [unowned self] id, size, _ in
                sizeWrites.append((id, size))
                let floor = floors[id] ?? .zero
                if !ignoresWrites.contains(id) {
                    frames[id]?.size = CGSize(width: max(size.width, floor.width),
                                              height: max(size.height, floor.height))
                }
                return .success
            },
            writePosition: { [unowned self] id, point, _ in
                if !ignoresWrites.contains(id) { frames[id]?.origin = point }
                return .success
            },
            readPosition: { [unowned self] id, _ in (.success, frames[id]?.origin) },
            readSize: { [unowned self] id, _ in (.success, frames[id]?.size) },
            now: { [unowned self] in clock },
            sleep: { [unowned self] in clock += $0 },
            currentGeneration: generation)
    }

    func rect(_ index: Int) -> CGRect { displayManager.cgRect(for: screens[index]) }

    func visible(on index: Int) -> Int { workspaceManager.workspaceForScreen(screens[index]) }

    /// a workspace anchored to screen `index` that is not showing
    func hidden(on index: Int) -> Int {
        let up = visible(on: index)
        return workspaceManager.workspacesAnchoredTo(screens[index]).first { $0 != up }!
    }

    /// assign a window to `workspace`, standing on screen 0 until a layout
    /// moves it. `window` stands in for the plain fake one.
    @discardableResult
    func add(_ raw: Int, to workspace: Int, floating: Bool = false,
             window: HyprWindow? = nil) -> HyprWindow {
        let pid = pid_t(90000 + raw)
        let made = window ?? HyprWindow(element: AXUIElementCreateApplication(pid),
                                        windowID: CGWindowID(raw), ownerPID: pid)
        frames[made.windowID] = CGRect(x: 20 + (raw % 50) * 30, y: 20, width: 600, height: 400)
        cache.cachedWindows[made.windowID] = made
        windows[made.windowID] = made
        workspaceManager.assignWindow(made.windowID, toWorkspace: workspace)
        if floating {
            cache.floatingWindowIDs.insert(made.windowID)
            made.isFloating = true
        }
        return made
    }

    /// lay a visible workspace out the way a retile would
    func tile(_ workspace: Int) {
        let screen = workspaceManager.homeScreenForWorkspace(workspace)!
        let list = assigned(workspace)
        let result = engine.tileWindows(list, onWorkspace: workspace, screen: screen)
        precondition(result.published, "fixture workspace \(workspace) did not tile")
    }

    func assigned(_ workspace: Int) -> [HyprWindow] {
        workspaceManager.windowIDs(onWorkspace: workspace).sorted().compactMap { windows[$0] }
            .filter { !cache.floatingWindowIDs.contains($0.windowID) }
    }

    func treeIDs(_ workspace: Int) -> Set<CGWindowID> {
        screens.reduce(into: Set<CGWindowID>()) { ids, screen in
            ids.formUnion(engine.existingTree(forWorkspace: workspace, screen: screen)?
                .allWindows.map(\.windowID) ?? [])
        }
    }

    /// what the app's retile does for every screen
    func retileVisible() {
        for screen in screens {
            let ws = workspaceManager.workspaceForScreen(screen)
            engine.tileWindows(assigned(ws), onWorkspace: ws, screen: screen)
        }
    }
}

private func center(_ rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.midY) }

final class WorkspaceFollowTests: XCTestCase {

    private var rig: FollowRig!

    override func setUp() {
        rig = FollowRig()
    }

    /// a tiled window on screen 0 beside a sibling, whose live frame stays
    /// on screen 0 whatever the layout does; and a tenant on screen 1
    private func seedVisibleMove() -> (mover: StuckWindow, tenant: HyprWindow, destination: Int) {
        let source = rig.visible(on: 0)
        let destination = rig.visible(on: 1)
        let live = CGRect(x: 100, y: 100, width: 600, height: 400)
        let mover = StuckWindow(id: 11, live: live)
        rig.add(11, to: source, window: mover)
        rig.add(12, to: source)
        rig.tile(source)
        let tenant = rig.add(21, to: destination)
        rig.tile(destination)
        rig.focused = mover
        XCTAssertTrue(rig.rect(0).contains(center(live)), "the live frame reads the source screen")
        return (mover, tenant, destination)
    }

    func testAMoveToAVisibleWorkspaceWarpsToTheDestinationSlot() throws {
        let (mover, tenant, destination) = seedVisibleMove()

        rig.orchestrator.moveToWorkspace(destination)

        XCTAssertEqual(rig.workspaceManager.workspaceFor(mover.windowID), destination)
        XCTAssertEqual(rig.treeIDs(destination), [mover.windowID, tenant.windowID])
        let slot = try XCTUnwrap(rig.engine.intendedRect(
            for: mover.windowID, onWorkspace: destination, screen: rig.screens[1]))
        XCTAssertEqual(rig.warps, [center(slot)], "the slot, not the stale live frame")
        XCTAssertTrue(rig.rect(1).contains(rig.warps[0]))
        XCTAssertEqual(rig.focusController.lastFocusedID, mover.windowID)
        XCTAssertEqual(rig.bordered, [mover.windowID])
    }

    func testAMoveWhoseFirstLayoutFailsStillWarpsOntoTheDestinationScreen() {
        let (mover, tenant, destination) = seedVisibleMove()
        rig.ignoresWrites = [mover.windowID]

        rig.orchestrator.moveToWorkspace(destination)

        XCTAssertEqual(rig.workspaceManager.workspaceFor(mover.windowID), destination,
                       "the move stands; recovery owns the layout from here")
        XCTAssertEqual(rig.treeIDs(destination), [tenant.windowID], "no slot to aim at")
        XCTAssertEqual(rig.warps, [center(rig.rect(1))], "the middle of the destination screen")
        XCTAssertEqual(rig.focusController.lastFocusedID, mover.windowID,
                       "ensureFocus keeps the moved window once the cursor is on its screen")
        XCTAssertEqual(rig.bordered, [mover.windowID])
    }

    func testACarriedFloaterWarpsToWhereItWasPut() {
        let source = rig.visible(on: 0)
        let destination = rig.visible(on: 1)
        let live = CGRect(x: 600, y: 300, width: 800, height: 500)
        let mover = StuckWindow(id: 11, live: live)
        rig.add(11, to: source, floating: true, window: mover)
        rig.focused = mover

        rig.orchestrator.moveToWorkspace(destination)

        // carried with its relative position: same spot, one screen over,
        // so its middle is (3400, 550). the live frame never moved.
        XCTAssertEqual(rig.workspaceManager.workspaceFor(mover.windowID), destination)
        XCTAssertEqual(rig.warps.count, 1)
        XCTAssertEqual(rig.warps.first?.x ?? 0, 3400, accuracy: 0.01)
        XCTAssertEqual(rig.warps.first?.y ?? 0, 550, accuracy: 0.01)
        XCTAssertEqual(rig.focusController.lastFocusedID, mover.windowID)
    }

    // MARK: - move and follow

    /// a tiled window on screen 0 beside a sibling, both laid out
    private func seedSource() -> (mover: HyprWindow, sibling: HyprWindow, source: Int) {
        let source = rig.visible(on: 0)
        let mover = rig.add(11, to: source)
        let sibling = rig.add(12, to: source)
        rig.tile(source)
        rig.focused = mover
        return (mover, sibling, source)
    }

    func testASilentMoveToAHiddenWorkspaceStaysOnTheSource() {
        let (mover, sibling, source) = seedSource()
        let destination = rig.hidden(on: 0)

        rig.orchestrator.moveToWorkspace(destination)

        XCTAssertEqual(rig.workspaceManager.workspaceFor(mover.windowID), destination)
        XCTAssertEqual(rig.visible(on: 0), source)
        XCTAssertTrue(rig.announced.isEmpty)
        XCTAssertEqual(rig.focusController.lastFocusedID, sibling.windowID)
        XCTAssertEqual(rig.bordered, [sibling.windowID])
        XCTAssertTrue(rig.warps.isEmpty)
    }

    func testFollowToAHiddenWorkspaceOnTheSameScreenSwitchesWithTheWindowFocused() throws {
        let (mover, sibling, source) = seedSource()
        let destination = rig.hidden(on: 0)
        let siblingFrame = rig.frames[sibling.windowID]

        rig.orchestrator.moveToWorkspace(destination, follow: true)

        XCTAssertEqual(rig.workspaceManager.workspaceFor(mover.windowID), destination)
        XCTAssertEqual(rig.visible(on: 0), destination)
        XCTAssertEqual(rig.announced, ["will:\(destination)@Follow 0", "did:\(destination)@Follow 0"])
        XCTAssertEqual(rig.treeIDs(destination), [mover.windowID])
        XCTAssertEqual(rig.treeIDs(source), [sibling.windowID])
        XCTAssertEqual(rig.focusController.lastFocusedID, mover.windowID)
        XCTAssertEqual(rig.bordered, [mover.windowID], "focus never goes back to the source")
        XCTAssertEqual(rig.frames[sibling.windowID], siblingFrame,
                       "the source is hidden as it stood, not laid out again first")
        let slot = try XCTUnwrap(rig.engine.intendedRect(
            for: mover.windowID, onWorkspace: destination, screen: rig.screens[0]))
        XCTAssertEqual(rig.warps, [center(slot)])
    }

    func testFollowToAHiddenWorkspaceOnTheOtherScreenLeavesTheSourceShowing() throws {
        let (mover, sibling, source) = seedSource()
        let destination = rig.hidden(on: 1)
        let siblingWidth = try XCTUnwrap(rig.frames[sibling.windowID]?.width)

        rig.orchestrator.moveToWorkspace(destination, follow: true)

        XCTAssertEqual(rig.visible(on: 1), destination)
        XCTAssertEqual(rig.visible(on: 0), source, "the source monitor keeps its workspace")
        XCTAssertEqual(rig.announced, ["will:\(destination)@Follow 1", "did:\(destination)@Follow 1"])
        XCTAssertEqual(rig.treeIDs(destination), [mover.windowID])
        let moverFrame = try XCTUnwrap(rig.frames[mover.windowID])
        XCTAssertTrue(rig.rect(1).contains(center(moverFrame)), "laid out on the destination screen")
        XCTAssertEqual(rig.treeIDs(source), [sibling.windowID])
        XCTAssertGreaterThan(try XCTUnwrap(rig.frames[sibling.windowID]?.width), siblingWidth,
                             "the sibling fills the gap in the same pass")
        XCTAssertEqual(rig.focusController.lastFocusedID, mover.windowID)
        XCTAssertEqual(rig.bordered, [mover.windowID])
        let slot = try XCTUnwrap(rig.engine.intendedRect(
            for: mover.windowID, onWorkspace: destination, screen: rig.screens[1]))
        XCTAssertEqual(rig.warps, [center(slot)])
    }

    /// the hidden destination was laid out side by side before 21 and 22
    /// learned floors that only fit stacked. the follow's reveal judges the
    /// tenants before it writes: stacked, and never side by side
    func testFollowOntoAHiddenSideBySideTreeThatOnlyFitsStackedStacksIt() throws {
        let (mover, _, _) = seedSource()
        let destination = rig.hidden(on: 1)
        let tenants = [rig.add(21, to: destination), rig.add(22, to: destination)]
        _ = rig.engine.seedTree(tenants, onWorkspace: destination, screen: rig.screens[1])
        XCTAssertEqual(rig.engine.existingTree(forWorkspace: destination, screen: rig.screens[1])?
            .root.splitOverride ?? .horizontal, .horizontal, "precondition: side by side")
        // parked, as a hidden workspace's windows are
        rig.frames[21] = CGRect(x: 4795, y: 1595, width: 1192, height: 1584)
        rig.frames[22] = CGRect(x: 4796, y: 1596, width: 1192, height: 1584)
        for (tenant, width) in zip(tenants, [CGFloat(1300), 1150]) {
            tenant.observedMinSize = CGSize(width: width, height: 0)
            tenant.minSizeProvenance = .observed
        }
        rig.engine.primeMinimumSizes(tenants)
        rig.sizeWrites = []

        rig.orchestrator.moveToWorkspace(destination, follow: true)

        XCTAssertEqual(rig.visible(on: 1), destination)
        XCTAssertEqual(rig.treeIDs(destination), [21, 22, mover.windowID])
        XCTAssertEqual(rig.engine.existingTree(forWorkspace: destination, screen: rig.screens[1])?
            .root.splitOverride, .vertical, "stacked")
        for (id, floor) in [(CGWindowID(21), CGFloat(1300)), (22, 1150)] {
            let widths = rig.sizeWrites.filter { $0.0 == id }.map(\.1.width)
            XCTAssertFalse(widths.isEmpty, "\(id) was revealed")
            XCTAssertTrue(widths.allSatisfy { $0 >= floor - 5 }, "\(id) was never written side by side: \(widths)")
        }
    }

    func testFollowWhoseFirstLayoutFailsStillLandsTheCursorOnTheDestination() {
        let source = rig.visible(on: 0)
        let mover = StuckWindow(id: 11, live: CGRect(x: 100, y: 100, width: 600, height: 400))
        rig.add(11, to: source, window: mover)
        rig.add(12, to: source)
        rig.tile(source)
        rig.focused = mover
        rig.ignoresWrites = [mover.windowID]
        let destination = rig.hidden(on: 1)

        rig.orchestrator.moveToWorkspace(destination, follow: true)

        XCTAssertEqual(rig.visible(on: 1), destination)
        XCTAssertEqual(rig.workspaceManager.workspaceFor(mover.windowID), destination)
        XCTAssertTrue(rig.treeIDs(destination).isEmpty, "no slot to aim at")
        XCTAssertEqual(rig.warps, [center(rig.rect(1))], "not the live frame on screen 0")
        XCTAssertEqual(rig.focusController.lastFocusedID, mover.windowID)
    }

    func testFollowToAWorkspaceShowingOnTheOtherScreenFocusesItWithoutASwitch() {
        let (mover, _, source) = seedSource()
        let destination = rig.visible(on: 1)
        let tenant = rig.add(21, to: destination)
        rig.tile(destination)

        rig.orchestrator.moveToWorkspace(destination, follow: true)

        XCTAssertEqual(rig.workspaceManager.workspaceFor(mover.windowID), destination)
        XCTAssertEqual(rig.visible(on: 0), source)
        XCTAssertEqual(rig.visible(on: 1), destination)
        XCTAssertTrue(rig.announced.isEmpty, "already showing, as with the silent move")
        XCTAssertEqual(rig.treeIDs(destination), [mover.windowID, tenant.windowID])
        XCTAssertEqual(rig.focusController.lastFocusedID, mover.windowID)
        XCTAssertEqual(rig.bordered, [mover.windowID])
        XCTAssertEqual(rig.warps.count, 1)
        XCTAssertTrue(rig.rect(1).contains(rig.warps.first ?? .zero))
    }

    func testARefusedFollowDoesNotSwitch() {
        let (mover, _, source) = seedSource()
        let destination = rig.hidden(on: 0)
        // one tile per workspace, and the destination already holds one
        rig.engine.maxSplitsPerMonitor = ["Follow 0": 0]
        rig.add(31, to: destination)

        rig.orchestrator.moveToWorkspace(destination, follow: true)

        XCTAssertEqual(rig.workspaceManager.workspaceFor(mover.windowID), source)
        XCTAssertEqual(rig.visible(on: 0), source)
        XCTAssertTrue(rig.announced.isEmpty)
        XCTAssertTrue(rig.bordered.isEmpty)
        XCTAssertTrue(rig.warps.isEmpty)
        XCTAssertEqual(rig.focusController.lastFocusedID, 0)
    }

    // 0 is the scratchpad's internal id and 11 does not exist. a hand edit
    // can still put either in a keybind; neither moves or switches anything.
    func testAMoveToANumberOutsideOneToTenDoesNothing() {
        let (mover, sibling, source) = seedSource()

        for number in [0, 11] {
            rig.orchestrator.moveToWorkspace(number, follow: true)
            rig.orchestrator.moveToWorkspace(number)
        }

        XCTAssertEqual(rig.workspaceManager.workspaceFor(mover.windowID), source)
        XCTAssertEqual(rig.treeIDs(source), [mover.windowID, sibling.windowID])
        XCTAssertEqual(rig.visible(on: 0), source)
        XCTAssertTrue(rig.announced.isEmpty)
        XCTAssertTrue(rig.warps.isEmpty)
        XCTAssertTrue(rig.bordered.isEmpty)
    }

    func testAFloatingWindowFollowsAndStaysFloating() {
        let source = rig.visible(on: 0)
        let mover = rig.add(11, to: source, floating: true)
        rig.add(12, to: source)
        rig.tile(source)
        rig.focused = mover
        let destination = rig.hidden(on: 0)

        rig.orchestrator.moveToWorkspace(destination, follow: true)

        XCTAssertEqual(rig.workspaceManager.workspaceFor(mover.windowID), destination)
        XCTAssertEqual(rig.visible(on: 0), destination)
        XCTAssertTrue(rig.cache.floatingWindowIDs.contains(mover.windowID))
        XCTAssertTrue(rig.treeIDs(destination).isEmpty, "a floater joins no tree")
        XCTAssertEqual(rig.focusController.lastFocusedID, mover.windowID)
        XCTAssertEqual(rig.bordered, [mover.windowID])
    }

    func testAQuickLookPreviewFollowsToTheOtherScreenAsAFloater() {
        let source = rig.visible(on: 0)
        let preview = StuckWindow(id: 11, live: CGRect(x: 600, y: 300, width: 800, height: 500))
        preview.isQuickLookPanel = true
        rig.add(11, to: source, floating: true, window: preview)
        rig.focused = preview
        let destination = rig.hidden(on: 1)

        rig.orchestrator.moveToWorkspace(destination, follow: true)

        XCTAssertEqual(rig.workspaceManager.workspaceFor(preview.windowID), destination)
        XCTAssertEqual(rig.visible(on: 1), destination)
        XCTAssertTrue(rig.cache.floatingWindowIDs.contains(preview.windowID))
        XCTAssertTrue(rig.treeIDs(destination).isEmpty)
        XCTAssertEqual(rig.focusController.lastFocusedID, preview.windowID)
        // carried to the same spot one screen over, middle (3400, 550), while
        // the live frame still reads screen 0
        XCTAssertEqual(rig.warps.count, 1)
        XCTAssertEqual(rig.warps.first?.x ?? 0, 3400, accuracy: 0.01)
        XCTAssertEqual(rig.warps.first?.y ?? 0, 550, accuracy: 0.01)
    }

    // MARK: - the setting

    /// a config in the test home, put back after `body`
    private func withConfig(_ body: (UserConfig) throws -> Void) throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["HYPRMAC_HEADLESS_TESTS"] == "1",
              let home = environment["CFFIXED_USER_HOME"],
              ConfigStore.configPath.standardizedFileURL.path
                .hasPrefix(URL(fileURLWithPath: home).standardizedFileURL.path + "/") else {
            throw XCTSkip("UserConfig mutation tests require the isolated test home")
        }
        let paths = [ConfigStore.configPath, ConfigStore.monitorConfigPath]
        let before = paths.map { try? Data(contentsOf: $0) }
        paths.forEach { try? FileManager.default.removeItem(at: $0) }
        defer {
            for (path, data) in zip(paths, before) {
                try? FileManager.default.removeItem(at: path)
                try? data?.write(to: path)
            }
        }
        try body(UserConfig())
    }

    func testByDefaultASentWindowTakesTheUserAlong() throws {
        try withConfig { config in
            let (mover, sibling, source) = seedSource()
            let destination = rig.hidden(on: 0)

            rig.dispatcher(config: config).dispatch(.moveToWorkspace(destination))

            XCTAssertEqual(rig.workspaceManager.workspaceFor(mover.windowID), destination)
            XCTAssertEqual(rig.workspaceManager.workspaceFor(sibling.windowID), source)
            XCTAssertEqual(rig.visible(on: 0), destination)
            XCTAssertEqual(rig.focusController.lastFocusedID, mover.windowID)
            XCTAssertEqual(rig.bordered, [mover.windowID])
        }
    }

    func testWithTheSettingOffASentWindowLeavesTheUserInPlace() throws {
        try withConfig { config in
            config.followWindowToWorkspace = false
            let (mover, sibling, source) = seedSource()
            let destination = rig.hidden(on: 0)
            let dispatcher = rig.dispatcher(config: config)

            dispatcher.dispatch(.moveToWorkspace(destination))

            XCTAssertEqual(rig.workspaceManager.workspaceFor(mover.windowID), destination)
            XCTAssertEqual(rig.visible(on: 0), source)
            XCTAssertTrue(rig.announced.isEmpty)
            XCTAssertEqual(rig.focusController.lastFocusedID, sibling.windowID)
            XCTAssertEqual(rig.bordered, [sibling.windowID])
            XCTAssertTrue(rig.warps.isEmpty)

            // the follow key still follows
            rig.focused = sibling
            dispatcher.dispatch(.moveToWorkspaceAndFollow(destination))
            XCTAssertEqual(rig.visible(on: 0), destination)
            XCTAssertEqual(rig.focusController.lastFocusedID, sibling.windowID)
        }
    }

    // on for a config from before the setting; a choice survives a relaunch
    // and a reload
    func testTheSettingIsOnUntilTurnedOffAndIsKept() throws {
        try withConfig { config in
            XCTAssertTrue(config.followWindowToWorkspace)
            config.gapSize = 12
            var object = try XCTUnwrap(JSONSerialization.jsonObject(
                with: Data(contentsOf: ConfigStore.configPath)) as? [String: Any])
            object.removeValue(forKey: "followWindowToWorkspace")
            try JSONSerialization.data(withJSONObject: object).write(to: ConfigStore.configPath)
            XCTAssertTrue(UserConfig().followWindowToWorkspace)

            config.followWindowToWorkspace = false
            let relaunched = UserConfig()
            XCTAssertFalse(relaunched.followWindowToWorkspace)
            relaunched.followWindowToWorkspace = true
            config.reloadFromDisk()
            XCTAssertTrue(config.followWindowToWorkspace)
        }
    }

    func testMoveAndFollowIsHandledLikeAMove() {
        let action = Action.moveToWorkspaceAndFollow(3)
        XCTAssertEqual(ActionDispatcher.discriminator(for: action), "moveToWorkspaceAndFollow")
        XCTAssertEqual(KeybindCategory.from(action), .workspaces)
        XCTAssertTrue(ActionPolicy.isDroppedMidDisplayTransition(action))
        XCTAssertTrue(ActionPolicy.cancelsPendingRecovery(action))
    }
}

// the follow point asks for the live frame, an AX read of the app the switch
// just fronted, only when the slot and the placed frame both miss the screen
final class FollowPointCandidateTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 2400, height: 1600)
    private let slot = CGRect(x: 100, y: 100, width: 1000, height: 800)
    private let offScreen = CGRect(x: 3000, y: 100, width: 1000, height: 800)

    private func pick(slot: CGRect?, placed: CGRect?, live: CGRect?, reads: inout [String]) -> (CGPoint, String) {
        var log: [String] = []
        let result = WorkspaceOrchestrator.followPoint(in: screen, candidates: [
            ("slot", { log.append("slot"); return slot }),
            ("placed frame", { log.append("placed frame"); return placed }),
            ("live frame", { log.append("live frame"); return live }),
        ])
        reads = log
        return result
    }

    func testASlotOnTheScreenNeverReadsTheLiveFrame() {
        var reads: [String] = []
        let (point, source) = pick(slot: slot, placed: nil, live: offScreen, reads: &reads)
        XCTAssertEqual(point, CGPoint(x: slot.midX, y: slot.midY))
        XCTAssertEqual(source, "slot")
        XCTAssertEqual(reads, ["slot"])
    }

    func testThePlacedFrameWinsOverTheLiveFrame() {
        var reads: [String] = []
        let placed = CGRect(x: 1200, y: 200, width: 400, height: 300)
        let (point, source) = pick(slot: nil, placed: placed, live: slot, reads: &reads)
        XCTAssertEqual(point, CGPoint(x: placed.midX, y: placed.midY))
        XCTAssertEqual(source, "placed frame")
        XCTAssertEqual(reads, ["slot", "placed frame"])
    }

    func testTheLiveFrameIsReadWhenTheOthersMiss() {
        var reads: [String] = []
        let (point, source) = pick(slot: offScreen, placed: nil, live: slot, reads: &reads)
        XCTAssertEqual(point, CGPoint(x: slot.midX, y: slot.midY))
        XCTAssertEqual(source, "live frame")
        XCTAssertEqual(reads, ["slot", "placed frame", "live frame"])
    }

    func testNothingOnTheScreenGoesToItsMiddle() {
        var reads: [String] = []
        let (point, source) = pick(slot: offScreen, placed: offScreen, live: nil, reads: &reads)
        XCTAssertEqual(point, CGPoint(x: screen.midX, y: screen.midY))
        XCTAssertEqual(source, "screen middle")
        XCTAssertEqual(reads.count, 3)
    }
}
