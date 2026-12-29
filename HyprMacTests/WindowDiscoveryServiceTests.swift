import XCTest
@testable import HyprMac

// WindowDiscoveryServiceTests pin the diff semantics that pollWindowChanges
// used to compute inline. tests inject snapshots + runningPID sets directly
// via computeChanges, so the service is exercised without AX or NSWorkspace.
//
// drift detection and auto-float-on-disabled-monitor depend on NSScreen-keyed
// state and aren't exercisable at this level — those land in the manual smoke
// checklist.

/// answers the minimized/app-hidden query with a scripted value so the
/// gone path's reservation branch is testable without live AX.
final class StubAccessibility: AccessibilityManager {
    var stateAnswer: AccessibilityManager.HiddenWindowState?
    /// ids the service asked about, so tests can pin who gets re-verified.
    var queries: [CGWindowID] = []
    /// pids the walk is backing off from
    var backingOff: Set<pid_t> = []
    /// when the walk would next ask a skipped app
    var backoffWake: TimeInterval?

    override func isBackingOff(pid: pid_t) -> Bool { backingOff.contains(pid) }
    override var secondsUntilABackoffEnds: TimeInterval? { backoffWake }

    override func hiddenWindowState(windowID: CGWindowID, pid: pid_t) -> AccessibilityManager.HiddenWindowState? {
        queries.append(windowID)
        return stateAnswer
    }
}

final class WindowDiscoveryServiceTests: XCTestCase {

    func testFloatingAdmissionPolicyIsSharedAndConservative() {
        XCTAssertEqual(
            FloatingAdmissionPolicy.reason(isExcluded: true, isSizeSettable: nil),
            .excludedApp
        )
        XCTAssertEqual(
            FloatingAdmissionPolicy.reason(isExcluded: false, isSizeSettable: false),
            .fixedSize
        )
        XCTAssertNil(FloatingAdmissionPolicy.reason(isExcluded: false, isSizeSettable: true))
        XCTAssertNil(FloatingAdmissionPolicy.reason(isExcluded: false, isSizeSettable: nil))
    }

    // MARK: - fixtures

    private func makeService(
        cache: WindowStateCache = WindowStateCache(),
        accessibility: AccessibilityManager = AccessibilityManager(),
        bundleIDForPID: @escaping (pid_t) -> String? = { _ in nil },
        isWindowSizeSettable: @escaping (HyprWindow) -> Bool? = { _ in true },
        windowTitle: @escaping (HyprWindow) -> String? = { $0.title },
        hasCloseButton: @escaping (HyprWindow) -> Bool? = { $0.hasCloseButton }
    ) -> (WindowDiscoveryService, WindowStateCache, WorkspaceManager) {
        let display = DisplayManager()
        let workspaces = WorkspaceManager(displayManager: display)
        let access = accessibility
        let svc = WindowDiscoveryService(
            stateCache: cache,
            accessibility: access,
            displayManager: display,
            workspaceManager: workspaces,
            bundleIDForPID: bundleIDForPID,
            isWindowSizeSettable: isWindowSizeSettable,
            windowTitle: windowTitle,
            hasCloseButton: hasCloseButton
        )
        return (svc, cache, workspaces)
    }

    private func compute(
        _ svc: WindowDiscoveryService,
        snapshot: [HyprWindow],
        runningPIDs: Set<pid_t> = [],
        excluded: Set<String> = [],
        focusedID: CGWindowID = 0,
        unreadable: Set<CGWindowID> = []
    ) -> WindowChanges {
        svc.computeChanges(
            snapshot: snapshot,
            runningPIDs: runningPIDs,
            excludedBundleIDs: excluded,
            focusedWindowID: focusedID,
            unreadableWindowIDs: unreadable
        )
    }

    // MARK: - empty / no-op

    func testEmptySnapshotEmptyCacheProducesEmptyChanges() {
        let (svc, _, _) = makeService()
        let changes = compute(svc, snapshot: [])

        XCTAssertTrue(changes.newWindows.isEmpty)
        XCTAssertTrue(changes.returned.isEmpty)
        XCTAssertTrue(changes.goneIDs.isEmpty)
        XCTAssertTrue(changes.fullyForgottenIDs.isEmpty)
        XCTAssertTrue(changes.screenDrift.isEmpty)
        XCTAssertFalse(changes.focusedWindowGone)
        XCTAssertFalse(changes.needsRetile)
    }

    // MARK: - admit-only pass under a workspace switch's hold

    private func admit(_ svc: WindowDiscoveryService, _ snapshot: [HyprWindow],
                       unreadable: Set<CGWindowID> = []) -> WindowChanges {
        svc.computeAdmissions(snapshot: snapshot, excludedBundleIDs: [], unreadableWindowIDs: unreadable)
    }

    func testTheAdmitOnlyPassTakesABrandNewWindow() {
        let (svc, cache, _) = makeService()
        let changes = admit(svc, [makeWindow(id: 300, pid: 5000)])

        XCTAssertEqual(changes.newWindows.map(\.windowID), [300])
        XCTAssertTrue(cache.knownWindowIDs.contains(300))
        XCTAssertEqual(cache.windowOwners[300], 5000)
        XCTAssertTrue(changes.returned.isEmpty)
        XCTAssertTrue(changes.goneIDs.isEmpty)
        XCTAssertTrue(changes.screenDrift.isEmpty)
    }

    // the switch parks and reveals known windows, and a walk mid-hold reads
    // them at stale frames. the admit-only pass must change nothing about
    // them, nor about ghosts, minimized windows or one missing from the walk
    func testTheAdmitOnlyPassLeavesEveryWindowItAlreadyKnowsAlone() {
        let (svc, cache, workspaces) = makeService()
        cache.knownWindowIDs = [10, 11, 12]
        cache.hiddenWindowIDs = [20, 21]
        cache.reservedHiddenWindowIDs = [21]
        cache.floatingWindowIDs = [11]
        for id: CGWindowID in [10, 11, 12, 20, 21] { cache.windowOwners[id] = 5000 }
        // 10 tiled on the revealed workspace, 11 a floater being parked, 20 a
        // ghost, 21 minimized. 30 is unknown to discovery but already on a
        // workspace: the switch's to move, not a newcomer
        workspaces.assignWindow(10, toWorkspace: 2)
        workspaces.assignWindow(11, toWorkspace: 1)
        workspaces.assignWindow(20, toWorkspace: 1)
        workspaces.assignWindow(21, toWorkspace: 2)
        workspaces.assignWindow(30, toWorkspace: 1)
        let known = cache.knownWindowIDs, hidden = cache.hiddenWindowIDs
        let reserved = cache.reservedHiddenWindowIDs, owners = cache.windowOwners

        // 12 is missing from this walk, 40 could not be read
        let changes = admit(svc, [10, 11, 20, 21, 30, 40].map { makeWindow(id: $0, pid: 5000) },
                            unreadable: [40])

        XCTAssertTrue(changes.newWindows.isEmpty)
        XCTAssertFalse(changes.needsRetile)
        XCTAssertEqual(cache.knownWindowIDs, known, "12 is not gone, 20 and 21 are not back")
        XCTAssertEqual(cache.hiddenWindowIDs, hidden)
        XCTAssertEqual(cache.reservedHiddenWindowIDs, reserved)
        XCTAssertEqual(cache.floatingWindowIDs, [11])
        XCTAssertEqual(cache.windowOwners, owners)
        XCTAssertEqual(workspaces.workspaceFor(10), 2)
        XCTAssertEqual(workspaces.workspaceFor(11), 1)
        XCTAssertEqual(workspaces.workspaceFor(30), 1)
    }

    func testTheAdmitOnlyPassAdmitsNothingWhileTheSessionIsLocked() {
        let (svc, cache, _) = makeService()
        svc.noteSystemInterruption(Self.locked)
        XCTAssertTrue(admit(svc, [makeWindow(id: 301, pid: 5000)]).newWindows.isEmpty)
        XCTAssertFalse(cache.knownWindowIDs.contains(301))
    }

    func testTheFullPollAfterTheHoldDoesNotAdmitAnAdmittedWindowAgain() {
        let (svc, _, _) = makeService()
        let w = makeWindow(id: 302, pid: 5000)
        _ = admit(svc, [w])
        XCTAssertTrue(compute(svc, snapshot: [w], runningPIDs: [5000]).newWindows.isEmpty)
    }

    // MARK: - new-window detection

    func testNewWindowAppearsInNewWindowsAndUpdatesCache() {
        let (svc, cache, _) = makeService()
        let w = makeWindow(id: 100, pid: 5000)

        let changes = compute(svc, snapshot: [w])

        XCTAssertEqual(changes.newWindows.map { $0.windowID }, [100])
        XCTAssertTrue(cache.knownWindowIDs.contains(100))
        XCTAssertEqual(cache.windowOwners[100], 5000)
        XCTAssertTrue(changes.needsRetile)
    }

    func testKnownWindowIsNotFlaggedAsNew() {
        let (svc, cache, _) = makeService()
        cache.knownWindowIDs.insert(42)
        cache.windowOwners[42] = 7000

        let w = makeWindow(id: 42, pid: 7000)
        let changes = compute(svc, snapshot: [w], runningPIDs: [7000])

        XCTAssertTrue(changes.newWindows.isEmpty)
        XCTAssertFalse(changes.needsRetile)
    }

    func testAutoFloatExcludedBundleIDMutatesCacheButStillAssignableForCaller() {
        let (svc, cache, _) = makeService(bundleIDForPID: { _ in "com.apple.FaceTime" })

        let w = makeWindow(id: 1, pid: 99)
        let changes = compute(svc, snapshot: [w], excluded: ["com.apple.FaceTime"])

        XCTAssertEqual(changes.newWindows.count, 1)
        XCTAssertTrue(cache.floatingWindowIDs.contains(1))
        XCTAssertTrue(w.isFloating)
        // excluded apps still get a workspace assignment in the caller's apply
        // loop — only disabled-monitor autofloat goes into newOnDisabledMonitor.
        XCTAssertFalse(changes.newOnDisabledMonitor.contains(1))
    }

    func testNonExcludedBundleIDDoesNotAutoFloat() {
        let (svc, cache, _) = makeService(bundleIDForPID: { _ in "com.apple.Terminal" })

        let w = makeWindow(id: 1, pid: 99)
        let changes = compute(svc, snapshot: [w], excluded: ["com.apple.FaceTime"])

        XCTAssertFalse(cache.floatingWindowIDs.contains(1))
        XCTAssertFalse(w.isFloating)
        XCTAssertEqual(changes.newWindows.count, 1)
    }

    func testNonResizableWindowAutoFloatsWithoutAnAppException() {
        let (svc, cache, _) = makeService(
            bundleIDForPID: { _ in "com.example.Utility" },
            isWindowSizeSettable: { _ in false }
        )

        let w = makeWindow(id: 2, pid: 100)
        let changes = compute(svc, snapshot: [w])

        XCTAssertEqual(changes.newWindows.map(\.windowID), [2])
        XCTAssertTrue(cache.floatingWindowIDs.contains(2))
        XCTAssertTrue(w.isFloating)
    }

    func testUnknownResizeCapabilityDoesNotAutoFloat() {
        let (svc, cache, _) = makeService(isWindowSizeSettable: { _ in nil })

        let w = makeWindow(id: 3, pid: 101)
        _ = compute(svc, snapshot: [w])

        XCTAssertFalse(cache.floatingWindowIDs.contains(3))
        XCTAssertFalse(w.isFloating)
    }

    func testExcludedAppStillAutoFloatsWhenResizeCapabilityIsUnknown() {
        let (svc, cache, _) = makeService(
            bundleIDForPID: { _ in "com.example.Excluded" },
            isWindowSizeSettable: { _ in nil }
        )

        let w = makeWindow(id: 4, pid: 102)
        _ = compute(svc, snapshot: [w], excluded: ["com.example.Excluded"])

        XCTAssertTrue(cache.floatingWindowIDs.contains(4))
        XCTAssertTrue(w.isFloating)
    }

    // MARK: - app pop-ups (#114)

    func testPopupShapeNeedsAFixedSizeNoTitleAndNoCloseButton() {
        XCTAssertTrue(FloatingAdmissionPolicy.isPopup(isSizeSettable: false, title: "", hasCloseButton: { false }))
        XCTAssertTrue(FloatingAdmissionPolicy.isPopup(isSizeSettable: false, title: nil, hasCloseButton: { false }))
        XCTAssertFalse(FloatingAdmissionPolicy.isPopup(isSizeSettable: true, title: "", hasCloseButton: { false }))
        XCTAssertFalse(FloatingAdmissionPolicy.isPopup(isSizeSettable: nil, title: "", hasCloseButton: { false }))
        XCTAssertFalse(FloatingAdmissionPolicy.isPopup(isSizeSettable: false, title: "Get Info", hasCloseButton: { false }))
        XCTAssertFalse(FloatingAdmissionPolicy.isPopup(isSizeSettable: false, title: "", hasCloseButton: { true }))
        XCTAssertFalse(FloatingAdmissionPolicy.isPopup(isSizeSettable: false, title: "", hasCloseButton: { nil }),
                       "a close button that did not read is not missing")
    }

    func testAnUntitledFixedSizeWindowWithNoCloseButtonIsMarkedAsAPopup() {
        let (svc, cache, _) = makeService(isWindowSizeSettable: { _ in false },
                                          windowTitle: { _ in "" }, hasCloseButton: { _ in false })

        _ = compute(svc, snapshot: [makeWindow(id: 2, pid: 100)])

        XCTAssertTrue(cache.floatingWindowIDs.contains(2), "it still floats and stays managed")
        XCTAssertEqual(cache.popupWindowIDs, [2])
    }

    func testATitledOrClosableFixedSizeWindowIsAnOrdinaryFloater() {
        let (titled, titledCache, _) = makeService(isWindowSizeSettable: { _ in false },
                                                   windowTitle: { _ in "Info" }, hasCloseButton: { _ in false })
        _ = compute(titled, snapshot: [makeWindow(id: 2, pid: 100)])
        XCTAssertTrue(titledCache.floatingWindowIDs.contains(2))
        XCTAssertEqual(titledCache.popupWindowIDs, [])

        let (closable, closableCache, _) = makeService(isWindowSizeSettable: { _ in false },
                                                       windowTitle: { _ in "" }, hasCloseButton: { _ in true })
        _ = compute(closable, snapshot: [makeWindow(id: 3, pid: 100)])
        XCTAssertTrue(closableCache.floatingWindowIDs.contains(3))
        XCTAssertEqual(closableCache.popupWindowIDs, [])
    }

    func testATiledWindowCostsNoCloseButtonRead() {
        var reads = 0
        let (svc, cache, _) = makeService(isWindowSizeSettable: { _ in true }, windowTitle: { _ in "" },
                                          hasCloseButton: { _ in reads += 1; return false })

        _ = compute(svc, snapshot: [makeWindow(id: 2, pid: 100)])

        XCTAssertEqual(reads, 0)
        XCTAssertEqual(cache.popupWindowIDs, [])
    }

    /// Never tile floats Outlook's windows before the size check, and its
    /// pop-ups are still pop-ups
    func testAPopupOfANeverTileAppIsStillMarked() {
        let (svc, cache, _) = makeService(bundleIDForPID: { _ in "com.example.Mail" },
                                          isWindowSizeSettable: { _ in false },
                                          windowTitle: { _ in "" }, hasCloseButton: { _ in false })

        _ = compute(svc, snapshot: [makeWindow(id: 2, pid: 100)], excluded: ["com.example.Mail"])

        XCTAssertEqual(cache.popupWindowIDs, [2])
    }

    func testAPopupThatBecomesResizableLosesTheMark() {
        var settable: Bool? = false
        let (svc, cache, workspaces) = makeService(isWindowSizeSettable: { _ in settable },
                                                   windowTitle: { _ in "" }, hasCloseButton: { _ in false })
        var clock = Date(timeIntervalSinceReferenceDate: 1000)
        svc.now = { clock }
        let w = makeWindow(id: 2, pid: 100)
        _ = compute(svc, snapshot: [w], runningPIDs: [100])
        workspaces.assignWindow(2, toWorkspace: 1)
        XCTAssertEqual(cache.popupWindowIDs, [2])

        settable = true
        clock += svc.secondsUntilARetryIsDue ?? 100
        let changes = compute(svc, snapshot: [w], runningPIDs: [100])

        XCTAssertEqual(changes.unfloated, [2])
        XCTAssertEqual(cache.popupWindowIDs, [])
    }

    /// apps often set a window's title or add its close button a moment
    /// after it opens. the fixed-size re-checks ask again, and a window that
    /// is no pop-up after all gets hover focus back
    func testAWindowThatGetsItsTitleLateLosesThePopupMark() {
        var title = ""
        let (svc, cache, workspaces) = makeService(isWindowSizeSettable: { _ in false },
                                                   windowTitle: { _ in title }, hasCloseButton: { _ in false })
        var clock = Date(timeIntervalSinceReferenceDate: 1000)
        svc.now = { clock }
        let w = makeWindow(id: 2, pid: 100)
        _ = compute(svc, snapshot: [w], runningPIDs: [100])
        workspaces.assignWindow(2, toWorkspace: 1)
        XCTAssertEqual(cache.popupWindowIDs, [2])

        clock += svc.secondsUntilARetryIsDue ?? 100
        _ = compute(svc, snapshot: [w], runningPIDs: [100])
        XCTAssertEqual(cache.popupWindowIDs, [2], "still untitled: still a pop-up")

        title = "Settings"
        clock += svc.secondsUntilARetryIsDue ?? 100
        _ = compute(svc, snapshot: [w], runningPIDs: [100])
        XCTAssertEqual(cache.popupWindowIDs, [], "titled now")
        XCTAssertTrue(cache.floatingWindowIDs.contains(2), "still a fixed-size floater")
    }

