import XCTest
@testable import HyprMac

final class ActionPolicyTests: XCTestCase {
    private func decide(_ action: Action, transition: Bool = false, scratchpad: Bool = false)
        -> ActionPolicy.Decision {
        ActionPolicy.decide(action, displayTransitionPending: transition, scratchpadVisible: scratchpad)
    }

    func testOverviewPassesEveryGateAndKeepsRecovery() {
        let decision = decide(.showWorkspaceOverview, transition: true, scratchpad: true)
        XCTAssertEqual(decision.outcome, .toggleOverview)
        XCTAssertFalse(decision.cancelsRecovery)
    }

    func testDroppedPressStillCancelsARecovery() {
        let decision = decide(.moveToWorkspace(2), transition: true)
        XCTAssertEqual(decision.outcome, .dropMidDisplayTransition)
        XCTAssertTrue(decision.cancelsRecovery)
    }

    func testTransitionDropComesBeforeTheScratchpad() {
        XCTAssertEqual(decide(.switchWorkspace(2), transition: true, scratchpad: true).outcome,
                       .dropMidDisplayTransition)
    }

    func testTransitionLeavesOtherActionsAlone() {
        XCTAssertEqual(decide(.focusDirection(.left), transition: true).outcome, .dispatch)
        XCTAssertEqual(decide(.toggleFloating, transition: true, scratchpad: true).outcome,
                       .scratchpad(.toggleMember))
    }

    func testScratchpadRouteOnlyAppliesWhileTheLayerIsUp() {
        XCTAssertEqual(decide(.toggleFloating).outcome, .dispatch)
    }

    func testScratchpadRouteTable() {
        let table: [(Action, ScratchpadActionRoute?)] = [
            (.moveToWorkspace(2), .ejectThenDispatch),
            (.moveToWorkspaceAndFollow(2), .ejectThenDispatch),
            (.moveWindowToMonitor(.left), .ejectThenDispatch),
            (.switchWorkspace(2), .hideThenDispatch),
            (.cycleWorkspace(1), .hideThenDispatch),
            (.moveToNextEmptyWorkspace, .refuse),
            (.toggleMaximize, .refuse),
            (.toggleFloating, .toggleMember),
            (.focusFloating, .cycleSummoned),
            (.launchApp(bundleID: "com.example.app"), .focusMemberElseDispatch(bundleID: "com.example.app")),
            (.focusDirection(.up), nil),
            (.swapDirection(.up), nil),
            (.resizeDirection(.up), nil),
            (.toggleSplit, nil),
            (.toggleScratchpad, nil),
            (.moveToScratchpad, nil),
            (.closeWindow, nil),
            (.retileAll, nil),
            (.saveLayout, nil),
            (.restoreLayout, nil),
            (.toggleTiling, nil),
            (.focusMenuBar, nil),
            (.showKeybinds, nil),
            (.runCommand(label: "", command: "ls"), nil),
        ]
        for (action, route) in table {
            XCTAssertEqual(ScratchpadActionRoute.route(for: action), route, "\(action)")
        }
    }

    func testLaunchAppDispatchesWithoutTheLayer() {
        XCTAssertEqual(decide(.launchApp(bundleID: "com.example.app")).outcome, .dispatch)
    }
}

final class DisplaySettleTests: XCTestCase {
    func testSpuriousOnlyWhenSettledAndUnchanged() {
        XCTAssertTrue(DisplaySettle.isSpuriousNotification(
            transitionPending: false, fingerprint: "a", lastSettledFingerprint: "a"))
        XCTAssertFalse(DisplaySettle.isSpuriousNotification(
            transitionPending: false, fingerprint: "b", lastSettledFingerprint: "a"))
        XCTAssertFalse(DisplaySettle.isSpuriousNotification(
            transitionPending: true, fingerprint: "a", lastSettledFingerprint: "a"))
    }

