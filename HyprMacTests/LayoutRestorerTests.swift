import Cocoa
import XCTest
@testable import HyprMac

// LayoutRestorerTests pin what a layout restore reports. A restore that
// moved nothing and rebuilt nothing must not say it restored, and one that
// applied half of the snapshot must say so. Saved windows that simply are
// not open do not make a restore partial.
//
// runs on synthetic screens with frame i/o that accepts every write unless
// a window is told to ignore it, so it executes headless.

private final class RestorerScreen: SyntheticScreen {
    let bounds: NSRect
    let name: String

    init(x: CGFloat, name: String) {
        bounds = NSRect(x: x, y: 0, width: 2400, height: 1600)
        self.name = name
        super.init()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var frame: NSRect { bounds }
    override var visibleFrame: NSRect { bounds }
    override var localizedName: String { name }
}

private final class RestorerRig {
    let screens: [RestorerScreen]
    let displayManager: DisplayManager
    let workspaceManager: WorkspaceManager
    let engine: TilingEngine
    let cache = WindowStateCache()
    let orchestrator: WorkspaceOrchestrator
    let recovery = AdmissionRecovery()
    var frames: [CGWindowID: CGRect] = [:]
    var ignoresWrites: Set<CGWindowID> = []
    /// a size under a window's floor reads back at the floor, as a real app
    /// keeps it. unlike `ignoresWrites`, the position still lands
    var floors: [CGWindowID: CGSize] = [:]
    var sizesWritten: [(CGWindowID, CGSize)] = []
    var windows: [CGWindowID: HyprWindow] = [:]
    private var clock: TimeInterval = 0

    init(screenCount: Int = 1, maxDepth: Int = 2, disabled: Set<String> = []) {
        let screens = (0..<screenCount).map {
            RestorerScreen(x: CGFloat($0) * 2400, name: "Restore \($0)")
        }
        self.screens = screens
        displayManager = DisplayManager(screenSource: { screens })
        workspaceManager = WorkspaceManager(displayManager: displayManager)
        workspaceManager.disabledMonitors = disabled
        workspaceManager.initializeMonitors()
        var io: ((@escaping () -> UInt64) -> FrameSizingIO)?
        engine = TilingEngine(displayManager: displayManager,
                              frameSizingIOFactory: { _, generation in io!(generation) })
        for screen in screens { engine.maxSplitsPerMonitor[screen.localizedName] = maxDepth }
        let focusBorder = FocusBorder()
        let revalidation = MinimaRevalidation()
        orchestrator = WorkspaceOrchestrator(
            workspaceManager: workspaceManager,
            tilingEngine: engine,
            accessibility: AccessibilityManager(),
            displayManager: displayManager,
            cursorManager: CursorManager(),
            stateCache: cache,
            focusController: FocusStateController(focusBorder: focusBorder),
            focusBorder: focusBorder,
            dimmingOverlay: DimmingOverlay(),
            suppressions: SuppressionRegistry(),
            revalidation: revalidation)
        revalidation.workspaceFor = { [workspaceManager] in workspaceManager.workspaceFor($0) }
        // the retry timer never fires here; tests read what was recorded
        recovery.schedule = { _, _ in }
        io = { [unowned self] generation in self.frameIO(generation) }
        orchestrator.allWindows = { [unowned self] in self.all }
        orchestrator.tileAllVisibleSpaces = { [unowned self] _ in self.retileVisible() }
    }

    var all: [HyprWindow] { windows.values.sorted { $0.windowID < $1.windowID } }

    var scratchpadIDs: Set<CGWindowID> = []

    /// Hypr+L's controller, made on first use
    private(set) lazy var floating: FloatingWindowController = {
        let border = FocusBorder()
        let controller = FloatingWindowController(
            stateCache: cache, suppressions: SuppressionRegistry(), workspaceManager: workspaceManager,
            tilingEngine: engine, displayManager: displayManager, accessibility: AccessibilityManager(),
            cursorManager: CursorManager(), focusController: FocusStateController(focusBorder: border),
            focusBorder: border, dimmingOverlay: DimmingOverlay())
        controller.isWindowSizeSettable = { _ in true }
        controller.retile = { [unowned self] prepare in prepare(); retileVisible() }
        orchestrator.isFloatingWorkspace = { [unowned controller] in controller.isFloatingWorkspace($0) }
        hasFloating = true
        return controller
    }()
    private var hasFloating = false
    var wiresFloatingMode = false

    var restorer: LayoutRestorer {
        var restorer = LayoutRestorer(engine: engine, orchestrator: orchestrator, workspaceManager: workspaceManager,
                                      stateCache: cache, recovery: recovery,
                                      isScratchpad: { [scratchpadIDs] in scratchpadIDs.contains($0) },
                                      ref: { Self.ref($0.windowID) })
        if wiresFloatingMode {
            restorer.endFloatingMode = { [floating] workspaces, windows in
                floating.endFloatingMode(on: workspaces, windows: windows, reason: "layout restore")
            }
        }
        return restorer
    }

    /// Hypr+L on screen `index`'s workspace. its retile floats every window
    func floatWorkspace(on index: Int = 0) {
        let ws = visible(on: index)
        floating.toggleWorkspaceFloating(ws, on: screens[index], walk: { [unowned self] in all })
    }

    static func ref(_ id: CGWindowID) -> SavedWindowRef {
        SavedWindowRef(bundleID: "app.\(id)", title: "w\(id)")
    }

    private func frameIO(_ generation: @escaping () -> UInt64) -> FrameSizingIO {
        FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { [unowned self] id, size, _ in
                sizesWritten.append((id, size))
                let floor = floors[id] ?? .zero
                if !ignoresWrites.contains(id) {
                    frames[id]?.size = CGSize(width: max(size.width, floor.width),
                                              height: max(size.height, floor.height))
                }
                return .success
            },
            writePosition: { [unowned self] id, point, _ in
                if !ignoresWrites.contains(id) { frames[id]?.origin = point }
                return .success
            },
            readPosition: { [unowned self] id, _ in (.success, frames[id]?.origin) },
            readSize: { [unowned self] id, _ in (.success, frames[id]?.size) },
            now: { [unowned self] in clock },
            sleep: { [unowned self] in clock += $0 },
            currentGeneration: generation)
    }