    /// the same for a Never tile app's window, which floats before the size
    /// check: its close button arrives late
    func testANeverTileWindowThatGetsItsCloseButtonLateLosesThePopupMark() {
        var closable = false
        let (svc, cache, workspaces) = makeService(bundleIDForPID: { _ in "com.example.Mail" },
                                                   isWindowSizeSettable: { _ in false },
                                                   windowTitle: { _ in "" }, hasCloseButton: { _ in closable })
        var clock = Date(timeIntervalSinceReferenceDate: 1000)
        svc.now = { clock }
        let w = makeWindow(id: 2, pid: 100)
        _ = compute(svc, snapshot: [w], runningPIDs: [100], excluded: ["com.example.Mail"])
        workspaces.assignWindow(2, toWorkspace: 1)
        XCTAssertEqual(cache.popupWindowIDs, [2])

        closable = true
        clock += svc.secondsUntilARetryIsDue ?? 100
        _ = compute(svc, snapshot: [w], runningPIDs: [100], excluded: ["com.example.Mail"])
        XCTAssertEqual(cache.popupWindowIDs, [])
    }

    func testForgettingAWindowDropsItsPopupMark() {
        let cache = WindowStateCache()
        cache.popupWindowIDs = [2]
        cache.forget(2)
        XCTAssertEqual(cache.popupWindowIDs, [])
    }

    // MARK: - gone (alive pid → hidden)

    func testMassGoneGuardRequestsPromptRecheck() {
        let (svc, cache, _) = makeService()
        cache.knownWindowIDs = [1, 2, 3, 4]
        cache.windowOwners = [1: 8000, 2: 8000, 3: 8000, 4: 8000]

        let first = compute(svc, snapshot: [], runningPIDs: [8000])

        XCTAssertTrue(first.goneIDs.isEmpty)
        XCTAssertTrue(first.requestsRecheck)

        XCTAssertTrue(compute(svc, snapshot: [], runningPIDs: [8000]).requestsRecheck)
        XCTAssertTrue(compute(svc, snapshot: [], runningPIDs: [8000]).requestsRecheck)
        let fourth = compute(svc, snapshot: [], runningPIDs: [8000])
        XCTAssertEqual(fourth.goneIDs, [1, 2, 3, 4])
        XCTAssertTrue(fourth.needsRetile)
        XCTAssertFalse(fourth.requestsRecheck)
    }

    // MARK: - lock and display sleep

    private static let locked = "com.apple.screenIsLocked"
    private static let unlocked = "com.apple.screenIsUnlocked"

    /// five windows on one live pid, the shape of the 09:36 lock log
    private func lockFixture() -> (WindowDiscoveryService, WindowStateCache, [HyprWindow]) {
        let (svc, cache, _) = makeService()
        let windows = (1...5).map { makeWindow(id: CGWindowID($0), pid: 8000) }
        cache.knownWindowIDs = Set(windows.map(\.windowID))
        for w in windows { cache.windowOwners[w.windowID] = 8000 }
        return (svc, cache, windows)
    }

    func testALockedSessionHoldsEveryMissingWindowUntilUnlock() {
        let (svc, cache, windows) = lockFixture()
        svc.noteSystemInterruption(Self.locked)

        // well past the three mass-gone skips, and through a display sleep
        // and wake that both happen while the lock screen is up
        for poll in 0..<8 {
            if poll == 2 { svc.noteSystemInterruption(NSWorkspace.screensDidSleepNotification.rawValue) }
            if poll == 5 { svc.noteSystemInterruption(NSWorkspace.screensDidWakeNotification.rawValue) }
            let changes = compute(svc, snapshot: [], runningPIDs: [8000])
            XCTAssertTrue(changes.heldForInterruption, "poll \(poll)")
            XCTAssertTrue(changes.goneIDs.isEmpty, "poll \(poll)")
            XCTAssertFalse(changes.needsRetile, "poll \(poll)")
            XCTAssertFalse(changes.requestsRecheck, "no prompt re-poll while locked")
        }
        XCTAssertEqual(cache.knownWindowIDs, Set(windows.map(\.windowID)))
        XCTAssertTrue(cache.hiddenWindowIDs.isEmpty, "nothing was marked hidden")

        svc.noteSystemInterruption(Self.unlocked)
        let back = compute(svc, snapshot: windows, runningPIDs: [8000])

        XCTAssertTrue(back.returned.isEmpty, "nothing left, so nothing returns")
        XCTAssertFalse(back.needsRetile, "and no retile rebuilds the trees")
        XCTAssertFalse(back.heldForInterruption)
    }

    /// a night of polls began and ended the same tab hold every ten seconds,
    /// 4176 times in one log, and asked AX about each window to do it
    func testALockedSessionAsksNothingAndStartsNoHold() {
        let access = StubAccessibility()
        access.stateAnswer = .present
        let cache = WindowStateCache()
        let (svc, _, _) = makeService(cache: cache, accessibility: access)
        let windows = [CGWindowID(1), 2].map { makeWindow(id: $0, pid: 8000) }
        _ = compute(svc, snapshot: windows, runningPIDs: [8000])
        svc.isOrderedOutBesideAnother = { _, _ in XCTFail("asked the window server"); return true }
        svc.noteSystemInterruption(Self.locked)

        for _ in 0..<4 { XCTAssertTrue(compute(svc, snapshot: [], runningPIDs: [8000]).heldForInterruption) }

        XCTAssertTrue(access.queries.isEmpty)
        XCTAssertNil(svc.secondsUntilAHoldEnds)
        XCTAssertEqual(svc.heldWindowIDs, [1, 2])
    }

    /// the five seconds a listed window gets ran on while the displays
    /// slept, so it was taken out of its tree at the first poll after a wake
    func testAHoldThatBeganBeforeASleepGetsItsWholeSpanAfterIt() {
        let access = StubAccessibility()
        access.stateAnswer = .present
        let (svc, _, _) = makeService(accessibility: access)
        var clock = Date(timeIntervalSinceReferenceDate: 0)
        svc.now = { clock }
        let one = makeWindow(id: 1, pid: 8000), two = makeWindow(id: 2, pid: 8001)
        let pids: Set<pid_t> = [8000, 8001]
        _ = compute(svc, snapshot: [one, two], runningPIDs: pids)
        XCTAssertTrue(compute(svc, snapshot: [two], runningPIDs: pids).goneIDs.isEmpty)

        svc.noteSystemInterruption(NSWorkspace.screensDidSleepNotification.rawValue)
        clock.addTimeInterval(3600)
        _ = compute(svc, snapshot: [], runningPIDs: pids)
        svc.noteSystemInterruption(NSWorkspace.screensDidWakeNotification.rawValue)

        XCTAssertTrue(compute(svc, snapshot: [two], runningPIDs: pids).goneIDs.isEmpty)
        clock.addTimeInterval(WindowDiscoveryService.listedHoldSpan - 0.1)
        XCTAssertTrue(compute(svc, snapshot: [two], runningPIDs: pids).goneIDs.isEmpty)
        clock.addTimeInterval(0.2)
        XCTAssertEqual(compute(svc, snapshot: [two], runningPIDs: pids).goneIDs, [1])
    }

    /// a lid close sleeps the displays and then the Mac, inside the four
    /// seconds that polls stay off. the hold must not count the night
    func testAHoldGetsItsWholeSpanAfterASleepWithNoPollInIt() {
        let access = StubAccessibility()
        access.stateAnswer = .present
        let (svc, _, _) = makeService(accessibility: access)
        var clock = Date(timeIntervalSinceReferenceDate: 0)
        svc.now = { clock }
        let one = makeWindow(id: 1, pid: 8000), two = makeWindow(id: 2, pid: 8001)
        let pids: Set<pid_t> = [8000, 8001]
        _ = compute(svc, snapshot: [one, two], runningPIDs: pids)
        XCTAssertTrue(compute(svc, snapshot: [two], runningPIDs: pids).goneIDs.isEmpty)

        svc.noteSystemInterruption(NSWorkspace.screensDidSleepNotification.rawValue)
        clock.addTimeInterval(3600)
        svc.noteSystemInterruption(NSWorkspace.screensDidWakeNotification.rawValue)

        XCTAssertTrue(compute(svc, snapshot: [two], runningPIDs: pids).goneIDs.isEmpty)
        clock.addTimeInterval(WindowDiscoveryService.listedHoldSpan + 0.1)
        XCTAssertEqual(compute(svc, snapshot: [two], runningPIDs: pids).goneIDs, [1])
    }

