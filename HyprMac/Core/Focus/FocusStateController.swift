// Canonical focus state. Holds the last-focused window id and exposes the
// border tracking id through `FocusBorder`, so the rest of the codebase
// reads "what should have keyboard focus" from one place.

import Cocoa

/// Canonical focus state shared across orchestration code.
///
/// Owns the last-focus intent — the id of the window most recently asked
/// to be focused, whether by programmatic action or FFM. The focus border
/// itself owns its tracked id (set as a side effect of `show`/`hide`);
/// this controller exposes that as a pass-through getter so callers do
/// not have to know about `FocusBorder` directly.
///
/// Every transition is logged at `.debug` under the `.focus` category, so
/// the focus history is greppable from Console.
///
/// Threading: main-thread only. No synchronization.
final class FocusStateController {
    let focusBorder: FocusBorder

    /// ID of the window most recently asked to be focused (programmatic
    /// focus or FFM). `0` means "no specific intent" — used as a sentinel
    /// before initial state is established or after focus is cleared.
    private(set) var lastFocusedID: CGWindowID = 0
    private(set) var generation: UInt64 = 0

    /// The window the user brought forward themselves: Cmd-Tab, a Dock
    /// click, an app that put its own window in front. Its focus holds on
    /// any screen, wherever the cursor is, until anything else takes
    /// focus. `nil` once another window is recorded.
    private(set) var userActivatedID: CGWindowID?

    /// Windows recorded as focus, newest first, each once. A focus move
    /// into another display lands on the one focused there last.
    private(set) var recentIDs: [CGWindowID] = []
    static let recentLimit = 32

    /// Pass-through to `FocusBorder.trackedWindowID`. Lets callers read
    /// the bordered window without depending on `FocusBorder` directly.
    var borderTrackedID: CGWindowID? { focusBorder.trackedWindowID }

    /// Fired after every focus transition (the status bar export listens).
    var onChange: () -> Void = {}
    /// Fired after every focus transition with the window focus left and
    /// the one it went to. The workspace orchestrator remembers, per
    /// workspace, the window focus left it from.
    var onMove: (_ from: CGWindowID, _ to: CGWindowID) -> Void = { _, _ in }

    init(focusBorder: FocusBorder) {
        self.focusBorder = focusBorder
    }

    /// Record `id` as the new focus intent and log the transition.
    ///
    /// No-op when the id is already current. Does not call AX or touch
    /// the border.
    ///
    /// - Parameter reason: short tag for the log line (e.g.
    ///   `"ensureFocus-tiled"`, `"syncTracker-floating"`). Surfaces in
    ///   Console under category `.focus`.
    func recordFocus(_ id: CGWindowID, reason: String) {
        if id != userActivatedID { userActivatedID = nil }
        guard lastFocusedID != id else { return }
        let prev = lastFocusedID
        lastFocusedID = id
        generation &+= 1
        if id != 0 {
            recentIDs.removeAll { $0 == id }
            recentIDs.insert(id, at: 0)
            if recentIDs.count > Self.recentLimit { recentIDs.removeLast() }
        }
        HyprWindow.reassert.moved(to: id)
        hyprLog(.debug, .focus, "focus \(prev) → \(id) (\(reason))")
        onMove(prev, id)
        onChange()
    }

    /// `id` is gone, or its number now names another window: it leaves
    /// the recency list, so a recycled id starts with none.
    func forget(_ id: CGWindowID) {
        recentIDs.removeAll { $0 == id }
    }

    /// Record `id` as focus the user chose by activating its app. Unlike a
    /// plain `recordFocus`, it holds over the cursor's screen until another
    /// window is recorded (see `FocusResolution.heldUserActivation`).
    func recordUserActivation(_ id: CGWindowID, reason: String) {
        recordFocus(id, reason: reason)
        userActivatedID = id
    }
}