    // reading it refreshes DisplayManager, so when it runs matters
    func testPendingTransitionDoesNotReadTheFingerprint() {
        var reads = 0
        func fingerprint() -> String { reads += 1; return "a" }
        _ = DisplaySettle.isSpuriousNotification(
            transitionPending: true, fingerprint: fingerprint(), lastSettledFingerprint: "a")
        XCTAssertEqual(reads, 0)
        _ = DisplaySettle.isSpuriousNotification(
            transitionPending: false, fingerprint: fingerprint(), lastSettledFingerprint: "a")
        XCTAssertEqual(reads, 1)
    }

    func testOnlyTheFirstNotificationSavesTheDepartingLayout() {
        XCTAssertTrue(DisplaySettle.savesDepartingLayout(transitionPending: false, settledKey: "A"))
        XCTAssertFalse(DisplaySettle.savesDepartingLayout(transitionPending: true, settledKey: "A"))
        XCTAssertFalse(DisplaySettle.savesDepartingLayout(transitionPending: false, settledKey: ""))
    }

    func testRecentWakeUsesTheLongerWindow() {
        XCTAssertTrue(DisplaySettle.isRecentWake(sinceInterruption: 19.9))
        XCTAssertFalse(DisplaySettle.isRecentWake(sinceInterruption: 20))
        XCTAssertEqual(DisplaySettle.stabilityWindow(recentWake: true), 5)
        XCTAssertEqual(DisplaySettle.stabilityWindow(recentWake: false), 2)
    }

    func testResettlesOnlyAfterTheSpanEndsWithATransitionPending() {
        XCTAssertTrue(DisplaySettle.resettlesAfterInterruption(transitionPending: true, sessionInterrupted: false))
        XCTAssertFalse(DisplaySettle.resettlesAfterInterruption(transitionPending: true, sessionInterrupted: true))
        XCTAssertFalse(DisplaySettle.resettlesAfterInterruption(transitionPending: false, sessionInterrupted: false))
    }

    private func decision(generationAtSchedule: Int = 1, currentGeneration: Int = 1,
                          interrupted: Bool = false, atSchedule: String = "new",
                          last: String = "old", current: String = "new",
                          reads: UnsafeMutablePointer<Int>? = nil) -> DisplaySettle.TimerDecision {
        DisplaySettle.timerDecision(
            generationAtSchedule: generationAtSchedule, currentGeneration: currentGeneration,
            sessionInterrupted: interrupted, fingerprintAtSchedule: atSchedule,
            lastSettledFingerprint: last,
            currentFingerprint: { reads?.pointee += 1; return current })
    }

    func testTimerDecisions() {
        XCTAssertEqual(decision(), .reconcile(fingerprint: "new"))
        XCTAssertEqual(decision(currentGeneration: 2), .superseded)
        XCTAssertEqual(decision(interrupted: true), .deferredByInterruption)
        XCTAssertEqual(decision(current: "newer"), .stillChanging)
        XCTAssertEqual(decision(last: "new"), .backAsItWas)
    }

    func testTimerChecksRunInOrder() {
        // superseded beats everything, and an interruption beats a changed desk
        XCTAssertEqual(decision(currentGeneration: 2, interrupted: true, current: "newer"), .superseded)
        XCTAssertEqual(decision(interrupted: true, current: "newer"), .deferredByInterruption)
        // still changing beats back-as-it-was
        XCTAssertEqual(decision(atSchedule: "x", last: "new"), .stillChanging)
    }

    // reading it can end an interruption past its cap
    func testASupersededTimerDoesNotReadTheInterruption() {
        var reads = 0
        func interrupted() -> Bool { reads += 1; return false }
        _ = DisplaySettle.timerDecision(
            generationAtSchedule: 1, currentGeneration: 2, sessionInterrupted: interrupted(),
            fingerprintAtSchedule: "a", lastSettledFingerprint: "a", currentFingerprint: { "a" })
        XCTAssertEqual(reads, 0)
        _ = DisplaySettle.resettlesAfterInterruption(transitionPending: false,
                                                     sessionInterrupted: interrupted())
        XCTAssertEqual(reads, 0)
    }

