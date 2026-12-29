// Discovery service: detects window-set changes between polls, mutates the
// window state cache for the lifecycle/classification half, and surfaces a
// `WindowChanges` value so the caller can apply the rest in one explicit
// pass.

import Cocoa

/// Single-cycle discovery delta returned by
/// `WindowDiscoveryService.computeChanges`.
///
/// The service updates its owned cache state — `knownWindowIDs`,
/// `hiddenWindowIDs`, `windowOwners`, `originalFrames`, plus
/// `floatingWindowIDs` for auto-float and `tiledPositions` /
/// `cachedWindows` pruning on the gone path. Everything else surfaces in
/// this struct so the caller can apply the engine, workspace, and focus
/// reactions in one explicit pass.
struct WindowChanges {
    /// Newly discovered windows. Cache state is already updated. The
    /// caller assigns each to a workspace, except for ids in
    /// `newOnDisabledMonitor` (those auto-floated with no slot).
    let newWindows: [HyprWindow]

    /// Subset of `newWindows` that opened on a disabled monitor. The
    /// caller skips workspace assignment for these.
    let newOnDisabledMonitor: Set<CGWindowID>

    /// Windows that came back from hidden state. Cache is already
    /// updated (removed from `hiddenWindowIDs`, re-added to
    /// `knownWindowIDs` and `windowOwners`); the caller's only follow-up
    /// is the retile that `needsRetile` will request.
    let returned: [HyprWindow]

    /// Windows that disappeared. Each id is either in
    /// `fullyForgottenIDs` (pid dead, or a Quick Look panel) or moved to
    /// `hiddenWindowIDs` (pid alive, app minimized or window closed but
    /// app still running).
    let goneIDs: Set<CGWindowID>

    /// Every id the service called `stateCache.forget(_:)` on this
    /// cycle. Includes pid-dead windows and Quick Look panels from the
    /// gone path, plus ids swept during stale-state reconciliation. The
    /// caller runs external cleanup for each: engine min-size memory,
    /// workspace assignment, focus + border + dim state.
    let fullyForgottenIDs: Set<CGWindowID>

    /// Windows whose physical screen no longer matches their recorded
    /// workspace's screen — typically a manual cross-monitor drag or a
    /// dock-click that raised the window on the wrong screen. The
    /// caller calls `workspaceManager.moveWindow` for each.
    let screenDrift: [(windowID: CGWindowID, fromWorkspace: Int, toWorkspace: Int)]

    /// `true` when the previously-focused window id is in `goneIDs`
    /// (whether moved to hidden or fully forgotten). The caller should
    /// re-focus a window under the cursor.
    let focusedWindowGone: Bool
    /// `true` when a guarded partial snapshot should be checked again soon
    /// instead of waiting for the slow reconcile timer.
    let requestsRecheck: Bool
    /// `true` when the cycle was skipped because the session is locked or
    /// the displays are asleep. The snapshot is not the desktop, so the
    /// caller does nothing else with it either.
    var heldForInterruption = false
    /// Subset of `returned` that AX confirmed as minimized or Cmd-H'd
    /// while hidden. Not an unreadable hide, and not a verified close.
    var returnedFromUserHide: Set<CGWindowID> = []
    /// Subset of `screenDrift`: a verified close whose app reused the id
    /// (Mail, Teams), back on screen while its recorded workspace is hidden.
    /// A pinned app's one goes to its pin instead of drifting.
    var reopenedOntoHiddenWorkspace: Set<CGWindowID> = []
    /// Windows auto-floated as not resizable that a re-check found
    /// resizable. The service cleared their floating flag; the retile
    /// tiles them like any other member of their workspace.
    var unfloated: Set<CGWindowID> = []
    /// Windows a title-decided rule floated once their title arrived. The
    /// service set their floating flag; the retile takes them out of their
    /// tree where they stand.
    var ruleFloated: Set<CGWindowID> = []
    /// Subset of `returned` that came back after a verified close: hidden
    /// as absent from its app's list, so never reserved (Teams keeps the id
    /// across a close and reopen). The caller places it like a new window.
    var reopenedAfterClose: Set<CGWindowID> = []
    /// Native tab switches: a window that left and the one of its app that
    /// took its frame. Neither side is in `goneIDs`, `newWindows` or
    /// `returned`. The cache half is done (the hidden tab is a ghost, the
    /// shown one known, with the hidden one's floating state); the caller
    /// hands over the workspace, the leaf and the focus.
    var tabSwitches: [TabSwitch] = []
    /// `true` when the focused window was a pop-up that closed. macOS has
    /// already handed the keyboard on, so the caller follows it and moves
    /// nothing (`focusedWindowGone` stays false).
    var focusedPopUpGone = false

    /// `true` when at least one observed change warrants a retile.
    /// Stale-state sweeps do not bump this — they are silent state
    /// hygiene with no visual consequence. A tab switch needs one only
    /// when the shown tab does not stand in the frame the hidden one had.
    var needsRetile: Bool {
        !newWindows.isEmpty || !goneIDs.isEmpty || !returned.isEmpty || !screenDrift.isEmpty
            || !unfloated.isEmpty || !ruleFloated.isEmpty || tabSwitches.contains { !$0.keepsFrame }
    }
}

/// Detects window-set changes between poll cycles.
///
/// Owns the lifecycle and classification half of `WindowStateCache`
/// mutation on the discovery path: new, returned, gone, hidden, fully
/// forgotten, plus auto-float of excluded apps and disabled-monitor
/// windows. Everything else — workspace assignment, tree mutation,
/// retile, focus reactions — is surfaced in `WindowChanges` and applied
/// by the caller.
///
/// The `@objc` notification handlers (app launch/terminate, app
/// hide/unhide) stay on `WindowManager` because they compose cache
/// updates with scheduling and per-app cleanup that does not belong on
/// this service.
///
/// Threading: main-thread only.
final class WindowDiscoveryService {

    private let stateCache: WindowStateCache
    private let accessibility: AccessibilityManager
    private let displayManager: DisplayManager
    private let workspaceManager: WorkspaceManager

    /// Resolves a process id to its bundle identifier. Injected so tests
    /// can swap a deterministic lookup; production uses
    /// `NSRunningApplication`.
    private let bundleIDForPID: (pid_t) -> String?
    private let isWindowSizeSettable: (HyprWindow) -> Bool?

    /// Consecutive cycles skipped by the mass-gone guard. Bounded so a
    /// genuine mass close is delayed, not deadlocked.
    private var massGoneSkips = 0

    /// Hidden ids that went gone via minimize / Cmd-H (or where AX
    /// couldn't tell). These keep their workspace on return — only ids
    /// that were verifiably CLOSED qualify for the recycled-id reopen
    /// reassignment, otherwise un-minimizing a hidden-ws window would
    /// teleport it to the foreground workspace.
    private var userHiddenIDs: Set<CGWindowID> = []

    /// Hidden ids AX confirmed as minimized or Cmd-H'd, without the
    /// unreadable guesses `userHiddenIDs` takes. Only these mark a return
    /// as the user's: a slow app's window that drops out of one walk must
    /// not pull the user to its workspace.
    private var minimizedOrAppHiddenIDs: Set<CGWindowID> = []

    /// Reserved hidden ids still asked about each cycle, one check per id.
    /// A reservation not in here is settled: AX said minimized, Cmd-H'd or
    /// listed. See `ReservationCheck.step` for every transition.
    private var reservationChecks: [CGWindowID: ReservationCheck] = [:]
    /// Where the window server last placed each known missing window that it
    /// had on another Space. Sticky: a failed or missing answer keeps it, and
    /// only a positive answer elsewhere, or the window's return, ends it.
    private var offSpaceSeen: [CGWindowID: OffSpaceStanding] = [:]
    static let maxReverifyAttempts = 5

    /// When each id went gone-but-pid-alive. A return within seconds is a
    /// flap — a stale/partial AX snapshot, not a real minimize — and each
    /// flap cycle drives two retiles (sibling expands full-screen, then
    /// shrinks back). See "Retile churn" in docs/debugging.md.
    private var hiddenAt: [CGWindowID: Date] = [:]
    /// windows sent to the cursor's monitor, by deadline. drift leaves each
    /// alone until it stands mostly on its workspace's screen or the
    /// deadline passes, so it is not sent back while on its way
    private var driftExemptions: [CGWindowID: Date] = [:]
    static let driftExemptionSpan: TimeInterval = 2

    /// Keep drift off `windowID` while it moves to the cursor's monitor.
    func exemptFromDrift(_ windowID: CGWindowID) {
        driftExemptions[windowID] = now().addingTimeInterval(Self.driftExemptionSpan)
    }

    func endDriftExemption(_ windowID: CGWindowID) {
        driftExemptions.removeValue(forKey: windowID)
    }

    var driftExemptWindowIDs: Set<CGWindowID> { Set(driftExemptions.keys) }
    private static let flapWindowSec: TimeInterval = 5.0

    /// A locked session, sleeping displays or a switched-out user session
    /// empty the on-screen window list, so a missing window says nothing
    /// then. Without this a lock outlasted the 4 s wake suppression and the
    /// three mass-gone skips, every window was marked hidden and pulled out
    /// of its tree, and the unlock rebuilt each tree in reading order with
    /// default ratios. Each reason keeps the time it began.
    private var interruptions: [String: Date] = [:]
    private var interruptionHoldLogged = false
    /// how long a span may last if its end notification never comes. long
    /// enough for a night. a hotkey press, a menu action or a stop also
    /// ends it: the lock screen keeps all of those from happening.
    static let interruptionCap: TimeInterval = 12 * 60 * 60
    /// injected so tests can move past the cap
    var now: () -> Date = { Date() }

    private static let interruptionSpans: [String: (reason: String, begins: Bool)] = [
        "com.apple.screenIsLocked": ("locked", true),
        "com.apple.screenIsUnlocked": ("locked", false),
        NSWorkspace.screensDidSleepNotification.rawValue: ("screens asleep", true),
        NSWorkspace.screensDidWakeNotification.rawValue: ("screens asleep", false),
        NSWorkspace.sessionDidResignActiveNotification.rawValue: ("session inactive", true),
        NSWorkspace.sessionDidBecomeActiveNotification.rawValue: ("session inactive", false),
    ]

    /// Quick Look panels in the last snapshot. The panel is one long-lived
    /// window per app: closing it orders it out, the app stops listing it,
    /// and the next preview brings back the same id. Left to the ordinary
    /// gone path it would become a ghost that keeps its workspace and its
    /// floating flag, and the next preview would come back "returned" to
    /// wherever the last one was. So a panel that leaves the snapshot is
    /// forgotten outright, for any reason — closed, its app hidden or
    /// deactivated, Quick Look's full-screen view — and each opening is a
    /// new floating window.
    private var quickLookPanelIDs: Set<CGWindowID> = []
    /// Known windows the walk admitted as pop-ups (`HyprWindow.popUp`):
    /// dialogs, alerts, palettes and windows of apps that are not regular.
    /// Like a Quick Look panel, a pop-up that leaves the walk is forgotten,
    /// not kept as a ghost, and is never taken for a native tab.
    private var popUpIDs: Set<CGWindowID> = []

