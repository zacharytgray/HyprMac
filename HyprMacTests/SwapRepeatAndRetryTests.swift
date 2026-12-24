import Carbon
import Cocoa
import XCTest
@testable import HyprMac

// swap-retry.log (2026-11-30): one Hypr+Shift+arrow press swapped twice,
// 266 ms apart. The chord autorepeated. The second swap took Orca on past
// the monitor edge while Orca was still applying the first, Orca timed out
// on a position write at 101 ms, the rollback went out at once and timed
// out at 250 ms, the layout was left degraded and the swap undone. Orca
// answered 36 ms later. The timeout recovery never ran: it waits for a
// verified rollback.

/// The hold itself, through the event tap.
final class SwapAutorepeatTests: XCTestCase {
    private func chord(_ code: Int, shift: Bool = true, isRepeat: Bool = false) -> CGEvent {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true)!
        event.flags = shift ? .maskShift : []
        if isRepeat { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        return event
    }

    private func manager() -> HotkeyManager {
        let manager = HotkeyManager()
        manager.updateKeybinds(Keybind.defaults)
        let hypr = CGEvent(keyboardEventSource: nil,
                           virtualKey: CGKeyCode(HyprKey.capsLock.keyCode), keyDown: true)!
        XCTAssertNil(manager.handleEvent(.keyDown, hypr))
        return manager
    }

    func testWindowMovesAndSwapsFireOncePerPress() {
        let once: [Action] = [.swapDirection(.right), .moveWindowToMonitor(.left), .moveToWorkspace(3),
                              .moveToWorkspaceAndFollow(3), .toggleFloating, .toggleSplit]
        for action in once {
            XCTAssertTrue(HotkeyManager.ignoresAutorepeat(action), "\(action)")
            XCTAssertFalse(HotkeyManager.shouldDispatchAction(action, tilingEnabled: true, isRepeat: true))
            XCTAssertTrue(HotkeyManager.shouldDispatchAction(action, tilingEnabled: true, isRepeat: false))
        }
        // holding these is the point
        let held: [Action] = [.focusDirection(.left), .resizeDirection(.left), .cycleWorkspace(1),
                              .cycleWindowFocus(1), .cycleWindowFocus(-1)]
        for action in held { XCTAssertFalse(HotkeyManager.ignoresAutorepeat(action), "\(action)") }
    }

    /// the owner's press: Hypr+Shift+Right held past the first repeat
    func testAHeldSwapChordSwapsOnce() {
        let manager = manager()
        var actions: [Action] = []
        let fired = expectation(description: "the press")
        manager.onAction = { action in
            actions.append(action)
            if actions.count == 1 { fired.fulfill() }
        }

        XCTAssertNil(manager.handleEvent(.keyDown, chord(kVK_RightArrow)))
        XCTAssertNil(manager.handleEvent(.keyDown, chord(kVK_RightArrow, isRepeat: true)),
                     "the repeat is swallowed, not passed to the app")
        XCTAssertNil(manager.handleEvent(.keyDown, chord(kVK_RightArrow, isRepeat: true)))

        wait(for: [fired], timeout: 1)
        // anything the repeats queued has run by now
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(actions, [.swapDirection(.right)])
    }

    /// focus keeps repeating: holding Hypr+arrow walks the tiles
    func testAHeldFocusChordStillRepeats() {
        let manager = manager()
        var actions: [Action] = []
        let fired = expectation(description: "press and repeat")
        fired.expectedFulfillmentCount = 2
        manager.onAction = { actions.append($0); fired.fulfill() }

        XCTAssertNil(manager.handleEvent(.keyDown, chord(kVK_RightArrow, shift: false)))
        XCTAssertNil(manager.handleEvent(.keyDown, chord(kVK_RightArrow, shift: false, isRepeat: true)))

        wait(for: [fired], timeout: 1)
        XCTAssertEqual(actions, [.focusDirection(.right), .focusDirection(.right)])
    }

    // MARK: - a held resize

