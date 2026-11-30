import XCTest
import Cocoa
@testable import HyprMac

// pins the tree shape after membership, swap and toggle changes on TilingEngine.

final class EngineTreeMutationTests: XCTestCase {

    private var displayManager: DisplayManager!
    private var engine: TilingEngine!
    private var screen: NSScreen!

    override func setUpWithError() throws {
        displayManager = DisplayManager()
        engine = TilingEngine(displayManager: displayManager,
                              frameSizingIOFactory: acceptingFrameSizingIOFactory())
        guard let main = NSScreen.main ?? NSScreen.screens.first else {
            throw XCTSkip("no NSScreen available — test requires a display")
        }
        screen = main
    }

    private func tree() -> BSPTree? {
        engine.existingTree(forWorkspace: 1, screen: screen)
    }

    // MARK: - seedTree

    func testSeedTreeAddsMissingWindows() {
        let w1 = makeWindow(id: 1)
        let w2 = makeWindow(id: 2)

        let layout = engine.seedTree([w1, w2], onWorkspace: 1, screen: screen)
        XCTAssertEqual(layout.count, 2)
        XCTAssertEqual(Set(tree()?.allWindows.map(\.windowID) ?? []), [1, 2])
    }

    func testSeedTreeRemovesGoneWindows() {
        let w1 = makeWindow(id: 1)
        let w2 = makeWindow(id: 2)
        engine.seedTree([w1, w2], onWorkspace: 1, screen: screen)
        XCTAssertEqual(tree()?.allWindows.count, 2)

        // call again with only w1 — w2 should be evicted
        engine.seedTree([w1], onWorkspace: 1, screen: screen)
        XCTAssertEqual(tree()?.allWindows.map(\.windowID), [1])
    }

    func testSeedTreeKeepsRatiosUntilTheMembershipChanges() {
        let w1 = makeWindow(id: 1)
        let w2 = makeWindow(id: 2)
        engine.seedTree([w1, w2], onWorkspace: 1, screen: screen)
        // mutate the parent ratio
        tree()?.root.splitRatio = 0.3
        XCTAssertEqual(tree()?.root.splitRatio, 0.3)

        // a fresh prepare over the same members keeps the ratio: the last
        // accepted pass found it, and resetting it here probed every known
        // minimum again on every retile
        tree()?.root.userSetRatio = false
        engine.seedTree([w1, w2], onWorkspace: 1, screen: screen)
        XCTAssertEqual(tree()?.root.splitRatio, 0.3)

        // a membership change resets what the user did not set
        engine.seedTree([w1, w2, makeWindow(id: 3)], onWorkspace: 1, screen: screen)
        XCTAssertEqual(tree()?.root.splitRatio, TilingConfig.defaultRatio)
    }

    func testSeedTreeLeavesRefusedWindowUntouched() {
        // shrink the depth ceiling so a 3rd window fails smartInsertFitting
        engine.maxSplitsPerMonitor[screen.localizedName] = 1

        let w1 = makeWindow(id: 1)
        let w2 = makeWindow(id: 2)
        let w3 = makeWindow(id: 3)

        engine.seedTree([w1, w2, w3], onWorkspace: 1, screen: screen)

        // preparation has no recovery side effects.
        XCTAssertEqual(Set(tree()?.allWindows.map(\.windowID) ?? []), [1, 2])
        XCTAssertFalse(w3.isFloating)
    }

    func testSeedTreeSkipsFloatingWindows() {
        let w1 = makeWindow(id: 1)
        let w2 = makeWindow(id: 2)
        w2.isFloating = true

        let layout = engine.seedTree([w1, w2], onWorkspace: 1, screen: screen)
        XCTAssertEqual(layout.count, 1)
        XCTAssertEqual(tree()?.allWindows.map(\.windowID), [1])
    }

    // MARK: - swapWindows

    func testSwapWindowsSwapsLeafWindows() {
        let w1 = makeWindow(id: 1)
        let w2 = makeWindow(id: 2)
        engine.seedTree([w1, w2], onWorkspace: 1, screen: screen)
        XCTAssertEqual(tree()?.root.left?.window?.windowID, 1)
        XCTAssertEqual(tree()?.root.right?.window?.windowID, 2)

        XCTAssertTrue(engine.swapWindows(w1, w2, onWorkspace: 1, screen: screen))
        XCTAssertEqual(tree()?.root.left?.window?.windowID, 2)
        XCTAssertEqual(tree()?.root.right?.window?.windowID, 1)
    }

