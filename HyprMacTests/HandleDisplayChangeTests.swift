import XCTest
import Cocoa
@testable import HyprMac

// HandleDisplayChangeTests cover the orphan-and-prune path of
// TilingEngine.handleDisplayChange, a tree already on its home, and migration
// (the unverified mark carrying over, colliding trees merging on synthetic
// screens). the classes below cover display fingerprints and returning screens.

final class HandleDisplayChangeTests: XCTestCase {

    private var displayManager: DisplayManager!
    private var engine: TilingEngine!
    private var screen: NSScreen!

    override func setUpWithError() throws {
        displayManager = DisplayManager()
        engine = TilingEngine(displayManager: displayManager)
        guard let main = NSScreen.main ?? NSScreen.screens.first else {
            throw XCTSkip("no NSScreen available — test requires a display")
        }
        screen = main
    }

    func testHandleDisplayChangePrunesOrphanedTrees() {
        // seed a tree
        engine.seedTree([makeWindow(id: 1), makeWindow(id: 2)],
                                 onWorkspace: 1, screen: screen)
        XCTAssertNotNil(engine.existingTree(forWorkspace: 1, screen: screen))

        // simulate the screen vanishing with no home-screen destination
        engine.handleDisplayChange(currentScreens: [], homeScreenForWorkspace: { _ in nil })

        // tree should be pruned
        XCTAssertNil(engine.existingTree(forWorkspace: 1, screen: screen))
    }

    func testAMigratedTreeCarriesItsUnverifiedMark() throws {
        let trace = MigrationTrace()
        let engine = TilingEngine(displayManager: DisplayManager(),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let windows = (961...962).map {
            HyprWindow(element: AXUIElementCreateApplication(99996), windowID: CGWindowID($0),
                       ownerPID: 99996)
        }
        let usable = engine.displayManager.cgRect(for: screen)
        for (index, window) in windows.enumerated() {
            trace.frames[window.windowID] = CGRect(x: usable.minX + 20 + CGFloat(index) * 150,
                                                   y: usable.minY + 20, width: 120, height: 120)
        }
        engine.tileWindows(windows, onWorkspace: 1, screen: screen)
        XCTAssertFalse(engine.intendedTileRects().isEmpty)

        trace.rejectNextRead = true
        engine.tileWindows(windows, onWorkspace: 1, screen: screen)
        XCTAssertTrue(engine.intendedTileRects().isEmpty)

        // the workspace's home moves to a screen that is not in the manager's
        // live list, so the tree migrates and the claim has to go with it
        let destination = MigrationScreen()
        engine.handleDisplayChange(currentScreens: [screen, destination],
                                   homeScreenForWorkspace: { _ in destination })

        XCTAssertNotNil(engine.existingTree(forWorkspace: 1, screen: destination))
        XCTAssertEqual(engine.unverifiedGeometryWindowIDs, Set(windows.map(\.windowID)),
                       "a migrated tree has still never had a layout accepted")
    }

    func testHandleDisplayChangeIsNoopWhenTreeOnItsHome() {
        engine.seedTree([makeWindow(id: 1), makeWindow(id: 2)],
                                 onWorkspace: 1, screen: screen)
        let tree = engine.existingTree(forWorkspace: 1, screen: screen)
        XCTAssertNotNil(tree)
        let countBefore = tree?.allWindows.count

        // a tree already sitting on its workspace's current home is left alone.
        // (a nil home means "no live home" and prunes — covered above.)
        engine.handleDisplayChange(currentScreens: [screen], homeScreenForWorkspace: { _ in self.screen })

        XCTAssertNotNil(engine.existingTree(forWorkspace: 1, screen: screen))
        XCTAssertEqual(engine.existingTree(forWorkspace: 1, screen: screen)?.allWindows.count, countBefore)
    }
}

final class FitAwareDisplayMigrationTests: XCTestCase {
    func testCollidingMigrationsDoNotMergeWindowsWhoseKnownMinimumsCannotFit() throws {
        let left = CollisionScreen(x: 0, width: 1400)
        let right = CollisionScreen(x: 2000, width: 1400)
        let destination = CollisionScreen(x: 4000, width: 1400)
        let displayManager = DisplayManager(screenSource: { [left, right, destination] })
        let engine = TilingEngine(displayManager: displayManager)
        let first = makeWindow(id: 971)
        let second = makeWindow(id: 972)
        first.observedMinSize = CGSize(width: 1000, height: 500)
        second.observedMinSize = CGSize(width: 1000, height: 500)

        engine.seedTree([first], onWorkspace: 1, screen: left)
        engine.seedTree([second], onWorkspace: 1, screen: right)

        engine.handleDisplayChange(currentScreens: [destination],
                                   homeScreenForWorkspace: { _ in destination })

        let migrated = try XCTUnwrap(engine.existingTree(forWorkspace: 1,
                                                         screen: destination))
        XCTAssertEqual(migrated.allWindows.count, 1,
                       "migration must use the same geometric fit decision as admission")
    }

    // MARK: - the judge at the publish point

