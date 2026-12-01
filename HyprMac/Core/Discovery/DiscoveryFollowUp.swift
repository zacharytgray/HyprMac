// Follow-up polls for a window an app announced that no poll has admitted
// yet, and the on-screen evidence that says one is still out there.

import ApplicationServices
import CoreGraphics
import Foundation

/// After a window create (or a focus event that shows an unseen window),
/// the first poll can run before AX lists the window or answers for its
/// frame. Nothing else asks again: the next event or the 10 s reconcile
/// did. A watch keeps asking on a short backoff until a poll admits a
/// window of that app or the budget runs out.
///
/// Evidence comes from the window server: an on-screen layer-0 window of
/// the app that discovery does not know. The first retry after a create
/// is blind, since the window may not be on screen yet; later ones need
/// that evidence. A focus or main-window event triggers a poll only for an
/// unknown window no poll has walked past yet, so a window discovery
/// rejects (a dialog, an excluded app) costs one poll, not one per focus.
///
/// A window a watch spent its whole budget on is no evidence for the next
/// watch while it stays on screen. Safari keeps two layer-0 windows up
/// that AX never lists, and sends a create for every popover; each of
/// those used to cost the create poll and three retries, four walks of
/// the desktop for a window that was never coming.
///
/// Pure: the caller supplies the clock and the window list.
struct DiscoveryFollowUp {
    /// waits before each retry, from the poll that missed
    static let backoff: [TimeInterval] = [0.3, 0.6, 1.2]
    /// a poll this soon after the event was already pending when it came.
    /// the trailing poll the event asked for is its first real look
    static let minimumLook: TimeInterval = 0.15
    /// smaller on-screen windows are not counted as evidence
    static let minimumSide: CGFloat = 40

    struct Watch: Equatable {
        let pid: pid_t
        let reason: String
        let since: TimeInterval
        var retries = 0
        /// a create gets one retry without on-screen evidence
        let blindRetry: Bool
    }

    enum Outcome: Equatable {
        case admitted(pid: pid_t, windowIDs: [CGWindowID], afterMS: Int, retries: Int, reason: String)
        case retry(pid: pid_t, after: TimeInterval, attempt: Int, unknown: [CGWindowID], reason: String)
        /// budget spent with unknown windows still on screen
        case gaveUp(pid: pid_t, retries: Int, unknown: [CGWindowID], afterMS: Int, reason: String)
        /// nothing unknown on screen any more: the window was admitted
        /// earlier, or the create was for something that is not a window
        case settled(pid: pid_t, retries: Int, reason: String)
    }

    private(set) var watches: [pid_t: Watch] = [:]
    /// unknown on-screen windows a finished poll walked past
    private(set) var seenByPoll: Set<CGWindowID> = []
    /// unknown windows a poll was already asked for, until it runs
    private(set) var asked: Set<CGWindowID> = []
    /// unknown on-screen windows a watch gave up on, until they leave the
    /// screen. The reconcile still looks at them
    private(set) var givenUp: Set<CGWindowID> = []
    /// when each unknown on-screen window was first noticed
    private(set) var firstSeen: [CGWindowID: TimeInterval] = [:]
    /// the last AX event from each app, for the reconcile line
    private(set) var lastEvent: [pid_t: (kind: String, at: TimeInterval)] = [:]
    private(set) var lastCreate: [pid_t: TimeInterval] = [:]

    /// Unknown on-screen layer-0 windows by app. `hidden` is the hidden
    /// windows to leave alone (`heldIDs`). `filtered` are the windows
    /// the last walk read and its filter kept out: a browser's dropdown or
    /// hover card is listed by AX and answered for, so it is not a window a
    /// later poll could still admit. Every one of them used to cost its
    /// create three retries.
    static func unknownOnScreen(_ windows: [StackedWindow], known: Set<CGWindowID>,
                                hidden: Set<CGWindowID>, filtered: Set<CGWindowID> = [],
                                ownPID: pid_t) -> [pid_t: [CGWindowID]] {
        var result: [pid_t: [CGWindowID]] = [:]
        for w in windows where w.layer == 0 && w.alpha > 0.01 && w.ownerPID != ownPID {
            guard let b = w.bounds, b.width >= minimumSide, b.height >= minimumSide,
                  !known.contains(w.windowID), !hidden.contains(w.windowID),
                  !filtered.contains(w.windowID) else { continue }
            result[w.ownerPID, default: []].append(w.windowID)
        }
        return result
    }

