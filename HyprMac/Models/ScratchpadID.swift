// Which scratchpad. Its number is also the pseudo-workspace its windows are
// assigned to, so WorkspaceManager, TilingKey and window rules keep speaking
// integers and need no lookup table. Main is 0. Custom ones start at 101.
// Regular workspaces are 1-10, and 11-100 is no scratchpad.
//
// Code asks this type, never "is the workspace 0".

struct ScratchpadID: Hashable, Comparable, CustomStringConvertible {
    /// also the pseudo-workspace number its windows are assigned to
    let workspace: Int

    static let main = ScratchpadID(unchecked: 0)
    static let firstCustom = 101

    /// nil for a number that is no scratchpad
    init?(workspace: Int) {
        guard Self.isScratchpad(workspace) else { return nil }
        self.workspace = workspace
    }

    private init(unchecked workspace: Int) {
        self.workspace = workspace
    }

    /// "is this any scratchpad?", from the number alone. needs no registry:
    /// a window left on a deleted scratchpad's number still reads as a
    /// scratchpad window, which is the safe answer
    static func isScratchpad(_ workspace: Int) -> Bool {
        workspace == main.workspace || workspace >= firstCustom
    }

    var isMain: Bool { self == .main }

    /// main holds any window. a custom one owns every window of its apps
    var ownsWholeApps: Bool { !isMain }

    static func < (lhs: ScratchpadID, rhs: ScratchpadID) -> Bool { lhs.workspace < rhs.workspace }

    var description: String { isMain ? "main" : "scratchpad \(workspace)" }
}
