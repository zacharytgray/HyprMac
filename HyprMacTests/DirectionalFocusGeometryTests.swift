import Cocoa
import XCTest
@testable import HyprMac

/// The geometry half of directional focus and swap. `focusInDirection`
/// itself needs the whole dispatcher graph, so what is pinned here is the
/// engine's rect source, the one expression the dispatcher builds its
/// `frameFor` closure from, and the picker both hand it to.
final class DirectionalFocusGeometryTests: XCTestCase {
    func testUnverifiedKeyOffersNoIntendedRects() throws {
        let f = try fixture()

        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)
        XCTAssertEqual(Set(f.engine.intendedTileRects().keys), Set(f.windows.map(\.windowID)))

        f.trace.rejectNextRead = true
        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)

        XCTAssertTrue(f.engine.intendedTileRects().isEmpty,
                      "a tree that could not verify its layout has no rect to offer")
    }

    func testFallbackFrameIsUsedForUnverifiedAndTreeAbsentWindows() {
        let intended: [CGWindowID: CGRect] = [7: CGRect(x: 0, y: 0, width: 100, height: 100)]
        let live = CGRect(x: 500, y: 0, width: 100, height: 100)

        XCTAssertEqual(DirectionalGeometry.frame(for: 7, intended: intended, actual: live),
                       intended[7])
        // unverified key: its windows are not in the map at all
        XCTAssertEqual(DirectionalGeometry.frame(for: 8, intended: [:], actual: live), live)
        // stranded newcomer: visible, assigned, in no tree
        XCTAssertEqual(DirectionalGeometry.frame(for: 9, intended: intended, actual: live), live)
        XCTAssertNil(DirectionalGeometry.frame(for: 9, intended: intended, actual: nil))
    }

    func testDirectionalPickUsesActualFramesForAnUnverifiedKey() throws {
        let f = try fixture()
        let accessibility = AccessibilityManager()
        // the two windows sit on screen in the opposite order to the tree,
        // so the intended rects and the live frames answer differently and
        // the test can tell which one the picker used
        let first = StubFrameWindow(id: f.windows[0].windowID,
                                    frame: CGRect(x: 400, y: 0, width: 200, height: 400))
        let second = StubFrameWindow(id: f.windows[1].windowID,
                                     frame: CGRect(x: 0, y: 0, width: 200, height: 400))
        func pick(_ intended: [CGWindowID: CGRect]) -> HyprWindow? {
            accessibility.windowInDirection(.right, from: first, among: [first, second],
                                            frameFor: {
                DirectionalGeometry.frame(for: $0.windowID, intended: intended, actual: $0.frame)
            })
        }

        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)
        let verified = f.engine.intendedTileRects()
        XCTAssertNotNil(verified[first.windowID], "an accepted layout offers rects")
        XCTAssertEqual(pick(verified)?.windowID, second.windowID,
                       "the tree puts the second window to the right")

        f.trace.rejectNextRead = true
        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)
        let unverified = f.engine.intendedTileRects()

        XCTAssertTrue(unverified.isEmpty)
        XCTAssertNil(pick(unverified),
                     "on the live frames there is nothing to the right of the first window")
    }

    func testVisibleTreeAbsentWindowStaysAFocusCandidate() {
        let accessibility = AccessibilityManager()
        let tiled = StubFrameWindow(id: 51, frame: CGRect(x: 0, y: 0, width: 200, height: 400))
        let stranded = StubFrameWindow(id: 52, frame: CGRect(x: 300, y: 0, width: 200, height: 400))
        // only the tiled window is in a tree
        let intended: [CGWindowID: CGRect] = [51: CGRect(x: 0, y: 0, width: 200, height: 400)]
        let frameFor: (HyprWindow) -> CGRect? = {
            DirectionalGeometry.frame(for: $0.windowID, intended: intended, actual: $0.frame)
        }

        let target = accessibility.windowInDirection(.right, from: tiled, among: [tiled, stranded],
                                                     frameFor: frameFor)
        XCTAssertEqual(target?.windowID, 52,
                       "a window missing from every tree is still somewhere to focus")
    }

    // MARK: - focus without a walk

    /// One window of a fixture desktop: where AX and the window server put
    /// it, its tree rect if it has one, and what the state says about it.
    private struct Slot {
        let id: CGWindowID
        let live: CGRect
        var intended: CGRect?
        var visible = true
        var floating = false
        var onScreen = true
        var cached = true
    }

    /// The pick as `focusInDirection` made it with a walk: every on-screen
    /// window, judged by its intended rect else a live AX frame.
    private func walkPick(_ direction: Direction, from source: CGWindowID, _ slots: [Slot]) -> CGWindowID? {
        let walked = slots.filter(\.onScreen).map { StubFrameWindow(id: $0.id, frame: $0.live) }
        let byID = Dictionary(uniqueKeysWithValues: slots.map { ($0.id, $0) })
        let intended = slots.reduce(into: [CGWindowID: CGRect]()) { $0[$1.id] = $1.intended }
        guard let focused = walked.first(where: { $0.windowID == source }) else { return nil }
        let candidates = walked.filter { byID[$0.windowID]!.visible && !byID[$0.windowID]!.floating }
        return AccessibilityManager().windowInDirection(direction, from: focused, among: candidates, frameFor: {
            DirectionalGeometry.frame(for: $0.windowID, intended: intended, actual: $0.frame)
        })?.windowID
    }

    /// The pick from the cache and one window-list read. Counts AX frame reads.
    private func cachePick(_ direction: Direction, from source: CGWindowID, _ slots: [Slot],
                           reads: inout Int) -> CGWindowID? {
        let objects = slots.filter(\.cached).map { CountingFrameWindow(id: $0.id, frame: $0.live) }
        let byID = Dictionary(uniqueKeysWithValues: slots.map { ($0.id, $0) })
        let intended = slots.reduce(into: [CGWindowID: CGRect]()) { $0[$1.id] = $1.intended }
        let listed = slots.filter(\.onScreen).reduce(into: [CGWindowID: CGRect]()) { $0[$1.id] = $1.live }
        guard let focused = objects.first(where: { $0.windowID == source }) else { return nil }
        let candidates = DirectionalGeometry.focusCandidates(objects, onScreen: listed) {
            byID[$0]!.visible && !byID[$0]!.floating
        }
        let pick = AccessibilityManager().windowInDirection(direction, from: focused, among: candidates, frameFor: {
            DirectionalGeometry.frame(for: $0, intended: intended, listed: listed)
        })?.windowID
        reads += objects.reduce(0) { $0 + $1.reads }
        return pick
    }

    /// Every direction from every on-screen window picks what the walk picked.
    private func assertSamePicks(_ slots: [Slot], file: StaticString = #filePath, line: UInt = #line) -> Int {
        var reads = 0
        for source in slots where source.onScreen && source.cached {
            for direction in [Direction.left, .right, .up, .down] {
                XCTAssertEqual(cachePick(direction, from: source.id, slots, reads: &reads),
                               walkPick(direction, from: source.id, slots),
                               "\(direction) from \(source.id)", file: file, line: line)
            }
        }
        return reads
    }

    private func tile(_ id: CGWindowID, _ rect: CGRect) -> Slot {
        Slot(id: id, live: rect, intended: rect)
    }

    func testCachePickMatchesTheWalkAcrossTwoMonitors() {
        // left screen: two columns. right screen: two rows. a window parked
        // in the hide corner belongs to a hidden workspace
        let slots = [
            tile(1, CGRect(x: 0, y: 0, width: 500, height: 1000)),
            tile(2, CGRect(x: 500, y: 0, width: 500, height: 1000)),
            tile(3, CGRect(x: 1000, y: 0, width: 1000, height: 500)),
            tile(4, CGRect(x: 1000, y: 500, width: 1000, height: 500)),
            Slot(id: 5, live: CGRect(x: 1999, y: 999, width: 800, height: 600), visible: false),
        ]
        XCTAssertEqual(assertSamePicks(slots), 0, "every window had a tree rect")
        var reads = 0
        XCTAssertEqual(cachePick(.right, from: 2, slots, reads: &reads), 3, "right crosses onto the next monitor")
        XCTAssertEqual(cachePick(.left, from: 4, slots, reads: &reads), 2)
    }

    func testCachePickMatchesTheWalkAroundFloaters() {
        let slots = [
            tile(1, CGRect(x: 0, y: 0, width: 500, height: 1000)),
            tile(2, CGRect(x: 500, y: 0, width: 500, height: 1000)),
            // a floater over the right tile: never a target, but a source
            Slot(id: 3, live: CGRect(x: 600, y: 300, width: 200, height: 200), intended: nil, floating: true),
        ]
        XCTAssertEqual(assertSamePicks(slots), 0, "the floater's rect came from the window list")
        var reads = 0
        XCTAssertEqual(cachePick(.left, from: 3, slots, reads: &reads), 1)
        XCTAssertEqual(cachePick(.right, from: 1, slots, reads: &reads), 2, "the floater is never the target")
    }

    func testCachePickMatchesTheWalkWithAMaximizedWindow() {
        // 2 is maximized: it fills the screen, but keeps its tile's place
        let maximized = Slot(id: 2, live: CGRect(x: 0, y: 0, width: 1000, height: 1000),
                             intended: CGRect(x: 500, y: 0, width: 500, height: 500))
        let slots = [
            tile(1, CGRect(x: 0, y: 0, width: 500, height: 1000)),
            maximized,
            tile(3, CGRect(x: 500, y: 500, width: 500, height: 500)),
        ]
        XCTAssertEqual(assertSamePicks(slots), 0)
        var reads = 0
        XCTAssertEqual(cachePick(.down, from: 2, slots, reads: &reads), 3)
    }

    func testCachePickMatchesTheWalkForTreeAbsentWindows() {
        // a stranded newcomer, and an unverified tree's two windows
        let slots = [
            tile(1, CGRect(x: 0, y: 0, width: 500, height: 1000)),
            Slot(id: 2, live: CGRect(x: 600, y: 0, width: 400, height: 1000), intended: nil),
            Slot(id: 3, live: CGRect(x: 1000, y: 0, width: 500, height: 1000), intended: nil),
            Slot(id: 4, live: CGRect(x: 1500, y: 0, width: 500, height: 1000), intended: nil),
        ]
        XCTAssertEqual(assertSamePicks(slots), 0, "the window list gave their frames, not AX")
    }

    func testCachedWindowGoneSinceTheLastWalkIsNoTarget() {
        // 2 closed (or was minimized) after the cache was taken: the walk
        // would not have seen it, and the window list no longer has it
        var gone = tile(2, CGRect(x: 500, y: 0, width: 500, height: 1000))
        gone.onScreen = false
        let slots = [tile(1, CGRect(x: 0, y: 0, width: 500, height: 1000)), gone,
                     tile(3, CGRect(x: 1000, y: 0, width: 500, height: 1000))]
        XCTAssertEqual(assertSamePicks(slots), 0)
        var reads = 0
        XCTAssertEqual(cachePick(.right, from: 1, slots, reads: &reads), 3)
    }

    func testWindowTheListCannotSizeAsksItsApp() {
        let window = CountingFrameWindow(id: 9, frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        XCTAssertEqual(DirectionalGeometry.frame(for: window, intended: [:], listed: [9: .zero]), window.stubFrame)
        XCTAssertEqual(window.reads, 1)
        XCTAssertEqual(DirectionalGeometry.frame(for: window, intended: [:], listed: nil), window.stubFrame)
        XCTAssertEqual(window.reads, 2)
    }

    func testFocusCandidatesKeepEverythingWithoutAWindowList() {
        let windows = [CGWindowID(3), 1, 2].map { CountingFrameWindow(id: $0, frame: .zero) }
        XCTAssertEqual(DirectionalGeometry.focusCandidates(windows, onScreen: nil) { $0 != 2 }.map(\.windowID), [1, 3])
        XCTAssertEqual(DirectionalGeometry.focusCandidates(windows, onScreen: [3: .zero]) { _ in true }.map(\.windowID), [3])
    }

    // MARK: - displays with tiling off

    /// Three displays side by side: tiling off on the left and right ones.
    /// Each has a 25 pt menu bar.
    private let leftDisplay = DirectionalGeometry.UntiledDisplay(
        bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000),
        rect: CGRect(x: 0, y: 25, width: 1000, height: 975))
    private let rightDisplay = DirectionalGeometry.UntiledDisplay(
        bounds: CGRect(x: 2000, y: 0, width: 1000, height: 1000),
        rect: CGRect(x: 2000, y: 25, width: 1000, height: 975))

    /// The middle display's two tiles, a floater over the right tile, two
    /// floaters on the left display and one on the right.
    private var mixedSlots: [Slot] {
        [
            tile(1, CGRect(x: 1008, y: 33, width: 492, height: 959)),
            tile(2, CGRect(x: 1508, y: 33, width: 484, height: 959)),
            Slot(id: 3, live: CGRect(x: 1600, y: 300, width: 200, height: 200), intended: nil, floating: true),
            Slot(id: 10, live: CGRect(x: 100, y: 100, width: 400, height: 300), intended: nil, floating: true),
            Slot(id: 11, live: CGRect(x: 500, y: 500, width: 300, height: 300), intended: nil, floating: true),
            Slot(id: 20, live: CGRect(x: 2100, y: 100, width: 500, height: 500), intended: nil, floating: true),
        ]
    }

    /// The pick `focusInDirection` makes with displays that have tiling off.
    private func untiledPick(_ direction: Direction, from source: CGWindowID, _ slots: [Slot],
                             displays: [DirectionalGeometry.UntiledDisplay],
                             recent: [CGWindowID] = [], frontToBack: [CGWindowID]? = nil)
        -> (target: CGWindowID?, candidates: [CGWindowID]) {
        let objects = slots.filter(\.cached).map { StubFrameWindow(id: $0.id, frame: $0.live) }
        let byID = Dictionary(uniqueKeysWithValues: slots.map { ($0.id, $0) })
        let intended = slots.reduce(into: [CGWindowID: CGRect]()) { $0[$1.id] = $1.intended }
        let listed = slots.filter(\.onScreen).reduce(into: [CGWindowID: CGRect]()) { $0[$1.id] = $1.live }
        guard let focused = objects.first(where: { $0.windowID == source }) else { return (nil, []) }
        let tiled = DirectionalGeometry.focusCandidates(objects, onScreen: listed) {
            byID[$0]!.visible && !byID[$0]!.floating
        }
        let reachable = DirectionalGeometry.focusCandidates(objects, onScreen: listed) { byID[$0]!.visible }
        let ownFrame: (HyprWindow) -> CGRect? = {
            DirectionalGeometry.frame(for: $0, intended: intended, listed: listed)
        }
        let pick = DirectionalGeometry.withUntiledDisplays(tiled, reachable: reachable, source: focused,
                                                           displays: displays, frame: ownFrame,
                                                           recent: recent, frontToBack: frontToBack)
        let target = AccessibilityManager().windowInDirection(direction, from: focused, among: pick.windows,
                                                              frameFor: { pick.displayRects[$0.windowID] ?? ownFrame($0) })
        return (target?.windowID, pick.windows.map(\.windowID))
    }

    func testFocusCrossesFromATiledDisplayOntoOnesWithTilingOff() {
        let displays = [leftDisplay, rightDisplay]
        XCTAssertEqual(untiledPick(.left, from: 1, mixedSlots, displays: displays,
                                   frontToBack: [11, 10, 20, 3, 2, 1]).target, 11, "the left display's frontmost")
        XCTAssertEqual(untiledPick(.left, from: 1, mixedSlots, displays: displays,
                                   recent: [2, 10, 11], frontToBack: [11, 10]).target, 10,
                       "the window focused there last beats the frontmost")
        XCTAssertEqual(untiledPick(.right, from: 2, mixedSlots, displays: displays).target, 20)
    }

    func testFocusLeavesADisplayWithTilingOffForTheNearestTile() {
        let displays = [leftDisplay, rightDisplay]
        // the whole display is the source, wherever the floater sits on it
        XCTAssertEqual(untiledPick(.right, from: 10, mixedSlots, displays: displays).target, 1)
        XCTAssertEqual(untiledPick(.right, from: 11, mixedSlots, displays: displays).target, 1)
        XCTAssertEqual(untiledPick(.left, from: 20, mixedSlots, displays: displays).target, 2)
        // nothing beyond the outer displays
        XCTAssertNil(untiledPick(.left, from: 10, mixedSlots, displays: displays).target)
        XCTAssertNil(untiledPick(.right, from: 20, mixedSlots, displays: displays).target)
        // nor above or below
        XCTAssertNil(untiledPick(.up, from: 10, mixedSlots, displays: displays).target)
    }

    func testEachDisplayWithTilingOffIsOneCandidate() {
        let pick = untiledPick(.left, from: 1, mixedSlots, displays: [leftDisplay, rightDisplay],
                               frontToBack: [10, 11])
        XCTAssertEqual(pick.candidates, [1, 2, 10, 20], "one window per display with tiling off")
    }

    func testFloatersOnATiledDisplayStayOutWithUntiledDisplaysAround() {
        let displays = [leftDisplay, rightDisplay]
        XCTAssertFalse(untiledPick(.right, from: 1, mixedSlots, displays: displays).candidates.contains(3))
        XCTAssertEqual(untiledPick(.right, from: 1, mixedSlots, displays: displays).target, 2)
        XCTAssertEqual(untiledPick(.right, from: 10, mixedSlots, displays: displays).target, 1,
                       "from the left display the floater over a tile is skipped too")
        // a floater on the tiled display is still a source, judged by its own frame
        XCTAssertEqual(untiledPick(.right, from: 3, mixedSlots, displays: displays).target, 20)
    }

    func testADisplayWithTilingOffAndNoWindowIsNoTarget() {
        let slots = mixedSlots.filter { $0.id != 10 && $0.id != 11 }
        XCTAssertNil(untiledPick(.left, from: 1, slots, displays: [leftDisplay, rightDisplay]).target)
    }

    func testHiddenOrOffScreenWindowsOnAnUntiledDisplayAreNoStandIn() {
        var slots = mixedSlots
        slots[slots.firstIndex { $0.id == 11 }!].onScreen = false
        XCTAssertEqual(untiledPick(.left, from: 1, slots, displays: [leftDisplay],
                                   recent: [11], frontToBack: [11, 10]).target, 10)
    }

    func testNoUntiledDisplayLeavesThePickAsItWas() {
        let slots = mixedSlots
        var reads = 0
        for source in [CGWindowID(1), 2, 3] {
            for direction in [Direction.left, .right, .up, .down] {
                let pick = untiledPick(direction, from: source, slots, displays: [])
                XCTAssertEqual(pick.target, cachePick(direction, from: source, slots, reads: &reads),
                               "\(direction) from \(source)")
            }
        }
        let windows = [CGWindowID(2), 1].map { StubFrameWindow(id: $0, frame: .zero) }
        let unchanged = DirectionalGeometry.withUntiledDisplays(windows, reachable: windows, source: windows[0],
                                                                displays: [], frame: { $0.frame },
                                                                recent: [], frontToBack: nil)
        XCTAssertEqual(unchanged.windows.map(\.windowID), [2, 1])
        XCTAssertTrue(unchanged.displayRects.isEmpty)
    }

    func testEntryWindowPrefersRecentThenFrontmostThenLowestID() {
        XCTAssertEqual(DirectionalGeometry.entryWindow(among: [4, 5, 6], recent: [9, 5, 4], frontToBack: [6, 4]), 5)
        XCTAssertEqual(DirectionalGeometry.entryWindow(among: [4, 5, 6], recent: [9], frontToBack: [7, 6, 4]), 6)
        XCTAssertEqual(DirectionalGeometry.entryWindow(among: [6, 4, 5], recent: [], frontToBack: nil), 4)
        XCTAssertNil(DirectionalGeometry.entryWindow(among: [], recent: [1], frontToBack: [1]))
    }

    private func fixture() throws
        -> (engine: TilingEngine, windows: [HyprWindow], screen: NSScreen, trace: GeometryTrace) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            throw XCTSkip("requires display geometry")
        }
        let windows = (941...942).map { id in
            HyprWindow(element: AXUIElementCreateApplication(99998), windowID: CGWindowID(id),
                       ownerPID: 99998)
        }
        let trace = GeometryTrace()
        let engine = TilingEngine(displayManager: DisplayManager(),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let usable = engine.displayManager.cgRect(for: screen)
        for (index, window) in windows.enumerated() {
            trace.frames[window.windowID] = CGRect(x: usable.minX + 20 + CGFloat(index) * 150,
                                                   y: usable.minY + 20, width: 120, height: 120)
        }
        return (engine, windows, screen, trace)
    }
}

