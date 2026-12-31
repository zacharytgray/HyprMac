import XCTest
@testable import HyprMac

final class FocusedDisplayMoverTests: XCTestCase {
    private let main = CGRect(x: 0, y: 0, width: 2560, height: 1440)
    private let left = CGRect(x: -2560, y: 0, width: 2560, height: 1440)
    private let laptop = CGRect(x: 2560, y: 200, width: 1440, height: 900)

    private func origin(_ frame: CGRect, on target: CGRect) -> CGPoint? {
        FocusedDisplayMover.origin(of: frame, on: target, displays: [main, left, laptop])
    }

    func testAPromptKeepsItsPlaceOnTheOtherDisplay() {
        let prompt = CGRect(x: 1058, y: 559, width: 455, height: 251)
        XCTAssertEqual(origin(prompt, on: left), CGPoint(x: -1502, y: 559))
        let centered = CGRect(x: 1080, y: 620, width: 400, height: 200)
        XCTAssertEqual(origin(centered, on: laptop), CGPoint(x: 2560 + 520, y: 200 + 350))
    }

    func testAPromptOnTheRightDisplayOrOnNoneStays() {
        XCTAssertNil(origin(CGRect(x: 1058, y: 559, width: 455, height: 251), on: main))
        XCTAssertNil(origin(CGRect(x: 0, y: 9000, width: 455, height: 251), on: main))
    }

    func testAPromptAtTheEdgeStaysWhole() {
        let corner = CGRect(x: 2160, y: 1240, width: 400, height: 200)
        XCTAssertEqual(origin(corner, on: laptop), CGPoint(x: 4000 - 400, y: 1100 - 200))
    }

    private final class Desk {
        var frame: CGRect?
        var target: CGRect?
        var title: String?
        var pending: [() -> Void] = []
        var moves: [CGPoint] = []
        let mover = FocusedDisplayMover()
        let window = AXUIElementCreateApplication(getpid())

        init(frame: CGRect?, target: CGRect?, displays: [CGRect]) {
            self.frame = frame
            self.target = target
            mover.displays = { displays }
            mover.target = { [unowned self] in self.target }
            mover.bundleIDOf = { _ in "com.example.admin" }
            mover.titleOf = { [unowned self] _ in self.title }
            mover.covers = { _, _ in true }
            mover.frameOf = { [unowned self] _ in self.frame }
            mover.move = { [unowned self] _, point in
                self.moves.append(point)
                self.frame?.origin = point
                return .success
            }
            mover.schedule = { [unowned self] _, work in self.pending.append(work) }
        }

        func runPending() { let work = pending; pending = []; work.forEach { $0() } }
    }

    private let prompt = CGRect(x: 1058, y: 559, width: 455, height: 251)

    func testAPromptMovesOnce() {
        let desk = Desk(frame: prompt, target: left, displays: [main, left])
        desk.mover.windowOpened(desk.window)
        desk.runPending()
        XCTAssertEqual(desk.moves, [CGPoint(x: -1502, y: 559)])
    }

    // the app centers its window after the event, on its own choice of display
    func testAPromptPlacedLateMovesAgain() {
        let desk = Desk(frame: prompt, target: left, displays: [main, left])
        desk.mover.windowOpened(desk.window)
        desk.frame = prompt
        // the prompt has focus by now. where it was asked for still counts
        desk.target = main
        desk.runPending()
        XCTAssertEqual(desk.moves, [CGPoint(x: -1502, y: 559), CGPoint(x: -1502, y: 559)])
    }

    func testTinyAndUnreadableWindowsAndNoDisplayMoveNothing() {
        let tiny = Desk(frame: CGRect(x: 100, y: 100, width: 40, height: 40), target: left, displays: [main, left])
        let gone = Desk(frame: nil, target: left, displays: [main, left])
        let nowhere = Desk(frame: prompt, target: nil, displays: [main, left])
        for desk in [tiny, gone, nowhere] {
            desk.mover.windowOpened(desk.window)
            desk.runPending()
            XCTAssertEqual(desk.moves, [])
        }
    }

    // an app can name its window a moment after it opens
    func testAWindowIsAskedAboutAgainWhenItsTitleArrives() {
        let desk = Desk(frame: prompt, target: left, displays: [main, left])
        desk.mover.covers = { id, title in id == "com.example.admin" && title() == "Sign in" }
        desk.mover.windowOpened(desk.window)
        XCTAssertEqual(desk.moves, [])
        desk.title = "Sign in"
        desk.runPending()
        XCTAssertEqual(desk.moves, [CGPoint(x: -1502, y: 559)])
    }

    func testAWindowNoRuleCoversStays() {
        let desk = Desk(frame: prompt, target: left, displays: [main, left])
        desk.mover.covers = { _, _ in false }
        desk.mover.windowOpened(desk.window)
        desk.runPending()
        XCTAssertEqual(desk.moves, [])
    }
}