    func testTimerOnlyReadsTheFingerprintPastTheFirstTwoChecks() {
        var reads = 0
        _ = decision(currentGeneration: 2, reads: &reads)
        _ = decision(interrupted: true, reads: &reads)
        XCTAssertEqual(reads, 0)
        _ = decision(reads: &reads)
        XCTAssertEqual(reads, 1)
    }
}

final class FocusResolutionTests: XCTestCase {
    private let a = makeWindow(id: 1)
    private let b = makeWindow(id: 2)
    private let c = makeWindow(id: 3)
    private let d = makeWindow(id: 4)

    private func resolve(border: CGWindowID? = nil, last: CGWindowID = 0,
                         selectable: Set<CGWindowID> = [], cached: Set<CGWindowID> = [1, 2],
                         ax: HyprWindow? = nil, member: HyprWindow? = nil,
                         axReads: UnsafeMutablePointer<Int>? = nil) -> FocusResolution.Resolved? {
        let windows = [a, b, c, d]
        return FocusResolution.resolve(
            borderID: border, lastFocusedID: last,
            isSelectable: { selectable.contains($0) },
            cachedWindow: { id in cached.contains(id) ? windows.first { $0.windowID == id } : nil },
            axFocused: { axReads?.pointee += 1; return ax },
            scratchpadMember: { member })
    }

    func testOrderIsBorderLastAccessibilityMember() {
        XCTAssertEqual(resolve(border: 1, last: 2, selectable: [1, 2, 3], ax: c, member: d)?.source, .border)
        XCTAssertEqual(resolve(border: 1, last: 2, selectable: [2, 3], ax: c, member: d)?.source, .lastFocused)
        XCTAssertEqual(resolve(border: 1, last: 2, selectable: [3], ax: c, member: d)?.source, .accessibility)
        XCTAssertEqual(resolve(border: 1, last: 2, selectable: [], ax: c, member: d)?.source, .scratchpadMember)
        XCTAssertNil(resolve(border: 1, last: 2, selectable: [], ax: c))
    }

    func testSelectableButUncachedFallsThrough() {
        XCTAssertEqual(resolve(border: 1, last: 2, selectable: [1, 2], cached: [2])?.window.windowID, 2)
    }

    func testLastFocusedZeroIsNotACandidate() {
        XCTAssertNil(resolve(last: 0, selectable: [0], cached: [0]))
    }

    func testAccessibilityIsNotReadWhenACachedCandidateWins() {
        var reads = 0
        _ = resolve(border: 1, selectable: [1], axReads: &reads)
        XCTAssertEqual(reads, 0)
        _ = resolve(selectable: [], axReads: &reads)
        XCTAssertEqual(reads, 1)
    }

    private func selectable(_ id: CGWindowID, scratchpad: Bool = false, summoned: Set<CGWindowID> = [],
                            workspace: Set<CGWindowID> = [], floating: Set<CGWindowID> = [],
                            visible: Set<CGWindowID> = []) -> Bool {
        FocusResolution.isSelectable(id, scratchpadVisible: scratchpad,
                                     isSummoned: { summoned.contains($0) },
                                     workspaceWindows: workspace, floatingWindowIDs: floating,
                                     isWindowVisible: { visible.contains($0) })
    }

    func testScratchpadUpOnlyMembersAreSelectable() {
        XCTAssertTrue(selectable(1, scratchpad: true, summoned: [1]))
        XCTAssertFalse(selectable(1, scratchpad: true, workspace: [1], floating: [1], visible: [1]))
    }

    func testWorkspaceWindowsAndVisibleFloatersAreSelectable() {
        XCTAssertTrue(selectable(1, workspace: [1]))
        XCTAssertTrue(selectable(1, floating: [1], visible: [1]))
        XCTAssertFalse(selectable(1, floating: [1]))
        XCTAssertFalse(selectable(1, visible: [1]))
    }
}