    /// assign `ids` to `workspace`, tiled on its home screen unless `tile` is false
    @discardableResult
    func fill(_ workspace: Int, _ ids: [Int], tile: Bool = true, screen: NSScreen? = nil) -> [HyprWindow] {
        let made: [HyprWindow] = ids.map { raw in
            let pid = pid_t(91000 + raw)
            let window = HyprWindow(element: AXUIElementCreateApplication(pid),
                                    windowID: CGWindowID(raw), ownerPID: pid)
            frames[window.windowID] = CGRect(x: 20 + (raw % 50) * 30, y: 20, width: 120, height: 120)
            cache.cachedWindows[window.windowID] = window
            windows[window.windowID] = window
            workspaceManager.assignWindow(window.windowID, toWorkspace: workspace)
            return window
        }
        if tile {
            let screen = screen ?? workspaceManager.homeScreenForWorkspace(workspace)!
            let result = engine.tileWindows(made, onWorkspace: workspace, screen: screen)
            precondition(result.published, "fixture workspace \(workspace) did not tile")
        }
        return made
    }

    func visible(on index: Int) -> Int { workspaceManager.workspaceForScreen(screens[index]) }

    func hidden(on index: Int, skipping: Int = 0) -> Int {
        let visible = visible(on: index)
        return workspaceManager.workspacesAnchoredTo(screens[index]).filter { $0 != visible }[skipping]
    }

    func workspace(of raw: Int) -> Int? { workspaceManager.workspaceFor(CGWindowID(raw)) }

    /// observed floors the engine already knows and, unless `enforced` is
    /// false, the fake app enforces. a zero side is no floor on that axis
    func observe(_ floors: [CGWindowID: CGSize], enforced: Bool = true) {
        for (id, floor) in floors {
            guard let window = windows[id] else { continue }
            window.observedMinSize = floor
            window.minSizeProvenance = .observed
            if enforced { self.floors[id] = floor }
        }
        engine.primeMinimumSizes(floors.keys.compactMap { windows[$0] })
    }

    func tree(_ workspace: Int, on index: Int = 0) -> BSPTree? {
        engine.existingTree(forWorkspace: workspace, screen: screens[index])
    }

    /// the usable rect of screen `index`, which is the layout rect here
    func rect(on index: Int = 0) -> CGRect { displayManager.cgRect(for: screens[index]) }

    func treeIDs(_ workspace: Int) -> Set<CGWindowID> {
        screens.reduce(into: Set<CGWindowID>()) { ids, screen in
            ids.formUnion(engine.existingTree(forWorkspace: workspace, screen: screen)?
                .allWindows.map(\.windowID) ?? [])
        }
    }

    func shape(_ workspace: Int) -> LayoutNode? {
        engine.layoutTree(forWorkspace: workspace, ref: { Self.ref($0.windowID) })
    }

    func retileVisible() {
        for screen in screens where !workspaceManager.isMonitorDisabled(screen) {
            let ws = workspaceManager.workspaceForScreen(screen)
            // the production pass floats a floating workspace's strays first
            if hasFloating {
                let onWorkspace = workspaceManager.windowIDs(onWorkspace: ws).sorted().compactMap { windows[$0] }
                floating.floatStrays(onWorkspace, onWorkspace: ws, screen: screen)
            }
            let list = workspaceManager.windowIDs(onWorkspace: ws).sorted().compactMap { windows[$0] }
                .filter { !cache.floatingWindowIDs.contains($0.windowID) }
            let result = engine.tileWindows(list, onWorkspace: ws, screen: screen)
            if notesRecovery { recovery.note(result) }
        }
    }

    /// set by `wireRecovery`: every retile reports to the recovery, as the
    /// production pass does
    private var notesRecovery = false
    private var recoveryTimers: [() -> Void] = []
    /// what the recovery floated, with its reason
    private(set) var floated: [(id: CGWindowID, reason: String)] = []

    /// the admission recovery as `WindowManager` wires it, on this rig's
    /// state, with its timers held until `fireRecovery`
    func wireRecovery() {
        notesRecovery = true
        engine.pendingRecoverySource = { [unowned self] in recovery.pendingWindowIDs }
        recovery.schedule = { [unowned self] _, body in recoveryTimers.append(body) }
        recovery.workspaceFor = { [unowned self] in workspaceManager.workspaceFor($0) }
        recovery.homeScreenForWorkspace = { [unowned self] in workspaceManager.homeScreenForWorkspace($0) }
        recovery.isWorkspaceVisible = { [unowned self] in workspaceManager.isWorkspaceVisible($0) }
        recovery.isFloating = { [unowned self] in cache.floatingWindowIDs.contains($0) }
        recovery.liveWindow = { [unowned self] in windows[$0] }
        recovery.isReadable = { _ in true }
        recovery.isTiled = { [unowned self] id in treeIDs(workspace(of: Int(id)) ?? 0).contains(id) }
        recovery.floatInPlace = { [unowned self] window, reason in
            floated.append((window.windowID, reason))
            cache.setFloating(true, window: window)
        }
        recovery.retileAfterFallback = { [unowned self] _, _ in
            retileVisible()
            return []
        }
        recovery.frameOf = { [unowned self] in frames[$0.windowID] }
        recovery.usableFrame = { [unowned self] in engine.displayManager.cgRect(for: $0) }
        recovery.placeOnScreen = { [unowned self] window, frame, _ in frames[window.windowID] = frame }
    }

    /// run the recovery's timers armed so far, once
    func fireRecovery() {
        let timers = recoveryTimers
        recoveryTimers = []
        for timer in timers { timer() }
    }

