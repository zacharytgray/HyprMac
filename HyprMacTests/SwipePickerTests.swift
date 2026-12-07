import XCTest
@testable import HyprMac

// the swipe picker's feel, from simulated touch streams. x is in trackpad
// widths, frames at the trackpad's 60-120 Hz. moves follow a minimum-jerk
// curve, the shape of a real hand's reach: slow start, fast middle, slow end

final class SwipePickerTests: XCTestCase {
    private typealias Event = SwipePicker.Event

    private struct Stream {
        var frames: [(time: TimeInterval, points: [CGPoint])] = []
        var hz: Double = 90
        var time: TimeInterval = 100
        var x: Double = 0.6
        var y: Double = 0.5

        static func three(_ x: Double, _ y: Double) -> [CGPoint] {
            [CGPoint(x: x - 0.06, y: y), CGPoint(x: x, y: y + 0.02), CGPoint(x: x + 0.06, y: y)]
        }

        /// three fingers land where they are
        mutating func land() { frames.append((time, Self.three(x, y))) }

        /// moves by `dx` (negative is left) over `duration` seconds
        mutating func move(_ dx: Double, over duration: TimeInterval, dy: Double = 0) {
            let start = x, startY = y
            let count = max(1, Int((duration * hz).rounded()))
            for i in 1...count {
                let u = Double(i) / Double(count)
                let s = 10 * pow(u, 3) - 15 * pow(u, 4) + 6 * pow(u, 5)
                x = start + dx * s
                y = startY + dy * s
                time += duration / Double(count)
                frames.append((time, Self.three(x, y)))
            }
        }

        /// still fingers, with sensor jitter of up to `jitter` either way
        mutating func hold(_ duration: TimeInterval, jitter: Double = 0) {
            let count = max(1, Int((duration * hz).rounded()))
            for i in 0..<count {
                time += 1 / hz
                let wobble = jitter * (i.isMultiple(of: 2) ? 1 : -1)
                frames.append((time, Self.three(x + wobble, y)))
            }
        }

        /// fingers leave one at a time, then the empty frame
        mutating func lift() {
            for left in [2, 1] {
                time += 1 / hz
                frames.append((time, Array(Self.three(x, y).prefix(left))))
            }
            time += 1 / hz
            frames.append((time, []))
        }
    }

    private func events(_ stream: Stream) -> [Event] {
        var picker = SwipePicker()
        return stream.frames.compactMap { picker.feed($0.points, at: $0.time) }
    }

    private func commit(_ events: [Event]) -> Int? {
        for case .commit(let steps) in events { return steps }
        return nil
    }

    private func shown(_ events: [Event]) -> [Int] {
        events.compactMap { if case .select(let steps) = $0 { return steps } else { return nil } }
    }

    /// one swipe: land, move, lift
    private func swipe(_ dx: Double, over duration: TimeInterval, hz: Double = 90) -> [Event] {
        var stream = Stream(hz: hz)
        stream.land()
        stream.move(dx, over: duration)
        stream.lift()
        return events(stream)
    }

    // MARK: - flick

    func testAQuickFlickIsExactlyOneStepAtAnyFrameRate() {
        for hz in [60.0, 90, 120] {
            for (distance, duration) in [(0.12, 0.10), (0.18, 0.13), (0.30, 0.18)] {
                let left = swipe(-distance, over: duration, hz: hz)
                XCTAssertEqual(left.first, .open, "\(distance) in \(duration) s at \(hz) Hz")
                XCTAssertEqual(commit(left), 1, "\(distance) in \(duration) s at \(hz) Hz")
                XCTAssertTrue(shown(left).allSatisfy { abs($0) <= 1 }, "a flick never shows more than one")
                XCTAssertEqual(commit(swipe(distance, over: duration, hz: hz)), -1, "right goes back")
            }
        }
    }

