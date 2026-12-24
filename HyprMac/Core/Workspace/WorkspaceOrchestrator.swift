// Coordinates workspace switch / move-window / batch move / next-empty
// workflows on top of `WorkspaceManager` and `TilingEngine`. It sequences the
// moves, owns their refusal rules, and supplies the focus/cursor/border glue.

import Cocoa

/// Coordinator for workspace-level user actions.
///
/// Delegates the data ownership to the services it composes:
/// `WorkspaceManager` still owns workspace-to-screen mapping and home
/// screens; `TilingEngine` still owns BSP trees. The orchestrator
/// sequences switch, move-window-to-workspace, move-window-to-monitor and
/// next-empty flows, applies suppression keys (`activation-switch`,
/// `mouse-focus`, `workspace-transition`) for the duration of each action, and routes focus and
/// cursor-warp results through closure handles back into
/// `WindowManager`.
///
/// Threading: main-thread only.
final class WorkspaceOrchestrator {

    private let workspaceManager: WorkspaceManager
    private let tilingEngine: TilingEngine
    private let accessibility: AccessibilityManager
    private let displayManager: DisplayManager
    private let cursorManager: CursorManager
    private let stateCache: WindowStateCache
    private let focusController: FocusStateController
    private let focusBorder: FocusBorder
    private let dimmingOverlay: DimmingOverlay
    private let suppressions: SuppressionRegistry
    private let revalidation: MinimaRevalidation
    /// Every admission result a move produces goes here, so a refused
    /// arrival is tracked by the recovery like one from any other pass
    /// instead of sitting assigned, visible and in no tree.
    var noteAdmission: (TilingEngine.AdmissionResult) -> Void = { _ in }

