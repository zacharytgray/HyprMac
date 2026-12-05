import XCTest
@testable import HyprMac

final class TilingEngineMembershipTransactionTests: XCTestCase {
    func testReturnedIncumbentIsNotRecoveredAsANewAdmission() throws {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let incumbent = makeWindow(id: 801)
        let newcomer = makeWindow(id: 802)
        let rect = engine.displayManager.cgRect(for: screen)
        for w in [incumbent, newcomer] {
            trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100)
        }
        XCTAssertTrue(engine.tileWindows([incumbent], onWorkspace: 1, screen: screen).published)
        engine.removeWindowID(incumbent.windowID)
        trace.forgetWrites()
        trace.rejectNextRead = true

        let result = engine.tileWindows([incumbent, newcomer], onWorkspace: 1, screen: screen)

        XCTAssertFalse(result.published)
        XCTAssertEqual(result.strandedIDs, [newcomer.windowID])
        XCTAssertTrue(engine.unverifiedLayouts.contains { $0.windowIDs.contains(incumbent.windowID) })
    }

    /// a member whose app did not answer the discovery walk is absent from
    /// the pass's list but held by the caller: its leaf stays, so every
    /// other slot stays, and no frame goes out to it
    func testAHeldMemberKeepsItsLeafAndIsNotWritten() {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let windows = [makeWindow(id: 951), makeWindow(id: 952), makeWindow(id: 953)]
        let rect = engine.displayManager.cgRect(for: screen)
        for w in windows { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows(windows, onWorkspace: 1, screen: screen).published)
        let shape = engine.existingTree(forWorkspace: 1, screen: screen)?.structuralFingerprint()
        let slots = engine.intendedTileRects()
        // the two that answered stand off their slots, so the pass writes
        // them instead of taking the layout as it stands
        for id in [CGWindowID(951), 952] { trace.frames[id] = rect.insetBy(dx: 100, dy: 100) }
        trace.written = []

        engine.heldWindowIDsSource = { [953] }
        let result = engine.tileWindows(Array(windows.prefix(2)), onWorkspace: 1, screen: screen)

        XCTAssertTrue(result.published)
        XCTAssertEqual(engine.existingTree(forWorkspace: 1, screen: screen)?.structuralFingerprint(), shape)
        XCTAssertEqual(trace.written, [951, 952], "nothing goes out to the app that did not answer")
        XCTAssertEqual(engine.intendedTileRects(), slots, "every slot is where it was")
        // the poll that reads 953 again asks for the retile, once
        XCTAssertEqual(engine.releaseHeldWindows(readable: [951, 952]), [])
        XCTAssertEqual(engine.releaseHeldWindows(readable: [951, 952, 953]), [953])
        XCTAssertEqual(engine.releaseHeldWindows(readable: [951, 952, 953]), [])
    }

    /// floors learned since the last pass rule out 951 beside the pair, so
    /// the gate stacks the root. 953 did not answer: it keeps its leaf
    /// through the reshape and nothing goes out to it
    func testAHeldMemberKeepsItsLeafThroughAReshape() throws {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let windows = [makeWindow(id: 951), makeWindow(id: 952), makeWindow(id: 953)]
        let rect = engine.displayManager.cgRect(for: screen)
        for w in windows { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows(windows, onWorkspace: 1, screen: screen).published)
        XCTAssertNotEqual(engine.existingTree(forWorkspace: 1, screen: screen)?.root.splitOverride, .vertical,
                          "precondition: side by side")
        for w in windows.prefix(2) {
            w.observedMinSize = CGSize(width: 1000, height: 0)
            w.minSizeProvenance = .observed
            trace.minSize[w.windowID] = CGSize(width: 1000, height: 0)
        }
        engine.primeMinimumSizes(Array(windows.prefix(2)))
        // off their slots, so the pass writes instead of taking the layout
        // as it stands
        for id in [CGWindowID(951), 952] { trace.frames[id] = rect.insetBy(dx: 100, dy: 100) }
        trace.written = []
        trace.requested = [:]

        engine.heldWindowIDsSource = { [953] }
        let result = engine.tileWindows(Array(windows.prefix(2)), onWorkspace: 1, screen: screen)

        XCTAssertTrue(result.published)
        let tree = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen))
        XCTAssertEqual(Set(tree.allWindows.map(\.windowID)), [951, 952, 953], "953 keeps its leaf")
        XCTAssertEqual(tree.root.splitOverride, .vertical, "the root stacked")
        XCTAssertTrue(tree.root.splitOverrideIsAutomatic)
        XCTAssertEqual(trace.written, [951, 952], "nothing goes out to the app that did not answer")
        for id in [CGWindowID(951), 952] {
            XCTAssertGreaterThanOrEqual(trace.requested[id]?.width ?? 0, 1000, "\(id) asked for no less than its floor")
        }
    }

    /// three newcomers into an empty key, none of whose floors is known.
    /// side by side refuses and teaches them, and the re-ask stacks the
    /// whole tree: the same recovery the old empty-key gate gave
    func testAdmissionIntoAnEmptyKeyStillRecoversItsTopology() throws {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let windows = [makeWindow(id: 961), makeWindow(id: 962), makeWindow(id: 963)]
        let rect = engine.displayManager.cgRect(for: screen)
        let floor = (rect.width * 0.6).rounded()
        for w in windows {
            trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100)
            trace.minSize[w.windowID] = CGSize(width: floor, height: 0)
        }

        let result = engine.tileWindows(windows, onWorkspace: 1, screen: screen)

        XCTAssertTrue(result.published, "\(String(describing: result.failure))")
        let tree = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen))
        XCTAssertEqual(Set(tree.allWindows.map(\.windowID)), [961, 962, 963])
        let frames = windows.compactMap { trace.frames[$0.windowID] }.sorted { $0.minY < $1.minY }
        XCTAssertEqual(frames.count, 3)
        for frame in frames { XCTAssertGreaterThanOrEqual(frame.width, floor) }
        for (upper, lower) in zip(frames, frames.dropFirst()) {
            XCTAssertLessThanOrEqual(upper.maxY, lower.minY, "stacked, not overlapping")
        }
    }

    /// a switch asks which members of the workspace it showed are held,
    /// to retry their apps. another workspace's holds are not its
    func testHeldMembersAreReportedPerWorkspaceUntilReleased() {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let one = [makeWindow(id: 971), makeWindow(id: 972)]
        let two = [makeWindow(id: 973), makeWindow(id: 974)]
        let rect = engine.displayManager.cgRect(for: screen)
        for w in one + two { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows(one, onWorkspace: 1, screen: screen).published)
        XCTAssertTrue(engine.tileWindows(two, onWorkspace: 2, screen: screen).published)
        XCTAssertTrue(engine.heldMembers(onWorkspace: 1).isEmpty)

        engine.heldWindowIDsSource = { [972, 974] }
        engine.tileWindows([one[0]], onWorkspace: 1, screen: screen)
        engine.tileWindows([two[0]], onWorkspace: 2, screen: screen)

        XCTAssertEqual(engine.heldMembers(onWorkspace: 1), [972])
        XCTAssertEqual(engine.heldMembers(onWorkspace: 2), [974])
        XCTAssertTrue(engine.heldMembers(onWorkspace: 3).isEmpty)

        // a pass whose list carries it writes it; the caller releases the record
        engine.heldWindowIDsSource = { [] }
        trace.written = []
        engine.tileWindows(one, onWorkspace: 1, screen: screen)
        XCTAssertEqual(engine.releaseHeldWindows(readable: [971, 972]), [972])
        XCTAssertTrue(engine.heldMembers(onWorkspace: 1).isEmpty)
        XCTAssertEqual(engine.heldMembers(onWorkspace: 2), [974])
    }

    /// a send to the scratchpad takes a window out and retiles the rest.
    /// that pass is given no list, so it asks the source too: a hung app's
    /// window keeps its leaf and is not read, and the retile is accepted.
    /// it used to fail on the read and leave the key unverified
    func testARemovalRetilesAroundAHeldMember() {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let windows = [makeWindow(id: 961), makeWindow(id: 962), makeWindow(id: 963)]
        let rect = engine.displayManager.cgRect(for: screen)
        for w in windows { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows(windows, onWorkspace: 1, screen: screen).published)
        trace.written = []

        // 963's app stops answering
        trace.frames[963] = nil
        engine.heldWindowIDsSource = { [963] }
        engine.removeWindow(windows[0], fromWorkspace: 1)

        XCTAssertEqual(engine.existingTree(forWorkspace: 1, screen: screen)?.allWindows.map(\.windowID).sorted(),
                       [962, 963])
        XCTAssertTrue(engine.unverifiedLayouts.isEmpty, "the retile is accepted around the held member")
        XCTAssertTrue(trace.written.contains(962), "the survivor takes the freed room")
        XCTAssertFalse(trace.written.contains(963))
        XCTAssertEqual(engine.releaseHeldWindows(readable: [962, 963]), [963])
    }

    /// a window off on another space still reads, so a pass without the
    /// hold wrote to it there. a swap, a split toggle and a resize on its
    /// workspace keep its leaf and write it nothing
    func testRearrangingATreeWritesNothingToAHeldMember() {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let a = makeWindow(id: 966), b = makeWindow(id: 967), held = makeWindow(id: 968)
        let rect = engine.displayManager.cgRect(for: screen)
        for w in [a, b, held] { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows([a, b, held], onWorkspace: 1, screen: screen).published)
        trace.written = []

        engine.heldWindowIDsSource = { [held.windowID] }
        XCTAssertTrue(engine.swapWindows(a, b, onWorkspace: 1, screen: screen))
        engine.toggleSplit(a, onWorkspace: 1, screen: screen)
        engine.resizeInDirection(a, direction: .left, onWorkspace: 1, screen: screen)

        XCTAssertEqual(Set(engine.existingTree(forWorkspace: 1, screen: screen)?.allWindows.map(\.windowID) ?? []),
                       [966, 967, 968])
        XCTAssertTrue(engine.unverifiedLayouts.isEmpty)
        XCTAssertTrue(trace.written.contains(a.windowID))
        XCTAssertFalse(trace.written.contains(held.windowID), "nothing goes out to a window on another space")
    }

    /// issue #104: a tile in native full screen stands at the display's
    /// frame, and a size write ends full screen. the walk lists it, so it is
    /// no hold, but every pass keeps its leaf and writes it nothing, and the
    /// poll that reads it asks for no retile
    func testAMemberInNativeFullScreenKeepsItsLeafAndIsNotWritten() {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let a = makeWindow(id: 981), b = makeWindow(id: 982), full = makeWindow(id: 983)
        let rect = engine.displayManager.cgRect(for: screen)
        for w in [a, b, full] { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows([a, b, full], onWorkspace: 1, screen: screen).published)
        trace.written = []

        // the green button: the window takes the whole display
        trace.frames[full.windowID] = rect
        engine.isInNativeFullScreen = { $0.windowID == full.windowID }
        for id in [a.windowID, b.windowID] { trace.frames[id] = rect.insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows([a, b, full], onWorkspace: 1, screen: screen).published)
        XCTAssertTrue(engine.swapWindows(a, b, onWorkspace: 1, screen: screen))
        engine.toggleSplit(a, onWorkspace: 1, screen: screen)

        XCTAssertEqual(Set(engine.existingTree(forWorkspace: 1, screen: screen)?.allWindows.map(\.windowID) ?? []),
                       [981, 982, 983])
        XCTAssertTrue(engine.unverifiedLayouts.isEmpty, "the passes are accepted around it")
        XCTAssertTrue(trace.written.contains(a.windowID))
        XCTAssertFalse(trace.written.contains(full.windowID), "no write ends full screen")
        XCTAssertEqual(trace.frames[full.windowID], rect)
        XCTAssertNotNil(engine.intendedTileRects()[full.windowID], "it keeps a slot to come back to")
        XCTAssertEqual(engine.releaseHeldWindows(readable: [981, 982, 983]), [],
                       "a full-screen tile is not a hold the next poll releases into a retile")

        // out of full screen, the next pass writes it like any member
        engine.isInNativeFullScreen = { _ in false }
        XCTAssertTrue(engine.tileWindows([a, b, full], onWorkspace: 1, screen: screen).published)
        XCTAssertTrue(trace.written.contains(full.windowID))
    }

    /// a member whose app could not say whether it is in full screen gets no
    /// write on the guess: the pass keeps its leaf, as for full screen, and
    /// the next pass writes it once the app answers. the tutorial's desk
    /// restore ends in such a pass over every tile
    func testAMemberWhoseFullScreenReadFailsIsNotWrittenUntilItsAppAnswers() {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let a = makeWindow(id: 984), busy = makeWindow(id: 985)
        let rect = engine.displayManager.cgRect(for: screen)
        for w in [a, busy] { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows([a, busy], onWorkspace: 1, screen: screen).published)

        trace.written = []
        trace.frames[busy.windowID] = rect
        for w in [a] { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        engine.isInNativeFullScreen = { $0.windowID == busy.windowID ? nil : false }
        XCTAssertTrue(engine.tileWindows([a, busy], onWorkspace: 1, screen: screen).published)
        XCTAssertTrue(trace.written.contains(a.windowID))
        XCTAssertFalse(trace.written.contains(busy.windowID), "no write on a guess")
        XCTAssertEqual(trace.frames[busy.windowID], rect)

        engine.isInNativeFullScreen = { _ in false }
        XCTAssertTrue(engine.tileWindows([a, busy], onWorkspace: 1, screen: screen).published)
        XCTAssertTrue(trace.written.contains(busy.windowID), "written once its app says no")
    }

    /// a window that rounds a cell wider than its slot passes its own match
    /// and eats the gap. the pass gets the adjusted layout with room for the
    /// rounding instead of rolling back, and learns no floor from it
    func testARoundingOvershootGetsTheAdjustedPassWithoutTeachingAFloor() {
        let screen = MembershipHomeScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let a = makeWindow(id: 1001), b = makeWindow(id: 1002)
        let rect = engine.displayManager.cgRect(for: screen)
        for w in [a, b] { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        // the 50/50 slot is 948 wide; the app answers with one cell more
        let slot = (rect.width - 2 * engine.outerPadding - engine.gapSize) / 2
        trace.minSize[a.windowID] = CGSize(width: slot + 8, height: 0)

        let result = engine.tileWindows([a, b], onWorkspace: 1, screen: screen)

        XCTAssertTrue(result.published)
        XCTAssertGreaterThanOrEqual(engine.intendedTileRects()[a.windowID]!.width + 1, slot + 8)
        XCTAssertNotEqual(engine.knownMinimumSizes[a.windowID]?.provenance, .observed,
                          "a cell of rounding is not a floor")
    }

    /// a newcomer that moves and takes its height but stays at its own width
    /// is remembered as fixed: the next pass refuses it before writing, a
    /// new window of the same app at that width too, and a hand tile clears it
    func testAWindowThatKeepsItsOwnWidthIsRefusedBeforeTheNextWrite() {
        let screen = MembershipHomeScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let a = makeWindow(id: 1101), b = makeWindow(id: 1102), c = makeWindow(id: 1103)
        let rect = engine.displayManager.cgRect(for: screen)
        trace.frames[a.windowID] = rect.insetBy(dx: 100, dy: 100)
        XCTAssertTrue(engine.tileWindows([a], onWorkspace: 1, screen: screen).published)
        for w in [b, c] {
            w.bundleID = "com.example.settings"
            trace.frames[w.windowID] = CGRect(x: rect.minX + 300, y: rect.minY + 200, width: 400, height: 300)
            trace.fixedWidth[w.windowID] = 400
        }

        let first = engine.tileWindows([a, b], onWorkspace: 1, screen: screen)

        XCTAssertFalse(first.published)
        XCTAssertEqual(first.strandedIDs, [b.windowID])
        XCTAssertEqual(engine.fixedSize(for: b),
                       FixedSize(bundleID: "com.example.settings", axis: .width, length: 400))

        trace.written = []
        let retry = engine.tileWindows([a, b], onWorkspace: 1, screen: screen)
        XCTAssertEqual(retry.refusedIDs, [b.windowID])
        XCTAssertFalse(trace.written.contains(b.windowID), "no second resize for a window that keeps its width")

        c.cachedFrame = trace.frames[c.windowID]
        let sibling = engine.tileWindows([a, c], onWorkspace: 1, screen: screen)
        XCTAssertEqual(sibling.refusedIDs, [c.windowID], "the app's hint speaks for its next window at that width")
        XCTAssertFalse(trace.written.contains(c.windowID))

        // the app lets go of the width and the user tiles the window by hand
        trace.fixedWidth[b.windowID] = nil
        XCTAssertEqual(engine.forceInsertWindow(b, toWorkspace: 1, on: screen), .inserted)
        XCTAssertNil(engine.fixedSize(for: b))
        XCTAssertTrue(engine.knownFixedSizeApps.isEmpty)
    }

    /// live check, CARROT Weather: every Hypr+T on a window that keeps its
    /// height resized and rolled back two slots. honoring its record, the
    /// toggle is refused before any write; an explicit second ask tries
    func testAHandTileHonoringAKeptLengthWritesNothing() {
        let screen = MembershipHomeScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let a = makeWindow(id: 1201), b = makeWindow(id: 1202)
        let rect = engine.displayManager.cgRect(for: screen)
        trace.frames[a.windowID] = rect.insetBy(dx: 100, dy: 100)
        XCTAssertTrue(engine.tileWindows([a], onWorkspace: 1, screen: screen).published)
        b.bundleID = "com.grailr.CARROTweather"
        trace.frames[b.windowID] = CGRect(x: rect.minX + 300, y: rect.minY + 200, width: 400, height: 300)
        trace.fixedWidth[b.windowID] = 400
        _ = engine.tileWindows([a, b], onWorkspace: 1, screen: screen)
        let fixed = FixedSize(bundleID: "com.grailr.CARROTweather", axis: .width, length: 400)
        XCTAssertEqual(engine.fixedSize(for: b), fixed)

        trace.written = []
        XCTAssertEqual(engine.forceInsertWindow(b, toWorkspace: 1, on: screen, honoringFixedSize: true),
                       .failed(.keepsFixedSize(fixed)))
        XCTAssertTrue(trace.written.isEmpty, "nothing moves")
        XCTAssertEqual(engine.fixedSize(for: b), fixed, "the record stands")

        // asked again: the real try, which the app refuses as before
        XCTAssertNotEqual(engine.forceInsertWindow(b, toWorkspace: 1, on: screen), .inserted)
        XCTAssertTrue(trace.written.contains(b.windowID))
    }

    /// the hint outlives the engine, so a restart doesn't try the app again
    func testFixedSizeHintsSurviveARestart() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("hints-\(UUID().uuidString)/fixed-size-hints.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = FixedSizeHintStore(fileURL: file)
        let screen = MembershipHomeScreen()
        let rect = DisplayManager(screenSource: { [screen] }).cgRect(for: screen)
        let a = makeWindow(id: 1131), b = makeWindow(id: 1132), c = makeWindow(id: 1133)

        let first = MembershipTrace()
        let before = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in first.io(generation) })
        before.keepFixedSizeHints(in: store)
        first.frames[a.windowID] = rect.insetBy(dx: 100, dy: 100)
        XCTAssertTrue(before.tileWindows([a], onWorkspace: 1, screen: screen).published)
        b.bundleID = "com.example.settings"
        first.frames[b.windowID] = CGRect(x: rect.minX + 300, y: rect.minY + 200, width: 400, height: 400)
        first.fixedWidth[b.windowID] = 400
        _ = before.tileWindows([a, b], onWorkspace: 1, screen: screen)
        XCTAssertEqual(store.load(), [FixedSize(bundleID: "com.example.settings", axis: .width, length: 400)])

        let second = MembershipTrace()
        let after = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                 frameSizingIOFactory: { _, generation in second.io(generation) })
        after.keepFixedSizeHints(in: store)
        second.frames[a.windowID] = rect.insetBy(dx: 100, dy: 100)
        XCTAssertTrue(after.tileWindows([a], onWorkspace: 1, screen: screen).published)
        c.bundleID = "com.example.settings"
        c.cachedFrame = CGRect(x: rect.minX + 300, y: rect.minY + 200, width: 400, height: 400)
        second.frames[c.windowID] = c.cachedFrame
        second.written = []
        let opened = after.tileWindows([a, c], onWorkspace: 1, screen: screen)
        XCTAssertEqual(opened.refusedIDs, [c.windowID])
        XCTAssertFalse(second.written.contains(c.windowID))

        // tiling by hand still clears it, on disk too
        second.fixedWidth[c.windowID] = nil
        XCTAssertEqual(after.forceInsertWindow(c, toWorkspace: 1, on: screen), .inserted)
        XCTAssertEqual(store.load(), [])
    }

    func testAnUnreadableHintFileStartsEmpty() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("hints-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("not json".utf8).write(to: file)
        XCTAssertEqual(FixedSizeHintStore(fileURL: file).load(), [])
    }

    /// a window already as wide as its slot can't show it took the write. it is
    /// tried and retried once, then it and the app's next window are left alone
    func testAKeptHeightIsRecordedOnTheRepeatAndCoversTheNextWindow() {
        let screen = MembershipHomeScreen()
        let rect = DisplayManager(screenSource: { [screen] }).cgRect(for: screen)
        // find the width the second tile gets
        let sizing = MembershipTrace()
        let sizingEngine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                        frameSizingIOFactory: { _, generation in sizing.io(generation) })
        let a = makeWindow(id: 1121), b = makeWindow(id: 1122), c = makeWindow(id: 1123)
        sizing.frames[a.windowID] = rect.insetBy(dx: 100, dy: 100)
        sizing.frames[b.windowID] = CGRect(x: rect.minX + 50, y: rect.minY + 50, width: 300, height: 300)
        _ = sizingEngine.tileWindows([a, b], onWorkspace: 1, screen: screen)
        let slotWidth = sizing.frames[b.windowID]!.width

        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        trace.frames[a.windowID] = rect.insetBy(dx: 100, dy: 100)
        XCTAssertTrue(engine.tileWindows([a], onWorkspace: 1, screen: screen).published)
        let opened = CGRect(x: rect.minX + 50, y: rect.minY + 50, width: slotWidth, height: 530)
        for window in [b, c] {
            window.bundleID = "com.apple.ScreenSharing"
            trace.frames[window.windowID] = opened
            trace.fixedHeight[window.windowID] = 530
        }

        XCTAssertFalse(engine.tileWindows([a, b], onWorkspace: 1, screen: screen).published)
        XCTAssertNil(engine.fixedSize(for: b), "once could be a slow app")

        trace.frames[b.windowID] = opened
        XCTAssertFalse(engine.tileWindows([a, b], onWorkspace: 1, screen: screen).published)
        XCTAssertEqual(engine.fixedSize(for: b),
                       FixedSize(bundleID: "com.apple.ScreenSharing", axis: .height, length: 530))

        trace.written = []
        c.cachedFrame = opened
        let next = engine.tileWindows([a, c], onWorkspace: 1, screen: screen)
        XCTAssertEqual(next.refusedIDs, [c.windowID])
        XCTAssertFalse(trace.written.contains(c.windowID), "no resize for the app's next window")
    }

    /// a window opened at its maximum looks fixed in a longer slot, but it can
    /// still fill a shorter one, so the record does not keep it out of that
    func testAKeptLengthDoesNotRefuseASlotAtOrUnderIt() {
        let screen = MembershipHomeScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let a = makeWindow(id: 1111), b = makeWindow(id: 1112)
        let rect = engine.displayManager.cgRect(for: screen)
        let kept = (rect.width * 0.7).rounded()
        trace.frames[b.windowID] = CGRect(x: rect.minX + 20, y: rect.minY + 20, width: kept, height: 300)
        trace.fixedWidth[b.windowID] = kept
        _ = engine.tileWindows([b], onWorkspace: 1, screen: screen)
        XCTAssertEqual(engine.fixedSize(for: b)?.length, kept)

        trace.fixedWidth[b.windowID] = nil
        trace.frames[a.windowID] = rect.insetBy(dx: 100, dy: 100)
        trace.written = []
        let shared = engine.tileWindows([a, b], onWorkspace: 1, screen: screen)
        XCTAssertFalse(shared.refusedIDs.contains(b.windowID))
        XCTAssertTrue(trace.written.contains(b.windowID))
    }

    /// a rollback puts each window back where it was. an original a point
    /// past the edge of the screen, the slack the rollback's own readback
    /// is allowed, is where it was; it used to make the whole key's
    /// rollback refused, leaving the failed candidate's frames on screen
    /// under the old tree
    func testAnOriginalAPointPastTheEdgeIsStillPutBack() {
        let screen = MembershipHomeScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let a = makeWindow(id: 1011), b = makeWindow(id: 1012)
        let usable = engine.displayManager.cgRect(for: screen)
        for w in [a, b] { trace.frames[w.windowID] = usable.insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows([a, b], onWorkspace: 1, screen: screen).published)
        // a sits against the right edge and one point past it
        let protruding = CGRect(x: usable.maxX - 400, y: usable.minY + 8, width: 401, height: 500)
        trace.frames[a.windowID] = protruding
        trace.frames[b.windowID] = CGRect(x: usable.minX + 8, y: usable.minY + 8, width: 500, height: 500)
        trace.failNextSizeWriteID = b.windowID

        let result = engine.tileWindows([a, b], onWorkspace: 1, screen: screen)

        XCTAssertFalse(result.published)
        XCTAssertTrue(result.restorationVerified,
                      "failure=\(String(describing: result.failure)) restored=\(result.restoredIDs.sorted())")
        XCTAssertEqual(trace.frames[a.windowID], protruding)
    }

    /// a member discovery took out for a poll (an AX read that failed, a
    /// minimize, Cmd-H) comes back to the slot it left, so nothing else
    /// moves. it used to be re-inserted wherever smart insert found room,
    /// which rearranged every window after it
    func testAMemberThatLeavesForOnePollComesBackToItsSlot() {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let a = makeWindow(id: 971), b = makeWindow(id: 972), c = makeWindow(id: 973), d = makeWindow(id: 974)
        let rect = engine.displayManager.cgRect(for: screen)
        for w in [a, b, c, d] { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows([a, b, c, d], onWorkspace: 1, screen: screen).published)
        let before = engine.intendedTileRects()

        engine.removeWindowID(b.windowID)
        XCTAssertTrue(engine.tileWindows([a, c, d], onWorkspace: 1, screen: screen).published)
        XCTAssertNotEqual(engine.intendedTileRects(), before, "the neighbour took the slot meanwhile")
        XCTAssertTrue(engine.tileWindows([a, b, c, d], onWorkspace: 1, screen: screen).published)

        XCTAssertEqual(engine.intendedTileRects(), before)
    }

    /// two members that leave together (an app's two windows hidden with
    /// it) come back together, and one's remembered neighbour is the other:
    /// the one that can be restored goes first, whatever the list order,
    /// and the other then finds it in the tree
    func testTwoMembersThatLeaveTogetherComeBackToTheirSlots() {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let a = makeWindow(id: 991), b = makeWindow(id: 992), c = makeWindow(id: 993), d = makeWindow(id: 994)
        let rect = engine.displayManager.cgRect(for: screen)
        for w in [a, b, c, d] { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows([a, b, c, d], onWorkspace: 1, screen: screen).published)
        let before = engine.intendedTileRects()

        // c leaves first, so its neighbour was d; d's neighbour is then b
        engine.removeWindowID(c.windowID)
        engine.removeWindowID(d.windowID)
        XCTAssertTrue(engine.tileWindows([a, b], onWorkspace: 1, screen: screen).published)
        XCTAssertTrue(engine.tileWindows([a, b, c, d], onWorkspace: 1, screen: screen).published)

        XCTAssertEqual(engine.intendedTileRects(), before)
    }

    /// discovery removes a window before the pass runs, so the pass saw
    /// no membership change and kept the ratios: a split skewed for a
    /// min-size app stayed skewed after that app was gone
    func testARatioSkewedForAMinSizeAppResetsOnceItIsGone() throws {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let a = makeWindow(id: 1021), b = makeWindow(id: 1022), c = makeWindow(id: 1023)
        let rect = engine.displayManager.cgRect(for: screen)
        for w in [a, b, c] { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        // b needs most of the width, so the root split between a and the
        // b/c column leans its way
        trace.minSize[b.windowID] = CGSize(width: rect.width * 0.7, height: 0)
        XCTAssertTrue(engine.tileWindows([a, b, c], onWorkspace: 1, screen: screen).published)
        let root = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen)).root
        XCTAssertEqual(root.left?.window, a)
        XCTAssertLessThan(root.splitRatio, 0.4, "skewed for b")

        engine.removeWindowID(b.windowID)
        XCTAssertTrue(engine.tileWindows([a, c], onWorkspace: 1, screen: screen).published)

        // a and c still share the split b skewed, so the ratio is the one
        // the reset had to reach, not a fresh leaf's default
        let after = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen)).root
        XCTAssertFalse(after.isLeaf)
        XCTAssertEqual(after.splitRatio, TilingConfig.defaultRatio, accuracy: 0.0001,
                       "the skew left with the app")
    }

    /// a screen rotated in place keeps its tree's key, so the migration's
    /// drop of the axes pinned for the other orientation never ran
    func testAutomaticPinsDropWhenTheScreenTurnsInPlace() throws {
        let screen = RotatableScreen()
        let trace = MembershipTrace()
        let display = DisplayManager(screenSource: { [screen] })
        let engine = TilingEngine(displayManager: display,
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let windows = [makeWindow(id: 1031), makeWindow(id: 1032)]
        for w in windows { trace.frames[w.windowID] = display.cgRect(for: screen).insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows(windows, onWorkspace: 1, screen: screen).published)
        let root = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen)).root
        XCTAssertEqual(root.splitOverride, .horizontal, "landscape: side by side, pinned")
        XCTAssertTrue(root.splitOverrideIsAutomatic)

        screen.bounds = NSRect(x: 4000, y: 0, width: 1000, height: 1600)
        display.refresh()
        XCTAssertTrue(engine.tileWindows(windows, onWorkspace: 1, screen: screen).published)

        let turned = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen)).root
        XCTAssertNotEqual(turned.splitOverride, .horizontal, "the landscape pin is gone")
        let rects = engine.intendedTileRects()
        XCTAssertEqual(rects[1031]!.minX, rects[1032]!.minX, accuracy: 0.5, "stacked on the portrait screen")
    }

    /// two windows whose minimum widths cannot sit side by side stack on a
    /// landscape screen. the next pass dropped smart insert's vertical pin
    /// as one against the screen, put them side by side again, and every
    /// retile after that was refused
    func testAFallbackAxisStaysPinnedAcrossPasses() throws {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let a = makeWindow(id: 1061), b = makeWindow(id: 1062)
        let rect = engine.displayManager.cgRect(for: screen)
        for w in [a, b] {
            trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100)
            trace.minSize[w.windowID] = CGSize(width: 900, height: 0)
            w.observedMinSize = CGSize(width: 900, height: 0)
        }

        for pass in 1...3 {
            XCTAssertTrue(engine.tileWindows([a, b], onWorkspace: 1, screen: screen).published,
                          "pass \(pass)")
            let rects = engine.intendedTileRects()
            XCTAssertEqual(rects[a.windowID]?.minX ?? -1, rects[b.windowID]?.minX ?? 1, accuracy: 0.5,
                           "stacked on pass \(pass)")
        }
        let root = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen)).root
        XCTAssertEqual(root.splitOverride, .vertical)
        XCTAssertTrue(root.splitOverrideIsAutomatic)
    }

    /// the same after a turn: the tree accepted for the portrait screen has
    /// to remember it was laid out there, or the next pass takes the turn
    /// for a new one and drops the axis chosen on the portrait screen
    func testAFallbackAxisPinnedAfterATurnStays() throws {
        let screen = RotatableScreen()
        let trace = MembershipTrace()
        let display = DisplayManager(screenSource: { [screen] })
        let engine = TilingEngine(displayManager: display,
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let a = makeWindow(id: 1071), b = makeWindow(id: 1072)
        trace.frames[a.windowID] = display.cgRect(for: screen).insetBy(dx: 100, dy: 100)
        XCTAssertTrue(engine.tileWindows([a], onWorkspace: 1, screen: screen).published)

        screen.bounds = NSRect(x: 4000, y: 0, width: 1000, height: 1600)
        display.refresh()
        XCTAssertTrue(engine.tileWindows([a], onWorkspace: 1, screen: screen).published)
        // too tall to stack on the portrait screen
        trace.frames[b.windowID] = display.cgRect(for: screen).insetBy(dx: 100, dy: 100)
        for w in [a, b] {
            trace.minSize[w.windowID] = CGSize(width: 0, height: 900)
            w.observedMinSize = CGSize(width: 0, height: 900)
        }

        for pass in 1...3 {
            XCTAssertTrue(engine.tileWindows([a, b], onWorkspace: 1, screen: screen).published,
                          "pass \(pass)")
            let rects = engine.intendedTileRects()
            XCTAssertEqual(rects[a.windowID]?.minY ?? -1, rects[b.windowID]?.minY ?? 1, accuracy: 0.5,
                           "side by side on pass \(pass)")
        }
    }

    /// a user pin on the root kept the whole tree from being checked, so
    /// the automatic pins under it kept the landscape axes after a turn.
    /// the user's own pin stays through the same pass and every other
    func testATurnDropsTheAutomaticPinsUnderAUserPin() throws {
        let screen = RotatableScreen()
        let trace = MembershipTrace()
        let display = DisplayManager(screenSource: { [screen] })
        let engine = TilingEngine(displayManager: display,
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let a = makeWindow(id: 1081), b = makeWindow(id: 1082), c = makeWindow(id: 1083)
        for w in [a, b, c] { trace.frames[w.windowID] = display.cgRect(for: screen).insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows([a, b, c], onWorkspace: 1, screen: screen).published)
        engine.toggleSplit(a, onWorkspace: 1, screen: screen)
        XCTAssertTrue(engine.tileWindows([a, b, c], onWorkspace: 1, screen: screen).published)
        let root = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen)).root
        XCTAssertEqual(root.splitOverride, .vertical, "the user stacked a over the rest")
        XCTAssertFalse(root.splitOverrideIsAutomatic)
        XCTAssertEqual(root.right?.splitOverride, .vertical, "same screen: the inner pin stays")
        XCTAssertEqual(root.right?.splitOverrideIsAutomatic, true)

        screen.bounds = NSRect(x: 4000, y: 0, width: 1000, height: 1600)
        display.refresh()
        XCTAssertTrue(engine.tileWindows([a, b, c], onWorkspace: 1, screen: screen).published)

        let turned = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen)).root
        XCTAssertEqual(turned.splitOverride, .vertical, "the user's pin stays")
        XCTAssertFalse(turned.splitOverrideIsAutomatic)
        XCTAssertNil(turned.right?.splitOverride, "the landscape pin under it is gone")
        let rects = engine.intendedTileRects()
        XCTAssertEqual(rects[b.windowID]?.minY ?? -1, rects[c.windowID]?.minY ?? 1, accuracy: 0.5,
                       "side by side in the wide bottom half")
    }

    /// a pin the user set with togglesplit came back as smart insert's own
    /// after a minimize and a return, and a migration could drop it
    func testAUserPinSurvivesAReturn() throws {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let a = makeWindow(id: 1041), b = makeWindow(id: 1042)
        let rect = engine.displayManager.cgRect(for: screen)
        for w in [a, b] { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows([a, b], onWorkspace: 1, screen: screen).published)
        engine.toggleSplit(a, onWorkspace: 1, screen: screen)
        let root = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen)).root
        let pinned = try XCTUnwrap(root.splitOverride)
        XCTAssertFalse(root.splitOverrideIsAutomatic)

        engine.removeWindowID(b.windowID)
        XCTAssertTrue(engine.tileWindows([a], onWorkspace: 1, screen: screen).published)
        XCTAssertTrue(engine.tileWindows([a, b], onWorkspace: 1, screen: screen).published)

        let back = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen)).root
        XCTAssertEqual(back.splitOverride, pinned)
        XCTAssertFalse(back.splitOverrideIsAutomatic, "still the user's pin")
    }

    /// the same through a leaf's memory: a new window taking the slot of
    /// one that left a togglesplit split got the user's axis back as smart
    /// insert's own, and the next turn dropped it
    func testAUserPinALeafRemembersComesBackAsTheUsers() throws {
        let screen = RotatableScreen()
        let trace = MembershipTrace()
        let display = DisplayManager(screenSource: { [screen] })
        let engine = TilingEngine(displayManager: display,
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let a = makeWindow(id: 1091), b = makeWindow(id: 1092), c = makeWindow(id: 1093)
        for w in [a, b, c] { trace.frames[w.windowID] = display.cgRect(for: screen).insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows([a, b], onWorkspace: 1, screen: screen).published)
        engine.toggleSplit(a, onWorkspace: 1, screen: screen)
        engine.resizeInDirection(a, direction: .down, onWorkspace: 1, screen: screen)
        let root = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen)).root
        XCTAssertEqual(root.splitOverride, .vertical)
        XCTAssertTrue(root.userSetRatio, "the resize makes the leaf remember the split")

        engine.removeWindowID(b.windowID)
        XCTAssertTrue(engine.tileWindows([a], onWorkspace: 1, screen: screen).published)
        XCTAssertTrue(engine.tileWindows([a, c], onWorkspace: 1, screen: screen).published)
        let back = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen)).root
        XCTAssertEqual(back.splitOverride, .vertical)
        XCTAssertFalse(back.splitOverrideIsAutomatic, "still the user's pin")

        screen.bounds = NSRect(x: 4000, y: 0, width: 1000, height: 1600)
        display.refresh()
        XCTAssertTrue(engine.tileWindows([a, c], onWorkspace: 1, screen: screen).published)
        let turned = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen)).root
        XCTAssertEqual(turned.splitOverride, .vertical, "a turn keeps the user's pin")
        XCTAssertFalse(turned.splitOverrideIsAutomatic)
    }

    /// a saved layout comes back in the same shape. an automatic pin on the
    /// axis the rect gives anyway is not saved, the user's are, and so is
    /// smart insert's fallback axis: the first two windows cannot sit side
    /// by side and were stacked on the landscape screen, which the rect
    /// alone would never give back
    func testASavedLayoutRestoresToTheSameShape() throws {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let windows = [makeWindow(id: 1051), makeWindow(id: 1052), makeWindow(id: 1053)]
        let rect = engine.displayManager.cgRect(for: screen)
        for w in windows { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        for w in windows.prefix(2) {
            trace.minSize[w.windowID] = CGSize(width: 900, height: 0)
            w.observedMinSize = CGSize(width: 900, height: 0)
        }
        XCTAssertTrue(engine.tileWindows(windows, onWorkspace: 1, screen: screen).published)
        let root = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen)).root
        XCTAssertEqual(root.splitOverride, .vertical, "stacked against the landscape screen")
        XCTAssertTrue(root.splitOverrideIsAutomatic)
        engine.toggleSplit(windows[2], onWorkspace: 1, screen: screen)
        engine.resizeInDirection(windows[0], direction: .down, onWorkspace: 1, screen: screen)
        XCTAssertTrue(root.userSetRatio)
        let before = engine.intendedTileRects()
        let saved = try XCTUnwrap(engine.layoutTree(forWorkspace: 1, ref: {
            SavedWindowRef(bundleID: "app.\($0.windowID)", title: "")
        }))

        let again = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                 frameSizingIOFactory: { _, generation in trace.io(generation) })
        let fresh = windows.map { makeWindow(id: $0.windowID) }
        let outcome = again.rebuildTree(forWorkspace: 1, screen: screen, from: saved, windows: fresh,
                                        applyFrames: false) { ref in
            fresh.first { "app.\($0.windowID)" == ref.bundleID }
        }
        guard case .rebuilt = outcome else { return XCTFail("expected a rebuilt tree, got \(outcome)") }
        let tree = try XCTUnwrap(again.existingTree(forWorkspace: 1, screen: screen))
        let restored = Dictionary(uniqueKeysWithValues: tree.layout(
            in: rect, gap: again.gapSize, padding: again.outerPadding
        ).map { ($0.0.windowID, $0.1) })
        XCTAssertEqual(restored, before, "the same shape, slot for slot")
    }

    /// a window that comes back to its slot spends the boundary its
    /// neighbour remembered when it left. the neighbour kept it, so the
    /// next new window to split that neighbour took the old window's side
    /// and the user's ratio
    func testARestoreSpendsTheNeighboursRememberedBoundary() throws {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let a = makeWindow(id: 1111), b = makeWindow(id: 1112), c = makeWindow(id: 1113)
        let rect = engine.displayManager.cgRect(for: screen)
        for w in [a, b, c] { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows([a, b], onWorkspace: 1, screen: screen).published)
        for _ in 0..<2 { engine.resizeInDirection(a, direction: .right, onWorkspace: 1, screen: screen) }

        // a leaves from the left, so b remembers a user-set boundary with
        // the departed window on the left
        engine.removeWindowID(a.windowID)
        XCTAssertTrue(engine.tileWindows([b], onWorkspace: 1, screen: screen).published)
        XCTAssertTrue(engine.tileWindows([a, b], onWorkspace: 1, screen: screen).published)
        let tree = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen))
        XCTAssertEqual(tree.root.left?.window, a, "back in its slot")
        let leaf = try XCTUnwrap(tree.root.find(b))
        XCTAssertNil(leaf.savedSplitRatio, "the restore spent it")
        XCTAssertNil(leaf.savedChildWasLeft)
        XCTAssertNil(leaf.savedSplitOverride)

        XCTAssertTrue(engine.tileWindows([a, b, c], onWorkspace: 1, screen: screen).published)
        let rects = engine.intendedTileRects()
        XCTAssertEqual(rects[c.windowID]?.minX ?? -1, rects[b.windowID]?.minX ?? 1, accuracy: 0.5,
                       "c splits b the dwindle way, below it")
        XCTAssertGreaterThan(rects[c.windowID]?.minY ?? 0, rects[b.windowID]?.minY ?? 0)
    }

    /// the same for a manual resize: a window opening or coming back no
    /// longer wipes every ratio the user set on the workspace
    func testAReturningMemberKeepsTheManualResizes() {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let a = makeWindow(id: 981), b = makeWindow(id: 982), c = makeWindow(id: 983)
        let rect = engine.displayManager.cgRect(for: screen)
        for w in [a, b, c] { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows([a, b, c], onWorkspace: 1, screen: screen).published)
        for _ in 0..<3 { engine.resizeInDirection(a, direction: .right, onWorkspace: 1, screen: screen) }
        let resized = engine.intendedTileRects()
        XCTAssertGreaterThan(resized[a.windowID]!.width, rect.width / 2, "the resize took")

        engine.removeWindowID(c.windowID)
        XCTAssertTrue(engine.tileWindows([a, b], onWorkspace: 1, screen: screen).published)
        XCTAssertTrue(engine.tileWindows([a, b, c], onWorkspace: 1, screen: screen).published)

        XCTAssertEqual(engine.intendedTileRects(), resized)
    }

    func testANewWindowKeepsTheRatioTheUserSet() throws {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let a = makeWindow(id: 991), b = makeWindow(id: 992), c = makeWindow(id: 993)
        let rect = engine.displayManager.cgRect(for: screen)
        for w in [a, b, c] { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows([a, b], onWorkspace: 1, screen: screen).published)
        for _ in 0..<3 { engine.resizeInDirection(a, direction: .right, onWorkspace: 1, screen: screen) }
        let root = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen)).root
        let ratio = root.splitRatio
        XCTAssertTrue(root.userSetRatio)

        XCTAssertTrue(engine.tileWindows([a, b, c], onWorkspace: 1, screen: screen).published)

        let after = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen)).root
        XCTAssertEqual(after.splitRatio, ratio, accuracy: 0.0001)
        XCTAssertTrue(after.userSetRatio)
    }

    /// a minimum the memory knows shapes the first pass. the engine used to
    /// lay out 50/50, watch the refusal, and write everything a second time
    /// on every retile of the workspace
    func testAKnownMinimumIsAppliedBeforeTheFirstWrite() {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let windows = [makeWindow(id: 861), makeWindow(id: 862)]
        let rect = engine.displayManager.cgRect(for: screen)
        for w in windows { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        trace.minSize[862] = CGSize(width: rect.width * 0.7, height: 0)
        XCTAssertTrue(engine.tileWindows(windows, onWorkspace: 1, screen: screen).published)
        XCTAssertNotNil(windows[1].observedMinSize, "the first tile learned the floor")
        var writes = 0
        trace.onWrite = { writes += 1 }

        XCTAssertTrue(engine.tileWindows(windows, onWorkspace: 1, screen: screen).published)

        XCTAssertLessThanOrEqual(writes, 6, "two windows, three setters each, one pass")
        let wide = engine.intendedTileRects()[862]!
        XCTAssertGreaterThanOrEqual(wide.width + TilingConfig.frameToleranceXPx, rect.width * 0.7)
    }

    /// without a hold, a member missing from the list leaves the tree as it
    /// always has: a close, a minimize, a move
    func testAMemberMissingWithoutAHoldLeavesTheTree() {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let windows = [makeWindow(id: 961), makeWindow(id: 962), makeWindow(id: 963)]
        let rect = engine.displayManager.cgRect(for: screen)
        for w in windows { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows(windows, onWorkspace: 1, screen: screen).published)

        let result = engine.tileWindows(Array(windows.prefix(2)), onWorkspace: 1, screen: screen)

        XCTAssertTrue(result.published)
        XCTAssertEqual(result.publishedIDs, [961, 962])
        XCTAssertTrue(engine.releaseHeldWindows(readable: [963]).isEmpty)
    }

    func testARecycledWindowIDIsJudgedAsANewcomerNotAnIncumbent() {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let incumbent = makeWindow(id: 841)
        let doomed = makeWindow(id: 842)
        let rect = engine.displayManager.cgRect(for: screen)
        for w in [incumbent, doomed] { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows([incumbent, doomed],
                                         onWorkspace: 1, screen: screen).published)
        // 842 closes. discovery prunes its node but never fully forgets the
        // id, so the verified-admission identity would outlive the window.
        engine.removeWindowID(842)

        // the id comes back on a different window that cannot fit
        engine.forgetAdmittedIdentity(windowID: 842)
        let recycled = makeWindow(id: 842)
        recycled.observedMinSize = rect.size
        trace.frames[842] = rect.insetBy(dx: 100, dy: 100)

        let result = engine.tileWindows([incumbent, recycled], onWorkspace: 1, screen: screen)

        XCTAssertEqual(result.refusedIDs, [842], "a recycled id is a newcomer")
        XCTAssertTrue(result.strandedIDs.contains(842), "so recovery can still see it")
    }

    func testKnownImpossibleAdmissionReturnsRefusalWithoutRoutingOrWritingNewcomer() {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let incumbent = makeWindow(id: 811)
        let newcomer = makeWindow(id: 812)
        let rect = engine.displayManager.cgRect(for: screen)
        trace.frames[811] = rect.insetBy(dx: 100, dy: 100)
        trace.frames[812] = rect.insetBy(dx: 100, dy: 100)
        XCTAssertTrue(engine.tileWindows([incumbent], onWorkspace: 1, screen: screen).published)
        newcomer.observedMinSize = rect.size
        trace.written = []

        let result = engine.tileWindows([incumbent, newcomer], onWorkspace: 1, screen: screen)

        XCTAssertEqual(result.refusedIDs, [812])
        XCTAssertFalse(trace.written.contains(812))
        XCTAssertEqual(result.publishedIDs, [811])
    }

    func testImpossibleAdjustmentSkipsItsVisibleWritePass() {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let windows = [makeWindow(id: 821), makeWindow(id: 822)]
        let rect = engine.displayManager.cgRect(for: screen)
        for w in windows { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows(windows, onWorkspace: 1, screen: screen).published)
        trace.minSize[822] = CGSize(width: rect.width * 0.95, height: 0)
        // off their slots again, so the pass writes instead of accepting the
        // layout the windows stand on
        for w in windows { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        var writes = 0
        trace.onWrite = { writes += 1 }

        let result = engine.tileWindows(windows, onWorkspace: 1, screen: screen)

        // the adjusted pass is still skipped. the layout fit re-ask stacks
        // the pair with the floor the candidate taught, and that lands
        XCTAssertTrue(result.published, "failure=\(String(describing: result.failure))")
        XCTAssertLessThanOrEqual(writes, 12, "two windows: the candidate and the re-ask, no adjusted pass")
        XCTAssertGreaterThanOrEqual(trace.frames[822]?.width ?? 0, rect.width * 0.95)
        XCTAssertEqual(engine.existingTree(forWorkspace: 1, screen: screen)?.root.splitOverride, .vertical)
    }

    func testReturnedIncumbentGetsItsSlotBeforeALowerIDNewcomer() {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let incumbent = makeWindow(id: 832)
        let newcomer = makeWindow(id: 831)
        let rect = engine.displayManager.cgRect(for: screen)
        for w in [incumbent, newcomer] { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows([incumbent], onWorkspace: 1, screen: screen).published)
        engine.removeWindowID(832)
        incumbent.observedMinSize = rect.size

        let result = engine.tileWindows([newcomer, incumbent], onWorkspace: 1, screen: screen)

        XCTAssertEqual(result.publishedIDs, [832])
        XCTAssertEqual(result.refusedIDs, [831])
    }

    func testSameHomeDisplayChangeSupersedesAnActiveCandidate() throws {
        let f = try fixture()
        let prior = f.tree.structuralFingerprint()
        var changed = false
        f.trace.onWrite = {
            guard !changed else { return }
            changed = true
            f.engine.handleDisplayChange(currentScreens: [f.screen], homeScreenForWorkspace: { _ in f.screen })
        }

        let result = f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)

        XCTAssertEqual(result.failure, .superseded)
        XCTAssertFalse(result.restorationVerified)
        XCTAssertEqual(f.tree.structuralFingerprint(), prior)
    }

    func testAnImpossibleReturnedIncumbentKeepsTheWholeKeyUnverifiedWithoutWrites() {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let windows = [makeWindow(id: 841), makeWindow(id: 842)]
        let rect = engine.displayManager.cgRect(for: screen)
        for w in windows { trace.frames[w.windowID] = rect.insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows(windows, onWorkspace: 1, screen: screen).published)
        for w in windows {
            engine.removeWindowID(w.windowID)
            w.observedMinSize = rect.size
        }
        trace.written = []

        let result = engine.tileWindows(windows, onWorkspace: 1, screen: screen)

        XCTAssertFalse(result.published)
        XCTAssertTrue(result.strandedIDs.isEmpty, "incumbents are not fallback targets")
        XCTAssertTrue(trace.written.isEmpty)
        XCTAssertEqual(engine.unverifiedGeometryWindowIDs, [841, 842])
        XCTAssertTrue(engine.intendedTileRects().isEmpty)
    }

    func testExplicitDepartureEndsIncumbentProtectionForLaterReadmission() throws {
        let f = try fixture()
        let window = f.windows[0]
        XCTAssertTrue(f.engine.tileWindows([window], onWorkspace: 1, screen: f.screen).published)
        f.engine.removeWindow(window, fromWorkspace: 1)
        // it left, so it stands elsewhere when it comes back
        f.trace.frames[window.windowID] = f.trace.frames[window.windowID]!.insetBy(dx: 100, dy: 100)
        f.trace.forgetWrites()
        f.trace.rejectNextRead = true

        let result = f.engine.tileWindows([window], onWorkspace: 1, screen: f.screen)

        XCTAssertFalse(result.published)
        XCTAssertEqual(result.strandedIDs, [window.windowID])
    }

    func testRejectedMembershipKeepsPriorTreeAndActualFrames() throws {
        let f = try fixture()
        f.trace.rejectNextRead = true
        let before = f.tree.structuralFingerprint()
        let originals = f.trace.frames

        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)

        XCTAssertEqual(f.engine.existingTree(forWorkspace: 1, screen: f.screen)?.structuralFingerprint(), before)
        XCTAssertEqual(f.trace.frames, originals)
    }

    func testMembershipIsNotPublishedDuringAXWrites() throws {
        let f = try fixture()
        let before = f.tree.structuralFingerprint()
        var observed: [BSPTree.StructuralFingerprint] = []
        f.trace.onWrite = {
            if let tree = f.engine.existingTree(forWorkspace: 1, screen: f.screen) {
                observed.append(tree.structuralFingerprint())
            }
        }

        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)

        XCTAssertFalse(observed.isEmpty)
        XCTAssertTrue(observed.allSatisfy { $0 == before })
        XCTAssertEqual(Set(f.engine.existingTree(forWorkspace: 1, screen: f.screen)?.allWindows.map(\.windowID) ?? []), Set(f.windows.map(\.windowID)))
    }

    func testRejectedNewcomerKeepsPriorMembership() throws {
        let f = try fixture()
        f.trace.rejectNextRead = true
        let before = f.tree.structuralFingerprint()

        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)

        XCTAssertEqual(f.engine.existingTree(forWorkspace: 1, screen: f.screen)?.structuralFingerprint(), before)
    }

    func testFitProbeChecksCompleteHiddenWorkspaceWithoutPublishingTree() throws {
        let f = try fixture()
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        let windows = Array(f.windows.prefix(2))
        for window in windows {
            window.observedMinSize = CGSize(width: usable.width * 0.7, height: usable.height * 0.7)
        }
        var writes = 0
        f.trace.onWrite = { writes += 1 }

        XCTAssertFalse(f.engine.canFitWindows(windows, onWorkspace: 2, screen: f.screen))
        XCTAssertNil(f.engine.existingTree(forWorkspace: 2, screen: f.screen))
        XCTAssertEqual(writes, 0)
    }

    func testFitProbeAcceptsCapacityAndRejectsDuplicatesWithoutWrites() throws {
        let f = try fixture()
        var writes = 0
        f.trace.onWrite = { writes += 1 }
        XCTAssertTrue(f.engine.canFitWindows(f.windows, onWorkspace: 2, screen: f.screen))
        XCTAssertFalse(f.engine.canFitWindows([f.windows[0], f.windows[0]], onWorkspace: 2, screen: f.screen))
        XCTAssertEqual(writes, 0)
    }

    func testUnreadableScratchpadCandidateKeepsPriorMembership() throws {
        let f = try fixture()
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        f.engine.tileScratchpad(Array(f.windows.prefix(2)), id: .main, screen: f.screen, in: usable)
        let before = try XCTUnwrap(f.engine.existingTree(forWorkspace: 0, screen: f.screen)).structuralFingerprint()
        f.trace.rejectNextRead = true

        f.engine.tileScratchpad(f.windows, id: .main, screen: f.screen, in: usable)

        XCTAssertEqual(f.engine.existingTree(forWorkspace: 0, screen: f.screen)?.structuralFingerprint(), before)
    }

    func testFailedFirstTileDoesNotPublishEmptyTree() throws {
        let f = try fixture()
        f.trace.rejectNextRead = true
        f.engine.tileWindows(f.windows, onWorkspace: 3, screen: f.screen)
        XCTAssertNil(f.engine.existingTree(forWorkspace: 3, screen: f.screen))
    }

    func testFailedScratchpadMigrationKeepsSourceTreeAndDoesNotPublishDestination() throws {
        let f = try fixture()
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        f.engine.tileScratchpad(Array(f.windows.prefix(2)), id: .main, screen: f.screen, in: usable)
        let before = try XCTUnwrap(f.engine.existingTree(forWorkspace: 0, screen: f.screen)).structuralFingerprint()
        let destination = MembershipTestScreen()
        f.trace.rejectNextRead = true

        f.engine.tileScratchpad(f.windows, id: .main, screen: destination, in: CGRect(x: 4000, y: 0, width: 1600, height: 1000))

        XCTAssertEqual(f.engine.existingTree(forWorkspace: 0, screen: f.screen)?.structuralFingerprint(), before)
        XCTAssertNil(f.engine.existingTree(forWorkspace: 0, screen: destination))
        XCTAssertFalse(unverifiedIDs(f.engine, workspace: ScratchpadID.main.workspace).isEmpty)
    }

    func testDegradedLayoutWithFailedRestorationKeepsPriorMembership() throws {
        let f = try fixture()
        // restoration runs and fails: the window will not shrink back to its
        // original, so the screen is near the originals, not the candidate
        f.trace.minSize[f.windows[0].windowID] = CGSize(width: 300, height: 300)
        let before = f.tree.structuralFingerprint()
        f.trace.rejectNextRead = true

        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)

        XCTAssertEqual(f.engine.existingTree(forWorkspace: 1, screen: f.screen)?.structuralFingerprint(), before)
    }

    func testSecondTargetFailureWithParkedOriginalsPublishesNothingAndWritesNoParkedFrame() throws {
        let f = try fixture()
        // originals parked off the usable frame, so they are not restoration
        // targets. parked windows are written position-first, so the attempt
        // ends at the failed read; the second target must have been written
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        let parked = CGRect(x: usable.maxX + 200, y: usable.minY + 20, width: 120, height: 120)
        for window in f.windows { f.trace.frames[window.windowID] = parked }
        f.trace.rejectReadsFor = [f.windows[1].windowID]
        let before = f.tree.structuralFingerprint()

        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)

        XCTAssertEqual(f.engine.existingTree(forWorkspace: 1, screen: f.screen)?.structuralFingerprint(), before)
        XCTAssertTrue(f.trace.written.contains(f.windows[1].windowID))
        XCTAssertFalse(f.trace.requested.values.contains { $0.origin == parked.origin },
                       "a parked original is never written back")
        XCTAssertEqual(unverifiedIDs(f.engine, workspace: 1), Set(f.windows.map(\.windowID)))
    }

    func testParkedOriginalsKeepThePriorRatiosAsWellAsTheMembership() throws {
        let f = try fixture()
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        // one window refuses to shrink, so pass 1 conflicts and pass 2
        // re-splits around it; the floor is unsatisfiable, so pass 2 fails too
        f.trace.minSize[f.windows[0].windowID] = CGSize(width: usable.width * 1.2, height: 0)
        for window in f.windows {
            f.trace.frames[window.windowID] = CGRect(x: usable.maxX + 200, y: usable.minY + 20,
                                                     width: 120, height: 120)
        }

        // the pre-shape, so the parked follow-up does not drop 901, the
        // window wider than the screen. that drop is tested beside the
        // follow-up in TilingEngineVerifiedLayoutTests
        _ = f.engine.keepingPreShape { f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen) }

        // a recorded minimum proves pass 1 rejected with a conflict, which is
        // what sends the transaction into the adjusted second pass
        XCTAssertNotNil(f.windows[0].observedMinSize)
        let published = try XCTUnwrap(f.engine.existingTree(forWorkspace: 1, screen: f.screen))
        XCTAssertEqual(Set(published.allWindows.map(\.windowID)),
                       Set(f.windows.prefix(2).map(\.windowID)))
        XCTAssertEqual(published.root.splitRatio, 0.6, accuracy: 0.0001,
                       "an unverified adjusted pass does not get to rewrite the live ratios")
    }

    func testCleanupFailureDoesNotPublishEvenThoughTheFramesReadBackFine() throws {
        let f = try fixture()
        // every setter succeeds and the frames land exactly where they were
        // asked to; only the EnhancedUI cleanup errors
        f.trace.endError = .cannotComplete
        let before = f.tree.structuralFingerprint()

        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)

        XCTAssertEqual(f.engine.existingTree(forWorkspace: 1, screen: f.screen)?.structuralFingerprint(), before)
        XCTAssertFalse(unverifiedIDs(f.engine, workspace: 1).isEmpty)
    }

    func testIncompleteReadbackDoesNotPublish() throws {
        let f = try fixture()
        // one window never reads back, so the final readback is incomplete
        // whatever the others say
        f.trace.rejectReadsFor = [f.windows[2].windowID]
        let before = f.tree.structuralFingerprint()

        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)

        XCTAssertEqual(f.engine.existingTree(forWorkspace: 1, screen: f.screen)?.structuralFingerprint(), before)
        XCTAssertFalse(unverifiedIDs(f.engine, workspace: 1).isEmpty)
    }

    func testWindowThatStopsShortOfItsTargetKeepsThePriorMembership() throws {
        let f = try fixture()
        // the portrait Terminal: asked for the full slot height, answers 340
        // points short, every time
        f.trace.heightShortfall[f.windows[0].windowID] = 340
        let before = f.tree.structuralFingerprint()

        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)

        XCTAssertEqual(f.engine.existingTree(forWorkspace: 1, screen: f.screen)?.structuralFingerprint(), before)
        XCTAssertEqual(f.engine.existingTree(forWorkspace: 1, screen: f.screen)?.root.splitRatio, 0.6)
        XCTAssertFalse(unverifiedIDs(f.engine, workspace: 1).isEmpty)
    }

    func testAcceptedRetryPublishesAndClearsTheUnverifiedMark() throws {
        let f = try fixture()
        f.trace.rejectNextRead = true
        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)
        XCTAssertFalse(unverifiedIDs(f.engine, workspace: 1).isEmpty)

        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)

        XCTAssertEqual(Set(f.engine.windowIDs(inTreeForWorkspace: 1, screen: f.screen)),
                       Set(f.windows.map(\.windowID)))
        XCTAssertTrue(unverifiedIDs(f.engine, workspace: 1).isEmpty)
    }

    func testSupersededLayoutLeavesNoUnverifiedMarkBehindForANewerAcceptedOne() throws {
        let f = try fixture()
        var bumped = false
        f.trace.onWrite = {
            guard !bumped else { return }
            bumped = true
            f.engine.beginLayoutGeneration()
        }

        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)

        XCTAssertTrue(bumped)
        XCTAssertTrue(unverifiedIDs(f.engine, workspace: 1).isEmpty,
                      "a superseded generation does not get to mark a key a newer owner holds")
        // and nothing was rolled back over the newer operation
        XCTAssertEqual(f.trace.written.count, 1)
    }

    func testOverlappingOriginalsRestoreWithoutPublishingThemAsATiledLayout() throws {
        let f = try fixture()
        // the originals sit on top of each other, the way an untiled newcomer
        // and an incumbent do
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        let stacked = CGRect(x: usable.minX + 40, y: usable.minY + 40, width: 400, height: 300)
        for window in f.windows { f.trace.frames[window.windowID] = stacked }
        f.trace.rejectNextRead = true
        let before = f.tree.structuralFingerprint()

        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)

        XCTAssertEqual(f.engine.existingTree(forWorkspace: 1, screen: f.screen)?.structuralFingerprint(), before)
        for window in f.windows {
            XCTAssertEqual(f.trace.frames[window.windowID], stacked,
                           "every original goes back exactly where it was")
        }
    }

    /// a lone incumbent wider than the screen stays tiled, overflowing and
    /// unverified, pass after pass: dropping it would float the last tile
    func testALoneOverWideIncumbentStaysTiled() throws {
        let screen = MembershipHomeScreen()
        let window = HyprWindow(element: AXUIElementCreateApplication(99999), windowID: 901, ownerPID: 99999)
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        _ = engine.seedTree([window], onWorkspace: 1, screen: screen)
        let usable = engine.displayManager.cgRect(for: screen)
        trace.frames[901] = CGRect(x: usable.minX + 20, y: usable.minY + 20, width: 300, height: 300)
        trace.minSize[901] = CGSize(width: usable.width * 1.2, height: 0)

        for pass in 1...3 {
            let result = engine.tileWindows([window], onWorkspace: 1, screen: screen)
            XCTAssertEqual(engine.windowIDs(inTreeForWorkspace: 1, screen: screen), [901], "pass \(pass)")
            XCTAssertFalse(result.published, "pass \(pass)")
            XCTAssertTrue(result.droppedIDs.isEmpty, "pass \(pass)")
        }
        XCTAssertEqual(unverifiedIDs(engine, workspace: 1), [901])
    }

    // MARK: - who the failed admission stranded

    func testFailedAdmissionNamesTheInsertedNewcomerNotTheWindowThatRefused() throws {
        let f = try fixture()
        // the incumbent refuses its frame, the way Safari 21611 did while
        // 26016 was the window that had just opened
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        f.trace.minSize[f.windows[0].windowID] = CGSize(width: usable.width * 1.2, height: 0)

        // the pre-shape: a retile's re-ask would drop 901, which fits nowhere,
        // and tile the newcomer
        let result = f.engine.keepingPreShape {
            f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)
        }

        XCTAssertEqual(result.insertedIDs, [f.windows[2].windowID])
        XCTAssertEqual(result.failedInsertedIDs, [f.windows[2].windowID])
        XCTAssertFalse(result.published)
        XCTAssertNotNil(result.failure)
        XCTAssertFalse(result.publishedIDs.contains(f.windows[2].windowID))
    }

    func testFailedAdmissionKeepsTheIncumbentsMembershipAndRatios() throws {
        let f = try fixture()
        let before = f.tree.structuralFingerprint()
        f.trace.rejectNextRead = true

        let result = f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)

        let live = try XCTUnwrap(f.engine.existingTree(forWorkspace: 1, screen: f.screen))
        XCTAssertEqual(live.structuralFingerprint(), before)
        XCTAssertEqual(live.root.splitRatio, 0.6, accuracy: 0.0001)
        XCTAssertEqual(result.publishedIDs, Set(f.windows.prefix(2).map(\.windowID)))
        XCTAssertEqual(result.failedInsertedIDs, [f.windows[2].windowID])
    }

    func testAcceptedAdmissionStrandsNobody() throws {
        let f = try fixture()

        let result = f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)

        XCTAssertTrue(result.published)
        XCTAssertNil(result.failure)
        XCTAssertTrue(result.failedInsertedIDs.isEmpty)
        XCTAssertEqual(result.publishedIDs, Set(f.windows.map(\.windowID)))
    }

    func testAVerifiedRollbackReportsTheIncumbentsItPutBack() throws {
        let f = try fixture()
        f.trace.rejectNextRead = true

        let result = f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)

        XCTAssertTrue(result.restorationVerified)
        XCTAssertEqual(result.restoredIDs, Set(f.windows.map(\.windowID)))
    }

    // MARK: - the retry's minima bypass

    func testTheRetryHonoursWhatItsOwnAdmissionObserved() throws {
        let f = try fixture()
        let newcomer = f.windows[2]
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        // the newcomer refuses to shrink, so the admission fails and the
        // engine learns a bound from that very readback
        f.trace.minSize[newcomer.windowID] = CGSize(width: usable.width * 1.2, height: 0)

        let admission = f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)
        XCTAssertEqual(admission.failedInsertedIDs, [newcomer.windowID])
        XCTAssertEqual(f.engine.knownMinimumSizes[newcomer.windowID]?.provenance, .observed)

        // the app would accept the slot now, but the bound blocks the fit
        // check before a single setter can go out
        f.trace.minSize.removeValue(forKey: newcomer.windowID)
        let plain = f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)
        XCTAssertTrue(plain.insertedIDs.isEmpty, "the learned bound refuses the insert outright")
        XCTAssertFalse(f.engine.windowIDs(inTreeForWorkspace: 1, screen: f.screen).contains(newcomer.windowID))

        // the bound this admission itself observed passed the learning
        // guards, so the retry keeps it
        let retry = f.engine.retryAdmission(
            f.windows, onWorkspace: 1, screen: f.screen,
            bypassingMinimaBefore: [newcomer.windowID: admission.generation])
        XCTAssertTrue(retry.insertedIDs.isEmpty)
        XCTAssertEqual(retry.refusedIDs, [newcomer.windowID])
    }

    func testTheRetryStillIgnoresABoundOlderThanItsAdmission() throws {
        let f = try fixture()
        let newcomer = f.windows[2]
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        f.trace.minSize[newcomer.windowID] = CGSize(width: usable.width * 1.2, height: 0)

        let admission = f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)
        XCTAssertEqual(f.engine.knownMinimumSizes[newcomer.windowID]?.provenance, .observed)
        f.trace.minSize.removeValue(forKey: newcomer.windowID)

        // a later admission's reach covers this one, so the bound is the
        // possibly-stale kind the bypass exists for
        let retry = f.engine.retryAdmission(
            f.windows, onWorkspace: 1, screen: f.screen,
            bypassingMinimaBefore: [newcomer.windowID: admission.generation &+ 100])

        XCTAssertEqual(retry.insertedIDs, [newcomer.windowID])
        XCTAssertTrue(retry.published)
        XCTAssertTrue(retry.publishedIDs.contains(newcomer.windowID))
        XCTAssertNotNil(f.engine.knownMinimumSizes[newcomer.windowID],
                        "the bypass lasts one pass; it does not erase the memory")
    }

    func testStartupRetryRebuildsAfterLearningPortraitWindowWidths() {
        let screen = PortraitMembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        engine.maxSplitsPerMonitor[screen.localizedName] = 2
        let windows = (1...4).map { makeWindow(id: CGWindowID(59_000 + $0)) }
        let widths: [CGFloat] = [574, 528, 708, 640]
        let rect = engine.displayManager.cgRect(for: screen)
        for window in windows {
            window.observedMinSize = CGSize(width: 420, height: 300)
            window.minSizeProvenance = .seeded
            trace.frames[window.windowID] = rect
        }
        trace.failNextSizeWriteID = windows.last?.windowID

        let admission = engine.tileWindows(windows, onWorkspace: 1, screen: screen)
        XCTAssertFalse(admission.published)
        XCTAssertTrue(admission.publishedIDs.isEmpty)

        for (window, width) in zip(windows, widths) {
            trace.minSize[window.windowID] = CGSize(width: width, height: 300)
        }
        trace.requested = [:]
        trace.written = []
        var retryWrites = 0
        trace.onWrite = { retryWrites += 1 }
        let bypass = Dictionary(uniqueKeysWithValues: windows.map {
            ($0.windowID, admission.generation &+ 1)
        })

        let retry = engine.retryAdmission(windows, onWorkspace: 1, screen: screen,
                                          bypassingMinimaBefore: bypass,
                                          refusingImpossibleArrangements: true)

        XCTAssertTrue(retry.published,
                      "failure=\(String(describing: retry.failure)) minima=\(engine.knownMinimumSizes) requested=\(trace.requested) frames=\(trace.frames)")
        XCTAssertEqual(retry.publishedIDs, Set(windows.map(\.windowID)))
        XCTAssertTrue(retry.refusedIDs.isEmpty)
        // the candidate, the layout fit re-ask, its rollback, and the
        // retry's learned-fit pass. the re-ask chooses axes on observed
        // floors only, so the seeded 420 of the window that fit its first
        // slot does not steer them; that window refuses the re-ask's slot,
        // and the next pass knows its floor
        XCTAssertLessThanOrEqual(retryWrites, 48, "four batches of four windows, three setters each")
        XCTAssertEqual(Set(engine.windowIDs(inTreeForWorkspace: 1, screen: screen)),
                       Set(windows.map(\.windowID)))
        XCTAssertTrue(windows.allSatisfy { trace.requested[$0.windowID]?.width == 1064 })
    }

    /// First launch on one screen: every window is a newcomer, and two of
    /// them each need more than half the usable width beside anything else.
    /// The retry tiles the most windows that fit and refuses only the rest,
    /// so recovery floats one window instead of the whole workspace.
    private func startupRetry(bypassingAdmissionMinima: Bool)
        -> (retry: TilingEngine.AdmissionResult, engine: TilingEngine, screen: NSScreen, ids: [CGWindowID]) {
        let screen = MembershipHomeScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let windows = (1...4).map { makeWindow(id: CGWindowID(88_000 + $0)) }
        let rect = engine.displayManager.cgRect(for: screen)
        for window in windows { trace.frames[window.windowID] = rect }
        // the usable frame is 1904x1064: these two cannot share it side by
        // side or stacked, but either one fits beside the other two windows
        trace.minSize[windows[0].windowID] = CGSize(width: 1000, height: 700)
        trace.minSize[windows[1].windowID] = CGSize(width: 1000, height: 700)

        let admission = engine.tileWindows(windows, onWorkspace: 1, screen: screen)
        XCTAssertFalse(admission.published)
        XCTAssertTrue(admission.publishedIDs.isEmpty)

        let since = bypassingAdmissionMinima ? admission.generation &+ 1 : admission.generation
        let bypass = Dictionary(uniqueKeysWithValues: windows.map { ($0.windowID, since) })
        let retry = engine.retryAdmission(windows, onWorkspace: 1, screen: screen,
                                          bypassingMinimaBefore: bypass,
                                          refusingImpossibleArrangements: true)
        return (retry, engine, screen, windows.map(\.windowID))
    }

    func testAStartupRetryTilesEveryWindowThatFitsAndRefusesOnlyTheRest() {
        let (retry, engine, screen, ids) = startupRetry(bypassingAdmissionMinima: false)

        XCTAssertEqual(retry.refusedIDs.count, 1, "refused=\(retry.refusedIDs) failure=\(String(describing: retry.failure))")
        XCTAssertTrue(retry.refusedIDs.isSubset(of: [ids[0], ids[1]]), "one of the two wide windows")
        XCTAssertEqual(retry.publishedIDs, Set(ids).subtracting(retry.refusedIDs))
        XCTAssertEqual(Set(engine.windowIDs(inTreeForWorkspace: 1, screen: screen)), retry.publishedIDs)
    }

    func testAStartupRetryThatLearnsTheFloorsItselfStillTilesWhatFits() {
        // the retry ignores what the admission learned, so it has to find
        // the floors out again before it can choose
        let (retry, engine, screen, ids) = startupRetry(bypassingAdmissionMinima: true)

        XCTAssertEqual(retry.refusedIDs.count, 1, "refused=\(retry.refusedIDs) failure=\(String(describing: retry.failure))")
        XCTAssertTrue(retry.refusedIDs.isSubset(of: [ids[0], ids[1]]))
        XCTAssertEqual(retry.publishedIDs, Set(ids).subtracting(retry.refusedIDs))
        XCTAssertEqual(Set(engine.windowIDs(inTreeForWorkspace: 1, screen: screen)), retry.publishedIDs)
    }

    // MARK: - the Dia incident, 2026-11-15

    /// Messages left, Dia right, and a second Dia window opens. Dia refuses
    /// anything under 500x446 and nothing knew it yet. The admission split
    /// Dia's leaf top and bottom and learned the height; the retry split the
    /// same leaf side by side and learned the width; and the newcomer
    /// floated, although the leaf beside Messages had room for it.
    private struct DiaIncident {
        let engine: TilingEngine
        let trace: MembershipTrace
        let screen: NSScreen
        let messages: HyprWindow
        let dia: HyprWindow
        let newcomer: HyprWindow
        let admission: TilingEngine.AdmissionResult
    }

    private func diaIncident(bundleID: String? = nil) -> DiaIncident {
        let screen = DiaIncidentScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        engine.gapSize = 8
        engine.outerPadding = 8
        let messages = makeWindow(id: 46_001)
        let dia = makeWindow(id: 46_002)
        let newcomer = makeWindow(id: 46_003)
        dia.bundleID = bundleID
        newcomer.bundleID = bundleID
        let rect = engine.displayManager.cgRect(for: screen)
        trace.frames[messages.windowID] = rect
        trace.frames[dia.windowID] = rect
        let floor = CGSize(width: 500, height: 446)
        trace.minSize[dia.windowID] = floor
        trace.minSize[newcomer.windowID] = floor
        XCTAssertTrue(engine.tileWindows([messages, dia], onWorkspace: 1, screen: screen).published)
        XCTAssertEqual(trace.frames[dia.windowID]?.size, CGSize(width: 744, height: 835))
        trace.frames[newcomer.windowID] = CGRect(x: rect.minX + 14, y: rect.minY, width: 744, height: 835)

        let admission = engine.tileWindows([messages, dia, newcomer], onWorkspace: 1, screen: screen)
        return DiaIncident(engine: engine, trace: trace, screen: screen, messages: messages,
                           dia: dia, newcomer: newcomer, admission: admission)
    }

    func testARetryTilesTheNewcomerWhereTheMinimaItLearnedFitInsteadOfFloatingIt() throws {
        let f = diaIncident()
        XCTAssertFalse(f.admission.published)
        XCTAssertEqual(f.admission.failedInsertedIDs, [f.newcomer.windowID])

        let retry = f.engine.retryAdmission([f.messages, f.dia, f.newcomer], onWorkspace: 1, screen: f.screen,
                                            bypassingMinimaBefore: [f.newcomer.windowID: f.admission.generation],
                                            refusingImpossibleArrangements: true)

        XCTAssertTrue(retry.published, "failure=\(String(describing: retry.failure)) minima=\(f.engine.knownMinimumSizes)")
        XCTAssertEqual(retry.publishedIDs, [f.messages.windowID, f.dia.windowID, f.newcomer.windowID])
        XCTAssertTrue(retry.refusedIDs.isEmpty)
        let tree = try XCTUnwrap(f.engine.existingTree(forWorkspace: 1, screen: f.screen))
        let parent = try XCTUnwrap(tree.root.find(f.newcomer)?.parent)
        let siblingIDs = [parent.left?.window?.windowID, parent.right?.window?.windowID].compactMap { $0 }
        XCTAssertEqual(Set(siblingIDs), [f.messages.windowID, f.newcomer.windowID],
                       "the newcomer shares Messages' half")
        XCTAssertEqual(f.trace.frames[f.dia.windowID]?.size, CGSize(width: 744, height: 835))
        XCTAssertGreaterThanOrEqual(f.trace.frames[f.newcomer.windowID]?.height ?? 0, 446)
    }

    func testTheNextWindowOfTheAppGetsItsHintedFloorOnTheFirstWrite() throws {
        // the app's hint is pre-applied like an observed bound, so the third
        // Dia window is not asked for the 413.5 its sibling already refused
        let f = diaIncident(bundleID: "company.thebrowser.dia")
        let retry = f.engine.retryAdmission([f.messages, f.dia, f.newcomer], onWorkspace: 1, screen: f.screen,
                                            bypassingMinimaBefore: [f.newcomer.windowID: f.admission.generation],
                                            refusingImpossibleArrangements: true)
        XCTAssertTrue(retry.published)
        // the newcomer closes, and Messages has its half back
        XCTAssertTrue(f.engine.tileWindows([f.messages, f.dia], onWorkspace: 1, screen: f.screen).published)
        let third = makeWindow(id: 46_005)
        third.bundleID = "company.thebrowser.dia"
        let rect = f.engine.displayManager.cgRect(for: f.screen)
        f.trace.frames[third.windowID] = CGRect(x: rect.minX + 29, y: rect.minY + 14, width: 744, height: 835)
        f.trace.minSize[third.windowID] = CGSize(width: 500, height: 446)

        let result = f.engine.tileWindows([f.messages, f.dia, third], onWorkspace: 1, screen: f.screen)

        XCTAssertTrue(result.published, "failure=\(String(describing: result.failure))")
        XCTAssertEqual(f.engine.knownMinimumSizes[third.windowID]?.provenance, .appHint,
                       "accepted on the first write: no refusal taught it anything")
        XCTAssertGreaterThanOrEqual(f.trace.requested[third.windowID]?.height ?? 0, 446)
    }

    func testTheFitChecksAfterAFailedRetryJudgeThePassOrderNotTheListedOrder() {
        // both checks take the pass's order, so the newcomer given up on does
        // not change with the order the window server lists the windows in
        func refused(reversed: Bool) -> Set<CGWindowID> {
            let screen = MembershipHomeScreen()
            let trace = MembershipTrace()
            let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                      frameSizingIOFactory: { _, generation in trace.io(generation) })
            var windows = (1...4).map { makeWindow(id: CGWindowID(88_200 + $0)) }
            let rect = engine.displayManager.cgRect(for: screen)
            for window in windows { trace.frames[window.windowID] = rect }
            trace.minSize[windows[0].windowID] = CGSize(width: 1000, height: 700)
            trace.minSize[windows[1].windowID] = CGSize(width: 1000, height: 700)
            if reversed { windows.reverse() }
            let admission = engine.tileWindows(windows, onWorkspace: 1, screen: screen)
            let bypass = Dictionary(uniqueKeysWithValues: windows.map { ($0.windowID, admission.generation &+ 1) })
            return engine.retryAdmission(windows, onWorkspace: 1, screen: screen,
                                         bypassingMinimaBefore: bypass,
                                         refusingImpossibleArrangements: true).refusedIDs
        }

        XCTAssertEqual(refused(reversed: true), refused(reversed: false))
    }

    func testStartupRecoveryFloatsOnlyTheWindowThatDoesNotFit() {
        let screen = MembershipHomeScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let windows = (1...4).map { makeWindow(id: CGWindowID(88_100 + $0)) }
        let rect = engine.displayManager.cgRect(for: screen)
        for window in windows { trace.frames[window.windowID] = rect }
        trace.minSize[windows[0].windowID] = CGSize(width: 1000, height: 700)
        trace.minSize[windows[1].windowID] = CGSize(width: 1000, height: 700)

        let recovery = AdmissionRecovery()
        var scheduled: [() -> Void] = []
        var floated: [CGWindowID] = []
        recovery.schedule = { _, body in scheduled.append(body) }
        recovery.workspaceFor = { _ in 1 }
        recovery.homeScreenForWorkspace = { _ in screen }
        recovery.isWorkspaceVisible = { _ in true }
        recovery.isFloating = { floated.contains($0) }
        recovery.liveWindow = { id in windows.first { $0.windowID == id } }
        recovery.isReadable = { _ in true }
        func tileable() -> [HyprWindow] {
            windows.map { $0.isFloating = floated.contains($0.windowID); return $0 }
        }
        recovery.attempt = { workspace, screen, bypass, keepOnTimeout in
            let result = engine.retryAdmission(tileable(), onWorkspace: workspace, screen: screen,
                                               bypassingMinimaBefore: bypass,
                                               refusingImpossibleArrangements: true,
                                               keepingUnverifiedOnTimeout: keepOnTimeout)
            return AdmissionRecovery.AttemptResult(placed: result.publishedIDs.intersection(bypass.keys),
                                                   failure: result.failure, admission: result)
        }
        recovery.floatInPlace = { window, _ in floated.append(window.windowID) }
        recovery.retileAfterFallback = { workspace, screen in
            let result = engine.tileWindows(tileable(), onWorkspace: workspace, screen: screen)
            return Set(tileable().filter { !$0.isFloating && !result.publishedIDs.contains($0.windowID) }
                .map(\.windowID))
        }

        recovery.note(engine.tileWindows(windows, onWorkspace: 1, screen: screen))
        XCTAssertEqual(recovery.pendingWindowIDs, Set(windows.map(\.windowID)))
        while !scheduled.isEmpty {
            let pending = scheduled
            scheduled = []
            pending.forEach { $0() }
        }

        XCTAssertEqual(floated.count, 1, "floated \(floated)")
        XCTAssertEqual(Set(engine.windowIDs(inTreeForWorkspace: 1, screen: screen)),
                       Set(windows.map(\.windowID)).subtracting(floated))
        XCTAssertTrue(recovery.pendingWindowIDs.isEmpty)
    }

    /// The Outlook thrash: two tenants whose learned floors cannot both sit
    /// on one screen. The admission probes and learns; the retry has nothing
    /// left to find out, so it must not probe again.
    func testARetryWithNothingNewToLearnResolvesWithoutWriting() {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let tenant = makeWindow(id: 32513)
        let newcomer = makeWindow(id: 32836)
        let rect = engine.displayManager.cgRect(for: screen)
        trace.frames[tenant.windowID] = rect
        trace.frames[newcomer.windowID] = rect
        XCTAssertTrue(engine.tileWindows([tenant], onWorkspace: 1, screen: screen).published)
        // the newcomer is wider than the whole usable frame
        trace.minSize[tenant.windowID] = CGSize(width: 900, height: 600)
        trace.minSize[newcomer.windowID] = CGSize(width: 1700, height: 600)
        var writes = 0
        trace.onWrite = { writes += 1 }

        let admission = engine.tileWindows([tenant, newcomer], onWorkspace: 1, screen: screen)
        XCTAssertEqual(admission.strandedIDs, [newcomer.windowID])
        XCTAssertEqual(engine.knownMinimumSizes[newcomer.windowID]?.size.width, 1700)
        XCTAssertEqual(engine.knownMinimumSizes[tenant.windowID]?.size.width, 900)
        XCTAssertGreaterThan(writes, 0, "the admission is where the probing belongs")
        writes = 0

        let retry = engine.retryAdmission([tenant, newcomer], onWorkspace: 1, screen: screen,
                                          bypassingMinimaBefore: [newcomer.windowID: admission.generation],
                                          refusingImpossibleArrangements: true)

        XCTAssertEqual(writes, 0, "both floors are known, so the arrangement is refused pre-write")
        XCTAssertEqual(retry.refusedIDs, [newcomer.windowID])
        XCTAssertEqual(retry.publishedIDs, [tenant.windowID])
        XCTAssertTrue(retry.insertedIDs.isEmpty)
    }

    /// Most retiles are over a key nothing changed on. The second pass over
    /// the same members reads the frames it captured, accepts them, and
    /// writes nothing; the key stays verified.
    func testARetileOverUnchangedMembersWritesNothingAndStaysVerified() {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let windows = [makeWindow(id: 32901), makeWindow(id: 32902)]
        let rect = engine.displayManager.cgRect(for: screen)
        for w in windows { trace.frames[w.windowID] = rect }
        XCTAssertTrue(engine.tileWindows(windows, onWorkspace: 1, screen: screen).published)
        XCTAssertEqual(trace.written, Set(windows.map(\.windowID)))
        trace.written = []

        let again = engine.tileWindows(windows, onWorkspace: 1, screen: screen)

        XCTAssertTrue(again.published, "failure=\(String(describing: again.failure))")
        XCTAssertTrue(trace.written.isEmpty, "the capture was the readback: \(trace.written)")
        XCTAssertTrue(engine.unverifiedLayouts.isEmpty)
        XCTAssertEqual(Set(engine.windowIDs(inTreeForWorkspace: 1, screen: screen)),
                       Set(windows.map(\.windowID)))
    }

    /// the fit check judges the arrangement the pass would produce, and the
    /// pass keeps a held member's leaf; a check that dropped it accepted a
    /// newcomer into a slot the pass then could not give it
    func testTheFitCheckKeepsAHeldMembersLeaf() {
        let screen = MembershipTestScreen()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }))
        let tenant = makeWindow(id: 32951)
        let held = makeWindow(id: 32952)
        _ = engine.seedTree([tenant, held], onWorkspace: 1, screen: screen)
        // side by side at 796 by 1000 each, and neither leaf can be split
        // for a third either way: both floors need 700 on both axes. with
        // the held member's leaf dropped the tenant would have the whole
        // width to share
        for w in [tenant, held] {
            w.observedMinSize = CGSize(width: 700, height: 700)
            w.minSizeProvenance = .observed
        }
        // and the newcomer needs room of its own, or a sliver beside the
        // tenant would do for it
        let newcomer = makeWindow(id: 32953)
        newcomer.observedMinSize = CGSize(width: 400, height: 400)
        newcomer.minSizeProvenance = .observed
        engine.primeMinimumSizes([tenant, held, newcomer])

        XCTAssertEqual(engine.projectedAdmissionOutlook([tenant, newcomer], incoming: [newcomer.windowID],
                                                        onWorkspace: 1, screen: screen), .fits,
                       "without the hold the absent member's slot is free")
        engine.heldWindowIDsSource = { [held.windowID] }
        let withHold = engine.projectedAdmissionOutlook([tenant, newcomer], incoming: [newcomer.windowID],
                                                        onWorkspace: 1, screen: screen)
        XCTAssertNotEqual(withHold, .fits, "the held member keeps its leaf, and its floor leaves no room")
    }

    /// The second Outlook window. The first one taught the engine a floor
    /// no slot on this screen can hold; the second must not have to prove it
    /// again with its own visible resize.
    func testASecondWindowOfARefusedAppIsJudgedBeforeAnyWriteOfItsOwn() {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let tenant = makeWindow(id: 32513)
        let first = makeWindow(id: 32836)
        first.bundleID = "com.microsoft.Outlook"
        let rect = engine.displayManager.cgRect(for: screen)
        for w in [tenant, first] { trace.frames[w.windowID] = rect }
        XCTAssertTrue(engine.tileWindows([tenant], onWorkspace: 1, screen: screen).published)
        trace.minSize[tenant.windowID] = CGSize(width: 620, height: 600)
        trace.minSize[first.windowID] = CGSize(width: 1700, height: 600)

        let admission = engine.tileWindows([tenant, first], onWorkspace: 1, screen: screen)
        XCTAssertEqual(admission.strandedIDs, [first.windowID])

        // the first one floats; a second window of the same app opens
        let second = makeWindow(id: 32850)
        second.bundleID = "com.microsoft.Outlook"
        trace.frames[second.windowID] = rect
        trace.minSize[second.windowID] = CGSize(width: 1700, height: 600)
        trace.written = []

        let result = engine.tileWindows([tenant, second], onWorkspace: 1, screen: screen)

        XCTAssertEqual(result.refusedIDs, [second.windowID])
        XCTAssertFalse(trace.written.contains(second.windowID),
                       "the app already told us its floor through its other window")
        XCTAssertEqual(engine.knownMinimumSizes[second.windowID]?.size.width, 1700)
        XCTAssertEqual(engine.knownMinimumSizes[second.windowID]?.provenance, .appHint)
    }

    /// A real hint: one Safari window refused `floor` points of width, so
    /// the app's hint is that floor and the next window of that app starts
    /// from it. The next window has no floor of its own — the hint is the
    /// only thing that can refuse it.
    private func safariHint(floor: CGFloat = 900, tenantFloor: CGFloat = 700)
    -> (engine: TilingEngine, screen: NSScreen, trace: MembershipTrace,
        tenant: HyprWindow, second: HyprWindow) {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let tenant = makeWindow(id: 32601)
        let first = makeWindow(id: 32602)
        first.bundleID = "com.apple.Safari"
        let rect = engine.displayManager.cgRect(for: screen)
        for w in [tenant, first] { trace.frames[w.windowID] = rect }
        engine.tileWindows([tenant], onWorkspace: 1, screen: screen)
        if tenantFloor > 0 {
            trace.minSize[tenant.windowID] = CGSize(width: tenantFloor, height: 600)
        }
        trace.minSize[first.windowID] = CGSize(width: floor, height: 600)
        engine.tileWindows([tenant, first], onWorkspace: 1, screen: screen)
        XCTAssertEqual(engine.knownMinimumSizes[first.windowID]?.size.width, floor,
                       "the first window's refusal is what makes the hint")

        let second = makeWindow(id: 32603)
        second.bundleID = "com.apple.Safari"
        trace.frames[second.windowID] = rect
        trace.written = []
        return (engine, screen, trace, tenant, second)
    }

    func testAnAppHintDoesNotRefuseAWindowTheSlotIsBigEnoughFor() {
        let f = safariHint()

        // ws2 holds nothing, so the slot is the whole 1584 pt usable width
        let result = f.engine.tileWindows([f.second], onWorkspace: 2, screen: f.screen)

        XCTAssertTrue(result.refusedIDs.isEmpty, "900 fits in 1584")
        XCTAssertTrue(result.publishedIDs.contains(f.second.windowID))
        XCTAssertEqual(f.engine.knownMinimumSizes[f.second.windowID]?.provenance, .appHint)
    }

    func testAnAppHintRefusesAWindowTheSlotIsTooSmallForWithoutWriting() {
        let f = safariHint(floor: 1700)

        // the app has already reported a floor wider than the whole screen
        let result = f.engine.tileWindows([f.tenant, f.second], onWorkspace: 1, screen: f.screen)

        XCTAssertEqual(result.refusedIDs, [f.second.windowID])
        XCTAssertFalse(f.trace.written.contains(f.second.windowID),
                       "the app already told us its floor through its other window")
    }

    func testAnExplicitFloatToTileProbesPastTheAppHint() {
        // 1700 is wider than the whole 1584 pt usable frame, so no
        // arrangement can hold the hint and the ordinary pass has no way in
        let f = safariHint(floor: 1700, tenantFloor: 0)
        let refused = f.engine.tileWindows([f.tenant, f.second], onWorkspace: 1, screen: f.screen)
        XCTAssertEqual(refused.refusedIDs, [f.second.windowID])
        XCTAssertFalse(f.trace.written.contains(f.second.windowID))
        f.trace.written = []

        // the user asks by hand. the hint is another window's evidence, so
        // this attempt sets it aside and asks the app itself
        let forced = f.engine.forceInsertWindow(f.second, toWorkspace: 1, on: f.screen,
                                                bypassingLearnedMinima: true)

        XCTAssertEqual(forced, .inserted)
        XCTAssertTrue(f.trace.written.contains(f.second.windowID), "one real attempt runs")
        let entry = f.engine.knownMinimumSizes[f.second.windowID]
        XCTAssertEqual(entry?.provenance, .observed,
                       "the window's own measurement replaces the hint")
        XCTAssertEqual(entry?.size.width, 788, "at the size it actually took")
    }

    func testARetryJudgesItsNewcomerAgainstTheTreeNotTheHeldWindowsBesideIt() {
        let screen = MembershipTestScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }),
                                  frameSizingIOFactory: { _, generation in trace.io(generation) })
        let tenant = makeWindow(id: 32701)
        let held = makeWindow(id: 32702)
        let newcomer = makeWindow(id: 32703)
        let rect = engine.displayManager.cgRect(for: screen)
        for w in [tenant, held, newcomer] { trace.frames[w.windowID] = rect }
        XCTAssertTrue(engine.tileWindows([tenant], onWorkspace: 1, screen: screen).published)
        // a held window: assigned to the workspace, in no tree, and with a
        // floor no slot here can hold
        held.observedMinSize = CGSize(width: 1700, height: 1100)
        held.minSizeProvenance = .observed
        engine.primeMinimumSizes([held])

        let retry = engine.retryAdmission([tenant, held, newcomer], onWorkspace: 1, screen: screen,
                                          bypassingMinimaBefore: [newcomer.windowID: 999],
                                          refusingImpossibleArrangements: true)

        XCTAssertTrue(retry.publishedIDs.contains(newcomer.windowID),
                      "the newcomer fits beside the tenant; the held window is not its problem")
        XCTAssertFalse(retry.publishedIDs.contains(held.windowID))
    }

    func testTheBypassLeavesEveryOtherWindowsMinimumAlone() throws {
        let f = try fixture()
        let newcomer = f.windows[2]
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        f.trace.minSize[f.windows[0].windowID] = CGSize(width: usable.width * 1.2, height: 0)

        let admission = f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)
        let incumbentBound = f.engine.knownMinimumSizes[f.windows[0].windowID]
        XCTAssertEqual(incumbentBound?.provenance, .observed)

        _ = f.engine.retryAdmission(
            f.windows, onWorkspace: 1, screen: f.screen,
            bypassingMinimaBefore: [newcomer.windowID: admission.generation &+ 100])

        XCTAssertEqual(f.engine.knownMinimumSizes[f.windows[0].windowID]?.provenance, .observed)
    }

    // MARK: - explicit revalidation of learned minima

    /// A newcomer whose learned bound is stale: the app refused once, the
    /// engine wrote the bound down, and the app would take the slot now.
    private func staleNewcomerBound(_ f: (engine: TilingEngine, tree: BSPTree, windows: [HyprWindow], screen: NSScreen, trace: MembershipTrace)) -> HyprWindow {
        let newcomer = f.windows[2]
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        f.trace.minSize[newcomer.windowID] = CGSize(width: usable.width * 1.2, height: 0)
        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)
        f.trace.minSize.removeValue(forKey: newcomer.windowID)
        return newcomer
    }

    func testAStaleNewcomerBoundReadsAsRevalidatable() throws {
        let f = try fixture()
        let newcomer = staleNewcomerBound(f)
        XCTAssertEqual(f.engine.knownMinimumSizes[newcomer.windowID]?.provenance, .observed)

        let outlook = f.engine.admissionOutlook(newcomer, onWorkspace: 1, screen: f.screen)

        guard case let .revalidatable(refusals) = outlook else {
            return XCTFail("expected a revalidatable refusal, got \(outlook)")
        }
        XCTAssertFalse(refusals.isEmpty)
        XCTAssertTrue(refusals.contains { $0.source == .learned },
                      "the bound the app refused is what said no")
        XCTAssertTrue(refusals.allSatisfy { $0.incoming == newcomer.windowID })
    }

    func testAStaleIncumbentBoundIsBypassedForTheNewcomersSake() throws {
        let f = try fixture()
        let newcomer = f.windows[2]
        let incumbent = f.windows[0]
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        // the incumbents are what refuse, the way 21611 refused while 26016 was
        // the window trying to get in. both leaves, or the newcomer simply
        // takes the unconstrained one
        for window in f.windows.prefix(2) {
            f.trace.minSize[window.windowID] = CGSize(width: usable.width * 1.2, height: 0)
        }
        // the pre-shape: a retile's re-ask would drop both incumbents, which
        // fit nowhere, and the newcomer would have nothing to argue with
        _ = f.engine.keepingPreShape { f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen) }
        XCTAssertEqual(f.engine.knownMinimumSizes[incumbent.windowID]?.provenance, .observed)
        XCTAssertNil(f.engine.knownMinimumSizes[newcomer.windowID],
                     "the newcomer's own memory is empty; only the incumbents refused")
        for window in f.windows.prefix(2) { f.trace.minSize.removeValue(forKey: window.windowID) }

        let outlook = f.engine.admissionOutlook(newcomer, onWorkspace: 1, screen: f.screen)

        guard case let .revalidatable(refusals) = outlook else {
            return XCTFail("expected a revalidatable refusal, got \(outlook)")
        }
        XCTAssertTrue(refusals.contains { $0.tenant == incumbent.windowID && $0.source == .learned })
    }

    func testAnAcceptedRevalidationTilesTheWindowAndLowersTheBound() throws {
        let f = try fixture()
        let newcomer = staleNewcomerBound(f)
        let before = try XCTUnwrap(f.engine.knownMinimumSizes[newcomer.windowID]).size

        let result = f.engine.revalidateAdmission(f.windows, incoming: [newcomer.windowID],
                                                  onWorkspace: 1, screen: f.screen)

        XCTAssertTrue(result.published)
        XCTAssertTrue(result.publishedIDs.contains(newcomer.windowID))
        let after = try XCTUnwrap(f.engine.knownMinimumSizes[newcomer.windowID]).size
        XCTAssertLessThan(after.width, before.width,
                          "the accepted readback lowers the bound it disproved")
    }

    func testATrueLargeMinimumIsRefusedAndKeepsItsEvidenceExactly() throws {
        let f = try fixture()
        let newcomer = f.windows[2]
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        // the app really will not shrink, and still will not on the retry
        f.trace.minSize[newcomer.windowID] = CGSize(width: usable.width * 1.2, height: 0)
        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)
        let learned = try XCTUnwrap(f.engine.knownMinimumSizes[newcomer.windowID])
        let before = f.engine.windowIDs(inTreeForWorkspace: 1, screen: f.screen)

        let result = f.engine.revalidateAdmission(f.windows, incoming: [newcomer.windowID],
                                                  onWorkspace: 1, screen: f.screen)

        XCTAssertFalse(result.published)
        XCTAssertFalse(result.publishedIDs.contains(newcomer.windowID))
        XCTAssertEqual(f.engine.windowIDs(inTreeForWorkspace: 1, screen: f.screen), before,
                       "a refused attempt publishes nothing")
        XCTAssertEqual(f.engine.knownMinimumSizes[newcomer.windowID], learned,
                       "previous evidence is preserved exactly")
    }

    func testARefusedRevalidationStillRaisesABoundTheAppRefusedAgain() throws {
        let f = try fixture()
        let newcomer = f.windows[2]
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        f.trace.minSize[newcomer.windowID] = CGSize(width: usable.width * 1.2, height: 0)
        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)
        let learned = try XCTUnwrap(f.engine.knownMinimumSizes[newcomer.windowID])
        // the app refuses the attempt, and from higher up than last time
        f.trace.minSize[newcomer.windowID] = CGSize(width: usable.width * 1.2 + 200, height: 0)

        let result = f.engine.revalidateAdmission(f.windows, incoming: [newcomer.windowID],
                                                  onWorkspace: 1, screen: f.screen)

        XCTAssertFalse(result.published)
        let after = try XCTUnwrap(f.engine.knownMinimumSizes[newcomer.windowID])
        XCTAssertEqual(after.provenance, .observed)
        XCTAssertGreaterThan(after.size.width, learned.size.width,
                             "a refusal the learning guards let through is new evidence,"
                             + " not the bound the attempt set aside")
    }

    func testABoundTheMemoryNeverTookIsNamedSeededNotStructural() throws {
        let f = try fixture()
        let newcomer = f.windows[2]
        // an app-declared minimum priming refuses: above usableMinSizeMaxPx,
        // so no entry is written and the fit check reads the window's own
        newcomer.observedMinSize = CGSize(width: TilingConfig.usableMinSizeMaxPx + 1000, height: 0)
        newcomer.minSizeProvenance = .seeded

        let outlook = f.engine.admissionOutlook(newcomer, onWorkspace: 1, screen: f.screen)

        XCTAssertNil(f.engine.knownMinimumSizes[newcomer.windowID],
                     "the memory refused the value, so there is no entry to read provenance off")
        guard case let .refused(refusals) = outlook else {
            return XCTFail("expected a refusal, got \(outlook)")
        }
        XCTAssertFalse(refusals.isEmpty)
        XCTAssertTrue(refusals.contains { $0.source == .seeded },
                      "the app's own declared minimum is what said no")
        XCTAssertFalse(refusals.contains { $0.source == .structural },
                       "nothing here is a slot too small for the gap alone")
    }

    func testTheBypassIsSpentOnTheOneAttemptItWraps() throws {
        let f = try fixture()
        let newcomer = f.windows[2]
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        f.trace.minSize[newcomer.windowID] = CGSize(width: usable.width * 1.2, height: 0)
        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)

        // the attempt is refused, so nothing was disproved and nothing lowered
        f.engine.revalidateAdmission(f.windows, incoming: [newcomer.windowID],
                                     onWorkspace: 1, screen: f.screen)

        // the app would take it now, but the ordinary pass still honours the
        // bound: an explicit request buys one attempt, not a standing licence
        f.trace.minSize.removeValue(forKey: newcomer.windowID)
        let ordinary = f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)
        XCTAssertTrue(ordinary.insertedIDs.isEmpty)
        XCTAssertEqual(f.engine.knownMinimumSizes[newcomer.windowID]?.provenance, .observed)
    }

    func testAStructuralRefusalSurvivesTheBypassAndWritesNothing() throws {
        let f = try fixture()
        f.engine.maxSplitsPerMonitor = [f.screen.localizedName: 1]
        var writes = 0
        f.trace.onWrite = { writes += 1 }

        let outlook = f.engine.admissionOutlook(f.windows[2], onWorkspace: 1, screen: f.screen)

        guard case let .refused(refusals) = outlook else {
            return XCTFail("expected a structural refusal, got \(outlook)")
        }
        XCTAssertFalse(refusals.isEmpty)
        XCTAssertTrue(refusals.allSatisfy { $0.source == .structural })
        XCTAssertTrue(refusals.allSatisfy { $0.axis == "depth" })
        XCTAssertEqual(writes, 0, "a structural refusal never touches the screen")
    }

    func testASeededHintSurvivesTheBypassAndIsNamedAsASeededRefusal() throws {
        let f = try fixture()
        let newcomer = f.windows[2]
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        newcomer.observedMinSize = CGSize(width: usable.width * 1.2, height: 0)
        newcomer.minSizeProvenance = .seeded

        let outlook = f.engine.admissionOutlook(newcomer, onWorkspace: 1, screen: f.screen)

        guard case let .refused(refusals) = outlook else {
            return XCTFail("expected a refusal, got \(outlook)")
        }
        XCTAssertTrue(refusals.contains { $0.source == .seeded },
                      "a hint nothing has tested is not a learned bound")
    }

    func testAWindowThatFitsNeedsNoRevalidation() throws {
        let f = try fixture()
        var writes = 0
        f.trace.onWrite = { writes += 1 }

        XCTAssertEqual(f.engine.admissionOutlook(f.windows[2], onWorkspace: 1, screen: f.screen),
                       .fits)
        XCTAssertEqual(writes, 0)
    }

    func testTheOutlookLeavesTheMemoryAndTheTreeAlone() throws {
        let f = try fixture()
        let newcomer = staleNewcomerBound(f)
        let memory = f.engine.knownMinimumSizes
        let before = try XCTUnwrap(f.engine.existingTree(forWorkspace: 1, screen: f.screen))
            .structuralFingerprint()

        _ = f.engine.admissionOutlook(newcomer, onWorkspace: 1, screen: f.screen)

        XCTAssertEqual(f.engine.knownMinimumSizes, memory)
        XCTAssertEqual(f.engine.existingTree(forWorkspace: 1, screen: f.screen)?.structuralFingerprint(),
                       before)
    }

    // MARK: - a structural no-fit is reported, never routed

    func testABypassedPassReportsAStructuralNoFitInsteadOfRoutingIt() throws {
        let f = try fixture()
        f.engine.maxSplitsPerMonitor = [f.screen.localizedName: 1]
        let newcomer = f.windows[2]

        let ordinary = f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)
        XCTAssertEqual(ordinary.refusedIDs, [newcomer.windowID])

        let revalidated = f.engine.revalidateAdmission(f.windows, incoming: [newcomer.windowID],
                                                       onWorkspace: 1, screen: f.screen)

        XCTAssertEqual(revalidated.refusedIDs, [newcomer.windowID])
        XCTAssertEqual(revalidated.strandedIDs, [newcomer.windowID],
                       "the caller finishes it instead")
    }

    func testAFitProbeRunInsideABypassedPassStillSeesTheRealBound() throws {
        let f = try fixture()
        let newcomer = staleNewcomerBound(f)
        let incumbent = f.windows[0]
        var probed: Bool?
        f.trace.onWrite = {
            guard probed == nil else { return }
            // the shape projectedAdmissionOutlook asks in: the destination's tenants
            // plus the window, on a workspace with no tree of its own
            probed = f.engine.canFitWindows([incumbent, newcomer], onWorkspace: 9, screen: f.screen)
        }

        f.engine.revalidateAdmission(f.windows, incoming: [newcomer.windowID],
                                     onWorkspace: 1, screen: f.screen)

        XCTAssertEqual(probed, false,
                       "the probe answers on the memory as it stands, not on a bypass"
                       + " belonging to the pass it happened to run inside")
    }

    func testAWindowTheRequestNeverNamedIsJudgedAndRoutedByTheOrdinaryRules() throws {
        let f = try fixture()
        let asked = staleNewcomerBound(f)
        // a second newcomer turns up on the same workspace. the request was
        // never about it, so this pass must not lend it the tenants' bypass
        let bystander = makeWindow(id: 977)
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        f.trace.frames[bystander.windowID] = CGRect(x: usable.minX + 500, y: usable.minY + 20,
                                                    width: 120, height: 120)
        bystander.observedMinSize = CGSize(width: usable.width * 1.2, height: 0)
        bystander.minSizeProvenance = .observed
        f.engine.primeMinimumSizes([bystander])

        let result = f.engine.revalidateAdmission(f.windows + [bystander],
                                                  incoming: [asked.windowID],
                                                  onWorkspace: 1, screen: f.screen)

        XCTAssertFalse(result.insertedIDs.contains(bystander.windowID),
                       "its own learned bound still refuses it")
        XCTAssertTrue(result.refusedIDs.contains(bystander.windowID))
    }

    func testARefusedRevalidationPutsTheIncumbentsBackWhenTheNewcomerCameFromElsewhere() throws {
        let f = try fixture()
        let newcomer = f.windows[2]
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        // the window is standing somewhere this screen's usable rect does not
        // cover, the way a window being moved from another screen is
        let offScreen = CGRect(x: usable.maxX + 400, y: usable.minY + 20, width: 120, height: 120)
        f.trace.frames[newcomer.windowID] = offScreen
        let incumbentOriginals = f.windows.prefix(2).map { f.trace.frames[$0.windowID] }
        f.trace.rejectNextRead = true

        let result = f.engine.revalidateAdmission(f.windows, incoming: [newcomer.windowID],
                                                  onWorkspace: 1, screen: f.screen,
                                                  restorationReach: offScreen)

        XCTAssertFalse(result.published)
        XCTAssertTrue(result.restorationVerified,
                      "the rollback can reach both screens, so it runs and verifies")
        XCTAssertEqual(f.windows.prefix(2).map { f.trace.frames[$0.windowID] }, incumbentOriginals,
                       "the incumbents are back on their originals, not the failed candidate")
        XCTAssertEqual(f.trace.frames[newcomer.windowID], offScreen,
                       "and the newcomer is back where it came from")
    }

    func testWithoutTheReachTheRollbackLeavesTheNewcomerOnTheDestination() throws {
        let f = try fixture()
        let newcomer = f.windows[2]
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        let offScreen = CGRect(x: usable.maxX + 400, y: usable.minY + 20, width: 120, height: 120)
        f.trace.frames[newcomer.windowID] = offScreen
        let incumbentOriginals = f.windows.prefix(2).map { f.trace.frames[$0.windowID] }
        f.trace.rejectNextRead = true

        let result = f.engine.revalidateAdmission(f.windows, incoming: [newcomer.windowID],
                                                  onWorkspace: 1, screen: f.screen)

        XCTAssertFalse(result.published)
        XCTAssertEqual(result.restoredIDs, Set(f.windows.prefix(2).map(\.windowID)),
                       "the incumbents still go back")
        XCTAssertEqual(f.windows.prefix(2).map { f.trace.frames[$0.windowID] }, incumbentOriginals)
        XCTAssertNotEqual(f.trace.frames[newcomer.windowID], offScreen,
                          "but the newcomer is not taken home — that is what the reach is for")
        XCTAssertTrue(usable.contains(try XCTUnwrap(f.trace.frames[newcomer.windowID])))
    }

    // MARK: - clearing the mark

    func testTheMarkClearsWhenEveryAttemptOnTheKeyRestoredItsOriginals() throws {
        let f = try fixture()
        f.trace.rejectNextRead = true
        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)
        XCTAssertFalse(unverifiedIDs(f.engine, workspace: 1).isEmpty)

        XCTAssertTrue(f.engine.clearUnverifiedGeometry(forWorkspace: 1, screen: f.screen))
        XCTAssertTrue(unverifiedIDs(f.engine, workspace: 1).isEmpty)
    }

    func testTheMarkStandsOnceAnyAttemptOnTheKeyFailedToRestore() throws {
        let f = try fixture()
        // originals parked off the usable frame: no rollback runs at all, so
        // the incumbents are left on the candidate's frames
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        let parked = CGRect(x: usable.maxX + 200, y: usable.minY + 20, width: 120, height: 120)
        for window in f.windows { f.trace.frames[window.windowID] = parked }
        f.trace.rejectReadsFor = [f.windows[1].windowID]
        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)
        XCTAssertFalse(unverifiedIDs(f.engine, workspace: 1).isEmpty)

        XCTAssertFalse(f.engine.clearUnverifiedGeometry(forWorkspace: 1, screen: f.screen))
        XCTAssertFalse(unverifiedIDs(f.engine, workspace: 1).isEmpty,
                       "nobody knows where the incumbents are, so the key keeps its mark")
    }

    func testALaterVerifiedRollbackDoesNotRedeemAnEarlierFailedOne() throws {
        let f = try fixture()
        // first attempt: originals parked, so nothing is restored
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        let parked = CGRect(x: usable.maxX + 200, y: usable.minY + 20, width: 120, height: 120)
        for window in f.windows { f.trace.frames[window.windowID] = parked }
        f.trace.rejectReadsFor = [f.windows[1].windowID]
        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)

        // second attempt: the originals are on screen now and the rollback
        // verifies — but it restored the frames the first attempt left, not
        // the ones the tree describes
        f.trace.rejectReadsFor = []
        for (index, window) in f.windows.enumerated() {
            f.trace.frames[window.windowID] = CGRect(x: usable.minX + 20 + CGFloat(index) * 150,
                                                     y: usable.minY + 20, width: 120, height: 120)
        }
        f.trace.forgetWrites()
        f.trace.rejectNextRead = true
        let second = f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)

        XCTAssertTrue(second.restorationVerified,
                      "pass 2's rollback has to verify or this proves nothing")
        XCTAssertFalse(f.engine.clearUnverifiedGeometry(forWorkspace: 1, screen: f.screen))
        XCTAssertFalse(unverifiedIDs(f.engine, workspace: 1).isEmpty)
    }

    func testAnAcceptedLayoutStillClearsTheMarkAfterAFailedRollback() throws {
        let f = try fixture()
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        let parked = CGRect(x: usable.maxX + 200, y: usable.minY + 20, width: 120, height: 120)
        for window in f.windows { f.trace.frames[window.windowID] = parked }
        f.trace.rejectReadsFor = [f.windows[1].windowID]
        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)
        XCTAssertFalse(f.engine.clearUnverifiedGeometry(forWorkspace: 1, screen: f.screen))

        f.trace.rejectReadsFor = []
        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)

        XCTAssertTrue(unverifiedIDs(f.engine, workspace: 1).isEmpty,
                      "fresh verified geometry is the one thing that redeems a key")
    }

    private func unverifiedIDs(_ engine: TilingEngine, workspace: Int) -> Set<CGWindowID> {
        engine.unverifiedLayouts.filter { $0.workspace == workspace }
            .reduce(into: Set<CGWindowID>()) { $0.formUnion($1.windowIDs) }
    }

    func testDegradedLayoutWithoutWritesKeepsPriorMembership() throws {
        let f = try fixture()
        // no capture for the new window, so the transaction gives up before
        // any AX write happens
        f.trace.frames.removeValue(forKey: f.windows[2].windowID)
        let before = f.tree.structuralFingerprint()
        var writes = 0
        f.trace.onWrite = { writes += 1 }

        f.engine.tileWindows(f.windows, onWorkspace: 1, screen: f.screen)

        XCTAssertEqual(writes, 0)
        XCTAssertEqual(f.engine.existingTree(forWorkspace: 1, screen: f.screen)?.structuralFingerprint(), before)
    }

    private func fixture() throws -> (engine: TilingEngine, tree: BSPTree, windows: [HyprWindow], screen: NSScreen, trace: MembershipTrace) {
        // a synthetic screen, not the host's: the parked and off-screen cases below
        // depend on the geometry, and the hub runs this suite headless
        let screen = MembershipHomeScreen()
        let windows = (901...903).map { id in
            HyprWindow(element: AXUIElementCreateApplication(99999), windowID: CGWindowID(id), ownerPID: 99999)
        }
        let trace = MembershipTrace()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }), frameSizingIOFactory: { _, generation in trace.io(generation) })
        _ = engine.seedTree(Array(windows.prefix(2)), onWorkspace: 1, screen: screen)
        let tree = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen))
        tree.root.splitRatio = 0.6
        tree.root.userSetRatio = true
        let usable = engine.displayManager.cgRect(for: screen)
        for (index, window) in windows.enumerated() {
            trace.frames[window.windowID] = CGRect(x: usable.minX + 20 + CGFloat(index) * 150,
                                                   y: usable.minY + 20, width: 120, height: 120)
        }
        return (engine, tree, windows, screen, trace)
    }

    /// the live state after a TV unplug and Retile All: the redistribute moved
    /// two windows from hidden ws4 to ws1, ws4's tree kept them, and the stale
    /// slots won in intendedTileRects. retile all drops them from ws4 only
    func testRetileAllDropsMembersReassignedOffAHiddenTree() {
        let screen = MembershipTestScreen()
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [screen] }))
        let messages = makeWindow(id: 85636)
        let dia = makeWindow(id: 97553)
        let orca = makeWindow(id: 97727)
        let unassigned = makeWindow(id: 97800)
        let pinned = makeWindow(id: 97900)
        _ = engine.seedTree([dia, orca, unassigned], onWorkspace: 4, screen: screen)
        _ = engine.seedTree([messages, dia, orca], onWorkspace: 1, screen: screen)
        _ = engine.seedTree([pinned], onWorkspace: ScratchpadID.main.workspace, screen: screen)
        let assigned: [CGWindowID: Int] = [85636: 1, 97553: 1, 97727: 1, 97900: 5]

        let dropped = engine.dropMisassignedMembers(workspaceFor: { assigned[$0] })

        XCTAssertEqual(Set(dropped), [97553, 97727])
        XCTAssertEqual(engine.windowIDs(inTreeForWorkspace: 4, screen: screen), [97800],
                       "a member with no assignment is not this pass's call")
        XCTAssertEqual(Set(engine.windowIDs(inTreeForWorkspace: 1, screen: screen)), [85636, 97553, 97727])
        XCTAssertEqual(engine.windowIDs(inTreeForWorkspace: ScratchpadID.main.workspace, screen: screen),
                       [97900], "the scratchpad layer keeps its own members")
        XCTAssertTrue(engine.dropMisassignedMembers(workspaceFor: { assigned[$0] }).isEmpty)
    }
}