    private func resizeChord(_ code: Int, isRepeat: Bool = false) -> CGEvent {
        let event = chord(code, isRepeat: isRepeat)
        event.flags.insert(.maskControl)
        return event
    }

    private func drainMain() {
        let drained = expectation(description: "main drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 1)
    }

    /// key repeat outruns a pass that takes hundreds of ms. the repeats made
    /// during it must not run after it
    func testResizeRepeatsDoNotPileUpBehindASlowPass() {
        let manager = manager()
        var actions: [Action] = []
        manager.onAction = { actions.append($0) }

        XCTAssertNil(manager.handleEvent(.keyDown, resizeChord(kVK_RightArrow)))
        for _ in 0..<30 {
            XCTAssertNil(manager.handleEvent(.keyDown, resizeChord(kVK_RightArrow, isRepeat: true)))
        }
        drainMain()
        XCTAssertEqual(actions, [.resizeDirection(.right)])

        // main is free again: holding still walks
        XCTAssertNil(manager.handleEvent(.keyDown, resizeChord(kVK_RightArrow, isRepeat: true)))
        drainMain()
        XCTAssertEqual(actions, [.resizeDirection(.right), .resizeDirection(.right)])
    }

    /// the recording: Slack widened until WhatsApp would not shrink, and
    /// both windows bounced on every repeat
    func testAHoldEndsWhereTheLayoutStops() {
        let manager = manager()
        var actions: [Action] = []
        manager.onAction = { [unowned manager] action in
            actions.append(action)
            if action == .resizeDirection(.right) { manager.resizeStopped(1) }
        }

        XCTAssertNil(manager.handleEvent(.keyDown, resizeChord(kVK_RightArrow)))
        drainMain()
        for _ in 0..<5 {
            XCTAssertNil(manager.handleEvent(.keyDown, resizeChord(kVK_RightArrow, isRepeat: true)))
            drainMain()
        }
        XCTAssertEqual(actions, [.resizeDirection(.right)], "the rest of the hold does nothing")

        // the other way works at once, and so does a new press this way
        XCTAssertNil(manager.handleEvent(.keyDown, resizeChord(kVK_LeftArrow)))
        drainMain()
        XCTAssertNil(manager.handleEvent(.keyDown, resizeChord(kVK_RightArrow)))
        drainMain()
        XCTAssertEqual(actions, [.resizeDirection(.right), .resizeDirection(.left), .resizeDirection(.right)])
    }

    /// quick taps queue up behind a slow pass too. the ones made before the
    /// stop are skipped, the other direction is not
    func testTapsQueuedBeforeAStopAreSkipped() {
        let manager = manager()
        var actions: [Action] = []
        manager.onAction = { [unowned manager] action in
            actions.append(action)
            if action == .resizeDirection(.right) { manager.resizeStopped(1) }
        }

        for _ in 0..<4 { XCTAssertNil(manager.handleEvent(.keyDown, resizeChord(kVK_RightArrow))) }
        XCTAssertNil(manager.handleEvent(.keyDown, resizeChord(kVK_LeftArrow)))
        drainMain()
        XCTAssertEqual(actions, [.resizeDirection(.right), .resizeDirection(.left)])
    }

    /// a press queued behind a step the other way, or behind a focus move,
    /// is not the one that hit the limit: it runs
    func testAPressQueuedAfterAnotherActionIsNotSkipped() {
        let manager = manager()
        var actions: [Action] = []
        manager.onAction = { [unowned manager] action in
            actions.append(action)
            if action == .resizeDirection(.right) { manager.resizeStopped(1) }
        }

        XCTAssertNil(manager.handleEvent(.keyDown, resizeChord(kVK_RightArrow)))
        XCTAssertNil(manager.handleEvent(.keyDown, resizeChord(kVK_LeftArrow)))
        XCTAssertNil(manager.handleEvent(.keyDown, resizeChord(kVK_RightArrow)))
        XCTAssertNil(manager.handleEvent(.keyDown, chord(kVK_LeftArrow, shift: false)))
        XCTAssertNil(manager.handleEvent(.keyDown, resizeChord(kVK_RightArrow)))
        drainMain()
        XCTAssertEqual(actions, [.resizeDirection(.right), .resizeDirection(.left), .resizeDirection(.right),
                                 .focusDirection(.left), .resizeDirection(.right)])
    }

    /// released at the limit, then Hypr+arrow held and Ctrl+Shift added: the
    /// whole new hold is repeats, and the press they follow is an old one
    func testAHoldThatStartsAsAnotherChordIsNotTheStoppedOne() {
        // what went down before Ctrl+Shift: a focus chord, or a plain arrow
        for hyprFirst in [true, false] {
            let manager = manager()
            var resizes = 0
            var stops = true
            manager.onAction = { [unowned manager] action in
                guard case .resizeDirection = action else { return }
                resizes += 1
                if stops { manager.resizeStopped(1) }
            }
            XCTAssertNil(manager.handleEvent(.keyDown, resizeChord(kVK_RightArrow)))
            if hyprFirst {
                // the focus chord goes down while the step still runs
                XCTAssertNil(manager.handleEvent(.keyDown, chord(kVK_RightArrow, shift: false)))
                drainMain()
            } else {
                drainMain()
                manager.resetTrackingAfterTapInterruption()
                XCTAssertNotNil(manager.handleEvent(.keyDown, chord(kVK_RightArrow, shift: false)))
                XCTAssertNil(manager.handleEvent(.keyDown, CGEvent(
                    keyboardEventSource: nil, virtualKey: CGKeyCode(HyprKey.capsLock.keyCode), keyDown: true)!))
            }
            stops = false
            for _ in 0..<2 {
                XCTAssertNil(manager.handleEvent(.keyDown, resizeChord(kVK_RightArrow, isRepeat: true)))
                drainMain()
            }
            XCTAssertEqual(resizes, 3, "hypr first: \(hyprFirst)")
        }
    }

    /// a repeat the other way is not the hold that stopped either
    func testARepeatTheOtherWayRunsAfterAStop() {
        let manager = manager()
        var actions: [Action] = []
        manager.onAction = { [unowned manager] action in
            actions.append(action)
            if action == .resizeDirection(.right) { manager.resizeStopped(1) }
        }
        XCTAssertNil(manager.handleEvent(.keyDown, resizeChord(kVK_RightArrow)))
        drainMain()
        XCTAssertNil(manager.handleEvent(.keyDown, resizeChord(kVK_LeftArrow, isRepeat: true)))
        drainMain()
        XCTAssertEqual(actions, [.resizeDirection(.right), .resizeDirection(.left)])
    }

    /// a click or a hover moves the focus without a key. the press queued
    /// for the other window is not the one that hit the limit
    func testAQueuedPressRunsWhenTheFocusMovedToAnotherWindow() {
        for moved in [true, false] {
            let manager = manager()
            var focused: CGWindowID = 1
            var steps: [CGWindowID] = []
            manager.isFocused = { $0 == focused }
            manager.onAction = { [unowned manager] _ in
                steps.append(focused)
                manager.resizeStopped(focused)
                if moved { focused = 2 }
            }
            for _ in 0..<3 { XCTAssertNil(manager.handleEvent(.keyDown, resizeChord(kVK_RightArrow))) }
            drainMain()
            XCTAssertEqual(steps, moved ? [1, 2] : [1], "the third press is behind window 2's own stop")
        }
    }

    /// a queued resize that never reaches the engine (tiling paused, no
    /// focused tile) must not keep later repeats out
    func testRepeatsStillRunAfterAResizeThatDidNothing() {
        let manager = manager()
        var actions = 0
        manager.onAction = nil
        XCTAssertNil(manager.handleEvent(.keyDown, resizeChord(kVK_RightArrow)))
        // the tap was off for a moment: Hypr has to go down again
        manager.resetTrackingAfterTapInterruption()
        drainMain()
        manager.onAction = { _ in actions += 1 }
        XCTAssertNil(manager.handleEvent(.keyDown, CGEvent(
            keyboardEventSource: nil, virtualKey: CGKeyCode(HyprKey.capsLock.keyCode), keyDown: true)!))
        XCTAssertNil(manager.handleEvent(.keyDown, resizeChord(kVK_RightArrow)))
        drainMain()
        XCTAssertNil(manager.handleEvent(.keyDown, resizeChord(kVK_RightArrow, isRepeat: true)))
        drainMain()
        XCTAssertEqual(actions, 2)
    }

    /// a second real press that comes in while a swap is still writing
    /// waits for it: every press runs on main, one after the other, so two
    /// swaps never write at once
    func testASecondPressDuringASwapRunsAfterIt() {
        let manager = manager()
        var actions: [Action] = []
        var running = false
        let done = expectation(description: "both swaps")
        done.expectedFulfillmentCount = 2
        manager.onAction = { [self] action in
            XCTAssertFalse(running, "a swap ran inside another")
            running = true
            actions.append(action)
            if actions.count == 1 {
                // the tap thread takes the next press mid-swap
                let tapped = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    XCTAssertNil(manager.handleEvent(.keyDown, self.chord(kVK_LeftArrow)))
                    tapped.signal()
                }
                tapped.wait()
                Thread.sleep(forTimeInterval: 0.05)
                XCTAssertEqual(actions.count, 1, "the second press waited")
            }
            running = false
            done.fulfill()
        }

        XCTAssertNil(manager.handleEvent(.keyDown, chord(kVK_RightArrow)))

        wait(for: [done], timeout: 1)
        XCTAssertEqual(actions, [.swapDirection(.right), .swapDirection(.left)])
    }
}

