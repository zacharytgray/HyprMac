import Cocoa
import XCTest
@testable import HyprMac

// a custom scratchpad's key, Hypr+Shift+S sending a window home, and the
// activation rule: the pure tables first, then the controller with AX faked.

final class ScratchpadKeyPlanTests: XCTestCase {
    private typealias State = ScratchpadAppState

    private func plan(up: Bool = false, _ apps: [(String, State)]) -> ScratchpadKeyPlan {
        ScratchpadKeyPlan.plan(isUp: up, apps: apps.map { (bundleID: $0.0, state: $0.1) })
    }

    func testUpPutsAwayWhateverTheAppsAre() {
        XCTAssertEqual(plan(up: true, []), .putAway)
        XCTAssertEqual(plan(up: true, [("a", .notRunning)]), .putAway)
        XCTAssertEqual(plan(up: true, [("a", .onScreen), ("b", .windowless)]), .putAway)
    }

    func testNoAppsIsItsOwnAnswer() {
        XCTAssertEqual(plan([]), .noApps)
    }

    func testOneAppInEachState() {
        XCTAssertEqual(plan([("a", .onScreen)]), .summonNow(revive: []))
        for state in [State.notRunning, .appHidden, .minimized, .windowless] {
            XCTAssertEqual(plan([("a", state)]), .reviveAndWait(revive: ["a"]), "\(state)")
        }
    }

    func testTwoAppsShowAtOnceWhenOneHasAWindow() {
        XCTAssertEqual(plan([("a", .onScreen), ("b", .notRunning)]), .summonNow(revive: ["b"]))
        XCTAssertEqual(plan([("a", .minimized), ("b", .onScreen)]), .summonNow(revive: ["a"]))
        XCTAssertEqual(plan([("a", .onScreen), ("b", .onScreen)]), .summonNow(revive: []))
    }

    func testTwoAppsWithNoWindowBothReviveAndWait() {
        XCTAssertEqual(plan([("a", .appHidden), ("b", .windowless)]), .reviveAndWait(revive: ["a", "b"]))
    }

    func testClassifyOrder() {
        XCTAssertEqual(State.classify(isRunning: false, isHidden: false, hasTrackedWindow: true,
                                      minimizedWindowCount: 0), .notRunning)
        // a hidden app's windows are not usable, whatever the cache says
        XCTAssertEqual(State.classify(isRunning: true, isHidden: true, hasTrackedWindow: true,
                                      minimizedWindowCount: 0), .appHidden)
        XCTAssertEqual(State.classify(isRunning: true, isHidden: false, hasTrackedWindow: true,
                                      minimizedWindowCount: 2), .onScreen)
        XCTAssertEqual(State.classify(isRunning: true, isHidden: false, hasTrackedWindow: false,
                                      minimizedWindowCount: 1), .minimized)
        XCTAssertEqual(State.classify(isRunning: true, isHidden: false, hasTrackedWindow: false,
                                      minimizedWindowCount: 0), .windowless)
    }
}

final class ScratchpadSendPlanTests: XCTestCase {
    private let custom = ScratchpadID(workspace: 101)!
    private let other = ScratchpadID(workspace: 102)!

    private func send(_ location: ScratchpadSend.Location, summoned: Bool = false,
                      _ home: AppHome?) -> ScratchpadSend {
        ScratchpadSend.plan(location: location, isSummoned: summoned, home: home)
    }

    // the table in plan §3.5, row by row
    func testOnAWorkspace() {
        XCTAssertEqual(send(.workspace, .scratchpad(custom)), .enter(custom))
        XCTAssertEqual(send(.workspace, .scratchpad(.main)), .enter(.main))
        XCTAssertEqual(send(.workspace, nil), .enter(.main))
        // owner call: a workspace pin keeps today's Shift+S
        XCTAssertEqual(send(.workspace, .workspace(3)), .enter(.main))
    }

    func testOnScreenInItsOwnScratchpadOrNoneEjects() {
        XCTAssertEqual(send(.scratchpad(custom), summoned: true, .scratchpad(custom)), .eject)
        XCTAssertEqual(send(.scratchpad(custom), summoned: true, nil), .eject)
        XCTAssertEqual(send(.scratchpad(custom), summoned: true, .workspace(2)), .eject)
        XCTAssertEqual(send(.scratchpad(.main), summoned: true, nil), .eject)
        XCTAssertEqual(send(.scratchpad(.main), summoned: true, .scratchpad(.main)), .eject)
    }

