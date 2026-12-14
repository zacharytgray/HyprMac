// Hypr+L: a workspace where every window floats. The decisions are pure
// here so the tests can pin them; `FloatingWindowController` keeps the set
// of floating workspaces and does the moves.

import CoreGraphics

enum WorkspaceFloatMode {
    static let monitorDisabledMessage = "Tiling is off on this display"
    static let scratchpadMessage = "The scratchpad has no floating mode"
    /// Hypr+T on a window of a floating workspace
    static let floatingWorkspaceTileMessage = "Every window floats on this workspace"

    /// Why Hypr+L does nothing, or nil to toggle. A display with tiling off
    /// has no workspace to float, and a scratchpad is no workspace.
    static func refusal(monitorDisabled: Bool, workspace: Int?, scratchpadVisible: Bool) -> String? {
        if monitorDisabled { return monitorDisabledMessage }
        if scratchpadVisible || workspace.map(ScratchpadID.isScratchpad) == true { return scratchpadMessage }
        return nil
    }

    /// What a pass floats before it tiles a workspace: in floating mode,
    /// every window of the pass still tiled. The toggle's own windows, a new
    /// window, one back from hiding, one moved or dragged in. A hidden window
    /// (minimized, its app hidden, a ghost) waits until it comes back.
    static func strays(onWorkspace: Set<CGWindowID>, floatingMode: Bool,
                       floating: Set<CGWindowID>, hidden: Set<CGWindowID>) -> Set<CGWindowID> {
        guard floatingMode else { return [] }
        return onWorkspace.subtracting(floating).subtracting(hidden)
    }

    /// The windows going back to tiling, as Retile All would pick them: the
    /// floaters on the workspace in the walk, less hidden ones and the ones
    /// that float on their own (a pop-up, an Open or Save panel, a size that
    /// can't be set, a float rule or Never tile). A window floated by hand
    /// with Hypr+T tiles, as it does on Retile All.
    static func windowsToTile(onWorkspace: Set<CGWindowID>, listed: Set<CGWindowID>,
                              floating: Set<CGWindowID>, hidden: Set<CGWindowID>,
                              floatsOnItsOwn: (CGWindowID) -> Bool) -> Set<CGWindowID> {
        onWorkspace.intersection(listed).intersection(floating).subtracting(hidden)
            .filter { !floatsOnItsOwn($0) }
    }
}