    /// The ids an unseen-window check leaves alone: known windows, hidden
    /// ones that keep a slot (minimized, Cmd-H'd, on another Space) and
    /// what the last walk filtered out. A closed window is hidden with no
    /// slot, so its id back on screen is a reopen to poll for.
    /// BetterTouchTool reuses its settings window's id, and that window sat
    /// under the pointer unmanaged until the reconcile.
    static func heldIDs(_ cache: WindowStateCache, filtered: Set<CGWindowID>) -> Set<CGWindowID> {
        cache.knownWindowIDs.union(cache.reservedHiddenWindowIDs).union(filtered)
    }

    /// `unknownOnScreen` against what `cache` holds (`heldIDs`).
    static func unknownOnScreen(_ windows: [StackedWindow], cache: WindowStateCache,
                                filtered: Set<CGWindowID>, ownPID: pid_t) -> [pid_t: [CGWindowID]] {
        unknownOnScreen(windows, known: cache.knownWindowIDs, hidden: cache.reservedHiddenWindowIDs,
                        filtered: filtered, ownPID: ownPID)
    }

    mutating func noteEvent(_ kind: String, pid: pid_t, now: TimeInterval) {
        lastEvent[pid] = (kind, now)
        if kind == "windowCreated" { lastCreate[pid] = now }
    }

    /// Start watching `pid`. A watch already running keeps its start and
    /// budget, so a burst of creates stays bounded.
    mutating func watch(pid: pid_t, reason: String, blindRetry: Bool, now: TimeInterval) {
        guard watches[pid] == nil else { return }
        watches[pid] = Watch(pid: pid, reason: reason, since: now, blindRetry: blindRetry)
    }

    /// The app's unknown windows that no poll has walked past or been
    /// asked for yet; they count as asked for from here. Each is noted as
    /// seen on screen from now if it was not already.
    mutating func unpolled(_ ids: [CGWindowID], now: TimeInterval) -> [CGWindowID] {
        for id in ids where firstSeen[id] == nil { firstSeen[id] = now }
        let fresh = ids.filter { !seenByPoll.contains($0) && !asked.contains($0) }
        asked.formUnion(fresh)
        return fresh
    }

    /// Window-server evidence of unknown windows, by app: the ones no poll
    /// has walked past or been asked for yet, each app's watched from now.
    /// The caller asks one poll for what comes back. A window counts once:
    /// asking again before the poll, or after a poll walked past it, gives
    /// nothing.
    mutating func ask(_ unknown: [pid_t: [CGWindowID]], reason: String,
                      now: TimeInterval) -> [(pid: pid_t, windowIDs: [CGWindowID])] {
        var result: [(pid: pid_t, windowIDs: [CGWindowID])] = []
        for (pid, ids) in unknown.sorted(by: { $0.key < $1.key }) {
            let fresh = unpolled(ids, now: now)
            guard !fresh.isEmpty else { continue }
            watch(pid: pid, reason: reason, blindRetry: false, now: now)
            result.append((pid, fresh.sorted()))
        }
        return result
    }

    /// How long `id` has been on screen as far as HyprMac saw, nil if never.
    func onScreenMS(_ id: CGWindowID, now: TimeInterval) -> Int? {
        firstSeen[id].map { Int(((now - $0) * 1000).rounded()) }
    }