    func testOnScreenInAnotherScratchpadGoesHome() {
        XCTAssertEqual(send(.scratchpad(.main), summoned: true, .scratchpad(custom)), .goHome(custom))
        XCTAssertEqual(send(.scratchpad(other), summoned: true, .scratchpad(custom)), .goHome(custom))
        XCTAssertEqual(send(.scratchpad(custom), summoned: true, .scratchpad(.main)), .goHome(.main))
    }

    func testAParkedMemberRefuses() {
        XCTAssertEqual(send(.scratchpad(custom), .scratchpad(custom)), .refuse)
        XCTAssertEqual(send(.scratchpad(.main), .scratchpad(custom)), .refuse)
        XCTAssertEqual(send(.scratchpad(.main), nil), .refuse)
    }
}

final class ScratchpadActivationTests: XCTestCase {
    private let custom = ScratchpadID(workspace: 101)!

    func testAMemberAppKeepsAnyLayer() {
        XCTAssertTrue(ScratchpadActivation.keepsLayer(ownsMember: true, bundleID: "x", active: .main, activeApps: []))
        XCTAssertTrue(ScratchpadActivation.keepsLayer(ownsMember: true, bundleID: nil, active: custom, activeApps: []))
    }

    // a launching app of the scratchpad owns no window in it yet
    func testAnAppOfTheActiveCustomScratchpadKeepsIt() {
        XCTAssertTrue(ScratchpadActivation.keepsLayer(ownsMember: false, bundleID: "notes", active: custom,
                                                      activeApps: ["term", "notes"]))
    }

    func testOtherAppsAndMainKeepTodaysRule() {
        XCTAssertFalse(ScratchpadActivation.keepsLayer(ownsMember: false, bundleID: "mail", active: custom,
                                                       activeApps: ["term"]))
        XCTAssertFalse(ScratchpadActivation.keepsLayer(ownsMember: false, bundleID: nil, active: custom,
                                                       activeApps: ["term"]))
        // main has no app list: pins to main don't keep it
        XCTAssertFalse(ScratchpadActivation.keepsLayer(ownsMember: false, bundleID: "term", active: .main,
                                                       activeApps: ["term"]))
    }
}

final class ScratchpadPressTests: XCTestCase {

    // a stalled main thread hears the dock click after the show it caused
    func testAPressFromBeforeTheShowIsNotAClickOutside() {
        XCTAssertTrue(ScratchpadPress.predatesShow(pressedAt: 1000.2, shownAt: 1000.9))
    }

    func testAPressAfterTheShowCanDismiss() {
        XCTAssertFalse(ScratchpadPress.predatesShow(pressedAt: 1001.0, shownAt: 1000.9))
        // no grace: a press right after the show still counts
        XCTAssertFalse(ScratchpadPress.predatesShow(pressedAt: 1000.9, shownAt: 1000.9))
    }

    func testAPressWithNoTimeIsTakenAsNew() {
        XCTAssertFalse(ScratchpadPress.predatesShow(pressedAt: 0, shownAt: 1000.9))
    }

    func testNothingPredatesALayerNeverShown() {
        XCTAssertFalse(ScratchpadPress.predatesShow(pressedAt: 1000.2, shownAt: 0))
    }
}

final class ScratchpadKeyActionTests: XCTestCase {

    func testTheKeyFiresOncePerPressAndWaitsOutADisplayTransition() {
        let key = Action.toggleCustomScratchpad(101)
        XCTAssertTrue(HotkeyManager.ignoresAutorepeat(key), "a held key must not launch twice")
        XCTAssertFalse(HotkeyManager.shouldDispatchAction(key, tilingEnabled: true, isRepeat: true))
        XCTAssertTrue(ActionPolicy.isDroppedMidDisplayTransition(key))
        XCTAssertNil(ScratchpadActionRoute.route(for: key), "it dispatches normally; the controller swaps")
        XCTAssertEqual(ActionDispatcher.discriminator(for: key), "toggleCustomScratchpad")
        XCTAssertEqual(KeybindCategory.from(key), .windowManagement)
        XCTAssertFalse(Keybind.defaults.contains { ScratchpadConfig.isScratchpadKey($0) }, "no default uses it")
        XCTAssertFalse(ExternalCommand.actionNames.contains("toggleCustomScratchpad"), "no link may launch an app")
    }

