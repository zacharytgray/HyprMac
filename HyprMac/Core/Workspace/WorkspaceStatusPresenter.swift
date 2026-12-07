// Read-only views of workspace state: the menu bar, the overview, the status
// export and the state dump. Nothing here changes a window or an assignment.

import Cocoa

final class WorkspaceStatusPresenter {
    private let config: UserConfig
    private let accessibility: AccessibilityManager
    private let displayManager: DisplayManager
    private let workspaceManager: WorkspaceManager
    private let tilingEngine: TilingEngine
    private let stateCache: WindowStateCache
    private let scratchpad: ScratchpadController
    private let focusController: FocusStateController
    var maximizedFloaterIDs: () -> Set<CGWindowID> = { [] }
    /// The compact badge and state.json treat this as focused until focus
    /// moves or the pointer leaves its monitor; an empty workspace switch
    /// records no focus. Main thread.
    var lastSwitchedWorkspace: Int?

    init(config: UserConfig,
         accessibility: AccessibilityManager,
         displayManager: DisplayManager,
         workspaceManager: WorkspaceManager,
         tilingEngine: TilingEngine,
         stateCache: WindowStateCache,
         scratchpad: ScratchpadController,
         focusController: FocusStateController) {
        self.config = config
        self.accessibility = accessibility
        self.displayManager = displayManager
        self.workspaceManager = workspaceManager
        self.tilingEngine = tilingEngine
        self.stateCache = stateCache
        self.scratchpad = scratchpad
        self.focusController = focusController
    }

    /// Regular workspaces that hold at least one live, non-hidden window.
    /// Hidden windows (minimized or closed apps still running) are excluded
    /// so the menu bar grid does not show ghost occupancy.
    func occupiedWorkspaces() -> Set<Int> {
        var result = Set<Int>()
        for ws in Constants.workspaceRange {
            // exclude hidden windows (minimized/closed but app still running)
            let live = workspaceManager.windowIDs(onWorkspace: ws).subtracting(stateCache.hiddenWindowIDs)
            if !live.isEmpty {
                result.insert(ws)
            }
        }
        return result
    }

    /// Workspace currently visible on each enabled screen, in screen order.
    /// Disabled monitors are omitted entirely.
    func activeWorkspaces() -> [Int] {
        displayManager.screens
            .filter { !workspaceManager.isMonitorDisabled($0) }
            .map { workspaceManager.workspaceForScreen($0) }
    }

    /// Workspaces with a window filling the display, tiled or floating.
    private func workspacesWithMaximizedWindow() -> Set<Int> {
        let floaters = maximizedFloaterIDs().subtracting(stateCache.hiddenWindowIDs)
        return tilingEngine.maximizedWorkspaces
            .union(floaters.compactMap { workspaceManager.workspaceFor($0) })
    }

    /// Publish the workspace numbers and monitor snapshots for the menu.
    func updateMenuBarState() {
        let active = Set(activeWorkspaces())
        let maximized = workspacesWithMaximizedWindow()
        let isFullscreen = !active.isDisjoint(with: maximized)
        let occupied = occupiedWorkspaces()
        let numbersText = MenuBarPresentation.workspaceNumbers(active: active, occupied: occupied)
        let numberEntries = MenuBarPresentation.workspaceNumberEntries(active: active, occupied: occupied)
        let enabledScreens = workspaceManager.enabledScreensLeftToRight()
        let monitors = enabledScreens.enumerated().map {
            index, screen in
                let anchored = workspaceManager.workspacesAnchoredTo(screen)
                let current = workspaceManager.workspaceForScreen(screen)
                return MenuBarMonitorSnapshot(
                    id: index,
                    name: screen.localizedName,
                    currentWorkspace: current,
                    isPortrait: screen.frame.height > screen.frame.width,
                    workspaces: anchored.map { workspace in
                        MenuBarWorkspaceBadge(
                            id: workspace,
                            isActive: active.contains(workspace),
                            isOccupied: occupied.contains(workspace))
                    })
            }
        let visible = monitors.map(\.currentWorkspace)
        let focusedIndex = focusedScreenIndex(enabledScreens, visible: visible)
        let compactWorkspace = focusedIndex.map { visible[$0] }.map { workspace in
            MenuBarCompactWorkspace(
                id: workspace,
                isMaximized: maximized.contains(workspace))
        }
        let scratchpadHasWindows = !scratchpad.members(of: .main).isEmpty
        // the menu bar box means main only
        let scratchpadVisible = scratchpad.activeID == .main

        // focus changes call this in bursts; an unchanged value must not redraw the label
        DispatchQueue.main.async {
            let state = MenuBarState.shared
            if state.numbersText != numbersText { state.numbersText = numbersText }
            if state.numberEntries != numberEntries { state.numberEntries = numberEntries }
            if state.isFullscreen != isFullscreen { state.isFullscreen = isFullscreen }
            if state.monitors != monitors { state.monitors = monitors }
            if state.compactWorkspace != compactWorkspace { state.compactWorkspace = compactWorkspace }
            if state.scratchpadHasWindows != scratchpadHasWindows { state.scratchpadHasWindows = scratchpadHasWindows }
            if state.scratchpadVisible != scratchpadVisible { state.scratchpadVisible = scratchpadVisible }
            if !state.hasData { state.hasData = true }
        }
    }

