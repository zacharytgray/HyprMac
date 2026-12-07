import Carbon
import Combine
import XCTest
@testable import HyprMac

// custom scratchpads in config.json: the definitions, their decode, the
// reconcile that rebuilds names an older build dropped, and the edit calls
final class ScratchpadConfigTests: XCTestCase {
    private var dir: URL!
    private var configURL: URL { dir.appendingPathComponent("config.json") }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func load() -> UserConfig {
        let store = ConfigStore(localConfigURL: configURL,
                                monitorConfigURL: dir.appendingPathComponent("monitors.json"),
                                iCloudRootURL: dir.appendingPathComponent("icloud"))
        return UserConfig(store: store, iCloudSyncEnabled: false, showDockIcon: false, repairsOnLaunch: false,
                          freshInstall: false)
    }

    private func savedJSON() throws -> [String: Any] {
        let data = try Data(contentsOf: configURL)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func decode(_ extra: String) throws -> SavedConfig {
        let json = #"{"keybinds":[],"gapSize":8,"outerPadding":8,"enabled":true"# + extra + "}"
        return try JSONDecoder().decode(SavedConfig.self, from: Data(json.utf8))
    }

    // a chord no default uses
    private let freeKey: (UInt16, ModifierFlags) = (17, [.hypr, .control, .option])

    // MARK: - encoding

    func testDefinitionsRoundTripThroughSavedConfig() throws {
        var saved = SavedConfig.empty
        saved.scratchpads = [ScratchpadDefinition(id: 102, name: "Notes"),
                             ScratchpadDefinition(id: 101, name: "Terminal")]
        let decoded = try JSONDecoder().decode(SavedConfig.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(decoded.scratchpads, saved.scratchpads, "order is display order and must hold")
    }

    func testNoScratchpadsWritesNoKey() throws {
        let config = load()
        config.save()
        XCTAssertNil(try savedJSON()["scratchpads"])
        config.addScratchpad(named: "Terminal")
        let written = try XCTUnwrap(try savedJSON()["scratchpads"] as? [[String: Any]])
        XCTAssertEqual(written.count, 1)
        XCTAssertEqual(written.first?["id"] as? Int, 101)
        XCTAssertEqual(written.first?["name"] as? String, "Terminal")
        config.deleteScratchpad(101)
        XCTAssertNil(try savedJSON()["scratchpads"], "the last one gone writes the file as before")
    }

    func testAConfigWithoutScratchpadsDecodesAsNone() throws {
        XCTAssertNil(try decode("").scratchpads)
        XCTAssertNil(try decode(#","scratchpads":null"#).scratchpads)
    }

    // MARK: - tolerant decode

    func testABadDefinitionCostsOnlyItself() throws {
        let saved = try decode(#","scratchpads":[{"id":101,"name":"A"},{"id":"x","name":"B"},null,{"name":"C"},{"id":103,"name":"D"}]"#)
        XCTAssertEqual(saved.scratchpads?.map(\.id), [101, 103])
    }

    func testAnIDBelowTheCustomRangeIsDropped() throws {
        let saved = try decode(#","scratchpads":[{"id":0,"name":"Main"},{"id":5,"name":"Five"},{"id":100,"name":"Hundred"},{"id":101,"name":"A"}]"#)
        XCTAssertEqual(saved.scratchpads?.map(\.id), [101])
    }

    func testASecondDefinitionOfOneIDIsDropped() throws {
        let saved = try decode(#","scratchpads":[{"id":101,"name":"First"},{"id":101,"name":"Second"}]"#)
        XCTAssertEqual(saved.scratchpads, [ScratchpadDefinition(id: 101, name: "First")])
    }

    func testAnEmptyNameBecomesScratchpad() throws {
        let saved = try decode(#","scratchpads":[{"id":101,"name":""},{"id":102,"name":"  \n"},{"id":103,"name":"  Notes "}]"#)
        XCTAssertEqual(saved.scratchpads?.map(\.name), ["Scratchpad", "Scratchpad", "Notes"])
    }

    func testAnUnreadableScratchpadsValueCostsOnlyTheScratchpads() throws {
        let saved = try decode(#","scratchpads":"oops","windowRules":[{"bundleID":"a","workspace":3}]"#)
        XCTAssertNil(saved.scratchpads)
        XCTAssertEqual(saved.windowRules, [WindowRule(bundleID: "a", workspace: 3)])
    }

    // MARK: - the action

    func testTheKeyRoundTripsBesideAnUnknownAction() throws {
        let json = #"{"keybinds":[{"keyCode":17,"modifiers":1,"action":{"toggleCustomScratchpad":{"_0":101}}},{"keyCode":18,"modifiers":1,"action":{"someFutureAction":{}}}],"gapSize":8,"outerPadding":8,"enabled":true}"#
        let decoded = try JSONDecoder().decode(SavedConfig.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.keybinds, [Keybind(keyCode: 17, modifiers: .hypr, action: .toggleCustomScratchpad(101))])
        let again = try JSONDecoder().decode(SavedConfig.self, from: JSONEncoder().encode(decoded))
        XCTAssertEqual(again.keybinds, decoded.keybinds)
    }

    // 0 would be a second main toggle. the bind is dropped, the rest kept
    func testAKeyNamingNoCustomScratchpadIsDropped() throws {
        let json = #"{"keybinds":[{"keyCode":17,"modifiers":1,"action":{"toggleCustomScratchpad":{"_0":0}}},{"keyCode":18,"modifiers":1,"action":{"toggleCustomScratchpad":{"_0":100}}},{"keyCode":19,"modifiers":1,"action":{"toggleScratchpad":{}}}],"gapSize":8,"outerPadding":8,"enabled":true}"#
        let decoded = try JSONDecoder().decode(SavedConfig.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.keybinds.map(\.action), [.toggleScratchpad])
    }

    func testNoDefaultKeyTogglesACustomScratchpad() {
        XCTAssertFalse(Keybind.defaults.contains(where: ScratchpadConfig.isScratchpadKey))
    }

    // MARK: - reconcile

    func testReconcileBuildsADefinitionForARuleWithNone() {
        let result = ScratchpadConfig.reconcile(
            definitions: [], rules: [WindowRule(bundleID: "a", workspace: 103), WindowRule(bundleID: "b", workspace: 3)],
            keybinds: [])
        XCTAssertEqual(result, [ScratchpadDefinition(id: 103, name: "Scratchpad 3")])
    }

    func testReconcileBuildsADefinitionForAKeyWithNone() {
        let key = Keybind(keyCode: 17, modifiers: .hypr, action: .toggleCustomScratchpad(101))
        let result = ScratchpadConfig.reconcile(definitions: [], rules: [], keybinds: [key])
        XCTAssertEqual(result, [ScratchpadDefinition(id: 101, name: "Scratchpad 1")])
    }

    func testReconcileKeepsWhatItHasAndAppendsTheRestInIDOrder() {
        let have = [ScratchpadDefinition(id: 104, name: "Notes")]
        let result = ScratchpadConfig.reconcile(
            definitions: have,
            rules: [WindowRule(bundleID: "a", workspace: 105), WindowRule(bundleID: "b", workspace: 104),
                     WindowRule(bundleID: "c", workspace: 0)],
            keybinds: [Keybind(keyCode: 17, modifiers: .hypr, action: .toggleCustomScratchpad(102))])
        XCTAssertEqual(result, have + [ScratchpadDefinition(id: 102, name: "Scratchpad 2"),
                                       ScratchpadDefinition(id: 105, name: "Scratchpad 5")])
    }

    func testReconcileWithNothingMissingChangesNothing() {
        let have = [ScratchpadDefinition(id: 101, name: "A"), ScratchpadDefinition(id: 102, name: "Empty")]
        XCTAssertEqual(ScratchpadConfig.reconcile(
            definitions: have, rules: [WindowRule(bundleID: "a", workspace: 101)], keybinds: Keybind.defaults), have)
        XCTAssertEqual(ScratchpadConfig.reconcile(definitions: [], rules: [], keybinds: Keybind.defaults), [])
    }

    func testNextIDIsOnePastEveryIDInUse() {
        XCTAssertEqual(ScratchpadConfig.nextID(definitions: [], rules: [], keybinds: []), 101)
        XCTAssertEqual(ScratchpadConfig.nextID(
            definitions: [ScratchpadDefinition(id: 102, name: "B")],
            rules: [WindowRule(bundleID: "a", workspace: 10)], keybinds: []), 103)
        // a rule or key still naming 107 keeps it from being reused
        XCTAssertEqual(ScratchpadConfig.nextID(
            definitions: [ScratchpadDefinition(id: 101, name: "A")],
            rules: [WindowRule(bundleID: "a", workspace: 107)], keybinds: []), 108)
        XCTAssertEqual(ScratchpadConfig.nextID(
            definitions: [], rules: [],
            keybinds: [Keybind(keyCode: 17, modifiers: .hypr, action: .toggleCustomScratchpad(110))]), 111)
    }

    // MARK: - an older build's save

    // 0.17.0 to 0.29.0 keep the rules but drop `scratchpads` and the key on
    // save. the apps come back as "Scratchpad N", with no key
    func testAnOlderBuildsSaveComesBackAsPlaceholders() throws {
        let json = #"""
        {"keybinds":[],"gapSize":8,"outerPadding":8,"enabled":true,
         "windowRules":[{"bundleID":"com.apple.Terminal","workspace":101},
                        {"bundleID":"com.apple.Notes","workspace":102},
                        {"bundleID":"com.apple.Safari","workspace":3}]}
        """#
        try Data(json.utf8).write(to: configURL)
        let config = load()
        XCTAssertEqual(config.scratchpads, [ScratchpadDefinition(id: 101, name: "Scratchpad 1"),
                                            ScratchpadDefinition(id: 102, name: "Scratchpad 2")])
        XCTAssertNil(config.scratchpadKey(101))
        XCTAssertEqual(config.windowRules.count, 3, "the apps stay grouped by their rules")
    }

    func testAnOlderBuildsSaveIsReconciledOnReloadToo() throws {
        let config = load()
        let terminal = config.addScratchpad(named: "Terminal")
        XCTAssertTrue(config.setHome(.scratchpad(ScratchpadID(workspace: terminal.id)!), forBundleID: "com.apple.Terminal"))
        XCTAssertTrue(config.setScratchpadKey(terminal.id, keyCode: freeKey.0, modifiers: freeKey.1, system: []))

        // what an older build writes back: no scratchpads key, no custom key
        var object = try savedJSON()
        object.removeValue(forKey: "scratchpads")
        let binds = try XCTUnwrap(object["keybinds"] as? [[String: Any]])
        object["keybinds"] = binds.filter { bind in
            ((bind["action"] as? [String: Any])?["toggleCustomScratchpad"]) == nil
        }
        try JSONSerialization.data(withJSONObject: object).write(to: configURL)

        config.reloadFromDisk()
        XCTAssertEqual(config.scratchpads, [ScratchpadDefinition(id: 101, name: "Scratchpad 1")])
        XCTAssertNil(config.scratchpadKey(101))
        XCTAssertEqual(WindowRule.home(forBundleID: "com.apple.Terminal", in: config.windowRules),
                       .scratchpad(ScratchpadID(workspace: 101)!))
    }

    // MARK: - edits

    func testAddNamesAndNumbersEachNewScratchpad() throws {
        let config = load()
        XCTAssertEqual(config.addScratchpad(), ScratchpadDefinition(id: 101, name: "Scratchpad 1"))
        XCTAssertEqual(config.addScratchpad(named: " Notes "), ScratchpadDefinition(id: 102, name: "Notes"))
        XCTAssertEqual(config.addScratchpad(named: ""), ScratchpadDefinition(id: 103, name: "Scratchpad"))
        XCTAssertEqual(load().scratchpads.map(\.id), [101, 102, 103], "each add is saved")
    }

    func testRenameSavesTheNewNameAndABlankOneAsScratchpad() throws {
        let config = load()
        let added = config.addScratchpad()
        config.renameScratchpad(added.id, to: "  Terminal ")
        XCTAssertEqual(load().scratchpads.first?.name, "Terminal")
        config.renameScratchpad(added.id, to: "   ")
        XCTAssertEqual(load().scratchpads.first?.name, "Scratchpad")
        config.renameScratchpad(150, to: "Nope")
        XCTAssertEqual(config.scratchpads, [ScratchpadDefinition(id: added.id, name: "Scratchpad")])
    }

    func testDeleteRemovesTheDefinitionItsAppsAndItsKeysTogether() throws {
        let config = load()
        let terminal = config.addScratchpad(named: "Terminal")
        let notes = config.addScratchpad(named: "Notes")
        let terminalID = ScratchpadID(workspace: terminal.id)!
        config.setHome(.scratchpad(terminalID), forBundleID: "com.apple.Terminal")
        config.setHome(.scratchpad(terminalID), forBundleID: "com.googlecode.iterm2")
        config.setHome(.scratchpad(ScratchpadID(workspace: notes.id)!), forBundleID: "com.apple.Notes")
        config.setHome(.workspace(3), forBundleID: "com.apple.Safari")
        config.setScratchpadKey(terminal.id, keyCode: freeKey.0, modifiers: freeKey.1, system: [])
        // a second bind on the same scratchpad goes too
        config.keybinds.append(Keybind(keyCode: 16, modifiers: [.hypr, .control, .option],
                                       action: .toggleCustomScratchpad(terminal.id)))
        let others = config.keybinds.filter { !ScratchpadConfig.isScratchpadKey($0) }

        config.deleteScratchpad(terminal.id)

        for reloaded in [config, load()] {
            XCTAssertEqual(reloaded.scratchpads, [notes])
            XCTAssertEqual(reloaded.windowRules, [WindowRule(bundleID: "com.apple.Notes", workspace: notes.id),
                                                  WindowRule(bundleID: "com.apple.Safari", workspace: 3)])
            XCTAssertEqual(reloaded.keybinds, others)
        }
        // IDs count up from the highest in use
        XCTAssertEqual(config.addScratchpad().id, notes.id + 1)
    }

    func testSetKeyAddsMovesAndRefusesATakenChord() throws {
        let config = load()
        let id = config.addScratchpad().id
        XCTAssertTrue(config.setScratchpadKey(id, keyCode: freeKey.0, modifiers: freeKey.1, system: []))
        XCTAssertEqual(load().scratchpadKey(id),
                       Keybind(keyCode: freeKey.0, modifiers: freeKey.1, action: .toggleCustomScratchpad(id)))

        // moving it changes that bind, and adds no second one
        XCTAssertTrue(config.setScratchpadKey(id, keyCode: 16, modifiers: freeKey.1, system: []))
        XCTAssertEqual(config.keybinds.filter { $0.action == .toggleCustomScratchpad(id) },
                       [Keybind(keyCode: 16, modifiers: freeKey.1, action: .toggleCustomScratchpad(id))])

        // a chord another bind holds is refused, and nothing changes
        let taken = try XCTUnwrap(Keybind.defaults.first)
        let before = config.keybinds
        XCTAssertFalse(config.setScratchpadKey(id, keyCode: taken.keyCode, modifiers: taken.modifiers, system: []))
        XCTAssertEqual(config.keybinds, before)

        XCTAssertFalse(config.setScratchpadKey(150, keyCode: 15, modifiers: freeKey.1, system: []), "no such scratchpad")

        config.removeScratchpadKey(id)
        XCTAssertNil(load().scratchpadKey(id))
    }

    // the scratchpad key goes through the same checker as every recorder:
    // macOS shortcuts and the modifier rule block too
    func testSetKeyRefusesAMacOSShortcutAndABareKey() {
        let config = load()
        let id = config.addScratchpad().id
        let spotlight = SystemShortcut(keyCode: UInt16(kVK_Space), modifiers: .command, name: "Show Spotlight search")
        XCTAssertEqual(config.scratchpadKeyConflict(id, keyCode: UInt16(kVK_Space), modifiers: .command,
                                                    system: [spotlight])?.message,
                       "Taken by macOS: Show Spotlight search")
        XCTAssertFalse(config.setScratchpadKey(id, keyCode: UInt16(kVK_Space), modifiers: .command, system: [spotlight]))
        XCTAssertNil(config.scratchpadKey(id))

        XCTAssertEqual(config.scratchpadKeyConflict(id, keyCode: UInt16(kVK_ANSI_T), modifiers: .shift, system: []),
                       .needsModifier)
        XCTAssertFalse(config.setScratchpadKey(id, keyCode: UInt16(kVK_ANSI_T), modifiers: .shift, system: []))

        // unreadable macOS list: only HyprMac binds block
        XCTAssertTrue(config.setScratchpadKey(id, keyCode: UInt16(kVK_Space), modifiers: .command, system: nil))
        // keeping its own key is never a conflict
        XCTAssertNil(config.scratchpadKeyConflict(id, keyCode: UInt16(kVK_Space), modifiers: .command,
                                                  system: [spotlight]))
    }

    func testSetHomeKeepsOneRulePerAppInPlace() throws {
        let config = load()
        let custom = ScratchpadID(workspace: config.addScratchpad().id)!
        config.windowRules = [WindowRule(bundleID: "a", workspace: 2), WindowRule(bundleID: "b", workspace: 4),
                              WindowRule(bundleID: "a", workspace: 7)]

        XCTAssertTrue(config.setHome(.scratchpad(custom), forBundleID: "a"))
        XCTAssertEqual(config.windowRules, [WindowRule(bundleID: "a", workspace: custom.workspace),
                                            WindowRule(bundleID: "b", workspace: 4)])

        XCTAssertTrue(config.setHome(.scratchpad(.main), forBundleID: "c"))
        XCTAssertTrue(config.setHome(.workspace(10), forBundleID: "b"))
        XCTAssertEqual(config.windowRules, [WindowRule(bundleID: "a", workspace: custom.workspace),
                                            WindowRule(bundleID: "b", workspace: 10),
                                            WindowRule(bundleID: "c", workspace: 0)])

        // removing an app from its scratchpad leaves it with no home
        XCTAssertTrue(config.setHome(nil, forBundleID: "a"))
        XCTAssertNil(WindowRule.home(forBundleID: "a", in: load().windowRules))
    }

    func testSetHomeRefusesAHomeThatDoesNotExist() throws {
        let config = load()
        XCTAssertFalse(config.setHome(.scratchpad(ScratchpadID(workspace: 101)!), forBundleID: "a"))
        XCTAssertFalse(config.setHome(.workspace(0), forBundleID: "a"))
        XCTAssertFalse(config.setHome(.workspace(11), forBundleID: "a"))
        XCTAssertEqual(config.windowRules, [])
    }

    // MARK: - resets

    func testResetAllRemovesEveryScratchpad() throws {
        let config = load()
        let id = config.addScratchpad().id
        config.setHome(.scratchpad(ScratchpadID(workspace: id)!), forBundleID: "a")
        config.setScratchpadKey(id, keyCode: freeKey.0, modifiers: freeKey.1, system: [])
        config.resetToDefaults()
        XCTAssertEqual(load().scratchpads, [])
        XCTAssertEqual(config.keybinds, Keybind.defaults)
    }

    func testResettingWorkspacesRemovesScratchpadsAndOnlyTheirKeys() throws {
        let config = load()
        let id = config.addScratchpad().id
        config.setHome(.scratchpad(ScratchpadID(workspace: id)!), forBundleID: "a")
        config.setScratchpadKey(id, keyCode: freeKey.0, modifiers: freeKey.1, system: [])
        let launcher = Keybind(keyCode: 16, modifiers: freeKey.1, action: .launchApp(bundleID: "com.apple.Notes"))
        config.keybinds.append(launcher)

        config.resetToDefaults(.workspaces)

        let reloaded = load()
        XCTAssertEqual(reloaded.scratchpads, [])
        XCTAssertEqual(reloaded.windowRules, [])
        XCTAssertFalse(reloaded.keybinds.contains(where: ScratchpadConfig.isScratchpadKey))
        XCTAssertTrue(reloaded.keybinds.contains(launcher), "other keys are not this section's")
    }

    // a scratchpad's key goes with the scratchpad, not with a key reset
    func testResettingKeysKeepsScratchpadKeysOffTheDefaultChords() throws {
        let config = load()
        let first = config.addScratchpad().id
        let second = config.addScratchpad().id
        config.setScratchpadKey(first, keyCode: freeKey.0, modifiers: freeKey.1, system: [])
        // a key on a chord a default uses (its default bind was removed first)
        let taken = try XCTUnwrap(Keybind.defaults.first)
        config.keybinds.removeAll { $0.id == taken.id }
        XCTAssertTrue(config.setScratchpadKey(second, keyCode: taken.keyCode, modifiers: taken.modifiers, system: []))
        config.keybinds.append(Keybind(keyCode: 16, modifiers: freeKey.1, action: .launchApp(bundleID: "x")))

        config.resetKeybindsToDefaults()

        XCTAssertEqual(load().keybinds, Keybind.defaults + [
            Keybind(keyCode: freeKey.0, modifiers: freeKey.1, action: .toggleCustomScratchpad(first)),
        ])
        XCTAssertEqual(config.scratchpads.map(\.id), [first, second], "the scratchpads themselves stay")
    }

    func testResettingKeysWithOnlyScratchpadKeysChangedWritesNothing() throws {
        XCTAssertEqual(UserConfig.keybindsAfterReset(Keybind.defaults), Keybind.defaults)
        let key = Keybind(keyCode: freeKey.0, modifiers: freeKey.1, action: .toggleCustomScratchpad(101))
        XCTAssertEqual(UserConfig.keybindsAfterReset(Keybind.defaults + [key]), Keybind.defaults + [key])
    }

    // MARK: - one write for several apps

    func testSetHomesMovesSeveralAppsInOneWrite() throws {
        let config = load()
        let id = config.addScratchpad(named: "Terminal").id
        config.windowRules = [WindowRule(bundleID: "slack", workspace: 3), WindowRule(bundleID: "mail", workspace: 0)]
        var writes = 0
        let watch = config.$windowRules.dropFirst().sink { _ in writes += 1 }
        defer { watch.cancel() }

        let home = AppHome.scratchpad(try XCTUnwrap(ScratchpadID(workspace: id)))
        XCTAssertTrue(config.setHomes(["slack", "term", "mail"], to: home))
        XCTAssertEqual(writes, 1)
        // an existing rule keeps its place in the list
        XCTAssertEqual(config.windowRules, [WindowRule(bundleID: "slack", workspace: id), WindowRule(bundleID: "mail", workspace: id), WindowRule(bundleID: "term", workspace: id)])

        XCTAssertTrue(config.setHomes(["slack", "mail"], to: nil))
        XCTAssertEqual(config.windowRules, [WindowRule(bundleID: "term", workspace: id)])
        XCTAssertFalse(config.setHomes(["x"], to: .workspace(11)))
    }
}
