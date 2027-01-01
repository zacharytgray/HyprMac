// Scratchpad: a quasimodal layer of floating windows, parked off-screen by
// default and summoned on demand. A scratchpad is a `ScratchpadID`; its
// members live on that ID's pseudo-workspace (main is 0) and in the floating
// set. One layer is up at a time, so the summoned set, the shown screen and
// the rest of the show-time state belong to the active layer; the MRU is kept
// per ID. Showing one while another is up swaps them. Summoning IS raising — dismissal re-parks, so there is never a
// z-order to defend while the layer is down (the operation macOS forbids
// under SIP is designed out, not worked around).
//
// Two distinct id sets: `members(of:)` (assigned to the ID's pseudo-workspace,
// possibly parked) and `summonedIDs` (actually on screen right now). Every
// focus/click decision consults summonedIDs so a parked member can never be
// raised while the layer is up. The scrim dims every monitor at .normal
// level; members are raised above it at show time (stack recency), so
// nothing is carved out.
//
// Frame decisions never trust a live AX read taken right after a write —
// Tahoe AX reads lag writes by >1s. Show computes geometry from the saved
// (intended) frame; `lastShownFrames` remembers what we placed so hide can
// re-save it when the live read is still stale.

import Cocoa

final class ScratchpadController {

    enum EntryMode: Equatable { case preserve, tiled, floating }

    static func entryMode(isExistingMember: Bool, tileByDefault: Bool) -> EntryMode {
        if isExistingMember { return .preserve }
        return tileByDefault ? .tiled : .floating
    }

    static let scrimIntensity: CGFloat = 0.45
    /// Fraction of the layer monitor inset on each edge for the tiled
    /// region — tiled members lay out inside this smaller frame so the
    /// scrimmed border stays visible around them. Pushed from
    /// `UserConfig.scratchpadRegionInset` by WindowManager.
    var tiledRegionInset: CGFloat = UserConfigDefaults.scratchpadRegionInset
    /// When true, a window sent to the scratchpad enters the layer's
    /// tiled tree instead of floating (fit permitting). Pushed from
    /// `UserConfig.scratchpadTileByDefault`.
    var tileNewMembers: Bool = UserConfigDefaults.scratchpadTileByDefault
    private let showGraceSec: TimeInterval = 0.75

    /// Why the layer is being dismissed. Focus restore is conditional on
    /// this: only an explicit toggle returns focus to the pre-show window —
    /// on click-outside / Cmd-Tab the user already chose a new target, and
    /// restoring would yank focus away from it.
    enum DismissReason: String {
        case toggle, clickOutside, activationChange, workspaceAction, displayChange
    }

    private let workspaceManager: WorkspaceManager
    private let stateCache: WindowStateCache
    private let accessibility: AccessibilityManager
    private let displayManager: DisplayManager
    private let tilingEngine: TilingEngine
    private let focusController: FocusStateController
    private let focusBorder: FocusBorder
    private let suppressions: SuppressionRegistry

    // wm-local helpers, assigned after construction
    var screenUnderCursor: () -> NSScreen? = { NSScreen.main }
    var currentFocusedWindow: () -> HyprWindow? = { nil }
    var updatePositionCache: () -> Void = {}
    var updateFocusBorder: (HyprWindow) -> Void = { _ in }
    var refocusUnderCursor: () -> Void = {}
    // the app is in Never tile, or a float rule covers the window: the
    // layer keeps it floating
    var isNeverTile: (HyprWindow) -> Bool = { _ in false }
    // a direct float or tile here beats every rule for that window
    var noteManualChoice: (CGWindowID, Bool) -> Void = { _, _ in }
    var raiseScrim: () -> Void = {}
    /// Order the scrim panels directly below this window (cross-app window
    /// number). The settle passes use it to tuck the scrim under the
    /// backmost member instead of racing member raises against it.
    var lowerScrimBelow: (CGWindowID) -> Void = { _ in }
    var retile: ((() -> Void)?, (() -> Void)?) -> Void = { prepare, completion in
        prepare?(); completion?()
    }
    /// The scratchpad the window rules give this window's app, nil for none.
    /// An app that can't be named answers its current scratchpad, so a
    /// failed lookup never releases a window.
    var homeScratchpad: (CGWindowID) -> ScratchpadID? = { _ in nil }
    /// A custom scratchpad's apps, in the rules' order.
    var scratchpadApps: (ScratchpadID) -> [String] = { _ in [] }
    /// Whether a custom scratchpad is defined. Main always is.
    var scratchpadExists: (ScratchpadID) -> Bool = { $0.isMain }
    /// The name banners and HUDs show. Main is "scratchpad".
    var scratchpadName: (ScratchpadID) -> String = { $0.isMain ? "scratchpad" : "Scratchpad" }
    var appName: (String) -> String = { $0 }
    var appState: (String) -> ScratchpadAppState = { _ in .notRunning }
    /// Launch, reopen, unhide or un-minimize the app: one window back.
    var reviveApp: (String, ScratchpadAppState) -> Void = { _, _ in }
    /// caption, title, detail, failed
    var showHUD: (String, String, String?, Bool) -> Void = { _, _, _, _ in }
    /// Take the window out of a maximize before it leaves its workspace.
    var endMaximize: (HyprWindow) -> Void = { _ in }
    /// How long a key press waits for a revived app's window to come back.
    static let pendingSummonSec: TimeInterval = 5

    /// Most-recent-first summon order per scratchpad. Pruned lazily against
    /// live members.
    private var mruOrder: [ScratchpadID: [CGWindowID]] = [:]
    /// Members currently on screen. Subset of `members` while visible,
    /// empty while hidden.
    private var summonedIDs: Set<CGWindowID> = []
    /// The frame each summoned member was placed at — the intended rect,
    /// immune to stale AX reads.
    private var lastShownFrames: [CGWindowID: CGRect] = [:]
    private var focusBeforeShow: CGWindowID = 0
    /// When the layer came up, in seconds since boot (`systemUptime`, the
    /// clock NSEvent timestamps use). Activation churn from our own show()
    /// must not read as dismiss-worthy while AX is still settling, and a
    /// press from before it is not a click outside.
    private var shownAt: TimeInterval = 0
    /// Monitor the layer is currently shown on — the tiled region and
    /// every retile key off this. nil while hidden; fall back to
    /// screenUnderCursor when unset.
    private var shownScreen: NSScreen?
    /// A key press revived apps and waits for a window. One that comes back
    /// (un-hidden, un-minimized, a reused id) shows this layer instead of
    /// parking. A new window needs no wait: the pin path shows it. Any show
    /// clears it.
    private(set) var pendingSummon: (id: ScratchpadID, until: Date)?

    /// The scratchpad whose layer is up, nil while none is.
    var activeID: ScratchpadID? { workspaceManager.visibleScratchpad }
    var isVisible: Bool { activeID != nil }

    /// The layer while it's up: which scratchpad, its monitor and the
    /// members on screen. Directional focus, swap, resize and split stay
    /// inside it.
    struct Layer {
        let id: ScratchpadID
        let screen: NSScreen
        let members: Set<CGWindowID>
    }

    var visibleLayer: Layer? {
        guard let id = activeID, let screen = layerScreen() else { return nil }
        return Layer(id: id, screen: screen, members: summonedIDs)
    }

    /// The active layer's MRU, empty while no layer is up.
    private var activeMRU: [CGWindowID] { activeID.flatMap { mruOrder[$0] } ?? [] }

    /// The member focus belongs to when it has nowhere better to go: the
    /// most recent summoned member, else any summoned member.
    var focusTarget: HyprWindow? {
        guard isVisible else { return nil }
        let recent = activeMRU.first { summonedIDs.contains($0) && stateCache.cachedWindows[$0] != nil }
        let id = recent ?? summonedIDs.sorted().first { stateCache.cachedWindows[$0] != nil }
        return id.flatMap { stateCache.cachedWindows[$0] }
    }