/// A window whose frame is whatever the test says it is. `HyprWindow.frame`
/// is a live AX read, and the picker has to be handed real geometry.
private final class StubFrameWindow: HyprWindow {
    private let stub: CGRect

    init(id: CGWindowID, frame: CGRect) {
        stub = frame
        super.init(element: AXUIElementCreateApplication(99997), windowID: id, ownerPID: 99997)
    }

    override var frame: CGRect? { stub }
}

/// A window whose AX frame is a stub that counts its reads.
private final class CountingFrameWindow: HyprWindow {
    let stubFrame: CGRect
    private(set) var reads = 0

    init(id: CGWindowID, frame: CGRect) {
        stubFrame = frame
        super.init(element: AXUIElementCreateApplication(99995), windowID: id, ownerPID: 99995)
    }

    override var frame: CGRect? {
        reads += 1
        return stubFrame
    }
}

private final class GeometryTrace {
    var frames: [CGWindowID: CGRect] = [:]
    var rejectNextRead = false
    private var wrote = false
    private var now: TimeInterval = 0

    func io(_ generation: @escaping () -> UInt64) -> FrameSizingIO {
        FrameSizingIO(setMessagingTimeout: { _, _ in .success },
                      writeSize: { [self] id, size, _ in
                          wrote = true
                          frames[id]?.size = size
                          return .success
                      },
                      writePosition: { [self] id, position, _ in
                          frames[id]?.origin = position
                          return .success
                      },
                      readPosition: { [self] id, _ in
                          if wrote && rejectNextRead { rejectNextRead = false; return (.cannotComplete, nil) }
                          return (.success, frames[id]?.origin)
                      },
                      readSize: { [self] id, _ in (.success, frames[id]?.size) },
                      now: { [self] in now }, sleep: { [self] in now += $0 },
                      currentGeneration: generation)
    }
}