    /// polls stay off for four seconds after a lock. an app that quits then
    /// retiles over a walk that lists nothing
    func testAnAppQuittingRightAfterALockEmptiesNoTree() throws {
        let screen = MassGoneScreen()
        let engine = TilingEngine(displayManager: DisplayManager(),
                                  frameSizingIOFactory: acceptingFrameSizingIOFactory())
        let (svc, _, _) = makeService()
        engine.heldWindowIDsSource = { svc.heldWindowIDs }
        let windows = (1...3).map { makeWindow(id: CGWindowID($0), pid: 8000) } + [makeWindow(id: 4, pid: 8001)]
        _ = compute(svc, snapshot: windows, runningPIDs: [8000, 8001])
        engine.tileWindows(windows, onWorkspace: 1, screen: screen)

        svc.noteSystemInterruption(Self.locked)
        XCTAssertEqual(svc.forgetApp(8001), [4])
        engine.removeWindowID(4)
        engine.tileWindows([], onWorkspace: 1, screen: screen)

        let tree = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen))
        XCTAssertEqual(tree.allWindows.map(\.windowID).sorted(), [1, 2, 3])
    }

    /// the guard skips the cycle, but the poll goes on to the recovery and
    /// the drift re-apply, and the user can act: any pass in between ran
    /// over a walk without those windows and took them out of the tree
    func testAPassDuringTheMassGoneGuardKeepsEveryLeaf() throws {
        let screen = MassGoneScreen()
        let engine = TilingEngine(displayManager: DisplayManager(),
                                  frameSizingIOFactory: acceptingFrameSizingIOFactory())
        let (svc, _, _) = makeService()
        engine.heldWindowIDsSource = { svc.heldWindowIDs }
        let windows = (1...4).map { makeWindow(id: CGWindowID($0), pid: 8000) }
        _ = compute(svc, snapshot: windows, runningPIDs: [8000])
        engine.tileWindows(windows, onWorkspace: 1, screen: screen)
        let shape = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen)).structuralFingerprint()

        let partial = [windows[0]]
        XCTAssertTrue(compute(svc, snapshot: partial, runningPIDs: [8000]).requestsRecheck)
        engine.tileWindows(partial, onWorkspace: 1, screen: screen)

        let tree = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen))
        XCTAssertEqual(tree.allWindows.map(\.windowID).sorted(), [1, 2, 3, 4])
        XCTAssertEqual(tree.structuralFingerprint(), shape)
    }

    func testTheSpanLastsUntilEveryReasonHasEnded() {
        let (svc, _, _) = lockFixture()
        svc.noteSystemInterruption(NSWorkspace.screensDidSleepNotification.rawValue)
        svc.noteSystemInterruption(Self.locked)
        svc.noteSystemInterruption(NSWorkspace.screensDidWakeNotification.rawValue)

        XCTAssertTrue(compute(svc, snapshot: [], runningPIDs: [8000]).goneIDs.isEmpty)
        XCTAssertFalse(compute(svc, snapshot: [], runningPIDs: [8000]).requestsRecheck)

        svc.noteSystemInterruption(Self.unlocked)
        XCTAssertTrue(compute(svc, snapshot: [], runningPIDs: [8000]).requestsRecheck,
                      "unlocked and awake: the ordinary mass-gone guard is back in charge")
    }

    func testAWindowThatReallyClosedDuringTheLockIsHiddenAfterUnlock() {
        let (svc, cache, windows) = lockFixture()
        svc.noteSystemInterruption(Self.locked)
        let fourLeft = Array(windows.dropFirst())
        XCTAssertTrue(compute(svc, snapshot: fourLeft, runningPIDs: [8000]).goneIDs.isEmpty)

        svc.noteSystemInterruption(Self.unlocked)
        let changes = compute(svc, snapshot: fourLeft, runningPIDs: [8000])

        XCTAssertEqual(changes.goneIDs, [1])
        XCTAssertTrue(cache.hiddenWindowIDs.contains(1))
    }

    func testTheCapEndsASpanWhoseEndNeverCame() {
        let (svc, _, _) = lockFixture()
        var clock = Date(timeIntervalSinceReferenceDate: 0)
        svc.now = { clock }
        svc.noteSystemInterruption(Self.locked)
        clock += WindowDiscoveryService.interruptionCap - 1
        XCTAssertFalse(compute(svc, snapshot: [], runningPIDs: [8000]).requestsRecheck, "still held")

        clock += 2
        XCTAssertTrue(compute(svc, snapshot: [], runningPIDs: [8000]).requestsRecheck,
                      "past the cap the span is over and the mass-gone guard runs")
    }

    func testAHeldCycleIsOnlyAHoldWhileSomethingIsMissing() {
        let (svc, _, windows) = lockFixture()
        svc.noteSystemInterruption(Self.locked)

        XCTAssertFalse(compute(svc, snapshot: windows, runningPIDs: [8000]).heldForInterruption,
                       "a full snapshot is an ordinary no-op cycle")
    }

    func testAHotkeyPressEndsTheSpan() {
        let (svc, _, _) = lockFixture()
        svc.noteSystemInterruption(Self.locked)
        svc.endSessionInterruption(evidence: "hotkey press")

        XCTAssertTrue(compute(svc, snapshot: [], runningPIDs: [8000]).requestsRecheck)
    }

    func testNotificationsThatOpenNoSpanChangeNothing() {
        let (svc, _, _) = lockFixture()
        // a system wake says nothing about the lock, and an unlock with no
        // lock before it has nothing to end
        svc.noteSystemInterruption(NSWorkspace.didWakeNotification.rawValue)
        svc.noteSystemInterruption(Self.unlocked)

        XCTAssertTrue(compute(svc, snapshot: [], runningPIDs: [8000]).requestsRecheck)
    }

    func testASwitchedOutSessionHoldsMissingWindowsToo() {
        let (svc, _, _) = lockFixture()
        svc.noteSystemInterruption(NSWorkspace.sessionDidResignActiveNotification.rawValue)
        XCTAssertFalse(compute(svc, snapshot: [], runningPIDs: [8000]).requestsRecheck)

        svc.noteSystemInterruption(NSWorkspace.sessionDidBecomeActiveNotification.rawValue)
        XCTAssertTrue(compute(svc, snapshot: [], runningPIDs: [8000]).requestsRecheck)
    }

    func testTheSpanIsReadableForTheRecoveryRetry() {
        // the admission recovery's own timer reads this, not a poll
        let (svc, _, _) = lockFixture()
        XCTAssertFalse(svc.isSessionInterrupted)
        svc.noteSystemInterruption(NSWorkspace.screensDidSleepNotification.rawValue)
        XCTAssertTrue(svc.isSessionInterrupted, "display sleep alone opens a span")
        svc.noteSystemInterruption(Self.locked)
        svc.noteSystemInterruption(NSWorkspace.screensDidWakeNotification.rawValue)
        XCTAssertTrue(svc.isSessionInterrupted, "still locked")
        svc.noteSystemInterruption(Self.unlocked)
        XCTAssertFalse(svc.isSessionInterrupted)
    }

    func testGoneWindowWithLivePIDMovesToHidden() {
        let (svc, cache, _) = makeService()
        cache.knownWindowIDs = [10]
        cache.windowOwners[10] = 8000

        let changes = compute(svc, snapshot: [], runningPIDs: [8000])

        XCTAssertTrue(changes.goneIDs.contains(10))
        XCTAssertFalse(changes.fullyForgottenIDs.contains(10))
        XCTAssertFalse(cache.knownWindowIDs.contains(10))
        XCTAssertTrue(cache.hiddenWindowIDs.contains(10))
        // owner pid retained so the un-hide path can restore the wid as "returned"
        XCTAssertEqual(cache.windowOwners[10], 8000)
        XCTAssertTrue(changes.needsRetile)
    }

    // MARK: - unreadable windows

    /// the window server still shows the window; its app just did not
    /// answer. it stays known, on its workspace and in its tree, and nobody
    /// asks the same app whether the window is minimized
    func testAnUnreadableWindowIsHeldNotHidden() {
        let stub = StubAccessibility()
        let (svc, cache, _) = makeService(accessibility: stub)
        cache.knownWindowIDs = [10, 11]
        cache.windowOwners = [10: 8000, 11: 8000]

        let changes = compute(svc, snapshot: [makeWindow(id: 10, pid: 8000)],
                              runningPIDs: [8000], unreadable: [11])

        XCTAssertTrue(changes.goneIDs.isEmpty)
        XCTAssertFalse(changes.needsRetile)
        XCTAssertTrue(cache.knownWindowIDs.contains(11))
        XCTAssertFalse(cache.hiddenWindowIDs.contains(11))
        XCTAssertTrue(stub.queries.isEmpty)
    }

    /// once the app answers again the window is simply present: not
    /// returned, not new, nothing to retile
    func testAHeldWindowThatReadsAgainIsNoChange() {
        let (svc, cache, _) = makeService(accessibility: StubAccessibility())
        cache.knownWindowIDs = [10, 11]
        cache.windowOwners = [10: 8000, 11: 8000]
        let windows = [makeWindow(id: 10, pid: 8000), makeWindow(id: 11, pid: 8000)]
        _ = compute(svc, snapshot: [windows[0]], runningPIDs: [8000], unreadable: [11])

        let changes = compute(svc, snapshot: windows, runningPIDs: [8000])

        XCTAssertTrue(changes.returned.isEmpty)
        XCTAssertTrue(changes.newWindows.isEmpty)
        XCTAssertFalse(changes.needsRetile)
    }

    /// a whole app that stops answering is not a mass close
    func testHeldWindowsDoNotTripTheMassGoneGuard() {
        let (svc, cache, _) = makeService(accessibility: StubAccessibility())
        cache.knownWindowIDs = [1, 2, 3, 4]
        cache.windowOwners = [1: 8000, 2: 8000, 3: 8000, 4: 8000]

        let changes = compute(svc, snapshot: [], runningPIDs: [8000], unreadable: [1, 2, 3, 4])

        XCTAssertFalse(changes.requestsRecheck)
        XCTAssertTrue(changes.goneIDs.isEmpty)
        XCTAssertEqual(cache.knownWindowIDs, [1, 2, 3, 4])
    }

    /// a window its app answered for and no longer lists is gone as before
    func testAMissingWindowOfAReadableAppIsStillGone() {
        let (svc, cache, _) = makeService(accessibility: StubAccessibility())
        cache.knownWindowIDs = [10, 11]
        cache.windowOwners = [10: 8000, 11: 8000]

        let changes = compute(svc, snapshot: [makeWindow(id: 10, pid: 8000)],
                              runningPIDs: [8000], unreadable: [])

        XCTAssertEqual(changes.goneIDs, [11])
        XCTAssertTrue(cache.hiddenWindowIDs.contains(11))
        XCTAssertTrue(changes.needsRetile)
    }

    /// #98: the list read fails, then answers again, but its one element
    /// times out on the role read. the walk can't say which window that is,
    /// so the app's on-screen window stays held instead of going hidden
    /// until the next good read
    func testAWindowStaysHeldWhenItsAppListsAnElementThatDoesNotAnswer() {
        let stub = StubAccessibility()
        let (svc, cache, _) = makeService(accessibility: stub)
        cache.knownWindowIDs = [10907]
        cache.windowOwners = [10907: 8000]

        // list read failed: the walk holds every on-screen window of the app
        _ = compute(svc, snapshot: [], runningPIDs: [8000], unreadable: [10907])

        // list answered; its element's role read hit the messaging timeout
        let unanswered = AccessibilityManager.isUnanswered(.cannotComplete) ? 1 : 0
        let held = AccessibilityManager.heldForUnansweredElements(unanswered, visible: [10907], read: [])
        let changes = compute(svc, snapshot: [], runningPIDs: [8000], unreadable: held)

        XCTAssertTrue(changes.goneIDs.isEmpty)
        XCTAssertFalse(changes.needsRetile)
        XCTAssertTrue(cache.knownWindowIDs.contains(10907))
        XCTAssertFalse(cache.hiddenWindowIDs.contains(10907))
    }

    /// an element with no role, or one already destroyed, answered: it holds
    /// nothing, so a real close is still seen. a window the walk read needs
    /// no hold
    func testOnlyAnUnansweredElementHoldsItsAppsWindows() {
        XCTAssertTrue(AccessibilityManager.isUnanswered(.cannotComplete))
        XCTAssertTrue(AccessibilityManager.isUnanswered(.failure))
        XCTAssertFalse(AccessibilityManager.isUnanswered(.success))
        XCTAssertFalse(AccessibilityManager.isUnanswered(.attributeUnsupported))
        XCTAssertFalse(AccessibilityManager.isUnanswered(.noValue))
        XCTAssertFalse(AccessibilityManager.isUnanswered(.invalidUIElement))
        XCTAssertEqual(AccessibilityManager.heldForUnansweredElements(0, visible: [1, 2], read: []), [])
        XCTAssertEqual(AccessibilityManager.heldForUnansweredElements(1, visible: [1, 2], read: [1, 9]), [2])
    }

    // MARK: - hidden-window workspace reservations

    func testVerifiedClosedHiddenWindowDoesNotReserveItsWorkspaceSlot() {
        let access = StubAccessibility()
        access.stateAnswer = .absent
        let (svc, cache, _) = makeService(accessibility: access)
        cache.knownWindowIDs = [10]
        cache.windowOwners[10] = 8000

        _ = compute(svc, snapshot: [], runningPIDs: [8000])

        XCTAssertTrue(cache.hiddenWindowIDs.contains(10))
        XCTAssertFalse(cache.reservedHiddenWindowIDs.contains(10))
    }

    func testMinimizedHiddenWindowReservesItsWorkspaceSlot() {
        let access = StubAccessibility()
        access.stateAnswer = .minimized
        let (svc, cache, _) = makeService(accessibility: access)
        cache.knownWindowIDs = [11]
        cache.windowOwners[11] = 8100

        _ = compute(svc, snapshot: [], runningPIDs: [8100])

        XCTAssertTrue(cache.hiddenWindowIDs.contains(11))
        XCTAssertTrue(cache.reservedHiddenWindowIDs.contains(11))
    }

    func testWindowStillListedByItsAppReservesItsWorkspaceSlot() {
        // another Space or native full-screen: the app still lists it, it is
        // not minimized, and it comes back on its own — not a close. held
        // first (below); once the hold passes it is hidden with its slot
        // reserved.
        let access = StubAccessibility()
        access.stateAnswer = .present
        let (svc, cache, _) = makeService(accessibility: access)
        var clock = Date(timeIntervalSinceReferenceDate: 1000)
        svc.now = { clock }
        cache.knownWindowIDs = [12]
        cache.windowOwners[12] = 8200

        _ = compute(svc, snapshot: [], runningPIDs: [8200])
        clock += WindowDiscoveryService.listedHoldSpan + 1
        _ = compute(svc, snapshot: [], runningPIDs: [8200])

        XCTAssertTrue(cache.hiddenWindowIDs.contains(12))
        XCTAssertTrue(cache.reservedHiddenWindowIDs.contains(12))
    }

    // MARK: - reopened after a close

    /// hide window 20 with the stub answering `state`, then bring it back.
    /// window 10 stays on screen throughout
    private func hideAndReturn(_ state: AccessibilityManager.HiddenWindowState?) -> WindowChanges {
        let access = StubAccessibility()
        access.stateAnswer = state
        let (svc, cache, _) = makeService(accessibility: access)
        var clock = Date(timeIntervalSinceReferenceDate: 1000)
        svc.now = { clock }
        cache.knownWindowIDs = [10, 20]
        cache.windowOwners = [10: 8300, 20: 8300]
        let windows = [makeWindow(id: 10, pid: 8300), makeWindow(id: 20, pid: 8300)]
        _ = compute(svc, snapshot: [windows[0]], runningPIDs: [8300])
        // a window its app still lists is held first; past the span it is hidden
        clock += WindowDiscoveryService.listedHoldSpan + 1
        _ = compute(svc, snapshot: [windows[0]], runningPIDs: [8300])
        XCTAssertTrue(cache.hiddenWindowIDs.contains(20))
        return compute(svc, snapshot: windows, runningPIDs: [8300])
    }

    func testAWindowBackAfterAVerifiedCloseIsReopenedAfterClose() {
        let changes = hideAndReturn(.absent)
        XCTAssertEqual(changes.returned.map(\.windowID), [20])
        XCTAssertEqual(changes.reopenedAfterClose, [20])
    }

    func testAWindowBackFromAHideIsNotReopenedAfterClose() {
        for state: AccessibilityManager.HiddenWindowState? in [.minimized, .appHidden, .present, nil] {
            let changes = hideAndReturn(state)
            XCTAssertEqual(changes.returned.map(\.windowID), [20], "\(String(describing: state))")
            XCTAssertEqual(changes.reopenedAfterClose, [], "\(String(describing: state))")
        }
    }

    /// unreadable when it went, then read as closed while still missing
    func testAnUnreadableHideLaterVerifiedClosedIsReopenedAfterClose() {
        let access = StubAccessibility()
        access.stateAnswer = nil
        let (svc, cache, _) = makeService(accessibility: access)
        cache.knownWindowIDs = [10, 20]
        cache.windowOwners = [10: 8300, 20: 8300]
        let windows = [makeWindow(id: 10, pid: 8300), makeWindow(id: 20, pid: 8300)]
        _ = compute(svc, snapshot: [windows[0]], runningPIDs: [8300])
        XCTAssertTrue(cache.reservedHiddenWindowIDs.contains(20))

        access.stateAnswer = .absent
        _ = compute(svc, snapshot: [windows[0]], runningPIDs: [8300])
        XCTAssertFalse(cache.reservedHiddenWindowIDs.contains(20))

        let changes = compute(svc, snapshot: windows, runningPIDs: [8300])
        XCTAssertEqual(changes.reopenedAfterClose, [20])
    }

    // MARK: - windows off the screen their app still lists

    /// a native full-screen app on the display, or a Space switched away:
    /// the window server stops showing the window, its app still lists it
    /// and it is not minimized. taking it out of its tree expanded the
    /// neighbour over its slot and put it back somewhere else a second later
    func testAWindowItsAppStillListsIsHeldBeforeItIsHidden() {
        let access = StubAccessibility()
        access.stateAnswer = .present
        let (svc, cache, _) = makeService(accessibility: access)
        cache.knownWindowIDs = [10, 12]
        cache.windowOwners = [10: 8200, 12: 8200]

        let changes = compute(svc, snapshot: [makeWindow(id: 10, pid: 8200)], runningPIDs: [8200])

        XCTAssertTrue(changes.goneIDs.isEmpty)
        XCTAssertFalse(changes.needsRetile)
        XCTAssertTrue(cache.knownWindowIDs.contains(12))
        XCTAssertFalse(cache.hiddenWindowIDs.contains(12))
        XCTAssertEqual(svc.heldWindowIDs, [12])
        XCTAssertEqual(access.queries, [12], "asked once, for the hold and the classification together")
    }

    func testAListedWindowBackWithinTheSpanIsNoChange() {
        let access = StubAccessibility()
        access.stateAnswer = .present
        let (svc, cache, _) = makeService(accessibility: access)
        cache.knownWindowIDs = [10, 12]
        cache.windowOwners = [10: 8200, 12: 8200]
        let windows = [makeWindow(id: 10, pid: 8200), makeWindow(id: 12, pid: 8200)]
        _ = compute(svc, snapshot: [windows[0]], runningPIDs: [8200])

        let changes = compute(svc, snapshot: windows, runningPIDs: [8200])

        XCTAssertTrue(changes.returned.isEmpty)
        XCTAssertFalse(changes.needsRetile)
        XCTAssertTrue(svc.heldWindowIDs.isEmpty)
    }

    func testAListedWindowStillMissingAfterTheSpanIsHiddenAndReserved() {
        let access = StubAccessibility()
        access.stateAnswer = .present
        let (svc, cache, _) = makeService(accessibility: access)
        var clock = Date(timeIntervalSinceReferenceDate: 1000)
        svc.now = { clock }
        cache.knownWindowIDs = [10, 12]
        cache.windowOwners = [10: 8200, 12: 8200]
        let other = makeWindow(id: 10, pid: 8200)
        _ = compute(svc, snapshot: [other], runningPIDs: [8200])
        clock += 3
        XCTAssertFalse(compute(svc, snapshot: [other], runningPIDs: [8200]).needsRetile, "still held")
        clock += 3

        let changes = compute(svc, snapshot: [other], runningPIDs: [8200])

        XCTAssertEqual(changes.goneIDs, [12])
        XCTAssertTrue(cache.hiddenWindowIDs.contains(12))
        XCTAssertTrue(cache.reservedHiddenWindowIDs.contains(12))
        XCTAssertTrue(svc.heldWindowIDs.isEmpty)
    }

    /// the hold ends on its own; the caller polls then, not at the next
    /// ten-second reconcile
    func testAHoldSaysWhenItEnds() {
        let access = StubAccessibility()
        access.stateAnswer = .present
        let (svc, cache, _) = makeService(accessibility: access)
        var clock = Date(timeIntervalSinceReferenceDate: 1000)
        svc.now = { clock }
        cache.knownWindowIDs = [10, 12]
        cache.windowOwners = [10: 8200, 12: 8200]
        let other = makeWindow(id: 10, pid: 8200)
        XCTAssertNil(svc.secondsUntilAHoldEnds)

        _ = compute(svc, snapshot: [other], runningPIDs: [8200])
        XCTAssertEqual(svc.secondsUntilAHoldEnds!, WindowDiscoveryService.listedHoldSpan, accuracy: 0.001)
        clock += 3
        XCTAssertEqual(svc.secondsUntilAHoldEnds!, WindowDiscoveryService.listedHoldSpan - 3, accuracy: 0.001)
        clock += 3
        _ = compute(svc, snapshot: [other], runningPIDs: [8200])
        XCTAssertNil(svc.secondsUntilAHoldEnds, "hidden now; nothing to wait for")
    }

    func testAListedWindowMinimizedDuringTheHoldIsHiddenAtOnce() {
        let access = StubAccessibility()
        access.stateAnswer = .present
        let (svc, cache, _) = makeService(accessibility: access)
        cache.knownWindowIDs = [10, 12]
        cache.windowOwners = [10: 8200, 12: 8200]
        let other = makeWindow(id: 10, pid: 8200)
        _ = compute(svc, snapshot: [other], runningPIDs: [8200])
        access.stateAnswer = .minimized

        let changes = compute(svc, snapshot: [other], runningPIDs: [8200])

        XCTAssertEqual(changes.goneIDs, [12])
        XCTAssertTrue(cache.hiddenWindowIDs.contains(12))
    }

    // issue #73: the poll follows a minimized window's return, never a
    // closed id's reuse
    func testAMinimizedReturnIsMarkedAsAUserHideReturn() {
        let access = StubAccessibility()
        access.stateAnswer = .minimized
        let (svc, cache, _) = makeService(accessibility: access)
        cache.knownWindowIDs = [12]
        cache.windowOwners = [12: 8200]
        _ = compute(svc, snapshot: [], runningPIDs: [8200])

        let changes = compute(svc, snapshot: [makeWindow(id: 12, pid: 8200)], runningPIDs: [8200])

        XCTAssertEqual(changes.returned.map(\.windowID), [12])
        XCTAssertEqual(changes.returnedFromUserHide, [12])
    }

    // a slow app's window that dropped out of one walk must not pull the
    // user to its workspace
    func testAnUnreadableThenReturnedWindowIsNotAUserHideReturn() {
        let access = StubAccessibility()
        access.stateAnswer = nil
        let (svc, cache, _) = makeService(accessibility: access)
        cache.knownWindowIDs = [12]
        cache.windowOwners = [12: 8200]
        _ = compute(svc, snapshot: [], runningPIDs: [8200])
        XCTAssertTrue(cache.reservedHiddenWindowIDs.contains(12), "still reserved, the safe side")

        let changes = compute(svc, snapshot: [makeWindow(id: 12, pid: 8200)], runningPIDs: [8200])

        XCTAssertEqual(changes.returned.map(\.windowID), [12])
        XCTAssertTrue(changes.returnedFromUserHide.isEmpty)
    }

    func testAnUnreadableHideLaterVerifiedMinimizedIsAUserHideReturn() {
        let access = StubAccessibility()
        access.stateAnswer = nil
        let (svc, cache, _) = makeService(accessibility: access)
        cache.knownWindowIDs = [12]
        cache.windowOwners = [12: 8200]
        _ = compute(svc, snapshot: [], runningPIDs: [8200])
        access.stateAnswer = .minimized
        _ = compute(svc, snapshot: [], runningPIDs: [8200])

        let changes = compute(svc, snapshot: [makeWindow(id: 12, pid: 8200)], runningPIDs: [8200])

        XCTAssertEqual(changes.returnedFromUserHide, [12])
    }

    func testAClosedIdComingBackIsNotAUserHideReturn() {
        let access = StubAccessibility()
        access.stateAnswer = .absent
        let (svc, cache, _) = makeService(accessibility: access)
        cache.knownWindowIDs = [12]
        cache.windowOwners = [12: 8200]
        _ = compute(svc, snapshot: [], runningPIDs: [8200])

        let changes = compute(svc, snapshot: [makeWindow(id: 12, pid: 8200)], runningPIDs: [8200])

        XCTAssertEqual(changes.returned.map(\.windowID), [12])
        XCTAssertTrue(changes.returnedFromUserHide.isEmpty)
    }

    func testAClosedWindowIsNeverHeld() {
        let access = StubAccessibility()
        access.stateAnswer = .absent
        let (svc, cache, _) = makeService(accessibility: access)
        cache.knownWindowIDs = [10, 12]
        cache.windowOwners = [10: 8200, 12: 8200]

        let changes = compute(svc, snapshot: [makeWindow(id: 10, pid: 8200)], runningPIDs: [8200])

        XCTAssertEqual(changes.goneIDs, [12])
        XCTAssertTrue(svc.heldWindowIDs.isEmpty)
    }

    func testUnreadableHiddenWindowStopsBeingReQueriedAfterTheBudgetButStaysReserved() {
        let access = StubAccessibility()
        access.stateAnswer = nil
        let (svc, cache, _) = makeService(accessibility: access)
        cache.knownWindowIDs = [13]
        cache.windowOwners[13] = 8300

        _ = compute(svc, snapshot: [], runningPIDs: [8300])
        for _ in 0..<10 { _ = compute(svc, snapshot: [], runningPIDs: [8300]) }

        // one query when it vanished plus a bounded number of re-checks
        XCTAssertEqual(access.queries.filter { $0 == 13 }.count, 1 + 5)
        XCTAssertTrue(cache.hiddenWindowIDs.contains(13))
        XCTAssertTrue(cache.reservedHiddenWindowIDs.contains(13))
    }

    /// while the walk backs off from an app, a re-check of its hidden
    /// window would time out too; it is skipped and spends none of the few
    /// asks the re-check gets
    func testAReCheckOfABackedOffAppSpendsNoAsk() {
        let access = StubAccessibility()
        access.stateAnswer = nil
        let (svc, cache, _) = makeService(accessibility: access)
        cache.knownWindowIDs = [14]
        cache.windowOwners[14] = 8400

        _ = compute(svc, snapshot: [], runningPIDs: [8400])
        access.backingOff = [8400]
        for _ in 0..<10 { _ = compute(svc, snapshot: [], runningPIDs: [8400]) }
        XCTAssertEqual(access.queries.filter { $0 == 14 }.count, 1, "the one ask when it vanished")

        access.backingOff = []
        for _ in 0..<10 { _ = compute(svc, snapshot: [], runningPIDs: [8400]) }
        XCTAssertEqual(access.queries.filter { $0 == 14 }.count, 1 + 5, "the budget was untouched meanwhile")
    }

    func testUnreadableHiddenWindowReservesUntilAReVerifyProvesItClosed() {
        let access = StubAccessibility()
        access.stateAnswer = nil
        let (svc, cache, _) = makeService(accessibility: access)
        cache.knownWindowIDs = [12]
        cache.windowOwners[12] = 8200

        _ = compute(svc, snapshot: [], runningPIDs: [8200])
        XCTAssertTrue(cache.hiddenWindowIDs.contains(12))
        XCTAssertTrue(cache.reservedHiddenWindowIDs.contains(12))

        // AX reads fine on the next cycle and says the window is gone
        access.stateAnswer = .absent
        _ = compute(svc, snapshot: [], runningPIDs: [8200])

        XCTAssertTrue(cache.hiddenWindowIDs.contains(12))
        XCTAssertFalse(cache.reservedHiddenWindowIDs.contains(12))
    }

    func testReturningUnverifiedWindowIsNotReVerifiedAsClosed() {
        // a flapping window comes back in the same cycle the re-verify runs.
        // asking AX then answers "not minimized" for a window that is plainly
        // on screen, which would strip the reservation and misfile the return
        // as a recycled-id reopen.
        let access = StubAccessibility()
        access.stateAnswer = nil
        let (svc, cache, _) = makeService(accessibility: access)
        cache.knownWindowIDs = [14]
        cache.windowOwners[14] = 8400

        _ = compute(svc, snapshot: [], runningPIDs: [8400])
        XCTAssertTrue(cache.reservedHiddenWindowIDs.contains(14))

        access.queries.removeAll()
        access.stateAnswer = .absent
        let w = makeWindow(id: 14, pid: 8400)
        let back = compute(svc, snapshot: [w], runningPIDs: [8400])

        XCTAssertEqual(back.returned.map { $0.windowID }, [14])
        XCTAssertFalse(access.queries.contains(14),
                       "a window present in the snapshot must be left to the returned pass")
    }

    func testReturnedWindowDropsItsReservation() {
        let access = StubAccessibility()
        access.stateAnswer = .minimized
        let (svc, cache, _) = makeService(accessibility: access)
        cache.knownWindowIDs = [13]
        cache.windowOwners[13] = 8300

        _ = compute(svc, snapshot: [], runningPIDs: [8300])
        XCTAssertTrue(cache.reservedHiddenWindowIDs.contains(13))

        let w = makeWindow(id: 13, pid: 8300)
        let back = compute(svc, snapshot: [w], runningPIDs: [8300])

        XCTAssertEqual(back.returned.map { $0.windowID }, [13])
        XCTAssertFalse(cache.hiddenWindowIDs.contains(13))
        XCTAssertFalse(cache.reservedHiddenWindowIDs.contains(13))
    }

    // the reopen drift is the one a pin may redirect: a verified close back
    // on screen while its recorded workspace is hidden. a minimize keeps its
    // workspace, and a reopen on its own visible workspace does not drift
    func testOnlyAReopenOntoAHiddenWorkspaceIsMarked() {
        let screen = DiscoveryDriftScreen()
        let display = DisplayManager(screenSource: { [screen] })
        let workspaces = WorkspaceManager(displayManager: display)
        workspaces.initializeMonitors()
        _ = workspaces.switchWorkspace(4, cursorScreen: screen)
        let access = StubAccessibility()
        let cache = WindowStateCache()
        let svc = WindowDiscoveryService(stateCache: cache, accessibility: access,
                                         displayManager: display, workspaceManager: workspaces,
                                         bundleIDForPID: { _ in nil }, isWindowSizeSettable: { _ in true })
        let frame = CGRect(x: 100, y: 100, width: 800, height: 600)
        let closedOnHidden = DiscoveryFramedWindow(id: 15, frame: frame)
        let minimized = DiscoveryFramedWindow(id: 16, frame: frame)
        let closedOnVisible = DiscoveryFramedWindow(id: 17, frame: frame)
        cache.knownWindowIDs = [15, 16, 17]
        for id: CGWindowID in [15, 16, 17] { cache.windowOwners[id] = 8500 }
        workspaces.assignWindow(15, toWorkspace: 1)
        workspaces.assignWindow(16, toWorkspace: 1)
        workspaces.assignWindow(17, toWorkspace: 4)

        access.stateAnswer = .absent
        _ = compute(svc, snapshot: [minimized], runningPIDs: [8500])
        access.stateAnswer = .minimized
        _ = compute(svc, snapshot: [], runningPIDs: [8500])

        let back = compute(svc, snapshot: [closedOnHidden, minimized, closedOnVisible], runningPIDs: [8500])

        XCTAssertEqual(Set(back.returned.map(\.windowID)), [15, 16, 17])
        XCTAssertEqual(back.screenDrift.map(\.windowID), [15])
        XCTAssertEqual(back.screenDrift.first?.toWorkspace, 4)
        XCTAssertEqual(back.reopenedOntoHiddenWorkspace, [15])
    }

    // a floater gets the same reopen drift (Spotify, never tile): left on its
    // hidden workspace, the park repair parked it in the corner. any other
    // floater keeps skipping drift: back on its visible workspace, back from
    // a minimize, or one that never left
    func testOnlyAFloaterReopenedOntoAHiddenWorkspaceDrifts() {
        let screen = DiscoveryDriftScreen()
        let display = DisplayManager(screenSource: { [screen] })
        let workspaces = WorkspaceManager(displayManager: display)
        workspaces.initializeMonitors()
        _ = workspaces.switchWorkspace(4, cursorScreen: screen)
        let access = StubAccessibility()
        let cache = WindowStateCache()
        let svc = WindowDiscoveryService(stateCache: cache, accessibility: access,
                                         displayManager: display, workspaceManager: workspaces,
                                         bundleIDForPID: { _ in nil }, isWindowSizeSettable: { _ in true })
        let frame = CGRect(x: 100, y: 100, width: 800, height: 600)
        let closedOnHidden = DiscoveryFramedWindow(id: 15, frame: frame)
        let minimized = DiscoveryFramedWindow(id: 16, frame: frame)
        let closedOnVisible = DiscoveryFramedWindow(id: 17, frame: frame)
        let neverLeft = DiscoveryFramedWindow(id: 18, frame: frame)
        cache.knownWindowIDs = [15, 16, 17, 18]
        cache.floatingWindowIDs = [15, 16, 17, 18]
        for id: CGWindowID in [15, 16, 17, 18] { cache.windowOwners[id] = 8500 }
        workspaces.assignWindow(15, toWorkspace: 1)
        workspaces.assignWindow(16, toWorkspace: 1)
        workspaces.assignWindow(17, toWorkspace: 4)
        workspaces.assignWindow(18, toWorkspace: 1)

        access.stateAnswer = .absent
        _ = compute(svc, snapshot: [minimized, neverLeft], runningPIDs: [8500])
        access.stateAnswer = .minimized
        _ = compute(svc, snapshot: [neverLeft], runningPIDs: [8500])

        let back = compute(svc, snapshot: [closedOnHidden, minimized, closedOnVisible, neverLeft],
                           runningPIDs: [8500])

        XCTAssertEqual(Set(back.returned.map(\.windowID)), [15, 16, 17])
        XCTAssertEqual(back.reopenedAfterClose, [15, 17])
        XCTAssertEqual(back.screenDrift.map(\.windowID), [15])
        XCTAssertEqual(back.screenDrift.first?.fromWorkspace, 1)
        XCTAssertEqual(back.screenDrift.first?.toWorkspace, 4)
        XCTAssertEqual(back.reopenedOntoHiddenWorkspace, [15])
        XCTAssertTrue(cache.floatingWindowIDs.isSuperset(of: [15, 16, 17, 18]), "still floating")

        // the next poll sees it on ws4's screen like any floater
        workspaces.moveWindow(15, toWorkspace: 4)
        let after = compute(svc, snapshot: [closedOnHidden, minimized, closedOnVisible, neverLeft],
                            runningPIDs: [8500])
        XCTAssertTrue(after.screenDrift.isEmpty)
    }

    // a member closed while the layer is down and reopened with the same id
    // is not a recycled-id reopen onto a hidden workspace: the drift would
    // move it out of the scratchpad and onto the workspace it reopened over
    func testAScratchpadMemberReopenedWithItsIdStaysInTheScratchpad() {
        scratchpadReopenStaysPut(workspace: ScratchpadID.main.workspace)
    }

    private func scratchpadReopenStaysPut(workspace: Int, file: StaticString = #filePath, line: UInt = #line) {
        let screen = DiscoveryDriftScreen()
        let display = DisplayManager(screenSource: { [screen] })
        let workspaces = WorkspaceManager(displayManager: display)
        workspaces.initializeMonitors()
        _ = workspaces.switchWorkspace(4, cursorScreen: screen)
        let access = StubAccessibility()
        let cache = WindowStateCache()
        let svc = WindowDiscoveryService(stateCache: cache, accessibility: access,
                                         displayManager: display, workspaceManager: workspaces,
                                         bundleIDForPID: { _ in nil }, isWindowSizeSettable: { _ in true })
        let frame = CGRect(x: 100, y: 100, width: 800, height: 600)
        let tiled = DiscoveryFramedWindow(id: 25, frame: frame)
        let floating = DiscoveryFramedWindow(id: 26, frame: frame)
        cache.knownWindowIDs = [25, 26]
        cache.floatingWindowIDs = [26]
        for id: CGWindowID in [25, 26] { cache.windowOwners[id] = 8500 }
        workspaces.assignWindow(25, toWorkspace: workspace)
        workspaces.assignWindow(26, toWorkspace: workspace)

        access.stateAnswer = .absent
        _ = compute(svc, snapshot: [], runningPIDs: [8500])
        XCTAssertEqual(cache.hiddenWindowIDs, [25, 26], file: file, line: line)

        let back = compute(svc, snapshot: [tiled, floating], runningPIDs: [8500])

        XCTAssertEqual(Set(back.returned.map(\.windowID)), [25, 26], file: file, line: line)
        XCTAssertTrue(back.screenDrift.isEmpty, "\(back.screenDrift)", file: file, line: line)
        XCTAssertTrue(back.reopenedOntoHiddenWorkspace.isEmpty, file: file, line: line)
        XCTAssertEqual(workspaces.workspaceFor(25), workspace, file: file, line: line)
        XCTAssertEqual(workspaces.workspaceFor(26), workspace, file: file, line: line)
    }

    func testACustomScratchpadMemberReopenedWithItsIdStaysInTheScratchpad() {
        scratchpadReopenStaysPut(workspace: ScratchpadID.firstCustom)
    }

    // ordinary drift skips a floater: one dragged onto the other display
    // keeps its workspace, where a tiled one moves with it
    func testAFloaterThatNeverLeftDoesNotDrift() {
        let left = DiscoveryDriftScreen()
        let right = DiscoveryRightDriftScreen()
        let display = DisplayManager(screenSource: { [left, right] })
        let workspaces = WorkspaceManager(displayManager: display)
        workspaces.initializeMonitors()
        let leftWs = workspaces.workspaceForScreen(left)
        let rightWs = workspaces.workspaceForScreen(right)
        XCTAssertNotEqual(leftWs, rightWs)
        let cache = WindowStateCache()
        let svc = WindowDiscoveryService(stateCache: cache, accessibility: StubAccessibility(),
                                         displayManager: display, workspaceManager: workspaces,
                                         bundleIDForPID: { _ in nil }, isWindowSizeSettable: { _ in true })
        let onRight = CGRect(x: 1700, y: 100, width: 800, height: 600)
        let floater = DiscoveryFramedWindow(id: 21, frame: onRight)
        let tiled = DiscoveryFramedWindow(id: 22, frame: onRight)
        cache.knownWindowIDs = [21, 22]
        cache.floatingWindowIDs = [21]
        for id: CGWindowID in [21, 22] {
            cache.windowOwners[id] = 8500
            workspaces.assignWindow(id, toWorkspace: leftWs)
        }

        let changes = compute(svc, snapshot: [floater, tiled], runningPIDs: [8500])

        XCTAssertEqual(changes.screenDrift.map(\.windowID), [22])
        XCTAssertEqual(changes.screenDrift.first?.toWorkspace, rightWs)
        XCTAssertTrue(changes.reopenedOntoHiddenWorkspace.isEmpty)
    }

    // a floater back after a close whose frame is still the park sliver is
    // not seen on screen: no drift, as for a tiled one
    func testAFloaterReopenedInTheParkCornerDoesNotDrift() {
        let screen = DiscoveryDriftScreen()
        let display = DisplayManager(screenSource: { [screen] })
        let workspaces = WorkspaceManager(displayManager: display)
        workspaces.initializeMonitors()
        _ = workspaces.switchWorkspace(4, cursorScreen: screen)
        let access = StubAccessibility()
        let cache = WindowStateCache()
        let svc = WindowDiscoveryService(stateCache: cache, accessibility: access,
                                         displayManager: display, workspaceManager: workspaces,
                                         bundleIDForPID: { _ in nil }, isWindowSizeSettable: { _ in true })
        let parked = DiscoveryFramedWindow(id: 19, frame: CGRect(x: 1599, y: 999, width: 800, height: 600))
        cache.knownWindowIDs = [19]
        cache.floatingWindowIDs = [19]
        cache.windowOwners[19] = 8500
        workspaces.assignWindow(19, toWorkspace: 1)

        access.stateAnswer = .absent
        _ = compute(svc, snapshot: [], runningPIDs: [8500])
        let back = compute(svc, snapshot: [parked], runningPIDs: [8500])

        XCTAssertEqual(back.reopenedAfterClose, [19])
        XCTAssertTrue(back.screenDrift.isEmpty)
        XCTAssertTrue(back.reopenedOntoHiddenWorkspace.isEmpty)
    }

    // MARK: - windows on a Space their display does not show

    /// one screen showing ws3. 30 and 33 on ws1, 32 on ws2, 34 beside the
    /// video on ws3, 31 the video that goes native full screen. an app lists
    /// only the current Space's windows, so AX answers every desktop window
    /// absent while the full-screen Space is in front (macOS 15 and 27)
    private struct SpaceScene {
        let svc: WindowDiscoveryService
        let cache: WindowStateCache
        let workspaces: WorkspaceManager
        let access: StubAccessibility
        let screen: DiscoveryDriftScreen
        let clock: Date
    }

    private func makeSpaceScene() -> SpaceScene {
        let screen = DiscoveryDriftScreen()
        let display = DisplayManager(screenSource: { [screen] })
        let workspaces = WorkspaceManager(displayManager: display)
        workspaces.initializeMonitors()
        _ = workspaces.switchWorkspace(3, cursorScreen: screen)
        let access = StubAccessibility()
        access.stateAnswer = .absent
        let cache = WindowStateCache()
        let svc = WindowDiscoveryService(stateCache: cache, accessibility: access,
                                         displayManager: display, workspaceManager: workspaces,
                                         bundleIDForPID: { _ in nil }, isWindowSizeSettable: { _ in true })
        cache.knownWindowIDs = [30, 31, 32, 33, 34]
        for id: CGWindowID in [30, 31, 32, 33, 34] { cache.windowOwners[id] = 8500 }
        workspaces.assignWindow(30, toWorkspace: 1)
        workspaces.assignWindow(31, toWorkspace: 3)
        workspaces.assignWindow(32, toWorkspace: 2)
        workspaces.assignWindow(33, toWorkspace: 1)
        workspaces.assignWindow(34, toWorkspace: 3)
        return SpaceScene(svc: svc, cache: cache, workspaces: workspaces, access: access, screen: screen,
                          clock: Date(timeIntervalSinceReferenceDate: 1000))
    }

    private let parkedFrame = CGRect(x: 1599, y: 999, width: 800, height: 600)
    private let tileFrame = CGRect(x: 100, y: 100, width: 800, height: 600)

    // Dia's video goes native full screen and comes back, again and again.
    // its other window, on a hidden workspace, read as closed, came back as
    // a reopen, and the recycled-id drift moved it onto the video's
    // workspace: Dia puts it back on screen when the video leaves full screen
    func testANativeFullScreenExcursionKeepsEveryDesktopWindowInPlace() {
        let scene = makeSpaceScene()
        var now = scene.clock
        scene.svc.now = { now }
        scene.svc.windowSpaces = { ids in
            SpaceAnswers(offSpace: Dictionary(uniqueKeysWithValues: ids.intersection([30, 32, 33, 34]).map { ($0, .behindFullScreen) }), answered: ids)
        }
        let video = DiscoveryFramedWindow(id: 31, frame: CGRect(x: 0, y: 0, width: 1600, height: 1000))

        for _ in 0..<8 {
            let changes = compute(scene.svc, snapshot: [video], runningPIDs: [8500])
            XCTAssertTrue(changes.goneIDs.isEmpty)
            XCTAssertFalse(changes.needsRetile)
            now += 2
        }
        XCTAssertTrue(scene.cache.hiddenWindowIDs.isEmpty)
        XCTAssertEqual(scene.svc.heldWindowIDs, [30, 32, 33, 34])
        XCTAssertTrue(scene.access.queries.isEmpty, "the window server answered; AX was not asked")

        // back on the desktop: 30 stands on screen, the others parked
        scene.svc.windowSpaces = { ids in SpaceAnswers(answered: ids) }
        let back = compute(scene.svc, snapshot: [
            video, DiscoveryFramedWindow(id: 30, frame: tileFrame),
            DiscoveryFramedWindow(id: 32, frame: parkedFrame), DiscoveryFramedWindow(id: 33, frame: parkedFrame),
            DiscoveryFramedWindow(id: 34, frame: tileFrame),
        ], runningPIDs: [8500])

        XCTAssertTrue(back.returned.isEmpty)
        XCTAssertTrue(back.reopenedAfterClose.isEmpty, "slots and hand choices stay")
        XCTAssertTrue(back.screenDrift.isEmpty)
        XCTAssertEqual(scene.workspaces.workspaceFor(30), 1)
        XCTAssertEqual(scene.workspaces.workspaceFor(34), 3)
        XCTAssertTrue(scene.svc.heldWindowIDs.isEmpty)
    }

    // issue #104 on a notched MacBook: leaving full screen, Dia listed none
    // of its windows for half a second. the video was on the full-screen
    // Space, not off it, and the transition window stood at (0,0,1512,982),
    // 33 points off the video's last frame, so no tab hold caught it either.
    // it was hidden as a close, and came back as a reopen: rules re-run,
    // remembered slot forgotten
    func testTheFullScreenWindowItselfIsHeldWhileItLeavesFullScreen() {
        let scene = makeSpaceScene()
        var now = scene.clock
        scene.svc.now = { now }
        scene.svc.onScreenWindows = { [] }
        scene.svc.windowSpaces = { ids in
            SpaceAnswers(offSpace: Dictionary(uniqueKeysWithValues: ids.intersection([30, 32, 33, 34]).map { ($0, .behindFullScreen) }), answered: ids)
        }
        scene.svc.windowsOnFullScreenSpaces = { $0.intersection([31]) }
        let video = DiscoveryFramedWindow(id: 31, frame: CGRect(x: 0, y: 33, width: 1600, height: 967))
        _ = compute(scene.svc, snapshot: [video], runningPIDs: [8500])

        // the exit: nothing listed, the video on no hidden Space
        for _ in 0..<3 {
            now += 0.2
            let leaving = compute(scene.svc, snapshot: [], runningPIDs: [8500])
            XCTAssertTrue(leaving.goneIDs.isEmpty, "the video is leaving full screen, not closing")
            XCTAssertFalse(scene.cache.hiddenWindowIDs.contains(31))
            XCTAssertTrue(scene.svc.heldWindowIDs.contains(31), "its leaf is kept and written nothing")
        }

        scene.svc.windowSpaces = { ids in SpaceAnswers(answered: ids) }
        scene.svc.windowsOnFullScreenSpaces = { _ in [] }
        let back = compute(scene.svc, snapshot: [
            DiscoveryFramedWindow(id: 30, frame: tileFrame), DiscoveryFramedWindow(id: 31, frame: tileFrame),
            DiscoveryFramedWindow(id: 32, frame: parkedFrame), DiscoveryFramedWindow(id: 33, frame: parkedFrame),
            DiscoveryFramedWindow(id: 34, frame: tileFrame),
        ], runningPIDs: [8500])

        XCTAssertTrue(back.returned.isEmpty)
        XCTAssertTrue(back.reopenedAfterClose.isEmpty, "no reopen rules, its slot and hand choice stay")
        XCTAssertFalse(back.needsRetile)
        XCTAssertTrue(scene.svc.heldWindowIDs.isEmpty)
    }

    // a full-screen window closed for good is a close once the hold runs out
    func testAFullScreenWindowThatStaysGoneIsClosedAfterTheHold() {
        let scene = makeSpaceScene()
        var now = scene.clock
        scene.svc.now = { now }
        scene.svc.onScreenWindows = { [] }
        scene.svc.windowSpaces = { ids in SpaceAnswers(answered: ids) }
        scene.svc.windowsOnFullScreenSpaces = { $0.intersection([31]) }
        let others = [30, 32, 33, 34].map { DiscoveryFramedWindow(id: CGWindowID($0), frame: parkedFrame) }
        _ = compute(scene.svc, snapshot: others + [DiscoveryFramedWindow(id: 31, frame: CGRect(x: 0, y: 0, width: 1600, height: 1000))],
                    runningPIDs: [8500])

        XCTAssertTrue(compute(scene.svc, snapshot: others, runningPIDs: [8500]).goneIDs.isEmpty)
        now += WindowDiscoveryService.listedHoldSpan + 1
        let gone = compute(scene.svc, snapshot: others, runningPIDs: [8500])

        XCTAssertEqual(gone.goneIDs, [31])
        XCTAssertFalse(scene.cache.reservedHiddenWindowIDs.contains(31), "AX says absent: a verified close")
        XCTAssertTrue(scene.svc.heldWindowIDs.isEmpty)
    }

    // the desktop shown again while the video stays in full screen on its
    // own Space. held, its leaf kept a slot for the hold's five seconds:
    // the tile beside it was written half size on the way back and grew
    // again when the hold ran out. it leaves the desktop at once, keeps its
    // workspace and comes back the same window each time
    func testAFullScreenWindowOnItsOwnSpaceLeavesTheDesktopAtOnce() {
        let scene = makeSpaceScene()
        var now = scene.clock
        scene.svc.now = { now }
        scene.svc.onScreenWindows = { [] }
        let video = DiscoveryFramedWindow(id: 31, frame: CGRect(x: 0, y: 0, width: 1600, height: 1000))
        let desktop = [DiscoveryFramedWindow(id: 30, frame: parkedFrame), DiscoveryFramedWindow(id: 32, frame: parkedFrame),
                       DiscoveryFramedWindow(id: 33, frame: parkedFrame), DiscoveryFramedWindow(id: 34, frame: tileFrame)]
        let onFullScreenSpace = {
            scene.svc.windowSpaces = { ids in
                SpaceAnswers(offSpace: Dictionary(uniqueKeysWithValues: ids.intersection([30, 32, 33, 34]).map { ($0, .behindFullScreen) }), answered: ids)
            }
            scene.svc.windowsOnFullScreenSpaces = { $0.intersection([31]) }
        }
        let onDesktop = {
            scene.svc.windowSpaces = { ids in
                SpaceAnswers(offSpace: Dictionary(uniqueKeysWithValues: ids.intersection([31]).map { ($0, .onHiddenFullScreen) }), answered: ids)
            }
            scene.svc.windowsOnFullScreenSpaces = { _ in [] }
        }
        onFullScreenSpace()
        XCTAssertTrue(compute(scene.svc, snapshot: [video], runningPIDs: [8500]).goneIDs.isEmpty)

        for trip in 1...3 {
            now += 0.5
            onDesktop()
            let back = compute(scene.svc, snapshot: desktop, runningPIDs: [8500])
            XCTAssertEqual(back.goneIDs, [31], "trip \(trip): out of the desktop's tree in the pass that writes it")
            XCTAssertFalse(scene.svc.heldWindowIDs.contains(31), "trip \(trip): no slot held for it")
            XCTAssertTrue(scene.cache.reservedHiddenWindowIDs.contains(31))
            XCTAssertEqual(scene.workspaces.workspaceFor(31), 3)
            XCTAssertTrue(scene.svc.heldWindowIDs.isEmpty)

            now += 3
            onFullScreenSpace()
            let there = compute(scene.svc, snapshot: [video], runningPIDs: [8500])
            XCTAssertEqual(there.returned.map(\.windowID), [31], "trip \(trip)")
            XCTAssertTrue(there.reopenedAfterClose.isEmpty, "trip \(trip): the same window, not a reopen")
            XCTAssertTrue(there.goneIDs.isEmpty)
            XCTAssertEqual(scene.workspaces.workspaceFor(31), 3)
        }
    }

    // a window on another desktop while a tile of its workspace is on this
    // one: hidden at once with its slot reserved, and back as the same window
    func testAWindowOnAnotherDesktopSpaceIsReservedAndComesBackTheSameWindow() {
        let scene = makeSpaceScene()
        var now = scene.clock
        scene.svc.now = { now }
        scene.svc.windowSpaces = { ids in
            SpaceAnswers(offSpace: Dictionary(uniqueKeysWithValues: ids.intersection([30]).map { ($0, .onOtherDesktop) }), answered: ids)
        }
        let others = [31, 32, 33, 34].map { DiscoveryFramedWindow(id: CGWindowID($0), frame: parkedFrame) }

        let gone = compute(scene.svc, snapshot: others, runningPIDs: [8500])
        XCTAssertEqual(gone.goneIDs, [30], "33 takes its slot now, not five seconds on")
        XCTAssertTrue(scene.cache.reservedHiddenWindowIDs.contains(30))

        now += 1
        scene.svc.windowSpaces = { ids in SpaceAnswers(answered: ids) }
        let back = compute(scene.svc, snapshot: others + [DiscoveryFramedWindow(id: 30, frame: tileFrame)],
                           runningPIDs: [8500])
        XCTAssertEqual(back.returned.map(\.windowID), [30])
        XCTAssertTrue(back.reopenedAfterClose.isEmpty)
        XCTAssertTrue(back.screenDrift.isEmpty)
        XCTAssertEqual(scene.workspaces.workspaceFor(30), 1)
    }

    // a reservation AX could not verify when the window left is not released
    // later just because AX does not list a window on another Space
    func testAnUnverifiedReservationOnAnotherSpaceIsKept() {
        let scene = makeSpaceScene()
        scene.access.stateAnswer = nil
        let others = [31, 32, 33, 34].map { DiscoveryFramedWindow(id: CGWindowID($0), frame: parkedFrame) }
        _ = compute(scene.svc, snapshot: others, runningPIDs: [8500])
        XCTAssertTrue(scene.cache.reservedHiddenWindowIDs.contains(30))

        scene.access.stateAnswer = .absent
        scene.svc.windowSpaces = { ids in
            SpaceAnswers(offSpace: Dictionary(uniqueKeysWithValues: ids.intersection([30]).map { ($0, .onOtherDesktop) }), answered: ids)
        }
        _ = compute(scene.svc, snapshot: others, runningPIDs: [8500])
        XCTAssertTrue(scene.cache.reservedHiddenWindowIDs.contains(30))
    }

    private func offDesktop(_ ids: Set<CGWindowID>) -> (Set<CGWindowID>) -> SpaceAnswers {
        { asked in
            SpaceAnswers(offSpace: Dictionary(uniqueKeysWithValues: asked.intersection(ids).map { ($0, .onOtherDesktop) }),
                         answered: asked)
        }
    }

    // poll 1: AX unreadable, no Space answer: an unverified guess. poll 2:
    // the window server has it on another Space. poll 3: closed there. the
    // slot must go then, as for any reservation on another Space
    func testAGuessLaterSeenOnAnotherSpaceIsStillReleasedWhenItCloses() {
        let scene = makeSpaceScene()
        let others = [31, 32, 33, 34].map { DiscoveryFramedWindow(id: CGWindowID($0), frame: parkedFrame) }
        scene.access.stateAnswer = nil
        scene.svc.windowSpaces = { _ in SpaceAnswers() }
        _ = compute(scene.svc, snapshot: others, runningPIDs: [8500])
        XCTAssertTrue(scene.cache.reservedHiddenWindowIDs.contains(30))

        scene.access.stateAnswer = .absent
        scene.svc.windowSpaces = offDesktop([30])
        _ = compute(scene.svc, snapshot: others, runningPIDs: [8500])
        XCTAssertTrue(scene.cache.reservedHiddenWindowIDs.contains(30), "on another Space")

        scene.svc.windowSpaces = offDesktop([])
        _ = compute(scene.svc, snapshot: others, runningPIDs: [8500])
        XCTAssertFalse(scene.cache.reservedHiddenWindowIDs.contains(30), "closed there")
    }

    // poll 1: on another Space and AX unreadable. poll 2: the Space query
    // fails and AX does not list it (it cannot, on another Space). the
    // window server said where it is; a failed question must not undo that
    func testAFailedSpaceQueryNeverReleasesAWindowSeenOnAnotherSpace() {
        let scene = makeSpaceScene()
        let others = [31, 32, 33, 34].map { DiscoveryFramedWindow(id: CGWindowID($0), frame: parkedFrame) }
        scene.access.stateAnswer = nil
        scene.svc.windowSpaces = offDesktop([30])
        _ = compute(scene.svc, snapshot: others, runningPIDs: [8500])
        XCTAssertTrue(scene.cache.reservedHiddenWindowIDs.contains(30))

        scene.access.stateAnswer = .absent
        scene.svc.windowSpaces = { _ in SpaceAnswers() }
        _ = compute(scene.svc, snapshot: others, runningPIDs: [8500])
        XCTAssertTrue(scene.cache.reservedHiddenWindowIDs.contains(30))

        let back = compute(scene.svc, snapshot: others + [DiscoveryFramedWindow(id: 30, frame: tileFrame)],
                           runningPIDs: [8500])
        XCTAssertTrue(back.reopenedAfterClose.isEmpty)
    }

    // back on the current Space and on screen, but its app did not answer
    // for it this walk: AX cannot match it, and that is not a close
    func testAReservedWindowBackOnScreenButUnreadableIsKept() {
        for initialAX: AccessibilityManager.HiddenWindowState? in [.absent, nil] {
            let scene = makeSpaceScene()
            var now = scene.clock
            scene.svc.now = { now }
            let others = [31, 32, 33, 34].map { DiscoveryFramedWindow(id: CGWindowID($0), frame: parkedFrame) }
            scene.access.stateAnswer = initialAX
            scene.svc.windowSpaces = offDesktop([30])
            _ = compute(scene.svc, snapshot: others, runningPIDs: [8500])
            now += WindowDiscoveryService.listedHoldSpan + 1
            _ = compute(scene.svc, snapshot: others, runningPIDs: [8500])
            XCTAssertTrue(scene.cache.reservedHiddenWindowIDs.contains(30))

            scene.access.stateAnswer = .absent
            scene.svc.windowSpaces = offDesktop([])
            _ = compute(scene.svc, snapshot: others, runningPIDs: [8500], unreadable: [30])
            XCTAssertTrue(scene.cache.reservedHiddenWindowIDs.contains(30), "\(String(describing: initialAX))")

            let back = compute(scene.svc, snapshot: others + [DiscoveryFramedWindow(id: 30, frame: tileFrame)],
                               runningPIDs: [8500])
            XCTAssertTrue(back.reopenedAfterClose.isEmpty, "\(String(describing: initialAX))")
        }
    }

    // every transition of a reservation under a check. AX is asked only
    // where the row says so
    func testEveryReservationCheckTransition() {
        typealias Check = ReservationCheck
        let last = WindowDiscoveryService.maxReverifyAttempts - 1
        let rows: [(Check, Check.SpaceRead, AccessibilityManager.HiddenWindowState?, Check.Step, Bool)] = [
            // seen on another Space: kept as such, AX not asked
            (.offSpace, .offSpace, .absent, .keep(.offSpace), false),
            (.unverified(attempts: 2), .offSpace, .absent, .keep(.offSpace), false),
            (.unverified(attempts: 2), .offSpace, nil, .keep(.offSpace), false),
            // known on another Space, failed question: kept, AX not asked
            (.offSpace, .noAnswer, .absent, .keep(.offSpace), false),
            (.offSpace, .noAnswer, nil, .keep(.offSpace), false),
            // off it now: AX decides
            (.offSpace, .elsewhere, .absent, .release, true),
            (.offSpace, .elsewhere, .minimized, .settled(minimizedOrAppHidden: true), true),
            (.offSpace, .elsewhere, .appHidden, .settled(minimizedOrAppHidden: true), true),
            (.offSpace, .elsewhere, .present, .settled(minimizedOrAppHidden: false), true),
            (.offSpace, .elsewhere, nil, .keep(.unverified(attempts: 0)), true),
            // an AX guess, with or without an answer: AX decides, as before
            // Spaces were asked
            (.unverified(attempts: 0), .elsewhere, .absent, .release, true),
            (.unverified(attempts: 0), .noAnswer, .absent, .release, true),
            (.unverified(attempts: 0), .noAnswer, .minimized, .settled(minimizedOrAppHidden: true), true),
            (.unverified(attempts: 0), .elsewhere, .appHidden, .settled(minimizedOrAppHidden: true), true),
            (.unverified(attempts: 0), .noAnswer, .present, .settled(minimizedOrAppHidden: false), true),
            (.unverified(attempts: 0), .noAnswer, nil, .keep(.unverified(attempts: 1)), true),
            (.unverified(attempts: last - 1), .elsewhere, nil, .keep(.unverified(attempts: last)), true),
            (.unverified(attempts: last), .noAnswer, nil, .settled(minimizedOrAppHidden: false), true),
        ]
        for (check, space, ax, expected, asksAX) in rows {
            var asked = false
            let step = Check.step(check, space: space, ax: { asked = true; return ax })
            let label = "\(check) \(space) \(String(describing: ax))"
            XCTAssertEqual(step, expected, label)
            XCTAssertEqual(asked, asksAX, label)
        }
        // AX cannot be asked (the walk backs off the app): the window
        // server's word still counts, and nothing else changes
        let backedOff: [(Check, Check.SpaceRead, Check.Step)] = [
            (.unverified(attempts: 1), .offSpace, .keep(.offSpace)),
            (.unverified(attempts: 1), .elsewhere, .keep(.unverified(attempts: 1))),
            (.unverified(attempts: 1), .noAnswer, .keep(.unverified(attempts: 1))),
            (.offSpace, .offSpace, .keep(.offSpace)),
            (.offSpace, .elsewhere, .keep(.offSpace)),
            (.offSpace, .noAnswer, .keep(.offSpace)),
        ]
        for (check, space, expected) in backedOff {
            XCTAssertEqual(Check.step(check, space: space, ax: nil), expected, "\(check) \(space) backed off")
        }
    }

    // poll 1: an AX guess. poll 2: the walk backs off the app, and the
    // window server has the window on another Space. poll 3: the app
    // answers again, AX does not list it, the Space query fails. the window
    // server's word from poll 2 must stand
    func testAnOffSpaceAnswerDuringAnAXBackoffIsKept() {
        let scene = makeSpaceScene()
        let others = [31, 32, 33, 34].map { DiscoveryFramedWindow(id: CGWindowID($0), frame: parkedFrame) }
        scene.access.stateAnswer = nil
        scene.svc.windowSpaces = { _ in SpaceAnswers() }
        _ = compute(scene.svc, snapshot: others, runningPIDs: [8500])
        XCTAssertTrue(scene.cache.reservedHiddenWindowIDs.contains(30))

        scene.access.backingOff = [8500]
        scene.svc.windowSpaces = offDesktop([30])
        _ = compute(scene.svc, snapshot: others, runningPIDs: [8500])

        scene.access.backingOff = []
        scene.access.stateAnswer = .absent
        scene.svc.windowSpaces = { _ in SpaceAnswers() }
        _ = compute(scene.svc, snapshot: others, runningPIDs: [8500])
        XCTAssertTrue(scene.cache.reservedHiddenWindowIDs.contains(30))
    }

    // one held window, no tab in sight. a poll whose Space question fails
    // must not turn the hold into a close: AX cannot see the window there
    func testAFailedSpaceQueryDoesNotEndAFullScreenHold() {
        let scene = makeSpaceScene()
        let others = [31, 32, 33, 34].map { DiscoveryFramedWindow(id: CGWindowID($0), frame: parkedFrame) }
        scene.svc.windowSpaces = { ids in
            SpaceAnswers(offSpace: Dictionary(uniqueKeysWithValues: ids.intersection([30]).map { ($0, .behindFullScreen) }),
                         answered: ids)
        }
        _ = compute(scene.svc, snapshot: others, runningPIDs: [8500])
        XCTAssertEqual(scene.svc.heldWindowIDs, [30])

        scene.svc.windowSpaces = { _ in SpaceAnswers() }
        let failed = compute(scene.svc, snapshot: others, runningPIDs: [8500])
        XCTAssertTrue(failed.goneIDs.isEmpty)
        XCTAssertEqual(scene.svc.heldWindowIDs, [30])

        // the window server says it is on no Space now: AX decides again
        scene.svc.windowSpaces = { ids in SpaceAnswers(answered: ids) }
        XCTAssertEqual(compute(scene.svc, snapshot: others, runningPIDs: [8500]).goneIDs, [30])
    }

    // the same during the desktop Space's five-second hold: a failed poll
    // keeps it on another Space, and it is hidden with its slot, not closed
    func testAFailedSpaceQueryDuringTheDesktopHoldIsNotAClose() {
        let scene = makeSpaceScene()
        var now = scene.clock
        scene.svc.now = { now }
        let others = [31, 32, 33, 34].map { DiscoveryFramedWindow(id: CGWindowID($0), frame: parkedFrame) }
        scene.svc.windowSpaces = offDesktop([30])
        _ = compute(scene.svc, snapshot: others, runningPIDs: [8500])
        now += 1
        scene.svc.windowSpaces = { _ in SpaceAnswers() }
        XCTAssertTrue(compute(scene.svc, snapshot: others, runningPIDs: [8500]).goneIDs.isEmpty, "still held")
        now += WindowDiscoveryService.listedHoldSpan
        _ = compute(scene.svc, snapshot: others, runningPIDs: [8500])
        XCTAssertTrue(scene.cache.reservedHiddenWindowIDs.contains(30))

        let back = compute(scene.svc, snapshot: others + [DiscoveryFramedWindow(id: 30, frame: tileFrame)],
                           runningPIDs: [8500])
        XCTAssertTrue(back.reopenedAfterClose.isEmpty)
    }

    // a window closed while full screen is in front is on no Space: a close
    func testAWindowOnNoSpaceIsStillAClose() {
        let scene = makeSpaceScene()
        scene.svc.windowSpaces = { ids in
            SpaceAnswers(offSpace: Dictionary(uniqueKeysWithValues: ids.intersection([32, 33, 34]).map { ($0, .behindFullScreen) }), answered: ids)
        }
        let video = DiscoveryFramedWindow(id: 31, frame: CGRect(x: 0, y: 0, width: 1600, height: 1000))

        let changes = compute(scene.svc, snapshot: [video], runningPIDs: [8500])

        XCTAssertEqual(changes.goneIDs, [30])
        XCTAssertTrue(scene.cache.hiddenWindowIDs.contains(30))
        XCTAssertFalse(scene.cache.reservedHiddenWindowIDs.contains(30), "a verified close")
        XCTAssertEqual(scene.svc.heldWindowIDs, [32, 33, 34])

        scene.svc.windowSpaces = { ids in SpaceAnswers(answered: ids) }
        let desktop = [32, 33, 34].map { DiscoveryFramedWindow(id: CGWindowID($0), frame: parkedFrame) }
        let back = compute(scene.svc, snapshot: [video, DiscoveryFramedWindow(id: 30, frame: tileFrame)] + desktop,
                           runningPIDs: [8500])
        XCTAssertEqual(back.reopenedAfterClose, [30])
        XCTAssertEqual(back.screenDrift.map(\.windowID), [30], "the recycled-id reopen still lands where it opened")
    }

    /// 30 hidden on another desktop Space with its slot reserved
    private func hideOnAnotherDesktop(_ scene: SpaceScene, advance: (TimeInterval) -> Void, others: [HyprWindow]) {
        scene.svc.windowSpaces = { ids in
            SpaceAnswers(offSpace: Dictionary(uniqueKeysWithValues: ids.intersection([30]).map { ($0, .onOtherDesktop) }),
                         answered: ids)
        }
        _ = compute(scene.svc, snapshot: others, runningPIDs: [8500])
        advance(WindowDiscoveryService.listedHoldSpan + 1)
        _ = compute(scene.svc, snapshot: others, runningPIDs: [8500])
        XCTAssertTrue(scene.cache.reservedHiddenWindowIDs.contains(30))
    }

    // closed while it sat on another Space (Teams ends a call there): the
    // window server has it on no Space now, and AX has no word of it. the
    // reservation goes, and a same-id return is a reopen with its rules
    func testAWindowClosedWhileOnAnotherDesktopReleasesItsReservation() {
        let scene = makeSpaceScene()
        var now = scene.clock
        scene.svc.now = { now }
        let others = [31, 32, 33, 34].map { DiscoveryFramedWindow(id: CGWindowID($0), frame: parkedFrame) }
        hideOnAnotherDesktop(scene, advance: { now += $0 }, others: others)

        scene.svc.windowSpaces = { ids in SpaceAnswers(answered: ids) }
        _ = compute(scene.svc, snapshot: others, runningPIDs: [8500])
        XCTAssertFalse(scene.cache.reservedHiddenWindowIDs.contains(30), "a verified close now")

        let back = compute(scene.svc, snapshot: others + [DiscoveryFramedWindow(id: 30, frame: tileFrame)],
                           runningPIDs: [8500])
        XCTAssertEqual(back.reopenedAfterClose, [30])
    }

    // a window-server question that fails says nothing: the window stays
    // reserved, it is not read as closed
    func testAnOffSpaceReservationIsKeptWhenTheWindowServerDoesNotAnswer() {
        let scene = makeSpaceScene()
        var now = scene.clock
        scene.svc.now = { now }
        let others = [31, 32, 33, 34].map { DiscoveryFramedWindow(id: CGWindowID($0), frame: parkedFrame) }
        hideOnAnotherDesktop(scene, advance: { now += $0 }, others: others)

        scene.svc.windowSpaces = { _ in SpaceAnswers() }
        _ = compute(scene.svc, snapshot: others, runningPIDs: [8500])
        XCTAssertTrue(scene.cache.reservedHiddenWindowIDs.contains(30))

        // back on screen with no answer either: the same window, not a reopen
        let back = compute(scene.svc, snapshot: others + [DiscoveryFramedWindow(id: 30, frame: tileFrame)],
                           runningPIDs: [8500])
        XCTAssertTrue(back.reopenedAfterClose.isEmpty)
        XCTAssertTrue(back.screenDrift.isEmpty)
    }

    // with no answer at first sight, the verdict is AX's alone, as it was
    // before the window server was asked: absent reads as a close
    func testWithNoWindowServerAnswerAMissingWindowIsLeftToAX() {
        let scene = makeSpaceScene()
        scene.svc.windowSpaces = { _ in SpaceAnswers() }
        let others = [31, 32, 33, 34].map { DiscoveryFramedWindow(id: CGWindowID($0), frame: parkedFrame) }

        let changes = compute(scene.svc, snapshot: others, runningPIDs: [8500])

        XCTAssertEqual(changes.goneIDs, [30])
        XCTAssertFalse(scene.cache.reservedHiddenWindowIDs.contains(30))
    }

    // most of the desktop on another Space: 34 shares ws3 with the video and
    // gives up its slot at once. the others' workspaces have nothing here, so
    // they are held for as long as it takes. no guard, no timer
    func testAMajorityOnAnotherDesktopSettlesInOnePass() {
        let scene = makeSpaceScene()
        var now = scene.clock
        scene.svc.now = { now }
        scene.svc.windowSpaces = { ids in
            SpaceAnswers(offSpace: Dictionary(uniqueKeysWithValues: ids.intersection([30, 32, 33, 34]).map { ($0, .onOtherDesktop) }),
                         answered: ids)
        }
        let video = DiscoveryFramedWindow(id: 31, frame: tileFrame)

        for cycle in 0..<12 {
            let changes = compute(scene.svc, snapshot: [video], runningPIDs: [8500])
            XCTAssertEqual(changes.goneIDs, cycle == 0 ? [34] : [], "cycle \(cycle)")
            XCTAssertFalse(changes.requestsRecheck)
            XCTAssertEqual(scene.svc.heldWindowIDs, [30, 32, 33])
            XCTAssertNil(scene.svc.secondsUntilAHoldEnds)
            now += 1
        }

        XCTAssertEqual(scene.cache.hiddenWindowIDs, [34])
        XCTAssertTrue(scene.cache.reservedHiddenWindowIDs.contains(34))
    }

    // #146: a trip to an empty desktop and back used to hide every window
    // after the hold and three guard skips, then retile them all on return
    func testATripToAnEmptyDesktopChangesNothing() {
        let scene = makeSpaceScene()
        var now = scene.clock
        scene.svc.now = { now }
        scene.svc.windowSpaces = offDesktop([30, 31, 32, 33, 34])
        for _ in 0..<12 {
            let away = compute(scene.svc, snapshot: [], runningPIDs: [8500], focusedID: 31)
            XCTAssertTrue(away.goneIDs.isEmpty)
            XCTAssertFalse(away.requestsRecheck)
            XCTAssertFalse(away.focusedWindowGone)
            XCTAssertFalse(away.needsRetile)
            now += 1
        }

        scene.svc.windowSpaces = { ids in SpaceAnswers(answered: ids) }
        let back = compute(scene.svc, snapshot: [30, 31, 32, 33, 34].map {
            DiscoveryFramedWindow(id: CGWindowID($0), frame: [31, 34].contains($0) ? tileFrame : parkedFrame)
        }, runningPIDs: [8500])
        XCTAssertTrue(back.returned.isEmpty)
        XCTAssertFalse(back.needsRetile)
        XCTAssertTrue(scene.svc.heldWindowIDs.isEmpty)
    }

    // four tiles of the workspace on show stay behind and one is here: more
    // than the mass-gone guard lets by, but the window server is sure
    func testATileHereTakesEverySlotLeftOnTheOtherDesktopAtOnce() {
        let scene = makeSpaceScene()
        for id: CGWindowID in [30, 32, 33] { scene.workspaces.assignWindow(id, toWorkspace: 3) }
        scene.svc.windowSpaces = offDesktop([30, 32, 33, 34])
        let here = DiscoveryFramedWindow(id: 31, frame: tileFrame)

        let away = compute(scene.svc, snapshot: [here], runningPIDs: [8500], focusedID: 34)
        XCTAssertEqual(away.goneIDs, [30, 32, 33, 34])
        XCTAssertFalse(away.requestsRecheck, "no guard skip")
        XCTAssertFalse(away.focusedWindowGone, "macOS picks the focus on the desktop it shows")
        XCTAssertTrue(scene.svc.heldWindowIDs.isEmpty)

        scene.svc.windowSpaces = offDesktop([31])
        let back = compute(scene.svc, snapshot: [30, 32, 33, 34].map {
            DiscoveryFramedWindow(id: CGWindowID($0), frame: tileFrame)
        }, runningPIDs: [8500])
        XCTAssertEqual(Set(back.returned.map(\.windowID)), [30, 32, 33, 34])
        XCTAssertTrue(back.reopenedAfterClose.isEmpty)
        XCTAssertEqual(back.goneIDs, [31], "one pass each way")
    }

    // a new window there joins the workspace on show, which would otherwise
    // still keep slots for the windows left behind. a floater needs none
    func testANewWindowOnTheOtherDesktopGetsTheWorkspaceToItself() {
        let scene = makeSpaceScene()
        scene.cache.setFloating(true, window: DiscoveryFramedWindow(id: 34, frame: tileFrame))
        scene.svc.windowSpaces = offDesktop([30, 31, 32, 33, 34])

        let changes = compute(scene.svc, snapshot: [DiscoveryFramedWindow(id: 40, frame: tileFrame)],
                              runningPIDs: [8500])
        XCTAssertEqual(changes.newWindows.map(\.windowID), [40])
        XCTAssertEqual(changes.goneIDs, [31])
        XCTAssertEqual(scene.svc.heldWindowIDs, [30, 32, 33, 34])
    }

    // a switch's walk while another desktop is shown: asked once per walk,
    // and only about what it missed
    func testAWalkThatMissesAnotherDesktopAsksOnce() {
        var misses = WalkSpaceMisses()
        var asks: [Set<CGWindowID>] = []
        let answer: (Set<CGWindowID>) -> SpaceAnswers = { ids in
            asks.append(ids)
            return SpaceAnswers(offSpace: [1: .onOtherDesktop, 2: .behindFullScreen, 3: .onHiddenFullScreen]
                .filter { ids.contains($0.key) }, answered: ids)
        }
        XCTAssertEqual(misses.ids(among: [1], walk: 0, ask: answer), [], "no walk yet")
        XCTAssertEqual(misses.ids(among: [], walk: 1, ask: answer), [])
        XCTAssertTrue(asks.isEmpty)
        XCTAssertEqual(misses.ids(among: [1, 2, 3, 4], walk: 1, ask: answer), [1, 2])
        XCTAssertEqual(misses.ids(among: [1, 4], walk: 1, ask: answer), [1])
        XCTAssertEqual(asks.count, 1)
        XCTAssertEqual(misses.ids(among: [1], walk: 2, ask: answer), [1])
        XCTAssertEqual(asks.count, 2)
    }

    func testTheWindowServerStandingOfAWindow() {
        let desktop = WindowSpaces.Display(current: 1, currentIsFullScreen: false, spaces: [1, 3, 1096])
        let fullScreen = WindowSpaces.Display(current: 1096, currentIsFullScreen: true, spaces: [1, 3, 1096])
        let other = WindowSpaces.Display(current: 7, currentIsFullScreen: false, spaces: [7])

        XCTAssertNil(WindowSpaces.standing(windowSpaces: [], displays: [fullScreen]), "ordered out or closed")
        XCTAssertNil(WindowSpaces.standing(windowSpaces: [1096], displays: [fullScreen]), "on the current Space")
        XCTAssertNil(WindowSpaces.standing(windowSpaces: [7], displays: [fullScreen, other]), "current elsewhere")
        XCTAssertNil(WindowSpaces.standing(windowSpaces: [42], displays: [fullScreen]), "no display has it")
        XCTAssertEqual(WindowSpaces.standing(windowSpaces: [1], displays: [fullScreen, other]), .behindFullScreen)
        XCTAssertEqual(WindowSpaces.standing(windowSpaces: [3], displays: [desktop]), .onOtherDesktop)

        // the full-screen window itself, with another Space shown
        let typed = WindowSpaces.Display(current: 1, currentIsFullScreen: false, spaces: [1, 3, 1096, 1097],
                                         fullScreenSpaces: [1096, 1097])
        let otherFullScreen = WindowSpaces.Display(current: 1097, currentIsFullScreen: true,
                                                   spaces: [1, 3, 1096, 1097], fullScreenSpaces: [1096, 1097])
        XCTAssertEqual(WindowSpaces.standing(windowSpaces: [1096], displays: [typed]), .onHiddenFullScreen)
        XCTAssertEqual(WindowSpaces.standing(windowSpaces: [1096], displays: [otherFullScreen]), .onHiddenFullScreen)
        XCTAssertEqual(WindowSpaces.standing(windowSpaces: [3], displays: [typed]), .onOtherDesktop)
        XCTAssertEqual(WindowSpaces.standing(windowSpaces: [1], displays: [otherFullScreen]), .behindFullScreen)
        XCTAssertNil(WindowSpaces.standing(windowSpaces: [1097], displays: [otherFullScreen]), "on the current Space")
    }

    // MARK: - gone (dead pid → fully forgotten)

    func testGoneWindowWithDeadPIDIsFullyForgotten() {
        let (svc, cache, _) = makeService()
        cache.knownWindowIDs = [20]
        cache.windowOwners[20] = 9000
        cache.tiledPositions[20] = .zero
        cache.cachedWindows[20] = makeWindow(id: 20, pid: 9000)
        cache.originalFrames[20] = .zero
        cache.floatingWindowIDs = [20]

        // pid 9000 is NOT in runningPIDs
        let changes = compute(svc, snapshot: [], runningPIDs: [])

        XCTAssertTrue(changes.goneIDs.contains(20))
        XCTAssertTrue(changes.fullyForgottenIDs.contains(20))
        XCTAssertFalse(cache.knownWindowIDs.contains(20))
        XCTAssertFalse(cache.hiddenWindowIDs.contains(20))
        XCTAssertNil(cache.windowOwners[20])
        XCTAssertNil(cache.cachedWindows[20])
        XCTAssertNil(cache.tiledPositions[20])
        XCTAssertNil(cache.originalFrames[20])
        XCTAssertFalse(cache.floatingWindowIDs.contains(20))
    }

    // MARK: - what admission recovery reads

    func testAVanishedNewcomerStopsLookingLiveToAdmissionRecovery() {
        let (svc, cache, _) = makeService()
        cache.knownWindowIDs = [26]
        cache.windowOwners[26] = 9100
        cache.cachedWindows[26] = makeWindow(id: 26, pid: 9100)

        // the liveness probe WindowManager hands the recovery: a window is
        // live only while discovery still calls it known and not hidden.
        // this is the discovery half only — the production closure also
        // checks NSRunningApplication, which needs the whole manager graph
        func looksLive(_ id: CGWindowID) -> Bool {
            cache.knownWindowIDs.contains(id) && !cache.hiddenWindowIDs.contains(id)
                && cache.cachedWindows[id] != nil
        }
        XCTAssertTrue(looksLive(26))

        // the window went away while its app kept running
        let changes = compute(svc, snapshot: [], runningPIDs: [9100])

        XCTAssertTrue(changes.goneIDs.contains(26))
        XCTAssertFalse(changes.fullyForgottenIDs.contains(26))
        XCTAssertFalse(looksLive(26),
                       "a vanished newcomer leaves recovery through ordinary cleanup")
    }

    // MARK: - returned (hidden → present)

    func testReturnedWindowComesBackFromHidden() {
        let (svc, cache, _) = makeService()
        cache.hiddenWindowIDs = [33]
        cache.windowOwners[33] = 12000

        let w = makeWindow(id: 33, pid: 12000)
        let changes = compute(svc, snapshot: [w], runningPIDs: [12000])

        XCTAssertEqual(changes.returned.map { $0.windowID }, [33])
        XCTAssertFalse(cache.hiddenWindowIDs.contains(33))
        XCTAssertTrue(cache.knownWindowIDs.contains(33))
        XCTAssertEqual(cache.windowOwners[33], 12000)
        XCTAssertTrue(changes.newWindows.isEmpty)
        XCTAssertTrue(changes.needsRetile)
    }

    // MARK: - sweep stale state

    func testSweepRemovesHiddenWindowOwnedByDeadPID() {
        let (svc, cache, _) = makeService()
        cache.hiddenWindowIDs = [50]
        cache.windowOwners[50] = 13000

        // pid 13000 not running → sweep should fully forget
        let changes = compute(svc, snapshot: [], runningPIDs: [])

        XCTAssertTrue(changes.fullyForgottenIDs.contains(50))
        XCTAssertFalse(cache.hiddenWindowIDs.contains(50))
        XCTAssertNil(cache.windowOwners[50])
    }

    func testSweepForgetsFloatingIDWithoutKnownOrHidden() {
        let (svc, cache, _) = makeService()
        // wid 60 marked floating but never added to known/hidden — leaked state.
        cache.floatingWindowIDs = [60]

        let changes = compute(svc, snapshot: [], runningPIDs: [])

        XCTAssertTrue(changes.fullyForgottenIDs.contains(60))
        XCTAssertFalse(cache.floatingWindowIDs.contains(60))
    }

    func testSweepForgetsOwnerEntryWithoutKnownOrHidden() {
        let (svc, cache, _) = makeService()
        cache.windowOwners[70] = 99

        let changes = compute(svc, snapshot: [], runningPIDs: [99])

        XCTAssertTrue(changes.fullyForgottenIDs.contains(70))
        XCTAssertNil(cache.windowOwners[70])
    }

    func testSweepDoesNotBumpNeedsRetile() {
        let (svc, cache, _) = makeService()
        cache.windowOwners[80] = 99 // leaked owner entry, will be swept

        let changes = compute(svc, snapshot: [], runningPIDs: [99])

        XCTAssertTrue(changes.fullyForgottenIDs.contains(80))
        // sweep-only forget is silent state hygiene; needsRetile gates on
        // new/gone/returned/drift, not on sweep.
        XCTAssertFalse(changes.needsRetile)
    }

    // MARK: - focusedWindowGone

    func testFocusedWindowGoneFlagSetWhenFocusedIDDisappears() {
        let (svc, cache, _) = makeService()
        cache.knownWindowIDs = [100]
        cache.windowOwners[100] = 1000

        let changes = compute(svc, snapshot: [], runningPIDs: [1000], focusedID: 100)

        XCTAssertTrue(changes.focusedWindowGone)
    }

    func testFocusedWindowGoneFlagFalseWhenFocusedIDStays() {
        let (svc, cache, _) = makeService()
        cache.knownWindowIDs = [100]
        cache.windowOwners[100] = 1000

        let w = makeWindow(id: 100, pid: 1000)
        let changes = compute(svc, snapshot: [w], runningPIDs: [1000], focusedID: 100)

        XCTAssertFalse(changes.focusedWindowGone)
    }

    func testFocusedWindowGoneFlagFalseForUnrelatedDisappearance() {
        let (svc, cache, _) = makeService()
        cache.knownWindowIDs = [100, 200]
        cache.windowOwners[100] = 1000
        cache.windowOwners[200] = 1000

        // wid 200 disappears, focused id is 100 (still present)
        let w = makeWindow(id: 100, pid: 1000)
        let changes = compute(svc, snapshot: [w], runningPIDs: [1000], focusedID: 100)

        XCTAssertTrue(changes.goneIDs.contains(200))
        XCTAssertFalse(changes.focusedWindowGone)
    }

    // MARK: - forgetApp

    func testForgetAppReturnsAllWIDsForPID() {
        let (svc, cache, _) = makeService()
        cache.windowOwners = [1: 100, 2: 100, 3: 200, 4: 100]
        cache.knownWindowIDs = [1, 2, 3, 4]

        let forgotten = svc.forgetApp(100)

        XCTAssertEqual(forgotten, [1, 2, 4])
        XCTAssertNil(cache.windowOwners[1])
        XCTAssertNil(cache.windowOwners[2])
        XCTAssertNil(cache.windowOwners[4])
        XCTAssertEqual(cache.windowOwners[3], 200)
        XCTAssertEqual(cache.knownWindowIDs, [3])
    }

    func testForgetAppForUnknownPIDReturnsEmpty() {
        let (svc, _, _) = makeService()
        XCTAssertTrue(svc.forgetApp(99999).isEmpty)
    }

    // MARK: - quick looks for windows not ready yet

    /// a window its app lists before the window server shows it gets no
    /// event when it appears. it used to wait for the ten-second reconcile
    func testANewWindowListedBeforeItIsOnScreenGetsQuickLooks() {
        let access = StubAccessibility()
        let (svc, _, _) = makeService(accessibility: access)
        var clock = Date(timeIntervalSinceReferenceDate: 1000)
        svc.now = { clock }
        XCTAssertNil(svc.secondsUntilARetryIsDue)

        access.unboundWindowIDs = [50]
        _ = compute(svc, snapshot: [])
        XCTAssertEqual(svc.secondsUntilARetryIsDue!, 0.25, accuracy: 0.001)
        XCTAssertEqual(svc.windowsAwaitingALook, [50])

        // a poll before the look is due spends nothing
        clock += 0.1
        _ = compute(svc, snapshot: [])
        XCTAssertEqual(svc.secondsUntilARetryIsDue!, 0.15, accuracy: 0.001)

        // each due poll spends one look, with a longer gap, until they run out
        var gaps: [TimeInterval] = []
        clock += 0.15
        for _ in 0..<4 {
            _ = compute(svc, snapshot: [])
            guard let wait = svc.secondsUntilARetryIsDue else { break }
            gaps.append(wait)
            clock += wait
        }
        XCTAssertEqual(gaps, [0.5, 1, 2])
        XCTAssertNil(svc.secondsUntilARetryIsDue, "left to events and the reconcile")
        XCTAssertTrue(svc.windowsAwaitingALook.isEmpty)
    }

    func testANewWindowThatTurnsUpEndsItsLooks() {
        let access = StubAccessibility()
        let (svc, _, _) = makeService(accessibility: access)
        svc.now = { Date(timeIntervalSinceReferenceDate: 1000) }
        access.unboundWindowIDs = [50]
        _ = compute(svc, snapshot: [])
        XCTAssertNotNil(svc.secondsUntilARetryIsDue)

        access.unboundWindowIDs = []
        let changes = compute(svc, snapshot: [makeWindow(id: 50, pid: 9)])
        XCTAssertEqual(changes.newWindows.map(\.windowID), [50])
        XCTAssertNil(svc.secondsUntilARetryIsDue)
    }

    /// on screen by the window server's account, unreadable to AX: a new
    /// id was not held and got no second look
    func testANewUnreadableWindowGetsQuickLooks() {
        let (svc, cache, _) = makeService()
        svc.now = { Date(timeIntervalSinceReferenceDate: 1000) }
        let changes = compute(svc, snapshot: [], unreadable: [60])
        XCTAssertTrue(changes.newWindows.isEmpty)
        XCTAssertFalse(cache.knownWindowIDs.contains(60))
        XCTAssertEqual(svc.secondsUntilARetryIsDue!, 0.25, accuracy: 0.001)
    }

    /// a known window its app lists off screen has the listed hold and its
    /// own wake-up; it takes no quick looks
    func testAKnownListedWindowTakesNoQuickLooks() {
        let access = StubAccessibility()
        access.stateAnswer = .present
        let (svc, cache, _) = makeService(accessibility: access)
        svc.now = { Date(timeIntervalSinceReferenceDate: 1000) }
        cache.knownWindowIDs = [10, 12]
        cache.windowOwners = [10: 8200, 12: 8200]
        access.unboundWindowIDs = [12]
        _ = compute(svc, snapshot: [makeWindow(id: 10, pid: 8200)], runningPIDs: [8200])
        XCTAssertNil(svc.secondsUntilARetryIsDue)
        XCTAssertNotNil(svc.secondsUntilAHoldEnds)
    }

    /// a held window of a stalled app is read when the app is asked again.
    /// the poll for that comes when its backoff ends, after the quick looks
    /// have run out too
    func testAHeldWindowOfAStalledAppWakesWhenTheBackoffEnds() {
        let access = StubAccessibility()
        let (svc, cache, _) = makeService(accessibility: access)
        var clock = Date(timeIntervalSinceReferenceDate: 1000)
        svc.now = { clock }
        cache.knownWindowIDs = [10]
        cache.windowOwners = [10: 8200]
        access.backoffWake = 6
        for _ in 0..<6 {
            _ = compute(svc, snapshot: [], runningPIDs: [8200], unreadable: [10])
            clock += 2
        }
        XCTAssertEqual(svc.heldWindowIDs, [10])
        XCTAssertEqual(svc.secondsUntilARetryIsDue, 6)
        access.backoffWake = nil
        XCTAssertNil(svc.secondsUntilARetryIsDue)
    }

    /// a look still due after a cycle means the cycle was guarded and
    /// checked nothing; the wake must not undercut the guard's half second
    func testAnOverdueLookDoesNotAskForATightPoll() {
        let access = StubAccessibility()
        let (svc, _, _) = makeService(accessibility: access)
        var clock = Date(timeIntervalSinceReferenceDate: 1000)
        svc.now = { clock }
        access.unboundWindowIDs = [50]
        _ = compute(svc, snapshot: [])
        clock += 5
        XCTAssertEqual(svc.secondsUntilARetryIsDue, WindowDiscoveryService.overdueRetry)
    }

    // MARK: - fixed-size auto-float re-check

    private func fixedSizeFixture(settable: @escaping () -> Bool?)
        -> (WindowDiscoveryService, WindowStateCache, WorkspaceManager, HyprWindow, () -> Void) {
        let (svc, cache, workspaces) = makeService(isWindowSizeSettable: { _ in settable() })
        var clock = Date(timeIntervalSinceReferenceDate: 1000)
        svc.now = { clock }
        let w = makeWindow(id: 2, pid: 100)
        _ = compute(svc, snapshot: [w], runningPIDs: [100])
        workspaces.assignWindow(2, toWorkspace: 1)
        return (svc, cache, workspaces, w, { clock += svc.secondsUntilARetryIsDue ?? 100 })
    }

    /// floated once at first sight, never asked again: a window its app made
    /// resizable a moment later stayed floating
    func testAWindowThatBecomesResizableGoesBackToTiling() {
        var settable: Bool? = false
        let (svc, cache, _, w, advance) = fixedSizeFixture { settable }
        XCTAssertTrue(cache.floatingWindowIDs.contains(2))
        XCTAssertEqual(svc.secondsUntilARetryIsDue!, 0.5, accuracy: 0.001)

        settable = true
        advance()
        let changes = compute(svc, snapshot: [w], runningPIDs: [100])
        XCTAssertEqual(changes.unfloated, [2])
        XCTAssertTrue(changes.needsRetile)
        XCTAssertFalse(cache.floatingWindowIDs.contains(2))
        XCTAssertFalse(w.isFloating)
        XCTAssertNil(svc.secondsUntilARetryIsDue)
    }

    func testAWindowThatStaysFixedStaysFloatingAfterThreeChecks() {
        var checks = 0
        let (svc, cache, _, w, advance) = fixedSizeFixture { checks += 1; return false }
        for _ in 0..<5 {
            advance()
            XCTAssertTrue(compute(svc, snapshot: [w], runningPIDs: [100]).unfloated.isEmpty)
        }
        XCTAssertEqual(checks, 1 + WindowDiscoveryService.fixedSizeRecheckDelays.count)
        XCTAssertTrue(cache.floatingWindowIDs.contains(2))
        XCTAssertNil(svc.secondsUntilARetryIsDue)
    }

    /// the user tiled it before the check: the check leaves it alone
    func testAWindowTheUserTiledIsNotRechecked() {
        var settable: Bool? = false
        let (svc, cache, _, w, advance) = fixedSizeFixture { settable }
        cache.setFloating(false, window: w)
        settable = true
        advance()
        XCTAssertTrue(compute(svc, snapshot: [w], runningPIDs: [100]).unfloated.isEmpty)
        XCTAssertNil(svc.secondsUntilARetryIsDue)
    }

    /// a scratchpad member floats for the scratchpad, whatever its size says
    func testAScratchpadMemberIsNotHandedToTiling() {
        var settable: Bool? = false
        let (svc, cache, workspaces, w, advance) = fixedSizeFixture { settable }
        workspaces.moveWindow(2, toWorkspace: ScratchpadID.main.workspace)
        settable = true
        advance()
        XCTAssertTrue(compute(svc, snapshot: [w], runningPIDs: [100]).unfloated.isEmpty)
        XCTAssertTrue(cache.floatingWindowIDs.contains(2))
    }

    func testACustomScratchpadMemberIsNotHandedToTiling() {
        var settable: Bool? = false
        let (svc, cache, workspaces, w, advance) = fixedSizeFixture { settable }
        workspaces.moveWindow(2, toWorkspace: ScratchpadID.firstCustom)
        settable = true
        advance()
        XCTAssertTrue(compute(svc, snapshot: [w], runningPIDs: [100]).unfloated.isEmpty)
        XCTAssertTrue(cache.floatingWindowIDs.contains(2))
    }

    /// an unreadable cycle keeps the check's turn
    func testAHeldWindowKeepsItsRecheck() {
        var settable: Bool? = false
        let (svc, cache, _, w, advance) = fixedSizeFixture { settable }
        settable = true
        advance()
        _ = compute(svc, snapshot: [], runningPIDs: [100], unreadable: [2])
        XCTAssertTrue(cache.floatingWindowIDs.contains(2))
        // no tight loop of polls while it is held
        XCTAssertGreaterThanOrEqual(svc.secondsUntilARetryIsDue!, 0.25)
        var unfloated: Set<CGWindowID> = []
        for _ in 0..<3 where unfloated.isEmpty {
            advance()
            unfloated = compute(svc, snapshot: [w], runningPIDs: [100]).unfloated
        }
        XCTAssertEqual(unfloated, [2])
    }

    // MARK: - needsRetile derivation

    func testNeedsRetileOnlyTrueForLifecycleChanges() {
        let (svc, _, _) = makeService()

        // empty: no retile needed
        XCTAssertFalse(compute(svc, snapshot: []).needsRetile)

        // new window: retile
        XCTAssertTrue(compute(svc, snapshot: [makeWindow(id: 1, pid: 1)]).needsRetile)
    }

    /// 'About BetterTouchTool' declares 1015x639 as min and max while AX
    /// calls its size settable. it was tiled, refused the slot, and its
    /// width became the app's min-size hint
    func testAWindowDeclaringOneFixedSizeFloatsOnAdmission() {
        let declared = DeclaredSizeLimits(min: CGSize(width: 1015, height: 639),
                                          max: CGSize(width: 1015, height: 639),
                                          preferred: CGSize(width: 1015, height: 639))
        let (svc, cache, _) = makeService(
            bundleIDForPID: { _ in "com.hegenberg.bettertouchtool-setapp" },
            isWindowSizeSettable: { _ in HyprWindow.isResizable(sizeSettable: true, declared: { declared }) })
        let w = makeWindow(id: 64832, pid: 44495)
        let changes = compute(svc, snapshot: [w])
        XCTAssertEqual(changes.newWindows.map(\.windowID), [64832])
        XCTAssertTrue(cache.floatingWindowIDs.contains(64832))
        XCTAssertTrue(w.isFloating)
    }

}

