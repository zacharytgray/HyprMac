// Display-side helpers on `Keybind`. Lives in Settings/ because every
// caller is SwiftUI display code — keeps `Models/Keybind.swift` free
// of UI strings and SF Symbol references.

import SwiftUI

extension Action {
    /// Whether a keybind row for this action gets the ○ floating marker, in
    /// the Hypr+K list and in Settings. Sending a window to the scratchpad
    /// floats it only while "Tile sent windows" is off, so that row follows
    /// the setting (`UserConfig.scratchpadTileByDefault`).
    func showsFloatingMarker(scratchpadTilesSentWindows: Bool) -> Bool {
        switch self {
        case .toggleFloating, .focusFloating, .toggleScratchpad, .toggleCustomScratchpad,
             .toggleWorkspaceFloating:
            return true
        case .moveToScratchpad:
            return !scratchpadTilesSentWindows
        default:
            return false
        }
    }
}

extension Keybind {
    var keyCodeName: String { keyCodeToName(keyCode) }

    /// Modifier labels in badge order, for rows that show their own key.
    static func modifierLabels(_ modifiers: ModifierFlags) -> [String] {
        var parts: [String] = []
        if modifiers.contains(.hypr) { parts.append("HYPR") }
        if modifiers.contains(.control) { parts.append("⌃") }
        if modifiers.contains(.option) { parts.append("⌥") }
        if modifiers.contains(.shift) { parts.append("⇧") }
        if modifiers.contains(.command) { parts.append("⌘") }
        return parts
    }

    func badgeLabels() -> [String] {
        Self.modifierLabels(modifiers) + [keyCodeName]
    }

    /// the chord in words, like "Hypr+Shift+S" or "Ctrl+Opt+Space"
    var chordText: String {
        var parts: [String] = []
        if modifiers.contains(.hypr) { parts.append("Hypr") }
        if modifiers.contains(.control) { parts.append("Ctrl") }
        if modifiers.contains(.option) { parts.append("Opt") }
        if modifiers.contains(.shift) { parts.append("Shift") }
        if modifiers.contains(.command) { parts.append("Cmd") }
        return (parts + [keyCodeName]).joined(separator: "+")
    }

    var actionIcon: String {
        switch action {
        case .focusDirection(let d):
            switch d {
            case .left:  return "arrow.left"
            case .right: return "arrow.right"
            case .up:    return "arrow.up"
            case .down:  return "arrow.down"
            }
        case .swapDirection:
            return "arrow.left.arrow.right"
        case .switchWorkspace:
            return "number.circle"
        case .moveToWorkspace:
            return "arrow.up.right.square"
        case .moveToWorkspaceAndFollow:
            return "arrow.up.right.square.fill"
        case .moveWindowToMonitor:
            return "rectangle.2.swap"
        case .focusMonitor:
            return "display"
        case .toggleFloating:
            return "macwindow.and.cursorarrow"
        case .toggleSplit:
            return "rectangle.split.2x1"
        case .showKeybinds:
            return "keyboard"
        case .showWorkspaceOverview:
            return "rectangle.grid.3x2"
        case .launchApp:
            return "app"
        case .focusMenuBar:
            return "menubar.rectangle"
        case .focusFloating:
            return "macwindow.on.rectangle"
        case .moveToNextEmptyWorkspace:
            return "rectangle.stack.badge.plus"
        case .toggleMaximize:
            return "arrow.up.left.and.arrow.down.right"
        case .closeWindow:
            return "xmark.circle"
        case .cycleWorkspace:
            return "arrow.clockwise.circle"
        case .cycleWindowFocus(let d):
            return d > 0 ? "arrow.clockwise" : "arrow.counterclockwise"
        case .toggleScratchpad:
            return "tray"
        case .moveToScratchpad:
            return "tray.and.arrow.down"
        case .toggleCustomScratchpad:
            return "tray"
        case .resizeDirection:
            return "arrow.up.left.and.arrow.down.right"
        case .toggleTiling:
            return "pause.circle"
        case .runCommand:
            return "terminal"
        case .saveLayout:
            return "square.and.arrow.down"
        case .restoreLayout:
            return "square.and.arrow.up"
        case .retileAll:
            return "rectangle.3.group"
        case .showWindowRules:
            return "slider.horizontal.3"
        case .toggleWorkspaceFloating:
            return "square.on.square"
        case .toggleOverlaysInCaptures:
            return "camera.viewfinder"
        }
    }

