import XCTest
@testable import HyprMac

// DiscoveryFollowUpTests pin the bounded re-poll after a window create and
// the on-screen evidence a focus event uses to ask for discovery.

final class DiscoveryFollowUpTests: XCTestCase {

    private let pid: pid_t = 1159

    private func win(_ id: CGWindowID, pid: pid_t = 1159, layer: Int = 0,
                     size: CGFloat = 400, alpha: CGFloat = 1) -> StackedWindow {
        StackedWindow(windowID: id, ownerPID: pid, layer: layer,
                      bounds: CGRect(x: 0, y: 0, width: size, height: size), alpha: alpha)
    }

    func testUnknownOnScreenKeepsOnlyLargeVisibleLayerZeroWindowsDiscoveryDoesNotKnow() {
        let windows = [
            win(1), win(2), win(3, layer: 3), win(4, size: 20), win(5, alpha: 0),
            win(6, pid: 99), win(7), win(8, pid: 2),
        ]
        let unknown = DiscoveryFollowUp.unknownOnScreen(windows, known: [1], hidden: [7], ownPID: 2)
        XCTAssertEqual(unknown, [1159: [2], 99: [6]])
    }

    func testAWindowTheWalkReadAndFilteredOutIsNotUnknown() {
        // Helium's dropdown: AX lists it, the filter drops it by subrole
        let windows = [win(1), win(105605), win(105606)]
        let unknown = DiscoveryFollowUp.unknownOnScreen(windows, known: [1], hidden: [],
                                                        filtered: [105605], ownPID: 2)
        XCTAssertEqual(unknown, [1159: [105606]])
    }

    func testARoleReadThatTimedOutIsNoFilterAnswer() {
        // a busy app: the role read hits the messaging timeout, the id answers
        XCTAssertFalse(AccessibilityManager.isFilterAnswer(.role, roleError: .cannotComplete))
        XCTAssertFalse(AccessibilityManager.isFilterAnswer(.role, roleError: .failure))
        // the app answered: no role, or a role that is not a window
        XCTAssertTrue(AccessibilityManager.isFilterAnswer(.role, roleError: .success))
        XCTAssertTrue(AccessibilityManager.isFilterAnswer(.role, roleError: .noValue))
        XCTAssertTrue(AccessibilityManager.isFilterAnswer(.role, roleError: .attributeUnsupported))
        // only the role read decides: a nil subrole or modal reads as standard
        XCTAssertTrue(AccessibilityManager.isFilterAnswer(.subrole, roleError: .success))
        XCTAssertTrue(AccessibilityManager.isFilterAnswer(.modal, roleError: .success))
    }

    func testACreateForAFilteredPopupCostsTheBlindRetryOnly() {
        var f = DiscoveryFollowUp()
        let unknown = DiscoveryFollowUp.unknownOnScreen([win(105605)], known: [], hidden: [],
                                                        filtered: [105605], ownPID: 2)
        XCTAssertEqual(retries(&f, unknown: unknown[pid] ?? [], from: 0), 1)
    }

    func testAPollThatAdmitsTheAppsWindowEndsTheWatch() {
        var f = DiscoveryFollowUp()
        f.watch(pid: pid, reason: "windowCreated", blindRetry: true, now: 0)
        let out = f.afterPoll(admitted: [pid: [4628]], unknown: [:], now: 0.2)
        XCTAssertEqual(out, [.admitted(pid: pid, windowIDs: [4628], afterMS: 200, retries: 0, reason: "windowCreated")])
        XCTAssertTrue(f.watches.isEmpty)
    }