/// the walk's backoff for apps whose window list does not answer
final class StallBackoffTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 1000)

    func testAnUnknownAppIsAskedAndAFailureStartsTheBackoff() {
        var backoff = StallBackoff()
        XCTAssertFalse(backoff.isBackingOff(7, now: t0))
        XCTAssertFalse(backoff.isDue(7, now: t0))

        XCTAssertEqual(backoff.noteFailure(7, now: t0), 0.5)

        XCTAssertTrue(backoff.isBackingOff(7, now: t0.addingTimeInterval(0.4)))
        XCTAssertFalse(backoff.isDue(7, now: t0.addingTimeInterval(0.4)))
        XCTAssertTrue(backoff.isDue(7, now: t0.addingTimeInterval(0.5)), "one probe is due once it is up")
        XCTAssertFalse(backoff.isBackingOff(7, now: t0.addingTimeInterval(0.5)))
    }

    func testRepeatedFailuresDoubleUpToTheCap() {
        var backoff = StallBackoff()
        var now = t0
        var waits: [TimeInterval] = []
        for _ in 0..<6 {
            let wait = backoff.noteFailure(7, now: now)
            waits.append(wait)
            now = now.addingTimeInterval(wait)
        }
        XCTAssertEqual(waits, [0.5, 1, 2, 4, 8, 8])
    }

    func testAnAnswerEndsTheBackoffAndTheNextFailureStartsSmall() {
        var backoff = StallBackoff()
        _ = backoff.noteFailure(7, now: t0)
        _ = backoff.noteFailure(7, now: t0.addingTimeInterval(1))
        backoff.noteSuccess(7)
        XCTAssertFalse(backoff.isBackingOff(7, now: t0.addingTimeInterval(1)))
        XCTAssertTrue(backoff.stalledPIDs.isEmpty)
        XCTAssertEqual(backoff.noteFailure(7, now: t0.addingTimeInterval(2)), 0.5)
    }

    /// only a timeout backs off. an app that answers with any other error,
    /// one still launching, is asked again on the next walk
    func testOnlyATimeoutStartsTheBackoff() {
        var backoff = StallBackoff()
        for error in [AXError.failure, .apiDisabled, .notImplemented, .attributeUnsupported, .invalidUIElement] {
            XCTAssertNil(backoff.noteListReadFailure(7, error: error, now: t0), "\(error.rawValue)")
            XCTAssertFalse(backoff.isBackingOff(7, now: t0))
            XCTAssertFalse(backoff.isDue(7, now: t0))
        }
        XCTAssertTrue(backoff.stalledPIDs.isEmpty)

        XCTAssertEqual(backoff.noteListReadFailure(7, error: .cannotComplete, now: t0), 0.5)
        XCTAssertTrue(backoff.isBackingOff(7, now: t0.addingTimeInterval(0.4)))
    }

    func testAnAppThatQuitIsForgotten() {
        var backoff = StallBackoff()
        _ = backoff.noteFailure(7, now: t0)
        _ = backoff.noteFailure(8, now: t0)
        backoff.retain([8])
        XCTAssertEqual(backoff.stalledPIDs, [8])
    }
}