    // the one-per-swipe gesture from before still lands on one
    func testAnOrdinarySwipeIsOneStep() {
        XCTAssertEqual(commit(swipe(-0.20, over: 0.30)), 1)
    }

    // MARK: - slow and precise

    func testSlowMovementStepsOneAtATime() {
        for (distance, duration, expected) in [(0.09, 0.6, 1), (0.16, 0.9, 2), (0.235, 1.2, 3)] {
            let result = swipe(-distance, over: duration)
            XCTAssertEqual(commit(result), expected, "\(distance) over \(duration) s")
            XCTAssertEqual(shown(result), Array(1...expected), "no skipped workspace, no step back")
        }
    }

    func testPausingBetweenSlowNudgesPicksEachOne() {
        var stream = Stream()
        stream.land()
        stream.move(-0.09, over: 0.5)
        stream.hold(0.4)
        stream.move(-0.075, over: 0.5)
        stream.hold(0.4)
        stream.move(-0.075, over: 0.5)
        stream.lift()
        let result = events(stream)
        XCTAssertEqual(shown(result), [1, 2, 3])
        XCTAssertEqual(commit(result), 3)
    }

    // MARK: - far reach

    func testOneSwipeReachesFourAndFiveAwayBothWays() {
        for sign in [-1.0, 1.0] {
            // slow and deliberate
            XCTAssertEqual(commit(swipe(sign * 0.31, over: 1.5)), Int(-sign) * 4)
            XCTAssertEqual(commit(swipe(sign * 0.39, over: 1.8)), Int(-sign) * 5)
            // a long fast move gets there in less travel than a slow one would need
            let fast = swipe(sign * 0.40, over: 0.32)
            XCTAssertEqual(commit(fast), Int(-sign) * 5)
            XCTAssertLessThan(Double(abs(commit(swipe(sign * 0.45, over: 2.0)) ?? 0)), 7)
        }
    }

    func testFasterMovementCoversMoreSteps() {
        XCTAssertEqual(SwipePicker.gain(speed: 0), 1)
        XCTAssertEqual(SwipePicker.gain(speed: SwipePicker.Tuning.slowSpeed), 1)
        XCTAssertEqual(SwipePicker.gain(speed: 10), SwipePicker.Tuning.maxGain)
        let mid = SwipePicker.gain(speed: (SwipePicker.Tuning.slowSpeed + SwipePicker.Tuning.fastSpeed) / 2)
        XCTAssertGreaterThan(mid, 1)
        XCTAssertLessThan(mid, SwipePicker.Tuning.maxGain)
        // the same 0.3 of the pad: slow picks 3 or 4, a medium-fast move more
        let slow = commit(swipe(-0.30, over: 1.5)) ?? 0
        let quicker = commit(swipe(-0.30, over: 0.5)) ?? 0
        XCTAssertGreaterThan(quicker, slow)
    }

    // MARK: - reversal

    func testMovingBackWalksTheSelectionBackWithoutLifting() {
        var stream = Stream()
        stream.land()
        stream.move(-0.16, over: 0.9)
        stream.move(0.16, over: 0.9)
        stream.lift()
        let result = events(stream)
        XCTAssertEqual(shown(result), [1, 2, 1, 0])
        XCTAssertEqual(commit(result), 0, "back on the current workspace: nothing opens")
    }

    func testFlickOutAndBackReturnsToTheCurrentWorkspace() {
        for hz in [60.0, 120] {
            var stream = Stream(hz: hz)
            stream.land()
            stream.move(0.12, over: 0.12)
            stream.move(-0.12, over: 0.15)
            stream.lift()
            let result = events(stream)
            XCTAssertEqual(shown(result), [-1, 0], "\(hz) Hz")
            XCTAssertEqual(commit(result), 0, "\(hz) Hz")
        }
    }

