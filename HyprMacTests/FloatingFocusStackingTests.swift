import Cocoa
import XCTest
@testable import HyprMac

// injected window lists only. none of this proves what macOS does with
// z-order or key focus; that needs the live test on the laptop.

private let frontPID: pid_t = 100
private let otherPID: pid_t = 200
private let ownPID: pid_t = 999

private func win(_ id: CGWindowID, pid: pid_t = frontPID, layer: Int = 0,
                 _ rect: CGRect, alpha: CGFloat = 1) -> StackedWindow {
    StackedWindow(windowID: id, ownerPID: pid, layer: layer, bounds: rect, alpha: alpha)
}

final class WindowStackingTests: XCTestCase {
    func testDecodesWindowServerAndSwiftNumbers() {
        let raw: [[String: Any]] = [
            [kCGWindowNumber as String: NSNumber(value: 7), kCGWindowOwnerPID as String: NSNumber(value: 42),
             kCGWindowLayer as String: NSNumber(value: 101), kCGWindowAlpha as String: NSNumber(value: 0.5),
             kCGWindowBounds as String: CGRect(x: 1, y: 2, width: 30, height: 40).dictionaryRepresentation],
            [kCGWindowNumber as String: CGWindowID(8)],
            [kCGWindowOwnerPID as String: 3],
        ]

        let decoded = WindowStacking.decode(raw)

        XCTAssertEqual(decoded, [
            StackedWindow(windowID: 7, ownerPID: 42, layer: 101,
                          bounds: CGRect(x: 1, y: 2, width: 30, height: 40), alpha: 0.5),
            StackedWindow(windowID: 8, ownerPID: 0, layer: 0, bounds: nil, alpha: 1),
        ])
    }

    func testLayerConstantsMatchTheWindowServer() {
        XCTAssertEqual(WindowStacking.popUpMenuLayer, 101)
        XCTAssertEqual(WindowStacking.statusLayer, 25)
        XCTAssertEqual(WindowStacking.mainMenuLayer, 24)
        XCTAssertEqual(WindowStacking.dockLayer, 20)
    }

    func testOnlyTheFrontmostAppsMenuLevelWindowCountsAsAnOpenPopup() {
        let tile = win(1, CGRect(x: 0, y: 0, width: 800, height: 800))
        let menu = win(2, layer: 101, CGRect(x: 10, y: 30, width: 200, height: 300))
        let status = win(3, layer: 25, CGRect(x: 900, y: 0, width: 30, height: 24))
        let panel = win(4, layer: 3, CGRect(x: 400, y: 400, width: 200, height: 200))
        let banner = win(5, pid: otherPID, layer: 101, CGRect(x: 1200, y: 40, width: 300, height: 80))
        let hidden = win(6, layer: 101, CGRect(x: 10, y: 30, width: 200, height: 300), alpha: 0)
        let ours = win(7, pid: ownPID, layer: 101, CGRect(x: 0, y: 0, width: 300, height: 300))

        func popup(_ windows: [StackedWindow], front: pid_t? = frontPID) -> CGWindowID? {
            WindowStacking.openPopup(in: windows, frontmostPID: front, ownPID: ownPID)?.windowID
        }

        XCTAssertEqual(popup([menu, tile]), 2)
        XCTAssertNil(popup([status, panel, tile]), "status items and floating panels stay open for good")
        XCTAssertNil(popup([banner, tile]), "another app's banner must not freeze focus")
        XCTAssertNil(popup([hidden, tile]))
        XCTAssertNil(popup([ours, tile], front: ownPID))
        XCTAssertNil(popup([menu, tile], front: nil))
    }

    func testOnlyAnUnmanagedWindowOfTheAppInFrontOfItsTileCountsAsItsPopup() {
        let tile = win(1, CGRect(x: 0, y: 0, width: 800, height: 800))
        let rect = CGRect(x: 500, y: 60, width: 320, height: 200)

        func counts(_ windows: [StackedWindow]) -> Bool {
            WindowStacking.hasUnmanagedWindow(over: 1, pid: frontPID, managed: [1, 2], in: windows)
        }

        XCTAssertTrue(counts([win(9, rect), tile]))
        XCTAssertFalse(counts([tile, win(9, rect)]), "behind the tile")
        XCTAssertFalse(counts([win(2, rect), tile]), "managed")
        XCTAssertFalse(counts([win(9, pid: otherPID, rect), tile]), "another app's")
        XCTAssertFalse(counts([win(9, layer: 3, rect), tile]), "a floating panel")
        XCTAssertFalse(counts([win(9, rect, alpha: 0), tile]), "invisible")
        XCTAssertFalse(counts([win(9, CGRect(x: 0, y: 778, width: 400, height: 22)), tile]), "the link status bubble")
    }

    func testHitTestStopsAtTheFrontAppsRaisedWindows() {
        let menu = win(2, layer: 101, CGRect(x: 0, y: 0, width: 300, height: 300))
        let panel = win(4, layer: 3, CGRect(x: 0, y: 0, width: 300, height: 300))
        let floater = win(10, pid: otherPID, CGRect(x: 0, y: 0, width: 400, height: 400))
        let tile = win(11, CGRect(x: 0, y: 0, width: 800, height: 800))
        let point = CGPoint(x: 100, y: 100)

        XCTAssertEqual(WindowStacking.hitTest(point, in: [menu, floater, tile],
                                              frontmostPID: frontPID, ownPID: ownPID), .blocked(menu))
        XCTAssertEqual(WindowStacking.hitTest(point, in: [panel, tile],
                                              frontmostPID: frontPID, ownPID: ownPID), .blocked(panel))
        XCTAssertEqual(WindowStacking.hitTest(CGPoint(x: 500, y: 500), in: [menu, floater, tile],
                                              frontmostPID: frontPID, ownPID: ownPID), .window(11))
    }

    func testHitTestStillLooksThroughOtherAppsOverlaysAndOurOwnPanels() {
        let overlay = win(2, pid: otherPID, layer: 101, CGRect(x: 0, y: 0, width: 2000, height: 2000))
        let border = win(3, pid: ownPID, layer: 3, CGRect(x: 0, y: 0, width: 2000, height: 2000))
        let dock = win(4, pid: otherPID, layer: 20, CGRect(x: 0, y: 0, width: 2000, height: 2000))
        let tile = win(11, CGRect(x: 0, y: 0, width: 800, height: 800))

        XCTAssertEqual(WindowStacking.hitTest(CGPoint(x: 100, y: 100), in: [overlay, border, dock, tile],
                                              frontmostPID: frontPID, ownPID: ownPID), .window(11))
    }