    /// Settle every watch against a finished poll. `admitted` holds the
    /// windows this poll made known, by app; `unknown` is the window
    /// server's unknown on-screen windows read after it. `lookedAt` is
    /// what the walk itself saw (`AccessibilityManager.lookedAtWindowIDs`),
    /// nil for all of `unknown`. Only those count as walked past: a window
    /// that showed after the walk read the window list, or one of an app
    /// the walk skipped or that did not answer, was never looked at. Such a
    /// window used to count anyway, so the tick never asked for it: a
    /// stalled app's window sat on screen 1.7 s until its backoff ended.
    mutating func afterPoll(admitted: [pid_t: [CGWindowID]], unknown: [pid_t: [CGWindowID]],
                            lookedAt: Set<CGWindowID>? = nil, now: TimeInterval) -> [Outcome] {
        let onScreen = Set(unknown.values.joined())
        for id in onScreen where firstSeen[id] == nil { firstSeen[id] = now }
        // admitted and departed windows drop out here, so read `onScreenMS`
        // for this poll's newcomers before calling
        firstSeen = firstSeen.filter { onScreen.contains($0.key) }
        seenByPoll = lookedAt.map(onScreen.intersection) ?? onScreen
        asked = []
        givenUp.formIntersection(onScreen)

        var outcomes: [Outcome] = []
        for pid in watches.keys.sorted() {
            guard var w = watches[pid] else { continue }
            let afterMS = Int(((now - w.since) * 1000).rounded())
            if let ids = admitted[pid], !ids.isEmpty {
                outcomes.append(.admitted(pid: pid, windowIDs: ids.sorted(), afterMS: afterMS,
                                          retries: w.retries, reason: w.reason))
                watches[pid] = nil
                continue
            }
            if now - w.since < Self.minimumLook { continue }
            let left = (unknown[pid] ?? []).filter { !givenUp.contains($0) }.sorted()
            let evidence = !left.isEmpty || (w.blindRetry && w.retries == 0)
            if w.retries < Self.backoff.count, evidence {
                outcomes.append(.retry(pid: pid, after: Self.backoff[w.retries], attempt: w.retries + 1,
                                       unknown: left, reason: w.reason))
                w.retries += 1
                watches[pid] = w
            } else if left.isEmpty {
                outcomes.append(.settled(pid: pid, retries: w.retries, reason: w.reason))
                watches[pid] = nil
            } else {
                outcomes.append(.gaveUp(pid: pid, retries: w.retries, unknown: left,
                                        afterMS: afterMS, reason: w.reason))
                givenUp.formUnion(left)
                watches[pid] = nil
            }
        }
        return outcomes
    }

    /// Drop everything for an app that quit.
    mutating func forget(pid: pid_t) {
        watches[pid] = nil
        lastEvent[pid] = nil
        lastCreate[pid] = nil
    }
}

/// Notices windows discovery has not seen between polls, for apps that post
/// no AX event when a window opens. BetterTouchTool's settings windows sent
/// none, and sat untiled under the pointer for 8 s until the reconcile.
///
/// Two sources. Hover names the unknown window under the pointer, at most
/// once per `hoverRecheck` per window. A short tick diffs the window
/// server's on-screen ids, which costs about a fifth of a full window list
/// read, and describes only ids it has not settled yet. What either finds
/// goes through `DiscoveryFollowUp.ask`, so a window costs one poll.
///
/// Pure: the caller supplies the clock, the lists and the app lookup.
struct UnseenWindowWatch {
    /// how often the on-screen ids are diffed. about 0.1 ms of CPU a read
    /// with 20 windows, so 2 reads a second stay far under 0.1% of a core
    static let listInterval: TimeInterval = 0.5
    /// one hover look per window this often at most
    static let hoverRecheck: TimeInterval = 1
    /// ticks a window that is not ready yet (fading in, still tiny, its app
    /// not regular yet) is described again before it is let go
    static let notReadyLooks = 6

    enum Verdict: Equatable {
        /// an ordinary window the walk would read: worth a poll
        case candidate
        /// never one: another layer, or our own
        case rejected
        /// may become one in a moment
        case notReady
    }

    /// on-screen ids already decided, until they leave the screen
    private(set) var settled: Set<CGWindowID> = []
    /// known windows on screen at the last tick
    private(set) var knownOnScreen: Set<CGWindowID> = []
    private(set) var looks: [CGWindowID: Int] = [:]
    private var hoverLooked: [CGWindowID: TimeInterval] = [:]

    /// Whether hover may look at `id` now, at most once per `hoverRecheck`.
    mutating func hoverShouldLook(_ id: CGWindowID, now: TimeInterval) -> Bool {
        hoverLooked = hoverLooked.filter { now - $0.value < Self.hoverRecheck }
        guard hoverLooked[id] == nil else { return false }
        hoverLooked[id] = now
        return true
    }