    /// Put focus back on a member. Anything else would lift a window from
    /// the workspace under the scrim, or hand macOS the choice.
    func refocusMember(reason: String) {
        guard let w = focusTarget else { return }
        hyprLog(.notice, .focus, "scratchpad: focus → member '\(w.title ?? "?")' (\(w.windowID)) reason=\(reason)")
        w.focus()
        focusController.recordFocus(w.windowID, reason: reason)
        updateFocusBorder(w)
        restackLayer()
    }

    /// Hypr+Return and friends for an app that has a member on screen:
    /// focus that member. Activating the app would bring its other windows
    /// forward over the scrim. Returns false when the app has no member up.
    func focusMember(ofBundleID bundleID: String) -> Bool {
        guard isVisible else { return false }
        let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .map(\.processIdentifier))
        let owners = stateCache.windowOwners
        let owned = { (id: CGWindowID) in owners[id].map(pids.contains) ?? false }
        let id = activeMRU.first { summonedIDs.contains($0) && owned($0) }
            ?? summonedIDs.sorted().first(where: owned)
        guard let id, let w = stateCache.cachedWindows[id] else { return false }
        w.focus()
        noteFocus(id)
        focusController.recordFocus(id, reason: "scratchpad-launch-focus")
        updateFocusBorder(w)
        restackLayer()
        return true
    }

    /// A window a member app opened while the layer is up (Cmd-N) joins the
    /// layer, as it would join the focused workspace. Same entry rule as a
    /// send: tiled when tile-by-default is on and it fits, else floating.
    /// Returns false when the window stays with the ordinary admission.
    func admitNewWindow(_ window: HyprWindow) -> Bool {
        guard isVisible, !window.isQuickLookPanel, memberPIDs.contains(window.ownerPID),
              !contains(window.windowID) else { return false }
        joinVisibleLayer(window)
        return true
    }

    /// A window whose app is pinned to the scratchpad. A new one brings the
    /// layer up with it, the way a workspace pin switches there. An open one,
    /// at launch or on Retile All, parks with the layer down. Taking it out of
    /// the workspace's tree is enough: the caller's retile closes the gap.
    ///
    /// An update relaunch puts the last run's members back the same way.
    ///
    /// A window already in `target` is left alone. One in another scratchpad
    /// leaves that scratchpad's tree here, since the stale-member sweep skips
    /// scratchpad trees.
    func adoptPinned(_ window: HyprWindow, into target: ScratchpadID, summon: Bool,
                     reason: String = "window rule") {
        let id = window.windowID
        guard !window.isQuickLookPanel, scratchpad(of: id) != target else { return }
        if activeID == target {
            leaveTree(window)
            hyprLog(.notice, .lifecycle, "\(reason): \(window.bundleID ?? "?") (\(id)) pinned to the scratchpad\(target.isMain ? "" : " \(target.workspace)")")
            // out of the other scratchpad's memory too
            forgetMRU(id)
            joinVisibleLayer(window)
            return
        }
        let leftActiveLayer = enroll(window, into: target, reason: reason)
        if summon {
            show(target, focusing: id)
            return
        }
        if let screen = displayManager.screens.first {
            workspaceManager.hideInCorner(window, on: screen)
        }
        if leftActiveLayer { closeGapInActiveLayer(reason: "member went home") }
    }

    /// Make `window` a member of `target` without parking or showing it: it
    /// leaves its tree and any maximize, is assigned, keeps a free-form frame
    /// and enters tiled or floating by the shared setting. The caller parks
    /// it or shows the layer. Returns true when it was on screen in the
    /// layer that is up, which is not `target`.
    @discardableResult
    private func enroll(_ window: HyprWindow, into target: ScratchpadID, reason: String) -> Bool {
        let id = window.windowID
        endMaximize(window)
        // a window on a hidden workspace reads at its park spot. its tile is
        // the better free-form frame
        let visible = workspaceManager.isWindowVisible(id) || summonedIDs.contains(id)
        let frame = visible ? window.frame : (stateCache.tiledPositions[id] ?? window.frame)
        // a tiled member of another scratchpad sits in a slot. the frame it
        // had before it tiled is the one to keep
        let keepsSavedFrame = isTiled(id) && workspaceManager.savedFloatingFrame(for: id) != nil
        leaveTree(window)
        hyprLog(.notice, .lifecycle, "\(reason): \(window.bundleID ?? "?") (\(id)) pinned to the scratchpad\(target.isMain ? "" : " \(target.workspace)")")
        // out of the other scratchpad's memory too
        forgetMRU(id)
        // on screen in the layer that is up, which is not its home
        let leftActiveLayer = summonedIDs.remove(id) != nil
        if leftActiveLayer { lastShownFrames.removeValue(forKey: id) }
        workspaceManager.assignWindow(id, toWorkspace: target.workspace)
        let tiled = tileNewMembers && !isNeverTile(window) && !stateCache.floatingWindowIDs.contains(id)
        if !keepsSavedFrame { saveFreeFormFrame(window, fallback: frame) }
        stateCache.setFloating(!tiled, window: window)
        noteFocus(id)
        return leftActiveLayer
    }

    /// Out of the tree it tiles in, a workspace's or a scratchpad's. The
    /// stale-member sweep skips scratchpad trees, so a move between
    /// scratchpads has to do this itself.
    private func leaveTree(_ window: HyprWindow) {
        if let workspace = workspaceManager.workspaceFor(window.windowID),
           !stateCache.floatingWindowIDs.contains(window.windowID) {
            tilingEngine.removeWindow(window, fromWorkspace: workspace)
        }
    }

    /// A summoned member left for another scratchpad. The layer re-lays, or
    /// drops when nothing is left on it.
    private func closeGapInActiveLayer(reason: String) {
        guard isVisible else { return }
        if summonedIDs.isEmpty {
            workspaceManager.visibleScratchpad = nil
            lastShownFrames = [:]
            shownScreen = nil
            updatePositionCache()
            refocusUnderCursor()
            hyprLog(.notice, .lifecycle, "scratchpad: \(reason), nothing left — layer dropped")
            return
        }
        retileLayer()
        updatePositionCache()
    }

    /// Same entry rule as a send: tiled when tile-by-default is on and it
    /// fits, else floating.
    private func joinVisibleLayer(_ window: HyprWindow) {
        guard let active = activeID else { return }
        let id = window.windowID
        workspaceManager.assignWindow(id, toWorkspace: active.workspace)
        summonedIDs.insert(id)
        let autoFloated = stateCache.floatingWindowIDs.contains(id)
        if tileNewMembers && !autoFloated {
            saveFreeFormFrame(window, fallback: window.frame)
            window.isFloating = false
            if !tileIntoVisibleLayer(window) {
                stateCache.setFloating(true, window: window)
                hyprLog(.notice, .lifecycle, "scratchpad: no slot for new '\(window.title ?? "?")' (\(id)) — floating")
            }
        } else {
            stateCache.setFloating(true, window: window)
        }
        if !isTiled(id), let frame = window.frame {
            lastShownFrames[id] = frame
        }
        window.raise()
        noteFocus(id)
        focusController.recordFocus(id, reason: "scratchpad-new-window")
        updateFocusBorder(window)
        restackLayer()
        hyprLog(.notice, .lifecycle, "scratchpad: new window '\(window.title ?? "?")' (\(id)) joined the layer")
    }

    /// Discovery saw members close, minimize or come back. A gone member
    /// leaves the layer and the rest re-lay to fill its slot; focus moves to
    /// another member when it was the focused one. A returning member rejoins
    /// the layer while its scratchpad is up, and goes back to its park spot
    /// while it's down.
    func noteDiscovery(goneIDs: Set<CGWindowID>, returned: [HyprWindow]) {
        summonPending(returned)
        let returning = returned.filter { contains($0.windowID) }
        let rejoining = returning.filter { activeID != nil && scratchpad(of: $0.windowID) == activeID }
        let parking = returning.filter { activeID == nil || scratchpad(of: $0.windowID) != activeID }
        if !parking.isEmpty, let parkScreen = displayManager.screens.first {
            for w in parking { workspaceManager.hideInCorner(w, on: parkScreen) }
        }
        if !isVisible { return }
        let goneMembers = summonedIDs.intersection(goneIDs)
        let back = rejoining.filter { !summonedIDs.contains($0.windowID) }
        guard !goneMembers.isEmpty || !back.isEmpty else { return }

        let focusedGone = goneMembers.contains(focusController.lastFocusedID)
            || goneMembers.contains(focusBorder.trackedWindowID ?? 0)
        summonedIDs.subtract(goneMembers)
        for id in goneMembers { lastShownFrames.removeValue(forKey: id) }

        let screen = layerScreen()
        for w in back {
            summonedIDs.insert(w.windowID)
            if !isTiled(w.windowID), let screen {
                let base = workspaceManager.savedFloatingFrame(for: w.windowID) ?? w.frame ?? .zero
                if base != .zero {
                    lastShownFrames[w.windowID] = w.placeFloating(
                        carriedRect(base, to: displayManager.cgRect(for: screen)),
                        reason: "scratchpad return", on: screen, displayManager: displayManager)
                }
            }
            w.raise()
        }

        if summonedIDs.isEmpty {
            // every member closed: nothing left to show
            workspaceManager.visibleScratchpad = nil
            lastShownFrames = [:]
            shownScreen = nil
            updatePositionCache()
            refocusUnderCursor()
            hyprLog(.notice, .lifecycle, "scratchpad: last member closed — layer dropped")
            return
        }
        retileLayer()
        if focusedGone { refocusMember(reason: "scratchpad-member-closed") } else { restackLayer() }
        updatePositionCache()
        hyprLog(.notice, .lifecycle, "scratchpad: members gone=\(goneMembers.sorted()) back=\(back.map(\.windowID).sorted()) — layer re-laid")
    }

    /// A key press is waiting on its apps: a window of theirs that comes
    /// back brings the layer up, a stray among them first joins it.
    private func summonPending(_ returned: [HyprWindow]) {
        guard let pending = pendingSummon else { return }
        guard pending.until > Date() else {
            pendingSummon = nil
            return
        }
        let arriving = returned.filter {
            !$0.isQuickLookPanel && !stateCache.hiddenWindowIDs.contains($0.windowID)
                && (scratchpad(of: $0.windowID) == pending.id || homeScratchpad($0.windowID) == pending.id)
        }
        guard let first = arriving.first else { return }
        if activeID == pending.id {
            // up already: a stray joins it here, a member rejoins below
            for w in arriving where scratchpad(of: w.windowID) != pending.id {
                adoptPinned(w, into: pending.id, summon: true, reason: "scratchpad key")
            }
            return
        }
        for w in arriving where scratchpad(of: w.windowID) != pending.id {
            enroll(w, into: pending.id, reason: "scratchpad key")
        }
        hyprLog(.notice, .lifecycle, "scratchpad key: \(arriving.map(\.windowID).sorted()) came back — showing \(pending.id)")
        show(pending.id, focusing: first.windowID)
    }

    /// Windows assigned to `scratchpad`, parked ones included.
    func members(of scratchpad: ScratchpadID) -> Set<CGWindowID> {
        workspaceManager.windowIDs(onWorkspace: scratchpad.workspace)
    }
    /// Windows assigned to any scratchpad.
    var allMembers: Set<CGWindowID> {
        Set(workspaceManager.allWindowWorkspaces().filter { ScratchpadID.isScratchpad($0.value) }.keys)
    }
    /// The scratchpad this window is assigned to, nil for none.
    func scratchpad(of id: CGWindowID) -> ScratchpadID? {
        workspaceManager.workspaceFor(id).flatMap { ScratchpadID(workspace: $0) }
    }
    /// In any scratchpad.
    func contains(_ id: CGWindowID) -> Bool {
        scratchpad(of: id) != nil
    }
    func isSummoned(_ id: CGWindowID) -> Bool { summonedIDs.contains(id) }

    /// A member's native tab switched: the shown tab is the member now, in
    /// the same place and the same turn. Nothing is re-laid or raised.
    func noteTabSwitch(from hiddenID: CGWindowID, to shownID: CGWindowID) {
        if summonedIDs.remove(hiddenID) != nil { summonedIDs.insert(shownID) }
        if let frame = lastShownFrames.removeValue(forKey: hiddenID) { lastShownFrames[shownID] = frame }
        for (scratchpad, order) in mruOrder where order.contains(hiddenID) {
            mruOrder[scratchpad] = order.filter { $0 != shownID }.map { $0 == hiddenID ? shownID : $0 }
        }
    }
    /// Owns a member of the scratchpad that is up.
    func ownsPID(_ pid: pid_t) -> Bool {
        guard let active = activeID else { return false }
        return stateCache.windowOwners.contains { $0.value == pid && scratchpad(of: $0.key) == active }
    }
    /// A member is tiled when it's in a scratchpad and NOT in the floating
    /// set — no separate membership set, tiled-ness is derived state.
    private func isTiled(_ id: CGWindowID) -> Bool {
        contains(id) && !stateCache.floatingWindowIDs.contains(id)
    }

    init(workspaceManager: WorkspaceManager,
         stateCache: WindowStateCache,
         accessibility: AccessibilityManager,
         displayManager: DisplayManager,
         tilingEngine: TilingEngine,
         focusController: FocusStateController,
         focusBorder: FocusBorder,
         suppressions: SuppressionRegistry) {
        self.workspaceManager = workspaceManager
        self.stateCache = stateCache
        self.accessibility = accessibility
        self.displayManager = displayManager
        self.tilingEngine = tilingEngine
        self.focusController = focusController
        self.focusBorder = focusBorder
        self.suppressions = suppressions
    }

    // MARK: - toggle / show / hide

    func toggle(_ id: ScratchpadID) {
        if activeID == id { hide(reason: .toggle) } else { show(id) }
    }

    /// A custom scratchpad's key. Up: put it away. Otherwise every app of
    /// it is left with a window on screen: strays come back, the layer
    /// shows, and apps with no usable window are revived. With nothing to
    /// show yet, the layer comes up when the first window arrives.
    func pressKey(_ id: ScratchpadID) {
        guard id.ownsWholeApps, scratchpadExists(id) else {
            NSSound.beep()
            hyprLog(.notice, .lifecycle, "scratchpad key: \(id) does not exist")
            return
        }
        if activeID == id {
            pendingSummon = nil
            hide(reason: .toggle)
            return
        }
        let name = scratchpadName(id)
        var states: [String: ScratchpadAppState] = [:]
        let apps = scratchpadApps(id).map { bundleID -> (bundleID: String, state: ScratchpadAppState) in
            let state = appState(bundleID)
            states[bundleID] = state
            return (bundleID, state)
        }
        let plan = ScratchpadKeyPlan.plan(isUp: false, apps: apps)
        hyprLog(.notice, .lifecycle, "scratchpad key: \(id) apps=\(apps.map { "\($0.bundleID):\($0.state)" }) → \(plan)")
        switch plan {
        case .putAway:
            hide(reason: .toggle)
        case .noApps:
            NSSound.beep()
            showHUD(name.uppercased(), "No apps", "Add one in Settings → Workspaces", true)
        case .summonNow(let revive):
            summonWithStrays(id)
            guard !revive.isEmpty else { return }
            // a revived app's window that comes back joins the layer
            pendingSummon = (id, Date().addingTimeInterval(Self.pendingSummonSec))
            for bundleID in revive { reviveApp(bundleID, states[bundleID] ?? .notRunning) }
        case .reviveAndWait(let revive):
            let opening = revive.first.map(appName) ?? name
            if let pending = pendingSummon, pending.id == id, pending.until > Date() {
                // a second press while waiting only says so again
                showHUD(name.uppercased(), "Opening \(opening)…", nil, false)
                return
            }
            // one layer up at a time: the other one goes now, this one
            // comes up with its first window
            if isVisible { hide(reason: .toggle) }
            pendingSummon = (id, Date().addingTimeInterval(Self.pendingSummonSec))
            showHUD(name.uppercased(), "Opening \(opening)…", nil, false)
            for bundleID in revive { reviveApp(bundleID, states[bundleID] ?? .notRunning) }
        }
    }

    /// Bring back the scratchpad's strays, then show it. One retile, so a
    /// workspace a stray left closes its gap once. One AX walk serves both:
    /// the position cache keeps only visible windows, and a stray can sit on
    /// a hidden workspace.
    private func summonWithStrays(_ id: ScratchpadID) {
        let windows = accessibility.getAllWindows()
        let strays = self.strays(of: id, in: windows)
        guard !strays.isEmpty else {
            show(id, windows: windows)
            return
        }
        hyprLog(.notice, .lifecycle, "scratchpad key: strays \(strays.map(\.windowID)) back to \(id)")
        retile({ [weak self] in
            guard let self else { return }
            for w in strays { enroll(w, into: id, reason: "scratchpad key") }
        }, { [weak self] in
            self?.show(id, windows: windows)
        })
    }

    /// Windows of a custom scratchpad's apps, out of `windows`, that are
    /// somewhere else: on a workspace (a hidden one, or a disabled monitor,
    /// too) or in another scratchpad. Hidden windows, pop-ups, previews and
    /// windows discovery does not know yet are left where they are.
    func strays(of id: ScratchpadID, in windows: [HyprWindow]) -> [HyprWindow] {
        guard id.ownsWholeApps else { return [] }
        return windows.filter { w in
            let wid = w.windowID
            return !w.isQuickLookPanel
                && stateCache.knownWindowIDs.contains(wid)
                && !stateCache.hiddenWindowIDs.contains(wid)
                && !stateCache.popupWindowIDs.contains(wid)
                && scratchpad(of: wid) != id
                && homeScratchpad(wid) == id
        }.sorted { $0.windowID < $1.windowID }
    }

    /// Bring `id`'s layer up. One layer is up at a time: with another one up,
    /// that one parks and this one takes the scrim it leaves.
    func show(_ id: ScratchpadID, focusing preferredID: CGWindowID? = nil, windows: [HyprWindow]? = nil) {
        if let active = activeID, active == id {
            if let preferredID, let w = stateCache.cachedWindows[preferredID] {
                w.focus()
                noteFocus(preferredID)
                focusController.recordFocus(preferredID, reason: "scratchpad-refocus")
            }
            return
        }
        let ids = members(of: id)
        // one walk serves the swap's park and the show
        let allWindows = ids.isEmpty ? [] : (windows ?? accessibility.getAllWindows())
        var windowsByID: [CGWindowID: HyprWindow] = [:]
        for w in allWindows where ids.contains(w.windowID) {
            windowsByID[w.windowID] = w
        }
        // minimized / app-hidden members are absent from AX — they stay
        // parked members but don't join the summoned set. with none left
        // the scrim would come up over nothing
        guard !windowsByID.isEmpty else {
            // the layer that is up, if any, stays
            NSSound.beep()
            hyprLog(.notice, .lifecycle, "scratchpad toggle: \(id) has \(ids.count) members, none on screen — nothing to show")
            return
        }
        // a wait for another scratchpad is over: this one is up now
        if pendingSummon?.id != id { pendingSummon = nil }
        let swappedFrom = activeID
        // a swap parks the layer that is up only after this one is lit
        // above the scrim, so no frame shows the scrim with nothing on it.
        // its frames are saved now, while its show state is still here
        var parkAfterSwap: [HyprWindow] = []
        if let swappedFrom {
            parkAfterSwap = savePlacements(of: swappedFrom, windows: allWindows)
            hyprLog(.notice, .lifecycle, "scratchpad swap: \(swappedFrom) → \(id)")
        }
        suppressions.suppress(.workspaceTransition, for: SuppressionDelay.transition)
        suppressions.suppress(.activationSwitch, for: SuppressionDelay.activationSwitch)
        suppressions.suppress(.mouseFocus, for: SuppressionDelay.mouseFocus)
        // a swap keeps the window from before the first layer. the one
        // focused now is a member of the layer about to park
        if swappedFrom == nil { focusBeforeShow = focusController.lastFocusedID }
        shownAt = ProcessInfo.processInfo.systemUptime
        workspaceManager.visibleScratchpad = id

        // ordering is load-bearing: within the normal level, stacking is
        // recency, so the scrim must be above the tiles before the members
        // are raised above the scrim. fine that summonedIDs isn't populated
        // yet — the scrim needs no member rects. on a swap the scrim is
        // already above the tiles, and raising it again would put it over
        // the layer that is still lit
        if swappedFrom == nil { raiseScrim() }

        summonedIDs = Set(windowsByID.keys)
        var order = (mruOrder[id] ?? []).filter { windowsByID[$0] != nil }
        for member in windowsByID.keys.sorted() where !order.contains(member) { order.append(member) }
        mruOrder[id] = order
        if let preferredID, order.contains(preferredID) { noteFocus(preferredID) }

        // the monitor the layer lives on for this show. tiled region and
        // retiles key off this; captured now so a later cursor move doesn't
        // move the region out from under the tree.
        let targetScreen = screenUnderCursor() ?? displayManager.screens.first
        shownScreen = targetScreen
        let targetRect = targetScreen.map { displayManager.cgRect(for: $0) }

        // tile the tiled members first — the engine's setFrames ARE the unpark.
        // done before the floating raise loop so the region rects are fresh.
        // rejects (no fitting slot — layer tree full or window min-size too
        // big for the region) fall back to floating members BEFORE the
        // floating placement loop below, which then places them from their
        // saved free-form frame.
        let tiledRegionRect = targetScreen.map { tiledRegion(on: $0) }
        if let targetScreen, let tiledRegionRect {
            let tiledMembers = summonedIDs.filter { isTiled($0) }.compactMap { windowsByID[$0] }
            if !tiledMembers.isEmpty {
                let rejects = tilingEngine.tileScratchpad(tiledMembers, id: id, screen: targetScreen,
                                                          in: tiledRegionRect)
                for w in rejects {
                    stateCache.setFloating(true, window: w)
                    hyprLog(.notice, .lifecycle, "scratchpad show: no slot for '\(w.title ?? "?")' (\(w.windowID)) — falls back to floating")
                }
            }
        }

        // place FLOATING members from the saved (intended) frame, not a live AX
        // read — reads lag the park write. tiled members skip setFrame (the
        // tile pass already placed them). unpark + raise back-to-front so the
        // MRU head lands on top; raise every summoned member either way.
        for member in activeMRU.reversed() {
            guard let w = windowsByID[member] else { continue }
            if !isTiled(member) {
                let base = workspaceManager.savedFloatingFrame(for: member) ?? w.frame ?? .zero
                workspaceManager.clearSavedFloatingFrame(for: member)
                if base != .zero {
                    let carried = targetRect.map { carriedRect(base, to: $0) } ?? base
                    lastShownFrames[member] = w.placeFloating(carried, reason: "scratchpad show",
                                                          on: targetScreen,
                                                          displayManager: displayManager)
                }
            }
            w.raise()
        }

        // bare AXRaise can't lift a background app's window above another
        // app's tiles on Tahoe — only app activation reorders across apps
        // (which is why Hypr+F used to rescue buried members one at a time).
        // activate every non-head member app back-to-front; head.focus()
        // below activates the head's app last so the MRU head ends frontmost.
        let headPID = activeMRU.first.flatMap { windowsByID[$0]?.ownerPID }
        var activatedPIDs = Set<pid_t>()
        for member in activeMRU.reversed() {
            guard let w = windowsByID[member] else { continue }
            let pid = w.ownerPID
            guard pid != headPID, !activatedPIDs.contains(pid) else { continue }
            activatedPIDs.insert(pid)
            // activation brings the app's main window forward. make that the
            // member, not one of the app's windows on the workspace behind
            w.makeMain()
            suppressions.expectActivation(of: pid)
            NSRunningApplication(processIdentifier: pid)?
                .activate(options: [.activateIgnoringOtherApps])
        }

        // record the engine's intended region rects for the summoned tiled
        // members — handleMouseDown containment and eject geometry read
        // lastShownFrames.
        if let targetScreen, let tiledRegionRect {
            let intended = tilingEngine.scratchpadTileRects(id: id, screen: targetScreen, in: tiledRegionRect)
            for member in summonedIDs where isTiled(member) {
                if let r = intended[member] { lastShownFrames[member] = r }
            }
        }

        if let headID = activeMRU.first, let head = windowsByID[headID] {
            head.focus()
            focusController.recordFocus(headID, reason: "scratchpad-show")
            updateFocusBorder(head)
        }
        if swappedFrom != nil {
            // lift this layer above the scrim now, not on the first settle
            // pass, then park the one it replaces
            settleScrimBelowMembers()
            if let parkScreen = displayManager.screens.first {
                for w in parkAfterSwap { workspaceManager.hideInCorner(w, on: parkScreen) }
            }
        }
        updatePositionCache()
        hyprLog(.notice, .lifecycle, "scratchpad shown (\(summonedIDs.count) windows)\(id.isMain ? "" : " id=\(id.workspace)")")

        // settle passes: activations land async, and orderFrontRegardless'd
        // scrim panels can beat even an activation reorder. repeatedly tuck
        // the scrim directly below the backmost member until the stack
        // converges — idempotent, own windows only, no activation churn.
        // the first pass lands right after head.focus() re-asserts (50 ms),
        // so a member left under the previously active app is lifted at once
        for delay in [0.07, 0.15, 0.45, 0.9] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.settleScrimBelowMembers()
            }
        }
    }

    func hide(reason: DismissReason) {
        // a window that comes back late must not bring a put-away layer up
        pendingSummon = nil
        guard let active = activeID else { return }
        suppressions.suppress(.workspaceTransition, for: SuppressionDelay.transition)
        parkActiveLayer(active, windows: accessibility.getAllWindows())
        workspaceManager.visibleScratchpad = nil
        updatePositionCache()
        if reason == .toggle, focusBeforeShow != 0 {
            if contains(focusBeforeShow) {
                // it went into a scratchpad since (the show adopted it), so
                // it is parked now. keystrokes must not go off screen
                hyprLog(.notice, .focus, "scratchpad dismiss: pre-show window \(focusBeforeShow) is parked — focus under the cursor")
                refocusUnderCursor()
            } else if let prev = stateCache.cachedWindows[focusBeforeShow] {
                prev.focusWithoutRaise()
                focusController.recordFocus(focusBeforeShow, reason: "scratchpad-dismiss")
                updateFocusBorder(prev)
            }
        }
        focusBeforeShow = 0
        hyprLog(.notice, .lifecycle, "scratchpad hidden (\(reason.rawValue))\(active.isMain ? "" : " id=\(active.workspace)")")
    }

    /// The parking half of `hide`: every member of `active` saves its frame
    /// and goes to the park corner, and the show-time state is cleared. The
    /// visible ID and the scrim are left to the caller.
    private func parkActiveLayer(_ active: ScratchpadID, windows: [HyprWindow]) {
        let parkScreen = displayManager.screens.first
        for w in savePlacements(of: active, windows: windows) {
            if let parkScreen { workspaceManager.hideInCorner(w, on: parkScreen) }
        }
    }

    /// The frame-saving half of `parkActiveLayer`: every member of `active`
    /// in `windows` saves where it is, and the show-time state is cleared.
    /// Returns the members to park.
    private func savePlacements(of active: ScratchpadID, windows: [HyprWindow]) -> [HyprWindow] {
        let ids = members(of: active)
        let parking = windows.filter { ids.contains($0.windowID) }
        for w in parking { savePlacement(w) }
        summonedIDs = []
        lastShownFrames = [:]
        shownScreen = nil
        return parking
    }

    // MARK: - homes

    /// A custom scratchpad owns every window of its apps, so a window may
    /// not stay in one its app no longer lives in: the app was taken out,
    /// moved elsewhere, or the scratchpad was deleted. An app that moved to
    /// another scratchpad takes its windows there, parked. Any other window
    /// is released onto the workspace under the cursor, in one retile. A
    /// layer that loses a window is put away first. Main is never
    /// reconciled: unpinning an app from it leaves its windows where they are.
    func reconcileHomes() {
        let leaving = allMembers.filter { id in
            guard let current = scratchpad(of: id), current.ownsWholeApps else { return false }
            return homeScratchpad(id) != current
        }
        guard !leaving.isEmpty else { return }
        if let active = activeID, leaving.contains(where: { scratchpad(of: $0) == active }) {
            hide(reason: .workspaceAction)
        }
        // the position cache keeps only visible windows, and a parked
        // member is not one
        let walked = Dictionary(accessibility.getAllWindows().map { ($0.windowID, $0) },
                                uniquingKeysWith: { first, _ in first })
        let windowFor = { (id: CGWindowID) in walked[id] ?? self.stateCache.cachedWindows[id] }
        var strays: [CGWindowID] = []
        for id in leaving.sorted() {
            guard let target = homeScratchpad(id) else {
                strays.append(id)
                continue
            }
            moveHome(id, window: windowFor(id), to: target)
        }
        guard !strays.isEmpty else { return }
        guard let screen = releaseScreen() else {
            hyprLog(.notice, .lifecycle, "scratchpad homes: no enabled screen — \(strays.sorted()) stay")
            return
        }
        let workspace = workspaceManager.workspaceForScreen(screen)
        let screenRect = displayManager.cgRect(for: screen)
        var placed: [(HyprWindow, CGRect)] = []
        retile({ [weak self] in
            guard let self else { return }
            for id in strays.sorted() {
                tilingEngine.removeWindowID(id)
                forgetMRU(id)
                let window = windowFor(id)
                let hidden = stateCache.hiddenWindowIDs.contains(id)
                let floats = window.map(isNeverTile) ?? stateCache.floatingWindowIDs.contains(id)
                let saved = workspaceManager.savedFloatingFrame(for: id)
                workspaceManager.assignWindow(id, toWorkspace: workspace)
                // a hidden window keeps its state and comes back on the
                // workspace like any other
                guard !hidden, let window else { continue }
                if floats {
                    stateCache.setFloating(true, window: window)
                    if let base = saved ?? window.frame {
                        placed.append((window, carriedRect(base, to: screenRect)))
                    }
                } else {
                    stateCache.setFloating(false, window: window)
                }
                workspaceManager.clearSavedFloatingFrame(for: id)
            }
        }, { [weak self] in
            guard let self else { return }
            for (window, frame) in placed {
                window.placeFloating(frame, reason: "scratchpad release", on: screen, displayManager: displayManager)
            }
            updatePositionCache()
        })
        hyprLog(.notice, .lifecycle, "scratchpad homes: released \(strays.sorted()) → ws\(workspace)")
    }

    /// A member whose app moved to another scratchpad goes there: parked,
    /// or into the layer when that one is up. A hidden one keeps its state
    /// and parks with the new scratchpad when it comes back.
    private func moveHome(_ id: CGWindowID, window: HyprWindow?, to target: ScratchpadID) {
        guard let window, !stateCache.hiddenWindowIDs.contains(id) else {
            tilingEngine.removeWindowID(id)
            forgetMRU(id)
            workspaceManager.assignWindow(id, toWorkspace: target.workspace)
            hyprLog(.notice, .lifecycle, "scratchpad homes: hidden \(id) → \(target)")
            return
        }
        adoptPinned(window, into: target, summon: activeID == target, reason: "scratchpad homes")
    }

    /// The screen released windows land on: the cursor's, else the first
    /// one that is not disabled.
    private func releaseScreen() -> NSScreen? {
        if let screen = screenUnderCursor(), !workspaceManager.isMonitorDisabled(screen) { return screen }
        return displayManager.screens.first { !workspaceManager.isMonitorDisabled($0) }
    }

    /// Save the live frame when trustworthy, fall back to the frame we
    /// placed at show time when the AX read is still stale (the off-screen
    /// guard in saveFloatingFrame rejects park-corner reads), then park.
    private func savePlacement(_ w: HyprWindow) {
        let id = w.windowID
        // tiled member: the tile slot is transient — its savedFloatingFrame
        // still holds the pre-tile free-form frame for toggle-back, so DON'T
        // overwrite it with the slot rect. re-show re-tiles from the layer's tree,
        // not from savedFloatingFrame. just park it.
        if !isTiled(id) {
            workspaceManager.saveFloatingFrame(w)
            if workspaceManager.savedFloatingFrame(for: id) == nil,
               let intended = lastShownFrames[id] {
                workspaceManager.setSavedFloatingFrame(intended, for: id)
            }
        }
    }

    // MARK: - send / eject

    /// Hypr+Shift+S. Symmetric toggle: sends the focused window into the
    /// scratchpad, or — on a window that's already summoned — takes it back
    /// out into tiling. Shift+S and Shift+N are the only exits; Hypr+T
    /// never removes membership. The scratchpad is a place windows go and
    /// return from, not a hold pen.
    func sendFocusedWindow() {
        guard let focused = currentFocusedWindow() else {
            NSSound.beep()
            return
        }
        let id = focused.windowID
        // a preview always floats and never joins the layer's tree
        guard !focused.isQuickLookPanel else {
            NSSound.beep()
            return
        }
        let location: ScratchpadSend.Location = scratchpad(of: id).map { .scratchpad($0) } ?? .workspace
        let plan = ScratchpadSend.plan(location: location, isSummoned: isSummoned(id),
                                       home: homeScratchpad(id).map(AppHome.scratchpad))
        let target: ScratchpadID
        switch plan {
        case .eject:
            _ = ejectFocusedWindow()
            return
        case .refuse:
            // parked member (layer hidden, or minimized through a show) —
            // already where it belongs
            NSSound.beep()
            return
        case .goHome(let home):
            sendHome(focused, to: home)
            return
        case .enter(let scratchpad):
            target = scratchpad
        }
        let entryMode = Self.entryMode(isExistingMember: false,
                                       tileByDefault: tileNewMembers && !isNeverTile(focused))
        let frameBeforeSend = focused.frame
        let wasFloating = stateCache.floatingWindowIDs.contains(id)
        let sourceScreen = displayManager.screen(for: focused) ?? screenUnderCursor()
        let sourceWs = sourceScreen.flatMap { screen -> Int? in
            workspaceManager.isMonitorDisabled(screen) ? nil : workspaceManager.workspaceForScreen(screen)
        }
        retile({ [weak self] in
            guard let self else { return }
            if !wasFloating, let ws = sourceWs {
                tilingEngine.removeWindow(focused, fromWorkspace: ws)
            }
            workspaceManager.assignWindow(id, toWorkspace: target.workspace)
            if entryMode == .tiled {
                // tile-by-default: the member enters the layer tree. save
                // the pre-send frame first — it's the restore target for a
                // later tiled→floating toggle (and the placement fallback
                // if the tile is rejected).
                saveFreeFormFrame(focused, fallback: frameBeforeSend)
                stateCache.setFloating(false, window: focused)
                if activeID == target {
                    summonedIDs.insert(id)
                    if !tileIntoVisibleLayer(focused) {
                        // no fitting slot — stays a floating member
                        stateCache.setFloating(true, window: focused)
                        if let f = frameBeforeSend { lastShownFrames[id] = f }
                        hyprLog(.notice, .lifecycle, "scratchpad send: no slot for '\(focused.title ?? "?")' (\(id)) — floating instead")
                    }
                } else if let screen = displayManager.screens.first {
                    // parked as a tiled member; the next show() tiles it
                    workspaceManager.hideInCorner(focused, on: screen)
                }
            } else {
                stateCache.setFloating(true, window: focused)
                if activeID == target {
                    summonedIDs.insert(id)
                    if let f = frameBeforeSend { lastShownFrames[id] = f }
                } else {
                    saveFreeFormFrame(focused, fallback: frameBeforeSend)
                    if let screen = displayManager.screens.first {
                        workspaceManager.hideInCorner(focused, on: screen)
                    }
                }
            }
            noteFocus(id)
        }, { [weak self] in
            guard let self else { return }
            if activeID == target {
                focused.raise()
                focusController.recordFocus(id, reason: "scratchpad-send")
            } else {
                if let frameBeforeSend {
                    focusBorder.flashInfo(message: sendBanner(target), around: frameBeforeSend,
                                          windowID: id)
                }
                refocusUnderCursor()
            }
            updatePositionCache()
        })
        hyprLog(.notice, .lifecycle, "sent '\(focused.title ?? "?")' (\(id)) to \(target)")
    }

    /// The banner a send shows: "→ scratchpad" for main, "→ <Name>" for a
    /// custom one.
    func sendBanner(_ target: ScratchpadID) -> String {
        "→ \(scratchpadName(target))"
    }

    /// Hypr+Shift+S on a member that is up in a scratchpad its app does not
    /// live in: it goes home, parked, with the banner. The layer stays up
    /// while it has members.
    private func sendHome(_ window: HyprWindow, to target: ScratchpadID) {
        let id = window.windowID
        let frame = lastShownFrames[id] ?? window.frame
        adoptPinned(window, into: target, summon: false, reason: "send home")
        if let frame {
            focusBorder.flashInfo(message: sendBanner(target), around: frame, windowID: id)
        }
        if isVisible { refocusMember(reason: "scratchpad-send-home") }
        updatePositionCache()
        hyprLog(.notice, .lifecycle, "sent '\(window.title ?? "?")' (\(id)) home to \(target)")
    }

    /// Leave the scratchpad for good — dismiss the layer and tile the
    /// focused member into the workspace visible on the monitor it sits
    /// on. The exit behind Hypr+Shift+S, and the first step of a
    /// move-to-workspace out of the scratchpad. Returns false when the
    /// focused window isn't an ejectable summoned member.
    func ejectFocusedWindow() -> Bool {
        guard let active = activeID,
              let focused = currentFocusedWindow(),
              isSummoned(focused.windowID) else { return false }
        let id = focused.windowID
        let rect = lastShownFrames[id] ?? focused.frame
        let screen = rect.flatMap { displayManager.screen(at: CGPoint(x: $0.midX, y: $0.midY)) }
            ?? screenUnderCursor()
        guard let screen, !workspaceManager.isMonitorDisabled(screen) else { return false }
        let targetWs = workspaceManager.workspaceForScreen(screen)

        // tiled member: pull it out of the layer's tree before reassigning,
        // else a ghost node lingers in the layer tree after the eject.
        if isTiled(id) {
            tilingEngine.removeWindow(focused, fromWorkspace: active.workspace)
        }

        // a floating member of a never-tile app leaves the layer floating
        let staysFloating = isNeverTile(focused)

        // drop membership first so hide() parks only the remaining members
        summonedIDs.remove(id)
        forgetMRU(id)
        lastShownFrames.removeValue(forKey: id)
        workspaceManager.clearSavedFloatingFrame(for: id)
        workspaceManager.assignWindow(id, toWorkspace: targetWs)
        hide(reason: .workspaceAction)

        retile({ [weak self] in
            guard let self, !staysFloating else { return }
            stateCache.setFloating(false, window: focused)
        }, { [weak self] in
            guard let self else { return }
            focused.focusWithoutRaise()
            focusController.recordFocus(id, reason: "scratchpad-eject")
            updateFocusBorder(focused)
            updatePositionCache()
        })
        hyprLog(.notice, .lifecycle, "scratchpad: ejected '\(focused.title ?? "?")' (\(id)) → ws\(targetWs)")
        return true
    }

    /// Hypr+T on a summoned member: toggle it between floating and
    /// tiled-within-the-layer. Membership is untouched either way — the
    /// member stays in its scratchpad. Returns true when the focused window was a
    /// summoned member and the toggle was handled (including a rejected
    /// float→tile, which flashes rather than changing state).
    func toggleTilingOfFocusedMember() -> Bool {
        guard let active = activeID,
              let focused = currentFocusedWindow(),
              isSummoned(focused.windowID) else { return false }
        let id = focused.windowID
        guard let screen = layerScreen() else { return false }

        if isTiled(id) {
            // tiled → floating: pull it out of the layer's tree, restore the
            // pre-tile free-form frame, then close the gap left behind.
            tilingEngine.removeWindow(focused, fromWorkspace: active.workspace)
            stateCache.setFloating(true, window: focused)
            let full = displayManager.cgRect(for: screen)
            let base = workspaceManager.savedFloatingFrame(for: id) ?? focused.frame ?? .zero
            if base != .zero {
                lastShownFrames[id] = focused.placeFloating(carriedRect(base, to: full),
                                                            reason: "scratchpad untile",
                                                            on: screen,
                                                            displayManager: displayManager)
            }
            retileLayer()
            focused.raise()
            focused.focus()
            focusController.recordFocus(id, reason: "scratchpad-untile")
            updateFocusBorder(focused)
            noteFocus(id)
            updatePositionCache()
            hyprLog(.notice, .lifecycle, "scratchpad: untiled '\(focused.title ?? "?")' (\(id)) → floating")
            noteManualChoice(id, true)
            return true
        }

        // no rule refuses this: the user asked to tile this window here

        // floating → tiled. save the current free-form frame first so the
        // reverse toggle restores it (belt-and-suspenders: fall back to the
        // live frame when the off-screen guard in saveFloatingFrame refuses).
        saveFreeFormFrame(focused, fallback: focused.frame)
        stateCache.setFloating(false, window: focused)

        if !tileIntoVisibleLayer(focused) {
            // layer tree is full — revert to floating and flash. deliberately
            // a scratchpad reject must never route into adopt.
            stateCache.setFloating(true, window: focused)
            if let f = focused.frame {
                focusBorder.flashError(around: f, windowID: id)
            } else {
                NSSound.beep()
            }
            hyprLog(.notice, .lifecycle, "scratchpad: tile rejected (layer full) for '\(focused.title ?? "?")' (\(id)) — stays floating")
            return true
        }
        focused.focus()
        focusController.recordFocus(id, reason: "scratchpad-tile")
        updateFocusBorder(focused)
        noteFocus(id)
        updatePositionCache()
        hyprLog(.notice, .lifecycle, "scratchpad: tiled '\(focused.title ?? "?")' (\(id)) into layer")
        noteManualChoice(id, false)
        return true
    }

    /// Hypr+Shift+T while the layer is up: rotate focus across the summoned
    /// members only (stable id order — MRU is not reshuffled by cycling).
    func cycleSummoned() {
        guard isVisible else { return }
        let order = summonedIDs.sorted().filter { stateCache.cachedWindows[$0] != nil }
        guard !order.isEmpty else { return }
        let idx = order.firstIndex(of: focusController.lastFocusedID)
            .map { ($0 + 1) % order.count } ?? 0
        guard let w = stateCache.cachedWindows[order[idx]] else { return }
        w.focus()
        focusController.recordFocus(order[idx], reason: "scratchpad-cycle")
        updateFocusBorder(w)
    }

    // MARK: - dismissal triggers (wired from WindowManager)

    /// Global left-mouse-down while visible: a click inside a summoned
    /// member keeps the layer (and bumps MRU); anything else dismisses in
    /// the same runloop tick so the click lands on the tile it was aimed
    /// at. Containment is judged against the placed frame as well as the
    /// live read — right after show() the live read still lags.
    /// `pressedAt` is the event's timestamp.
    func handleMouseDown(atCG point: CGPoint, synthetic: Bool, pressedAt: TimeInterval) {
        guard isVisible else { return }
        // HyprMac's own clicks (hover focus) are never the user leaving.
        // a real click outside is, even during the show grace: the scrim
        // lets it through, and the window it lands on would take focus
        // with the layer still up
        guard !synthetic else { return }
        // a stalled main thread hears the dock click after the show it caused
        if ScratchpadPress.predatesShow(pressedAt: pressedAt, shownAt: shownAt) {
            hyprLog(.notice, .lifecycle, String(format: "scratchpad: press %.3f s before the show — not a click outside",
                                                shownAt - pressedAt))
            return
        }
        for id in summonedIDs {
            if let f = stateCache.cachedWindows[id]?.frame, f.contains(point) {
                noteFocus(id)
                return
            }
            if let f = lastShownFrames[id], f.contains(point) {
                noteFocus(id)
                return
            }
        }
        hide(reason: .clickOutside)
    }

    /// App activation while visible. Member apps and our own process keep
    /// the layer; anything else past the show-grace window dismisses it
    /// (Cmd-Tab, Dock click).
    func noteAppActivation(pid: pid_t, bundleID: String?) {
        guard let active = activeID else { return }
        guard pid != ProcessInfo.processInfo.processIdentifier else { return }
        guard bundleID != "com.apple.dock" else { return }
        // a custom scratchpad's app that is still launching owns no window
        // in the layer yet, and its launch takes longer than the grace
        let activeApps = active.ownsWholeApps ? Set(scratchpadApps(active)) : []
        guard !ScratchpadActivation.keepsLayer(ownsMember: ownsPID(pid), bundleID: bundleID,
                                              active: active, activeApps: activeApps) else {
            // a member app came forward, possibly with one of its windows
            // from the workspace behind
            restackLayer()
            return
        }
        guard ProcessInfo.processInfo.systemUptime - shownAt > showGraceSec else { return }
        hide(reason: .activationChange)
    }

    /// Discovery forgot this id. Called after WorkspaceManager
    /// dropped the assignment, so `members(of:)` already excludes it.
    func forget(_ id: CGWindowID) {
        let wasSummoned = summonedIDs.contains(id)
        forgetMRU(id)
        summonedIDs.remove(id)
        lastShownFrames.removeValue(forKey: id)
        // sweep the id from the layer's tree in case it was a tiled member. safe
        // and idempotent — a no-op when `ActionDispatcher.applyChanges` or
        // `WindowManager.forgetApp` already removed it.
        tilingEngine.removeWindowID(id)
        if isVisible && summonedIDs.isEmpty {
            workspaceManager.visibleScratchpad = nil
            lastShownFrames = [:]
            shownScreen = nil
            updatePositionCache()
            refocusUnderCursor()
            hyprLog(.notice, .lifecycle, "scratchpad: last summoned member gone — layer dropped")
        } else if isVisible && wasSummoned {
            // a tiled member may have died — close the gap in the layer tree.
            retileLayer()
            // the focused member closed: focus the next member before macOS
            // promotes the app's next window, which may sit under the scrim
            if focusController.lastFocusedID == id || focusBorder.trackedWindowID == id {
                refocusMember(reason: "scratchpad-member-gone")
            }
            updatePositionCache()
        }
    }

    func noteFocus(_ id: CGWindowID) {
        guard let scratchpad = scratchpad(of: id) else { return }
        var order = mruOrder[scratchpad] ?? []
        order.removeAll { $0 == id }
        order.insert(id, at: 0)
        mruOrder[scratchpad] = order
    }

    /// Drop `id` from every scratchpad's MRU. Its assignment may already be
    /// gone, so its own scratchpad can't be asked.
    private func forgetMRU(_ id: CGWindowID) {
        for (scratchpad, order) in mruOrder where order.contains(id) {
            mruOrder[scratchpad] = order.filter { $0 != id }
        }
    }

    // MARK: - helpers

    /// Find the backmost summoned member in the live level-0 z-order and
    /// order the scrim panels directly below it: members lit above the
    /// scrim, tiles dimmed below — regardless of who won the raise races.
    private func settleScrimBelowMembers() {
        guard isVisible, !summonedIDs.isEmpty else { return }
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
                as? [[String: Any]] else { return }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var backmost: CGWindowID?
        // managed windows of a regular workspace seen so far, front to back.
        // one that overlaps a member further down is on top of it, and the
        // scrim, tucked under the backmost member, would leave it lit there
        var above: [(id: CGWindowID, bounds: CGRect)] = []
        var covered: [CGWindowID: [CGWindowID]] = [:]
        for w in info {
            guard let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
                  let id = (w[kCGWindowNumber as String] as? CGWindowID).map(AlertHosts.shared.managedID),
                  let pid = (w[kCGWindowOwnerPID as String] as? Int).map(pid_t.init),
                  pid != ownPID else { continue }
            let bounds = (w[kCGWindowBounds as String] as? NSDictionary)
                .flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) } ?? .zero
            // front→back list: the last summoned id seen is the backmost
            if summonedIDs.contains(id) {
                backmost = id
                let over = above.filter { $0.bounds.intersects(bounds) }.map(\.id)
                if !over.isEmpty { covered[id] = over }
            } else if let ws = workspaceManager.workspaceFor(id), !ScratchpadID.isScratchpad(ws) {
                // unmanaged windows (a member app's settings panel, system
                // panels) are left where they are
                above.append((id, bounds))
            }
        }
        if !covered.isEmpty {
            let desc = covered.keys.sorted().map { "\($0) under \(covered[$0] ?? [])" }.joined(separator: ", ")
            hyprLog(.notice, .lifecycle, "scratchpad: \(desc) — raising members")
            raiseMembers()
            enforceFocus()
        }
        if let backmost { lowerScrimBelow(backmost) }
    }

    /// Raise every member back to front: tiled under floating, the most
    /// recent last within each. AXRaise only reorders another app's windows
    /// for the frontmost app, so while a non-member app is frontmost (the
    /// window under the cursor when the layer came up, say) the head's app
    /// is activated first. A member only its app's main window came forward
    /// with stays under that app until then.
    private func raiseMembers() {
        if let front = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           !memberPIDs.contains(front) {
            focusTarget?.focus()
        }
        let ordered = activeMRU.reversed().filter { summonedIDs.contains($0) }
        for id in ordered.filter({ isTiled($0) }) + ordered.filter({ !isTiled($0) }) {
            stateCache.cachedWindows[id]?.raise()
        }
    }

    /// Keystrokes belong to a member while the layer is up. An app can move
    /// focus on its own to one of its windows on the workspace behind
    /// (Cmd-`, a Dock click, a promoted window); pull it back to a member.
    /// Unmanaged windows (menus, panels, settings) are left alone.
    func enforceFocus() {
        guard isVisible, ProcessInfo.processInfo.systemUptime - shownAt > showGraceSec,
              let focused = accessibility.getFocusedWindow(),
              !summonedIDs.contains(focused.windowID),
              let ws = workspaceManager.workspaceFor(focused.windowID), !ScratchpadID.isScratchpad(ws) else { return }
        hyprLog(.notice, .focus, "scratchpad: focus escaped to '\(focused.title ?? "?")' (\(focused.windowID)) on ws\(ws)")
        refocusMember(reason: "scratchpad-focus-escaped")
    }

    /// Owners of the members on screen.
    private var memberPIDs: Set<pid_t> {
        Set(summonedIDs.compactMap { stateCache.windowOwners[$0] })
    }

    /// Re-run the stacking settle a few times. Activations and raises land
    /// asynchronously, so one pass can run before the reorder it answers.
    func restackLayer() {
        for delay in [0.05, 0.3, 0.8] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.settleScrimBelowMembers()
            }
        }
    }

    /// The monitor the tiled region and layer retiles key off. Prefers the
    /// screen captured at show time; falls back to the cursor's screen.
    private func layerScreen() -> NSScreen? {
        shownScreen ?? screenUnderCursor() ?? displayManager.screens.first
    }

    /// Inset layout rect for the tiled region on `screen`. The clamp
    /// guards a hand-edited config — an inset ≥ 0.5 would invert the rect.
    private func tiledRegion(on screen: NSScreen) -> CGRect {
        let full = displayManager.cgRect(for: screen)
        let inset = min(max(tiledRegionInset, 0), 0.4)
        return full.insetBy(dx: full.width * inset,
                            dy: full.height * inset)
    }

    /// Persist the window's free-form frame for a later summon/untile:
    /// prefer the live AX read (saveFloatingFrame's off-screen guard
    /// rejects park slivers), fall back to `fallback` when it refuses.
    private func saveFreeFormFrame(_ w: HyprWindow, fallback: CGRect?) {
        workspaceManager.saveFloatingFrame(w)
        if workspaceManager.savedFloatingFrame(for: w.windowID) == nil, let f = fallback {
            workspaceManager.setSavedFloatingFrame(f, for: w.windowID)
        }
    }

    /// Insert an already-non-floating summoned member into the visible
    /// layer's tree, re-lay the region, and refresh intended rects for
    /// every tiled member. Returns false when the tree has no fitting
    /// slot — the caller reverts the member to floating. Deliberately
    /// never routes into adopt (see tileScratchpad).
    private func tileIntoVisibleLayer(_ window: HyprWindow) -> Bool {
        guard let active = activeID, let screen = layerScreen() else { return false }
        let region = tiledRegion(on: screen)
        var tiledMembers = summonedIDs.filter { isTiled($0) }.compactMap { stateCache.cachedWindows[$0] }
        if !tiledMembers.contains(where: { $0.windowID == window.windowID }) {
            tiledMembers.append(window)
        }
        let rejects = tilingEngine.tileScratchpad(tiledMembers, id: active, screen: screen, in: region)
        if rejects.contains(where: { $0.windowID == window.windowID }) { return false }
        let intended = tilingEngine.scratchpadTileRects(id: active, screen: screen, in: region)
        for m in summonedIDs where isTiled(m) {
            if let r = intended[m] { lastShownFrames[m] = r }
        }
        return true
    }

    /// Live re-layout after a region-inset change from Settings. No-op
    /// while hidden — the next show() reads the new inset.
    func relayoutVisibleLayer() {
        guard isVisible else { return }
        retileLayer()
        updatePositionCache()
    }

    /// Re-run the layer's tree against its current tiled members and
    /// refresh `lastShownFrames` for the summoned tiled ids from the
    /// engine's intended rects. No-op when the layer isn't visible.
    private func retileLayer() {
        guard let active = activeID, let screen = layerScreen() else { return }
        let region = tiledRegion(on: screen)
        let tiledMembers: [HyprWindow] = summonedIDs
            .filter { isTiled($0) }
            .compactMap { stateCache.cachedWindows[$0] }
        tilingEngine.tileScratchpad(tiledMembers, id: active, screen: screen, in: region)
        syncTiledFrames()
    }

    /// Re-read the tiled members' slots after the engine re-laid the layer
    /// (a retile, swap, resize or split toggle). Click containment and the
    /// eject read `lastShownFrames`.
    func syncTiledFrames() {
        guard let active = activeID, let screen = layerScreen() else { return }
        let rects = tilingEngine.scratchpadTileRects(id: active, screen: screen, in: tiledRegion(on: screen))
        for id in summonedIDs where isTiled(id) {
            if let r = rects[id] { lastShownFrames[id] = r }
        }
    }

    /// Pure carry math on the intended rect: keep it when it already sits
    /// substantially on the target screen, otherwise clamp it in with size
    /// preserved. The orchestrator's floater carry keeps relative position
    /// instead.
    private func carriedRect(_ base: CGRect, to target: CGRect) -> CGRect {
        if base.isSubstantiallyVisible(on: target, threshold: 0.5) { return base }
        let width = min(base.width, target.width)
        let height = min(base.height, target.height)
        let x = max(target.minX, min(base.origin.x, target.maxX - width))
        let y = max(target.minY, min(base.origin.y, target.maxY - height))
        return CGRect(x: x, y: y, width: width, height: height)
    }
}