    func testSwapWindowsRefusesAWindowNotInTheTree() {
        let w1 = makeWindow(id: 1)
        let w2 = makeWindow(id: 2)
        let stranger = makeWindow(id: 99)
        engine.seedTree([w1, w2], onWorkspace: 1, screen: screen)
        let before = tree()?.allWindows.map(\.windowID) ?? []

        XCTAssertFalse(engine.swapWindows(w1, stranger, onWorkspace: 1, screen: screen))
        XCTAssertEqual(tree()?.allWindows.map(\.windowID) ?? [], before)
    }

    // MARK: - toggleSplit

    func testToggleSplitFlipsParentDirection() {
        let w1 = makeWindow(id: 1)
        let w2 = makeWindow(id: 2)
        engine.seedTree([w1, w2], onWorkspace: 1, screen: screen)
        // the split is pinned to the axis smart insert chose
        let pinned = tree()?.root.splitOverride
        XCTAssertNotNil(pinned)
        XCTAssertEqual(tree()?.root.splitOverrideIsAutomatic, true)

        engine.toggleSplit(w2, onWorkspace: 1, screen: screen)
        XCTAssertNotNil(tree()?.root.splitOverride)
        XCTAssertNotEqual(tree()?.root.splitOverride, pinned)
        XCTAssertEqual(tree()?.root.splitOverrideIsAutomatic, false, "togglesplit is the user's")
    }

    func testToggleSplitTwiceRevertsDirection() {
        let w1 = makeWindow(id: 1)
        let w2 = makeWindow(id: 2)
        engine.seedTree([w1, w2], onWorkspace: 1, screen: screen)
        let original = tree()?.root.splitOverride

        engine.toggleSplit(w2, onWorkspace: 1, screen: screen)
        let toggled = tree()?.root.splitOverride
        engine.toggleSplit(w2, onWorkspace: 1, screen: screen)

        XCTAssertNotEqual(toggled, original)
        XCTAssertEqual(tree()?.root.splitOverride, original)
    }

    func testToggleSplitIgnoresAWindowNotInTheTree() {
        let w1 = makeWindow(id: 1)
        let stranger = makeWindow(id: 99)
        engine.seedTree([w1], onWorkspace: 1, screen: screen)
        let beforeOverride = tree()?.root.splitOverride

        engine.toggleSplit(stranger, onWorkspace: 1, screen: screen)
        XCTAssertEqual(tree()?.root.splitOverride, beforeOverride)
    }
}

// a keyboard swap past a monitor edge: each window takes the other's leaf in
// the other screen's tree.
final class EngineCrossScreenSwapTests: XCTestCase {

    private let left = CrossSwapLeftScreen()
    private let right = CrossSwapRightScreen()

    private func makeEngine(
        io: @escaping ([CGWindowID: HyprWindow], @escaping () -> UInt64) -> FrameSizingIO
            = acceptingFrameSizingIOFactory()
    ) -> TilingEngine {
        TilingEngine(displayManager: DisplayManager(screenSource: { [left, right] in [left, right] }),
                     frameSizingIOFactory: io)
    }

    private func ids(_ engine: TilingEngine, _ workspace: Int, _ screen: NSScreen) -> [CGWindowID] {
        engine.existingTree(forWorkspace: workspace, screen: screen)?.allWindows.map(\.windowID) ?? []
    }

    func testSwapAcrossScreensExchangesLeavesAndKeepsBothShapes() {
        let engine = makeEngine()
        let (w1, w2, w3, w4) = (makeWindow(id: 1), makeWindow(id: 2), makeWindow(id: 3), makeWindow(id: 4))
        engine.seedTree([w1, w2], onWorkspace: 1, screen: left)
        engine.seedTree([w3, w4], onWorkspace: 2, screen: right)

        // w3 is the right screen's leftmost tile, w2 the left screen's rightmost
        XCTAssertTrue(engine.canSwapWindows(w3, onWorkspace: 2, screen: right,
                                            with: w2, onWorkspace: 1, screen: left))
        XCTAssertTrue(engine.swapWindows(w3, onWorkspace: 2, screen: right,
                                         with: w2, onWorkspace: 1, screen: left))

        XCTAssertEqual(ids(engine, 1, left), [1, 3])
        XCTAssertEqual(ids(engine, 2, right), [2, 4])
        XCTAssertEqual(engine.existingTree(forWorkspace: 1, screen: left)?.root.right?.window?.windowID, 3)
        XCTAssertEqual(engine.existingTree(forWorkspace: 2, screen: right)?.root.left?.window?.windowID, 2)
    }

