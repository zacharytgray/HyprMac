// Virtual workspace bookkeeping. Workspaces are statically anchored to
// monitors via `(N - 1) % enabledMonitorCount` — with 3 monitors,
// ws 1, 4, 7 → Mon1; ws 2, 5, 8 → Mon2; ws 3, 6, 9 → Mon3 — unless the
// user maps them to monitors by name (`workspaceMonitors`).

import Cocoa

/// Single source of truth for HyprMac's virtual workspaces.
///
/// **Static anchoring**: every workspace has a deterministic home
/// monitor, decided by `WorkspaceHomeResolver` from the enabled screens
/// and the mapping in force for the connected displays. With no mapping that is
/// `enabledScreens[(N - 1) % enabledScreens.count]`. Switching to ws N
/// always lands on its home monitor. Workspaces cannot move between
/// monitors.
///
/// Owns:
/// - `monitorWorkspace`: which workspace is currently visible on each
///   screen (keyed by `screenID`). Invariant: any value here must have
///   the keyed screen as its static home.
/// - `windowWorkspaces` (private): window → workspace assignment.
/// - `savedFloatingFrames` (private): per-window floating frames
///   captured before a hide, restored on show.
///
/// Threading: main-thread only.
class WorkspaceManager {
    let displayManager: DisplayManager

    /// Screen → workspace currently shown on that screen.
    private(set) var monitorWorkspace: [Int: Int] = [:]

    /// Window → workspace assignment.
    private var windowWorkspaces: [CGWindowID: Int] = [:]

    /// Reverse index of `windowWorkspaces`. Kept in sync by every
    /// `assignWindow` / `removeWindow` / `moveWindow` call.
    private var workspaceWindowSets: [Int: Set<CGWindowID>] = [:]

    /// Pre-hide frames for floating windows. Restored on the next
    /// reveal so floaters return to their last user-chosen position.
    private var savedFloatingFrames: [CGWindowID: CGRect] = [:]

    /// The workspace each display last showed, so a display that leaves and
    /// comes back shows it again. Written under the display's name and
    /// under its name and frame; two displays of one model share the name,
    /// so the read takes the framed key while another live display shares
    /// it, and the plain name otherwise, which also covers a display whose
    /// frame moved while it was the only one (clamshell, then the lid open).
    private var lastVisibleByDisplayName: [String: Int] = [:]

    private func rememberVisible(_ workspace: Int, on screen: NSScreen) {
        lastVisibleByDisplayName[screen.localizedName] = workspace
        lastVisibleByDisplayName[Self.framedDisplayKey(screen)] = workspace
    }

    private func rememberedVisible(on screen: NSScreen, among screens: [NSScreen]) -> Int? {
        let shared = screens.contains { $0 !== screen && $0.localizedName == screen.localizedName }
        return shared ? lastVisibleByDisplayName[Self.framedDisplayKey(screen)]
                      : lastVisibleByDisplayName[screen.localizedName]
    }

    private static func framedDisplayKey(_ screen: NSScreen) -> String {
        "\(screen.localizedName)@\(NSStringFromRect(screen.frame))"
    }

    /// Consecutive park writes that failed, per window. The repair poll is
    /// asked for the first few; a window whose app refuses the write for
    /// good is not worth a walk every 0.3 s, and the ordinary poll cycle
    /// still parks it when it can.
    private var parkFailures: [CGWindowID: Int] = [:]
    static let parkRepairRequests = 3

    /// Called when a park write fails, so the caller can ask for the poll
    /// that repairs it. A window left visible on a hidden workspace is a
    /// ghost over the tiles until then.
    var onParkFailed: (() -> Void)?
    /// A reveal kept a floater's saved frame because its app could not say
    /// whether it is in full screen. Wired to a poll, whose reveal repair
    /// tries again. Asked at most `parkRepairRequests` times in a row.
    var onRevealDeferred: (() -> Void)?
    private var revealDeferrals: [CGWindowID: Int] = [:]