    /// windows with observed floors, primed into the engine's memory as a
    /// tile pass would. a zero side means no floor on that axis
    private func floored(_ floors: [CGWindowID: CGSize]) -> [HyprWindow] {
        floors.keys.sorted().map { id in
            let window = makeWindow(id: id)
            window.observedMinSize = floors[id]
            window.minSizeProvenance = .observed
            return window
        }
    }

    private func layout(_ tree: BSPTree, on screen: NSScreen, engine: TilingEngine) -> [CGWindowID: CGRect] {
        Dictionary(uniqueKeysWithValues: tree.layout(in: engine.displayManager.cgRect(for: screen),
                                                     gap: engine.gapSize, padding: engine.outerPadding)
            .map { ($0.0.windowID, $0.1) })
    }

    /// the bug's unplug: a pair stacked on a portrait home moves to a
    /// landscape built-in where its known floors only fit stacked. the
    /// migration publishes it stacked, and writes nothing
    func testPortraitToLandscapeMigrationStacksAKnownInfeasibleSplit() throws {
        let portrait = CollisionScreen(x: 0, width: 1080, height: 1920)
        let landscape = CollisionScreen(x: 2000, width: 1512, height: 982)
        let trace = FloorTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [portrait, landscape] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let windows = floored([981: CGSize(width: 639, height: 300), 982: CGSize(width: 1064, height: 300)])
        engine.seedTree(windows, onWorkspace: 1, screen: portrait)

        engine.handleDisplayChange(currentScreens: [landscape], homeScreenForWorkspace: { _ in landscape })

        let migrated = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: landscape))
        XCTAssertEqual(migrated.root.splitOverride, .vertical, "published stacked")
        XCTAssertTrue(migrated.root.splitOverrideIsAutomatic)
        XCTAssertEqual(migrated.lastLayoutRect, engine.displayManager.cgRect(for: landscape),
                       "the pin was chosen for this rect, so the reveal keeps it")
        XCTAssertEqual(trace.sizeWrites, 0, "a publish point writes nothing")
    }

    /// a pair stacked on a portrait home that fits neither side by side nor
    /// stacked on the landscape one: the migration publishes the one that
    /// fits, queues the other to float in place, and writes nothing
    func testMigrationWhereNothingFitsQueuesADrop() throws {
        let portrait = CollisionScreen(x: 0, width: 1080, height: 1920)
        let landscape = CollisionScreen(x: 2000, width: 1512, height: 982)
        let trace = FloorTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [portrait, landscape] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let windows = floored([981: CGSize(width: 1000, height: 900), 982: CGSize(width: 1000, height: 900)])
        engine.seedTree(windows, onWorkspace: 1, screen: portrait)
        XCTAssertEqual(engine.existingTree(forWorkspace: 1, screen: portrait)?.allWindows.count, 2,
                       "precondition: both fit the portrait home")

        engine.handleDisplayChange(currentScreens: [landscape], homeScreenForWorkspace: { _ in landscape })

        let migrated = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: landscape))
        let kept = Set(migrated.allWindows.map(\.windowID))
        XCTAssertEqual(kept.count, 1, "one window kept: \(kept)")
        let drops = engine.takeFitDrops()
        XCTAssertEqual(drops.count, 1)
        XCTAssertEqual(drops.first?.workspace, 1)
        XCTAssertEqual(drops.first?.ids, Set<CGWindowID>([981, 982]).subtracting(kept))
        XCTAssertTrue(engine.takeFitDrops().isEmpty, "taken once")
        XCTAssertEqual(trace.sizeWrites, 0, "a publish point writes nothing")
    }

    /// a recovery wired to the engine and the trace, as WindowManager wires
    /// it. `visible` says which workspaces are shown
    private func recovery(_ engine: TilingEngine, _ trace: FloorTrace, _ windows: [HyprWindow],
                          screen: NSScreen, visible: @escaping () -> Bool,
                          floated: @escaping (CGWindowID) -> Void) -> (AdmissionRecovery, () -> Void) {
        let recovery = AdmissionRecovery()
        var timers: [() -> Void] = []
        var floating: Set<CGWindowID> = []
        let byID = Dictionary(uniqueKeysWithValues: windows.map { ($0.windowID, $0) })
        recovery.schedule = { _, body in timers.append(body) }
        recovery.workspaceFor = { byID[$0] == nil ? nil : 1 }
        recovery.homeScreenForWorkspace = { _ in screen }
        recovery.isWorkspaceVisible = { _ in visible() }
        recovery.isFloating = { floating.contains($0) }
        recovery.liveWindow = { byID[$0] }
        recovery.isReadable = { _ in true }
        recovery.isTiled = { id in engine.windowIDs(inTreeForWorkspace: 1, screen: screen).contains(id) }
        recovery.frameOf = { trace.frames[$0.windowID] }
        recovery.usableFrame = { engine.displayManager.cgRect(for: $0) }
        recovery.placeOnScreen = { window, frame, _ in trace.frames[window.windowID] = frame }
        recovery.floatInPlace = { window, _ in floating.insert(window.windowID); floated(window.windowID) }
        engine.pendingRecoverySource = { recovery.pendingWindowIDs }
        let fire = {
            let due = timers
            timers = []
            for timer in due { timer() }
        }
        return (recovery, fire)
    }

    /// a hidden workspace migrates to a smaller screen where its pair does
    /// not fit. the dropped window stays parked in the corner until the
    /// reveal, and floats on the screen, not in the corner
    func testAWindowDroppedWhileHiddenFloatsOnScreenAtTheReveal() throws {
        let big = CollisionScreen(x: 0, width: 2560, height: 1440)
        let landscape = CollisionScreen(x: 3000, width: 1512, height: 982)
        let trace = FloorTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [big, landscape] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let windows = floored([981: CGSize(width: 1000, height: 600), 982: CGSize(width: 1000, height: 600)])
        engine.seedTree(windows, onWorkspace: 1, screen: big)
        let usable = engine.displayManager.cgRect(for: landscape)
        let corner = CGRect(x: usable.maxX - 1, y: usable.maxY - 1, width: 1000, height: 600)
        for window in windows {
            trace.frames[window.windowID] = corner
            trace.floors[window.windowID] = window.observedMinSize
        }
        var shown = false
        var floated: [CGWindowID] = []
        let (recovery, fire) = self.recovery(engine, trace, windows, screen: landscape,
                                             visible: { shown }, floated: { floated.append($0) })

        engine.handleDisplayChange(currentScreens: [landscape], homeScreenForWorkspace: { _ in landscape })
        recovery.noteDropped(engine.takeFitDrops())
        let dropped = try XCTUnwrap(recovery.pendingWindowIDs.first)
        fire()
        XCTAssertEqual(recovery.phase(of: dropped), .awaitingEvidence, "hidden: it waits for the reveal")
        XCTAssertEqual(trace.frames[dropped], corner)

        shown = true
        recovery.note(engine.tileWindows(windows, onWorkspace: 1, screen: landscape))
        XCTAssertEqual(trace.frames[dropped], corner, "the reveal's pass wrote it nothing")
        recovery.noteEvidence(for: dropped)

        XCTAssertEqual(floated, [dropped])
        let frame = try XCTUnwrap(trace.frames[dropped])
        XCTAssertTrue(usable.contains(frame), "floated on the screen, not in the corner: \(frame)")
    }

    /// a reveal whose pass leaves one parked window out writes it nothing.
    /// it floats on the screen, not in the corner
    func testAWindowLeftOutOfARevealFloatsOnScreen() throws {
        let landscape = CollisionScreen(x: 0, width: 1512, height: 982)
        let trace = FloorTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [landscape] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let windows = floored([981: CGSize(width: 1000, height: 600), 982: CGSize(width: 1000, height: 600)])
        engine.seedTree(windows, onWorkspace: 1, screen: landscape)
        let usable = engine.displayManager.cgRect(for: landscape)
        let corner = CGRect(x: usable.maxX - 1, y: usable.maxY - 1, width: 1000, height: 600)
        for window in windows {
            trace.frames[window.windowID] = corner
            trace.floors[window.windowID] = window.observedMinSize
        }
        var floated: [CGWindowID] = []
        let (recovery, fire) = self.recovery(engine, trace, windows, screen: landscape,
                                             visible: { true }, floated: { floated.append($0) })

        recovery.note(engine.tileWindows(windows, onWorkspace: 1, screen: landscape))
        let kept = engine.windowIDs(inTreeForWorkspace: 1, screen: landscape)
        XCTAssertEqual(kept.count, 1)
        let out = try XCTUnwrap(Set<CGWindowID>([981, 982]).subtracting(kept).first)
        XCTAssertEqual(trace.frames[out], corner, "precondition: never written")
        fire()

        XCTAssertEqual(floated, [out])
        let frame = try XCTUnwrap(trace.frames[out])
        XCTAssertTrue(usable.contains(frame), "floated on the screen, not in the corner: \(frame)")
    }

    /// a lone window wider than the new screen stays tiled, as before the
    /// drop channel: a lone tile overlaps nothing
    func testALoneTooWideWindowIsNeverDroppedAtAPublishPoint() throws {
        let big = CollisionScreen(x: 0, width: 2560, height: 1440)
        let landscape = CollisionScreen(x: 3000, width: 1512, height: 982)
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [big, landscape] }))
        let windows = floored([981: CGSize(width: 1600, height: 300)])
        engine.seedTree(windows, onWorkspace: 1, screen: big)

        engine.handleDisplayChange(currentScreens: [landscape], homeScreenForWorkspace: { _ in landscape })

        XCTAssertTrue(engine.takeFitDrops().isEmpty)
        XCTAssertEqual(engine.windowIDs(inTreeForWorkspace: 1, screen: landscape), [981])
    }

    /// two windows each too wide alone: one stays tiled, the other floats
    func testTwoTooWideWindowsKeepOneTiled() throws {
        let big = CollisionScreen(x: 0, width: 3840, height: 1440)
        let landscape = CollisionScreen(x: 4000, width: 1512, height: 982)
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [big, landscape] }))
        let windows = floored([981: CGSize(width: 1600, height: 300), 982: CGSize(width: 1600, height: 300)])
        engine.seedTree(windows, onWorkspace: 1, screen: big)
        XCTAssertEqual(engine.existingTree(forWorkspace: 1, screen: big)?.allWindows.count, 2,
                       "precondition: both fit the wide home")

        engine.handleDisplayChange(currentScreens: [landscape], homeScreenForWorkspace: { _ in landscape })

        let kept = engine.windowIDs(inTreeForWorkspace: 1, screen: landscape)
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(Set(engine.takeFitDrops().flatMap(\.ids)), Set<CGWindowID>([981, 982]).subtracting(kept))
    }

    /// a tree whose floors still fit after the move is published as it was
    func testMigrationLeavesAFittingTreeAlone() throws {
        let portrait = CollisionScreen(x: 0, width: 1080, height: 1920)
        let landscape = CollisionScreen(x: 2000, width: 1512, height: 982)
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [portrait, landscape] }))
        let windows = floored([983: CGSize(width: 300, height: 300), 984: CGSize(width: 300, height: 300)])
        engine.seedTree(windows, onWorkspace: 1, screen: portrait)
        let tree = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: portrait))
        // the turn drops smart insert's automatic pin, as it always has
        let expected = tree.deepClone()
        expected.dropAutomaticSplitOverrides(ifTurnedTo: engine.displayManager.cgRect(for: landscape))

        engine.handleDisplayChange(currentScreens: [landscape], homeScreenForWorkspace: { _ in landscape })

        let migrated = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: landscape))
        XCTAssertTrue(migrated === tree)
        XCTAssertEqual(migrated.structuralFingerprint(), expected.structuralFingerprint())
        XCTAssertNil(migrated.root.splitOverride, "dwindle reads the new rect: side by side")
    }

    /// a migrated pair lands on a screen that already holds the workspace's
    /// tree. the larger tree is kept, the other's window merged by placement,
    /// and the kept tree is judged before it is published
    func testCollisionJudgesTheKeptTree() throws {
        let wide = CollisionScreen(x: 0, width: 2400)
        let destination = CollisionScreen(x: 3000, width: 1400)
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [wide, destination] }))
        let pair = floored([985: CGSize(width: 1000, height: 200), 986: CGSize(width: 1000, height: 200)])
        let guest = makeWindow(id: 987)
        engine.seedTree(pair, onWorkspace: 1, screen: wide)
        // the destination is ws1's home and holds a smaller tree already
        engine.seedTree([guest], onWorkspace: 1, screen: destination)

        engine.handleDisplayChange(currentScreens: [destination], homeScreenForWorkspace: { _ in destination })

        let kept = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: destination))
        XCTAssertNil(engine.existingTree(forWorkspace: 1, screen: wide))
        let slots = layout(kept, on: destination, engine: engine)
        for id: CGWindowID in [985, 986] {
            let slot = try XCTUnwrap(slots[id], "\(id) is kept")
            XCTAssertGreaterThanOrEqual(slot.width + TilingConfig.minSizeConflictSlackPx, 1000,
                                        "\(id) gets its observed floor: \(slots)")
        }
    }

    /// the kept tree is judged before the other tree's windows are placed
    /// into it, so a guest that fits beside the stacked pair is merged
    /// instead of refused against side-by-side leaves that never fit
    func testCollisionJudgesTheKeptTreeBeforeMerging() throws {
        let wide = CollisionScreen(x: 0, width: 2400)
        let destination = CollisionScreen(x: 3000, width: 1400)
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [wide, destination] }))
        let pair = floored([985: CGSize(width: 1000, height: 200), 986: CGSize(width: 1000, height: 200)])
        let guest = floored([987: CGSize(width: 600, height: 200)])
        engine.seedTree(pair, onWorkspace: 1, screen: wide)
        engine.seedTree(guest, onWorkspace: 1, screen: destination)

        engine.handleDisplayChange(currentScreens: [destination], homeScreenForWorkspace: { _ in destination })

        let kept = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: destination))
        XCTAssertEqual(Set(kept.allWindows.map(\.windowID)), [985, 986, 987], "the guest was merged")
        let slots = layout(kept, on: destination, engine: engine)
        let floors: [CGWindowID: CGSize] = [985: CGSize(width: 1000, height: 200),
                                            986: CGSize(width: 1000, height: 200),
                                            987: CGSize(width: 600, height: 200)]
        for (id, floor) in floors {
            let slot = try XCTUnwrap(slots[id])
            XCTAssertGreaterThanOrEqual(slot.width + TilingConfig.minSizeConflictSlackPx, floor.width, "\(id): \(slots)")
            XCTAssertGreaterThanOrEqual(slot.height + TilingConfig.minSizeConflictSlackPx, floor.height, "\(id): \(slots)")
        }
    }

    /// a split the user stacked on a tall screen no longer fits stacked on a
    /// shorter one. the pin gives way to the axis that fits
    func testAUserPinGivesWayAfterADisplayChange() throws {
        let tall = CollisionScreen(x: 0, width: 2400, height: 1600)
        let short = CollisionScreen(x: 3000, width: 1512, height: 982)
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [tall, short] }))
        let windows = floored([988: CGSize(width: 300, height: 600), 989: CGSize(width: 300, height: 600)])
        engine.seedTree(windows, onWorkspace: 1, screen: tall)
        let tree = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: tall))
        tree.root.splitOverride = .vertical
        XCTAssertFalse(tree.root.splitOverrideIsAutomatic, "precondition: a user pin")

        engine.handleDisplayChange(currentScreens: [short], homeScreenForWorkspace: { _ in short })

        let migrated = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: short))
        let rect = engine.displayManager.cgRect(for: short)
        XCTAssertEqual(migrated.root.direction(for: rect), .horizontal, "side by side now")
        XCTAssertTrue(migrated.root.splitOverride == nil || migrated.root.splitOverrideIsAutomatic,
                      "the user pin gave way to an automatic one")
    }

    /// the same stacked pin on a screen still tall enough stays the user's
    func testAUserPinThatStillFitsSurvivesADisplayChange() throws {
        let tall = CollisionScreen(x: 0, width: 2400, height: 1600)
        let other = CollisionScreen(x: 3000, width: 1512, height: 1300)
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [tall, other] }))
        let windows = floored([990: CGSize(width: 300, height: 600), 991: CGSize(width: 300, height: 600)])
        engine.seedTree(windows, onWorkspace: 1, screen: tall)
        let tree = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: tall))
        tree.root.splitOverride = .vertical

        engine.handleDisplayChange(currentScreens: [other], homeScreenForWorkspace: { _ in other })

        let migrated = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: other))
        XCTAssertEqual(migrated.root.splitOverride, .vertical)
        XCTAssertFalse(migrated.root.splitOverrideIsAutomatic, "still the user's pin")
    }

    /// a resume from Pause migrates through the same call, judged the same way.
    /// no test seam reaches `reconcileAfterResume` or the log, so the wiring
    /// is read from the source: the resume passes `source: "resume"`, and the
    /// settled reconcile does not
    func testResumeJudgesTreesLikeADisplayChange() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("HyprMac/Core/WindowManager.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        func body(of name: String) throws -> Substring {
            let start = try XCTUnwrap(text.range(of: "private func \(name)("), "\(name) not found")
            let rest = text[start.upperBound...]
            let end = rest.range(of: "\n    }\n")?.lowerBound ?? rest.endIndex
            return rest[..<end]
        }
        let resume = try body(of: "reconcileAfterResume")
        XCTAssertTrue(resume.contains("tilingEngine.handleDisplayChange("))
        XCTAssertTrue(resume.contains("source: \"resume\""), "the resume names itself in the layout fit lines")
        XCTAssertFalse(try body(of: "reconcileAfterDisplayChange").contains("source: \"resume\""))

        let portrait = CollisionScreen(x: 0, width: 1080, height: 1920)
        let landscape = CollisionScreen(x: 2000, width: 1512, height: 982)
        let trace = FloorTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [portrait, landscape] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let windows = floored([992: CGSize(width: 639, height: 300), 993: CGSize(width: 1064, height: 300)])
        engine.seedTree(windows, onWorkspace: 1, screen: portrait)

        engine.handleDisplayChange(currentScreens: [landscape], homeScreenForWorkspace: { _ in landscape },
                                   source: "resume")

        let migrated = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: landscape))
        let slots = layout(migrated, on: landscape, engine: engine)
        XCTAssertEqual(slots[992]?.minX, slots[993]?.minX, "stacked: \(slots)")
        XCTAssertGreaterThanOrEqual((slots[993]?.width ?? 0) + TilingConfig.minSizeConflictSlackPx, 1064)
        XCTAssertEqual(trace.sizeWrites, 0)
    }
}

