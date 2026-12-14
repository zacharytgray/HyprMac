import Carbon
import Cocoa
import XCTest
@testable import HyprMac

// Hypr+L: a workspace where every window floats where it stands, and the
// fresh retile that brings it back. The mode lives in memory only.
final class WorkspaceFloatModeTests: XCTestCase {

    // MARK: - the action

    func testItDefaultsToHyprL() throws {
        let bind = try XCTUnwrap(Keybind.defaults.first { $0.action == .toggleWorkspaceFloating })
        XCTAssertEqual(bind.keyCode, UInt16(kVK_ANSI_L))
        XCTAssertEqual(bind.modifiers, .hypr)
        XCTAssertEqual(Keybind.defaults.filter { $0.keyCode == UInt16(kVK_ANSI_L) && $0.modifiers == .hypr }.count, 1,
                       "no other default sits on Hypr+L")
    }

    // a user who already bound Hypr+L keeps it, and the new action is left out
    func testAUserBindOnHyprLIsKept() {
        let mine = Keybind(keyCode: UInt16(kVK_ANSI_L), modifiers: .hypr,
                           action: .launchApp(bundleID: "com.example.locker"))
        let merged = UserConfig.mergeNewDefaults(saved: [mine])
        XCTAssertEqual(merged.filter { $0.keyCode == UInt16(kVK_ANSI_L) && $0.modifiers == .hypr }, [mine])
        XCTAssertFalse(merged.contains { $0.action == .toggleWorkspaceFloating })

        // a config from 0.30, offered every default but this one, gets it once
        let offered = Keybind.defaultKeyNames.subtracting(["toggleWorkspaceFloating"])
        let upgraded = UserConfig.mergeDefaults(saved: [Keybind(keyCode: 15, modifiers: .hypr, action: .retileAll)],
                                                offered: offered)
        XCTAssertTrue(upgraded.contains(Keybind(keyCode: UInt16(kVK_ANSI_L), modifiers: .hypr,
                                                action: .toggleWorkspaceFloating)))
        let taken = UserConfig.mergeDefaults(saved: [mine], offered: offered)
        XCTAssertEqual(taken, [mine])
    }

    func testItsDefaultKeyNameIsItsWireKey() {
        XCTAssertEqual(Action.toggleWorkspaceFloating.defaultKeyName, "toggleWorkspaceFloating")
        XCTAssertTrue(Keybind.defaultKeyNames.contains("toggleWorkspaceFloating"))
    }

    func testItIsAWorkspaceKeyThatFiresOncePerPress() {
        let bind = Keybind(keyCode: UInt16(kVK_ANSI_L), modifiers: .hypr, action: .toggleWorkspaceFloating)
        XCTAssertEqual(KeybindCategory.from(.toggleWorkspaceFloating), .workspaces)
        XCTAssertEqual(bind.actionDescription, "Float or Tile Workspace")
        XCTAssertTrue(HotkeyManager.ignoresAutorepeat(.toggleWorkspaceFloating))
        XCTAssertTrue(ActionPolicy.isDroppedMidDisplayTransition(.toggleWorkspaceFloating))
        XCTAssertFalse(ActionPolicy.endsMaximize(.toggleWorkspaceFloating), "it ends its own workspace's")
        XCTAssertNil(ScratchpadActionRoute.route(for: .toggleWorkspaceFloating), "it shakes on its own")
        XCTAssertFalse(TeleportPlanner.animates(.toggleWorkspaceFloating))
        XCTAssertFalse(WindowManager.actionTouchesWindow(.toggleWorkspaceFloating), "a bulk move, like Retile All")
        XCTAssertEqual(ActionDispatcher.discriminator(for: .toggleWorkspaceFloating), "toggleWorkspaceFloating")
    }

    // paused, it does nothing, like every other key but pause and the two overlays
    func testPausedItIsNotDispatched() {
        XCTAssertFalse(HotkeyManager.actionIsAvailable(.toggleWorkspaceFloating, tilingEnabled: false))
        XCTAssertFalse(WindowManager.runsWhilePaused(.toggleWorkspaceFloating))
    }

    @MainActor
    func testTheEditorRoundTripsIt() {
        let model = KeybindEditorViewModel()
        model.load(Keybind(keyCode: UInt16(kVK_ANSI_L), modifiers: .hypr, action: .toggleWorkspaceFloating))
        XCTAssertEqual(model.selectedAction, .toggleWorkspaceFloating)
        XCTAssertEqual(model.buildKeybind().action, .toggleWorkspaceFloating)
    }

    // MARK: - the HUD