    func testCarryingOnPastTheCurrentWorkspaceGoesTheOtherWay() {
        var stream = Stream()
        stream.land()
        stream.move(-0.16, over: 0.9)
        stream.move(0.30, over: 1.4)
        stream.lift()
        XCTAssertEqual(commit(events(stream)), -1)
    }

    // MARK: - hysteresis

    func testABoundaryNeedsTheHysteresisToCrossEitherWay() {
        let edge = SwipePicker.boundary(0), h = SwipePicker.Tuning.hysteresis
        XCTAssertEqual(SwipePicker.steps(at: edge + h * 0.9, from: 0), 0)
        XCTAssertEqual(SwipePicker.steps(at: edge + h * 1.1, from: 0), 1)
        XCTAssertEqual(SwipePicker.steps(at: edge - h * 0.9, from: 1), 1, "back over the edge isn't enough")
        XCTAssertEqual(SwipePicker.steps(at: edge - h * 1.1, from: 1), 0)
        XCTAssertEqual(SwipePicker.steps(at: -(edge + h * 1.1), from: 0), -1)
        let second = SwipePicker.boundary(1)
        XCTAssertEqual(SwipePicker.steps(at: second + h * 1.1, from: 1), 2)
        XCTAssertEqual(SwipePicker.steps(at: second - h * 0.9, from: 2), 2)
    }

    func testFingersRestingOnABoundaryDoNotFlicker() {
        var stream = Stream()
        stream.land()
        // stop right past the first step
        stream.move(-(SwipePicker.boundary(0) + SwipePicker.Tuning.hysteresis + 0.002), over: 0.8)
        // then sit there with jitter larger than the margin past the edge
        stream.hold(1.0, jitter: 0.004)
        stream.lift()
        let result = events(stream)
        XCTAssertEqual(shown(result), [1])
        XCTAssertEqual(commit(result), 1)
    }

    // MARK: - dead zone

    func testARestingOrWanderingTouchNeverOpens() {
        var stream = Stream()
        stream.land()
        stream.hold(1.0, jitter: 0.01)
        stream.move(-0.03, over: 0.5)
        stream.move(0.05, over: 0.5)
        stream.lift()
        XCTAssertEqual(events(stream), [])
    }

    func testTheOverviewOpensJustPastTheDeadZoneOnTheCurrentWorkspace() {
        var stream = Stream()
        stream.land()
        stream.move(-(SwipePicker.Tuning.deadZone + 0.008), over: 0.4)
        stream.lift()
        XCTAssertEqual(events(stream), [.open, .commit(0)], "opened, nothing picked, nothing opens")
    }

    func testVerticalSwipesAreMissionControlsNotOurs() {
        var stream = Stream()
        stream.land()
        stream.move(-0.05, over: 0.3, dy: 0.25)
        stream.move(-0.2, over: 0.3)
        stream.lift()
        XCTAssertEqual(events(stream), [])
    }

    // MARK: - lifting and other fingers

    func testLiftingOnTheCurrentWorkspaceSwitchesNothing() {
        var stream = Stream()
        stream.land()
        stream.move(-0.06, over: 0.5)
        stream.lift()
        XCTAssertEqual(commit(events(stream)), 0)
        XCTAssertEqual(SwipeRing.target(ring: Array(1...10), current: 4, steps: 0), 4)
    }

    // fingers leave one by one and may drift while they do; the selection
    // holds from the first one up
    func testTheSelectionHoldsWhileFingersLeave() {
        var stream = Stream()
        stream.land()
        stream.move(-0.16, over: 0.9)
        stream.time += 0.01
        stream.frames.append((stream.time, Array(Stream.three(0.2, 0.5).prefix(2))))
        stream.time += 0.01
        stream.frames.append((stream.time, [CGPoint(x: 0.1, y: 0.5)]))
        stream.time += 0.01
        stream.frames.append((stream.time, []))
        XCTAssertEqual(commit(events(stream)), 2)
    }

