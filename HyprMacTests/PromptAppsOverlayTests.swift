import XCTest
@testable import HyprMac

final class BackgroundWindowHistoryTests: XCTestCase {
    private typealias App = BackgroundWindowHistory.App
    private let display = CGRect(x: 0, y: 0, width: 2560, height: 1440)
    private let helper = App(bundleID: "com.example.helper", name: "Helper")
    private let other = App(bundleID: "com.example.other", name: "Other")
    private var history = BackgroundWindowHistory()
    private var windows: [CGWindowID: StackedWindow] = [:]
    private var apps: [pid_t: App] = [:]
    private var described: [[CGWindowID]] = []

    override func setUp() {
        apps = [10: helper, 20: other, 30: App(bundleID: "com.apple.SecurityAgent", name: "SecurityAgent")]
        tick(at: 0)
    }

    private func window(_ id: CGWindowID, pid: pid_t, layer: Int = 8,
                        size: CGSize = CGSize(width: 455, height: 251), alpha: CGFloat = 1) -> StackedWindow {
        StackedWindow(windowID: id, ownerPID: pid, layer: layer,
                      bounds: CGRect(origin: CGPoint(x: 100, y: 100), size: size), alpha: alpha)
    }

    private func tick(at now: TimeInterval, _ on: StackedWindow...) {
        windows = Dictionary(uniqueKeysWithValues: on.map { ($0.windowID, $0) })
        history.tick(listed: on.map(\.windowID), now: now, displays: { [display] in [display] },
                     describe: { ids in self.described.append(ids); return ids.compactMap { self.windows[$0] } },
                     app: { self.apps[$0] })
    }

    func testAPromptIsKeptAfterItCloses() {
        tick(at: 1, window(5, pid: 10))
        XCTAssertEqual(history.recent(now: 1).map(\.app), [helper])
        XCTAssertNil(history.recent(now: 1)[0].closedAt)
        tick(at: 4)
        XCTAssertEqual(history.recent(now: 12)[0].closedAt, 4)
        XCTAssertTrue(history.recent(now: 4 + BackgroundWindowHistory.keptFor + 1).isEmpty)
    }

    func testAWindowIsDescribedOnce() {
        for now in 1...4 { tick(at: TimeInterval(now), window(5, pid: 10)) }
        XCTAssertEqual(described, [[5]])
    }

    func testWhatWasOpenBeforeIsNotNoted() {
        history = BackgroundWindowHistory()
        tick(at: 1, window(5, pid: 10))
        tick(at: 2, window(5, pid: 10))
        XCTAssertTrue(history.recent(now: 2).isEmpty)
    }

    func testTheNewestAppIsFirstAndAnAppIsListedOnce() {
        tick(at: 1, window(5, pid: 10))
        tick(at: 2, window(5, pid: 10), window(6, pid: 20))
        XCTAssertEqual(history.recent(now: 2).map(\.app), [other, helper])
        tick(at: 3, window(5, pid: 10), window(7, pid: 10))
        XCTAssertEqual(history.recent(now: 3).map(\.app), [helper, other])
        // one of its two windows is still there
        tick(at: 4, window(5, pid: 10))
        XCTAssertNil(history.recent(now: 4)[0].closedAt)
    }

    func testOnlyAFewAppsAreKept() {
        for index in 0..<8 {
            let pid = pid_t(100 + index)
            apps[pid] = App(bundleID: "com.example.\(index)", name: "\(index)")
            tick(at: TimeInterval(index + 1), window(CGWindowID(50 + index), pid: pid))
        }
        XCTAssertEqual(history.recent(now: 9).map(\.app.name), ["7", "6", "5", "4", "3"])
    }

    func testRegularAppsMacOSPromptsMenusAndOverlaysAreLeftOut() {
        tick(at: 1, window(5, pid: 99), window(6, pid: 30), window(7, pid: 10, layer: 101),
             window(8, pid: 10, layer: 25), window(9, pid: 20, size: display.size))
        XCTAssertTrue(history.recent(now: 1).isEmpty)
    }

    func testAWindowThatFadesInOrGrowsIsNoted() {
        tick(at: 1, window(5, pid: 10, alpha: 0))
        tick(at: 2, window(5, pid: 10, size: CGSize(width: 1, height: 1)))
        XCTAssertTrue(history.recent(now: 2).isEmpty)
        tick(at: 3, window(5, pid: 10))
        XCTAssertEqual(history.recent(now: 3).map(\.app), [helper])
    }

