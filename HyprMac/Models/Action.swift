// User-triggerable actions. The `Action` enum is the protocol between
// `HotkeyManager` (which produces values) and `ActionDispatcher` (which
// applies them).

import Foundation

/// Cardinal direction parameter used by focus / swap / move-workspace
/// actions.
enum Direction: String, Codable {
    case left, right, up, down
}

/// Every keybind-triggerable action.
///
/// Cases with associated values carry the action's parameter
/// (`Direction`, workspace number, bundle id). Round-trip stable in
/// JSON via the custom `Codable` implementation below — wire-format
/// case keys are frozen at the v0.4.2 names indefinitely.
enum Action: Equatable {
    case focusDirection(Direction)
    case swapDirection(Direction)
    case switchWorkspace(Int)
    case moveToWorkspace(Int)
    /// Move the focused window to workspace N, then switch to N with that
    /// window focused. A refused move does not switch.
    case moveToWorkspaceAndFollow(Int)
    /// Move the focused window to the nearest monitor in that direction,
    /// onto its visible workspace. Left and right serve side-by-side
    /// arrangements, up and down stacked ones. Encodes
    /// under the legacy `"moveWorkspaceToMonitor"` wire key — the
    /// action was repurposed when static workspace anchoring made
    /// workspace-to-monitor moves a permanent no-op.
    case moveWindowToMonitor(Direction)
    /// Move focus to the nearest display in that direction, tiling on or
    /// off: the window focused there last, else its frontmost. An empty
    /// display takes the cursor.
    case focusMonitor(Direction)
    case toggleFloating
    case toggleSplit
    case showKeybinds
    case showWorkspaceOverview
    case launchApp(bundleID: String)
    case focusMenuBar
    case focusFloating
    /// Move the focused window to the next empty workspace anchored to
    /// its current display, switch there, and tile it as the sole window.
    case moveToNextEmptyWorkspace
    /// Fill the display with the focused window, over the others on its
    /// workspace, or put it back. The layout underneath does not change.
    case toggleMaximize
    case closeWindow
    /// Cycle through occupied workspaces on the current monitor.
    /// `+1` advances to the next occupied workspace; `-1` rewinds.
    case cycleWorkspace(Int)
    /// Focus the next (`+1`, clockwise) or previous (`-1`, counterclockwise)
    /// tile on the focused workspace, going around the tiling area from the
    /// top-left tile and wrapping at the ends. Floating windows are not in
    /// the cycle.
    case cycleWindowFocus(Int)
    /// Toggle the scratchpad layer — summon all scratchpad windows over a
    /// scrim, or park them back.
    case toggleScratchpad
    /// Send the focused window to the scratchpad (or put a summoned
    /// scratchpad window away — the key is symmetric).
    case moveToScratchpad
    /// Show or put away the custom scratchpad with this ID
    /// (`ScratchpadID.workspace`, 101 and up). Its name lives in
    /// `config.scratchpads`. Main keeps `toggleScratchpad`.
    case toggleCustomScratchpad(Int)
    /// Resize the focused window by moving the nearest matching-axis split
    /// boundary in the BSP tree one step in that direction.
    case resizeDirection(Direction)
    /// Pause or resume tiling while keeping this recovery shortcut active.
    case toggleTiling
    /// Run a user-supplied command line directly (never through a shell).
    /// `label` is the display name shown in the keybind list and overlay;
    /// an empty label falls back to the program's basename.
    case runCommand(label: String, command: String)
    /// Save each workspace's windows and tree shape for the active
    /// display configuration.
    case saveLayout
    /// Restore the saved layout for the active display configuration.
    case restoreLayout
    /// Redistribute every window across its workspaces and retile, the
    /// menu bar's "Retile all spaces". Also moves pinned apps' windows
    /// back onto their pinned workspaces.
    case retileAll
    /// The window rules overlay for the focused window: float or tile it
    /// once, always for its app or for windows with a title like its own,
    /// or forget the rule that covers it.
    case showWindowRules
    /// Float every window on the workspace under the cursor where it stands,
    /// and new ones there too, or retile that workspace fresh. Kept in memory
    /// only: a relaunch tiles every workspace again.
    case toggleWorkspaceFloating
    /// Show or hide HyprMac's own overlays (borders, dimming, drop previews)
    /// in screenshots, recordings and screen sharing. No default key.
    case toggleOverlaysInCaptures
}

// MARK: - Codable

// Custom `Codable` preserving the v0.4.2 wire format byte-for-byte. The
// synthesized format (which user configs were written with) places the
// case name at the outer key and the associated value under "_0" (or
// the parameter label for named associated values).
//
// JSON case keys are an API guarantee — the decoder accepts both old
// and new spellings as aliases, but the encoder always writes the
// canonical (legacy) names so existing user configs do not see churn
// after an in-code rename.