    func testTheHUDNamesTheWorkspaceAndTheMode() {
        let plain = WorkspaceOverviewPresentation.workspaceFloatingHUDText(workspace: 3, names: [:], floating: true)
        XCTAssertEqual(plain.caption, "WORKSPACE 3")
        XCTAssertEqual(plain.number, "Floating")
        let named = WorkspaceOverviewPresentation.workspaceFloatingHUDText(workspace: 3, names: ["3": "Code"],
                                                                          floating: false)
        XCTAssertEqual(named.caption, "CODE")
        XCTAssertEqual(named.number, "Tiled")
    }

    // MARK: - refusals

    func testADisplayWithTilingOffOrAScratchpadIsRefused() {
        XCTAssertEqual(WorkspaceFloatMode.refusal(monitorDisabled: true, workspace: nil, scratchpadVisible: false),
                       WorkspaceFloatMode.monitorDisabledMessage)
        XCTAssertEqual(WorkspaceFloatMode.refusal(monitorDisabled: false, workspace: 2, scratchpadVisible: true),
                       WorkspaceFloatMode.scratchpadMessage)
        XCTAssertEqual(WorkspaceFloatMode.refusal(monitorDisabled: false, workspace: ScratchpadID.main.workspace,
                                                  scratchpadVisible: false),
                       WorkspaceFloatMode.scratchpadMessage)
        XCTAssertEqual(WorkspaceFloatMode.refusal(monitorDisabled: false, workspace: ScratchpadID.firstCustom,
                                                  scratchpadVisible: false),
                       WorkspaceFloatMode.scratchpadMessage)
        XCTAssertNil(WorkspaceFloatMode.refusal(monitorDisabled: false, workspace: 10, scratchpadVisible: false))
    }

    // MARK: - picks

    func testStraysAreTheStillTiledWindowsOfAFloatingWorkspace() {
        XCTAssertEqual(WorkspaceFloatMode.strays(onWorkspace: [1, 2, 3, 4], floatingMode: true,
                                                 floating: [2], hidden: [3]), [1, 4])
        XCTAssertEqual(WorkspaceFloatMode.strays(onWorkspace: [1, 2], floatingMode: false,
                                                 floating: [], hidden: []), [])
    }

    func testTilingAgainSkipsHiddenUnlistedAndOwnFloaters() {
        let ids = WorkspaceFloatMode.windowsToTile(
            onWorkspace: [1, 2, 3, 4, 5, 6], listed: [1, 2, 3, 4, 6],
            floating: [1, 2, 3, 5, 6], hidden: [6], floatsOnItsOwn: { $0 == 3 })
        XCTAssertEqual(ids, [1, 2], "3 floats on its own, 4 already tiles, 5 isn't listed, 6 is hidden")
    }

    // MARK: - a tiled drag onto another monitor

    // a floating workspace has no slot: the drop floats there, and the
    // refusals still come first
    func testATiledDropOnAFloatingWorkspaceFloatsThere() {
        let floats: (Int) -> Bool = { $0 == 4 }
        XCTAssertEqual(TiledDragReleasePolicy.resolve(monitorDisabled: false, scratchpadVisible: false,
                                                      visibleWorkspace: { 4 }, isFloatingWorkspace: floats),
                       .floatingWorkspace(4))
        XCTAssertEqual(TiledDragReleasePolicy.resolve(monitorDisabled: false, scratchpadVisible: false,
                                                      visibleWorkspace: { 5 }, isFloatingWorkspace: floats),
                       .workspace(5))
        XCTAssertEqual(TiledDragReleasePolicy.resolve(monitorDisabled: true, scratchpadVisible: false,
                                                      visibleWorkspace: { 4 }, isFloatingWorkspace: floats),
                       .refused("monitor disabled"))
        XCTAssertEqual(TiledDragReleasePolicy.resolve(monitorDisabled: false, scratchpadVisible: true,
                                                      visibleWorkspace: { 4 }, isFloatingWorkspace: floats),
                       .refused("scratchpad visible"))
    }

    // MARK: - an update relaunch

    private let tiles: [Int: [RelaunchHandoff.WindowKey]] = [
        4: [.init(id: 41, pid: 500), .init(id: 42, pid: 501)],
        6: [.init(id: 61, pid: 600)],
    ]

