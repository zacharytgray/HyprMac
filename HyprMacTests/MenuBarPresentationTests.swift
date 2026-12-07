import XCTest
@testable import HyprMac

final class MenuBarPresentationTests: XCTestCase {
    // the voiceover text lists only workspaces in use, in plain words
    func testWorkspaceNumbersReadAsPlainWords() {
        XCTAssertEqual(MenuBarPresentation.workspaceNumbers(
            active: [4], occupied: [1, 2, 3, 4, 6]), "Workspaces 1, 2, 3, 4, 6, showing 4")
        XCTAssertEqual(MenuBarPresentation.workspaceNumbers(
            active: [2, 10], occupied: [7]), "Workspaces 2, 7, 10, showing 2 and 10")
        XCTAssertEqual(MenuBarPresentation.workspaceNumbers(active: [3], occupied: []),
                       "Workspace 3, showing 3")
        XCTAssertEqual(MenuBarPresentation.workspaceNumbers(active: [], occupied: []), "")
    }

    func testNumbersAccessibilityLabelAddsTheScratchpad() {
        let strip = "Workspaces 1, 4, showing 4"
        XCTAssertEqual(MenuBarPresentation.numbersAccessibilityLabel(numbersText: strip, scratchpadHasWindows: false),
                       strip)
        XCTAssertEqual(MenuBarPresentation.numbersAccessibilityLabel(numbersText: strip, scratchpadHasWindows: true),
                       "Workspaces 1, 4, showing 4. Windows in the scratchpad")
        XCTAssertEqual(MenuBarPresentation.numbersAccessibilityLabel(numbersText: "", scratchpadHasWindows: true),
                       "Windows in the scratchpad")
        XCTAssertEqual(MenuBarPresentation.numbersAccessibilityLabel(numbersText: strip, scratchpadHasWindows: true,
                                                                     scratchpadVisible: true),
                       "Workspaces 1, 4, showing 4. Windows in the scratchpad, shown")
        // the label never names the old tray
        XCTAssertFalse(MenuBarPresentation.numbersAccessibilityLabel(numbersText: "", scratchpadHasWindows: true)
            .lowercased().contains("tray"))
    }

    func testWorkspaceNumberEntriesListOnlyWorkspacesInUse() {
        XCTAssertEqual(MenuBarPresentation.workspaceNumberEntries(active: [4], occupied: [1, 6]), [
            MenuBarNumberEntry(id: 1, isActive: false),
            MenuBarNumberEntry(id: 4, isActive: true),
            MenuBarNumberEntry(id: 6, isActive: false)
        ])
    }

    func testNumbersImageIsATemplateAndWiderForMoreWorkspaces() throws {
        let one = try XCTUnwrap(MenuBarPresentation.numbersImage([MenuBarNumberEntry(id: 1, isActive: true)]))
        let three = try XCTUnwrap(MenuBarPresentation.numbersImage(
            MenuBarPresentation.workspaceNumberEntries(active: [1], occupied: [2, 10])))
        XCTAssertTrue(one.isTemplate)
        XCTAssertGreaterThan(three.size.width, one.size.width)
        XCTAssertNil(MenuBarPresentation.numbersImage([]))
    }

    // a menu bar label keeps one image, so the scratchpad mark is drawn in.
    // it has no count, and its badge is a shown workspace's badge
    func testNumbersImageDrawsTheScratchpadMark() throws {
        let entries = MenuBarPresentation.workspaceNumberEntries(active: [4], occupied: [1])
        let plain = try XCTUnwrap(MenuBarPresentation.numbersImage(entries))
        let marked = try XCTUnwrap(MenuBarPresentation.numbersImage(entries, scratchpadHasWindows: true))
        let shown = try XCTUnwrap(MenuBarPresentation.numbersImage(entries, scratchpadHasWindows: true,
                                                                   scratchpadVisible: true))
        let mark = MenuBarPresentation.scratchpadMarkImage(visible: false)
        XCTAssertEqual(marked.size.width,
                       plain.size.width + mark.size.width + MenuBarPresentation.numbersStripGap)
        XCTAssertEqual(shown.size, marked.size)
        XCTAssertTrue(marked.isTemplate)
        // the mark is as high as a number badge
        XCTAssertEqual(marked.size.height, MenuBarPresentation.numbersBadgeHeight)
        // a scratchpad alone still draws, and nothing parked draws no mark
        XCTAssertNotNil(MenuBarPresentation.numbersImage([], scratchpadHasWindows: true, scratchpadVisible: true))
        XCTAssertNil(MenuBarPresentation.numbersImage([], scratchpadHasWindows: false))
    }

