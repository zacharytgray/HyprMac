import XCTest
import Cocoa
@testable import HyprMac

// first-swap.log (2026-11-30): the first Hypr+Shift+arrow after Orca went
// idle started its glide +583 ms after the press. The pick walked every app
// and waited out Orca's AX timeout, and each pass read its members before the
// glide went out. The swap now starts from what the trees know.

/// What happened, in order, across the fakes.
private final class Trace {
    var events: [String] = []
    var glideAt: CFTimeInterval?
    func note(_ event: String) { events.append(event) }
    /// everything noted before the glide went out
    var beforeGlide: [String] { Array(events.prefix { $0 != "glide" }) }
}

/// A window whose live frame read is noted. The pick must not make one.
private final class TracedWindow: HyprWindow {
    private let io: TracedFrameIO
    init(id: CGWindowID, io: TracedFrameIO) {
        self.io = io
        super.init(element: AXUIElementCreateApplication(0), windowID: id, ownerPID: 0)
    }
    override var frame: CGRect? {
        io.trace.note("frame \(windowID)")
        return io.frame(windowID)
    }
}

/// The walk of every app, cold: it notes itself and takes a quarter second,
/// as a walk that waits out one app's AX timeout does.
private final class SlowWalkAccessibility: AccessibilityManager {
    let trace: Trace
    init(trace: Trace) { self.trace = trace }
    override func getAllWindows() -> [HyprWindow] {
        trace.note("walk")
        Thread.sleep(forTimeInterval: 0.25)
        return []
    }
}

/// Every window lands where it is sent. Reads and writes are noted.
private final class TracedFrameIO {
    let trace: Trace
    private(set) var positions: [CGWindowID: CGPoint] = [:]
    private(set) var sizes: [CGWindowID: CGSize] = [:]
    private var clock: TimeInterval = 0
    init(trace: Trace) { self.trace = trace }

    func place(_ id: CGWindowID, at frame: CGRect) {
        positions[id] = frame.origin
        sizes[id] = frame.size
    }
    func frame(_ id: CGWindowID) -> CGRect {
        CGRect(origin: positions[id] ?? .zero, size: sizes[id] ?? .zero)
    }

    func factory() -> ([CGWindowID: HyprWindow], @escaping () -> UInt64) -> FrameSizingIO {
        { [self] _, generation in
            FrameSizingIO(
                setMessagingTimeout: { _, _ in .success },
                writeSize: { [self] id, size, _ in trace.note("write \(id)"); sizes[id] = size; return .success },
                writePosition: { [self] id, p, _ in trace.note("write \(id)"); positions[id] = p; return .success },
                readPosition: { [self] id, _ in trace.note("read \(id)"); return (.success, positions[id] ?? .zero) },
                readSize: { [self] id, _ in trace.note("read \(id)"); return (.success, sizes[id] ?? .zero) },
                now: { [self] in clock }, sleep: { [self] in clock += $0 },
                currentGeneration: generation
            )
        }
    }
}

final class SwapStartLatencyTests: XCTestCase {

    private var screen: NSScreen!
    private var workspace: Int!
    private var trace: Trace!
    private var io: TracedFrameIO!
    private var engine: TilingEngine!
    private var dispatcher: ActionDispatcher!
    private var workspaceManager: WorkspaceManager!
    private var shakes: [CGWindowID] = []
    /// windows whose app does not answer: their full-screen read takes a
    /// quarter second and comes back unanswered
    private var silent: Set<CGWindowID> = []

    override func setUpWithError() throws {
        let displayManager = DisplayManager()
        guard let primary = displayManager.screens.first else {
            throw XCTSkip("no NSScreen available — test requires a display")
        }
        screen = primary
        trace = Trace()
        io = TracedFrameIO(trace: trace)
        let stateCache = WindowStateCache()
        let suppressions = SuppressionRegistry()
        let focusBorder = FocusBorder()
        let focusController = FocusStateController(focusBorder: focusBorder)
        let accessibility = SlowWalkAccessibility(trace: trace)
        let cursorManager = CursorManager()
        workspaceManager = WorkspaceManager(displayManager: displayManager)
        engine = TilingEngine(displayManager: displayManager, frameSizingIOFactory: io.factory())
        engine.isInNativeFullScreen = { [unowned self] window in
            trace.note("fullscreen \(window.windowID)")
            guard silent.contains(window.windowID) else { return false }
            Thread.sleep(forTimeInterval: 0.25)
            return nil
        }
        engine.onTeleportWillWrite = { [unowned self] _ in
            trace.note("glide")
            if trace.glideAt == nil { trace.glideAt = CACurrentMediaTime() }
        }
        let orchestrator = WorkspaceOrchestrator(
            workspaceManager: workspaceManager, tilingEngine: engine,
            accessibility: accessibility, displayManager: displayManager,
            cursorManager: cursorManager, stateCache: stateCache,
            focusController: focusController, focusBorder: focusBorder,
            dimmingOverlay: DimmingOverlay(), suppressions: suppressions,
            revalidation: MinimaRevalidation())
        let floating = FloatingWindowController(
            stateCache: stateCache, suppressions: suppressions,
            workspaceManager: workspaceManager, tilingEngine: engine,
            displayManager: displayManager, accessibility: accessibility,
            cursorManager: cursorManager, focusController: focusController,
            focusBorder: focusBorder, dimmingOverlay: DimmingOverlay())
        dispatcher = ActionDispatcher(
            stateCache: stateCache, accessibility: accessibility,
            displayManager: displayManager, cursorManager: cursorManager,
            workspaceManager: workspaceManager, tilingEngine: engine,
            focusController: focusController, focusBorder: focusBorder,
            keybindOverlay: KeybindOverlayController(), appLauncher: AppLauncherManager(),
            workspaceOrchestrator: orchestrator, floatingController: floating,
            config: UserConfig())
        dispatcher.layoutRefused = { [unowned self] id, _, _ in shakes.append(id) }
        workspace = workspaceManager.workspaceForScreen(screen)
    }