    // the mode's windows come back as tiles still to place on their workspace
    func testAFloatingWorkspacesWindowsAreWrittenAsTilesToPlace() {
        let tree = WorkspaceLayout(workspace: 6, root: .leaf(RelaunchHandoff.ref(id: 60, pid: 600)))
        let layouts = [WorkspaceLayout(workspace: 2, root: nil, unplaced: [RelaunchHandoff.ref(id: 20, pid: 200)]),
                       tree]

        let placed = RelaunchHandoff.placing(tiles, into: layouts)

        XCTAssertEqual(placed.map(\.workspace), [2, 4, 6])
        XCTAssertEqual(placed[0], layouts[0])
        XCTAssertNil(placed[1].root)
        XCTAssertEqual(placed[1].unplaced, [RelaunchHandoff.ref(id: 41, pid: 500), RelaunchHandoff.ref(id: 42, pid: 501)])
        XCTAssertEqual(placed[2].root, tree.root, "a tree on the workspace stays")
        XCTAssertEqual(placed[2].unplaced, [RelaunchHandoff.ref(id: 61, pid: 600)])
        // no floating workspace: the desk is written as before
        XCTAssertEqual(RelaunchHandoff.placing([:], into: layouts), layouts)
        XCTAssertEqual(RelaunchHandoff.placing([4: []], into: layouts), layouts)
        // a window already written is not written twice
        let again = RelaunchHandoff.placing([6: [.init(id: 60, pid: 600)]], into: layouts)
        XCTAssertEqual(again[1].refs, tree.refs)
    }

    // after the relaunch each one goes back to its workspace, and the file carries them
    func testTheRestoreSendsThemBackToTheirWorkspace() throws {
        let handoff = RelaunchHandoff(
            savedAt: Date(timeIntervalSince1970: 1_800_000_000), displayKey: "Built-in:1512x982",
            visibleWorkspaces: [4], focused: nil,
            workspaces: RelaunchHandoff.placing(tiles, into: []), floaters: [], scratchpad: [])
        let data = try JSONEncoder().encode(handoff)
        XCTAssertEqual(try JSONDecoder().decode(RelaunchHandoff.self, from: data), handoff)

        let candidates = [
            LayoutMatcher.Candidate(windowID: 41, bundleID: "pid:500", title: "wid:41", workspace: 1),
            LayoutMatcher.Candidate(windowID: 42, bundleID: "pid:501", title: "wid:42", workspace: 1),
            LayoutMatcher.Candidate(windowID: 61, bundleID: "pid:600", title: "wid:61", workspace: 2),
        ]
        let plan = LayoutMatcher.plan(handoff.layoutSnapshot, candidates: candidates)
        XCTAssertEqual(plan.workspaceByWindow, [41: 4, 42: 4, 61: 6])
    }
}

// the controller end: the mode floats in place, new windows float, and the
// toggle back tiles what a fresh retile would
final class WorkspaceFloatModeControllerTests: XCTestCase {

    private struct Harness {
        let controller: FloatingWindowController
        let cache: WindowStateCache
        let workspaces: WorkspaceManager
        let engine: TilingEngine
        let screen: NSScreen
        let workspace: Int
        /// every window the walk lists
        var walk: [HyprWindow]

        func treeIDs() -> Set<CGWindowID> {
            Set(engine.windowIDs(inTreeForWorkspace: workspace, screen: screen))
        }
    }

    private final class Box { var windows: [HyprWindow] = [] }

    private func makeHarness(_ ids: [CGWindowID]) -> (Harness, Box) {
        let screen = FloatModeTestScreen()
        let display = DisplayManager(screenSource: { [screen] })
        let workspaces = WorkspaceManager(displayManager: display)
        workspaces.initializeMonitors()
        let cache = WindowStateCache()
        let engine = TilingEngine(displayManager: display, frameSizingIOFactory: acceptingFrameSizingIOFactory())
        let border = FocusBorder()
        let controller = FloatingWindowController(
            stateCache: cache, suppressions: SuppressionRegistry(), workspaceManager: workspaces,
            tilingEngine: engine, displayManager: display, accessibility: AccessibilityManager(),
            cursorManager: CursorManager(), focusController: FocusStateController(focusBorder: border),
            focusBorder: border, dimmingOverlay: DimmingOverlay())
        controller.isWindowSizeSettable = { _ in true }
        let workspace = workspaces.workspaceForScreen(screen)
        let box = Box()
        box.windows = ids.map { makeWindow(id: $0, pid: 900 + pid_t($0)) }
        for w in box.windows { workspaces.assignWindow(w.windowID, toWorkspace: workspace) }
        // WindowManager's retile: prepare, then each visible workspace's pass
        controller.retile = { [box] prepare in
            prepare()
            let onWorkspace = box.windows.filter { workspaces.windowIDs(onWorkspace: workspace).contains($0.windowID) }
            cache.stampFloating(onWorkspace)
            controller.floatStrays(onWorkspace, onWorkspace: workspace, screen: screen)
            engine.tileWindows(onWorkspace, onWorkspace: workspace, screen: screen)
        }
        let h = Harness(controller: controller, cache: cache, workspaces: workspaces, engine: engine,
                        screen: screen, workspace: workspace, walk: box.windows)
        controller.retile? {}
        return (h, box)
    }