    init(stateCache: WindowStateCache,
         accessibility: AccessibilityManager,
         displayManager: DisplayManager,
         workspaceManager: WorkspaceManager,
         bundleIDForPID: @escaping (pid_t) -> String? = { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier },
         isWindowSizeSettable: @escaping (HyprWindow) -> Bool? = { $0.isResizable },
         windowTitle: @escaping (HyprWindow) -> String? = { $0.title },
         hasCloseButton: @escaping (HyprWindow) -> Bool? = { $0.hasCloseButton }) {
        self.stateCache = stateCache
        self.accessibility = accessibility
        self.displayManager = displayManager
        self.workspaceManager = workspaceManager
        self.bundleIDForPID = bundleIDForPID
        self.isWindowSizeSettable = isWindowSizeSettable
        self.windowTitle = windowTitle
        self.hasCloseButton = hasCloseButton
    }

    private let windowTitle: (HyprWindow) -> String?
    private let hasCloseButton: (HyprWindow) -> Bool?

    /// Known windows the last cycle held because AX could not read them.
    /// Kept so the outage is logged at its edges rather than every cycle.
    private var heldUnreadableIDs: Set<CGWindowID> = []
    /// Known windows the last cycle held because their app still lists
    /// them while the window server no longer shows them on screen.
    private var heldListedIDs: Set<CGWindowID> = []
    /// When each listed-but-off-screen window was first missed, for the
    /// hold's span.
    private var listedSince: [CGWindowID: Date] = [:]
    /// Known windows the last cycle held because a native full-screen Space
    /// is in front of their display. Held for as long as it is.
    private var heldBehindFullScreenIDs: Set<CGWindowID> = []
    /// Known windows the last cycle held because their display shows another
    /// desktop and no tile there needs their slots.
    private var heldOnOtherDesktopIDs: Set<CGWindowID> = []
    /// Known windows the last cycle read on a native full-screen Space a
    /// display shows, kept while they are missing. Leaving full screen, the
    /// app lists none of its windows for a moment (#104), and this is how
    /// that gap is told from a close.
    private var inFullScreenIDs: Set<CGWindowID> = []

    /// How long a window its app still lists is held after it leaves the
    /// screen. Long enough for a native full-screen excursion that lasts a
    /// look, a Space switched and switched back, or a stale snapshot; a
    /// window moved to another Space for good is hidden once it passes.
    static let listedHoldSpan: TimeInterval = 5.0

    /// The known windows the last cycle's walk did not have.
    private var missingFromWalk: Set<CGWindowID> = []

    /// Every known window the last cycle held, for whatever reason. A tile
    /// pass between polls keeps their leaves and writes them nothing.
    ///
    /// Not collected from the reasons but read off the outcome: a window the
    /// cycle judged gone is no longer known, so one that was missing and is
    /// still known is held. A cycle that judges nothing (a locked session,
    /// the mass-gone guard) holds everything it missed.
    ///
    /// Through a lock or a display sleep it is every known window: the first
    /// poll comes seconds after the lock, and an app that quits before it
    /// retiles over an empty walk. The caller takes out what its walk read.
    var heldWindowIDs: Set<CGWindowID> {
        isSessionInterrupted ? stateCache.knownWindowIDs
            : missingFromWalk.intersection(stateCache.knownWindowIDs)
    }

    /// How long until the earliest off-screen or tab hold runs out, so the
    /// caller can poll then rather than at the next reconcile. nil without
    /// one.
    var secondsUntilAHoldEnds: TimeInterval? {
        let now = self.now()
        let ends = listedSince.values.map { $0.addingTimeInterval(Self.listedHoldSpan) }
            .filter { $0 > now }
            + tabHolds.values.map { $0.since.addingTimeInterval($0.reason.span) }
        return ends.min().map { max(0.1, $0.timeIntervalSince(now)) }
    }

    // MARK: - native tabs

    /// Why a window that left is kept in place for a tab switch still under
    /// way.
    enum TabHoldReason: Equatable {
        /// the window server shows a window of its app in its frame that
        /// the walk could not read yet
        case standIn(CGWindowID)
        /// the walk read a new window of its app that has no size yet
        case unsized(CGWindowID)
        /// it is ordered out beside another window of its app, its AX
        /// element still answers, and nothing stands in its frame yet
        case orderedOut

        var span: TimeInterval {
            switch self {
            case .standIn: return WindowDiscoveryService.listedHoldSpan
            case .unsized: return 1
            case .orderedOut: return 0.5
            }
        }
    }

    /// Windows held for a tab switch, with why and since when. A change of
    /// reason, another window in the frame included, starts the span again.
    private var tabHolds: [CGWindowID: (reason: TabHoldReason, since: Date)] = [:]
    /// Where each known window stood at the last walk that read it. The
    /// position cache is rebuilt from every walk, so it has nothing for a
    /// window held through one.
    private var lastWalkFrames: [CGWindowID: CGRect] = [:]
    /// Each known window's AX element at the last walk that read it, kept
    /// through a hold the same way
    private var lastWalkElements: [CGWindowID: AXUIElement] = [:]

