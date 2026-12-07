import Cocoa
import XCTest
@testable import HyprMac

// today's answers at the sites that special-case the scratchpad's
// pseudo-workspace. written before the move to ScratchpadID and kept
// unchanged through it, so they prove the move changed nothing.

private final class InvariantScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 0, y: 0, width: 2400, height: 1600) }
    override var visibleFrame: NSRect { frame }
    override var localizedName: String { "Golden" }
}

private final class InvariantWindow: HyprWindow {
    var storedFrame: CGRect
    init(id: CGWindowID, frame: CGRect = CGRect(x: 100, y: 100, width: 800, height: 600)) {
        storedFrame = frame
        let pid = pid_t(97000 + Int(id))
        super.init(element: AXUIElementCreateApplication(pid), windowID: id, ownerPID: pid)
    }
    override var frame: CGRect? { storedFrame }
    override func readPosition() -> (AXError, CGPoint?) { (.success, storedFrame.origin) }
    override func readSize() -> (AXError, CGSize?) { (.success, storedFrame.size) }
}

final class ScratchpadInvariantTests: XCTestCase {
    private let main = ScratchpadID.main.workspace
    private var screen: InvariantScreen!
    private var display: DisplayManager!
    private var workspaces: WorkspaceManager!
    private var cache: WindowStateCache!
    private var engine: TilingEngine!
    private var scratchpad: ScratchpadController!

    override func setUp() {
        super.setUp()
        let screen = InvariantScreen()
        self.screen = screen
        display = DisplayManager(screenSource: { [screen] })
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
    }

    /// the layer's visibility flag, the one thing these tests set by hand
    private func setLayerUp(_ up: Bool) {
        workspaces.visibleScratchpad = up ? .main : nil
    }

    // MARK: - WorkspaceManager

    func testTheScratchpadIsVisibleOnlyWhileTheLayerIsUp() {
        workspaces.assignWindow(1, toWorkspace: main)
        XCTAssertFalse(workspaces.isWorkspaceVisible(main))
        XCTAssertFalse(workspaces.isWindowVisible(1))

        setLayerUp(true)
        XCTAssertTrue(workspaces.isWorkspaceVisible(main))
        XCTAssertTrue(workspaces.isWindowVisible(1))
        XCTAssertTrue(scratchpad.isVisible)

        setLayerUp(false)
        XCTAssertFalse(workspaces.isWorkspaceVisible(main))
        XCTAssertFalse(workspaces.isWindowVisible(1))
        XCTAssertFalse(scratchpad.isVisible)
    }

    func testTheLayerFlagDoesNotShowAnyOtherNumber() {
        setLayerUp(true)
        let shown = Set(workspaces.monitorWorkspace.values)
        for ws in [-1, 11, 100, 101] {
            XCTAssertFalse(workspaces.isWorkspaceVisible(ws), "ws\(ws)")
        }
        for ws in Constants.workspaceRange {
            XCTAssertEqual(workspaces.isWorkspaceVisible(ws), shown.contains(ws), "ws\(ws)")
        }
    }

    // MARK: - TilingEngine

    func testADisplayChangeLeavesTheScratchpadTreeAlone() {
        engine.seedTree([makeWindow(id: 1), makeWindow(id: 2)], onWorkspace: main, screen: screen)
        engine.seedTree([makeWindow(id: 3)], onWorkspace: 1, screen: screen)

        engine.handleDisplayChange(currentScreens: [], homeScreenForWorkspace: { _ in nil })

        XCTAssertEqual(Set(engine.windowIDs(inTreeForWorkspace: main, screen: screen)), [1, 2])
        XCTAssertNil(engine.existingTree(forWorkspace: 1, screen: screen), "a regular orphan is still pruned")
    }

    // MARK: - WorkspaceOrchestrator

