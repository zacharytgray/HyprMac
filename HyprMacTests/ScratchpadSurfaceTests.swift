import XCTest
@testable import HyprMac

// what custom scratchpads look like from outside the layer: state.json, the
// state dump, the overview footer and the Hypr+K row.
// a user with no custom scratchpad sees each exactly as before.

final class ScratchpadSurfaceTests: XCTestCase {
    private typealias Input = StatusSnapshot.Input

    private func input(focused: CGWindowID = 11, custom: [Input.Custom] = [],
                       visibleCustom: Int? = nil) -> Input {
        Input(screens: [.init(name: "DELL", visibleWorkspace: 4)],
              homeScreens: Dictionary(uniqueKeysWithValues: Constants.workspaceRange.map { ($0, "DELL") }),
              assigned: [4: [11]],
              scratchpad: [90],
              scratchpadVisible: false,
              customScratchpads: custom,
              visibleCustomScratchpad: visibleCustom,
              hidden: [102],
              floating: [],
              focusedWindowID: focused,
              cursorScreen: "DELL",
              apps: [11: .init(name: "Ghostty", bundleID: "com.mitchellh.ghostty"),
                     90: .init(name: "Notes", bundleID: "com.apple.Notes"),
                     101: .init(name: "Terminal", bundleID: "com.apple.Terminal")],
              names: [:])
    }