    /// One tick. `listed` is the on-screen ids, `skip` the ids discovery
    /// already holds (known, hidden with a slot, filtered by the last
    /// walk). Returns
    /// the windows worth a poll, by app. `describe` runs only when an id is
    /// neither skipped nor settled, which is rare between window changes.
    mutating func listTick(listed: [CGWindowID], skip: Set<CGWindowID>,
                           describe: ([CGWindowID]) -> [StackedWindow],
                           isRegular: (pid_t) -> Bool, ownPID: pid_t) -> [pid_t: [CGWindowID]] {
        let present = Set(listed)
        settled.formIntersection(present)
        looks = looks.filter { present.contains($0.key) }
        let fresh = listed.filter { $0 != 0 && !skip.contains($0) && !settled.contains($0) }
        guard !fresh.isEmpty else { return [:] }
        let described = describe(fresh)
        // the window server no longer has one it did not describe
        settled.formUnion(Set(fresh).subtracting(described.map(\.windowID)))
        var result: [pid_t: [CGWindowID]] = [:]
        for window in described {
            let id = window.windowID
            switch Self.verdict(window, isRegular: isRegular, ownPID: ownPID) {
            case .candidate:
                settled.insert(id)
                looks[id] = nil
                result[window.ownerPID, default: []].append(id)
            case .rejected:
                settled.insert(id)
                looks[id] = nil
            case .notReady:
                let count = (looks[id] ?? 0) + 1
                if count >= Self.notReadyLooks {
                    settled.insert(id)
                    looks[id] = nil
                } else {
                    looks[id] = count
                }
            }
        }
        return result
    }

    /// Known windows that left the on-screen list since the last tick and
    /// are still known: closed, minimized, Cmd-H'd or on another Space. An
    /// app with no AX observer, or one that refused the destroy
    /// subscription, sends no event for a close, which then waited for the
    /// 10 s reconcile. The caller polls once for them; a window a poll
    /// already let go is no longer known and asks nothing.
    mutating func departures(listed: [CGWindowID], known: Set<CGWindowID>) -> Set<CGWindowID> {
        let onScreen = Set(listed).intersection(known)
        let left = knownOnScreen.intersection(known).subtracting(onScreen)
        knownOnScreen = onScreen
        return left
    }

    /// What a window the tick has not settled is. The same size and
    /// visibility bar as `DiscoveryFollowUp.unknownOnScreen`. A window of
    /// an app that is not regular counts once it is big enough for the walk
    /// to ask that app (`AccessibilityManager.isWalkedOtherApp`):
    /// BetterTouchTool shows its settings while still an accessory app.
    /// An app can turn regular as it shows its first window, so a smaller
    /// one is not final.
    static func verdict(_ window: StackedWindow, isRegular: (pid_t) -> Bool, ownPID: pid_t) -> Verdict {
        guard window.layer == 0, window.ownerPID != ownPID else { return .rejected }
        let side = DiscoveryFollowUp.minimumSide
        guard window.alpha > 0.01, let bounds = window.bounds,
              bounds.width >= side, bounds.height >= side else { return .notReady }
        let walkedAnyway = bounds.width >= WindowAdmissionFilter.minimumPopUpSide
            && bounds.height >= WindowAdmissionFilter.minimumPopUpSide
        guard walkedAnyway || isRegular(window.ownerPID) else { return .notReady }
        return .candidate
    }
}

/// The window a windowCreated event named: the id its element gives, nil
/// when the app did not answer, and the element itself.
struct CreatedWindow {
    let windowID: CGWindowID?
    let element: AXUIElement?
}