/// Where the windows of a float rule open.
final class OpensOnFocusedDisplayTests: XCTestCase {
    private let config = UserConfig.shared
    private var before: (Set<String>, [FloatingRule], [String], Bool)!
    private let app = "com.example.app"

    override func setUp() {
        before = (config.excludedBundleIDs, config.floatingRules, config.focusedDisplayApps,
                  config.passwordPromptsOnFocusedDisplay)
        config.excludedBundleIDs = []
        config.floatingRules = []
        config.focusedDisplayApps = []
        config.passwordPromptsOnFocusedDisplay = false
    }

    override func tearDown() {
        (config.excludedBundleIDs, config.floatingRules, config.focusedDisplayApps,
         config.passwordPromptsOnFocusedDisplay) = before
    }

    private func opens(_ title: String? = nil) -> Bool { config.opensOnFocusedDisplay(bundleID: app, title: { title }) }
    private var rows: [FloatingRuleRow] {
        FloatingRuleRow.rows(excludedBundleIDs: config.excludedBundleIDs, rules: config.floatingRules)
    }

    func testTheCardMakesAFloatRule() {
        for id in [app, app, "", Bundle.main.bundleIdentifier ?? ""] { config.setOpensOnFocusedDisplay(true, app: id) }
        XCTAssertEqual(config.excludedBundleIDs, [app])
        XCTAssertEqual(config.focusedDisplayApps, [app])
        XCTAssertTrue(opens())
        XCTAssertEqual(config.focusedDisplayBundleIDs, [app])
        config.setOpensOnFocusedDisplay(false, app: app)
        XCTAssertFalse(opens())
        XCTAssertEqual(config.excludedBundleIDs, [app], "it may have floated before")
    }

    func testTheSwitchOnAnAppRowAndRemovingIt() {
        config.addAlwaysFloatApp(app)
        XCTAssertFalse(config.opensOnFocusedDisplay(rows[0]))
        config.setOpensOnFocusedDisplay(true, for: rows[0])
        XCTAssertTrue(config.opensOnFocusedDisplay(rows[0]))
        // tiled, it has no say. floated again, it is as it was
        config.setAction(.tile, for: rows[0])
        XCTAssertFalse(opens())
        XCTAssertEqual(config.focusedDisplayBundleIDs, [])
        config.setAction(.float, for: rows[0])
        XCTAssertTrue(opens())
        config.remove(rows[0])
        XCTAssertEqual(config.focusedDisplayApps, [])
        config.addAlwaysFloatApp(app)
        XCTAssertFalse(opens(), "a new rule starts over")
    }

    func testTheRuleThatDecidesTheWindowDecidesWhereItOpens() {
        config.setOpensOnFocusedDisplay(true, app: app)
        config.addFloatingRule(FloatingRule(bundleID: app, action: .float, match: .titleIs("Calendar")))
        XCTAssertFalse(opens("Calendar"))
        XCTAssertTrue(opens("Inbox"))
        config.setOpensOnFocusedDisplay(true, for: rows[1])
        XCTAssertTrue(opens("Calendar"))
        // the same rule made again from Hypr+I keeps it
        config.addFloatingRule(FloatingRule(bundleID: app, action: .float, match: .titleIs("Calendar")))
        XCTAssertTrue(opens("Calendar"))
        config.setOpensOnFocusedDisplay(false, for: rows[1])
        XCTAssertFalse(opens("Calendar"))
    }

    func testPasswordPromptsAreWatchedOnlyWhenOn() {
        XCTAssertEqual(config.focusedDisplayBundleIDs, [])
        config.passwordPromptsOnFocusedDisplay = true
        XCTAssertEqual(config.focusedDisplayBundleIDs, FocusedDisplayMover.systemBundleIDs)
    }

    func testTheRuleInTheFile() throws {
        var rule = FloatingRule(bundleID: app, action: .float, match: .titleIs("x"))
        func json(_ rule: FloatingRule) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return String(decoding: try encoder.encode(rule), as: UTF8.self)
        }
        XCTAssertEqual(try json(rule), #"{"action":"float","bundleID":"com.example.app","match":{"titleIs":"x"}}"#)
        rule.opensOnFocusedDisplay = true
        XCTAssertEqual(try json(rule), #"{"action":"float","bundleID":"com.example.app","match":{"titleIs":"x"},"opensOn":"focusedDisplay"}"#)
        XCTAssertEqual(try JSONDecoder().decode(FloatingRule.self, from: Data(json(rule).utf8)), rule)
        // a place from a later build, or a wrong type
        for odd in [#""moon""#, "3", "null"] {
            let data = Data(#"{"action":"float","bundleID":"com.example.app","opensOn":\#(odd)}"#.utf8)
            XCTAssertEqual(try JSONDecoder().decode(FloatingRule.self, from: data), FloatingRule(bundleID: app, action: .float))
        }
    }
}