    func testAFourthFingerCancels() {
        var stream = Stream()
        stream.land()
        stream.move(-0.16, over: 0.9)
        stream.time += 0.01
        stream.frames.append((stream.time, Stream.three(stream.x, 0.5) + [CGPoint(x: 0.5, y: 0.1)]))
        stream.move(-0.1, over: 0.3)
        stream.lift()
        let result = events(stream)
        XCTAssertEqual(result.last, .cancel)
        XCTAssertNil(commit(result))
    }

    func testTheNextTouchStartsFresh() {
        var stream = Stream()
        stream.land()
        stream.move(-0.16, over: 0.9)
        stream.lift()
        stream.time += 0.2
        stream.land()
        stream.move(-0.12, over: 0.1)
        stream.lift()
        let result = events(stream)
        XCTAssertEqual(result.filter { $0 == .open }.count, 2)
        XCTAssertEqual(result.compactMap { if case .commit(let s) = $0 { return s } else { return nil } }, [2, 1])
    }

    // MARK: - direction

    // natural moves the cards with the fingers: left brings up the next
    // card. inverted moves the selection with them: left picks the card to
    // the left
    func testBothDirectionsOnTheCards() {
        let ring = Array(1...10)
        func land(_ dx: Double, _ direction: SwipeDirection) -> Int {
            let steps = commit(swipe(dx, over: 0.13)) ?? 0
            return SwipeRing.target(ring: ring, current: 3, steps: steps * direction.sign)
        }
        XCTAssertEqual(land(-0.18, .natural), 4, "natural: left flick, next workspace")
        XCTAssertEqual(land(0.18, .natural), 2)
        XCTAssertEqual(land(-0.18, .inverted), 2, "inverted: left flick, the card to the left")
        XCTAssertEqual(land(0.18, .inverted), 4)
        // a far reach turns around the same way
        let far = commit(swipe(-0.31, over: 1.5)) ?? 0
        XCTAssertEqual(SwipeRing.target(ring: ring, current: 3, steps: far * SwipeDirection.natural.sign), 7)
        XCTAssertEqual(SwipeRing.target(ring: ring, current: 3, steps: far * SwipeDirection.inverted.sign), 9)
    }

    func testTheDirectionDefaultsToNaturalAndSavesByName() throws {
        XCTAssertEqual(UserConfigDefaults.swipeDirection, .natural)
        XCTAssertEqual(String(data: try JSONEncoder().encode(SwipeDirection.inverted), encoding: .utf8), "\"inverted\"")
    }

    // MARK: - the ring

    func testTheRingWalksTheOverviewOrderAndWraps() {
        let ring = Array(1...10)
        XCTAssertEqual(SwipeRing.target(ring: ring, current: 5, steps: 1), 6, "the next row's first card")
        XCTAssertEqual(SwipeRing.target(ring: ring, current: 10, steps: 1), 1)
        XCTAssertEqual(SwipeRing.target(ring: ring, current: 1, steps: -1), 10)
        XCTAssertEqual(SwipeRing.target(ring: ring, current: 9, steps: 3), 2)
        // every other workspace is at most five away, either way
        for current in ring {
            let reached = Set((-5...5).map { SwipeRing.target(ring: ring, current: current, steps: $0) })
            XCTAssertEqual(reached, Set(ring), "from \(current)")
            XCTAssertEqual(SwipeRing.target(ring: ring, current: current, steps: 5),
                           SwipeRing.target(ring: ring, current: current, steps: -5))
        }
        XCTAssertEqual(SwipeRing.target(ring: ring, current: 3, steps: 23), 6, "past a full lap wraps again")
    }

    func testARingMissingTheCurrentWorkspaceStaysPut() {
        XCTAssertEqual(SwipeRing.target(ring: [1, 2, 3], current: 7, steps: 2), 7)
        XCTAssertEqual(SwipeRing.target(ring: [2, 4, 6], current: 6, steps: 1), 2, "gaps follow the cards")
    }
}
