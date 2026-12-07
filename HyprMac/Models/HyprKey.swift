// Identifies the physical key acting as the Hypr modifier. Caps Lock
// is the default; the user can pick another modifier or function key
// from the settings UI.

import Carbon
import CoreGraphics

/// Physical key that takes the Hypr modifier role.
///
/// `capsLock` is special — it is remapped to `F18` at the IOKit
/// driver level via `KeyRemapper.usesCapsLockRemap`, so the Carbon
/// key code observed by `HotkeyManager` is `kVK_F18` regardless of
/// the user's choice. Every other case is a key the OS already
/// surfaces to the event tap directly.
enum HyprKey: String, Codable, CaseIterable, Identifiable {
    case capsLock
    case tab
    case grave
    case backslash
    case f13
    case f14
    case f15
    case f16
    case f17
    case f18
    case f19
    case f20
    case leftShift
    case rightShift
    case leftControl
    case rightControl
    case leftOption
    case rightOption
    case leftCommand
    case rightCommand

    var id: String { rawValue }

    var keyCode: UInt16 {
        switch self {
        case .capsLock: return UInt16(kVK_F18)
        case .tab: return UInt16(kVK_Tab)
        case .grave: return UInt16(kVK_ANSI_Grave)
        case .backslash: return UInt16(kVK_ANSI_Backslash)
        case .f13: return UInt16(kVK_F13)
        case .f14: return UInt16(kVK_F14)
        case .f15: return UInt16(kVK_F15)
        case .f16: return UInt16(kVK_F16)
        case .f17: return UInt16(kVK_F17)
        case .f18: return UInt16(kVK_F18)
        case .f19: return UInt16(kVK_F19)
        case .f20: return UInt16(kVK_F20)
        case .leftShift: return UInt16(kVK_Shift)
        case .rightShift: return UInt16(kVK_RightShift)
        case .leftControl: return UInt16(kVK_Control)
        case .rightControl: return UInt16(kVK_RightControl)
        case .leftOption: return UInt16(kVK_Option)
        case .rightOption: return UInt16(kVK_RightOption)
        case .leftCommand: return UInt16(kVK_Command)
        case .rightCommand: return UInt16(kVK_RightCommand)
        }
    }

    var displayName: String {
        switch self {
        case .capsLock: return "Caps Lock"
        case .tab: return "Tab"
        case .grave: return "`"
        case .backslash: return "\\"
        case .f13: return "F13"
        case .f14: return "F14"
        case .f15: return "F15"
        case .f16: return "F16"
        case .f17: return "F17"
        case .f18: return "F18"
        case .f19: return "F19"
        case .f20: return "F20"
        case .leftShift: return "Left Shift"
        case .rightShift: return "Right Shift"
        case .leftControl: return "Left Control"
        case .rightControl: return "Right Control"
        case .leftOption: return "Left Option"
        case .rightOption: return "Right Option"
        case .leftCommand: return "Left Command"
        case .rightCommand: return "Right Command"
        }
    }

    var badgeLabel: String {
        switch self {
        case .capsLock: return "⇪"
        case .tab: return "Tab"
        case .grave: return "`"
        case .backslash: return "\\"
        case .leftShift: return "L⇧"
        case .rightShift: return "R⇧"
        case .leftControl: return "L⌃"
        case .rightControl: return "R⌃"
        case .leftOption: return "L⌥"
        case .rightOption: return "R⌥"
        case .leftCommand: return "L⌘"
        case .rightCommand: return "R⌘"
        default: return displayName
        }
    }

    var pickerIcon: String {
        switch self {
        case .capsLock: return "capslock.fill"
        case .tab: return "arrow.right.to.line"
        case .grave, .backslash: return "keyboard"
        case .leftShift, .rightShift: return "shift"
        case .leftControl, .rightControl, .leftOption, .rightOption, .leftCommand, .rightCommand:
            return "command"
        default: return "keyboard"
        }
    }

    var usesCapsLockRemap: Bool {
        self == .capsLock
    }

    /// Shown under "Double-tap Hypr to toggle Caps Lock" in Settings → Keys.
    static let doubleTapCapsLockNote =
        "Tap the Hypr key twice quickly, with no other key, to turn Caps Lock on or off. "
        + "It does not work in password fields, where macOS hides keys from HyprMac."

    /// Whether Hypr shortcuts (pause/resume, the keybind list, the
    /// overview) still work while tiling is paused.
    ///
    /// Paused, the Hypr key goes back to macOS. Caps Lock loses its F18
    /// remap, so it never reaches the event tap. Tab, backtick and
    /// backslash type again, and reading them as Hypr too would resume
    /// tiling in the middle of typing `\p`. The F keys and the modifier
    /// keys do nothing on their own, so they keep working as Hypr.
    var keepsShortcutsWhilePaused: Bool {
        switch self {
        case .capsLock, .tab, .grave, .backslash: return false
        default: return true
        }
    }

    var nativeModifierFlag: CGEventFlags? {
        switch self {
        case .leftShift, .rightShift: return .maskShift
        case .leftControl, .rightControl: return .maskControl
        case .leftOption, .rightOption: return .maskAlternate
        case .leftCommand, .rightCommand: return .maskCommand
        default: return nil
        }
    }

    var isNativeModifier: Bool {
        nativeModifierFlag != nil
    }