final class TilingEngineSwapRevalidationTests: XCTestCase {
    func testSwapProbesPastAStaleObservedMinimumAndLowersItOnAcceptance() throws {
        let f = try fixture(provenance: .observed)

        XCTAssertTrue(f.engine.swapWindows(f.windows[0], f.windows[3],
                                           onWorkspace: 1, screen: f.screen))
        XCTAssertFalse(f.trace.written.isEmpty)
        XCTAssertLessThan(f.engine.knownMinimumSizes[f.windows[0].windowID]?.size.width
                          ?? .infinity, 1700)
    }

    func testSwapProbesPastAnAppHintAndAdoptsItsOwnAcceptedSize() throws {
        let f = try fixture(provenance: .appHint)

        XCTAssertTrue(f.engine.swapWindows(f.windows[0], f.windows[3],
                                           onWorkspace: 1, screen: f.screen))
        XCTAssertEqual(f.engine.knownMinimumSizes[f.windows[0].windowID]?.provenance,
                       .observed)
        XCTAssertLessThan(f.engine.knownMinimumSizes[f.windows[0].windowID]?.size.width
                          ?? .infinity, 1700)
    }

    func testSupersededSwapCannotReuseItsBypass() throws {
        let f = try fixture(provenance: .observed)
        f.trace.onWrite = { [weak trace = f.trace, engine = f.engine] in
            trace?.onWrite = nil
            _ = engine.beginLayoutGeneration()
        }

        XCTAssertFalse(f.engine.swapWindows(f.windows[0], f.windows[3],
                                            onWorkspace: 1, screen: f.screen))

        // a seeded floor no longer refuses anything, so the check reads an
        // observed one no shape holds, through a toggle: it reads floors
        // as they stand, and with the bypass still in place 981's would read
        // zero and the toggle would go out
        f.engine.forgetMinimumSize(windowID: f.windows[0].windowID)
        f.windows[0].observedMinSize = CGSize(width: 1700, height: 1000)
        f.windows[0].minSizeProvenance = .observed
        f.engine.primeMinimumSizes(f.windows)
        f.trace.written = []
        if case .accepted = f.engine.toggleSplit(f.windows[0], onWorkspace: 1, screen: f.screen) {
            XCTFail("the superseded operation's learned-bound bypass must be gone")
        }
        XCTAssertTrue(f.trace.written.isEmpty)
    }