    func testSwapAcrossScreensWithASoleWindowOnEachSide() {
        let engine = makeEngine()
        let (w1, w2) = (makeWindow(id: 1), makeWindow(id: 2))
        engine.seedTree([w1], onWorkspace: 1, screen: left)
        engine.seedTree([w2], onWorkspace: 2, screen: right)

        XCTAssertTrue(engine.swapWindows(w2, onWorkspace: 2, screen: right,
                                         with: w1, onWorkspace: 1, screen: left))
        XCTAssertEqual(ids(engine, 1, left), [2])
        XCTAssertEqual(ids(engine, 2, right), [1])
    }

    func testSwapAcrossScreensRefusesAWindowNotInItsTree() {
        let engine = makeEngine()
        let (w1, w2, stranger) = (makeWindow(id: 1), makeWindow(id: 2), makeWindow(id: 99))
        engine.seedTree([w1], onWorkspace: 1, screen: left)
        engine.seedTree([w2], onWorkspace: 2, screen: right)

        XCTAssertFalse(engine.swapWindows(w2, onWorkspace: 2, screen: right,
                                          with: stranger, onWorkspace: 1, screen: left))
        XCTAssertEqual(ids(engine, 1, left), [1])
        XCTAssertEqual(ids(engine, 2, right), [2])
    }

    func testSwapAcrossScreensRefusesAMinimumTheOtherScreenCannotHold() {
        let engine = makeEngine()
        let (w1, w2, w3) = (makeWindow(id: 1), makeWindow(id: 2), makeWindow(id: 3))
        engine.seedTree([w1], onWorkspace: 1, screen: left)
        engine.seedTree([w2, w3], onWorkspace: 2, screen: right)
        // wider than the whole right screen
        w1.observedMinSize = CGSize(width: 1000, height: 0)
        w1.minSizeProvenance = .seeded

        XCTAssertFalse(engine.canSwapWindows(w1, onWorkspace: 1, screen: left,
                                             with: w2, onWorkspace: 2, screen: right))
        XCTAssertFalse(engine.swapWindows(w1, onWorkspace: 1, screen: left,
                                          with: w2, onWorkspace: 2, screen: right))
        XCTAssertEqual(ids(engine, 1, left), [1])
        XCTAssertEqual(ids(engine, 2, right), [2, 3])
    }

    /// the right screen's pass, laid out first, cannot read w1 back.
    func testSwapAcrossScreensRestoresBothTreesWhenTheFirstScreenRefuses() {
        assertRefusedSwapRestoresBothTrees(unreadable: 1)
    }

    /// the right screen's pass takes w1 and is accepted; the left screen's
    /// then cannot read w2 back. both trees go back as they were.
    func testSwapAcrossScreensRestoresBothTreesWhenTheSecondScreenRefuses() {
        assertRefusedSwapRestoresBothTrees(unreadable: 2)
    }