    func testMissedWindowRetriesOnTheBackoffThenGivesUp() {
        // the incident: AX never lists the window the window server shows
        var f = DiscoveryFollowUp()
        f.watch(pid: pid, reason: "windowCreated", blindRetry: true, now: 0)
        var delays: [TimeInterval] = []
        var t = 0.2
        for _ in 0..<3 {
            let out = f.afterPoll(admitted: [:], unknown: [pid: [4628]], now: t)
            guard case let .retry(_, after, _, unknown, _) = out.first else { return XCTFail("\(out)") }
            XCTAssertEqual(unknown, [4628])
            delays.append(after)
            t += after
        }
        XCTAssertEqual(delays, [0.3, 0.6, 1.2])
        let last = f.afterPoll(admitted: [:], unknown: [pid: [4628]], now: t)
        XCTAssertEqual(last, [.gaveUp(pid: pid, retries: 3, unknown: [4628], afterMS: 2300, reason: "windowCreated")])
        XCTAssertTrue(f.watches.isEmpty)
    }

    /// Runs a create watch to its end against `unknown` and returns how
    /// many polls it asked for after the first.
    private func retries(_ f: inout DiscoveryFollowUp, unknown: [CGWindowID], from start: TimeInterval) -> Int {
        f.watch(pid: pid, reason: "windowCreated", blindRetry: true, now: start)
        var t = start + 0.2
        var count = 0
        while true {
            let out = f.afterPoll(admitted: [:], unknown: unknown.isEmpty ? [:] : [pid: unknown], now: t)
            guard case let .retry(_, after, _, _, _) = out.first else { return count }
            count += 1
            t += after
        }
    }

    func testAWindowAWatchGaveUpOnIsNoEvidenceForTheNextCreate() {
        // Safari: two layer-0 windows AX never lists, and a create per popover
        var f = DiscoveryFollowUp()
        XCTAssertEqual(retries(&f, unknown: [104038, 104075], from: 0), 3)
        XCTAssertEqual(f.givenUp, [104038, 104075])
        // the next create gets its blind retry and nothing more
        XCTAssertEqual(retries(&f, unknown: [104038, 104075], from: 10), 1)
        XCTAssertTrue(f.watches.isEmpty)
    }

    func testANewUnknownWindowBesideAGivenUpOneGetsTheWholeBudget() {
        var f = DiscoveryFollowUp()
        _ = retries(&f, unknown: [104038], from: 0)
        f.watch(pid: pid, reason: "windowCreated", blindRetry: true, now: 10)
        let out = f.afterPoll(admitted: [:], unknown: [pid: [104038, 105000]], now: 10.2)
        XCTAssertEqual(out, [.retry(pid: pid, after: 0.3, attempt: 1, unknown: [105000], reason: "windowCreated")])
        f.forget(pid: pid)
        XCTAssertEqual(retries(&f, unknown: [104038, 105000], from: 20), 3)
    }

    func testAGivenUpWindowThatLeftTheScreenCountsAgainWhenItComesBack() {
        var f = DiscoveryFollowUp()
        _ = retries(&f, unknown: [104038], from: 0)
        _ = f.afterPoll(admitted: [:], unknown: [:], now: 10)
        XCTAssertTrue(f.givenUp.isEmpty)
        XCTAssertEqual(retries(&f, unknown: [104038], from: 20), 3)
    }

    func testRetryThatFindsTheWindowStops() {
        var f = DiscoveryFollowUp()
        f.watch(pid: pid, reason: "windowCreated", blindRetry: true, now: 0)
        _ = f.afterPoll(admitted: [:], unknown: [pid: [4628]], now: 0.2)
        let out = f.afterPoll(admitted: [pid: [4628]], unknown: [:], now: 0.5)
        XCTAssertEqual(out, [.admitted(pid: pid, windowIDs: [4628], afterMS: 500, retries: 1, reason: "windowCreated")])
    }

