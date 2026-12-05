import Cocoa
import XCTest
@testable import HyprMac

// the write gate judges a user action's whole tree with LayoutFit before any
// write. one that cannot fit is refused with nothing written, no glide and no
// unverified mark. synthetic screens, so none of this skips headless.

final class LayoutFitGateTests: XCTestCase {

    private let screen = GateTestScreen()
    private var io: FloorIO!
    private var engine: TilingEngine!
    private var glides: [[TeleportMove]] = []

    override func setUp() {
        io = FloorIO()
        let io = io!
        engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] in [screen] }),
                              frameSizingIOFactory: { _, generation in io.io(generation) })
        glides = []
        engine.onTeleportWillWrite = { [unowned self] in glides.append($0) }
    }

    private var rect: CGRect { engine.displayManager.cgRect(for: screen) }

    private func tree(_ workspace: Int = 1) -> BSPTree? {
        engine.existingTree(forWorkspace: workspace, screen: screen)
    }

    /// windows tiled on `workspace`, each standing on its tile
    @discardableResult
    private func seed(_ ids: [CGWindowID], workspace: Int = 1) -> [HyprWindow] {
        let windows = ids.map { makeWindow(id: $0) }
        for (window, frame) in engine.seedTree(windows, onWorkspace: workspace, screen: screen) {
            io.frames[window.windowID] = frame
        }
        return windows
    }

    /// an observed floor the memory knows and the fake app keeps
    private func floor(_ window: HyprWindow, _ size: CGSize) {
        window.observedMinSize = size
        window.minSizeProvenance = .observed
        engine.primeMinimumSizes([window])
        io.floors[window.windowID] = size
    }

    // MARK: - automatic callers

    /// the batch move keeps the leaf-only outlook. its callers, a layout
    /// restore and a relaunch, are automatic: a destination whose whole
    /// tree the user judge would refuse (a user pin, learned floors) still
    /// reads as fitting, as before, and the restore's own judge shapes it
    func testTheBatchMoveOutlookStaysLeafOnly() throws {
        let windows = seed([1, 2], workspace: 2)
        let root = try XCTUnwrap(tree(2)?.root)
        root.splitOverride = .horizontal
        root.splitOverrideIsAutomatic = false
        let incoming = makeWindow(id: 3)
        floor(windows[0], CGSize(width: 900, height: 700))
        floor(windows[1], CGSize(width: 600, height: 400))
        floor(incoming, CGSize(width: 750, height: 400))

        XCTAssertEqual(engine.projectedAdmissionOutlook(windows + [incoming], incoming: [3],
                                                        onWorkspace: 2, screen: screen), .fits)
        XCTAssertEqual(io.sizeWriteCount, 0)
    }

    /// 1 | 2 under the user's side-by-side pin, both too tall to stack.
    /// 3 fits beside neither and under neither, so it is the one left out.
    /// it never costs an incumbent its tile or the user's pin
    func testAnArrivalNeverFloatsOrReshapesTheIncumbents() throws {
        let windows = seed([1, 2])
        let root = try XCTUnwrap(tree()?.root)
        root.splitOverride = .horizontal
        root.splitOverrideIsAutomatic = false
        floor(windows[0], CGSize(width: 900, height: 900))
        floor(windows[1], CGSize(width: 650, height: 900))
        let arrival = makeWindow(id: 3)
        io.frames[3] = CGRect(x: 200, y: 200, width: 700, height: 500)
        floor(arrival, CGSize(width: 700, height: 400))

        let result = engine.tileWindows(windows + [arrival], onWorkspace: 1, screen: screen)

        XCTAssertTrue(result.refusedIDs.contains(3), "the arrival is the one refused")
        XCTAssertEqual(result.publishedIDs, [1, 2])
        XCTAssertEqual(tree()?.allWindows.map(\.windowID).sorted(), [1, 2])
        XCTAssertEqual(tree()?.root.splitOverride, .horizontal, "the user's pin stands")
        XCTAssertEqual(tree()?.root.splitOverrideIsAutomatic, false)
        XCTAssertTrue(io.sizesWritten(3).isEmpty, "the arrival was never written")
        XCTAssertEqual(io.frames[3], CGRect(x: 200, y: 200, width: 700, height: 500))
    }

    /// 3 fits 2's slot on its own but not the whole row: 1's floor and the
    /// user's side-by-side pin leave it no room. the gate drops 3 and keeps
    /// 1 | 2 as it was, so a boundary 1's leaf remembers for a reopen stays
    func testANewcomerOnlyDropKeepsTheIncumbentsSlotMemory() throws {
        let windows = seed([1, 2])
        let root = try XCTUnwrap(tree()?.root)
        root.splitOverride = .horizontal
        root.splitOverrideIsAutomatic = false
        let memory = try XCTUnwrap(root.left)
        memory.savedSplitRatio = 0.6
        memory.savedChildWasLeft = true
        floor(windows[0], CGSize(width: 900, height: 0))
        floor(windows[1], CGSize(width: 0, height: 400))
        let arrival = makeWindow(id: 3)
        io.frames[3] = CGRect(x: 200, y: 200, width: 700, height: 500)
        floor(arrival, CGSize(width: 750, height: 400))

        let result = engine.tileWindows(windows + [arrival], onWorkspace: 1, screen: screen)

        XCTAssertEqual(result.refusedIDs, [3])
        XCTAssertEqual(result.fitRefusedIDs, [3], "the fit check turned it away, not smart insert")
        XCTAssertTrue(io.sizesWritten(3).isEmpty, "the gate dropped it, not the readback")
        let leaf = try XCTUnwrap(tree()?.root.left)
        XCTAssertEqual(leaf.window?.windowID, 1)
        XCTAssertEqual(leaf.savedSplitRatio, 0.6, "the reopen memory survives")
        XCTAssertEqual(leaf.savedChildWasLeft, true)
    }

    /// side by side holds both floors at the default gap, not at a wider
    /// one. the gap change's pass judges the incumbents again and stacks
    /// them before writing anything side by side
    func testAGapChangeRejudgesTheIncumbents() throws {
        let windows = seed([1, 2])
        floor(windows[0], CGSize(width: 780, height: 0))
        floor(windows[1], CGSize(width: 780, height: 0))

        engine.gapSize = 40
        let result = engine.tileWindows(windows, onWorkspace: 1, screen: screen)

        XCTAssertNil(result.failure)
        try assertStackedAtFullWidth()
    }

    /// the same key on a narrower screen: the incumbents no longer fit side
    /// by side, and the pass stacks them first
    func testASmallerRectOnTheSameKeyRejudgesTheIncumbents() throws {
        let windows = seed([1, 2])
        floor(windows[0], CGSize(width: 780, height: 0))
        floor(windows[1], CGSize(width: 780, height: 0))

        screen.width = 1500
        let result = engine.tileWindows(windows, onWorkspace: 1, screen: screen)

        XCTAssertNil(result.failure)
        try assertStackedAtFullWidth()
    }

    /// floors learned since 1 | 2 was laid out rule out side by side, and
    /// neither stands on its tile. a move's pass is judged like any other
    /// now: 1 and 2 go out stacked, never side by side, and 3, which smart
    /// insert finds no leaf for, is left out as before. flipped on purpose
    /// in P3b; the move's pre-shape scope wrote 1 and 2 side by side under
    /// their floors
    func testAMovePassIsJudgedBeforeItWrites() throws {
        let windows = seed([1, 2])
        floor(windows[0], CGSize(width: 800, height: 0))
        floor(windows[1], CGSize(width: 800, height: 0))
        io.frames[1] = CGRect(x: 100, y: 100, width: 820, height: 500)
        io.frames[2] = CGRect(x: 300, y: 300, width: 820, height: 500)
        let mover = makeWindow(id: 3)
        io.frames[3] = CGRect(x: 200, y: 200, width: 600, height: 500)

        let result = engine.tileWindows(windows + [mover], onWorkspace: 1, screen: screen)

        XCTAssertFalse(engine.isKeepingPreShape)
        XCTAssertEqual(result.refusedIDs, [3], "smart insert left the mover out, as before")
        XCTAssertNil(result.failure)
        try assertStackedAtFullWidth()
    }

    /// a retest never re-asks: under its bypass the judge sees no floors
    /// and would only write the refused candidate again. 3 under 2 gets the
    /// candidate and the adjusted layout, then the rollback, as before the
    /// gate. the refusal is the adjusted pass's own: 3 kept its 450 floor
    /// in a 376 slot and hangs off the bottom
    func testARetestNeverWritesARefusedLayoutAgain() throws {
        let windows = seed([1, 2])
        let arrival = makeWindow(id: 3)
        io.frames[3] = CGRect(x: 200, y: 200, width: 600, height: 500)
        io.floors[2] = CGSize(width: 0, height: 600)
        io.floors[3] = CGSize(width: 0, height: 450)

        let result = engine.revalidateAdmission(windows + [arrival], incoming: [3], onWorkspace: 1, screen: screen)

        XCTAssertFalse(result.published)
        // each pass writes the size twice, around the position
        XCTAssertEqual(io.sizesWritten(3), [
            CGSize(width: 788, height: 488), CGSize(width: 788, height: 488),   // candidate
            CGSize(width: 788, height: 376), CGSize(width: 788, height: 376),   // adjusted
            CGSize(width: 600, height: 500), CGSize(width: 600, height: 500)    // rollback
        ])
        XCTAssertEqual(result.failure, .outsideUsableFrame(3))
    }

    // MARK: - the press's retest

    /// the press sets 3's learned floor aside for its one retest. 3 keeps
    /// it for real, the adjusted pass cannot hold it, and the rollback puts
    /// every window back where it stood. nothing is left overlapping
    func testAPressRetestTheScreenRefusesRollsBackWithNoOverlap() throws {
        let windows = seed([1, 2])
        let arrival = makeWindow(id: 3)
        io.frames[3] = CGRect(x: 50, y: 200, width: 1500, height: 500)
        floor(arrival, CGSize(width: 1500, height: 0))
        let before = io.frames

        let result = engine.revalidateAdmission(windows + [arrival], incoming: [3], onWorkspace: 1, screen: screen)

        XCTAssertFalse(result.publishedIDs.contains(3))
        XCTAssertNotNil(result.failure)
        XCTAssertFalse(io.sizesWritten(3).isEmpty, "the press got its one visible retest")
        XCTAssertEqual(io.frames, before, "every window went back")
        XCTAssertEqual(tree()?.allWindows.map(\.windowID).sorted(), [1, 2])
        assertNoTileOverlap()
    }

    /// a reveal carries a parked mover onto 1 and 2, parked too. every
    /// learned floor is set aside, since the reveal writes the tenants
    /// anyway. the apps keep their floors for real, no adjusted layout
    /// holds them, and the parked originals refuse the rollback. the follow-up asks again with what the
    /// refusal taught, so the screen ends with no tile over another
    func testARevealRetestWhoseRollbackIsRefusedEndsWithNoOverlap() throws {
        let windows = seed([1, 2])
        floor(windows[0], CGSize(width: 900, height: 200))
        floor(windows[1], CGSize(width: 900, height: 200))
        io.frames[1] = CGRect(x: 1595, y: 995, width: 900, height: 400)
        io.frames[2] = CGRect(x: 1596, y: 996, width: 900, height: 400)
        let arrival = makeWindow(id: 3)
        io.frames[3] = CGRect(x: 1597, y: 997, width: 600, height: 900)
        floor(arrival, CGSize(width: 0, height: 900))

        let result = engine.revalidateAdmission(windows + [arrival], incoming: [3], onWorkspace: 1, screen: screen)

        let inner = rect.insetBy(dx: engine.outerPadding, dy: engine.outerPadding)
        for id in try XCTUnwrap(tree()).allWindows.map(\.windowID) {
            let frame = try XCTUnwrap(io.frames[id])
            XCTAssertTrue(inner.insetBy(dx: -1, dy: -1).contains(frame), "\(id) is on the screen: \(frame)")
        }
        XCTAssertFalse(engine.unverifiedLayouts.contains { $0.workspace == 1 },
                       "never a degraded overlap: \(String(describing: result.failure))")
        assertNoTileOverlap()
    }

    /// 1 / 2 stacked on a hidden workspace, each really 1000x448, so they
    /// cannot sit side by side. 3 is moved there while it is hidden, with an
    /// app hint of 1000x0 and really 1000x448. the reveal retests it, the
    /// parked follow-up drops 3 and is accepted. the recovery floats 3 with
    /// a cause that names it, never `first=none` (reviewer probe)
    func testARevealThatRefusesTheMoverFloatsItWithACause() throws {
        screen.width = 1920
        screen.height = 970
        let windows = [makeWindow(id: 1), makeWindow(id: 2)]
        for window in windows {
            io.frames[window.windowID] = CGRect(x: 8, y: 8, width: 1904, height: 473)
            floor(window, CGSize(width: 1000, height: 448))
        }
        engine.tileWindows(windows, onWorkspace: 1, screen: screen)
        // hidden: parked in the corner
        let corner = CGPoint(x: rect.maxX - 1, y: rect.maxY - 1)
        io.frames[1]?.origin = corner
        io.frames[2]?.origin = corner
        let mover = makeWindow(id: 3)
        io.frames[3] = CGRect(origin: corner, size: CGSize(width: 1904, height: 954))
        io.floors[3] = CGSize(width: 1000, height: 448)
        mover.observedMinSize = CGSize(width: 1000, height: 0)
        mover.minSizeProvenance = .appHint
        engine.primeMinimumSizes([mover])
        let rig = wiredRecovery(windows + [mover])

        let result = engine.revalidateAdmission(windows + [mover], incoming: [3], onWorkspace: 1, screen: screen)
        rig.recovery.note(result)
        for _ in 0..<4 { rig.fire() }

        XCTAssertEqual(rig.floated, [3])
        let reason = try XCTUnwrap(rig.reasons.first)
        XCTAssertFalse(reason.contains("first=none"), "a float with no cause: \(reason)")
        XCTAssertTrue(reason.contains("first=noFittingSlot(3)"), "the cause names the mover: \(reason)")
        XCTAssertEqual(tree()?.allWindows.map(\.windowID).sorted(), [1, 2])
        assertNoTileOverlap()
    }

    /// 3's floor is 7 pt over the slot it gets, outside the fit's 5 pt
    /// slack and inside next's 10 pt lowering delta. the retest is
    /// accepted, and the floor stays, as in next: the next press retests
    /// again, and no stale-floor line claims it came down
    func testAnAcceptedRetestKeepsAFloorInsideTheLoweringDelta() throws {
        let windows = seed([1, 2])
        let arrival = makeWindow(id: 3)
        io.frames[3] = CGRect(x: 200, y: 200, width: 600, height: 500)
        arrival.observedMinSize = CGSize(width: 795, height: 0)
        arrival.minSizeProvenance = .observed
        engine.primeMinimumSizes([arrival])
        guard case .revalidatable = engine.admissionOutlook(arrival, onWorkspace: 1, screen: screen) else {
            return XCTFail("precondition: only 3's learned floor is in the way")
        }

        var result: TilingEngine.AdmissionResult?
        let lines = loggedLines {
            result = engine.revalidateAdmission(windows + [arrival], incoming: [3], onWorkspace: 1, screen: screen)
        }

        XCTAssertNil(try XCTUnwrap(result).failure)
        XCTAssertTrue(try XCTUnwrap(result).publishedIDs.contains(3))
        XCTAssertLessThanOrEqual(io.frames[3]?.width ?? 0, 789, "3 took the slot")
        XCTAssertEqual(engine.knownMinimumSizes[3]?.size.width, 795, "7 pt under: the floor stays")
        XCTAssertFalse(lines.contains { $0.contains("learned floor was stale") }, "\(lines)")
        guard case .revalidatable = engine.admissionOutlook(arrival, onWorkspace: 1, screen: screen) else {
            return XCTFail("the next press retests, as next")
        }
    }

    // MARK: - the policy is the attempt's

    /// toggle, nothing parked, floors nobody knows yet. the user policy
    /// gets no re-ask: the stacked write is refused, the rollback runs, and
    /// the press shakes with the pin back
    func testAUserPassGetsNoReaskAndRollsBack() throws {
        let windows = seed([1, 2])
        let tiles = io.frames
        io.floors[1] = CGSize(width: 0, height: 600)
        io.floors[2] = CGSize(width: 0, height: 600)
        let pins = try userPins()

        let outcome = engine.toggleSplit(windows[0], onWorkspace: 1, screen: screen)

        try assertRefusedAndShakes(outcome, focused: 1)
        XCTAssertEqual(try userPins(), pins)
        XCTAssertTrue(io.sizesWritten(1).allSatisfy { $0.height < 600 || $0 == tiles[1]?.size },
                      "only the stacked candidate and the rollback: \(io.sizesWritten(1))")
        XCTAssertEqual(io.frames, tiles)
    }

    /// the control: an automatic pass keeps the automatic policy through
    /// its parked follow-up. 1 / 2 stacked on an automatic pin, 2 parked,
    /// and a reveal brings 3 in. every app keeps 600 high and the floors
    /// are set aside, so no stacked layout holds and the bypass leaves the
    /// re-ask nothing new. the parked follow-up asks again with the floors
    /// back, drops the automatic pin and is accepted
    func testAnAutomaticParkedFollowUpStillAsksAgainAndIsAccepted() throws {
        let windows = seed([1, 2])
        let root = try XCTUnwrap(tree()?.root)
        root.splitOverride = .vertical
        root.splitOverrideIsAutomatic = true
        io.frames[2] = CGRect(x: 1595, y: 995, width: 788, height: 984)
        let arrival = makeWindow(id: 3)
        io.frames[3] = CGRect(x: 1597, y: 997, width: 500, height: 500)
        for id in [CGWindowID(1), 2] { io.floors[id] = CGSize(width: 0, height: 600) }
        floor(arrival, CGSize(width: 0, height: 600))

        let result = engine.revalidateAdmission(windows + [arrival], incoming: [3], onWorkspace: 1, screen: screen)

        XCTAssertNil(result.failure, "the automatic follow-up was accepted")
        XCTAssertTrue(result.publishedIDs.contains(3))
        XCTAssertFalse(engine.unverifiedLayouts.contains { $0.workspace == 1 })
        XCTAssertNotEqual(tree()?.root.splitOverride, .vertical, "the automatic pin gave way")
        assertNoTileOverlap()
    }

    /// the toggle's first write to 2 times out the way a busy app does. the
    /// rollback verifies, and the timeout retry writes the toggle's own
    /// first layouts again: the user's tree, never another shape
    func testTheTimeoutRetryWritesTheUsersOwnTree() throws {
        let windows = seed([1, 2])
        io.slowFailures[2] = 1

        var outcome: TilingEngine.LayoutApplicationOutcome?
        let lines = loggedLines { outcome = engine.toggleSplit(windows[0], onWorkspace: 1, screen: screen) }

        XCTAssertTrue(lines.contains { $0.contains("verified layout AX timeout recovery:") },
                      "reached the timeout retry: \(lines)")
        XCTAssertFalse(lines.contains { $0.contains("layout attempt:") && $0.contains("preShape=false") },
                       "every pass of the toggle is next's own: \(lines)")
        guard case .accepted = try XCTUnwrap(outcome) else { return XCTFail("the retry lands: \(String(describing: outcome))") }
        XCTAssertEqual(try userPins(), ["=vertical"], "the toggle's pin, as pressed")
        XCTAssertEqual(io.frames[1]?.width ?? 0, rect.width - 2 * engine.outerPadding, accuracy: 1, "stacked")
    }

    /// a swap across screens: the left side takes 3, then the right side
    /// refuses 1 (1 keeps 1000 wide and 4 keeps 700, no ratio holds both).
    /// both trees go back, and the undo that lays them out keeps the user
    /// policy: the user's pins hold and the swap shakes
    func testTheUndoOfASwapAcrossScreensKeepsTheUserPolicy() throws {
        let side = SideGateScreen()
        let left = screen
        engine = TilingEngine(displayManager: DisplayManager(screenSource: { [left, side] in [left, side] as [NSScreen] }),
                              frameSizingIOFactory: { [io] _, generation in io!.io(generation) })
        let a = seed([1, 2])
        let windowsB = [makeWindow(id: 3), makeWindow(id: 4)]
        for (window, frame) in engine.seedTree(windowsB, onWorkspace: 2, screen: side) {
            io.frames[window.windowID] = frame
        }
        for key in [(1, left), (2, side as NSScreen)] {
            let root = try XCTUnwrap(engine.existingTree(forWorkspace: key.0, screen: key.1)?.root)
            root.splitOverride = .horizontal
            root.splitOverrideIsAutomatic = false
        }
        let tiles = io.frames
        io.floors[1] = CGSize(width: 1000, height: 0)
        io.floors[4] = CGSize(width: 700, height: 0)

        var outcome: TilingEngine.LayoutApplicationOutcome?
        let lines = loggedLines {
            outcome = engine.swapWindowsOutcome(a[0], onWorkspace: 1, screen: left,
                                                with: windowsB[0], onWorkspace: 2, screen: side)
        }

        XCTAssertTrue(lines.contains { $0.contains("source=swapUndo preShape=true") }, "reached the undo: \(lines)")
        XCTAssertFalse(lines.contains { $0.contains("layout attempt:") && $0.contains("preShape=false") },
                       "every pass of the swap is next's own: \(lines)")
        try assertRefusedAndShakes(try XCTUnwrap(outcome), focused: 1)
        XCTAssertEqual(engine.existingTree(forWorkspace: 1, screen: left)?.allWindows.map(\.windowID), [1, 2])
        XCTAssertEqual(engine.existingTree(forWorkspace: 2, screen: side)?.allWindows.map(\.windowID), [3, 4])
        for key in [(1, left), (2, side as NSScreen)] {
            let root = try XCTUnwrap(engine.existingTree(forWorkspace: key.0, screen: key.1)?.root)
            XCTAssertEqual(root.splitOverride, .horizontal)
            XCTAssertFalse(root.splitOverrideIsAutomatic, "ws\(key.0) keeps the user's pin")
        }
        // 1 keeps 1000 wide for real, so the undo's adjusted pass moves
        // the ratio under the user's pin to hold it
        XCTAssertEqual(io.frames[3], tiles[3], "3 is back on its tile")
        for (workspace, ids) in [(1, [CGWindowID(1), 2]), (2, [3, 4])] {
            let a = try XCTUnwrap(io.frames[ids[0]]), b = try XCTUnwrap(io.frames[ids[1]])
            XCTAssertTrue(a.insetBy(dx: 1, dy: 1).intersection(b.insetBy(dx: 1, dy: 1)).isEmpty,
                          "ws\(workspace): \(a) overlaps \(b)")
        }
    }

    /// an admission recovery wired to this engine: drops reach it as the
    /// engine routes them, and `fire` runs its turn
    private func wiredRecovery(_ windows: [HyprWindow]) -> RecoveryRig {
        let rig = RecoveryRig()
        let live = Dictionary(uniqueKeysWithValues: windows.map { ($0.windowID, $0) })
        let recovery = rig.recovery
        recovery.schedule = { [rig] _, body in rig.scheduled.append(body) }
        recovery.liveWindow = { live[$0] }
        recovery.workspaceFor = { live[$0] != nil ? 1 : nil }
        recovery.homeScreenForWorkspace = { [screen] _ in screen }
        recovery.isWorkspaceVisible = { _ in true }
        recovery.isReadable = { _ in true }
        recovery.isTiled = { [unowned self] id in tree()?.allWindows.contains { $0.windowID == id } == true }
        recovery.floatInPlace = { [rig] window, reason in
            rig.floated.append(window.windowID)
            rig.reasons.append(reason)
        }
        let engine = engine!
        engine.fitDropsQueued = { [unowned engine] in recovery.noteDropped(engine.takeFitDrops()) }
        engine.pendingRecoverySource = { recovery.pendingWindowIDs }
        return rig
    }

    /// every user pin in the tree, in walk order
    private func userPins() throws -> [String] {
        var pins: [String] = []
        func walk(_ node: BSPNode?, _ path: String) {
            guard let node, node.window == nil else { return }
            if let pin = node.splitOverride, !node.splitOverrideIsAutomatic { pins.append("\(path)=\(pin)") }
            walk(node.left, path + "L")
            walk(node.right, path + "R")
        }
        walk(try XCTUnwrap(tree()?.root), "")
        return pins
    }

    /// a refusal the key shakes for: never accepted
    private func assertRefusedAndShakes(_ outcome: TilingEngine.LayoutApplicationOutcome, focused: CGWindowID,
                                        file: StaticString = #filePath, line: UInt = #line) throws {
        if case .accepted = outcome {
            return XCTFail("a user action that cannot fit was accepted: \(outcome)", file: file, line: line)
        }
        XCTAssertNotNil(ActionDispatcher.refusalTarget(outcome, focused), "the press shakes: \(outcome)",
                        file: file, line: line)
    }

    private func assertNoTileOverlap(file: StaticString = #filePath, line: UInt = #line) {
        let ids = tree()?.allWindows.map(\.windowID) ?? []
        for (i, a) in ids.enumerated() {
            for b in ids.dropFirst(i + 1) {
                guard let fa = io.frames[a], let fb = io.frames[b] else { continue }
                let overlap = fa.insetBy(dx: 1, dy: 1).intersection(fb.insetBy(dx: 1, dy: 1))
                XCTAssertTrue(overlap.isNull || overlap.isEmpty, "\(a) \(fa) overlaps \(b) \(fb)",
                              file: file, line: line)
            }
        }
    }

    private func assertStackedAtFullWidth(file: StaticString = #filePath, line: UInt = #line) throws {
        let root = try XCTUnwrap(tree()?.root, file: file, line: line)
        XCTAssertEqual(root.splitOverride, .vertical, file: file, line: line)
        XCTAssertTrue(root.splitOverrideIsAutomatic, file: file, line: line)
        let inner = rect.insetBy(dx: engine.outerPadding, dy: engine.outerPadding)
        for id in [CGWindowID(1), 2] {
            XCTAssertEqual(io.frames[id]?.width ?? 0, inner.width, accuracy: 1, "\(id)", file: file, line: line)
            XCTAssertTrue(io.sizesWritten(id).allSatisfy { $0.width >= 780 },
                          "\(id) was never written side by side", file: file, line: line)
        }
    }
}