    // a window arriving on a screen with a Hypr+F maximized tile ends that
    // maximize, as a newcomer moved there with Hypr+Ctrl+arrow does
    func testSwapAcrossScreensEndsTheDestinationsMaximize() {
        var sizes: [CGWindowID: CGSize] = [:]
        var positions: [CGWindowID: CGPoint] = [:]
        let engine = makeEngine(io: { _, generation in
            FrameSizingIO(
                setMessagingTimeout: { _, _ in .success },
                writeSize: { id, size, _ in sizes[id] = size; return .success },
                writePosition: { id, position, _ in positions[id] = position; return .success },
                readPosition: { id, _ in (.success, positions[id] ?? .zero) },
                readSize: { id, _ in (.success, sizes[id] ?? CGSize(width: 100, height: 100)) },
                now: { 0 }, sleep: { _ in }, currentGeneration: generation)
        })
        let (w1, w2, w3, w4) = (makeWindow(id: 1), makeWindow(id: 2), makeWindow(id: 3), makeWindow(id: 4))
        engine.seedTree([w1, w2], onWorkspace: 1, screen: left)
        engine.seedTree([w3, w4], onWorkspace: 2, screen: right)
        XCTAssertEqual(engine.maximize(w4, onWorkspace: 2, screen: right), .maximized)
        let full = engine.fullFrame(onWorkspace: 2, screen: right)
        XCTAssertEqual(sizes[4], full.size)

        XCTAssertTrue(engine.swapWindows(w2, onWorkspace: 1, screen: left,
                                         with: w3, onWorkspace: 2, screen: right))

        XCTAssertNil(engine.maximizedWindowID(onWorkspace: 2, screen: right))
        XCTAssertFalse(engine.isMaximized(4))
        XCTAssertEqual(ids(engine, 2, right), [2, 4])
        // both back at tile size, side by side
        let w4Width = sizes[4]?.width ?? 0
        XCTAssertLessThan(w4Width, full.width)
        XCTAssertEqual(sizes[2]?.width ?? 0, w4Width, accuracy: 1)
    }

    // a swap the destination refuses puts its maximize back with its tree
    func testARefusedSwapAcrossScreensKeepsTheDestinationsMaximize() {
        var positions: [CGWindowID: CGPoint] = [:]
        var sizes: [CGWindowID: CGSize] = [:]
        var now: TimeInterval = 0
        let engine = makeEngine(io: { _, generation in
            FrameSizingIO(
                setMessagingTimeout: { _, _ in .success },
                writeSize: { id, size, _ in sizes[id] = size; return .success },
                writePosition: { id, position, _ in positions[id] = position; return .success },
                // w1 can't be read back once it's written: the right screen,
                // laid out second, refuses it
                readPosition: { id, _ in
                    id == 1 && positions[id] != nil ? (.cannotComplete, nil) : (.success, positions[id] ?? .zero)
                },
                readSize: { id, _ in (.success, sizes[id] ?? CGSize(width: 100, height: 100)) },
                now: { now }, sleep: { now += $0 }, currentGeneration: generation)
        })
        let (w1, w2, w3) = (makeWindow(id: 1), makeWindow(id: 2), makeWindow(id: 3))
        engine.seedTree([w1], onWorkspace: 1, screen: left)
        engine.seedTree([w2, w3], onWorkspace: 2, screen: right)
        XCTAssertEqual(engine.maximize(w3, onWorkspace: 2, screen: right), .maximized)

        XCTAssertFalse(engine.swapWindows(w1, onWorkspace: 1, screen: left,
                                          with: w2, onWorkspace: 2, screen: right))

        XCTAssertEqual(ids(engine, 1, left), [1])
        XCTAssertEqual(ids(engine, 2, right), [2, 3])
        XCTAssertEqual(engine.maximizedWindowID(onWorkspace: 2, screen: right), 3)
        XCTAssertEqual(sizes[3], engine.fullFrame(onWorkspace: 2, screen: right).size)
    }

    // the same-screen swap leaves another screen's maximize alone
    func testSwapOnOneScreenKeepsAnotherScreensMaximize() {
        let engine = makeEngine()
        let (w1, w2, w3, w4) = (makeWindow(id: 1), makeWindow(id: 2), makeWindow(id: 3), makeWindow(id: 4))
        engine.seedTree([w1, w2], onWorkspace: 1, screen: left)
        engine.seedTree([w3, w4], onWorkspace: 2, screen: right)
        XCTAssertEqual(engine.maximize(w4, onWorkspace: 2, screen: right), .maximized)

        XCTAssertTrue(engine.swapWindows(w1, w2, onWorkspace: 1, screen: left))
        XCTAssertEqual(engine.maximizedWindowID(onWorkspace: 2, screen: right), 4)
    }