    func testMovingAScratchpadWindowToTheNextEmptyWorkspaceIsRefused() {
        let mover = InvariantWindow(id: 4401)
        workspaces.assignWindow(mover.windowID, toWorkspace: main)
        cache.cachedWindows[mover.windowID] = mover
        setLayerUp(true)
        let shownBefore = workspaces.workspaceForScreen(screen)
        let border = FocusBorder()
        let orchestrator = WorkspaceOrchestrator(
            workspaceManager: workspaces, tilingEngine: engine,
            accessibility: AccessibilityManager(), displayManager: display,
            cursorManager: CursorManager(), stateCache: cache,
            focusController: FocusStateController(focusBorder: border), focusBorder: border,
            dimmingOverlay: DimmingOverlay(), suppressions: SuppressionRegistry(),
            revalidation: MinimaRevalidation())
        orchestrator.actualFocusedWindow = { mover }
        // the membership closure answers no, so the workspace number alone refuses it
        orchestrator.isScratchpadWindow = { _ in false }
        var transferred = false
        orchestrator.focusTransferredWindow = { _ in transferred = true }

        orchestrator.moveToNextEmptyWorkspace()

        XCTAssertEqual(workspaces.workspaceFor(mover.windowID), main)
        XCTAssertEqual(workspaces.workspaceForScreen(screen), shownBefore)
        XCTAssertFalse(transferred)
    }

    // MARK: - ScratchpadController

    func testAdoptingATiledMemberAgainLeavesItTiled() {
        let window = InvariantWindow(id: 5)
        workspaces.assignWindow(window.windowID, toWorkspace: main)
        engine.seedTree([window], onWorkspace: main, screen: screen)
        scratchpad.tileNewMembers = false

        scratchpad.adoptPinned(window, into: .main, summon: false)

        XCTAssertEqual(workspaces.workspaceFor(window.windowID), main)
        XCTAssertFalse(cache.floatingWindowIDs.contains(window.windowID), "still a tiled member")
        XCTAssertEqual(engine.windowIDs(inTreeForWorkspace: main, screen: screen), [window.windowID],
                       "still in the layer's tree")
        XCTAssertNil(workspaces.savedFloatingFrame(for: window.windowID), "no frame saved for it")
    }

    func testMembersAreTheWindowsOnTheScratchpad() {
        workspaces.assignWindow(1, toWorkspace: main)
        workspaces.assignWindow(2, toWorkspace: main)
        workspaces.assignWindow(3, toWorkspace: 1)
        XCTAssertEqual(scratchpad.members(of: .main), [1, 2])
        XCTAssertTrue(scratchpad.contains(1))
        XCTAssertFalse(scratchpad.contains(3))
        XCTAssertFalse(scratchpad.contains(4), "an untracked window is not a member")
    }

    // MARK: - state.json

    func testTheStatusSnapshotOfADeskWithTwoParkedMembers() throws {
        let tile = InvariantWindow(id: 10)
        let notes = InvariantWindow(id: 90), stickies = InvariantWindow(id: 91)
        let shown = workspaces.workspaceForScreen(screen)
        workspaces.assignWindow(tile.windowID, toWorkspace: shown)
        workspaces.assignWindow(notes.windowID, toWorkspace: main)
        workspaces.assignWindow(stickies.windowID, toWorkspace: main)
        for w in [tile, notes, stickies] { cache.cachedWindows[w.windowID] = w }
        cache.floatingWindowIDs = [91]

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("scratchpad-golden-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ConfigStore(localConfigURL: dir.appendingPathComponent("config.json"),
                                monitorConfigURL: dir.appendingPathComponent("monitor-config.json"),
                                iCloudRootURL: dir.appendingPathComponent("icloud"))
        let border = FocusBorder()
        let presenter = WorkspaceStatusPresenter(
            config: UserConfig(store: store, iCloudSyncEnabled: false),
            accessibility: AccessibilityManager(), displayManager: display,
            workspaceManager: workspaces, tilingEngine: engine, stateCache: cache,
            scratchpad: scratchpad, focusController: FocusStateController(focusBorder: border))

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let json = try XCTUnwrap(String(data: encoder.encode(presenter.statusSnapshot()), encoding: .utf8))
        XCTAssertEqual(json, Self.golden)
    }

