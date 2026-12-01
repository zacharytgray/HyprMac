import Cocoa
import XCTest
@testable import HyprMac

// the hold's bookkeeping, its two decisions, and hover under it. what
// Universal Control itself does with the keyboard needs an iPad and the MacBook.

final class UniversalControlHoldTests: XCTestCase {
    private let uc = UniversalControlHold.bundleID
    // notify bits from its log: 0x1 keyboard away, 0x2 pointer away
    private let bothAway: UInt64 = 0x3
    private let keyboardAway: UInt64 = 0x1
    private let pointerAway: UInt64 = 0x2

    func testNamesMatchTheSystem() {
        XCTAssertEqual(uc, "com.apple.universalcontrol")
        XCTAssertEqual(UniversalControlHold.inputStateName(uid: 501),
                       "user.uid.501.com.apple.universalcontrol.inputstate")
    }

    // MARK: the notify key

    func testClickOnTheOtherDeviceTakesTheKeyboard() {
        var hold = UniversalControlHold()
        XCTAssertEqual(hold.inputStateChanged(bothAway, at: 10), .tookKeyboard)
        XCTAssertTrue(hold.holdsKeyboard)
        XCTAssertTrue(hold.inputStateLive)
    }

    func testHoverOnlyVisitNeverHolds() {
        // the pointer goes over and back with no click there
        var hold = UniversalControlHold()
        XCTAssertEqual(hold.inputStateChanged(pointerAway, at: 10), .none)
        XCTAssertFalse(hold.holdsKeyboard)
        XCTAssertEqual(hold.inputStateChanged(0, at: 12), .none)
        XCTAssertFalse(hold.pointerMoved(at: 12))
    }

    func testPointerBackKeepsTheHoldWithNoTimeout() {
        var hold = UniversalControlHold()
        _ = hold.inputStateChanged(bothAway, at: 10)
        XCTAssertEqual(hold.inputStateChanged(keyboardAway, at: 12), .none)
        XCTAssertEqual(hold.pointerBackAt, 12)
        XCTAssertFalse(hold.pointerMoved(at: 12.1), "the return is already noted")
        // one hand-back on the MacBook came 55 s after the return
        XCTAssertTrue(hold.holdsKeyboard)
    }

    func testClickHereHandsTheKeyboardBack() {
        var hold = UniversalControlHold()
        _ = hold.inputStateChanged(bothAway, at: 10)
        _ = hold.inputStateChanged(keyboardAway, at: 12)
        hold.notePress(at: 15.25)
        XCTAssertEqual(hold.inputStateChanged(0, at: 15.5),
                       .handedBack(pointerBackFor: 3.5, byClick: true, deferred: nil))
        XCTAssertFalse(hold.holdsKeyboard)
    }

    func testPressBeforeTheReturnIsNotTheHandBackClick() {
        var hold = UniversalControlHold()
        hold.notePress(at: 9)
        _ = hold.inputStateChanged(bothAway, at: 10)
        _ = hold.inputStateChanged(keyboardAway, at: 12)
        XCTAssertEqual(hold.inputStateChanged(0, at: 14),
                       .handedBack(pointerBackFor: 2, byClick: false, deferred: nil))
    }

    func testLiveKeyDecidesOverTheFrontApp() {
        var hold = UniversalControlHold()
        _ = hold.inputStateChanged(bothAway, at: 10)
        _ = hold.activated(bundleID: uc, at: 10)
        // another app taking the front leaves the keys where they are
        XCTAssertEqual(hold.activated(bundleID: "com.apple.TextEdit", at: 11), .none)
        XCTAssertTrue(hold.holdsKeyboard)
        // and a click on a menu bar item activates nothing, yet the keys are back
        _ = hold.activated(bundleID: uc, at: 12)
        XCTAssertNotEqual(hold.inputStateChanged(0, at: 13), .none)
        XCTAssertFalse(hold.holdsKeyboard)
    }

    // MARK: before the key has published anything