    func testFloatersAboveATargetMustOverlapAndBeInFront() {
        let covering = win(10, pid: otherPID, CGRect(x: 100, y: 100, width: 300, height: 300))
        let target = win(11, CGRect(x: 0, y: 0, width: 800, height: 800))
        let beside = win(12, pid: otherPID, CGRect(x: 804, y: 0, width: 300, height: 300))
        let behind = win(13, pid: otherPID, CGRect(x: 200, y: 200, width: 300, height: 300))
        let status = win(14, pid: otherPID, layer: 25, CGRect(x: 100, y: 100, width: 300, height: 300))

        let above = WindowStacking.floaters(above: 11, among: [10, 12, 13, 14],
                                            in: [status, covering, beside, target, behind])

        XCTAssertEqual(above.map(\.windowID), [10],
                       "a floater beside the tile, behind it, or on a layer no floater uses is not at risk")
    }

    // a quick look preview while its app is active: floating level, layer 3
    func testAManagedFloaterAtTheFloatingLevelCoversATile() {
        let panel = win(10, pid: otherPID, layer: 3, CGRect(x: 100, y: 100, width: 300, height: 300))
        let tile = win(11, CGRect(x: 0, y: 0, width: 800, height: 800))

        XCTAssertEqual(WindowStacking.floaters(above: 11, among: [10], in: [panel, tile]).map(\.windowID), [10])
        XCTAssertEqual(WindowStacking.floaters(above: 11, among: [], in: [panel, tile]), [],
                       "an unmanaged floating-level window is none of our business")
    }

    func testAFloaterDroppedBackToLayerZeroStillCounts() {
        let panel = win(10, pid: otherPID, CGRect(x: 100, y: 100, width: 300, height: 300))
        let tile = win(11, CGRect(x: 0, y: 0, width: 800, height: 800))

        XCTAssertEqual(WindowStacking.floaters(above: 11, among: [10], in: [panel, tile]).map(\.windowID), [10])
        XCTAssertEqual(WindowStacking.floaters(below: 11, among: [10], in: [tile, panel]).map(\.windowID), [10])
    }

    func testHoveringAManagedFloaterAtTheFloatingLevelHitsIt() {
        // messages is in front with its quick look preview raised over a safari tile
        let panel = win(10, pid: frontPID, layer: 3, CGRect(x: 100, y: 100, width: 300, height: 300))
        let tile = win(11, pid: otherPID, CGRect(x: 0, y: 0, width: 800, height: 800))
        let point = CGPoint(x: 200, y: 200)

        XCTAssertEqual(WindowStacking.hitTest(point, in: [panel, tile], frontmostPID: frontPID,
                                              ownPID: ownPID, managedFloaters: [10]), .window(10))
        XCTAssertEqual(WindowStacking.hitTest(point, in: [panel, tile], frontmostPID: frontPID,
                                              ownPID: ownPID), .blocked(panel),
                       "an unmanaged panel of the front app still blocks hovering through it")
        XCTAssertEqual(WindowStacking.hitTest(point, in: [panel, tile], frontmostPID: otherPID,
                                              ownPID: ownPID), .window(11),
                       "another app's unmanaged panel is still looked through")
    }

    func testOverlayPanelsAreHiddenFromScreenCapture() {
        let panel = ClickThroughPanel(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
                                      styleMask: [.borderless, .nonactivatingPanel],
                                      backing: .buffered, defer: true)
        XCTAssertEqual(panel.sharingType, .none)
    }

    func testClickThroughRaisedWindowOfFrontAppDoesNotBlock() {
        let point = CGPoint(x: 100, y: 100)
        let frontPID: pid_t = 10
        let overlay = StackedWindow(windowID: 5, ownerPID: frontPID, layer: 26,
                                    bounds: CGRect(x: 0, y: 0, width: 3440, height: 1440))
        let tile = StackedWindow(windowID: 6, ownerPID: frontPID,
                                 bounds: CGRect(x: 0, y: 0, width: 800, height: 800))

        XCTAssertEqual(WindowStacking.hitTest(point, in: [overlay, tile], frontmostPID: frontPID,
                                              ownPID: 1, mouseTarget: { _ in 6 }),
                       .window(6), "the window server gives the click to the tile below")
        XCTAssertEqual(WindowStacking.hitTest(point, in: [overlay, tile], frontmostPID: frontPID,
                                              ownPID: 1, mouseTarget: { _ in 5 }),
                       .blocked(overlay), "a raised window that takes the click still blocks")
        XCTAssertEqual(WindowStacking.hitTest(point, in: [overlay, tile], frontmostPID: frontPID,
                                              ownPID: 1, mouseTarget: { _ in 0 }),
                       .blocked(overlay), "no answer from the window server keeps it blocking")
        XCTAssertEqual(WindowStacking.hitTest(point, in: [overlay, tile], frontmostPID: frontPID,
                                              ownPID: 1, mouseTarget: { _ in 99 }),
                       .blocked(overlay), "a target the list does not show keeps it blocking")
    }

    func testAFloaterAtTheFloatingLevelKeepsItsWholeCutout() {
        let tileA = CGRect(x: 0, y: 0, width: 400, height: 400)
        let panel = CGRect(x: 300, y: 100, width: 200, height: 200)
        let windows = [win(10, pid: otherPID, layer: 3, panel), win(1, tileA)]

        XCTAssertEqual(WindowStacking.occluders(ofFloaters: [10: panel], covers: [1: tileA], in: windows), [:],
                       "at the floating level it is above every tile")
        // its app deactivated, it dropped to layer 0, and the tile came up over it
        let dropped = [win(1, tileA), win(10, pid: otherPID, panel)]
        XCTAssertEqual(WindowStacking.occluders(ofFloaters: [10: panel], covers: [1: tileA], in: dropped),
                       [10: [tileA]])
    }

    func testFloatersBelowATileAreTheOnesAClickBuried() {
        let tile = win(11, CGRect(x: 0, y: 0, width: 800, height: 800))
        let buried = win(10, pid: otherPID, CGRect(x: 100, y: 100, width: 300, height: 300))
        let above = win(12, pid: otherPID, CGRect(x: 200, y: 200, width: 300, height: 300))
        let beside = win(13, pid: otherPID, CGRect(x: 804, y: 0, width: 300, height: 300))
        let hidden = win(14, pid: otherPID, CGRect(x: 100, y: 100, width: 300, height: 300), alpha: 0)

        let below = WindowStacking.floaters(below: 11, among: [10, 12, 13, 14],
                                            in: [above, tile, beside, buried, hidden])

        XCTAssertEqual(below.map(\.windowID), [10])
    }

