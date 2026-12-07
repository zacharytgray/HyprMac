import XCTest
@testable import HyprMac

// the red-flash and info pill: wraps to a narrow window, one line on a wide one
final class MessagePillLayoutTests: XCTestCase {
    private let text = FloatingAdmissionPolicy.notResizableTileMessage
    private var oneLineHeight: CGFloat {
        MessagePillLayout.size(of: MessagePillLayout.makeLabel("Hi"), maxWidth: 1000).text.height
    }

    func testWideWindowKeepsOneLine() {
        let maxWidth = MessagePillLayout.maxWidth(windowWidth: 1200, screenWidth: 1920)
        let size = MessagePillLayout.size(of: MessagePillLayout.makeLabel(text), maxWidth: maxWidth)
        XCTAssertEqual(size.text.height, oneLineHeight)
        XCTAssertLessThan(size.pill.width, maxWidth)
    }

    func testNarrowWindowWrapsInsideTheWindow() {
        // Calculator-sized
        let window: CGFloat = 230
        let maxWidth = MessagePillLayout.maxWidth(windowWidth: window, screenWidth: 1920)
        XCTAssertEqual(maxWidth, window - MessagePillLayout.margin * 2)
        let size = MessagePillLayout.size(of: MessagePillLayout.makeLabel(text), maxWidth: maxWidth)
        XCTAssertGreaterThanOrEqual(size.text.height, oneLineHeight * 2)
        XCTAssertLessThanOrEqual(size.pill.width, window - MessagePillLayout.margin * 2)
        XCTAssertEqual(size.pill.height, size.text.height + MessagePillLayout.padY * 2)
    }

    func testTinyWindowGetsTheMinimumWidth() {
        XCTAssertEqual(MessagePillLayout.maxWidth(windowWidth: 80, screenWidth: 1920),
                       MessagePillLayout.minWidth)
        let size = MessagePillLayout.size(of: MessagePillLayout.makeLabel(text),
                                          maxWidth: MessagePillLayout.minWidth)
        XCTAssertLessThanOrEqual(size.pill.width, MessagePillLayout.minWidth)
        XCTAssertGreaterThan(size.pill.width, 80)
    }

    func testScreenCapsTheWidth() {
        XCTAssertEqual(MessagePillLayout.maxWidth(windowWidth: 3000, screenWidth: 1000),
                       1000 - MessagePillLayout.margin * 2)
    }

    func testFrameIsCenteredOnTheWindow() {
        let window = NSRect(x: 100, y: 200, width: 230, height: 300)
        let f = MessagePillLayout.frame(size: CGSize(width: 200, height: 48), centeredOn: window,
                                        within: NSRect(x: 0, y: 0, width: 1920, height: 1080))
        XCTAssertEqual(f.midX, window.midX)
        XCTAssertEqual(f.midY, window.midY)
    }

    func testFrameStaysOnScreen() {
        let screen = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        // a tiny window at the left edge, pill wider than it
        let window = NSRect(x: 0, y: 500, width: 60, height: 60)
        let f = MessagePillLayout.frame(size: CGSize(width: 160, height: 64), centeredOn: window, within: screen)
        XCTAssertEqual(f.minX, MessagePillLayout.margin)
        XCTAssertEqual(f.midY, window.midY)
        XCTAssertTrue(screen.contains(f))
    }
}