private final class MigrationScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 6000, y: 0, width: 1400, height: 900) }
    override var visibleFrame: NSRect { frame }
}

private final class CollisionScreen: SyntheticScreen {
    let bounds: NSRect

    init(x: CGFloat, width: CGFloat, height: CGFloat = 900) {
        bounds = NSRect(x: x, y: 0, width: width, height: height)
        super.init()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var frame: NSRect { bounds }
    override var visibleFrame: NSRect { bounds }
}

private final class MigrationTrace {
    var frames: [CGWindowID: CGRect] = [:]
    var rejectNextRead = false
    private var wrote = false
    private var now: TimeInterval = 0

    func io(_ generation: @escaping () -> UInt64) -> FrameSizingIO {
        FrameSizingIO(setMessagingTimeout: { _, _ in .success },
                      writeSize: { [self] id, size, _ in wrote = true; frames[id]?.size = size; return .success },
                      writePosition: { [self] id, position, _ in frames[id]?.origin = position; return .success },
                      readPosition: { [self] id, _ in
                          if wrote && rejectNextRead { rejectNextRead = false; return (.cannotComplete, nil) }
                          return (.success, frames[id]?.origin)
                      },
                      readSize: { [self] id, _ in (.success, frames[id]?.size) },
                      now: { [self] in now }, sleep: { [self] in now += $0 },
                      currentGeneration: generation)
    }
}

/// `MigrationTrace` with floors: every write lands, but a size under a
/// window's floor reads back at the floor, as a real app keeps it
private final class FloorTrace {
    var frames: [CGWindowID: CGRect] = [:]
    var floors: [CGWindowID: CGSize] = [:]
    private(set) var sizeWrites = 0
    private var now: TimeInterval = 0