    // two tiles side by side; the floater straddles the gap between them
    private let tileA = CGRect(x: 0, y: 0, width: 400, height: 400)
    private let tileB = CGRect(x: 408, y: 0, width: 400, height: 400)
    private let straddler = CGRect(x: 300, y: 100, width: 200, height: 200)

    func testAFloaterInFrontOfEveryTileHasNoOccluders() {
        let windows = [win(10, pid: otherPID, straddler), win(1, tileA), win(2, tileB)]

        let occluders = WindowStacking.occluders(ofFloaters: [10: straddler],
                                                 covers: [1: tileA, 2: tileB], in: windows)

        XCTAssertEqual(occluders, [:])
    }

    func testAFloaterATileBuriedIsOccludedByThatTile() {
        let inside = CGRect(x: 100, y: 100, width: 200, height: 200)
        let windows = [win(1, tileA), win(10, pid: otherPID, inside), win(2, tileB)]

        let occluders = WindowStacking.occluders(ofFloaters: [10: inside],
                                                 covers: [1: tileA, 2: tileB], in: windows)

        XCTAssertEqual(occluders, [10: [tileA]])
    }

    func testAFloaterHalfBuriedAcrossTwoTilesIsOccludedOnlyByTheClickedOne() {
        // the user clicked tile A; B is still behind the floater
        let windows = [win(1, tileA), win(10, pid: otherPID, straddler), win(2, tileB)]

        let occluders = WindowStacking.occluders(ofFloaters: [10: straddler],
                                                 covers: [1: tileA, 2: tileB], in: windows)

        XCTAssertEqual(occluders, [10: [tileA]])
    }

    func testBothTilesClickedOccludeTheFloaterFrontToBack() {
        let windows = [win(2, tileB), win(1, tileA), win(10, pid: otherPID, straddler)]

        let occluders = WindowStacking.occluders(ofFloaters: [10: straddler],
                                                 covers: [1: tileA, 2: tileB], in: windows)

        XCTAssertEqual(occluders, [10: [tileB, tileA]])
    }

    func testAFloaterTheListDoesNotShowKeepsItsWholeCutout() {
        let windows = [win(1, tileA), win(2, tileB)]

        let occluders = WindowStacking.occluders(ofFloaters: [10: straddler],
                                                 covers: [1: tileA, 2: tileB], in: windows)

        XCTAssertEqual(occluders, [:])
    }

    // Settings or the Colors panel takes the click there; our click-through
    // chrome (borders, dim) never does, so it is never one
    func testOurOwnWindowCountsOnlyWhereItTakesTheClick() {
        let settings = win(70, pid: ownPID, layer: 4, CGRect(x: 500, y: 200, width: 760, height: 600))
        let dim = win(3, pid: ownPID, layer: 3, CGRect(x: 0, y: 0, width: 2000, height: 2000))
        let tile = win(11, CGRect(x: 0, y: 0, width: 800, height: 800))
        let list = [settings, dim, tile]
        let point = CGPoint(x: 600, y: 300)

        XCTAssertEqual(WindowStacking.ownWindow(at: point, in: list, ownPID: ownPID,
                                                mouseTarget: { _ in 70 }), settings)
        XCTAssertNil(WindowStacking.ownWindow(at: point, in: list, ownPID: ownPID,
                                              mouseTarget: { _ in 11 }))
        XCTAssertNil(WindowStacking.ownWindow(at: point, in: [dim, tile], ownPID: ownPID,
                                              mouseTarget: { _ in 11 }))
        var asked = false
        XCTAssertNil(WindowStacking.ownWindow(at: CGPoint(x: 100, y: 100), in: [settings, tile], ownPID: ownPID,
                                              mouseTarget: { _ in asked = true; return 11 }))
        XCTAssertFalse(asked, "no window of ours under the point, so the window server isn't asked")
        XCTAssertNil(WindowStacking.ownWindow(at: point, in: list, ownPID: ownPID, mouseTarget: nil))
    }
}

// the dim path math, without panels, so it runs headless
final class FloaterCutoutPathTests: XCTestCase {
    private let tileA = NSRect(x: 0, y: 0, width: 400, height: 400)
    private let tileB = NSRect(x: 408, y: 0, width: 400, height: 400)
    private let straddler = NSRect(x: 300, y: 100, width: 200, height: 200)
    private let overA = CGPoint(x: 350, y: 200)
    private let overB = CGPoint(x: 450, y: 200)

    private func path(_ tile: NSRect, _ holes: [DimmingOverlay.FloaterHole]) -> CGPath {
        DimmingOverlay.dimPath(tile, radius: 10, focused: nil, floaters: holes, holeRadius: 10)
    }

    func testAFloaterInFrontCutsBothTiles() {
        let hole = DimmingOverlay.FloaterHole(rect: straddler)

        XCTAssertFalse(path(tileA, [hole]).contains(overA))
        XCTAssertFalse(path(tileB, [hole]).contains(overB))
        XCTAssertTrue(path(tileA, [hole]).contains(CGPoint(x: 100, y: 200)), "the rest of A stays dim")
    }

    func testAFullyBuriedFloaterCutsNothing() {
        let inside = NSRect(x: 100, y: 100, width: 200, height: 200)
        let hole = DimmingOverlay.FloaterHole(rect: inside, occluders: [tileA])

        XCTAssertNil(hole.path(radius: 10))
        XCTAssertTrue(path(tileA, [hole]).contains(CGPoint(x: 200, y: 200)))
    }

    func testAHalfBuriedFloaterCutsOnlyTheTileItIsInFrontOf() {
        // A was clicked and now covers the floater's left half
        let hole = DimmingOverlay.FloaterHole(rect: straddler, occluders: [tileA])

        XCTAssertTrue(path(tileA, [hole]).contains(overA), "no bright hole left on the clicked tile")
        XCTAssertFalse(path(tileB, [hole]).contains(overB), "the floater still shows over B")
    }

    func testBothTilesClickedLeaveNoHoleAnywhere() {
        let hole = DimmingOverlay.FloaterHole(rect: straddler, occluders: [tileA, tileB])

        XCTAssertTrue(path(tileA, [hole]).contains(overA))
        XCTAssertTrue(path(tileB, [hole]).contains(overB))
    }

    func testTheFocusedTileIsStillCarvedOut() {
        let dimmed = DimmingOverlay.dimPath(tileA, radius: 10, focused: NSRect(x: 350, y: 0, width: 50, height: 400),
                                            floaters: [], holeRadius: 10)

        XCTAssertFalse(dimmed.contains(CGPoint(x: 375, y: 200)))
        XCTAssertTrue(dimmed.contains(CGPoint(x: 100, y: 200)))
    }
}

final class RaiseBehindThrottleTests: XCTestCase {
    private let pair = RaiseBehindThrottle.Pair(floater: 12, tile: 11)