final class DockAffordanceTests: XCTestCase {
    private func decide(_ app: [Int], visible: Set<Int> = [1], scratchpadVisible: Bool = false) -> DockAffordance {
        DockAffordance.decide(appWorkspaces: app, visibleWorkspaces: visible,
                              visibleScratchpad: scratchpadVisible ? .main : nil)
    }

    func testAVisibleWindowDoesNothing() {
        XCTAssertEqual(decide([1, 3]), .none)
    }

    func testAMemberOfTheVisibleLayerDoesNothing() {
        XCTAssertEqual(decide([0, 3], scratchpadVisible: true), .none)
    }

    func testAnAppInTheHiddenScratchpadSummonsTheLayer() {
        XCTAssertEqual(decide([0]), .showScratchpad(.main))
        XCTAssertEqual(decide([0, 3]), .showScratchpad(.main))
    }

    // a custom scratchpad is shown, never switched to as a workspace
    func testAnAppInAHiddenCustomScratchpadSummonsThatLayer() {
        let custom = ScratchpadID(workspace: 101)!
        XCTAssertEqual(decide([101]), .showScratchpad(custom))
        XCTAssertEqual(decide([101, 3]), .showScratchpad(custom))
        XCTAssertEqual(decide([102, 0]), .showScratchpad(.main), "the lowest hidden one")
        XCTAssertEqual(DockAffordance.decide(appWorkspaces: [101, 3], visibleWorkspaces: [1],
                                             visibleScratchpad: custom), .none)
        XCTAssertEqual(DockAffordance.decide(appWorkspaces: [0, 3], visibleWorkspaces: [1],
                                             visibleScratchpad: custom), .showScratchpad(.main))
    }

    func testAHiddenAppSwitchesToItsLowestWorkspace() {
        XCTAssertEqual(decide([5, 3]), .switchWorkspace(3))
    }

    func testAnAppWithNoTrackedWindowsDoesNothing() {
        XCTAssertEqual(decide([]), .none)
    }

    // issue #123: the key window's workspace, not the app's lowest
    func testTheKeyWindowsWorkspaceWinsOverTheLowest() {
        XCTAssertEqual(DockAffordance.decide(appWorkspaces: [3, 5], keyWorkspace: 5,
                                             visibleWorkspaces: [1], visibleScratchpad: nil),
                       .switchWorkspace(5))
        XCTAssertEqual(DockAffordance.decide(appWorkspaces: [0, 5], keyWorkspace: 5,
                                             visibleWorkspaces: [1], visibleScratchpad: nil),
                       .switchWorkspace(5), "over a hidden scratchpad too")
        XCTAssertEqual(DockAffordance.decide(appWorkspaces: [101, 3], keyWorkspace: 101,
                                             visibleWorkspaces: [1], visibleScratchpad: nil),
                       .showScratchpad(ScratchpadID(workspace: 101)!))
    }

    // #146: back from another desktop, the activation runs before the poll
    // that takes the app's windows out of hiding
    func testAKeyWindowOnScreenThatIsStillMarkedHiddenSwitchesNothing() {
        XCTAssertEqual(DockAffordance.decide(appWorkspaces: [5], keyIsShown: true,
                                             visibleWorkspaces: [4], visibleScratchpad: nil), .none)
        XCTAssertEqual(DockAffordance.decide(appWorkspaces: [5], keyIsShown: false,
                                             visibleWorkspaces: [4], visibleScratchpad: nil), .switchWorkspace(5))
    }

    func testAKeyWindowItDoesNotTrackLeavesTheUsualPick() {
        XCTAssertEqual(DockAffordance.decide(appWorkspaces: [3, 5], keyWorkspace: 7,
                                             visibleWorkspaces: [1], visibleScratchpad: nil),
                       .switchWorkspace(3))
        XCTAssertEqual(DockAffordance.decide(appWorkspaces: [3, 5], keyWorkspace: nil,
                                             visibleWorkspaces: [1], visibleScratchpad: nil),
                       .switchWorkspace(3))
    }

