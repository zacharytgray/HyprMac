// Which window the user means right now, and the repair a bare Hypr press runs
// when focus has gone stale.

import Cocoa

final class FocusResolver {
    private let displayManager: DisplayManager
    private let workspaceManager: WorkspaceManager
    private let stateCache: WindowStateCache
    private let accessibility: AccessibilityManager
    private let focusController: FocusStateController
    private let focusBorder: FocusBorder
    private let scratchpad: ScratchpadController
    private let suppressions: SuppressionRegistry
    private let tiledFocusRouter: TiledFocusRouter

    var updateFocusBorder: (HyprWindow) -> Void = { _ in }
    var frontmostPID: () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    /// the window list, front to back. read only for a display with tiling off
    var listedWindows: () -> [StackedWindow]? = { WindowStacking.onScreen() }

    init(displayManager: DisplayManager,
         workspaceManager: WorkspaceManager,
         stateCache: WindowStateCache,
         accessibility: AccessibilityManager,
         focusController: FocusStateController,
         focusBorder: FocusBorder,
         scratchpad: ScratchpadController,
         suppressions: SuppressionRegistry,
         tiledFocusRouter: TiledFocusRouter) {
        self.displayManager = displayManager
        self.workspaceManager = workspaceManager
        self.stateCache = stateCache
        self.accessibility = accessibility
        self.focusController = focusController
        self.focusBorder = focusBorder
        self.scratchpad = scratchpad
        self.suppressions = suppressions
        self.tiledFocusRouter = tiledFocusRouter
    }

    /// Return the window the user actually intends to control.
    ///
    /// AX's `kAXFocusedWindowAttribute` lags or diverges from reality for
    /// multi-window apps (Finder, Teams); `focusWithoutRaise` — used by FFM
    /// and `Hypr+Arrow` — does not reliably update it. The internal focus
    /// tracker is the source of truth: it's updated on every focus action
    /// and on manual clicks, so it stays in sync with what the user
    /// actually pointed at last.
    ///
    /// Resolution order: `focusBorder.trackedWindowID` → `lastFocusedID`
    /// → AX's reported focused window → `nil`. Each candidate must be
    /// selectable in the cursor's current workspace. A display with tiling
    /// off has no workspace: see `currentFocusedOnUntiled`.
    func currentFocusedWindow() -> HyprWindow? {
        guard let screen = displayManager.screenUnderCursor() else { return nil }
        // asking for its workspace reinitialized the monitors and answered
        // ws1, whose tiles then counted as the cursor's
        if workspaceManager.isMonitorDisabled(screen) { return currentFocusedOnUntiled(screen) }
        let workspace = workspaceManager.workspaceForScreen(screen)
        let wsWindows = workspaceManager.windowIDs(onWorkspace: workspace)
        let bid = focusBorder.trackedWindowID ?? 0
        let lid = focusController.lastFocusedID
        let held = heldUserActivation()

        let resolved = FocusResolution.resolve(
            borderID: focusBorder.trackedWindowID,
            lastFocusedID: lid,
            isSelectable: { isSelectableInCurrentContext($0, workspaceWindows: wsWindows, held: held) },
            cachedWindow: { stateCache.cachedWindows[$0] },
            axFocused: { accessibility.getFocusedWindow() },
            // nothing focused inside the layer: act on its most recent member
            scratchpadMember: { scratchpad.focusTarget })
        guard let resolved else {
            hyprLog(.debug, .focus, "currentFocused → nil ws=\(workspace) screen=\(screen.localizedName) (border=\(bid) last=\(lid))")
            return nil
        }
        let id = resolved.window.windowID
        switch resolved.source {
        case .border:
            hyprLog(.debug, .focus, "currentFocused → border=\(id) ws=\(workspace) screen=\(screen.localizedName) (border=\(bid) last=\(lid))")
        case .lastFocused:
            hyprLog(.debug, .focus, "currentFocused → last=\(id) ws=\(workspace) screen=\(screen.localizedName) (border=\(bid) last=\(lid))")
        case .accessibility:
            hyprLog(.debug, .focus, "currentFocused → ax=\(id) ws=\(workspace) screen=\(screen.localizedName) (border=\(bid) last=\(lid))")
        case .scratchpadMember:
            hyprLog(.debug, .focus, "currentFocused → scratchpad member=\(id) (border=\(bid) last=\(lid))")
        case .shownOnDisplay:
            break
        }
        return resolved.window
    }