    private func toggle(_ h: Harness, _ box: Box) -> Bool {
        h.controller.toggleWorkspaceFloating(h.workspace, on: h.screen, walk: { box.windows })
    }

    func testFloatingFloatsEveryWindowAndEmptiesTheTree() {
        let (h, box) = makeHarness([11, 12, 13])
        XCTAssertEqual(h.treeIDs(), [11, 12, 13])

        XCTAssertTrue(toggle(h, box))

        XCTAssertTrue(h.controller.isFloatingWorkspace(h.workspace))
        XCTAssertEqual(h.cache.floatingWindowIDs, [11, 12, 13])
        XCTAssertTrue(box.windows.allSatisfy(\.isFloating), "both flags move together")
        XCTAssertTrue(h.treeIDs().isEmpty)
        XCTAssertTrue(h.controller.manualChoices.isEmpty, "the mode is no hand choice")
    }

    func testANewWindowOnAFloatingWorkspaceFloats() {
        let (h, box) = makeHarness([21, 22])
        _ = toggle(h, box)

        let newcomer = makeWindow(id: 23, pid: 923)
        box.windows.append(newcomer)
        h.workspaces.assignWindow(23, toWorkspace: h.workspace)
        h.controller.retile? {}

        XCTAssertTrue(h.cache.floatingWindowIDs.contains(23))
        XCTAssertTrue(newcomer.isFloating)
        XCTAssertTrue(h.treeIDs().isEmpty)
    }

    func testAHiddenWindowWaitsUntilItComesBack() {
        let (h, box) = makeHarness([31, 32])
        h.cache.hiddenWindowIDs.insert(32)
        _ = toggle(h, box)
        XCTAssertFalse(h.cache.floatingWindowIDs.contains(32))

        h.cache.hiddenWindowIDs.remove(32)
        h.controller.retile? {}
        XCTAssertTrue(h.cache.floatingWindowIDs.contains(32), "back from hiding, it floats")
    }

    func testAnotherWorkspaceStillTiles() {
        let (h, box) = makeHarness([41])
        _ = toggle(h, box)
        let other = makeWindow(id: 42, pid: 942)
        XCTAssertFalse(h.controller.isFloatingWorkspace(h.workspace + 1))
        h.controller.floatStrays([other], onWorkspace: h.workspace + 1, screen: h.screen)
        XCTAssertFalse(h.cache.floatingWindowIDs.contains(42))
    }

    func testTilingAgainTilesEverythingThatCanTile() {
        let (h, box) = makeHarness([51, 52, 53])
        _ = toggle(h, box)
        let newcomer = makeWindow(id: 54, pid: 954)
        box.windows.append(newcomer)
        h.workspaces.assignWindow(54, toWorkspace: h.workspace)
        h.controller.retile? {}

        XCTAssertFalse(toggle(h, box))

        XCTAssertFalse(h.controller.isFloatingWorkspace(h.workspace))
        XCTAssertEqual(h.treeIDs(), [51, 52, 53, 54])
        XCTAssertTrue(h.cache.floatingWindowIDs.isEmpty)
        XCTAssertFalse(box.windows.contains(where: \.isFloating))
    }

    // a fresh retile keeps what floats on its own floating: a pop-up, an
    // Open or Save panel, a Never tile app, a float rule, a fixed size
    func testTilingAgainLeavesPopUpsPanelsRulesAndFixedSizesFloating() {
        let (h, box) = makeHarness([61, 62, 63, 64, 65, 66])
        box.windows[1].popUp = .init(subrole: "AXDialog", isModal: false, layer: 0)
        h.cache.filePanelWindowIDs.insert(63)
        box.windows[3].bundleID = "com.example.nevertile"
        box.windows[4].bundleID = "com.example.floatrule"
        h.controller.excludedBundleIDs = { ["com.example.nevertile"] }
        h.controller.floatingRules = { [FloatingRule(bundleID: "com.example.floatrule", action: .float, match: nil)] }
        h.controller.isWindowSizeSettable = { $0.windowID == 66 ? false : true }
        // they float as admission would have floated them
        for id: CGWindowID in [62, 63, 64, 65, 66] {
            h.cache.setFloating(true, window: box.windows.first { $0.windowID == id }!)
        }
        h.controller.retile? {}
        XCTAssertEqual(h.treeIDs(), [61])

        _ = toggle(h, box)
        XCTAssertFalse(toggle(h, box))

        XCTAssertEqual(h.treeIDs(), [61])
        XCTAssertEqual(h.cache.floatingWindowIDs, [62, 63, 64, 65, 66])
    }