extension StallBackoffTests {
    /// codex 4: one due app is probed per walk, and it was the first in
    /// enumeration order. with walks ten seconds apart and an eight-second
    /// cap, an earlier app that always stalls was due on every walk and a
    /// later one that had recovered was never asked again
    func testARecoveredAppIsNotStarvedByOneThatAlwaysStalls() {
        var backoff = StallBackoff()
        var now = t0
        backoff.noteFailure(1, now: now)
        backoff.noteFailure(2, now: now)
        var asked: [pid_t] = []
        for _ in 0..<4 {
            now = now.addingTimeInterval(10)
            guard let probe = backoff.probeTarget(among: [1, 2], now: now) else { continue }
            backoff.noteProbe(probe, now: now)
            asked.append(probe)
            if probe == 1 {
                backoff.noteFailure(1, now: now)
            } else {
                backoff.noteSuccess(2)
            }
        }
        XCTAssertTrue(asked.contains(2), "asked: \(asked)")
        XCTAssertFalse(backoff.stalledPIDs.contains(2))
    }

    func testTheProbeGoesToTheAppAskedLongestAgo() {
        var backoff = StallBackoff()
        backoff.noteFailure(1, now: t0)
        backoff.noteFailure(2, now: t0)
        backoff.noteFailure(3, now: t0)
        let later = t0.addingTimeInterval(1)
        backoff.noteProbe(1, now: t0)
        backoff.noteProbe(2, now: t0.addingTimeInterval(0.5))
        XCTAssertEqual(backoff.probeTarget(among: [1, 2, 3], now: later), 3, "never asked goes first")
        backoff.noteProbe(3, now: later)
        XCTAssertEqual(backoff.probeTarget(among: [1, 2, 3], now: later), 1)
        XCTAssertNil(backoff.probeTarget(among: [4], now: later))
    }

