// Reads the macOS keyboard shortcuts that are on, so a chord recorder can
// refuse a chord macOS already holds.
//
// CopySymbolicHotKeys lists every system shortcut WindowServer knows, with
// its chord and whether it is on, but no id and no name. The name comes from
// the chord: com.apple.symbolichotkeys holds every shortcut the user changed
// (id -> chord), and `named` holds the default chord of the rest.
//
// Another app's global hotkeys (Raycast, Alfred) and the front app's own menu
// shortcuts can't be read. macOS has no API for either.

import Carbon

/// One macOS shortcut that is on. `modifiers` never holds `.hypr`.
struct SystemShortcut: Equatable {
    let keyCode: UInt16
    let modifiers: ModifierFlags
    /// nil when we can't say which shortcut it is
    let name: String?
}

enum SystemShortcuts {
    /// The shortcuts macOS holds right now, or nil when they can't be read.
    /// Read when a key sheet opens and when HyprMac becomes active, so a change
    /// in System Settings shows up.
    static func read(apiEntries: () -> [[String: Any]]? = liveAPIEntries,
                     userEntries: () -> [String: Any]? = liveUserEntries) -> [SystemShortcut]? {
        guard let api = apiEntries() else {
            hyprLog(.notice, .input, "couldn't read macOS shortcuts; key recorders check HyprMac binds only")
            return nil
        }
        return parse(apiEntries: api, userEntries: userEntries()) + appMenuShortcuts
    }

    /// The shortcuts in a CopySymbolicHotKeys list that are on and that a
    /// recorder can produce, named where the chord says which one it is.
    /// `userEntries` is the `AppleSymbolicHotKeys` dictionary.
    static func parse(apiEntries: [[String: Any]], userEntries: [String: Any]?) -> [SystemShortcut] {
        let overrides = parseUserEntries(userEntries ?? [:])
        return apiEntries.compactMap { entry in
            guard (entry[kHISymbolicHotKeyEnabled as String] as? Bool) == true,
                  let code = entry[kHISymbolicHotKeyCode as String] as? Int,
                  let carbon = entry[kHISymbolicHotKeyModifiers as String] as? Int,
                  let chord = chord(keyCode: code, carbonModifiers: carbon) else { return nil }
            return SystemShortcut(keyCode: chord.keyCode, modifiers: chord.modifiers,
                                  name: name(for: chord, overrides: overrides))
        }
    }

    struct Chord: Equatable {
        let keyCode: UInt16
        let modifiers: ModifierFlags
    }

    // MARK: - names

    /// The first named shortcut whose current chord is `chord`. A shortcut
    /// the user changed or turned off in System Settings is in `overrides`.
    private static func name(for chord: Chord, overrides: [Int: Override]) -> String? {
        for shortcut in named {
            let current: Chord?
            if let override = overrides[shortcut.id] {
                if override.enabled == false { continue }
                // a Globe shortcut still on Globe: its arrow chord reads like
                // the plain Control one
                if shortcut.chord == nil && override.fnHeld { continue }
                current = override.chord ?? shortcut.chord
            } else {
                current = shortcut.chord
            }
            if current == chord { return shortcut.name }
        }
        return nil
    }

    struct Override {
        let enabled: Bool?
        /// nil when the entry holds no chord, or one a recorder can't produce
        let chord: Chord?
        /// the stored chord has the Fn bit
        let fnHeld: Bool
    }

    /// `AppleSymbolicHotKeys`: id -> { enabled, value: { parameters: [char, keyCode, modifiers] } }.
    /// Its modifiers are NSEvent flags, not Carbon ones.
    static func parseUserEntries(_ entries: [String: Any]) -> [Int: Override] {
        var result: [Int: Override] = [:]
        for (key, raw) in entries {
            guard let id = Int(key), let dict = raw as? [String: Any] else { continue }
            let enabled = dict["enabled"] as? Bool
            var chord: Chord?
            var fnHeld = false
            if let value = dict["value"] as? [String: Any],
               let params = value["parameters"] as? [Int], params.count == 3 {
                chord = Self.chord(keyCode: params[1], eventModifiers: params[2])
                fnHeld = params[2] & eventFnMask != 0
            }
            result[id] = Override(enabled: enabled, chord: chord, fnHeld: fnHeld)
        }
        return result
    }