    /// `currentFocusedWindow` with the cursor on a display with tiling off.
    /// While the scratchpad is up its members decide, as anywhere.
    private func currentFocusedOnUntiled(_ screen: NSScreen) -> HyprWindow? {
        let resolved: FocusResolution.Resolved?
        if scratchpad.isVisible {
            resolved = FocusResolution.resolve(
                borderID: focusBorder.trackedWindowID,
                lastFocusedID: focusController.lastFocusedID,
                isSelectable: { isSelectableInCurrentContext($0, workspaceWindows: []) },
                cachedWindow: { stateCache.cachedWindows[$0] },
                axFocused: { accessibility.getFocusedWindow() },
                scratchpadMember: { scratchpad.focusTarget })
        } else {
            resolved = resolveOnUntiled(screen, held: heldUserActivation())
        }
        hyprLog(.debug, .focus, "currentFocused → \(resolved.map { "\($0.source)=\($0.window.windowID)" } ?? "nil")"
                + " on '\(screen.localizedName)', tiling off")
        return resolved?.window
    }

    /// See `FocusResolution.resolveOnUntiledDisplay`.
    private func resolveOnUntiled(_ screen: NSScreen, held: CGWindowID?) -> FocusResolution.Resolved? {
        let stack = listedWindows()
        let shown = windowsShown(on: screen, listed: stack.map { WindowManager.listedFrames($0) })
        return FocusResolution.resolveOnUntiledDisplay(
            borderID: focusBorder.trackedWindowID,
            lastFocusedID: focusController.lastFocusedID,
            shown: shown,
            // the tiled rule, with what the display shows as its workspace
            isSelectable: { isSelectableInCurrentContext($0, workspaceWindows: shown, held: held) },
            recent: focusController.recentIDs,
            frontToBack: stack?.map(\.windowID),
            cachedWindow: { stateCache.cachedWindows[$0] },
            axFocused: { accessibility.getFocusedWindow() })
    }

    /// The windows `screen` shows, by the center of their listed frame:
    /// visible, not hidden. With no list, by the last frame read.
    private func windowsShown(on screen: NSScreen, listed: [CGWindowID: CGRect]?) -> Set<CGWindowID> {
        let bounds = displayManager.cgFullRect(for: screen)
        var shown: Set<CGWindowID> = []
        for (id, window) in stateCache.cachedWindows
        where workspaceManager.isWindowVisible(id) && !stateCache.hiddenWindowIDs.contains(id) {
            let frame = listed != nil ? listed?[id] : window.cachedFrame
            if let frame, bounds.contains(CGPoint(x: frame.midX, y: frame.midY)) { shown.insert(id) }
        }
        return shown
    }

    /// `true` when `id` may take focus now. While the scratchpad is up only
    /// its summoned members do; the workspace under the scrim is out.
    func isInteractive(_ id: CGWindowID) -> Bool {
        scratchpad.isVisible ? scratchpad.isSummoned(id) : workspaceManager.isWindowVisible(id)
    }

    /// See `FocusResolution.isSelectable`.
    private func isSelectableInCurrentContext(_ windowID: CGWindowID, workspaceWindows: Set<CGWindowID>,
                                              held: CGWindowID? = nil) -> Bool {
        FocusResolution.isSelectable(windowID,
                                     scratchpadVisible: scratchpad.isVisible,
                                     isSummoned: { scratchpad.isSummoned($0) },
                                     workspaceWindows: workspaceWindows,
                                     floatingWindowIDs: stateCache.floatingWindowIDs,
                                     isWindowVisible: { workspaceManager.isWindowVisible($0) },
                                     heldActivationID: held)
    }

