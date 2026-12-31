// Action → service routing and the apply-loop reactions that follow a
// discovery diff. Holds the per-Action implementations that resolve a
// focused window, drive the right service entry point, and wire up
// retile glue and rejection feedback.

import Cocoa

/// Routes `Action` cases to the services that handle them and applies the
/// reactions that follow a discovery diff.
///
/// Sits on top of `WorkspaceOrchestrator` and `FloatingWindowController`
/// — those services own their workflows; the dispatcher picks the right
/// entry point per `Action` case and supplies the glue specific to the
/// action path: focused-window resolution, swap-rejection flash, etc.
/// `applyChanges` runs the post-discovery
/// reactions: workspace assignment, forgotten-id cleanup, drift moves,
/// retile, refocus, and the focus-invariant safety net.
///
/// What does not live here: workspace switch/move/cycle (in
/// `WorkspaceOrchestrator`), float/cycle/raise (in
/// `FloatingWindowController`), and tiled drag transactions (in
/// `TiledDragController` and `TiledDragHandler`).
///
/// Closure handles plumb in `WindowManager` helpers without a service home.
///
/// Threading: main-thread only.
final class ActionDispatcher {
    /// Ids that must not count as occupancy when admitting new windows.
    /// a closed-but-app-alive ghost holds no tile slot, while a minimized,
    /// Cmd-H'd, or AX-unreadable window still does — it can come back.
    static func admissionExclusions(
        floatingWindowIDs: Set<CGWindowID>,
        hiddenWindowIDs: Set<CGWindowID>,
        reservedHiddenWindowIDs: Set<CGWindowID>
    ) -> Set<CGWindowID> {
        floatingWindowIDs.union(hiddenWindowIDs.subtracting(reservedHiddenWindowIDs))
    }

    static func newWindowIDsForAdmission(
        _ windowIDs: [CGWindowID],
        workspaceFor: (CGWindowID) -> Int?
    ) -> [CGWindowID] {
        windowIDs.filter { !(workspaceFor($0).map(ScratchpadID.isScratchpad) ?? false) }
    }

    /// The home a window rule gives this window's app, nil when none does.
    /// A Quick Look preview is never pinned: it belongs to whichever app
    /// opened it, so a pinned Finder would otherwise drag every preview.
    /// A custom scratchpad's rule always has a definition: the config
    /// rebuilds a missing one on load.
    static func home(bundleID: String?, isQuickLookPanel: Bool, rules: [WindowRule]) -> AppHome? {
        guard !isQuickLookPanel else { return nil }
        return WindowRule.home(forBundleID: bundleID, in: rules)
    }

    /// A pinned new window and where it went.
    struct PinnedLanding: Equatable {
        let windowID: CGWindowID
        /// where admission put it (its pin, or where a full pin spilled)
        let workspace: Int
        /// the workspace visible where it opened, where it would have gone
        let openedOnWorkspace: Int
    }

    /// The pinned window a discovery pass follows onto its workspace, the
    /// Hyprland way: only one the pin actually moved, the focused one when
    /// several were, else the first.
    static func pinFollowTarget(_ landings: [PinnedLanding],
                                focusedWindowID: CGWindowID?) -> PinnedLanding? {
        let moved = landings.filter { $0.workspace != $0.openedOnWorkspace }
        return moved.first { $0.windowID == focusedWindowID } ?? moved.first
    }

    /// Whether this poll may send a window to the cursor's monitor.
    enum CursorPlacementGate: Equatable {
        case open
        /// the slow reconcile tick found it; the user did not just open it
        case reconcilePoll
        /// the displays are changing, so the cursor's screen is not trusted
        case displayTransition
    }

    /// Why a window that opened on another monitor than the cursor's stays
    /// where it opened.
    enum CursorPlacementSkip: String, Equatable {
        case alreadyOnCursorMonitor = "already on the cursor's monitor"
        case reconcilePoll = "reconcile poll"
        case displayTransition = "display transition"
        case pinned
        case floating
        case quickLookPanel = "quick look panel"
        case cursorMonitorDisabled = "cursor monitor disabled"
        case appHasWindowOnScreen = "app has a window on screen"
        case workspaceFull = "workspace full"
    }

    enum CursorPlacement: Equatable {
        case move(toWorkspace: Int)
        case stay(CursorPlacementSkip)
    }

    /// What the cursor placement rule looks at for one new or reopened
    /// window. Plain values, so the rule tests without AX.
    struct CursorPlacementFacts: Equatable {
        var standsOnCursorMonitor = false
        var gate: CursorPlacementGate = .open
        /// a workspace or scratchpad pin
        var isPinned = false
        var isFloating = false
        var isQuickLookPanel = false
        var cursorMonitorEnabled = true
        /// another window of the app is on screen. the same batch's do not count
        var appHasOtherWindowOnScreen = false
        var cursorWorkspace: Int
        var cursorWorkspaceHasRoom = true
    }

    /// An app's first window goes to the visible workspace of the monitor
    /// under the pointer. Anything else stays where it opened.
    static func cursorPlacement(_ facts: CursorPlacementFacts) -> CursorPlacement {
        if facts.standsOnCursorMonitor { return .stay(.alreadyOnCursorMonitor) }
        switch facts.gate {
        case .open: break
        case .reconcilePoll: return .stay(.reconcilePoll)
        case .displayTransition: return .stay(.displayTransition)
        }
        if facts.isPinned { return .stay(.pinned) }
        if facts.isFloating { return .stay(.floating) }
        if facts.isQuickLookPanel { return .stay(.quickLookPanel) }
        if !facts.cursorMonitorEnabled { return .stay(.cursorMonitorDisabled) }
        if facts.appHasOtherWindowOnScreen { return .stay(.appHasWindowOnScreen) }
        if !facts.cursorWorkspaceHasRoom { return .stay(.workspaceFull) }
        return .move(toWorkspace: facts.cursorWorkspace)
    }

    static func existingAssignmentsForAdmission(
        _ assignments: [Int: Set<CGWindowID>],
        fullyForgottenIDs: Set<CGWindowID>
    ) -> [Int: Set<CGWindowID>] {
        assignments.mapValues { $0.subtracting(fullyForgottenIDs) }
    }

    // hard dependencies
    private let stateCache: WindowStateCache
    private let accessibility: AccessibilityManager
    private let displayManager: DisplayManager
    private let cursorManager: CursorManager
    private let workspaceManager: WorkspaceManager
    private let tilingEngine: TilingEngine
    private let focusController: FocusStateController
    private let focusBorder: FocusBorder
    private let keybindOverlay: KeybindOverlayController
    private let appLauncher: AppLauncherManager
    private let workspaceOrchestrator: WorkspaceOrchestrator
    private let floatingController: FloatingWindowController
    private let config: UserConfig
    // owned outright: stateless, so it needs no init parameter.
    private let commandRunner = CommandRunner()

    // closure handles for WM-side helpers
    var currentFocusedWindow: () -> HyprWindow? = { nil }
    var updateFocusBorder: (HyprWindow) -> Void = { _ in }
    var updatePositionCache: () -> Void = {}
    /// A floater started or stopped filling the display. A tile's change
    /// comes from the engine.
    var onFloaterMaximizeChanged: (_ screen: NSScreen, _ isOn: Bool) -> Void = { _, _ in }
    var screenUnderCursor: () -> NSScreen? = { NSScreen.main }
    /// the window list, front to back, for the keyboard focus moves
    var windowList: () -> [StackedWindow]? = { WindowStacking.onScreen() }
    // closures used by applyChanges
    var applyForgottenIDCleanup: (CGWindowID) -> Void = { _ in }
    var retile: ([HyprWindow]) -> [TilingEngine.AdmissionResult] = { _ in [] }
    var refocusUnderCursor: () -> Void = {}
    var isMenuTracking: () -> Bool = { false }
    // members a tile pass held: their app did not answer the walk, or the
    // window server showed them off the screen for a moment. present,
    // unreadable, not gone
    var heldWindowIDs: () -> Set<CGWindowID> = { [] }
    // the frontmost app's open popup-level window (a menu), if any
    var openPopup: () -> StackedWindow? = { nil }
    // HyprMac-initiated focus. WindowManager routes it through TiledFocusRouter
    // so floaters stay in the agreed order.
    var focusWindow: (HyprWindow, String) -> Void = { window, _ in
        window.focusWithoutRaise()
    }
    // the modal pop-up of a window's app that holds it (WindowManager.modalPopUp)
    var modalHolder: (HyprWindow) -> HyprWindow? = { _ in nil }
    var toggleScratchpad: () -> Void = {}
    var moveToScratchpad: () -> Void = {}
    // a custom scratchpad's key
    var toggleCustomScratchpad: (ScratchpadID) -> Void = { _ in }
    // the scratchpad layer while it's up. directional actions stay inside it
    var scratchpadLayer: () -> ScratchpadController.Layer? = { nil }
    // the engine re-laid the layer's tree
    var scratchpadLayoutChanged: () -> Void = {}
    // focus a summoned member (the scratchpad's own fallback)
    var refocusScratchpad: () -> Void = {}
    // a new window the scratchpad takes (a member app's Cmd-N)
    var admitToScratchpad: (HyprWindow) -> Bool = { _ in false }
    // a new window of an app pinned to a scratchpad, and which one
    var adoptPinnedToScratchpad: (HyprWindow, ScratchpadID) -> Void = { _, _ in }
    // members closed, minimized or came back
    var scratchpadDiscovery: (Set<CGWindowID>, [HyprWindow]) -> Void = { _, _ in }
    // a member's native tab switched: hidden id, shown id
    var scratchpadTabSwitch: (CGWindowID, CGWindowID) -> Void = { _, _ in }
    // rebuild the position cache, borders and dim from a walk already taken
    var refreshPositionCache: ([HyprWindow]) -> Void = { _ in }
    // keystrokes stay on a member while the scratchpad is up
    var enforceScratchpadFocus: () -> Void = {}
    var saveLayout: () -> Void = {}
    var restoreLayout: () -> Void = {}
    var retileAll: () -> Void = {}
    // the window rules overlay on the focused window; WindowManager owns it
    var showWindowRules: () -> Void = {}
    // Hypr+L turned a workspace floating (true) or tiled, for the HUD
    var onWorkspaceFloatingChanged: (_ workspace: Int, _ screen: NSScreen, _ floating: Bool) -> Void = { _, _, _ in }
    // the overlays-in-captures key flipped the setting, for the HUD
    var onOverlaysInCapturesChanged: (_ shown: Bool) -> Void = { _ in }
    // switch to a pinned new window's workspace and focus it
    var followPinnedWindow: (CGWindowID, Int) -> Void = { _, _ in }
    // keep drift off a window sent to the cursor's monitor, and end that
    var exemptFromDrift: (CGWindowID) -> Void = { _ in }
    var endDriftExemption: (CGWindowID) -> Void = { _ in }
    // drop a window's admission retry
    var cancelAdmissionRecovery: (CGWindowID, String) -> Void = { _, _ in }
    // a layout key was refused: the window to shake, where it stands, the
    // text. nil flashes through the focus border; tests replace it
    var layoutRefused: ((CGWindowID, CGRect, String) -> Void)?

    /// A window this discovery pass sends to the cursor's monitor.
    struct CursorMove: Equatable {
        let targetWorkspace: Int
        /// the visible workspace of the screen it opened on
        let sourceWorkspace: Int
        let sourceScreenName: String
        /// where a refused pass rolls it back to
        let origin: CGRect
    }
    /// this pass's moves; empty between passes
    private(set) var cursorMoves: [CGWindowID: CursorMove] = [:]