    private func assertRefusedSwapRestoresBothTrees(unreadable: CGWindowID,
                                                    line: UInt = #line) {
        var positions: [CGWindowID: CGPoint] = [:]
        var sizes: [CGWindowID: CGSize] = [:]
        var now: TimeInterval = 0
        let engine = makeEngine(io: { _, generation in
            FrameSizingIO(
                setMessagingTimeout: { _, _ in .success },
                writeSize: { id, size, _ in sizes[id] = size; return .success },
                writePosition: { id, position, _ in positions[id] = position; return .success },
                readPosition: { id, _ in
                    id == unreadable && positions[id] != nil ? (.cannotComplete, nil)
                        : (.success, positions[id] ?? .zero)
                },
                readSize: { id, _ in (.success, sizes[id] ?? CGSize(width: 100, height: 100)) },
                now: { now }, sleep: { now += $0 }, currentGeneration: generation)
        })
        let (w1, w2) = (makeWindow(id: 1), makeWindow(id: 2))
        engine.seedTree([w1], onWorkspace: 1, screen: left)
        engine.seedTree([w2], onWorkspace: 2, screen: right)

        XCTAssertFalse(engine.swapWindows(w2, onWorkspace: 2, screen: right,
                                          with: w1, onWorkspace: 1, screen: left), line: line)
        XCTAssertEqual(ids(engine, 1, left), [1], line: line)
        XCTAssertEqual(ids(engine, 2, right), [2], line: line)
    }
}

private final class CrossSwapLeftScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 0, y: 0, width: 1920, height: 1080) }
    override var visibleFrame: NSRect { frame }
}

private final class CrossSwapRightScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 1920, y: 0, width: 800, height: 600) }
    override var visibleFrame: NSRect { frame }
}

// the owner's desk, 2026-11-29: an ultrawide main display and a portrait one
// to its left. macOS keeps a window on its screen, so a move that would hang
// it below the bottom pushes it up, no higher than the menu bar, and a size
// is held to the bottom of the screen the app thinks the window is on. The
// app catches up with a move only once it is asked something, the way the
// settle's reads give it time.
final class EngineCrossScreenSwapClampTests: XCTestCase {

    private let ultrawide = ClampUltrawideScreen()
    private let portrait = ClampPortraitScreen()

    private final class Desk {
        struct Screen { let full: CGRect; let visible: CGRect }
        let screens: [Screen]
        var frames: [CGWindowID: CGRect] = [:]
        var appScreen: [CGWindowID: Int] = [:]
        var pending: [CGWindowID: Int] = [:]
        var minimumHeight: [CGWindowID: CGFloat] = [:]
        var time: TimeInterval = 0

        init(_ screens: [Screen]) { self.screens = screens }

        func place(_ id: CGWindowID, _ frame: CGRect) {
            frames[id] = frame
            appScreen[id] = screens.firstIndex { $0.full.contains(frame.origin) }
        }

        private func catchUp(_ id: CGWindowID) {
            if let screen = pending.removeValue(forKey: id) { appScreen[id] = screen }
        }

        func io(generation: @escaping () -> UInt64) -> FrameSizingIO {
            FrameSizingIO(
                setMessagingTimeout: { _, _ in .success },
                writeSize: { [unowned self] id, size, _ in
                    var frame = frames[id] ?? .zero
                    var height = max(size.height, minimumHeight[id] ?? 0)
                    if let index = appScreen[id] {
                        height = min(height, screens[index].full.maxY - frame.minY)
                    }
                    frame.size = CGSize(width: size.width, height: height)
                    frames[id] = frame
                    return .success
                },
                writePosition: { [unowned self] id, position, _ in
                    var frame = frames[id] ?? .zero
                    var origin = position
                    if let index = screens.firstIndex(where: { $0.full.contains(position) }) {
                        let screen = screens[index]
                        origin.y = max(screen.visible.minY, min(position.y, screen.full.maxY - frame.height))
                        pending[id] = index
                    }
                    frame.origin = origin
                    frames[id] = frame
                    return .success
                },
                readPosition: { [unowned self] id, _ in
                    catchUp(id)
                    return (.success, frames[id]?.origin ?? .zero)
                },
                readSize: { [unowned self] id, _ in
                    catchUp(id)
                    return (.success, frames[id]?.size ?? .zero)
                },
                now: { [unowned self] in time }, sleep: { [unowned self] in time += $0 },
                currentGeneration: generation)
        }
    }

