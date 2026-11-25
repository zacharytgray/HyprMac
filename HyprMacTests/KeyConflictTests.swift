import Carbon
import XCTest
@testable import HyprMac

// owner call 4: no recorder may save a chord HyprMac or a readable macOS
// shortcut already holds, and the caption says exactly what holds it.
final class KeyConflictTests: XCTestCase {
    private let workspace3 = Keybind(keyCode: UInt16(kVK_ANSI_3), modifiers: .hypr, action: .switchWorkspace(3))
    private let spotlight = SystemShortcut(keyCode: UInt16(kVK_Space), modifiers: .command, name: "Show Spotlight search")

    private func check(_ keyCode: Int, _ modifiers: ModifierFlags,
                       editing: Keybind? = nil,
                       binds: [Keybind]? = nil,
                       system: [SystemShortcut]? = [],
                       hyprKey: HyprKey = .capsLock) -> KeyConflict? {
        KeyConflict.check(keyCode: UInt16(keyCode), modifiers: modifiers, editing: editing,
                          binds: binds ?? [workspace3], system: system, hyprKey: hyprKey)
    }

    /// one CopySymbolicHotKeys entry
    private func apiEntry(_ keyCode: Int, _ carbon: Int, enabled: Bool = true) -> [String: Any] {
        [kHISymbolicHotKeyCode as String: keyCode,
         kHISymbolicHotKeyModifiers as String: carbon,
         kHISymbolicHotKeyEnabled as String: enabled]
    }

    // MARK: - HyprMac

    func testAHyprMacClashNamesTheChordAndTheAction() {
        let conflict = check(kVK_ANSI_3, .hypr)
        XCTAssertEqual(conflict, .hyprMac(workspace3))
        XCTAssertEqual(conflict?.message, "Taken by Hypr+3: Switch to Workspace 3")
    }

    func testTheChordTextNamesEveryModifier() {
        let bind = Keybind(keyCode: UInt16(kVK_Space), modifiers: [.control, .option], action: .toggleFloating)
        XCTAssertEqual(bind.chordText, "Ctrl+Opt+Space")
        let send = Keybind(keyCode: UInt16(kVK_ANSI_S), modifiers: [.hypr, .shift], action: .moveToScratchpad)
        XCTAssertEqual(send.chordText, "Hypr+Shift+S")
    }

    func testHyprMacIsCheckedBeforeMacOS() {
        let cmdSpace = Keybind(keyCode: UInt16(kVK_Space), modifiers: .command, action: .toggleFloating)
        XCTAssertEqual(check(kVK_Space, .command, binds: [cmdSpace], system: [spotlight]), .hyprMac(cmdSpace))
    }

    // MARK: - macOS

    func testAMacOSClashNamesTheShortcut() {
        let conflict = check(kVK_Space, .command, system: [spotlight])
        XCTAssertEqual(conflict, .macOS(name: "Show Spotlight search"))
        XCTAssertEqual(conflict?.message, "Taken by macOS: Show Spotlight search")
    }

    func testAnUnnamedMacOSShortcutStillBlocks() {
        let unnamed = SystemShortcut(keyCode: UInt16(kVK_Tab), modifiers: .command, name: nil)
        let conflict = check(kVK_Tab, .command, system: [unnamed])
        XCTAssertEqual(conflict, .macOS(name: nil))
        XCTAssertEqual(conflict?.message, "Taken by a macOS shortcut")
    }

    func testTheReaderNamesAShortcutOnItsDefaultChord() {
        let system = SystemShortcuts.parse(apiEntries: [apiEntry(kVK_Space, cmdKey)], userEntries: nil)
        XCTAssertEqual(system, [spotlight])
    }

    func testTheReaderNamesAShortcutTheUserMoved() {
        // spotlight moved to ctrl+opt+s (NSEvent flags in the plist)
        let user: [String: Any] = ["64": ["enabled": true,
                                          "value": ["parameters": [115, kVK_ANSI_S, (1 << 18) | (1 << 19)],
                                                    "type": "standard"]]]
        let system = SystemShortcuts.parse(apiEntries: [apiEntry(kVK_ANSI_S, controlKey | optionKey)],
                                           userEntries: user)
        XCTAssertEqual(check(kVK_ANSI_S, [.control, .option], system: system),
                       .macOS(name: "Show Spotlight search"))
    }

    func testArrowsIgnoreTheFnBitAndOtherKeysNeedFn() {
        let fn = Int(kEventKeyModifierFnMask)
        let system = SystemShortcuts.parse(apiEntries: [
            apiEntry(kVK_UpArrow, controlKey | fn),   // mission control
            apiEntry(kVK_ANSI_F, controlKey | fn),    // fill: fn+ctrl+f, which no recorder makes
        ], userEntries: nil)
        XCTAssertEqual(check(kVK_UpArrow, .control, system: system), .macOS(name: "Mission Control"))
        XCTAssertNil(check(kVK_ANSI_F, .control, system: system))
    }