    // Hypr+T floated it by hand: a fresh retile tiles it, as Retile All does
    func testAWindowFloatedByHandTilesAgain() {
        let (h, box) = makeHarness([71, 72])
        h.controller.toggle(box.windows[1], on: h.screen, in: h.workspace)
        XCTAssertEqual(h.controller.manualChoice(for: 72), true)
        XCTAssertEqual(h.treeIDs(), [71])

        _ = toggle(h, box)
        XCTAssertFalse(toggle(h, box))

        XCTAssertEqual(h.treeIDs(), [71, 72])
        XCTAssertFalse(h.cache.floatingWindowIDs.contains(72))
    }

    func testHyprTWillNotTileAWindowOfAFloatingWorkspace() {
        let (h, box) = makeHarness([81, 82])
        _ = toggle(h, box)
        var refused: [String] = []
        h.controller.refuseFloatToTile = { _, message in refused.append(message) }

        h.controller.toggle(box.windows[0], on: h.screen, in: h.workspace)

        XCTAssertEqual(refused, [WorkspaceFloatMode.floatingWorkspaceTileMessage])
        XCTAssertTrue(h.cache.floatingWindowIDs.contains(81))
        XCTAssertTrue(h.treeIDs().isEmpty)
    }

    // what an update relaunch writes as tiles: the windows the toggle back
    // would tile, from the walk. pop-ups and the like stay floaters
    func testARelaunchTilesWhatTheToggleBackWouldTile() {
        let (h, box) = makeHarness([101, 102, 103])
        box.windows[1].popUp = .init(subrole: "AXDialog", isModal: false, layer: 0)
        h.cache.setFloating(true, window: box.windows[1])
        h.controller.retile? {}
        XCTAssertTrue(h.controller.relaunchTiles(windows: box.windows).isEmpty,
                      "no floating workspace, nothing to write")

        _ = toggle(h, box)

        XCTAssertEqual(h.controller.relaunchTiles(windows: box.windows), [h.workspace: [101, 103]])
        XCTAssertTrue(h.controller.isFloatingWorkspace(h.workspace), "writing the desk changes nothing")
        XCTAssertEqual(h.cache.floatingWindowIDs, [101, 102, 103])
    }

    // the floating workspace is hidden when the update comes: the window
    // cache holds only what is on screen, and the walk still lists them
    func testARelaunchTilesTheWindowsOfAHiddenFloatingWorkspace() {
        let (h, box) = makeHarness([104, 105])
        _ = toggle(h, box)
        _ = h.workspaces.switchWorkspace(h.workspace + 1, cursorScreen: h.screen)
        XCTAssertFalse(h.workspaces.isWorkspaceVisible(h.workspace))
        // the switch's position cache refresh keeps only what is on screen
        h.cache.cachedWindows.removeAll()

        XCTAssertEqual(h.controller.relaunchTiles(windows: box.windows), [h.workspace: [104, 105]])
    }