    private func setUp(_ desk: Desk) -> (TilingEngine, tall: HyprWindow, left: HyprWindow, right: HyprWindow) {
        let engine = TilingEngine(
            displayManager: DisplayManager(screenSource: { [ultrawide, portrait] in [ultrawide, portrait] }),
            frameSizingIOFactory: { _, generation in desk.io(generation: generation) })
        let (left, right, tall) = (makeWindow(id: 1), makeWindow(id: 2), makeWindow(id: 3))
        for (window, frame) in engine.seedTree([left, right], onWorkspace: 2, screen: ultrawide)
            + engine.seedTree([tall], onWorkspace: 1, screen: portrait) {
            desk.place(window.windowID, frame)
        }
        return (engine, tall, left, right)
    }

    private func makeDesk() -> Desk {
        Desk([.init(full: CGRect(x: 0, y: 0, width: 3440, height: 1440),
                    visible: CGRect(x: 0, y: 30, width: 3440, height: 1312)),
              .init(full: CGRect(x: -1080, y: -96, width: 1080, height: 1920),
                    visible: CGRect(x: -1080, y: -96, width: 1080, height: 1890))])
    }

    /// a window taller than the ultrawide swaps into its left tile, and the
    /// wide one goes to the portrait. both ways round
    func testATallWindowSwapsOntoAShorterScreenFromEitherSide() {
        for focusedOnPortrait in [false, true] {
            let desk = makeDesk()
            let (engine, tall, left, _) = setUp(desk)
            let before = desk.frames
            XCTAssertGreaterThan(before[3]?.height ?? 0, 1440, "the tall window can't stand on the ultrawide")

            let accepted = focusedOnPortrait
                ? engine.swapWindows(tall, onWorkspace: 1, screen: portrait,
                                     with: left, onWorkspace: 2, screen: ultrawide)
                : engine.swapWindows(left, onWorkspace: 2, screen: ultrawide,
                                     with: tall, onWorkspace: 1, screen: portrait)

            XCTAssertTrue(accepted, "focused on the portrait: \(focusedOnPortrait)")
            XCTAssertEqual(desk.frames[3], before[1], "the tall window takes the left tile exactly")
            XCTAssertEqual(desk.frames[1], before[3], "the wide window takes the portrait tile exactly")
            XCTAssertEqual(desk.frames[2], before[2])
            XCTAssertEqual(engine.existingTree(forWorkspace: 2, screen: ultrawide)?.allWindows.map(\.windowID), [3, 2])
        }
    }

    /// the tall window refuses its ultrawide tile. the rollback takes it
    /// home at its whole height, and nothing else moves
    func testARefusedSwapPutsTheTallWindowBackWhole() {
        let desk = makeDesk()
        let (engine, tall, left, _) = setUp(desk)
        let before = desk.frames
        desk.minimumHeight[3] = 1400

        XCTAssertFalse(engine.swapWindows(left, onWorkspace: 2, screen: ultrawide,
                                          with: tall, onWorkspace: 1, screen: portrait))

        XCTAssertEqual(desk.frames, before)
        XCTAssertEqual(engine.existingTree(forWorkspace: 2, screen: ultrawide)?.allWindows.map(\.windowID), [1, 2])
        XCTAssertEqual(engine.existingTree(forWorkspace: 1, screen: portrait)?.allWindows.map(\.windowID), [3])
    }

    func testStagingPinsAnAxisTheOldSizeCannotStandOnToItsNearEdge() {
        let usable = CGRect(x: 0, y: 30, width: 3440, height: 1312)
        let staging = TilingEngine.stagingOrigins(
            originals: [3: CGRect(x: -1072, y: -88, width: 1064, height: 1874)],
            targets: [(3, CGRect(x: 8, y: 38, width: 1708, height: 1296))],
            destination: usable)
        XCTAssertEqual(staging, [3: CGPoint(x: 8, y: 30)])
    }
}

private final class ClampUltrawideScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 0, y: 0, width: 3440, height: 1440) }
    // menu bar 30 at the top, Dock 98 at the bottom
    override var visibleFrame: NSRect { NSRect(x: 0, y: 98, width: 3440, height: 1312) }
}

private final class ClampPortraitScreen: SyntheticScreen {
    // cg (-1080, -96, 1080, 1920), usable (-1080, -96, 1080, 1890)
    override var frame: NSRect { NSRect(x: -1080, y: -384, width: 1080, height: 1920) }
    override var visibleFrame: NSRect { NSRect(x: -1080, y: -354, width: 1080, height: 1890) }
}
