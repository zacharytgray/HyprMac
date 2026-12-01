import Cocoa
import XCTest
@testable import HyprMac

// the hold's bookkeeping and the hover gate. what Universal Control itself
// does with the keyboard needs an iPad and the MacBook.

final class UniversalControlHoldTests: XCTestCase {
    private let uc = UniversalControlHold.bundleID

    func testBundleIDMatchesTheSystemApp() {
        XCTAssertEqual(uc, "com.apple.universalcontrol")
    }

    func testOtherAppsNeverHold() {
        var hold = UniversalControlHold()
        XCTAssertEqual(hold.activated(bundleID: "com.apple.TextEdit", at: 10), .none)
        XCTAssertFalse(hold.pointerMoved(at: 11))
        XCTAssertFalse(hold.holds(at: 11))
    }

    func testHoldsWhilePointerIsOnTheOtherDevice() {
        var hold = UniversalControlHold()
        XCTAssertEqual(hold.activated(bundleID: uc, at: 10), .tookFront)
        // no local move: the pointer is still away, however long that is
        XCTAssertTrue(hold.holds(at: 10))
        XCTAssertTrue(hold.holds(at: 500))
        XCTAssertFalse(hold.claimExpiry(at: 500))
    }

    func testFirstLocalMoveStartsTheClock() {
        var hold = UniversalControlHold()
        _ = hold.activated(bundleID: uc, at: 10)
        XCTAssertTrue(hold.pointerMoved(at: 20))
        XCTAssertFalse(hold.pointerMoved(at: 20.5), "only the first move is the return")
        XCTAssertEqual(hold.pointerBackAt, 20)
        XCTAssertTrue(hold.holds(at: 21.1), "it handed back 1.1 s after the return on the MacBook")
    }

    func testHandBackEndsTheHoldAndSaysHowLongThePointerWasBack() {
        var hold = UniversalControlHold()
        _ = hold.activated(bundleID: uc, at: 10)
        _ = hold.pointerMoved(at: 20)
        XCTAssertEqual(hold.activated(bundleID: "com.microsoft.teams2", at: 21.25),
                       .handedBack(pointerBackFor: 1.25))
        XCTAssertFalse(hold.holds(at: 21.5))
        XCTAssertFalse(hold.frontmost)
        XCTAssertEqual(hold.activated(bundleID: "com.apple.TextEdit", at: 22), .none,
                       "only the first activation after it is the hand-back")
    }

    func testHandBackWithNoLocalMove() {
        var hold = UniversalControlHold()
        _ = hold.activated(bundleID: uc, at: 10)
        XCTAssertEqual(hold.activated(bundleID: "com.apple.Safari", at: 12), .handedBack(pointerBackFor: nil))
    }

    func testHoldExpiresOnceAfterMaxHold() {
        var hold = UniversalControlHold()
        _ = hold.activated(bundleID: uc, at: 10)
        _ = hold.pointerMoved(at: 20)
        let end = 20 + UniversalControlHold.maxHold
        XCTAssertTrue(hold.holds(at: end - 0.01))
        XCTAssertFalse(hold.claimExpiry(at: end - 0.01))
        XCTAssertFalse(hold.holds(at: end))
        XCTAssertTrue(hold.claimExpiry(at: end))
        XCTAssertFalse(hold.claimExpiry(at: end + 1), "logged once per hold")
    }

    func testTakingTheFrontAgainStartsAFreshHold() {
        var hold = UniversalControlHold()
        _ = hold.activated(bundleID: uc, at: 10)
        _ = hold.pointerMoved(at: 20)
        XCTAssertTrue(hold.claimExpiry(at: 30))
        _ = hold.activated(bundleID: "com.apple.Safari", at: 31)
        XCTAssertEqual(hold.activated(bundleID: uc, at: 40), .tookFront)
        XCTAssertNil(hold.pointerBackAt)
        XCTAssertTrue(hold.holds(at: 41))
        _ = hold.pointerMoved(at: 50)
        XCTAssertTrue(hold.claimExpiry(at: 53))
    }

    func testStandInPlaysUniversalControl() {
        var hold = UniversalControlHold()
        hold.standInBundleID = "com.example.standin"
        XCTAssertEqual(hold.activated(bundleID: "com.example.standin", at: 10), .tookFront)
        XCTAssertEqual(hold.activated(bundleID: "com.apple.TextEdit", at: 11), .handedBack(pointerBackFor: nil))
        XCTAssertEqual(hold.activated(bundleID: nil, at: 12), .none)
    }

    func testRepeatedActivationOfUniversalControlIsNotANewTake() {
        var hold = UniversalControlHold()
        _ = hold.activated(bundleID: uc, at: 10)
        XCTAssertEqual(hold.activated(bundleID: uc, at: 11), .none)
    }

    // MARK: the hover gate

    private let tile = HyprWindow(element: AXUIElementCreateApplication(100), windowID: 11, ownerPID: 100)
    private let otherTile = HyprWindow(element: AXUIElementCreateApplication(200), windowID: 13, ownerPID: 200)

    private func makeTracker(holding: @escaping () -> Bool, focused: @escaping (CGWindowID) -> Void,
                             last: CGWindowID = 11) -> MouseTrackingManager {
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
        tracker.frontmostPID = { 300 }
        tracker.ownPID = 999
        tracker.cachedWindow = { [tile, otherTile] in [11: tile, 13: otherTile][$0] }
        tracker.tiledPositions = {
            [11: CGRect(x: 0, y: 0, width: 800, height: 1000),
             13: CGRect(x: 808, y: 0, width: 800, height: 1000)]
        }
        tracker.lastFocusedID = { last }
        tracker.onFocusForFFM = { focused($0.windowID) }
        tracker.isKeyboardWithUniversalControl = holding
        return tracker
    }

    func testHoverWaitsWhileUniversalControlHoldsTheKeyboard() {
        var holding = true
        var focused: [CGWindowID] = []
        let tracker = makeTracker(holding: { holding }, focused: { focused.append($0) })

        tracker.handleMouseMove()
        XCTAssertEqual(focused, [], "a front switch now would make Universal Control keep the keys")
        XCTAssertEqual(tracker.blockedReason, "Universal Control has the keyboard")

        holding = false
        tracker.handleMouseMove()
        XCTAssertEqual(focused, [13])
        XCTAssertNil(tracker.blockedReason)
    }

    func testRefocusUnderCursorWaitsToo() {
        var holding = true
        var focused: [CGWindowID] = []
        let tracker = makeTracker(holding: { holding }, focused: { focused.append($0) })

        tracker.refocusUnderCursor()
        XCTAssertEqual(focused, [])

        // the hand-back's refocus lands on the window under the pointer
        holding = false
        tracker.refocusUnderCursor()
        XCTAssertEqual(focused, [13])
    }
}