    /// a seeded floor is a guess: it never refuses, so the swap goes out
    func testSwapNoLongerRefusedByASeededFloor() throws {
        let f = try fixture(provenance: .seeded)

        XCTAssertTrue(f.engine.swapWindows(f.windows[0], f.windows[3],
                                           onWorkspace: 1, screen: f.screen))
        XCTAssertFalse(f.trace.written.isEmpty)
    }

    func testRevalidatedSwapStillRestoresWhenAXConfirmsTheMinimum() throws {
        let f = try fixture(provenance: .observed)
        let originalOrder = f.tree.allWindows.map(\.windowID)
        let usable = f.engine.displayManager.cgRect(for: f.screen)
        let rightX = usable.minX + 1716
        f.trace.frames = [
            f.windows[0].windowID: CGRect(x: usable.minX + 8, y: usable.minY + 8,
                                          width: 1700, height: usable.height - 16),
            f.windows[1].windowID: CGRect(x: rightX, y: usable.minY + 8,
                                          width: usable.maxX - rightX - 8, height: 344),
            f.windows[2].windowID: CGRect(x: rightX, y: usable.minY + 360,
                                          width: usable.maxX - rightX - 8, height: 344),
            f.windows[3].windowID: CGRect(x: rightX, y: usable.minY + 712,
                                          width: usable.maxX - rightX - 8,
                                          height: usable.maxY - usable.minY - 720)
        ]
        f.windows[0].observedMinSize = CGSize(width: 1700, height: 1000)
        let originalFrames = f.trace.frames
        f.trace.minSize[f.windows[0].windowID] = CGSize(width: 1700, height: 0)

        XCTAssertFalse(f.engine.swapWindows(f.windows[0], f.windows[3],
                                            onWorkspace: 1, screen: f.screen))
        XCTAssertEqual(f.tree.allWindows.map(\.windowID), originalOrder)
        XCTAssertEqual(f.trace.frames, originalFrames)
    }