    // the S badge is the shown workspace's badge: same width as a one-digit
    // badge, same height
    func testScratchpadMarkMatchesTheShownWorkspaceBadge() throws {
        let mark = MenuBarPresentation.scratchpadMarkImage(visible: true)
        let one = try XCTUnwrap(MenuBarPresentation.numbersImage([MenuBarNumberEntry(id: 4, isActive: true)]))
        XCTAssertEqual(mark.size, one.size)
        // a filled S badge and a filled 4 badge carry about the same ink
        let markInk = try inkFraction(mark)
        let oneInk = try inkFraction(one)
        XCTAssertEqual(markInk, oneInk, accuracy: 0.1)
    }

    // outlined while windows are parked, filled with the S cut out while it is up
    func testScratchpadMarkFillsWhileTheScratchpadIsUp() throws {
        let parked = MenuBarPresentation.scratchpadMarkImage(visible: false)
        let shown = MenuBarPresentation.scratchpadMarkImage(visible: true)
        XCTAssertEqual(parked.size, shown.size)
        XCTAssertEqual(parked.size.height, MenuBarPresentation.numbersBadgeHeight)
        XCTAssertTrue(parked.isTemplate)
        XCTAssertTrue(shown.isTemplate)
        let parkedInk = try inkFraction(parked)
        let shownInk = try inkFraction(shown)
        XCTAssertGreaterThan(parkedInk, 0.1)
        XCTAssertGreaterThan(shownInk, parkedInk + 0.2)
        // the S is cut out, so the filled mark is not a solid square
        // (only the rounded corners would miss ink then, about 2%)
        XCTAssertLessThan(shownInk, 0.9)
    }

    // a window filling a shown display swaps the numbers for the fullscreen icon
    func testFullscreenDrawsTheIconInPlaceOfTheNumbers() throws {
        let few = MenuBarPresentation.workspaceNumberEntries(active: [1], occupied: [])
        let many = MenuBarPresentation.workspaceNumberEntries(active: [1], occupied: [2, 3, 4, 5, 6])
        let fewFull = try XCTUnwrap(MenuBarPresentation.numbersImage(few, fullscreen: true))
        let manyFull = try XCTUnwrap(MenuBarPresentation.numbersImage(many, fullscreen: true))
        XCTAssertEqual(fewFull.size, manyFull.size)
        let withMark = try XCTUnwrap(MenuBarPresentation.numbersImage(many, scratchpadHasWindows: true, fullscreen: true))
        XCTAssertGreaterThan(withMark.size.width, manyFull.size.width)
    }

    // share of the image's area that is drawn, from its alpha
    private func inkFraction(_ image: NSImage) throws -> Double {
        let scale = 4
        let width = Int(image.size.width) * scale, height = Int(image.size.height) * scale
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        var alpha = 0.0
        for x in 0..<width {
            for y in 0..<height { alpha += Double(rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) }
        }
        return alpha / Double(width * height)
    }

    func testTooltipNamesEachMonitorAndCurrentWorkspace() {
        XCTAssertEqual(MenuBarPresentation.monitorSummary([
            monitor(0, "Studio Display", workspace: 7),
            monitor(1, "Built-in Display", workspace: 2)
        ], names: [:]), "Studio Display: Workspace 7\nBuilt-in Display: Workspace 2")
        XCTAssertEqual(MenuBarPresentation.monitorSummary([
            monitor(0, "Studio Display", workspace: 7),
            monitor(1, "Built-in Display", workspace: 2)
        ], names: ["7": "web"]), "Studio Display: web\nBuilt-in Display: Workspace 2")
    }

    func testWorkspaceStateHidesWhilePausedOrIndicatorDisabled() {
        let monitors = [monitor(0, "Studio Display", workspace: 3)]

        XCTAssertTrue(MenuBarPresentation.showsWorkspaceState(
            enabled: true, indicatorEnabled: true, hasData: true,
            monitors: monitors, scratchpadHasWindows: false))
        XCTAssertFalse(MenuBarPresentation.showsWorkspaceState(
            enabled: false, indicatorEnabled: true, hasData: true,
            monitors: monitors, scratchpadHasWindows: false))
        XCTAssertFalse(MenuBarPresentation.showsWorkspaceState(
            enabled: true, indicatorEnabled: false, hasData: true,
            monitors: monitors, scratchpadHasWindows: false))
        XCTAssertFalse(MenuBarPresentation.showsWorkspaceState(
            enabled: true, indicatorEnabled: true, hasData: false,
            monitors: monitors, scratchpadHasWindows: false))
        XCTAssertFalse(MenuBarPresentation.showsWorkspaceState(
            enabled: true, indicatorEnabled: true, hasData: true,
            monitors: [], scratchpadHasWindows: false))
        XCTAssertTrue(MenuBarPresentation.showsWorkspaceState(
            enabled: true, indicatorEnabled: true, hasData: true,
            monitors: [], scratchpadHasWindows: true))
    }