    func testAnIneffectiveRaiseBlocksThePairUntilTheCooldownEnds() {
        var throttle = RaiseBehindThrottle()
        XCTAssertEqual(throttle.decide(pair, now: 0), .raise)
        throttle.noteIneffective(pair, now: 0.05)

        guard case .coolingDown(reason: "ineffective", _) = throttle.decide(pair, now: 5) else {
            return XCTFail("expected the pair to cool down")
        }
        XCTAssertEqual(throttle.decide(pair, now: 0.05 + throttle.ineffectiveCooldown + 0.01), .raise)
    }

    func testABurstOfRaisesCoolsDownAndOtherPairsStayFree() {
        var throttle = RaiseBehindThrottle()
        for step in 0..<throttle.burstLimit {
            XCTAssertEqual(throttle.decide(pair, now: Double(step) * 0.5), .raise)
        }

        XCTAssertEqual(throttle.decide(pair, now: 2.1),
                       .cooldownStarted(reason: "burst", duration: throttle.burstCooldown))
        XCTAssertEqual(throttle.decide(RaiseBehindThrottle.Pair(floater: 12, tile: 13), now: 2.1), .raise)
    }
}

final class TiledFocusRouterTests: XCTestCase {
    func testFloatersGoBackUpBeforeTheTargetLifts() {
        let router = TiledFocusRouter()
        var steps: [String] = []
        router.noteActivation = { steps.append("note \($0)") }
        router.raiseFloatersBeforeFocus = { steps.append("floaters for \($0.windowID)") }
        router.usualFocus = { w, fallback in steps.append("focus \(w.windowID) \(fallback.rawValue)") }
        router.liftOverFloaters = { steps.append("lift \($0.windowID)") }

        router.focus(makeWindow(id: 11, pid: 100), reason: "ffm", fallback: .activateAndClick)

        XCTAssertEqual(steps, ["note 100", "floaters for 11", "focus 11 activate+click", "lift 11"],
                       "in that order, or the floater pops over the window taking focus")
    }
}

final class MouseTrackingPopupTests: XCTestCase {
    private var windows: [StackedWindow] = []
    private var focused: [CGWindowID] = []
    private var last: CGWindowID = 11

    private let tiled = makeWindow(id: 11, pid: frontPID)
    private let floating = makeWindow(id: 12, pid: otherPID)
    private let otherTile = makeWindow(id: 13, pid: otherPID)

    private func makeTracker(cursor: CGPoint) -> MouseTrackingManager {
        let tracker = MouseTrackingManager()
        tracker.isFocusFollowsMouseEnabled = { true }
        tracker.primaryScreenHeight = { 1000 }
        // NS y is bottom-left; cursor is given in CG coordinates
        tracker.mouseLocationNS = { CGPoint(x: cursor.x, y: 1000 - cursor.y) }
        tracker.hoverThrottleInterval = { 0 }
        tracker.readWindowList = { [unowned self] in self.windows }
        tracker.frontmostPID = { frontPID }
        tracker.ownPID = ownPID
        tracker.floatingWindowIDs = { [12] }
        tracker.isWindowVisible = { $0 == 12 }
        tracker.cachedWindow = { [unowned self] in
            [11: self.tiled, 12: self.floating, 13: self.otherTile][$0]
        }
        tracker.tiledPositions = {
            [11: CGRect(x: 0, y: 0, width: 800, height: 1000),
             13: CGRect(x: 808, y: 0, width: 800, height: 1000)]
        }
        tracker.lastFocusedID = { [unowned self] in self.last }
        tracker.recordFocus = { [unowned self] id, _ in self.last = id }
        tracker.onFocusForFFM = { [unowned self] in self.focused.append($0.windowID) }
        return tracker
    }

    // HyprMac's menu bar panel over a tile: the hit test skips our own
    // windows, so hover used to focus the tile under the panel and post its
    // synthetic click. open, nothing moves; closed, hover works again
    func testHyprMacsOwnPanelPausesHoverFocusUntilItCloses() {
        windows = [
            win(80, pid: ownPID, layer: 101, CGRect(x: 1000, y: 0, width: 320, height: 400)),
            win(11, CGRect(x: 0, y: 0, width: 800, height: 1000)),
            win(13, pid: otherPID, CGRect(x: 808, y: 0, width: 800, height: 1000)),
        ]
        var open = true
        let tracker = makeTracker(cursor: CGPoint(x: 1100, y: 200))
        tracker.isOwnUIOpen = { open }

        tracker.handleMouseMove()
        tracker.refocusUnderCursor()
        XCTAssertEqual(focused, [])
        XCTAssertEqual(last, 11)

        open = false
        tracker.handleMouseMove()
        XCTAssertEqual(focused, [13])
    }

    func testAPanelThatWasNeverShownIsNotOpen() {
        let tracker = OwnPanelTracker()
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        tracker.track(panel)
        tracker.track(panel)
        XCTAssertFalse(tracker.isAnyOpen)
    }

    func testAMenuOverAFloaterDoesNotHandTheFloaterFocus() {
        // chrome (front) has a bookmark folder open that hangs over a floater
        windows = [
            win(90, layer: 101, CGRect(x: 100, y: 100, width: 250, height: 500)),
            win(12, pid: otherPID, CGRect(x: 150, y: 300, width: 400, height: 400)),
            win(11, CGRect(x: 0, y: 0, width: 800, height: 1000)),
            win(13, pid: otherPID, CGRect(x: 808, y: 0, width: 800, height: 1000)),
        ]
        let tracker = makeTracker(cursor: CGPoint(x: 200, y: 400))

        tracker.handleMouseMove()

        XCTAssertEqual(focused, [])
        XCTAssertEqual(last, 11)
    }

    func testAnOpenMenuPausesHoverFocusEverywhereUntilItCloses() {
        windows = [
            win(90, layer: 101, CGRect(x: 100, y: 100, width: 250, height: 500)),
            win(11, CGRect(x: 0, y: 0, width: 800, height: 1000)),
            win(13, pid: otherPID, CGRect(x: 808, y: 0, width: 800, height: 1000)),
        ]
        var time: CFAbsoluteTime = 100
        let tracker = makeTracker(cursor: CGPoint(x: 1200, y: 500))
        tracker.now = { time }

        tracker.handleMouseMove()
        XCTAssertEqual(focused, [], "the pointer wandered off the menu; it must stay open")

        windows.removeFirst()
        time += 1
        tracker.handleMouseMove()
        XCTAssertEqual(focused, [13])
    }