    init(stateCache: WindowStateCache,
         accessibility: AccessibilityManager,
         displayManager: DisplayManager,
         cursorManager: CursorManager,
         workspaceManager: WorkspaceManager,
         tilingEngine: TilingEngine,
         focusController: FocusStateController,
         focusBorder: FocusBorder,
         keybindOverlay: KeybindOverlayController,
         appLauncher: AppLauncherManager,
         workspaceOrchestrator: WorkspaceOrchestrator,
         floatingController: FloatingWindowController,
         config: UserConfig) {
        self.stateCache = stateCache
        self.accessibility = accessibility
        self.displayManager = displayManager
        self.cursorManager = cursorManager
        self.workspaceManager = workspaceManager
        self.tilingEngine = tilingEngine
        self.focusController = focusController
        self.focusBorder = focusBorder
        self.keybindOverlay = keybindOverlay
        self.appLauncher = appLauncher
        self.workspaceOrchestrator = workspaceOrchestrator
        self.floatingController = floatingController
        self.config = config
    }

    // MARK: - public API

    /// Run the engine/workspace/focus reactions that follow a discovery
    /// diff.
    ///
    /// `WindowDiscoveryService.computeChanges` produces the delta and
    /// already updates its cache half. This method handles everything
    /// downstream: workspace assignment for new windows, cleanup for
    /// forgotten ids, cross-screen drift reassignment, retile,
    /// refocus when the FFM-tracked window vanished, the focus-invariant
    /// safety net, and a floater raise pass.
    ///
    /// - Parameter changes: discovery delta.
    /// - Parameter allWindows: the same window snapshot
    ///   `WindowDiscoveryService` consumed; passed through so
    ///   `retile` and workspace assignment do not re-query AX.
    func applyChanges(_ changes: WindowChanges, allWindows: [HyprWindow],
                      cursorPlacement gate: CursorPlacementGate = .open)
        -> [TilingEngine.AdmissionResult] {
        // a reopen onto a hidden workspace is on screen where its app put
        // it. a frame its ghost saved when that workspace was hidden would
        // later pull it back there (reveal repair, a move to the scratchpad).
        // a pin below saves a fresh one when it parks it
        for id in changes.reopenedOntoHiddenWorkspace {
            workspaceManager.clearSavedFloatingFrame(for: id)
        }
        // a tab switch hands its place over before anything else looks at
        // the trees or counts a workspace's windows
        applyTabSwitches(changes.tabSwitches)
        let pinnedReopens = pinnedReopenedWindows(changes)
        let pinFollow = admitNewWindows(changes, allWindows: allWindows, gate: gate,
                                        pinnedReopens: pinnedReopens)

        // engine/workspace/focus cleanup for ids the service forgot. out of
        // its tree first: the removal remembers the window's slot and the
        // cleanup forgets it. the other way round, the scratchpad's sweep
        // in the cleanup removed it last, and its slot waited for whatever
        // window got the id next
        for id in changes.fullyForgottenIDs {
            tilingEngine.removeWindowID(id)
            applyForgottenIDCleanup(id)
        }

        // proactively drop every gone window from its BSP tree. tileAllVisibleSpaces
        // only diffs trees for currently-visible workspaces and bails mid-display-
        // transition; either case can leave a closed window's node
        // lingering, so the surrounding tiles never expand to fill the gap. doing
        // it here is independent of which workspace was visible at close time and
        // independent of whether the follow-up retile actually runs.
        for id in changes.goneIDs {
            tilingEngine.removeWindowID(id)
        }
        // a window back after a verified close is placed like a new window:
        // no remembered slot, so smart insert tries the focused tile first
        for id in changes.reopenedAfterClose {
            tilingEngine.forgetRememberedSlot(id)
            // closed and opened again: a hand choice belonged to its last
            // life. discovery already applied the current rules to it
            floatingController.forgetManualChoice(id)
        }
        // the workspace retile below skips the scratchpad's tree, so the layer
        // re-lays its own members here
        scratchpadDiscovery(changes.goneIDs, changes.returned)

        // apply cross-screen drift reassignments. a pinned reopen went to
        // its pin above instead, and a window sent to the cursor's monitor
        // is on its way there
        let pinPlaced = Set(pinnedReopens.map(\.windowID)).union(cursorMoves.keys)
        for drift in changes.screenDrift where !pinPlaced.contains(drift.windowID) {
            // a scratchpad took it above (a key press waiting on its app)
            if workspaceManager.workspaceFor(drift.windowID).map(ScratchpadID.isScratchpad) ?? false { continue }
            workspaceManager.moveWindow(drift.windowID, toWorkspace: drift.toWorkspace)
        }

        var retileResults: [TilingEngine.AdmissionResult] = []
        if changes.needsRetile {
            // one line per visual re-layout naming its cause — the timeline
            // anchor for diagnosing retile churn (flap investigation).
            let causes = [
                changes.newWindows.isEmpty ? nil : "new=\(changes.newWindows.map(\.windowID).sorted())",
                changes.goneIDs.isEmpty ? nil : "gone=\(changes.goneIDs.sorted())",
                changes.returned.isEmpty ? nil : "returned=\(changes.returned.map(\.windowID).sorted())",
                changes.screenDrift.isEmpty ? nil : "drift=\(changes.screenDrift.map(\.windowID).sorted())",
                changes.unfloated.isEmpty ? nil : "unfloated=\(changes.unfloated.sorted())",
                changes.ruleFloated.isEmpty ? nil : "ruleFloated=\(changes.ruleFloated.sorted())",
                changes.tabSwitches.allSatisfy(\.keepsFrame) ? nil
                    : "tab=\(changes.tabSwitches.filter { !$0.keepsFrame }.map(\.shown.windowID).sorted())",
            ].compactMap { $0 }.joined(separator: " ")
            hyprLog(.notice, .discovery, "discovery retile: \(causes)")
            // let surrounding windows fill gaps / make room.
            retileResults = retile(allWindows)
        }
        retileResults += returnRefusedCursorMoves(retileResults, windows: allWindows)
        // a retile rebuilds the position cache, the borders and the dim. a
        // tab switch on its own still put a new id in all three
        if !changes.tabSwitches.isEmpty, !changes.needsRetile {
            refreshPositionCache(allWindows)
        }
        focusShownTabs(changes.tabSwitches)

        // if the FFM-tracked window disappeared, refocus to whatever tiled window
        // is under the cursor now. without this, focus gets stuck because
        // handleMouseMove only fires on actual mouse movement.
        if changes.focusedWindowGone {
            refocusUnderCursor()
        } else if changes.focusedPopUpGone {
            followFocusAfterPopUp()
        }

        finishDiscoveryPass(pinFollow: pinFollow,
                            newWindowIDs: Set(changes.newWindows.map(\.windowID)).union(changes.reopenedAfterClose),
                            results: retileResults)
        return retileResults
    }

    /// Native tab switches (`WindowChanges.tabSwitches`): each shown tab
    /// takes the hidden one's workspace and leaf, and what else belongs to
    /// the place: a floater's maximize and saved frame, the scratchpad's
    /// member record. The hidden tab stays a ghost on its workspace. No
    /// refocus under the cursor follows: macOS already gave the shown tab
    /// the keyboard.
    private func applyTabSwitches(_ switches: [TabSwitch]) {
        for tab in switches {
            let hiddenID = tab.hiddenID, shownID = tab.shown.windowID
            floatingController.handOverMaximize(from: hiddenID, to: shownID)
            if let saved = workspaceManager.savedFloatingFrame(for: hiddenID) {
                workspaceManager.clearSavedFloatingFrame(for: hiddenID)
                workspaceManager.setSavedFloatingFrame(saved, for: shownID)
            }
            cancelAdmissionRecovery(hiddenID, "native tab switch")
            if let workspace = workspaceManager.workspaceFor(hiddenID) {
                workspaceManager.assignWindow(shownID, toWorkspace: workspace)
                if ScratchpadID.isScratchpad(workspace) { scratchpadTabSwitch(hiddenID, shownID) }
            } else {
                // a floater on a disabled monitor has none, and a ghost's
                // stale one must not come back with the tab
                workspaceManager.removeWindow(shownID)
            }
            let handedOver = tilingEngine.handOverLeaf(from: hiddenID, to: tab.shown)
            // the one notice line per switch: a held key makes ten a second
            hyprLog(.notice, .discovery, "tab switch: \(hiddenID) → \(shownID)"
                    + " (\(tab.shown.bundleID ?? "pid \(tab.shown.ownerPID)"))"
                    + " ws\(workspaceManager.workspaceFor(shownID).map(String.init) ?? "none")"
                    + (handedOver ? (tab.keepsFrame ? ", leaf handed over" : ", leaf handed over, frame off the tile")
                       : stateCache.floatingWindowIDs.contains(shownID) ? ", floating" : ", no leaf"))
        }
    }

    /// The focus record and the border follow a tab switch on the focused
    /// tile. After the cache refresh, so the border reads the shown tab.
    private func focusShownTabs(_ switches: [TabSwitch]) {
        for tab in switches where focusController.lastFocusedID == tab.hiddenID
            || focusBorder.trackedWindowID == tab.hiddenID {
            focusController.recordFocus(tab.shown.windowID, reason: "tab-switch")
            updateFocusBorder(tab.shown)
        }
    }

    /// The new-window half of `applyChanges`, for the admit-only pass a
    /// workspace switch's transition hold allows
    /// (`WindowDiscoveryService.computeAdmissions`). Assignment, the retile
    /// that tiles the newcomers, and the focus and floater steps that follow
    /// any discovery pass, through the same code. `changes` carries new
    /// windows only; nothing else is looked at.
    ///
    /// The retile is handed the walk's known windows only: a hidden window
    /// this walk lists again is the full poll's return to make, and must
    /// not join a tree here.
    @discardableResult
    func applyAdmissions(_ changes: WindowChanges, allWindows: [HyprWindow],
                         cursorPlacement gate: CursorPlacementGate = .open)
        -> [TilingEngine.AdmissionResult] {
        guard !changes.newWindows.isEmpty else { return [] }
        let pinFollow = admitNewWindows(changes, allWindows: allWindows, gate: gate)
        let tileable = allWindows.filter { stateCache.knownWindowIDs.contains($0.windowID) }
        hyprLog(.notice, .discovery, "discovery retile: new=\(changes.newWindows.map(\.windowID).sorted())"
                + " (admitted during the workspace transition hold)")
        var results = retile(tileable)
        results += returnRefusedCursorMoves(results, windows: tileable)
        finishDiscoveryPass(pinFollow: pinFollow, newWindowIDs: Set(changes.newWindows.map(\.windowID)),
                            results: results)
        return results
    }

    /// Pinned windows discovery drifted as reopened onto a hidden workspace:
    /// a verified close whose app gave the id back. Each is placed like a new
    /// window of its app, so it goes to its pin instead of the visible
    /// workspace. Any other return keeps its workspace; a pin is no tether.
    private func pinnedReopenedWindows(_ changes: WindowChanges) -> [HyprWindow] {
        changes.returned.filter { window in
            changes.reopenedOntoHiddenWorkspace.contains(window.windowID)
                && home(for: window) != nil
        }
    }