    /// What the window server shows on screen, front to back. Asked only
    /// when a window left with nothing read in its frame.
    var onScreenWindows: () -> [StackedWindow] = { WindowStacking.onScreen() ?? [] }
    /// What the window server says of the given missing windows: which are
    /// on a Space their display does not show (`WindowSpaces.answers` in the
    /// app). Tests script it; the default answers nothing.
    var windowSpaces: (Set<CGWindowID>) -> SpaceAnswers = { _ in SpaceAnswers() }
    /// Which of the given windows the window server has on a native
    /// full-screen Space a display shows now (`WindowSpaces.onShownFullScreenSpace`
    /// in the app). Tests script it; the default answers none.
    var windowsOnFullScreenSpaces: (Set<CGWindowID>) -> Set<CGWindowID> = { _ in [] }
    /// Whether the window server still has the window, off screen, while
    /// its app has another ordinary window off screen: what a background
    /// tab looks like. A window its app destroyed is a close.
    var isOrderedOutBesideAnother: (CGWindowID, pid_t) -> Bool = { id, pid in
        WindowStacking.isOrderedOut(id, besideAnotherOf: pid)
    }
    /// Whether a window's AX element still answers. AppKit destroys the
    /// element of a window it orders out, but a background tab keeps its
    /// own: that tells BetterTouchTool's order-out close from a tab sent to
    /// the background. A background tab's frame goes stale while it waits,
    /// so its frame tells nothing. nil when AX could not say. Tests script
    /// it by window id.
    var elementAnswers: (CGWindowID, AXUIElement) -> Bool? = { _, element in
        var value: AnyObject?
        return WindowDiscoveryService.roleAnswer(
            AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value))
    }

    /// What `elementAnswers`' role read says: true when it answered, false
    /// when the element is gone, nil when AX could not say.
    static func roleAnswer(_ error: AXError) -> Bool? {
        switch AXFault.classify(error, .read) {
        case .none: return true
        case .stale: return false
        default: return nil
        }
    }

    /// The pairing's view of a known window missing from the walk. nil for
    /// one that cannot be a tab that went to the background: its app quit,
    /// it is a Quick Look panel, or nothing says where it stood.
    private func leaver(_ id: CGWindowID, runningPIDs: Set<pid_t>) -> TabSwitchPairing.Leaver? {
        guard let pid = stateCache.windowOwners[id], runningPIDs.contains(pid),
              !quickLookPanelIDs.contains(id),
              stateCache.cachedWindows[id]?.isQuickLookPanel != true,
              !popUpIDs.contains(id),
              stateCache.cachedWindows[id]?.isPopUpWindow != true else { return nil }
        let frames = [stateCache.tiledPositions[id], lastWalkFrames[id]].compactMap { $0 }
        return frames.isEmpty ? nil : TabSwitchPairing.Leaver(windowID: id, pid: pid, frames: frames)
    }

    /// The walk's windows discovery does not know: new, or back from hidden.
    private func arrivals(in snapshot: [HyprWindow]) -> [TabSwitchPairing.Arrival] {
        snapshot.filter { !stateCache.knownWindowIDs.contains($0.windowID) && !$0.isQuickLookPanel
            && !$0.isPopUpWindow }
            .map { TabSwitchPairing.Arrival(windowID: $0.windowID, pid: $0.ownerPID,
                                            frame: $0.cachedFrame ?? $0.frame) }
    }

    /// The missing windows kept in place because a tab switch is under way
    /// and the walk has not read the shown tab. A leaf taken out meanwhile
    /// expands the neighbour over the tile, and the shown tab is inserted
    /// somewhere else a poll later.
    ///
    /// - Returns: the held windows, the unsized arrivals kept back for them,
    ///   and the windows that get a quick look.
    private func tabHolds(for leavers: [TabSwitchPairing.Leaver], arrivals: [TabSwitchPairing.Arrival],
                          currentIDs: Set<CGWindowID>,
                          state: (CGWindowID, pid_t) -> AccessibilityManager.HiddenWindowState?)
        -> (held: Set<CGWindowID>, deferred: Set<CGWindowID>, looks: Set<CGWindowID>) {
        let now = self.now()
        var held: Set<CGWindowID> = []
        var deferred: Set<CGWindowID> = []
        var looks: Set<CGWindowID> = []
        var kept: [CGWindowID: (reason: TabHoldReason, since: Date)] = [:]
        let stack = leavers.isEmpty ? [] : onScreenWindows().filter { $0.layer == 0 && $0.isVisible }
        for leaver in leavers.sorted(by: { $0.windowID < $1.windowID }) {
            let reason: TabHoldReason
            if let standIn = stack.first(where: {
                $0.ownerPID == leaver.pid && !stateCache.knownWindowIDs.contains($0.windowID)
                    && !currentIDs.contains($0.windowID) && TabSwitchPairing.stands($0.bounds, inPlaceOf: leaver)
            }) {
                reason = .standIn(standIn.windowID)
            } else if let unsized = arrivals.first(where: {
                $0.pid == leaver.pid && TabSwitchPairing.isUnsized($0.frame)
            }) {
                reason = .unsized(unsized.windowID)
            } else if state(leaver.windowID, leaver.pid) != .present,
                      isOrderedOutBesideAnother(leaver.windowID, leaver.pid) {
                // an order-out close: nothing to wait for
                if let element = lastWalkElements[leaver.windowID] ?? stateCache.cachedWindows[leaver.windowID]?.element,
                   elementAnswers(leaver.windowID, element) == false {
                    if tabHolds[leaver.windowID] == nil {
                        hyprLog(.notice, .discovery, "\(leaver.windowID) ordered out with its AX element gone"
                                + " — a close, not a tab switch")
                    }
                    continue
                }
                reason = .orderedOut
            } else {
                continue
            }
            let previous = tabHolds[leaver.windowID]
            let since = previous?.reason == reason ? previous!.since : now
            guard now.timeIntervalSince(since) < reason.span else {
                hyprLog(.notice, .discovery, "tab hold ran out: \(leaver.windowID) (\(reason)) — handled as a close")
                continue
            }
            kept[leaver.windowID] = (reason, since)
            held.insert(leaver.windowID)
            switch reason {
            case .standIn(let id): looks.insert(id)
            case .unsized(let id): deferred.insert(id); looks.insert(id)
            case .orderedOut: looks.insert(leaver.windowID)
            }
            // notice when the hold begins. a held key puts another window in
            // the frame several times a second
            if previous?.reason != reason {
                hyprLog(previous == nil ? .notice : .debug, .discovery,
                        "holding \(leaver.windowID) in place for a tab switch (\(reason))")
            }
        }
        for id in tabHolds.keys.sorted() where kept[id] == nil {
            hyprLog(.notice, .discovery, "tab hold ended: \(id)")
        }
        tabHolds = kept
        return (held, deferred, looks)
    }

    /// The cache half of a tab switch: `hiddenID` becomes a ghost that holds
    /// no slot, and `shown` is known with the floating state of the place it
    /// takes.
    private func handOver(_ hiddenID: CGWindowID, to shown: HyprWindow) {
        let id = shown.windowID
        stateCache.hiddenWindowIDs.remove(id)
        stateCache.knownWindowIDs.insert(id)
        stateCache.windowOwners[id] = shown.ownerPID
        hiddenAt.removeValue(forKey: id)
        fixedSizeRechecks[id] = nil
        titleRuleRechecks[id] = nil
        stateCache.setFloating(stateCache.floatingWindowIDs.contains(hiddenID), window: shown)
        if let original = stateCache.originalFrames[hiddenID] { stateCache.originalFrames[id] = original }

        stateCache.knownWindowIDs.remove(hiddenID)
        stateCache.hiddenWindowIDs.insert(hiddenID)
        stateCache.reservedHiddenWindowIDs.remove(hiddenID)
        stateCache.tiledPositions.removeValue(forKey: hiddenID)
        stateCache.cachedWindows.removeValue(forKey: hiddenID)
        userHiddenIDs.remove(hiddenID)
        minimizedOrAppHiddenIDs.remove(hiddenID)
        reservationChecks[hiddenID] = nil
        hiddenAt.removeValue(forKey: hiddenID)
        hyprLog(.debug, .discovery, "native tab switch: \(hiddenID) → \(id) — the shown tab takes its place")
    }

    /// Windows the walk saw but could not use, and when to look again: on
    /// screen but unreadable, or listed by their app before the window
    /// server showed them. No event follows when such a window becomes
    /// readable, so without these it waited for the ten-second reconcile.
    private var readinessRetries: [CGWindowID: (attempts: Int, due: Date)] = [:]
    /// the gaps between looks; one look per gap, then it waits for events
    static let readinessDelays: [TimeInterval] = [0.25, 0.5, 1, 2]

    /// Windows auto-floated because their size was not settable at first
    /// sight, and when to ask again. Some apps make a new window resizable
    /// a moment after it opens.
    private var fixedSizeRechecks: [CGWindowID: (attempts: Int, due: Date)] = [:]
    static let fixedSizeRecheckDelays: [TimeInterval] = [0.5, 1, 2]

    /// New windows of an app with title rules that no window-kind rule
    /// matched at first sight, and the title and floating state they had
    /// then. Apps often name a window a moment after it opens, so the rules
    /// are asked again when the title changes, until one matches or the
    /// delays run out.
    private var titleRuleRechecks: [CGWindowID: (attempts: Int, due: Date, title: String?, floating: Bool)] = [:]
    static let titleRuleRecheckDelays: [TimeInterval] = [0.5, 1, 2, 4]
    /// The rules in force this cycle, for the re-check.
    private var ruleBook = FloatingRuleBook.empty
    /// The user floated or tiled the window by hand; no rule touches it.
    /// FloatingWindowController's manual choices.
    var hasManualChoice: (CGWindowID) -> Bool = { _ in false }

    /// How long until discovery wants another poll for something no event
    /// will report: a window not ready yet, a fixed-size re-check, or an
    /// app the walk is skipping (stalled, or left out by its budget) whose
    /// windows, held or new, it reads once the app is asked again. nil
    /// without one.
    var secondsUntilARetryIsDue: TimeInterval? {
        let now = self.now()
        let dues = readinessRetries.values.map(\.due) + fixedSizeRechecks.values.map(\.due)
            + titleRuleRechecks.values.map(\.due)
        // a look still due after the cycle means the cycle was guarded
        // (mass-gone) and checked nothing; give the guard its own pace
        let ours = dues.filter { $0 != .distantFuture }.min()
            .map { $0 > now ? max(0.05, $0.timeIntervalSince(now)) : Self.overdueRetry }
        return [ours, accessibility.secondsUntilABackoffEnds].compactMap { $0 }.min()
    }
    static let overdueRetry: TimeInterval = 0.5

    /// Not-ready windows that still have a quick look to come.
    var windowsAwaitingALook: Set<CGWindowID> {
        Set(readinessRetries.filter { $0.value.due != .distantFuture }.keys)
    }

    /// Advance the readiness looks for this cycle's not-ready windows. A
    /// look is spent by a poll at or after its due time; one that resolves
    /// or leaves drops its entry.
    private func noteNotReady(_ pending: Set<CGWindowID>) {
        let now = self.now()
        readinessRetries = readinessRetries.filter { pending.contains($0.key) }
        let delays = Self.readinessDelays
        for id in pending.sorted() {
            guard let entry = readinessRetries[id] else {
                readinessRetries[id] = (0, now.addingTimeInterval(delays[0]))
                continue
            }
            guard now >= entry.due else { continue }
            let next = entry.attempts + 1
            if next < delays.count {
                readinessRetries[id] = (next, now.addingTimeInterval(delays[next]))
            } else {
                readinessRetries[id] = (next, .distantFuture)
                hyprLog(.debug, .discovery, "window \(id) still not readable after \(next) quick look(s) — left to events and the reconcile")
            }
        }
    }

    private func noteHeld(unreadable: Set<CGWindowID>, listed: Set<CGWindowID>,
                          behindFullScreen: Set<CGWindowID>, onOtherDesktop: Set<CGWindowID>) {
        if onOtherDesktop != heldOnOtherDesktopIDs {
            let began = onOtherDesktop.subtracting(heldOnOtherDesktopIDs)
            let ended = heldOnOtherDesktopIDs.subtracting(onOtherDesktop)
            heldOnOtherDesktopIDs = onOtherDesktop
            if !began.isEmpty {
                hyprLog(.notice, .discovery, "holding \(began.count) window(s) on another desktop in place:"
                        + " \(began.sorted()) — nothing here needs their slots")
            }
            if !ended.isEmpty {
                hyprLog(.notice, .discovery, "other-desktop hold ended: \(ended.sorted())")
            }
        }
        if behindFullScreen != heldBehindFullScreenIDs {
            let began = behindFullScreen.subtracting(heldBehindFullScreenIDs)
            let ended = heldBehindFullScreenIDs.subtracting(behindFullScreen)
            heldBehindFullScreenIDs = behindFullScreen
            if !began.isEmpty {
                hyprLog(.notice, .discovery, "holding \(began.count) window(s) behind a full-screen Space in"
                        + " place: \(began.sorted()) — on a desktop Space their display does not show;"
                        + " held until it does")
            }
            if !ended.isEmpty {
                hyprLog(.notice, .discovery, "full-screen hold ended: \(ended.sorted())")
            }
        }
        if unreadable != heldUnreadableIDs {
            let began = unreadable.subtracting(heldUnreadableIDs)
            let ended = heldUnreadableIDs.subtracting(unreadable)
            heldUnreadableIDs = unreadable
            if !began.isEmpty {
                hyprLog(.notice, .discovery, "holding \(began.count) unreadable window(s) in place: "
                        + "\(began.sorted()) — on screen, but their app did not answer AX")
            }
            if !ended.isEmpty {
                hyprLog(.notice, .discovery, "unreadable window(s) readable again: \(ended.sorted())")
            }
        }
        if listed != heldListedIDs {
            let began = listed.subtracting(heldListedIDs)
            let ended = heldListedIDs.subtracting(listed)
            heldListedIDs = listed
            if !began.isEmpty {
                hyprLog(.notice, .discovery, "holding \(began.count) window(s) off the screen in place: "
                        + "\(began.sorted()) — their app still lists them (another Space, full screen,"
                        + " or a stale snapshot); hidden if not back within"
                        + " \(Int(Self.listedHoldSpan))s")
            }
            if !ended.isEmpty {
                hyprLog(.notice, .discovery, "off-screen hold ended: \(ended.sorted())")
            }
        }
    }

    /// The missing windows their app still lists, as long as the hold
    /// lasts. The window server no longer shows the window on screen and
    /// its app says it is neither minimized nor hidden with the app: it is
    /// on another Space, in a native full-screen excursion, or the snapshot
    /// was stale. Those come back on their own within seconds, and a window
    /// taken out of its tree meanwhile expands its neighbour over the slot
    /// and comes back somewhere else. Held for `listedHoldSpan`; one still
    /// missing after that is hidden like any other gone window, with its reservation.
    /// A window `leavingFullScreen` is held whatever AX says: it was on a
    /// shown full-screen Space at the last cycle.
    private func listedButOffScreen(_ candidates: Set<CGWindowID>, runningPIDs: Set<pid_t>,
                                    state: (CGWindowID, pid_t) -> AccessibilityManager.HiddenWindowState?,
                                    leavingFullScreen: Set<CGWindowID> = [])
        -> Set<CGWindowID> {
        let now = self.now()
        var held: Set<CGWindowID> = []
        for id in listedSince.keys where !candidates.contains(id) {
            listedSince.removeValue(forKey: id)
        }
        for id in candidates.sorted() {
            guard let pid = stateCache.windowOwners[id], runningPIDs.contains(pid),
                  !quickLookPanelIDs.contains(id),
                  stateCache.cachedWindows[id]?.isQuickLookPanel != true,
                  leavingFullScreen.contains(id) || state(id, pid) == .present else {
                listedSince.removeValue(forKey: id)
                continue
            }
            // an expired hold keeps its start: a mass-gone skip of the poll
            // that would hide it must not start it over
            let since = listedSince[id] ?? now
            listedSince[id] = since
            if now.timeIntervalSince(since) < Self.listedHoldSpan {
                held.insert(id)
            }
        }
        return held
    }

    /// The windows on another desktop whose slot a tile here needs: a tile of
    /// their workspace is in the snapshot, or a new window that will be. The
    /// rest leave no gap anyone sees, so they are held until their desktop
    /// is shown again and come back with nothing to write.
    private func makingRoom(_ ids: Set<CGWindowID>, snapshot: [HyprWindow]) -> Set<CGWindowID> {
        guard !ids.isEmpty else { return [] }
        let occupied = Set(snapshot.compactMap { w -> Int? in
            guard !w.isQuickLookPanel, !w.isPopUpWindow,
                  !stateCache.floatingWindowIDs.contains(w.windowID) else { return nil }
            // a new window has no workspace yet. it takes the one its screen shows
            return workspaceManager.workspaceFor(w.windowID)
                ?? displayManager.screen(for: w).map(workspaceManager.workspaceForScreen)
        })
        return ids.filter { id in
            !stateCache.floatingWindowIDs.contains(id)
                && (workspaceManager.workspaceFor(id).map(occupied.contains) ?? false)
        }
    }

    /// Forget how long the timed holds have run. A window still missing at
    /// the first poll after an interruption gets its whole span from there.
    /// Done when the interruption begins: no hold starts during one, and a
    /// Mac that goes to sleep with its displays may not poll before it wakes.
    private func restartHoldSpans() {
        listedSince.removeAll()
        tabHolds.removeAll()
    }

    /// Start or end one reason for a session interruption, by notification
    /// name. Names that open or close no span are ignored.
    func noteSystemInterruption(_ name: String) {
        guard let span = Self.interruptionSpans[name] else { return }
        let wasActive = !interruptions.isEmpty
        if span.begins {
            guard interruptions[span.reason] == nil else { return }
            interruptions[span.reason] = now()
            if !wasActive {
                restartHoldSpans()
                interruptionHoldLogged = false
                hyprLog(.notice, .discovery, "session interruption began (\(span.reason))"
                        + " — missing windows are not marked gone until it ends")
            }
            return
        }
        guard let since = interruptions.removeValue(forKey: span.reason) else { return }
        let seconds = Int(now().timeIntervalSince(since))
        if interruptions.isEmpty {
            hyprLog(.notice, .discovery, "session interruption ended (\(span.reason)) after \(seconds)s")
        } else {
            hyprLog(.notice, .discovery, "session interruption: \(span.reason) ended after \(seconds)s,"
                    + " still \(interruptions.keys.sorted().joined(separator: ", "))")
        }
    }

    /// End any interruption on evidence that the session is in use.
    func endSessionInterruption(evidence: String) {
        guard !interruptions.isEmpty else { return }
        hyprLog(.notice, .discovery, "session interruption ended by \(evidence)"
                + " (was \(interruptions.keys.sorted().joined(separator: ", ")))")
        interruptions.removeAll()
    }

    /// Whether a lock, display sleep or switched-out session span is open.
    /// The admission recovery reads this so its own retry timer never runs
    /// an attempt from the partial window list a poll would ignore.
    var isSessionInterrupted: Bool { sessionInterruptionActive() }

    /// Whether an interruption is in effect. Past the cap it ends itself.
    private func sessionInterruptionActive() -> Bool {
        guard let start = interruptions.values.min() else { return false }
        let elapsed = now().timeIntervalSince(start)
        guard elapsed < Self.interruptionCap else {
            hyprLog(.notice, .discovery, "session interruption cap reached after \(Int(elapsed))s"
                    + " (\(interruptions.keys.sorted().joined(separator: ", "))) — missing windows count again")
            interruptions.removeAll()
            return false
        }
        return true
    }

    /// Testable entry point. Pure with respect to AX and `NSWorkspace`:
    /// the caller supplies the snapshot and running-pid set, and this
    /// method does the diff and mutates the cache.
    ///
    /// - Returns: a `WindowChanges` value describing what changed and
    ///   what the caller still needs to apply (workspace assignment,
    ///   external cleanup, retile, refocus).
    /// - Parameter unreadableWindowIDs: windows the walk could not read
    ///   although the window server shows them. They are held: not gone, not
    ///   hidden, not returned, and nothing about them changes this cycle. A
    ///   missing window its app still lists is held the same way for
    ///   `listedHoldSpan`.
    func computeChanges(snapshot: [HyprWindow],
                        runningPIDs: Set<pid_t>,
                        excludedBundleIDs: Set<String>,
                        floatingRules: [FloatingRule] = [],
                        focusedWindowID: CGWindowID,
                        unreadableWindowIDs: Set<CGWindowID> = []) -> WindowChanges {
        ruleBook = FloatingRuleBook(rules: floatingRules, excludedBundleIDs: excludedBundleIDs)
        let currentIDs = Set(snapshot.map { $0.windowID })

        // a known window missing from the snapshot is gone only when AX
        // answered for it. one that is on screen by the window server's
        // account but whose app did not answer is held where it is, in every
        // store, until a pass can read it again: a single failed read used to
        // pull the window out of its tree, expand the neighbour over it, and
        // re-insert it somewhere else on the next poll.
        let missing = stateCache.knownWindowIDs.subtracting(currentIDs)
        missingFromWalk = missing
        let unreadable = missing.intersection(unreadableWindowIDs)

        // while locked or asleep nothing is marked gone, and nothing else in
        // the cycle is applied either: the snapshot is not the desktop. asked
        // before the holds below, which are spans of time: run through a
        // lock, one was spent by the time the session came back, and a night
        // of polls began and ended the same tab hold every ten seconds
        let unseen = missing.subtracting(unreadable)
        if !unseen.isEmpty, sessionInterruptionActive() {
            let line = "session interruption: \(unseen.count)/\(stateCache.knownWindowIDs.count)"
                + " known windows missing — holding them, nothing marked gone"
            hyprLog(interruptionHoldLogged ? .debug : .notice, .discovery, line)
            interruptionHoldLogged = true
            return WindowChanges(newWindows: [], newOnDisabledMonitor: [], returned: [],
                                 goneIDs: [], fullyForgottenIDs: [], screenDrift: [],
                                 focusedWindowGone: false, requestsRecheck: false,
                                 heldForInterruption: true)
        }
        // an app lists only the windows on the current Space, so AX reads a
        // window on a Space its display does not show as closed. the window
        // server knows better: one question per missing window per cycle
        let spaceAsked = missing.subtracting(unreadable)
            .union(Set(reservationChecks.keys).subtracting(currentIDs))
        let spaces = spaceAsked.isEmpty ? SpaceAnswers() : windowSpaces(spaceAsked)
        // a window once seen on another Space stays so until the window
        // server places it elsewhere: one failed question is not a close
        offSpaceSeen = offSpaceSeen.filter { missing.contains($0.key) }
        for id in missing {
            if let standing = spaces.offSpace[id] {
                offSpaceSeen[id] = standing
            } else if spaces.answered.contains(id) {
                offSpaceSeen[id] = nil
            }
        }
        let offSpace = offSpaceSeen
        // a native full-screen Space in front: the whole desktop behind it is
        // off the screen, held where it is until the display shows it again
        let behindFullScreen = Set(offSpace.filter { $0.value == .behindFullScreen }.keys)
            .intersection(missing)
        // one AX question per missing window per cycle, shared between the
        // holds and the hidden classification below
        var states: [CGWindowID: AccessibilityManager.HiddenWindowState?] = [:]
        func hiddenState(_ id: CGWindowID, pid: pid_t) -> AccessibilityManager.HiddenWindowState? {
            if let asked = states[id] { return asked }
            var state = accessibility.hiddenWindowState(windowID: id, pid: pid)
            // on another Space: still there, whatever AX says
            if state == .absent, offSpace[id] != nil { state = .present }
            states[id] = state
            return state
        }
        // native tabs: a window that left, not minimized and not hidden with
        // its app, and a window of the same app the walk read in its frame
        // are one tile changing its tab
        let arrivals = self.arrivals(in: snapshot)
        // a window on another Space is not a tab sent to the background
        let leavers = missing.subtracting(unreadable).subtracting(offSpace.keys).sorted()
            .compactMap { id -> TabSwitchPairing.Leaver? in
            guard let leaver = leaver(id, runningPIDs: runningPIDs) else { return nil }
            let state = hiddenState(id, pid: leaver.pid)
            return state == .minimized || state == .appHidden ? nil : leaver
        }
        let byID = Dictionary(snapshot.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        let pairs = TabSwitchPairing.pairs(leavers: leavers, arrivals: arrivals)
            .compactMap { hidden, shown -> TabSwitch? in
                guard let window = byID[shown], let leaver = leavers.first(where: { $0.windowID == hidden })
                else { return nil }
                return TabSwitch(hiddenID: hidden, shown: window, keepsFrame: TabSwitchPairing.keepsFrame(
                    window.cachedFrame ?? window.frame, of: leaver))
            }
            .sorted { $0.hiddenID < $1.hiddenID }
        let switched = Set(pairs.map(\.hiddenID))
        // the full-screen window itself, leaving full screen: its app lists
        // nothing for a moment and AX reads it as closed. held like a window
        // its app still lists, so a close still ends after the hold
        // one still in full screen on its own Space, desktop shown: not
        // leaving, so no hold. held, its leaf kept a slot and the tile
        // beside it shrank for five seconds on every return to the desktop
        let onOwnFullScreenSpace = Set(offSpace.filter { $0.value == .onHiddenFullScreen }.keys)
            .intersection(missing)
        if !onOwnFullScreenSpace.isEmpty {
            hyprLog(.notice, .discovery, "on their own full-screen Space: \(onOwnFullScreenSpace.sorted())"
                    + " — hidden from the desktop now, not held")
        }
        // the display went to another desktop, or the window did. the window
        // server is sure, so there is no stale snapshot to wait out. held five
        // seconds and then hidden, each trip left gaps, then retiled the
        // whole desktop on the way out and again on the way back (#146)
        let onOtherDesktop = Set(offSpace.filter { $0.value == .onOtherDesktop }.keys).intersection(missing)
        let makingRoom = self.makingRoom(onOtherDesktop, snapshot: snapshot)
        let heldOnOtherDesktop = onOtherDesktop.subtracting(makingRoom)
        if !makingRoom.isEmpty {
            hyprLog(.notice, .discovery, "on another desktop: \(makingRoom.sorted())"
                    + " — hidden now, the tiles here take their slots")
        }
        let leavingFullScreen = missing.intersection(inFullScreenIDs).subtracting(onOwnFullScreenSpace)
        let listed = listedButOffScreen(missing.subtracting(unreadable).subtracting(switched)
                                            .subtracting(behindFullScreen).subtracting(onOwnFullScreenSpace)
                                            .subtracting(onOtherDesktop),
                                        runningPIDs: runningPIDs, state: hiddenState,
                                        leavingFullScreen: leavingFullScreen)
        let leaving = listed.intersection(leavingFullScreen).subtracting(heldListedIDs)
        if !leaving.isEmpty {
            hyprLog(.notice, .discovery, "leaving native full screen: \(leaving.sorted()) — not listed by their app"
                    + " for a moment; held in place, not a close")
        }
        let tabs = tabHolds(for: leavers.filter { !switched.contains($0.windowID) && !listed.contains($0.windowID) },
                            arrivals: arrivals.filter { arrival in !pairs.contains { $0.shown.windowID == arrival.windowID } },
                            currentIDs: currentIDs, state: hiddenState)
        let held = unreadable.union(listed).union(tabs.held).union(behindFullScreen)
            .union(heldOnOtherDesktop)
        noteHeld(unreadable: unreadable, listed: listed, behindFullScreen: behindFullScreen,
                 onOtherDesktop: heldOnOtherDesktop)
        // a window the walk saw but could not use gets a few quick looks:
        // one on screen whose app or frame did not answer, a new one its
        // app lists before the window server shows it, and whatever a tab
        // hold waits on
        noteNotReady(unreadableWindowIDs.subtracting(currentIDs)
            .union(accessibility.unboundWindowIDs.subtracting(currentIDs)
                .subtracting(stateCache.knownWindowIDs).subtracting(stateCache.hiddenWindowIDs))
            .union(tabs.looks))

        // partial AX snapshots (post-wake, unresponsive apps) can report half
        // the desktop gone in one cycle; real user actions never do. skip the
        // whole cycle before mutating any cache state — but only a bounded
        // number of times, so a genuine mass close still processes. a window
        // the window server has on another desktop is not a partial snapshot
        let apparentlyGone = missing.subtracting(held).subtracting(switched)
        let unexplained = apparentlyGone.subtracting(makingRoom)
        if unexplained.count >= 3, unexplained.count * 2 > stateCache.knownWindowIDs.count,
           massGoneSkips < 3 {
            massGoneSkips += 1
            hyprLog(.notice, .discovery, "mass-gone guard: \(unexplained.count)/\(stateCache.knownWindowIDs.count) known windows missing from one snapshot — skipping cycle (\(massGoneSkips)/3)")
            return WindowChanges(newWindows: [], newOnDisabledMonitor: [], returned: [],
                                 goneIDs: [], fullyForgottenIDs: [], screenDrift: [],
                                 focusedWindowGone: false, requestsRecheck: true)
        }
        massGoneSkips = 0

        recheckReservations(currentIDs: currentIDs, unreadable: unreadableWindowIDs,
                            runningPIDs: runningPIDs, spaces: spaces)

        var newWindows: [HyprWindow] = []
        var newOnDisabled: Set<CGWindowID> = []
        var returned: [HyprWindow] = []
        var reopenedAfterClose: Set<CGWindowID> = []
        var reopenFloated: Set<CGWindowID> = []
        var reopenTiled: Set<CGWindowID> = []
        var goneIDs: Set<CGWindowID> = []
        var focusedPopUpGone = false
        var fullyForgotten: Set<CGWindowID> = []

        // before the passes below: a shown tab is neither returned nor new
        for tab in pairs { handOver(tab.hiddenID, to: tab.shown) }

        // returned (hidden → present)
        for w in snapshot where stateCache.hiddenWindowIDs.contains(w.windowID)
            && !tabs.deferred.contains(w.windowID) {
            stateCache.hiddenWindowIDs.remove(w.windowID)
            stateCache.knownWindowIDs.insert(w.windowID)
            stateCache.windowOwners[w.windowID] = w.ownerPID
            returned.append(w)
            if let t = hiddenAt.removeValue(forKey: w.windowID),
               Date().timeIntervalSince(t) < Self.flapWindowSec {
                let ms = Int(Date().timeIntervalSince(t) * 1000)
                hyprLog(.notice, .discovery, "FLAP: '\(w.title ?? "?")' (\(w.windowID)) returned \(ms)ms after vanishing — likely stale AX snapshot (busy app); each flap retiles the sibling full-screen and back")
            }
            // not reserved while hidden: a verified close, not a hide
            let afterClose = !stateCache.reservedHiddenWindowIDs.contains(w.windowID)
            hyprLog(.notice, .discovery, "window returned: '\(w.title ?? "?")' (\(w.windowID))"
                    + (afterClose ? " — reopened after a close" : ""))
            if afterClose {
                reopenedAfterClose.insert(w.windowID)
                switch reapplyRules(toReopened: w) {
                case .float?: reopenFloated.insert(w.windowID)
                case .tile?: reopenTiled.insert(w.windowID)
                case nil: break
                }
            }
        }

        // new
        for w in snapshot where !stateCache.knownWindowIDs.contains(w.windowID)
            && !tabs.deferred.contains(w.windowID) {
            admitNew(w, newOnDisabled: &newOnDisabled)
            newWindows.append(w)
        }

        let unfloatedForSize = recheckFixedSize(snapshot)
        let titled = recheckTitleRules(snapshot)
        let unfloated = unfloatedForSize.union(titled.tiled).union(reopenTiled)

        // gone. the held ids stay out of this: they are still known
        let gone = apparentlyGone
        for id in gone {
            goneIDs.insert(id)
            // startup and Retile All register windows without a discovery
            // pass, so the cached window is the other place a panel shows up
            let isQuickLookPanel = quickLookPanelIDs.contains(id)
                || stateCache.cachedWindows[id]?.isQuickLookPanel == true
            let isPopUp = popUpIDs.contains(id) || stateCache.cachedWindows[id]?.isPopUpWindow == true
            if isPopUp, id == focusedWindowID { focusedPopUpGone = true }
            stateCache.tiledPositions.removeValue(forKey: id)
            stateCache.cachedWindows.removeValue(forKey: id)

            if isQuickLookPanel {
                // never a ghost and never reserved; its floating flag goes
                // with it
                let bundle = stateCache.windowOwners[id].flatMap(bundleIDForPID) ?? "?"
                stateCache.forget(id)
                fullyForgotten.insert(id)
                hiddenAt.removeValue(forKey: id)
                hyprLog(.notice, .discovery, "quick look panel gone: \(id) (\(bundle)) — forgotten with its floating state, no ghost")
            } else if isPopUp {
                // a dialog or palette is not a window to keep a place for: it
                // comes back as a new one, where its app puts it
                let bundle = stateCache.windowOwners[id].flatMap(bundleIDForPID) ?? "?"
                stateCache.forget(id)
                fullyForgotten.insert(id)
                hiddenAt.removeValue(forKey: id)
                hyprLog(.notice, .discovery, "pop-up gone: \(id) (\(bundle)) — forgotten with its floating state, no ghost")
            } else if let pid = stateCache.windowOwners[id], runningPIDs.contains(pid) {
                // app still running — window minimized/hidden/closed-but-app-alive.
                // keep cache state intact apart from moving to hidden, so an
                // un-minimize comes back as "returned" not "new".
                stateCache.knownWindowIDs.remove(id)
                stateCache.hiddenWindowIDs.insert(id)
                // back within seconds is a trip to another desktop, no flap
                if !makingRoom.contains(id) { hiddenAt[id] = Date() }
                // anything but a verified close keeps its tile slot: minimized,
                // Cmd-H'd, on another Space, or unreadable. nil (AX unreadable)
                // reserves too — the safe side — but gets re-checked next cycle
                // so a close isn't reserved forever.
                let state = hiddenState(id, pid: pid)
                if state != .absent {
                    stateCache.reservedHiddenWindowIDs.insert(id)
                    // the window server's word beats an AX guess
                    if offSpace[id] != nil {
                        reservationChecks[id] = .offSpace
                    } else if state == nil {
                        reservationChecks[id] = .unverified(attempts: 0)
                    }
                }
                // on another Space keeps its workspace on return, as a hide does
                if state == nil || state == .minimized || state == .appHidden || offSpace[id] != nil {
                    userHiddenIDs.insert(id)
                }
                if state == .minimized || state == .appHidden {
                    minimizedOrAppHiddenIDs.insert(id)
                }
                let bundle = bundleIDForPID(pid) ?? "pid \(pid)"
                let onSpace = offSpace[id] != nil ? " — on another Space, reserved" : ""
                if workspaceManager.isWindowVisible(id) {
                    hyprLog(.notice, .discovery, "window hidden: \(id) (\(bundle))\(onSpace)")
                } else {
                    hyprLog(.notice, .discovery, "window hidden (inactive ws): \(id) (\(bundle))\(onSpace)")
                }
            } else {
                stateCache.forget(id)
                fullyForgotten.insert(id)
                hiddenAt.removeValue(forKey: id)
                hyprLog(.debug, .discovery, "window gone: \(id)")
            }
        }

        // sweep stale entries — terminated apps whose hidden windows didn't
        // show up in the gone set, or generic drift across cache fields.
        let swept = sweepStaleState(runningPIDs: runningPIDs)
        fullyForgotten.formUnion(swept)
        for id in fullyForgotten { driftExemptions.removeValue(forKey: id) }

        // drift detection. just-returned windows that were verifiably CLOSED
        // (not minimized/Cmd-H'd) get special handling: a recycled-CGWindowID
        // reopen (Teams, Mail) comes back "returned" with a stale assignment
        // to a hidden workspace. user-hidden returns keep their workspace.
        let reopened = Set(returned.map { $0.windowID }).subtracting(userHiddenIDs)
        let fromUserHide = Set(returned.map { $0.windowID }).intersection(minimizedOrAppHiddenIDs)
        userHiddenIDs.subtract(returned.map { $0.windowID })
        userHiddenIDs.formIntersection(stateCache.hiddenWindowIDs)
        minimizedOrAppHiddenIDs.subtract(returned.map { $0.windowID })
        minimizedOrAppHiddenIDs.formIntersection(stateCache.hiddenWindowIDs)
        stateCache.reservedHiddenWindowIDs.subtract(returned.map { $0.windowID })
        stateCache.reservedHiddenWindowIDs.formIntersection(stateCache.hiddenWindowIDs)
        reservationChecks = reservationChecks.filter { stateCache.reservedHiddenWindowIDs.contains($0.key) }
        // a shown tab has no workspace of its own until the caller hands it
        // the hidden one's; a ghost's stale one says nothing
        let shownTabs = Set(pairs.map(\.shown.windowID))
        let (drift, reopenedOntoHidden) = detectScreenDrift(
            snapshot.filter { !shownTabs.contains($0.windowID) }, justReturned: reopened)

        quickLookPanelIDs = Set(snapshot.lazy.filter(\.isQuickLookPanel).map(\.windowID))
        popUpIDs = popUpIDs.intersection(stateCache.knownWindowIDs)
            .union(snapshot.lazy.filter(\.isPopUpWindow).map(\.windowID))
        // one window-server question per cycle unless a full-screen Space is
        // shown. a held window keeps its standing until it is back or gone
        let readKnown = currentIDs.intersection(stateCache.knownWindowIDs)
        inFullScreenIDs = (readKnown.isEmpty ? [] : windowsOnFullScreenSpaces(readKnown))
            .union(inFullScreenIDs.intersection(stateCache.knownWindowIDs).subtracting(currentIDs))
        lastWalkFrames = lastWalkFrames.filter { stateCache.knownWindowIDs.contains($0.key) }
        lastWalkElements = lastWalkElements.filter { stateCache.knownWindowIDs.contains($0.key) }
        for w in snapshot where stateCache.knownWindowIDs.contains(w.windowID) {
            if let frame = w.cachedFrame ?? w.frame { lastWalkFrames[w.windowID] = frame }
            lastWalkElements[w.windowID] = w.element
        }

        // macOS hands the keyboard on when a focused dialog closes: no
        // refocus under the cursor overrides it
        // one left on another desktop is not gone either: macOS picks the
        // focus on the desktop it shows
        let focusedGone = goneIDs.contains(focusedWindowID) && !focusedPopUpGone
            && !makingRoom.contains(focusedWindowID)
        if focusedPopUpGone {
            hyprLog(.notice, .focus, "focused pop-up \(focusedWindowID) gone — focus left to macOS")
        }

        var changes = WindowChanges(
            newWindows: newWindows,
            newOnDisabledMonitor: newOnDisabled,
            returned: returned,
            goneIDs: goneIDs,
            fullyForgottenIDs: fullyForgotten,
            screenDrift: drift,
            focusedWindowGone: focusedGone,
            requestsRecheck: false,
            returnedFromUserHide: fromUserHide,
            reopenedOntoHiddenWorkspace: reopenedOntoHidden,
            unfloated: unfloated
        )
        changes.ruleFloated = titled.floated.union(reopenFloated)
        changes.reopenedAfterClose = reopenedAfterClose
        changes.tabSwitches = pairs
        changes.focusedPopUpGone = focusedPopUpGone
        return changes
    }

    /// First sight of `w`: the cache half of admitting it. Known from now
    /// on, its owner and on-screen frame kept, auto-floated when policy or a
    /// disabled monitor says so (then in `newOnDisabled`).
    private func admitNew(_ w: HyprWindow, newOnDisabled: inout Set<CGWindowID>) {
        if let frame = w.frame {
            let onScreen = displayManager.screens.contains { screen in
                frame.isSubstantiallyVisible(on: displayManager.cgRect(for: screen))
            }
            if onScreen {
                stateCache.originalFrames[w.windowID] = frame
            }
        }
        stateCache.knownWindowIDs.insert(w.windowID)
        stateCache.windowOwners[w.windowID] = w.ownerPID

        // auto-float excluded apps, float rules, explicitly fixed-size
        // windows and quick look previews. a tile rule beats Never tile
        // but not a size HyprMac can't set
        let bundleID = bundleIDForPID(w.ownerPID) ?? w.bundleID
        let verdict = ruleBook.verdict(bundleID: bundleID, title: { self.windowTitle(w) })
        let sizeSettable = isWindowSizeSettable(w)
        // a recycled id starts over
        stateCache.popupWindowIDs.remove(w.windowID)
        stateCache.filePanelWindowIDs.remove(w.windowID)
        // an Open or Save panel floats where its app put it. one AX read, here
        let filePanel = !w.isQuickLookPanel && !w.isPopUpWindow && FloatingAdmissionPolicy.floatsAsFilePanel(
            rule: verdict, isFilePanel: { w.isFilePanel })
        if filePanel { stateCache.filePanelWindowIDs.insert(w.windowID) }
        if w.isPopUpWindow { popUpIDs.insert(w.windowID) }
        if let reason = FloatingAdmissionPolicy.reason(
            rule: verdict,
            isSizeSettable: sizeSettable,
            isQuickLookPanel: w.isQuickLookPanel,
            isFilePanel: filePanel,
            isPopUp: w.isPopUpWindow
        ) {
            stateCache.setFloating(true, window: w)
            let title = windowTitle(w)
            // one of the app's pop-ups, which hover must not focus (#114).
            // Never tile floats them too, so any floating reason counts. a
            // dialog or palette is left out of hover anyway, and stays in
            // front like any floater
            let popup = !w.isQuickLookPanel && !w.isPopUpWindow && FloatingAdmissionPolicy.isPopup(
                isSizeSettable: sizeSettable, title: title, hasCloseButton: { self.hasCloseButton(w) })
            if popup { stateCache.popupWindowIDs.insert(w.windowID) }
            if reason == .fixedSize {
                // read once, at first sight. some apps make a window
                // resizable a moment after it opens, so ask again
                fixedSizeRechecks[w.windowID] = (0, now().addingTimeInterval(Self.fixedSizeRecheckDelays[0]))
                // AX allowed the size: the app declared min equal to max
                let declared = w.isSizeSettable == true ? " (declares one fixed size)" : ""
                hyprLog(.notice, .discovery, "auto-float \(reason.rawValue)\(declared): '\(title ?? "?")' (\(w.windowID))"
                        + " \(bundleIDForPID(w.ownerPID) ?? "pid \(w.ownerPID)") — re-checked"
                        + " \(Self.fixedSizeRecheckDelays.count) times over"
                        + " \(Self.fixedSizeRecheckDelays.reduce(0, +))s"
                        + (popup ? "; a pop-up, hover leaves it alone" : ""))
            } else if reason == .popUp, let popUp = w.popUp {
                hyprLog(.notice, .discovery, "auto-float pop-up: '\(title ?? "?")' (\(w.windowID))"
                        + " \(bundleID ?? "pid \(w.ownerPID)") subrole=\(popUp.subrole ?? "nil")"
                        + " modal=\(popUp.isModal) — floats where its app put it")
            } else if reason == .filePanel {
                hyprLog(.notice, .discovery, "auto-float open or save panel: '\(title ?? "?")' (\(w.windowID))"
                        + " \(bundleID ?? "pid \(w.ownerPID)")")
            } else if reason == .floatRule, let rule = verdict?.rule {
                hyprLog(.notice, .discovery, "auto-float float rule: \(w.windowID) \(rule.bundleID)"
                        + " \(rule.matchDescription)")
            } else {
                hyprLog(.debug, .discovery, "auto-float \(reason.rawValue): '\(title ?? "?")'")
            }
            if popup, reason != .fixedSize {
                hyprLog(.notice, .discovery, "auto-float \(reason.rawValue): \(w.windowID) is a pop-up,"
                        + " hover leaves it alone")
                // apps often give a window its title or close button a moment
                // after it opens, so the mark is asked again like a fixed size
                fixedSizeRechecks[w.windowID] = (0, now().addingTimeInterval(Self.fixedSizeRecheckDelays[0]))
            }
        } else if case let .tile(rule)? = verdict, rule.match != nil {
            hyprLog(.notice, .discovery, "tile rule: \(w.windowID) \(rule.bundleID) \(rule.matchDescription)")
        }
        // a title that arrives late can still meet a title rule
        if verdict?.isWindowKind != true, !w.isQuickLookPanel, !w.isPopUpWindow,
           ruleBook.hasTitleRules(bundleID: bundleID) {
            titleRuleRechecks[w.windowID] = (0, now().addingTimeInterval(Self.titleRuleRecheckDelays[0]),
                                             windowTitle(w), stateCache.floatingWindowIDs.contains(w.windowID))
        }

        // auto-float on disabled monitors — surface so caller skips workspace assignment
        if let screen = displayManager.screen(for: w), workspaceManager.isMonitorDisabled(screen) {
            if !stateCache.floatingWindowIDs.contains(w.windowID) {
                stateCache.setFloating(true, window: w)
                hyprLog(.debug, .discovery, "auto-float on disabled monitor: '\(w.title ?? "?")'")
            }
            newOnDisabled.insert(w.windowID)
            // it floats for the monitor, whatever its size or title says
            fixedSizeRechecks[w.windowID] = nil
            titleRuleRechecks[w.windowID] = nil
            hyprLog(.debug, .discovery, "new window (disabled monitor): '\(w.title ?? "?")' (\(w.windowID))")
        } else {
            hyprLog(.debug, .discovery, "new window: '\(w.title ?? "?")' (\(w.windowID))")
        }
    }

    /// A window back after a verified close starts a new life, so the rules
    /// it missed while closed apply now, as at admission: a rule that
    /// floats it floats it, a tile rule tiles it if HyprMac can resize it,
    /// and the late-title re-check starts again. With no rule it keeps what
    /// it had. Its hand choice belonged to the last life (the caller forgets
    /// it), so it is not asked. The scratchpad and a disabled monitor keep
    /// their own.
    /// - Returns: the move it made, nil for none.
    private func reapplyRules(toReopened w: HyprWindow) -> FloatingAdmissionPolicy.RuleStep? {
        let id = w.windowID
        guard !w.isQuickLookPanel, !w.isPopUpWindow,
              !(workspaceManager.workspaceFor(id).map(ScratchpadID.isScratchpad) ?? false),
              !(displayManager.screen(for: w).map(workspaceManager.isMonitorDisabled) ?? false)
        else { return nil }
        let bundleID = bundleIDForPID(w.ownerPID) ?? w.bundleID
        let verdict = ruleBook.verdict(bundleID: bundleID, title: { self.windowTitle(w) })
        let floating = stateCache.floatingWindowIDs.contains(id)
        var step: FloatingAdmissionPolicy.RuleStep?
        if let verdict, verdict.floats, !floating {
            stateCache.setFloating(true, window: w)
            step = .float
        } else if let verdict, !verdict.floats, floating {
            if FloatingAdmissionPolicy.reason(rule: verdict, isSizeSettable: isWindowSizeSettable(w)) == nil {
                stateCache.setFloating(false, window: w)
                step = .tile
            } else {
                // as at admission: some apps make a window resizable a
                // moment after it shows
                fixedSizeRechecks[id] = (0, now().addingTimeInterval(Self.fixedSizeRecheckDelays[0]))
                hyprLog(.notice, .discovery, "reopen: \(id) a tile rule covers it but it is not resizable"
                        + " — stays floating, re-checked")
            }
        }
        if let step, let verdict {
            let rule = verdict.rule.map { "\($0.bundleID) \($0.matchDescription)" } ?? "Never tile"
            hyprLog(.notice, .discovery, "reopen: \(id) \(rule) — \(step == .float ? "floating" : "tiling") it")
        }
        if verdict?.isWindowKind != true, ruleBook.hasTitleRules(bundleID: bundleID) {
            titleRuleRechecks[id] = (0, now().addingTimeInterval(Self.titleRuleRecheckDelays[0]),
                                     windowTitle(w), stateCache.floatingWindowIDs.contains(id))
        }
        return step
    }

    /// The admit-only diff a workspace switch's transition hold allows once
    /// the switch is done. Only windows discovery has never known are taken:
    /// not known, not hidden (a ghost, a minimized or Cmd-H'd window), with
    /// no workspace assignment (nothing the switch parked or revealed), and
    /// readable in this walk. Those get the same cache half as in
    /// `computeChanges`. Nothing else in the snapshot is looked at: no
    /// gone, hidden, returned or held bookkeeping, no fixed-size re-check,
    /// no screen drift. The full poll after the hold does all of that.
    func computeAdmissions(snapshot: [HyprWindow], excludedBundleIDs: Set<String>,
                           floatingRules: [FloatingRule] = [],
                           unreadableWindowIDs: Set<CGWindowID> = []) -> WindowChanges {
        ruleBook = FloatingRuleBook(rules: floatingRules, excludedBundleIDs: excludedBundleIDs)
        var newWindows: [HyprWindow] = []
        var newOnDisabled: Set<CGWindowID> = []
        // a locked or asleep session's walk is not the desktop
        if !sessionInterruptionActive() {
            // a new window in the frame of a known one of its app that this
            // walk misses is a tab switch, and the full poll's to pair
            let running = Set(snapshot.map(\.ownerPID))
            let leavers = stateCache.knownWindowIDs.subtracting(snapshot.map(\.windowID))
                .compactMap { leaver($0, runningPIDs: running) }
            for w in snapshot where Self.isBrandNew(
                w.windowID, known: stateCache.knownWindowIDs, hidden: stateCache.hiddenWindowIDs,
                unreadable: unreadableWindowIDs, assigned: workspaceManager.workspaceFor(w.windowID) != nil)
                && !leavers.contains(where: {
                    $0.pid == w.ownerPID && TabSwitchPairing.stands(w.cachedFrame ?? w.frame, inPlaceOf: $0)
                }) {
                admitNew(w, newOnDisabled: &newOnDisabled)
                if w.isQuickLookPanel { quickLookPanelIDs.insert(w.windowID) }
                newWindows.append(w)
            }
        }
        return WindowChanges(newWindows: newWindows, newOnDisabledMonitor: newOnDisabled, returned: [],
                             goneIDs: [], fullyForgottenIDs: [], screenDrift: [],
                             focusedWindowGone: false, requestsRecheck: false)
    }

    /// A window id discovery has never known, so admitting it cannot touch
    /// any window the switch is moving.
    static func isBrandNew(_ id: CGWindowID, known: Set<CGWindowID>, hidden: Set<CGWindowID>,
                           unreadable: Set<CGWindowID>, assigned: Bool) -> Bool {
        !known.contains(id) && !hidden.contains(id) && !unreadable.contains(id) && !assigned
    }

    private func clearPopupMark(_ id: CGWindowID, because reason: String) {
        guard stateCache.popupWindowIDs.remove(id) != nil else { return }
        hyprLog(.notice, .discovery, "pop-up re-check: \(id) \(reason) — hover focuses it again")
    }

    /// Ask again whether the windows auto-floated as not resizable are.
    /// One that is now goes back to tiling: its floating flag clears and
    /// the caller's retile places it. One the user tiled meanwhile, one
    /// floating for another reason now, and one that left are dropped;
    /// one held this cycle keeps its turn.
    private func recheckFixedSize(_ snapshot: [HyprWindow]) -> Set<CGWindowID> {
        guard !fixedSizeRechecks.isEmpty else { return [] }
        let now = self.now()
        let byID = Dictionary(snapshot.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        var unfloated: Set<CGWindowID> = []
        for (id, entry) in fixedSizeRechecks.sorted(by: { $0.key < $1.key }) {
            guard let w = byID[id] else {
                if !stateCache.knownWindowIDs.contains(id) {
                    fixedSizeRechecks[id] = nil
                } else if now >= entry.due {
                    // held this cycle: same turn, asked after the same gap
                    fixedSizeRechecks[id] = (entry.attempts,
                                             now.addingTimeInterval(Self.fixedSizeRecheckDelays[entry.attempts]))
                }
                continue
            }
            guard now >= entry.due else { continue }
            guard stateCache.floatingWindowIDs.contains(id),
                  let workspace = workspaceManager.workspaceFor(id),
                  !ScratchpadID.isScratchpad(workspace),
                  !(displayManager.screen(for: w).map(workspaceManager.isMonitorDisabled) ?? false) else {
                fixedSizeRechecks[id] = nil
                continue
            }
            if isWindowSizeSettable(w) == true {
                fixedSizeRechecks[id] = nil
                // a window HyprMac can size is no pop-up
                clearPopupMark(id, because: "is resizable now")
                // resizable now, but a float rule that matches it keeps it floating
                if ruleBook.verdict(bundleID: bundleIDForPID(w.ownerPID) ?? w.bundleID,
                                    title: { self.windowTitle(w) })?
                    .floats == true {
                    hyprLog(.notice, .discovery, "auto-float re-check: \(id) is resizable now"
                            + " but a float rule covers it — stays floating")
                    continue
                }
                stateCache.setFloating(false, window: w)
                unfloated.insert(id)
                // this is not the user tiling it: a title rule still gets its turn
                titleRuleRechecks[id]?.floating = false
                hyprLog(.notice, .discovery, "auto-float re-check: '\(w.title ?? "?")' (\(id)) is resizable now"
                        + " — handing it back to tiling")
                continue
            }
            // still fixed size. a title or close button that arrived since
            // means it is an ordinary floater after all
            if stateCache.popupWindowIDs.contains(id),
               !FloatingAdmissionPolicy.isPopup(isSizeSettable: false, title: windowTitle(w),
                                                hasCloseButton: { self.hasCloseButton(w) }) {
                clearPopupMark(id, because: "has a title or close button now")
            }
            let next = entry.attempts + 1
            if next < Self.fixedSizeRecheckDelays.count {
                fixedSizeRechecks[id] = (next, now.addingTimeInterval(Self.fixedSizeRecheckDelays[next]))
            } else {
                fixedSizeRechecks[id] = nil
                hyprLog(.debug, .discovery, "auto-float re-check: \(id) still not resizable — stays floating")
            }
        }
        return unfloated
    }

    /// Ask the rules again about new windows whose title may have arrived
    /// since first sight. A window whose title changed and now meets a
    /// window-kind rule is floated or handed back to tiling once, and its
    /// re-check ends. One the user (or anything else) floated or tiled
    /// since, one that left, and one on the scratchpad or a disabled
    /// monitor are dropped. A tile rule doesn't tile a window HyprMac can't
    /// resize.
    private func recheckTitleRules(_ snapshot: [HyprWindow]) -> (floated: Set<CGWindowID>, tiled: Set<CGWindowID>) {
        guard !titleRuleRechecks.isEmpty else { return ([], []) }
        let now = self.now()
        let byID = Dictionary(snapshot.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        var floated: Set<CGWindowID> = []
        var tiled: Set<CGWindowID> = []
        for (id, entry) in titleRuleRechecks.sorted(by: { $0.key < $1.key }) {
            guard let w = byID[id] else {
                if !stateCache.knownWindowIDs.contains(id) {
                    titleRuleRechecks[id] = nil
                } else if now >= entry.due {
                    // held this cycle: same turn, asked after the same gap
                    titleRuleRechecks[id] = (entry.attempts,
                                             now.addingTimeInterval(Self.titleRuleRecheckDelays[entry.attempts]),
                                             entry.title, entry.floating)
                }
                continue
            }
            guard now >= entry.due else { continue }
            let floating = stateCache.floatingWindowIDs.contains(id)
            let workspace = workspaceManager.workspaceFor(id)
            guard floating == entry.floating, !hasManualChoice(id),
                  !(workspace.map(ScratchpadID.isScratchpad) ?? false),
                  !(displayManager.screen(for: w).map(workspaceManager.isMonitorDisabled) ?? false) else {
                titleRuleRechecks[id] = nil
                continue
            }
            // no workspace yet: this tick counts, the window waits for the next
            let title = workspace == nil ? entry.title : windowTitle(w)
            if workspace != nil, title != entry.title {
                let verdict = ruleBook.verdict(bundleID: bundleIDForPID(w.ownerPID) ?? w.bundleID,
                                               title: { title })
                if let verdict, verdict.isWindowKind {
                    titleRuleRechecks[id] = nil
                    let description = verdict.rule?.matchDescription ?? ""
                    if verdict.floats, !floating {
                        stateCache.setFloating(true, window: w)
                        floated.insert(id)
                        hyprLog(.notice, .discovery, "title rule re-check: \(id) now matches \(description)"
                                + " — floating it")
                    } else if !verdict.floats, floating {
                        if isWindowSizeSettable(w) == false {
                            hyprLog(.notice, .discovery, "title rule re-check: \(id) matches \(description)"
                                    + " but is not resizable — stays floating")
                        } else {
                            stateCache.setFloating(false, window: w)
                            tiled.insert(id)
                            hyprLog(.notice, .discovery, "title rule re-check: \(id) now matches \(description)"
                                    + " — handing it to tiling")
                        }
                    }
                    continue
                }
            }
            let next = entry.attempts + 1
            if next < Self.titleRuleRecheckDelays.count {
                titleRuleRechecks[id] = (next, now.addingTimeInterval(Self.titleRuleRecheckDelays[next]),
                                         title, entry.floating)
            } else {
                titleRuleRechecks[id] = nil
            }
        }
        return (floated, tiled)
    }

    /// Fully forget every window owned by `pid`.
    ///
    /// Called from the `appDidTerminate` path before scheduling a poll,
    /// so hidden or minimized windows owned by the dead app do not leak
    /// in the cache — those ids never appear in the gone-detect set
    /// because the gone path only sees windows still in
    /// `knownWindowIDs`.
    ///
    /// - Returns: the set of ids forgotten, so the caller can run
    ///   external cleanup for each.
    @discardableResult
    func forgetApp(_ pid: pid_t) -> Set<CGWindowID> {
        let ids = Set(stateCache.windowOwners.compactMap { $0.value == pid ? $0.key : nil })
        for id in ids { stateCache.forget(id) }
        return ids
    }

    // MARK: - private helpers

    /// Ask again about each reserved hidden id under a check, and apply
    /// `ReservationCheck.step`. A window back in this cycle's snapshot is the
    /// returned pass's. One the window server shows on screen that the walk
    /// could not read is not judged either: AX could not match it, and a
    /// failed match reads as absent.
    private func recheckReservations(currentIDs: Set<CGWindowID>, unreadable: Set<CGWindowID>,
                                     runningPIDs: Set<pid_t>, spaces: SpaceAnswers) {
        for (id, check) in reservationChecks.sorted(by: { $0.key < $1.key }) {
            guard stateCache.hiddenWindowIDs.contains(id), stateCache.reservedHiddenWindowIDs.contains(id) else {
                reservationChecks[id] = nil
                continue
            }
            guard !currentIDs.contains(id), !unreadable.contains(id),
                  let pid = stateCache.windowOwners[id], runningPIDs.contains(pid) else { continue }
            let space: ReservationCheck.SpaceRead = spaces.offSpace[id] != nil ? .offSpace
                : spaces.answered.contains(id) ? .elsewhere : .noAnswer
            // an app the walk is backing off from would answer nil without
            // being asked; that is not one of the few asks. the window
            // server's answer still counts
            let ax: (() -> AccessibilityManager.HiddenWindowState?)? = accessibility.isBackingOff(pid: pid)
                ? nil : { self.accessibility.hiddenWindowState(windowID: id, pid: pid) }
            let step = ReservationCheck.step(check, space: space, ax: ax)
            switch step {
            case .keep(let next):
                reservationChecks[id] = next
            case .release:
                reservationChecks[id] = nil
                stateCache.reservedHiddenWindowIDs.remove(id)
                userHiddenIDs.remove(id)
                minimizedOrAppHiddenIDs.remove(id)
                if check == .offSpace {
                    hyprLog(.notice, .discovery, "hidden window \(id) is on no hidden Space and its app no longer"
                            + " lists it — verified closed, releasing its workspace reservation")
                } else {
                    hyprLog(.debug, .discovery, "hidden window \(id) verified closed — releasing its workspace reservation")
                }
            case .settled(let minimizedOrAppHidden):
                reservationChecks[id] = nil
                if minimizedOrAppHidden { minimizedOrAppHiddenIDs.insert(id) }
            }
        }
    }

    /// Sweep cache state for ids that are no longer alive anywhere.
    ///
    /// Catches drift from edge cases the gone-detect pass misses: race
    /// conditions during a poll, terminated apps whose windows
    /// disappeared via a different path, hidden windows whose owners
    /// died. Returns the ids forgotten so the caller can run external
    /// cleanup.
    private func sweepStaleState(runningPIDs: Set<pid_t>) -> Set<CGWindowID> {
        var forgotten: Set<CGWindowID> = []

        // hidden windows whose owner pid died — fully forget
        for id in stateCache.hiddenWindowIDs {
            if let pid = stateCache.windowOwners[id], !runningPIDs.contains(pid) {
                stateCache.forget(id)
                forgotten.insert(id)
                hiddenAt.removeValue(forKey: id)
            }
        }
        // workspace assignments for ids we no longer track at all
        let live = stateCache.knownWindowIDs.union(stateCache.hiddenWindowIDs)
        for (id, _) in workspaceManager.allWindowWorkspaces() where !live.contains(id) {
            stateCache.forget(id)
            forgotten.insert(id)
        }
        // floating set / originalFrames / windowOwners shouldn't outlive known+hidden either
        for id in stateCache.floatingWindowIDs where !live.contains(id) {
            stateCache.forget(id); forgotten.insert(id)
        }
        for (id, _) in stateCache.originalFrames where !live.contains(id) {
            stateCache.forget(id); forgotten.insert(id)
        }
        for (id, _) in stateCache.windowOwners where !live.contains(id) {
            stateCache.forget(id); forgotten.insert(id)
        }

        return forgotten
    }

    /// Detect tiled windows whose physical screen no longer matches the
    /// screen of their recorded workspace.
    ///
    /// Sources include manual cross-monitor drag, dock-click activations
    /// that raise an app's window on the wrong screen, and close-then-
    /// reopen of an app that recycles its CGWindowID (Teams, Mail, etc.)
    /// — those come back via the `returned` path with a stale workspace
    /// assignment pointing at a now-hidden workspace.
    ///
    /// Floating windows are skipped (they can be anywhere by design),
    /// except a recycled-id reopen onto a hidden workspace, which drifts
    /// like a tiled one so the park repair does not re-park it.
    /// Windows without a substantially visible frame are skipped — that
    /// covers hide-corner park slivers and stale/transient AX reads, so
    /// drift only ever acts on a window the user can actually see.
    private func detectScreenDrift(_ allWindows: [HyprWindow],
                                   justReturned: Set<CGWindowID> = [])
        -> (drifts: [(windowID: CGWindowID, fromWorkspace: Int, toWorkspace: Int)],
            reopenedOntoHidden: Set<CGWindowID>) {
        let visibleWorkspaces = Set(workspaceManager.monitorWorkspace.values)
        let clock = now()
        driftExemptions = driftExemptions.filter { $0.value > clock }
        var drifts: [(CGWindowID, Int, Int)] = []
        var reopenedOntoHidden: Set<CGWindowID> = []
        for w in allWindows {
            guard let recordedWs = workspaceManager.workspaceFor(w.windowID) else { continue }
            // members of any scratchpad never drift — a tiled member is
            // non-floating and passes the floater skip below, and a parked
            // member that returns reads as reopened onto a hidden ws, so it
            // needs an explicit bail.
            guard !ScratchpadID.isScratchpad(recordedWs) else { continue }
            // a window that just returned from hidden while its recorded ws
            // is hidden is a recycled-id reopen — without reassignment it
            // ghosts untiled over the current workspace (invisible to FFM
            // and tiling) and teleports cross-monitor when clicked, and a
            // floater gets parked by the park repair. bypass the placement
            // guards so it lands where it visibly opened.
            let reopenedOntoHiddenWs = justReturned.contains(w.windowID)
                && !visibleWorkspaces.contains(recordedWs)
            // floating windows can be anywhere by design — skip, unless
            // reopened onto a hidden ws
            let floating = stateCache.floatingWindowIDs.contains(w.windowID)
            guard !floating || reopenedOntoHiddenWs else { continue }
            // majority frame overlap, not center-point: a min-size-crammed
            // window inflated across a monitor edge keeps a majority on its
            // own screen, and park slivers / stale off-screen frames fail
            // the substantial check entirely (the guard the doc above
            // promises).
            guard hasSubstantialOnScreenFrame(w),
                  let physicalScreen = majorityOverlapScreen(w) else { continue }
            // skip if the window sits on a disabled monitor — handled elsewhere
            guard !workspaceManager.isMonitorDisabled(physicalScreen) else { continue }
            // on its way to the cursor's monitor: left alone until it is
            // mostly on its workspace's screen
            let physicalWs = workspaceManager.workspaceForScreen(physicalScreen)
            if driftExemptions[w.windowID] != nil {
                guard physicalWs == recordedWs
                        || workspaceManager.homeScreenForWorkspace(recordedWs) == physicalScreen else { continue }
                driftExemptions.removeValue(forKey: w.windowID)
            }
            guard physicalWs != recordedWs else { continue }
            if !reopenedOntoHiddenWs {
                // with static workspace anchoring, a window whose recorded
                // workspace's home matches its physical screen is correctly
                // placed — even if some other workspace happens to be visible
                // on that screen right now.
                if let homeScreen = workspaceManager.homeScreenForWorkspace(recordedWs),
                   homeScreen == physicalScreen { continue }
                // recorded ws hidden: never drift. on Tahoe, AX can return
                // the old pre-hide frame for >1 sec after the position write,
                // so a stale read would falsely conclude the window drifted
                // (logs 2026-05-04 09:53:01.998). when the recorded ws is
                // shown again, the tile pass places the window correctly.
                if !visibleWorkspaces.contains(recordedWs) { continue }
            }
            drifts.append((w.windowID, recordedWs, physicalWs))
            if reopenedOntoHiddenWs { reopenedOntoHidden.insert(w.windowID) }
            hyprLog(.notice, .discovery, "drift: '\(w.title ?? "?")' (\(w.windowID)) ws\(recordedWs) → ws\(physicalWs) (now on \(physicalScreen.localizedName))\(reopenedOntoHiddenWs ? " [reopened onto hidden ws\(floating ? ", floating" : "")]" : "")")
        }
        return (drifts, reopenedOntoHidden)
    }

    /// Screen with the largest overlap area with `w`'s frame, or nil when
    /// the frame overlaps no screen. Center-point resolution misjudges
    /// windows protruding across a monitor edge.
    private func majorityOverlapScreen(_ w: HyprWindow) -> NSScreen? {
        guard let frame = w.frame else { return nil }
        var best: (screen: NSScreen, area: CGFloat)?
        for screen in displayManager.screens {
            let overlap = frame.intersection(displayManager.cgRect(for: screen))
            guard !overlap.isNull else { continue }
            let area = overlap.width * overlap.height
            if area > (best?.area ?? 0) { best = (screen, area) }
        }
        return best?.screen
    }

    /// `true` when more than half of `w`'s frame is visible on any
    /// enabled screen. Hide-corner-parked windows have a single-pixel
    /// sliver on screen so they fail this check; a genuinely returned
    /// window with a real on-screen frame passes.
    ///
    /// Conservative on missing data: a nil or zero-area frame returns
    /// `false` so we do not drift a window we cannot inspect.
    private func hasSubstantialOnScreenFrame(_ w: HyprWindow) -> Bool {
        guard let frame = w.frame else { return false }
        let frameArea = frame.width * frame.height
        guard frameArea > 0 else { return false }
        var visibleArea: CGFloat = 0
        for screen in displayManager.screens {
            let overlap = frame.intersection(displayManager.cgRect(for: screen))
            if !overlap.isNull { visibleArea += overlap.width * overlap.height }
        }
        return visibleArea / frameArea > 0.5
    }

}

/// Why a reserved hidden window is still asked about. One per id, so a
/// window is never under two checks that disagree.
enum ReservationCheck: Equatable {
    /// AX could not answer when it went: asked again a few times
    case unverified(attempts: Int)
    /// the window server had it on a Space its display does not show, where
    /// AX cannot see it
    case offSpace

    /// What the window server said of the window this cycle.
    enum SpaceRead: Equatable {
        /// on a Space its display does not show
        case offSpace
        /// answered: on a current Space, or on none
        case elsewhere
        /// the question failed
        case noAnswer
    }

    enum Step: Equatable {
        case keep(ReservationCheck)
        /// a verified close: the reservation goes
        case release
        /// AX gave a real answer that keeps the reservation, or the asks ran
        /// out; asked no more
        case settled(minimizedOrAppHidden: Bool)
    }

    /// The one transition. Seen on another Space, it stays so whatever AX
    /// says. Known to be on another Space with no answer now: kept, never
    /// closed on a failed question. Otherwise AX decides as it always has,
    /// and is asked only then; `ax` is nil when AX cannot be asked this
    /// cycle, and nothing changes.
    static func step(_ check: ReservationCheck, space: SpaceRead,
                     ax: (() -> AccessibilityManager.HiddenWindowState?)?) -> Step {
        if space == .offSpace { return .keep(.offSpace) }
        if check == .offSpace, space == .noAnswer { return .keep(.offSpace) }
        guard let ax else { return .keep(check) }
        switch ax() {
        case .absent?: return .release
        case .minimized?, .appHidden?: return .settled(minimizedOrAppHidden: true)
        case .present?: return .settled(minimizedOrAppHidden: false)
        case nil:
            guard case let .unverified(attempts) = check else { return .keep(.unverified(attempts: 0)) }
            // one AX round trip per cycle; stop asking after a few, still reserved
            return attempts + 1 >= WindowDiscoveryService.maxReverifyAttempts
                ? .settled(minimizedOrAppHidden: false) : .keep(.unverified(attempts: attempts + 1))
        }
    }
}