    func testAMenuLevelWindowThatNeverClosesStopsPausingHover() {
        windows = [
            win(90, layer: 101, CGRect(x: 100, y: 100, width: 250, height: 500)),
            win(11, CGRect(x: 0, y: 0, width: 800, height: 1000)),
            win(13, pid: otherPID, CGRect(x: 808, y: 0, width: 800, height: 1000)),
        ]
        var time: CFAbsoluteTime = 100
        let tracker = makeTracker(cursor: CGPoint(x: 1200, y: 500))
        tracker.now = { time }

        tracker.handleMouseMove()
        time += MouseTrackingManager.popupPauseLimit - 1
        tracker.handleMouseMove()
        XCTAssertEqual(focused, [])

        time += 2
        tracker.handleMouseMove()
        XCTAssertEqual(focused, [13])
    }

    func testEveryPopupGuardIgnoresAMenuLevelWindowThatNeverCloses() {
        windows = [
            win(90, layer: 101, CGRect(x: 100, y: 100, width: 250, height: 500)),
            win(11, CGRect(x: 0, y: 0, width: 800, height: 1000)),
        ]
        var time: CFAbsoluteTime = 100
        let tracker = makeTracker(cursor: CGPoint(x: 1200, y: 500))
        tracker.now = { time }

        XCTAssertEqual(tracker.openPopup(maxAge: 0)?.windowID, 90)
        time += MouseTrackingManager.popupPauseLimit + 1
        XCTAssertNil(tracker.openPopup(maxAge: 0))
        XCTAssertNil(tracker.livePopup(in: windows, frontmostPID: frontPID))

        // a new menu opened in front of it still counts
        windows.insert(win(91, layer: 101, CGRect(x: 300, y: 100, width: 250, height: 500)), at: 0)
        XCTAssertEqual(tracker.openPopup(maxAge: 0)?.windowID, 91)
    }

    func testAPressDropsTheCachedList() {
        windows = [win(11, CGRect(x: 0, y: 0, width: 800, height: 1000)),
                   win(13, pid: otherPID, CGRect(x: 808, y: 0, width: 800, height: 1000))]
        let time: CFAbsoluteTime = 100
        let tracker = makeTracker(cursor: CGPoint(x: 1200, y: 500))
        tracker.now = { time }
        _ = tracker.stackedWindows()

        windows.insert(win(90, layer: 101, CGRect(x: 100, y: 100, width: 250, height: 500)), at: 0)
        XCTAssertNil(tracker.openPopup(), "still inside the cache age")
        tracker.invalidateWindowListCache()
        XCTAssertEqual(tracker.openPopup()?.windowID, 90)
    }

    func testHoverReachesAManagedFloaterAtTheFloatingLevel() {
        // the front app's quick look preview, raised to layer 3, over tile 11
        windows = [
            win(12, layer: 3, CGRect(x: 150, y: 300, width: 400, height: 400)),
            win(11, CGRect(x: 0, y: 0, width: 800, height: 1000)),
        ]
        let tracker = makeTracker(cursor: CGPoint(x: 200, y: 400))

        tracker.handleMouseMove()

        XCTAssertEqual(focused, [12])
    }

    func testHoverStillStopsAtAnUnmanagedPanelOfTheFrontApp() {
        windows = [
            win(40, layer: 3, CGRect(x: 150, y: 300, width: 400, height: 400)),
            win(13, pid: otherPID, CGRect(x: 0, y: 0, width: 800, height: 1000)),
        ]
        let tracker = makeTracker(cursor: CGPoint(x: 200, y: 400))

        tracker.handleMouseMove()

        XCTAssertEqual(focused, [], "hovering the panel must not focus the tile under it")
    }

    // #114: Outlook's text color grid floats as a fixed-size window on the
    // normal layer, under the pointer as it leaves the dropdown button.
    // focusing it (AX main write, synthetic click) closed it
    func testHoverLeavesAnAppsPopupAlone() {
        windows = [
            win(12, CGRect(x: 40, y: 140, width: 230, height: 250)),
            win(11, CGRect(x: 0, y: 0, width: 800, height: 1000)),
        ]
        let tracker = makeTracker(cursor: CGPoint(x: 100, y: 150))
        tracker.isPopupWindow = { $0 == 12 }

        tracker.handleMouseMove()

        XCTAssertEqual(focused, [], "focusing the pop-up closes it")
        XCTAssertEqual(last, 11, "the tile under it keeps the focus record")
        XCTAssertEqual(tracker.blockedReason, "pop-up 12 on top")
    }

    func testHoverStillFocusesAFloaterThatIsNotAPopup() {
        windows = [
            win(12, CGRect(x: 40, y: 140, width: 230, height: 250)),
            win(11, CGRect(x: 0, y: 0, width: 800, height: 1000)),
        ]
        let tracker = makeTracker(cursor: CGPoint(x: 100, y: 150))
        tracker.isPopupWindow = { $0 == 99 }

        tracker.handleMouseMove()

        XCTAssertEqual(focused, [12])
    }

    func testAPopupOverAnotherTileDoesNotHandThatTileFocus() {
        windows = [
            win(12, CGRect(x: 900, y: 300, width: 230, height: 250)),
            win(13, pid: otherPID, CGRect(x: 808, y: 0, width: 800, height: 1000)),
            win(11, CGRect(x: 0, y: 0, width: 800, height: 1000)),
        ]
        let tracker = makeTracker(cursor: CGPoint(x: 1000, y: 400))
        tracker.isPopupWindow = { $0 == 12 }

        tracker.handleMouseMove()

        XCTAssertEqual(focused, [], "the tile under the pop-up is not the target either")
    }

    /// the refocus after a click would refocus the tile under an unmanaged
    /// window, and so close the pop-up. it stops at the floater instead
    func testRefocusLeavesAPopupOverATileAlone() {
        windows = [
            win(12, CGRect(x: 900, y: 300, width: 230, height: 250)),
            win(13, pid: otherPID, CGRect(x: 808, y: 0, width: 800, height: 1000)),
            win(11, CGRect(x: 0, y: 0, width: 800, height: 1000)),
        ]
        let tracker = makeTracker(cursor: CGPoint(x: 1000, y: 400))
        tracker.isPopupWindow = { $0 == 12 }

        tracker.refocusUnderCursor(afterMouseUp: true)

        XCTAssertEqual(focused, [])
        XCTAssertEqual(last, 11)
    }