    /// Whether a window is in native full screen, nil when its app could not
    /// say in time. Wired by `WindowManager` to `AXFullScreen`.
    var isInNativeFullScreen: (HyprWindow) -> Bool? = { _ in false }
    /// Stands in for the reveal's floater write in tests. nil writes
    /// through `placeFloating`.
    var revealWrite: ((HyprWindow, CGRect) -> Void)?

    /// Localized names of monitors the user has excluded from tiling.
    /// Disabled monitors host floating windows only.
    var disabledMonitors: Set<String> = []

    /// Monitor name → the workspaces the user put on it, from
    /// monitor-config.json. Applies to any display set with no entry in
    /// `workspaceMonitorsPerDisplaySet`. Empty means the formula.
    var workspaceMonitors: [String: [Int]] = [:]

    /// The same mapping saved per set of connected displays. The entry
    /// for the connected set wins over `workspaceMonitors`.
    var workspaceMonitorsPerDisplaySet: [DisplaySetWorkspaces] = []

    /// The mapping in force for the displays connected now, disabled
    /// ones included in the set.
    func mappingInForce() -> [String: [Int]] {
        WorkspaceHomeResolver.mapping(forDisplays: displayManager.screens.map(\.localizedName),
                                      perSet: workspaceMonitorsPerDisplaySet,
                                      fallback: workspaceMonitors)
    }

    // the duplicate notice already logged, so a re-init doesn't repeat it
    private var loggedMappingDuplicates: String?

    let workspaceCount = Constants.workspaceCount

    /// The scratchpad layer that is up, nil while none is. A scratchpad's
    /// pseudo-workspace is never in `monitorWorkspace`, so its visibility is
    /// this alone. Routing it through `isWorkspaceVisible` propagates member
    /// behavior to FFM, floater cycling, raise-behind, dim carve-outs, and
    /// discovery for free.
    var visibleScratchpad: ScratchpadID?

    init(displayManager: DisplayManager) {
        self.displayManager = displayManager
    }

    /// Stable per-screen integer key matching the BSP tree's
    /// `TilingKey` derivation. Two screens at the same origin would
    /// collide; in practice macOS prevents that.
    func screenID(for screen: NSScreen) -> Int {
        Int(screen.frame.origin.x * 10000 + screen.frame.origin.y)
    }

    /// `true` when `screen` is in the user's `disabledMonitors` list.
    func isMonitorDisabled(_ screen: NSScreen) -> Bool {
        disabledMonitors.contains(screen.localizedName)
    }

    // screens sorted left-to-right by CG x origin. two screens on one x, a
    // stacked desk, keep the order NSScreen.screens lists them in, which
    // puts the primary display first: the homes a stacked desk has today
    // stay its homes, and a sort on y would have swapped them on upgrade
    static func leftToRight(_ screens: [NSScreen]) -> [NSScreen] {
        screens.enumerated().sorted { lhs, rhs in
            lhs.element.frame.origin.x != rhs.element.frame.origin.x
                ? lhs.element.frame.origin.x < rhs.element.frame.origin.x
                : lhs.offset < rhs.offset
        }.map(\.element)
    }

    private func screensLeftToRight() -> [NSScreen] {
        Self.leftToRight(displayManager.screens)
    }

    /// Enabled screens left-to-right. Drives `homeScreenForWorkspace`.
    func enabledScreensLeftToRight() -> [NSScreen] {
        screensLeftToRight().filter { !isMonitorDisabled($0) }
    }

    // every anchoring answer comes from here
    private func resolvedHomes() -> (enabled: [NSScreen], resolution: WorkspaceHomeResolver.Resolution) {
        let enabled = enabledScreensLeftToRight()
        let resolution = WorkspaceHomeResolver.resolve(
            enabledNames: enabled.map(\.localizedName), mapping: mappingInForce(),
            workspaceCount: workspaceCount)
        return (enabled, resolution)
    }