    // the mode's floats leave the admitted tiles, as a Hypr+T float does.
    // tiling again on a screen with room for two: two tile, the third is a
    // refused newcomer the admission recovery floats
    func testTilingAgainWithLessRoomTilesWhatFitsAndRefusesTheRest() {
        let (h, box) = makeHarness([121, 122, 123])
        XCTAssertEqual(h.treeIDs(), [121, 122, 123])
        _ = toggle(h, box)
        h.engine.maxSplitsPerMonitor[h.screen.localizedName] = 1
        // the harness's pass, keeping what admission said
        var results: [TilingEngine.AdmissionResult] = []
        h.controller.retile = { prepare in
            prepare()
            h.cache.stampFloating(box.windows)
            h.controller.floatStrays(box.windows, onWorkspace: h.workspace, screen: h.screen)
            results.append(h.engine.tileWindows(box.windows, onWorkspace: h.workspace, screen: h.screen))
        }

        XCTAssertFalse(toggle(h, box))

        XCTAssertEqual(h.treeIDs().count, 2, "the two that fit hold slots")
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.refusedIDs.count, 1, "the third is a refused newcomer for the recovery")
        XCTAssertEqual(results.first?.refusedIDs.isDisjoint(with: h.treeIDs()), true)
    }

    // a layout restore ends the mode on the workspaces it lays out, before
    // it matches, and leaves the laying out to the restore
    func testARestoreEndsTheModeWithoutARetile() {
        let (h, box) = makeHarness([111, 112])
        _ = toggle(h, box)
        var retiles = 0
        h.controller.retile = { prepare in retiles += 1; prepare() }

        let tiling = h.controller.endFloatingMode(on: [h.workspace, h.workspace + 1], windows: box.windows,
                                                  reason: "test")

        XCTAssertEqual(tiling, [111, 112])
        XCTAssertFalse(h.controller.isFloatingWorkspace(h.workspace))
        XCTAssertTrue(h.cache.floatingWindowIDs.isEmpty)
        XCTAssertFalse(box.windows.contains(where: \.isFloating))
        XCTAssertEqual(retiles, 0)
        XCTAssertTrue(h.treeIDs().isEmpty, "the restore lays them out")
        // a workspace that tiles is left alone
        XCTAssertEqual(h.controller.endFloatingMode(on: [h.workspace], windows: box.windows, reason: "test"), [])
    }

    // memory only: a new process (a relaunch) starts with every workspace
    // tiling, and nothing in config.json carries the mode
    func testTheModeIsNotPersisted() {
        let (h, box) = makeHarness([91])
        _ = toggle(h, box)
        XCTAssertEqual(h.controller.floatingWorkspaces, [h.workspace])

        let (fresh, _) = makeHarness([92])
        XCTAssertTrue(fresh.controller.floatingWorkspaces.isEmpty)

        h.controller.clearFloatingWorkspaces(reason: "test")
        XCTAssertTrue(h.controller.floatingWorkspaces.isEmpty)

        // no config field for it, synced or per Mac
        let fields = Mirror(reflecting: SavedConfig.empty).children.compactMap { $0.label?.lowercased() }
        XCTAssertFalse(fields.isEmpty)
        XCTAssertFalse(fields.contains { $0.contains("floatingworkspace") || $0.contains("workspacefloat") }, "\(fields)")
    }
}

// the dispatcher end: where Hypr+L is refused, it shakes and changes nothing
final class WorkspaceFloatModeDispatchTests: XCTestCase {

    private var configDir: URL?
    private var store: ConfigStore?

    override func tearDownWithError() throws {
        store?.stopFileWatcher()
        store = nil
        if let configDir { try? FileManager.default.removeItem(at: configDir) }
    }

    private struct Harness {
        let dispatcher: ActionDispatcher
        let floating: FloatingWindowController
        let workspaces: WorkspaceManager
        let screen: NSScreen
        let shakes: () -> [String]
        let retiles: () -> Int
    }

    private func makeHarness() throws -> Harness {
        let screen = FloatModeTestScreen()
        let displayManager = DisplayManager(screenSource: { [screen] })
        let engine = TilingEngine(displayManager: displayManager, frameSizingIOFactory: acceptingFrameSizingIOFactory())
        let stateCache = WindowStateCache()
        let suppressions = SuppressionRegistry()
        let focusBorder = FocusBorder()
        let focusController = FocusStateController(focusBorder: focusBorder)
        let dimmingOverlay = DimmingOverlay()
        let accessibility = AccessibilityManager()
        let cursorManager = CursorManager()
        let workspaceManager = WorkspaceManager(displayManager: displayManager)
        workspaceManager.initializeMonitors()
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
        var retiles = 0
        floating.retile = { prepare in retiles += 1; prepare() }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceFloatMode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        configDir = dir
        let store = ConfigStore(localConfigURL: dir.appendingPathComponent("config.json"),
                                monitorConfigURL: dir.appendingPathComponent("monitor-config.json"),
                                iCloudRootURL: dir.appendingPathComponent("cloud", isDirectory: true))
        self.store = store
        let config = UserConfig(store: store, iCloudSyncEnabled: false)
        let dispatcher = ActionDispatcher(
            stateCache: stateCache, accessibility: accessibility,
            displayManager: displayManager, cursorManager: cursorManager,
            workspaceManager: workspaceManager, tilingEngine: engine,
            focusController: focusController, focusBorder: focusBorder,
            keybindOverlay: KeybindOverlayController(), appLauncher: AppLauncherManager(),
            workspaceOrchestrator: orchestrator, floatingController: floating,
            config: config)
        dispatcher.screenUnderCursor = { screen }
        dispatcher.currentFocusedWindow = { nil }
        var shakes: [String] = []
        dispatcher.layoutRefused = { _, _, message in shakes.append(message) }
        return Harness(dispatcher: dispatcher, floating: floating, workspaces: workspaceManager, screen: screen,
                       shakes: { shakes }, retiles: { retiles })
    }

    func testADisplayWithTilingOffShakesAndChangesNothing() throws {
        let h = try makeHarness()
        h.workspaces.disabledMonitors = [h.screen.localizedName]

        h.dispatcher.dispatch(.toggleWorkspaceFloating)

        XCTAssertEqual(h.shakes(), [WorkspaceFloatMode.monitorDisabledMessage])
        XCTAssertTrue(h.floating.floatingWorkspaces.isEmpty)
        XCTAssertEqual(h.retiles(), 0)
    }