    // Settings over a tile, with the Colors panel beside it. hover crossing
    // them, and the refocus after a click in them, used to focus the tile
    // underneath: its app came to the front and the panel hid
    func testHoverAndClicksStopAtOurOwnWindows() {
        windows = [
            win(71, pid: ownPID, layer: 4, CGRect(x: 1340, y: 300, width: 230, height: 400)),
            win(70, pid: ownPID, layer: 4, CGRect(x: 580, y: 200, width: 760, height: 600)),
            win(11, CGRect(x: 0, y: 0, width: 800, height: 1000)),
            win(13, pid: otherPID, CGRect(x: 808, y: 0, width: 800, height: 1000)),
        ]
        var cursor = CGPoint(x: 1000, y: 400)
        let tracker = makeTracker(cursor: .zero)
        tracker.mouseLocationNS = { CGPoint(x: cursor.x, y: 1000 - cursor.y) }
        tracker.mouseTargetAt = { [unowned self] point in
            self.windows.first { $0.bounds?.contains(point) ?? false }?.windowID ?? 0
        }

        tracker.handleMouseMove()
        tracker.refocusUnderCursor(afterMouseUp: true)
        XCTAssertEqual(tracker.hitTest(at: cursor), .blocked(windows[1]))
        cursor = CGPoint(x: 1400, y: 400)
        tracker.handleMouseMove()
        tracker.refocusUnderCursor(afterMouseUp: true)
        XCTAssertEqual(focused, [])
        XCTAssertEqual(last, 11)

        // off them, hover works as before
        cursor = CGPoint(x: 1600, y: 900)
        tracker.handleMouseMove()
        XCTAssertEqual(focused, [13])
    }

    // a stand-in is ours and takes clicks too, but it stands for its floater
    func testAStandInStillHandsItsFloaterFocus() {
        windows = [
            win(72, pid: ownPID, layer: 3, CGRect(x: 100, y: 100, width: 300, height: 300)),
            win(11, CGRect(x: 0, y: 0, width: 800, height: 1000)),
        ]
        let tracker = makeTracker(cursor: CGPoint(x: 200, y: 200))
        tracker.mouseTargetAt = { _ in 72 }
        tracker.standInFloaterAt = { _ in 12 }

        tracker.handleMouseMove()

        XCTAssertEqual(focused, [12])
    }

    func testRefocusUnderCursorLeavesAnOpenMenuAlone() {
        windows = [
            win(90, layer: 101, CGRect(x: 100, y: 100, width: 250, height: 500)),
            win(11, CGRect(x: 0, y: 0, width: 800, height: 1000)),
            win(13, pid: otherPID, CGRect(x: 808, y: 0, width: 800, height: 1000)),
        ]
        let tracker = makeTracker(cursor: CGPoint(x: 1200, y: 500))

        tracker.refocusUnderCursor()

        XCTAssertEqual(focused, [])
        XCTAssertEqual(last, 11)
    }

    /// the quiet window after a keyboard action gates the refocus that
    /// follows a click, not the one a keyboard action itself asks for: a
    /// send-to-scratchpad used to leave focus on the window it had parked
    func testTheQuietWindowAfterAKeyGatesOnlyTheRefocusAfterAClick() {
        windows = [
            win(13, pid: otherPID, CGRect(x: 808, y: 0, width: 800, height: 1000)),
            win(11, CGRect(x: 0, y: 0, width: 800, height: 1000)),
        ]
        let tracker = makeTracker(cursor: CGPoint(x: 1200, y: 500))
        tracker.isMouseFocusSuppressed = { true }

        tracker.refocusUnderCursor(afterMouseUp: true)
        XCTAssertEqual(focused, [], "after a click the quiet window holds")

        tracker.refocusUnderCursor()
        XCTAssertEqual(focused, [13], "after a keyboard action it does not")
    }

    /// the refocus goes where the window list says, like hover
    func testRefocusFollowsTheWindowListOverAStaleCachedRect() {
        windows = [
            win(11, CGRect(x: 0, y: 0, width: 800, height: 1000)),
            win(13, pid: otherPID, CGRect(x: 808, y: 0, width: 800, height: 1000)),
        ]
        // the pointer is on 13. the cache still has 11 over that spot
        let tracker = makeTracker(cursor: CGPoint(x: 1200, y: 500))
        tracker.tiledPositions = {
            [11: CGRect(x: 808, y: 0, width: 800, height: 1000),
             13: CGRect(x: 0, y: 0, width: 800, height: 1000)]
        }

        tracker.refocusUnderCursor(afterMouseUp: true)

        XCTAssertEqual(focused, [13])
        XCTAssertEqual(tracker.cacheDisagreement?.stackID, 13)

        // once the cache is right again the note clears
        tracker.tiledPositions = {
            [11: CGRect(x: 0, y: 0, width: 800, height: 1000),
             13: CGRect(x: 808, y: 0, width: 800, height: 1000)]
        }
        tracker.refocusUnderCursor(afterMouseUp: true)
        XCTAssertEqual(focused, [13], "13 has focus now")
        XCTAssertNil(tracker.cacheDisagreement)
    }

    func testRefocusLeavesAFloaterOnTopAlone() {
        windows = [
            win(12, pid: otherPID, CGRect(x: 900, y: 300, width: 400, height: 400)),
            win(11, CGRect(x: 0, y: 0, width: 800, height: 1000)),
            win(13, pid: otherPID, CGRect(x: 808, y: 0, width: 800, height: 1000)),
        ]
        let tracker = makeTracker(cursor: CGPoint(x: 1000, y: 400))

        tracker.refocusUnderCursor()

        XCTAssertEqual(focused, [], "focusing 13 would lift it over the floater")
    }

    func testRefocusStopsAtAPanelOfTheFrontApp() {
        windows = [
            win(40, layer: 3, CGRect(x: 900, y: 300, width: 400, height: 400)),
            win(11, CGRect(x: 0, y: 0, width: 800, height: 1000)),
            win(13, pid: otherPID, CGRect(x: 808, y: 0, width: 800, height: 1000)),
        ]
        let tracker = makeTracker(cursor: CGPoint(x: 1000, y: 400))

        tracker.refocusUnderCursor(afterMouseUp: true)

        XCTAssertEqual(focused, [], "a click on the panel is not a click on the tile under it")
    }

    /// a window the list has on top that is not a tile: a popover, or the
    /// closing window still fading out. the cached rects still decide
    func testRefocusUsesTheCachedRectsUnderAWindowItDoesNotTile() {
        windows = [
            win(77, pid: otherPID, CGRect(x: 900, y: 300, width: 400, height: 400)),
            win(11, CGRect(x: 0, y: 0, width: 800, height: 1000)),
            win(13, pid: otherPID, CGRect(x: 808, y: 0, width: 800, height: 1000)),
        ]
        let tracker = makeTracker(cursor: CGPoint(x: 1000, y: 400))

        tracker.refocusUnderCursor()

        XCTAssertEqual(focused, [13])
        XCTAssertNil(tracker.cacheDisagreement)
    }