extension Action: Codable {

    /// JSON wire-format case keys. Frozen at the v0.4.2 names forever:
    /// `switchWorkspace` / `moveToWorkspace` encode under their legacy
    /// `"switchDesktop"` / `"moveToDesktop"` keys so existing configs
    /// load cleanly across in-code renames.
    private enum CaseKey: String, CodingKey {
        case focusDirection
        case swapDirection
        case switchWorkspace        = "switchDesktop"
        case moveToWorkspace        = "moveToDesktop"
        case moveToWorkspaceAndFollow
        case moveWindowToMonitor    = "moveWorkspaceToMonitor"
        case focusMonitor
        case toggleFloating
        case toggleSplit
        case showKeybinds
        case showWorkspaceOverview
        case launchApp
        case focusMenuBar
        case focusFloating
        case moveToNextEmptyWorkspace
        case toggleMaximize
        case closeWindow
        case cycleWorkspace
        case cycleWindowFocus
        case toggleScratchpad
        case moveToScratchpad
        case toggleCustomScratchpad
        case resizeDirection
        case toggleTiling
        case runCommand
        case saveLayout
        case restoreLayout
        case retileAll
        case showWindowRules
        case toggleWorkspaceFloating
        case toggleOverlaysInCaptures
    }

    /// Accepted-but-not-emitted aliases. Lets a hand-edited config
    /// using the new in-code spellings decode; the encoder always
    /// writes the canonical (legacy) key from `CaseKey.rawValue`.
    private static let aliases: [String: CaseKey] = [
        "switchWorkspace": .switchWorkspace,
        "moveToWorkspace": .moveToWorkspace,
        "moveWindowToMonitor": .moveWindowToMonitor,
    ]

    private enum PayloadKey: String, CodingKey {
        case _0
        case bundleID
        case label
        case command
    }

