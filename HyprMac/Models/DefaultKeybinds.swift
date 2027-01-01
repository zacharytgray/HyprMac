// Default keybind table that ships with HyprMac. Any new default
// action goes here. `UserConfig.mergeNewDefaults` offers each one to an
// existing config once, at load time, so users who upgrade pick up new
// defaults without resetting their customizations, and a default they
// delete stays deleted.

import Carbon

extension Keybind {
    /// Built-in keybind set seeded into a fresh user config and
    /// merged into existing configs on upgrade. Mirrored by hand in
    /// the README's default keybinds table.
    static let defaults: [Keybind] = {
        var binds: [Keybind] = []

        // hypr (caps lock) + arrow: focus direction
        binds.append(Keybind(keyCode: UInt16(kVK_LeftArrow), modifiers: .hypr,
                             action: .focusDirection(.left)))
        binds.append(Keybind(keyCode: UInt16(kVK_RightArrow), modifiers: .hypr,
                             action: .focusDirection(.right)))
        binds.append(Keybind(keyCode: UInt16(kVK_UpArrow), modifiers: .hypr,
                             action: .focusDirection(.up)))
        binds.append(Keybind(keyCode: UInt16(kVK_DownArrow), modifiers: .hypr,
                             action: .focusDirection(.down)))

        // hypr + ] / hypr + [: focus the next or previous tile, clockwise
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_RightBracket), modifiers: .hypr,
                             action: .cycleWindowFocus(1)))
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_LeftBracket), modifiers: .hypr,
                             action: .cycleWindowFocus(-1)))

        // hypr + shift + [ / ]: focus the monitor to the left or right, tiling
        // on or off. up and down have no default
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_LeftBracket), modifiers: [.hypr, .shift],
                             action: .focusMonitor(.left)))
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_RightBracket), modifiers: [.hypr, .shift],
                             action: .focusMonitor(.right)))

        // hypr + shift + arrow: swap direction
        binds.append(Keybind(keyCode: UInt16(kVK_LeftArrow), modifiers: [.hypr, .shift],
                             action: .swapDirection(.left)))
        binds.append(Keybind(keyCode: UInt16(kVK_RightArrow), modifiers: [.hypr, .shift],
                             action: .swapDirection(.right)))
        binds.append(Keybind(keyCode: UInt16(kVK_UpArrow), modifiers: [.hypr, .shift],
                             action: .swapDirection(.up)))
        binds.append(Keybind(keyCode: UInt16(kVK_DownArrow), modifiers: [.hypr, .shift],
                             action: .swapDirection(.down)))

        // hypr + 1-9,0: switch workspace N / shifted: move window to workspace N
        let numKeys: [UInt16] = [
            UInt16(kVK_ANSI_1), UInt16(kVK_ANSI_2), UInt16(kVK_ANSI_3),
            UInt16(kVK_ANSI_4), UInt16(kVK_ANSI_5), UInt16(kVK_ANSI_6),
            UInt16(kVK_ANSI_7), UInt16(kVK_ANSI_8), UInt16(kVK_ANSI_9)
        ]
        for (i, key) in numKeys.enumerated() {
            binds.append(Keybind(keyCode: key, modifiers: .hypr,
                                 action: .switchWorkspace(i + 1)))
            binds.append(Keybind(keyCode: key, modifiers: [.hypr, .shift],
                                 action: .moveToWorkspace(i + 1)))
        }
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_0), modifiers: .hypr,
                             action: .switchWorkspace(10)))
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_0), modifiers: [.hypr, .shift],
                             action: .moveToWorkspace(10)))

        // hypr + ctrl + shift + 1-9,0: move window to workspace N and follow it there
        for (i, key) in numKeys.enumerated() {
            binds.append(Keybind(keyCode: key, modifiers: [.hypr, .control, .shift],
                                 action: .moveToWorkspaceAndFollow(i + 1)))
        }
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_0), modifiers: [.hypr, .control, .shift],
                             action: .moveToWorkspaceAndFollow(10)))

        // hypr + ctrl + arrow: move focused window to the adjacent monitor in
        // that direction (left/right for side-by-side, up/down for stacked)
        binds.append(Keybind(keyCode: UInt16(kVK_LeftArrow), modifiers: [.hypr, .control],
                             action: .moveWindowToMonitor(.left)))
        binds.append(Keybind(keyCode: UInt16(kVK_RightArrow), modifiers: [.hypr, .control],
                             action: .moveWindowToMonitor(.right)))
        binds.append(Keybind(keyCode: UInt16(kVK_UpArrow), modifiers: [.hypr, .control],
                             action: .moveWindowToMonitor(.up)))
        binds.append(Keybind(keyCode: UInt16(kVK_DownArrow), modifiers: [.hypr, .control],
                             action: .moveWindowToMonitor(.down)))

        // hypr + ctrl + shift + arrow: resize focused window in direction
        binds.append(Keybind(keyCode: UInt16(kVK_LeftArrow), modifiers: [.hypr, .control, .shift],
                             action: .resizeDirection(.left)))
        binds.append(Keybind(keyCode: UInt16(kVK_RightArrow), modifiers: [.hypr, .control, .shift],
                             action: .resizeDirection(.right)))
        binds.append(Keybind(keyCode: UInt16(kVK_UpArrow), modifiers: [.hypr, .control, .shift],
                             action: .resizeDirection(.up)))
        binds.append(Keybind(keyCode: UInt16(kVK_DownArrow), modifiers: [.hypr, .control, .shift],
                             action: .resizeDirection(.down)))

        // hypr + ctrl + s: save layout for current display config
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_S), modifiers: [.hypr, .control],
                             action: .saveLayout))

        // hypr + ctrl + r: restore layout for current display config
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_R), modifiers: [.hypr, .control],
                             action: .restoreLayout))

        // hypr + r: retile all spaces (also re-applies workspace pins)
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_R), modifiers: .hypr,
                             action: .retileAll))

        // hypr + t: toggle floating
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_T), modifiers: .hypr,
                             action: .toggleFloating))

        // hypr + l: float every window on the workspace, or tile it again
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_L), modifiers: .hypr,
                             action: .toggleWorkspaceFloating))

        // hypr + j: toggle split direction (transpose)
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_J), modifiers: .hypr,
                             action: .toggleSplit))

        // hypr + k: show keybinds
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_K), modifiers: .hypr,
                             action: .showKeybinds))

        // hypr + i: window rules for the focused window
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_I), modifiers: .hypr,
                             action: .showWindowRules))

        // hypr + shift + i: where the last background app's windows open
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_I), modifiers: [.hypr, .shift],
                             action: .showPromptApps))

        // hypr + o: show workspace overview
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_O), modifiers: .hypr,
                             action: .showWorkspaceOverview))

        // hypr + p: pause or resume tiling
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_P), modifiers: .hypr,
                             action: .toggleTiling))

        // hypr + f: fill the display with the focused window, or put it back
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_F), modifiers: .hypr,
                             action: .toggleMaximize))

        // hypr + shift + t: focus/raise floating windows
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_T), modifiers: [.hypr, .shift],
                             action: .focusFloating))

        // hypr + s: toggle scratchpad layer
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_S), modifiers: .hypr,
                             action: .toggleScratchpad))

        // hypr + shift + s: send focused window to scratchpad
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_S), modifiers: [.hypr, .shift],
                             action: .moveToScratchpad))

        // hypr + w: close window
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_W), modifiers: .hypr,
                             action: .closeWindow))

        // hypr + tab / hypr + shift + tab: cycle occupied workspaces on current monitor
        binds.append(Keybind(keyCode: UInt16(kVK_Tab), modifiers: .hypr,
                             action: .cycleWorkspace(1)))
        binds.append(Keybind(keyCode: UInt16(kVK_Tab), modifiers: [.hypr, .shift],
                             action: .cycleWorkspace(-1)))

        // hypr + ` (backtick): focus menu bar
        binds.append(Keybind(keyCode: UInt16(kVK_ANSI_Grave), modifiers: .hypr,
                             action: .focusMenuBar))

        // hypr + enter: launch terminal
        binds.append(Keybind(keyCode: UInt16(kVK_Return), modifiers: .hypr,
                             action: .launchApp(bundleID: "com.apple.Terminal")))

        return binds
    }()
}

extension Keybind {
    /// Every default's `Action.defaultKeyName`.
    static let defaultKeyNames: Set<String> = Set(defaults.map(\.action.defaultKeyName))
}

extension Action {
    /// A default's name in config.json's `offeredDefaultKeys`: the frozen wire
    /// key plus any payload values, like "switchWorkspace(1)" or
    /// "launchApp(com.apple.Terminal)". Built from the wire format, so a Swift
    /// rename never changes it.
    var defaultKeyName: String {
        guard let data = try? JSONEncoder().encode(self),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let (key, payload) = object.first else { return "\(self)" }
        let values = ((payload as? [String: Any]) ?? [:])
            .sorted { $0.key < $1.key }
            .map { "\($0.value)" }
        return values.isEmpty ? key : "\(key)(\(values.joined(separator: ",")))"
    }
}