    func testCompactSymbolCoversWorkspaceOneAndTen() {
        XCTAssertEqual(compactLabel(1), .symbol("1.square"))
        XCTAssertEqual(compactLabel(10), .symbol("10.square"))
    }

    // every badge is one 20x20 template image so the item never changes width
    func testCompactImageIsOneFixedSizeTemplate() {
        for symbol in ["3.square", "10.square.fill", "w.square", "z.square.fill"] {
            let image = MenuBarPresentation.compactImage(symbol: symbol)
            XCTAssertEqual(image?.size, NSSize(width: 20, height: 20), symbol)
            XCTAssertEqual(image?.isTemplate, true, symbol)
        }
        XCTAssertNil(MenuBarPresentation.compactImage(symbol: "not.a.real.symbol"))
    }

    func testSwitchedToWinsWhileShowing() {
        XCTAssertEqual(focusedScreen(focused: 20, cursor: 1, switchedTo: 4), 0)
    }

    func testSwitchedToNoLongerShowingIsIgnored() {
        XCTAssertEqual(focusedScreen(focused: 20, cursor: 0, switchedTo: 7), 1)
        XCTAssertNil(focusedScreen(focused: 0, cursor: nil, visible: [], switchedTo: 3))
    }

    func testNoSwitchedToKeepsTheFocusRule() {
        XCTAssertEqual(focusedScreen(focused: 20, cursor: 0, switchedTo: nil), 1)
        XCTAssertEqual(focusedScreen(focused: 0, cursor: 1, switchedTo: nil), 1)
    }

    // the live log: monitor A switched to empty 3, focus still on a window on 2
    func testEmptySwitchBeatsFocusOnOtherMonitor() {
        XCTAssertEqual(focusedScreen(focused: 20, cursor: 1, visible: [3, 2], switchedTo: 3), 0)
        XCTAssertEqual(focusedScreen(focused: 20, cursor: 0, visible: [3, 2], switchedTo: nil), 1)
    }

    // a one-letter name takes the number's place in the badge
    func testCompactPutsAOneLetterNameInTheBadge() {
        XCTAssertEqual(compactLabel(3, names: ["3": "R", "1": "W"]), .symbol("r.square"))
        XCTAssertEqual(compactLabel(3, names: ["3": "r"]), .symbol("r.square"))
        XCTAssertEqual(compactLabel(3, maximized: true, names: ["3": " R "]),
                       .symbol("r.square.fill"))
        XCTAssertEqual(compactLabel(3, names: ["3": "7"]), .symbol("7.square"))
    }

    // a longer name, or one character with no symbol, is text in full;
    // the fullscreen icon sits beside it
    func testCompactShowsAnyOtherNameAsText() {
        XCTAssertEqual(compactLabel(3, names: ["3": "terminal"]),
                       .name("terminal", fullscreen: false))
        XCTAssertEqual(compactLabel(3, maximized: true, names: ["3": "web"]), .name("web", fullscreen: true))
        XCTAssertEqual(compactLabel(3, names: ["3": "Ж"]), .name("Ж", fullscreen: false))
        XCTAssertEqual(compactLabel(3, names: ["3": "⌘"]), .name("⌘", fullscreen: false))
    }

    // no name, or a blank one, keeps the numbered badge
    func testCompactKeepsTheNumberWithoutAName() {
        XCTAssertEqual(compactLabel(3, names: ["1": "W"]), .symbol("3.square"))
        XCTAssertEqual(compactLabel(3, maximized: true, names: ["3": "  "]), .symbol("3.square.fill"))
    }

    // floating windows mark nothing; a maximized window fills the square
    func testCompactSymbolShowsTheMaximizedState() {
        XCTAssertEqual(compactLabel(3), .symbol("3.square"))
        XCTAssertEqual(compactLabel(3, maximized: true), .symbol("3.square.fill"))
    }

    // the label for workspace `id` in that state, with these names
    private func compactLabel(_ id: Int, maximized: Bool = false,
                              names: [String: String] = [:]) -> MenuBarCompactLabel {
        MenuBarPresentation.compactLabel(
            MenuBarCompactWorkspace(id: id, isMaximized: maximized), names: names)
    }

