import XCTest
@testable import HyprMac

final class WorkspaceIconTests: XCTestCase {

    private func decode(_ icons: String) throws -> SavedConfig {
        try JSONDecoder().decode(SavedConfig.self, from: Data("""
        {"keybinds":[],"gapSize":14,"outerPadding":8,"enabled":true,\(icons)}
        """.utf8))
    }

    func testSavedFormsRoundTrip() {
        for (saved, icon) in [("🎵", .emoji("🎵")), ("👩‍💻", .emoji("👩‍💻")), ("🇩🇪", .emoji("🇩🇪")),
                              ("❤️", .emoji("❤️")), ("1️⃣", .emoji("1️⃣")),
                              ("symbol:globe", .symbol("globe")),
                              ("symbol:building.2", .symbol("building.2"))] as [(String, WorkspaceIcon)] {
            XCTAssertEqual(WorkspaceIcon(saved: saved), icon, saved)
            XCTAssertEqual(icon.saved, saved)
        }
    }

    func testAnythingElseIsNoIcon() {
        for bad in ["", " ", "a", "1", "#", "web", "🎵🎵", "🎵 ", "globe", "symbol:", "symbol:Globe",
                    "symbol:a b", "symbol:../x", "image:cat"] {
            XCTAssertNil(WorkspaceIcon(saved: bad), bad)
        }
    }

    func testTheEmojiFieldKeepsTheLastEmoji() {
        XCTAssertEqual(WorkspaceIcon.lastEmoji(in: "🎵🌍"), "🌍")
        XCTAssertEqual(WorkspaceIcon.lastEmoji(in: "🎵abc"), "🎵")
        XCTAssertNil(WorkspaceIcon.lastEmoji(in: "abc 12"))
        XCTAssertNil(WorkspaceIcon.lastEmoji(in: ""))
    }

    func testShownOnlyWhenOnSetAndDrawable() {
        let icons = ["1": "🎵", "2": "symbol:globe", "3": "symbol:no.such.symbol", "4": "junk"]
        XCTAssertEqual(WorkspaceIcon.shown(for: 1, icons: icons, enabled: true), .emoji("🎵"))
        XCTAssertEqual(WorkspaceIcon.shown(for: 2, icons: icons, enabled: true), .symbol("globe"))
        XCTAssertNil(WorkspaceIcon.shown(for: 3, icons: icons, enabled: true))
        XCTAssertNil(WorkspaceIcon.shown(for: 4, icons: icons, enabled: true))
        XCTAssertNil(WorkspaceIcon.shown(for: 5, icons: icons, enabled: true))
        XCTAssertNil(WorkspaceIcon.shown(for: 1, icons: icons, enabled: false))
    }

    // MARK: - config.json

    func testBadEntriesCostOnlyThemselves() throws {
        let saved = try decode(#""workspaceIcons":{"0":"🎵","11":"🎵","04":"🎵","3":"","5":"web","7":"🌍","8":"symbol:no.such.symbol"}"#)
        XCTAssertEqual(saved.workspaceIcons, ["7": "🌍", "8": "symbol:no.such.symbol"],
                       "a symbol from a newer macOS stays saved")
        XCTAssertEqual(saved.gapSize, 14)
        let unreadable = try decode(#""workspaceIcons":["🎵"],"showWorkspaceIcons":"no""#)
        XCTAssertNil(unreadable.workspaceIcons)
        XCTAssertNil(unreadable.showWorkspaceIcons)
        XCTAssertEqual(unreadable.gapSize, 14)
    }

    func testIconsAndTheSwitchSurviveARelaunch() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceIcon-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var stores: [ConfigStore] = []
        defer {
            stores.forEach { $0.stopFileWatcher() }
            try? FileManager.default.removeItem(at: dir)
        }
        func load() -> UserConfig {
            let store = ConfigStore(localConfigURL: dir.appendingPathComponent("config.json"),
                                    monitorConfigURL: dir.appendingPathComponent("monitor-config.json"),
                                    iCloudRootURL: dir.appendingPathComponent("cloud", isDirectory: true))
            stores.append(store)
            return UserConfig(store: store, iCloudSyncEnabled: false)
        }
        let config = load()
        XCTAssertEqual(config.workspaceIcons, [:])
        XCTAssertTrue(config.showWorkspaceIcons)
        XCTAssertNil(config.workspaceIcon(9))

        config.workspaceIcons["9"] = "🎵"
        XCTAssertEqual(load().workspaceIcon(9), .emoji("🎵"))

        config.showWorkspaceIcons = false
        let relaunched = load()
        XCTAssertNil(relaunched.workspaceIcon(9))
        XCTAssertEqual(relaunched.workspaceIcons, ["9": "🎵"], "off keeps them")
    }

    // MARK: - the picker's list

    func testEveryListedSymbolExistsOnce() {
        let names = WorkspaceSymbols.all.map(\.name)
        XCTAssertEqual(Set(names).count, names.count)
        for name in names { XCTAssertTrue(WorkspaceIcon.symbolExists(name), name) }
    }

    func testSearchByNameKeywordAndUnlistedSymbol() {
        XCTAssertEqual(WorkspaceSymbols.matches("  ").count, WorkspaceSymbols.all.count)
        XCTAssertTrue(WorkspaceSymbols.matches("Mail").contains("envelope"))
        XCTAssertEqual(WorkspaceSymbols.matches("coffee"), ["cup.and.saucer"])
        XCTAssertEqual(WorkspaceSymbols.matches("tortoise"), ["tortoise"], "not listed, but on this Mac")
        XCTAssertEqual(WorkspaceSymbols.matches("zzzz"), [])
    }
}
