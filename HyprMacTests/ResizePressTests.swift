import XCTest
@testable import HyprMac

final class ResizePressTests: XCTestCase {
    private let at = CGPoint(x: 500, y: 400)
    private let tile = TileResize(
        TiledDivider(workspace: 1, axis: .horizontal, gapRect: CGRect(x: 500, y: 0, width: 8, height: 800),
                     extent: CGRect(x: 0, y: 0, width: 1008, height: 800), leafID: 1, memberIDs: [1, 2], range: 100...900),
        slot: CGRect(x: 0, y: 0, width: 500, height: 800))
    private var press = ResizePress()

    private func scroll(_ phase: TrackpadScroll.Phase, _ x: CGFloat = 0, _ y: CGFloat = 0, starts: Bool = true) -> ResizePress.Step {
        press.scroll(TrackpadScroll(phase, CGSize(width: x, height: y)), at: at) { starts ? tile : nil }
    }

    func testAMouseDragResizes() {
        XCTAssertEqual(press.down(at: at) { tile }, .hold)
        XCTAssertEqual(press.drag(to: CGPoint(x: 501, y: 400)), .hold)
        XCTAssertEqual(press.drag(to: CGPoint(x: 510, y: 400)), .begin(tile, CGSize(width: 10, height: 0)))
        XCTAssertEqual(press.drag(to: CGPoint(x: 520, y: 405)), .move(CGSize(width: 20, height: 5)))
        XCTAssertEqual(press.up(at: CGPoint(x: 520, y: 405)), .end(CGSize(width: 20, height: 5)))
        XCTAssertTrue(press.isIdle)
    }

    func testAClickAndAPressElsewhereAreTheApps() {
        XCTAssertEqual(press.down(at: at) { tile }, .hold)
        XCTAssertEqual(press.up(at: at), .giveBack)
        XCTAssertEqual(press.down(at: at) { nil }, .pass)
        XCTAssertEqual(press.drag(to: .zero), .pass)
        XCTAssertEqual(press.up(at: .zero), .pass)
    }

    func testTwoPressedFingersThatSlideResize() {
        XCTAssertEqual(press.down(at: at) { tile }, .hold)
        // without the no-press setting too
        XCTAssertEqual(scroll(.began, 1, starts: false), .hold)
        XCTAssertEqual(scroll(.moved, 9), .begin(tile, CGSize(width: 10, height: 0)))
        XCTAssertEqual(scroll(.moved, -4, 2), .move(CGSize(width: 6, height: 2)))
        XCTAssertEqual(press.up(at: at), .end(CGSize(width: 6, height: 2)), "no click, so no menu")
        XCTAssertEqual(scroll(.moved, 5), .hold, "the fingers are still down")
        XCTAssertEqual(scroll(.ended), .hold)
        XCTAssertEqual(scroll(.momentum, 5), .hold)
        XCTAssertEqual(scroll(.momentumEnded), .hold)
        XCTAssertEqual(scroll(.began, 1, starts: false), .pass)
    }

    func testTwoFingersThatStopWhilePressedKeepTheDrag() {
        _ = press.down(at: at) { tile }
        _ = scroll(.began, 10)
        XCTAssertEqual(scroll(.ended), .hold)
        XCTAssertEqual(scroll(.began, 5), .move(CGSize(width: 15, height: 0)))
        XCTAssertEqual(press.up(at: at), .end(CGSize(width: 15, height: 0)))
    }

    func testTwoFingersResizeWithoutAPress() {
        XCTAssertEqual(scroll(.resting), .pass)
        XCTAssertEqual(scroll(.began, 0, 3), .hold)
        XCTAssertEqual(scroll(.moved, 0, 6), .begin(tile, CGSize(width: 0, height: 9)))
        XCTAssertEqual(scroll(.moved, 0, 6), .move(CGSize(width: 0, height: 15)))
        XCTAssertEqual(scroll(.ended), .end(CGSize(width: 0, height: 15)))
        XCTAssertEqual(scroll(.momentum, 0, 40), .hold, "the app must not coast")
        XCTAssertEqual(scroll(.momentumEnded), .hold)
        XCTAssertTrue(press.isIdle)
    }

    func testASlideThatIsNotOursGoesToTheApp() {
        for phase in [TrackpadScroll.Phase.began, .moved, .ended, .momentum, .momentumEnded] {
            XCTAssertEqual(scroll(phase, 20, starts: false), .pass)
        }
        // the key came down after the slide began
        XCTAssertEqual(scroll(.began, 20, starts: false), .pass)
        XCTAssertEqual(scroll(.moved, 20), .pass)
    }

    func testAPressAfterASmallSlideTakesItOver() {
        XCTAssertEqual(scroll(.began, 2), .hold)
        XCTAssertEqual(press.down(at: at) { nil }, .hold)
        XCTAssertEqual(press.up(at: at), .giveBack, "a plain two-finger click still opens the menu")

        _ = scroll(.began, 20)
        XCTAssertEqual(press.down(at: at) { nil }, .hold)
        XCTAssertEqual(scroll(.ended), .hold)
        XCTAssertEqual(press.up(at: at), .end(CGSize(width: 20, height: 0)))
    }

    func testACancelledOrLostSlideChangesNothing() {
        _ = scroll(.began, 20)
        XCTAssertEqual(scroll(.cancelled), .cancel)
        _ = scroll(.began, 20)
        XCTAssertEqual(scroll(.began, 20), .cancel)
        XCTAssertTrue(press.isIdle)
    }

    func testAnotherModifierLeavesThePressToTheApp() {
        XCTAssertTrue(DividerTap.isHyprAlone(.maskAlternate, hyprFlag: .maskAlternate))
        XCTAssertTrue(DividerTap.isHyprAlone([.maskAlphaShift, .maskNonCoalesced], hyprFlag: []), "Caps Lock")
        XCTAssertFalse(DividerTap.isHyprAlone([.maskAlternate, .maskShift], hyprFlag: .maskAlternate))
        XCTAssertFalse(DividerTap.isHyprAlone(.maskAlternate, hyprFlag: []))
    }

    func testScrollEventsAreReadByPhaseAndDirection() throws {
        let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 7, wheel2: -3, wheel3: 0))
        XCTAssertNil(TrackpadScroll(event, natural: true), "a mouse wheel")
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: 2)
        XCTAssertEqual(TrackpadScroll(event, natural: true), TrackpadScroll(.moved, CGSize(width: -3, height: 7)))
        XCTAssertEqual(TrackpadScroll(event, natural: false), TrackpadScroll(.moved, CGSize(width: 3, height: -7)))
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: 0)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 3)
        XCTAssertEqual(TrackpadScroll(event, natural: true)?.phase, .momentumEnded)
    }
}