    func testAnAppShowingAWindowStillSwitchesNothing() {
        XCTAssertEqual(DockAffordance.decide(appWorkspaces: [1, 5], keyWorkspace: 5,
                                             visibleWorkspaces: [1], visibleScratchpad: nil), .none)
    }

    // issue #73: the minimized window's return, not the activation, decides
    private func returnTarget(_ returned: [Int], app: [Int], visible: Set<Int> = [1],
                              scratchpadVisible: Bool = false) -> Int? {
        DockAffordance.returnTarget(returnedWorkspaces: returned, appWorkspaces: app,
                                    visibleWorkspaces: visible,
                                    visibleScratchpad: scratchpadVisible ? .main : nil)
    }

    func testAReturnIntoACustomScratchpadIsLeftToIt() {
        XCTAssertNil(returnTarget([101], app: [101]))
        XCTAssertEqual(returnTarget([101, 9], app: [101, 9]), 9)
    }

    func testAMinimizedWindowReturningOnAHiddenWorkspaceGoesThere() {
        XCTAssertEqual(returnTarget([9], app: [9]), 9)
    }

    func testAReturnWhileTheAppShowsAWindowStaysParked() {
        XCTAssertNil(returnTarget([9], app: [1, 9]))
        XCTAssertNil(returnTarget([9], app: [0, 9], scratchpadVisible: true))
    }

    func testAReturnOnAVisibleWorkspaceNeedsNoSwitch() {
        XCTAssertNil(returnTarget([1], app: [1]))
    }

    func testAReturnGoesToItsOwnWorkspaceNotTheAppsLowest() {
        XCTAssertEqual(returnTarget([9], app: [3, 9]), 9)
        XCTAssertEqual(returnTarget([9, 5], app: [5, 9]), 5)
    }

    func testAScratchpadReturnIsLeftToTheLayer() {
        XCTAssertNil(returnTarget([0], app: [0]))
    }
}

// issue #123: Cmd-Tab or a Dock click lands HyprMac's focus on the window
// macOS made key, never on a tile HyprMac would pick on its own
final class UserActivationFocusTests: XCTestCase {
    func testASwitchLandsOnTheKeyWindow() {
        let app: [CGWindowID: Int] = [10: 5, 11: 5, 12: 3]
        XCTAssertEqual(UserActivationFocus.switchPick(workspace: 5, keyWindowID: 11, appWindows: app), 11)
    }

    func testAKeyWindowElsewhereFallsBackToTheAppsWindowThere() {
        let app: [CGWindowID: Int] = [10: 5, 11: 5, 12: 3]
        XCTAssertEqual(UserActivationFocus.switchPick(workspace: 5, keyWindowID: 12, appWindows: app), 10)
        XCTAssertEqual(UserActivationFocus.switchPick(workspace: 5, keyWindowID: nil, appWindows: app), 10)
        XCTAssertNil(UserActivationFocus.switchPick(workspace: 7, keyWindowID: 12, appWindows: app))
    }

    private func adopt(key: CGWindowID?, app: Set<CGWindowID> = [20, 21], focused: CGWindowID = 30,
                       border: CGWindowID? = 30, onScreen: Set<CGWindowID> = [20, 21, 30]) -> CGWindowID? {
        UserActivationFocus.adopt(keyWindowID: key, appWindowIDs: app, focusedID: focused,
                                  borderID: border, isOnScreen: { onScreen.contains($0) })
    }

    func testTheKeyWindowOnScreenTakesFocus() {
        XCTAssertEqual(adopt(key: 21), 21)
    }

    func testABorderLeftBehindIsMovedEvenWhenFocusAgrees() {
        XCTAssertEqual(adopt(key: 21, focused: 21, border: 30), 21)
        XCTAssertEqual(adopt(key: 21, focused: 21, border: nil), 21)
    }