    func testTheKeyLeavesTheTutorialDeskAlone() {
        XCTAssertFalse(WindowManager.actionTouchesWindow(.toggleCustomScratchpad(101)))
    }
}

// MARK: - the controller

private final class KeyScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 0, y: 0, width: 2400, height: 1600) }
    override var visibleFrame: NSRect { frame }
}

private final class KeyWindow: HyprWindow {
    let log: (String) -> Void
    init(id: CGWindowID, log: @escaping (String) -> Void) {
        self.log = log
        let pid = pid_t(96000 + Int(id))
        super.init(element: AXUIElementCreateApplication(pid), windowID: id, ownerPID: pid)
    }
    override var frame: CGRect? { CGRect(x: 100, y: 100, width: 800, height: 600) }
    override func raise() { log("raise \(windowID)") }
    override func setPositionOnly(_ point: CGPoint) -> AXError {
        log("park \(windowID)")
        return .success
    }
    override func setFrame(_ rect: CGRect, crossMonitor: Bool = true) {
        log("place \(windowID)")
    }
}

private final class KeyAX: AccessibilityManager {
    var windows: [HyprWindow] = []
    override func getAllWindows() -> [HyprWindow] { windows }
}

final class ScratchpadKeyControllerTests: XCTestCase {
    private var screen: KeyScreen!
    private var workspaces: WorkspaceManager!
    private var cache: WindowStateCache!
    private var engine: TilingEngine!
    private var ax: KeyAX!
    private var scratchpad: ScratchpadController!
    private var events: [String] = []
    private var huds: [(caption: String, title: String, failed: Bool)] = []
    private var revived: [(String, ScratchpadAppState)] = []
    private var states: [String: ScratchpadAppState] = [:]
    private var homes: [CGWindowID: ScratchpadID] = [:]
    private var retiles = 0
    private let custom = ScratchpadID(workspace: ScratchpadID.firstCustom)!
    private let other = ScratchpadID(workspace: ScratchpadID.firstCustom + 1)!

    override func setUp() {
        super.setUp()
        let screen = KeyScreen()
        self.screen = screen
        let display = DisplayManager(screenSource: { [screen] })
        workspaces = WorkspaceManager(displayManager: display)
        workspaces.initializeMonitors()
        cache = WindowStateCache()
        engine = TilingEngine(displayManager: display, frameSizingIOFactory: acceptingFrameSizingIOFactory())
        ax = KeyAX()
        let border = FocusBorder()
        scratchpad = ScratchpadController(
            workspaceManager: workspaces, stateCache: cache, accessibility: ax,
            displayManager: display, tilingEngine: engine,
            focusController: FocusStateController(focusBorder: border), focusBorder: border,
            suppressions: SuppressionRegistry())
        scratchpad.screenUnderCursor = { [screen] in screen }
        scratchpad.raiseScrim = { [weak self] in self?.events.append("scrim") }
        scratchpad.retile = { [weak self] prepare, completion in
            self?.retiles += 1
            prepare?()
            completion?()
        }
        scratchpad.homeScratchpad = { [weak self] id in self?.homes[id] }
        scratchpad.scratchpadExists = { [custom, other] id in id.isMain || id == custom || id == other }
        scratchpad.scratchpadName = { [custom] id in id.isMain ? "scratchpad" : id == custom ? "Terminal" : "Notes" }
        scratchpad.scratchpadApps = { [custom, other] id in
            id == custom ? ["term"] : id == other ? ["notes"] : []
        }
        scratchpad.appName = { $0.capitalized }
        scratchpad.appState = { [weak self] in self?.states[$0] ?? .notRunning }
        scratchpad.reviveApp = { [weak self] app, state in self?.revived.append((app, state)) }
        scratchpad.showHUD = { [weak self] caption, title, _, failed in
            self?.huds.append((caption, title, failed))
        }
        events = []
        huds = []
        revived = []
        states = [:]
        homes = [:]
        retiles = 0
    }

    private var workspace: Int { workspaces.workspaceForScreen(screen) }

    @discardableResult
    private func window(_ id: CGWindowID, on workspace: Int, home: ScratchpadID? = nil,
                        floating: Bool = true, inAX: Bool = true) -> KeyWindow {
        let w = KeyWindow(id: id) { [weak self] in self?.events.append($0) }
        workspaces.assignWindow(id, toWorkspace: workspace)
        cache.cachedWindows[id] = w
        cache.windowOwners[id] = w.ownerPID
        cache.knownWindowIDs.insert(id)
        if floating { cache.setFloating(true, window: w) }
        if inAX { ax.windows.append(w) }
        homes[id] = home
        return w
    }