    /// 1 is a full-height column on the left, 2 over 3 on the right, each
    /// standing on its tile. 1 is focused; Hypr+Shift+Right picks 2.
    private func seed() -> [CGWindowID: CGRect] {
        let windows: [HyprWindow] = ([1, 2, 3] as [CGWindowID]).map { TracedWindow(id: $0, io: io) }
        var slots: [CGWindowID: CGRect] = [:]
        for (window, frame) in engine.seedTree(windows, onWorkspace: workspace, screen: screen) {
            io.place(window.windowID, at: frame)
            slots[window.windowID] = frame
            workspaceManager.assignWindow(window.windowID, toWorkspace: workspace)
        }
        dispatcher.currentFocusedWindow = { windows[0] }
        trace.events = []
        return slots
    }

    /// Orca's case: a bystander in the same tree has gone quiet. The glide
    /// goes out before anything asks it, and the swap still lands.
    func testASwapStartsBeforeAQuietBystanderIsAsked() {
        let slots = seed()
        silent = [3]

        let pressed = CACurrentMediaTime()
        dispatcher.dispatch(.swapDirection(.right))
        let finished = CACurrentMediaTime()

        XCTAssertFalse(trace.beforeGlide.contains("walk"), "the pick walked every app: \(trace.events)")
        XCTAssertFalse(trace.beforeGlide.contains { $0.hasPrefix("frame ") }, "the pick read a live frame: \(trace.events)")
        XCTAssertEqual(trace.beforeGlide, ["fullscreen 1", "fullscreen 2"],
                       "only the two swapped windows are asked before the glide")
        let start = (trace.glideAt ?? .infinity) - pressed
        XCTAssertLessThan(start, 0.1, "the glide waited on the quiet app")
        XCTAssertGreaterThanOrEqual(finished - pressed, 0.25, "precondition: the pass did ask the quiet app")
        XCTAssertEqual(io.frame(1), slots[2], "the swap landed")
        XCTAssertEqual(io.frame(2), slots[1])
        XCTAssertFalse(trace.events.contains("write 3"), "the quiet window keeps its tile, unwritten")
        XCTAssertTrue(shakes.isEmpty)
    }

    /// The glide goes out once per press, not again from the pass.
    func testTheGlideGoesOutOnce() {
        _ = seed()
        dispatcher.dispatch(.swapDirection(.right))
        XCTAssertEqual(trace.events.filter { $0 == "glide" }.count, 1, "\(trace.events)")
    }

    /// The target's app not answering means nothing moves: a write to the
    /// other window would land on a tile the quiet one still covers.
    func testASwapWithAQuietTargetMovesNothingAndDoesNotShake() {
        let slots = seed()
        silent = [2]

        dispatcher.dispatch(.swapDirection(.right))

        XCTAssertFalse(trace.events.contains { $0.hasPrefix("write ") }, "\(trace.events)")
        XCTAssertFalse(trace.events.contains("glide"), "no glide for a swap that won't happen")
        XCTAssertEqual(io.frame(1), slots[1])
        XCTAssertEqual(io.frame(2), slots[2])
        XCTAssertEqual(engine.windowIDs(inTreeForWorkspace: workspace, screen: screen), [1, 2, 3],
                       "the tree is as it was")
        XCTAssertTrue(shakes.isEmpty, "a window that did not answer refused nothing")
    }

    /// A window held for not answering is never picked; the next one in
    /// line is, as when the walk left it out.
    func testAHeldWindowIsNeverPicked() {
        let slots = seed()
        engine.heldWindowIDsSource = { [2] }

        dispatcher.dispatch(.swapDirection(.right))

        XCTAssertEqual(io.frame(1), slots[3], "1 swapped with 3, the next tile that way")
        XCTAssertEqual(io.frame(3), slots[1])
        XCTAssertEqual(io.frame(2), slots[2], "the held window was not touched")
        XCTAssertFalse(trace.events.contains("fullscreen 2"), "nobody asked the held window")
    }