    /// a reveal retry's read answered: the walk that retiles the held tile
    /// right after asks the app instead of skipping it as stalled
    func testAnAppThatAnsweredOutsideTheWalkIsNoLongerStalled() {
        let ax = AccessibilityManager()
        ax.now = { [t0] in t0 }
        ax.stallBackoff.noteFailure(7, now: t0)
        XCTAssertTrue(ax.isBackingOff(pid: 7))

        ax.noteWindowListAnswered(7)

        XCTAssertFalse(ax.isBackingOff(pid: 7))
        XCTAssertFalse(ax.stallBackoff.isDue(7, now: t0.addingTimeInterval(1)), "no probe pending either")
        XCTAssertTrue(ax.stallBackoff.stalledPIDs.isEmpty)
    }

    /// fable A: nothing polled when a backoff ended, so an app that
    /// stalled once waited for the next unrelated event or the reconcile
    func testTheWakeUpIsWhenTheNextBackoffEnds() {
        var backoff = StallBackoff()
        XCTAssertNil(backoff.secondsUntilNextProbe(now: t0))
        backoff.noteFailure(7, now: t0)
        XCTAssertEqual(backoff.secondsUntilNextProbe(now: t0)!, 0.5, accuracy: 0.001)
        XCTAssertEqual(backoff.secondsUntilNextProbe(now: t0.addingTimeInterval(0.3))!, 0.2, accuracy: 0.001)
        // due but not asked: another walk soon, not at once
        XCTAssertEqual(backoff.secondsUntilNextProbe(now: t0.addingTimeInterval(0.6))!, StallBackoff.dueRetry,
                       accuracy: 0.001)
        backoff.noteSuccess(7)
        XCTAssertNil(backoff.secondsUntilNextProbe(now: t0.addingTimeInterval(0.6)))
    }
}