    func restore(_ layouts: [Int: LayoutNode],
                 unplaced: [Int: [SavedWindowRef]] = [:]) -> LayoutRestoreOutcome {
        let workspaces = Set(layouts.keys).union(unplaced.keys).sorted().map {
            WorkspaceLayout(workspace: $0, root: layouts[$0], unplaced: unplaced[$0] ?? [])
        }
        let snapshot = LayoutSnapshot(
            schemaVersion: LayoutSnapshot.currentSchemaVersion, displayKey: "restorer-test",
            timestamp: Date(), isManual: true, workspaces: workspaces)
        return restorer.restore(snapshot, windows: all)
    }

    /// every window in at most one tree, across screens and workspaces
    func assertEachWindowInOneTree(file: StaticString = #filePath, line: UInt = #line) {
        var seen: [CGWindowID: String] = [:]
        for ws in Constants.workspaceRange {
            for screen in screens {
                for w in engine.existingTree(forWorkspace: ws, screen: screen)?.allWindows ?? [] {
                    let here = "ws\(ws)@\(screen.localizedName)"
                    XCTAssertNil(seen[w.windowID], "\(w.windowID) is in \(seen[w.windowID] ?? "") and \(here)",
                                 file: file, line: line)
                    seen[w.windowID] = here
                }
            }
        }
    }
}

private func leaf(_ id: CGWindowID) -> LayoutNode { .leaf(RestorerRig.ref(id)) }

private func split(_ left: LayoutNode, _ right: LayoutNode,
                   _ override: SplitDirection? = nil) -> LayoutNode {
    .split(override: override, ratio: 0.5, userSet: false, left: left, right: right)
}

private func grid(_ a: CGWindowID, _ b: CGWindowID, _ c: CGWindowID, _ d: CGWindowID) -> LayoutNode {
    split(split(leaf(a), leaf(b), .vertical), split(leaf(c), leaf(d), .vertical), .horizontal)
}

final class LayoutRestorerTests: XCTestCase {

    func testNoSnapshotSaysSo() {
        let rig = RestorerRig()
        let outcome = rig.restorer.restore(nil, windows: rig.all)
        XCTAssertEqual(outcome.verdict, .noSnapshot)
        XCTAssertEqual(outcome.message, "No saved layout for this display setup")
    }

    func testCompleteRestoreMovesAndReshapes() {
        let rig = RestorerRig()
        let visible = rig.visible(on: 0)
        let hidden = rig.hidden(on: 0)
        rig.fill(visible, [1, 2, 4])
        rig.fill(hidden, [3])
        let savedVisible = split(leaf(2), leaf(1), .vertical)
        let savedHidden = split(leaf(3), leaf(4), .horizontal)

        let outcome = rig.restore([visible: savedVisible, hidden: savedHidden])

        XCTAssertEqual(outcome.verdict, .complete)
        XCTAssertEqual(outcome.message, "Layout restored")
        XCTAssertEqual(outcome.moved, [4: hidden])
        XCTAssertEqual(outcome.rebuilt.sorted(), [visible, hidden].sorted())
        XCTAssertEqual(rig.shape(visible), savedVisible)
        XCTAssertEqual(rig.shape(hidden), savedHidden)
        rig.assertEachWindowInOneTree()
    }

    func testNothingToDoIsAlreadyInPlace() {
        let rig = RestorerRig()
        let visible = rig.visible(on: 0)
        rig.fill(visible, [1, 2, 3])
        let saved = rig.shape(visible)!

        let outcome = rig.restore([visible: saved])

        XCTAssertEqual(outcome.verdict, .alreadyInPlace)
        XCTAssertEqual(outcome.message, "Layout already in place")
        XCTAssertEqual(outcome.rebuilt, [visible])
        XCTAssertTrue(outcome.reshaped.isEmpty)
    }

    func testMissingSavedWindowAloneIsStillComplete() {
        let rig = RestorerRig()
        let visible = rig.visible(on: 0)
        rig.fill(visible, [1, 2])

        // window 9 was saved but is not open; its leaf collapses
        let outcome = rig.restore([visible: split(leaf(1), split(leaf(2), leaf(9)), .vertical)])

        XCTAssertEqual(outcome.verdict, .complete)
        XCTAssertEqual(outcome.absent, 1)
        XCTAssertEqual(outcome.message, "Layout restored — 1 saved window not open")
        XCTAssertEqual(rig.shape(visible), split(leaf(1), leaf(2), .vertical))
    }

    func testFullDestinationRefusalIsPartial() {
        let rig = RestorerRig()
        let visible = rig.visible(on: 0)
        let hidden = rig.hidden(on: 0)
        rig.fill(visible, [1, 2, 3, 4])
        rig.fill(hidden, [5])

        // 5 belongs on the visible workspace, which is already at its four tiles
        let outcome = rig.restore([visible: split(leaf(1), split(leaf(2), leaf(5)))])

        XCTAssertEqual(outcome.verdict, .partial)
        XCTAssertEqual(outcome.refusedMoves, [5: .full(tiled: 5, capacity: 4)])
        XCTAssertEqual(outcome.message, "Layout partly restored — 1 window didn't fit")
        XCTAssertEqual(rig.workspace(of: 5), hidden)
        XCTAssertEqual(rig.treeIDs(visible), [1, 2, 3, 4])
        rig.assertEachWindowInOneTree()
    }

    func testDepthRejectionBesideARebuildIsPartial() {
        let rig = RestorerRig(maxDepth: 3)
        let visible = rig.visible(on: 0)
        let hidden = rig.hidden(on: 0)
        rig.fill(visible, [1, 2, 3])
        rig.fill(hidden, [4, 5])
        let before = rig.shape(visible)
        rig.engine.maxSplitsPerMonitor[rig.screens[0].localizedName] = 1

        // saved at depth 2 on the visible workspace, which now allows 1
        let outcome = rig.restore([visible: split(leaf(1), split(leaf(2), leaf(3))),
                                   hidden: split(leaf(5), leaf(4))])

        XCTAssertEqual(outcome.verdict, .partial)
        XCTAssertEqual(outcome.shapeFailures, [visible: .exceedsMaxDepth(2)])
        XCTAssertEqual(outcome.rebuilt, [hidden])
        XCTAssertEqual(outcome.message, "Layout partly restored — 1 workspace kept its layout")
        XCTAssertEqual(rig.shape(visible), before)
    }