    func testWithoutAPopupHoverStillFocusesTheWindowUnderTheCursor() {
        windows = [
            win(12, pid: otherPID, CGRect(x: 150, y: 300, width: 400, height: 400)),
            win(11, CGRect(x: 0, y: 0, width: 800, height: 1000)),
        ]
        var time: CFAbsoluteTime = 100
        var cursor = CGPoint(x: 200, y: 400)
        let tracker = makeTracker(cursor: cursor)
        tracker.now = { time }
        tracker.mouseLocationNS = { CGPoint(x: cursor.x, y: 1000 - cursor.y) }

        tracker.handleMouseMove()
        cursor = CGPoint(x: 700, y: 900)
        time += 0.01
        tracker.handleMouseMove()

        XCTAssertEqual(focused, [12, 11])
    }
}

/// A real desk: the built-in panel at 2x, the S34C65xT ultrawide and the
/// BL450 portrait at 1x, left to right.
private final class DeskScreen: SyntheticScreen {
    private let bounds: NSRect
    private let menuBar: CGFloat
    private let name: String
    private let scale: CGFloat

    init(x: CGFloat, width: CGFloat, height: CGFloat, menuBar: CGFloat, name: String, scale: CGFloat) {
        bounds = NSRect(x: x, y: 0, width: width, height: height)
        self.menuBar = menuBar
        self.name = name
        self.scale = scale
        super.init()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var frame: NSRect { bounds }
    override var visibleFrame: NSRect {
        NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height - menuBar)
    }
    override var localizedName: String { name }
    override var backingScaleFactor: CGFloat { scale }
}

final class FloatingFramePlacementTests: XCTestCase {
    private let builtIn = DeskScreen(x: 0, width: 1512, height: 982, menuBar: 38,
                                     name: "Built-in Retina Display", scale: 2)
    private let ultrawide = DeskScreen(x: 1512, width: 3440, height: 1440, menuBar: 25,
                                       name: "S34C65xT", scale: 1)
    private let portrait = DeskScreen(x: 4952, width: 1080, height: 1920, menuBar: 25,
                                      name: "BL450", scale: 1)
    private var displayManager: DisplayManager!

    override func setUp() {
        let screens: [NSScreen] = [builtIn, ultrawide, portrait]
        displayManager = DisplayManager(screenSource: { screens })
    }

    private var ultrawideUsable: CGRect { displayManager.cgRect(for: ultrawide) }

    func testAFrameThreeTimesTheUltrawideIsShrunkIntoItsUsableFrame() {
        let usable = ultrawideUsable
        // the portrait's width scaled by 3440/1080, the shape seen live
        let huge = CGRect(x: usable.minX + 200, y: usable.minY + 40,
                          width: usable.width * 3.19, height: usable.height + 600)

        let plan = FloatingFramePlacement.plan(huge, from: nil, on: ultrawide,
                                               displayManager: displayManager)

        XCTAssertTrue(plan.clamped)
        XCTAssertEqual(plan.target, usable, "no bigger than the screen, and all of it on it")
    }

    func testAFrameHangingOffAnEdgeIsMovedInWithItsSizeKept() {
        let usable = ultrawideUsable
        let hanging = CGRect(x: usable.maxX - 300, y: usable.maxY - 200, width: 1000, height: 800)

        let plan = FloatingFramePlacement.plan(hanging, from: nil, on: ultrawide,
                                               displayManager: displayManager)

        XCTAssertEqual(plan.target.size, hanging.size)
        XCTAssertEqual(plan.target.maxX, usable.maxX)
        XCTAssertEqual(plan.target.maxY, usable.maxY)
        XCTAssertTrue(usable.contains(plan.target))
    }

    func testAFrameThatFitsIsWrittenAsAsked() {
        let usable = ultrawideUsable
        let inside = CGRect(x: usable.minX + 100, y: usable.minY + 100, width: 1200, height: 900)

        let plan = FloatingFramePlacement.plan(inside, from: nil, on: ultrawide,
                                               displayManager: displayManager)

        XCTAssertFalse(plan.clamped)
        XCTAssertEqual(plan.target, inside)
    }

    func testWithNoScreenNamedTheDestinationHoldsMostOfTheFrame() {
        let portraitUsable = displayManager.cgRect(for: portrait)
        // mostly on the portrait, a strip over the ultrawide's right edge
        let frame = CGRect(x: portraitUsable.minX - 100, y: portraitUsable.minY + 50,
                           width: 900, height: 700)

        let plan = FloatingFramePlacement.plan(frame, from: nil, on: nil,
                                               displayManager: displayManager)

        XCTAssertEqual(plan.destination, portrait)
        XCTAssertEqual(plan.target.minX, portraitUsable.minX)
        XCTAssertEqual(plan.target.size, frame.size)
    }

    func testTheLogLineNamesBothScreensAndBothScales() {
        let usable = ultrawideUsable
        let current = CGRect(x: 40, y: 60, width: 1000, height: 700)
        let huge = CGRect(x: usable.minX, y: usable.minY, width: usable.width * 3, height: usable.height)

        let plan = FloatingFramePlacement.plan(huge, from: current, on: ultrawide,
                                               displayManager: displayManager)
        let line = FloatingFramePlacement.logLine(windowID: 59300, reason: "carry to another screen",
                                                  from: current, plan: plan)

        XCTAssertEqual(plan.source, builtIn)
        XCTAssertTrue(line.hasPrefix("floating frame write: wid=59300 reason=carry to another screen"), line)
        XCTAssertTrue(line.contains("from=(40, 60, 1000, 700) on 'Built-in Retina Display' @2x"), line)
        XCTAssertTrue(line.contains("on 'S34C65xT' @1x"), line)
        XCTAssertTrue(line.contains("clamped from"), line)
    }
}

// the 2026-11-20 focus loop: focus bounced between two tiles on every click.
// a drift re-apply filled the hover cache from the walk taken before its own
// writes, and the refocus after a click read that cache while hover read the
// window list.
final class FocusLoopTests: XCTestCase {
    /// frames by window id, as the apps hold them
    private final class Desktop {
        var positions: [CGWindowID: CGPoint] = [:]
        var sizes: [CGWindowID: CGSize] = [:]

        func frame(_ id: CGWindowID) -> CGRect? {
            guard let position = positions[id], let size = sizes[id] else { return nil }
            return CGRect(origin: position, size: size)
        }

        func move(_ id: CGWindowID, to rect: CGRect) {
            positions[id] = rect.origin
            sizes[id] = rect.size
        }