    /// Recycled-id cleanup, scratchpad adoption and workspace assignment
    /// for this diff's new windows, and for reopened windows a rule pins.
    ///
    /// - Returns: the pinned window to follow onto its workspace, if any.
    private func admitNewWindows(_ changes: WindowChanges, allWindows: [HyprWindow],
                                 gate: CursorPlacementGate,
                                 pinnedReopens: [HyprWindow] = []) -> PinnedLanding? {
        // CGWindowIDs get recycled. an id discovery calls new is a different
        // window from the one that held it, so it must not inherit that
        // window's verified admission — an inherited incumbency costs it its
        // place in admission recovery.
        for w in changes.newWindows {
            tilingEngine.forgetAdmittedIdentity(windowID: w.windowID)
            // nor its place in the focus recency, unless focus already went
            // to it before the walk found it
            if w.windowID != focusController.lastFocusedID { focusController.forget(w.windowID) }
        }

        // a new window of an app a scratchpad owns goes there and brings it
        // up; a member app's other new window joins the layer that is up.
        // the admission below skips scratchpad windows
        for w in changes.newWindows where !changes.newOnDisabledMonitor.contains(w.windowID) {
            if let scratchpad = homeScratchpad(for: w) {
                adoptPinnedToScratchpad(w, scratchpad)
            } else {
                _ = admitToScratchpad(w)
            }
        }
        for w in pinnedReopens {
            guard let scratchpad = homeScratchpad(for: w) else { continue }
            hyprLog(.notice, .orchestration, "window rule: \(w.bundleID ?? "?") (\(w.windowID)) reopened, pinned to the scratchpad")
            adoptPinnedToScratchpad(w, scratchpad)
        }

        // workspace assignment for new windows that didn't auto-float onto a
        // disabled monitor: an app's first window goes to the cursor's
        // monitor, anything else to the screen it opened on
        cursorMoves = planCursorMoves(changes, allWindows: allWindows, gate: gate)
        let cursorScreen = screenUnderCursor()
        let cursorReopens = changes.returned.filter { cursorMoves[$0.windowID] != nil }
        let reopenedIDs = Set(pinnedReopens.map(\.windowID)).union(cursorReopens.map(\.windowID))
        let landing = assignNewWindows(
            changes.newWindows.filter { !changes.newOnDisabledMonitor.contains($0.windowID) }
                + pinnedReopens.filter { homeScratchpad(for: $0) == nil } + cursorReopens,
            reopenedIDs: reopenedIDs,
            onScreen: cursorScreen.map { screen in cursorMoves.mapValues { _ in screen } } ?? [:],
            fullyForgottenIDs: changes.fullyForgottenIDs
        )
        // a move the capacity plan spilled elsewhere is no move
        cursorMoves = cursorMoves.filter { workspaceManager.workspaceFor($0.key) == $0.value.targetWorkspace }
        for id in cursorMoves.keys { exemptFromDrift(id) }
        return landing
    }

    /// The windows of this diff that go to the cursor's monitor
    /// (`cursorPlacement`): new tiled windows, and returns after a verified
    /// close, of an app with nothing else on screen.
    private func planCursorMoves(_ changes: WindowChanges, allWindows: [HyprWindow],
                                 gate: CursorPlacementGate) -> [CGWindowID: CursorMove] {
        let candidates = changes.newWindows.filter {
            !changes.newOnDisabledMonitor.contains($0.windowID)
                && !(workspaceManager.workspaceFor($0.windowID).map(ScratchpadID.isScratchpad) ?? false)
        } + changes.returned.filter { changes.reopenedAfterClose.contains($0.windowID) }
        guard !candidates.isEmpty, let cursorScreen = screenUnderCursor() else { return [:] }
        let cursorEnabled = !workspaceManager.isMonitorDisabled(cursorScreen)
        // tiling off there: every window stays (cursorMonitorDisabled), and
        // the display has no workspace to ask for
        guard cursorEnabled else {
            hyprLog(.debug, .orchestration, "open on cursor monitor skipped: \(candidates.count) window(s),"
                    + " cursor on \(cursorScreen.localizedName): \(CursorPlacementSkip.cursorMonitorDisabled.rawValue)")
            return [:]
        }
        let target = workspaceManager.workspaceForScreen(cursorScreen)
        // a floating workspace has no tile to give: the window floats where it opened
        guard !floatingController.isFloatingWorkspace(target) else { return [:] }
        let batch = Set((changes.newWindows + changes.returned).map(\.windowID))
        let quickLook = Set(allWindows.filter(\.isQuickLookPanel).map(\.windowID))
        let sourceScreen: [CGWindowID: NSScreen] = candidates.reduce(into: [:]) { screens, window in
            if let frame = window.cachedFrame ?? window.frame,
               let screen = displayManager.screen(containingMostOf: frame) {
                screens[window.windowID] = screen
            }
        }
        let isPinned = { (w: HyprWindow) in self.home(for: w) != nil }
        let tileable = { (w: HyprWindow) in
            !self.stateCache.floatingWindowIDs.contains(w.windowID) && !w.isQuickLookPanel && !isPinned(w)
        }
        // the admission capacity rule, with this batch's windows that open
        // on the cursor's monitor already counted
        let capacity = workspaceManager.homeScreenForWorkspace(target)
            .map { RetileAllPlanner.workspaceCapacity(maxDepth: tilingEngine.maxDepth(for: $0)) } ?? 0
        let excluded = Self.admissionExclusions(floatingWindowIDs: stateCache.floatingWindowIDs,
                                                hiddenWindowIDs: stateCache.hiddenWindowIDs,
                                                reservedHiddenWindowIDs: stateCache.reservedHiddenWindowIDs)
        let arriving = candidates.filter { sourceScreen[$0.windowID] == cursorScreen && tileable($0) }.count
        var room = capacity - workspaceManager.windowIDs(onWorkspace: target)
            .subtracting(excluded).subtracting(batch).count - arriving

        var moves: [CGWindowID: CursorMove] = [:]
        for window in candidates {
            let id = window.windowID
            guard let source = sourceScreen[id] else { continue }
            let othersOnScreen = stateCache.knownWindowIDs.contains { other in
                !batch.contains(other) && stateCache.windowOwners[other] == window.ownerPID
                    && !quickLook.contains(other) && stateCache.cachedWindows[other]?.isQuickLookPanel != true
                    && workspaceManager.isWindowVisible(other)
            }
            let decision = Self.cursorPlacement(CursorPlacementFacts(
                standsOnCursorMonitor: source == cursorScreen,
                gate: gate,
                isPinned: isPinned(window),
                isFloating: stateCache.floatingWindowIDs.contains(id),
                isQuickLookPanel: window.isQuickLookPanel,
                cursorMonitorEnabled: cursorEnabled,
                appHasOtherWindowOnScreen: othersOnScreen,
                cursorWorkspace: target,
                cursorWorkspaceHasRoom: room > 0))
            switch decision {
            case .move(let workspace):
                room -= 1
                moves[id] = CursorMove(targetWorkspace: workspace,
                                       sourceWorkspace: workspaceManager.workspaceForScreen(source),
                                       sourceScreenName: source.localizedName,
                                       origin: displayManager.cgRect(for: source)
                                           .union(window.cachedFrame ?? window.frame ?? .null))
                hyprLog(.notice, .orchestration, "open on cursor monitor: '\(window.title ?? "?")' (\(id))"
                        + " opened on \(source.localizedName) → ws\(workspace) on \(cursorScreen.localizedName)")
            case .stay(.alreadyOnCursorMonitor):
                break
            case .stay(let reason):
                hyprLog(.debug, .orchestration, "open on cursor monitor skipped: '\(window.title ?? "?")' (\(id))"
                        + " on \(source.localizedName), cursor on \(cursorScreen.localizedName): \(reason.rawValue)")
            }
        }
        return moves
    }

    /// A window the cursor's monitor would not take goes back to the
    /// monitor it opened on, assigned to that monitor's workspace, and one
    /// more retile places it there. A timeout is not a refusal: its retry
    /// keeps it tiled where it is.
    private func returnRefusedCursorMoves(_ results: [TilingEngine.AdmissionResult],
                                          windows: [HyprWindow]) -> [TilingEngine.AdmissionResult] {
        let moves = cursorMoves
        cursorMoves = [:]
        var sentBack = false
        for (id, move) in moves.sorted(by: { $0.key < $1.key }) {
            guard let result = results.first(where: {
                $0.workspace == move.targetWorkspace && $0.strandedIDs.contains(id)
            }) else { continue }
            if !result.refusedIDs.contains(id), result.failure?.isTimeout == true { continue }
            cancelAdmissionRecovery(id, "open on cursor monitor refused")
            endDriftExemption(id)
            workspaceManager.assignWindow(id, toWorkspace: move.sourceWorkspace)
            hyprLog(.notice, .orchestration, "open on cursor monitor refused: (\(id)) ws\(move.targetWorkspace)"
                    + " would not take it, back to ws\(move.sourceWorkspace) on \(move.sourceScreenName)")
            sentBack = true
        }
        return sentBack ? retile(windows) : []
    }

    /// Where a window this pass sent to the cursor's monitor stood when it
    /// opened. The engine rolls a refused pass back to it.
    func cursorMoveOrigin(_ windowID: CGWindowID) -> CGRect? {
        cursorMoves[windowID]?.origin
    }

    /// The focus and floater steps every discovery pass ends with.
    private func finishDiscoveryPass(pinFollow: PinnedLanding?, newWindowIDs: Set<CGWindowID>,
                                     results: [TilingEngine.AdmissionResult]) {
        adoptFocusedNewcomer(newWindowIDs, results: results, pinFollow: pinFollow)
        // catch-all: ensure something on the active workspace has focus + border.
        ensureFocusInvariant()
        // with the scratchpad up, an app that moved focus to its window on the
        // workspace behind gets it pulled back. the invariant above returns
        // early while the border still shows on the member
        enforceScratchpadFocus()

        // a pin that sent a new window elsewhere takes the user with it. last,
        // so the retile and the focus fallbacks above can't undo the switch
        if let pinFollow {
            hyprLog(.notice, .orchestration,
                    "window rule: following \(pinFollow.windowID) to ws\(pinFollow.workspace)")
            followPinnedWindow(pinFollow.windowID, pinFollow.workspace)
        }

        // raise floaters a tile covers after each discovery pass, since no
        // activation event may trigger it.
        if !stateCache.floatingWindowIDs.isEmpty {
            floatingController.raiseBehind()
        }
    }

    /// Route a single `Action` to the service that handles it. Called
    /// from `WindowManager.handleAction` on every hotkey trigger.
    func dispatch(_ action: Action) {
        if ActionPolicy.endsMaximize(action) { endMaximize(before: action) }
        switch action {
        case .focusDirection(let dir):
            focusInDirection(dir)
        case .swapDirection(let dir):
            swapInDirection(dir)
        case .switchWorkspace(let num):
            workspaceOrchestrator.switchWorkspace(num)
        case .moveToWorkspace(let num):
            workspaceOrchestrator.moveToWorkspace(num, follow: config.followWindowToWorkspace)
        case .moveToWorkspaceAndFollow(let num):
            workspaceOrchestrator.moveToWorkspace(num, follow: true)
        case .moveWindowToMonitor(let dir):
            workspaceOrchestrator.moveWindowToMonitor(dir)
        case .focusMonitor(let dir):
            focusMonitor(dir)
        case .toggleFloating:
            toggleFloating()
        case .toggleSplit:
            toggleSplit()
        case .showKeybinds:
            keybindOverlay.toggle(keybinds: config.keybinds)
        case .showWorkspaceOverview:
            break // handled by WindowManager, which owns the snapshot
        case .launchApp(let bundleID):
            appLauncher.launchOrFocus(bundleID: bundleID)
        case .focusMenuBar:
            warpToMenuBar()
        case .focusFloating:
            floatingController.cycleFocus()
        case .moveToNextEmptyWorkspace:
            workspaceOrchestrator.moveToNextEmptyWorkspace()
        case .toggleMaximize:
            toggleMaximize()
        case .closeWindow:
            closeWindow()
        case .cycleWorkspace(let delta):
            cycleOccupiedWorkspace(delta: delta)
        case .cycleWindowFocus(let step):
            cycleWindowFocus(step)
        case .toggleScratchpad:
            toggleScratchpad()
        case .moveToScratchpad:
            moveToScratchpad()
        case .toggleCustomScratchpad(let id):
            if let scratchpad = ScratchpadID(workspace: id), scratchpad.ownsWholeApps {
                toggleCustomScratchpad(scratchpad)
            } else {
                hyprLog(.notice, .orchestration, "custom scratchpad key: \(id) is no custom scratchpad")
                NSSound.beep()
            }
        case .resizeDirection(let dir):
            resizeInDirection(dir)
        case .toggleTiling:
            break // handled by WindowManager so it remains available while paused
        case .runCommand(_, let command):
            commandRunner.run(command: command)
        case .saveLayout:
            saveLayout()
        case .restoreLayout:
            restoreLayout()
        case .retileAll:
            retileAll()
        case .showWindowRules:
            showWindowRules()
        case .toggleWorkspaceFloating:
            toggleWorkspaceFloating()
        case .toggleOverlaysInCaptures:
            config.showOverlaysInCaptures.toggle()
            hyprLog(.notice, .orchestration, "overlays in captures \(config.showOverlaysInCaptures ? "on" : "off")")
            onOverlaysInCapturesChanged(config.showOverlaysInCaptures)
        }

        // let the Tour try-it hint (and any future observers) react. cheap —
        // one post per hotkey press. discriminator identifies the case.
        NotificationCenter.default.post(
            name: .hyprMacActionDispatched, object: nil,
            userInfo: ["action": Self.discriminator(for: action)])
    }