    /// The enabled screen that has focus, by the compact badge's rule: the
    /// one just switched on, else the focused window's, else the cursor's.
    /// The trackpad swipe opens the overview here. nil only with no enabled screen.
    func focusedScreen() -> NSScreen? {
        let screens = workspaceManager.enabledScreensLeftToRight()
        let visible = screens.map { workspaceManager.workspaceForScreen($0) }
        return focusedScreenIndex(screens, visible: visible).map { screens[$0] }
    }

    private func focusedScreenIndex(_ screens: [NSScreen], visible: [Int]) -> Int? {
        let cursorID = displayManager.screenUnderCursor().map(workspaceManager.screenID(for:))
        return StatusSnapshot.focusedScreenIndex(
            visibleWorkspaces: visible,
            assigned: workspaceManager.regularWorkspaceWindowIDs(),
            hidden: stateCache.hiddenWindowIDs,
            focusedWindowID: focusController.lastFocusedID,
            cursorScreenIndex: screens.firstIndex { workspaceManager.screenID(for: $0) == cursorID },
            switchedTo: lastSwitchedWorkspace)
    }

    /// Read-only. `windows` is a snapshot the caller already walked, so a
    /// refresh from a poll or a retile doesn't walk AX a second time.
    /// The overview's cards in the order it shows them, without building
    /// them: every workspace with a home display. A trackpad flick walks it.
    func workspaceOverviewRing() -> [Int] {
        Constants.workspaceRange.filter { workspaceManager.homeScreenForWorkspace($0) != nil }
    }

    func workspaceOverviewSnapshots(windows: [HyprWindow]? = nil) -> WorkspaceOverviewContent {
        let active = Set(activeWorkspaces())
        let currentWindows = Dictionary((windows ?? accessibility.getAllWindows()).map { ($0.windowID, $0) },
                                        uniquingKeysWith: { first, _ in first })
        let currentWindowIDs = Set(currentWindows.keys)
        let knownOrCachedWindowIDs = stateCache.knownWindowIDs.union(stateCache.cachedWindows.keys)
        let hiddenWindowIDs = stateCache.hiddenWindowIDs
        let reservedHidden = stateCache.reservedHiddenWindowIDs
        let intendedFrames = tilingEngine.intendedTileRects()

        func snapshot(_ id: CGWindowID, screenFrame: CGRect) -> WorkspaceWindowSnapshot {
            let window = currentWindows[id] ?? stateCache.cachedWindows[id]
            let owner = window?.ownerPID ?? stateCache.windowOwners[id]
            let app = owner.flatMap { NSRunningApplication(processIdentifier: $0) }
            let bundleID = window?.bundleID ?? app?.bundleIdentifier
            let appName = app?.localizedName ?? bundleID ?? "Unknown app"
            let isFloating = stateCache.floatingWindowIDs.contains(id)
            let frame = isFloating
                ? (workspaceManager.savedFloatingFrame(for: id) ?? window?.cachedFrame ?? stateCache.originalFrames[id])
                : (intendedFrames[id] ?? stateCache.tiledPositions[id] ?? window?.cachedFrame ?? stateCache.originalFrames[id])
            return WorkspaceWindowSnapshot(
                id: id,
                title: window?.title ?? appName,
                bundleID: bundleID,
                appName: appName,
                normalizedFrame: WorkspaceOverviewPresentation.normalized(frame, in: screenFrame))
        }

        let workspaces = Constants.workspaceRange.compactMap { workspace -> WorkspaceSnapshot? in
            guard let screen = workspaceManager.homeScreenForWorkspace(workspace) else { return nil }
            let screenFrame = displayManager.cgRect(for: screen)
            let visibleIDs = WorkspaceOverviewPresentation.displayedWindowIDs(
                assigned: workspaceManager.windowIDs(onWorkspace: workspace),
                current: currentWindowIDs,
                knownOrCached: knownOrCachedWindowIDs,
                hidden: hiddenWindowIDs,
                reservedHidden: reservedHidden)
            let windows = visibleIDs.map {
                snapshot($0, screenFrame: screenFrame)
            }
            return WorkspaceSnapshot(
                id: workspace,
                monitorID: workspaceManager.screenID(for: screen),
                monitorName: screen.localizedName,
                isActive: active.contains(workspace),
                windows: windows)
        }
        let scratchFrame = displayManager.screens.first.map { displayManager.cgRect(for: $0) } ?? .zero
        func scratchWindows(_ id: ScratchpadID) -> [WorkspaceWindowSnapshot] {
            WorkspaceOverviewPresentation.displayedWindowIDs(
                assigned: scratchpad.members(of: id),
                current: currentWindowIDs,
                knownOrCached: knownOrCachedWindowIDs,
                hidden: hiddenWindowIDs,
                reservedHidden: reservedHidden).map { snapshot($0, screenFrame: scratchFrame) }
        }
        // a custom scratchpad with no window has no group
        let custom = config.scratchpads.compactMap { definition -> ScratchpadOverviewGroup? in
            guard let id = ScratchpadID(workspace: definition.id) else { return nil }
            let windows = scratchWindows(id)
            return windows.isEmpty ? nil : ScratchpadOverviewGroup(id: definition.id, name: definition.name, windows: windows)
        }
        return WorkspaceOverviewContent(workspaces: workspaces, scratchpad: scratchWindows(.main),
                                        customScratchpads: custom)
    }