    var screenUnderCursor: () -> NSScreen? = { NSScreen.main }
    var currentFocusedWindow: () -> HyprWindow? = { nil }
    var actualFocusedWindow: () -> HyprWindow? = { nil }
    var focusTransferredWindow: (HyprWindow) -> Void = { $0.focusWithoutRaise() }
    // the modal pop-up of a window's app that holds it (WindowManager.modalPopUp)
    var modalHolder: (HyprWindow) -> HyprWindow? = { _ in nil }
    /// a switch put the incoming floaters back, before the retile brings
    /// the tiles back over them
    var didRevealFloaters: (Set<CGWindowID>) -> Void = { _ in }
    /// right before the outgoing windows park: their chrome goes now
    var willParkOutgoing: (Set<CGWindowID>) -> Void = { _ in }
    /// right before a switch focuses (and raises) its pick
    var willFocusSwitchPick: (HyprWindow) -> Void = { _ in }
    var warpToWindow: (HyprWindow) -> Void = { _ in }
    var warpCursor: (CGPoint) -> Void = { _ in }
    /// Settings: leave the cursor alone on a workspace switch.
    var keepsCursorOnSwitch: () -> Bool = { false }
    /// the cursor in CG coordinates
    var cursorLocation: () -> CGPoint? = { CGEvent(source: nil)?.location }
    /// The last switch for a user activation warped the cursor onto one of
    /// the app's windows. A window that app makes key next takes the
    /// cursor while it has not moved (`followNewKeyWindow`, #126). Any
    /// switch starts over.
    private(set) var switchCursorClaim: UserActivationFocus.CursorClaim?
    var transferRejected: ((HyprWindow, String) -> Void)?
    var updateFocusBorder: (HyprWindow) -> Void = { _ in }
    var updatePositionCache: () -> Void = { }
    /// Retile every visible workspace. A switch hands over the walk it
    /// already took, so the reveal does not wait on a second one.
    var tileAllVisibleSpaces: ([HyprWindow]?) -> Void = { _ in }
    /// Fired once a switch has parked the outgoing workspace. A window list
    /// read before that still has those windows on screen.
    var windowsParked: () -> Void = { }
    /// Every window AX can see right now. A seam because the explicit
    /// revalidation attempt needs the destination's tenants, a switch picks
    /// the window to focus from it, and a test has no desktop to read them off.
    var allWindows: () -> [HyprWindow] = { [] }
    var retile: (_ prepare: (() -> Void)?, _ completion: (() -> Void)?) -> Void = { _, _ in }
    /// Fired as soon as the destination workspace and its screen are known,
    /// before any AX read or write. The switch HUD hangs off this so it can
    /// paint while the main thread is still busy hiding and retiling — off
    /// `onDidSwitch` the panel could not reach the screen for most of a
    /// second. Same (workspace, screen) pair `onDidSwitch` will report.
    var onWillSwitch: (_ workspace: Int, _ screen: NSScreen) -> Void = { _, _ in }
    /// Fired once the switch has landed, with the windows moved and focus
    /// settled. State that has to reflect the finished switch lives here.
    var onDidSwitch: (_ workspace: Int, _ screen: NSScreen) -> Void = { _, _ in }
    /// Fired when a switch could not reveal a window because its app did
    /// not answer the walk: a floater with no readable handle, or a tile the
    /// pass held. Fired again when the reveal retry gives up. The poll's
    /// reveal repair restores the floater, and its hold release retiles the
    /// tile, once the app answers.
    var onRevealMissed: () -> Void = { }
    /// Fired with the floaters a reveal retry or the reveal repair restored
    /// after the switch, so they are marked now and not at the next refresh.
    var onFloatersRevealed: (_ windows: [HyprWindow]) -> Void = { _ in }
    /// The windows among `ids` that `pid` lists right now, or nil when its
    /// window list does not answer. A seam for the reveal retry.
    var revealRetryWindows: (_ ids: Set<CGWindowID>, _ pid: pid_t) -> [HyprWindow]?
    /// What the last walk could not read. A seam: a switch retries only the
    /// held tiles whose app did not answer, not ones off on another Space.
    var unreadableWindowIDs: () -> Set<CGWindowID> = { [] }
    /// Runs the next reveal retry after a delay. A seam so a test can step it.
    var scheduleRevealRetry: (_ delay: TimeInterval, _ retry: @escaping () -> Void) -> Void = { delay, retry in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: retry)
    }
    /// Windows a switch could not reveal that the retry is still asking
    /// for: floaters with no handle, and tiles the pass held.
    private var revealRetryPending: Set<CGWindowID> = []
    private var revealRetryAttempt = 0
    /// when the last switch started the retry, to log how long after it a window came back
    private var revealRetryStarted: Date?
    /// When the pending retry is due, to log how late the main thread let it run.
    private var revealRetryDue: Date?
    static let revealRetryInterval: TimeInterval = 0.1
    static let revealRetryAttempts = 15
    /// `switchWorkspace` calls under way; the walk, retile and focus steps
    /// all run inside the call.
    private var switchesInFlight = 0
    /// No switch is writing frames: none is under way, and no window it
    /// could not reveal is still being retried. A brand-new window may be
    /// tiled during the switch's transition hold only then.
    var isSwitchSettled: Bool { switchesInFlight == 0 && revealRetryPending.isEmpty }
    /// Per workspace, the floater that had focus when a switch hid it. Coming
    /// back focuses it again, in front, the way the user left it. A tile
    /// focused at the switch clears the entry and goes in
    /// `departedFocusedTile` instead.
    private(set) var departedFocusedFloater: [Int: CGWindowID] = [:]
    /// Per workspace, the tile that had focus when a switch hid it. Coming
    /// back focuses it again instead of the first tile in the walk. A
    /// floater focused at the switch clears the entry.
    private(set) var departedFocusedTile: [Int: CGWindowID] = [:]
    // the rule that keeps a window floating (Never tile or a float rule),
    // nil when none does. FloatingWindowController.floatRule(for:)
    var floatRule: (HyprWindow) -> FloatingRuleVerdict? = { _ in nil }
    // Hypr+L: a workspace where every window floats
    var isFloatingWorkspace: (Int) -> Bool = { _ in false }
    // the dedicated-workspace move tiles the window on the user's word
    var noteManualTile: (CGWindowID) -> Void = { _ in }
    var isScratchpadWindow: (CGWindowID) -> Bool = { _ in false }
    /// The corner brackets shown while Hypr is held. Set by WindowManager.
    weak var focusBrackets: FocusBrackets?

    init(workspaceManager: WorkspaceManager,
         tilingEngine: TilingEngine,
         accessibility: AccessibilityManager,
         displayManager: DisplayManager,
         cursorManager: CursorManager,
         stateCache: WindowStateCache,
         focusController: FocusStateController,
         focusBorder: FocusBorder,
         dimmingOverlay: DimmingOverlay,
         suppressions: SuppressionRegistry,
         revalidation: MinimaRevalidation) {
        self.revalidation = revalidation
        self.workspaceManager = workspaceManager
        self.tilingEngine = tilingEngine
        self.accessibility = accessibility
        self.displayManager = displayManager
        self.cursorManager = cursorManager
        self.stateCache = stateCache
        self.focusController = focusController
        self.focusBorder = focusBorder
        self.dimmingOverlay = dimmingOverlay
        self.suppressions = suppressions
        self.allWindows = { [weak accessibility] in accessibility?.getAllWindows() ?? [] }
        self.revealRetryWindows = { [weak accessibility] ids, pid in
            accessibility?.revealRetryWindows(ids, ofPID: pid)
        }
        self.unreadableWindowIDs = { [weak accessibility] in accessibility?.unreadableWindowIDs ?? [] }
        self.actualFocusedWindow = { [weak accessibility] in
            accessibility?.getActualFocusedStandardWindow()
        }
        self.warpToWindow = { [weak cursorManager] in cursorManager?.warpToCenter(of: $0) }
        self.warpCursor = { [weak cursorManager] in cursorManager?.warp(to: $0) }
        focusController.onMove = { [weak self] from, to in self?.noteFocusLeft(from, for: to) }
    }

    // MARK: - switch

    /// Move the actual AX-focused standard window to the next empty workspace
    /// owned by its physical display, switch there, and leave it as the sole
    /// tile. Destination geometry and source parking are verified before any
    /// workspace ownership changes.
    func moveToNextEmptyWorkspace() {
        guard let focused = actualFocusedWindow(),
              let cached = stateCache.cachedWindows[focused.windowID],
              cached.ownerPID == focused.ownerPID,
              CFEqual(cached.element, focused.element),
              !stateCache.hiddenWindowIDs.contains(focused.windowID),
              !isScratchpadWindow(focused.windowID),
              let sourceWorkspace = workspaceManager.workspaceFor(focused.windowID),
              !ScratchpadID.isScratchpad(sourceWorkspace),
              workspaceManager.isWorkspaceVisible(sourceWorkspace),
              let initialPhysicalScreen = displayManager.screen(for: focused),
              !workspaceManager.isMonitorDisabled(initialPhysicalScreen),
              focused.frame?.isSubstantiallyVisible(
                on: displayManager.cgRect(for: initialPhysicalScreen), threshold: 0.5) == true,
              let home = workspaceManager.homeScreenForWorkspace(sourceWorkspace),
              workspaceManager.screenID(for: home) == workspaceManager.screenID(for: initialPhysicalScreen),
              !focused.isFullscreen else {
            NSSound.beep()
            return
        }
        // The fresh AX object owns the authoritative element. Preserve the
        // model flags discovery had already assigned to the cached instance.
        focused.isFloating = stateCache.floatingWindowIDs.contains(focused.windowID)

        let sourceIDs = workspaceManager.windowIDs(onWorkspace: sourceWorkspace)
        // A dedicated workspace already containing only the focused window is
        // the desired end state. Repeating this action is therefore a no-op, even if
        // that sole window is currently floating.
        guard sourceIDs.count > 1 else { return }
        // a floating workspace takes it as a floater, so it is the ordinary
        // move and follow, which floats it there at its size
        if let destination = workspaceManager.nextEmptyWorkspace(
            after: sourceWorkspace, on: initialPhysicalScreen, ignoring: stateCache.hiddenWindowIDs),
           isFloatingWorkspace(destination) {
            hyprLog(.notice, .workspace, "moveToNextEmptyWorkspace: ws\(destination) floats every window"
                    + " — moving \(focused.windowID) there as a floater")
            move(focused, toWorkspace: destination, follow: true)
            return
        }
        // a direct ask: no rule refuses it. only a window that can't take a
        // tile is turned away
        if FloatingAdmissionPolicy.reason(rule: nil, isSizeSettable: focused.isResizable) != nil {
            rejectTransfer(focused, message: "This window cannot be tiled")
            return
        }
        // a workspace with nothing on screen is empty, same as the menu bar:
        // closed-but-app-alive, minimized, and Cmd-H'd windows keep their
        // assignment but hold no slot here
        let hidden = { self.stateCache.hiddenWindowIDs }
        let destinationOccupants = { (workspace: Int) in
            self.workspaceManager.windowIDs(onWorkspace: workspace).subtracting(hidden())
        }
        guard let destination = workspaceManager.nextEmptyWorkspace(
            after: sourceWorkspace, on: initialPhysicalScreen, ignoring: hidden()
        ) else {
            rejectTransfer(focused, message: "No empty workspace on this display")
            return
        }

        let known = allWindows().reduce(into: [CGWindowID: HyprWindow]()) { $0[$1.windowID] = $1 }
        var sourceWindows: [HyprWindow] = []
        for id in sourceIDs where !stateCache.hiddenWindowIDs.contains(id) {
            guard let window = id == focused.windowID ? focused : (known[id] ?? stateCache.cachedWindows[id]),
                  window.frame != nil else {
                rejectTransfer(focused, message: "Could not verify workspace windows")
                return
            }
            sourceWindows.append(window)
        }

        let initialScreenID = workspaceManager.screenID(for: initialPhysicalScreen)
        let signature = displayManager.refreshedFingerprint()
        guard let physicalScreen = displayManager.screens.first(where: {
            workspaceManager.screenID(for: $0) == initialScreenID
        }), !workspaceManager.isMonitorDisabled(physicalScreen),
        workspaceManager.homeScreenForWorkspace(sourceWorkspace).map({
            workspaceManager.screenID(for: $0) == initialScreenID
        }) == true,
        workspaceManager.workspaceForScreen(physicalScreen) == sourceWorkspace,
        focused.frame?.isSubstantiallyVisible(
            on: displayManager.cgRect(for: physicalScreen), threshold: 0.5) == true else {
            rejectTransfer(focused, message: "Displays changed before the move")
            return
        }
        let wasFloating = stateCache.floatingWindowIDs.contains(focused.windowID)
        suppressions.suppress(.workspaceTransition, for: SuppressionDelay.transition)
        suppressions.suppress(.activationSwitch, for: SuppressionDelay.activationSwitch)
        suppressions.suppress(.mouseFocus, for: SuppressionDelay.mouseFocus)
        focused.isFloating = false
        let preparedResult = tilingEngine.prepareSoleWindowTransfer(
            focused, sourceWindows: sourceWindows, fromWorkspace: sourceWorkspace,
            toWorkspace: destination, screen: physicalScreen,
            restorationReach: displayManager.cgRect(for: physicalScreen))
        let prepared: TilingEngine.PreparedSoleWindowTransfer
        switch preparedResult {
        case .refusedRestored:
            focused.isFloating = wasFloating
            rejectTransfer(focused, message: "Could not apply the workspace layout")
            return
        case .degraded:
            focused.isFloating = wasFloating
            rejectTransfer(focused, message: "Could not safely restore the window")
            return
        case .prepared(let value):
            prepared = value
        }

        guard signature == displayManager.refreshedFingerprint() else {
            tilingEngine.markWorkspaceGeometryUnverified(
                sourceWorkspace, screen: physicalScreen, windowIDs: sourceIDs)
            focused.isFloating = wasFloating
            rejectTransfer(focused, message: "Displays changed during the move")
            return
        }
        guard destinationOccupants(destination).isEmpty,
              workspaceManager.homeScreenForWorkspace(destination).map({
                  workspaceManager.screenID(for: $0) == workspaceManager.screenID(for: physicalScreen)
              }) == true else {
            if case .degraded = tilingEngine.restorePreparedSoleWindowTransfer(prepared) {
                tilingEngine.markWorkspaceGeometryUnverified(
                    sourceWorkspace, screen: physicalScreen, windowIDs: sourceIDs)
            }
            focused.isFloating = wasFloating
            rejectTransfer(focused, message: "Displays changed during the move")
            return
        }

        let park = workspaceManager.hidePosition()
        let parked = sourceWindows.filter { $0.windowID != focused.windowID }
        if case .degraded = tilingEngine.parkPreparedSourceWindows(
            prepared, excluding: focused.windowID, at: park,
            displayFrames: displayManager.screens.map { displayManager.cgFullRect(for: $0) }) {
            let restoration = tilingEngine.restorePreparedSoleWindowTransfer(
                prepared)
            focused.isFloating = wasFloating
            let message: String
            switch restoration {
            case .restored: message = "Could not hide the current workspace"
            case .degraded:
                tilingEngine.markWorkspaceGeometryUnverified(
                    sourceWorkspace, screen: physicalScreen, windowIDs: sourceIDs)
                message = "Could not safely restore the workspace"
            }
            rejectTransfer(focused, message: message)
            return
        }

        guard signature == displayManager.refreshedFingerprint() else {
            tilingEngine.markWorkspaceGeometryUnverified(
                sourceWorkspace, screen: physicalScreen, windowIDs: sourceIDs)
            focused.isFloating = wasFloating
            rejectTransfer(focused, message: "Displays changed during the move")
            return
        }
        guard workspaceManager.workspaceFor(focused.windowID) == sourceWorkspace,
              workspaceManager.windowIDs(onWorkspace: sourceWorkspace) == sourceIDs,
              destinationOccupants(destination).isEmpty,
              workspaceManager.homeScreenForWorkspace(destination).map({
                  workspaceManager.screenID(for: $0) == initialScreenID
              }) == true,
              tilingEngine.commitPreparedSoleWindowTransfer(prepared) else {
            if case .degraded = tilingEngine.restorePreparedSoleWindowTransfer(prepared) {
                tilingEngine.markWorkspaceGeometryUnverified(
                    sourceWorkspace, screen: physicalScreen, windowIDs: sourceIDs)
            }
            focused.isFloating = wasFloating
            rejectTransfer(focused, message: "The workspace move was superseded")
            return
        }

        revalidation.cancel(focused.windowID, reason: "full workspace move")
        for window in parked where stateCache.floatingWindowIDs.contains(window.windowID) {
            if let original = tilingEngine.capturedFrame(for: window.windowID, in: prepared) {
                workspaceManager.setSavedFloatingFrame(original, for: window.windowID)
            }
        }
        tilingEngine.removeWindowMembershipOnly(focused, fromWorkspace: sourceWorkspace)
        stateCache.floatingWindowIDs.remove(focused.windowID)
        noteManualTile(focused.windowID)
        workspaceManager.clearSavedFloatingFrame(for: focused.windowID)
        if wasFloating, let original = tilingEngine.capturedFrame(for: focused.windowID, in: prepared) {
            stateCache.originalFrames[focused.windowID] = original
        }
        focused.isFloating = false
        workspaceManager.moveWindow(focused.windowID, toWorkspace: destination)
        _ = workspaceManager.switchWorkspace(destination, cursorScreen: physicalScreen)

        // earliest point the switch is certain here — every guard above can
        // still reject the move, and a rejected move must not flash the HUD.
        onWillSwitch(destination, physicalScreen)
        // the parked source windows lose their dim at once, like a switch
        dimmingOverlay.beginInstantSwitch(incoming: [focused.windowID],
                                          outgoing: sourceIDs.subtracting([focused.windowID]))
        focusBorder.beginInstantSwitch(outgoing: sourceIDs.subtracting([focused.windowID]))
        defer { dimmingOverlay.endInstantSwitch(); focusBorder.endInstantSwitch() }
        for window in parked { focusBorder.dropFloatingBorder(for: window.windowID) }
        willParkOutgoing(Set(parked.map(\.windowID)))
        CATransaction.flush()

        focusTransferredWindow(focused)
        warpToWindow(focused)
        focusController.recordFocus(focused.windowID, reason: "moveToNextEmptyWorkspace")
        stateCache.cachedWindows[focused.windowID] = focused
        updatePositionCache()
        updateFocusBorder(focused)
        NotificationCenter.default.post(name: .hyprMacWorkspaceChanged, object: nil)
        onDidSwitch(destination, physicalScreen)
    }

    /// A switch is hiding `hiding`. When the focused window is among them,
    /// remember it for that workspace. Focus on another screen says nothing
    /// about this workspace, so the entries stay.
    private func noteDepartedFocus(hiding: Set<CGWindowID>) {
        let focused = focusController.lastFocusedID
        guard focused != 0, hiding.contains(focused),
              let workspace = workspaceManager.workspaceFor(focused) else { return }
        rememberDepartedFocus(focused, on: workspace)
    }

    /// Focus moved from `from` to `to`. When `to` is on another workspace,
    /// such as one already showing on another screen, remember `from` for
    /// its workspace. Coming back to that workspace, still showing, focuses
    /// it again instead of the first tile.
    func noteFocusLeft(_ from: CGWindowID, for to: CGWindowID) {
        guard from != 0, to != 0, let workspace = workspaceManager.workspaceFor(from),
              !ScratchpadID.isScratchpad(workspace),
              workspaceManager.workspaceFor(to) != workspace else { return }
        rememberDepartedFocus(from, on: workspace)
    }

    /// a floater in `departedFocusedFloater`, a tile in
    /// `departedFocusedTile`, each clearing the other
    private func rememberDepartedFocus(_ id: CGWindowID, on workspace: Int) {
        if stateCache.floatingWindowIDs.contains(id) {
            departedFocusedFloater[workspace] = id
            departedFocusedTile.removeValue(forKey: workspace)
        } else {
            departedFocusedFloater.removeValue(forKey: workspace)
            departedFocusedTile[workspace] = id
        }
    }

    /// The floater and the tile remembered for `number`, each only while it
    /// is among `windows` and still floating or tiled. A floater still
    /// parked with its saved frame is not taken: its reveal was deferred.
    /// Used once.
    private func takeDepartedFocus(_ number: Int, among windows: [HyprWindow])
        -> (floater: HyprWindow?, tile: HyprWindow?) {
        let floater = departedFocusedFloater.removeValue(forKey: number).flatMap { id in
            windows.first { $0.windowID == id && stateCache.floatingWindowIDs.contains(id)
                && workspaceManager.savedFloatingFrame(for: id) == nil }
        }
        let tile = departedFocusedTile.removeValue(forKey: number).flatMap { id in
            windows.first { $0.windowID == id && !stateCache.floatingWindowIDs.contains(id) }
        }
        return (floater, tile)
    }

    private func rejectTransfer(_ window: HyprWindow, message: String) {
        if let transferRejected {
            transferRejected(window, message)
            return
        }
        NSSound.beep()
        if let frame = window.frame {
            focusBorder.flashError(around: frame, windowID: window.windowID,
                                   message: message)
        }
    }

    /// Switch to workspace `number` on its home monitor.
    ///
    /// Two paths:
    /// - Already visible (on this or another screen): focus the best
    ///   window on it and warp the cursor; no hide/show needed.
    /// - Not visible: restore floating frames on the incoming workspace,
    ///   retile, park the displaced workspace's windows, then focus the
    ///   best new window. The displaced windows stay up until the incoming
    ///   ones are placed, so the wallpaper does not show in between (#101).
    ///   A switch to a workspace with nothing to show parks first.
    ///
    /// Suppresses `activation-switch` and `mouse-focus` for the duration
    /// (and a tail) of the switch — `best.focus()` queues asynchronous
    /// notifications that would otherwise re-bounce focus.
    ///
    /// `preferredFrame` is where the caller just put the preferred window,
    /// for the warp when AX has not caught up with that write yet.
    ///
    /// `activatedPID` is the app whose user activation (Cmd-Tab, a Dock
    /// click, a link) asked for the switch. When that app made another
    /// window key while the switch ran, the switch leaves it key (#126).
    func switchWorkspace(_ number: Int, preferredWindowID: CGWindowID? = nil,
                         preferredFrame: CGRect? = nil, activatedPID: pid_t? = nil) {
        // no displays at all: nowhere to switch to
        guard let currentScreen = screenUnderCursor() else {
            hyprLog(.notice, .workspace, "switch to \(number) skipped: no screens")
            return
        }
        // hold polls off for the duration of the transition. Tahoe AX
        // writes lag, so a poll mid-transition reads stale frames and
        // drift detection can falsely reassign windows. tagged as the
        // switch's own: once the switch returns, a brand-new window may be
        // admitted under it (`isSwitchSettled`)
        suppressions.suppress(.workspaceTransition, for: SuppressionDelay.transition,
                              source: .workspaceSwitch)
        // a switch for a user activation sets a new claim when it warps
        switchCursorClaim = nil
        suppressions.suppress(.activationSwitch, for: SuppressionDelay.activationSwitch)
        suppressions.suppress(.mouseFocus, for: SuppressionDelay.mouseFocus)
        switchesInFlight += 1
        defer { switchesInFlight -= 1 }

        // announce the switch before the AX sweep below. homeScreenForWorkspace
        // is a pure function of the workspace and the live screen layout, so
        // the destination screen is already settled here, and it is the same
        // screen every onDidSwitch below reports: the home screen when there
        // is one, the cursor's screen otherwise (bad workspace number, or no
        // enabled screens at all).
        //
        // this fires on the already-visible path too. pressing Hypr+3 while 3
        // is up is a no-op for windows but still flashes the HUD — the flash is the answer to
        // "which workspace am I on".
        onWillSwitch(number, workspaceManager.homeScreenForWorkspace(number) ?? currentScreen)

        let switchStart = Date()
        let allWindows = self.allWindows()
        let walkMS = Self.ms(since: switchStart)
        let result = workspaceManager.switchWorkspace(number, cursorScreen: currentScreen)
        // floaters are back on screen; the tiles come back with the retile below
        if !result.alreadyVisible { didRevealFloaters(result.toShow) }
        // focusing another tile would raise it over the maximized one and end it
        let maximizedHere = tilingEngine.maximizedWindowID(onWorkspace: number)

        // focus and raise the pick, unless the switch is for a user
        // activation and its app has a key window already: the pick, which
        // macOS made key, or another window it made key meanwhile, such as
        // a pop-up it opened as it came forward. either way nothing is
        // written, so the app's choice stands and a pop-up stays in front
        // (#126). one discovery has not admitted yet gets the record and
        // border when it is (new-pop-up, new-window)
        func land(on pick: HyprWindow, reason: String) {
            // a window its app's modal dialog holds: macOS fronts the dialog
            let best = modalHolder(pick) ?? pick
            var decision = UserActivationFocus.SwitchKey.focusPick
            if let pid = activatedPID {
                let readStart = Date()
                let key = accessibility.focusedWindowID(ofPID: pid)
                let listed = key.flatMap { id in WindowStacking.onScreen()?.first { $0.windowID == id } }
                decision = UserActivationFocus.switchKey(
                    pick: pick.windowID, best: best.windowID, keyWindowID: key,
                    workspaceOf: workspaceManager.workspaceFor,
                    isWorkspaceVisible: workspaceManager.isWorkspaceVisible,
                    isOnScreen: { _ in listed?.isVisible ?? false })
                let seen = listed.map { "listed, alpha \($0.alpha)" } ?? "not listed on screen"
                hyprLog(.notice, .focus, "switch: ws\(number) for the activation of pid=\(pid): its key window "
                        + "\(key.map(String.init) ?? "nil") (\(seen), ws \(key.flatMap(workspaceManager.workspaceFor).map(String.init) ?? "none"), "
                        + "read in \(Self.ms(since: readStart))ms) — pick \(best.windowID): \(decision)")
            }
            var keptWindow: HyprWindow?
            switch decision {
            case .focusPick:
                willFocusSwitchPick(best)
                best.focus()
            case .pickAlreadyKey:
                break
            case .keep(let kept):
                keptWindow = allWindows.first { $0.windowID == kept } ?? stateCache.cachedWindows[kept]
                if keptWindow == nil {
                    hyprLog(.notice, .focus, "switch: ws\(number) kept key window \(kept) not admitted yet")
                }
            }
            // the cursor goes where focus lands: a kept window, else the
            // pick. a kept window not admitted yet takes it on admission
            let plan = UserActivationFocus.switchWarp(decision, best: best.windowID,
                                                      preferredWindowID: preferredWindowID,
                                                      keptAdmitted: keptWindow.map { workspaceManager.workspaceFor($0.windowID) != nil } ?? false,
                                                      keepsCursor: keepsCursorOnSwitch())
            let onto = plan.windowID.flatMap { id in [best, keptWindow].compactMap { $0 }.first { $0.windowID == id } } ?? best
            let target = onto.windowID
            // the placed frame is the caller's window's, never a kept one's
            let point = warp(plan, onto: onto,
                             placedFrame: target == preferredWindowID ? preferredFrame : nil,
                             workspace: number, screen: result.screen, cursorScreen: currentScreen)
            if let pid = activatedPID {
                switchCursorClaim = point.map { .init(pid: pid, windowID: target, point: $0) }
                hyprLog(.notice, .focus, "switch: ws\(number) cursor for the activation of pid=\(pid): \(plan)"
                        + (point.map { " at (\(Int($0.x)),\(Int($0.y))), a window it makes key next takes it" } ?? ", no warp onto a window"))
            }
            let recorded = keptWindow ?? best
            focusController.recordFocus(recorded.windowID, reason: keptWindow == nil ? reason : "\(reason)-kept-key")
            updateFocusBorder(recorded)
        }

        if result.alreadyVisible {
            // workspace is showing on result.screen — just focus it
            let visibleWindows = allWindows.filter { result.toShow.contains($0.windowID) }
            // the window that already has focus here keeps it: pressing the
            // key for the workspace you are on doesn't move focus to the
            // first tile
            let focusedHere = visibleWindows.first { $0.windowID == focusController.lastFocusedID }
            // focus is on another screen: the window it left this workspace
            // from, the way a return to a hidden workspace picks it
            let departed = focusedHere == nil ? takeDepartedFocus(number, among: visibleWindows) : (floater: nil, tile: nil)
            if let pick = visibleWindows.first(where: { $0.windowID == preferredWindowID })
                ?? departed.floater
                ?? visibleWindows.first(where: { $0.windowID == maximizedHere })
                ?? focusedHere
                ?? departed.tile
                ?? visibleWindows.first(where: { !stateCache.floatingWindowIDs.contains($0.windowID) })
                ?? visibleWindows.first {
                land(on: pick, reason: "switchWorkspace-already-visible")
            } else {
                warpToEmptyScreen(result.screen, cursorScreen: currentScreen)
                focusBorder.hide(); dimmingOverlay.hideAll()
            }
            NotificationCenter.default.post(name: .hyprMacWorkspaceChanged, object: nil)
            onDidSwitch(number, result.screen)
            return
        }

        noteDepartedFocus(hiding: result.toHide)
        // the Hypr-held brackets and the focus border on an outgoing window
        // go now, with no fade. the retile and park below hold the main
        // thread, so they would sit on the old frame over the incoming
        // windows until the switch's focus draws them on the new pick
        var droppedChrome = false
        if let brackets = focusBrackets, let tracked = brackets.trackedWindowID,
           result.toHide.contains(tracked) {
            brackets.hide(fade: false)
            droppedChrome = true
        }
        if let tracked = focusBorder.trackedWindowID, result.toHide.contains(tracked) {
            focusBorder.hide(fade: false)
            droppedChrome = true
        }
        if droppedChrome { CATransaction.flush() }

        // the outgoing dim goes at once, so it never fades over the incoming
        // windows; theirs fades in once the switch's focus lands
        dimmingOverlay.beginInstantSwitch(incoming: result.toShow, outgoing: result.toHide)
        // the outgoing floaters' outlines go with them, also at once
        focusBorder.beginInstantSwitch(outgoing: result.toHide)
        defer { dimmingOverlay.endInstantSwitch(); focusBorder.endInstantSwitch() }

        // a park is one position write that lands at once. the reveal moves,
        // resizes and verifies each window in turn, so parking first showed
        // the bare wallpaper for the whole reveal. the outgoing windows stay
        // up as the backdrop until the incoming ones are placed. a workspace
        // with nothing to show (empty, or only hidden windows) has nothing to
        // wait for
        let revealFirst = !result.toShow.subtracting(stateCache.hiddenWindowIDs).isEmpty
        var parkStart = Date(), parkEnd = parkStart
        // the handles come from the walk, or the cache for a window whose app
        // missed it. taken now: the retile rebuilds the cache with visible
        // windows only, and a floater left on screen would be parked later
        // by the park repair without its frame saved
        let outgoing = result.toHide.compactMap { wid in
            allWindows.first(where: { $0.windowID == wid }) ?? stateCache.cachedWindows[wid]
        }
        func parkOutgoing() {
            // the outgoing chrome (outlines, stand-ins) goes in the same
            // frame as the windows: off screen before the parks land, and
            // flushed, since the main thread stays busy (focus, warp, the
            // refresh) until the switch ends and nothing would draw it away
            for w in outgoing { focusBorder.dropFloatingBorder(for: w.windowID) }
            willParkOutgoing(result.toHide)
            CATransaction.flush()
            parkStart = Date()
            for w in outgoing {
                if stateCache.floatingWindowIDs.contains(w.windowID) { workspaceManager.saveFloatingFrame(w) }
                workspaceManager.hideInCorner(w, on: result.screen)
                // a switch to an empty workspace refreshes no outlines
                focusBorder.dropFloatingBorder(for: w.windowID)
            }
            parkEnd = Date()
            // a window list read before this still has them on screen
            windowsParked()
        }
        if !revealFirst { parkOutgoing() }

        var unrevealed: [CGWindowID] = []
        for wid in result.toShow where stateCache.floatingWindowIDs.contains(wid) {
            if let w = allWindows.first(where: { $0.windowID == wid }) ?? stateCache.cachedWindows[wid] {
                workspaceManager.restoreFloatingFrame(w)
            } else if workspaceManager.savedFloatingFrame(for: wid) != nil, !isGhost(wid) {
                // its app failed the walk (busy, AX timeout) and the cache
                // holds only visible windows, so there is no handle to move
                // it out of the hide corner with
                unrevealed.append(wid)
            }
        }
        if !unrevealed.isEmpty {
            hyprLog(.notice, .lifecycle, "switch: \(unrevealed.count) floater(s) to reveal not readable: \(unrevealed.sorted()), retrying their app, repair poll requested")
            onRevealMissed()
            retryReveal(unrevealed)
        }

        // the pass captures live frames, and every write above dropped the
        // cached frame it changed, so the switch's walk is valid input
        let tileStart = Date()
        tileAllVisibleSpaces(allWindows)
        let tileEnd = Date()
        let tileMS = Self.ms(since: tileStart)
        if revealFirst { parkOutgoing() }

        // a tile whose app did not answer the walk kept its leaf and got no
        // frame: still in the hide corner on the workspace now showing
        let heldTiles = tilingEngine.heldMembers(onWorkspace: number)
            .intersection(unreadableWindowIDs())
            .subtracting(stateCache.floatingWindowIDs)
            .subtracting(stateCache.hiddenWindowIDs)
        if !heldTiles.isEmpty {
            hyprLog(.notice, .lifecycle, "switch: \(heldTiles.count) tile(s) held on ws\(number), their app did not answer: \(heldTiles.sorted()), retrying their app, repair poll requested")
            onRevealMissed()
            retryReveal(heldTiles.sorted())
        }

        // focus best tiled window on the new workspace; if none, fall back to
        // any floating window before giving up. only warp+hide if truly empty.
        let newWorkspaceWindows = allWindows.filter { result.toShow.contains($0.windowID) }
        let preferred = newWorkspaceWindows.first { $0.windowID == preferredWindowID }
        // the floater or tile focused when this workspace was left, still
        // here. a reveal that kept a floater's saved frame (its app could not
        // say whether it is in full screen) left it parked, so it is skipped
        let departed = takeDepartedFocus(number, among: newWorkspaceWindows)
        let maximized = newWorkspaceWindows.first { $0.windowID == maximizedHere }
        let tiled = newWorkspaceWindows.first { !stateCache.floatingWindowIDs.contains($0.windowID) }
        if let pick = preferred ?? departed.floater ?? maximized ?? departed.tile ?? tiled ?? newWorkspaceWindows.first {
            land(on: pick, reason: "switchWorkspace-after-show")
        } else {
            warpToEmptyScreen(result.screen, cursorScreen: currentScreen)
            // the outgoing windows are parked: their dim goes at once
            focusBorder.hide(); dimmingOverlay.hideImmediately()
        }

        NotificationCenter.default.post(name: .hyprMacWorkspaceChanged, object: nil)
        onDidSwitch(number, result.screen)
        // a slow switch holds the main thread, and with it a reveal retry
        // it scheduled; say where the time went
        let totalMS = Self.ms(since: switchStart)
        // the phases as spans from the switch's start. a park that ends
        // before the retile does leaves the screen bare in between
        let at = { (date: Date) in Self.ms(between: switchStart, and: date) }
        let phases = "park \(result.toHide.count) \(at(parkStart))-\(at(parkEnd))ms, "
            + "retile \(at(tileStart))-\(at(tileEnd))ms"
        if totalMS > Self.slowSwitchMS {
            hyprLog(.notice, .lifecycle, "switch: ws\(number) took \(totalMS)ms (walk \(walkMS)ms, retile \(tileMS)ms, focus and rest \(totalMS - walkMS - tileMS)ms; \(phases))")
        } else {
            hyprLog(.debug, .lifecycle, "switch: ws\(number) took \(totalMS)ms (walk \(walkMS)ms, retile \(tileMS)ms, focus and rest \(totalMS - walkMS - tileMS)ms; \(phases))")
        }
    }

    static let slowSwitchMS = 250

    /// Closed while its app keeps running. It keeps its workspace (and a
    /// floater parked when it closed keeps its saved frame), but its app
    /// will never list it again, so a reveal retry would only spin.
    private func isGhost(_ id: CGWindowID) -> Bool {
        stateCache.hiddenWindowIDs.contains(id) && !stateCache.reservedHiddenWindowIDs.contains(id)
    }

    /// Ask the apps of windows a switch could not reveal for just those
    /// windows, every 100 ms for a bounded number of tries, and reveal each
    /// as soon as its app answers. A busy app (a browser handling "back to
    /// tab" from picture in picture, Messages activating from the Dock)
    /// frees up well before the next poll can run: that one waits out the
    /// transition suppression and the walk's stall backoff. A floater gets
    /// its saved frame back. A held tile gets its frame from the engine: a
    /// retile from a fresh walk that reads it. The repair poll stays the
    /// safety net.
    func retryReveal(_ ids: [CGWindowID]) {
        let starting = revealRetryPending.isEmpty
        revealRetryPending.formUnion(ids)
        revealRetryAttempt = 0
        revealRetryStarted = Date()
        // the walk that failed just now; asking again at once would only
        // spend the switch's time on the same busy app
        if starting { scheduleNextRevealRetry() }
    }

    private func scheduleNextRevealRetry() {
        revealRetryDue = Date().addingTimeInterval(Self.revealRetryInterval)
        scheduleRevealRetry(Self.revealRetryInterval) { [weak self] in self?.attemptReveal() }
    }

    private var msSinceRetryStarted: Int { revealRetryStarted.map(Self.ms(since:)) ?? 0 }

    private static func ms(since start: Date) -> Int {
        ms(between: start, and: Date())
    }

    private static func ms(between start: Date, and end: Date) -> Int {
        Int((end.timeIntervalSince(start) * 1000).rounded())
    }

    private func attemptReveal() {
        // a window revealed meanwhile, moved, closed or hidden again by
        // another switch is no longer the retry's. a tile a poll retiled is
        // no longer held
        revealRetryPending = revealRetryPending.filter { id in
            guard let ws = workspaceManager.workspaceFor(id), workspaceManager.isWorkspaceVisible(ws) else { return false }
            if stateCache.floatingWindowIDs.contains(id) {
                return workspaceManager.savedFloatingFrame(for: id) != nil
            }
            return !stateCache.hiddenWindowIDs.contains(id)
                && tilingEngine.heldMembers(onWorkspace: ws).contains(id)
        }
        guard !revealRetryPending.isEmpty else { return }
        revealRetryAttempt += 1
        // how late this attempt runs says whether something else held the
        // main thread after the switch; the read and restore times say
        // whether the app's own replies did
        let late = revealRetryDue.map(Self.ms(since:)) ?? 0
        let byApp = Dictionary(grouping: revealRetryPending) { stateCache.windowOwners[$0] }
        var revealed: [HyprWindow] = []
        defer { if !revealed.isEmpty { onFloatersRevealed(revealed) } }
        // held tiles whose app listed them, per app's list read time
        var listedTiles: [CGWindowID: Int] = [:]
        for (pid, ids) in byApp {
            guard let pid else { continue }
            let readStart = Date()
            guard let windows = revealRetryWindows(Set(ids), pid) else {
                hyprLog(.notice, .lifecycle, "reveal retry: attempt \(revealRetryAttempt) ran \(late)ms late, pid \(pid) list read failed in \(Self.ms(since: readStart))ms for \(ids.sorted())")
                continue
            }
            let readMS = Self.ms(since: readStart)
            for w in windows where !stateCache.floatingWindowIDs.contains(w.windowID) {
                listedTiles[w.windowID] = readMS
            }
            for w in windows where stateCache.floatingWindowIDs.contains(w.windowID) {
                // no title in the line: it is one more read of a window whose
                // app was busy a moment ago, at the process-wide 1 s timeout
                let restoreStart = Date()
                workspaceManager.restoreFloatingFrame(w)
                revealed.append(w)
                revealRetryPending.remove(w.windowID)
                hyprLog(.notice, .lifecycle, "reveal retry: \(w.windowID) readable on attempt \(revealRetryAttempt), restored its saved frame"
                        + " (ran \(late)ms late, list read \(readMS)ms, restore \(Self.ms(since: restoreStart))ms)")
            }
        }
        if !listedTiles.isEmpty { revealHeldTiles(listedTiles, late: late) }
        guard !revealRetryPending.isEmpty else { return }
        guard revealRetryAttempt < Self.revealRetryAttempts else {
            hyprLog(.notice, .lifecycle, "reveal retry: \(revealRetryPending.sorted()) still not readable after \(revealRetryAttempt) attempts"
                    + " (\(msSinceRetryStarted)ms after the switch), left to the repair poll, poll requested")
            revealRetryPending.removeAll()
            onRevealMissed()
            return
        }
        scheduleNextRevealRetry()
    }

    /// Held tiles whose app listed them again get their frames from the
    /// engine. The walk asks that app (its answer ended the stall backoff),
    /// and a tile the walk reads is no longer held: its record is released
    /// and the retile writes it, from the same walk. A tile the walk still
    /// cannot read stays pending; its app may be busy again.
    private func revealHeldTiles(_ listed: [CGWindowID: Int], late: Int) {
        let walkStart = Date()
        let walk = allWindows()
        let walkMS = Self.ms(since: walkStart)
        let read = Set(walk.map(\.windowID))
        let back = Set(listed.keys).intersection(read)
        for id in Set(listed.keys).subtracting(back).sorted() {
            hyprLog(.notice, .lifecycle, "reveal retry: tile \(id) listed on attempt \(revealRetryAttempt) but the walk did not read it"
                    + " (ran \(late)ms late, list read \(listed[id] ?? 0)ms, walk \(walkMS)ms), asking again")
        }
        guard !back.isEmpty else { return }
        _ = tilingEngine.releaseHeldWindows(readable: read)
        let tileStart = Date()
        tileAllVisibleSpaces(walk)
        let tileEnd = Date()
        let tileMS = Self.ms(since: tileStart)
        revealRetryPending.subtract(back)
        for id in back.sorted() {
            hyprLog(.notice, .lifecycle, "reveal retry: tile \(id) readable on attempt \(revealRetryAttempt), retiled \(msSinceRetryStarted)ms after the switch"
                    + " (ran \(late)ms late, list read \(listed[id] ?? 0)ms, walk \(walkMS)ms, retile \(tileMS)ms)")
        }
    }

    /// Reveal self-repair, the inverse of the park repair: a floater on a
    /// visible workspace that still holds its saved frame was never revealed,
    /// because its app did not answer the switch's walk and nothing else
    /// moves a floater out of the hide corner. Restores it from a later
    /// walk. A floater that reads on-screen is left alone, so a stale saved
    /// frame cannot yank a window the user has since moved.
    func repairUnrevealedFloaters(_ allWindows: [HyprWindow]) {
        var revealed: [HyprWindow] = []
        defer { if !revealed.isEmpty { onFloatersRevealed(revealed) } }
        for w in allWindows where stateCache.floatingWindowIDs.contains(w.windowID) {
            guard let ws = workspaceManager.workspaceFor(w.windowID),
                  !ScratchpadID.isScratchpad(ws),
                  workspaceManager.isWorkspaceVisible(ws),
                  workspaceManager.savedFloatingFrame(for: w.windowID) != nil
            else { continue }
            if let frame = w.frame, displayManager.screens.contains(where: { screen in
                frame.isSubstantiallyVisible(on: displayManager.cgRect(for: screen))
            }) { continue }
            hyprLog(.notice, .lifecycle, "reveal repair: '\(w.title ?? "?")' (\(w.windowID)) on visible ws\(ws) still parked, restoring its saved frame")
            workspaceManager.restoreFloatingFrame(w)
            revealed.append(w)
        }
    }

    /// The window a caller asked the switch to focus (a move that follows
    /// its window, a pick in the overview) is warped to where it is going.
    /// Any other pick keeps the plain warp to its live center.
    ///
    /// With the keep-cursor setting on, a plain pick leaves the cursor where
    /// it is, unless the workspace is on another display. A picked window
    /// still gets the cursor: that is a move following its window, or a pick
    /// in the overview, not a plain switch. `UserActivationFocus.switchWarp`
    /// decides which; `window` is the one the plan names.
    ///
    /// Returns where the cursor went when it went onto the window.
    private func warp(_ plan: UserActivationFocus.SwitchWarp, onto window: HyprWindow,
                      placedFrame: CGRect?, workspace: Int, screen: NSScreen,
                      cursorScreen: NSScreen) -> CGPoint? {
        switch plan {
        case .follow:
            let point = followPoint(for: window, workspace: workspace, screen: screen,
                                    placedFrame: placedFrame)
            warpCursor(point)
            return point
        case .center:
            guard let center = window.onScreenCenter else { return nil }
            warpCursor(center)
            return center
        case .screenOnly:
            warpToScreenCenterIfElsewhere(screen, cursorScreen: cursorScreen)
            return nil
        }
    }

    /// A window the activated app made key after its switch warped the
    /// cursor (a late pop-up, a new window, a kept window admitted only
    /// now) takes the cursor while the user has not moved it
    /// (`UserActivationFocus.newKeyCursor`). `frame` is its tile's slot,
    /// else its on-screen frame. The app's first such window spends the
    /// switch's claim.
    func followNewKeyWindow(_ window: HyprWindow, frame: CGRect?, reason: String) {
        guard let claim = switchCursorClaim else { return }
        let cursor = cursorLocation()
        let decision = UserActivationFocus.newKeyCursor(claim: claim, windowID: window.windowID,
                                                        pid: window.ownerPID, cursor: cursor, frame: frame)
        if claim.pid == window.ownerPID { switchCursorClaim = nil }
        let at = cursor.map { "(\(Int($0.x)),\(Int($0.y)))" } ?? "nil"
        switch decision {
        case .warp(let point):
            warpCursor(point)
            hyprLog(.notice, .focus, "\(reason) \(window.windowID) of pid=\(window.ownerPID): cursor \(at) → "
                    + "(\(Int(point.x)),\(Int(point.y))), off \(claim.windowID) where the switch put it")
        case .leave(let why):
            hyprLog(.notice, .focus, "\(reason) \(window.windowID) of pid=\(window.ownerPID): cursor stays at \(at): \(why)")
        }
    }

    /// Another app came forward: a window the earlier activation's app
    /// opens from now on is not part of that activation.
    func noteAppActivated(pid: pid_t) {
        guard let claim = switchCursorClaim, claim.pid != pid else { return }
        switchCursorClaim = nil
        hyprLog(.notice, .focus, "switch cursor claim for pid=\(claim.pid) dropped: pid=\(pid) activated")
    }

    /// An empty workspace has no window to go to.
    private func warpToEmptyScreen(_ screen: NSScreen, cursorScreen: NSScreen) {
        if keepsCursorOnSwitch() {
            warpToScreenCenterIfElsewhere(screen, cursorScreen: cursorScreen)
        } else {
            let rect = displayManager.cgRect(for: screen)
            warpCursor(CGPoint(x: rect.midX, y: rect.midY))
        }
    }

    /// Focus moved to a display with no window on it (Focus Monitor). It
    /// becomes the active display the way a switch to an empty workspace
    /// makes it so: the cursor goes there and the focus marks go, the
    /// Hypr-held brackets included.
    func landOnEmptyScreen(_ screen: NSScreen) {
        warpToEmptyScreen(screen, cursorScreen: screenUnderCursor() ?? screen)
        focusBrackets?.hide()
        focusBorder.hide(); dimmingOverlay.hideAll()
    }

    private func warpToScreenCenterIfElsewhere(_ screen: NSScreen, cursorScreen: NSScreen) {
        guard workspaceManager.screenID(for: screen) != workspaceManager.screenID(for: cursorScreen) else { return }
        let rect = displayManager.cgRect(for: screen)
        warpCursor(CGPoint(x: rect.midX, y: rect.midY))
    }

    // MARK: - move focused window to workspace

    /// Move the focused window to workspace `number`.
    ///
    /// Capacity is checked before any mutation. `admissionOutlook` answers
    /// for visible and hidden destinations alike: it fits, only learned
    /// bounds refuse it, or the refusal is one no attempt can change. A
    /// hidden destination then also gets the raw tile-count vs.
    /// dwindle-depth check. Rejections beep and flash a red border;
    /// successful moves retile the surrounding tiles and post a
    /// workspace-changed notification. A refusal that only learned bounds
    /// produced buys one revalidation — run here for a visible destination,
    /// left as a marker for the reveal when the destination is hidden.
    ///
    /// Special-cases windows on disabled monitors: they unfloat into
    /// the target as tiled windows on success.
    ///
    /// `follow` also switches to the destination with the window focused.
    /// A visible destination already gets that from the ordinary focus and
    /// warp. A hidden one skips the park and the source retile: the switch
    /// hides the source (same monitor) or retiles it (other monitor) in its
    /// one pass, and focuses the moved window. A refused move never switches.
    func moveToWorkspace(_ number: Int, follow: Bool = false) {
        // a hand-edited keybind can name any number. 0 is the scratchpad's
        // internal id and nothing past 10 exists, so neither is a destination.
        guard Constants.workspaceRange.contains(number) else {
            hyprLog(.notice, .workspace, "moveToWorkspace(\(number)): no such workspace — ignored")
            NSSound.beep()
            return
        }
        guard let focused = currentFocusedWindow() else { return }
        move(focused, toWorkspace: number, follow: follow)
    }

    /// `moveToWorkspace` for a window already picked: a caller that resolved
    /// it once moves that one, not whatever the focus resolver says now.
    private func move(_ focused: HyprWindow, toWorkspace number: Int, follow: Bool) {
        // hold polls off for the duration of the transition. Tahoe AX
        // writes lag, so a poll mid-transition reads the moved window
        // at its OLD pre-hide tile rect and drift detection
        // erroneously reassigns it back to its source workspace.
        suppressions.suppress(.workspaceTransition, for: SuppressionDelay.transition)
        tilingEngine.primeMinimumSizes([focused])
        guard let screen = displayManager.screen(for: focused) ?? displayManager.screens.first else { return }

        // window on a disabled monitor — send it to the target workspace as a tiled window
        let onDisabledMonitor = workspaceManager.isMonitorDisabled(screen)

        let currentWorkspace = onDisabledMonitor ? nil : Optional(workspaceManager.workspaceForScreen(screen))

        if let cw = currentWorkspace, number == cw {
            hyprLog(.debug, .workspace, "window already on workspace \(number)")
            return
        }

        let isFloating = stateCache.floatingWindowIDs.contains(focused.windowID)

        hyprLog(.notice, .workspace, "moveToWorkspace(\(number)): '\(focused.title ?? "?")' (\(focused.windowID)) floating=\(isFloating) follow=\(follow) currentWs=\(currentWorkspace.map(String.init) ?? "nil") srcScreen=\(screen.localizedName)")

        // when coming from disabled monitor, unfloat so it enters tiling on
        // target. a quick look preview, or an app in Never tile, stays
        // floating wherever it goes. so does a window a float rule covers.
        let isNeverTile = floatRule(focused) != nil
        // a floating workspace takes every window as a floater, kept at its size
        let destinationFloats = isFloatingWorkspace(number)
        let willTile = ((onDisabledMonitor && !isNeverTile) || !isFloating) && !focused.isQuickLookPanel
            && !destinationFloats

        // target screen is the workspace's static home — same answer
        // whether the workspace is currently visible or hidden.
        let targetScreen = workspaceManager.homeScreenForWorkspace(number) ?? screen
        let targetVisible = workspaceManager.screenForWorkspace(number) != nil

        // the user asking again replaces whatever the last ask left pending
        revalidation.cancel(focused.windowID, reason: "moved again")

        // check capacity on target workspace before moving a tiled window.
        var decision = MinimaRevalidation.Decision.admit
        if willTile {
            let outlook = tilingEngine.admissionOutlook(focused, onWorkspace: number, screen: targetScreen)
            decision = MinimaRevalidation.decide(outlook, destinationVisible: targetVisible)
            if decision == .refuse {
                hyprLog(.notice, .workspace, "workspace \(number) can't fit \(focused.windowID)"
                        + " on \(targetScreen.localizedName) — rejected move")
                NSSound.beep()
                if let frame = focused.frame {
                    focusBorder.flashError(around: frame, windowID: focused.windowID,
                                           message: "Won't fit on workspace \(number)")
                }
                return
            }

            if workspaceManager.screenForWorkspace(number) == nil {
                // count occupancy the way admission does: a closed-but-alive
                // ghost holds no slot, a minimized or Cmd-H'd window still does
                let excluded = ActionDispatcher.admissionExclusions(
                    floatingWindowIDs: stateCache.floatingWindowIDs,
                    hiddenWindowIDs: stateCache.hiddenWindowIDs,
                    reservedHiddenWindowIDs: stateCache.reservedHiddenWindowIDs)
                let tiledCount = workspaceManager.windowIDs(onWorkspace: number)
                    .subtracting(excluded).count
                let maxDepth = tilingEngine.maxDepth(for: targetScreen)
                let maxWindows = RetileAllPlanner.workspaceCapacity(maxDepth: maxDepth)
                if tiledCount >= maxWindows {
                    hyprLog(.notice, .workspace, "workspace \(number) full: incoming=\(focused.windowID)"
                            + " tiled=\(tiledCount) max=\(maxWindows) axis=count source=structural"
                            + " — rejected move")
                    NSSound.beep()
                    if let frame = focused.frame {
                        focusBorder.flashError(around: frame, windowID: focused.windowID,
                                               message: UserConfig.workspaceDisplayName(
                                                number, names: UserConfig.shared.workspaceNames) + " is full")
                    }
                    return
                }
            }
        }

        // the destination refused on learned bounds alone. a visible one gets
        // its one attempt right here, and nothing about the source changes
        // until the screen has accepted the layout; a hidden one keeps a
        // marker and is settled on its reveal.
        switch decision {
        case .revalidateHere:
            guard revalidateVisibleDestination(focused, workspace: number, screen: targetScreen,
                                               from: screen) else {
                hyprLog(.notice, .workspace, "moveToWorkspace(\(number)): revalidation refused"
                        + " incoming=\(focused.windowID) — \(focused.windowID) stays on"
                        + " ws\(currentWorkspace.map(String.init) ?? "none")")
                NSSound.beep()
                if let frame = focused.frame {
                    focusBorder.flashError(around: frame, windowID: focused.windowID,
                                           message: "Won't fit on workspace \(number)")
                }
                return
            }
        case .parkForReveal:
            revalidation.park(focused.windowID, toWorkspace: number, screen: targetScreen,
                              sourceWorkspace: currentWorkspace, sourceScreen: screen)
        case .admit, .refuse:
            break
        }

        // a tile bound for a floating workspace floats from here on. the
        // source tree still lets go of it below, as for any tile
        if destinationFloats && !isFloating {
            stateCache.setFloating(true, window: focused)
            hyprLog(.notice, .workspace, "moveToWorkspace(\(number)): ws\(number) floats every window — '\(focused.title ?? "?")' (\(focused.windowID)) floats")
        }

        // unfloat if coming from disabled monitor
        if onDisabledMonitor && isFloating && willTile {
            stateCache.setFloating(false, window: focused)
            hyprLog(.debug, .workspace, "unfloating '\(focused.title ?? "?")' from disabled monitor → workspace \(number)")
        }

        if follow && !targetVisible {
            // no park and no source retile: either would show on screen for
            // a moment before the switch below undoes it
            if !isFloating, let cw = currentWorkspace {
                tilingEngine.removeWindowMembershipOnly(focused, fromWorkspace: cw)
            }
            workspaceManager.moveWindow(focused.windowID, toWorkspace: number)
            let carried = willTile ? nil : carryFloaterToScreen(focused, targetScreen)
            hyprLog(.notice, .workspace, "moveToWorkspace(\(number)): following '\(focused.title ?? "?")' (\(focused.windowID)) to \(targetScreen.localizedName) tiled=\(willTile)")
            switchWorkspace(number, preferredWindowID: focused.windowID, preferredFrame: carried)
            return
        }

        // where a carried floater was put, for the follow's warp
        var carriedFrame: CGRect?

        // retile so the remaining windows fill the gap
        retile({ [self] in
            // remove from current workspace's tiling tree. membership only:
            // the one retile after this block lays the source out once the
            // window has left. a retile here grew the neighbour under the
            // window while it was still there, and then every remaining
            // tile was written a second time
            if !isFloating, let cw = currentWorkspace {
                tilingEngine.removeWindowMembershipOnly(focused, fromWorkspace: cw)
            }

            // reassign globally
            workspaceManager.moveWindow(focused.windowID, toWorkspace: number)

            if targetVisible {
                // target workspace is on screen — no park. tiled windows
                // get their frame from the retile that follows; floaters
                // are carried to the target screen directly. parking here
                // used to strand floaters in the hide corner: nothing
                // restores a floating frame until the next workspace
                // switch, and the switch's hide pass would re-save the
                // park position as the "real" frame.
                hyprLog(.notice, .workspace, "moveToWorkspace(\(number)): target visible — placing '\(focused.title ?? "?")' (\(focused.windowID)) on \(targetScreen.localizedName) tiled=\(willTile)")
                if !willTile {
                    carriedFrame = carryFloaterToScreen(focused, targetScreen)
                }
            } else {
                // target hidden — park at the global hide corner until the
                // workspace is shown.
                if !isFloating && destinationFloats && !onDisabledMonitor {
                    // a tile the floating workspace takes as a floater shows
                    // on that workspace's display when it is revealed
                    saveArrivingFloaterFrame(focused, from: screen, to: targetScreen)
                } else if isFloating && !onDisabledMonitor {
                    workspaceManager.saveFloatingFrame(focused)
                } else if isFloating && (isNeverTile || destinationFloats), let frame = focused.frame {
                    // still floating off a disabled monitor: save a frame on
                    // the target's display for the reveal to restore
                    workspaceManager.setSavedFloatingFrame(
                        Self.carriedFloaterFrame(frame, from: displayManager.cgRect(for: screen),
                                                 to: displayManager.cgRect(for: targetScreen)),
                        for: focused.windowID)
                }
                hyprLog(.notice, .workspace, "moveToWorkspace(\(number)): parking '\(focused.title ?? "?")' (\(focused.windowID)) homeScreen=\(targetScreen.localizedName) at \(workspaceManager.hidePosition())")
                workspaceManager.hideInCorner(focused, on: targetScreen)
            }
        }, { [self] in
            if targetVisible {
                // destination is on screen — focus follows the window,
                // matching switchWorkspace's focus+warp behavior. the warp
                // aims at the destination: the live frame still reads the
                // source screen while the first layout attempt is failing,
                // and ensureFocus picks from the screen under the cursor.
                focused.focusWithoutRaise()
                warpCursor(followPoint(for: focused, workspace: number, screen: targetScreen,
                                       placedFrame: carriedFrame))
                focusController.recordFocus(focused.windowID, reason: "moveToWorkspace-follow")
                updateFocusBorder(focused)
            } else {
                // window vanished into a hidden workspace — re-anchor focus
                // on whatever remains on the source workspace instead of
                // leaving the border tracking a parked window.
                refocusAfterMove(on: screen, excluding: focused.windowID)
            }
            NotificationCenter.default.post(name: .hyprMacWorkspaceChanged, object: nil)
        })
    }

    /// The one bypassed attempt for a destination that is on screen.
    ///
    /// The window is laid out into the destination alongside its tenants
    /// before anything about the source is touched, so a refusal costs the
    /// user nothing: the rollback puts every incumbent back and the window
    /// back on `sourceScreen`, it keeps its place in the source tree and its
    /// floating flag, and the caller shows the ordinary rejection.
    ///
    /// `sourceScreen` is not decoration. A visible destination is always
    /// another screen, so the window is standing on `sourceScreen` when the
    /// attempt captures it. Without the reach the rollback leaves a newcomer
    /// from outside the restoration rect where the candidate put it — on a
    /// screen it is not assigned to, which the next poll reads as drift and
    /// acts on. The engine is told to reach both screens.
    ///
    /// - Returns: whether the screen accepted a layout holding `window`.
    private func revalidateVisibleDestination(_ window: HyprWindow, workspace: Int,
                                              screen: NSScreen, from sourceScreen: NSScreen) -> Bool {
        let all = allWindows()
        stateCache.stampFloating(all)
        let assigned = workspaceManager.windowIDs(onWorkspace: workspace)
        var windows = all.filter {
            assigned.contains($0.windowID) && $0.windowID != window.windowID && !$0.isFloating
        }
        // the live element if AX still knows it, so the attempt writes to the
        // same window the retile will
        let incoming = all.first { $0.windowID == window.windowID } ?? window
        let wasFloating = incoming.isFloating
        // the move is what makes it tiled; the flag goes back if this fails
        incoming.isFloating = false
        windows.append(incoming)

        let result = tilingEngine.revalidateAdmission(
            windows, incoming: [window.windowID], onWorkspace: workspace, screen: screen,
            restorationReach: displayManager.cgRect(for: sourceScreen))
        guard result.publishedIDs.contains(window.windowID) else {
            incoming.isFloating = wasFloating
            return false
        }
        return true
    }

    /// Place a floating window onto `screen`, preserving its size and its
    /// relative position. No-op when the floater is already substantially
    /// visible on the target screen.
    ///
    /// - Returns: the frame the floater now has, nil when it has none to read.
    @discardableResult
    private func carryFloaterToScreen(_ window: HyprWindow, _ screen: NSScreen) -> CGRect? {
        guard let frame = window.frame else { return nil }
        let targetRect = displayManager.cgRect(for: screen)
        if frame.isSubstantiallyVisible(on: targetRect, threshold: 0.5) { return frame }

        let sourceScreen = displayManager.screen(for: window) ?? screen
        let carried = window.placeFloating(
            Self.carriedFloaterFrame(frame, from: displayManager.cgRect(for: sourceScreen), to: targetRect),
            reason: "carry to another screen", on: screen, from: frame, displayManager: displayManager)
        return carried
    }

    /// Park a tile that a hidden floating workspace takes as a floater: its
    /// frame now, carried onto the workspace's display, is what the reveal
    /// puts back. A floater's own saved frame is left as it always was.
    private func saveArrivingFloaterFrame(_ window: HyprWindow, from source: NSScreen, to target: NSScreen) {
        workspaceManager.saveFloatingFrame(window)
        guard let saved = workspaceManager.savedFloatingFrame(for: window.windowID) else { return }
        workspaceManager.setSavedFloatingFrame(
            Self.carriedFloaterFrame(saved, from: displayManager.cgRect(for: source),
                                     to: displayManager.cgRect(for: target)),
            for: window.windowID)
    }

    /// Where a floater at `frame` lands when carried from the screen at
    /// `sourceRect` to the one at `targetRect`: the same size, capped to the
    /// target, at the same relative position, clamped inside it. Unchanged
    /// when the frame is already mostly on the target.
    static func carriedFloaterFrame(_ frame: CGRect, from sourceRect: CGRect, to targetRect: CGRect) -> CGRect {
        if frame.isSubstantiallyVisible(on: targetRect, threshold: 0.5) { return frame }
        let relX = sourceRect.width > 0 ? (frame.midX - sourceRect.minX) / sourceRect.width : 0.5
        let relY = sourceRect.height > 0 ? (frame.midY - sourceRect.minY) / sourceRect.height : 0.5
        let size = CGSize(width: min(frame.width, targetRect.width),
                          height: min(frame.height, targetRect.height))
        var origin = CGPoint(x: targetRect.minX + relX * targetRect.width - size.width / 2,
                             y: targetRect.minY + relY * targetRect.height - size.height / 2)
        origin.x = max(targetRect.minX, min(origin.x, targetRect.maxX - size.width))
        origin.y = max(targetRect.minY, min(origin.y, targetRect.maxY - size.height))
        return CGRect(origin: origin, size: size)
    }

    /// Seat a floater on the workspace its app is pinned to. Membership is
    /// the caller's. The frame is worked out from what is known, never read
    /// back after a write (AX reads lag writes on Tahoe): a parked floater
    /// starts from its saved frame, anything else from its live one. That
    /// frame is carried onto the workspace's display, then either placed
    /// there or, when the workspace is hidden, saved for the reveal while
    /// the window parks.
    func placePinnedFloater(_ window: HyprWindow, onWorkspace workspace: Int, fromWorkspace source: Int?) {
        guard let home = workspaceManager.homeScreenForWorkspace(workspace) else { return }
        let id = window.windowID
        let parked = source.map { !workspaceManager.isWorkspaceVisible($0) } ?? false
        let start = parked ? workspaceManager.savedFloatingFrame(for: id) : window.frame
        let targetVisible = workspaceManager.isWorkspaceVisible(workspace)
        hyprLog(.notice, .workspace, "window rule: floater '\(window.title ?? "?")' (\(id)) → ws\(workspace)"
                + " visible=\(targetVisible) parked=\(parked)")
        guard let start else {
            // nothing known to carry: park it, and the reveal leaves it where it is
            if !targetVisible { workspaceManager.hideInCorner(window, on: home) }
            return
        }
        let sourceRect = displayManager.screen(at: CGPoint(x: start.midX, y: start.midY))
            .map(displayManager.cgRect(for:)) ?? displayManager.cgRect(for: home)
        let carried = Self.carriedFloaterFrame(start, from: sourceRect, to: displayManager.cgRect(for: home))
        if targetVisible {
            workspaceManager.clearSavedFloatingFrame(for: id)
            window.placeFloating(carried, reason: "window rule", on: home, from: start,
                                 displayManager: displayManager)
        } else {
            workspaceManager.setSavedFloatingFrame(carried, for: id)
            workspaceManager.hideInCorner(window, on: home)
        }
    }

    /// Where the cursor goes when focus follows `window` to `workspace` on
    /// `screen`: the middle of its slot in that tree, else of the frame a
    /// floater was just placed at, else of its live frame, taking the first
    /// that lies on `screen`. Falls back to the middle of the screen, so the
    /// cursor always lands on the destination even when the first layout
    /// attempt failed and the window is still standing on the source.
    private func followPoint(for window: HyprWindow, workspace: Int, screen: NSScreen,
                             placedFrame: CGRect? = nil) -> CGPoint {
        let rect = displayManager.cgRect(for: screen)
        // asked in order, so the live frame's AX read only runs when the
        // slot and the placed frame both miss
        let candidates: [(String, () -> CGRect?)] = [
            ("slot", { self.tilingEngine.intendedRect(for: window.windowID, onWorkspace: workspace, screen: screen) }),
            ("placed frame", { placedFrame }),
            ("live frame", { window.frame }),
        ]
        let (point, source) = Self.followPoint(in: rect, candidates: candidates)
        hyprLog(.notice, .workspace, "follow warp: \(window.windowID) → ws\(workspace)"
                + " \(screen.localizedName) at (\(Int(point.x)),\(Int(point.y))) from \(source)")
        return point
    }

    /// The middle of the first candidate frame whose middle lies in `rect`,
    /// else the middle of `rect`. A candidate is read only when every one
    /// before it missed.
    static func followPoint(in rect: CGRect,
                            candidates: [(String, () -> CGRect?)]) -> (CGPoint, String) {
        for (name, read) in candidates {
            guard let frame = read() else { continue }
            let mid = CGPoint(x: frame.midX, y: frame.midY)
            if rect.contains(mid) { return (mid, name) }
        }
        return (CGPoint(x: rect.midX, y: rect.midY), "screen middle")
    }

    /// Focus the best remaining window on `screen`'s active workspace
    /// after `movedID` left it (`refocusPick`); hides the chrome when the
    /// workspace emptied out.
    private func refocusAfterMove(on screen: NSScreen, excluding movedID: CGWindowID) {
        guard !workspaceManager.isMonitorDisabled(screen) else { return }
        let ws = workspaceManager.workspaceForScreen(screen)
        let remaining = workspaceManager.windowIDs(onWorkspace: ws)
            .subtracting(stateCache.hiddenWindowIDs)
            .subtracting([movedID])
            .filter { stateCache.cachedWindows[$0] != nil }
        let pick = Self.refocusPick(among: remaining, floating: stateCache.floatingWindowIDs,
                                    recent: focusController.recentIDs)
        guard let wid = pick, let w = stateCache.cachedWindows[wid] else {
            focusBorder.hide(); dimmingOverlay.hideAll()
            return
        }
        w.focusWithoutRaise()
        focusController.recordFocus(wid, reason: "moveToWorkspace-refocus")
        updateFocusBorder(w)
    }

    /// The window that takes focus when the focused one is sent away: the
    /// tile focused last before it, or the lowest id when none of the tiles
    /// had focus yet. Floaters count only when no tile is left, by the same
    /// rule. The lowest id alone was the oldest window, so sending two
    /// windows away in a row moved one the user had not touched.
    static func refocusPick(among ids: Set<CGWindowID>, floating: Set<CGWindowID>,
                            recent: [CGWindowID]) -> CGWindowID? {
        let tiled = ids.subtracting(floating)
        return DirectionalGeometry.entryWindow(among: tiled.isEmpty ? ids : tiled, recent: recent,
                                               frontToBack: nil)
    }

    // MARK: - batch move (layout restore)

    /// What `moveWindows` did with each window it was asked to move. A
    /// window already on its destination appears in neither map.
    struct BatchMoveResult {
        enum Refusal: Equatable {
            /// the window stands on a disabled monitor; those are left alone
            case sourceMonitorDisabled
            /// the destination has no enabled home monitor
            case destinationMonitorDisabled
            /// workspace 0 belongs to the scratchpad; a batch never touches it
            case scratchpad
            /// the destination would end the batch over its tile count
            case full(tiled: Int, capacity: Int)
            /// the destination's projected tree has no slot for the arrivals
            case wontFit
            /// the destination is on screen and refused the verified layout
            case sizingRefused
        }

        /// window → the workspace it now belongs to
        var moved: [CGWindowID: Int] = [:]
        var refused: [CGWindowID: Refusal] = [:]

        var isComplete: Bool { refused.isEmpty }
    }

    private struct PlannedMove {
        let window: HyprWindow
        let source: Int?
        let destination: Int
        let tiled: Bool
        /// a tile bound for a floating workspace: it leaves its tree and floats
        /// where it stands. a parked one is floated by the pass that shows
        /// it (`floatStrays`), which brings it out of the hide corner
        let floatsOnArrival: Bool
        let sourceScreen: NSScreen
        let targetScreen: NSScreen
        let targetVisible: Bool
        var id: CGWindowID { window.windowID }
    }

    /// Batch form of `moveToWorkspace` for layout restore.
    ///
    /// Every destination is judged on the membership it will have once the
    /// whole batch lands — occupants, minus the windows leaving it, plus
    /// the ones arriving — so two full workspaces can trade windows.
    /// Occupancy counts the way admission does (a closed-but-alive ghost
    /// holds no slot, a minimized or Cmd-H'd window still does), and the
    /// fit uses the same outlook `moveToWorkspace` does: a refusal no
    /// attempt can change refuses, a visible destination refused on
    /// learned bounds alone gets its one attempt, a hidden one keeps a
    /// marker.
    ///
    /// Refusal is per destination: a workspace takes all of its arrivals
    /// or none. Which arrival to drop from an over-full workspace would be
    /// an arbitrary pick, and one stuck workspace should not hold back
    /// unrelated ones. A refused group keeps its windows where they are,
    /// which can overfill a workspace they were due to leave, so the check
    /// runs until nothing new is refused.
    ///
    /// Visible destinations are laid out and verified before any
    /// assignment changes. A refusal there refuses that group and the rest
    /// is settled again; a destination already laid out for a plan that
    /// has since shrunk is laid out again for what is left. Nothing is
    /// reassigned until every visible destination has accepted, so no
    /// window ends up half-moved or in two trees.
    ///
    /// Floaters never enter a tree and never count toward capacity; they
    /// move unless their own window is off limits. Windows on disabled
    /// monitors stay put. One suppression window, one final retile, no
    /// per-window focus, warp, beep, or flash.
    @discardableResult
    func moveWindows(_ moves: [(window: HyprWindow, workspace: Int)]) -> BatchMoveResult {
        var result = BatchMoveResult()
        guard !moves.isEmpty else { return result }
        suppressions.suppress(.workspaceTransition, for: SuppressionDelay.transition)
        suppressions.suppress(.activationSwitch, for: SuppressionDelay.activationSwitch)
        suppressions.suppress(.mouseFocus, for: SuppressionDelay.mouseFocus)
        tilingEngine.primeMinimumSizes(moves.map(\.window))

        var plans: [PlannedMove] = []
        var seen: Set<CGWindowID> = []
        for (window, number) in moves where seen.insert(window.windowID).inserted {
            let id = window.windowID
            let source = workspaceManager.workspaceFor(id)
            if source == number { continue }
            if ScratchpadID.isScratchpad(number) || (source.map(ScratchpadID.isScratchpad) ?? false)
                || isScratchpadWindow(id) {
                result.refused[id] = .scratchpad
                continue
            }
            // a parked window stands on no screen, which is not a disabled one
            let physical = displayManager.screen(for: window)
            if let physical, workspaceManager.isMonitorDisabled(physical) {
                result.refused[id] = .sourceMonitorDisabled
                continue
            }
            guard let targetScreen = workspaceManager.homeScreenForWorkspace(number),
                  !workspaceManager.isMonitorDisabled(targetScreen) else {
                result.refused[id] = .destinationMonitorDisabled
                continue
            }
            let wasTiled = !stateCache.floatingWindowIDs.contains(id)
            let floatsOnArrival = wasTiled && isFloatingWorkspace(number)
            plans.append(PlannedMove(
                window: window, source: source, destination: number,
                tiled: wasTiled && !floatsOnArrival, floatsOnArrival: floatsOnArrival,
                sourceScreen: physical ?? source.flatMap(workspaceManager.homeScreenForWorkspace) ?? targetScreen,
                targetScreen: targetScreen,
                targetVisible: workspaceManager.screenForWorkspace(number) != nil))
        }

        // the windows a retile would lay out, plus the batch's own
        var known: [CGWindowID: HyprWindow] = [:]
        let all = allWindows()
        stateCache.stampFloating(all)
        for window in all { known[window.windowID] = window }
        for plan in plans { known[plan.id] = plan.window }

        var refusedGroups: [Int: BatchMoveResult.Refusal] = [:]
        // visible destinations this batch has republished, with what they now hold
        var laidOut: [Int: (screen: NSScreen, ids: Set<CGWindowID>)] = [:]
        // arrivals some layout pulled onto a visible screen
        var attempted: Set<CGWindowID> = []
        var accepted: [PlannedMove] = []
        var outlooks: [Int: TilingEngine.AdmissionOutlook] = [:]
        while true {
            (accepted, outlooks) = settleBatch(plans, refusing: &refusedGroups, known: known)
            guard let failed = layOutVisibleDestinations(accepted, outlooks: outlooks, known: known,
                                                         laidOut: &laidOut, attempted: &attempted) else { break }
            refusedGroups[failed] = .sizingRefused
        }

        for plan in accepted {
            revalidation.cancel(plan.id, reason: "moved again")
            if plan.tiled || plan.floatsOnArrival, let source = plan.source {
                // membership only: the one retile below lays the source out
                tilingEngine.removeWindowMembershipOnly(plan.window, fromWorkspace: source)
            }
            let floatsHere = plan.floatsOnArrival && plan.source.map(workspaceManager.isWorkspaceVisible) == true
            if floatsHere {
                stateCache.setFloating(true, window: plan.window)
                hyprLog(.notice, .workspace, "moveWindows: ws\(plan.destination) floats every window — \(plan.id) floats")
            }
            let floater = !plan.tiled && (!plan.floatsOnArrival || floatsHere)
            workspaceManager.moveWindow(plan.id, toWorkspace: plan.destination)
            if plan.targetVisible {
                // tiled arrivals already hold their verified slot
                if floater { carryFloaterToScreen(plan.window, plan.targetScreen) }
            } else {
                if floatsHere {
                    saveArrivingFloaterFrame(plan.window, from: plan.sourceScreen, to: plan.targetScreen)
                } else if floater {
                    workspaceManager.saveFloatingFrame(plan.window)
                }
                workspaceManager.hideInCorner(plan.window, on: plan.targetScreen)
                if plan.tiled, case .revalidatable = outlooks[plan.destination] {
                    revalidation.park(plan.id, toWorkspace: plan.destination, screen: plan.targetScreen,
                                      sourceWorkspace: plan.source, sourceScreen: plan.sourceScreen)
                }
            }
            hyprLog(.debug, .workspace, "moveWindows: \(plan.id) ws\(plan.source.map(String.init) ?? "none") → ws\(plan.destination)")
            result.moved[plan.id] = plan.destination
        }

        for plan in plans where result.moved[plan.id] == nil {
            guard let reason = refusedGroups[plan.destination] else { continue }
            result.refused[plan.id] = reason
            // a refused layout's rollback may not have put it back in the corner
            if attempted.contains(plan.id), let source = plan.source,
               !workspaceManager.isWorkspaceVisible(source) {
                workspaceManager.hideInCorner(plan.window, on: plan.sourceScreen)
            }
        }
        for (id, reason) in result.refused.sorted(by: { $0.key < $1.key }) {
            hyprLog(.notice, .workspace, "moveWindows: \(id) skipped: \(reason)")
        }

        if !result.moved.isEmpty || !laidOut.isEmpty {
            tileAllVisibleSpaces(nil)
        }
        if !result.moved.isEmpty {
            NotificationCenter.default.post(name: .hyprMacWorkspaceChanged, object: nil)
        }
        return result
    }

    /// Refuse destination groups until every remaining destination fits
    /// its projected membership. Returns the moves still standing and the
    /// outlook of each destination they tile into.
    private func settleBatch(_ plans: [PlannedMove],
                             refusing refused: inout [Int: BatchMoveResult.Refusal],
                             known: [CGWindowID: HyprWindow])
        -> ([PlannedMove], [Int: TilingEngine.AdmissionOutlook]) {
        while true {
            let accepted = plans.filter { !$0.tiled || refused[$0.destination] == nil }
            var outlooks: [Int: TilingEngine.AdmissionOutlook] = [:]
            var changed = false
            for workspace in Set(accepted.filter(\.tiled).map(\.destination)).sorted() {
                let screen = accepted.first { $0.destination == workspace }!.targetScreen
                let ids = projectedTiledIDs(workspace, accepted)
                let capacity = RetileAllPlanner.workspaceCapacity(maxDepth: tilingEngine.maxDepth(for: screen))
                if ids.count > capacity {
                    refused[workspace] = .full(tiled: ids.count, capacity: capacity)
                    changed = true
                    continue
                }
                let arriving = Set(accepted.filter { $0.tiled && $0.destination == workspace }.map(\.id))
                let outlook = tilingEngine.projectedAdmissionOutlook(
                    ids.sorted().compactMap { known[$0] }, incoming: arriving,
                    onWorkspace: workspace, screen: screen)
                if case .refused = outlook {
                    refused[workspace] = .wontFit
                    changed = true
                    continue
                }
                outlooks[workspace] = outlook
            }
            if !changed { return (accepted, outlooks) }
        }
    }

    /// What `workspace` tiles once `accepted` lands, counted the way
    /// admission counts: a closed-but-alive ghost holds no slot, a
    /// minimized or Cmd-H'd window still does.
    private func projectedTiledIDs(_ workspace: Int, _ accepted: [PlannedMove]) -> Set<CGWindowID> {
        let excluded = ActionDispatcher.admissionExclusions(
            floatingWindowIDs: stateCache.floatingWindowIDs,
            hiddenWindowIDs: stateCache.hiddenWindowIDs,
            reservedHiddenWindowIDs: stateCache.reservedHiddenWindowIDs)
        let leaving = Set(accepted.filter { $0.source == workspace }.map(\.id))
        let arriving = Set(accepted.filter { $0.tiled && $0.destination == workspace }.map(\.id))
        return workspaceManager.windowIDs(onWorkspace: workspace)
            .subtracting(excluded).subtracting(leaving).union(arriving)
    }

    /// Lay every visible destination out for its projected membership
    /// before any assignment changes. Also lays out again any destination
    /// an earlier round republished whose plan has since changed, which is
    /// how a refused group's arrivals leave a screen they were tried on.
    ///
    /// - Returns: the first destination that refused its arrivals, or nil
    ///   when every one accepted.
    private func layOutVisibleDestinations(_ accepted: [PlannedMove],
                                           outlooks: [Int: TilingEngine.AdmissionOutlook],
                                           known: [CGWindowID: HyprWindow],
                                           laidOut: inout [Int: (screen: NSScreen, ids: Set<CGWindowID>)],
                                           attempted: inout Set<CGWindowID>) -> Int? {
        var screens: [Int: NSScreen] = laidOut.mapValues(\.screen)
        for plan in accepted where plan.tiled && plan.targetVisible {
            screens[plan.destination] = plan.targetScreen
        }
        for (workspace, screen) in screens.sorted(by: { $0.key < $1.key }) {
            let ids = projectedTiledIDs(workspace, accepted)
            if laidOut[workspace]?.ids == ids { continue }
            let arrivals = accepted.filter { $0.tiled && $0.destination == workspace }
            let arriving = Set(arrivals.map(\.id))
            let windows = ids.sorted().compactMap { known[$0] }
            // the rollback has to reach back to wherever the arrivals stand
            let reach = arrivals.map { displayManager.cgRect(for: $0.sourceScreen) }.reduce(nil) {
                (union: CGRect?, rect: CGRect) in union.map { $0.union(rect) } ?? rect
            }
            attempted.formUnion(arriving)
            let layout: TilingEngine.AdmissionResult
            if case .revalidatable = outlooks[workspace] {
                layout = tilingEngine.revalidateAdmission(windows, incoming: arriving, onWorkspace: workspace,
                                                          screen: screen, restorationReach: reach)
            } else {
                layout = tilingEngine.tileWindows(windows, onWorkspace: workspace, screen: screen,
                                                  alsoRestoringWithin: reach)
            }
            noteAdmission(layout)
            if layout.published && arriving.isSubset(of: layout.publishedIDs) {
                laidOut[workspace] = (screen, ids)
                continue
            }
            if arriving.isEmpty {
                // putting a destination back refused. an earlier round's
                // arrival would stay in this tree while it stays assigned
                // elsewhere, so drop it by membership; the final retile
                // lays out what is left
                hyprLog(.notice, .workspace, "moveWindows: ws\(workspace) relayout refused"
                        + " \(layout.failure.map { "\($0)" } ?? "")")
                let strays = tilingEngine.existingTree(forWorkspace: workspace, screen: screen)?
                    .allWindows.filter { !ids.contains($0.windowID) } ?? []
                for window in strays {
                    tilingEngine.removeWindowMembershipOnly(window, fromWorkspace: workspace)
                }
                laidOut[workspace] = (screen, ids)
                continue
            }
            hyprLog(.notice, .workspace, "moveWindows: ws\(workspace) refused its arrivals"
                    + " [\(arriving.sorted().map(String.init).joined(separator: ", "))]"
                    + " \(layout.failure.map { "\($0)" } ?? "no slot")")
            // the refused candidate may have been published in part, or a
            // parked arrival left where the candidate put it while the rest
            // were rolled back. record what was tried so the next round lays
            // the destination out again without these arrivals
            laidOut[workspace] = (screen, ids)
            return workspace
        }
        return nil
    }

    // MARK: - move window to adjacent monitor

    /// Index into `frames` of the screen nearest to `source` in `direction`,
    /// or `nil` when no screen lies that way.
    ///
    /// Frames are `NSScreen.frame` values, so y grows upward: "up" is a
    /// screen whose bottom edge sits at or above the source's top edge. A
    /// screen counts only when it lies wholly past the source's edge, with
    /// a point of slack for arrangement rounding. Nearest along the axis
    /// wins; a tie (two monitors side by side above a wide one, say) goes to
    /// the screen sharing the most extent with the source on the cross
    /// axis, then to the lower origin so the answer is stable.
    static func nearestScreenIndex(from source: CGRect, direction: Direction,
                                   among frames: [CGRect]) -> Int? {
        let slack: CGFloat = 1
        func lies(_ frame: CGRect) -> Bool {
            switch direction {
            case .left:  return frame.maxX <= source.minX + slack
            case .right: return frame.minX >= source.maxX - slack
            case .up:    return frame.minY >= source.maxY - slack
            case .down:  return frame.maxY <= source.minY + slack
            }
        }
        func distance(_ frame: CGRect) -> CGFloat {
            switch direction {
            case .left:  return source.minX - frame.maxX
            case .right: return frame.minX - source.maxX
            case .up:    return frame.minY - source.maxY
            case .down:  return source.minY - frame.maxY
            }
        }
        func overlap(_ frame: CGRect) -> CGFloat {
            switch direction {
            case .left, .right:
                return max(0, min(frame.maxY, source.maxY) - max(frame.minY, source.minY))
            case .up, .down:
                return max(0, min(frame.maxX, source.maxX) - max(frame.minX, source.minX))
            }
        }
        return frames.indices
            .filter { lies(frames[$0]) }
            .min { lhs, rhs in
                let l = frames[lhs], r = frames[rhs]
                if distance(l) != distance(r) { return distance(l) < distance(r) }
                if overlap(l) != overlap(r) { return overlap(l) > overlap(r) }
                if l.origin.x != r.origin.x { return l.origin.x < r.origin.x }
                return l.origin.y < r.origin.y
            }
    }

    /// Where "no monitor" points, in the words the flash message uses.
    static func monitorDirectionLabel(_ direction: Direction) -> String {
        switch direction {
        case .left:  return "to the left"
        case .right: return "to the right"
        case .up:    return "above"
        case .down:  return "below"
        }
    }

    /// Move the focused window to the visible workspace of the nearest
    /// enabled monitor in `direction`. All four directions are honoured:
    /// left and right for side-by-side arrangements, up and down for
    /// stacked ones. Beeps and flashes when nothing lies that way.
    /// Delegates to `moveToWorkspace` so capacity checks, floater
    /// handling, and focus follow all behave identically to `Hypr+Shift+N`.
    func moveWindowToMonitor(_ direction: Direction) {
        guard let focused = currentFocusedWindow(),
              let screen = displayManager.screen(for: focused) ?? displayManager.screens.first else {
            NSSound.beep()
            return
        }

        let enabled = displayManager.screens.filter { !workspaceManager.isMonitorDisabled($0) }
        guard let index = Self.nearestScreenIndex(
            from: screen.frame, direction: direction, among: enabled.map(\.frame)) else {
            hyprLog(.debug, .workspace, "moveWindowToMonitor(\(direction.rawValue)): no monitor in that direction")
            NSSound.beep()
            if let frame = focused.frame {
                focusBorder.flashError(around: frame, windowID: focused.windowID,
                                       message: "No monitor \(Self.monitorDirectionLabel(direction))")
            }
            return
        }

        moveToWorkspace(workspaceManager.workspaceForScreen(enabled[index]))
    }
}