    /// Stable string tag for an `Action` case. Used as the notification
    /// payload and as the log-safe name for an action — it never carries
    /// an associated value, so free-text payloads cannot leak into a log.
    static func discriminator(for action: Action) -> String {
        switch action {
        case .focusDirection:      return "focusDirection"
        case .swapDirection:       return "swapDirection"
        case .switchWorkspace:     return "switchWorkspace"
        case .moveToWorkspace:     return "moveToWorkspace"
        case .moveToWorkspaceAndFollow: return "moveToWorkspaceAndFollow"
        case .moveWindowToMonitor: return "moveWindowToMonitor"
        case .focusMonitor:        return "focusMonitor"
        case .toggleFloating:      return "toggleFloating"
        case .toggleSplit:         return "toggleSplit"
        case .showKeybinds:        return "showKeybinds"
        case .showWorkspaceOverview: return "showWorkspaceOverview"
        case .launchApp:           return "launchApp"
        case .focusMenuBar:        return "focusMenuBar"
        case .focusFloating:       return "focusFloating"
        case .moveToNextEmptyWorkspace: return "moveToNextEmptyWorkspace"
        case .toggleMaximize: return "toggleMaximize"
        case .closeWindow:         return "closeWindow"
        case .cycleWorkspace:      return "cycleWorkspace"
        case .cycleWindowFocus:    return "cycleWindowFocus"
        case .toggleScratchpad:    return "toggleScratchpad"
        case .moveToScratchpad:    return "moveToScratchpad"
        case .toggleCustomScratchpad: return "toggleCustomScratchpad"
        case .resizeDirection:     return "resizeDirection"
        case .toggleTiling:        return "toggleTiling"
        case .runCommand:          return "runCommand"
        case .saveLayout:          return "saveLayout"
        case .restoreLayout:       return "restoreLayout"
        case .retileAll:           return "retileAll"
        case .showWindowRules:     return "showWindowRules"
        case .toggleWorkspaceFloating: return "toggleWorkspaceFloating"
        case .toggleOverlaysInCaptures: return "toggleOverlaysInCaptures"
        }
    }

    // MARK: - apply-loop helpers

    /// The home the window rules give this window's app, nil when none do.
    func home(for window: HyprWindow) -> AppHome? {
        let bundleID = window.bundleID
            ?? NSRunningApplication(processIdentifier: window.ownerPID)?.bundleIdentifier
        return Self.home(bundleID: bundleID, isQuickLookPanel: window.isQuickLookPanel,
                         rules: config.windowRules)
    }

    /// Workspace the window rules pin this window's app to, nil when none do.
    func pinnedWorkspace(for window: HyprWindow) -> Int? {
        guard case .workspace(let workspace) = home(for: window) else { return nil }
        return workspace
    }

    /// Scratchpad the window rules pin this window's app to, nil when none do.
    func homeScratchpad(for window: HyprWindow) -> ScratchpadID? {
        guard case .scratchpad(let scratchpad) = home(for: window) else { return nil }
        return scratchpad
    }

    /// Assign a newly-discovered window to a workspace: its app's window
    /// rule when one pins it, the cursor's monitor when `chosen` names it
    /// (an app's first window, see `cursorPlacement`), otherwise where it
    /// physically opened.
    ///
    /// Without a rule or a choice, prefers the window's own screen, where
    /// macOS placed it, and falls back to the cursor's screen only when
    /// the window has no usable frame yet. Always overwrites any prior
    /// assignment: a recycled `CGWindowID` could carry a leftover entry
    /// pointing at a workspace the user has not touched in days.
    ///
    /// A pinned reopen (`reopenedIDs`) takes the same path: it carries a
    /// stale assignment of its own, which this overwrites the same way.
    ///
    /// - Returns: the pinned window to follow onto its workspace, if any.
    private func assignNewWindows(_ windows: [HyprWindow], reopenedIDs: Set<CGWindowID> = [],
                                  onScreen chosen: [CGWindowID: NSScreen] = [:],
                                  fullyForgottenIDs: Set<CGWindowID>) -> PinnedLanding? {
        let admittedIDs = Set(Self.newWindowIDsForAdmission(
            windows.map(\.windowID), workspaceFor: workspaceManager.workspaceFor
        ))
        // grouped by destination rather than by screen: a pinned window is
        // bound for its rule's workspace whichever display it opened on
        var groups: [(workspace: Int, windows: [HyprWindow])] = []
        var openedOn: [CGWindowID: Int] = [:]
        for window in windows where admittedIDs.contains(window.windowID) {
            guard let screen = chosen[window.windowID] ?? displayManager.screen(for: window) ?? screenUnderCursor(),
                  !workspaceManager.isMonitorDisabled(screen) else { continue }
            let screenWorkspace = workspaceManager.workspaceForScreen(screen)
            var workspace = screenWorkspace
            if let pinned = pinnedWorkspace(for: window) {
                let reopened = reopenedIDs.contains(window.windowID) ? " reopened," : ""
                hyprLog(.notice, .orchestration,
                        "window rule: \(window.bundleID ?? "?") (\(window.windowID))\(reopened) pinned to ws\(pinned)")
                workspace = pinned
                openedOn[window.windowID] = screenWorkspace
            }
            if let index = groups.firstIndex(where: { $0.workspace == workspace }) {
                groups[index].windows.append(window)
            } else {
                groups.append((workspace, [window]))
            }
        }
        var landedOn: [CGWindowID: Int] = [:]
        for group in groups {
            let plan = assignNewWindows(group.windows, preferredWorkspace: group.workspace,
                                        fullyForgottenIDs: fullyForgottenIDs)
            let overflow = Set(plan.overflow)
            for (workspace, ids) in plan.assignments {
                for id in ids where openedOn[id] != nil && !overflow.contains(id) { landedOn[id] = workspace }
            }
            // every workspace full: overflow stays where it opened, as it
            // would without a pin, so the tile refusal floats it in view
            for id in plan.overflow {
                if let opened = openedOn[id] { workspaceManager.assignWindow(id, toWorkspace: opened) }
            }
        }
        var landings: [PinnedLanding] = []
        for window in windows {
            guard let workspace = landedOn[window.windowID],
                  let opened = openedOn[window.windowID] else { continue }
            landings.append(PinnedLanding(windowID: window.windowID, workspace: workspace,
                                          openedOnWorkspace: opened))
            // a floater has no tree to take its frame from: put it on its
            // workspace's display, or park it with that frame when hidden
            if stateCache.floatingWindowIDs.contains(window.windowID), workspace != opened {
                workspaceOrchestrator.placePinnedFloater(window, onWorkspace: workspace, fromWorkspace: nil)
            }
        }
        guard !landings.isEmpty else { return nil }
        return Self.pinFollowTarget(landings, focusedWindowID: currentFocusedWindow()?.windowID)
    }

    @discardableResult
    private func assignNewWindows(_ windows: [HyprWindow], preferredWorkspace: Int,
                                  fullyForgottenIDs: Set<CGWindowID>) -> RetileAllPlan {
        let byID = Dictionary(windows.map { ($0.windowID, $0) },
                              uniquingKeysWith: { first, _ in first })
        let plan = RetileAllPlanner.admit(
            windowIDs: windows.map(\.windowID),
            preferredWorkspace: preferredWorkspace,
            eligibleWorkspaces: Array(Constants.workspaceRange),
            existingAssignments: Self.existingAssignmentsForAdmission(
                workspaceManager.regularWorkspaceWindowIDs(),
                fullyForgottenIDs: fullyForgottenIDs
            ),
            excludedWindowIDs: Self.admissionExclusions(
                floatingWindowIDs: stateCache.floatingWindowIDs,
                hiddenWindowIDs: stateCache.hiddenWindowIDs,
                reservedHiddenWindowIDs: stateCache.reservedHiddenWindowIDs
            ),
            capacityForWorkspace: { [self] workspace in
                guard let home = workspaceManager.homeScreenForWorkspace(workspace) else { return 0 }
                // a floating workspace tiles nothing, so no tile cap sends a window on
                if floatingController.isFloatingWorkspace(workspace) { return Int.max }
                return RetileAllPlanner.workspaceCapacity(maxDepth: tilingEngine.maxDepth(for: home))
            }
        )
        RetileAllPlanner.applyAdmission(
            plan,
            isWorkspaceVisible: workspaceManager.isWorkspaceVisible,
            assign: { [self] windowID, workspace in
                if let window = byID[windowID] {
                    let physical = displayManager.screen(for: window)
                    let cursor = screenUnderCursor()
                    let frameDesc = window.frame.map { "(\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))×\(Int($0.height)))" } ?? "nil"
                    let physicalName = physical?.localizedName ?? "nil"
                    let homeName = workspaceManager.homeScreenForWorkspace(workspace)?.localizedName ?? "nil"
                    hyprLog(.notice, .orchestration, "assignNewWindow: '\(window.title ?? "?")' (\(window.windowID)) frame=\(frameDesc) physical=\(physicalName) cursor=\(cursor?.localizedName ?? "none") → ws\(workspace) home=\(homeName)")
                    // measurement only, see DeclaredSizeLimits
                    let declared = DeclaredSizeLimits.read(windowID)
                    hyprLog(.notice, .tiling, "declared limits: wid=\(windowID) bundle=\(window.bundleID ?? "none") \(declared?.logText ?? "none")")
                    tilingEngine.watchDeclaredLimits(window, readAtAssign: declared)
                }
                workspaceManager.assignWindow(windowID, toWorkspace: workspace)
            },
            park: { [self] windowID, workspace in
                guard let window = byID[windowID],
                      let home = workspaceManager.homeScreenForWorkspace(workspace) else { return }
                // only a pin sends a floater to a hidden workspace; the caller
                // parks it with its frame saved, so the reveal can restore it.
                // overflow is re-homed by the caller, never parked
                guard !stateCache.floatingWindowIDs.contains(windowID),
                      !plan.overflow.contains(windowID) else { return }
                workspaceManager.hideInCorner(window, on: home)
            }
        )
        return plan
    }