    func testFocusAlreadyThereIsLeftAlone() {
        XCTAssertNil(adopt(key: 21, focused: 21, border: 21))
    }

    func testAKeyWindowOffScreenOrUntrackedIsNotAdopted() {
        XCTAssertNil(adopt(key: 21, onScreen: [20, 30]))
        XCTAssertNil(adopt(key: 99))
        XCTAssertNil(adopt(key: nil))
    }

    // issue #126: the app's key window when the activation's switch focuses
    private func switchKey(key: CGWindowID?, pick: CGWindowID = 10, best: CGWindowID = 10,
                           workspaces: [CGWindowID: Int] = [10: 4, 11: 4, 12: 6],
                           visible: Set<Int> = [4],
                           onScreen: Set<CGWindowID> = [10, 11, 12, 40]) -> UserActivationFocus.SwitchKey {
        UserActivationFocus.switchKey(pick: pick, best: best, keyWindowID: key,
                                      workspaceOf: { workspaces[$0] },
                                      isWorkspaceVisible: { visible.contains($0) },
                                      isOnScreen: { onScreen.contains($0) })
    }

    func testAPopUpNotAdmittedYetKeepsTheKeyboard() {
        XCTAssertEqual(switchKey(key: 40), .keep(40))
    }

    func testAnotherShownWindowOfTheAppKeepsTheKeyboard() {
        XCTAssertEqual(switchKey(key: 11), .keep(11))
    }

    func testAPickMacOSMadeKeyIsNotRefocused() {
        XCTAssertEqual(switchKey(key: 10), .pickAlreadyKey)
        XCTAssertEqual(switchKey(key: 41, best: 41), .pickAlreadyKey)
    }

    func testNoKeyWindowFocusesThePick() {
        XCTAssertEqual(switchKey(key: nil), .focusPick)
    }

    func testThePickKeyUnderItsModalDialogFocusesTheDialog() {
        XCTAssertEqual(switchKey(key: 10, best: 41), .focusPick)
    }

    func testAWindowParkedOnAHiddenWorkspaceNeverWins() {
        XCTAssertEqual(switchKey(key: 12), .focusPick)
    }

    func testAnAdmittedKeyWindowOffScreenIsNotKept() {
        XCTAssertEqual(switchKey(key: 11, onScreen: [10]), .focusPick)
    }

    // the app made a new window key before the window list showed it
    // (dual126 new window, 11 ms after makeKeyAndOrderFront on the hub)
    func testANewKeyWindowNotListedYetKeepsTheKeyboard() {
        XCTAssertEqual(switchKey(key: 40, onScreen: [10, 11]), .keep(40))
    }

    // issue #126 follow-up: the cursor goes where the switch's focus lands
    private func warp(_ decision: UserActivationFocus.SwitchKey, best: CGWindowID = 10,
                      preferred: CGWindowID? = 10, keptAdmitted: Bool = true,
                      keepsCursor: Bool = false) -> UserActivationFocus.SwitchWarp {
        UserActivationFocus.switchWarp(decision, best: best, preferredWindowID: preferred,
                                       keptAdmitted: keptAdmitted, keepsCursor: keepsCursor)
    }

    func testTheCursorGoesOntoAKeptWindow() {
        XCTAssertEqual(warp(.keep(40)), .follow(40))
        XCTAssertEqual(warp(.keep(40), preferred: nil), .center(40))
    }

    func testAKeptWindowNotAdmittedLeavesTheCursorOnThePickForNow() {
        XCTAssertEqual(warp(.keep(40), keptAdmitted: false), .follow(10))
        XCTAssertEqual(warp(.keep(40), preferred: nil, keptAdmitted: false), .center(10))
    }