    func io(_ generation: @escaping () -> UInt64) -> FrameSizingIO {
        FrameSizingIO(setMessagingTimeout: { _, _ in .success },
                      writeSize: { [self] id, size, _ in
                          sizeWrites += 1
                          let floor = floors[id] ?? .zero
                          frames[id, default: .zero].size = CGSize(width: max(size.width, floor.width),
                                                                    height: max(size.height, floor.height))
                          return .success
                      },
                      writePosition: { [self] id, position, _ in frames[id, default: .zero].origin = position; return .success },
                      readPosition: { [self] id, _ in (.success, frames[id]?.origin) },
                      readSize: { [self] id, _ in (.success, frames[id]?.size) },
                      now: { [self] in now }, sleep: { [self] in now += $0 },
                      currentGeneration: generation)
    }
}

final class DisplaySnapshotTests: XCTestCase {
    func testFingerprintRefreshesAChangedProviderWithoutNotification() {
        let first = SnapshotScreen()
        let second = SnapshotScreen()
        second.bounds.size.width = 1512
        var provided: [NSScreen] = [first]
        let manager = DisplayManager(screenSource: { provided })
        let before = manager.refreshedFingerprint()
        provided = [second]
        XCTAssertNotEqual(manager.refreshedFingerprint(), before)
        XCTAssertEqual(manager.screens.first?.frame.width, 1512)
    }