    /// A new window macOS gave the keyboard takes HyprMac's focus record
    /// once it is tiled, so the next new window splits it and not the tile
    /// focused before it opened. No focus call: the window already has the
    /// keyboard. Works with the border off; the record and the dim follow.
    ///
    /// Skipped while the scratchpad is up or a menu is tracking, and when
    /// the pass follows a pin to another workspace anyway. A newcomer the
    /// pass refused stays untiled and leaves the record alone, so the retry
    /// still splits the tile focused before. A newcomer joining a tree
    /// already ended any maximize there, so this ends none.
    private func adoptFocusedNewcomer(_ newWindowIDs: Set<CGWindowID>,
                                      results: [TilingEngine.AdmissionResult],
                                      pinFollow: PinnedLanding?) {
        guard !newWindowIDs.isEmpty, pinFollow == nil,
              scratchpadLayer() == nil, !isMenuTracking(),
              let focused = accessibility.getFocusedWindow(),
              newWindowIDs.contains(focused.windowID),
              let window = stateCache.cachedWindows[focused.windowID] else { return }
        let tiled = results.contains(where: { $0.publishedIDs.contains(focused.windowID) })
            && stateCache.tiledPositions[focused.windowID] != nil
        // a dialog macOS made key: the record and border follow it. nothing
        // is written, so a pop-up macOS left in the background stays there
        let popUp = window.isPopUpWindow && stateCache.floatingWindowIDs.contains(window.windowID)
        guard tiled || popUp else { return }
        let reason = popUp ? "new-pop-up" : "new-window"
        focusController.recordFocus(window.windowID, reason: reason)
        updateFocusBorder(window)
        // a user activation's switch left the cursor on another window of
        // this app: hover would hand the keyboard back to it (#126)
        workspaceOrchestrator.followNewKeyWindow(
            window, frame: tiled ? stateCache.tiledPositions[window.windowID] : window.onScreenFrame(),
            reason: reason)
    }

    /// The focused pop-up closed and macOS gave the keyboard to the window
    /// it chose, usually the dialog's own app window. The record and border
    /// follow that window; no focus is written.
    private func followFocusAfterPopUp() {
        guard scratchpadLayer() == nil, !isMenuTracking(),
              let focused = accessibility.getFocusedWindow(),
              let window = stateCache.cachedWindows[focused.windowID],
              stateCache.knownWindowIDs.contains(window.windowID) else { return }
        hyprLog(.notice, .focus, "pop-up closed: following macOS to \(window.windowID)")
        focusController.recordFocus(window.windowID, reason: "pop-up-closed")
        updateFocusBorder(window)
    }

    /// Re-establish keyboard focus when the border has gone dark but the
    /// cursor's workspace still has a visible window.
    ///
    /// Without this safety net the user can end up with no focus target
    /// after a workspace switch, app close, or window hide — and FFM
    /// alone will not recover, since `handleMouseMove` only fires on
    /// actual mouse motion. Resolution order: AX's reported focused
    /// window if it belongs to this workspace, then any tiled window on
    /// this workspace, then any visible window on this workspace.
    /// No-ops when a menu is tracking or the frontmost app has a popup open
    /// (refocusing would dismiss it), or when the focus border is already
    /// showing on a live window.
    private func ensureFocusInvariant() {
        guard config.showFocusBorder else { return }
        // don't steal focus from a native menu that's currently tracking —
        // SLPSPostEventRecordTo + panel reordering both dismiss menus
        guard !isMenuTracking() else { return }
        // border is already showing on a live window — nothing to do. a
        // held window is live too: its app did not answer this walk, so a
        // retile dropped it from the caches, but it is still there with its
        // leaf untouched. moving focus off it sent the keyboard to a
        // sibling while the user was typing
        if let tid = focusBorder.trackedWindowID,
           stateCache.cachedWindows[tid] != nil || heldWindowIDs().contains(tid) {
            return
        }
        // app-drawn menus (chrome's bookmark folders) never set menu tracking
        if let popup = openPopup() {
            hyprLog(.notice, .focus, "focus invariant skipped: popup wid=\(popup.windowID) layer=\(popup.layer)")
            return
        }
        // the screen's workspace is the one under the scrim while the
        // scratchpad is up. focus stays on a member
        if let layer = scratchpadLayer() {
            if let focused = accessibility.getFocusedWindow(), layer.members.contains(focused.windowID) {
                focusController.recordFocus(focused.windowID, reason: "ensureInvariant-scratchpad")
                updateFocusBorder(focused)
            } else {
                refocusScratchpad()
            }
            return
        }
        // no screens (every display off or unplugged): nothing to focus
        guard let screen = screenUnderCursor(), !workspaceManager.isMonitorDisabled(screen) else { return }
        let workspace = workspaceManager.workspaceForScreen(screen)
        let wsWindows = workspaceManager.windowIDs(onWorkspace: workspace)
            .subtracting(stateCache.hiddenWindowIDs)
        guard !wsWindows.isEmpty else { return }

        // prefer whatever AX says is focused if it's on this workspace
        if let focused = accessibility.getFocusedWindow(),
           wsWindows.contains(focused.windowID) {
            focusController.recordFocus(focused.windowID, reason: "ensureInvariant-ax")
            updateFocusBorder(focused)
            return
        }
        // the tile the user last had, then the tiles in reading order. a
        // dictionary walk here picked a different window each time, so a
        // poll that lost sight of the focused tile for a cycle sent focus
        // somewhere at random
        let tiles = stateCache.tiledPositions.filter { wsWindows.contains($0.key) }
        let ordered = tiles.keys.sorted { lhs, rhs in
            if lhs == focusController.lastFocusedID { return true }
            if rhs == focusController.lastFocusedID { return false }
            let a = tiles[lhs]!, b = tiles[rhs]!
            if a.minY != b.minY { return a.minY < b.minY }
            if a.minX != b.minX { return a.minX < b.minX }
            return lhs < rhs
        }
        for wid in ordered {
            if let w = stateCache.cachedWindows[wid] {
                focusController.recordFocus(wid, reason: "ensureInvariant-tiled")
                focusWindow(w, "ensureInvariant")
                updateFocusBorder(w)
                return
            }
        }
        // fall back to any visible window on this workspace (floating, etc.)
        for wid in wsWindows.sorted() {
            if let w = stateCache.cachedWindows[wid] {
                focusController.recordFocus(wid, reason: "ensureInvariant-fallback")
                focusWindow(w, "ensureInvariant")
                updateFocusBorder(w)
                return
            }
        }
    }

    // MARK: - focus / swap

    /// Move keyboard focus to the nearest visible tiled window in
    /// `direction`. Floating windows and hidden-corner windows are
    /// excluded from the candidate set. While the scratchpad is up only its
    /// tiled members are candidates; the workspace under the scrim is out.
    ///
    /// A display with tiling off is one candidate: the window focus enters
    /// it on, judged by the display's visible frame. A focused window on such
    /// a display is judged by that frame too, so a key leads off it to the
    /// next display's nearest tile. Not while the scratchpad is up.
    ///
    /// The pick asks no app. Candidates are the cached windows plus the
    /// visible trees' own objects; one window-list read drops the ones no
    /// longer on screen and gives the live frame of any window without an
    /// intended rect. It used to walk every app first, 41–67 ms a press.
    private func focusInDirection(_ direction: Direction) {
        guard let focused = currentFocusedWindow() else { return }
        let layer = scratchpadLayer()
        let known = knownWindows(layer: layer)
        // nil when the list is unavailable: then nothing is dropped for it
        let stack = windowList()
        let listed = stack.map { WindowManager.listedFrames($0) }
        let held = tilingEngine.heldWindowIDsSource()
        // only windows on visible workspaces: hidden-corner windows are out.
        // the walk this replaced also left out held and hidden windows, as
        // their apps did not answer or they were off screen
        let windows = DirectionalGeometry.focusCandidates(known, onScreen: listed) { id in
            (layer?.members.contains(id) ?? workspaceManager.isWindowVisible(id))
                && !stateCache.floatingWindowIDs.contains(id)
                && !held.contains(id) && !stateCache.hiddenWindowIDs.contains(id)
        }

        // use BSP-computed intended rects so a crammed (oversized) source
        // window doesn't push its own minX/maxY past a neighbor's far edge
        // and exclude that neighbor from the directional candidate set.
        // stateCache.tiledPositions can't be used here — it stores the
        // *live* AX frame for tiled windows, not the layout-intended rect.
        let intended = tilingEngine.intendedTileRects()
        let ownFrame: (HyprWindow) -> CGRect? = {
            DirectionalGeometry.frame(for: $0, intended: intended, listed: listed)
        }
        // displays with tiling off: one candidate each, on their whole frame
        let untiled = layer == nil ? untiledDisplays() : []
        let reachable = untiled.isEmpty ? [] : DirectionalGeometry.focusCandidates(known, onScreen: listed) { id in
            workspaceManager.isWindowVisible(id)
                && !held.contains(id) && !stateCache.hiddenWindowIDs.contains(id)
        }
        let pick = DirectionalGeometry.withUntiledDisplays(
            windows, reachable: reachable, source: focused, displays: untiled, frame: ownFrame,
            recent: focusController.recentIDs, frontToBack: stack?.map(\.windowID))
        let frameFor: (HyprWindow) -> CGRect? = { pick.displayRects[$0.windowID] ?? ownFrame($0) }
        // no titles or live frames here: the file log renders debug lines,
        // and each is an AX read
        hyprLog(.debug, .orchestration, "focus \(direction): src \(focused.windowID) rect=\(frameFor(focused).map { "\($0)" } ?? "nil") intended=\(intended[focused.windowID] != nil) of \(pick.windows.count)")
        if let target = accessibility.windowInDirection(direction, from: focused, among: pick.windows, frameFor: frameFor) {
            hyprLog(.debug, .orchestration, "focus \(direction): -> \(target.windowID) rect=\(frameFor(target).map { "\($0)" } ?? "nil")")
            landKeyboardFocus(on: target, reason: "focusInDirection")
        }
    }

    /// The windows a keyboard focus move may know of with no app asked: the
    /// visible trees' own objects (and the scratchpad layer's while it is
    /// up), then the cache of the last walk's visible windows.
    private func knownWindows(layer: ScratchpadController.Layer?) -> [HyprWindow] {
        // the cache holds the last walk's visible windows; a window tiled
        // since then is in its tree already. a display with tiling off has
        // no workspace and no tree
        var known: [CGWindowID: HyprWindow] = [:]
        for screen in displayManager.screens where !workspaceManager.isMonitorDisabled(screen) {
            for w in tilingEngine.windows(inTreeForWorkspace: workspaceManager.workspaceForScreen(screen),
                                          screen: screen) {
                known[w.windowID] = w
            }
        }
        if let layer {
            for w in tilingEngine.windows(inTreeForWorkspace: layer.id.workspace, screen: layer.screen) {
                known[w.windowID] = w
            }
        }
        for (id, w) in stateCache.cachedWindows { known[id] = w }
        return Array(known.values)
    }

    /// The displays with tiling off, in CG: the whole display and its
    /// visible frame.
    private func untiledDisplays() -> [DirectionalGeometry.UntiledDisplay] {
        displayManager.screens.filter { workspaceManager.isMonitorDisabled($0) }.map {
            DirectionalGeometry.UntiledDisplay(bounds: displayManager.cgFullRect(for: $0),
                                               rect: displayManager.cgRect(for: $0))
        }
    }