/// a stalled app the window server shows with a new window is asked at
/// once. find my's window sat on screen 300 ms while it backed off and
/// word took the walk's one probe (perf audit 2026-11-30, item 4)
extension StallBackoffTests {
    func testAStalledAppWithANewWindowIsAskedBeforeItsBackoffEnds() {
        var backoff = StallBackoff()
        backoff.noteFailure(7, now: t0)
        backoff.noteFailure(7, now: t0.addingTimeInterval(0.5))
        let soon = t0.addingTimeInterval(0.8)
        XCTAssertTrue(backoff.isBackingOff(7, now: soon))
        XCTAssertEqual(backoff.probeTargets(among: [7], now: soon), [])

        XCTAssertEqual(backoff.noteUnknownWindows([65444], of: 7, now: soon), [65444])

        XCTAssertEqual(backoff.probeTargets(among: [7], now: soon), [7])
        XCTAssertEqual(backoff.secondsUntilNextProbe(now: soon)!, StallBackoff.newWindowRetry, accuracy: 0.001)
        backoff.noteProbe(7, now: soon)
        backoff.noteSuccess(7)
        XCTAssertTrue(backoff.stalledPIDs.isEmpty)
        XCTAssertEqual(backoff.probeTargets(among: [7], now: soon), [])
    }

