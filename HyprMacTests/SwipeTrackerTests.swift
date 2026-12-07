import XCTest
@testable import HyprMac

final class SwipeTrackerTests: XCTestCase {
    private func three(_ x: CGFloat, _ y: CGFloat = 0.5) -> [CGPoint] {
        [CGPoint(x: x - 0.05, y: y), CGPoint(x: x, y: y), CGPoint(x: x + 0.05, y: y)]
    }

    /// feeds frames 10 ms apart from `start`; returns every step
    private func run(_ tracker: inout SwipeTracker, _ frames: [[CGPoint]], from start: TimeInterval = 100) -> [Int] {
        frames.enumerated().compactMap { i, points in tracker.feed(points, at: start + Double(i) * 0.01) }
    }

    func testSwipeLeftGoesToNextWorkspaceOncePerSwipe() {
        var tracker = SwipeTracker()
        XCTAssertNil(tracker.feed(three(0.6), at: 0))
        XCTAssertNil(tracker.feed(three(0.55), at: 0.01))
        XCTAssertEqual(tracker.feed(three(0.45), at: 0.02), 1)
        XCTAssertNil(tracker.feed(three(0.2), at: 0.03), "one step per swipe")
        XCTAssertNil(tracker.feed([], at: 1))
        XCTAssertNil(tracker.feed(three(0.2), at: 1.01))
        XCTAssertEqual(tracker.feed(three(0.4), at: 1.02), -1, "a new swipe right goes back")
    }

    func testALongSwipeStepsOnce() {
        var tracker = SwipeTracker()
        let frames = stride(from: 0.9, through: 0.1, by: -0.02).map { three(CGFloat($0)) }
        XCTAssertEqual(run(&tracker, frames), [1])
    }

    // a finger lifting and landing again, or a fourth brushing in, is the same touch
    func testAFingerBlipAfterTheStepDoesNotStepAgain() {
        var tracker = SwipeTracker()
        let twoOf = { (x: CGFloat) in Array(self.three(x).prefix(2)) }
        let fourOf = { (x: CGFloat) in self.three(x) + [CGPoint(x: x, y: 0.2)] }
        let frames = [three(0.7), three(0.5), twoOf(0.45), three(0.4), three(0.2),
                      fourOf(0.15), three(0.1), twoOf(0.1), three(0.3), three(0.6)]
        XCTAssertEqual(run(&tracker, frames), [1])
    }

    // trailing frames after lift carry no touching fingers, then nothing
    func testTrailingFramesAfterLiftDoNothing() {
        var tracker = SwipeTracker()
        var frames = [three(0.7), three(0.5)]
        frames += Array(repeating: [], count: 10)
        XCTAssertEqual(run(&tracker, frames), [1])
    }

    func testAnEmptyFrameMidSwipeCannotStepTwiceTooSoon() {
        var tracker = SwipeTracker()
        let frames = [three(0.8), three(0.6), [], three(0.6), three(0.4), three(0.2)]
        XCTAssertEqual(run(&tracker, frames), [1], "within the rearm delay")
    }

    func testFingersUpRearmsAfterTheDelay() {
        var tracker = SwipeTracker()
        XCTAssertEqual(run(&tracker, [three(0.8), three(0.6), []], from: 0), [1])
        XCTAssertEqual(run(&tracker, [three(0.8), three(0.6), []], from: 0 + SwipeTracker.rearmDelay + 0.05), [1])
    }

    func testBlipBeforeTheStepStartsOverFromTheNewPosition() {
        var tracker = SwipeTracker()
        let frames = [three(0.8), three(0.75), Array(three(0.72).prefix(2)), three(0.7), three(0.62)]
        XCTAssertEqual(run(&tracker, frames), [], "0.08 from the restart, under the threshold")
        XCTAssertEqual(tracker.feed(three(0.55), at: 200), 1)
    }

    func testOtherFingerCountsAndVerticalSwipesDoNothing() {
        var tracker = SwipeTracker()
        XCTAssertNil(tracker.feed([CGPoint(x: 0.6, y: 0.5), CGPoint(x: 0.6, y: 0.5)], at: 0))
        XCTAssertNil(tracker.feed([CGPoint(x: 0.1, y: 0.5), CGPoint(x: 0.1, y: 0.5)], at: 0.01))
        XCTAssertNil(tracker.feed(three(0.5, 0.2), at: 0.02))
        XCTAssertNil(tracker.feed(three(0.37, 0.6), at: 0.03), "mostly vertical")
        XCTAssertNil(tracker.feed(three(0.5, 0.9), at: 0.04), "straight up")

        var four = SwipeTracker()
        let fingers = three(0.6) + [CGPoint(x: 0.6, y: 0.2)]
        XCTAssertNil(four.feed(fingers, at: 0))
        XCTAssertNil(four.feed(fingers.map { CGPoint(x: $0.x - 0.4, y: $0.y) }, at: 0.01))
    }

