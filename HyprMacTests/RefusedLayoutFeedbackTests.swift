import XCTest
import Cocoa
@testable import HyprMac

// issue #102: a layout key the engine refuses and rolls back shakes the
// window that would not fit, once per press. background passes stay quiet.

final class RefusedLayoutFeedbackTests: XCTestCase {

    private var screen: NSScreen!
    private var workspace: Int!
    private var io: MisfitFrameIO!
    private var tilingEngine: TilingEngine!
    private var stateCache: WindowStateCache!
    private var dispatcher: ActionDispatcher!
    private var workspaceManager: WorkspaceManager!
    private var accessibility: WindowListAccessibility!
    private var shakes: [(id: CGWindowID, frame: CGRect, message: String)] = []

    override func setUpWithError() throws {
        // the dispatcher falls back to the first screen for a window with no
        // readable frame, which every fixture window is
        let displayManager = DisplayManager()
        guard let primary = displayManager.screens.first else {
            throw XCTSkip("no NSScreen available — test requires a display")
        }
        screen = primary
        io = MisfitFrameIO()
        stateCache = WindowStateCache()
        let suppressions = SuppressionRegistry()
        let focusBorder = FocusBorder()
        let focusController = FocusStateController(focusBorder: focusBorder)
        accessibility = WindowListAccessibility()
        let cursorManager = CursorManager()
        workspaceManager = WorkspaceManager(displayManager: displayManager)
        tilingEngine = TilingEngine(displayManager: displayManager,
                                    frameSizingIOFactory: io.factory())
        let orchestrator = WorkspaceOrchestrator(
            workspaceManager: workspaceManager, tilingEngine: tilingEngine,
            accessibility: accessibility, displayManager: displayManager,
            cursorManager: cursorManager, stateCache: stateCache,
            focusController: focusController, focusBorder: focusBorder,
            dimmingOverlay: DimmingOverlay(), suppressions: suppressions,
            revalidation: MinimaRevalidation())
        let floating = FloatingWindowController(
            stateCache: stateCache, suppressions: suppressions,
            workspaceManager: workspaceManager, tilingEngine: tilingEngine,
            displayManager: displayManager, accessibility: accessibility,
            cursorManager: cursorManager, focusController: focusController,
            focusBorder: focusBorder, dimmingOverlay: DimmingOverlay())
        dispatcher = ActionDispatcher(
            stateCache: stateCache, accessibility: accessibility,
            displayManager: displayManager, cursorManager: cursorManager,
            workspaceManager: workspaceManager, tilingEngine: tilingEngine,
            focusController: focusController, focusBorder: focusBorder,
            keybindOverlay: KeybindOverlayController(), appLauncher: AppLauncherManager(),
            workspaceOrchestrator: orchestrator, floatingController: floating,
            config: UserConfig())
        shakes = []
        dispatcher.layoutRefused = { [unowned self] id, frame, message in
            shakes.append((id, frame, message))
        }
        workspace = workspaceManager.workspaceForScreen(screen)
    }

    /// Two columns, laid out and standing on their tiles. 1 is focused.
    private func seed(_ ids: [CGWindowID] = [1, 2]) -> [HyprWindow] {
        let windows = ids.map { makeWindow(id: $0) }
        let layouts = tilingEngine.seedTree(windows, onWorkspace: workspace, screen: screen)
        for (window, frame) in layouts { io.place(window.windowID, at: frame) }
        dispatcher.currentFocusedWindow = { windows[0] }
        return windows
    }

    func testARefusedToggleSplitShakesTheWindowThatDidNotFit() {
        _ = seed()
        let standing = io.frame(2)
        io.fixedSize = [2]

        dispatcher.dispatch(.toggleSplit)

        XCTAssertEqual(shakes.map(\.id), [2], "one shake, on the window that kept its size, not the focused one")
        XCTAssertEqual(shakes.first?.frame, standing, "the shake sits where the rollback left the window")
        XCTAssertEqual(io.frame(2), standing, "precondition: the layout was rolled back")
    }

    func testAnAcceptedToggleSplitDoesNotShake() {
        _ = seed()

        dispatcher.dispatch(.toggleSplit)

        XCTAssertTrue(shakes.isEmpty)
        XCTAssertNotEqual(io.sizeWrites, 0, "precondition: the toggle laid out new frames")
    }

    /// 2 has to grow and can't. (Asked to shrink instead, its width becomes
    /// a floor and the adjusted pass is accepted: no rollback, no shake.)
    func testARefusedResizeShakesTheWindowThatDidNotFit() {
        _ = seed()
        io.fixedSize = [2]

        dispatcher.dispatch(.resizeDirection(.left))

        XCTAssertEqual(shakes.map(\.id), [2])
    }