    func testDepthRejectionAloneIsFailed() {
        let rig = RestorerRig(maxDepth: 3)
        let visible = rig.visible(on: 0)
        rig.fill(visible, [1, 2, 3])
        let before = rig.shape(visible)
        rig.engine.maxSplitsPerMonitor[rig.screens[0].localizedName] = 1

        let outcome = rig.restore([visible: split(leaf(1), split(leaf(2), leaf(3)))])

        XCTAssertEqual(outcome.verdict, .failed)
        XCTAssertEqual(outcome.message, "Couldn't restore layout")
        XCTAssertEqual(rig.shape(visible), before)
    }

    func testFrameVerificationRejectionKeepsLiveTreeAndReports() {
        let rig = RestorerRig()
        let visible = rig.visible(on: 0)
        rig.fill(visible, [1, 2])
        let before = rig.shape(visible)
        rig.ignoresWrites = [1]

        let outcome = rig.restore([visible: split(leaf(2), leaf(1), .vertical)])

        guard case .rejected = outcome.shapeFailures[visible] else {
            return XCTFail("expected a verification rejection, got \(String(describing: outcome.shapeFailures[visible]))")
        }
        XCTAssertEqual(outcome.verdict, .failed)
        XCTAssertTrue(outcome.rebuilt.isEmpty)
        XCTAssertEqual(rig.shape(visible), before)
    }

    /// the restored grid is refused, and 5, a newcomer smart insert found
    /// no slot for, stays where it stands: it is not handed to the
    /// admission recovery, as next
    func testARefusedRestoreLeavesASmartInsertRefusalAlone() {
        let rig = RestorerRig()
        let visible = rig.visible(on: 0)
        rig.fill(visible, [1, 2, 3, 4])
        rig.fill(visible, [5], tile: false)
        let before = rig.shape(visible)
        let standing = rig.frames[5]
        rig.ignoresWrites = [1]

        let outcome = rig.restore([visible: grid(4, 3, 2, 1)])

        guard case .rejected = outcome.shapeFailures[visible] else {
            return XCTFail("expected a verification rejection, got \(String(describing: outcome.shapeFailures[visible]))")
        }
        XCTAssertEqual(rig.shape(visible), before)
        XCTAssertTrue(rig.recovery.pendingWindowIDs.isEmpty, "\(rig.recovery.pendingWindowIDs)")
        XCTAssertEqual(rig.frames[5], standing)
    }

    func testRefusedIncumbentIsReported() {
        let rig = RestorerRig(maxDepth: 3)
        let visible = rig.visible(on: 0)
        rig.fill(visible, [1, 2, 3, 4, 5])
        let before = rig.shape(visible)
        rig.engine.maxSplitsPerMonitor[rig.screens[0].localizedName] = 2

        let outcome = rig.restore([visible: grid(1, 2, 3, 4)])

        XCTAssertEqual(outcome.shapeFailures, [visible: .refusedIncumbents([5])])
        XCTAssertEqual(outcome.verdict, .failed)
        XCTAssertEqual(rig.shape(visible), before)
        XCTAssertEqual(rig.treeIDs(visible), [1, 2, 3, 4, 5])
    }

    func testRefusedNewcomerIsPartialAndGoesToRecovery() {
        let rig = RestorerRig()
        let visible = rig.visible(on: 0)
        rig.fill(visible, [1, 2, 3, 4])
        // just opened, assigned, never admitted
        rig.fill(visible, [5], tile: false)

        let outcome = rig.restore([visible: grid(4, 3, 2, 1)])

        XCTAssertEqual(outcome.verdict, .partial)
        XCTAssertEqual(outcome.refusedNewcomers, [visible: [5]])
        XCTAssertEqual(outcome.message, "Layout partly restored — 1 window didn't fit")
        XCTAssertEqual(rig.shape(visible), grid(4, 3, 2, 1))
        XCTAssertEqual(rig.recovery.pendingWindowIDs, [5])
        XCTAssertEqual(rig.recovery.phase(of: 5), .awaitingRetry)
    }

    func testEverythingRefusedIsFailed() {
        let rig = RestorerRig()
        let visible = rig.visible(on: 0)
        let hidden = rig.hidden(on: 0)
        rig.fill(visible, [1, 2, 3, 4])
        rig.fill(hidden, [5])
        let before = rig.shape(visible)
        rig.ignoresWrites = [1, 2, 3, 4]

        // 5 can't join a full workspace, and the workspace refuses its new shape
        let outcome = rig.restore([visible: split(leaf(5), grid(4, 3, 2, 1))])

        XCTAssertEqual(outcome.verdict, .failed)
        XCTAssertEqual(outcome.message, "Couldn't restore layout")
        XCTAssertEqual(outcome.refusedMoves, [5: .full(tiled: 5, capacity: 4)])
        XCTAssertTrue(outcome.moved.isEmpty)
        XCTAssertTrue(outcome.rebuilt.isEmpty)
        guard case .rejected = outcome.shapeFailures[visible] else {
            return XCTFail("expected a verification rejection, got \(String(describing: outcome.shapeFailures[visible]))")
        }
        XCTAssertEqual(rig.workspace(of: 5), hidden)
        XCTAssertEqual(rig.shape(visible), before)
    }

    func testFullWorkspaceSwapRestoresEndToEnd() {
        let rig = RestorerRig()
        let visible = rig.visible(on: 0)
        let hidden = rig.hidden(on: 0)
        rig.fill(visible, [1, 2, 3, 4])
        rig.fill(hidden, [5, 6, 7, 8])

        let outcome = rig.restore([visible: grid(5, 2, 3, 4), hidden: grid(1, 6, 7, 8)])

        XCTAssertEqual(outcome.verdict, .complete)
        XCTAssertEqual(outcome.moved, [1: hidden, 5: visible])
        XCTAssertEqual(rig.shape(visible), grid(5, 2, 3, 4))
        XCTAssertEqual(rig.shape(hidden), grid(1, 6, 7, 8))
        XCTAssertEqual(rig.treeIDs(visible), [2, 3, 4, 5])
        XCTAssertEqual(rig.treeIDs(hidden), [1, 6, 7, 8])
        rig.assertEachWindowInOneTree()
    }