    func testCreateGetsOneBlindRetryThenSettlesWithNothingOnScreen() {
        // Dia sends its create after the focus poll already admitted the
        // window: nothing is left to find, so one extra look and done
        var f = DiscoveryFollowUp()
        f.watch(pid: pid, reason: "windowCreated", blindRetry: true, now: 0)
        let first = f.afterPoll(admitted: [:], unknown: [:], now: 0.2)
        XCTAssertEqual(first, [.retry(pid: pid, after: 0.3, attempt: 1, unknown: [], reason: "windowCreated")])
        let second = f.afterPoll(admitted: [:], unknown: [:], now: 0.5)
        XCTAssertEqual(second, [.settled(pid: pid, retries: 1, reason: "windowCreated")])
    }

    func testFocusWatchHasNoBlindRetry() {
        var f = DiscoveryFollowUp()
        f.watch(pid: pid, reason: "axMain", blindRetry: false, now: 0)
        XCTAssertEqual(f.afterPoll(admitted: [:], unknown: [:], now: 0.2),
                       [.settled(pid: pid, retries: 0, reason: "axMain")])
    }

    func testPollRightAfterTheEventIsNotItsFirstLook() {
        // a poll already pending ran ms after the create; the trailing poll
        // is the real first look and the budget is untouched
        var f = DiscoveryFollowUp()
        f.watch(pid: pid, reason: "windowCreated", blindRetry: true, now: 0)
        XCTAssertEqual(f.afterPoll(admitted: [:], unknown: [pid: [4628]], now: 0.01), [])
        XCTAssertEqual(f.watches[pid]?.retries, 0)
    }

    func testASecondCreateDoesNotExtendTheBudget() {
        var f = DiscoveryFollowUp()
        f.watch(pid: pid, reason: "windowCreated", blindRetry: true, now: 0)
        _ = f.afterPoll(admitted: [:], unknown: [pid: [1]], now: 0.2)
        f.watch(pid: pid, reason: "windowCreated", blindRetry: true, now: 0.3)
        XCTAssertEqual(f.watches[pid]?.retries, 1)
        XCTAssertEqual(f.watches[pid]?.since, 0)
    }

    func testFocusAsksOncePerUnseenWindow() {
        var f = DiscoveryFollowUp()
        XCTAssertEqual(f.unpolled([4628], now: 0), [4628])
        XCTAssertEqual(f.unpolled([4628], now: 0.01), [], "a poll is already asked for")
        _ = f.afterPoll(admitted: [:], unknown: [pid: [4628]], now: 0.2)
        XCTAssertEqual(f.unpolled([4628], now: 0.5), [], "a poll walked past it; a rejected window costs one poll")
        XCTAssertEqual(f.unpolled([4630], now: 0.5), [4630])
    }

    func testWindowThatLeavesTheScreenIsAskedForAgainWhenItComesBack() {
        var f = DiscoveryFollowUp()
        _ = f.unpolled([4628], now: 0)
        _ = f.afterPoll(admitted: [:], unknown: [pid: [4628]], now: 0.2)
        _ = f.afterPoll(admitted: [:], unknown: [:], now: 0.4)
        XCTAssertEqual(f.unpolled([4628], now: 0.6), [4628])
    }

    func testOnScreenTimeCountsFromTheFirstSighting() {
        var f = DiscoveryFollowUp()
        _ = f.afterPoll(admitted: [:], unknown: [pid: [4628]], now: 1)
        XCTAssertEqual(f.onScreenMS(4628, now: 5.65), 4650)
        XCTAssertNil(f.onScreenMS(9, now: 5.65))
        _ = f.afterPoll(admitted: [pid: [4628]], unknown: [:], now: 6)
        XCTAssertNil(f.onScreenMS(4628, now: 6), "admitted windows drop their mark")
    }

    func testEventsAreRememberedForTheReconcileLine() {
        var f = DiscoveryFollowUp()
        f.noteEvent("windowCreated", pid: pid, now: 1)
        f.noteEvent("focusedWindowChanged", pid: pid, now: 2)
        XCTAssertEqual(f.lastEvent[pid]?.kind, "focusedWindowChanged")
        XCTAssertEqual(f.lastCreate[pid], 1)
        f.forget(pid: pid)
        XCTAssertNil(f.lastEvent[pid])
        XCTAssertNil(f.lastCreate[pid])
    }