    func testOnePointUsableFrameNoiseKeepsTheSameFingerprint() {
        let screen = SnapshotScreen()
        let manager = DisplayManager(screenSource: { [screen] })
        let before = manager.refreshedFingerprint()
        screen.usable = screen.bounds.offsetBy(dx: 0, dy: 1)
        XCTAssertEqual(manager.refreshedFingerprint(), before)
        screen.usable = screen.bounds.offsetBy(dx: 0, dy: 2)
        XCTAssertNotEqual(manager.refreshedFingerprint(), before, "noise cannot accumulate against a moving anchor")
    }

    func testASymmetricOnePointInsetChangesTheFingerprint() {
        let screen = SnapshotScreen()
        let manager = DisplayManager(screenSource: { [screen] })
        let before = manager.refreshedFingerprint()
        // each edge moves one point, so every edge delta is inside the slack,
        // but the usable area is two points narrower
        screen.usable = screen.bounds.insetBy(dx: 1, dy: 0)
        XCTAssertNotEqual(manager.refreshedFingerprint(), before)
    }

    func testUsableBoundsChangeTheFingerprintAndTheDisplayIDDoesNot() {
        let screen = SnapshotScreen()
        let manager = DisplayManager(screenSource: { [screen] })
        let before = manager.refreshedFingerprint()
        screen.usable = screen.bounds.insetBy(dx: 0, dy: 25)
        let inset = manager.refreshedFingerprint()
        XCTAssertNotEqual(inset, before)
        // the id a display comes back with after a wake is not a new desk;
        // the same name at the same frame is the same monitor
        screen.displayID = 42
        XCTAssertEqual(manager.refreshedFingerprint(), inset)
    }
}

private final class SnapshotScreen: SyntheticScreen {
    var bounds = NSRect(x: 0, y: 0, width: 1920, height: 1080)
    var usable: NSRect?
    var displayID = 41
    override var frame: NSRect { bounds }
    override var visibleFrame: NSRect { usable ?? bounds }
    override var localizedName: String { "Test display" }
    override var deviceDescription: [NSDeviceDescriptionKey: Any] {
        [NSDeviceDescriptionKey("NSScreenNumber"): NSNumber(value: displayID)]
    }
}

private final class DeskScreen: SyntheticScreen {
    let bounds: NSRect
    let name: String?
    init(x: CGFloat, y: CGFloat = 0, width: CGFloat, name: String? = nil) {
        bounds = NSRect(x: x, y: y, width: width, height: 900)
        self.name = name
        super.init()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var frame: NSRect { bounds }
    override var visibleFrame: NSRect { bounds }
    override var localizedName: String { name ?? super.localizedName }
}

final class DisplayReturnTests: XCTestCase {
    /// an external monitor that leaves for a sleep and comes back showed
    /// its lowest home workspace on return, which hid the one the user was
    /// on and parked its windows. it shows what it showed before it left
    func testAReturningScreenShowsTheWorkspaceItLastShowed() {
        let laptop = DeskScreen(x: 0, width: 1400)
        let external = DeskScreen(x: 1400, width: 1920)
        var live: [NSScreen] = [laptop, external]
        let display = DisplayManager(screenSource: { live })
        let workspaces = WorkspaceManager(displayManager: display)
        workspaces.initializeMonitors()
        _ = workspaces.switchWorkspace(4, cursorScreen: external)
        XCTAssertEqual(workspaces.workspaceForScreen(external), 4)

        live = [laptop]
        display.refresh()
        workspaces.initializeMonitors()
        XCTAssertFalse(workspaces.isWorkspaceVisible(4), "one screen: ws4 is hidden")

        live = [laptop, external]
        display.refresh()
        workspaces.initializeMonitors()

        XCTAssertEqual(workspaces.workspaceForScreen(external), 4)
        XCTAssertEqual(workspaces.workspaceForScreen(laptop), 1)
    }