    static func nativeModifierFlag(for keyCode: UInt16) -> CGEventFlags? {
        switch Int(keyCode) {
        case kVK_Shift, kVK_RightShift: return .maskShift
        case kVK_Control, kVK_RightControl: return .maskControl
        case kVK_Option, kVK_RightOption: return .maskAlternate
        case kVK_Command, kVK_RightCommand: return .maskCommand
        default: return nil
        }
    }

    /// Device-dependent left/right modifier bit (`NX_DEVICEL*KEYMASK` /
    /// `NX_DEVICER*KEYMASK` from `IOKit/hidsystem/IOLLEvent.h`). Real
    /// hardware `flagsChanged` events carry this per-side bit alongside
    /// `nativeModifierFlag(for:)`; synthetic events may omit it.
    static func deviceModifierMask(for keyCode: UInt16) -> UInt64? {
        switch Int(keyCode) {
        case kVK_Control: return UInt64(NX_DEVICELCTLKEYMASK)
        case kVK_RightControl: return UInt64(NX_DEVICERCTLKEYMASK)
        case kVK_Shift: return UInt64(NX_DEVICELSHIFTKEYMASK)
        case kVK_RightShift: return UInt64(NX_DEVICERSHIFTKEYMASK)
        case kVK_Command: return UInt64(NX_DEVICELCMDKEYMASK)
        case kVK_RightCommand: return UInt64(NX_DEVICERCMDKEYMASK)
        case kVK_Option: return UInt64(NX_DEVICELALTKEYMASK)
        case kVK_RightOption: return UInt64(NX_DEVICERALTKEYMASK)
        default: return nil
        }
    }

    static func siblingModifierKeyCode(for keyCode: UInt16) -> UInt16? {
        switch Int(keyCode) {
        case kVK_Control: return UInt16(kVK_RightControl)
        case kVK_RightControl: return UInt16(kVK_Control)
        case kVK_Shift: return UInt16(kVK_RightShift)
        case kVK_RightShift: return UInt16(kVK_Shift)
        case kVK_Command: return UInt16(kVK_RightCommand)
        case kVK_RightCommand: return UInt16(kVK_Command)
        case kVK_Option: return UInt16(kVK_RightOption)
        case kVK_RightOption: return UInt16(kVK_Option)
        default: return nil
        }
    }

    static func isNativeModifierKeyCode(_ keyCode: UInt16) -> Bool {
        nativeModifierFlag(for: keyCode) != nil
    }

    static func isKeyCode(_ keyCode: UInt16, sameNativeModifierAs flag: CGEventFlags, excluding excludedKeyCode: UInt16) -> Bool {
        keyCode != excludedKeyCode && nativeModifierFlag(for: keyCode) == flag
    }
}

// MARK: - picker choices

extension HyprKey {
    /// Keys the Settings → Keys picker offers, in picker order.
    ///
    /// Shift and Control are left out because default binds add them on
    /// top of Hypr. Tab and backtick are left out because each one is the
    /// key of a default bind (Hypr+Tab, Hypr+Shift+Tab, Hypr+`). Those
    /// cases stay in the enum so an existing config still decodes and
    /// keeps its key.
    static let pickerChoices: [HyprKey] = [
        .capsLock, .backslash,
        .f13, .f14, .f15, .f16, .f17, .f18, .f19, .f20,
        .leftOption, .rightOption, .leftCommand, .rightCommand
    ]

    var isOffered: Bool { Self.pickerChoices.contains(self) }

    /// Picker rows for a config whose key is `current`. A key that is no
    /// longer offered is appended so the picker still has a matching tag.
    /// It drops out once the user picks something else.
    static func pickerRows(for current: HyprKey) -> [HyprKey] {
        current.isOffered ? pickerChoices : pickerChoices + [current]
    }

    /// One sentence shown under the picker when the saved key is no longer
    /// offered. nil for offered keys.
    var notRecommendedNote: String? {
        var name = displayName
        let reason: String
        switch self {
        case .leftShift, .rightShift:
            reason = "many default shortcuts add Shift to Hypr"
        case .leftControl, .rightControl:
            reason = "several default shortcuts add Control to Hypr"
        case .tab:
            reason = "it blocks the default Hypr+Tab and Hypr+Shift+Tab shortcuts that cycle workspaces"
        case .grave:
            name = "Backtick (`)"
            reason = "it blocks the default Hypr+` shortcut that focuses the menu bar"
        default:
            return nil
        }
        return "\(name) is no longer recommended as the Hypr key because \(reason)."
    }

    /// Heads-up shown under the picker for the left-hand Option and Command
    /// keys. The left key plus a key HyprMac binds goes to HyprMac, so the
    /// right-hand key keeps those macOS shortcuts. The examples are keys
    /// the defaults bind with plain Hypr. nil for other keys.
    var leftModifierNote: String? {
        switch self {
        case .leftOption:
            return "With the left ⌥ as Hypr, ⌥ shortcuts on keys HyprMac uses, like ⌥← and ⌥→, go to HyprMac. Use the right ⌥ for them."
        case .leftCommand:
            return "With the left ⌘ as Hypr, ⌘ shortcuts on keys HyprMac uses, like ⌘S, ⌘T, ⌘W and ⌘1–9, go to HyprMac. Use the right ⌘ for them."
        default:
            return nil
        }
    }
}