    /// Shortcuts from System Settings → Keyboard → Keyboard Shortcuts, with the
    /// id it stores them under and their default chord. Names are the ones
    /// System Settings shows. Every id here was checked on macOS 15.8.3 by
    /// turning it off and on and watching its CopySymbolicHotKeys entry flip.
    /// An id that isn't here reads "Taken by a macOS shortcut".
    static let named: [(id: Int, chord: Chord?, name: String)] = [
        (64, c(kVK_Space, .command), "Show Spotlight search"),
        (65, c(kVK_Space, [.command, .option]), "Show Finder search window"),
        (60, c(kVK_Space, .control), "Select the previous input source"),
        (61, c(kVK_Space, [.control, .option]), "Select next source in Input menu"),
        (32, c(kVK_UpArrow, .control), "Mission Control"),
        (33, c(kVK_DownArrow, .control), "Application windows"),
        (79, c(kVK_LeftArrow, .control), "Move left a space"),
        (81, c(kVK_RightArrow, .control), "Move right a space"),
        (36, c(kVK_F11, []), "Show Desktop"),
        (118, c(kVK_ANSI_1, .control), "Switch to Desktop 1"),
        (119, c(kVK_ANSI_2, .control), "Switch to Desktop 2"),
        (120, c(kVK_ANSI_3, .control), "Switch to Desktop 3"),
        (121, c(kVK_ANSI_4, .control), "Switch to Desktop 4"),
        (122, c(kVK_ANSI_5, .control), "Switch to Desktop 5"),
        (123, c(kVK_ANSI_6, .control), "Switch to Desktop 6"),
        (124, c(kVK_ANSI_7, .control), "Switch to Desktop 7"),
        (125, c(kVK_ANSI_8, .control), "Switch to Desktop 8"),
        (126, c(kVK_ANSI_9, .control), "Switch to Desktop 9"),
        (127, c(kVK_ANSI_0, .control), "Switch to Desktop 10"),
        (128, c(kVK_ANSI_1, [.control, .option]), "Switch to Desktop 11"),
        (129, c(kVK_ANSI_2, [.control, .option]), "Switch to Desktop 12"),
        (130, c(kVK_ANSI_3, [.control, .option]), "Switch to Desktop 13"),
        (131, c(kVK_ANSI_4, [.control, .option]), "Switch to Desktop 14"),
        (132, c(kVK_ANSI_5, [.control, .option]), "Switch to Desktop 15"),
        (133, c(kVK_ANSI_6, [.control, .option]), "Switch to Desktop 16"),
        (28, c(kVK_ANSI_3, [.command, .shift]), "Save picture of screen as a file"),
        (29, c(kVK_ANSI_3, [.command, .shift, .control]), "Copy picture of screen to the clipboard"),
        (30, c(kVK_ANSI_4, [.command, .shift]), "Save picture of selected area as a file"),
        (31, c(kVK_ANSI_4, [.command, .shift, .control]), "Copy picture of selected area to the clipboard"),
        (184, c(kVK_ANSI_5, [.command, .shift]), "Screenshot and recording options"),
        (181, c(kVK_ANSI_6, [.command, .shift]), "Save picture of the Touch Bar as a file"),
        (182, c(kVK_ANSI_6, [.command, .shift, .control]), "Copy picture of the Touch Bar to the clipboard"),
        (27, c(kVK_ANSI_Grave, .command), "Move focus to next window"),
        (98, c(kVK_ANSI_Slash, [.command, .shift]), "Show Help menu"),
        (52, c(kVK_ANSI_D, [.command, .option]), "Turn Dock hiding on/off"),
        (233, c(kVK_ANSI_M, .command), "Minimize"),
        (12, c(kVK_F1, .control), "Turn keyboard access on or off"),
        (7, c(kVK_F2, .control), "Move focus to the menu bar"),
        (8, c(kVK_F3, .control), "Move focus to the Dock"),
        (9, c(kVK_F4, .control), "Move focus to active or next window"),
        (10, c(kVK_F5, .control), "Move focus to the window toolbar"),
        (11, c(kVK_F6, .control), "Move focus to the floating window"),
        (13, c(kVK_F7, .control), "Change the way Tab moves focus"),
        (57, c(kVK_F8, .control), "Move focus to status menus"),
        (159, c(kVK_Return, .control), "Show contextual menu"),
        (156, c(kVK_Space, [.control, .shift]), "Show/Hide Trackpad Handwriting"),
        (53, c(kVK_F14, []), "Decrease display brightness"),
        (54, c(kVK_F15, []), "Increase display brightness"),
        (59, c(kVK_F5, .command), "Turn VoiceOver on or off"),
        (15, c(kVK_ANSI_8, [.command, .option]), "Turn zoom on or off"),
        (25, c(kVK_ANSI_Period, [.command, .option, .control]), "Increase contrast"),
        (26, c(kVK_ANSI_Comma, [.command, .option, .control]), "Decrease contrast"),
        // these need the Globe (Fn) key, which a recorder can't produce. On
        // arrows WindowServer stores the same chord as the plain Control one,
        // so they get no default chord here. Named only once the user moves
        // them to another chord
        (240, nil, "Tile Left Half"),
        (241, nil, "Tile Right Half"),
        (242, nil, "Tile Top Half"),
        (243, nil, "Tile Bottom Half"),
        (248, nil, "Arrange Left and Right"),
        (249, nil, "Arrange Right and Left"),
        (250, nil, "Arrange Top and Bottom"),
        (251, nil, "Arrange Bottom and Top"),
        (190, nil, "Quick Note"),
        (237, nil, "Fill"),
        (238, nil, "Center"),
        (239, nil, "Return to Previous Size"),
    ]