    init(from decoder: Decoder) throws {
        let outer = try decoder.container(keyedBy: AnyKey.self)
        guard let raw = outer.allKeys.first else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "Action: empty container, no case key"))
        }
        let resolved: CaseKey
        if let direct = CaseKey(stringValue: raw.stringValue) {
            resolved = direct
        } else if let aliased = Self.aliases[raw.stringValue] {
            resolved = aliased
        } else {
            throw DecodingError.dataCorruptedError(
                forKey: raw, in: outer,
                debugDescription: "Action: unknown case key '\(raw.stringValue)'")
        }
        let inner = try outer.nestedContainer(keyedBy: PayloadKey.self, forKey: raw)

        switch resolved {
        case .focusDirection:
            self = .focusDirection(try Self.decodeDirection(inner, field: "focusDirection"))
        case .swapDirection:
            self = .swapDirection(try Self.decodeDirection(inner, field: "swapDirection"))
        case .moveWindowToMonitor:
            self = .moveWindowToMonitor(try Self.decodeDirection(inner, field: "moveWindowToMonitor"))
        case .focusMonitor:
            self = .focusMonitor(try Self.decodeDirection(inner, field: "focusMonitor"))
        case .switchWorkspace:
            self = .switchWorkspace(try inner.decode(Int.self, forKey: ._0))
        case .moveToWorkspace:
            self = .moveToWorkspace(try inner.decode(Int.self, forKey: ._0))
        case .moveToWorkspaceAndFollow:
            self = .moveToWorkspaceAndFollow(try inner.decode(Int.self, forKey: ._0))
        case .cycleWorkspace:
            self = .cycleWorkspace(try inner.decode(Int.self, forKey: ._0))
        case .cycleWindowFocus:
            // a hand-edited step keeps its sign. 0 or a bigger number still
            // means one window
            let step = try inner.decode(Int.self, forKey: ._0)
            self = .cycleWindowFocus(step < 0 ? -1 : 1)
        case .launchApp:
            self = .launchApp(bundleID: try inner.decode(String.self, forKey: .bundleID))
        case .toggleFloating: self = .toggleFloating
        case .toggleSplit:    self = .toggleSplit
        case .showKeybinds:   self = .showKeybinds
        case .showWorkspaceOverview: self = .showWorkspaceOverview
        case .focusMenuBar:   self = .focusMenuBar
        case .focusFloating:  self = .focusFloating
        case .moveToNextEmptyWorkspace: self = .moveToNextEmptyWorkspace
        case .toggleMaximize: self = .toggleMaximize
        case .closeWindow:    self = .closeWindow
        case .toggleScratchpad: self = .toggleScratchpad
        case .moveToScratchpad: self = .moveToScratchpad
        case .toggleCustomScratchpad:
            // only a custom ID. 0 would be a second main toggle, and an older
            // build reads none of it anyway
            let id = try inner.decode(Int.self, forKey: ._0)
            guard id >= ScratchpadID.firstCustom else {
                throw DecodingError.dataCorruptedError(
                    forKey: ._0, in: inner,
                    debugDescription: "toggleCustomScratchpad: \(id) is not a custom scratchpad")
            }
            self = .toggleCustomScratchpad(id)
        case .toggleTiling: self = .toggleTiling
        case .runCommand:
            // command is required (same as launchApp's bundleID); a missing
            // label is tolerated and decodes empty.
            self = .runCommand(
                label: try inner.decodeIfPresent(String.self, forKey: .label) ?? "",
                command: try inner.decode(String.self, forKey: .command))
        case .resizeDirection:
            self = .resizeDirection(try Self.decodeDirection(inner, field: "resizeDirection"))
        case .saveLayout:    self = .saveLayout
        case .restoreLayout: self = .restoreLayout
        case .retileAll:     self = .retileAll
        case .showWindowRules: self = .showWindowRules
        case .toggleWorkspaceFloating: self = .toggleWorkspaceFloating
        case .toggleOverlaysInCaptures: self = .toggleOverlaysInCaptures
        }
    }

    /// Decode a `Direction`, logging a warning and falling back to
    /// `.right` on a malformed string, so the bind is kept rather than
    /// dropped. Pinned by `KeybindDecoderToleranceTests`.
    private static func decodeDirection(_ c: KeyedDecodingContainer<PayloadKey>,
                                        field: String) throws -> Direction {
        let raw = try c.decode(String.self, forKey: ._0)
        if let d = Direction(rawValue: raw) { return d }
        hyprLog(.warning, .config,
                "malformed direction '\(raw)' in \(field); falling back to .right")
        return .right
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CaseKey.self)
        switch self {
        case .focusDirection(let d):
            var p = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .focusDirection)
            try p.encode(d.rawValue, forKey: ._0)
        case .swapDirection(let d):
            var p = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .swapDirection)
            try p.encode(d.rawValue, forKey: ._0)
        case .moveWindowToMonitor(let d):
            var p = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .moveWindowToMonitor)
            try p.encode(d.rawValue, forKey: ._0)
        case .focusMonitor(let d):
            var p = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .focusMonitor)
            try p.encode(d.rawValue, forKey: ._0)
        case .switchWorkspace(let n):
            var p = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .switchWorkspace)
            try p.encode(n, forKey: ._0)
        case .moveToWorkspace(let n):
            var p = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .moveToWorkspace)
            try p.encode(n, forKey: ._0)
        case .moveToWorkspaceAndFollow(let n):
            var p = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .moveToWorkspaceAndFollow)
            try p.encode(n, forKey: ._0)
        case .cycleWorkspace(let n):
            var p = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .cycleWorkspace)
            try p.encode(n, forKey: ._0)
        case .cycleWindowFocus(let n):
            var p = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .cycleWindowFocus)
            try p.encode(n, forKey: ._0)
        case .launchApp(let b):
            var p = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .launchApp)
            try p.encode(b, forKey: .bundleID)
        case .toggleFloating:
            _ = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .toggleFloating)
        case .toggleSplit:
            _ = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .toggleSplit)
        case .showKeybinds:
            _ = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .showKeybinds)
        case .showWorkspaceOverview:
            _ = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .showWorkspaceOverview)
        case .focusMenuBar:
            _ = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .focusMenuBar)
        case .focusFloating:
            _ = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .focusFloating)
        case .moveToNextEmptyWorkspace:
            _ = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .moveToNextEmptyWorkspace)
        case .toggleMaximize:
            _ = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .toggleMaximize)
        case .closeWindow:
            _ = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .closeWindow)
        case .toggleScratchpad:
            _ = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .toggleScratchpad)
        case .moveToScratchpad:
            _ = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .moveToScratchpad)
        case .toggleCustomScratchpad(let id):
            var p = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .toggleCustomScratchpad)
            try p.encode(id, forKey: ._0)
        case .resizeDirection(let d):
            var p = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .resizeDirection)
            try p.encode(d.rawValue, forKey: ._0)
        case .toggleTiling:
            _ = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .toggleTiling)
        case .runCommand(let label, let command):
            var p = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .runCommand)
            try p.encode(label, forKey: .label)
            try p.encode(command, forKey: .command)
        case .saveLayout:
            _ = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .saveLayout)
        case .restoreLayout:
            _ = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .restoreLayout)
        case .retileAll:
            _ = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .retileAll)
        case .showWindowRules:
            _ = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .showWindowRules)
        case .toggleWorkspaceFloating:
            _ = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .toggleWorkspaceFloating)
        case .toggleOverlaysInCaptures:
            _ = c.nestedContainer(keyedBy: PayloadKey.self, forKey: .toggleOverlaysInCaptures)
        }
    }
}

/// Dynamic `CodingKey` used to read the action's outer case-name key
/// without pre-declaring every accepted alias as a `CodingKey` case.
private struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}