    /// An app that did not answer in time refused nothing.
    func testAToggleSplitRolledBackOnAnAXTimeoutDoesNotShake() {
        _ = seed()
        let standing = io.frame(2)
        io.timesOut = [2]

        dispatcher.dispatch(.toggleSplit)

        XCTAssertTrue(shakes.isEmpty, "a timeout is not a refusal")
        XCTAssertNotEqual(io.timedOutWrites, 0, "precondition: the write timed out")
        XCTAssertEqual(io.frame(2), standing, "precondition: the layout was rolled back")
    }

    /// A close retiles the rest. The survivor that will not grow refuses the
    /// pass, and nobody pressed a key.
    func testABackgroundRetileRefusalDoesNotShake() {
        let windows = seed([1, 2, 3])
        io.fixedSize = [2]
        var results: [TilingEngine.AdmissionResult] = []
        dispatcher.retile = { [unowned self] _ in
            let result = tilingEngine.tileWindows(Array(windows.prefix(2)),
                                                  onWorkspace: workspace, screen: screen)
            results.append(result)
            return [result]
        }

        _ = dispatcher.applyChanges(
            WindowChanges(newWindows: [], newOnDisabledMonitor: [], returned: [], goneIDs: [3],
                          fullyForgottenIDs: [], screenDrift: [], focusedWindowGone: false,
                          requestsRecheck: false),
            allWindows: Array(windows.prefix(2)))

        XCTAssertNotNil(results.first?.failure, "precondition: the background pass was refused")
        XCTAssertTrue(shakes.isEmpty)
    }

    // MARK: - known floors, judged before writing

    /// Two columns standing on their tiles, readable where the fake IO put
    /// them and in the window cache, as a visible window is. 1 is focused.
    private func seedFramed() -> [HyprWindow] {
        let windows: [HyprWindow] = ([1, 2] as [CGWindowID]).map { FramedWindow(id: $0, io: io) }
        let layouts = tilingEngine.seedTree(windows, onWorkspace: workspace, screen: screen)
        for (window, frame) in layouts {
            io.place(window.windowID, at: frame)
            stateCache.cachedWindows[window.windowID] = window
        }
        dispatcher.currentFocusedWindow = { windows[0] }
        return windows
    }

    private func observedFloor(_ window: HyprWindow, _ size: CGSize) {
        window.observedMinSize = size
        window.minSizeProvenance = .observed
        io.floors[window.windowID] = size
    }

    /// stacked, the two floors need more than the column is tall, and the
    /// toggle's own pin can't give way
    private func stackingFloors(_ windows: [HyprWindow]) {
        let height = io.frame(1).height
        observedFloor(windows[0], CGSize(width: 0, height: (height * 0.5).rounded()))
        observedFloor(windows[1], CGSize(width: 0, height: (height * 0.7).rounded()))
    }

    func testKnownInfeasibleToggleWritesNothingAndShakesTheMisfit() {
        let windows = seedFramed()
        stackingFloors(windows)
        let standing = io.frame(2)

        dispatcher.dispatch(.toggleSplit)

        XCTAssertEqual(io.sizeWrites, 0)
        XCTAssertEqual(shakes.map(\.id), [2], "the window furthest over its stacked slot")
        XCTAssertEqual(shakes.first?.frame, standing, "where it still stands: nothing moved")
        XCTAssertEqual(shakes.first?.message, "Won't fit this layout")
    }

    func testKnownInfeasibleToggleLeavesTheKeyVerified() {
        let windows = seedFramed()
        stackingFloors(windows)
        let tree = tilingEngine.existingTree(forWorkspace: workspace, screen: screen)
        let fingerprint = tree?.structuralFingerprint()

        dispatcher.dispatch(.toggleSplit)

        XCTAssertTrue(tilingEngine.unverifiedLayouts.isEmpty)
        XCTAssertEqual(tree?.structuralFingerprint(), fingerprint, "the toggle was put back")
    }

    /// 1 grows into 2's floor. The split stops at the floor: no write below
    /// it, nothing refused, no shake
    func testResizeIntoAKnownFloorStopsAtTheFloorWithNoRefusedWrite() {
        let windows = seedFramed()
        let start = io.frame(2).width
        observedFloor(windows[1], CGSize(width: start - 30, height: 0))

        dispatcher.dispatch(.resizeDirection(.right))

        XCTAssertTrue(shakes.isEmpty)
        XCTAssertEqual(io.frame(2).width, start - 30, accuracy: 1, "2 stopped at its floor")
        XCTAssertGreaterThan(io.frame(1).width, start, "1 grew")
        XCTAssertEqual(io.refusedSizeWrites, 0, "nothing was sent below a floor")
    }