    func testAShowingScratchpadShakesAndChangesNothing() throws {
        let h = try makeHarness()
        h.dispatcher.scratchpadLayer = { [screen = h.screen] in
            ScratchpadController.Layer(id: .main, screen: screen, members: [])
        }

        h.dispatcher.dispatch(.toggleWorkspaceFloating)

        XCTAssertEqual(h.shakes(), [WorkspaceFloatMode.scratchpadMessage])
        XCTAssertTrue(h.floating.floatingWorkspaces.isEmpty)
        XCTAssertEqual(h.retiles(), 0)
    }

    func testTheWorkspaceUnderTheCursorToggles() throws {
        let h = try makeHarness()
        var changes: [(Int, Bool)] = []
        h.dispatcher.onWorkspaceFloatingChanged = { workspace, _, floating in changes.append((workspace, floating)) }
        let workspace = h.workspaces.workspaceForScreen(h.screen)

        h.dispatcher.dispatch(.toggleWorkspaceFloating)
        XCTAssertEqual(h.floating.floatingWorkspaces, [workspace])
        h.dispatcher.dispatch(.toggleWorkspaceFloating)
        XCTAssertTrue(h.floating.floatingWorkspaces.isEmpty)

        XCTAssertEqual(changes.map(\.0), [workspace, workspace])
        XCTAssertEqual(changes.map(\.1), [true, false])
        XCTAssertEqual(h.shakes(), [])
        XCTAssertEqual(h.retiles(), 2)
    }
}

private final class FloatModeTestScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 0, y: 0, width: 1600, height: 1000) }
    override var visibleFrame: NSRect { frame }
    override var localizedName: String { "float-mode-test" }
}

// a tiled drag released on another monitor that shows a floating workspace,
// through the drag controller: only a plain move goes there. a text
// selection (the window never moved) and a resize act as they always have
final class WorkspaceFloatModeDragTests: XCTestCase {

    private final class Frames {
        var frames: [CGWindowID: CGRect] = [:]

        func factory(_ windows: [CGWindowID: HyprWindow], _ generation: @escaping () -> UInt64) -> FrameSizingIO {
            FrameSizingIO(
                setMessagingTimeout: { _, _ in .success },
                writeSize: { [unowned self] id, size, _ in frames[id]?.size = size; return .success },
                writePosition: { [unowned self] id, point, _ in frames[id]?.origin = point; return .success },
                readPosition: { [unowned self] id, _ in (.success, frames[id]?.origin) },
                readSize: { [unowned self] id, _ in (.success, frames[id]?.size) },
                now: { 0 }, sleep: { _ in },
                currentGeneration: generation)
        }
    }

    private final class Harness {
        let left = DragFloatScreen(x: 0, number: 91)
        let right = DragFloatScreen(x: 1000, number: 92)
        let frames = Frames()
        let workspaces: WorkspaceManager
        let engine: TilingEngine
        let cache = WindowStateCache()
        let controller: TiledDragController
        var sent: [(CGWindowID, Int)] = []
        private let configDir: URL
        private let store: ConfigStore

        var source: Int { workspaces.workspaceForScreen(left) }
        var target: Int { workspaces.workspaceForScreen(right) }

