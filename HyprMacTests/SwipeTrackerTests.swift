import XCTest
@testable import HyprMac

final class SwipeTrackerTests: XCTestCase {
    private func three(_ x: CGFloat, _ y: CGFloat = 0.5) -> [CGPoint] {
        [CGPoint(x: x - 0.05, y: y), CGPoint(x: x, y: y), CGPoint(x: x + 0.05, y: y)]
    }

    func testSwipeLeftGoesToNextWorkspaceOncePerSwipe() {
        var tracker = SwipeTracker()
        XCTAssertNil(tracker.feed(three(0.6)))
        XCTAssertNil(tracker.feed(three(0.55)))
        XCTAssertEqual(tracker.feed(three(0.45)), 1)
        XCTAssertNil(tracker.feed(three(0.2)), "one step per swipe")
        XCTAssertNil(tracker.feed([]))
        XCTAssertNil(tracker.feed(three(0.2)))
        XCTAssertEqual(tracker.feed(three(0.4)), -1, "a new swipe right goes back")
    }

    func testOtherFingerCountsAndVerticalSwipesDoNothing() {
        var tracker = SwipeTracker()
        XCTAssertNil(tracker.feed([CGPoint(x: 0.6, y: 0.5), CGPoint(x: 0.6, y: 0.5)]))
        XCTAssertNil(tracker.feed([CGPoint(x: 0.1, y: 0.5), CGPoint(x: 0.1, y: 0.5)]))
        XCTAssertNil(tracker.feed(three(0.5, 0.2)))
        XCTAssertNil(tracker.feed(three(0.37, 0.6)), "mostly vertical")
        var four = SwipeTracker()
        let fingers = three(0.6) + [CGPoint(x: 0.6, y: 0.2)]
        XCTAssertNil(four.feed(fingers))
        XCTAssertNil(four.feed(fingers.map { CGPoint(x: $0.x - 0.4, y: $0.y) }))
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