        func io(_ generation: @escaping () -> UInt64) -> FrameSizingIO {
            FrameSizingIO(
                setMessagingTimeout: { _, _ in .success },
                writeSize: { [unowned self] id, size, _ in self.sizes[id] = size; return .success },
                writePosition: { [unowned self] id, position, _ in self.positions[id] = position; return .success },
                readPosition: { [unowned self] id, _ in (.success, self.positions[id] ?? .zero) },
                readSize: { [unowned self] id, _ in (.success, self.sizes[id] ?? CGSize(width: 100, height: 100)) },
                now: { 0 }, sleep: { _ in }, currentGeneration: generation)
        }

        /// what `AccessibilityManager.getAllWindows` hands back: new objects,
        /// each stamped with the frame on screen at that moment
        func walk(_ ids: [CGWindowID]) -> [HyprWindow] {
            ids.map { id in
                let window = makeWindow(id: id)
                window.cachedFrame = frame(id)
                return window
            }
        }
    }

    private final class Screen: SyntheticScreen {
        override var frame: NSRect { NSRect(x: 0, y: 0, width: 1600, height: 1000) }
        override var visibleFrame: NSRect { frame }
    }

    private let desktop = Desktop()
    private let screen = Screen()
    private lazy var engine = TilingEngine(
        displayManager: DisplayManager(),
        frameSizingIOFactory: { [desktop] _, generation in desktop.io(generation) })

    /// the two lines `WindowManager.updatePositionCache` runs per window
    private func positionCache(from walk: [HyprWindow]) -> [CGWindowID: CGRect] {
        let treeObjects = engine.treeWindowObjects()
        var cached: [CGWindowID: CGRect] = [:]
        for window in walk {
            window.adoptNewerCachedFrame(from: treeObjects[window.windowID])
            cached[window.windowID] = window.cachedFrame
        }
        return cached
    }

    /// tiles 11 and 13, each in its slot
    private func tileTwoWindows() throws -> (slot11: CGRect, slot13: CGRect) {
        XCTAssertNil(engine.tileWindows(desktop.walk([11, 13]), onWorkspace: 1, screen: screen).failure)
        let slot11 = try XCTUnwrap(desktop.frame(11)), slot13 = try XCTUnwrap(desktop.frame(13))
        XCTAssertFalse(slot11.intersects(slot13))
        return (slot11, slot13)
    }

    /// `WindowManager.reapplyLayout`: walk, tile pass, cache from that walk.
    /// something else swapped the tiles first, as the second HyprMac copy did
    func testTheCacheTakesThePassFramesNotTheWalkFromBeforeIt() throws {
        let slots = try tileTwoWindows()
        desktop.move(11, to: slots.slot13)
        desktop.move(13, to: slots.slot11)

        let walk = desktop.walk([11, 13])
        XCTAssertEqual(walk.first?.cachedFrame, slots.slot13, "the walk read 11 where it was moved to")
        XCTAssertNil(engine.tileWindows(walk, onWorkspace: 1, screen: screen).failure)
        XCTAssertEqual(desktop.frame(11), slots.slot11, "the re-apply put 11 back")
        XCTAssertEqual(desktop.frame(13), slots.slot13, "the re-apply put 13 back")

        XCTAssertEqual(positionCache(from: walk), [11: slots.slot11, 13: slots.slot13])
    }

    func testAWalkTakenAfterThePassKeepsItsOwnFrames() throws {
        let slots = try tileTwoWindows()
        // the user dragged 11 since; no pass followed
        let moved = slots.slot11.offsetBy(dx: 40, dy: 60)
        desktop.move(11, to: moved)

        XCTAssertEqual(positionCache(from: desktop.walk([11, 13])), [11: moved, 13: slots.slot13])
    }

    func testAFrameClearedByAWriteIsAdoptedToo() {
        let walk = makeWindow(id: 11), tree = makeWindow(id: 11)
        walk.cachedFrame = CGRect(x: 0, y: 0, width: 800, height: 600)
        tree.cachedFrame = CGRect(x: 808, y: 0, width: 800, height: 600)
        tree.cachedFrame = nil

        walk.adoptNewerCachedFrame(from: tree)

        XCTAssertNil(walk.cachedFrame, "the frame from before the write is gone, so the next read asks AX")
    }

    func testAnOlderStampIsNotAdopted() {
        let tree = makeWindow(id: 11), walk = makeWindow(id: 11)
        tree.cachedFrame = CGRect(x: 808, y: 0, width: 800, height: 600)
        let fresh = CGRect(x: 0, y: 0, width: 800, height: 600)
        walk.cachedFrame = fresh

        walk.adoptNewerCachedFrame(from: tree)
        walk.adoptNewerCachedFrame(from: walk)
        walk.adoptNewerCachedFrame(from: nil)

        XCTAssertEqual(walk.cachedFrame, fresh)
    }

    /// the loop itself, with the cache stale for whatever reason: it has the
    /// two tiles on each other's slots
    func testAStaleLayoutCacheDoesNotFlipFocusOnAClick() throws {
        let frame11 = CGRect(x: 8, y: 88, width: 788, height: 904)
        let frame13 = CGRect(x: 804, y: 88, width: 788, height: 904)
        let tiles: [CGWindowID: HyprWindow] = [11: makeWindow(id: 11, pid: frontPID),
                                               13: makeWindow(id: 13, pid: otherPID)]
        var last: CGWindowID = 11
        var focused: [String] = []
        let cursor = CGPoint(x: frame11.midX, y: frame11.midY)

        let tracker = MouseTrackingManager()
        tracker.isFocusFollowsMouseEnabled = { true }
        tracker.primaryScreenHeight = { 1000 }
        tracker.mouseLocationNS = { CGPoint(x: cursor.x, y: 1000 - cursor.y) }
        tracker.hoverThrottleInterval = { 0 }
        tracker.readWindowList = { [win(11, frame11), win(13, pid: otherPID, frame13)] }
        tracker.frontmostPID = { frontPID }
        tracker.ownPID = ownPID
        tracker.cachedWindow = { tiles[$0] }
        tracker.tiledPositions = { [11: frame13, 13: frame11] }
        tracker.lastFocusedID = { last }
        tracker.recordFocus = { id, reason in
            last = id
            focused.append("\(id) \(reason)")
        }

        // the pointer rests on 11, which has focus. three clicks, each
        // followed by its 200 ms refocus and then a mouse move. this gave
        // 13 refocus-under-cursor, 11 ffm-topmost, three times over
        for _ in 0..<3 {
            tracker.refocusUnderCursor(afterMouseUp: true)
            tracker.handleMouseMove()
        }

        XCTAssertEqual(focused, [], "a click on the focused window under the pointer moves no focus")
        XCTAssertEqual(tracker.cacheDisagreement,
                       MouseTrackingManager.CacheDisagreement(stackID: 11, cachedIDs: [13]),
                       "the stale cache is noted for the log")
    }
}
