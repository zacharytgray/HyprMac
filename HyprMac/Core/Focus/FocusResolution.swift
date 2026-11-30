// How the window an action applies to gets chosen. Pure, apart from the AX read
// in `axFocused`, which only runs when the cached candidates fail.

import CoreGraphics

enum FocusResolution {
    enum Source: Equatable {
        case border, lastFocused, accessibility, scratchpadMember
    }

    struct Resolved {
        let source: Source
        let window: HyprWindow
    }

    /// Border, then last focused, then the AX focused window, then the
    /// scratchpad's most recent member. Each must be selectable right now,
    /// except the member, which the layer already vouches for.
    static func resolve(borderID: CGWindowID?,
                        lastFocusedID: CGWindowID,
                        isSelectable: (CGWindowID) -> Bool,
                        cachedWindow: (CGWindowID) -> HyprWindow?,
                        axFocused: () -> HyprWindow?,
                        scratchpadMember: () -> HyprWindow?) -> Resolved? {
        if let borderID, isSelectable(borderID), let window = cachedWindow(borderID) {
            return Resolved(source: .border, window: window)
        }
        if lastFocusedID != 0, isSelectable(lastFocusedID), let window = cachedWindow(lastFocusedID) {
            return Resolved(source: .lastFocused, window: window)
        }
        if let focused = axFocused(), isSelectable(focused.windowID) {
            return Resolved(source: .accessibility, window: focused)
        }
        if let member = scratchpadMember() {
            return Resolved(source: .scratchpadMember, window: member)
        }
        return nil
    }

    /// `true` when `windowID` is a valid focus target right now. While the
    /// scratchpad is up only its summoned members are, tiled within the layer
    /// or floating; the workspace under the scrim is out. Otherwise: assigned
    /// to the cursor's workspace, a visible floating window, or the window
    /// a user activation still holds (`heldUserActivation`) on any screen.
    static func isSelectable(_ windowID: CGWindowID,
                             scratchpadVisible: Bool,
                             isSummoned: (CGWindowID) -> Bool,
                             workspaceWindows: Set<CGWindowID>,
                             floatingWindowIDs: Set<CGWindowID>,
                             isWindowVisible: (CGWindowID) -> Bool,
                             heldActivationID: CGWindowID? = nil) -> Bool {
        if scratchpadVisible { return isSummoned(windowID) }
        if workspaceWindows.contains(windowID) { return true }
        if windowID == heldActivationID { return true }
        return floatingWindowIDs.contains(windowID) && isWindowVisible(windowID)
    }

    /// The window a user activation (Cmd-Tab, a Dock click) focused, while
    /// that still holds: nothing else took focus since, its app is still in
    /// front, and it is on a visible workspace. It stays the target on any
    /// screen. Everything else is scoped to the cursor's workspace, so a
    /// bare Hypr press with the cursor on another monitor used to hand
    /// focus to the tile under the cursor.
    static func heldUserActivation(activatedID: CGWindowID?,
                                   rememberedID: CGWindowID,
                                   ownerPID: (CGWindowID) -> pid_t?,
                                   frontmostPID: pid_t?,
                                   isOnScreen: (CGWindowID) -> Bool) -> CGWindowID? {
        guard let id = activatedID, id != 0, id == rememberedID,
              let owner = ownerPID(id), owner == frontmostPID,
              isOnScreen(id) else { return nil }
        return id
    }
}