    /// Move focus to the nearest display in `direction`, tiling on or off,
    /// counted from the display under the cursor. The neighbor is the one
    /// Move Window to Monitor picks (`WorkspaceOrchestrator.nearestScreenIndex`),
    /// with displays that have tiling off included. It lands on the window
    /// focused there last when it is still on screen there, else the
    /// frontmost, tiled or floating (`DirectionalGeometry.entryWindow`). A
    /// display with no window takes the cursor, as a switch to an empty
    /// workspace does. No display that way beeps and shakes.
    private func focusMonitor(_ direction: Direction) {
        let focused = currentFocusedWindow()
        // the cursor marks the active display, an empty one included
        guard let source = screenUnderCursor() ?? focused.flatMap(displayManager.screen(for:)) else { return }
        let screens = displayManager.screens
        guard let index = WorkspaceOrchestrator.nearestScreenIndex(
            from: source.frame, direction: direction, among: screens.map(\.frame)) else {
            hyprLog(.debug, .orchestration, "focusMonitor(\(direction.rawValue)): no monitor in that direction")
            NSSound.beep()
            shakeWorkspaceRefusal(on: source,
                                  message: "No monitor \(WorkspaceOrchestrator.monitorDirectionLabel(direction))")
            return
        }
        let target = screens[index]
        let stack = windowList()
        let listed = stack.map { WindowManager.listedFrames($0) }
        let held = tilingEngine.heldWindowIDsSource()
        let intended = tilingEngine.intendedTileRects()
        let bounds = displayManager.cgFullRect(for: target)
        // what shows on that display: a tile a maximized window covers doesn't
        let here = DirectionalGeometry.focusCandidates(knownWindows(layer: nil), onScreen: listed) { id in
            workspaceManager.isWindowVisible(id) && !held.contains(id)
                && !stateCache.hiddenWindowIDs.contains(id) && !tilingEngine.isCoveredByMaximized(id)
        }.filter { w in
            DirectionalGeometry.frame(for: w, intended: intended, listed: listed)
                .map { bounds.contains(CGPoint(x: $0.midX, y: $0.midY)) } ?? false
        }
        guard let id = DirectionalGeometry.entryWindow(among: Set(here.map(\.windowID)),
                                                       recent: focusController.recentIDs,
                                                       frontToBack: stack?.map(\.windowID)),
              let window = here.first(where: { $0.windowID == id }) else {
            hyprLog(.debug, .orchestration, "focusMonitor(\(direction.rawValue)): '\(target.localizedName)' shows no window")
            workspaceOrchestrator.landOnEmptyScreen(target)
            return
        }
        hyprLog(.debug, .orchestration, "focusMonitor(\(direction.rawValue)): -> \(id) on '\(target.localizedName)'")
        landKeyboardFocus(on: window, reason: "focusMonitor")
    }

    /// Focus a tile a keyboard key picked: border, app focus and cursor warp,
    /// the same for directional focus and the focus cycle.
    private func landKeyboardFocus(on target: HyprWindow, reason: String) {
        let holder = modalHolder(target)
        guard let target = Self.keyboardFocusTarget(target, heldBy: holder,
                                                    focusedID: focusController.lastFocusedID) else {
            hyprLog(.notice, .focus, "\(reason): \(target.windowID) held by modal \(holder?.windowID ?? 0),"
                    + " which has the focus — nothing to do")
            return
        }
        if let holder, target === holder {
            hyprLog(.notice, .focus, "\(reason): held by modal \(holder.windowID) — focusing the modal")
        }
        focusController.recordFocus(target.windowID, reason: reason)
        // the indicator first: after focusWindow the app is busy
        // activating, and reading its frame then waited ~140 ms, so the
        // glide started well after a swap's
        updateFocusBorder(target)
        focusWindow(target, reason)
        cursorManager.warpToCenter(of: target)
    }

    /// Where a keyboard focus move lands. A window its app's modal dialog
    /// holds can't take the keyboard: macOS puts a click there on the
    /// dialog, so the move lands on the dialog, or nowhere when the dialog
    /// has the focus already. Any other window, another app's tile while a
    /// dialog is up included, takes it as usual.
    static func keyboardFocusTarget(_ target: HyprWindow, heldBy holder: HyprWindow?,
                                    focusedID: CGWindowID) -> HyprWindow? {
        guard let holder else { return target }
        return holder.windowID == focusedID ? nil : holder
    }

    /// Move focus `step` tiles around the focused tree, clockwise for `+1`
    /// and counterclockwise for `-1`, wrapping at the ends (`clockwiseOrder`).
    /// The tree is the focused window's `(workspace, screen)`, or the
    /// scratchpad layer's while it is up. Floating windows are not in the
    /// cycle; from a focused floater next enters at the first tile and
    /// previous at the last (`cycleTarget`).
    private func cycleWindowFocus(_ step: Int) {
        let focused = currentFocusedWindow()
        let context: (workspace: Int, screen: NSScreen)
        if let focused, let own = tilingContext(for: focused) {
            context = own
        } else if let layer = scratchpadLayer() {
            context = (layer.id.workspace, layer.screen)
        } else if let focused, untiledScreen(of: focused) != nil {
            // a floater on a display with tiling off: no tree to cycle
            return
        } else {
            guard let screen = screenUnderCursor(), !workspaceManager.isMonitorDisabled(screen) else { return }
            context = (workspaceManager.workspaceForScreen(screen), screen)
        }
        let tiles = swapCandidates(workspace: context.workspace, screen: context.screen)
        // the tree's rects, not live frames: a maximized window keeps its tile's place
        let intended = tilingEngine.intendedTileRects()
        let order = Self.clockwiseOrder(tiles.map { ($0.windowID, Self.knownFrame($0, intended: intended)) })
        guard let targetID = Self.cycleTarget(in: order, from: focused?.windowID, step: step),
              let target = tiles.first(where: { $0.windowID == targetID }) else { return }
        hyprLog(.debug, .orchestration,
                "focus cycle \(step): \(focused?.windowID ?? 0) -> \(targetID) of \(tiles.count) on ws\(context.workspace)")
        landKeyboardFocus(on: stateCache.cachedWindows[targetID] ?? target, reason: "cycleWindowFocus")
    }

    /// Tile ids clockwise around the center of the tiles' bounding box,
    /// starting from the top-left tile (top edge first, then left edge, in
    /// whole points). Equal angles go by window id. A tile with no known rect
    /// goes last, by id. Pure; the rects are CG (y grows down), so a growing
    /// angle turns clockwise on screen.
    static func clockwiseOrder(_ tiles: [(id: CGWindowID, rect: CGRect?)]) -> [CGWindowID] {
        let placed = tiles.compactMap { t in t.rect.map { (id: t.id, rect: $0) } }
        let unplaced = tiles.filter { $0.rect == nil }.map(\.id).sorted()
        guard let first = placed.first else { return unplaced }
        let bounds = placed.dropFirst().reduce(first.rect) { $0.union($1.rect) }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        func angle(_ r: CGRect) -> Double { atan2(Double(r.midY - center.y), Double(r.midX - center.x)) }
        let start = placed.min { a, b in
            (a.rect.minY.rounded(), a.rect.minX.rounded(), a.id) < (b.rect.minY.rounded(), b.rect.minX.rounded(), b.id)
        }!
        let startAngle = angle(start.rect)
        // turn from the start tile, rounded so float noise can't split a tie
        func turn(_ r: CGRect) -> Double {
            var a = angle(r) - startAngle
            while a < 0 { a += 2 * .pi }
            while a >= 2 * .pi { a -= 2 * .pi }
            return (a * 1e6).rounded()
        }
        let ordered = placed.sorted { a, b in
            if a.id == start.id || b.id == start.id { return a.id == start.id && b.id != start.id }
            let ta = turn(a.rect), tb = turn(b.rect)
            return ta != tb ? ta < tb : a.id < b.id
        }
        return ordered.map(\.id) + unplaced
    }

    /// The tile `step` places after `current` in `order`, wrapping at the
    /// ends. A `current` outside `order` (a floater, or nothing) enters the
    /// cycle at its start: next lands on the first tile, previous on the
    /// last. nil when there is no other tile to go to.
    static func cycleTarget(in order: [CGWindowID], from current: CGWindowID?, step: Int) -> CGWindowID? {
        guard !order.isEmpty, step != 0 else { return nil }
        guard let current, let index = order.firstIndex(of: current) else {
            return step > 0 ? order.first : order.last
        }
        guard order.count > 1 else { return nil }
        let n = order.count
        return order[((index + step) % n + n) % n]
    }

    /// Swap the focused tile with the nearest tiled window in
    /// `direction` on the same `(workspace, screen)` tree.
    ///
    /// Candidates are the members of the focused window's own tree, so
    /// a tied directional pick cannot drift across monitors. The pick asks
    /// no app: candidates, screen and geometry come from the trees, and a
    /// cold app's AX timeout no longer holds the press (first-swap.log). With no
    /// candidate there, the swap continues past the monitor edge: see
    /// `swapAcrossMonitorEdge`. Rejected
    /// before any mutation when `canSwapWindows` reports a min-size
    /// violation, with the red shake on the focused window. A swap refused
    /// after the readback shakes the window the failure names, and one
    /// rolled back for a timeout shakes nothing (`showRefusal`).
    private func swapInDirection(_ direction: Direction) {
        guard let focused = currentFocusedWindow() else { return }
        guard !stateCache.floatingWindowIDs.contains(focused.windowID) else { return }
        guard let (workspace, screen) = tilingContext(for: focused) else { return }
        let layer = scratchpadLayer()
        // swap candidates are focused's (workspace, screen) tree, as the
        // engine holds it. canSwapWindows requires both windows in the same
        // tree, and a tied pick can't drift into a cross-monitor one (a
        // full-width source with two adjacent windows directly below). in
        // the scratchpad that tree is the layer's.
        let windows = swapCandidates(workspace: workspace, screen: screen)

        // intended tile rects — see focusInDirection for rationale.
        let intended = tilingEngine.intendedTileRects()
        let frameFor: (HyprWindow) -> CGRect? = { Self.knownFrame($0, intended: intended) }
        guard let target = accessibility.windowInDirection(direction, from: focused, among: windows, frameFor: frameFor) else {
            // the scratchpad layer is one screen's tree: its edge stays a wall
            if layer == nil {
                swapAcrossMonitorEdge(direction, focused: focused, workspace: workspace, screen: screen,
                                      frameFor: frameFor)
            }
            return
        }
        guard tilingEngine.canSwapWindows(focused, target, onWorkspace: workspace, screen: screen) else {
            rejectSwap(focused, reason: "swap would violate min-size constraints")
            return
        }

        // the engine owns the snapshot and revert. a refusal shakes the
        // window the failure names, a timeout nothing (see showRefusal)
        guard let outcome = tilingEngine.swapWindowsOutcome(focused, target,
                                                            onWorkspace: workspace, screen: screen) else {
            rejectSwap(focused, reason: "swap would violate min-size constraints")
            return
        }
        if case .accepted = outcome {} else {
            // the revert retiled — sync the cache, but don't warp the
            // cursor: nothing moved from the user's point of view.
            updatePositionCache()
            showRefusal(outcome, focused: focused, action: "swapDirection",
                        message: Self.swapRefusedMessage, beep: true)
            return
        }
        if layer != nil { scratchpadLayoutChanged() }
        cursorManager.warpToCenter(of: focused)
        updatePositionCache()
    }