    /// Menu shortcuts macOS and nearly every app own, which CopySymbolicHotKeys
    /// doesn't list. Checked in the Apple, Finder and Terminal menus on macOS
    /// 15.8.3.
    static let appMenuShortcuts: [SystemShortcut] = [
        (kVK_ANSI_Q, ModifierFlags.command, "Quit"),
        (kVK_ANSI_W, .command, "Close Window"),
        (kVK_ANSI_H, .command, "Hide"),
        (kVK_ANSI_H, [.command, .option], "Hide Others"),
        (kVK_ANSI_M, .command, "Minimize"),
        (kVK_ANSI_X, .command, "Cut"),
        (kVK_ANSI_C, .command, "Copy"),
        (kVK_ANSI_V, .command, "Paste"),
        (kVK_ANSI_Z, .command, "Undo"),
        (kVK_ANSI_A, .command, "Select All"),
        (kVK_ANSI_Q, [.command, .control], "Lock Screen"),
        (kVK_ANSI_Q, [.command, .shift], "Log Out"),
        (kVK_Escape, [.command, .option], "Force Quit"),
    ].map { SystemShortcut(keyCode: UInt16($0.0), modifiers: $0.1, name: $0.2) }

    private static func c(_ keyCode: Int, _ modifiers: ModifierFlags) -> Chord {
        Chord(keyCode: UInt16(keyCode), modifiers: modifiers)
    }

    // MARK: - modifiers

    /// Arrows, F-keys and the navigation block always carry the Fn bit, so it
    /// means nothing on them. On any other key it means Fn is held, which a
    /// recorder can't produce.
    private static let fnCarryingKeys: Set<Int> = [
        kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
        kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete, kVK_Help,
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
    ]

    /// 65535 is "no key" (a modifier-only shortcut or an unassigned one)
    private static func usableKey(_ keyCode: Int, fnHeld: Bool) -> UInt16? {
        guard keyCode >= 0, keyCode < 0xFFFF else { return nil }
        if fnHeld && !fnCarryingKeys.contains(keyCode) { return nil }
        return UInt16(keyCode)
    }

    /// CopySymbolicHotKeys modifiers are Carbon's
    static func chord(keyCode: Int, carbonModifiers m: Int) -> Chord? {
        guard let key = usableKey(keyCode, fnHeld: m & kEventKeyModifierFnMask != 0) else { return nil }
        var flags = ModifierFlags()
        if m & cmdKey != 0 { flags.insert(.command) }
        if m & (shiftKey | rightShiftKey) != 0 { flags.insert(.shift) }
        if m & (optionKey | rightOptionKey) != 0 { flags.insert(.option) }
        if m & (controlKey | rightControlKey) != 0 { flags.insert(.control) }
        return Chord(keyCode: key, modifiers: flags)
    }

    private static let eventFnMask = 1 << 23

    /// com.apple.symbolichotkeys modifiers are NSEvent's
    static func chord(keyCode: Int, eventModifiers m: Int) -> Chord? {
        guard let key = usableKey(keyCode, fnHeld: m & eventFnMask != 0) else { return nil }
        var flags = ModifierFlags()
        if m & (1 << 17) != 0 { flags.insert(.shift) }
        if m & (1 << 18) != 0 { flags.insert(.control) }
        if m & (1 << 19) != 0 { flags.insert(.option) }
        if m & (1 << 20) != 0 { flags.insert(.command) }
        return Chord(keyCode: key, modifiers: flags)
    }

    // MARK: - live sources

    static func liveAPIEntries() -> [[String: Any]]? {
        var list: Unmanaged<CFArray>?
        let status = CopySymbolicHotKeys(&list)
        guard status == noErr, let entries = list?.takeRetainedValue() as? [[String: Any]] else {
            hyprLog(.notice, .input, "CopySymbolicHotKeys failed: \(status)")
            return nil
        }
        return entries
    }

    static func liveUserEntries() -> [String: Any]? {
        CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString,
                                  "com.apple.symbolichotkeys" as CFString) as? [String: Any]
    }
}