/// Whether a windowCreated is worth a walk of the desktop. Most are not:
/// 673 of 799 create walks on the MacBook found nothing, and Messages
/// alone sent 963 creates in a day. Each one cost the create poll and its
/// blind retry, two walks of every app.
///
/// A walk can only admit a window the window server shows on screen, so
/// each create gets two cheap looks instead, at the times the two walks
/// ran: the 0.2 s debounce, and the blind retry 0.3 s after it. A look
/// walks when the app has an on-screen window discovery does not know (on
/// a layer the walk reads), or when the event's own window is one
/// discovery knows whose AX element no longer answers (the app re-created
/// it: only a walk adopts the new one), or when its id did not read. Otherwise the create is
/// let go; a window that shows later still meets the 0.5 s window-list
/// tick and the reconcile, as it did after the blind retry before.
///
/// Pure: the caller supplies the clock, the looks and the timers.
struct CreatedWalkGate {
    /// the create debounce. a burst inside it shares one look
    static let firstLook: TimeInterval = 0.2
    /// where the create poll's blind retry ran
    static let secondLook: TimeInterval = DiscoveryFollowUp.backoff[0]

    struct Entry {
        let pid: pid_t
        /// the first event's time, for the watch
        let since: TimeInterval
        let due: TimeInterval
        var look = 1
        var created: [CreatedWindow] = []
    }

    enum Decision: Equatable {
        case walk(pid: pid_t, since: TimeInterval, blindRetry: Bool, reason: String)
        case lookAgain(after: TimeInterval)
        case letGo(pid: pid_t, windowIDs: [CGWindowID])
    }

    private(set) var entries: [Int: Entry] = [:]
    private var nextID = 0

    /// Note one create. Joins the app's pending first look when that is
    /// still at least `DiscoveryFollowUp.minimumLook` away, like a poll
    /// already pending; otherwise opens a new one. Returns the entry and
    /// whether the caller arms a look for it.
    mutating func note(pid: pid_t, created: CreatedWindow, now: TimeInterval) -> (entry: Int, isNew: Bool) {
        if let (id, _) = entries.first(where: {
            $0.value.pid == pid && $0.value.look == 1 && $0.value.due - now >= DiscoveryFollowUp.minimumLook
        }) {
            entries[id]?.created.append(created)
            return (id, false)
        }
        nextID += 1
        entries[nextID] = Entry(pid: pid, since: now, due: now + Self.firstLook, created: [created])
        return (nextID, true)
    }

    /// Settle one look. `reason` is `walkReason` for the entry's app, nil
    /// when the look found nothing.
    mutating func decide(entry id: Int, reason: String?) -> Decision? {
        guard var entry = entries[id] else { return nil }
        if let reason {
            entries[id] = nil
            return .walk(pid: entry.pid, since: entry.since, blindRetry: entry.look == 1, reason: reason)
        }
        if entry.look == 1 {
            entry.look = 2
            entries[id] = entry
            return .lookAgain(after: Self.secondLook)
        }
        entries[id] = nil
        return .letGo(pid: entry.pid, windowIDs: entry.created.compactMap(\.windowID).sorted())
    }

    /// Why a look walks, nil for no walk. `unknownOnScreen` is the app's
    /// on-screen windows discovery neither knows nor filtered out.
    /// `isKnown` and `elementLive` ask discovery about one event window:
    /// whether the element it holds for that id still answers. The event's
    /// own element is no test: TextEdit's differs from the one a walk
    /// lists, and both answer.
    static func walkReason(created: [CreatedWindow], unknownOnScreen: [CGWindowID],
                           isKnown: (CGWindowID) -> Bool,
                           elementLive: (CreatedWindow) -> Bool) -> String? {
        if !unknownOnScreen.isEmpty { return "unknown on screen \(unknownOnScreen.sorted())" }
        for window in created {
            guard let id = window.windowID else { return "window id unread" }
            if isKnown(id), !elementLive(window) { return "AX element re-created for \(id)" }
        }
        return nil
    }

    /// The app's on-screen windows a walk could still admit: on a layer
    /// the walk reads, not known, and not filtered out by the last walk.
    /// No size or alpha bar, so nothing the walk would take is missed.
    static func unknownOnScreen(_ windows: [StackedWindow], pid: pid_t, known: Set<CGWindowID>,
                                filtered: Set<CGWindowID>) -> [CGWindowID] {
        windows.filter {
            $0.ownerPID == pid && WindowAdmissionFilter.walkedLayers.contains($0.layer)
                && !known.contains($0.windowID) && !filtered.contains($0.windowID)
        }.map(\.windowID).sorted()
    }

    /// Drop every pending look (stop).
    mutating func reset() {
        entries = [:]
    }
}