    // MARK: key

    func testTheKeyPutsAnUpLayerAway() {
        window(1, on: custom.workspace, home: custom)
        states["term"] = .onScreen
        scratchpad.pressKey(custom)
        XCTAssertEqual(scratchpad.activeID, custom)

        scratchpad.pressKey(custom)

        XCTAssertNil(scratchpad.activeID)
        XCTAssertTrue(revived.isEmpty, "a put-away launches nothing")
    }

    func testAScratchpadWithNoAppsBeepsAndSaysSo() {
        scratchpad.scratchpadApps = { _ in [] }
        scratchpad.pressKey(custom)
        XCTAssertNil(scratchpad.activeID)
        XCTAssertEqual(huds.map(\.caption), ["TERMINAL"])
        XCTAssertEqual(huds.first?.failed, true)
    }

    func testAnUnknownOrMainIDDoesNothing() {
        let missing = ScratchpadID(workspace: 150)!
        window(1, on: missing.workspace, home: missing)
        scratchpad.pressKey(missing)
        scratchpad.pressKey(.main)
        XCTAssertNil(scratchpad.activeID)
        XCTAssertTrue(huds.isEmpty)
    }

    func testAStrayComesBackAndTheWorkspaceClosesItsGapOnce() {
        window(1, on: custom.workspace, home: custom)
        window(2, on: 3, home: custom, floating: false)
        window(3, on: workspace, home: custom)
        states["term"] = .onScreen

        scratchpad.pressKey(custom)

        XCTAssertEqual(scratchpad.activeID, custom)
        XCTAssertEqual(scratchpad.scratchpad(of: 2), custom, "a stray on a hidden workspace counts")
        XCTAssertEqual(scratchpad.scratchpad(of: 3), custom)
        XCTAssertTrue(scratchpad.isSummoned(2))
        XCTAssertTrue(scratchpad.isSummoned(3))
        XCTAssertEqual(retiles, 1)
        XCTAssertFalse(events.contains("park 3"), "a stray goes straight into the layer, not via the park corner")
    }

    func testStraysLeaveOutHiddenWindowsPreviewsAndOtherApps() {
        window(1, on: 3, home: custom)
        window(2, on: 3, home: custom)
        cache.hiddenWindowIDs.insert(2)
        let preview = window(3, on: 3, home: custom)
        preview.isQuickLookPanel = true
        window(4, on: 3, home: other)
        window(5, on: 3)
        window(6, on: custom.workspace, home: custom)

        let unknown = window(7, on: 3, home: custom)
        cache.knownWindowIDs.remove(unknown.windowID)
        // the position cache keeps only visible windows: strays come from the walk
        cache.cachedWindows = [:]

        XCTAssertEqual(scratchpad.strays(of: custom, in: ax.windows).map(\.windowID), [1])
        XCTAssertEqual(scratchpad.strays(of: .main, in: ax.windows).map(\.windowID), [], "Hypr+S never pulls pins back")
    }

    func testAStrayInMainLeavesMainsTreeForItsScratchpad() {
        let tiled = window(1, on: ScratchpadID.main.workspace, home: custom, floating: false)
        window(2, on: ScratchpadID.main.workspace, floating: false)
        scratchpad.show(.main)
        XCTAssertEqual(Set(engine.windowIDs(inTreeForWorkspace: 0, screen: screen)), [1, 2])
        states["term"] = .onScreen

        scratchpad.pressKey(custom)

        XCTAssertEqual(scratchpad.activeID, custom)
        XCTAssertEqual(scratchpad.scratchpad(of: tiled.windowID), custom)
        XCTAssertEqual(engine.windowIDs(inTreeForWorkspace: 0, screen: screen), [2])
        XCTAssertEqual(engine.windowIDs(inTreeForWorkspace: custom.workspace, screen: screen), [1])
        XCTAssertFalse(scratchpad.isSummoned(2), "main parked in the swap")
    }

    func testAnAppWithAWindowShowsNowAndTheOthersRevive() {
        scratchpad.scratchpadApps = { _ in ["term", "notes"] }
        window(1, on: custom.workspace, home: custom)
        states = ["term": .onScreen, "notes": .notRunning]

        scratchpad.pressKey(custom)

        XCTAssertEqual(scratchpad.activeID, custom)
        XCTAssertEqual(revived.map(\.0), ["notes"])
        XCTAssertEqual(revived.first?.1, .notRunning)
        XCTAssertEqual(scratchpad.pendingSummon?.id, custom, "the revived app's window joins when it comes back")
    }