    /// Workspaces whose static home is `screen`, in numeric order. Useful
    /// for choosing a monitor's default visible workspace and for capacity
    /// checks that need to know which workspaces "live here."
    func workspacesAnchoredTo(_ screen: NSScreen) -> [Int] {
        let (enabled, resolution) = resolvedHomes()
        let requestedID = screenID(for: screen)
        guard let idx = enabled.firstIndex(where: { screenID(for: $0) == requestedID }) else { return [] }
        return (1...workspaceCount).filter { resolution.homes[$0 - 1] == idx }
    }

    /// The next empty workspace owned by `screen`, in anchored numeric order.
    /// Every assignment reserves a workspace, including floating windows,
    /// except ids in `ignoring` (the caller's hidden set: closed-but-app-
    /// alive, minimized, or Cmd-H'd windows that keep a stale assignment).
    func nextEmptyWorkspace(after source: Int, on screen: NSScreen,
                            ignoring: Set<CGWindowID> = []) -> Int? {
        let anchored = workspacesAnchoredTo(screen)
        guard workspaceForScreen(screen) == source,
              let sourceIndex = anchored.firstIndex(of: source), anchored.count > 1 else { return nil }
        for offset in 1..<anchored.count {
            let candidate = anchored[(sourceIndex + offset) % anchored.count]
            if !isWorkspaceVisible(candidate),
               windowIDs(onWorkspace: candidate).isSubset(of: ignoring) { return candidate }
        }
        return nil
    }

    /// Every empty, hidden workspace anchored to `screen`, in order after
    /// `source`. Hidden windows count as windows, so a ghost's workspace
    /// isn't empty.
    func emptyWorkspaces(after source: Int, on screen: NSScreen) -> [Int] {
        let anchored = workspacesAnchoredTo(screen)
        guard let sourceIndex = anchored.firstIndex(of: source) else { return [] }
        return (1..<max(anchored.count, 1)).map { anchored[(sourceIndex + $0) % anchored.count] }
            .filter { !isWorkspaceVisible($0) && windowIDs(onWorkspace: $0).isEmpty }
    }

    /// Establish or refresh the screen→workspace mapping.
    ///
    /// Each enabled monitor's currently-visible workspace must be one
    /// whose static home is that monitor. If the existing mapping
    /// satisfies that invariant it is preserved; otherwise the monitor
    /// falls back to its lowest-numbered home workspace (its
    /// left-to-right index + 1 when nothing is mapped). Disabled and
    /// removed monitors lose their entries.
    func initializeMonitors() {
        let allScreens = screensLeftToRight()
        let enabled = allScreens.filter { !isMonitorDisabled($0) }
        if resolvedHomes().resolution.mappingIgnored {
            hyprLog(.notice, .lifecycle, "init: workspace mapping would leave a monitor with no workspace — using the default homes for this layout")
        }
        // only monitors that are connected and enabled can hold a duplicate
        let duplicates = WorkspaceHomeResolver.owners(mappingInForce(), among: enabled.map(\.localizedName),
                                                      workspaceCount: workspaceCount).duplicates
        let notice = duplicates.isEmpty ? nil : "ws\(duplicates)"
        if notice != loggedMappingDuplicates {
            loggedMappingDuplicates = notice
            if let notice {
                hyprLog(.notice, .lifecycle, "workspace mapping lists \(notice) under more than one connected monitor — the name that sorts first keeps each")
            }
        }

        // remove workspace assignments for disabled monitors
        for screen in allScreens where isMonitorDisabled(screen) {
            let sid = screenID(for: screen)
            if let ws = monitorWorkspace.removeValue(forKey: sid) {
                hyprLog(.debug, .lifecycle, "init: removed ws\(ws) from disabled monitor \(screen.localizedName)")
            }
        }

        // for each enabled screen, ensure its current visible workspace
        // is one whose static home is this screen — otherwise default
        // to that screen's lowest-numbered home workspace.
        for screen in enabled {
            let sid = screenID(for: screen)
            let homeWorkspaces = workspacesAnchoredTo(screen)
            let valid: Set<Int> = Set(homeWorkspaces)
            if let current = monitorWorkspace[sid], valid.contains(current) {
                rememberVisible(current, on: screen)
                continue
            }
            // a display that came back shows what it showed before it left,
            // when that is still one of its own
            if let remembered = rememberedVisible(on: screen, among: enabled), valid.contains(remembered) {
                monitorWorkspace[sid] = remembered
                hyprLog(.notice, .lifecycle, "init: \(screen.localizedName) back on ws\(remembered), as it left")
                continue
            }
            // the fallback is not remembered: a display back on a transient
            // topology that makes its own workspace invalid keeps the memory
            // for the topology that settles
            monitorWorkspace[sid] = homeWorkspaces.first ?? 1
        }

        // clean up stale entries for screens that no longer exist
        let currentSIDs = Set(allScreens.map { screenID(for: $0) })
        for sid in monitorWorkspace.keys where !currentSIDs.contains(sid) {
            monitorWorkspace.removeValue(forKey: sid)
        }

        hyprLog(.debug, .lifecycle, "init: monitors=\(monitorWorkspace) enabled=\(enabled.count)")
    }