    func testStaleTreeOnAnotherScreenDoesNotKeepARestoredWindow() {
        let rig = RestorerRig(screenCount: 2)
        let visible = rig.visible(on: 0)
        rig.fill(visible, [1, 2])
        // a leftover ws tree on the other screen still holding window 1
        rig.engine.tileWindows([rig.windows[1]!], onWorkspace: visible, screen: rig.screens[1])

        let outcome = rig.restore([visible: split(leaf(2), leaf(1), .vertical)])

        XCTAssertEqual(outcome.verdict, .complete)
        XCTAssertEqual(rig.engine.windowIDs(inTreeForWorkspace: visible, screen: rig.screens[0]), [2, 1])
        rig.assertEachWindowInOneTree()
    }

    // MARK: - the judge at the publish point

    /// a hidden workspace's saved side-by-side pair whose observed floors
    /// only fit stacked is published stacked, still marked unverified
    func testHiddenRebuildOfAnInfeasibleSnapshotPublishesStacked() throws {
        let rig = RestorerRig()
        let hidden = rig.hidden(on: 0)
        rig.fill(hidden, [1, 2])
        rig.observe([1: CGSize(width: 1400, height: 0), 2: CGSize(width: 1400, height: 0)])
        rig.sizesWritten = []

        let outcome = rig.restore([hidden: split(leaf(1), leaf(2))])

        XCTAssertEqual(outcome.rebuilt, [hidden])
        let tree = try XCTUnwrap(rig.tree(hidden))
        XCTAssertEqual(tree.root.direction(for: rig.rect()), .vertical, "published stacked")
        XCTAssertEqual(tree.lastLayoutRect, rig.rect(), "judged for this rect")
        XCTAssertTrue(rig.sizesWritten.isEmpty, "a hidden rebuild writes nothing")
        XCTAssertEqual(rig.engine.unverifiedGeometryWindowIDs, [1, 2], "the show still verifies it")
    }

    /// a saved shape that fits keeps its pin and ratios
    func testHiddenRebuildOfAFittingSnapshotKeepsItsShape() {
        let rig = RestorerRig()
        let hidden = rig.hidden(on: 0)
        rig.fill(hidden, [1, 2])
        rig.observe([1: CGSize(width: 400, height: 0), 2: CGSize(width: 400, height: 0)])
        let saved = split(leaf(2), leaf(1), .vertical)

        _ = rig.restore([hidden: saved])

        XCTAssertEqual(rig.shape(hidden), saved)
        XCTAssertEqual(rig.tree(hidden)?.root.splitOverrideIsAutomatic, false, "still the saved pin")
    }

    /// a visible restore of a shape that cannot fit writes the stacked one
    /// first: no side-by-side size ever goes out
    func testVisibleRestoreReshapesBeforeWriting() throws {
        let rig = RestorerRig()
        let visible = rig.visible(on: 0)
        rig.fill(visible, [1, 2])
        rig.observe([1: CGSize(width: 1400, height: 0), 2: CGSize(width: 1400, height: 0)])
        rig.sizesWritten = []
        let inner = rig.rect().insetBy(dx: rig.engine.outerPadding, dy: rig.engine.outerPadding)

        let outcome = rig.restore([visible: split(leaf(2), leaf(1))])

        XCTAssertEqual(outcome.rebuilt, [visible])
        XCTAssertFalse(rig.sizesWritten.isEmpty)
        XCTAssertTrue(rig.sizesWritten.allSatisfy { abs($0.1.width - inner.width) < 0.5 },
                      "every size written is stacked: \(rig.sizesWritten)")
        XCTAssertEqual(rig.tree(visible)?.root.direction(for: rig.rect()), .vertical)
    }

    /// windows already standing on the restored shape, under a learned
    /// floor that rules it out. the floor fits once the split moves, so the
    /// pass writes next's pre-shape, as next does, and the floor stays
    func testVisibleRestoreAlreadyStandingWritesNextsPreShape() throws {
        let rig = RestorerRig()
        let visible = rig.visible(on: 0)
        rig.fill(visible, [1, 2])
        let saved = try XCTUnwrap(rig.shape(visible))
        let standing = try XCTUnwrap(rig.frames[1]).width
        // learned, but the app takes less
        rig.observe([1: CGSize(width: 1400, height: 0)], enforced: false)
        XCTAssertLessThan(standing, 1400 - 10, "precondition: the floor is above what 1 stands at")
        rig.sizesWritten = []

        let outcome = rig.restore([visible: saved])

        XCTAssertEqual(outcome.rebuilt, [visible])
        XCTAssertEqual(rig.sizesWritten.first { $0.0 == 1 }?.1.width ?? 0, 1400, accuracy: 0.5,
                       "pre-shaped to the floor: \(rig.sizesWritten)")
        XCTAssertNotEqual(rig.shape(visible), saved, "the ratio moved")
        XCTAssertEqual(rig.tree(visible)?.root.direction(for: rig.rect()), .horizontal, "no reshape")
        XCTAssertEqual(rig.engine.knownMinimumSizes[1]?.size.width ?? 0, 1400, accuracy: 1,
                       "the floor stays")
    }

    /// a fallback pin comes back from a snapshot as a user pin. when it
    /// blocks the fit, it gives way like any user pin after a display change
    func testARestoredFallbackPinGivesWayWhenItBlocksFit() throws {
        let rig = RestorerRig()
        let hidden = rig.hidden(on: 0)
        rig.fill(hidden, [1, 2])
        // too tall to stack in 1600, narrow enough side by side
        rig.observe([1: CGSize(width: 0, height: 900), 2: CGSize(width: 0, height: 900)])

        _ = rig.restore([hidden: split(leaf(1), leaf(2), .vertical)])

        let root = try XCTUnwrap(rig.tree(hidden)?.root)
        XCTAssertEqual(root.direction(for: rig.rect()), .horizontal)
        XCTAssertTrue(root.splitOverride == nil || root.splitOverrideIsAutomatic, "no user pin left")
    }