private final class SideScreen: SyntheticScreen {
    private let bounds: NSRect
    init(x: CGFloat) {
        bounds = NSRect(x: x, y: 0, width: 1920, height: 1080)
        super.init()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var frame: NSRect { bounds }
    override var visibleFrame: NSRect {
        NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height - 30)
    }
}

/// Every window lands where it is sent, except a cold one. Its first write
/// waits out the messaging timeout and fails with -25204, and its app stays
/// busy for `busyFor` after that write went out: a call that times out
/// before then fails the same way, one still waiting then is answered.
private final class ColdAppIO {
    var frames: [CGWindowID: CGRect] = [:]
    var cold: CGWindowID?
    var busyFor: TimeInterval = 0.4
    private(set) var now: TimeInterval = 0
    private var busyUntil: TimeInterval?
    /// writes and glides, in order
    private(set) var events: [String] = []
    private(set) var failedCalls = 0

    func note(_ event: String) { events.append(event) }

    /// whether the app answers a call made now
    private func answers(_ id: CGWindowID, timeout: TimeInterval, write: Bool) -> Bool {
        guard id == cold else { return true }
        if busyUntil == nil, write {
            busyUntil = now + busyFor
            now += timeout
            failedCalls += 1
            note("timed out \(id)")
            return false
        }
        guard let busyUntil, now < busyUntil else { return true }
        if now + timeout >= busyUntil {
            now = busyUntil
            return true
        }
        now += timeout
        failedCalls += 1
        note("timed out \(id)")
        return false
    }