    /// Read-only, no AX walk: workspace state plus app names from the owners.
    func statusSnapshot() -> StatusSnapshot {
        let assigned = workspaceManager.regularWorkspaceWindowIDs()
        let members = scratchpad.members(of: .main)
        let custom = config.scratchpads.compactMap { definition -> StatusSnapshot.Input.Custom? in
            guard let id = ScratchpadID(workspace: definition.id) else { return nil }
            return .init(id: definition.id, name: definition.name, members: scratchpad.members(of: id))
        }
        let hidden = stateCache.hiddenWindowIDs
        var apps: [CGWindowID: StatusSnapshot.Input.App] = [:]
        let everyone = custom.reduce(assigned.values.reduce(members, { $0.union($1) })) { $0.union($1.members) }
        for id in everyone.subtracting(hidden) {
            let window = stateCache.cachedWindows[id]
            let app = (stateCache.windowOwners[id] ?? window?.ownerPID)
                .flatMap { NSRunningApplication(processIdentifier: $0) }
            let bundleID = window?.bundleID ?? app?.bundleIdentifier
            apps[id] = .init(name: app?.localizedName ?? bundleID ?? "Unknown app", bundleID: bundleID)
        }
        let screens = workspaceManager.enabledScreensLeftToRight()
        return StatusSnapshot.build(.init(
            screens: screens.map { .init(name: $0.localizedName, visibleWorkspace: workspaceManager.workspaceForScreen($0)) },
            homeScreens: Dictionary(uniqueKeysWithValues: Constants.workspaceRange.compactMap { ws in
                workspaceManager.homeScreenForWorkspace(ws).map { (ws, $0.localizedName) }
            }),
            assigned: assigned,
            scratchpad: members,
            scratchpadVisible: scratchpad.activeID == .main,
            customScratchpads: custom,
            visibleCustomScratchpad: scratchpad.activeID.flatMap { $0.ownsWholeApps ? $0.workspace : nil },
            hidden: hidden,
            floating: stateCache.floatingWindowIDs,
            focusedWindowID: focusController.lastFocusedID,
            cursorScreen: displayManager.screenUnderCursor()?.localizedName,
            apps: apps,
            names: config.workspaceNames,
            switchedTo: lastSwitchedWorkspace))
    }

    /// Log a snapshot of workspace, cache and tree state at `.notice`
    /// so it survives in `log show` as well as the debug log file.
    ///
    /// Fired once after the initial tile and on every `SIGUSR1`
    /// (`kill -USR1 $(pgrep -x 'HyprMac Debug')`). Ids only — no window
    /// titles ever enter these lines.
    func dumpState(reason: String) {
        let enabled = workspaceManager.enabledScreensLeftToRight()
        var homes: [Int: String] = [:]
        var trees: [Int: [CGWindowID]] = [:]
        var visible: Set<Int> = []
        for ws in Constants.workspaceRange {
            if workspaceManager.isWorkspaceVisible(ws) { visible.insert(ws) }
            guard let home = workspaceManager.homeScreenForWorkspace(ws) else { continue }
            homes[ws] = home.localizedName
            trees[ws] = tilingEngine.windowIDs(inTreeForWorkspace: ws, screen: home)
        }

        let dump = StateDumpFormatter(
            screens: enabled.map {
                .init(name: $0.localizedName, visibleWorkspace: workspaceManager.workspaceForScreen($0))
            },
            homeScreenNames: homes,
            visibleWorkspaces: visible,
            assignments: workspaceManager.allWindowWorkspaces(),
            hidden: stateCache.hiddenWindowIDs,
            reserved: stateCache.reservedHiddenWindowIDs,
            floating: stateCache.floatingWindowIDs,
            trees: trees,
            scratchpad: scratchpad.members(of: .main),
            customScratchpads: config.scratchpads.map(\.id),
            visibleScratchpad: scratchpad.activeID?.workspace,
            knownCount: stateCache.knownWindowIDs.count,
            minima: tilingEngine.knownMinimumSizes,
            fixedSizes: tilingEngine.knownFixedSizeApps,
            pendingRecovery: tilingEngine.pendingRecoveryWindowIDs,
            unverifiedGeometry: tilingEngine.unverifiedGeometryWindowIDs
        )

        hyprLog(.notice, .lifecycle, "state dump (\(reason))")
        for line in dump.lines() {
            hyprLog(.notice, .lifecycle, line)
        }
    }
}