    /// 2 stands at its floor already: the resize has no room and is refused
    /// with the shake, before writing
    func testResizeWithNoRoomAtAllShakesBeforeWriting() {
        let windows = seedFramed()
        observedFloor(windows[1], CGSize(width: io.frame(2).width, height: 0))

        dispatcher.dispatch(.resizeDirection(.right))

        XCTAssertEqual(io.sizeWrites, 0)
        XCTAssertEqual(shakes.map(\.id), [2])
    }

    /// three tiles: toggling 1 over the pair leaves the pair side by side
    /// too wide for its floors, and the pair's free axis flips
    func testToggleThatFitsAfterAnAutomaticFlipIsAccepted() throws {
        let windows: [HyprWindow] = ([1, 2, 3] as [CGWindowID]).map { FramedWindow(id: $0, io: io) }
        for (window, frame) in tilingEngine.seedTree(windows, onWorkspace: workspace, screen: screen) {
            io.place(window.windowID, at: frame)
        }
        dispatcher.currentFocusedWindow = { windows[0] }
        let tree = try XCTUnwrap(tilingEngine.existingTree(forWorkspace: workspace, screen: screen))
        guard tree.root.left?.window?.windowID == 1,
              tree.root.right?.allWindows().map(\.windowID) == [2, 3] else {
            throw XCTSkip("this screen's dwindle shape is not 1 | (2 / 3)")
        }
        tree.root.right?.splitOverride = nil
        let width = io.frame(2).maxX - io.frame(1).minX
        observedFloor(windows[1], CGSize(width: (width * 0.6).rounded(), height: 0))
        observedFloor(windows[2], CGSize(width: (width * 0.6).rounded(), height: 0))

        dispatcher.dispatch(.toggleSplit)

        XCTAssertTrue(shakes.isEmpty)
        XCTAssertEqual(tree.root.right?.splitOverride, .vertical, "the pair stacked")
        XCTAssertEqual(tree.root.right?.splitOverrideIsAutomatic, true)
        XCTAssertEqual(io.frame(2).width, io.frame(3).width, accuracy: 1)
        XCTAssertEqual(io.refusedSizeWrites, 0)
    }

    // MARK: - keyboard swap

    /// One column on the left, a stack of two on the right, every window
    /// standing on its tile and readable where the fake IO put it. 1 is
    /// focused and swaps right into the stack.
    private func seedSwap() -> [HyprWindow] {
        let windows: [HyprWindow] = ([1, 2, 3] as [CGWindowID]).map { FramedWindow(id: $0, io: io) }
        let layouts = tilingEngine.seedTree(windows, onWorkspace: workspace, screen: screen)
        for (window, frame) in layouts {
            io.place(window.windowID, at: frame)
            workspaceManager.assignWindow(window.windowID, toWorkspace: workspace)
        }
        accessibility.windows = windows
        dispatcher.currentFocusedWindow = { windows[0] }
        return windows
    }

    /// Either of the stack can be the swap's target. Whichever it is has to
    /// take the tall column and keeps its height.
    func testARefusedSwapShakesTheWindowThatDidNotFit() {
        _ = seedSwap()
        let standing: [CGWindowID: CGRect] = [2: io.frame(2), 3: io.frame(3)]
        io.fixedSize = [2, 3]

        dispatcher.dispatch(.swapDirection(.right))

        XCTAssertEqual(shakes.count, 1, "one shake per press")
        let id = shakes.first?.id ?? 0
        XCTAssertTrue([2, 3].contains(id), "the shake went on \(id), not on the window that would not fit")
        XCTAssertEqual(shakes.first?.frame, standing[id], "the shake sits where the rollback left the window")
        XCTAssertEqual(shakes.first?.message, "Not enough room to swap here")
    }

    func testASwapRolledBackOnAnAXTimeoutDoesNotShake() {
        _ = seedSwap()
        let standing = io.frame(1)
        io.timesOut = [2, 3]

        dispatcher.dispatch(.swapDirection(.right))

        XCTAssertTrue(shakes.isEmpty, "a timeout is not a refusal")
        XCTAssertNotEqual(io.timedOutWrites, 0, "precondition: a write timed out")
        XCTAssertEqual(io.frame(1), standing, "precondition: the swap was rolled back")
    }

    func testAnAcceptedSwapDoesNotShake() {
        _ = seedSwap()
        let before = io.frame(1)

        dispatcher.dispatch(.swapDirection(.right))

        XCTAssertTrue(shakes.isEmpty)
        XCTAssertNotEqual(io.frame(1), before, "precondition: the swap moved the focused window")
    }

    // MARK: - which window a refusal names

