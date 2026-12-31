import XCTest
@testable import HyprMac

// Borders, dimming and previews stay out of screen captures unless the user
// asks for them, from Settings or with a key.
final class OverlaysInCapturesTests: XCTestCase {

    private var configDir: URL!
    private var stores: [ConfigStore] = []

    override func setUpWithError() throws {
        configDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OverlaysInCaptures-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        ClickThroughPanel.setShowsInCaptures(false)
        stores.forEach { $0.stopFileWatcher() }
        stores = []
        try? FileManager.default.removeItem(at: configDir)
    }

    private func makePanel() -> ClickThroughPanel {
        ClickThroughPanel(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    }

    // a second call reads what the first one saved
    private func loadConfig() -> UserConfig {
        let store = ConfigStore(localConfigURL: configDir.appendingPathComponent("config.json"),
                                monitorConfigURL: configDir.appendingPathComponent("monitor-config.json"),
                                iCloudRootURL: configDir.appendingPathComponent("cloud", isDirectory: true))
        stores.append(store)
        return UserConfig(store: store, iCloudSyncEnabled: false)
    }

    // MARK: - the panels

    func testTheSwitchReachesOpenPanelsAndLaterOnes() {
        let open = makePanel()
        XCTAssertEqual(open.sharingType, .none)

        ClickThroughPanel.setShowsInCaptures(true)
        XCTAssertEqual(open.sharingType, .readOnly)
        let later = makePanel()
        XCTAssertEqual(later.sharingType, .readOnly)

        ClickThroughPanel.setShowsInCaptures(false)
        XCTAssertEqual(open.sharingType, .none)
        XCTAssertEqual(later.sharingType, .none)
    }

    // MARK: - the setting

    func testItIsOffUntilTurnedOnAndIsKept() {
        let config = loadConfig()
        XCTAssertFalse(config.showOverlaysInCaptures)

        config.showOverlaysInCaptures = true
        XCTAssertTrue(loadConfig().showOverlaysInCaptures, "kept across a relaunch")

        config.resetToDefaults(.tiling)
        XCTAssertTrue(config.showOverlaysInCaptures, "the row is in Appearance")
    }

    // MARK: - the action

    func testTheKeyFlipsTheSettingAndSaysSo() {
        let config = loadConfig()
        let dispatcher = makeDispatcher(config: config)
        var said: [Bool] = []
        dispatcher.onOverlaysInCapturesChanged = { said.append($0) }

        dispatcher.dispatch(.toggleOverlaysInCaptures)
        XCTAssertTrue(config.showOverlaysInCaptures)
        dispatcher.dispatch(.toggleOverlaysInCaptures)
        XCTAssertFalse(config.showOverlaysInCaptures)

        XCTAssertEqual(said, [true, false])
    }

    func testTheHUDNamesTheNewState() {
        XCTAssertEqual(WorkspaceOverviewPresentation.overlaysInCapturesHUDText(shown: true).title, "Overlays shown")
        XCTAssertEqual(WorkspaceOverviewPresentation.overlaysInCapturesHUDText(shown: false).title, "Overlays hidden")
    }

    func testItHasNoDefaultKey() {
        XCTAssertFalse(Keybind.defaults.contains { $0.action == .toggleOverlaysInCaptures })
    }

    func testItFiresOncePerPressAndLeavesWindowsAlone() {
        let action = Action.toggleOverlaysInCaptures
        XCTAssertEqual(KeybindCategory.from(action), .system)
        XCTAssertTrue(HotkeyManager.ignoresAutorepeat(action))
        XCTAssertFalse(HotkeyManager.actionIsAvailable(action, tilingEnabled: false))
        XCTAssertFalse(ActionPolicy.isDroppedMidDisplayTransition(action))
        XCTAssertFalse(ActionPolicy.cancelsPendingRecovery(action))
        XCTAssertFalse(ActionPolicy.endsMaximize(action))
        XCTAssertNil(ScratchpadActionRoute.route(for: action))
        XCTAssertFalse(WindowManager.actionTouchesWindow(action))
    }

    @MainActor
    func testTheEditorOffersItAndRoundTripsIt() {
        let model = KeybindEditorViewModel()
        XCTAssertTrue(model.pickerChoices.contains(.toggleOverlaysInCaptures))
        let bind = Keybind(keyCode: 9, modifiers: .hypr, action: .toggleOverlaysInCaptures)
        model.load(bind)
        XCTAssertEqual(model.selectedAction, .toggleOverlaysInCaptures)
        XCTAssertEqual(model.buildKeybind(), bind)
    }

    private func makeDispatcher(config: UserConfig) -> ActionDispatcher {
        let displayManager = DisplayManager(screenSource: { [] })
        let engine = TilingEngine(displayManager: displayManager, frameSizingIOFactory: acceptingFrameSizingIOFactory())
        let stateCache = WindowStateCache()
        let suppressions = SuppressionRegistry()
        let focusBorder = FocusBorder()
        let focusController = FocusStateController(focusBorder: focusBorder)
        let dimmingOverlay = DimmingOverlay()
        let accessibility = AccessibilityManager()
        let cursorManager = CursorManager()
        let workspaceManager = WorkspaceManager(displayManager: displayManager)
        let orchestrator = WorkspaceOrchestrator(
            workspaceManager: workspaceManager, tilingEngine: engine,
            accessibility: accessibility, displayManager: displayManager,
            cursorManager: cursorManager, stateCache: stateCache,
            focusController: focusController, focusBorder: focusBorder,
            dimmingOverlay: dimmingOverlay, suppressions: suppressions,
            revalidation: MinimaRevalidation())
        let floating = FloatingWindowController(
            stateCache: stateCache, suppressions: suppressions,
            workspaceManager: workspaceManager, tilingEngine: engine,
            displayManager: displayManager, accessibility: accessibility,
            cursorManager: cursorManager, focusController: focusController,
            focusBorder: focusBorder, dimmingOverlay: dimmingOverlay)
        return ActionDispatcher(
            stateCache: stateCache, accessibility: accessibility,
            displayManager: displayManager, cursorManager: cursorManager,
            workspaceManager: workspaceManager, tilingEngine: engine,
            focusController: focusController, focusBorder: focusBorder,
            keybindOverlay: KeybindOverlayController(), appLauncher: AppLauncherManager(),
            workspaceOrchestrator: orchestrator, floatingController: floating,
            config: config)
    }
}