    /// forget what the setup wrote
    func clearEvents() { events = [] }

    func io(_ generation: @escaping () -> UInt64) -> FrameSizingIO {
        FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { [self] id, size, timeout in
                guard answers(id, timeout: timeout, write: true) else { return .cannotComplete }
                note("size \(id)")
                frames[id]?.size = size
                return .success
            },
            writePosition: { [self] id, position, timeout in
                guard answers(id, timeout: timeout, write: true) else { return .cannotComplete }
                note("position \(id) \(Int(position.x)),\(Int(position.y))")
                frames[id]?.origin = position
                return .success
            },
            readPosition: { [self] id, timeout in
                guard answers(id, timeout: timeout, write: false) else { return (.cannotComplete, nil) }
                return (.success, frames[id]?.origin)
            },
            readSize: { [self] id, timeout in
                guard answers(id, timeout: timeout, write: false) else { return (.cannotComplete, nil) }
                return (.success, frames[id]?.size)
            },
            now: { [self] in now }, sleep: { [self] in now += $0 },
            currentGeneration: generation)
    }
}

final class SwapColdAppRetryTests: XCTestCase {
    private var left: SideScreen!
    private var right: SideScreen!
    private var engine: TilingEngine!
    private var io: ColdAppIO!

    override func setUp() {
        left = SideScreen(x: 0)
        right = SideScreen(x: 1920)
        let screens: [NSScreen] = [left, right]
        let displayManager = DisplayManager(screenSource: { screens })
        io = ColdAppIO()
        let io = io!
        engine = TilingEngine(displayManager: displayManager,
                              frameSizingIOFactory: { _, generation in io.io(generation) })
        engine.isInNativeFullScreen = { _ in false }
        engine.onTeleportWillWrite = { _ in io.note("glide") }
    }