    func testNothingToShowWaitsAndPutsTheOtherLayerAway() {
        window(1, on: ScratchpadID.main.workspace)
        scratchpad.show(.main)
        states["term"] = .minimized

        scratchpad.pressKey(custom)

        XCTAssertNil(scratchpad.activeID, "main went; this one comes up with its window")
        XCTAssertEqual(scratchpad.pendingSummon?.id, custom)
        XCTAssertEqual(revived.map(\.0), ["term"])
        XCTAssertEqual(revived.first?.1, .minimized)
        XCTAssertEqual(huds.last?.title, "Opening Term…")
    }

    func testASecondPressWhileWaitingOnlySaysSoAgain() {
        states["term"] = .notRunning
        scratchpad.pressKey(custom)
        scratchpad.pressKey(custom)
        XCTAssertEqual(revived.count, 1, "no second launch")
        XCTAssertEqual(huds.count, 2)
    }

    // MARK: pending summon

    func testAReturningMemberBringsTheWaitingLayerUp() {
        let w = window(1, on: custom.workspace, home: custom, inAX: false)
        states["term"] = .minimized
        scratchpad.pressKey(custom)
        XCTAssertNil(scratchpad.activeID)

        ax.windows.append(w)
        scratchpad.noteDiscovery(goneIDs: [], returned: [w])

        XCTAssertEqual(scratchpad.activeID, custom)
        XCTAssertTrue(scratchpad.isSummoned(1))
        XCTAssertEqual(scratchpad.pendingSummon?.id, custom, "another revived app's window may still come")
    }

    func testAReturningStrayJoinsTheWaitingLayer() {
        let w = window(1, on: 3, home: custom, inAX: false)
        states["term"] = .appHidden
        scratchpad.pressKey(custom)

        ax.windows.append(w)
        scratchpad.noteDiscovery(goneIDs: [], returned: [w])

        XCTAssertEqual(scratchpad.activeID, custom)
        XCTAssertEqual(scratchpad.scratchpad(of: 1), custom)
        XCTAssertTrue(scratchpad.isSummoned(1))
    }

    func testAReturningStrayJoinsALayerAlreadyUp() {
        scratchpad.scratchpadApps = { _ in ["term", "notes"] }
        window(1, on: custom.workspace, home: custom)
        let late = window(2, on: 3, home: custom, inAX: false)
        states = ["term": .onScreen, "notes": .minimized]
        scratchpad.pressKey(custom)

        ax.windows.append(late)
        scratchpad.noteDiscovery(goneIDs: [], returned: [late])

        XCTAssertEqual(scratchpad.scratchpad(of: 2), custom)
        XCTAssertTrue(scratchpad.isSummoned(2))
    }

    func testAPutAwayEndsTheWait() {
        let w = window(1, on: custom.workspace, home: custom, inAX: false)
        window(9, on: ScratchpadID.main.workspace)
        states["term"] = .minimized
        scratchpad.pressKey(custom)
        scratchpad.show(.main)
        scratchpad.hide(reason: .toggle)

        ax.windows.append(w)
        scratchpad.noteDiscovery(goneIDs: [], returned: [w])

        XCTAssertNil(scratchpad.activeID, "a late window does not bring the layer back")
    }

    func testWithoutAWaitAReturningMemberParks() {
        let w = window(1, on: custom.workspace, home: custom)
        events = []
        scratchpad.noteDiscovery(goneIDs: [], returned: [w])
        XCTAssertNil(scratchpad.activeID)
        XCTAssertTrue(events.contains("park 1"))
    }

    // MARK: empty layer

    func testMainWithOnlyMinimizedMembersShowsNoScrim() {
        window(1, on: ScratchpadID.main.workspace, inAX: false)
        scratchpad.show(.main)
        XCTAssertNil(scratchpad.activeID)
        XCTAssertFalse(events.contains("scrim"))
    }

    func testASwapToALayerWithNothingOnScreenLeavesTheUpOne() {
        window(1, on: ScratchpadID.main.workspace)
        window(2, on: custom.workspace, inAX: false)
        scratchpad.show(.main)
        events = []

        scratchpad.show(custom)

        XCTAssertEqual(scratchpad.activeID, .main)
        XCTAssertTrue(scratchpad.isSummoned(1))
        XCTAssertFalse(events.contains("park 1"))
    }