    private func restored(_ reason: FrameSizingFailure,
                          frames: [CGWindowID: CGRect] = [:]) -> TilingEngine.LayoutApplicationOutcome {
        .rejectedRestored(reason: reason, actualFrames: frames, progress: FrameSizingProgressReport())
    }

    func testTheRefusalTargetIsTheWindowTheFailureNames() {
        let target = ActionDispatcher.refusalTarget
        XCTAssertEqual(target(restored(.geometryMismatch(7)), 1), 7)
        XCTAssertEqual(target(restored(.outsideUsableFrame(7)), 1), 7)
        // Dia turning a size down
        XCTAssertEqual(target(restored(.writeFailed(7, .attributeUnsupported)), 1), 7)
        XCTAssertEqual(target(restored(.cleanupFailed(9, primary: .geometryMismatch(7), error: .failure)), 1), 7)
    }

    /// A pair that only failed together has no one window at fault: the
    /// shake goes on the window the key acted on.
    func testAPairRefusalShakesTheFocusedWindow() {
        let target = ActionDispatcher.refusalTarget
        XCTAssertEqual(target(restored(.overlap(7, 8)), 1), 1)
        XCTAssertEqual(target(restored(.gapViolation(7, 8)), 1), 1)
    }

    func testFailuresThatRefuseNothingDoNotShake() {
        let target = ActionDispatcher.refusalTarget
        for reason: FrameSizingFailure in [
            .writeFailed(7, .cannotComplete), .readFailed(7, .cannotComplete), .readFailed(7, .failure),
            .writeFailed(7, .invalidUIElement), .windowUnavailable(7), .deadlineExceeded,
            .attemptsExhausted, .superseded,
            .cleanupFailed(9, primary: .writeFailed(7, .cannotComplete), error: .cannotComplete),
        ] {
            XCTAssertNil(target(restored(reason), 1), "\(reason)")
        }
        XCTAssertNil(target(nil, 1), "nothing was laid out")
        XCTAssertNil(target(.accepted(actualFrames: [:], progress: FrameSizingProgressReport()), 1))
        XCTAssertNil(target(.degraded(candidateReason: .superseded, restorationReason: nil,
                                      restorationAttempted: false, actualFrames: [:],
                                      progress: FrameSizingProgressReport()), 1))
    }
}

/// A window whose frame reads from the fake IO instead of AX, so the
/// dispatcher's window list and screen lookup see where it stands.
private final class FramedWindow: HyprWindow {
    private let io: MisfitFrameIO

    init(id: CGWindowID, io: MisfitFrameIO) {
        self.io = io
        super.init(element: AXUIElementCreateApplication(0), windowID: id, ownerPID: 0)
    }

    override var frame: CGRect? { io.frame(windowID) }
}

/// The walk returns the scene's windows.
private final class WindowListAccessibility: AccessibilityManager {
    var windows: [HyprWindow] = []
    override func getAllWindows() -> [HyprWindow] { windows }
}

/// Every window lands where it is sent, except those in `fixedSize`, which
/// keep their size like an app with a fixed window, and those in
/// `timesOut`, whose resizes come back as an AX timeout.
private final class MisfitFrameIO {
    var fixedSize: Set<CGWindowID> = []
    var timesOut: Set<CGWindowID> = []
    /// a size below one of these reads back at it, and counts as refused
    var floors: [CGWindowID: CGSize] = [:]
    private(set) var sizeWrites = 0
    private(set) var refusedSizeWrites = 0
    private(set) var timedOutWrites = 0
    private var positions: [CGWindowID: CGPoint] = [:]
    private var sizes: [CGWindowID: CGSize] = [:]
    // the readback judges an off-target window only after its settle time
    private var clock: TimeInterval = 0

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
                writeSize: { [self] id, size, _ in
                    sizeWrites += 1
                    if timesOut.contains(id), size != sizes[id] {
                        timedOutWrites += 1
                        return .cannotComplete
                    }
                    let floor = floors[id] ?? .zero
                    if size.width < floor.width - 0.5 || size.height < floor.height - 0.5 { refusedSizeWrites += 1 }
                    if !fixedSize.contains(id) {
                        sizes[id] = CGSize(width: max(size.width, floor.width), height: max(size.height, floor.height))
                    }
                    return .success
                },
                writePosition: { [self] id, position, _ in positions[id] = position; return .success },
                readPosition: { [self] id, _ in (.success, positions[id] ?? .zero) },
                readSize: { [self] id, _ in (.success, sizes[id] ?? CGSize(width: 100, height: 100)) },
                now: { [self] in clock }, sleep: { [self] in clock += $0 },
                currentGeneration: generation
            )
        }
    }
}
