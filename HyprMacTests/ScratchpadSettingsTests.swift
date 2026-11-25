import XCTest
@testable import HyprMac

// the Scratchpads cards and Pin apps read one list of rules, so a pin shows
// on both sides (owner call: pinning and membership are one thing)
final class ScratchpadSettingsTests: XCTestCase {
    private let terminal = ScratchpadDefinition(id: 101, name: "Terminal")
    private let notes = ScratchpadDefinition(id: 102, name: "Notes")
    private var custom: ScratchpadID { ScratchpadID(workspace: 101)! }

    private func rule(_ bundleID: String, _ workspace: Int) -> WindowRule {
        WindowRule(bundleID: bundleID, workspace: workspace)
    }

    func testACardListsTheAppsWhoseHomeIsItsScratchpad() {
        let rules = [rule("term", 101), rule("slack", 3), rule("mail", 0), rule("ghostty", 101)]
        XCTAssertEqual(ScratchpadSettings.apps(in: custom, rules: rules), ["term", "ghostty"])
        XCTAssertEqual(ScratchpadSettings.apps(in: .main, rules: rules), ["mail"])
    }

    func testTheFirstRuleWinsForAnAppWithTwo() {
        let rules = [rule("term", 3), rule("term", 101)]
        XCTAssertEqual(ScratchpadSettings.apps(in: custom, rules: rules), [])
    }

    func testOpensOnListsMainThenCustomByNameThenWorkspaces() {
        let options = ScratchpadSettings.homeOptions(scratchpads: [terminal, notes],
                                                     workspaceNames: ["3": "Chat"])
        XCTAssertEqual(options.count, 3 + 1 + 10)
        XCTAssertEqual(options[0]?.value, 0)
        XCTAssertEqual(options[0]?.label, "Main scratchpad")
        XCTAssertEqual(options[1]?.label, "Terminal")
        XCTAssertEqual(options[2]?.value, 102)
        XCTAssertNil(options[3], "a divider before the workspaces")
        XCTAssertEqual(options[4]?.label, "Workspace 1")
        XCTAssertEqual(options[6]?.label, "Chat")
    }

    func testAddingSplitsNewAppsFromAppsHomedElsewhere() {
        let rules = [rule("slack", 3), rule("term", 101), rule("odd", 50)]
        let plan = ScratchpadSettings.planAdding(["mail", "slack", "term", "odd", "mail"],
                                                 to: .scratchpad(custom), rules: rules)
        // a rule naming no real home (a hand edit) pins nothing, so it just joins
        XCTAssertEqual(plan.add, ["mail", "odd"])
        XCTAssertEqual(plan.move, [.init(bundleID: "slack", from: .workspace(3))])
    }

    func testTheMoveQuestionNamesTheAppAndBothHomes() {
        XCTAssertEqual(ScratchpadSettings.moveQuestion(apps: [("Slack", "Workspace 3")], to: "Terminal"),
                       "Slack is pinned to Workspace 3. Move it to Terminal?")
        XCTAssertNil(ScratchpadSettings.moveDetail(apps: [("Slack", "Workspace 3")]))

        let two = [("Slack", "Workspace 3"), ("Mail", "the main scratchpad")]
        XCTAssertEqual(ScratchpadSettings.moveQuestion(apps: two, to: "Terminal"),
                       "Slack and Mail are pinned elsewhere. Move them to Terminal?")
        XCTAssertEqual(ScratchpadSettings.moveDetail(apps: two),
                       "Slack: Workspace 3\nMail: the main scratchpad")
    }

    func testHomeNames() {
        let list = [terminal]
        XCTAssertEqual(ScratchpadSettings.homeName(.workspace(3), scratchpads: list, workspaceNames: [:]),
                       "Workspace 3")
        XCTAssertEqual(ScratchpadSettings.homeName(.scratchpad(.main), scratchpads: list, workspaceNames: [:]),
                       "the main scratchpad")
        XCTAssertEqual(ScratchpadSettings.homeName(.scratchpad(custom), scratchpads: list, workspaceNames: [:]),
                       "Terminal")
        XCTAssertEqual(ScratchpadSettings.name(of: 103, in: list), "Scratchpad 3")
    }

    func testDeleteText() {
        XCTAssertEqual(ScratchpadSettings.deleteQuestion(name: "Terminal"), "Delete Terminal?")
        XCTAssertEqual(ScratchpadSettings.deleteDetail(hasApps: true, hasKey: false),
                       "Its windows go back to your workspaces and its apps are unpinned.")
        XCTAssertEqual(ScratchpadSettings.deleteDetail(hasApps: false, hasKey: true), "Its key is removed.")
        XCTAssertNil(ScratchpadSettings.deleteDetail(hasApps: false, hasKey: false))
        XCTAssertEqual(ScratchpadSettings.listed(["A", "B", "C"]), "A, B and C")
    }
}