    // MARK: activation

    func testALaunchingAppOfTheLayerDoesNotDismissIt() {
        window(1, on: custom.workspace, home: custom)
        scratchpad.scratchpadApps = { _ in ["term", "notes"] }
        scratchpad.show(custom)
        // past the show grace
        Thread.sleep(forTimeInterval: 0.8)

        scratchpad.noteAppActivation(pid: 4242, bundleID: "notes")
        XCTAssertEqual(scratchpad.activeID, custom)

        scratchpad.noteAppActivation(pid: 4243, bundleID: "mail")
        XCTAssertNil(scratchpad.activeID, "any other app still dismisses it")
    }

    // MARK: homes

    // the position cache keeps only visible windows. a parked floater of a
    // deleted scratchpad still comes back on screen
    func testAParkedFloaterOutsideThePositionCacheIsPlacedOnRelease() {
        window(1, on: custom.workspace, home: custom)
        window(2, on: custom.workspace, home: custom)
        scratchpad.isNeverTile = { $0.windowID == 1 }
        cache.cachedWindows = [:]
        homes = [:]
        events = []

        scratchpad.reconcileHomes()

        XCTAssertEqual(workspaces.workspaceFor(1), workspace)
        XCTAssertTrue(events.contains("place 1"), "a never-tile floater is placed on the workspace")
        XCTAssertEqual(workspaces.workspaceFor(2), workspace)
        XCTAssertFalse(cache.floatingWindowIDs.contains(2), "any other one tiles there, as an eject does")
    }

    func testAParkedMemberOutsideThePositionCacheMovesWithItsApp() {
        window(1, on: custom.workspace, home: custom)
        window(2, on: other.workspace, home: other)
        scratchpad.show(other)
        cache.cachedWindows = [:]
        homes[1] = other

        scratchpad.reconcileHomes()

        XCTAssertEqual(scratchpad.scratchpad(of: 1), other)
        XCTAssertTrue(scratchpad.isSummoned(1), "it joins the layer it now lives in")
    }

    // MARK: send

    func testShiftSOnAWorkspaceWindowGoesToItsCustomScratchpad() {
        let w = window(1, on: workspace, home: custom, floating: false)
        scratchpad.currentFocusedWindow = { w }

        scratchpad.sendFocusedWindow()

        XCTAssertEqual(scratchpad.scratchpad(of: 1), custom)
        XCTAssertNil(scratchpad.activeID, "parked, with the banner")
        XCTAssertEqual(scratchpad.sendBanner(custom), "→ Terminal")
        XCTAssertEqual(scratchpad.sendBanner(.main), "→ scratchpad")
    }

    func testShiftSOnAWindowWithNoCustomHomeGoesToMain() {
        let w = window(1, on: workspace)
        scratchpad.currentFocusedWindow = { w }
        scratchpad.sendFocusedWindow()
        XCTAssertEqual(scratchpad.scratchpad(of: 1), .main)
    }

    func testShiftSOnAMemberAtHomeEjectsIt() {
        let w = window(1, on: custom.workspace, home: custom)
        scratchpad.show(custom)
        scratchpad.currentFocusedWindow = { w }

        scratchpad.sendFocusedWindow()

        XCTAssertEqual(workspaces.workspaceFor(1), workspace)
        XCTAssertNil(scratchpad.activeID)
    }

    func testShiftSOnAMemberOfAnotherScratchpadSendsItHome() {
        let w = window(1, on: ScratchpadID.main.workspace, home: custom)
        window(2, on: ScratchpadID.main.workspace)
        scratchpad.show(.main)
        scratchpad.currentFocusedWindow = { w }

        scratchpad.sendFocusedWindow()

        XCTAssertEqual(scratchpad.scratchpad(of: 1), custom)
        XCTAssertFalse(scratchpad.isSummoned(1))
        XCTAssertEqual(scratchpad.activeID, .main, "main stays up while it has members")
        XCTAssertTrue(scratchpad.isSummoned(2))
    }

    func testShiftSOnAParkedMemberRefuses() {
        let w = window(1, on: custom.workspace, home: custom)
        scratchpad.currentFocusedWindow = { w }
        scratchpad.sendFocusedWindow()
        XCTAssertEqual(scratchpad.scratchpad(of: 1), custom)
    }
}