    func testFrontAppStandsInUntilTheKeyIsLive() {
        var hold = UniversalControlHold()
        XCTAssertEqual(hold.activated(bundleID: "com.apple.TextEdit", at: 9), .none)
        XCTAssertEqual(hold.activated(bundleID: uc, at: 10), .tookKeyboard)
        XCTAssertTrue(hold.holdsKeyboard)
        XCTAssertTrue(hold.pointerMoved(at: 11))
        XCTAssertFalse(hold.pointerMoved(at: 11.5), "only the first move is the return")
        XCTAssertEqual(hold.activated(bundleID: "com.apple.Safari", at: 12.5),
                       .handedBack(pointerBackFor: 1.5, byClick: false, deferred: nil))
    }

    func testKeyArrivingAfterTheActivationIsNoSecondTake() {
        var hold = UniversalControlHold()
        XCTAssertEqual(hold.activated(bundleID: uc, at: 10), .tookKeyboard)
        XCTAssertEqual(hold.inputStateChanged(bothAway, at: 10.01), .none)
        XCTAssertTrue(hold.holdsKeyboard)
    }

    func testStandInPlaysUniversalControl() {
        var hold = UniversalControlHold()
        hold.standInBundleID = "com.example.standin"
        XCTAssertEqual(hold.activated(bundleID: "com.example.standin", at: 10), .tookKeyboard)
        XCTAssertEqual(hold.activated(bundleID: "com.apple.TextEdit", at: 11),
                       .handedBack(pointerBackFor: nil, byClick: false, deferred: nil))
        XCTAssertEqual(hold.activated(bundleID: nil, at: 12), .none)
    }

    // MARK: hover under the hold

    func testHoverIsVisualOnlyWhileTheKeysAreAway() {
        var hold = UniversalControlHold()
        XCTAssertEqual(hold.hoverFocus(11), .front)
        XCTAssertNil(hold.deferredWindowID)

        _ = hold.inputStateChanged(bothAway, at: 10)
        _ = hold.inputStateChanged(keyboardAway, at: 12)
        XCTAssertEqual(hold.hoverFocus(11), .visualOnly)
        XCTAssertEqual(hold.hoverFocus(13), .visualOnly)
        XCTAssertEqual(hold.deferredWindowID, 13, "the latest pick waits")

        XCTAssertEqual(hold.inputStateChanged(0, at: 14),
                       .handedBack(pointerBackFor: 2, byClick: false, deferred: 13))
        XCTAssertNil(hold.deferredWindowID)
        XCTAssertEqual(hold.hoverFocus(11), .front)
    }

    func testFreshTakeForgetsTheOldPick() {
        var hold = UniversalControlHold()
        _ = hold.inputStateChanged(bothAway, at: 10)
        _ = hold.hoverFocus(11)
        _ = hold.inputStateChanged(pointerAway, at: 11)  // keys back, pointer away again
        XCTAssertEqual(hold.inputStateChanged(bothAway, at: 20), .tookKeyboard)
        XCTAssertNil(hold.deferredWindowID)
        XCTAssertNil(hold.pointerBackAt)
    }

    // MARK: after the hand-back

    func testAClickHereIsLeftToLand() {
        XCTAssertEqual(UniversalControlHold.followUp(byClick: true, pressedSince: false, buttonDown: false,
                                                     deferred: 13, keyboardActionJustRan: false), .leaveToClick)
        // the press reached HyprMac after the hand-back
        XCTAssertEqual(UniversalControlHold.followUp(byClick: false, pressedSince: true, buttonDown: false,
                                                     deferred: 13, keyboardActionJustRan: false), .leaveToClick)
        XCTAssertEqual(UniversalControlHold.followUp(byClick: false, pressedSince: false, buttonDown: true,
                                                     deferred: nil, keyboardActionJustRan: false), .leaveToClick)
    }