        init() {
            let left = self.left, right = self.right
            let display = DisplayManager(screenSource: { [left, right] })
            workspaces = WorkspaceManager(displayManager: display)
            workspaces.initializeMonitors()
            let frames = self.frames
            engine = TilingEngine(displayManager: display, frameSizingIOFactory: { frames.factory($0, $1) })
            configDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("WorkspaceFloatModeDrag-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
            store = ConfigStore(localConfigURL: configDir.appendingPathComponent("config.json"),
                                monitorConfigURL: configDir.appendingPathComponent("monitor-config.json"),
                                iCloudRootURL: configDir.appendingPathComponent("cloud", isDirectory: true))
            let config = UserConfig(store: store, iCloudSyncEnabled: false)
            let border = FocusBorder()
            let focus = FocusStateController(focusBorder: border)
            let scratchpad = ScratchpadController(
                workspaceManager: workspaces, stateCache: cache, accessibility: AccessibilityManager(),
                displayManager: display, tilingEngine: engine, focusController: focus,
                focusBorder: border, suppressions: SuppressionRegistry())
            let engine = self.engine, workspaces = self.workspaces, cache = self.cache
            let feedback = TiledDragFeedbackCoordinator(
                currentGeneration: { engine.currentLayoutGeneration },
                displayID: { TiledDragController.tiledDragDisplayID($0) },
                screens: { [left, right] },
                windowIDsOnWorkspace: { workspaces.windowIDs(onWorkspace: $0) },
                workspaceFor: { workspaces.workspaceFor($0) },
                isFloating: { cache.floatingWindowIDs.contains($0) },
                allWindows: { [] },
                isAwaitingRetry: { _ in false },
                hasActiveRetry: { _, _ in false },
                beep: {},
                showFailure: { _ in nil },
                cancelFailure: { _ in false })
            controller = TiledDragController(
                config: config, displayManager: display, tilingEngine: engine,
                workspaceManager: workspaces, stateCache: cache,
                minimaRevalidation: MinimaRevalidation(), scratchpad: scratchpad,
                focusController: focus, focusBorder: border, focusBrackets: FocusBrackets(),
                feedback: feedback)
            controller.isManagerRunning = { true }
            let target = workspaces.workspaceForScreen(right)
            controller.isFloatingWorkspace = { $0 == target }
            controller.sendToWorkspace = { [unowned self] window, workspace in
                sent.append((window.windowID, workspace))
                return true
            }
            let tiles = [1, 2].map { makeWindow(id: CGWindowID($0), pid: 4100) }
            for (window, frame) in engine.seedTree(tiles, onWorkspace: source, screen: left) {
                frames.frames[window.windowID] = frame
                workspaces.assignWindow(window.windowID, toWorkspace: source)
                cache.cachedWindows[window.windowID] = window
            }
        }

        deinit {
            store.stopFileWatcher()
            try? FileManager.default.removeItem(at: configDir)
        }

        var dragged: CGRect { frames.frames[1]! }

        /// press at `press`, let macOS leave window 1 at `frame`, release at `pointer`
        func drag(press: CGPoint, to frame: CGRect, releaseAt pointer: CGPoint) {
            controller.handleMouseDown(at: press)
            XCTAssertEqual(controller.pressedTileID, 1, "the press took the tile")
            frames.frames[1] = frame
            controller.handleMouseUp(TiledDragRelease(pointer: pointer, swapRequested: false, sawDragEvent: true))
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        }
    }

    func testAMoveOntoAFloatingWorkspaceSendsTheWindowThere() {
        let h = Harness()
        let start = h.dragged
        let moved = start.offsetBy(dx: 1100, dy: 0)

        h.drag(press: CGPoint(x: start.midX, y: start.midY), to: moved,
               releaseAt: CGPoint(x: 1300, y: start.midY))

        XCTAssertEqual(h.sent.map(\.0), [1])
        XCTAssertEqual(h.sent.map(\.1), [h.target])
    }

    // selecting text: the pointer crosses the seam, the window does not move
    func testATextSelectionAcrossTheSeamMovesNothing() {
        let h = Harness()
        let start = h.dragged

        h.drag(press: CGPoint(x: start.midX, y: start.midY), to: start,
               releaseAt: CGPoint(x: 1300, y: start.midY))

        XCTAssertTrue(h.sent.isEmpty)
        XCTAssertEqual(h.workspaces.workspaceFor(1), h.source)
        XCTAssertTrue(h.engine.windowIDs(inTreeForWorkspace: h.source, screen: h.left).contains(1))
        XCTAssertEqual(h.dragged, start)
    }

    // a resize past the seam is a resize, as it is next to a tiling workspace
    func testAResizeAcrossTheSeamStaysOnItsWorkspace() {
        let h = Harness()
        let start = h.dragged
        var wider = start
        wider.size.width += 400

        h.drag(press: CGPoint(x: start.maxX - 2, y: start.midY), to: wider,
               releaseAt: CGPoint(x: 1300, y: start.midY))

        XCTAssertTrue(h.sent.isEmpty)
        XCTAssertEqual(h.workspaces.workspaceFor(1), h.source)
        XCTAssertTrue(h.engine.windowIDs(inTreeForWorkspace: h.source, screen: h.left).contains(1))
    }
}

private final class DragFloatScreen: SyntheticScreen {
    private let bounds: NSRect
    private let number: UInt32

    init(x: CGFloat, number: UInt32) {
        bounds = NSRect(x: x, y: 0, width: 1000, height: 800)
        self.number = number
        super.init()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var frame: NSRect { bounds }
    override var visibleFrame: NSRect { bounds }
    override var localizedName: String { "float-drag-\(number)" }
    override var deviceDescription: [NSDeviceDescriptionKey: Any] {
        [NSDeviceDescriptionKey("NSScreenNumber"): NSNumber(value: number)]
    }
}
