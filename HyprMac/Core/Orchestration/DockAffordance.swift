// What an outside app activation (Dock click, Cmd-Tab) does when none of that
// app's windows are on screen, and where a minimized window that comes back
// takes the user. Pure; `WindowManager.appDidActivate` and the discovery poll
// run it. `UserActivationFocus` is the window such an activation leaves
// HyprMac focused on, and the window its switch leaves key.

import CoreGraphics
import Foundation

enum DockAffordance: Equatable {
    case none
    /// All the app's unseen windows include a hidden scratchpad. Summon that
    /// layer: switching to its workspace would range-guard into a no-op and
    /// strand the activation.
    case showScratchpad(ScratchpadID)
    case switchWorkspace(Int)

    /// `keyWorkspace` is where the window macOS made key for the app lives,
    /// when HyprMac tracks it. It wins over the lowest hidden workspace: the
    /// user picked the app, and macOS picked that window (issue #123).
    static func decide(appWorkspaces: [Int],
                       keyWorkspace: Int? = nil,
                       visibleWorkspaces: Set<Int>,
                       visibleScratchpad: ScratchpadID?) -> DockAffordance {
        guard !anyVisible(appWorkspaces, visibleWorkspaces: visibleWorkspaces,
                          visibleScratchpad: visibleScratchpad) else { return .none }
        if let key = keyWorkspace, appWorkspaces.contains(key), !visibleWorkspaces.contains(key) {
            if let scratchpad = ScratchpadID(workspace: key) {
                if scratchpad != visibleScratchpad { return .showScratchpad(scratchpad) }
            } else {
                return .switchWorkspace(key)
            }
        }
        let hidden = appWorkspaces.filter { !visibleWorkspaces.contains($0) }
        // the lowest ID among the app's hidden scratchpads
        if let scratchpad = hidden.compactMap({ ScratchpadID(workspace: $0) })
            .filter({ $0 != visibleScratchpad }).min() {
            return .showScratchpad(scratchpad)
        }
        if let target = hidden.filter({ !ScratchpadID.isScratchpad($0) }).min() { return .switchWorkspace(target) }
        return .none
    }

    /// A minimized or Cmd-H'd window of the frontmost app came back on a
    /// hidden workspace. The app's activation (Dock click, `open -a`) ran
    /// first and saw no window to go to, and Cmd-Tab alone does not
    /// un-minimize, so the return is the user's signal. Go to the returned
    /// window's workspace instead of parking it. Nil when the app already
    /// shows a window, or the window lives in a scratchpad, which handles
    /// its own returns.
    static func returnTarget(returnedWorkspaces: [Int],
                             appWorkspaces: [Int],
                             visibleWorkspaces: Set<Int>,
                             visibleScratchpad: ScratchpadID?) -> Int? {
        guard !anyVisible(appWorkspaces, visibleWorkspaces: visibleWorkspaces,
                          visibleScratchpad: visibleScratchpad) else { return nil }
        return returnedWorkspaces
            .filter { !visibleWorkspaces.contains($0) && !ScratchpadID.isScratchpad($0) }
            .min()
    }

    private static func anyVisible(_ workspaces: [Int], visibleWorkspaces: Set<Int>,
                                   visibleScratchpad: ScratchpadID?) -> Bool {
        workspaces.contains {
            visibleWorkspaces.contains($0) || (visibleScratchpad != nil && ScratchpadID(workspace: $0) == visibleScratchpad)
        }
    }
}

/// Which window HyprMac focuses after the user activates an app (Cmd-Tab, a
/// Dock click). macOS has already made one of the app's windows key; that
/// one is the user's pick, and HyprMac's own choices (a switch's remembered
/// tile, the first tile in the walk) must not replace it (issue #123).
enum UserActivationFocus {
    /// The window a switch to `workspace` lands on: the key window when it
    /// lives there, else the app's lowest window there. Nil when the app has
    /// none there, and the switch picks as usual.
    static func switchPick(workspace: Int, keyWindowID: CGWindowID?,
                           appWindows: [CGWindowID: Int]) -> CGWindowID? {
        if let key = keyWindowID, appWindows[key] == workspace { return key }
        return appWindows.filter { $0.value == workspace }.keys.min()
    }

    /// What a switch made for a user activation does right before it
    /// focuses its pick, from the app's key window read then.
    enum SwitchKey: Equatable {
        /// no usable key window: focus and raise the pick as usual
        case focusPick
        /// macOS already made the pick key: write nothing. a focus write
        /// would take the keyboard back from a pop-up the app makes key a
        /// moment later (#126)
        case pickAlreadyKey
        /// the app made another window key after the user activated it (a
        /// pop-up it opened, or a new window): leave it key. focusing the
        /// pick would take the keyboard from it and raise the pick over it
        /// (#126)
        case keep(CGWindowID)
    }

    /// `best` is the window the switch would focus: the pick, or the modal
    /// dialog holding it. A window HyprMac parked on a hidden workspace
    /// never wins, and an admitted one wins only while it is on screen. A
    /// window not admitted yet always wins: the app just opened it, and it
    /// can be key before the window list shows it (about 20 ms on the hub)
    /// or while it fades in.
    static func switchKey(pick: CGWindowID, best: CGWindowID, keyWindowID: CGWindowID?,
                          workspaceOf: (CGWindowID) -> Int?,
                          isWorkspaceVisible: (Int) -> Bool,
                          isOnScreen: (CGWindowID) -> Bool) -> SwitchKey {
        guard let key = keyWindowID else { return .focusPick }
        if key == best { return .pickAlreadyKey }
        // the pick is key under its modal dialog: focus lands on the dialog
        if key == pick { return .focusPick }
        guard let workspace = workspaceOf(key) else { return .keep(key) }
        return isWorkspaceVisible(workspace) && isOnScreen(key) ? .keep(key) : .focusPick
    }

    /// An activation that needed no switch: the key window to move focus
    /// and the border to, nil when focus already sits there or the key
    /// window is not one the user can see. HyprMac moves no window here;
    /// macOS already made it key.
    static func adopt(keyWindowID: CGWindowID?, appWindowIDs: Set<CGWindowID>,
                      focusedID: CGWindowID, borderID: CGWindowID?,
                      isOnScreen: (CGWindowID) -> Bool) -> CGWindowID? {
        guard let key = keyWindowID, appWindowIDs.contains(key), isOnScreen(key) else { return nil }
        if key == focusedID && key == borderID { return nil }
        return key
    }
}