    func testAWindowThatStaysTinyIsLetGo() {
        for now in 1...10 { tick(at: TimeInterval(now), window(5, pid: 10, size: CGSize(width: 1, height: 1))) }
        XCTAssertEqual(described.count, BackgroundWindowHistory.looks)
    }
}

final class PromptAppsOverlayTests: XCTestCase {
    private func row(_ id: String, added: Bool = false) -> PromptAppsOverlayModel.Row {
        .init(bundleID: id, name: id, isOpen: false, when: "just closed", isAdded: added)
    }

    func testReturnAddsAnAppOrTakesItOff() {
        let model = PromptAppsOverlayModel(rows: [row("a"), row("b", added: true)])
        XCTAssertEqual(model.change, .add(bundleID: "a"))
        model.move(1)
        XCTAssertEqual(model.change, .remove(bundleID: "b"))
        model.move(1)
        XCTAssertEqual(model.selection, 0)
        model.move(-1)
        XCTAssertEqual(model.selection, 1)
    }

    func testWithNoAppsThereIsNothingToApply() {
        let model = PromptAppsOverlayModel(rows: [])
        model.move(1)
        XCTAssertNil(model.change)
        XCTAssertNil(model.actionLabel)
    }

    func testWhenItClosed() {
        func when(_ ago: TimeInterval?) -> String { PromptAppsOverlayModel.when(closedAt: ago.map { 1000 - $0 }, now: 1000) }
        XCTAssertEqual(when(nil), "open now")
        XCTAssertEqual(when(0.5), "just closed")
        XCTAssertEqual(when(8), "closed 8 seconds ago")
        XCTAssertEqual(when(75), "closed a minute ago")
        XCTAssertEqual(when(200), "closed 3 minutes ago")
    }

    private func shown(_ rows: [PromptAppsOverlayModel.Row]) -> (PromptAppsOverlayController, () -> [String]) {
        let controller = PromptAppsOverlayController()
        var log: [String] = []
        controller.perform = { log.append("\($0)") }
        controller.show(PromptAppsOverlayModel(rows: rows), keys: [], over: nil, frontPID: 4242) {
            log.append("focus")
        }
        return (controller, { log })
    }

    func testReturnGivesFocusBackAndApplies() {
        let (controller, log) = shown([row("a"), row("b")])
        XCTAssertTrue(controller.press(125))
        XCTAssertTrue(controller.press(36))
        XCTAssertFalse(controller.isShowing)
        XCTAssertEqual(log(), ["focus", "\(PromptAppsOverlayModel.Change.add(bundleID: "b"))"])
    }

    func testEscapeChangesNothingAndOtherKeysPass() {
        let (controller, log) = shown([row("a")])
        XCTAssertFalse(controller.press(0))
        XCTAssertTrue(controller.press(53))
        XCTAssertFalse(controller.isShowing)
        XCTAssertEqual(log(), ["focus"])
    }

    func testMovingOnClosesItAndLeavesFocus() {
        let (controller, log) = shown([row("a")])
        controller.noteAppActivated(pid: 4242)
        controller.noteAppActivated(pid: getpid())
        XCTAssertTrue(controller.isShowing)
        controller.noteAppActivated(pid: 777)
        XCTAssertFalse(controller.isShowing)
        XCTAssertTrue(log().isEmpty)
    }

    func testTheCardIsAboveEveryPromptItLists() {
        XCTAssertGreaterThan(PromptAppsOverlayController.level.rawValue, BackgroundWindowHistory.layers.upperBound)
        XCTAssertGreaterThan(PromptAppsOverlayController.level.rawValue, NSWindow.Level.modalPanel.rawValue)
    }

    func testTheKey() {
        let bind = Keybind(keyCode: 34, modifiers: [.hypr, .shift], action: .showPromptApps)
        XCTAssertTrue(Keybind.defaults.contains(bind))
        XCTAssertTrue(UserConfig.mergeNewDefaults(saved: []).contains(bind))
        let mine = Keybind(keyCode: 34, modifiers: [.hypr, .shift], action: .toggleFloating)
        XCTAssertFalse(UserConfig.mergeNewDefaults(saved: [mine]).contains { $0.action == .showPromptApps })
        XCTAssertTrue(HotkeyManager.ignoresAutorepeat(.showPromptApps))
        XCTAssertFalse(ActionPolicy.cancelsPendingRecovery(.showPromptApps))
        XCTAssertFalse(WindowManager.actionTouchesWindow(.showPromptApps))
    }
}