    /// See `FocusResolution.heldUserActivation`.
    private func heldUserActivation() -> CGWindowID? {
        FocusResolution.heldUserActivation(
            activatedID: focusController.userActivatedID,
            rememberedID: focusBorder.trackedWindowID ?? focusController.lastFocusedID,
            ownerPID: { stateCache.cachedWindows[$0]?.ownerPID },
            frontmostPID: frontmostPID(),
            isOnScreen: isOnVisibleWorkspace)
    }

    /// assigned to a workspace on screen, and not hidden or minimized
    private func isOnVisibleWorkspace(_ id: CGWindowID) -> Bool {
        guard !stateCache.hiddenWindowIDs.contains(id),
              let ws = workspaceManager.workspaceFor(id) else { return false }
        return workspaceManager.isWorkspaceVisible(ws)
    }

    func visibleFloatingWindows() -> [HyprWindow] {
        stateCache.floatingWindowIDs.compactMap { id in
            guard isInteractive(id) else { return nil }
            return stateCache.cachedWindows[id]
        }
    }

    /// Re-establish a coherent focus on bare Hypr keydown.
    ///
    /// The visible focus border is the primary source of truth for intent,
    /// as long as the bordered window belongs to the cursor's workspace.
    /// A front app that changed wins first: its focused window is adopted.
    /// A window the user brought forward (Cmd-Tab, Dock) counts on any
    /// visible screen, not just the cursor's (`heldUserActivation`).
    /// When that fails, fallbacks are tried in priority order: the last
    /// recorded focus, floating window under the cursor (drawn on top),
    /// tiled window under the cursor, AX's reported focused window, and
    /// finally the nearest tiled window's center. Each candidate must be
    /// selectable in the cursor's current workspace context.
    func ensureFocus() {
        suppressions.suppress(.mouseFocus, for: SuppressionDelay.mouseFocus)

        // scratchpad is quasimodal: focus belongs to a summoned member. the
        // resolver below is scoped to the cursor's *background* workspace
        // (screenUnderCursor never maps to ws 0), so letting it run would
        // focus — and front — a tile under the cursor, dismissing the layer.
        // just re-assert the current member and stop.
        if scratchpad.isVisible {
            let current = focusBorder.trackedWindowID ?? focusController.lastFocusedID
            if scratchpad.isSummoned(current), let w = stateCache.cachedWindows[current] {
                w.focusWithoutRaise()
                updateFocusBorder(w)
            } else {
                scratchpad.refocusMember(reason: "ensureFocus-scratchpad")
            }
            return
        }

        guard let screen = displayManager.screenUnderCursor() else { return }
        // a display with tiling off has no workspace (see currentFocusedWindow)
        let untiled = workspaceManager.isMonitorDisabled(screen)
        let wsWindows = untiled ? []
            : workspaceManager.windowIDs(onWorkspace: workspaceManager.workspaceForScreen(screen))
        // a window the user brought forward (Cmd-Tab, a Dock click) counts on
        // any screen. scoped to the cursor's workspace alone, a press with the
        // cursor on the other monitor focused the tile under it instead
        let held = heldUserActivation()

        // the user switched apps behind our back: Cmd-Tab, a Dock click, an
        // app that opened its own window. the app in front wins over what
        // we remember, when its focused window is a valid target here or on
        // a visible workspace of another screen. within one app AX focus is
        // not trusted (multi-window apps lag and diverge), so only a change
        // of app counts. a bare Hypr press used to activate the remembered
        // window and yank focus back
        if let frontPID = frontmostPID(),
           let remembered = stateCache.cachedWindows[focusBorder.trackedWindowID ?? focusController.lastFocusedID],
           frontPID != remembered.ownerPID,
           let focused = accessibility.getFocusedWindow(),
           focused.ownerPID == frontPID,
           isSelectableInCurrentContext(focused.windowID, workspaceWindows: wsWindows)
               || isOnVisibleWorkspace(focused.windowID) {
            hyprLog(.notice, .focus, "ensureFocus: front app changed to \(focused.windowID) — adopting it")
            focusController.recordUserActivation(focused.windowID, reason: "ensureFocus-frontApp")
            updateFocusBorder(focused)
            return
        }

        if untiled {
            ensureFocusOnUntiled(screen, held: held)
            return
        }

        if let tid = focusBorder.trackedWindowID,
           isSelectableInCurrentContext(tid, workspaceWindows: wsWindows, held: held),
           let w = stateCache.cachedWindows[tid] {
            focusController.recordFocus(tid, reason: "ensureFocus-trackedID")
            tiledFocusRouter.focus(w, reason: "ensureFocus", fallback: .activate)
            updateFocusBorder(w)
            return
        }

        if focusController.lastFocusedID != 0,
           isSelectableInCurrentContext(focusController.lastFocusedID, workspaceWindows: wsWindows, held: held),
           let w = stateCache.cachedWindows[focusController.lastFocusedID] {
            tiledFocusRouter.focus(w, reason: "ensureFocus", fallback: .activate)
            updateFocusBorder(w)
            return
        }

        // convert mouse to CG coords
        let cgPoint = displayManager.flippedY(displayManager.mouseLocation())

        // floating windows are visually above tiled windows
        for wid in stateCache.floatingWindowIDs where wsWindows.contains(wid) {
            guard let w = stateCache.cachedWindows[wid], let frame = w.frame else { continue }
            if frame.contains(cgPoint) {
                w.focusWithoutRaise()
                focusController.recordFocus(wid, reason: "ensureFocus-floating")
                updateFocusBorder(w)
                return
            }
        }

        // tiled window under cursor
        for (wid, rect) in stateCache.tiledPositions {
            if wsWindows.contains(wid), rect.contains(cgPoint),
               let w = stateCache.cachedWindows[wid] {
                focusController.recordFocus(wid, reason: "ensureFocus-tiled")
                tiledFocusRouter.focus(w, reason: "ensureFocus", fallback: .activate)
                updateFocusBorder(w)
                return
            }
        }

        // whatever AX says is focused, if it is on this workspace
        if let focused = accessibility.getFocusedWindow(),
           isSelectableInCurrentContext(focused.windowID, workspaceWindows: wsWindows) {
            focusController.recordFocus(focused.windowID, reason: "ensureFocus-ax")
            updateFocusBorder(focused)
            return
        }

        // deterministic fallback: nearest tiled window center on this workspace
        let fallback = stateCache.tiledPositions
            .filter { wsWindows.contains($0.key) }
            .min { lhs, rhs in
                let lhsCenter = CGPoint(x: lhs.value.midX, y: lhs.value.midY)
                let rhsCenter = CGPoint(x: rhs.value.midX, y: rhs.value.midY)
                return distanceSquared(lhsCenter, cgPoint) < distanceSquared(rhsCenter, cgPoint)
            }
        if let (wid, _) = fallback, let w = stateCache.cachedWindows[wid] {
            focusController.recordFocus(wid, reason: "ensureFocus-fallback")
            tiledFocusRouter.focus(w, reason: "ensureFocus", fallback: .activate)
            updateFocusBorder(w)
        }
    }

    /// `ensureFocus` with the cursor on a display with tiling off: what that
    /// display shows, never a tile of another one. Nothing when it shows no
    /// window.
    private func ensureFocusOnUntiled(_ screen: NSScreen, held: CGWindowID?) {
        guard let resolved = resolveOnUntiled(screen, held: held) else {
            hyprLog(.debug, .focus, "ensureFocus: '\(screen.localizedName)' has tiling off and shows no window")
            return
        }
        let w = resolved.window
        focusController.recordFocus(w.windowID, reason: "ensureFocus-untiled")
        // AX has it focused already
        if resolved.source != .accessibility {
            tiledFocusRouter.focus(w, reason: "ensureFocus", fallback: .activate)
        }
        updateFocusBorder(w)
    }

    private func distanceSquared(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = a.x - b.x
        let dy = a.y - b.y
        return dx * dx + dy * dy
    }
}