private final class GateTestScreen: SyntheticScreen {
    /// a test may narrow it, as a resolution change does under the same key
    var width: CGFloat = 1600
    var height: CGFloat = 1000
    override var frame: NSRect { NSRect(x: 0, y: 0, width: width, height: height) }
    override var visibleFrame: NSRect { frame }
}

/// Windows land where they are sent, except that a size below a window's
/// floor reads back at the floor, as a real app keeps it.
private final class RecoveryRig {
    let recovery = AdmissionRecovery()
    var scheduled: [() -> Void] = []
    var floated: [CGWindowID] = []
    var reasons: [String] = []
    func fire() {
        let due = scheduled
        scheduled = []
        due.forEach { $0() }
    }
}

/// a second screen beside the first, for a swap across screens
private final class SideGateScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 1600, y: 0, width: 1600, height: 1000) }
    override var visibleFrame: NSRect { frame }
}

private final class FloorIO {
    var frames: [CGWindowID: CGRect] = [:]
    var floors: [CGWindowID: CGSize] = [:]
    /// the largest size a window takes, as an app with a maximum keeps it
    var caps: [CGWindowID: CGSize] = [:]
    /// size writes that answer -25204 after the call's whole timeout, as a
    /// busy app does, before the window takes writes again
    var slowFailures: [CGWindowID: Int] = [:]
    private var sizes: [(CGWindowID, CGSize)] = []
    private(set) var positionWriteCount = 0
    private var now: TimeInterval = 0

    var sizeWriteCount: Int { sizes.count }
    func sizesWritten(_ id: CGWindowID) -> [CGSize] { sizes.filter { $0.0 == id }.map(\.1) }

    func io(_ generation: @escaping () -> UInt64) -> FrameSizingIO {
        FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { [self] id, size, timeout in
                sizes.append((id, size))
                if let left = slowFailures[id], left > 0 {
                    slowFailures[id] = left - 1
                    now += timeout
                    return .cannotComplete
                }
                let floor = floors[id] ?? .zero
                let cap = caps[id] ?? CGSize(width: CGFloat.greatestFiniteMagnitude,
                                             height: CGFloat.greatestFiniteMagnitude)
                frames[id]?.size = CGSize(width: min(max(size.width, floor.width), cap.width),
                                          height: min(max(size.height, floor.height), cap.height))
                return .success
            },
            writePosition: { [self] id, position, _ in
                positionWriteCount += 1
                frames[id]?.origin = position
                return .success
            },
            readPosition: { [self] id, _ in (.success, frames[id]?.origin) },
            readSize: { [self] id, _ in (.success, frames[id]?.size) },
            now: { [self] in now }, sleep: { [self] in now += $0 },
            currentGeneration: generation)
    }
}