    private func fixture(provenance: MinSizeProvenance) throws
        -> (engine: TilingEngine, tree: BSPTree, windows: [HyprWindow],
            screen: NSScreen, trace: MembershipTrace) {
        let screen = MembershipHomeScreen()
        let trace = MembershipTrace()
        let engine = TilingEngine(
            displayManager: DisplayManager(screenSource: { [screen] }),
            frameSizingIOFactory: { _, generation in trace.io(generation) })
        let windows = (981...984).map { makeWindow(id: CGWindowID($0)) }
        _ = engine.seedTree(windows, onWorkspace: 1, screen: screen)
        let tree = try XCTUnwrap(engine.existingTree(forWorkspace: 1, screen: screen))
        let rect = engine.displayManager.cgRect(for: screen)
        trace.frames = Dictionary(uniqueKeysWithValues: tree.layout(
            in: rect, gap: engine.gapSize, padding: engine.outerPadding
        ).map { ($0.0.windowID, $0.1) })
        // wider than the 85 % a column can grow to and taller than the 85 %
        // a row can, so no ratio and no turned axis holds it: a reshape
        // comes first, and only a probe past the bound can
        windows[0].observedMinSize = CGSize(width: 1700, height: 1000)
        windows[0].minSizeProvenance = provenance
        trace.written = []
        return (engine, tree, windows, screen, trace)
    }
}