    // two screens: the left shows 4 (windows 11, 12), the right shows 2
    // (window 20). 7 is hidden and holds 70.
    private func focusedScreen(focused: CGWindowID, cursor: Int?,
                               visible: [Int] = [4, 2], switchedTo: Int? = nil) -> Int? {
        StatusSnapshot.focusedScreenIndex(
            visibleWorkspaces: visible,
            assigned: [4: [11, 12], 2: [20], 7: [70]],
            hidden: [],
            focusedWindowID: focused,
            cursorScreenIndex: cursor,
            switchedTo: switchedTo)
    }

    func testFocusedWindowOnAShowingWorkspaceWins() {
        XCTAssertEqual(focusedScreen(focused: 20, cursor: 0), 1)
        XCTAssertEqual(focusedScreen(focused: 12, cursor: 1), 0)
    }

    func testFocusedWindowOnAHiddenWorkspaceFallsBackToTheCursorScreen() {
        XCTAssertEqual(focusedScreen(focused: 70, cursor: 1), 1)
    }

    func testNoFocusedWindowUsesTheCursorScreen() {
        XCTAssertEqual(focusedScreen(focused: 0, cursor: 1), 1)
        XCTAssertEqual(focusedScreen(focused: 999, cursor: 0), 0)
    }

    func testNoCursorScreenUsesTheFirst() {
        XCTAssertEqual(focusedScreen(focused: 0, cursor: nil), 0)
        XCTAssertEqual(focusedScreen(focused: 0, cursor: 5), 0)
        XCTAssertNil(focusedScreen(focused: 0, cursor: nil, visible: []))
    }

    // a hidden window still assigned to a showing workspace is not focus
    func testHiddenFocusedWindowIsNotFocus() {
        let index = StatusSnapshot.focusedScreenIndex(
            visibleWorkspaces: [4, 2], assigned: [4: [11], 2: [20]], hidden: [11],
            focusedWindowID: 11, cursorScreenIndex: 1)
        XCTAssertEqual(index, 1)
    }

    // index based: two monitors of one model with the same name stay apart
    func testSameNamedScreensAreToldApartByIndex() {
        let input = StatusSnapshot.Input(
            screens: [.init(name: "DELL", visibleWorkspace: 4), .init(name: "DELL", visibleWorkspace: 2)],
            homeScreens: [:], assigned: [4: [11], 2: [20]], scratchpad: [], scratchpadVisible: false,
            hidden: [], floating: [], focusedWindowID: 20, cursorScreen: "DELL", apps: [:], names: [:])
        XCTAssertEqual(StatusSnapshot.build(input).focusedWorkspace, 2)
        XCTAssertEqual(focusedScreen(focused: 0, cursor: 1), 1)
    }

    func testCompactSymbolForTheChosenWorkspace() {
        let maximized: Set<Int> = [4]
        let labels = [4, 2].map { compactLabel($0, maximized: maximized.contains($0)) }
        XCTAssertEqual(labels, [.symbol("4.square.fill"), .symbol("2.square")])
        XCTAssertEqual(focusedScreen(focused: 20, cursor: 0).map { labels[$0] }, .symbol("2.square"))
        XCTAssertEqual(focusedScreen(focused: 0, cursor: 0).map { labels[$0] }, .symbol("4.square.fill"))
    }

    // a burst of moves schedules one check; the next move after it schedules another
    func testCursorScreenWatchSchedulesOneCheckPerBurst() {
        var watch = CursorScreenWatch()
        XCTAssertEqual(CursorScreenWatch.delay, 0.25)
        XCTAssertTrue(watch.noteMove())
        XCTAssertFalse(watch.noteMove())
        XCTAssertFalse(watch.noteMove())
        XCTAssertTrue(watch.checkScheduled)
        _ = watch.check(screen: 1)
        XCTAssertFalse(watch.checkScheduled)
        XCTAssertTrue(watch.noteMove())
    }

    func testCursorScreenWatchReportsOnlyAChange() {
        var watch = CursorScreenWatch()
        XCTAssertTrue(watch.check(screen: 1))
        XCTAssertFalse(watch.check(screen: 1))
        XCTAssertTrue(watch.check(screen: 2))
        XCTAssertFalse(watch.check(screen: 2))
        XCTAssertTrue(watch.check(screen: 1))
    }

    func testMenuBarStyleMigratesFromOldToggles() {
        XCTAssertEqual(MenuBarStyle.migrated(showIcon: false, showIndicator: true), .hidden)
        XCTAssertEqual(MenuBarStyle.migrated(showIcon: true, showIndicator: false), .compact)
        XCTAssertEqual(MenuBarStyle.migrated(showIcon: true, showIndicator: true), .full)
    }