    /// Workspace currently visible on `screen`. Self-heals by calling
    /// `initializeMonitors` and retrying when the screen has no
    /// mapping — that path should not normally fire and logs a warning
    /// when it does.
    func workspaceForScreen(_ screen: NSScreen) -> Int {
        let sid = screenID(for: screen)
        if let ws = monitorWorkspace[sid] {
            return ws
        }
        hyprLog(.debug, .lifecycle, "WARNING: screen \(sid) had no workspace, reinitializing")
        initializeMonitors()
        return monitorWorkspace[sid] ?? 1
    }

    /// Screen currently showing `workspace`, or `nil` when the
    /// workspace is hidden.
    func screenForWorkspace(_ workspace: Int) -> NSScreen? {
        let targetSID = monitorWorkspace.first { $0.value == workspace }?.key
        guard let sid = targetSID else { return nil }
        return displayManager.screens.first { screenID(for: $0) == sid }
    }

    /// Static home screen for `workspace`. Pure function of `workspace`,
    /// the current enabled-screens layout and the mapping in force, through
    /// `WorkspaceHomeResolver`; with no mapping it is
    /// `enabledScreens[(workspace - 1) % enabledScreens.count]`. Returns
    /// `nil` only when no enabled screens exist.
    func homeScreenForWorkspace(_ workspace: Int) -> NSScreen? {
        guard Constants.workspaceRange.contains(workspace) else { return nil }
        let (enabled, resolution) = resolvedHomes()
        guard !enabled.isEmpty else { return nil }
        return enabled[resolution.homes[workspace - 1]]
    }

    /// `true` when `workspace` is currently shown on any screen.
    /// A scratchpad is visible only while its layer is up.
    func isWorkspaceVisible(_ workspace: Int) -> Bool {
        if let id = ScratchpadID(workspace: workspace) { return visibleScratchpad == id }
        return monitorWorkspace.values.contains(workspace)
    }

    /// Assign `windowID` to `workspace`, removing it from any prior
    /// workspace assignment in the same call.
    func assignWindow(_ windowID: CGWindowID, toWorkspace workspace: Int) {
        let oldDesc: String
        if let old = windowWorkspaces[windowID] {
            workspaceWindowSets[old]?.remove(windowID)
            oldDesc = "ws\(old)"
        } else {
            oldDesc = "none"
        }
        windowWorkspaces[windowID] = workspace
        workspaceWindowSets[workspace, default: []].insert(windowID)
        if oldDesc != "ws\(workspace)" {
            hyprLog(.notice, .lifecycle, "assignWindow: wid=\(windowID) \(oldDesc) → ws\(workspace)")
        }
    }