    /// the bug end to end: a hidden restore of a side-by-side pair that
    /// only fits stacked, then the reveal. the restore publishes it stacked,
    /// and the show writes it stacked: no overlap, no size under a floor
    func testHiddenSideBySideRestoreRevealsStackedWithNoOverlap() throws {
        let rig = RestorerRig()
        let visible = rig.visible(on: 0)
        let hidden = rig.hidden(on: 0)
        rig.fill(visible, [5])
        rig.fill(hidden, [1, 2])
        let floors: [CGWindowID: CGSize] = [1: CGSize(width: 1400, height: 0), 2: CGSize(width: 1400, height: 0)]
        rig.observe(floors)

        _ = rig.restore([hidden: split(leaf(1), leaf(2))])
        XCTAssertEqual(rig.tree(hidden)?.root.direction(for: rig.rect()), .vertical,
                       "published stacked while hidden")

        // parked in the corner while hidden, as a switch away leaves them
        for id: CGWindowID in [1, 2] { rig.frames[id] = CGRect(x: 2399, y: 1599, width: 1400, height: 700) }
        rig.sizesWritten = []
        _ = rig.workspaceManager.switchWorkspace(hidden, cursorScreen: rig.screens[0])
        rig.retileVisible()

        let first = try XCTUnwrap(rig.frames[1]), second = try XCTUnwrap(rig.frames[2])
        XCTAssertFalse(rig.sizesWritten.isEmpty, "the show wrote the tiles")
        XCTAssertTrue(first.intersection(second).isNull || first.intersection(second).width * first.intersection(second).height == 0,
                      "no overlap: \(first) \(second)")
        for (id, size) in rig.sizesWritten {
            XCTAssertGreaterThanOrEqual(size.width + TilingConfig.minSizeConflictSlackPx,
                                        floors[id]?.width ?? 0, "no write under \(id)'s floor")
        }
        XCTAssertEqual(first.minX, second.minX, "stacked")
        XCTAssertNotEqual(first.minY, second.minY)
        XCTAssertTrue(rig.engine.unverifiedGeometryWindowIDs.isEmpty, "the show verified it")
    }

    // MARK: - the no-fit outcome

    /// a hidden workspace's saved shape where 1 and 2 cannot share the
    /// screen any way: the restore publishes the fewest left out, hands the
    /// one it dropped to the recovery, and writes nothing
    func testHiddenRebuildWhereNothingFitsDropsTheFewest() throws {
        let rig = RestorerRig()
        let hidden = rig.hidden(on: 0)
        rig.fill(hidden, [1, 2, 3])
        rig.observe([1: CGSize(width: 1400, height: 900), 2: CGSize(width: 1400, height: 900),
                     3: CGSize(width: 400, height: 300)])
        rig.sizesWritten = []

        let outcome = rig.restore([hidden: split(leaf(1), split(leaf(2), leaf(3)))])

        XCTAssertEqual(outcome.rebuilt, [hidden])
        let kept = rig.treeIDs(hidden)
        XCTAssertEqual(kept.count, 2, "one left out: \(kept)")
        XCTAssertTrue(kept.contains(3))
        let dropped = Set<CGWindowID>([1, 2, 3]).subtracting(kept)
        XCTAssertEqual(rig.recovery.pendingWindowIDs, dropped, "handed to the recovery")
        XCTAssertTrue(rig.sizesWritten.isEmpty, "a hidden rebuild writes nothing")
    }

    /// a window dropped while its workspace is hidden keeps the workspace:
    /// it is out of every tree, but still assigned there, so occupancy and
    /// the ghost rules read it as before
    func testADroppedIncumbentOnAHiddenWorkspaceKeepsItsWorkspace() throws {
        let rig = RestorerRig()
        let hidden = rig.hidden(on: 0)
        rig.fill(hidden, [1, 2, 3])
        rig.observe([1: CGSize(width: 1400, height: 900), 2: CGSize(width: 1400, height: 900),
                     3: CGSize(width: 400, height: 300)])

        _ = rig.restore([hidden: split(leaf(1), split(leaf(2), leaf(3)))])

        let dropped = Set<CGWindowID>([1, 2, 3]).subtracting(rig.treeIDs(hidden))
        XCTAssertEqual(dropped.count, 1, "precondition: one was dropped")
        for id in dropped {
            XCTAssertEqual(rig.workspace(of: Int(id)), hidden, "\(id) keeps its workspace")
            XCTAssertTrue(rig.workspaceManager.windowIDs(onWorkspace: hidden).contains(id))
            XCTAssertFalse(rig.cache.floatingWindowIDs.contains(id), "not floated while hidden")
        }
        rig.assertEachWindowInOneTree()
    }