    // lifting from a four-finger swipe leaves three fingers for a moment
    func testFourFingersLiftingToThreeDoNotStep() {
        var tracker = SwipeTracker()
        let four = { (x: CGFloat) in self.three(x) + [CGPoint(x: x + 0.1, y: 0.5)] }
        let frames = [four(0.8), four(0.5), three(0.4), three(0.1), []]
        XCTAssertEqual(run(&tracker, frames), [])
    }

    // an unset key falls through to the global domain, so only set values
    func testNaturalScrollingReadsTheSetting() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "SwipeTrackerTests"))
        defer { defaults.removePersistentDomain(forName: "SwipeTrackerTests") }
        defaults.set(true, forKey: "com.apple.swipescrolldirection")
        XCTAssertTrue(TrackpadSwipeTap.naturalScrolling(defaults))
        defaults.set(false, forKey: "com.apple.swipescrolldirection")
        XCTAssertFalse(TrackpadSwipeTap.naturalScrolling(defaults))
    }
}

final class TrackpadGestureSettingsTests: XCTestCase {
    private let builtIn = "com.apple.AppleMultitouchTrackpad"
    private let magic = "com.apple.driver.AppleBluetoothMultitouch.trackpad"

    private func read(_ prefs: [String: [String: Any]]) -> TrackpadGestureSettings {
        TrackpadGestureSettings.read { domain, key in prefs[domain]?[key] }
    }

    func testDefaultsAsOnAMacOS27MacBook() {
        // both domains as System Settings writes them, read from zachbook-pro
        let pane: [String: Any] = ["TrackpadThreeFingerDrag": 0, "TrackpadThreeFingerHorizSwipeGesture": 2,
                                   "TrackpadThreeFingerVertSwipeGesture": 2, "TrackpadFourFingerHorizSwipeGesture": 2]
        let settings = read([builtIn: pane, magic: pane])
        XCTAssertEqual(settings, .init(threeFingerDrag: false, threeFingerHorizontal: .fullScreenApps))
        XCTAssertNotNil(settings.note)
    }

    func testFullScreenAppsMovedToFourFingersHasNoNote() {
        let pane: [String: Any] = ["TrackpadThreeFingerHorizSwipeGesture": 0, "TrackpadFourFingerHorizSwipeGesture": 2]
        let settings = read([builtIn: pane, magic: pane])
        XCTAssertEqual(settings.threeFingerHorizontal, .off)
        XCTAssertFalse(settings.threeFingerDrag)
        XCTAssertNil(settings.note)
    }

    func testThreeFingerPagesIsAConflict() {
        let settings = read([builtIn: ["TrackpadThreeFingerHorizSwipeGesture": 1]])
        XCTAssertEqual(settings.threeFingerHorizontal, .pages)
        XCTAssertEqual(settings.note?.contains("pages"), true)
    }

    func testUnsetIsTheMacOSDefault() {
        XCTAssertEqual(read([:]), .init(threeFingerDrag: false, threeFingerHorizontal: .fullScreenApps))
    }

    func testThreeFingerDragInEitherDomainWins() {
        for domain in [builtIn, magic] {
            let settings = read([domain: ["TrackpadThreeFingerDrag": true, "TrackpadThreeFingerHorizSwipeGesture": 2]])
            XCTAssertTrue(settings.threeFingerDrag, domain)
            XCTAssertEqual(settings.threeFingerHorizontal, .off, "drag owns three fingers")
            XCTAssertEqual(settings.note?.contains("Three-finger drag"), true)
            XCTAssertEqual(settings.settingsURL.absoluteString.contains("Accessibility"), true)
        }
    }

    func testEitherDomainOnCountsForTheSwipe() {
        let settings = read([builtIn: ["TrackpadThreeFingerHorizSwipeGesture": 0],
                             magic: ["TrackpadThreeFingerHorizSwipeGesture": 2]])
        XCTAssertEqual(settings.threeFingerHorizontal, .fullScreenApps)
        XCTAssertEqual(settings.settingsURL.absoluteString.contains("Trackpad"), true)
    }

    func testWrongTypesAreIgnored() {
        let settings = read([builtIn: ["TrackpadThreeFingerDrag": "yes", "TrackpadThreeFingerHorizSwipeGesture": "2"],
                             magic: ["TrackpadThreeFingerHorizSwipeGesture": 0]])
        XCTAssertFalse(settings.threeFingerDrag)
        XCTAssertEqual(settings.threeFingerHorizontal, .off)
    }
}