private final class MembershipTrace {
    var frames: [CGWindowID: CGRect] = [:]
    var rejectNextRead = false
    /// windows whose reads fail from the first write onwards, so a failure
    /// can be aimed at one target instead of whichever is read first
    var rejectReadsFor: Set<CGWindowID> = []
    var onWrite: (() -> Void)?
    var failNextSizeWriteID: CGWindowID?
    /// floor a window refuses to shrink below, the way a real min-size app behaves
    var minSize: [CGWindowID: CGSize] = [:]
    /// how far short of the height it is asked for a window settles — the
    /// portrait Terminal case, which answers short whatever the ask
    var heightShortfall: [CGWindowID: CGFloat] = [:]
    /// a width a window keeps whatever it is asked, the Raycast Settings case
    var fixedWidth: [CGWindowID: CGFloat] = [:]
    /// a height a window keeps whatever it is asked, the Screen Sharing case
    var fixedHeight: [CGWindowID: CGFloat] = [:]
    /// error the EnhancedUI cleanup returns after the setters have all
    /// succeeded, so a clean-looking frame still ends in a failure
    var endError: AXError?
    /// the frames the engine asked for, before any floor is applied
    var requested: [CGWindowID: CGRect] = [:]
    /// every window a setter went out for
    var written: Set<CGWindowID> = []
    /// forget that a setter has ever run, so a second pass in the same test
    /// gets the same read behaviour as the first — otherwise rejectNextRead
    /// fires on the capture instead of on the candidate's readback
    func forgetWrites() { wrote = false }
    private var wrote = false
    private var now: TimeInterval = 0