    func testTheCursorStillGoesOntoThePickOtherwise() {
        XCTAssertEqual(warp(.focusPick), .follow(10))
        XCTAssertEqual(warp(.pickAlreadyKey), .follow(10))
        XCTAssertEqual(warp(.focusPick, preferred: nil), .center(10))
        // the pick's modal dialog is not the caller's window
        XCTAssertEqual(warp(.focusPick, best: 41), .center(41))
    }

    func testTheWarpNamesItsWindow() {
        XCTAssertEqual(UserActivationFocus.SwitchWarp.follow(40).windowID, 40)
        XCTAssertEqual(UserActivationFocus.SwitchWarp.center(10).windowID, 10)
        XCTAssertNil(UserActivationFocus.SwitchWarp.screenOnly.windowID)
    }

    func testTheKeepCursorSettingStillKeepsTheCursor() {
        XCTAssertEqual(warp(.keep(40), preferred: nil, keepsCursor: true), .screenOnly)
        XCTAssertEqual(warp(.focusPick, preferred: nil, keepsCursor: true), .screenOnly)
        // a window the caller asked for gets the cursor with the setting on,
        // and a kept window stands in for it
        XCTAssertEqual(warp(.keep(40), keepsCursor: true), .follow(40))
        XCTAssertEqual(warp(.pickAlreadyKey, keepsCursor: true), .follow(10))
    }

    private let claim = UserActivationFocus.CursorClaim(pid: 7, windowID: 10, point: CGPoint(x: 480, y: 510))
    private let panel = CGRect(x: 720, y: 352, width: 480, height: 348)

    private func follow(_ claim: UserActivationFocus.CursorClaim?, window: CGWindowID = 40, pid: pid_t = 7,
                        cursor: CGPoint? = CGPoint(x: 480, y: 510),
                        frame: CGRect? = CGRect(x: 720, y: 352, width: 480, height: 348)) -> UserActivationFocus.NewKeyCursor {
        UserActivationFocus.newKeyCursor(claim: claim, windowID: window, pid: pid, cursor: cursor, frame: frame)
    }

    func testALatePopUpTakesTheCursorTheSwitchLeft() {
        XCTAssertEqual(follow(claim), .warp(CGPoint(x: panel.midX, y: panel.midY)))
        // a warp point read back off by a fraction still counts
        XCTAssertEqual(follow(claim, cursor: CGPoint(x: 480.5, y: 509.5)), .warp(CGPoint(x: panel.midX, y: panel.midY)))
    }

    func testACursorTheUserMovedStays() {
        XCTAssertEqual(follow(claim, cursor: CGPoint(x: 484, y: 513)), .leave("cursor moved since the switch"))
        XCTAssertEqual(follow(claim, cursor: nil), .leave("cursor moved since the switch"))
    }

    func testAPopUpWithNoActivationSwitchNeverTakesTheCursor() {
        XCTAssertEqual(follow(nil), .leave("no switch warp"))
        XCTAssertEqual(follow(claim, pid: 8), .leave("another app"))
    }

    func testTheWindowTheSwitchWarpedOntoKeepsTheCursorOnlyWhileUnderIt() {
        XCTAssertEqual(follow(claim, window: 10, frame: CGRect(x: 400, y: 400, width: 300, height: 300)),
                       .leave("cursor already on it"))
        // a new window the switch warped onto at its first frame, then tiled
        // elsewhere (dual126 case 6, trial d0-5 on the hub)
        XCTAssertEqual(follow(claim, window: 10, frame: CGRect(x: 960, y: 600, width: 960, height: 300)),
                       .warp(CGPoint(x: 1440, y: 750)))
    }

    func testACursorAlreadyOnTheNewWindowStays() {
        XCTAssertEqual(follow(claim, frame: CGRect(x: 400, y: 400, width: 300, height: 300)), .leave("cursor already on it"))
        XCTAssertEqual(follow(claim, frame: nil), .leave("no frame"))
        XCTAssertEqual(follow(claim, frame: .zero), .leave("no frame"))
    }
}