    func testMenuBarStyleMigrationIgnoresIndicatorWhenIconIsOff() {
        XCTAssertEqual(MenuBarStyle.migrated(showIcon: false, showIndicator: false), .hidden)
    }

    func testMonitorSnapshotCarriesActionableWorkspaceBadgeState() {
        let badges = [
            MenuBarWorkspaceBadge(id: 1, isActive: true, isOccupied: true),
            MenuBarWorkspaceBadge(id: 4, isActive: false, isOccupied: true)
        ]
        let snapshot = MenuBarMonitorSnapshot(id: 0, name: "Studio", currentWorkspace: 1,
                                              isPortrait: false, workspaces: badges)
        XCTAssertEqual(snapshot.workspaces, badges)
    }

    func testWorkspaceBadgesWrapAfterFiveItems() {
        let badges = Constants.workspaceRange.map {
            MenuBarWorkspaceBadge(id: $0, isActive: false, isOccupied: false)
        }

        XCTAssertEqual(MenuBarPresentation.workspaceBadgeRows(badges).map { $0.map(\.id) }, [
            [1, 2, 3, 4, 5],
            [6, 7, 8, 9, 10]
        ])
    }

    func testTheUpdateRowIsAPlainCheckUntilAnUpdateIsPending() {
        XCTAssertEqual(MenuBarPresentation.updateRow(for: nil, currentVersion: "0.25.1"),
                       .init(title: "Check for updates…", icon: "arrow.down.circle",
                             version: "v0.25.1", highlighted: false))
    }

    // a pending update takes over the row and shows the version it brings
    func testTheUpdateRowNamesThePendingUpdate() {
        XCTAssertEqual(MenuBarPresentation.updateRow(for: .available(version: "0.26.0"), currentVersion: "0.25.1"),
                       .init(title: "Update available", icon: "arrow.down.circle.fill",
                             version: "v0.26.0", highlighted: true))
        XCTAssertEqual(MenuBarPresentation.updateRow(for: .ready(version: "0.26.0"), currentVersion: "0.25.1"),
                       .init(title: "Restart to update", icon: "arrow.clockwise.circle.fill",
                             version: "v0.26.0", highlighted: true))
    }

    // an external manager replaces the update row with who updates HyprMac
    func testTheManagedUpdatesRowNamesWhoUpdates() {
        XCTAssertEqual(MenuBarPresentation.managedUpdatesTitle(nixInstall: true),
                       "Updates are managed by Nix")
        XCTAssertEqual(MenuBarPresentation.managedUpdatesTitle(nixInstall: false),
                       "Updates are managed by your package manager")
    }

    // the Updates panel keeps the menu's wording; only the key can be undone
    func testTheManagedUpdatesPanelSaysHowToTurnTheUpdaterBackOn() {
        XCTAssertEqual(MenuBarPresentation.managedUpdatesHint(nixInstall: true),
                       "Update HyprMac through Nix.")
        XCTAssertNil(MenuBarPresentation.updaterBackOnCommand(nixInstall: true))
        XCTAssertEqual(MenuBarPresentation.managedUpdatesHint(nixInstall: false),
                       "To turn the in-app updater back on, run this in Terminal, then quit and reopen HyprMac.")
        XCTAssertEqual(MenuBarPresentation.updaterBackOnCommand(nixInstall: false),
                       "defaults delete com.zachgray.HyprMac HyprMacUpdatesManagedExternally")
    }

    func testTheMenuBarDotSaysWhatIsPending() {
        XCTAssertEqual(MenuBarPresentation.updateHelp(for: .available(version: "0.26.0")),
                       "HyprMac 0.26.0 is available")
        XCTAssertEqual(MenuBarPresentation.updateHelp(for: .ready(version: "0.26.0")),
                       "HyprMac 0.26.0 is ready to install")
        XCTAssertEqual(UpdateNotice.ready(version: "0.26.0").version, "0.26.0")
    }

    // the menu bar draws label text at its own size, so the mark is a
    // glyph that is small at any size
    func testTheMenuBarDotIsABullet() {
        XCTAssertEqual(MenuBarUpdateDot.glyph, "•")
    }

    private func monitor(_ id: Int, _ name: String, workspace: Int,
                         portrait: Bool = false) -> MenuBarMonitorSnapshot {
        MenuBarMonitorSnapshot(id: id, name: name, currentWorkspace: workspace,
                               isPortrait: portrait)
    }
}