    private func rect(_ screen: NSScreen) -> CGRect { engine.displayManager.cgRect(for: screen) }

    /// `windows` tiled on `screen` and standing on their tiles
    private func tile(_ windows: [HyprWindow], workspace: Int, on screen: NSScreen) -> [CGWindowID: CGRect] {
        for window in windows { io.frames[window.windowID] = rect(screen).insetBy(dx: 100, dy: 100) }
        XCTAssertTrue(engine.tileWindows(windows, onWorkspace: workspace, screen: screen).published)
        io.clearEvents()
        return Dictionary(uniqueKeysWithValues: windows.map { ($0.windowID, io.frames[$0.windowID]!) })
    }

    private func tree(_ workspace: Int, _ screen: NSScreen) -> [CGWindowID] {
        engine.existingTree(forWorkspace: workspace, screen: screen)?.allWindows.map(\.windowID) ?? []
    }

    /// the owner's case: one window per screen, and the cold one's first
    /// write times out while the app is still busy for a while
    func testACrossScreenSwapLandsWhenTheArrivingAppTimesOutOnce() {
        let orca = makeWindow(id: 52676), messages = makeWindow(id: 48958)
        let orcaTile = tile([orca], workspace: 2, on: right)[52676]!
        let messagesTile = tile([messages], workspace: 1, on: left)[48958]!
        io.cold = 52676

        let outcome = engine.swapWindowsOutcome(messages, onWorkspace: 1, screen: left,
                                                with: orca, onWorkspace: 2, screen: right)

        guard case .accepted = outcome else { return XCTFail("the swap was undone: \(String(describing: outcome))") }
        XCTAssertEqual(io.failedCalls, 1, "one slow answer, then the retry landed: \(io.events)")
        XCTAssertEqual(io.frames[52676], messagesTile)
        XCTAssertEqual(io.frames[48958], orcaTile)
        XCTAssertEqual(tree(1, left), [52676])
        XCTAssertEqual(tree(2, right), [48958])
        XCTAssertTrue(engine.unverifiedLayouts.isEmpty)
        XCTAssertEqual(io.events.first, "glide", "the glide goes out before any write: \(io.events)")
        XCTAssertEqual(io.events.filter { $0 == "glide" }.count, 1)
        let home = "position 52676 \(Int(orcaTile.minX)),\(Int(orcaTile.minY))"
        XCTAssertFalse(io.events.contains(home), "no rollback before the retry: \(io.events)")
    }

    /// the same with the other window cold: it times out on the screen it
    /// is leaving for
    func testACrossScreenSwapLandsWhenEitherAppTimesOutOnce() {
        let orca = makeWindow(id: 52676), messages = makeWindow(id: 48958)
        let orcaTile = tile([orca], workspace: 2, on: right)[52676]!
        let messagesTile = tile([messages], workspace: 1, on: left)[48958]!
        io.cold = 48958

        XCTAssertTrue(engine.swapWindows(messages, onWorkspace: 1, screen: left,
                                         with: orca, onWorkspace: 2, screen: right))
        XCTAssertEqual(io.frames[52676], messagesTile)
        XCTAssertEqual(io.frames[48958], orcaTile)
    }