    /// Workspace a window is assigned to, or `nil` when no
    /// assignment exists.
    func workspaceFor(_ windowID: CGWindowID) -> Int? {
        windowWorkspaces[windowID]
    }

    /// `true` when `windowID`'s workspace is currently visible (or
    /// when the window has no assignment, such as a floater on a disabled
    /// monitor).
    func isWindowVisible(_ windowID: CGWindowID) -> Bool {
        guard let ws = windowWorkspaces[windowID] else { return true }
        return isWorkspaceVisible(ws)
    }

    /// Every window assigned to `workspace`. Includes hidden windows.
    func windowIDs(onWorkspace workspace: Int) -> Set<CGWindowID> {
        workspaceWindowSets[workspace] ?? []
    }

    /// Snapshot regular workspace membership for deterministic bulk operations.
    func regularWorkspaceWindowIDs() -> [Int: Set<CGWindowID>] {
        Dictionary(uniqueKeysWithValues: Constants.workspaceRange.map {
            ($0, workspaceWindowSets[$0] ?? [])
        })
    }

    /// Snapshot of the live window→workspace map.
    func allWindowWorkspaces() -> [CGWindowID: Int] {
        windowWorkspaces
    }

    /// Move `windowID` to `workspace`. Identical effect to
    /// `assignWindow`; the alias clarifies caller intent at the use
    /// site.
    func moveWindow(_ windowID: CGWindowID, toWorkspace workspace: Int) {
        let oldDesc: String
        if let old = windowWorkspaces[windowID] {
            workspaceWindowSets[old]?.remove(windowID)
            oldDesc = "ws\(old)"
        } else {
            oldDesc = "none"
        }
        windowWorkspaces[windowID] = workspace
        workspaceWindowSets[workspace, default: []].insert(windowID)
        if oldDesc != "ws\(workspace)" {
            hyprLog(.notice, .lifecycle, "moveWindow: wid=\(windowID) \(oldDesc) → ws\(workspace)")
        }
    }

    /// Drop `windowID` from workspace tracking entirely. Used when the
    /// window closes or its app terminates.
    func removeWindow(_ windowID: CGWindowID) {
        parkFailures.removeValue(forKey: windowID)
        if let old = windowWorkspaces[windowID] {
            workspaceWindowSets[old]?.remove(windowID)
        }
        windowWorkspaces.removeValue(forKey: windowID)
        savedFloatingFrames.removeValue(forKey: windowID)
    }

    /// Single global park position: 1px inside the bottom-right corner
    /// of the rightmost monitor. Because nothing lives to the right of
    /// the rightmost monitor (and typically nothing below it either),
    /// the window's off-screen extension area never overlaps another
    /// monitor — so macOS WindowServer doesn't trigger the
    /// rescale-to-neighbor bug that breaks per-monitor corner-park on
    /// middle monitors in horizontal multi-monitor layouts.
    ///
    /// Screens that share the right edge resolve to the lowest one. A screen
    /// below the corner would catch the window's extension, and macOS then
    /// pulls the window onto it under its menu bar, shrunk to fit (#54).
    func hidePosition() -> CGPoint {
        guard let rightmost = displayManager.screens.max(by: {
            let a = displayManager.cgFullRect(for: $0), b = displayManager.cgFullRect(for: $1)
            return (a.maxX, a.maxY) < (b.maxX, b.maxY)
        }) else {
            return .zero
        }
        let cg = displayManager.cgRect(for: rightmost)
        return CGPoint(x: cg.maxX - 1, y: cg.maxY - 1)
    }