    /// Swap `focused`, which has no tile beyond it in `direction` on its own
    /// screen, with the nearest tiled window on the nearest enabled monitor
    /// that way (the one Hypr+Ctrl+arrow would move it to). Each window takes
    /// the other's slot and workspace. Nothing happens when there is no
    /// monitor that way or its visible workspace has no tiled window: the
    /// edge acts as it did before, and Hypr+Ctrl+arrow moves into an empty one.
    /// Behind the Swap across monitors switch. The engine ends a Hypr+F
    /// maximize on the screen the window arrives on.
    private func swapAcrossMonitorEdge(_ direction: Direction, focused: HyprWindow,
                                       workspace: Int, screen: NSScreen,
                                       frameFor: (HyprWindow) -> CGRect?) {
        let enabled = displayManager.screens.filter { !workspaceManager.isMonitorDisabled($0) }
        guard let index = WorkspaceOrchestrator.nearestScreenIndex(
            from: screen.frame, direction: direction, among: enabled.map(\.frame)) else { return }
        let otherScreen = enabled[index]
        let otherWorkspace = workspaceManager.workspaceForScreen(otherScreen)
        // only that screen's tree: a window not admitted yet would fail the
        // fit check and shake the focused window, when nothing should happen
        let windows = swapCandidates(workspace: otherWorkspace, screen: otherScreen)
        // monitors offset along the edge can leave no tile in line with the
        // source; the tile whose center is nearest then stands at the edge
        let source = frameFor(focused)
        func distance(_ w: HyprWindow) -> CGFloat {
            guard let s = source, let f = frameFor(w) else { return .greatestFiniteMagnitude }
            return hypot(f.midX - s.midX, f.midY - s.midY)
        }
        guard let target = accessibility.windowInDirection(direction, from: focused, among: windows, frameFor: frameFor)
                ?? windows.min(by: { distance($0) < distance($1) }) else { return }
        // no title: the file log renders debug lines, and a title is an AX read
        hyprLog(.debug, .orchestration, "swap \(direction): across the monitor edge to \(target.windowID) on '\(otherScreen.localizedName)' ws\(otherWorkspace)")
        guard tilingEngine.canSwapWindows(focused, onWorkspace: workspace, screen: screen,
                                          with: target, onWorkspace: otherWorkspace, screen: otherScreen) else {
            rejectSwap(focused, reason: "swap across monitors would violate min-size constraints")
            return
        }
        // the engine restores both trees on a refusal, which shakes the
        // window the failure names, a timeout nothing (see showRefusal)
        guard let outcome = tilingEngine.swapWindowsOutcome(focused, onWorkspace: workspace, screen: screen,
                                                            with: target, onWorkspace: otherWorkspace,
                                                            screen: otherScreen) else {
            rejectSwap(focused, reason: "swap across monitors would violate min-size constraints")
            return
        }
        if case .accepted = outcome {} else {
            updatePositionCache()
            showRefusal(outcome, focused: focused, action: "swapDirection",
                        message: Self.swapRefusedMessage, beep: true)
            return
        }
        workspaceManager.moveWindow(focused.windowID, toWorkspace: otherWorkspace)
        workspaceManager.moveWindow(target.windowID, toWorkspace: workspace)
        cursorManager.warpToCenter(of: focused)
        updateFocusBorder(focused)
        updatePositionCache()
    }

    /// The `(workspace, screen)` tree `window` tiles in: the scratchpad
    /// layer's while it's up, else its screen's visible workspace. nil for a
    /// window outside the layer while the layer is up. Resolving the screen's
    /// workspace there would act on the tree under the scrim, and a swap
    /// would report no room because the layer member isn't in that tree.
    private func tilingContext(for window: HyprWindow) -> (workspace: Int, screen: NSScreen)? {
        if let layer = scratchpadLayer() {
            guard layer.members.contains(window.windowID) else { return nil }
            return (layer.id.workspace, layer.screen)
        }
        // the visible tree that holds it, with no app asked. a window in no
        // tree is placed by its frame
        // a display with tiling off has no workspace and no tree
        for screen in displayManager.screens where !workspaceManager.isMonitorDisabled(screen) {
            let workspace = workspaceManager.workspaceForScreen(screen)
            if tilingEngine.windowIDs(inTreeForWorkspace: workspace, screen: screen).contains(window.windowID) {
                return (workspace, screen)
            }
        }
        // a display with tiling off has no workspace either. asking re-ran
        // initializeMonitors and answered ws1
        guard let screen = displayManager.screen(for: window) ?? displayManager.screens.first,
              !workspaceManager.isMonitorDisabled(screen) else { return nil }
        return (workspaceManager.workspaceForScreen(screen), screen)
    }

    /// The display with tiling off that `window` is on, outside the
    /// scratchpad. It has no workspace, so `tilingContext` gives nil.
    private func untiledScreen(of window: HyprWindow) -> NSScreen? {
        guard scratchpadLayer() == nil, let screen = displayManager.screen(for: window),
              workspaceManager.isMonitorDisabled(screen) else { return nil }
        return screen
    }

    /// The tiled windows a keyboard swap or the focus cycle may pick on
    /// `(workspace, screen)`, in leaf order: the tree's own objects, less
    /// floaters, hidden windows and the ones held because their app did not
    /// answer.
    private func swapCandidates(workspace: Int, screen: NSScreen) -> [HyprWindow] {
        let held = tilingEngine.heldWindowIDsSource()
        let layer = scratchpadLayer()
        return tilingEngine.windows(inTreeForWorkspace: workspace, screen: screen).filter { w in
            !stateCache.floatingWindowIDs.contains(w.windowID) && !held.contains(w.windowID)
                && (layer?.members.contains(w.windowID) ?? workspaceManager.isWindowVisible(w.windowID))
        }
    }

    /// A window's rect for a keyboard pick without asking its app: the
    /// tree's intended rect, else the last frame read, else where the
    /// window server draws it.
    static func knownFrame(_ window: HyprWindow, intended: [CGWindowID: CGRect]) -> CGRect? {
        intended[window.windowID] ?? window.cachedFrame ?? window.windowServerFrame
    }

    private static let swapRefusedMessage = "Not enough room to swap here"

    /// Beep and flash a red border around `window` when the fit check
    /// refuses a keyboard swap before anything moves. The known minima
    /// rule the swap out as a whole, so the focused window takes it.
    func rejectSwap(_ window: HyprWindow, reason: String) {
        hyprLog(.debug, .orchestration, "\(reason) — rejected swap")
        NSSound.beep()
        if let frame = window.frame {
            shake(window.windowID, frame: frame, message: Self.swapRefusedMessage)
        }
    }

    // MARK: - close / menu bar