    /// the bug end to end, where nothing fits: three windows restored side
    /// by side on a hidden workspace. 1 and 2 cannot share the screen even
    /// stacked, but only their widths are known, so the restore publishes a
    /// stack. the reveal is refused with the originals parked, and the
    /// refusal teaches the heights. the fewest float in place at the next
    /// turn, with one notice and no refusal, and no two tiles overlap
    func testHiddenRestoreWhereNothingFitsFloatsTheFewestAtTheReveal() throws {
        let rig = RestorerRig()
        let visible = rig.visible(on: 0)
        let hidden = rig.hidden(on: 0)
        rig.fill(visible, [5])
        rig.fill(hidden, [1, 2, 3])
        rig.floors = [1: CGSize(width: 1400, height: 900), 2: CGSize(width: 1400, height: 900),
                      3: CGSize(width: 400, height: 300)]
        rig.observe([1: CGSize(width: 1400, height: 0), 2: CGSize(width: 1400, height: 0)], enforced: false)
        rig.wireRecovery()

        _ = rig.restore([hidden: split(leaf(1), split(leaf(2), leaf(3)))])
        XCTAssertEqual(rig.treeIDs(hidden), [1, 2, 3], "what is known while hidden rules nobody out")

        // parked in the corner while hidden, as a switch away leaves them
        for id: CGWindowID in [1, 2, 3] { rig.frames[id] = CGRect(x: 2399, y: 1599, width: 1400, height: 900) }
        _ = rig.workspaceManager.switchWorkspace(hidden, cursorScreen: rig.screens[0])
        let lines = loggedLines {
            rig.retileVisible()
            rig.fireRecovery()
        }

        let kept = rig.treeIDs(hidden)
        XCTAssertEqual(rig.floated.count, 1, "the fewest float: \(rig.floated)")
        XCTAssertEqual(rig.floated.first?.reason, AdmissionRecovery.fitDropCause, "no rule prompt for this cause")
        XCTAssertEqual(kept.count, 2)
        XCTAssertTrue(kept.isDisjoint(with: rig.floated.map(\.id)))
        let usable = rig.engine.displayManager.cgRect(for: rig.screens[0])
        let floatedFrame = try XCTUnwrap(rig.frames[try XCTUnwrap(rig.floated.first?.id)])
        // the reveal wrote it before the judge learned enough to leave it
        // out, so it floats where that write left it: on the screen
        XCTAssertNotEqual(floatedFrame.origin, CGPoint(x: 2399, y: 1599), "not in the corner")
        XCTAssertTrue(floatedFrame.isSubstantiallyVisible(on: usable), "on its screen: \(floatedFrame)")
        let tiles = rig.frames.filter { kept.contains($0.key) }
        for a in tiles.keys {
            for b in tiles.keys where a < b {
                let shared = tiles[a]!.intersection(tiles[b]!)
                XCTAssertTrue(shared.isNull || shared.width <= 1 || shared.height <= 1,
                              "\(a) and \(b) overlap: \(tiles)")
            }
        }
        XCTAssertEqual(lines.filter { $0.contains("verdict=cannotFit") }.count, 1,
                       "one notice: \(lines.filter { $0.hasPrefix("layout fit:") })")
        XCTAssertFalse(lines.contains { $0.contains("verdict=refused") }, "nothing refused, so nothing shakes")
        XCTAssertTrue(rig.engine.unverifiedLayouts.isEmpty, "the retile after the float verified the rest")
    }

    func testHUDTextNamesEachVerdict() {
        var outcome = LayoutRestoreOutcome()
        outcome.moved = [1: 2]
        outcome.rebuilt = [2]
        XCTAssertEqual(outcome.hud.title, "Restored")
        XCTAssertNil(outcome.hud.detail)
        outcome.refusedMoves = [3: .full(tiled: 5, capacity: 4)]
        XCTAssertEqual(outcome.hud.title, "Partly restored")
        XCTAssertEqual(outcome.hud.detail, "1 window didn't fit")
        XCTAssertFalse(outcome.hud.failed)
        outcome.moved = [:]
        outcome.rebuilt = []
        XCTAssertEqual(outcome.hud.title, "Couldn't restore")
        XCTAssertTrue(outcome.hud.failed)
        XCTAssertEqual(LayoutRestoreOutcome.noSnapshot.hud.title, "No saved layout")
    }

    // a window sent to a hidden workspace joins its tree only when shown;
    // a save still has to know which workspace it is on
    func testCaptureKeepsAWindowParkedOnAHiddenWorkspace() {
        let rig = RestorerRig()
        let visible = rig.visible(on: 0)
        let hidden = rig.hidden(on: 0)
        rig.fill(visible, [1, 2])
        rig.fill(hidden, [3], tile: false)

        let layouts = rig.restorer.capture()

        XCTAssertEqual(layouts.map(\.workspace), [visible, hidden])
        XCTAssertEqual(layouts[0].unplaced, [])
        XCTAssertNil(layouts[1].root)
        XCTAssertEqual(layouts[1].unplaced, [RestorerRig.ref(3)])
    }

    // floaters, scratchpad members and closed-but-alive windows are never saved
    func testCaptureSkipsFloatersScratchpadAndGhosts() {
        let rig = RestorerRig()
        let hidden = rig.hidden(on: 0)
        rig.fill(hidden, [1, 2, 3, 4], tile: false)
        rig.cache.floatingWindowIDs = [1]
        rig.scratchpadIDs = [2]
        rig.cache.hiddenWindowIDs = [3]

        let layouts = rig.restorer.capture()

        XCTAssertEqual(layouts.first { $0.workspace == hidden }?.unplaced, [RestorerRig.ref(4)])
    }

    func testUnplacedSavedWindowMovesBackToItsWorkspace() {
        let rig = RestorerRig()
        let visible = rig.visible(on: 0)
        let hidden = rig.hidden(on: 0)
        rig.fill(visible, [1, 2, 3])

        let outcome = rig.restore([visible: split(leaf(1), leaf(2))],
                                  unplaced: [hidden: [RestorerRig.ref(3)]])

        XCTAssertEqual(outcome.moved, [3: hidden])
        XCTAssertEqual(rig.workspace(of: 3), hidden)
        XCTAssertEqual(outcome.verdict, .complete)
        rig.assertEachWindowInOneTree()
    }

    // MARK: - Hypr+L's floating mode

    // a restore ends the mode on the workspaces it lays out, so the saved
    // shape is what the user gets, as after Retile All
    func testARestoreEndsTheFloatingModeAndHonorsTheLayout() {
        let rig = RestorerRig()
        rig.wiresFloatingMode = true
        let visible = rig.visible(on: 0)
        rig.fill(visible, [1, 2, 3])
        rig.floatWorkspace()
        XCTAssertTrue(rig.floating.isFloatingWorkspace(visible))
        XCTAssertTrue(rig.treeIDs(visible).isEmpty)
        let saved = split(leaf(3), split(leaf(1), leaf(2), .horizontal), .vertical)

        let outcome = rig.restore([visible: saved])

        XCTAssertFalse(rig.floating.isFloatingWorkspace(visible))
        XCTAssertTrue(rig.cache.floatingWindowIDs.isEmpty)
        XCTAssertEqual(outcome.matched, 3)
        XCTAssertEqual(rig.shape(visible), saved)
        rig.assertEachWindowInOneTree()
    }