    /// Park `window` at the global hide position via the
    /// EnhancedUI-guarded position write.
    func hideInCorner(_ window: HyprWindow, on screen: NSScreen) {
        // native full screen lives on its own Space, and a write to it can
        // take it out of full screen (#104). it is not parked
        switch isInNativeFullScreen(window) {
        case true?:
            parkFailures.removeValue(forKey: window.windowID)
            hyprLog(.debug, .lifecycle, "hide: '\(window.title ?? "?")' (\(window.windowID)) in native full screen — not parked")
            return
        case nil:
            // its app did not say whether it is in full screen. no write
            // goes out on a guess; it is retried like a failed park
            parkFailed(window, reason: "full screen unknown, no write")
            return
        case false?:
            break
        }
        let pos = hidePosition()
        let rc = window.setPositionOnly(pos)
        guard AXFault.classify(rc, .write) == .none else {
            parkFailed(window, reason: "park write failed rc=\(rc.rawValue)")
            return
        }
        parkFailures.removeValue(forKey: window.windowID)
        hyprLog(.debug, .lifecycle, "hide: '\(window.title ?? "?")' (\(window.windowID)) parked at (\(Int(pos.x)),\(Int(pos.y)))")
    }

    /// The window is still where it was, visible on a hidden workspace. The
    /// repair poll re-parks it, a bounded number of times per run of failures.
    private func parkFailed(_ window: HyprWindow, reason: String) {
        let failures = (parkFailures[window.windowID] ?? 0) + 1
        parkFailures[window.windowID] = failures
        let asks = failures <= Self.parkRepairRequests
        hyprLog(.notice, .lifecycle, "hide: '\(window.title ?? "?")' (\(window.windowID)) \(reason)"
                + (asks ? " — repair poll requested" : " — \(failures) in a row, the ordinary poll retries"))
        if asks { onParkFailed?() }
    }

    /// Capture `window`'s current frame so it can be restored after a
    /// workspace switch. No-op when the window has no readable frame or
    /// when the frame is off-screen — saving a hide-corner park position
    /// would strand the floater in the corner sliver on the next
    /// restore. Keeps any previously-saved on-screen frame instead.
    func saveFloatingFrame(_ window: HyprWindow) {
        // not parked in full screen (`hideInCorner`), so nothing to put back.
        // an older frame would undo where macOS puts it when it leaves
        if isInNativeFullScreen(window) == true {
            savedFloatingFrames.removeValue(forKey: window.windowID)
            return
        }
        guard let frame = window.frame else { return }
        let onScreen = displayManager.screens.contains { screen in
            frame.isSubstantiallyVisible(on: displayManager.cgRect(for: screen))
        }
        guard onScreen else {
            hyprLog(.debug, .lifecycle, "saveFloatingFrame: skipped off-screen frame for \(window.windowID)")
            return
        }
        savedFloatingFrames[window.windowID] = frame
    }

    /// Apply the saved floating frame to `window` and clear the saved
    /// entry. No-op when no frame was captured.
    func restoreFloatingFrame(_ window: HyprWindow) {
        if let frame = savedFloatingFrames[window.windowID] {
            // a write to a window in native full screen can take it out (#104)
            switch isInNativeFullScreen(window) {
            case true?:
                savedFloatingFrames.removeValue(forKey: window.windowID)
                revealDeferrals.removeValue(forKey: window.windowID)
                hyprLog(.debug, .lifecycle, "reveal: \(window.windowID) in native full screen — saved frame dropped, not written")
                return
            case nil:
                // its app did not say. no write on a guess: the frame stays
                // saved, and the reveal repair tries again
                let deferrals = (revealDeferrals[window.windowID] ?? 0) + 1
                revealDeferrals[window.windowID] = deferrals
                let asks = deferrals <= Self.parkRepairRequests
                hyprLog(.notice, .lifecycle, "reveal: \(window.windowID) full screen unknown, saved frame kept, no write"
                        + (asks ? " — repair poll requested" : " — \(deferrals) in a row, the ordinary poll retries"))
                if asks { onRevealDeferred?() }
                return
            case false?:
                break
            }
            savedFloatingFrames.removeValue(forKey: window.windowID)
            revealDeferrals.removeValue(forKey: window.windowID)
            // the saved frame may belong to a screen layout that has since
            // changed, so it is clamped like every other floater write
            if let revealWrite {
                revealWrite(window, frame)
            } else {
                window.placeFloating(frame, reason: "workspace reveal, saved frame",
                                     displayManager: displayManager)
            }
        }
    }