    /// a same-screen swap brings no window from another screen. It keeps
    /// the rollback-first recovery: the rollback, timed out once too, is
    /// retried, and then the recovery lands the swap
    func testASameScreenSwapLandsWhenOneAppTimesOutOnce() {
        let a = makeWindow(id: 31), b = makeWindow(id: 32)
        let tiles = tile([a, b], workspace: 1, on: left)
        io.cold = 32

        XCTAssertTrue(engine.swapWindows(a, b, onWorkspace: 1, screen: left))
        XCTAssertEqual(io.frames[31], tiles[32])
        XCTAssertEqual(io.frames[32], tiles[31])
        XCTAssertEqual(io.failedCalls, 2, "the candidate and the first rollback")
        XCTAssertTrue(engine.unverifiedLayouts.isEmpty)
    }

    /// an app that stays busy past the retry: the swap gives up, and the
    /// rollback, which times out once too, is retried and puts both windows
    /// back instead of leaving the layout degraded
    func testASwapThatStillTimesOutIsRestoredNotDegraded() {
        let orca = makeWindow(id: 52676), messages = makeWindow(id: 48958)
        let orcaTile = tile([orca], workspace: 2, on: right)[52676]!
        let messagesTile = tile([messages], workspace: 1, on: left)[48958]!
        io.cold = 52676
        // the candidate, its retry and the first rollback all time out
        io.busyFor = 0.9

        let outcome = engine.swapWindowsOutcome(messages, onWorkspace: 1, screen: left,
                                                with: orca, onWorkspace: 2, screen: right)

        guard case let .rejectedRestored(reason, _, _) = outcome else {
            return XCTFail("expected a verified rollback, got \(String(describing: outcome))")
        }
        XCTAssertEqual(reason, .writeFailed(52676, .cannotComplete))
        XCTAssertEqual(io.failedCalls, 3, "the candidate, its retry, the first rollback")
        XCTAssertEqual(io.frames[52676], orcaTile)
        XCTAssertEqual(io.frames[48958], messagesTile)
        XCTAssertEqual(tree(1, left), [48958])
        XCTAssertEqual(tree(2, right), [52676])
    }

    /// Hypr+Ctrl+arrow: the retile after a move to the other monitor. The
    /// mover arrives from the other screen and times out once
    func testAnArrivalFromAnotherScreenLandsWhenItsAppTimesOutOnce() {
        let incumbent = makeWindow(id: 115), mover = makeWindow(id: 74)
        _ = tile([incumbent], workspace: 1, on: left)
        io.frames[74] = rect(right).insetBy(dx: 100, dy: 100)
        io.cold = 74

        let result = engine.tileWindows([incumbent, mover], onWorkspace: 1, screen: left)

        XCTAssertTrue(result.published, "the arrival was undone: \(String(describing: result.failure))")
        XCTAssertEqual(io.failedCalls, 1)
        XCTAssertEqual(Set(tree(1, left)), [115, 74])
        XCTAssertTrue(rect(left).contains(io.frames[74]!))
    }

    /// a pass that is neither a swap nor an arrival keeps the rollback-first
    /// recovery, and its rollback gets the same one retry: the cold window
    /// goes back, then the recovery writes the layout again
    func testAnOrdinaryPassRetriesItsRollbackAndThenRecovers() {
        let a = makeWindow(id: 41), b = makeWindow(id: 42)
        let tiles = tile([a, b], workspace: 1, on: left)
        io.cold = 42

        let outcome = engine.toggleSplit(a, onWorkspace: 1, screen: left)

        guard case .accepted = outcome else { return XCTFail("expected the recovery to land, got \(outcome)") }
        XCTAssertEqual(io.failedCalls, 2, "the candidate and the first rollback")
        let intended = engine.intendedTileRects()
        XCTAssertEqual(io.frames[41], intended[41])
        XCTAssertEqual(io.frames[42], intended[42])
        XCTAssertNotEqual(io.frames[42], tiles[42], "the split turned")
        XCTAssertTrue(engine.unverifiedLayouts.isEmpty)
    }
}