    /// A seeded minimum is a guess the app published unasked. It never
    /// refuses a swap: the swap glides and writes, with no shake.
    func testASeededMinimumNoLongerRefusesTheSwap() {
        _ = seed()
        // wider than the whole screen: no arrangement holds it in 2's slot
        let focused = engine.windows(inTreeForWorkspace: workspace, screen: screen).first { $0.windowID == 1 }
        focused?.observedMinSize = CGSize(width: 100_000, height: 0)
        focused?.minSizeProvenance = .seeded

        dispatcher.dispatch(.swapDirection(.right))

        XCTAssertEqual(shakes, [])
        XCTAssertTrue(trace.events.contains("glide"))
        XCTAssertTrue(trace.events.contains { $0.hasPrefix("write ") })
    }

    /// The check said yes, then a floor no shape holds turned up while the
    /// swap asked its windows about full screen. Both sides are judged again
    /// before the glide: refused with the shake on that window, nothing
    /// glides, nothing is written.
    func testAFloorLearnedAsTheSwapStartsRefusesItBeforeTheGlide() {
        _ = seed()
        let focused = engine.windows(inTreeForWorkspace: workspace, screen: screen).first { $0.windowID == 1 }
        let probe = engine.isInNativeFullScreen
        engine.isInNativeFullScreen = { [unowned self] window in
            if window.windowID == 1, let focused, focused.minSizeProvenance != .observed {
                // nearly the whole screen: no tile beside another holds it
                focused.observedMinSize = CGSize(width: screen.frame.width * 0.95,
                                                 height: screen.frame.height * 0.9)
                focused.minSizeProvenance = .observed
                engine.primeMinimumSizes([focused])
            }
            return probe(window)
        }

        dispatcher.dispatch(.swapDirection(.right))

        XCTAssertEqual(shakes, [1], "the shake goes on the window that cannot fit")
        XCTAssertFalse(trace.events.contains("glide"))
        XCTAssertFalse(trace.events.contains { $0.hasPrefix("write ") })
    }
}

// across screens the first screen's whole pass used to come before the
// glide: its full-screen reads, capture, writes and readback.
final class CrossScreenSwapGlideTests: XCTestCase {

    private let left = GlideLeftScreen()
    private let right = GlideRightScreen()

    func testTheGlideGoesOutBeforeEitherScreensPass() {
        let trace = Trace()
        let io = TracedFrameIO(trace: trace)
        let engine = TilingEngine(displayManager: DisplayManager(screenSource: { [left, right] in [left, right] }),
                                  frameSizingIOFactory: io.factory())
        engine.isInNativeFullScreen = { trace.note("fullscreen \($0.windowID)"); return false }
        var moves: [[TeleportMove]] = []
        engine.onTeleportWillWrite = { trace.note("glide"); moves.append($0) }
        let (w1, w2, w3, w4) = (makeWindow(id: 1), makeWindow(id: 2), makeWindow(id: 3), makeWindow(id: 4))
        for (w, f) in engine.seedTree([w1, w2], onWorkspace: 1, screen: left) { io.place(w.windowID, at: f) }
        for (w, f) in engine.seedTree([w3, w4], onWorkspace: 2, screen: right) { io.place(w.windowID, at: f) }
        trace.events = []

        let outcome = engine.swapWindowsOutcome(w2, onWorkspace: 1, screen: left,
                                                with: w3, onWorkspace: 2, screen: right)

        guard case .accepted = outcome else { return XCTFail("swap not accepted: \(String(describing: outcome))") }
        XCTAssertEqual(trace.beforeGlide, ["fullscreen 2", "fullscreen 3"],
                       "only the pair is asked before the glide: \(trace.events)")
        XCTAssertEqual(moves.count, 1, "one glide for both screens")
        XCTAssertEqual(Set(moves.first?.map(\.windowID) ?? []), [2, 3], "both swapped windows travel")
        XCTAssertNotNil(engine.onTeleportWillWrite, "the listener is back for the next pass")
    }
}

private final class GlideLeftScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 0, y: 0, width: 1920, height: 1080) }
    override var visibleFrame: NSRect { frame }
}

private final class GlideRightScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 1920, y: 0, width: 1920, height: 1080) }
    override var visibleFrame: NSRect { frame }
}

// Hypr+Ctrl+arrow and the other moves to a workspace retile with the known
// windows, not a walk. These are the ones that go.
final class KnownWindowsForPressTests: XCTestCase {

    func testKnownWindowsKeepOnlyWhatIsOnScreenAndAnswering() {
        let cached = ([4, 1, 3, 2] as [CGWindowID]).map { makeWindow(id: $0) }

        let known = WindowManager.knownWindows(cached, onScreen: [1, 2, 4, 9], held: [4])

        // 3 closed or minimized since the last walk; 4 held; 9 not known yet
        XCTAssertEqual(known.map(\.windowID), [1, 2])
    }
}