    /// two displays of one model share a name. the one that leaves comes
    /// back on its own workspace, not on the other's
    func testTwoSameNamedDisplaysRememberTheirWorkspacesApart() {
        let laptop = DeskScreen(x: 0, width: 1400)
        let left = DeskScreen(x: 1400, width: 1920, name: "LG HDR 4K")
        let right = DeskScreen(x: 3320, width: 1920, name: "LG HDR 4K")
        var live: [NSScreen] = [laptop, left, right]
        let display = DisplayManager(screenSource: { live })
        let workspaces = WorkspaceManager(displayManager: display)
        workspaces.initializeMonitors()
        _ = workspaces.switchWorkspace(5, cursorScreen: left)
        _ = workspaces.switchWorkspace(6, cursorScreen: right)
        XCTAssertEqual(workspaces.workspaceForScreen(left), 5)
        XCTAssertEqual(workspaces.workspaceForScreen(right), 6)

        live = [laptop, left]
        display.refresh()
        workspaces.initializeMonitors()
        live = [laptop, left, right]
        display.refresh()
        workspaces.initializeMonitors()

        XCTAssertEqual(workspaces.workspaceForScreen(right), 6)
        XCTAssertEqual(workspaces.workspaceForScreen(left), 5)
    }

    /// a park write the app refuses asks for the repair poll a few times,
    /// not every 0.3 s for as long as the app refuses
    func testAParkWriteThatKeepsFailingAsksForTheRepairPollAFewTimes() {
        let screen = DeskScreen(x: 0, width: 1400)
        let workspaces = WorkspaceManager(displayManager: DisplayManager(screenSource: { [screen] }))
        var requests = 0
        workspaces.onParkFailed = { requests += 1 }
        // its AX element answers nothing, so every write fails
        let window = makeWindow(id: 4711)

        for _ in 0..<(WorkspaceManager.parkRepairRequests + 3) {
            workspaces.hideInCorner(window, on: screen)
        }

        XCTAssertEqual(requests, WorkspaceManager.parkRepairRequests)
    }