    // a saved workspace with no tree whose windows are already on it: the
    // restore moves nothing and rebuilds nothing, and ending the mode still
    // tiles them
    func testARestoreWithNoTreeTilesWhatTheModeLetGo() {
        let rig = RestorerRig()
        rig.wiresFloatingMode = true
        let visible = rig.visible(on: 0)
        rig.fill(visible, [1, 2])
        rig.floatWorkspace()
        XCTAssertTrue(rig.treeIDs(visible).isEmpty)

        let outcome = rig.restore([:], unplaced: [visible: [RestorerRig.ref(1), RestorerRig.ref(2)]])

        XCTAssertFalse(rig.floating.isFloatingWorkspace(visible))
        XCTAssertTrue(rig.cache.floatingWindowIDs.isEmpty)
        XCTAssertEqual(rig.treeIDs(visible), [1, 2])
        XCTAssertTrue(outcome.moved.isEmpty)
        XCTAssertEqual(outcome.verdict, .complete, "the layout changed")
        rig.assertEachWindowInOneTree()
    }

    // the mode stays on a workspace the snapshot does not name
    func testARestoreLeavesTheModeOnAnotherWorkspace() {
        let rig = RestorerRig()
        rig.wiresFloatingMode = true
        let visible = rig.visible(on: 0)
        let hidden = rig.hidden(on: 0)
        rig.fill(visible, [1, 2])
        rig.floatWorkspace()

        _ = rig.restore([:], unplaced: [hidden: [RestorerRig.ref(9)]])

        XCTAssertTrue(rig.floating.isFloatingWorkspace(visible))
        XCTAssertEqual(rig.cache.floatingWindowIDs, [1, 2])
    }

    // a batch move onto a floating workspace: the tile leaves its tree and
    // floats where it stands, as moveToWorkspace sends one
    func testABatchMoveOntoAFloatingWorkspaceFloatsTheTile() {
        let rig = RestorerRig(screenCount: 2)
        let source = rig.visible(on: 0)
        let target = rig.visible(on: 1)
        rig.fill(source, [1, 2])
        rig.fill(target, [3])
        rig.floatWorkspace(on: 1)
        let before = rig.frames[1]

        let result = rig.orchestrator.moveWindows([(rig.windows[1]!, target)])

        XCTAssertEqual(result.moved, [1: target])
        XCTAssertTrue(rig.cache.floatingWindowIDs.contains(1))
        XCTAssertEqual(rig.treeIDs(source), [2])
        XCTAssertTrue(rig.treeIDs(target).isEmpty)
        XCTAssertEqual(rig.frames[1]?.size, before?.size, "no tile frame written")
        rig.assertEachWindowInOneTree()
    }

    // a parked tile is floated by the pass that lays the workspace out
    // (`floatStrays`), which brings it out of the hide corner. without that
    // pass it is still no tile
    func testABatchMoveOfAParkedTileLeavesTheFloatToThePass() {
        let rig = RestorerRig(screenCount: 2)
        let target = rig.visible(on: 1)
        let parked = rig.hidden(on: 0)
        rig.fill(parked, [5], tile: false)
        rig.floatWorkspace(on: 1)
        var floatedByTheMove: Bool?
        rig.orchestrator.tileAllVisibleSpaces = { [unowned rig] _ in
            floatedByTheMove = rig.cache.floatingWindowIDs.contains(5)
            rig.retileVisible()
        }

        let result = rig.orchestrator.moveWindows([(rig.windows[5]!, target)])

        XCTAssertEqual(result.moved, [5: target])
        XCTAssertEqual(floatedByTheMove, false)
        XCTAssertTrue(rig.cache.floatingWindowIDs.contains(5), "the pass floats it")
        XCTAssertTrue(rig.treeIDs(target).isEmpty)
    }

    // a tiling destination takes the tile as before
    func testABatchMoveOntoATilingWorkspaceStillTiles() {
        let rig = RestorerRig(screenCount: 2)
        let source = rig.visible(on: 0)
        let target = rig.visible(on: 1)
        rig.fill(source, [1, 2])
        rig.fill(target, [3])
        rig.orchestrator.isFloatingWorkspace = { _ in false }

        let result = rig.orchestrator.moveWindows([(rig.windows[1]!, target)])

        XCTAssertEqual(result.moved, [1: target])
        XCTAssertFalse(rig.cache.floatingWindowIDs.contains(1))
        XCTAssertEqual(rig.treeIDs(target), [1, 3])
    }

    // mid-transition the key and the trees are in flux; save and restore wait
    func testSaveAndRestoreWaitOutADisplayTransition() {
        XCTAssertTrue(ActionPolicy.isDroppedMidDisplayTransition(.saveLayout))
        XCTAssertTrue(ActionPolicy.isDroppedMidDisplayTransition(.restoreLayout))
        XCTAssertTrue(ActionPolicy.isDroppedMidDisplayTransition(.moveToWorkspace(2)))
        XCTAssertFalse(ActionPolicy.isDroppedMidDisplayTransition(.focusDirection(.left)))
    }

    // a Dock resize or arrangement drag settles under the same key and must
    // not pull back an older snapshot
    func testOnlyANewDisplaySetRestoresAfterSettle() {
        XCTAssertFalse(DisplaySettle.restoresAfterSettle(from: "A:1512x982", to: "A:1512x982"))
        XCTAssertTrue(DisplaySettle.restoresAfterSettle(from: "A:1512x982|B:2560x1440", to: "A:1512x982"))
        XCTAssertTrue(DisplaySettle.restoresAfterSettle(from: "A:1512x982", to: "A:1512x982|B:2560x1440"))
    }

    // saving changes no layout, so a pending admission retry stays armed
    func testSaveLeavesPendingRecoveryAloneButRestoreCancelsIt() {
        XCTAssertFalse(ActionPolicy.cancelsPendingRecovery(.saveLayout))
        XCTAssertTrue(ActionPolicy.cancelsPendingRecovery(.restoreLayout))
    }
}