    func io(_ generation: @escaping () -> UInt64) -> FrameSizingIO {
        var io = FrameSizingIO(setMessagingTimeout: { _, _ in .success },
                      writeSize: { [self] id, size, _ in
                          onWrite?(); wrote = true; written.insert(id)
                          if failNextSizeWriteID == id {
                              failNextSizeWriteID = nil
                              return .cannotComplete
                          }
                          requested[id, default: .zero].size = size
                          let floor = minSize[id] ?? .zero
                          let short = heightShortfall[id] ?? 0
                          frames[id]?.size = CGSize(width: max(size.width, floor.width),
                                                    height: max(size.height - short, floor.height))
                          if let width = fixedWidth[id] { frames[id]?.size.width = width }
                          if let height = fixedHeight[id] { frames[id]?.size.height = height }
                          return .success
                      },
                      writePosition: { [self] id, position, _ in
                          onWrite?(); written.insert(id)
                          requested[id, default: .zero].origin = position
                          frames[id]?.origin = position
                          return .success
                      },
                      readPosition: { [self] id, _ in
                          if wrote && rejectReadsFor.contains(id) { return (.cannotComplete, nil) }
                          if wrote && rejectNextRead { rejectNextRead = false; return (.cannotComplete, nil) }
                          return (.success, frames[id]?.origin)
                      },
                      readSize: { [self] id, _ in (.success, frames[id]?.size) },
                      now: { [self] in now }, sleep: { [self] in now += $0 }, currentGeneration: generation)
        io.endFrameWrite = { [self] _, _, _ -> AXFrameWriteBatch.EndResult in
            guard let endError else { return .restored }
            return .failed(endError)
        }
        return io
    }
}

private final class RotatableScreen: SyntheticScreen {
    var bounds = NSRect(x: 4000, y: 0, width: 1600, height: 1000)
    override var frame: NSRect { bounds }
    override var visibleFrame: NSRect { bounds }
}

private final class MembershipTestScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 4000, y: 0, width: 1600, height: 1000) }
    override var visibleFrame: NSRect { frame }
}

private final class PortraitMembershipTestScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 4000, y: 0, width: 1080, height: 1890) }
    override var visibleFrame: NSRect { frame }
}

/// the MacBook's usable frame in the Dia incident: 1512x851, which with
/// 8 pt padding leaves two 744x835 halves
private final class DiaIncidentScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 0, y: 0, width: 1512, height: 851) }
    override var visibleFrame: NSRect { frame }
}

private final class MembershipHomeScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 0, y: 0, width: 1920, height: 1080) }
    override var visibleFrame: NSRect { frame }
}