    // MARK: - windows no event announced (BetterTouchTool, 2026-11-30)

    func testAskCountsEachUnknownWindowOnce() {
        var f = DiscoveryFollowUp()
        XCTAssertEqual(f.ask([pid: [64801, 64810]], reason: "hover", now: 0).map(\.windowIDs), [[64801, 64810]])
        XCTAssertEqual(f.watches[pid]?.reason, "hover")
        XCTAssertTrue(f.ask([pid: [64801]], reason: "hover", now: 0.1).isEmpty, "already asked, before the poll")
        // the poll walks past without admitting it
        _ = f.afterPoll(admitted: [:], unknown: [pid: [64801, 64810]], now: 0.2)
        XCTAssertTrue(f.ask([pid: [64801]], reason: "window list", now: 0.3).isEmpty, "a poll already saw it")
        XCTAssertEqual(f.ask([pid: [64801, 64832]], reason: "window list", now: 0.4).map(\.windowIDs), [[64832]])
    }

    func testHoverLooksAtAWindowOnceASecond() {
        var watch = UnseenWindowWatch()
        XCTAssertTrue(watch.hoverShouldLook(64801, now: 0))
        XCTAssertFalse(watch.hoverShouldLook(64801, now: 0.012))
        XCTAssertFalse(watch.hoverShouldLook(64801, now: 0.99))
        XCTAssertTrue(watch.hoverShouldLook(64810, now: 0.5), "another window has its own limit")
        XCTAssertTrue(watch.hoverShouldLook(64801, now: 1.0))
    }

    func testTheListTickAsksForANewLayerZeroWindowOfARegularApp() {
        var watch = UnseenWindowWatch()
        var described: [[CGWindowID]] = []
        // 4: an app not regular yet, its window too small for the walk to ask it
        let server = [win(1), win(2), win(3, layer: 3), win(4, pid: 77, size: 80)]
        func tick() -> [pid_t: [CGWindowID]] {
            watch.listTick(listed: server.map(\.windowID), skip: [1],
                           describe: { ids in described.append(ids); return server.filter { ids.contains($0.windowID) } },
                           isRegular: { $0 == self.pid }, ownPID: 2)
        }
        XCTAssertEqual(tick(), [pid: [2]], "known 1 and layer-3 window 3 are not asked about")
        XCTAssertEqual(described, [[2, 3, 4]], "the known id is never described")
        XCTAssertEqual(tick(), [:])
        XCTAssertEqual(described.last, [4], "only the not-yet-regular app's window is looked at again")
    }

    func testTheListTickDescribesNothingWhenEveryIdIsKnown() {
        var watch = UnseenWindowWatch()
        let found = watch.listTick(listed: [1, 2, 3], skip: [1, 2, 3],
                                   describe: { _ in XCTFail("described a known id"); return [] },
                                   isRegular: { _ in true }, ownPID: 2)
        XCTAssertEqual(found, [:])
    }

    func testTheListTickWaitsForAWindowStillFadingIn() {
        var watch = UnseenWindowWatch()
        var window = win(9, alpha: 0)
        func tick() -> [pid_t: [CGWindowID]] {
            watch.listTick(listed: [9], skip: [], describe: { _ in [window] },
                           isRegular: { _ in true }, ownPID: 2)
        }
        XCTAssertEqual(tick(), [:])
        window = win(9)
        XCTAssertEqual(tick(), [pid: [9]])
        XCTAssertEqual(tick(), [:], "asked once")
    }

