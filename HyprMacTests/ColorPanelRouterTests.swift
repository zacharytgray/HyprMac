import AppKit
import XCTest
@testable import HyprMac

// the Appearance swatches share one color panel. the swatch that opened it
// last gets its changes, and a swatch that went away gets nothing.
@MainActor
final class ColorPanelRouterTests: XCTestCase {
    private var router: ColorPanelRouter!
    private let a = UUID()
    private let b = UUID()
    private var gotA: [NSColor] = []
    private var gotB: [NSColor] = []

    override func setUp() async throws {
        router = ColorPanelRouter(panel: { nil })
        gotA = []
        gotB = []
    }

    func testTheOpeningSwatchGetsChanges() {
        router.open(for: a, color: .black) { self.gotA.append($0) }
        router.deliver(.red)
        router.deliver(.blue)
        XCTAssertEqual(router.owner, a)
        XCTAssertEqual(gotA, [.red, .blue])
    }

    func testAnotherSwatchTakesOver() {
        router.open(for: a, color: .black) { self.gotA.append($0) }
        router.deliver(.red)
        router.open(for: b, color: .white) { self.gotB.append($0) }
        router.deliver(.green)
        XCTAssertEqual(router.owner, b)
        XCTAssertEqual(gotA, [.red])
        XCTAssertEqual(gotB, [.green])
    }

    func testAnOldSwatchGoingAwayKeepsTheNewOwner() {
        router.open(for: a, color: .black) { self.gotA.append($0) }
        router.open(for: b, color: .white) { self.gotB.append($0) }
        router.release(a)
        router.deliver(.green)
        XCTAssertEqual(router.owner, b)
        XCTAssertEqual(gotB, [.green])
    }

    func testNoSwatchGetsChangesAfterTheOwnerGoesAway() {
        router.open(for: a, color: .black) { self.gotA.append($0) }
        router.release(a)
        router.deliver(.red)
        XCTAssertNil(router.owner)
        XCTAssertEqual(gotA, [])
    }
}
