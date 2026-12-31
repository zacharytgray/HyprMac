import XCTest
@testable import HyprMac

final class WorkspaceIconTests: XCTestCase {

    private func decode(_ icons: String) throws -> SavedConfig {
        try JSONDecoder().decode(SavedConfig.self, from: Data("""
        {"keybinds":[],"gapSize":14,"outerPadding":8,"enabled":true,\(icons)}
        """.utf8))
    }

    private let digest = String(repeating: "0a", count: 16)

    func testSavedFormsRoundTrip() {
        for (saved, icon) in [("🎵", .emoji("🎵")), ("👩‍💻", .emoji("👩‍💻")), ("🇩🇪", .emoji("🇩🇪")),
                              ("❤️", .emoji("❤️")), ("1️⃣", .emoji("1️⃣")),
                              ("symbol:globe", .symbol("globe")),
                              ("symbol:building.2", .symbol("building.2")),
                              ("app:com.apple.Terminal", .app("com.apple.Terminal")),
                              ("image:glyph-\(digest).png", .image("glyph-\(digest).png"))] as [(String, WorkspaceIcon)] {
            XCTAssertEqual(WorkspaceIcon(saved: saved), icon, saved)
            XCTAssertEqual(icon.saved, saved)
        }
    }

    func testAnythingElseIsNoIcon() {
        for bad in ["", " ", "a", "1", "#", "web", "🎵🎵", "🎵 ", "globe", "symbol:", "symbol:Globe",
                    "symbol:a b", "symbol:../x", "image:cat", "image:../\(digest).png", "image:glyph-../../x.png",
                    "image:other-\(digest).png", "app:", "app:a/b", "app:a b"] {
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

    func testAnAppOnThisMacHasItsIconAndAMissingOneNone() {
        XCTAssertNotNil(WorkspaceIcon.app("com.apple.finder").picture)
        XCTAssertFalse(WorkspaceIcon.app("com.apple.finder").isSingleColor)
        XCTAssertNil(WorkspaceIcon.shown(for: 1, icons: ["1": "app:com.example.not-here"], enabled: true))
        XCTAssertNil(WorkspaceIcon.shown(for: 1, icons: ["1": "image:glyph-\(digest).png"], enabled: true))
    }

    // MARK: - pictures

    private func withFolder(_ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspacePictures-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(dir)
    }

    private func svg(_ shapes: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent("\(UUID().uuidString).svg")
        try Data("""
        <svg xmlns="http://www.w3.org/2000/svg" width="24" height="12" viewBox="0 0 24 12">\(shapes)</svg>
        """.utf8).write(to: url)
        return url
    }

    func testADrawingInOneShadeIsAGlyphAndTheRestKeepTheirColors() throws {
        try withFolder { dir in
            let kept = dir.appendingPathComponent("kept", isDirectory: true)
            func name(_ shapes: String) throws -> String {
                try WorkspacePictures.add(try svg(shapes, in: dir), to: kept)
            }
            for shade in ["currentColor", "#000", "#fff"] {
                XCTAssertTrue(WorkspacePictures.isGlyph(try name(#"<circle cx="12" cy="6" r="5" fill="\#(shade)"/>"#)), shade)
            }
            for shapes in [##"<circle cx="12" cy="6" r="5" fill="#d00"/>"##,
                           ##"<circle cx="6" cy="6" r="5" fill="#000"/><circle cx="18" cy="6" r="5" fill="#fff"/>"##] {
                XCTAssertFalse(WorkspacePictures.isGlyph(try name(shapes)), shapes)
            }
        }
    }

    func testAPictureIsKeptOnceAsASquareUnderANameTheConfigTakes() throws {
        try withFolder { dir in
            let kept = dir.appendingPathComponent("kept", isDirectory: true)
            let source = try svg(##"<rect width="24" height="12" fill="#d00"/>"##, in: dir)
            let name = try WorkspacePictures.add(source, to: kept)
            XCTAssertEqual(try WorkspacePictures.add(source, to: kept), name)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: kept.path), [name])
            XCTAssertEqual(WorkspaceIcon(saved: "image:" + name), .image(name))
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: kept.appendingPathComponent(name))))
            XCTAssertEqual(bitmap.pixelsWide, WorkspacePictures.pixels)
            XCTAssertEqual(bitmap.pixelsHigh, WorkspacePictures.pixels)
            XCTAssertEqual(bitmap.colorAt(x: 128, y: 4)?.alphaComponent, 0, "a wide picture isn't stretched")
        }
    }

    func testAFileThatIsNoPictureIsRefused() throws {
        try withFolder { dir in
            let kept = dir.appendingPathComponent("kept", isDirectory: true)
            let text = dir.appendingPathComponent("note.png")
            try Data("not a picture".utf8).write(to: text)
            XCTAssertThrowsError(try WorkspacePictures.add(text, to: kept))
            XCTAssertThrowsError(try WorkspacePictures.add(dir.appendingPathComponent("gone.png"), to: kept))
            XCTAssertFalse(FileManager.default.fileExists(atPath: kept.path))
        }
    }

    // MARK: - installed apps

    func testAppsAreFoundOneFolderDeepOnceAndSorted() throws {
        try withFolder { dir in
            func makeApp(_ path: String, _ id: String) throws {
                let contents = dir.appendingPathComponent(path + "/Contents", isDirectory: true)
                try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
                try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id], format: .xml, options: 0)
                    .write(to: contents.appendingPathComponent("Info.plist"))
            }
            try makeApp("Zed.app", "test.zed")
            try makeApp("Tools/Alpha.app", "test.alpha")
            try makeApp("Tools/Copy of Zed.app", "test.zed")
            try makeApp("Tools/Deep/Hidden.app", "test.deep")
            let apps = InstalledApp.all(in: [dir], extra: [])
            XCTAssertEqual(apps.map(\.bundleID), ["test.alpha", "test.zed"])
            XCTAssertEqual(InstalledApp.matches(apps, query: " ALPH ").map(\.bundleID), ["test.alpha"])
            XCTAssertEqual(InstalledApp.matches(apps, query: " "), apps)
        }
    }

    // MARK: - the menu bar

    func testTheStripTakesColorOnlyWhenAnIconHasIt() throws {
        let entries = MenuBarPresentation.workspaceNumberEntries(active: [1], occupied: [2])
        func strip(_ icons: [Int: WorkspaceIcon], numbers: Bool = false) throws -> NSImage {
            try XCTUnwrap(MenuBarPresentation.numbersImage(entries, icons: icons, showsNumbers: numbers))
        }
        XCTAssertTrue(try strip([:]).isTemplate)
        XCTAssertTrue(try strip([1: .symbol("globe")]).isTemplate)
        XCTAssertFalse(try strip([2: .emoji("🎵")]).isTemplate)
        XCTAssertFalse(try strip([2: .app("com.apple.finder")]).isTemplate)
        XCTAssertGreaterThan(try strip([1: .symbol("globe")], numbers: true).size.width,
                             try strip([1: .symbol("globe")]).size.width)
        // one this Mac can't draw leaves the number
        XCTAssertEqual(try strip([1: .app("com.example.not-here")]).size, try strip([:]).size)
        XCTAssertEqual(try strip([1: .symbol("globe")]).size.height, MenuBarPresentation.numbersBadgeHeight)
    }

    func testTheCompactIconKeepsTheItemsSize() throws {
        for maximized in [false, true] {
            let symbol = try XCTUnwrap(MenuBarPresentation.compactIconImage(.symbol("globe"), maximized: maximized))
            XCTAssertEqual(symbol.size, MenuBarPresentation.compactCanvasSize)
            XCTAssertTrue(symbol.isTemplate)
        }
        XCTAssertNil(MenuBarPresentation.compactIconImage(.app("com.example.not-here"), maximized: false))
    }

    func testInTheBarsColorEveryStripIsATemplate() throws {
        let entries = MenuBarPresentation.workspaceNumberEntries(active: [1], occupied: [2])
        for icon in [WorkspaceIcon.emoji("🎵"), .app("com.apple.finder"), .symbol("globe")] {
            for id in [1, 2] {
                let strip = try XCTUnwrap(MenuBarPresentation.numbersImage(entries, icons: [id: icon], inBarColor: true))
                XCTAssertTrue(strip.isTemplate, icon.saved)
            }
            let compact = try XCTUnwrap(MenuBarPresentation.compactIconImage(icon, maximized: false, inBarColor: true))
            XCTAssertTrue(compact.isTemplate, icon.saved)
        }
    }

    func testBarImagesAreMadeOnceInTheBackgroundAndKept() throws {
        var queued: [() -> Void] = []
        var made: [WorkspaceIcon] = []
        let images = WorkspaceIconImages(work: { queued.append($0) }, make: { key in
            made.append(key.icon)
            return key.icon == .emoji("🎵") ? .init(image: NSImage(), isSingleColor: false) : nil
        })
        let wanted: Set<WorkspaceIcon> = [.symbol("globe"), .emoji("🎵"), .app("com.example.not-here")]
        let ready = expectation(description: "ready")
        func ask() -> Set<WorkspaceIcon> { images.ready(wanted, inBarColor: true) { ready.fulfill() } }

        XCTAssertEqual(ask(), [.symbol("globe")], "a symbol needs no image")
        XCTAssertEqual(ask(), [.symbol("globe")])
        XCTAssertEqual(queued.count, 1, "asked twice, made once")
        XCTAssertEqual(made, [], "nothing is made on the caller's turn")
        queued.forEach { $0() }
        wait(for: [ready], timeout: 5)

        XCTAssertEqual(ask(), wanted, "one that can't be drawn isn't tried again")
        XCTAssertNotNil(images.entry(.emoji("🎵"), inBarColor: true))
        XCTAssertNil(images.entry(.app("com.example.not-here"), inBarColor: true))
        XCTAssertEqual(queued.count, 1)
        XCTAssertEqual(made.count, 2)
        // the color version is another image
        XCTAssertFalse(images.ready(wanted, inBarColor: false) {}.contains(.emoji("🎵")))
    }

    func testABarImageIsASmallBitmap() throws {
        let color = try XCTUnwrap(WorkspaceIconImages.make(.init(icon: .app("com.apple.finder"), inBarColor: false)))
        XCTAssertFalse(color.isSingleColor)
        XCTAssertEqual(color.image.size, NSSize(width: 64, height: 64))
        XCTAssertEqual(color.image.representations.count, 1)
        XCTAssertTrue(try XCTUnwrap(WorkspaceIconImages.make(.init(icon: .app("com.apple.finder"), inBarColor: true))).isSingleColor)
        XCTAssertNil(WorkspaceIconImages.make(.init(icon: .symbol("globe"), inBarColor: true)))
        XCTAssertNil(WorkspaceIconImages.make(.init(icon: .app("com.example.not-here"), inBarColor: false)))
    }

    // a rounded tile with a mark on it, as app icons are
    private func tile(_ tile: NSColor, mark: NSRect?) -> NSImage {
        NSImage(size: NSSize(width: 128, height: 128), flipped: false) { _ in
            tile.set()
            NSBezierPath(roundedRect: NSRect(x: 8, y: 8, width: 112, height: 112), xRadius: 24, yRadius: 24).fill()
            NSColor.white.set()
            mark?.fill()
            return true
        }
    }

    func testAGlyphDropsTheTileAndKeepsTheMark() throws {
        let scale = CGFloat(WorkspaceIconGlyph.pixels) / 128
        // a small mark counts too, like Terminal's prompt
        for mark in [NSRect(x: 34, y: 54, width: 60, height: 20), NSRect(x: 40, y: 80, width: 20, height: 10)] {
            let glyph = try XCTUnwrap(WorkspaceIconGlyph.make(from: tile(.systemBlue, mark: mark)))
            XCTAssertTrue(glyph.isTemplate)
            XCTAssertEqual(glyph.size.width / scale, mark.width, accuracy: 3)
            XCTAssertEqual(glyph.size.height / scale, mark.height, accuracy: 3)
        }
        // nothing on the tile: the tile is the shape
        let plain = try XCTUnwrap(WorkspaceIconGlyph.make(from: tile(.systemBlue, mark: nil)))
        XCTAssertEqual(plain.size.width / scale, 112, accuracy: 3)
        // nothing at all
        XCTAssertNil(WorkspaceIconGlyph.make(from: NSImage(size: NSSize(width: 64, height: 64), flipped: false) { _ in true }))
    }

    // MARK: - config.json

    func testBadEntriesCostOnlyThemselves() throws {
        let saved = try decode(#""workspaceIcons":{"0":"🎵","11":"🎵","04":"🎵","3":"","5":"web","7":"🌍","8":"symbol:no.such.symbol"}"#)
        XCTAssertEqual(saved.workspaceIcons, ["7": "🌍", "8": "symbol:no.such.symbol"],
                       "a symbol from a newer macOS stays saved")
        XCTAssertEqual(saved.gapSize, 14)
        let unreadable = try decode(#""workspaceIcons":["🎵"],"showWorkspaceIcons":"no","menuBarWorkspaceIcons":"later""#)
        XCTAssertNil(unreadable.workspaceIcons)
        XCTAssertNil(unreadable.showWorkspaceIcons)
        XCTAssertNil(unreadable.menuBarWorkspaceIcons)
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

    func testTheSearchCoversEverythingUntilFiltered() {
        let apps = [InstalledApp(bundleID: "test.music", name: "Music")]
        var search = WorkspaceIconSearch(query: "music")
        XCTAssertTrue(search.symbols.contains("music.note"))
        XCTAssertEqual(search.apps(in: apps), apps)
        XCTAssertTrue(search.emoji.contains { $0.emoji == "🎵" })

        search.toggle(.apps)
        XCTAssertEqual(search.symbols, [])
        XCTAssertEqual(search.apps(in: apps), apps)
        XCTAssertEqual(search.emoji, [])

        search.toggle(.emoji)
        XCTAssertEqual(search.filter, [.apps, .emoji])
        search.toggle(.symbols)
        XCTAssertEqual(search.filter, [], "all three is everything")

        search.toggle(.symbols)
        search.toggle(.symbols)
        XCTAssertEqual(search.filter, [], "the last one off is everything again")
        search.toggle(.emoji)
        search.searchEverything()
        XCTAssertTrue(WorkspaceIconSearch.Kind.allCases.allSatisfy(search.includes))
    }

    func testEveryListedEmojiCanBeSavedAndIsListedOnce() {
        let all = WorkspaceEmoji.all
        XCTAssertGreaterThan(all.count, 1000)
        XCTAssertEqual(Set(all.map(\.emoji)).count, all.count)
        for item in all {
            XCTAssertEqual(WorkspaceIcon(saved: item.emoji), .emoji(item.emoji), item.name)
        }
        XCTAssertEqual(WorkspaceEmoji.matches("Hot bev").map(\.emoji), ["☕"])
        XCTAssertTrue(WorkspaceEmoji.matches("heart").contains { $0.emoji == "❤️" })
        XCTAssertEqual(WorkspaceEmoji.matches("zzzz"), [])
    }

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