    func testTheListTickLetsGoOfAWindowThatNeverGetsReady() {
        var watch = UnseenWindowWatch()
        var looks = 0
        for _ in 0..<(UnseenWindowWatch.notReadyLooks + 3) {
            _ = watch.listTick(listed: [9], skip: [], describe: { _ in looks += 1; return [self.win(9, size: 10)] },
                               isRegular: { _ in true }, ownPID: 2)
        }
        XCTAssertEqual(looks, UnseenWindowWatch.notReadyLooks)
        // gone and back: a new window as far as the tick knows
        _ = watch.listTick(listed: [], skip: [], describe: { _ in [] }, isRegular: { _ in true }, ownPID: 2)
        XCTAssertEqual(watch.listTick(listed: [9], skip: [], describe: { _ in [self.win(9)] },
                                      isRegular: { _ in true }, ownPID: 2), [pid: [9]])
    }

    func testTheListTickNeverAsksForOwnOrOtherLayerWindows() {
        XCTAssertEqual(UnseenWindowWatch.verdict(win(1, layer: 8), isRegular: { _ in true }, ownPID: 2), .rejected)
        XCTAssertEqual(UnseenWindowWatch.verdict(win(1, pid: 2), isRegular: { _ in true }, ownPID: 2), .rejected)
        XCTAssertEqual(UnseenWindowWatch.verdict(win(1, size: 80), isRegular: { _ in false }, ownPID: 2), .notReady)
        XCTAssertEqual(UnseenWindowWatch.verdict(win(1), isRegular: { _ in true }, ownPID: 2), .candidate)
    }

    // BetterTouchTool shows its settings while still an accessory app; the
    // walk asks such an app once it owns a window this big
    func testTheListTickAsksForAnAccessoryAppsWindowTheWalkWouldRead() {
        XCTAssertEqual(UnseenWindowWatch.verdict(win(1), isRegular: { _ in false }, ownPID: 2), .candidate)
        let side = WindowAdmissionFilter.minimumPopUpSide
        XCTAssertEqual(UnseenWindowWatch.verdict(win(1, size: side), isRegular: { _ in false }, ownPID: 2),
                       .candidate)
        XCTAssertEqual(UnseenWindowWatch.verdict(win(1, size: side - 1), isRegular: { _ in false }, ownPID: 2),
                       .notReady)
    }

    // a close from an app with no observer waited up to 10 s for the
    // reconcile (21:04:41.865 close → 21:04:50.007 gone)
    func testTheListTickNoticesAKnownWindowLeavingTheScreenOnce() {
        var watch = UnseenWindowWatch()
        XCTAssertEqual(watch.departures(listed: [1, 2, 3], known: [1, 2]), [], "the first tick has nothing to compare")
        XCTAssertEqual(watch.departures(listed: [1, 3], known: [1, 2]), [2], "2 left the screen, still known")
        XCTAssertEqual(watch.departures(listed: [1, 3], known: [1, 2]), [], "asked once")
        // a poll already let 1 go when the tick runs: nothing to ask
        XCTAssertEqual(watch.departures(listed: [3], known: [2]), [])
        // an unknown id leaving is the new-window side's business
        XCTAssertEqual(watch.departures(listed: [], known: [2]), [])
        // back on screen, then gone again: asked again
        XCTAssertEqual(watch.departures(listed: [2], known: [2]), [])
        XCTAssertEqual(watch.departures(listed: [], known: [2]), [2])
    }

    // MARK: - a closed window reopened under its old id

    private func cache(closed: Set<CGWindowID>, minimized: Set<CGWindowID>, known: Set<CGWindowID> = [])
        -> WindowStateCache {
        let c = WindowStateCache()
        c.knownWindowIDs = known
        c.hiddenWindowIDs = closed.union(minimized)
        c.reservedHiddenWindowIDs = minimized
        return c
    }

    // BetterTouchTool reuses its settings window's id: closed, then shown
    // again, it sat under the pointer for 0.6 s while hover bailed
    func testAClosedWindowBackOnScreenUnderItsOldIDIsUnknown() {
        let c = cache(closed: [64810], minimized: [7], known: [1])
        let unknown = DiscoveryFollowUp.unknownOnScreen([win(1), win(7), win(64810)], cache: c,
                                                        filtered: [], ownPID: 2)
        XCTAssertEqual(unknown, [pid: [64810]], "a minimized window keeps its slot and its own return path")
        XCTAssertEqual(DiscoveryFollowUp.heldIDs(c, filtered: [5]), [1, 7, 5])
    }