    func testNoClickFrontsTheDeferredPick() {
        XCTAssertEqual(UniversalControlHold.followUp(byClick: false, pressedSince: false, buttonDown: false,
                                                     deferred: 13, keyboardActionJustRan: false), .frontDeferred)
        XCTAssertEqual(UniversalControlHold.followUp(byClick: false, pressedSince: false, buttonDown: false,
                                                     deferred: nil, keyboardActionJustRan: false), .refocus)
        // a keyboard action in the moment since keeps its pick
        XCTAssertEqual(UniversalControlHold.followUp(byClick: false, pressedSince: false, buttonDown: false,
                                                     deferred: 13, keyboardActionJustRan: true), .keepKeyboardPick)
        // the pointer kept moving and hover already fronted its window: no second focus
        XCTAssertEqual(UniversalControlHold.followUp(byClick: false, pressedSince: false, buttonDown: false,
                                                     deferred: 13, keyboardActionJustRan: false,
                                                     hoverFrontedSince: true), .hoverTookOver)
    }

    // MARK: the tracker

    private let tile = HyprWindow(element: AXUIElementCreateApplication(100), windowID: 11, ownerPID: 100)
    private let otherTile = HyprWindow(element: AXUIElementCreateApplication(200), windowID: 13, ownerPID: 200)

    private func makeTracker(last: @escaping () -> CGWindowID, focused: @escaping (CGWindowID) -> Void,
                             recorded: @escaping (CGWindowID) -> Void = { _ in }) -> MouseTrackingManager {
        let tracker = MouseTrackingManager()
        tracker.isFocusFollowsMouseEnabled = { true }
        tracker.primaryScreenHeight = { 1000 }
        tracker.mouseLocationNS = { CGPoint(x: 1000, y: 500) }
        tracker.hoverThrottleInterval = { 0 }
        tracker.readWindowList = {
            [StackedWindow(windowID: 11, ownerPID: 100, layer: 0,
                           bounds: CGRect(x: 0, y: 0, width: 800, height: 1000), alpha: 1),
             StackedWindow(windowID: 13, ownerPID: 200, layer: 0,
                           bounds: CGRect(x: 808, y: 0, width: 800, height: 1000), alpha: 1)]
        }
        // Universal Control is front while it has the keys
        tracker.frontmostPID = { 300 }
        tracker.ownPID = 999
        tracker.cachedWindow = { [tile, otherTile] in [11: tile, 13: otherTile][$0] }
        tracker.tiledPositions = {
            [11: CGRect(x: 0, y: 0, width: 800, height: 1000),
             13: CGRect(x: 808, y: 0, width: 800, height: 1000)]
        }
        tracker.lastFocusedID = last
        tracker.recordFocus = { id, _ in recorded(id) }
        tracker.onFocusForFFM = { focused($0.windowID) }
        return tracker
    }

    func testHoverStillRecordsAndReachesFocusWithUniversalControlFront() {
        // the old hold refused the move here and the dim stood still
        var last: CGWindowID = 11
        var focused: [CGWindowID] = []
        let tracker = makeTracker(last: { last }, focused: { focused.append($0) }, recorded: { last = $0 })

        tracker.handleMouseMove()
        XCTAssertEqual(last, 13)
        XCTAssertEqual(focused, [13], "focusForFFM decides visual-only from here")
        XCTAssertNil(tracker.blockedReason)
    }

    func testRefocusAfterHandBackReachesTheRecordedWindow() {
        // hover recorded 13 while the keys were away
        var focused: [CGWindowID] = []
        let tracker = makeTracker(last: { 13 }, focused: { focused.append($0) })

        tracker.refocusUnderCursor()
        XCTAssertEqual(focused, [], "already recorded: a plain refocus does nothing")

        tracker.refocusUnderCursor(evenIfRecorded: true)
        XCTAssertEqual(focused, [13])
    }

    func testRefocusAfterHandBackFallsBackToCachedRects() {
        var focused: [CGWindowID] = []
        let tracker = makeTracker(last: { 13 }, focused: { focused.append($0) })
        // the window list has nothing under the pointer
        tracker.readWindowList = { [] }
        tracker.refocusUnderCursor()
        XCTAssertEqual(focused, [])
        tracker.refocusUnderCursor(evenIfRecorded: true)
        XCTAssertEqual(focused, [13])
    }
}