    private static let golden = #"{"focusedMonitor":"Golden","focusedWorkspace":1,"monitors":[{"focused":true,"name":"Golden","visibleWorkspace":1}],"scratchpad":[{"app":"Unknown app","id":90},{"app":"Unknown app","id":91}],"scratchpadVisible":false,"version":1,"workspaces":[{"id":1,"monitor":"Golden","visible":true,"windows":[{"app":"Unknown app","floating":false,"focused":false,"id":10}]},{"id":2,"monitor":"Golden","visible":false,"windows":[]},{"id":3,"monitor":"Golden","visible":false,"windows":[]},{"id":4,"monitor":"Golden","visible":false,"windows":[]},{"id":5,"monitor":"Golden","visible":false,"windows":[]},{"id":6,"monitor":"Golden","visible":false,"windows":[]},{"id":7,"monitor":"Golden","visible":false,"windows":[]},{"id":8,"monitor":"Golden","visible":false,"windows":[]},{"id":9,"monitor":"Golden","visible":false,"windows":[]},{"id":10,"monitor":"Golden","visible":false,"windows":[]}]}"#

    // MARK: - twins: a custom scratchpad gets the same answer as main

    private let custom = ScratchpadID.firstCustom

    func testOnlyTheScratchpadThatIsUpIsVisible() {
        workspaces.assignWindow(1, toWorkspace: main)
        workspaces.assignWindow(2, toWorkspace: custom)
        workspaces.visibleScratchpad = ScratchpadID(workspace: custom)
        XCTAssertTrue(workspaces.isWorkspaceVisible(custom))
        XCTAssertTrue(workspaces.isWindowVisible(2))
        XCTAssertFalse(workspaces.isWorkspaceVisible(main))
        XCTAssertFalse(workspaces.isWindowVisible(1))
        XCTAssertTrue(scratchpad.isVisible)

        setLayerUp(true)
        XCTAssertFalse(workspaces.isWorkspaceVisible(custom))
        XCTAssertFalse(workspaces.isWindowVisible(2))
    }

    func testADisplayChangeLeavesACustomScratchpadTreeAlone() {
        engine.seedTree([makeWindow(id: 1), makeWindow(id: 2)], onWorkspace: custom, screen: screen)

        engine.handleDisplayChange(currentScreens: [], homeScreenForWorkspace: { _ in nil })

        XCTAssertEqual(Set(engine.windowIDs(inTreeForWorkspace: custom, screen: screen)), [1, 2])
    }

    func testTheStaleMemberSweepSkipsEveryScratchpadTree() {
        engine.seedTree([makeWindow(id: 1)], onWorkspace: main, screen: screen)
        engine.seedTree([makeWindow(id: 2)], onWorkspace: custom, screen: screen)
        let assigned: [CGWindowID: Int] = [1: 3, 2: 4]

        XCTAssertTrue(engine.dropMisassignedMembers(workspaceFor: { assigned[$0] }).isEmpty)
        XCTAssertEqual(engine.windowIDs(inTreeForWorkspace: main, screen: screen), [1])
        XCTAssertEqual(engine.windowIDs(inTreeForWorkspace: custom, screen: screen), [2])
    }

    func testMovingACustomScratchpadWindowToTheNextEmptyWorkspaceIsRefused() {
        let mover = InvariantWindow(id: 4402)
        workspaces.assignWindow(mover.windowID, toWorkspace: custom)
        cache.cachedWindows[mover.windowID] = mover
        workspaces.visibleScratchpad = ScratchpadID(workspace: custom)
        let shownBefore = workspaces.workspaceForScreen(screen)
        let border = FocusBorder()
        let orchestrator = WorkspaceOrchestrator(
            workspaceManager: workspaces, tilingEngine: engine,
            accessibility: AccessibilityManager(), displayManager: display,
            cursorManager: CursorManager(), stateCache: cache,
            focusController: FocusStateController(focusBorder: border), focusBorder: border,
            dimmingOverlay: DimmingOverlay(), suppressions: SuppressionRegistry(),
            revalidation: MinimaRevalidation())
        orchestrator.actualFocusedWindow = { mover }
        orchestrator.isScratchpadWindow = { _ in false }

        orchestrator.moveToNextEmptyWorkspace()

        XCTAssertEqual(workspaces.workspaceFor(mover.windowID), custom)
        XCTAssertEqual(workspaces.workspaceForScreen(screen), shownBefore)
    }
}