    func testAGlobeTileDoesNotNamePlainControlArrow() {
        // space moves off, tile left half still on its Globe+Ctrl+Left default
        let fn = Int(kEventKeyModifierFnMask)
        let ctrlFnLeft = ["enabled": true,
                          "value": ["parameters": [65535, kVK_LeftArrow, (1 << 23) | (1 << 18)],
                                    "type": "standard"]] as [String: Any]
        let user: [String: Any] = ["79": ["enabled": false], "240": ctrlFnLeft]
        let system = SystemShortcuts.parse(apiEntries: [apiEntry(kVK_LeftArrow, controlKey | fn)],
                                           userEntries: user)
        XCTAssertEqual(check(kVK_LeftArrow, .control, system: system), .macOS(name: nil))
    }

    func testAShortcutWithNoKeyIsSkipped() {
        XCTAssertEqual(SystemShortcuts.parse(apiEntries: [apiEntry(0xFFFF, 0)], userEntries: nil), [])
    }

    // MARK: - disabled

    func testADisabledMacOSShortcutIsFree() {
        let system = SystemShortcuts.parse(apiEntries: [apiEntry(kVK_Space, cmdKey, enabled: false)],
                                           userEntries: nil)
        XCTAssertEqual(system, [])
        XCTAssertNil(check(kVK_Space, .command, system: system))
    }

    func testADisabledShortcutDoesNotLendItsName() {
        // spotlight off, and something unnamed on cmd+space
        let user: [String: Any] = ["64": ["enabled": false]]
        let system = SystemShortcuts.parse(apiEntries: [apiEntry(kVK_Space, cmdKey)], userEntries: user)
        XCTAssertEqual(check(kVK_Space, .command, system: system), .macOS(name: nil))
    }

    // MARK: - the bind being edited

    func testKeepingTheEditedBindsChordIsNotAConflict() {
        XCTAssertNil(check(kVK_ANSI_3, .hypr, editing: workspace3))
    }

    func testASavedBindOnAMacOSChordIsNotCheckedAgain() {
        let saved = Keybind(keyCode: UInt16(kVK_Space), modifiers: .command, action: .toggleFloating)
        XCTAssertNil(check(kVK_Space, .command, editing: saved, binds: [saved], system: [spotlight]))
    }

    func testASavedDuplicateChordIsLeftAlone() {
        // a config already saved with two binds on hypr+3
        let other = Keybind(keyCode: UInt16(kVK_ANSI_3), modifiers: .hypr, action: .toggleSplit)
        XCTAssertNil(check(kVK_ANSI_3, .hypr, editing: other, binds: [workspace3, other]))
    }

    func testMovingTheEditedBindOntoATakenChordIsAConflict() {
        let other = Keybind(keyCode: UInt16(kVK_ANSI_4), modifiers: .hypr, action: .switchWorkspace(4))
        XCTAssertEqual(check(kVK_ANSI_3, .hypr, editing: other, binds: [workspace3, other]), .hyprMac(workspace3))
    }

    // MARK: - unreadable

    func testAnUnreadableReadReturnsNil() {
        XCTAssertNil(SystemShortcuts.read(apiEntries: { nil }, userEntries: { nil }))
    }

    func testAnUnreadableReadFallsBackToHyprMacOnly() {
        XCTAssertNil(check(kVK_Space, .command, system: nil))
        XCTAssertNil(check(kVK_ANSI_Q, .command, system: nil), "the app menu list is part of the macOS read")
        XCTAssertEqual(check(kVK_ANSI_3, .hypr, system: nil), .hyprMac(workspace3))
    }

    func testAReadableReadAddsTheAppMenuShortcuts() {
        let system = SystemShortcuts.read(apiEntries: { [] }, userEntries: { nil })
        XCTAssertEqual(check(kVK_ANSI_Q, .command, system: system), .macOS(name: "Quit"))
        XCTAssertEqual(check(kVK_Escape, [.command, .option], system: system), .macOS(name: "Force Quit"))
    }

    // MARK: - the Hypr key

    func testAHyprChordCantClashWithMacOSWhenHyprIsNotAModifier() {
        let cmdSpace = SystemShortcut(keyCode: UInt16(kVK_Space), modifiers: [.command, .shift], name: "x")
        XCTAssertNil(check(kVK_Space, [.hypr, .shift], system: [cmdSpace]))
    }

    func testAModifierHyprKeyStandsInForThatModifier() {
        XCTAssertEqual(check(kVK_Space, .hypr, system: [spotlight], hyprKey: .leftCommand),
                       .macOS(name: "Show Spotlight search"))
    }

    // MARK: - modifier rule

    func testABareLetterNeedsAModifier() {
        XCTAssertEqual(check(kVK_ANSI_G, []), .needsModifier)
        XCTAssertEqual(check(kVK_ANSI_G, .shift), .needsModifier)
        XCTAssertNil(check(kVK_ANSI_G, .option))
    }

    func testABareFKeyIsAllowed() {
        XCTAssertNil(check(kVK_F13, []))
    }

    // MARK: - the sheets' view model

    @MainActor
    func testTheKeybindEditorRefusesAMacOSChord() {
        let vm = KeybindEditorViewModel()
        vm.recordedKeyCode = UInt16(kVK_Space)
        vm.useHypr = false
        vm.useCommand = true
        XCTAssertEqual(vm.conflict(in: [], editing: nil, system: [spotlight], hyprKey: .capsLock),
                       .macOS(name: "Show Spotlight search"))
    }

    // MARK: - the name table

    func testEveryNamedIdIsListedOnce() {
        let ids = SystemShortcuts.named.map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count)
    }
}
