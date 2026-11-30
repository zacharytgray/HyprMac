// Single source of truth for window-keyed lifecycle and classification state.
// Holds the dicts that orchestration code reads on every focus, drag,
// tile, and discovery cycle.

import Cocoa

/// Window-keyed state cache shared across the orchestration layer.
///
/// Owns the dicts that classify a window's lifecycle (known? hidden?
/// gone?), behavior (floating?), and last-known geometry. Other subsystems
/// hold a reference to this cache and read and write its stores directly,
/// on the main thread. Its only methods are `setFloating`,
/// `stampFloating` and `forget`.
///
/// What lives here:
/// - `knownWindowIDs` — windows present in the last full cycle
/// - `floatingWindowIDs` — windows excluded from tiling
/// - `popupWindowIDs` — floaters shaped like an app's pop-up, left out of hover
/// - `filePanelWindowIDs` — Open and Save panels floated at first sight
/// - `originalFrames` — pre-tile frames captured for float-toggle restore
/// - `windowOwners` — `wid → pid`, used to distinguish closed-vs-hidden
/// - `hiddenWindowIDs` — windows whose AX element is gone but pid is alive
/// - `reservedHiddenWindowIDs` — hidden windows that still hold a tile slot
/// - `tiledPositions` — last read tiled frames (FFM, focus resolving)
/// - `cachedWindows` — last poll's `HyprWindow` snapshots
///
/// What does not live here: workspace assignment (in `WorkspaceManager`),
/// BSP membership and per-window min sizes (in `TilingEngine` /
/// `MinSizeMemory`), pending-insert IDs (in `TilingEngine`), floating
/// border panels (in `FocusBorder`).
///
/// Threading: main-thread only. No synchronization.
final class WindowStateCache {

    /// `HyprWindow` snapshots keyed by window ID. Written by
    /// `WindowManager.updatePositionCache`, which keeps only visible windows,
    /// and by classification, floating and workspace paths. Read by FFM, drag
    /// detection, focus-border refresh, and the floater raise path.
    var cachedWindows: [CGWindowID: HyprWindow] = [:]

    /// Last read frames of visible non-floating windows, keyed by window ID.
    /// Not the layout's intent, and it can include newcomers not yet in a
    /// tree. FFM and focus resolving
    /// use them as hit rects to match windows without an AX poll; a
    /// finished tiled drag rewrites them. After a layout pass they are the
    /// frames the pass read back. A poll that changes nothing leaves them
    /// alone, so a window moved from outside is stale here until the next
    /// refresh; hover and the refocus after a click ask the window list first.
    var tiledPositions: [CGWindowID: CGRect] = [:]

    /// Windows whose owning app is alive but whose `AXUIElement` is gone
    /// (minimized, hidden, on another macOS Space, or closed while the app
    /// runs). Kept out of tiling so
    /// the tree does not try to re-insert them; the rest of their state
    /// is retained so they can re-tile cleanly when they return.
    var hiddenWindowIDs: Set<CGWindowID> = []

    /// Pre-tile frames captured the first time each window is seen. Used
    /// to restore the user-chosen size on float-toggle and on workspace
    /// eviction (when a window leaves the BSP tree, it pops back to this
    /// frame).
    var originalFrames: [CGWindowID: CGRect] = [:]

    /// Window ID → owning process ID. Used to distinguish "window closed"
    /// from "app still running but window hid": if the pid is alive when
    /// the window disappears, mark hidden and keep state; if dead, forget.
    var windowOwners: [CGWindowID: pid_t] = [:]

    /// Windows excluded from tiling. User-toggled via `Hypr+T` or
    /// auto-floated by depth, min-size, or excluded-app rules.
    var floatingWindowIDs: Set<CGWindowID> = []

    /// Floaters marked at first sight as an app's pop-up: fixed size, no
    /// title, no close button, like Outlook's text color grid. They float
    /// and stay managed, but hover focus leaves them alone, because focusing
    /// one closes it (#114).
    var popupWindowIDs: Set<CGWindowID> = []

    /// Open and Save panels marked at first sight while "Float Open and
    /// Save panels" was on. Retile All keeps them floating without asking
    /// the app again.
    var filePanelWindowIDs: Set<CGWindowID> = []

    /// A window's floating state lives in two places. Change them together.
    func setFloating(_ floating: Bool, window: HyprWindow) {
        if floating {
            floatingWindowIDs.insert(window.windowID)
        } else {
            floatingWindowIDs.remove(window.windowID)
        }
        window.isFloating = floating
    }

    /// Fresh `HyprWindow`s start tiled. Mark the floaters before a pass reads them.
    func stampFloating(_ windows: [HyprWindow]) {
        for window in windows where floatingWindowIDs.contains(window.windowID) {
            window.isFloating = true
        }
    }

    /// Subset of `hiddenWindowIDs` that can return on their own
    /// (minimized, app hidden via Cmd-H, still listed by the app because
    /// it sits on another Space or in full-screen, or AX unreadable when
    /// they vanished). These keep their workspace slot reserved;
    /// verified-closed windows do not.
    var reservedHiddenWindowIDs: Set<CGWindowID> = []

    /// Windows present in the last full cycle. Populated by discovery, pruned
    /// by `forget` and when a window hides. The returned pass re-adds a hidden
    /// window before the new pass looks, so it does not re-enter as "new".
    var knownWindowIDs: Set<CGWindowID> = []

    /// Replace each cached object whose app re-created its AX element with
    /// the one from `walk` (`HyprWindow.wasRecreated`). Focus, the synthetic
    /// click and frame reads go through these objects. Only ids already
    /// cached are touched.
    ///
    /// - Returns: the ids replaced.
    @discardableResult
    func adoptRecreatedWindows(from walk: [HyprWindow]) -> Set<CGWindowID> {
        var replaced: Set<CGWindowID> = []
        for window in walk {
            guard let old = cachedWindows[window.windowID], old.wasRecreated(as: window) else { continue }
            window.inheritMirrors(from: old)
            cachedWindows[window.windowID] = window
            replaced.insert(window.windowID)
        }
        return replaced
    }

    /// Remove `id` from every tracked dict. Used when a window is
    /// permanently gone (closed, app exited).
    func forget(_ id: CGWindowID) {
        cachedWindows.removeValue(forKey: id)
        tiledPositions.removeValue(forKey: id)
        hiddenWindowIDs.remove(id)
        reservedHiddenWindowIDs.remove(id)
        originalFrames.removeValue(forKey: id)
        windowOwners.removeValue(forKey: id)
        floatingWindowIDs.remove(id)
        popupWindowIDs.remove(id)
        filePanelWindowIDs.remove(id)
        knownWindowIDs.remove(id)
    }
}