    /// issue #104: a workspace switch parks every window of the workspace it
    /// leaves. a window in native full screen lives on its own Space, and a
    /// write to it can take it out of full screen, so it is not parked
    func testAWindowInNativeFullScreenIsNotParked() {
        let screen = DeskScreen(x: 0, width: 1400)
        let workspaces = WorkspaceManager(displayManager: DisplayManager(screenSource: { [screen] }))
        var writes = 0
        // its AX element answers nothing, so a write that goes out fails
        // and asks for the repair poll: the count of writes sent
        workspaces.onParkFailed = { writes += 1 }
        let full = makeWindow(id: 4712), tiled = makeWindow(id: 4713)
        workspaces.isInNativeFullScreen = { $0.windowID == full.windowID }

        workspaces.hideInCorner(full, on: screen)
        XCTAssertEqual(writes, 0, "no park write goes out to a full-screen window")

        workspaces.hideInCorner(tiled, on: screen)
        XCTAssertEqual(writes, 1, "every other window is parked as before")
    }

    /// a busy app may not answer the full-screen read. a park write on that
    /// guess can take a full-screen window out of full screen, so none goes
    /// out: it is retried like a failed park, and parked once the app says no
    func testAWindowWhoseFullScreenReadFailsIsNotParkedUntilItsAppAnswers() {
        let screen = DeskScreen(x: 0, width: 1400)
        let workspaces = WorkspaceManager(displayManager: DisplayManager(screenSource: { [screen] }))
        var requests = 0
        workspaces.onParkFailed = { requests += 1 }
        let window = PositionWriteCountingWindow(id: 4717)
        var answer: Bool? = nil
        workspaces.isInNativeFullScreen = { _ in answer }

        workspaces.hideInCorner(window, on: screen)
        XCTAssertEqual(window.positionWrites, 0, "no write on a guess")
        XCTAssertEqual(requests, 1, "the repair poll asks again")

        answer = false
        workspaces.hideInCorner(window, on: screen)
        XCTAssertEqual(window.positionWrites, 1, "parked once its app says it is not in full screen")
    }

    /// a floater in native full screen is not parked, so a reveal has
    /// nothing to put back. writing its saved frame can take it out of
    /// full screen
    func testARevealWritesNoSavedFrameToAFloaterInNativeFullScreen() {
        let screen = DeskScreen(x: 0, width: 1400)
        let workspaces = WorkspaceManager(displayManager: DisplayManager(screenSource: { [screen] }))
        var written: [CGWindowID] = []
        workspaces.revealWrite = { window, _ in written.append(window.windowID) }
        let full = makeWindow(id: 4714), floater = makeWindow(id: 4715)
        workspaces.isInNativeFullScreen = { $0.windowID == full.windowID }
        let saved = CGRect(x: 100, y: 100, width: 600, height: 400)
        workspaces.setSavedFloatingFrame(saved, for: full.windowID)
        workspaces.setSavedFloatingFrame(saved, for: floater.windowID)

        workspaces.restoreFloatingFrame(full)
        workspaces.restoreFloatingFrame(floater)

        XCTAssertEqual(written, [floater.windowID], "only the ordinary floater gets its frame back")
        XCTAssertNil(workspaces.savedFloatingFrame(for: full.windowID),
                     "nothing is left to write once it leaves full screen")
    }