    /// Click the focused window's close button via AX. Silently no-ops
    /// when the window has no close button (some panels, dialogs).
    private func closeWindow() {
        guard let target = currentFocusedWindow() else { return }
        var closeButton: AnyObject?
        let err = AXUIElementCopyAttributeValue(target.element, kAXCloseButtonAttribute as CFString, &closeButton)
        if err == .success, let button = closeButton, CFGetTypeID(button) == AXUIElementGetTypeID() {
            AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString)
        }
    }

    // MARK: - maximize

    /// Fill the display with the focused window, or put it back. A tile
    /// keeps its slot and the tiles under it stay put. A floater goes back
    /// to the frame it had.
    private func toggleMaximize() {
        guard let focused = currentFocusedWindow() else {
            NSSound.beep()
            return
        }
        guard let (workspace, screen) = tilingContext(for: focused) else {
            // a display with tiling off: nothing fills it (canFill), as before
            if untiledScreen(of: focused) != nil {
                rejectMaximize(focused)
            } else {
                NSSound.beep()
            }
            return
        }
        if tilingEngine.maximizedWindowID(onWorkspace: workspace, screen: screen) == focused.windowID {
            tilingEngine.endMaximize(onWorkspace: workspace, screen: screen)
            // the tile is smaller now. hover would pick whatever is under the cursor
            cursorManager.warpToCenter(of: focused)
            finishMaximizeToggle(focused)
            return
        }
        if stateCache.floatingWindowIDs.contains(focused.windowID) {
            guard floatingController.isMaximized(focused.windowID) || canFill(focused, on: screen) else {
                rejectMaximize(focused)
                return
            }
            let isOn = floatingController.toggleMaximized(
                focused, fullFrame: tilingEngine.fullFrame(onWorkspace: workspace, screen: screen), on: screen)
            if let isOn { onFloaterMaximizeChanged(screen, isOn) }
            finishMaximizeToggle(focused)
            return
        }
        guard canFill(focused, on: screen) else {
            rejectMaximize(focused)
            return
        }
        switch tilingEngine.maximize(focused, onWorkspace: workspace, screen: screen) {
        case .maximized: finishMaximizeToggle(focused)
        case .alreadyFills: break
        case .refused: rejectMaximize(focused)
        }
    }

    private func canFill(_ window: HyprWindow, on screen: NSScreen) -> Bool {
        window.isResizable != false && !window.isFullscreen
            && !workspaceManager.isMonitorDisabled(screen)
    }

    private func finishMaximizeToggle(_ window: HyprWindow) {
        updatePositionCache()
        updateFocusBorder(window)
    }

    private func rejectMaximize(_ window: HyprWindow) {
        NSSound.beep()
        if let frame = window.frame {
            focusBorder.flashError(around: frame, windowID: window.windowID,
                                   message: "This window can't fill the screen")
        }
    }

    private func endMaximize(before action: Action) {
        if action == .restoreLayout || action == .retileAll {
            tilingEngine.endAllMaximized()
            return
        }
        guard let focused = currentFocusedWindow() else { return }
        endMaximize(involving: focused)
    }

    /// Take `window` out of a maximize, its own as a floater or its
    /// workspace's as a tile, so the layout is back before it moves.
    func endMaximize(involving window: HyprWindow) {
        if floatingController.isMaximized(window.windowID) {
            floatingController.forgetMaximized(window.windowID)
            if let screen = displayManager.screen(for: window) { onFloaterMaximizeChanged(screen, false) }
        }
        if let location = tilingEngine.maximizeLocation(involving: window.windowID) {
            tilingEngine.endMaximize(onWorkspace: location.workspace, screen: location.screen)
            updatePositionCache()
        }
    }

    /// Warp the cursor to the menu bar of the screen the cursor is on.
    /// Targets the area just past the Apple menu so the user can navigate
    /// app menus directly. Briefly de-associates the mouse from the
    /// cursor so the warp lands accurately, then re-associates after a
    /// short delay.
    private func warpToMenuBar() {
        let cgPoint = displayManager.flippedY(NSEvent.mouseLocation)

        guard let screen = displayManager.screen(at: cgPoint) else { return }
        let frame = screen.frame
        let primaryH = displayManager.primaryScreenHeight

        // warp to top-left of this screen's menu bar (CG coords)
        let menuBarY = primaryH - frame.maxY + 12 // ~center of 25px menu bar
        let menuBarX = frame.origin.x + 40 // past the Apple menu
        CGWarpMouseCursorPosition(CGPoint(x: menuBarX, y: menuBarY))
        CGAssociateMouseAndMouseCursorPosition(0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            CGAssociateMouseAndMouseCursorPosition(1)
        }
    }

    // MARK: - workspace cycle

    /// Cycle through occupied workspaces whose home screen is the cursor's
    /// monitor.
    ///
    /// "Occupied" means at least one window is assigned. Steps `|delta|`
    /// occupied workspaces in `delta` direction (`+1` next, `-1` previous),
    /// wrapping around, so a coalesced `+3` lands where three `+1` presses
    /// would. Workspaces on other monitors are skipped — the cycle stays on
    /// the current screen. A display with tiling off has no workspace to
    /// cycle: the press beeps and shakes (`shakeWorkspaceRefusal`).
    private func cycleOccupiedWorkspace(delta: Int) {
        guard let screen = screenUnderCursor() else { return }
        guard !workspaceManager.isMonitorDisabled(screen) else {
            hyprLog(.debug, .orchestration, "cycleWorkspace: '\(screen.localizedName)' has tiling off")
            NSSound.beep()
            shakeWorkspaceRefusal(on: screen, message: Self.tilingOffMessage)
            return
        }
        let current = workspaceManager.workspaceForScreen(screen)
        let screenSID = workspaceManager.screenID(for: screen)

        // collect occupied workspaces whose static home is this monitor
        let occupied = Set(Constants.workspaceRange.filter { ws in
            guard let home = workspaceManager.homeScreenForWorkspace(ws) else { return false }
            return workspaceManager.screenID(for: home) == screenSID &&
                !workspaceManager.windowIDs(onWorkspace: ws).isEmpty
        })

        if let target = Self.cycleTarget(from: current, delta: delta, occupied: occupied,
                                         total: Constants.workspaceCount) {
            workspaceOrchestrator.switchWorkspace(target)
        }
    }

    /// Pure walk behind `cycleOccupiedWorkspace`. Nil when nothing is
    /// occupied or `delta` is 0.
    static func cycleTarget(from current: Int, delta: Int, occupied: Set<Int>, total: Int) -> Int? {
        guard !occupied.isEmpty, delta != 0 else { return nil }
        let step = delta > 0 ? 1 : -1
        // the first step lands on an occupied workspace, after that the
        // walk repeats every occupied.count steps
        let steps = 1 + Int((delta.magnitude - 1) % UInt(occupied.count))
        var candidate = current
        for _ in 0..<steps {
            repeat {
                candidate = (candidate - 1 + step + total) % total + 1
            } while !occupied.contains(candidate)
        }
        return candidate
    }

    // MARK: - floating / split

    /// Hypr+L: every window on the workspace under the cursor floats where
    /// it stands, or the workspace tiles again. A display with tiling off and
    /// a scratchpad shake instead.
    private func toggleWorkspaceFloating() {
        guard let screen = screenUnderCursor() else { return }
        let disabled = workspaceManager.isMonitorDisabled(screen)
        // a display with tiling off has no workspace to ask about
        let workspace = disabled ? nil : workspaceManager.workspaceForScreen(screen)
        if let message = WorkspaceFloatMode.refusal(monitorDisabled: disabled, workspace: workspace,
                                                    scratchpadVisible: scratchpadLayer() != nil) {
            hyprLog(.notice, .orchestration, "toggleWorkspaceFloating refused on \(screen.localizedName): \(message)")
            NSSound.beep()
            shakeWorkspaceRefusal(on: screen, message: message)
            return
        }
        guard let workspace else { return }
        let floating = floatingController.toggleWorkspaceFloating(workspace, on: screen,
                                                                  walk: { accessibility.getAllWindows() })
        updatePositionCache()
        if let focused = currentFocusedWindow() { updateFocusBorder(focused) }
        onWorkspaceFloatingChanged(workspace, screen, floating)
    }

    /// The red shake for a Hypr+L, Hypr+Tab or Focus Monitor that did
    /// nothing on `screen`: on the focused window when it is on that
    /// display, else at the cursor.
    private func shakeWorkspaceRefusal(on screen: NSScreen, message: String) {
        if let focused = currentFocusedWindow(), let frame = focused.frame,
           displayManager.screen(containingMostOf: frame) == screen {
            shake(focused.windowID, frame: frame, message: message)
            return
        }
        let point = CGEvent(source: nil)?.location ?? .zero
        shake(0, frame: CGRect(x: point.x - 1, y: point.y - 1, width: 2, height: 2), message: message)
    }

    /// Resolve the focused window, its physical screen, and the active
    /// workspace, then hand off to `FloatingWindowController.toggle`.
    private func toggleFloating() {
        guard let focused = currentFocusedWindow(),
              let screen = displayManager.screen(for: focused) ?? displayManager.screens.first else { return }
        // everything floats on a display with tiling off, and it has no workspace to ask for
        guard !workspaceManager.isMonitorDisabled(screen) else {
            hyprLog(.debug, .floating, "toggle: monitor disabled, no tiling available")
            return
        }
        let workspace = workspaceManager.workspaceForScreen(screen)
        floatingController.toggle(focused, on: screen, in: workspace)
    }

    /// Resize the focused tiled window in a cardinal direction.
    private func resizeInDirection(_ direction: Direction) {
        guard let focused = currentFocusedWindow(),
              !stateCache.floatingWindowIDs.contains(focused.windowID),
              let (workspace, screen) = tilingContext(for: focused) else { return }

        let outcome = tilingEngine.resizeInDirection(focused, direction: direction,
                                                     onWorkspace: workspace, screen: screen)
        if ScratchpadID.isScratchpad(workspace) { scratchpadLayoutChanged() }
        updatePositionCache()
        showRefusal(outcome, focused: focused, action: "resizeDirection", message: Self.layoutRefusedMessage)
    }

    /// Toggle the BSP split direction at the focused leaf's parent.
    private func toggleSplit() {
        guard let focused = currentFocusedWindow(),
              let (workspace, screen) = tilingContext(for: focused) else { return }

        hyprLog(.debug, .orchestration, "toggleSplit on '\(focused.title ?? "?")'")

        let outcome = tilingEngine.toggleSplit(focused, onWorkspace: workspace, screen: screen)
        if ScratchpadID.isScratchpad(workspace) { scratchpadLayoutChanged() }
        updatePositionCache()
        showRefusal(outcome, focused: focused, action: "toggleSplit", message: Self.layoutRefusedMessage)
    }

    // MARK: - refused layout keys

    /// The window to shake when a layout key's pass was refused, or nil.
    ///
    /// The window the failure names, when one window turned the layout
    /// down. A pair that only failed together (an overlap, an eaten gap)
    /// matched its own tiles one by one, so neither is the misfit: the
    /// shake goes on the window the key acted on. Nothing for a timeout, a
    /// gone or unreadable window, or a superseded pass: none of those is a
    /// refusal, and the key may work on the next press. A rollback that
    /// did not verify (`degraded`) still shakes; the layout was refused
    /// all the same.
    static func refusalTarget(_ outcome: TilingEngine.LayoutApplicationOutcome?,
                              _ focusedID: CGWindowID) -> CGWindowID? {
        let reason: FrameSizingFailure
        switch outcome {
        case nil, .accepted: return nil
        case let .rejectedRestored(r, _, _): reason = r
        case let .degraded(r, _, _, _, progress):
            // an admission's timed-out pass kept in place. never a key's,
            // but it refused nothing either
            if progress.keptWithoutRollback { return nil }
            reason = r
        }
        let named = reason.refusingWindowIDs
        switch named.count {
        case 0: return nil
        case 1: return named[0]
        default: return focusedID
        }
    }

    private static let layoutRefusedMessage = "Won't fit this layout"
    private static let tilingOffMessage = "Tiling is off on this display"

    /// One red shake for a layout key the engine refused and rolled back
    /// (#102), on the window that did not fit, where it stands now. Only
    /// the keys call this: background passes stay quiet. `beep` only
    /// sounds with a shake.
    private func showRefusal(_ outcome: TilingEngine.LayoutApplicationOutcome?,
                             focused: HyprWindow, action: String, message: String,
                             beep: Bool = false) {
        guard let outcome, let reason = TilingEngine.failure(of: outcome) else { return }
        guard let id = Self.refusalTarget(outcome, focused.windowID) else {
            hyprLog(.notice, .orchestration, "\(action) refused without a shake: reason=\(reason.trace)"
                    + " — nothing turned the layout down")
            return
        }
        let frame = outcome.actualFrames[id]
            ?? stateCache.cachedWindows[id]?.frame
            ?? (id == focused.windowID ? focused.frame : nil)
        guard let frame else {
            hyprLog(.notice, .orchestration, "\(action) refused: wid=\(id) reason=\(reason.trace) — no frame to shake")
            return
        }
        hyprLog(.notice, .orchestration, "\(action) refused: shaking wid=\(id) reason=\(reason.trace)")
        if beep { NSSound.beep() }
        shake(id, frame: frame, message: message)
    }

    private func shake(_ id: CGWindowID, frame: CGRect, message: String) {
        if let layoutRefused {
            layoutRefused(id, frame, message)
        } else {
            focusBorder.flashError(around: frame, windowID: id, message: message)
        }
    }
}

/// Which rect a directional pick should judge a window by.
///
/// The tree's intended rect when the engine still stands behind it: a
/// crammed window's live frame can push past a neighbour's far edge and
/// exclude that neighbour from the candidate set. Otherwise the window's
/// own frame. A window with no intended rect is never dropped from the
/// candidate set for that — a newcomer that never entered a tree, and
/// every member of a key whose geometry is unverified, stay reachable on
/// their actual frames.
enum DirectionalGeometry {
    static func frame(for windowID: CGWindowID, intended: [CGWindowID: CGRect],
                      actual: CGRect?) -> CGRect? {
        intended[windowID] ?? actual
    }

    /// The same rect with no app asked when the window server has it: the
    /// intended rect, else the window list's frame (`listed`, one read for
    /// every window), else the window's live AX frame.
    static func frame(for window: HyprWindow, intended: [CGWindowID: CGRect],
                      listed: [CGWindowID: CGRect]?) -> CGRect? {
        if let rect = intended[window.windowID] { return rect }
        if let server = listed?[window.windowID], server.width > 1, server.height > 1 { return server }
        return window.frame
    }

    /// The windows a directional focus move may land on: those `isEligible`
    /// passes that the window server still shows (`onScreen`; nil keeps
    /// them all), by id so a tie picks the same window every time.
    static func focusCandidates(_ windows: [HyprWindow], onScreen: [CGWindowID: CGRect]?,
                                isEligible: (CGWindowID) -> Bool) -> [HyprWindow] {
        windows.filter { w in
            (onScreen.map { $0[w.windowID] != nil } ?? true) && isEligible(w.windowID)
        }.sorted { $0.windowID < $1.windowID }
    }

    /// A display with tiling off, in CG. `bounds` is the whole display and
    /// says which windows stand on it; `rect` is its visible frame, the rect
    /// a focus move into or out of it is judged by.
    struct UntiledDisplay: Equatable {
        let bounds: CGRect
        let rect: CGRect
    }

    /// The window focus enters a display on, among `ids`: the one focused
    /// last (`recent`, newest first), else the frontmost (`frontToBack`, the
    /// window list), else the lowest id. nil when there is none.
    static func entryWindow(among ids: Set<CGWindowID>, recent: [CGWindowID],
                            frontToBack: [CGWindowID]?) -> CGWindowID? {
        guard !ids.isEmpty else { return nil }
        if let id = recent.first(where: ids.contains) { return id }
        if let id = frontToBack?.first(where: ids.contains) { return id }
        return ids.min()
    }

    /// Directional focus with displays that have tiling off. Each one is a
    /// single candidate: its `entryWindow` among `reachable`, judged by the
    /// display's rect (`displayRects`). Its other windows are out. A
    /// `source` standing on one is judged by that rect too. `tiled` is the
    /// usual candidate set, floaters left out, and comes back unchanged when
    /// no display has tiling off.
    static func withUntiledDisplays(_ tiled: [HyprWindow], reachable: [HyprWindow], source: HyprWindow,
                                    displays: [UntiledDisplay], frame: (HyprWindow) -> CGRect?,
                                    recent: [CGWindowID], frontToBack: [CGWindowID]?)
        -> (windows: [HyprWindow], displayRects: [CGWindowID: CGRect]) {
        guard !displays.isEmpty else { return (tiled, [:]) }
        // which display a window's center stands on, by index
        func display(of window: HyprWindow) -> Int? {
            guard let f = frame(window) else { return nil }
            let center = CGPoint(x: f.midX, y: f.midY)
            return displays.firstIndex { $0.bounds.contains(center) }
        }
        var rects: [CGWindowID: CGRect] = [:]
        var members: [Int: [HyprWindow]] = [:]
        for w in reachable {
            if let d = display(of: w) { members[d, default: []].append(w) }
        }
        var standIns: [HyprWindow] = []
        for (d, display) in displays.enumerated() {
            let here = members[d] ?? []
            guard let id = entryWindow(among: Set(here.map(\.windowID)), recent: recent, frontToBack: frontToBack),
                  let w = here.first(where: { $0.windowID == id }) else { continue }
            rects[id] = display.rect
            standIns.append(w)
        }
        if let d = display(of: source) { rects[source.windowID] = displays[d].rect }
        let onUntiled = Set(members.values.joined().map(\.windowID))
        let windows = tiled.filter { !onUntiled.contains($0.windowID) } + standIns
        return (windows.sorted { $0.windowID < $1.windowID }, rects)
    }
}