    /// Floaters on a workspace that shows that still hold a saved frame: a
    /// reveal kept it because the app could not say whether the window is in
    /// full screen, so the window is still parked. A reveal that went through
    /// consumed the frame.
    func pendingRevealFloaters(floating: Set<CGWindowID>) -> [CGWindowID] {
        windowWorkspaces.filter { id, ws in
            floating.contains(id) && isWorkspaceVisible(ws) && savedFloatingFrames[id] != nil
        }.map(\.key).sorted()
    }

    /// Peek without consuming — the scratchpad computes carry geometry
    /// from the intended frame instead of a laggy AX read.
    func savedFloatingFrame(for id: CGWindowID) -> CGRect? {
        savedFloatingFrames[id]
    }

    func clearSavedFloatingFrame(for id: CGWindowID) {
        savedFloatingFrames.removeValue(forKey: id)
    }

    /// Explicit unconditional save — used when a live AX read was stale
    /// and `saveFloatingFrame`'s off-screen guard rejected it, so the
    /// caller substitutes the frame it knows it placed.
    func setSavedFloatingFrame(_ frame: CGRect, for id: CGWindowID) {
        savedFloatingFrames[id] = frame
    }

    /// Result of `switchWorkspace`. `toHide` and `toShow` are window
    /// id sets the caller drives through hide-corner and tile.
    /// `alreadyVisible` skips the hide/show pass entirely.
    struct SwitchResult {
        let toHide: Set<CGWindowID>
        let toShow: Set<CGWindowID>
        let screen: NSScreen
        let alreadyVisible: Bool
    }

    /// Switch to workspace `number`. Always lands on the workspace's
    /// static home monitor.
    ///
    /// - Parameter cursorScreen: kept for signature compatibility;
    ///   only used as the empty-result fallback when no enabled screens
    ///   exist or `number` is out of range.
    func switchWorkspace(_ number: Int, cursorScreen: NSScreen) -> SwitchResult {
        guard Constants.workspaceRange.contains(number) else {
            return SwitchResult(toHide: [], toShow: [], screen: cursorScreen, alreadyVisible: false)
        }
        guard let targetScreen = homeScreenForWorkspace(number) else {
            return SwitchResult(toHide: [], toShow: [], screen: cursorScreen, alreadyVisible: false)
        }

        let targetSID = screenID(for: targetScreen)

        if monitorWorkspace[targetSID] == number {
            hyprLog(.notice, .lifecycle, "switch: ws\(number) already visible on \(targetScreen.localizedName)")
            return SwitchResult(toHide: [], toShow: windowIDs(onWorkspace: number),
                                screen: targetScreen, alreadyVisible: true)
        }

        let oldWorkspace = monitorWorkspace[targetSID] ?? (workspacesAnchoredTo(targetScreen).first ?? 1)
        let toHide = windowIDs(onWorkspace: oldWorkspace)
        let toShow = windowIDs(onWorkspace: number)

        monitorWorkspace[targetSID] = number
        rememberVisible(number, on: targetScreen)

        hyprLog(.notice, .lifecycle, "switch: \(targetScreen.localizedName) ws\(oldWorkspace)→ws\(number) (hide \(toHide.count), show \(toShow.count))")
        return SwitchResult(toHide: toHide, toShow: toShow, screen: targetScreen, alreadyVisible: false)
    }
}
