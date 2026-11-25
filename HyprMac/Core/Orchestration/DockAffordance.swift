// What an outside app activation (Dock click, Cmd-Tab) does when none of that
// app's windows are on screen, and where a minimized window that comes back
// takes the user. Pure; `WindowManager.appDidActivate` and the discovery poll
// run it.

import Foundation

enum DockAffordance: Equatable {
    case none
    /// All the app's unseen windows include a hidden scratchpad. Summon that
    /// layer: switching to its workspace would range-guard into a no-op and
    /// strand the activation.
    case showScratchpad(ScratchpadID)
    case switchWorkspace(Int)

    static func decide(appWorkspaces: [Int],
                       visibleWorkspaces: Set<Int>,
                       visibleScratchpad: ScratchpadID?) -> DockAffordance {
        guard !anyVisible(appWorkspaces, visibleWorkspaces: visibleWorkspaces,
                          visibleScratchpad: visibleScratchpad) else { return .none }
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