    private func object(_ snapshot: StatusSnapshot) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
    }

    // MARK: state.json

    func testNoCustomScratchpadWritesNoKey() throws {
        let snapshot = StatusSnapshot.build(input())
        XCTAssertNil(snapshot.scratchpads)
        XCTAssertNil(try object(snapshot)["scratchpads"])
        XCTAssertEqual(Set(try object(snapshot).keys),
                       ["version", "focusedWorkspace", "focusedMonitor", "monitors", "workspaces",
                        "scratchpad", "scratchpadVisible"])
    }

    func testACustomScratchpadIsListedWithoutHiddenWindows() throws {
        let snapshot = StatusSnapshot.build(input(custom: [.init(id: 101, name: "Term", members: [101, 102])]))
        XCTAssertEqual(snapshot.scratchpads, [
            .init(id: 101, name: "Term", visible: false,
                  windows: [.init(id: 101, app: "Terminal", bundleID: "com.apple.Terminal")]),
        ])
        XCTAssertEqual(snapshot.version, 1)
        XCTAssertFalse(snapshot.scratchpadVisible, "scratchpadVisible keeps meaning main")
        let listed = try XCTUnwrap(try object(snapshot)["scratchpads"] as? [[String: Any]])
        XCTAssertEqual(Set(listed.first?.keys ?? [:].keys), ["id", "name", "visible", "windows"])
    }

    func testFocusInTheCustomLayerThatIsUpCounts() {
        let custom = [Input.Custom(id: 101, name: "Term", members: [101])]
        let up = StatusSnapshot.build(input(focused: 101, custom: custom, visibleCustom: 101))
        XCTAssertEqual(up.scratchpads?.first?.visible, true)
        XCTAssertEqual(up.focusedMonitor, "DELL")
        let down = StatusSnapshot.build(input(focused: 101, custom: custom))
        XCTAssertEqual(down.scratchpads?.first?.visible, false)
    }

    // MARK: state dump

    private func dump(assignments: [CGWindowID: Int], custom: [Int], visible: Int? = nil) -> [String] {
        StateDumpFormatter(screens: [], homeScreenNames: [:], visibleWorkspaces: [],
                           assignments: assignments, hidden: [7], reserved: [], floating: [5],
                           trees: [:], scratchpad: [1], customScratchpads: custom,
                           visibleScratchpad: visible, knownCount: 3).lines()
    }

    func testTheDumpHasALinePerCustomScratchpad() {
        let lines = dump(assignments: [1: 0, 5: 101, 7: 101, 9: 105], custom: [101, 102], visible: 101)
        XCTAssertTrue(lines.contains("scratchpad=[1]"))
        XCTAssertTrue(lines.contains("scratchpad101=[5, 7] visible=true hidden=[7] floating=[5]"))
        XCTAssertTrue(lines.contains("scratchpad102=[] visible=false hidden=[] floating=[]"))
        XCTAssertTrue(lines.contains("scratchpad105=[9] visible=false hidden=[] floating=[]"),
                      "a window left on a deleted scratchpad's number still shows")
        let main = lines.firstIndex(of: "scratchpad=[1]") ?? .max
        let first = lines.firstIndex { $0.hasPrefix("scratchpad101=") } ?? .min
        XCTAssertLessThan(main, first)
    }

    func testTheDumpWithNoCustomScratchpadIsUnchanged() {
        XCTAssertFalse(dump(assignments: [1: 0], custom: []).contains { $0.hasPrefix("scratchpad1") })
    }

    // MARK: overview

    private func window(_ id: CGWindowID, _ app: String) -> WorkspaceWindowSnapshot {
        WorkspaceWindowSnapshot(id: id, title: "\(app) window", bundleID: "com.example.\(app)", appName: app,
                                normalizedFrame: CGRect(x: 0, y: 0, width: 1, height: 1), isFloating: false)
    }

    func testTheFooterGrowsByOneRowPerCustomGroup() {
        // tall enough that the 320 floor does not hide the footer
        let cards = Constants.workspaceRange.map {
            WorkspaceSnapshot(id: $0, monitorID: 1, monitorName: "Studio", isActive: false, windows: [window(CGWindowID($0), "App")])
        }
        let none = WorkspaceOverviewPresentation.overviewHeight(snapshots: cards, scratchpadCount: 0, maximum: 2000)
        let main = WorkspaceOverviewPresentation.overviewHeight(snapshots: cards, scratchpadCount: 1, maximum: 2000)
        let both = WorkspaceOverviewPresentation.overviewHeight(snapshots: cards, scratchpadCount: 1,
                                                                customScratchpadGroups: 2, maximum: 2000)
        let customOnly = WorkspaceOverviewPresentation.overviewHeight(snapshots: cards, scratchpadCount: 0,
                                                                      customScratchpadGroups: 1, maximum: 2000)
        XCTAssertEqual(main - none, 62, "main alone is as before")
        XCTAssertEqual(both - main, 88)
        XCTAssertEqual(customOnly, main)
    }

    func testSearchKeepsMatchingWindowsAndWholeGroupsByName() {
        let groups = [ScratchpadOverviewGroup(id: 101, name: "Terminal", windows: [window(1, "Ghostty"), window(2, "Notes")]),
                      ScratchpadOverviewGroup(id: 102, name: "Chat", windows: [window(3, "Messages")])]
        XCTAssertEqual(WorkspaceOverviewPresentation.filteredScratchpadGroups(groups, query: ""), groups)
        XCTAssertEqual(WorkspaceOverviewPresentation.filteredScratchpadGroups(groups, query: "notes").map(\.id), [101])
        XCTAssertEqual(WorkspaceOverviewPresentation.filteredScratchpadGroups(groups, query: "notes")
            .first?.windows.map(\.id), [2])
        XCTAssertEqual(WorkspaceOverviewPresentation.filteredScratchpadGroups(groups, query: "termin")
            .first?.windows.map(\.id), [1, 2], "the name matches the whole group")
        XCTAssertEqual(WorkspaceOverviewPresentation.filteredScratchpadGroups(groups, query: "zzz"), [])
    }

    // MARK: Hypr+K

    func testTheKeyReadsToggleAndItsName() throws {
        let binds = Keybind.defaults + [Keybind(keyCode: 17, modifiers: .hypr, action: .toggleCustomScratchpad(101))]
        let sections = KeybindOverlayContent.sections(
            for: binds, filter: "", scratchpadTilesSentWindows: true,
            scratchpads: [ScratchpadDefinition(id: 101, name: "Terminal")])
        let window = try XCTUnwrap(sections.first { $0.category == .windowManagement })
        let row = try XCTUnwrap(window.rows.first { $0.description == "Toggle Terminal" })
        XCTAssertTrue(row.isFloating, "the ○ marker, as Toggle Scratchpad has")
        let keyed = Keybind(keyCode: 17, modifiers: .hypr, action: .toggleCustomScratchpad(102))
        XCTAssertEqual(keyed.actionDescription(scratchpads: []), "Toggle Scratchpad 2",
                       "a scratchpad with no definition reads as its placeholder")
    }
}