    /// a reveal whose full-screen read fails writes nothing and keeps the
    /// saved frame, so the reveal repair can try again; once the app says
    /// no, the frame goes back
    func testARevealWhoseFullScreenReadFailsKeepsTheFrameForTheRepair() {
        let screen = DeskScreen(x: 0, width: 1400)
        let workspaces = WorkspaceManager(displayManager: DisplayManager(screenSource: { [screen] }))
        var written: [CGWindowID] = []
        var requests = 0
        workspaces.revealWrite = { window, _ in written.append(window.windowID) }
        workspaces.onRevealDeferred = { requests += 1 }
        let floater = makeWindow(id: 4718)
        var answer: Bool? = nil
        workspaces.isInNativeFullScreen = { _ in answer }
        let saved = CGRect(x: 100, y: 100, width: 600, height: 400)
        workspaces.setSavedFloatingFrame(saved, for: floater.windowID)

        for _ in 0..<(WorkspaceManager.parkRepairRequests + 2) { workspaces.restoreFloatingFrame(floater) }
        XCTAssertTrue(written.isEmpty, "no write on a guess")
        XCTAssertEqual(workspaces.savedFloatingFrame(for: floater.windowID), saved, "kept for the repair")
        XCTAssertEqual(requests, WorkspaceManager.parkRepairRequests, "a few repair polls, not one per poll forever")

        answer = false
        workspaces.restoreFloatingFrame(floater)
        XCTAssertEqual(written, [floater.windowID])
        XCTAssertNil(workspaces.savedFloatingFrame(for: floater.windowID))
    }

    /// hidden while in full screen: the frame saved earlier is stale, and
    /// writing it on a later reveal would undo where macOS puts the window
    /// when it leaves full screen
    func testHidingAFloaterInNativeFullScreenKeepsNoSavedFrame() {
        let screen = DeskScreen(x: 0, width: 1400)
        let workspaces = WorkspaceManager(displayManager: DisplayManager(screenSource: { [screen] }))
        let full = makeWindow(id: 4716)
        workspaces.isInNativeFullScreen = { $0.windowID == full.windowID }
        workspaces.setSavedFloatingFrame(CGRect(x: 100, y: 100, width: 600, height: 400), for: full.windowID)

        workspaces.saveFloatingFrame(full)

        XCTAssertNil(workspaces.savedFloatingFrame(for: full.windowID))
    }

    /// a stacked desk, two screens on one x: the primary display keeps the
    /// first homes, as it has, whatever its y
    func testAStackedDeskKeepsThePrimaryDisplaysHomesFirst() {
        let primary = DeskScreen(x: 0, y: 900, width: 1400)
        let below = DeskScreen(x: 0, y: 0, width: 1400)
        let workspaces = WorkspaceManager(displayManager: DisplayManager(screenSource: { [primary, below] }))
        workspaces.initializeMonitors()
        XCTAssertTrue(workspaces.homeScreenForWorkspace(1) === primary)
        XCTAssertTrue(workspaces.homeScreenForWorkspace(2) === below)
        let swapped = WorkspaceManager(displayManager: DisplayManager(screenSource: { [below, primary] }))
        swapped.initializeMonitors()
        XCTAssertTrue(swapped.homeScreenForWorkspace(1) === below, "the list's first is the primary")
    }

    /// NSScreen.screens comes back in another order after some wakes, and
    /// the display id changes; neither is a new desk
    func testTheDisplayFingerprintIgnoresScreenOrderAndIDs() {
        let a = DeskScreen(x: 0, width: 1400, name: "Built-in")
        let b = DeskScreen(x: 1400, width: 1920, name: "External")
        let forward = DisplayManager(screenSource: { [a, b] }).refreshedFingerprint()
        let backward = DisplayManager(screenSource: { [b, a] }).refreshedFingerprint()
        XCTAssertEqual(forward, backward)
        // same names and frames, new display ids
        let a2 = DeskScreen(x: 0, width: 1400, name: "Built-in")
        let b2 = DeskScreen(x: 1400, width: 1920, name: "External")
        XCTAssertNotEqual(a.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                          a2.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
        XCTAssertEqual(DisplayManager(screenSource: { [a2, b2] }).refreshedFingerprint(), forward)
    }
}

/// counts the park's position writes, all of which succeed
private final class PositionWriteCountingWindow: HyprWindow {
    var positionWrites = 0
    init(id: CGWindowID) {
        super.init(element: AXUIElementCreateApplication(9878), windowID: id, ownerPID: 9878)
    }
    override func writePosition(_ point: CGPoint) -> AXError {
        positionWrites += 1
        return .success
    }
}

// B10: with every display off or unplugged there is no screen under the
// cursor, and callers get nil instead of a crash on NSScreen.main!
final class NoScreenTests: XCTestCase {
    func testScreenUnderCursorIsNilWithNoScreens() {
        let displayManager = DisplayManager(screenSource: { [] })
        XCTAssertTrue(displayManager.screens.isEmpty)
        XCTAssertNil(displayManager.screenUnderCursor())
    }

    func testScreenUnderCursorFallsBackToTheFirstScreen() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first, "test requires a display")
        // a screen list the cursor is never over still answers with its first screen
        let displayManager = DisplayManager(screenSource: { [screen] })
        XCTAssertNotNil(displayManager.screenUnderCursor())
    }
}