    /// the find my case: word, never probed, used to win the one probe
    func testAnAppWithANewWindowWinsOverOneWithNothingNew() {
        var backoff = StallBackoff()
        let findMy: pid_t = 58500, word: pid_t = 900
        backoff.noteFailure(findMy, now: t0)
        backoff.noteProbe(findMy, now: t0.addingTimeInterval(0.5))
        backoff.noteFailure(findMy, now: t0.addingTimeInterval(0.5))
        backoff.noteFailure(word, now: t0.addingTimeInterval(1.0))
        let bothDue = t0.addingTimeInterval(2)
        XCTAssertEqual(backoff.probeTarget(among: [findMy, word], now: bothDue), word, "the old rule")

        _ = backoff.noteUnknownWindows([65444], of: findMy, now: t0.addingTimeInterval(1.9))

        XCTAssertEqual(backoff.probeTargets(among: [findMy, word], now: bothDue), [findMy])
    }

    func testAnAppThatAnswersIsNotOwedAnAsk() {
        var backoff = StallBackoff()
        XCTAssertEqual(backoff.noteUnknownWindows([1], of: 7, now: t0), [], "not stalled")
        XCTAssertEqual(backoff.probeTargets(among: [7], now: t0), [])
    }

    /// a napping app behind a window it already showed keeps its backoff
    func testTheSameWindowEarnsOneEarlyAsk() {
        var backoff = StallBackoff()
        backoff.noteFailure(7, now: t0)
        let early = t0.addingTimeInterval(0.1)
        _ = backoff.noteUnknownWindows([1], of: 7, now: early)
        backoff.noteProbe(7, now: early)
        backoff.noteFailure(7, now: early)

        let later = t0.addingTimeInterval(0.2)
        XCTAssertEqual(backoff.noteUnknownWindows([1], of: 7, now: later), [])
        XCTAssertEqual(backoff.probeTargets(among: [7], now: later), [], "nothing new on screen")
        XCTAssertEqual(backoff.noteUnknownWindows([1, 2], of: 7, now: later), [2])
        XCTAssertEqual(backoff.probeTargets(among: [7], now: later), [7], "a second new window")
    }

    /// an early ask that fails does not push the backoff out
    func testAFailedEarlyAskKeepsTheBackoffItCutShort() {
        var backoff = StallBackoff()
        backoff.noteFailure(7, now: t0)
        backoff.noteFailure(7, now: t0.addingTimeInterval(0.5))
        let early = t0.addingTimeInterval(0.8)
        _ = backoff.noteUnknownWindows([1], of: 7, now: early)
        backoff.noteProbe(7, now: early)

        XCTAssertEqual(backoff.noteListReadFailure(7, error: .cannotComplete, now: early)!, 0.7, accuracy: 0.001)

        XCTAssertTrue(backoff.isBackingOff(7, now: t0.addingTimeInterval(1.4)))
        let due = t0.addingTimeInterval(1.5)
        XCTAssertTrue(backoff.isDue(7, now: due))
        XCTAssertEqual(backoff.probeTargets(among: [7], now: due), [7])
        backoff.noteProbe(7, now: due)
        XCTAssertEqual(backoff.noteFailure(7, now: due), 2, "a due probe's failure doubles as before")
    }

    /// once due, an app whose new window is still unknown keeps first place
    /// after its early ask failed
    func testAFailedEarlyAskStillGoesFirstWhenDue() {
        var backoff = StallBackoff()
        backoff.noteFailure(1, now: t0)
        backoff.noteFailure(2, now: t0)
        let early = t0.addingTimeInterval(0.1)
        _ = backoff.noteUnknownWindows([10], of: 1, now: early)
        backoff.noteProbe(1, now: early)
        backoff.noteFailure(1, now: early)
        let due = t0.addingTimeInterval(0.6)
        XCTAssertEqual(backoff.probeTargets(among: [1, 2], now: due), [1])
    }

    /// each probe costs at most one 0.25 s timeout; two fit the budget
    func testAtMostTwoNewWindowAppsAreAskedPerWalk() {
        var backoff = StallBackoff()
        for pid: pid_t in [1, 2, 3] { backoff.noteFailure(pid, now: t0) }
        _ = backoff.noteUnknownWindows([30], of: 3, now: t0.addingTimeInterval(0.1))
        _ = backoff.noteUnknownWindows([10], of: 1, now: t0.addingTimeInterval(0.2))
        _ = backoff.noteUnknownWindows([20], of: 2, now: t0.addingTimeInterval(0.3))
        let walk = t0.addingTimeInterval(0.35)
        let first = backoff.probeTargets(among: [1, 2, 3], now: walk)
        XCTAssertEqual(first, [3, 1], "oldest first")
        XCTAssertEqual(StallBackoff.maxNewWindowProbes, 2)
        for pid in first { backoff.noteProbe(pid, now: walk); backoff.noteFailure(pid, now: walk) }
        XCTAssertEqual(backoff.probeTargets(among: [1, 2, 3], now: walk), [2])
    }

    func testAQuitAppIsOwedNothing() {
        var backoff = StallBackoff()
        backoff.noteFailure(7, now: t0)
        _ = backoff.noteUnknownWindows([1], of: 7, now: t0)
        backoff.retain([])
        XCTAssertEqual(backoff.probeTargets(among: [7], now: t0), [])
        XCTAssertNil(backoff.secondsUntilNextProbe(now: t0))
    }

    func testTheManagerOnlyNotesStalledApps() {
        let ax = AccessibilityManager()
        ax.now = { [t0] in t0 }
        XCTAssertEqual(ax.noteUnknownWindows([1], of: 7), [])
        ax.stallBackoff.noteFailure(7, now: t0)
        XCTAssertTrue(ax.isStalled(pid: 7))
        XCTAssertEqual(ax.noteUnknownWindows([1], of: 7), [1])
        XCTAssertTrue(ax.isBackingOff(pid: 7), "other single-app reads still skip it")
    }
}

/// the discovery walk's whole-walk time budget
final class WalkPacingTests: XCTestCase {
    func testPastTheBudgetOnlyAppsKnownToBeFastAreAsked() {
        var pacing = WalkPacing()
        pacing.noteCost(1, 0.02)
        pacing.noteCost(2, 0.3)
        XCTAssertFalse(pacing.shouldSkip(2, elapsed: 0.2), "within the budget every app is asked")
        XCTAssertFalse(pacing.shouldSkip(1, elapsed: 0.6))
        XCTAssertTrue(pacing.shouldSkip(2, elapsed: 0.6))
        XCTAssertTrue(pacing.shouldSkip(3, elapsed: 0.6), "an app not read yet might be slow")
    }

    /// codex 10: ten apps timing out for the first time cost a walk two
    /// and a half seconds on the main thread
    func testFirstTimeStallsCannotStretchAWalk() {
        var pacing = WalkPacing()
        let pids: [pid_t] = Array(1...10)
        var elapsed: TimeInterval = 0
        var asked: [pid_t] = []
        for pid in pacing.order(pids) where !pacing.shouldSkip(pid, elapsed: elapsed) {
            elapsed += 0.25
            pacing.noteCost(pid, 0.25)
            asked.append(pid)
        }
        let skipped = pids.filter { !asked.contains($0) }
        pacing.finishWalk(skipped: skipped, running: Set(pids))
        XCTAssertLessThanOrEqual(elapsed, WalkPacing.budget + 0.25)
        XCTAssertEqual(asked, [1, 2])
        XCTAssertEqual(pacing.secondsUntilRetry, WalkPacing.skippedRetry)
        // the skipped apps are asked first next walk, so none waits forever
        XCTAssertEqual(Array(pacing.order(pids).prefix(2)), [3, 4])
    }

    func testAWalkWithinBudgetSchedulesNothing() {
        var pacing = WalkPacing()
        pacing.finishWalk(skipped: [3], running: [1, 3])
        pacing.finishWalk(skipped: [], running: [1, 3])
        XCTAssertNil(pacing.secondsUntilRetry)
        XCTAssertEqual(pacing.order([1, 3]), [1, 3])
    }

    func testAnAppThatQuitIsForgotten() {
        var pacing = WalkPacing()
        pacing.noteCost(1, 0.02)
        pacing.noteCost(2, 0.02)
        pacing.finishWalk(skipped: [], running: [2])
        XCTAssertEqual(Set(pacing.cost.keys), [2])
    }
}

/// how one app's AX windows pair with its CG windows
final class AXWindowMatcherTests: XCTestCase {
    private func element(_ frame: CGRect, spi: CGWindowID?) -> AXWindowMatcher.Element {
        .init(frame: frame, spiID: spi)
    }
    private func candidate(_ id: CGWindowID, _ bounds: CGRect) -> AXWindowMatcher.Candidate {
        .init(windowID: id, bounds: bounds)
    }
    private let left = CGRect(x: 0, y: 0, width: 800, height: 600)
    private let right = CGRect(x: 800, y: 0, width: 800, height: 600)

    func testAnOnScreenSPIIDBinds() {
        let result = AXWindowMatcher.match([element(left, spi: 100)], candidates: [candidate(100, left)],
                                           used: [], isRealWindow: { _ in true })
        XCTAssertEqual(result.bound, [.init(index: 0, windowID: 100, fallbackDistance: nil)])
        XCTAssertTrue(result.unbound.isEmpty)
    }

    /// codex 2 / B6: window A is off screen and named correctly by the SPI;
    /// B is on screen but not in this AX list yet. A's element took B's id,
    /// so B's frame writes went to A
    func testAnOffScreenSPIIDIsNeverReboundToAnotherWindow() {
        let result = AXWindowMatcher.match([element(left, spi: 100)], candidates: [candidate(200, left)],
                                           used: [], isRealWindow: { $0 == 100 })
        XCTAssertTrue(result.bound.isEmpty)
        XCTAssertEqual(result.unbound.map(\.reason), [.offScreen(100)])
    }

    func testATakenSPIIDStaysUnbound() {
        let result = AXWindowMatcher.match([element(left, spi: 100), element(right, spi: 100)],
                                           candidates: [candidate(100, left), candidate(200, right)],
                                           used: [], isRealWindow: { _ in true })
        XCTAssertEqual(result.bound.map(\.windowID), [100])
        XCTAssertEqual(result.unbound.map(\.reason), [.taken(100)])
    }

    func testAFailedSPIFallsBackToANearWindow() {
        let near = left.offsetBy(dx: 3, dy: 1)
        let result = AXWindowMatcher.match([element(near, spi: nil)], candidates: [candidate(100, left)],
                                           used: [], isRealWindow: { _ in true })
        XCTAssertEqual(result.bound, [.init(index: 0, windowID: 100, fallbackDistance: 4)])
    }

    func testAnSPIIDTheWindowServerDoesNotKnowFallsBack() {
        let result = AXWindowMatcher.match([element(left, spi: 999)], candidates: [candidate(100, left)],
                                           used: [], isRealWindow: { _ in false })
        XCTAssertEqual(result.bound.map(\.windowID), [100])
    }

    /// the fallback had no distance limit: any unused id would do
    func testTheFallbackRefusesAFarWindow() {
        let result = AXWindowMatcher.match([element(left, spi: nil)], candidates: [candidate(200, right)],
                                           used: [], isRealWindow: { _ in true })
        XCTAssertTrue(result.bound.isEmpty)
        XCTAssertEqual(result.unbound.map(\.reason), [.tooFar(nearest: 200, distance: 800)])
    }

    func testTheFallbackNeverHandsOutAUsedID() {
        let result = AXWindowMatcher.match([element(left, spi: nil)], candidates: [candidate(100, left)],
                                           used: [100], isRealWindow: { _ in true })
        XCTAssertEqual(result.unbound.map(\.reason), [.noCandidate])
    }

    /// closest pairs first, so the order the app lists windows in can't
    /// hand the nearer element's window to the farther one
    func testTheFallbackPairsTheClosestFirst() {
        let a = left.offsetBy(dx: 30, dy: 0)
        let b = left.offsetBy(dx: 2, dy: 0)
        let c2 = left.offsetBy(dx: 60, dy: 0)
        let result = AXWindowMatcher.match([element(a, spi: nil), element(b, spi: nil)],
                                           candidates: [candidate(1, left), candidate(2, c2)],
                                           used: [], isRealWindow: { _ in true })
        XCTAssertEqual(result.bound, [.init(index: 0, windowID: 2, fallbackDistance: 30),
                                      .init(index: 1, windowID: 1, fallbackDistance: 2)])
    }
}

private final class DiscoveryDriftScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 0, y: 0, width: 1600, height: 1000) }
    override var visibleFrame: NSRect { frame }
}

private final class DiscoveryRightDriftScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 1600, y: 0, width: 1600, height: 1000) }
    override var visibleFrame: NSRect { frame }
}

private final class DiscoveryFramedWindow: HyprWindow {
    let storedFrame: CGRect
    init(id: CGWindowID, frame: CGRect) {
        storedFrame = frame
        super.init(element: AXUIElementCreateApplication(8500), windowID: id, ownerPID: 8500)
    }
    override func readPosition() -> (AXError, CGPoint?) { (.success, storedFrame.origin) }
    override func readSize() -> (AXError, CGSize?) { (.success, storedFrame.size) }
}

private final class MassGoneScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 0, y: 0, width: 2400, height: 1400) }
    override var visibleFrame: NSRect { frame }
    override var localizedName: String { "mass-gone-test" }
}
