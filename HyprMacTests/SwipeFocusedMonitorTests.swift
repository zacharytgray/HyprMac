import XCTest
import Cocoa
@testable import HyprMac

// the trackpad swipe passes the focused display to the workspace cycle; the
// keybind leaves it nil and keeps the display under the cursor

final class SwipeFocusedMonitorTests: XCTestCase {
    private let left = SwipeLeftScreen()
    private let right = SwipeRightScreen()
    private var workspaces: WorkspaceManager!
    private var dispatcher: ActionDispatcher!
    private var configDir: URL!

    override func setUp() {
        let left = self.left, right = self.right
        let display = DisplayManager(screenSource: { [left, right] })
        workspaces = WorkspaceManager(displayManager: display)
        workspaces.initializeMonitors()
        let engine = TilingEngine(displayManager: display, frameSizingIOFactory: acceptingFrameSizingIOFactory())
        configDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwipeFocusedMonitor-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        let store = ConfigStore(localConfigURL: configDir.appendingPathComponent("config.json"),
                                monitorConfigURL: configDir.appendingPathComponent("monitor-config.json"),
                                iCloudRootURL: configDir.appendingPathComponent("cloud", isDirectory: true))
        let config = UserConfig(store: store, iCloudSyncEnabled: false)
        let cache = WindowStateCache()
        let suppressions = SuppressionRegistry()
        let border = FocusBorder()
        let focus = FocusStateController(focusBorder: border)
        let dimming = DimmingOverlay()
        let accessibility = AccessibilityManager()
        let cursor = CursorManager()
        let orchestrator = WorkspaceOrchestrator(
            workspaceManager: workspaces, tilingEngine: engine,
            accessibility: accessibility, displayManager: display,
            cursorManager: cursor, stateCache: cache,
            focusController: focus, focusBorder: border,
            dimmingOverlay: dimming, suppressions: suppressions,
            revalidation: MinimaRevalidation())
        orchestrator.screenUnderCursor = { left }
        let floating = FloatingWindowController(
            stateCache: cache, suppressions: suppressions,
            workspaceManager: workspaces, tilingEngine: engine,
            displayManager: display, accessibility: accessibility,
            cursorManager: cursor, focusController: focus,
            focusBorder: border, dimmingOverlay: dimming)
        dispatcher = ActionDispatcher(
            stateCache: cache, accessibility: accessibility,
            displayManager: display, cursorManager: cursor,
            workspaceManager: workspaces, tilingEngine: engine,
            focusController: focus, focusBorder: border,
            keybindOverlay: KeybindOverlayController(), appLauncher: AppLauncherManager(),
            workspaceOrchestrator: orchestrator, floatingController: floating,
            config: config)
        // the pointer is on the left display
        dispatcher.screenUnderCursor = { left }
        dispatcher.isMenuTracking = { true }
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: configDir)
    }

    /// a window on another workspace homed on `screen`; returns that workspace
    private func occupyAnother(on screen: NSScreen, id: CGWindowID) throws -> Int {
        let current = workspaces.workspaceForScreen(screen)
        let other = try XCTUnwrap(workspaces.workspacesAnchoredTo(screen).first { $0 != current })
        workspaces.assignWindow(id, toWorkspace: other)
        return other
    }

    func testTheSwipeCyclesTheFocusedDisplayNotTheCursorOne() throws {
        let leftBefore = workspaces.workspaceForScreen(left)
        let rightTarget = try occupyAnother(on: right, id: 9301)
        _ = try occupyAnother(on: left, id: 9302)

        dispatcher.dispatch(.cycleWorkspace(1), cycleScreen: right)

        XCTAssertEqual(workspaces.workspaceForScreen(right), rightTarget)
        XCTAssertEqual(workspaces.workspaceForScreen(left), leftBefore, "the cursor's display stays put")
    }

    func testTheKeybindStillCyclesTheCursorDisplay() throws {
        let rightBefore = workspaces.workspaceForScreen(right)
        let leftTarget = try occupyAnother(on: left, id: 9303)
        _ = try occupyAnother(on: right, id: 9304)

        dispatcher.dispatch(.cycleWorkspace(1))

        XCTAssertEqual(workspaces.workspaceForScreen(left), leftTarget)
        XCTAssertEqual(workspaces.workspaceForScreen(right), rightBefore)
    }

    // the same walk as the keybind: occupied only, wrapping at both ends
    func testTheCycleWrapsAtBothEnds() {
        let occupied: Set<Int> = [2, 5, 9]
        XCTAssertEqual(ActionDispatcher.cycleTarget(from: 9, delta: 1, occupied: occupied, total: 10), 2)
        XCTAssertEqual(ActionDispatcher.cycleTarget(from: 2, delta: -1, occupied: occupied, total: 10), 9)
        XCTAssertEqual(ActionDispatcher.cycleTarget(from: 5, delta: 1, occupied: occupied, total: 10), 9)
    }
}

private final class SwipeLeftScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 0, y: 0, width: 1600, height: 1000) }
    override var visibleFrame: NSRect { frame }
    override var localizedName: String { "swipe-left" }
}

private final class SwipeRightScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 1600, y: 0, width: 1600, height: 1000) }
    override var visibleFrame: NSRect { frame }
    override var localizedName: String { "swipe-right" }
}