    // the magenta ○ suffix. see Action.showsFloatingMarker
    func showsFloatingMarker(scratchpadTilesSentWindows: Bool) -> Bool {
        action.showsFloatingMarker(scratchpadTilesSentWindows: scratchpadTilesSentWindows)
    }

    var actionDescription: String { actionDescription(scratchpads: UserConfig.shared.scratchpads) }

    /// The row title. A custom scratchpad's toggle reads "Toggle <Name>"
    /// from `scratchpads`.
    func actionDescription(scratchpads: [ScratchpadDefinition]) -> String {
        switch action {
        case .focusDirection(let d):        return "Focus \(d.rawValue.capitalized)"
        case .swapDirection(let d):         return "Swap \(d.rawValue.capitalized)"
        case .switchWorkspace(let n):       return "Switch to Workspace \(n)"
        case .moveToWorkspace(let n):       return "Move to Workspace \(n)"
        case .moveToWorkspaceAndFollow(let n): return "Move to Workspace \(n) and Follow"
        case .moveWindowToMonitor(let d):
            switch d {
            case .left:  return "Move Window to Left Monitor"
            case .right: return "Move Window to Right Monitor"
            case .up:    return "Move Window to Upper Monitor"
            case .down:  return "Move Window to Lower Monitor"
            }
        case .focusMonitor(let d):
            switch d {
            case .left:  return "Focus Left Monitor"
            case .right: return "Focus Right Monitor"
            case .up:    return "Focus Upper Monitor"
            case .down:  return "Focus Lower Monitor"
            }
        case .toggleFloating:               return "Toggle Floating"
        case .toggleSplit:                  return "Toggle Split Direction"
        case .showKeybinds:                 return "Show Keybind Overlay"
        case .showWorkspaceOverview:        return "Show Workspace Overview"
        case .launchApp(let b):             return "Launch \(appDisplayName(for: b))"
        case .focusMenuBar:                 return "Focus Menu Bar"
        case .focusFloating:                return "Cycle Floating Windows"
        case .moveToNextEmptyWorkspace:     return "Move to dedicated workspace"
        case .toggleMaximize:               return "Maximize window"
        case .closeWindow:                  return "Close Window"
        case .cycleWorkspace(let d):        return d > 0 ? "Next Workspace" : "Previous Workspace"
        case .cycleWindowFocus(let d):      return d > 0 ? "Focus Next Window" : "Focus Previous Window"
        case .toggleScratchpad:             return "Toggle Scratchpad"
        case .moveToScratchpad:             return "Send to Scratchpad"
        case .toggleCustomScratchpad(let id):
            return "Toggle \(ScratchpadSettings.name(of: id, in: scratchpads))"
        case .resizeDirection(let d):       return "Resize \(d.rawValue.capitalized)"
        case .toggleTiling:                 return "Pause / Resume Tiling"
        case .runCommand(let label, let cmd): return Keybind.commandDescription(label: label, command: cmd)
        case .saveLayout:                   return "Save Layout"
        case .restoreLayout:                return "Restore Layout"
        case .retileAll:                    return "Retile All Spaces"
        case .showWindowRules:              return "Show Window Rules"
        case .toggleWorkspaceFloating:      return "Float or Tile Workspace"
        case .toggleOverlaysInCaptures:     return "Show or Hide Overlays in Recordings"
        }
    }

    /// Row title for a `runCommand` bind: the user's label when they gave
    /// one, else the program's basename.
    static func commandDescription(label: String, command: String) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { return trimmed }
        guard let program = (try? CommandLineParser.tokenize(command))?.first else {
            return "Run command"
        }
        return "Run \((program as NSString).lastPathComponent)"
    }
}