    func testAReopenedIDAsksOnePromptPollFromHoverAndTheListTick() {
        var follow = DiscoveryFollowUp()
        var watch = UnseenWindowWatch()
        let c = cache(closed: [], minimized: [], known: [])
        // first shown: asked, polled and admitted
        XCTAssertEqual(follow.ask(DiscoveryFollowUp.unknownOnScreen([win(64810)], cache: c, filtered: [], ownPID: 2),
                                  reason: "window list", now: 0).map(\.windowIDs), [[64810]])
        c.knownWindowIDs = [64810]
        _ = follow.afterPoll(admitted: [pid: [64810]], unknown: [:], now: 0.1)
        func tick(_ on: [StackedWindow]) -> [pid_t: [CGWindowID]] {
            watch.listTick(listed: on.map(\.windowID), skip: DiscoveryFollowUp.heldIDs(c, filtered: []),
                           describe: { ids in on.filter { ids.contains($0.windowID) } },
                           isRegular: { _ in false }, ownPID: 2)
        }
        XCTAssertEqual(tick([win(64810)]), [:], "known")
        // ordered out: a close, hidden with no slot, off the screen
        c.knownWindowIDs = []
        c.hiddenWindowIDs = [64810]
        _ = follow.afterPoll(admitted: [:], unknown: [:], now: 1)
        XCTAssertEqual(tick([]), [:])
        // shown again under the same id
        XCTAssertTrue(watch.hoverShouldLook(64810, now: 5))
        let hover = follow.ask(DiscoveryFollowUp.unknownOnScreen([win(64810)], cache: c, filtered: [], ownPID: 2),
                               reason: "hover", now: 5)
        XCTAssertEqual(hover.map(\.windowIDs), [[64810]], "one prompt poll")
        XCTAssertEqual(tick([win(64810)]), [pid: [64810]], "the tick finds it too")
        XCTAssertTrue(follow.ask(DiscoveryFollowUp.unknownOnScreen([win(64810)], cache: c, filtered: [],
                                                                   ownPID: 2), reason: "window list", now: 5.2).isEmpty,
                      "already asked: no second poll")
    }

}

// StalePressCheckTests pin when a press with no button held counts as a
// missed mouse-up.

final class StalePressCheckTests: XCTestCase {

    func testNeedsTwoChecksAQuarterSecondApart() {
        var c = StalePressCheck()
        XCTAssertFalse(c.isStale(pressHeld: true, physicalDown: false, now: 0), "the release may be queued")
        XCTAssertFalse(c.isStale(pressHeld: true, physicalDown: false, now: 0.1))
        XCTAssertTrue(c.isStale(pressHeld: true, physicalDown: false, now: 0.3))
    }

    func testHeldButtonIsNeverStale() {
        var c = StalePressCheck()
        XCTAssertFalse(c.isStale(pressHeld: true, physicalDown: true, now: 0))
        XCTAssertFalse(c.isStale(pressHeld: true, physicalDown: true, now: 5))
    }

    func testReleaseInBetweenStartsOver() {
        var c = StalePressCheck()
        _ = c.isStale(pressHeld: true, physicalDown: false, now: 0)
        XCTAssertFalse(c.isStale(pressHeld: false, physicalDown: false, now: 0.1))
        XCTAssertFalse(c.isStale(pressHeld: true, physicalDown: false, now: 0.3))
    }

    func testNewPressStartsOver() {
        var c = StalePressCheck()
        _ = c.isStale(pressHeld: true, physicalDown: false, now: 0)
        c.reset()
        XCTAssertFalse(c.isStale(pressHeld: true, physicalDown: false, now: 0.3))
    }
}
