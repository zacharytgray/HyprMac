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

// while a swatch holds the panel it is a child of Settings, at its level,
// and stays up when HyprMac leaves the front. letting go puts it back.
@MainActor
final class ColorPanelAttachTests: XCTestCase {
    private var panel: NSPanel!
    private var settings: NSWindow!
    private var router: ColorPanelRouter!
    private let a = UUID()
    private let b = UUID()

    override func setUp() async throws {
        panel = NSPanel(contentRect: NSRect(x: -10000, y: -10000, width: 230, height: 400),
                        styleMask: [.titled, .utilityWindow], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        settings = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 760, height: 600),
                            styleMask: [.titled], backing: .buffered, defer: true)
        settings.isReleasedWhenClosed = false
        settings.level = Constants.interfaceWindowLevel
        let panel = panel!
        router = ColorPanelRouter(panel: { panel })
    }

    private var anchor: ColorPanelRouter.Anchor {
        .init(window: settings, swatch: NSRect(x: -9400, y: -9700, width: 42, height: 24))
    }

    func testOpeningAttachesThePanelAboveSettings() {
        router.open(for: a, color: .black, anchor: anchor) { _ in }
        XCTAssertTrue(panel.parent === settings)
        XCTAssertEqual(settings.childWindows?.contains(panel), true)
        XCTAssertEqual(panel.level, Constants.interfaceWindowLevel)
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertFalse(panel.isFloatingPanel)
    }

    func testReleaseDetachesAndRestoresThePanel() {
        router.open(for: a, color: .black, anchor: anchor) { _ in }
        router.release(a)
        XCTAssertNil(panel.parent)
        XCTAssertEqual(settings.childWindows?.contains(panel) ?? false, false)
        XCTAssertTrue(panel.hidesOnDeactivate)
        XCTAssertTrue(panel.isFloatingPanel)
        XCTAssertEqual(panel.level, .floating)
        XCTAssertFalse(panel.isVisible)
    }

    func testASecondSwatchKeepsThePanelsOwnSettingsForRelease() {
        router.open(for: a, color: .black, anchor: anchor) { _ in }
        router.open(for: b, color: .white, anchor: anchor) { _ in }
        router.release(a)
        XCTAssertTrue(panel.parent === settings, "an old row going away leaves the panel attached")
        router.release(b)
        XCTAssertNil(panel.parent)
        XCTAssertTrue(panel.hidesOnDeactivate)
        XCTAssertEqual(panel.level, .floating)
    }

    func testOpeningWithoutAnAnchorLeavesThePanelAlone() {
        router.open(for: a, color: .black) { _ in }
        XCTAssertNil(panel.parent)
        XCTAssertTrue(panel.hidesOnDeactivate)
        router.release(a)
        XCTAssertTrue(panel.isFloatingPanel)
    }
}

// the panel opens touching Settings, level with the swatch, so the pointer
// never crosses a tile on the way
final class ColorPanelPlacementTests: XCTestCase {
    private let visible = NSRect(x: 0, y: 0, width: 1920, height: 1055)
    private let size = NSSize(width: 230, height: 400)

    func testItOpensOnTheRightOfSettingsLevelWithTheSwatch() {
        let window = NSRect(x: 580, y: 200, width: 760, height: 612)
        let swatch = NSRect(x: 1280, y: 600, width: 42, height: 24)
        let frame = ColorPanelRouter.besideFrame(panel: size, window: window, swatch: swatch, visible: visible)
        XCTAssertEqual(frame.minX, window.maxX)
        XCTAssertEqual(frame.midY, swatch.midY)
        XCTAssertEqual(frame.size, size)
    }

    func testItOpensOnTheLeftWhenTheRightIsFull() {
        let window = NSRect(x: 1100, y: 200, width: 760, height: 612)
        let swatch = NSRect(x: 1800, y: 600, width: 42, height: 24)
        let frame = ColorPanelRouter.besideFrame(panel: size, window: window, swatch: swatch, visible: visible)
        XCTAssertEqual(frame.maxX, window.minX)
    }

    func testItStaysOnTheScreenWhenNeitherSideFits() {
        let window = NSRect(x: 100, y: 0, width: 1750, height: 1000)
        let swatch = NSRect(x: 1800, y: 20, width: 42, height: 24)
        let frame = ColorPanelRouter.besideFrame(panel: size, window: window, swatch: swatch, visible: visible)
        XCTAssertEqual(frame.maxX, visible.maxX)
        XCTAssertEqual(frame.minY, visible.minY)
    }

    func testOnlyAMoveByTheUserCounts() {
        let placed = (frame: NSRect(x: 1340, y: 412, width: 230, height: 400), offset: NSPoint(x: 760, y: 212))
        let window = NSRect(x: 580, y: 200, width: 760, height: 612)
        XCTAssertFalse(ColorPanelRouter.userMoved(panel: placed.frame, window: window, placed: placed))
        // Settings dragged with the panel attached: the panel came along
        let moved = window.offsetBy(dx: -100, dy: 50)
        XCTAssertFalse(ColorPanelRouter.userMoved(panel: placed.frame.offsetBy(dx: -100, dy: 50),
                                                  window: moved, placed: placed))
        // Settings dragged while the panel was closed: the panel is where it was put
        XCTAssertFalse(ColorPanelRouter.userMoved(panel: placed.frame, window: moved, placed: placed))
        XCTAssertTrue(ColorPanelRouter.userMoved(panel: placed.frame.offsetBy(dx: 300, dy: 0),
                                                 window: window, placed: placed))
    }
}
