// One BSP tree per `(workspace, screen)` pair plus the orchestration
// surface that drives smart insert, swap, split toggling, two-pass
// readback, and min-size memory.

import Cocoa

/// Stable key for a `(workspace, screen)` tree.
private struct TilingKey: Hashable {
    let workspace: Int
    let screenID: Int

    init(workspace: Int, screen: NSScreen) {
        self.workspace = workspace
        self.screenID = Int(screen.frame.origin.x * 10000 + screen.frame.origin.y)
    }
}

private struct TiledDragOccluderContext: Equatable {
    let workspace: Int
    let physicalDisplayID: CGDirectDisplayID
    let usableFrame: CGRect
    let floatingIDs: Set<CGWindowID>
}

/// Owner of every BSP tree HyprMac maintains.
///
/// One tree per `(workspace, screen)` pair. Keeps gap/padding tunables,
/// per-screen depth overrides, min-size memory, and typed admission refusals. Public surface owns smart insert, swap, split toggling,
/// readback-driven settle/conflict resolution, and tree migration on
/// monitor reconnect.
///
/// Threading: main-thread only.
class TilingEngine {
    struct PreparedSoleWindowTransfer {
        fileprivate let generation: UInt64
        fileprivate let workspace: Int
        fileprivate let screen: NSScreen
        fileprivate let candidate: BSPTree
        fileprivate let originals: [CGWindowID: CGRect]
        fileprivate let windows: [HyprWindow]
        fileprivate let restorationReach: CGRect
    }

    enum SoleWindowTransferResult {
        case prepared(PreparedSoleWindowTransfer)
        case refusedRestored(FrameSizingFailure)
        case degraded(FrameSizingFailure)
    }

    enum SoleWindowTransferRestoration {
        case restored
        case degraded(FrameSizingFailure)
    }

    enum SoleWindowParkingResult {
        case parked
        case degraded(FrameSizingFailure)
    }
    /// Result of applying a verified layout. Same shape as
    /// `FrameSizingTransaction.Outcome`, in a separate flow, but carries `restorationAttempted`,
    /// which says whether a rollback ran at all, and the progress of both
    /// attempts. Publication and cache recovery read the progress: the
    /// candidate's written set and the restoration's are different sets.
    enum LayoutApplicationOutcome: Equatable {
        case accepted(actualFrames: [CGWindowID: CGRect],
                      progress: FrameSizingProgressReport)
        case rejectedRestored(reason: FrameSizingFailure,
                              actualFrames: [CGWindowID: CGRect],
                              progress: FrameSizingProgressReport)
        case degraded(candidateReason: FrameSizingFailure,
                      restorationReason: FrameSizingFailure?,
                      restorationAttempted: Bool,
                      actualFrames: [CGWindowID: CGRect],
                      progress: FrameSizingProgressReport)
        /// a user action `LayoutFit` judged could not fit. nothing was
        /// written, no glide went out and the key keeps its mark state.
        /// `conflict` is the window furthest over its slot: the one to shake
        case refusedBeforeWriting(conflict: CGWindowID)
    }

    /// One `(workspace, screen)` whose last layout attempt did not leave
    /// verified geometry behind, with the ids involved. Tests and the state
    /// dump's id set read this.
    struct UnverifiedLayout {
        let workspace: Int
        /// nil when the screen that owned the key is gone.
        let screen: NSScreen?
        /// every id the failed attempt targeted, plus whatever the live
        /// tree still holds for that key.
        let windowIDs: Set<CGWindowID>
        /// ids the failed attempt had just inserted into its candidate.
        /// Empty for a retile, a swap or a drag.
        let insertedIDs: Set<CGWindowID>
    }

    /// What one tiling pass did with the windows it had just inserted.
    ///
    /// The failure's own window id is not the newcomer's id. A candidate
    /// fails on whichever window refused its frame, and that is usually an
    /// incumbent — Safari 21611 refused while 26016 was the new window. So
    /// the newcomers are carried here, by the ids the pass inserted, and the
    /// ones that did not survive publication are `failedInsertedIDs`.
    struct AdmissionResult {
        let workspace: Int
        let screen: NSScreen
        /// the generation the pass ran under. A retry ignores the minima
        /// this pass observed at or after it.
        let generation: UInt64
        /// ids the pass smart-inserted into its candidate.
        let insertedIDs: Set<CGWindowID>
        /// ids the live tree holds once the pass is over. On a failure this
        /// is the prior membership, so it never contains a newcomer.
        let publishedIDs: Set<CGWindowID>
        /// why the layout was not accepted. nil when it was.
        let failure: FrameSizingFailure?
        /// incumbents the rollback verifiably put back on their originals,
        /// against the strict one point bound. Empty when no rollback ran
        /// or it failed, which is also when the prior tree stops speaking
        /// for the screen — and when the rollback had nobody to put back,
        /// because every target was a newcomer it left in place.
        let restoredIDs: Set<CGWindowID>
        /// newcomers refused before sizing; recovery floats these without a retry.
        let refusedIDs: Set<CGWindowID>
        /// a window left this key since its last accepted layout, so the
        /// frames on screen still hold its gap.
        var vacated = false
        /// incumbents the no-fit outcome left out of the tree, because no
        /// shape holds them with the rest. recovery floats these in place,
        /// without a retry, like the refused newcomers.
        var droppedIDs: Set<CGWindowID> = []

        /// newcomers this pass could not leave tiled.
        var failedInsertedIDs: Set<CGWindowID> { insertedIDs.subtracting(publishedIDs) }
        /// every window this pass left outside the tree, however it got
        /// there: newcomers, and incumbents dropped for fit.
        var strandedIDs: Set<CGWindowID> { failedInsertedIDs.union(refusedIDs).union(droppedIDs) }
        /// whether the rollback put every one of its targets back.
        var restorationVerified: Bool { !restoredIDs.isEmpty }
        var published: Bool { failure == nil }
    }

    /// Incumbents a publish point (a display change, a resume, a layout
    /// restore) left out of `workspace`'s tree because no shape holds them.
    /// `WindowManager` hands them to the admission recovery, which floats
    /// them in place.
    struct FitDrop {
        let workspace: Int
        let screen: NSScreen
        let generation: UInt64
        let ids: Set<CGWindowID>
    }

    /// What a forced insert did. The old optional return said "no eviction"
    /// and "nothing happened" with the same `nil`, so a caller could not
    /// tell a tiled window from a refused one.
    enum ForceInsertResult: Equatable {
        case alreadyPresent
        case inserted
        case failed(ForceInsertFailure)
    }

    enum ForceInsertFailure: Equatable {
        /// no available leaf accepts the window.
        case noFittingSlot
        /// the window fit the tree but the screen did not accept the layout.
        case layoutRejected(FrameSizingFailure)
        /// it keeps a length no slot here can hold, as it showed before;
        /// refused before writing anything
        case keepsFixedSize(FixedSize)
    }

    /// One slot's reason for refusing an incoming window, with where the
    /// bound that refused it came from.
    ///
    /// There is one of these per leaf the search tried, never a single
    /// "largest free slot": which leaf can take a window depends on the split
    /// direction, the ratios and the tenant already sitting there, so one
    /// number would be a fiction.
    struct FitRefusal: Equatable {
        /// `learned` is a bound the app refused (`observed` provenance),
        /// `appHint` a bound another window of the same app refused, `seeded`
        /// an `AXMinimumSize` value nothing has tested, and `structural` a
        /// depth, count or slot-geometry limit no attempt can talk its way
        /// out of.
        enum Source: String { case learned, appHint, seeded, structural }

        let incoming: CGWindowID
        /// the tenant of the leaf that refused. nil for an empty leaf.
        let tenant: CGWindowID?
        let slot: CGSize
        let incomingMinimum: CGSize
        let tenantMinimum: CGSize
        let axis: String
        let source: Source
    }

    /// What a fit check says about an explicit user request.
    enum AdmissionOutlook: Equatable {
        case fits
        /// nothing but learned bounds or app hints is in the way. One real
        /// attempt would settle whether they are still true.
        case revalidatable([FitRefusal])
        /// refused for something an attempt cannot change — a seeded bound
        /// that survived the bypass, or structure.
        case refused([FitRefusal])
    }

    /// How far forward an explicit revalidation's bypass reaches: past every
    /// generation there will ever be, so every observed entry is covered.
    ///
    /// The admission retry ignores only bounds recorded *before* the
    /// admission it is retrying, because those are the ones that might be
    /// stale. A user asking again, by hand, is distrusting the whole observed
    /// record for these windows. It still erases nothing: the entries stand
    /// unless the attempt is accepted and lowers them through the ordinary
    /// reconcile path.
    static let revalidationBypassBefore: UInt64 = .max

    private var trees: [TilingKey: BSPTree] = [:]
    /// Region each scratchpad tree was last tiled into. See `layoutRect`.
    private var scratchpadRegions: [TilingKey: CGRect] = [:]
    // verified admission survives a temporary hide and a screen migration.
    private var admittedWindowIDs: [Int: Set<CGWindowID>] = [:]
    /// What the engine can't vouch for about each key's frames.
    private var ledger = GeometryLedger<TilingKey>()
    let displayManager: DisplayManager

    /// Gap between adjacent tiles, in pixels. Default from
    /// `TilingConfig.defaultGap`; runtime-tunable from the settings UI.
    var gapSize: CGFloat = TilingConfig.defaultGap {
        didSet { if gapSize != oldValue { beginLayoutGeneration() } }
    }

    /// Padding between tiles and the screen edge, in pixels.
    /// Runtime-tunable.
    var outerPadding: CGFloat = TilingConfig.defaultOuterPadding {
        didSet { if outerPadding != oldValue { beginLayoutGeneration() } }
    }

    /// Per-screen max BSP depth overrides, keyed by
    /// `NSScreen.localizedName`. Falls back to
    /// `TilingConfig.defaultMaxDepth` for screens without an override.
    var maxSplitsPerMonitor: [String: Int] = [:] {
        didSet { if maxSplitsPerMonitor != oldValue { beginLayoutGeneration() } }
    }

    /// Effective max depth for `screen`, honoring any per-screen
    /// override.
    func maxDepth(for screen: NSScreen) -> Int {
        maxSplitsPerMonitor[screen.localizedName] ?? TilingConfig.defaultMaxDepth
    }

    /// `maxDepth(for:)` of the live screen `key` sits on, else the default:
    /// the one limit smart insert and the fit judge share
    private func maxDepth(for key: TilingKey) -> Int {
        displayManager.screens.first { TilingKey(workspace: key.workspace, screen: $0) == key }
            .map { maxDepth(for: $0) } ?? TilingConfig.defaultMaxDepth
    }

    /// Extra room at the bottom of one workspace's tiles, in points. Only
    /// the tutorial sets it, for its practice workspace, so the lesson card
    /// covers no tile; it lives in memory and is cleared when practice ends.
    var workspaceBottomInsets: [Int: CGFloat] = [:] {
        didSet { if workspaceBottomInsets != oldValue { beginLayoutGeneration() } }
    }

    /// `rect` (CG, y down) with `bottom` taken off its lower edge, keeping
    /// at least half its height.
    static func insetBottom(_ rect: CGRect, by bottom: CGFloat?) -> CGRect {
        guard let bottom, bottom > 0 else { return rect }
        var out = rect
        out.size.height -= min(bottom, rect.height / 2)
        return out
    }

    /// Per-screen outer padding overrides, keyed by `NSScreen.localizedName`.
    /// A side without one pads that edge with `outerPadding`.
    var outerPaddingPerMonitor: [String: EdgePadding] = [:] {
        didSet { if outerPaddingPerMonitor != oldValue { beginLayoutGeneration() } }
    }

    /// The rect BSP layout insets by `outerPadding` on every edge. Each
    /// overridden side moves only its own edge (CG, y down: top is minY,
    /// bottom is maxY), so the padded top lands at `usable.minY + top` and
    /// a side without an override keeps `outerPadding`. Each side clamps to
    /// half its dimension against a hand-edited value, and two sides that
    /// would meet keep 1 pt between them so the rect never inverts.
    static func tilingRect(_ usable: CGRect, outerPadding: CGFloat, padding: EdgePadding?) -> CGRect {
        guard let padding, !padding.isEmpty else { return usable }
        func inset(_ value: CGFloat?, _ span: CGFloat) -> CGFloat {
            value.map { min(max($0, 0), span / 2) } ?? outerPadding
        }
        let top = inset(padding.top, usable.height)
        let left = inset(padding.left, usable.width)
        let bottom = min(inset(padding.bottom, usable.height), usable.height - top - 1)
        let right = min(inset(padding.right, usable.width), usable.width - left - 1)
        // BSPTree insets by outerPadding again, so each edge moves by the difference
        return CGRect(x: usable.minX + left - outerPadding,
                      y: usable.minY + top - outerPadding,
                      width: usable.width - left - right + 2 * outerPadding,
                      height: usable.height - top - bottom + 2 * outerPadding)
    }

    /// Minimum child dimension (px) below which smart insert
    /// backtracks to a shallower leaf.
    var minSlotDimension: CGFloat = TilingConfig.minSlotDimension {
        didSet { if minSlotDimension != oldValue { beginLayoutGeneration() } }
    }

    private let minSizes = MinSizeMemory()
    /// generation at which each window last had an `.observed` minimum
    /// recorded. Only the bypass reads it.
    private var observedMinimumGeneration: [CGWindowID: UInt64] = [:]
    /// the declared minimum each window last logged as not enforced
    private var declaredFloorReported: [CGWindowID: CGSize] = [:]
    /// uptime at each window's assignment, for the declared-limits timing logs
    private var declaredLimitsAssignedAt: [CGWindowID: TimeInterval] = [:]
    /// windows whose declared limits at their first pass were logged
    private var declaredFirstPassLogged: Set<CGWindowID> = []
    /// Injected so tests can drive the re-reads. Production hands it to the
    /// main queue.
    var scheduleDeclaredLimitsRead: (TimeInterval, @escaping () -> Void) -> Void = { delay, body in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: body)
    }
    /// when an empty assign-time read is tried again, in ms after assignment
    static let declaredLimitsRereadMilliseconds = [50, 100, 200, 400, 800, 1600, 3200, 6400]
    /// windows whose older observed minima one pass is ignoring, each with
    /// the generation to ignore them below. Per window, because two newcomers
    /// retried together were admitted at different generations and one must
    /// not inherit the other's reach. Set for one retry only.
    private var minimaBypass: [CGWindowID: UInt64]?
    /// Windows the current attempt left out because `LayoutFit` found no
    /// shape that holds them with the rest: the gate's, before the first
    /// write (`commitGateDrops`), the parked follow-up's re-ask once its
    /// tree is kept, or one the parked follow-up chose. Empty between attempts: the attempt's
    /// end (`endAttemptDrops`) routes them and clears it.
    private var passFitDrops: Set<CGWindowID> = []
    /// what the attempts under `collectingFitDrops` left out, for a caller
    /// that reports them (`tileWindows`, `rebuildTree`)
    private var collectedFitDrops: Set<CGWindowID>?
    /// the drops of a user action's attempts, routed once the action has
    /// put its trees back (`pressing`)
    private var pressDrops: [FitDrop]?
    /// Called once an attempt's dropped incumbents are queued.
    /// `WindowManager` hands `takeFitDrops()` to the admission recovery,
    /// which floats them in place (centered when off screen).
    var fitDropsQueued: () -> Void = {}
    /// every window a layout of the current verified attempt placed,
    /// written or accepted in place. the unplaced-member check reads it
    private var passPlacedIDs: Set<CGWindowID> = []
    /// drops made where nothing is written, waiting for `takeFitDrops`
    private var pendingFitDrops: [FitDrop] = []
    /// incumbents dropped for fit, with the workspace each left. a pass on
    /// that workspace leaves them out while the recovery still holds them
    private var fitDroppedIDs: [CGWindowID: Int] = [:]
    /// set while `retryAdmission` runs: the incumbents every pass in it dropped
    private var retryDrops: Set<CGWindowID>?
    /// One bounded topology retry for automatic admission recovery. This is
    /// never enabled for ordinary retiles, explicit insertion, or drag.
    private var admissionTopologyRecovery = false
    /// The admission recovery's last retry after timeouts. A pass that times
    /// out under it keeps what it wrote and publishes the tree unverified
    /// instead of rolling back. Set for that one retry only.
    private var keepsTimedOutAdmission = false
    private var layoutGeneration: UInt64 = 0
    var currentLayoutGeneration: UInt64 { layoutGeneration }
    private let frameSizingIOFactory: ([CGWindowID: HyprWindow], @escaping () -> UInt64) -> FrameSizingIO
    private let tiledDragDisplayID: (NSScreen) -> CGDirectDisplayID

    init(displayManager: DisplayManager,
         frameSizingIOFactory: @escaping ([CGWindowID: HyprWindow], @escaping () -> UInt64) -> FrameSizingIO = FrameSizingIO.accessibility,
         tiledDragDisplayID: @escaping (NSScreen) -> CGDirectDisplayID = {
             ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
                 .uint32Value ?? 0
         }) {
        self.displayManager = displayManager
        self.frameSizingIOFactory = frameSizingIOFactory
        self.tiledDragDisplayID = tiledDragDisplayID
    }

    /// A key's marks describe its tree, so they go when the tree does.
    private func dropTree(_ key: TilingKey) {
        trees.removeValue(forKey: key)
        maximized.removeValue(forKey: key)
        clearLayoutMarks(key)
    }

    private func clearLayoutMarks(_ key: TilingKey) {
        ledger.clear(key)
    }

    /// Install a candidate that passed. A live tree keeps its identity, since
    /// callers compare trees with `===`.
    private func publish(_ candidate: BSPTree, over live: BSPTree?, key: TilingKey) {
        if let live { live.adopt(candidate) } else { trees[key] = candidate }
    }

    @discardableResult
    internal func beginLayoutGeneration() -> UInt64 {
        layoutGeneration &+= 1
        return layoutGeneration
    }

    /// Seed `MinSizeMemory` from current AX values for every window.
    /// Called before any layout pass so size constraints are fresh.
    func primeMinimumSizes(_ windows: [HyprWindow]) { minSizes.prime(windows) }

    /// Each window's declared floor, which caps a hint borrowed from another
    /// window of its app. Off until the window manager turns it on, so tests
    /// with fake ids never read a real window.
    var declaredMinimum: (CGWindowID) -> CGSize? {
        get { minSizes.declaredMinimum }
        set { minSizes.declaredMinimum = newValue }
    }

    /// Whether a window declares one fixed size, min equal to max. Its
    /// sizes are its own and never move the app's hint. Off the same way.
    var declaresFixedSize: (CGWindowID) -> Bool {
        get { minSizes.declaresFixedSize }
        set { minSizes.declaresFixedSize = newValue }
    }

    /// Everything `MinSizeMemory` currently believes, with the evidence
    /// behind each entry, for the state dump.
    var knownMinimumSizes: [CGWindowID: MinSizeMemory.Entry] { minSizes.snapshot }
    var knownFixedSizeApps: [FixedSize] { minSizes.fixedAppHints }
    func fixedSize(for window: HyprWindow) -> FixedSize? { minSizes.fixedSize(for: window) }
    /// Load the per-app hints from `store` and save them there when they change.
    func keepFixedSizeHints(in store: FixedSizeHintStore) {
        minSizes.restoreFixedAppHints(store.load())
        minSizes.onFixedAppHintsChanged = { store.save($0) }
    }

    /// Drop any stored min-size memory for `windowID`. Called when a
    /// window is forgotten by the discovery layer.
    func forgetMinimumSize(windowID: CGWindowID) {
        // discovery forgot the window: its suspect mark goes with it. leaving
        // a tree, hiding and minimizing do not come through here
        FrameSuspects.shared.forget(windowID: windowID)
        forgetAdmittedIdentity(windowID: windowID)
        slotMemory.removeValue(forKey: windowID)
        fitDroppedIDs.removeValue(forKey: windowID)
        minSizes.forget(windowID: windowID)
        observedMinimumGeneration.removeValue(forKey: windowID)
        declaredFloorReported.removeValue(forKey: windowID)
        declaredLimitsAssignedAt.removeValue(forKey: windowID)
        declaredFirstPassLogged.remove(windowID)
    }

    /// Record `ids` as verified incumbents of `workspace`. A window belongs
    /// to one workspace, so this ends its incumbency on every other: one
    /// dragged to another screen, reassigned by drift and later moved back
    /// is a newcomer there. As a returning incumbent it was left out of the
    /// admission result, so a failed layout stranded it with nothing
    /// scheduled.
    private func admit(_ ids: [CGWindowID], toWorkspace workspace: Int) {
        let admitted = Set(ids)
        for other in Array(admittedWindowIDs.keys) where other != workspace {
            admittedWindowIDs[other]?.subtract(admitted)
        }
        admittedWindowIDs[workspace, default: []].formUnion(admitted)
    }

    /// Leave `ids` out of `workspace` for fit: out of every tree of the
    /// workspace, out of its admission and slot memory, and out of the
    /// passes that follow while the admission recovery floats them. Their
    /// workspace is kept, so occupancy reads them as before. A scratchpad
    /// never drops.
    private func dropForFit(_ ids: Set<CGWindowID>, workspace: Int) {
        guard !ids.isEmpty, !ScratchpadID.isScratchpad(workspace) else { return }
        for (key, t) in trees where key.workspace == workspace {
            let leaving = t.allWindows.filter { ids.contains($0.windowID) }
            guard !leaving.isEmpty else { continue }
            for window in leaving { t.remove(window) }
            t.root.pruneEmptyNodes()
            if t.allWindows.isEmpty { dropTree(key) }
        }
        maximized = maximized.filter { !ids.contains($0.value) }
        for id in ids {
            admittedWindowIDs[workspace]?.remove(id)
            slotMemory.removeValue(forKey: id)
            forgetHeld(id)
            fitDroppedIDs[id] = workspace
        }
    }

    /// `dropForFit` at a publish point, which has no admission result to
    /// carry the drops: they wait for `takeFitDrops`.
    private func queueFitDrops(_ ids: Set<CGWindowID>, workspace: Int, screen: NSScreen) {
        guard !ids.isEmpty, !ScratchpadID.isScratchpad(workspace) else { return }
        dropForFit(ids, workspace: workspace)
        pendingFitDrops.append(FitDrop(workspace: workspace, screen: screen,
                                       generation: layoutGeneration, ids: ids))
    }

    /// The end of every attempt, whatever its caller: the newcomers it left
    /// out are the caller's refusal, and the incumbents leave the key's
    /// trees and go to the admission recovery. A user action's wait until
    /// the action has restored its trees. Nothing carries to the next
    /// attempt.
    private func endAttemptDrops(newcomers: Set<CGWindowID>, workspace: Int?, screen: NSScreen?) {
        let drops = passFitDrops
        passFitDrops = []
        guard !drops.isEmpty else { return }
        collectedFitDrops?.formUnion(drops)
        let incumbents = drops.subtracting(newcomers)
        guard !incumbents.isEmpty else { return }
        guard let workspace, let screen else {
            hyprLog(.fault, .tiling, "layout fit drops \(incumbents.sorted()) have no key to leave — kept in the tree")
            return
        }
        let drop = FitDrop(workspace: workspace, screen: screen, generation: layoutGeneration, ids: incumbents)
        if pressDrops != nil {
            pressDrops?.append(drop)
        } else {
            routeFitDrops([drop])
        }
    }

    /// each id leaves whichever tree holds it now: a swap across screens
    /// put a window back in the other workspace's tree before routing
    private func routeFitDrops(_ drops: [FitDrop]) {
        guard !drops.isEmpty else { return }
        var routed: [TilingKey: (screen: NSScreen, ids: Set<CGWindowID>)] = [:]
        for drop in drops {
            for id in drop.ids {
                let own = TilingKey(workspace: drop.workspace, screen: drop.screen)
                let holds = { (key: TilingKey) in self.trees[key]?.allWindows.contains { $0.windowID == id } == true }
                let holder = holds(own) ? own : trees.keys.first(where: holds)
                let key = holder ?? own
                let holderScreen = holder.flatMap { self.screen(for: $0) } ?? drop.screen
                routed[key, default: (holderScreen, [])].ids.insert(id)
            }
        }
        for (key, drop) in routed { queueFitDrops(drop.ids, workspace: key.workspace, screen: drop.screen) }
        fitDropsQueued()
    }

    /// A user action's drops, once it has put its trees back. `pressing`
    /// calls it at the end; a swap calls it as soon as its sides are back.
    private func routePressDrops() {
        guard let drops = pressDrops, !drops.isEmpty else { return }
        pressDrops = []
        routeFitDrops(drops)
    }

    /// `body`'s attempts, and every window they left out.
    private func collectingFitDrops<T>(_ body: () -> T) -> (value: T, drops: Set<CGWindowID>) {
        let previous = collectedFitDrops
        collectedFitDrops = []
        let value = body()
        let drops = collectedFitDrops ?? []
        // an outer collector still sees them
        collectedFitDrops = previous.map { $0.union(drops) }
        return (value, drops)
    }

    /// The drops display changes, resumes and layout restores made since
    /// the last call. `WindowManager` and `LayoutRestorer` hand them to the
    /// admission recovery right after the call that made them.
    func takeFitDrops() -> [FitDrop] {
        defer { pendingFitDrops = [] }
        return pendingFitDrops
    }

    /// The windows of `windows` dropped for fit on `workspace` that the
    /// admission recovery still holds. An entry ends once its window
    /// floats, turns up on another workspace or the recovery lets it go;
    /// the window is an ordinary one again.
    private func heldOutForFit(_ windows: [HyprWindow], workspace: Int) -> Set<CGWindowID> {
        guard !fitDroppedIDs.isEmpty else { return [] }
        let pending = pendingRecoverySource()
        var out: Set<CGWindowID> = []
        for window in windows {
            guard let dropped = fitDroppedIDs[window.windowID] else { continue }
            if window.isFloating || dropped != workspace || !pending.contains(window.windowID) {
                fitDroppedIDs.removeValue(forKey: window.windowID)
            } else {
                out.insert(window.windowID)
            }
        }
        return out
    }

    /// Drop verified-admission identity for `windowID`, leaving its learned
    /// minima alone. Discovery calls this the moment an id turns up as a new
    /// window rather than a returned one: CGWindowIDs get recycled, and a
    /// fresh window inheriting the old one's incumbency would quietly lose
    /// its place in admission recovery.
    func forgetAdmittedIdentity(windowID: CGWindowID) {
        for workspace in Array(admittedWindowIDs.keys) {
            admittedWindowIDs[workspace]?.remove(windowID)
        }
    }

    /// Defensive cleanup — drop `windowID` from whichever BSP tree
    /// currently holds it and prune empties. Called from the discovery
    /// gone path so a closed window's node cannot outlive its AX presence
    /// even when the owning workspace is hidden (and therefore skipped by
    /// `tileAllVisibleSpaces`). Sibling promotion keeps the surviving
    /// arrangement intact — no compact, so a transient disappearance
    /// (Cmd-H, minimize, missed AX poll) doesn't reshuffle the tree.
    /// No-op when no tree contains `windowID`.
    func removeWindowID(_ windowID: CGWindowID) {
        forgetHeld(windowID)
        fitDroppedIDs.removeValue(forKey: windowID)
        maximized = maximized.filter { $0.value != windowID }
        for (key, t) in trees {
            guard let w = t.allWindows.first(where: { $0.windowID == windowID }) else { continue }
            beginLayoutGeneration()
            rememberSlot(of: w, in: t, key: key)
            t.remove(w)
            t.root.pruneEmptyNodes()
            ledger.noteVacated(key)
            // the membership changed here, not in the pass that follows, so
            // the pass would keep the ratios: a split skewed for a min-size
            // app stayed skewed after that app was gone. user-set ratios
            // stay, as on every reset
            t.root.resetSplitRatios()
            return
        }
    }

    /// A native tab switch: `shown` takes the leaf of `hiddenID`, a tab of
    /// the same group that went to the background. The tree keeps its shape
    /// and ratios and nothing is written: the shown tab already stands in
    /// that frame. What belongs to the place moves with it: a maximize, the
    /// verified admission, a hold, and the slot memories of other windows
    /// that name the hidden tab as their neighbour.
    ///
    /// - Returns: false, with nothing changed, when no tree holds `hiddenID`
    ///   or one already holds `shown`.
    @discardableResult
    func handOverLeaf(from hiddenID: CGWindowID, to shown: HyprWindow) -> Bool {
        let shownID = shown.windowID
        guard hiddenID != shownID,
              !trees.values.contains(where: { $0.allWindows.contains { $0.windowID == shownID } }) else {
            return false
        }
        for (key, tree) in trees {
            guard let hidden = tree.allWindows.first(where: { $0.windowID == hiddenID }),
                  let leaf = tree.root.find(hidden) else { continue }
            leaf.window = shown
            forgetHeld(hiddenID)
            maximized = maximized.mapValues { $0 == hiddenID ? shownID : $0 }
            // a recycled id's old admission goes first
            forgetAdmittedIdentity(windowID: shownID)
            for workspace in Array(admittedWindowIDs.keys)
            where admittedWindowIDs[workspace]?.remove(hiddenID) != nil {
                admittedWindowIDs[workspace]?.insert(shownID)
            }
            slotMemory.removeValue(forKey: hiddenID)
            slotMemory.removeValue(forKey: shownID)
            for (id, memory) in slotMemory where memory.besideIDs.contains(hiddenID) {
                slotMemory[id] = memory.naming(shownID, insteadOf: hiddenID)
            }
            ledger.replaceWindowID(hiddenID, with: shownID, in: key)
            hyprLog(.debug, .tiling, "tab switch: \(shownID) takes the leaf of \(hiddenID) on ws\(key.workspace)"
                    + " — tree and ratios kept, nothing written")
            return true
        }
        return false
    }

    /// The bound a fit check should honour for `window`.
    ///
    /// A bypass sets aside an observed bound recorded *before* its own
    /// generation — evidence old enough that the app may have changed its
    /// mind since. Anything the current admission itself observed stands:
    /// that readback passed the learning guards (complete writes, a complete
    /// stable readback at the target origin, a geometric refusal), so it is
    /// the best thing anyone knows about the window, and probing it again
    /// only repeats the resize the user just watched.
    ///
    /// An explicit request — a float→tile, a move, the fit diagnostic, a
    /// tiled drag (`dragFitFloor`) — sets aside an app hint too. A hint
    /// is another window's evidence, and this window has never been asked;
    /// without this the hinted window has no way back into a tree and only a
    /// restart clears it.
    ///
    /// Seeded hints and every other window's memory all still count, and the
    /// memory itself is untouched either way.
    private func minimumSize(for window: HyprWindow?) -> CGSize {
        guard let window else { return .zero }
        if let before = minimaBypass?[window.windowID], bypasses(window.windowID, before: before) {
            return .zero
        }
        return minSizes.minimumSize(for: window)
    }

    /// The floor a tiled drag hands `LayoutFit`. A drag is the user asking,
    /// so a hint borrowed from another window of the app is set aside like
    /// any other explicit request; the window's own evidence still counts,
    /// and a seeded guess only steers, as `fitFloor` reads it. If the app
    /// really refuses, the drop is restored as for any refusal.
    private func dragFitFloor(_ window: HyprWindow) -> LayoutFit.Floor {
        guard minSizes.entry(for: window.windowID)?.provenance != .appHint else { return .none }
        return fitFloor(window)
    }

    /// A drop the windows took. A borrowed hint it set aside comes down to
    /// what each window accepted, so the next pass does not pull the tile
    /// back out to another window's floor.
    private func noteDragAccepted(_ frames: [CGWindowID: CGRect], windows: [HyprWindow]) {
        for window in windows where minSizes.entry(for: window.windowID)?.provenance == .appHint {
            guard let frame = frames[window.windowID] else { continue }
            minSizes.lowerIfAccepted(window, actual: frame.size)
        }
    }

    /// Whether a bypass reaching back to `before` covers this window's entry.
    private func bypasses(_ windowID: CGWindowID, before: UInt64) -> Bool {
        switch minSizes.entry(for: windowID)?.provenance {
        case .observed:
            return (observedMinimumGeneration[windowID] ?? 0) < before
        case .appHint:
            // only the explicit kind. an admission retry keeps the hint: it
            // is what the app just told us through its other window.
            return before == Self.revalidationBypassBefore
        default:
            return false
        }
    }

    private func tree(for key: TilingKey) -> BSPTree {
        if let existing = trees[key] { return existing }
        let tree = BSPTree()
        trees[key] = tree
        return tree
    }

    /// The live tree for `(workspace, screen)`, or `nil` when none
    /// exists. Tests and the batch move read it. Never creates a tree;
    /// callers that need one created go through `tree(for:)`.
    internal func existingTree(forWorkspace workspace: Int, screen: NSScreen) -> BSPTree? {
        trees[TilingKey(workspace: workspace, screen: screen)]
    }

    /// The object each live tree holds for its windows. A layout pass writes
    /// and reads back through these, not through the walk it was handed, so
    /// their `cachedFrame` is the newest after a pass. A window in two trees
    /// gives the object stamped last.
    func treeWindowObjects() -> [CGWindowID: HyprWindow] {
        var out: [CGWindowID: HyprWindow] = [:]
        for tree in trees.values {
            for window in tree.allWindows {
                if let seen = out[window.windowID], seen.cachedFrameStamp >= window.cachedFrameStamp { continue }
                out[window.windowID] = window
            }
        }
        return out
    }

    /// Replace the object a tree holds for every window in `walk` whose app
    /// re-created its AX element since (`HyprWindow.wasRecreated`). The
    /// trees keep an object across walks, and every layout, frame read and
    /// drag capture goes through it, so a dead one fails them all with
    /// `windowUnavailable`. Topology, ratios and membership are untouched.
    ///
    /// - Returns: the ids replaced.
    @discardableResult
    func adoptRecreatedWindows(from walk: [HyprWindow]) -> Set<CGWindowID> {
        var replaced: Set<CGWindowID> = []
        for tree in trees.values {
            replaced.formUnion(Self.adoptRecreatedWindows(in: tree, from: walk))
        }
        return replaced
    }

    private static func adoptRecreatedWindows(in tree: BSPTree, from walk: [HyprWindow]) -> Set<CGWindowID> {
        let members = Dictionary(tree.allWindows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        var replaced: Set<CGWindowID> = []
        for window in walk {
            guard let old = members[window.windowID], old.wasRecreated(as: window) else { continue }
            window.inheritMirrors(from: old)
            if tree.replaceWindowObject(with: window) { replaced.insert(window.windowID) }
        }
        return replaced
    }

    /// Leaf window ids of the live tree for `(workspace, screen)`, in
    /// tree order. Read-only — never creates a tree. Used by the state
    /// dump to show tree membership without exposing the tree itself.
    func windowIDs(inTreeForWorkspace workspace: Int, screen: NSScreen) -> [CGWindowID] {
        existingTree(forWorkspace: workspace, screen: screen)?.allWindows.map(\.windowID) ?? []
    }

    /// The tree's own objects for `(workspace, screen)`, for a keyboard pick
    /// that must not ask any app. Read-only.
    func windows(inTreeForWorkspace workspace: Int, screen: NSScreen) -> [HyprWindow] {
        existingTree(forWorkspace: workspace, screen: screen)?.allWindows ?? []
    }

    // MARK: - layout persistence

    /// Every window in any tree for `workspace`, on any screen. Read-only.
    func windowIDs(inAnyTreeForWorkspace workspace: Int) -> Set<CGWindowID> {
        trees.reduce(into: Set<CGWindowID>()) { ids, entry in
            guard entry.key.workspace == workspace else { return }
            ids.formUnion(entry.value.allWindows.map(\.windowID))
        }
    }

    /// Serialised shape of `workspace`'s tree on whichever screen holds
    /// it, or `nil` when the workspace has no tiled windows. `ref` names
    /// each window in a restart-stable way; a window it declines (no
    /// bundle ID) is dropped and its split collapses, exactly as if it
    /// had closed. Read-only — the engine stays the only thing that
    /// walks nodes (`docs/architecture.md`).
    func layoutTree(forWorkspace workspace: Int, ref: (HyprWindow) -> SavedWindowRef?) -> LayoutNode? {
        // a workspace can briefly hold trees on two screens; take the fuller
        // one, then the lower screen id, so the same state always saves the same
        let candidates = trees.filter { $0.key.workspace == workspace && !$0.value.allWindows.isEmpty }
            .sorted { ($1.value.allWindows.count, $0.key.screenID) < ($0.value.allWindows.count, $1.key.screenID) }
        for (_, t) in candidates {
            if let root = LayoutTreeCodec.serialize(t.root, keeping: fallbackPins(in: t), ref: ref) { return root }
        }
        return nil
    }

    /// The automatic pins on the other axis from the one dwindle reads off
    /// their rect: smart insert's fallback for a pair that did not fit the
    /// usual way. A rebuild from the snapshot would read the rect again and
    /// lose that axis, so these are saved.
    private func fallbackPins(in tree: BSPTree) -> Set<ObjectIdentifier> {
        guard let rect = tree.lastLayoutRect else { return [] }
        var pins = Set<ObjectIdentifier>()
        func walk(_ node: BSPNode) {
            guard let left = node.left, let right = node.right else { return }
            if node.splitOverrideIsAutomatic, let pinned = node.splitOverride,
               let nodeRect = tree.rectForNode(node, in: rect, gap: gapSize, padding: outerPadding),
               pinned != (nodeRect.width >= nodeRect.height ? .horizontal : .vertical) {
                pins.insert(ObjectIdentifier(node))
            }
            walk(left)
            walk(right)
        }
        walk(tree.root)
        return pins
    }

    /// Outcome of `rebuildTree`.
    enum LayoutRebuildOutcome: Equatable {
        /// Tree published. `inserted` counts live windows the snapshot did
        /// not name that were smart-inserted around the restored shape.
        /// `refusedNewcomers` found no fitting slot and are in no tree; none
        /// of them was admitted on the workspace before, so the caller hands
        /// them to admission recovery as it would after an ordinary tile.
        case rebuilt(inserted: Int, refusedNewcomers: [CGWindowID])
        /// A saved leaf sits deeper than the screen allows; live tree untouched.
        case exceedsMaxDepth(Int)
        /// Windows already admitted on the workspace would have no slot in
        /// the rebuilt tree; live tree untouched, nothing written.
        case refusedIncumbents([CGWindowID])
        /// Frame verification refused the shape (or a newer layout
        /// superseded it, `nil`); live tree untouched. `refusedNewcomers`
        /// are in no tree, as in `.rebuilt`, and go to the admission
        /// recovery the same way.
        case rejected(FrameSizingFailure?, refusedNewcomers: [CGWindowID] = [])
    }

    /// Replace `workspace`'s tree on `screen` with the shape in `root`.
    ///
    /// `resolve` names the live window for each saved leaf — called in
    /// left-to-right leaf order, so a caller with two same-ref leaves
    /// can hand out two different windows. A `nil`, a window not in
    /// `windows`, a floater, or a window already placed collapses that
    /// leaf's split exactly as closing it would. Every window in
    /// `windows` the snapshot did not name is smart-inserted around the
    /// restored shape, incumbents before newcomers. A held member of the
    /// live tree (see `heldWindowIDsSource`) is one of those incumbents
    /// and gets no frame. Ratios, user-set flags and overrides come through
    /// verbatim — nothing is reset.
    ///
    /// An incumbent (admitted on the workspace, or in one of its trees)
    /// that finds no slot rejects the rebuild with `.refusedIncumbents`
    /// before anything is written, as `tileWindows` refuses to publish a
    /// subset. A newcomer that finds none is left out and reported in
    /// `.rebuilt(refusedNewcomers:)`.
    ///
    /// With `applyFrames` the layout runs the same verified sizing as
    /// `tileWindows`, whose gate judges the saved shape after its in-place
    /// check, and publishes only on acceptance. Pass `false` for a hidden
    /// workspace: its windows are parked, so the shape is judged here
    /// (`judgeForPublish`) and published with the key marked unverified,
    /// and the next accepted tile (the show) clears the mark. Either way a
    /// shape that no longer fits is reshaped, and a saved pin that blocks
    /// the fit gives way. When nothing fits, the fewest windows are left
    /// out: a newcomer goes back in `refusedNewcomers`, an incumbent waits
    /// in `takeFitDrops` to float in place.
    func rebuildTree(forWorkspace workspace: Int, screen: NSScreen, from root: LayoutNode,
                     windows: [HyprWindow], applyFrames: Bool,
                     resolve: (SavedWindowRef) -> HyprWindow?) -> LayoutRebuildOutcome {
        let previousHold = passHeldIDs
        passHeldIDs = passHold(for: windows)
        defer { passHeldIDs = previousHold }
        let generation = beginLayoutGeneration()
        let key = TilingKey(workspace: workspace, screen: screen)
        let rect = layoutRect(for: key, screen: screen)
        // a held member of the live tree is not in the list. it stays in
        // as an incumbent and gets no frame, so the restore does not drop it
        let held = trees[key]?.allWindows.filter { heldWindowIDs.contains($0.windowID) } ?? []
        let tileable = windows.filter { !$0.isFloating } + held
        let tileableIDs = Set(tileable.map(\.windowID))
        primeMinimumSizes(windows.filter { !$0.isFloating })

        var placed = Set<CGWindowID>()
        let candidate = BSPTree()
        if let built = LayoutTreeCodec.build(root, resolve: { ref in
            guard let w = resolve(ref), tileableIDs.contains(w.windowID),
                  placed.insert(w.windowID).inserted else { return nil }
            return w
        }) {
            candidate.root = built
        }

        let limit = maxDepth(for: screen)
        let deepest = Self.maxLeafDepth(candidate.root)
        guard deepest <= limit else {
            hyprLog(.notice, .lifecycle, "layout rebuild ws\(workspace): saved depth \(deepest) exceeds max \(limit) — kept live tree")
            return .exceedsMaxDepth(deepest)
        }

        // windows the snapshot never named take a slot around the restored
        // shape, incumbents first as in tileWindows. a refused newcomer stays
        // where it is and goes back to the caller; a refused incumbent
        // rejects the rebuild, since publishing would drop it from the tree.
        var incumbents = admittedWindowIDs[workspace, default: []]
        for (k, t) in trees where k.workspace == workspace {
            incumbents.formUnion(t.allWindows.map(\.windowID))
        }
        let unnamed = tileable.filter { !placed.contains($0.windowID) }
        var insertedIDs: [CGWindowID] = []
        var refusedIDs: [CGWindowID] = []
        for w in unnamed.filter({ incumbents.contains($0.windowID) })
                 + unnamed.filter({ !incumbents.contains($0.windowID) }) {
            if smartInsertFitting(w, into: candidate, maxDepth: limit, rect: rect) {
                insertedIDs.append(w.windowID)
            } else {
                refusedIDs.append(w.windowID)
                hyprLog(.notice, .tiling, "layout rebuild: no fitting tile slot: wid=\(w.windowID) ws\(workspace) — staying in place")
            }
        }
        let refusedIncumbents = refusedIDs.filter { incumbents.contains($0) }
        guard refusedIncumbents.isEmpty else {
            hyprLog(.notice, .lifecycle, "layout rebuild ws\(workspace): no slot for admitted \(refusedIncumbents) — kept live tree")
            return .refusedIncumbents(refusedIncumbents.sorted())
        }

        // the saved shape was never judged against this rect. a visible
        // rebuild's gate judges it, after its in-place check; a hidden one
        // has no pass, so it is judged here. a newcomer left out stays
        // where it is, like one smart insert found no slot for; an
        // incumbent left out floats in place through the admission recovery
        let arrivals = Set(insertedIDs).subtracting(incumbents)
        // the hidden rebuild's judge drops with no attempt: queued below.
        // a visible rebuild's attempt routes its own
        var droppedIncumbents: Set<CGWindowID> = []
        func route(_ drops: Set<CGWindowID>, queue: Bool) {
            let refused = drops.intersection(arrivals)
            refusedIDs.append(contentsOf: refused.sorted())
            insertedIDs.removeAll { refused.contains($0) }
            if queue { droppedIncumbents.formUnion(drops.subtracting(arrivals)) }
        }
        if !applyFrames {
            route(Set(judgeForPublish(candidate, key: key, rect: rect, source: "hiddenRestore",
                                      newcomers: arrivals)), queue: true)
        }

        if applyFrames {
            let (outcome, drops) = collectingFitDrops {
                applyTrackedLayout(candidate, in: rect, generation: generation,
                                   key: key, inserted: insertedIDs, fitSource: "restore",
                                   fitDropsIncumbents: !ScratchpadID.isScratchpad(workspace))
            }
            route(drops, queue: false)
            guard publishes(outcome), layoutGeneration == generation else {
                let reason = layoutGeneration == generation ? Self.failure(of: outcome) : nil
                hyprLog(.notice, .lifecycle, "layout rebuild ws\(workspace): verification refused — kept live tree (\(reason.map { "\($0)" } ?? "superseded"))")
                // the attempt's drops already left the live tree and went to
                // the admission recovery
                return .rejected(reason, refusedNewcomers: layoutGeneration == generation ? refusedIDs : [])
            }
            admit(candidate.allWindows.map(\.windowID), toWorkspace: workspace)
        }

        publish(candidate, over: trees[key], key: key)
        // the poll that reads a held member again gives it its new slot
        if !held.isEmpty { heldByKey[key, default: []].formUnion(held.map(\.windowID)) }
        if !applyFrames {
            // parked windows: the tree speaks for nothing on screen until a show verifies it
            ledger.mark(key, windowIDs: Set(candidate.allWindows.map(\.windowID)),
                        insertedIDs: Set(insertedIDs), restored: false)
        }
        // a stale tree for this workspace on another screen must not keep
        // a window the rebuilt tree now holds
        let rebuiltIDs = Set(candidate.allWindows.map(\.windowID))
        for (other, t) in trees where other.workspace == workspace && other != key {
            for w in t.allWindows where rebuiltIDs.contains(w.windowID) {
                t.remove(w)
            }
            t.root.pruneEmptyNodes()
            if t.allWindows.isEmpty {
                dropTree(other)
            }
        }
        queueFitDrops(droppedIncumbents, workspace: workspace, screen: screen)
        hyprLog(.debug, .lifecycle, "layout rebuild ws\(workspace): \(placed.count) placed, \(insertedIDs.count) inserted, \(refusedIDs.count) refused, frames \(applyFrames ? "verified" : "deferred")")
        return .rebuilt(inserted: insertedIDs.count, refusedNewcomers: refusedIDs)
    }

    private static func maxLeafDepth(_ node: BSPNode, depth: Int = 0) -> Int {
        guard let l = node.left, let r = node.right else { return depth }
        return max(maxLeafDepth(l, depth: depth + 1), maxLeafDepth(r, depth: depth + 1))
    }

    static func failure(of outcome: LayoutApplicationOutcome) -> FrameSizingFailure? {
        switch outcome {
        case .accepted: return nil
        case let .rejectedRestored(reason, _, _): return reason
        case let .degraded(reason, _, _, _, _): return reason
        case let .refusedBeforeWriting(conflict): return .noFittingSlot(conflict)
        }
    }

    func captureTiledDrag(draggedID: CGWindowID, workspace: Int, screen: NSScreen,
                          floatingIDs: Set<CGWindowID>) -> TiledDragCaptureResult {
        let key = TilingKey(workspace: workspace, screen: screen)
        guard maximized[key] == nil, let sourceTree = trees[key] else { return .ineligible(.notTiled) }
        let generation = beginLayoutGeneration()
        guard let context = tiledDragContext(workspace: workspace, screen: screen,
                                             floatingIDs: floatingIDs,
                                             sourceTree: sourceTree) else {
            return .unknown(.superseded)
        }
        let transaction = TiledDragTransaction(ioFactory: frameSizingIOFactory,
                                               floor: dragFitFloor)
        return transaction.capture(
            draggedID: draggedID, tree: sourceTree, context: context,
            generation: generation,
            currentContext: {
                guard self.layoutGeneration == generation else { return nil }
                return self.tiledDragContext(workspace: workspace, screen: screen,
                                             floatingIDs: floatingIDs,
                                             sourceTree: sourceTree)
            }
        )
    }

    func captureTiledDrag(
        pointer: CGPoint,
        occludingWindows: [HyprWindow],
        currentLocation: @escaping () -> (workspace: Int, screen: NSScreen,
                                          floatingIDs: Set<CGWindowID>)?,
        onCapturedFrames: ([CGWindowID: CGRect]) -> Void = { _ in }
    ) -> TiledDragCaptureResult {
        guard let initialLocation = currentLocation() else { return .unknown(.superseded) }
        let key = TilingKey(workspace: initialLocation.workspace, screen: initialLocation.screen)
        // no tile drag from a maximized layout: the slots are all under one
        // window. moving that window ends the maximize on mouse up instead
        guard maximized[key] == nil, let sourceTree = trees[key] else {
            return captureTiledDragOccluders(
                occludingWindows, initialLocation: initialLocation,
                currentLocation: currentLocation, onCapturedFrames: onCapturedFrames)
        }
        let generation = beginLayoutGeneration()
        guard let context = tiledDragContext(
            workspace: initialLocation.workspace, screen: initialLocation.screen,
            floatingIDs: initialLocation.floatingIDs, sourceTree: sourceTree
        ) else { return .unknown(.superseded) }
        let transaction = TiledDragTransaction(ioFactory: frameSizingIOFactory,
                                               floor: dragFitFloor)
        return transaction.capture(
            pointer: pointer, tree: sourceTree, context: context,
            occludingWindows: occludingWindows, generation: generation,
            currentContext: {
                guard self.layoutGeneration == generation,
                      let location = currentLocation() else { return nil }
                return self.tiledDragContext(workspace: location.workspace,
                                             screen: location.screen,
                                             floatingIDs: location.floatingIDs,
                                             sourceTree: sourceTree)
            },
            onCapturedFrames: onCapturedFrames
        )
    }

    private func captureTiledDragOccluders(
        _ windows: [HyprWindow],
        initialLocation: (workspace: Int, screen: NSScreen, floatingIDs: Set<CGWindowID>),
        currentLocation: @escaping () -> (workspace: Int, screen: NSScreen,
                                          floatingIDs: Set<CGWindowID>)?,
        onCapturedFrames: ([CGWindowID: CGRect]) -> Void
    ) -> TiledDragCaptureResult {
        var seen = Set<CGWindowID>()
        for window in windows where !seen.insert(window.windowID).inserted {
            return .unknown(.duplicateWindowID(window.windowID))
        }
        let generation = beginLayoutGeneration()
        guard let context = tiledDragOccluderContext(initialLocation) else {
            return .unknown(.superseded)
        }
        let byID = Dictionary(uniqueKeysWithValues: windows.map { ($0.windowID, $0) })
        let io = frameSizingIOFactory(byID) {
            guard self.layoutGeneration == generation,
                  let location = currentLocation(),
                  self.tiledDragOccluderContext(location) == context else {
                return generation &+ 1
            }
            return generation
        }
        let captured = FrameSizingAttempt(io: io, configuration: FrameReadbackPoller.captureConfiguration(
            FrameSizingConfiguration(), for: windows.count))
            .captureFrames(windowIDs: windows.map(\.windowID), generation: generation)
        guard case .accepted = captured.verdict,
              captured.actualFrames.count == windows.count,
              layoutGeneration == generation,
              let location = currentLocation(),
              tiledDragOccluderContext(location) == context else {
            return .unknown(captured.verdict.failure ?? .superseded)
        }
        onCapturedFrames(captured.actualFrames)
        return .ineligible(.noTarget)
    }

    private func tiledDragOccluderContext(
        _ location: (workspace: Int, screen: NSScreen, floatingIDs: Set<CGWindowID>)
    ) -> TiledDragOccluderContext? {
        let displayID = physicalDisplayID(for: location.screen)
        let matchingScreens = displayManager.screens.filter {
            physicalDisplayID(for: $0) == displayID
        }
        guard matchingScreens.count == 1, let screen = matchingScreens.first else { return nil }
        return TiledDragOccluderContext(
            workspace: location.workspace,
            physicalDisplayID: displayID,
            usableFrame: layoutRect(for: TilingKey(workspace: location.workspace, screen: screen),
                                    screen: screen),
            floatingIDs: location.floatingIDs)
    }

    /// `releaseLocation` is the visible workspace on the screen a
    /// `.crossMonitor` release landed on, re-read for every staleness check.
    /// nil there means that screen cannot take the window, and the release
    /// restores as a drop with no target always has.
    func dropTiledDrag(
        _ snapshot: TiledDragSnapshot,
        mode: TiledDragMode?,
        currentLocation: @escaping () -> (workspace: Int, screen: NSScreen,
                                          floatingIDs: Set<CGWindowID>)?,
        releaseLocation: @escaping () -> (workspace: Int, screen: NSScreen,
                                          floatingIDs: Set<CGWindowID>)? = { nil }
    ) -> TiledDragDropOutcome {
        func currentState() -> (location: (workspace: Int, screen: NSScreen,
                                            floatingIDs: Set<CGWindowID>),
                                context: TiledDragContext)? {
            guard layoutGeneration == snapshot.generation,
                  let location = currentLocation() else { return nil }
            guard let context = tiledDragContext(workspace: location.workspace,
                                                 screen: location.screen,
                                                 floatingIDs: location.floatingIDs,
                                                 sourceTree: snapshot.sourceTree) else { return nil }
            return (location, context)
        }
        func currentContext() -> TiledDragContext? {
            currentState()?.context
        }

        guard currentContext() == snapshot.context else { return .superseded }
        let transaction = TiledDragTransaction(ioFactory: frameSizingIOFactory,
                                               floor: dragFitFloor)
        let outcome: TiledDragDropOutcome
        var crossTarget: CrossMonitorTarget?
        if case let .crossMonitor(pointer, swapRequested) = mode {
            // crossMonitorTarget logs why it declined
            guard let target = crossMonitorTarget(for: snapshot, currentLocation: currentLocation,
                                                  releaseLocation: releaseLocation) else {
                return dropTiledDrag(snapshot, mode: nil, currentLocation: currentLocation)
            }
            crossTarget = target
            outcome = transaction.dropRelease(snapshot, mode: nil,
                                              currentContext: currentContext) { releaseFrame in
                transaction.dropAcrossTrees(
                    snapshot, into: target.drop, pointer: pointer, swapRequested: swapRequested,
                    releaseFrame: releaseFrame, currentContext: currentContext,
                    configuration: target.configuration,
                    crossing: { standing, layouts, rect in
                        self.crossingWrites(standing, layouts: layouts, destination: rect)
                    })
            }
        } else {
            outcome = transaction.dropRelease(snapshot, mode: mode,
                                              currentContext: currentContext)
        }
        guard currentContext() == snapshot.context else { return .superseded }
        if case let .acrossTrees(result, cross) = outcome, let crossTarget {
            guard let state = currentState(), state.context == snapshot.context else {
                return .superseded
            }
            return settleAcrossTrees(result, cross, snapshot: snapshot, target: crossTarget,
                                     sourceLocation: state.location)
        }
        guard case let .committed(candidate, actualFrames, progress) = outcome else {
            noteDragGeometry(outcome, snapshot: snapshot)
            return outcome
        }
        guard let state = currentState(), state.context == snapshot.context else {
            return .superseded
        }
        let key = TilingKey(workspace: state.location.workspace, screen: state.location.screen)
        guard trees[key] === snapshot.sourceTree else { return .superseded }
        // the same gate a tiling candidate passes. an accepted verdict says
        // the frames read back on target; it does not say every setter
        // returned success, and a tree may only describe geometry it can
        // vouch for. the drop still stands for the caches — those frames
        // were read — but the key keeps its mark.
        guard progress.candidateVerified else {
            // the frames read back on target, so the caches can still take
            // the drop. the mark is a different question: the candidate is
            // not published, so the live tree still describes the pre-drag
            // arrangement while the windows sit in the post-drag one, and
            // nothing put them back. a swap would otherwise end up
            // advertising each window the other's slot.
            ledger.mark(key, windowIDs: snapshot.context.memberIDs, insertedIDs: [], restored: false)
            hyprLog(.notice, .tiling, "drag accepted but not fully written — tree not published")
            return outcome
        }
        trees[key] = candidate
        clearLayoutMarks(key)
        noteDragAccepted(actualFrames, windows: candidate.allWindows)
        return .committed(candidate: candidate, actualFrames: actualFrames, progress: progress)
    }

    /// A drag is a layout attempt too. A drop that was refused after its
    /// writes, or degraded, leaves the dragged tile somewhere the tree did
    /// not put it, or the originals written back over it, so the key stops
    /// speaking for its geometry until a layout is accepted again. A
    /// preflight refusal, whatever its reason, wrote nothing and marks
    /// nothing. Only the beep is narrower: `TiledDragFeedbackPolicy` keeps
    /// it for every preflight reason but a release with nowhere to land.
    private func noteDragGeometry(_ outcome: TiledDragDropOutcome, snapshot: TiledDragSnapshot) {
        switch outcome {
        case .ignored, .superseded, .committed, .acrossTrees: return
        case .rejectedRestored, .degraded: break
        }
        guard let key = trees.first(where: { $0.value === snapshot.sourceTree })?.key else { return }
        var restored = false
        if case let .rejectedRestored(reason, _) = outcome {
            // nothing was written before a preflight refusal, any of them,
            // and the verified rollback put the dragged window back on its
            // slot: the tree still speaks for the key. marking it here
            // switched drift watching off for the workspace on every
            // release in a gap
            if case .preflight = reason { return }
            restored = true
        }
        ledger.mark(key, windowIDs: snapshot.context.memberIDs, insertedIDs: [], restored: restored)
    }

    /// The release screen's side of a cross-monitor drop.
    private struct CrossMonitorTarget {
        let drop: TiledDragCrossTarget
        /// the tree the release key mapped to when the drop started. nil for
        /// a workspace with no tree, which `drop` stands in for.
        let live: BSPTree?
        let location: () -> (workspace: Int, screen: NSScreen, floatingIDs: Set<CGWindowID>)?
        let configuration: FrameSizingConfiguration
    }

    /// The tree a cross-monitor release lands in: the visible workspace's on
    /// the release screen, or an empty stand-in when it has none. nil when
    /// that screen cannot take the window: no location, the scratchpad on
    /// either side, the source's own workspace or display, or a tree that
    /// holds a floater. Logs the answer either way.
    private func crossMonitorTarget(
        for snapshot: TiledDragSnapshot,
        currentLocation: () -> (workspace: Int, screen: NSScreen, floatingIDs: Set<CGWindowID>)?,
        releaseLocation: @escaping () -> (workspace: Int, screen: NSScreen,
                                          floatingIDs: Set<CGWindowID>)?
    ) -> CrossMonitorTarget? {
        func decline(_ reason: String) -> CrossMonitorTarget? {
            hyprLog(.notice, .tiling, "tiled drag across monitors declined: dragged=\(snapshot.draggedID) "
                    + "reason=\(reason) — restoring as a release with no target")
            return nil
        }
        guard let source = currentLocation() else { return decline("the source location is gone") }
        let target: CrossMonitorTarget
        switch resolveCrossMonitorTarget(for: snapshot, releaseLocation: releaseLocation) {
        case let .success(found): target = found
        case let .failure(declined): return decline(declined.reason)
        }
        let context = target.drop.context
        let release = releaseLocation()
        hyprLog(.notice, .tiling, "tiled drag across monitors target: dragged=\(snapshot.draggedID) "
                + "ws\(context.workspace) on '\(release?.screen.localizedName ?? "?")' "
                + "display=\(context.physicalDisplayID) "
                + "members=\(target.drop.tree.allWindows.map(\.windowID)) "
                + "tree=\(target.live == nil ? "none" : "live") usable=\(context.usableFrame)")
        // the release point is on another display, so a swap or a rollback
        // carries a window across. a scale change gets the longer budget,
        // as a verified layout does
        guard let release else { return decline("the release location is gone") }
        let from = source.screen.backingScaleFactor
        let to = release.screen.backingScaleFactor
        guard from != to else { return target }
        let configuration = FrameSizingConfiguration().withScaleChangeBudget
        hyprLog(.notice, .tiling, "tiled drag across monitors scale change: "
                + "\(Self.scale(from))→\(Self.scale(to)) "
                + "deadline=\(Int((configuration.deadline * 1000).rounded()))ms")
        return CrossMonitorTarget(drop: target.drop, live: target.live, location: target.location,
                                  configuration: configuration)
    }

    private struct CrossMonitorDecline: Error {
        let reason: String
    }

    /// `crossMonitorTarget` without the logging or the scale budget, for the
    /// drop and its live preview alike. Reads no AX.
    private func resolveCrossMonitorTarget(
        for snapshot: TiledDragSnapshot,
        releaseLocation: @escaping () -> (workspace: Int, screen: NSScreen,
                                          floatingIDs: Set<CGWindowID>)?
    ) -> Result<CrossMonitorTarget, CrossMonitorDecline> {
        func decline(_ reason: String) -> Result<CrossMonitorTarget, CrossMonitorDecline> {
            .failure(CrossMonitorDecline(reason: reason))
        }
        guard !ScratchpadID.isScratchpad(snapshot.context.workspace) else {
            return decline("the source is the scratchpad")
        }
        guard let release = releaseLocation() else {
            return decline("no release location (see the refusal above)")
        }
        guard !ScratchpadID.isScratchpad(release.workspace) else {
            return decline("the release workspace is the scratchpad")
        }
        guard release.workspace != snapshot.context.workspace else {
            return decline("the release workspace ws\(release.workspace) is the source's")
        }
        let live = trees[TilingKey(workspace: release.workspace, screen: release.screen)]
        let tree = live ?? BSPTree()
        let generation = snapshot.generation
        let currentContext: () -> TiledDragContext? = {
            guard self.layoutGeneration == generation,
                  let location = releaseLocation() else { return nil }
            return self.tiledDragContext(workspace: location.workspace, screen: location.screen,
                                         floatingIDs: location.floatingIDs, sourceTree: tree,
                                         mapped: live != nil)
        }
        guard tree !== snapshot.sourceTree else { return decline("the release tree is the source tree") }
        guard let context = currentContext() else {
            return decline("no single screen for display \(physicalDisplayID(for: release.screen)) "
                           + "or its ws\(release.workspace) tree changed")
        }
        guard context.physicalDisplayID != snapshot.context.physicalDisplayID else {
            return decline("the release display \(context.physicalDisplayID) is the source's")
        }
        guard context.floatingIDs.isDisjoint(with: context.memberIDs) else {
            return decline("floaters \(context.floatingIDs.intersection(context.memberIDs).sorted()) "
                           + "are in the release tree")
        }
        return .success(CrossMonitorTarget(
            drop: TiledDragCrossTarget(tree: tree, context: context, currentContext: currentContext),
            live: live, location: releaseLocation, configuration: FrameSizingConfiguration()))
    }

    // MARK: - live drop preview

    /// The release screen's side of a drop, for the live preview: the same
    /// tree and context a drop there would use, found the same way, without
    /// reading AX and without logging. nil when that drop would decline.
    func tiledDragPreviewTarget(
        for snapshot: TiledDragSnapshot,
        location: (workspace: Int, screen: NSScreen, floatingIDs: Set<CGWindowID>)
    ) -> TiledDragCrossTarget? {
        guard case let .success(target) = resolveCrossMonitorTarget(
            for: snapshot, releaseLocation: { location }) else { return nil }
        return target.drop
    }

    /// Where the dragged window would land for `plan`, from the candidates
    /// and layouts the drop itself builds. nil when that drop would restore.
    func tiledDragPreviewFrame(_ snapshot: TiledDragSnapshot, plan: TiledDropPlan, swap: Bool,
                               target: TiledDragCrossTarget?) -> CGRect? {
        TiledDragTransaction(ioFactory: frameSizingIOFactory, floor: dragFitFloor)
            .previewFrame(snapshot, plan: plan, swap: swap, target: target)
    }

    /// Publish a cross-monitor drop, both trees together, or mark both keys
    /// when it did not commit. Membership is the caller's, and it moves only
    /// on the committed outcome this returns.
    private func settleAcrossTrees(
        _ result: TiledDragDropOutcome, _ cross: TiledDragCrossTree,
        snapshot: TiledDragSnapshot, target: CrossMonitorTarget,
        sourceLocation: (workspace: Int, screen: NSScreen, floatingIDs: Set<CGWindowID>)
    ) -> TiledDragDropOutcome {
        let sourceKey = TilingKey(workspace: sourceLocation.workspace, screen: sourceLocation.screen)
        guard case let .committed(sourceCandidate, actualFrames, progress) = result else {
            // neither tree changed, and neither key speaks for its geometry
            // until a layout is accepted again
            var restored = false
            if case .rejectedRestored = result { restored = true }
            if trees[sourceKey] === snapshot.sourceTree {
                ledger.mark(sourceKey, windowIDs: snapshot.context.memberIDs, insertedIDs: [],
                            restored: restored)
            }
            if let live = target.live,
               let targetKey = trees.first(where: { $0.value === live })?.key {
                ledger.mark(targetKey, windowIDs: cross.target.memberIDs, insertedIDs: [],
                            restored: restored)
            }
            return .acrossTrees(result, cross)
        }
        guard let release = target.location(),
              target.drop.currentContext() == cross.target else { return .superseded }
        let targetKey = TilingKey(workspace: release.workspace, screen: release.screen)
        guard trees[sourceKey] === snapshot.sourceTree,
              trees[targetKey] === target.live else { return .superseded }
        // the same publication gate as a same-tree drop, over both screens
        guard progress.candidateVerified, let targetCandidate = cross.targetCandidate else {
            ledger.mark(sourceKey, windowIDs: snapshot.context.memberIDs, insertedIDs: [], restored: false)
            if target.live != nil {
                ledger.mark(targetKey, windowIDs: cross.target.memberIDs, insertedIDs: [], restored: false)
            }
            hyprLog(.notice, .tiling, "drag across monitors accepted but not fully written"
                    + " — trees not published")
            return .acrossTrees(.degraded(candidateReason: nil, restorationReason: nil,
                                          actualFrames: actualFrames, progress: progress),
                                TiledDragCrossTree(target: cross.target, targetCandidate: nil,
                                                   moves: [:]))
        }
        if sourceCandidate.allWindows.isEmpty {
            trees.removeValue(forKey: sourceKey)
        } else {
            trees[sourceKey] = sourceCandidate
        }
        trees[targetKey] = targetCandidate
        clearLayoutMarks(sourceKey)
        clearLayoutMarks(targetKey)
        noteDragAccepted(actualFrames, windows: sourceCandidate.allWindows + targetCandidate.allWindows)
        for (id, workspace) in cross.moves {
            admit([id], toWorkspace: workspace)
        }
        hyprLog(.notice, .tiling, "tiled drag across monitors committed: "
                + "ws\(snapshot.context.workspace)=\(sourceCandidate.allWindows.map(\.windowID)) "
                + "ws\(cross.target.workspace)=\(targetCandidate.allWindows.map(\.windowID)) "
                + "moves=\(cross.moves.sorted { $0.key < $1.key }.map { "\($0.key)→ws\($0.value)" })")
        return .acrossTrees(result, cross)
    }

    /// `mapped` false asks for a workspace with no tree yet: `sourceTree` is
    /// then an unpublished stand-in and the key must still map to nothing.
    private func tiledDragContext(workspace: Int, screen: NSScreen,
                                  floatingIDs: Set<CGWindowID>,
                                  sourceTree: BSPTree, mapped: Bool = true) -> TiledDragContext? {
        let requestedDisplayID = physicalDisplayID(for: screen)
        let matchingScreens = displayManager.screens.filter {
            physicalDisplayID(for: $0) == requestedDisplayID
        }
        guard matchingScreens.count == 1, let currentScreen = matchingScreens.first else { return nil }
        let key = TilingKey(workspace: workspace, screen: currentScreen)
        guard trees[key] === (mapped ? sourceTree : nil) else { return nil }
        let memberIDs = sourceTree.allWindows.map(\.windowID)
        let rect = layoutRect(for: key, screen: currentScreen)
        return TiledDragContext(
            workspace: workspace,
            physicalDisplayID: physicalDisplayID(for: currentScreen),
            usableFrame: rect,
            gap: gapSize,
            padding: outerPadding,
            maxDepth: maxDepth(for: currentScreen),
            memberIDs: Set(memberIDs),
            floatingIDs: floatingIDs,
            fingerprint: sourceTree.structuralFingerprint(),
            restorationFrame: restorationRect(for: rect)
        )
    }

    private func physicalDisplayID(for screen: NSScreen) -> CGDirectDisplayID {
        tiledDragDisplayID(screen)
    }

    /// Reconcile `trees` with the current monitor topology.
    ///
    /// When a screen is disconnected (e.g., laptop lid close, dock unplug), every
    /// `(workspace, screen)` tree keyed to the vanished screen must either move
    /// to the workspace's new home screen or be pruned. Without this, vanished
    /// trees linger forever, leaking memory and producing stale layouts when the
    /// monitor reconnects with the same physical position.
    ///
    /// - Parameters:
    ///   - currentScreens: the live screens (after `DisplayManager.refresh()`).
    ///   - homeScreenForWorkspace: closure that returns a workspace's current
    ///     home screen, or nil if the workspace has no live home. Caller is
    ///     responsible for running `WorkspaceManager.initializeMonitors()`
    ///     **before** calling this — otherwise the home-screen map is stale and
    ///     migrations target vanished destinations.
    ///   - source: the `layout fit:` log's name for the call: `displayChange`,
    ///     or `resume` after Pause.
    ///
    /// Each migrated tree, and the tree a collision keeps, is judged on its
    /// new screen before it is published (`judgeForPublish`). Nothing is
    /// written here.
    ///
    /// - Note: TilingKey currently keys on screen-origin coordinates. If two
    ///   monitors swap positions during a reconnect, trees follow the position,
    ///   not the physical display. Migrating to `displayID` keying is a future
    ///   change, deferred for risk.
    func handleDisplayChange(currentScreens: [NSScreen],
                             homeScreenForWorkspace: (Int) -> NSScreen?,
                             source: String = "displayChange") {
        // resolution and usable bounds can change without changing a tree key.
        beginLayoutGeneration()
        // the reconcile retiles every visible key; a hold from before it is moot
        heldByKey.removeAll()
        // the keys are about to change. the settle retile puts every tile back
        maximized.removeAll()
        var migrations: [(old: TilingKey, dest: NSScreen)] = []
        var orphans: [TilingKey] = []

        // static anchoring guarantees exactly one home screen per workspace, so
        // a tree is stale unless it sits on its workspace's *current* home. this
        // catches two cases: (1) the home screen vanished (lid close / unplug),
        // and (2) the home moved to a different live screen after a reconnect —
        // e.g. ws1's home is the laptop when it's alone, but the leftmost
        // external once monitors return. case (2) leaves a tree behind on a
        // screen that still exists, so a plain "is the screen still here?" check
        // misses it and the window ends up duplicated across two trees, feeding
        // intendedTileRects a wrong-monitor rect and scrambling directional focus.
        for key in trees.keys {
            // a scratchpad tree has no static home (homeScreenForWorkspace is
            // nil for it) so it would land in orphans and get destroyed on every
            // display change / wake. leave it alone — the next show() reconciles
            // it (tileScratchpad clears that scratchpad's tree on a dead screen).
            if ScratchpadID.isScratchpad(key.workspace) { continue }
            let dest = homeScreenForWorkspace(key.workspace)
            let homeID = dest.map { TilingKey(workspace: key.workspace, screen: $0).screenID }
            if homeID == key.screenID { continue }
            if let dest {
                migrations.append((key, dest))
            } else {
                orphans.append(key)
            }
        }

        for (oldKey, newScreen) in migrations {
            guard let tree = trees.removeValue(forKey: oldKey) else { continue }
            let newKey = TilingKey(workspace: oldKey.workspace, screen: newScreen)
            let rect = layoutRect(for: newKey, screen: newScreen)
            // axes pinned for a landscape screen would stack a portrait one
            tree.dropAutomaticSplitOverrides(ifTurnedTo: rect)
            // the mark belongs to the tree, not to the coordinates. dropping
            // it on migration would let the same unverified windows start
            // advertising intended rects under the new key without a single
            // accepted layout.
            ledger.carry(from: oldKey, to: newKey)
            // a tree may already exist on the destination if the workspace had
            // been visited there before. keep the larger one and merge the
            // other's windows into it — dropping a tree wholesale orphaned its
            // windows into arbitrary-order reinsertion (wake scramble).
            if let existing = trees[newKey] {
                let (keep, donor) = existing.allWindows.count >= tree.allWindows.count
                    ? (existing, tree) : (tree, existing)
                let keepIDs = Set(keep.allWindows.map { $0.windowID })
                let collisionSource = source == "displayChange" ? "collision" : source
                var merged = 0
                for w in donor.allWindows where !keepIDs.contains(w.windowID) {
                    if smartInsertFitting(w, into: keep,
                                          maxDepth: maxDepth(for: newScreen), rect: rect) {
                        merged += 1
                    } else {
                        // depth or known-minimum refusal — the window keeps
                        // its workspace assignment, so the next tile pass
                        // re-inserts or auto-floats it instead of it silently
                        // vanishing.
                        hyprLog(.notice, .lifecycle, "display change: no room to merge '\(w.title ?? "?")' (\(w.windowID)) into ws\(oldKey.workspace) tree — deferring to next tile pass")
                    }
                }
                // placement judged each merged window at its leaf only, so
                // the kept tree is judged whole once the merge is done
                let dropped = Set(judgeForPublish(keep, key: newKey, rect: rect, source: collisionSource))
                trees[newKey] = keep
                queueFitDrops(dropped, workspace: oldKey.workspace, screen: newScreen)
                hyprLog(.notice, .lifecycle, "display change: ws\(oldKey.workspace) tree collision at sid=\(newKey.screenID) — kept \(keep.allWindows.count - merged)-window tree, merged \(merged) from the other")
                continue
            }
            let dropped = judgeForPublish(tree, key: newKey, rect: rect, source: source)
            trees[newKey] = tree
            queueFitDrops(Set(dropped), workspace: oldKey.workspace, screen: newScreen)
            hyprLog(.notice, .lifecycle, "display change: migrated ws\(oldKey.workspace) tree from sid=\(oldKey.screenID) to home (\(tree.allWindows.count) windows)")
        }

        for key in orphans {
            let count = trees[key]?.allWindows.count ?? 0
            trees.removeValue(forKey: key)
            hyprLog(.debug, .lifecycle, "display change: pruned orphaned tree for ws \(key.workspace) (\(count) windows)")
        }

        // a pruned key takes its mark with it. a migrated one already
        // moved its mark above.
        ledger.prune { trees[$0] != nil }
    }

    private var layoutEngine: LayoutEngine {
        LayoutEngine(gapSize: gapSize, outerPadding: outerPadding,
                     minSlotDimension: minSlotDimension)
    }

    private lazy var readbackPoller = FrameReadbackPoller(
        generation: { [weak self] in self?.layoutGeneration ?? UInt64.max },
        ioFactory: frameSizingIOFactory
    )

    /// When set, every verified attempt draws on the one `PassBudget`
    /// started then instead of starting its own.
    private var sharedPassBudgetStart: TimeInterval?

    /// Run `body` with every verified attempt in it sharing one
    /// `PassBudget`, started now. The admission recovery runs a key's
    /// narrowing rounds in one, so four rounds cannot hold the main thread
    /// for four budgets. The rollbacks keep their own deadlines.
    func sharingOnePassBudget<T>(_ body: () -> T) -> T {
        let previous = sharedPassBudgetStart
        sharedPassBudgetStart = previous ?? readbackPoller.now
        defer { sharedPassBudgetStart = previous }
        return body()
    }

    /// Whether the shared budget still has the floor left for another
    /// attempt. Always true outside `sharingOnePassBudget`.
    var passBudgetLeft: Bool {
        guard let start = sharedPassBudgetStart else { return true }
        return PassBudget(started: start).forLaterPass(at: readbackPoller.now) != nil
    }

    private lazy var timeoutRecoveryPoller: FrameReadbackPoller = {
        FrameReadbackPoller(
            configuration: FrameSizingConfiguration().withTimeoutRecoveryBudget,
            generation: { [weak self] in self?.layoutGeneration ?? UInt64.max },
            ioFactory: frameSizingIOFactory
        )
    }()

    /// `applyVerifiedLayout` plus the unverified-geometry bookkeeping for
    /// the key that owns the tree. Every path that owns a key goes through
    /// this. The sole-window stage runs the plain call on a private tree.
    private func applyTrackedLayout(_ tree: BSPTree, in rect: CGRect,
                                    generation: UInt64,
                                    key: TilingKey,
                                    inserted: [CGWindowID] = [],
                                    restorationUsableFrame: CGRect? = nil,
                                    fitPolicy: LayoutFit.Policy = .automatic,
                                    fitSource: String = "tile",
                                    keepsPreShape: Bool = false,
                                    fitDropsIncumbents: Bool = false,
                                    topologyRecoveryMaxDepth: Int? = nil) -> LayoutApplicationOutcome {
        // a key a user action owns (`pressing`) is laid out with the user
        // policy, whatever pass the action runs on it
        let fitPolicy = pressedKeys.contains(key) ? .user : fitPolicy
        // a pass that only rearranges the tree (a removal, a resize, a swap,
        // a split toggle, a force insert) was given no list. it holds what
        // the source names in the tree, or it reads a hung app's window and
        // fails, or writes to one on another space
        let treeOnly = passHeldIDs == nil
        if treeOnly {
            passHeldIDs = heldWindowIDsSource().intersection(tree.allWindows.map(\.windowID))
        }
        defer { if treeOnly { passHeldIDs = nil } }
        if treeOnly, !heldWindowIDs.isEmpty {
            heldByKey[key, default: []].formUnion(heldWindowIDs)
            hyprLog(.notice, .tiling, "layout: ws\(key.workspace) holds \(heldWindowIDs.sorted()) — leaves kept, no frame written")
        }
        // a rebuild names incumbents among its inserts; those still roll back
        let newcomers = Set(inserted)
            .subtracting(admittedWindowIDs[key.workspace] ?? [])
            .subtracting(trees[key]?.allWindows.map(\.windowID) ?? [])
        let maximizedID = maximizedIDForPass(key: key, tree: tree, newcomers: newcomers)
        passMaximizedID = maximizedID
        // the policy is the attempt's from here on: every pass below takes
        // it, and only a user pass has a tree to go back to
        let preAction = fitPolicy == .user || passRetest == .press
            ? preActionTree(for: key, laying: tree) : nil
        let (outcome, passDrops) = collectingFitDrops { applyVerifiedLayout(tree, in: rect, generation: generation,
                                          restorationUsableFrame: restorationUsableFrame
                                              ?? scratchpadRestorationFrame(for: key),
                                          newcomerIDs: newcomers,
                                          fitPolicy: fitPolicy, fitSource: fitSource,
                                          fitScope: Self.fitScope(key),
                                          fitMaxDepth: maxDepth(for: key),
                                          keepsPreShape: keepsPreShape,
                                          fitDropsIncumbents: fitDropsIncumbents,
                                          fitWorkspace: key.workspace,
                                          fitScreen: screen(for: key),
                                          fitPreAction: preAction,
                                          topologyRecoveryMaxDepth: topologyRecoveryMaxDepth) }
        passMaximizedID = nil
        noteGeometry(outcome, for: key, generation: generation, inserted: inserted)
        // nothing was written, so no maximize follow-up either
        if case .refusedBeforeWriting = outcome { return outcome }
        if let maximizedID, layoutGeneration == generation, !heldWindowIDs.contains(maximizedID),
           !passDrops.contains(maximizedID),
           let window = tree.allWindows.first(where: { $0.windowID == maximizedID }),
           !fillsRect(window, rect: rect, generation: generation, policy: fitPolicy, key: key) {
            // it can no longer fill the display, so it goes back to its tile
            hyprLog(.notice, .tiling, "maximize ended: \(maximizedID) refused the full frame on ws\(key.workspace)")
            maximized.removeValue(forKey: key)
            // what the pass dropped is never laid out again here. a live
            // tree a press still holds them in goes back by snapshot, which
            // keeps no shape, so that one is laid out as a copy
            var endTree = tree
            if tree.allWindows.contains(where: { passDrops.contains($0.windowID) }) {
                if trees[key] === tree { endTree = tree.deepClone() }
                for window in endTree.allWindows where passDrops.contains(window.windowID) { endTree.remove(window) }
            }
            let restored = applyVerifiedLayout(endTree, in: rect, generation: generation,
                                               newcomerIDs: newcomers,
                                               fitPolicy: fitPolicy, fitSource: "maximizeEnd",
                                               fitScope: Self.fitScope(key),
                                               fitMaxDepth: maxDepth(for: key),
                                               keepsPreShape: keepsPreShape,
                                               fitWorkspace: key.workspace,
                                               fitScreen: screen(for: key),
                                               fitPreAction: preAction)
            noteGeometry(restored, for: key, generation: generation, inserted: inserted)
            return restored
        }
        return outcome
    }

    /// The layer lays out in its inset region, but a member whose app would
    /// not shrink can sit past it. A rejected layout still rolls such a
    /// member back, so restoration uses the whole monitor, as tileScratchpad
    /// does. nil for every other key.
    private func screen(for key: TilingKey) -> NSScreen? {
        displayManager.screens.first { TilingKey(workspace: key.workspace, screen: $0) == key }
    }

    private func scratchpadRestorationFrame(for key: TilingKey) -> CGRect? {
        guard ScratchpadID.isScratchpad(key.workspace),
              let screen = displayManager.screens.first(where: {
                  TilingKey(workspace: key.workspace, screen: $0) == key
              }) else { return nil }
        return displayManager.cgRect(for: screen)
    }

    /// `newcomerIDs` are windows the caller just inserted that are neither
    /// in the live tree nor admitted to its workspace. One whose captured
    /// original lies outside the restoration rect is not a rollback target:
    /// see `RollbackPlan`.
    internal func applyVerifiedLayout(_ tree: BSPTree, in rect: CGRect,
                                      generation: UInt64,
                                      originalFrames suppliedOriginalFrames: [CGWindowID: CGRect]? = nil,
                                      restorationUsableFrame suppliedRestorationFrame: CGRect? = nil,
                                      newcomerIDs: Set<CGWindowID> = [],
                                      fitPolicy: LayoutFit.Policy = .automatic,
                                      fitSource: String = "tile",
                                      fitScope: String = "ws=? key=?",
                                      fitMaxDepth: Int = TilingConfig.defaultMaxDepth,
                                      keepsPreShape: Bool = false,
                                      fitDropsIncumbents: Bool = false,
                                      fitWorkspace: Int? = nil,
                                      fitScreen: NSScreen? = nil,
                                      fitPreAction: BSPTree? = nil,
                                      topologyRecoveryMaxDepth: Int? = nil) -> LayoutApplicationOutcome {
        // drops belong to one attempt. one left over from another was never
        // routed, and leaving it out here would lose the window
        if !passFitDrops.isEmpty {
            hyprLog(.fault, .tiling, "layout fit drops \(passFitDrops.sorted()) outlived their attempt — cleared")
            assertionFailure("fit drops outlived their attempt")
            passFitDrops = []
        }
        // whatever way the attempt ends, its drops are routed and cleared
        defer { endAttemptDrops(newcomers: newcomerIDs, workspace: fitWorkspace, screen: fitScreen) }
        // a member in native full screen stands at the display's frame, and
        // a size write ends full screen (#104). it keeps its leaf and gets no
        // frame, like a held member, until a pass finds it out again
        // one whose app could not say gets no write on the guess either: the
        // next pass writes it once the app answers
        let previousFullScreen = passFullScreenIDs
        let states = tree.allWindows.filter { !heldWindowIDs.contains($0.windowID) }
            .map { ($0.windowID, isInNativeFullScreen($0)) }
        let unknown = states.filter { $0.1 == nil }.map(\.0)
        passFullScreenIDs = Set(states.filter { $0.1 != false }.map(\.0))
        defer { passFullScreenIDs = previousFullScreen }
        let full = passFullScreenIDs.subtracting(unknown)
        if !full.isEmpty {
            hyprLog(.notice, .tiling, "layout: \(full.sorted()) in native full screen"
                    + " — leaves kept, no frame written")
        }
        if !unknown.isEmpty {
            hyprLog(.notice, .tiling, "layout: \(unknown.sorted()) full screen unknown"
                    + " — leaves kept, no frame written")
        }
        let previousPlaced = passPlacedIDs
        passPlacedIDs = []
        defer { passPlacedIDs = previousPlaced }
        // the attempt's policy, set once here: every follow-up reads it.
        // a pressed retest never drops: user policy
        let fit = FitGate(policy: passRetest == .press ? .user : fitPolicy,
                          source: passRetest != nil && fitSource == "tile" ? "retest" : fitSource,
                          scope: fitScope, maxDepth: fitMaxDepth,
                          keepsPreShape: keepsPreShape || passKeepsPreShape,
                          dropsIncumbents: fitDropsIncumbents,
                          workspace: fitWorkspace,
                          retest: passRetest,
                          preAction: fitPreAction,
                          topologyRecoveryMaxDepth: topologyRecoveryMaxDepth)
        hyprLog(.debug, .tiling, "layout attempt: \(fitScope) source=\(fit.source) policy=\(fit.policy.rawValue)"
                + " gen=\(generation)")
        let outcome = applyVerifiedLayoutAttempt(tree, in: rect, generation: generation,
                                                  originalFrames: suppliedOriginalFrames,
                                                  restorationUsableFrame: suppliedRestorationFrame,
                                                  newcomerIDs: newcomerIDs, fit: fit)
        switch outcome {
        case .accepted: break
        case let .rejectedRestored(reason, frames, progress):
            hyprLog(.notice, .tiling, "verified layout rejected and restored: reason=\(reason.trace) actual=\(frames)"
                    + Self.overlapTrace(progress))
        case let .degraded(candidateReason, restorationReason, attempted, frames, progress):
            hyprLog(.notice, .tiling,
                    "verified layout degraded: candidate=\(candidateReason.trace) restoration=\(restorationReason?.trace ?? "nil") attempted=\(attempted) actual=\(frames)"
                    + Self.overlapTrace(progress))
        case .refusedBeforeWriting:
            // the gate logged its `layout fit:` line
            return outcome
        }
        // detection only: a member no layout of this attempt placed, and
        // nothing held, dropped or left alone on purpose, stands wherever it
        // was with the tree still claiming it
        // an attempt that placed nothing (its originals could not be read)
        // wrote nothing: there is nothing to check
        if layoutGeneration == generation, !passPlacedIDs.isEmpty,
           let line = Self.unplacedLine(tree.allWindows.map(\.windowID), placed: passPlacedIDs,
                                        skipped: unwrittenWindowIDs.union(passFitDrops),
                                        scope: fitScope, source: fitSource, generation: generation) {
            hyprLog(.notice, .tiling, line)
        }
        return outcome
    }

    /// The notice for tree members no layout of an attempt placed, or nil
    /// when every member was placed or skipped on purpose.
    static func unplacedLine(_ members: [CGWindowID], placed: Set<CGWindowID>, skipped: Set<CGWindowID>,
                             scope: String, source: String, generation: UInt64) -> String? {
        let unplaced = members.filter { !placed.contains($0) && !skipped.contains($0) }
        guard !unplaced.isEmpty else { return nil }
        return "layout unplaced: \(scope) source=\(source) gen=\(generation) ids=\(unplaced.sorted())"
            + " — in the tree, but no layout of this attempt placed them"
    }

    private func notePlaced(_ layouts: [(HyprWindow, CGRect)]) {
        for (window, _) in layouts { passPlacedIDs.insert(window.windowID) }
    }

    private static func overlapTrace(_ progress: FrameSizingProgressReport) -> String {
        guard !progress.restorationOverlaps.isEmpty else { return "" }
        return " originalOverlap=" + progress.restorationOverlaps
            .map { "\($0.first)/\($0.second)" }.joined(separator: ",")
    }

    /// The windows a refused pass left more than a point off their target,
    /// target first, then what they read back as. The rollback lines print
    /// restored frames, so without this Console cannot say which window
    /// was off or by how much.
    private static func offTargetTrace(_ layouts: [(HyprWindow, CGRect)],
                                       actual: [CGWindowID: CGRect]) -> String {
        let off = layouts.compactMap { window, target -> String? in
            guard let frame = actual[window.windowID] else {
                return "\(window.windowID): target=\(target) actual=unread"
            }
            let close = abs(frame.minX - target.minX) <= 1 && abs(frame.minY - target.minY) <= 1
                && abs(frame.width - target.width) <= 1 && abs(frame.height - target.height) <= 1
            return close ? nil : "\(window.windowID): target=\(target) actual=\(frame)"
        }
        return " off=[" + off.joined(separator: ", ") + "]"
    }

    /// Whether a candidate may become the live tree.
    ///
    /// Only an accepted layout publishes. Acceptance is the one state that
    /// carries every condition at once: every setter returned success
    /// for every target, or the in-place pass sent none because every
    /// window already stood on its target in two matching reads; the final
    /// readback was complete and stable, every window matched its target
    /// within the per-window tolerances, and the aggregate geometry passed
    /// `validateFrames`. Anything else — a
    /// partial write, an unreadable or unsettled readback, a cleanup error
    /// after clean-looking frames, a window that stopped 340 points short —
    /// keeps the prior membership and ratios and leaves the key unverified.
    /// The caller's `layoutGeneration == generation` check is the ownership
    /// half of the gate.
    ///
    /// A layout with no targets writes nothing and has nothing to verify.
    /// It publishes because that is how a workspace that lost its last
    /// window empties its tree, not because an empty set satisfied a test.
    private func publishes(_ outcome: LayoutApplicationOutcome) -> Bool {
        guard case let .accepted(_, progress) = outcome else { return false }
        return progress.candidateVerified
    }

    /// Record whether `key`'s geometry is still something the tree can
    /// speak for. An accepted layout clears the mark; anything else sets
    /// it, because the frames the tree describes were not the frames the
    /// screen ended up with. Superseded work touches nothing: a newer
    /// generation already owns the key.
    private func noteGeometry(_ outcome: LayoutApplicationOutcome, for key: TilingKey,
                              generation: UInt64, inserted: [CGWindowID]) {
        guard layoutGeneration == generation else { return }
        if publishes(outcome) {
            clearLayoutMarks(key)
            return
        }
        // nothing was written, so the frames still say what they said
        if case .refusedBeforeWriting = outcome { return }
        var ids = Set(inserted)
        ids.formUnion(outcome.progress.candidate.targetIDs)
        var restored = false
        if case .rejectedRestored = outcome { restored = true }
        ledger.mark(key, windowIDs: ids, insertedIDs: Set(inserted), restored: restored)
    }

    /// Every `(workspace, screen)` whose geometry the engine cannot speak
    /// for. The state dump and tests read it.
    var unverifiedLayouts: [UnverifiedLayout] {
        ledger.unverifiedKeys.sorted { ($0.workspace, $0.screenID) < ($1.workspace, $1.screenID) }
            .map { key in
                let screen = displayManager.screens.first {
                    TilingKey(workspace: key.workspace, screen: $0) == key
                }
                let treeIDs = Set(trees[key]?.allWindows.map(\.windowID) ?? [])
                return UnverifiedLayout(workspace: key.workspace, screen: screen,
                                        windowIDs: (ledger.unverifiedRecord(for: key)?.windowIDs ?? []).union(treeIDs),
                                        insertedIDs: ledger.unverifiedRecord(for: key)?.insertedIDs ?? [])
            }
    }

    /// Every window living under an unverified key. The state dump's
    /// `unverified=` field.
    var unverifiedGeometryWindowIDs: Set<CGWindowID> {
        unverifiedLayouts.reduce(into: Set<CGWindowID>()) { $0.formUnion($1.windowIDs) }
    }

    /// Windows waiting on a bounded recovery attempt, or on the evidence
    /// that would let one finish. The records live in `AdmissionRecovery`,
    /// which is orchestration, not tree state; the engine only reads them
    /// so the state dump has one place to ask.
    var pendingRecoveryWindowIDs: Set<CGWindowID> { pendingRecoverySource() }

    /// Set by `WindowManager` to the admission recovery's pending set.
    var pendingRecoverySource: () -> Set<CGWindowID> = { [] }

    /// Mark `(workspace, screen)` unverified on somebody else's evidence.
    ///
    /// For the drift monitor, which watches a tiled window's app take its
    /// frame back after an accepted layout. The tree stopped describing the
    /// screen, and nothing here should pretend otherwise until a layout for
    /// the key is accepted again. No-op for a key with no tree.
    func markUnverifiedGeometry(forWorkspace workspace: Int, screen: NSScreen, reason: String) {
        let key = TilingKey(workspace: workspace, screen: screen)
        guard let tree = trees[key] else { return }
        ledger.mark(key, windowIDs: Set(tree.allWindows.map(\.windowID)), insertedIDs: [], restored: false)
        hyprLog(.notice, .tiling, "unverified mark set for ws\(workspace): \(reason)")
    }

    /// Drop the unverified mark for `(workspace, screen)` without laying
    /// anything out, if the incumbents are provably back where the tree
    /// says. For the admission recovery, which gives up on a key once it has
    /// floated the newcomer in place.
    ///
    /// The engine decides, not the caller: the mark belongs to the key and
    /// any number of attempts may have set it, so only the engine knows
    /// whether every one of them put its originals back. Ordinary clearing
    /// still happens on its own, when a layout for the key is accepted.
    ///
    /// - Returns: whether the mark was dropped.
    @discardableResult
    func clearUnverifiedGeometry(forWorkspace workspace: Int, screen: NSScreen) -> Bool {
        let key = TilingKey(workspace: workspace, screen: screen)
        guard ledger.clearUnverifiedIfRestored(key) else {
            hyprLog(.notice, .tiling, "unverified mark kept for ws\(workspace): a rollback did not verify")
            return false
        }
        return true
    }

    /// What one attempt carries through its steps. Local to the attempt, and
    /// none of the engine's scoped flags live here.
    private struct VerifiedAttempt {
        let tree: BSPTree
        let candidate: BSPTree
        let rect: CGRect
        let generation: UInt64
        let windows: [HyprWindow]
        let originalFrames: [CGWindowID: CGRect]
        let restorationFrame: CGRect
        let newcomerIDs: Set<CGWindowID>
        let firstLayouts: [(HyprWindow, CGRect)]
        /// the ratios `firstLayouts` came from, when a known minimum moved
        /// them off the tree's. nil when they are the tree's own
        let firstRatios: BSPTree?
        /// the tree `LayoutFit` gave the gate when its pins differ from the
        /// tree's. every path that keeps the first layouts takes its root
        let fitTree: BSPTree?
        /// how the gate judged this pass, and the tree its ladder judges:
        /// `tree`, or a copy without the automatic pins of a turned rect.
        /// the parked follow-up's re-ask judges the same tree again
        let fit: FitGate
        let judged: BSPTree
        let scaleChanges: [CGWindowID: (from: CGFloat, to: CGFloat)]
        let budget: PassBudget
        let scalePoller: FrameReadbackPoller
        let poller: FrameReadbackPoller
    }

    /// The pass that decided a refused attempt.
    private struct TerminalPass {
        var result: FrameReadbackPoller.Result
        var layouts: [(HyprWindow, CGRect)]
        /// every layout this attempt wrote, first one first
        var written: [[(HyprWindow, CGRect)]] = []
        /// where each window stands after the last pass that read it: its
        /// original until then
        var onScreen: [CGWindowID: CGRect] = [:]
        /// a pass of this attempt read a window back refusing its size:
        /// a floor was learned
        var learnedConflict = false
        // what publishing it unverified would have to carry over to the
        // tree: its adjusted ratios, or its rebuilt topology
        var adopt: () -> Void = {}
    }

    private enum AttemptStep<Value> {
        case proceed(Value)
        case finished(LayoutApplicationOutcome)
    }

    private func applyVerifiedLayoutAttempt(_ tree: BSPTree, in rect: CGRect, generation: UInt64,
                                            originalFrames suppliedOriginalFrames: [CGWindowID: CGRect]?,
                                            restorationUsableFrame suppliedRestorationFrame: CGRect?,
                                            newcomerIDs: Set<CGWindowID>,
                                            fit: FitGate) -> LayoutApplicationOutcome {
        // a held member is in the tree but not in this pass: nothing is read
        // from it or written to it
        var windows = tree.allWindows.filter { !unwrittenWindowIDs.contains($0.windowID) }
        let restorationFrame = suppliedRestorationFrame ?? restorationRect(for: rect)
        var originalFrames: [CGWindowID: CGRect]
        switch attemptOriginals(windows, supplied: suppliedOriginalFrames, generation: generation) {
        case let .finished(outcome): return outcome
        case let .proceed(frames): originalFrames = frames
        }

        let candidate: BSPTree
        var firstRatios: BSPTree?
        var fitTree: BSPTree?
        var judged = fit.policy == .automatic && !fit.keepsPreShape ? withoutTurnedPins(tree, in: rect) : tree
        // the attempt is the rest of every fit drop this pass made: the tree
        // it publishes and the one every adjusted pass, retry and follow-up
        // judges. never written, so nothing to roll back either:
        // a parked one must not refuse the others' rollback
        func leaveOutFitDrops() {
            let gone = passFitDrops.intersection(tree.allWindows.map(\.windowID))
            guard !gone.isEmpty else { return }
            for window in tree.allWindows where gone.contains(window.windowID) { tree.remove(window) }
            if judged !== tree {
                judged = judged.deepClone()
                for window in judged.allWindows where gone.contains(window.windowID) { judged.remove(window) }
            }
            windows.removeAll { gone.contains($0.windowID) }
            originalFrames = originalFrames.filter { !gone.contains($0.key) }
        }
        leaveOutFitDrops()
        // a press's retest never writes a tenant parked or off screen (more
        // than the slack past the display) to test it: a rollback could not
        // put it back. an automatic one (a reveal, a restore) writes them
        if fit.retest == .press, let first = RollbackPlan.parkedIncumbents(
            originalFrames: originalFrames, newcomerIDs: newcomerIDs, restorationFrame: restorationFrame,
            slack: FrameSizingConfiguration().aggregateSafetySlack).first {
            hyprLog(.notice, .tiling, "layout fit: \(fit.scope) source=\(fit.source) verdict=refused"
                    + " conflict=\(first) — a retest never writes a tenant parked or off screen")
            return .refusedBeforeWriting(conflict: first)
        }
        // next first: an automatic pass writes next's own tree, pre-shaped
        // from the known floors, whenever it holds every evidence floor.
        // the ladder below runs only when it truly can't fit
        let nextTree = fit.policy == .automatic && !fit.keepsPreShape
            ? nextShape(tree, in: rect, fit: fit) : nil
        if let nextTree {
            candidate = nextTree.tree
            firstRatios = nextTree.adjusted ? nextTree.tree.deepClone() : nil
        } else {
            switch fitCandidate(judged, original: tree, in: rect, originals: originalFrames, fit: fit,
                                newcomers: newcomerIDs) {
            case let .refused(conflict):
                return .refusedBeforeWriting(conflict: conflict)
            case let .candidate(shaped, adopt, drops):
                candidate = shaped.deepClone()
                // decided before any write, so no exit of the attempt can skip it
                if !drops.isEmpty { commitGateDrops(drops, fit: fit) }
                leaveOutFitDrops()
                switch adopt {
                case .none: break
                case .ratios: firstRatios = shaped
                case .root: fitTree = shaped
                }
            case .preShape:
                // the old pre-shape: a minimum the memory already knows is
                // applied before the first write, on the axes as they are
                candidate = tree.deepClone()
                let known = knownMinimumConflicts(in: candidate, rect: rect)
                if !known.isEmpty {
                    candidate.adjustForMinSizes(known, in: rect, gap: gapSize, padding: outerPadding)
                    firstRatios = candidate.deepClone()
                }
            }
        }
        let firstLayouts = writable(candidate.layout(in: rect, gap: gapSize, padding: outerPadding))
        notePlaced(firstLayouts)
        // a window arriving from a screen with a different backing scale
        // makes its app redraw at the new scale while our calls queue behind
        // it. that pass, and a rollback carrying it back, get the longer
        // budget; nothing else does.
        let scaleChanges = scaleChanges(originalFrames, destination: rect)
        // one budget for the forward passes, see `PassBudget`. the
        // rollbacks are not in it
        let budget = PassBudget(started: sharedPassBudgetStart ?? readbackPoller.now)
        let scalePoller = scaleChanges.isEmpty ? readbackPoller : readbackPoller.withScaleChangeBudget()
        let poller = scalePoller.withRemainingBudget(budget.forCandidate(at: readbackPoller.now))
        if !scaleChanges.isEmpty {
            hyprLog(.notice, .tiling, "verified layout scale change: ids=["
                    + scaleChanges.keys.sorted().map { id in
                        let change = scaleChanges[id]!
                        return "\(id):\(Self.scale(change.from))→\(Self.scale(change.to))"
                    }.joined(separator: ", ")
                    + "] deadline=\(Int((poller.deadline * 1000).rounded()))ms")
        }
        // set only while a press that may glide is in flight, so a pass
        // with no listener computes nothing
        if let onTeleportWillWrite {
            onTeleportWillWrite(TeleportPlanner.moves(originals: originalFrames,
                                                      targets: firstLayouts.map { ($0.0.windowID, $0.1) }))
        }
        // a snapshot: the adjusted pass may move the candidate's ratios
        // again, and a pass that writes the first layouts must publish
        // these, whichever path accepts or keeps it
        let attempt = VerifiedAttempt(tree: tree, candidate: candidate, rect: rect, generation: generation,
                                      windows: windows, originalFrames: originalFrames,
                                      restorationFrame: restorationFrame, newcomerIDs: newcomerIDs,
                                      firstLayouts: firstLayouts,
                                      firstRatios: firstRatios, fitTree: fitTree,
                                      fit: fit, judged: judged,
                                      scaleChanges: scaleChanges,
                                      budget: budget, scalePoller: scalePoller, poller: poller)
        let first = runFirstPass(attempt)
        if case .accepted = first.verdict {
            adoptFirstRatios(attempt)
            return .accepted(actualFrames: first.actualFrames,
                             progress: FrameSizingProgressReport(candidate: first.progress))
        }
        switch answerRefusal(first, attempt) {
        case let .finished(outcome): return outcome
        case let .proceed(terminal): return finishRefusedAttempt(terminal, attempt)
        }
    }

    /// The frames a refused attempt would put back: the caller's, when a
    /// prepared pass captured them, or a fresh capture.
    private func attemptOriginals(_ windows: [HyprWindow], supplied: [CGWindowID: CGRect]?,
                                  generation: UInt64) -> AttemptStep<[CGWindowID: CGRect]> {
        // a prepared pass may have captured a member held since
        if let suppliedOriginalFrames = supplied?.filter({ !unwrittenWindowIDs.contains($0.key) }) {
            guard suppliedOriginalFrames.count == windows.count,
                  windows.allSatisfy({ suppliedOriginalFrames[$0.windowID] != nil }) else {
                let missing = windows.first { suppliedOriginalFrames[$0.windowID] == nil }
                return .finished(.degraded(candidateReason: .windowUnavailable(missing?.windowID ?? 0),
                                           restorationReason: nil, restorationAttempted: false,
                                           actualFrames: suppliedOriginalFrames,
                                           progress: FrameSizingProgressReport()))
            }
            return .proceed(suppliedOriginalFrames)
        }
        let captured = readbackPoller.captureFrames(windows, generation: generation)
        guard case .accepted = captured.verdict,
              captured.actualFrames.count == windows.count else {
            let missing = windows.first { captured.actualFrames[$0.windowID] == nil }
            return .finished(.degraded(
                candidateReason: captured.verdict.failure ?? .windowUnavailable(missing?.windowID ?? 0),
                restorationReason: nil, restorationAttempted: false,
                actualFrames: captured.actualFrames,
                progress: FrameSizingProgressReport(candidate: captured.progress)
            ))
        }
        return .proceed(captured.actualFrames)
    }

    // a pass after the candidate: capped at what is left, or nil when
    // that is under the floor
    private func laterPass(_ poller: FrameReadbackPoller, _ name: String,
                           budget: PassBudget) -> FrameReadbackPoller? {
        let now = readbackPoller.now
        guard let left = budget.forLaterPass(at: now) else {
            hyprLog(.notice, .tiling, "verified layout \(name) skipped: "
                    + "\(Int((budget.remaining(at: now) * 1000).rounded()))ms of the pass budget left")
            return nil
        }
        return poller.withRemainingBudget(left)
    }

    private func runFirstPass(_ attempt: VerifiedAttempt) -> FrameReadbackPoller.Result {
        let crossing = crossingWrites(attempt.originalFrames, layouts: attempt.firstLayouts,
                                      destination: attempt.rect)
        let positionFirstIDs = crossing.positionFirst
        let inPlaceStaging = inPlaceStagingOrigins(attempt.originalFrames, layouts: attempt.firstLayouts,
                                                   destination: attempt.rect)
            .merging(crossing.inPlaceStaging, uniquingKeysWith: { first, _ in first })
        // the first pass gets the captured originals: a layout every window
        // already stands on is accepted from them, without a write
        return !positionFirstIDs.isEmpty || !inPlaceStaging.isEmpty
            ? reconcile(attempt.poller.applyWorkspaceReveal(attempt.firstLayouts,
                                                            positionFirstWindowIDs: positionFirstIDs,
                                                            firstReadWindowIDs: Self.firstReadWindowIDs(
                                                                originals: attempt.originalFrames,
                                                                targets: attempt.firstLayouts.filter {
                                                                    positionFirstIDs.contains($0.0.windowID)
                                                                }.map { ($0.0.windowID, $0.1) },
                                                                screens: displayManager.screens.map {
                                                                    displayManager.cgRect(for: $0)
                                                                }),
                                                            stagingOrigins: crossing.staging,
                                                            crossingSizes: crossing.crossingSizes,
                                                            inPlaceStagingOrigins: inPlaceStaging,
                                                            usableFrame: attempt.rect, gap: gapSize,
                                                            generation: attempt.generation,
                                                            originalFrames: attempt.originalFrames),
                        generation: attempt.generation)
            : applyLayout(attempt.firstLayouts, usableFrame: attempt.rect, generation: attempt.generation,
                          poller: attempt.poller, originalFrames: attempt.originalFrames)
    }

    /// A refused first pass gets the adjusted pass, then the topology
    /// recovery, while the budget lasts. Either can still be accepted. As
    /// next: what a refusal taught is judged again by the next pass, after
    /// the rollback. Only a pass whose originals are parked, which no
    /// rollback can put back, asks `LayoutFit` again here.
    private func answerRefusal(_ first: FrameReadbackPoller.Result,
                               _ attempt: VerifiedAttempt) -> AttemptStep<TerminalPass> {
        let candidate = attempt.candidate, tree = attempt.tree
        let rect = attempt.rect, generation = attempt.generation
        var terminal = TerminalPass(result: first, layouts: attempt.firstLayouts,
                                    written: [attempt.firstLayouts],
                                    onScreen: attempt.originalFrames.merging(first.actualFrames) { $1 },
                                    adopt: { self.adoptFirstRatios(attempt) })
        if case .rejected = first.verdict, !first.conflicts.isEmpty,
           layoutGeneration == generation {
            terminal.learnedConflict = true
            let conflicts = first.conflicts.map { (window: $0.window, actual: $0.actual) }
            candidate.adjustForMinSizes(conflicts, in: rect, gap: gapSize, padding: outerPadding,
                                        givingWayOnUserSet: true)
            var adjusted = writable(candidate.layout(in: rect, gap: gapSize, padding: outerPadding))
            // a floor an earlier pass taught still counts. one more try for
            // the windows it rules out, then the layout must pass both checks
            var broken = knownMinimumConflicts(in: adjusted)
            if !broken.isEmpty {
                candidate.adjustForMinSizes(broken, in: rect, gap: gapSize, padding: outerPadding,
                                            givingWayOnUserSet: true)
                adjusted = writable(candidate.layout(in: rect, gap: gapSize, padding: outerPadding))
                broken = knownMinimumConflicts(in: adjusted)
            }
            let frames = Dictionary(uniqueKeysWithValues: adjusted.map { ($0.0.windowID, $0.1) })
            if let ruling = broken.first {
                hyprLog(.notice, .tiling, "adjusted layout skipped: wid=\(ruling.window.windowID)"
                        + " floor=\(Self.sizeText(ruling.actual))"
                        + " slot=\(Self.sizeText(frames[ruling.window.windowID]?.size ?? .zero))"
                        + " — a known minimum rules it out")
            }
            let tolerance = FrameSizingConfiguration().sizeOvershootTolerance
            let resolves = broken.isEmpty && first.observations.allSatisfy { observation in
                guard let frame = frames[observation.window.windowID] else { return false }
                return (!observation.widthConflict || observation.actual.width <= frame.width + tolerance)
                    && (!observation.heightConflict || observation.actual.height <= frame.height + tolerance)
            }
            if resolves, let adjustedPoller = laterPass(attempt.poller, "adjusted pass", budget: attempt.budget) {
                terminal.layouts = adjusted
                terminal.result = applyLayoutFinal(adjusted, usableFrame: rect, generation: generation,
                                                   poller: adjustedPoller)
                terminal.written.append(adjusted)
                notePlaced(adjusted)
                terminal.onScreen.merge(terminal.result.actualFrames) { $1 }
                terminal.learnedConflict = terminal.learnedConflict || !terminal.result.conflicts.isEmpty
                let adoptAdjusted = {
                    if attempt.fitTree != nil {
                        // the candidate carries the fit's pins, not the tree's
                        self.adoptFitTree(candidate.deepClone(), into: tree, rect: rect)
                    } else {
                        self.copyVerifiedRatios(from: candidate.root, to: tree.root)
                    }
                }
                terminal.adopt = adoptAdjusted
                if case .accepted = terminal.result.verdict {
                    adoptAdjusted()
                    return .finished(.accepted(actualFrames: terminal.result.actualFrames,
                                               progress: FrameSizingProgressReport(candidate: terminal.result.progress)))
                }
            }

            let adjustedStillRefused = !resolves || !terminal.result.conflicts.isEmpty
            let recovered = attempt.fit.topologyRecoveryMaxDepth.flatMap { maxDepth in
                topologyRecoveredTree(attempt.windows, in: rect, maxDepth: maxDepth)
            }
            if adjustedStillRefused, layoutGeneration == generation,
               let recovered, let recoveryPoller = laterPass(attempt.poller, "topology recovery", budget: attempt.budget) {
                hyprLog(.notice, .tiling, "admission topology recovery: ids="
                        + "[" + attempt.windows.map { String($0.windowID) }.joined(separator: ", ") + "]")
                let layouts = recovered.layout(in: rect, gap: gapSize, padding: outerPadding)
                terminal.layouts = layouts
                terminal.result = applyLayoutFinal(layouts, usableFrame: rect, generation: generation,
                                                   poller: recoveryPoller)
                terminal.written.append(layouts)
                notePlaced(layouts)
                terminal.onScreen.merge(terminal.result.actualFrames) { $1 }
                terminal.learnedConflict = terminal.learnedConflict || !terminal.result.conflicts.isEmpty
                terminal.adopt = { tree.root = recovered.root }
                if case .accepted = terminal.result.verdict {
                    tree.root = recovered.root
                    hyprLog(.notice, .tiling, "admission topology recovery accepted")
                    return .finished(.accepted(actualFrames: terminal.result.actualFrames,
                                               progress: FrameSizingProgressReport(candidate: terminal.result.progress)))
                }
            } else if adjustedStillRefused, layoutGeneration == generation, parksOriginals(attempt),
                      let reask = reaskedFit(attempt, written: terminal.written, source: "reask"),
                      let reaskPoller = laterPass(attempt.poller, "layout fit re-ask", budget: attempt.budget) {
                // the parked dead end: no rollback can put these originals
                // back, so the floors this refusal taught get one later pass
                terminal.layouts = reask.layouts
                terminal.result = applyLayoutFinal(reask.layouts, usableFrame: rect, generation: generation,
                                                   poller: reaskPoller)
                terminal.written.append(reask.layouts)
                notePlaced(reask.layouts)
                terminal.onScreen.merge(terminal.result.actualFrames) { $1 }
                terminal.learnedConflict = terminal.learnedConflict || !terminal.result.conflicts.isEmpty
                let adoptReask = {
                    self.adoptFitTree(reask.tree.deepClone(), into: tree, rect: rect)
                    self.passFitDrops.formUnion(reask.drops)
                }
                terminal.adopt = adoptReask
                if case .accepted = terminal.result.verdict {
                    adoptReask()
                    hyprLog(.notice, .tiling, "layout fit re-ask accepted: \(attempt.fit.scope)")
                    return .finished(.accepted(actualFrames: terminal.result.actualFrames,
                                               progress: FrameSizingProgressReport(candidate: terminal.result.progress)))
                }
            } else if !resolves {
                hyprLog(.notice, .tiling, "adjusted layout cannot resolve observed constraints — restoring")
            }
        }
        return .proceed(terminal)
    }

    /// Whether a rollback of `attempt` would be refused: an incumbent's
    /// original is parked or off screen, as `RollbackPlan.make` reads it.
    private func parksOriginals(_ attempt: VerifiedAttempt) -> Bool {
        !RollbackPlan.parkedIncumbents(originalFrames: attempt.originalFrames, newcomerIDs: attempt.newcomerIDs,
                                       restorationFrame: attempt.restorationFrame,
                                       slack: FrameSizingConfiguration().aggregateSafetySlack).isEmpty
    }

    /// Nothing was accepted: keep a timed-out pass where the recovery asked
    /// for that, otherwise roll back.
    private func finishRefusedAttempt(_ terminal: TerminalPass, _ attempt: VerifiedAttempt) -> LayoutApplicationOutcome {
        let generation = attempt.generation, windows = attempt.windows
        var terminalResult = terminal.result
        var candidateProgress = FrameSizingProgressReport(candidate: terminalResult.progress)
        var onScreen = terminal.onScreen
        var learnedConflict = terminal.learnedConflict
        guard layoutGeneration == generation else {
            return .degraded(candidateReason: .superseded, restorationReason: nil,
                             restorationAttempted: false,
                             actualFrames: terminalResult.actualFrames,
                             progress: candidateProgress)
        }
        var reason = terminalResult.verdict.failure ?? .attemptsExhausted
        hyprLog(.notice, .tiling, "verified layout candidate failed: reason=\(reason.trace)"
                + " phase=\(terminalResult.progress.phase.rawValue)"
                + Self.offTargetTrace(terminal.layouts, actual: terminalResult.actualFrames)
                + " actual=\(terminalResult.actualFrames)")
        // the admission recovery's last retry. the app did not answer in time,
        // which is not a refusal, so the frames it was sent stay where they
        // are and the caller publishes the tree unverified. a rollback here
        // would be one more batch of calls to an app that is not answering.
        if keepsTimedOutAdmission, reason.isTimeout, Self.wroteEveryTarget(terminalResult.progress) {
            terminal.adopt()
            hyprLog(.notice, .tiling, "verified layout kept unverified: reason=\(reason)"
                    + " phase=\(terminalResult.progress.phase.rawValue) ids=["
                    + windows.map { String($0.windowID) }.joined(separator: ", ")
                    + "] — a timeout, not a refusal; no rollback")
            var kept = candidateProgress
            kept.keptWithoutRollback = true
            return .degraded(candidateReason: reason, restorationReason: nil,
                             restorationAttempted: false,
                             actualFrames: terminalResult.actualFrames,
                             progress: kept)
        }
        // a window arriving from another screen waits out a busy app and
        // is written again before anything rolls back
        var retriedBeforeRollback = false
        if let retry = retryBeforeRollback(reason, terminal, attempt) {
            if case .accepted = retry.verdict {
                terminal.adopt()
                hyprLog(.notice, .tiling, "verified layout AX timeout retry accepted")
                return .accepted(actualFrames: retry.actualFrames,
                                 progress: FrameSizingProgressReport(candidate: retry.progress))
            }
            retriedBeforeRollback = true
            terminalResult = retry
            onScreen.merge(retry.actualFrames) { $1 }
            learnedConflict = learnedConflict || !retry.conflicts.isEmpty
            candidateProgress = FrameSizingProgressReport(candidate: retry.progress)
            reason = retry.verdict.failure ?? .attemptsExhausted
            hyprLog(.notice, .tiling, "verified layout AX timeout retry refused: reason=\(reason.trace)"
                    + Self.offTargetTrace(terminal.layouts, actual: retry.actualFrames))
            guard layoutGeneration == generation else {
                return .degraded(candidateReason: .superseded, restorationReason: nil,
                                 restorationAttempted: false,
                                 actualFrames: retry.actualFrames,
                                 progress: candidateProgress)
            }
        }
        let leftInPlace: Set<CGWindowID>
        switch RollbackPlan.make(originalFrames: attempt.originalFrames, newcomerIDs: attempt.newcomerIDs,
                                 restorationFrame: attempt.restorationFrame,
                                 slack: FrameSizingConfiguration().aggregateSafetySlack) {
        case let .refused(invalidOriginalID):
            // an original parked off the usable frame is not a restoration
            // target, so the candidate writes stay where they landed
            var written = terminal
            written.onScreen = onScreen
            written.learnedConflict = learnedConflict
            return parkedFollowUp(written, attempt, reason: reason, invalidOriginalID: invalidOriginalID,
                                  actualFrames: terminalResult.actualFrames, progress: candidateProgress)
        case let .restore(leavingInPlace):
            leftInPlace = leavingInPlace
        }
        if !leftInPlace.isEmpty {
            hyprLog(.notice, .tiling, "verified layout rollback leaves newcomers in place: ids=["
                    + leftInPlace.sorted().map(String.init).joined(separator: ", ")
                    + "] — their originals are outside the restoration rect")
        }
        let originals = windows.compactMap { window in
            leftInPlace.contains(window.windowID)
                ? nil : attempt.originalFrames[window.windowID].map { (window, $0) }
        }
        // only a rollback that carries a window back across the scale
        // boundary is slow for the same reason the candidate was
        let restoresAcrossScales = originals.contains { attempt.scaleChanges[$0.0.windowID] != nil }
        // the safety net keeps its own deadline, whatever the passes before
        // it spent: see `PassBudget`
        let restorationPoller = restoresAcrossScales ? attempt.scalePoller : readbackPoller
        let order = restorationWriteOrder(originals, sentTo: terminal.layouts,
                                          written: terminalResult.progress.possiblyWritten)
        let restored = restore(originals, poller: restorationPoller, order: order, attempt: attempt)
        var progress = candidateProgress
        progress.restoration = restored.progress
        progress.restorationOverlaps = restored.overlaps
        if case .accepted = restored.verdict {
            let relaxedScalePoller = attempt.scaleChanges.isEmpty
                ? timeoutRecoveryPoller : timeoutRecoveryPoller.withScaleChangeBudget()
            if !retriedBeforeRollback, terminalResult.progress.phase == .candidate,
               terminalResult.progress.timeoutShapedCannotComplete,
               reason.isDirectCannotComplete,
               layoutGeneration == generation,
               let relaxedPoller = laterPass(relaxedScalePoller, "AX timeout recovery", budget: attempt.budget) {
                return retryAfterAXTimeout(reason, attempt, poller: relaxedPoller,
                                           restorationPoller: restoresAcrossScales
                                               ? relaxedScalePoller : timeoutRecoveryPoller,
                                           originals: originals)
            }
            return .rejectedRestored(reason: reason, actualFrames: restored.actualFrames,
                                     progress: progress)
        }
        return .degraded(candidateReason: reason,
                         restorationReason: restored.verdict.failure,
                         restorationAttempted: true,
                         actualFrames: restored.actualFrames,
                         progress: progress)
    }

    /// The no-fit outcome of a refused pass whose originals are parked.
    /// The rollback cannot put them back, so whatever the passes wrote
    /// stays on screen. It judges with the attempt's own policy, never one
    /// of its own, and with no bypass: a retest's set-aside floors are
    /// back, along with what the refusal just taught.
    ///
    /// The automatic policy acts only when a pass of the attempt learned a
    /// floor and the attempt did not end on a timeout. Otherwise it ends
    /// degraded, as next does, and the next pass fixes it. When it acts, it
    /// asks `LayoutFit` once more and writes that once if it is new and the
    /// budget has room. Accepted, the tree takes it.
    /// The user policy writes the tree as it was before the press instead,
    /// and reports a refusal either way: the caller puts its tree back and
    /// shakes. A user pin never flips here.
    ///
    /// Otherwise, when tiles left on screen overlap, the fewest of them are
    /// left out: they float in place at the next turn, and the recovery
    /// retiles the rest. With no overlap, and for a one-window pass that
    /// keeps the pre-shape, the outcome is degraded as before.
    ///
    /// The one routing point for a pass that ends here, whatever its
    /// source: a background pass, a press, a swap, a float→tile, a move,
    /// or a retest (`retesting`).
    private func parkedFollowUp(_ terminal: TerminalPass, _ attempt: VerifiedAttempt,
                                reason: FrameSizingFailure, invalidOriginalID: CGWindowID,
                                actualFrames: [CGWindowID: CGRect],
                                progress: FrameSizingProgressReport) -> LayoutApplicationOutcome {
        withoutMinimaBypass {
            parkedFollowUpJudged(terminal, attempt, reason: reason, invalidOriginalID: invalidOriginalID,
                                 actualFrames: actualFrames, progress: progress)
        }
    }

    private func parkedFollowUpJudged(_ terminal: TerminalPass, _ attempt: VerifiedAttempt,
                                      reason: FrameSizingFailure, invalidOriginalID: CGWindowID,
                                      actualFrames: [CGWindowID: CGRect],
                                      progress: FrameSizingProgressReport) -> LayoutApplicationOutcome {
        var actual = actualFrames
        var onScreen = terminal.onScreen
        // the tree keeps its prior ratios: nothing here was verified
        func degraded() -> LayoutApplicationOutcome {
            .degraded(candidateReason: reason, restorationReason: .outsideUsableFrame(invalidOriginalID),
                      restorationAttempted: false, actualFrames: actual, progress: progress)
        }
        guard !attempt.fit.keepsPreShape, layoutGeneration == attempt.generation else { return degraded() }
        switch attempt.fit.policy {
        case .user:
            if let back = writePreAction(attempt, written: terminal.written) {
                actual = back.actualFrames
                onScreen.merge(back.actualFrames) { $1 }
                if case .accepted = back.verdict {
                    var restored = progress
                    restored.restoration = back.progress
                    hyprLog(.notice, .tiling, "layout fit parked follow-up: \(attempt.fit.scope)"
                            + " source=\(attempt.fit.source) — the tree from before the press is back; refused")
                    return .rejectedRestored(reason: reason, actualFrames: back.actualFrames, progress: restored)
                }
                guard layoutGeneration == attempt.generation else { return degraded() }
            }
        case .automatic:
            // as next unless this pass learned a floor: a timeout or a
            // refused position teaches nothing, and the next pass fixes it
            guard terminal.learnedConflict, !reason.isTimeout else { return degraded() }
            if let reask = reaskedFit(attempt, written: terminal.written, source: "parkedFollowUp"),
               let poller = laterPass(attempt.poller, "parked follow-up", budget: attempt.budget) {
                notePlaced(reask.layouts)
                let followUp = applyLayoutFinal(reask.layouts, usableFrame: attempt.rect,
                                                generation: attempt.generation, poller: poller)
                if case .accepted = followUp.verdict {
                    adoptFitTree(reask.tree.deepClone(), into: attempt.tree, rect: attempt.rect)
                    passFitDrops.formUnion(reask.drops)
                    hyprLog(.notice, .tiling, "layout fit parked follow-up accepted: \(attempt.fit.scope)")
                    return .accepted(actualFrames: followUp.actualFrames,
                                     progress: FrameSizingProgressReport(candidate: followUp.progress))
                }
                actual = followUp.actualFrames
                onScreen.merge(followUp.actualFrames) { $1 }
                guard layoutGeneration == attempt.generation else { return degraded() }
            }
        }
        guard attempt.fit.dropsIncumbents else { return degraded() }
        let written = Set(attempt.windows.map(\.windowID))
        let drop = LayoutFit.chooseDrops(fitRequest(for: attempt.tree, in: attempt.rect, policy: attempt.fit.policy,
                                                    newcomers: attempt.newcomerIDs,
                                                    maxDepth: attempt.fit.maxDepth),
                                         frames: onScreen.filter { written.contains($0.key) })
        guard !drop.isEmpty else { return degraded() }
        passFitDrops.formUnion(drop)
        hyprLog(.notice, .tiling, "layout fit: \(attempt.fit.scope) source=parkedFollowUp verdict=cannotFit"
                + " drop=\(drop) kept=\(attempt.windows.map(\.windowID).filter { !drop.contains($0) })"
                + " floors=\(fitFloorsText(attempt.tree)) — the originals are parked and these tiles overlap")
        return degraded()
    }

    /// A user pass's parked follow-up: the tree from before the press,
    /// written once within the pass budget. A member that was not in that
    /// tree (a swapped-in or inserted window) goes back to its original
    /// when a rollback would reach it, and otherwise stays put. nil when
    /// there is no such tree, no budget left, or the layout is one this
    /// attempt already wrote.
    private func writePreAction(_ attempt: VerifiedAttempt,
                                written: [[(HyprWindow, CGRect)]]) -> FrameReadbackPoller.Result? {
        guard let preAction = attempt.fit.preAction else {
            hyprLog(.notice, .tiling, "layout fit parked follow-up: \(attempt.fit.scope)"
                    + " — no tree from before the press to go back to")
            return nil
        }
        let members = Dictionary(attempt.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        var layouts = writable(preAction.layout(in: attempt.rect, gap: gapSize, padding: outerPadding))
            .compactMap { window, frame in members[window.windowID].map { ($0, frame) } }
        let placed = Set(layouts.map(\.0.windowID))
        let slack = FrameSizingConfiguration().aggregateSafetySlack
        let reach = attempt.restorationFrame.insetBy(dx: -slack, dy: -slack)
        for window in attempt.windows where !placed.contains(window.windowID) {
            guard let original = attempt.originalFrames[window.windowID], reach.contains(original) else { continue }
            layouts.append((window, original))
        }
        guard !layouts.isEmpty, !written.contains(where: { Self.sameFrames(layouts, $0) }),
              let poller = laterPass(attempt.poller, "parked follow-up", budget: attempt.budget) else { return nil }
        notePlaced(layouts)
        return applyLayoutFinal(layouts, usableFrame: attempt.rect, generation: attempt.generation, poller: poller)
    }

    /// A rollback that verified after what looks like an AX timeout: one
    /// more try on the longer budget, with its own rollback.
    private func retryAfterAXTimeout(_ reason: FrameSizingFailure, _ attempt: VerifiedAttempt,
                                     poller relaxedPoller: FrameReadbackPoller,
                                     restorationPoller relaxedRestorationPoller: FrameReadbackPoller,
                                     originals: [(HyprWindow, CGRect)]) -> LayoutApplicationOutcome {
        let generation = attempt.generation, firstLayouts = attempt.firstLayouts
        hyprLog(.notice, .tiling, "verified layout AX timeout recovery: reason=\(reason) ids="
                + "[" + attempt.windows.map { String($0.windowID) }.joined(separator: ", ") + "]")
        // a pass like any other: what it reads back about a floor is
        // kept, or the admission retry 250 ms later writes the same
        // refused frames again and learns them a second time
        // the rollback put the windows back on their originals, so a target
        // that hung off the screen from there still does: stage it as the
        // first pass did, or the retry sizes it in place and is clamped
        let standing = Dictionary(originals.map { ($0.0.windowID, $0.1) },
                                  uniquingKeysWith: { first, _ in first })
        let retry = timeoutRetry(firstLayouts, standing: standing, attempt: attempt, poller: relaxedPoller)
        if case .accepted = retry.verdict {
            // it wrote the first layouts, so it publishes their ratios
            adoptFirstRatios(attempt)
            hyprLog(.notice, .tiling, "verified layout AX timeout recovery accepted")
            return .accepted(actualFrames: retry.actualFrames,
                             progress: FrameSizingProgressReport(candidate: retry.progress))
        }

        var retryProgress = FrameSizingProgressReport(candidate: retry.progress)
        let retryReason = retry.verdict.failure ?? .attemptsExhausted
        hyprLog(.notice, .tiling,
                "verified layout AX timeout recovery refused: reason=\(retryReason)"
                + Self.offTargetTrace(firstLayouts, actual: retry.actualFrames))
        guard layoutGeneration == generation else {
            return .degraded(candidateReason: .superseded,
                             restorationReason: nil,
                             restorationAttempted: false,
                             actualFrames: retry.actualFrames,
                             progress: retryProgress)
        }
        let order = restorationWriteOrder(originals, sentTo: firstLayouts,
                                          written: retry.progress.possiblyWritten)
        let retryRestoration = restore(originals, poller: relaxedRestorationPoller, order: order,
                                       attempt: attempt)
        retryProgress.restoration = retryRestoration.progress
        retryProgress.restorationOverlaps = retryRestoration.overlaps
        if case .accepted = retryRestoration.verdict {
            return .rejectedRestored(reason: retryReason,
                                     actualFrames: retryRestoration.actualFrames,
                                     progress: retryProgress)
        }
        return .degraded(candidateReason: retryReason,
                         restorationReason: retryRestoration.verdict.failure,
                         restorationAttempted: true,
                         actualFrames: retryRestoration.actualFrames,
                         progress: retryProgress)
    }

    /// `layouts` again on the timeout recovery's budget, written from where
    /// the windows stood before the pass: a window crossing screens goes the
    /// way the first pass sent it.
    private func timeoutRetry(_ layouts: [(HyprWindow, CGRect)], standing: [CGWindowID: CGRect],
                              attempt: VerifiedAttempt,
                              poller: FrameReadbackPoller) -> FrameReadbackPoller.Result {
        let rect = attempt.rect, generation = attempt.generation
        let layouts = withoutFitDrops(layouts)
        let crossing = crossingWrites(standing, layouts: layouts, destination: rect)
        let inPlaceStaging = inPlaceStagingOrigins(standing, layouts: layouts, destination: rect)
            .merging(crossing.inPlaceStaging, uniquingKeysWith: { first, _ in first })
        return inPlaceStaging.isEmpty && crossing.positionFirst.isEmpty
            ? applyLayout(layouts, usableFrame: rect, generation: generation, poller: poller)
            : reconcile(poller.applyWorkspaceReveal(layouts,
                                                    positionFirstWindowIDs: crossing.positionFirst,
                                                    stagingOrigins: crossing.staging,
                                                    crossingSizes: crossing.crossingSizes,
                                                    inPlaceStagingOrigins: inPlaceStaging,
                                                    usableFrame: rect, gap: gapSize,
                                                    generation: generation),
                        generation: generation)
    }

    /// A timed-out candidate's one retry before any rollback, when the
    /// window that timed out is arriving from another screen: a cross-screen
    /// swap, Hypr+Ctrl+arrow, a move onto a visible workspace. It waits out
    /// the busy app and writes the same frames again on the recovery's
    /// budget, as a tiled drag does. nil when the pass does not qualify or
    /// the budget has no room left.
    ///
    /// Rolled back at once instead, the rollback went to the same busy app.
    /// Live (swap-retry.log): Orca timed out on a cross-screen position
    /// write at 101 ms, the rollback timed out at 250 ms, the layout was
    /// left degraded and the swap undone, and Orca answered 36 ms later. The
    /// rollback-first recovery never ran: it needs a verified rollback.
    private func retryBeforeRollback(_ reason: FrameSizingFailure, _ terminal: TerminalPass,
                                     _ attempt: VerifiedAttempt) -> FrameReadbackPoller.Result? {
        let failed = terminal.result
        guard failed.progress.phase == .candidate, failed.progress.timeoutShapedCannotComplete,
              reason.isDirectCannotComplete, layoutGeneration == attempt.generation else { return nil }
        let arriving = reason.namedWindowIDs.contains { id in
            attempt.originalFrames[id].map { !$0.isSubstantiallyVisible(on: attempt.rect, threshold: 0.5) }
                ?? false
        }
        guard arriving else { return nil }
        let pause = FrameSizingConfiguration.timeoutRetryPause
        guard attempt.budget.forLaterPass(at: readbackPoller.now + pause) != nil else {
            hyprLog(.notice, .tiling, "verified layout AX timeout retry skipped: no pass budget left")
            return nil
        }
        readbackPoller.pause(pause)
        let relaxedScalePoller = attempt.scaleChanges.isEmpty
            ? timeoutRecoveryPoller : timeoutRecoveryPoller.withScaleChangeBudget()
        guard layoutGeneration == attempt.generation,
              let poller = laterPass(relaxedScalePoller, "AX timeout retry", budget: attempt.budget) else {
            return nil
        }
        hyprLog(.notice, .tiling, "verified layout AX timeout retry: reason=\(reason.trace)"
                + " pause=\(Int((pause * 1000).rounded()))ms ids=["
                + terminal.layouts.map { String($0.0.windowID) }.joined(separator: ", ") + "]")
        var retry = timeoutRetry(terminal.layouts, standing: attempt.originalFrames,
                                 attempt: attempt, poller: poller)
        retry.progress.possiblyWritten.formUnion(failed.progress.possiblyWritten)
        return retry
    }

    /// A rollback, and when an app timed out on it, one more after a pause.
    /// A rollback runs right after the write the app timed out on, while
    /// the app may still be busy with it. Left failed, the windows stay on
    /// candidate frames under the old tree.
    private func restore(_ originals: [(HyprWindow, CGRect)], poller: FrameReadbackPoller,
                         order: CrossingWrites, attempt: VerifiedAttempt) -> FrameReadbackPoller.Result {
        let originals = withoutFitDrops(originals)
        let run = {
            poller.applyRestoration(originals, usableFrame: attempt.restorationFrame,
                                    gap: self.gapSize, generation: attempt.generation,
                                    positionFirstWindowIDs: order.positionFirst,
                                    stagingOrigins: order.staging,
                                    crossingSizes: order.crossingSizes,
                                    inPlaceStagingOrigins: order.inPlaceStaging)
        }
        let first = run()
        guard let failure = first.verdict.failure, failure.isDirectCannotComplete,
              first.progress.timeoutShapedCannotComplete,
              layoutGeneration == attempt.generation else { return first }
        let pause = FrameSizingConfiguration.timeoutRetryPause
        hyprLog(.notice, .tiling, "verified layout rollback AX timeout: reason=\(failure.trace)"
                + " — once more in \(Int((pause * 1000).rounded()))ms")
        poller.pause(pause)
        guard layoutGeneration == attempt.generation else { return first }
        var second = run()
        second.progress.possiblyWritten.formUnion(first.progress.possiblyWritten)
        hyprLog(.notice, .tiling, "verified layout rollback retry "
                + (second.verdict.failure.map { "refused: reason=\($0.trace)" } ?? "accepted"))
        return second
    }

    /// Rebuild a private batch after its first write taught stricter minima.
    /// The caller gates this to the automatic retry of an empty live key.
    private func topologyRecoveredTree(_ windows: [HyprWindow], in rect: CGRect,
                                       maxDepth: Int) -> BSPTree? {
        let recovered = BSPTree()
        let ordered = windows.enumerated().sorted { lhs, rhs in
            let left = minimumSize(for: lhs.element)
            let right = minimumSize(for: rhs.element)
            if left.width != right.width { return left.width > right.width }
            if left.height != right.height { return left.height > right.height }
            return lhs.offset < rhs.offset
        }.map(\.element)
        for window in ordered {
            guard smartInsertFitting(window, into: recovered, maxDepth: maxDepth, rect: rect) else {
                return nil
            }
        }
        return layoutCanAccommodateKnownMinimums(recovered, rect: rect) ? recovered : nil
    }

    /// The members whose known minimum does not fit the slot the tree
    /// gives them, with that minimum as the size to make room for.
    ///
    /// An observed bound and an app hint both count: the hint is what this
    /// app's other window just refused, and writing the slot anyway only
    /// repeats that refusal on a window the user is watching. A window
    /// that took a smaller size has its entry lowered to it, and an explicit
    /// request's bypass reads the hint as zero, so neither is held to a
    /// sibling's floor. A seeded guess still goes out as the plain layout.
    private func knownMinimumConflicts(in tree: BSPTree, rect: CGRect) -> [(window: HyprWindow, actual: CGSize)] {
        knownMinimumConflicts(in: tree.layout(in: rect, gap: gapSize, padding: outerPadding))
    }

    /// The same rule over layouts already computed: the adjusted pass
    /// checks its frames with it before writing them.
    private func knownMinimumConflicts(in layouts: [(HyprWindow, CGRect)]) -> [(window: HyprWindow, actual: CGSize)] {
        let slack = TilingConfig.minSizeConflictSlackPx
        return layouts.compactMap { window, frame in
            guard let provenance = minSizes.entry(for: window.windowID)?.provenance,
                  provenance != .seeded else { return nil }
            let minimum = minimumSize(for: window)
            guard minimum.width > frame.width + slack || minimum.height > frame.height + slack else { return nil }
            return (window, minimum)
        }
    }

    // MARK: - layout fit

    /// How the gate judges fit for one pass, and how its log names it.
    struct FitGate {
        var policy: LayoutFit.Policy = .automatic
        /// `toggleSplit` or `resize` for a user action; `tile`, `restore`,
        /// `scratchpad`, `maximizeEnd`, `removal` or `parkedFollowUp` for a
        /// background pass; `displayChange`, `collision`, `resume` or
        /// `hiddenRestore` at a publish point
        var source: String = "tile"
        /// `ws=<n> key=sid<id>`
        var scope: String = "ws=? key=?"
        /// the key's screen's limit, as smart insert uses it, for the
        /// judge's rebuild step
        var maxDepth: Int = TilingConfig.defaultMaxDepth
        /// the sole-window move and the maximize's own write: one window,
        /// nothing to judge, so they keep the old pre-shape. no re-ask
        var keepsPreShape = false
        /// whether a `cannotFit` may leave an incumbent out: a retile, a
        /// restore, a publish point, and the parked follow-up of a swap or
        /// a float→tile. a scratchpad, the maximize's end and a removal
        /// keep the old pre-shape instead, and the next retile of the key
        /// drops
        var dropsIncumbents = false
        /// the key's workspace, so the incumbents the gate drops leave its
        /// trees before the first write. nil outside a tracked pass
        var workspace: Int?
        /// set for a pass with learned floors set aside (`retesting`)
        var retest: Retest?
        /// the key's tree as it was before the press, for a user-policy
        /// pass. its parked follow-up writes this and reports a refusal.
        /// nil for the automatic policy, or when the caller had none
        var preAction: BSPTree?
        /// the admission retry of an empty key: after a refusal, one
        /// rebuild of the batch with what it learned, as next does
        var topologyRecoveryMaxDepth: Int?
    }

    private static func fitScope(_ key: TilingKey) -> String {
        "ws=\(key.workspace) key=sid\(key.screenID)"
    }

    /// One window's floor for `LayoutFit`: read through `minimumSize(for:)`,
    /// so a bypass reads zero, with the memory's provenance beside it. A
    /// floor with no entry is the window's own mirror, a guess.
    private func fitFloor(_ window: HyprWindow) -> LayoutFit.Floor {
        let size = minimumSize(for: window)
        guard size != .zero else { return .none }
        return LayoutFit.Floor(size: size, provenance: minSizes.entry(for: window.windowID)?.provenance)
    }

    /// The one way a call site asks `LayoutFit` about a tree. The focused
    /// window is the protected one.
    private func fitRequest(for tree: BSPTree, in rect: CGRect, policy: LayoutFit.Policy,
                            newcomers: Set<CGWindowID> = [],
                            maxDepth: Int = TilingConfig.defaultMaxDepth) -> LayoutFit.Request {
        LayoutFit.Request(tree: tree, rect: rect, gap: gapSize, padding: outerPadding, policy: policy,
                          floor: fitFloor, maxDepth: maxDepth, minSlotDimension: minSlotDimension,
                          protectedIDs: splitTargetSource().map { [$0] } ?? [],
                          newcomerIDs: newcomers)
    }

    /// `LayoutFit.judge` with its `layout fit:` line: `.notice` for a
    /// reshape, a drop or a refusal, `.debug` for a plain fit.
    /// `refusalsOnly` for a check before a key's pass: a refusal ends the
    /// press there, and a pass that goes ahead logs the line itself.
    ///
    /// A maximized member is judged at its tile slot, not the full frame:
    /// the tree has to hold it when the maximize ends.
    ///
    /// A `.cannotFit` names what the caller does with it when that is not
    /// the drop: a pass that may not drop an incumbent keeps the old
    /// pre-shape.
    private func judgeFit(_ tree: BSPTree, in rect: CGRect, fit: FitGate,
                          newcomers: Set<CGWindowID> = [],
                          refusalsOnly: Bool = false) -> LayoutFit.Verdict {
        let started = DispatchTime.now().uptimeNanoseconds
        let verdict = LayoutFit.judge(fitRequest(for: tree, in: rect, policy: fit.policy, newcomers: newcomers,
                                                 maxDepth: fit.maxDepth))
        let head = "layout fit: \(fit.scope) source=\(fit.source)"
        switch verdict {
        case let .fits(fitted):
            guard !refusalsOnly else { break }
            let took = (DispatchTime.now().uptimeNanoseconds - started) / 1000
            hyprLog(.debug, .tiling, head + " verdict=fits ratios=\(fitted === tree ? "kept" : "moved") took=\(took)µs")
        case let .reshaped(_, how):
            guard !refusalsOnly else { break }
            hyprLog(.notice, .tiling, head + " verdict=reshaped(\(how.rawValue)) floors=\(fitFloorsText(tree))")
        case let .cannotFit(drop, rest):
            let incumbents = !Set(drop).isSubset(of: newcomers)
            let note = drop.isEmpty ? " — the last window stays, overflowing"
                : incumbents && !fit.dropsIncumbents
                ? " — kept as before: only a retile, a reveal, a restore, a display change or a resume drops a window"
                : ""
            hyprLog(.notice, .tiling, head + " verdict=cannotFit drop=\(drop) kept=\(rest.allWindows.map(\.windowID))"
                    + " floors=\(fitFloorsText(tree))" + note)
        case let .refused(conflict):
            let slot = tree.layout(in: rect, gap: gapSize, padding: outerPadding)
                .first { $0.0.windowID == conflict }?.1.size ?? .zero
            let floor = tree.allWindows.first { $0.windowID == conflict }.map(fitFloor)?.size ?? .zero
            hyprLog(.notice, .tiling, head + " verdict=refused conflict=\(conflict)"
                    + " floor=\(Self.sizeText(floor)) slot=\(Self.sizeText(slot))")
        }
        return verdict
    }

    /// The evidence floors behind a verdict: `[<id>:<w>x<h>/<provenance>, …]`.
    private func fitFloorsText(_ tree: BSPTree) -> String {
        "[" + tree.allWindows.compactMap { window -> String? in
            let floor = fitFloor(window)
            guard floor.isEvidence, let provenance = floor.provenance else { return nil }
            return "\(window.windowID):\(Self.sizeText(floor.size))/\(provenance.rawValue)"
        }.joined(separator: ", ") + "]"
    }

    private enum FitAdoption {
        /// the tree as it stands
        case none
        /// same pins, new ratios: a ratio copy carries them
        case ratios
        /// new pins: the root goes over whole
        case root
    }

    private enum FitCandidate {
        /// `drops`: incumbents the tree leaves out
        case candidate(BSPTree, adopt: FitAdoption, drops: Set<CGWindowID> = [])
        case refused(CGWindowID)
        /// the old pre-shape: a one-window pass, and a verdict that would
        /// drop an incumbent from a pass that may not drop one
        case preShape
    }

    /// What a pass writes first: the tree as it stands when every window
    /// already stands on its plain layout, else `LayoutFit`'s tree, or a
    /// refusal before anything is written.
    ///
    /// The in-place check comes first. Accepting a layout the windows
    /// already stand on is one of the two ways a false floor comes down, so
    /// a remembered floor must not reshape it away.
    ///
    /// `judged` is `tree`, or for a background pass a copy without the
    /// automatic pins of a turned rect. An automatic verdict that drops
    /// writes the rest. Its newcomers go into `passFitDrops` at once, and
    /// the attempt takes its incumbents out of the key's trees before the
    /// first write (`commitGateDrops`). A pass that may not drop an
    /// incumbent keeps the pre-shape instead.
    private func fitCandidate(_ judged: BSPTree, original tree: BSPTree, in rect: CGRect,
                              originals: [CGWindowID: CGRect], fit: FitGate,
                              newcomers: Set<CGWindowID>) -> FitCandidate {
        if fit.keepsPreShape { return .preShape }
        // a copy means the pins changed, and the tree takes it whole
        let turned = judged !== tree
        let plain = writable(judged.layout(in: rect, gap: gapSize, padding: outerPadding))
        if LayoutFit.standsOn(plain, originals: originals, tolerance: 1) {
            return .candidate(judged, adopt: turned ? .root : .none)
        }
        switch judgeFit(judged, in: rect, fit: fit, newcomers: newcomers) {
        case let .refused(conflict):
            // only the user policy refuses
            return fit.policy == .user ? .refused(conflict) : .preShape
        case let .cannotFit(drop, rest):
            guard fit.policy == .automatic else {
                // the user policy never drops. if it ever did, refuse
                return .refused(drop.first ?? tree.allWindows.first?.windowID ?? 0)
            }
            let leaving = Set(drop).subtracting(newcomers)
            guard leaving.isEmpty || fit.dropsIncumbents else { return .preShape }
            // placement already judged the newcomers: refused like one smart
            // insert found no slot for
            passFitDrops.formUnion(Set(drop).intersection(newcomers))
            // a reopen's slot memory stays unless the incumbents changed shape
            if !Self.keepsShape(rest, of: judged, dropping: drop, in: rect, gap: gapSize, padding: outerPadding) {
                rest.root.forgetSavedBoundaries()
            }
            return .candidate(rest, adopt: .root, drops: leaving)
        case let .reshaped(fitted, _):
            // the boundaries its leaves remember belong to the old shape.
            // a user action keeps them, as P3 shipped
            if fit.policy == .automatic { fitted.root.forgetSavedBoundaries() }
            return .candidate(fitted, adopt: .root)
        case let .fits(fitted):
            if fitted === tree { return .candidate(tree, adopt: .none) }
            return .candidate(fitted, adopt: !turned && Self.samePins(fitted.root, tree.root) ? .ratios : .root)
        }
    }

    /// The tree next (67cf0c6) writes first for `tree`: a copy with every
    /// known floor that overflows its slot pre-shaped by
    /// `adjustForMinSizes`, aspect turns and saved ratios as they fall.
    /// nil when that tree truly can't fit: an evidence floor more than the
    /// slack over its slot. Then, and only then, the `LayoutFit` ladder
    /// decides. `adjusted` says whether the pre-shape moved a ratio.
    private func nextShape(_ tree: BSPTree, in rect: CGRect,
                           fit: FitGate) -> (tree: BSPTree, adjusted: Bool)? {
        let shaped = tree.deepClone()
        let known = knownMinimumConflicts(in: shaped, rect: rect)
        if !known.isEmpty {
            shaped.adjustForMinSizes(known, in: rect, gap: gapSize, padding: outerPadding)
        }
        guard LayoutFit.meetsEvidenceFloors(shaped, in: rect, gap: gapSize, padding: outerPadding,
                                            floor: fitFloor) else {
            hyprLog(.debug, .tiling, "layout fit: \(fit.scope) source=\(fit.source)"
                    + " — next's tree leaves an evidence floor short, the ladder decides")
            return nil
        }
        hyprLog(.debug, .tiling, "layout fit: \(fit.scope) source=\(fit.source) verdict=fits"
                + " next=\(known.isEmpty ? "plain" : "preShaped")")
        return (shaped, !known.isEmpty)
    }

    /// `tree`, or a copy without its automatic pins when `rect` has the
    /// other orientation from the rect it was last laid out in, as
    /// `tileWindows`' membership pass drops them. A copy, so a pass that
    /// is not accepted leaves the tree's pins alone.
    private func withoutTurnedPins(_ tree: BSPTree, in rect: CGRect) -> BSPTree {
        guard let last = tree.lastLayoutRect,
              (last.width >= last.height) != (rect.width >= rect.height) else { return tree }
        let copy = tree.deepClone()
        copy.dropAutomaticSplitOverrides(ifTurnedTo: rect)
        return copy
    }

    /// The judge at a publish point: `handleDisplayChange` and a hidden
    /// `rebuildTree` publish a tree without writing it. Next first: when the
    /// tree next's reveal would write (`nextShape`) holds every evidence
    /// floor, `tree` is published unchanged, as next does. So is a tree
    /// `LayoutFit` finds fitting: the reveal's gate settles its ratios.
    /// Automatic policy, so a user pin that blocks the fit gives way. A
    /// reshape goes into `tree` in place, root and rect, so the tree keeps
    /// its identity and the reveal keeps the pins chosen for `rect`, and
    /// the boundaries the leaves remember are forgotten.
    ///
    /// A `.cannotFit` puts the rest into `tree` the same way and returns
    /// the windows it left out. The caller routes them: an incumbent
    /// floats in place through the admission recovery, a newcomer is
    /// refused. A scratchpad never drops, so its tree is published as it is.
    @discardableResult
    private func judgeForPublish(_ tree: BSPTree, key: TilingKey, rect: CGRect,
                                 source: String, newcomers: Set<CGWindowID> = []) -> [CGWindowID] {
        guard !tree.allWindows.isEmpty else { return [] }
        let drops = !ScratchpadID.isScratchpad(key.workspace)
        let fit = FitGate(policy: .automatic, source: source, scope: Self.fitScope(key),
                          maxDepth: maxDepth(for: key), dropsIncumbents: drops)
        if nextShape(tree, in: rect, fit: fit) != nil { return [] }
        switch judgeFit(tree, in: rect, fit: fit, newcomers: newcomers) {
        case .fits:
            break
        case let .reshaped(fitted, _):
            fitted.root.forgetSavedBoundaries()
            adoptFitTree(fitted, into: tree, rect: rect)
        case let .cannotFit(drop, rest):
            guard drops else { break }
            if !Self.keepsShape(rest, of: tree, dropping: drop, in: rect, gap: gapSize, padding: outerPadding) {
                rest.root.forgetSavedBoundaries()
            }
            adoptFitTree(rest, into: tree, rect: rect)
            return drop
        case .refused:
            // the automatic policy never refuses
            break
        }
        return []
    }

    /// The re-ask of a pass whose originals are parked: `LayoutFit` on the
    /// same tree with the floors the refusal just recorded. Only the parked
    /// dead end asks: a rollback cannot put those windows back. nil for the
    /// user policy and the pre-shape, for a verdict that leaves a window
    /// out of a pass that may not drop one, and for one whose layout is
    /// what was just written: nothing new was learned.
    ///
    /// A verdict that leaves only newcomers out gets no pass from the
    /// re-ask after the refusal (`reask`). The rollback still puts the
    /// newcomers back and strands them, and the parked follow-up writes the
    /// rest. A verdict that leaves an incumbent out writes the rest when
    /// the pass may drop one. The windows it leaves out come back in
    /// `drops` and float in place once the rest is kept.
    private func reaskedFit(_ attempt: VerifiedAttempt, written: [[(HyprWindow, CGRect)]],
                            source: String)
        -> (tree: BSPTree, layouts: [(HyprWindow, CGRect)], drops: Set<CGWindowID>)? {
        // the attempt's policy, never one of its own: a user pass gets no
        // re-ask, its refusal stands
        guard attempt.fit.policy == .automatic, !attempt.fit.keepsPreShape else { return nil }
        // a retest's bypass hides the very floors its refusal just taught,
        // and the judge would only repeat the refused candidate. the parked
        // follow-up asks with the bypass lifted
        guard minimaBypass?.values.contains(Self.revalidationBypassBefore) != true else { return nil }
        var fit = attempt.fit
        fit.source = source
        let shaped: BSPTree
        var drops: Set<CGWindowID> = []
        switch judgeFit(attempt.judged, in: attempt.rect, fit: fit, newcomers: attempt.newcomerIDs) {
        case let .fits(fitted):
            shaped = fitted
        case let .reshaped(fitted, _):
            fitted.root.forgetSavedBoundaries()
            shaped = fitted
        case let .cannotFit(drop, rest):
            let newcomersOnly = Set(drop).isSubset(of: attempt.newcomerIDs)
            guard attempt.fit.dropsIncumbents, !(newcomersOnly && source == "reask") else { return nil }
            if !Self.keepsShape(rest, of: attempt.judged, dropping: drop, in: attempt.rect,
                                gap: gapSize, padding: outerPadding) {
                rest.root.forgetSavedBoundaries()
            }
            shaped = rest
            drops = Set(drop)
        case .refused:
            return nil
        }
        let layouts = writable(shaped.layout(in: attempt.rect, gap: gapSize, padding: outerPadding))
        // never a layout this attempt already wrote, first or adjusted
        guard !written.contains(where: { Self.sameFrames(layouts, $0) }) else {
            hyprLog(.debug, .tiling, "layout fit re-ask: \(attempt.fit.scope) — a layout already written, nothing new to write")
            return nil
        }
        // a tree that is the judged one itself goes over as a copy, so the
        // adjusted pass's candidate never aliases it
        return (shaped === attempt.judged ? shaped.deepClone() : shaped, layouts, drops)
    }

    /// The same windows on the same frames, within half a point.
    private static func sameFrames(_ a: [(HyprWindow, CGRect)], _ b: [(HyprWindow, CGRect)]) -> Bool {
        guard a.count == b.count else { return false }
        let frames = Dictionary(b.map { ($0.0.windowID, $0.1) }, uniquingKeysWith: { first, _ in first })
        return a.allSatisfy { window, frame in
            guard let other = frames[window.windowID] else { return false }
            return abs(other.minX - frame.minX) <= 0.5 && abs(other.minY - frame.minY) <= 0.5
                && abs(other.width - frame.width) <= 0.5 && abs(other.height - frame.height) <= 0.5
        }
    }

    /// Whether `rest` is `tree` without `dropped`, as a close removes them,
    /// with the same leaves and the same axes laid out in `rect`. Ratios
    /// may differ.
    private static func keepsShape(_ rest: BSPTree, of tree: BSPTree, dropping dropped: [CGWindowID],
                                   in rect: CGRect, gap: CGFloat, padding: CGFloat) -> Bool {
        let before = tree.deepClone()
        for window in before.allWindows where dropped.contains(window.windowID) { before.remove(window) }
        _ = before.root.pruneEmptyNodes()
        func same(_ a: BSPNode, _ b: BSPNode) -> Bool {
            if a.window != nil || b.window != nil { return a.window === b.window && a.isLeaf && b.isLeaf }
            guard let al = a.left, let ar = a.right, let bl = b.left, let br = b.right,
                  let aRect = before.rectForNode(a, in: rect, gap: gap, padding: padding),
                  let bRect = rest.rectForNode(b, in: rect, gap: gap, padding: padding),
                  a.direction(for: aRect) == b.direction(for: bRect),
                  (a.splitOverride != nil && !a.splitOverrideIsAutomatic)
                    == (b.splitOverride != nil && !b.splitOverrideIsAutomatic) else { return false }
            return same(al, bl) && same(ar, br)
        }
        return same(before.root, rest.root)
    }

    /// Whether two trees have the same shape and the same pins.
    private static func samePins(_ a: BSPNode, _ b: BSPNode) -> Bool {
        guard a.splitOverride == b.splitOverride,
              a.splitOverrideIsAutomatic == b.splitOverrideIsAutomatic,
              a.window === b.window else { return false }
        switch (a.left, a.right, b.left, b.right) {
        case (nil, nil, nil, nil): return true
        case let (al?, ar?, bl?, br?): return samePins(al, bl) && samePins(ar, br)
        default: return false
        }
    }

    /// Carry the ratios the first layouts were written from back to the
    /// tree. Every path that accepts or keeps those layouts calls this.
    private func adoptFirstRatios(_ attempt: VerifiedAttempt) {
        if let fitTree = attempt.fitTree {
            adoptFitTree(fitTree.deepClone(), into: attempt.tree, rect: attempt.rect)
            return
        }
        guard let ratios = attempt.firstRatios else { return }
        copyVerifiedRatios(from: ratios.root, to: attempt.tree.root)
    }

    /// Take a `LayoutFit` tree's root, pins and all. Its pins were chosen
    /// for `rect`, so the tree is marked as laid out there: a later pass in
    /// the same orientation keeps them, and a turned rect still drops them.
    private func adoptFitTree(_ fitTree: BSPTree, into tree: BSPTree, rect: CGRect) {
        tree.root = fitTree.root
        tree.lastLayoutRect = rect
    }

    /// The incumbents the gate left out, taken out of the key's trees
    /// before the first write. The gate decided without writing anything,
    /// so the drop stands on every exit of the attempt: accepted, refused,
    /// degraded, parked, timed out or superseded. The caller hands them to
    /// the admission recovery, which floats them at its turn: floating
    /// needs the workspace shown and the window readable, which this pass
    /// cannot promise.
    private func commitGateDrops(_ drops: Set<CGWindowID>, fit: FitGate) {
        passFitDrops.formUnion(drops)
        if let workspace = fit.workspace { dropForFit(drops, workspace: workspace) }
    }

    private func copyVerifiedRatios(from source: BSPNode, to destination: BSPNode) {
        destination.splitRatio = source.splitRatio
        if let sourceLeft = source.left, let destinationLeft = destination.left {
            copyVerifiedRatios(from: sourceLeft, to: destinationLeft)
        }
        if let sourceRight = source.right, let destinationRight = destination.right {
            copyVerifiedRatios(from: sourceRight, to: destinationRight)
        }
    }

    // delegate to FrameReadbackPoller and reconcile its result against our
    // min-size memory. the result carries the conflicts the engine passes into
    // BSPTree.adjustForMinSizes.
    private func applyLayout(_ layouts: [(HyprWindow, CGRect)], usableFrame: CGRect,
                             generation: UInt64,
                             poller: FrameReadbackPoller,
                             originalFrames: [CGWindowID: CGRect]? = nil) -> FrameReadbackPoller.Result {
        reconcile(poller.applyLayout(withoutFitDrops(layouts), usableFrame: usableFrame,
                                     gap: gapSize, generation: generation,
                                     originalFrames: originalFrames),
                  generation: generation)
    }

    private func applyLayoutFinal(_ layouts: [(HyprWindow, CGRect)], usableFrame: CGRect,
                                  generation: UInt64,
                                  poller: FrameReadbackPoller) -> FrameReadbackPoller.Result {
        reconcile(poller.applyFinal(withoutFitDrops(layouts), usableFrame: usableFrame,
                                    gap: gapSize, generation: generation),
                  generation: generation)
    }

    /// Windows whose captured original stands on a screen with a different
    /// backing scale factor than the screen `rect` belongs to, with both
    /// factors. A parked original counts for the screen it is parked on.
    private func scaleChanges(_ originals: [CGWindowID: CGRect],
                              destination rect: CGRect) -> [CGWindowID: (from: CGFloat, to: CGFloat)] {
        guard displayManager.screens.count > 1,
              let destination = displayManager.screen(containingMostOf: rect) else { return [:] }
        let to = destination.backingScaleFactor
        var changes: [CGWindowID: (from: CGFloat, to: CGFloat)] = [:]
        for (windowID, frame) in originals {
            guard let source = displayManager.screen(containingMostOf: frame) else { continue }
            let from = source.backingScaleFactor
            if from != to { changes[windowID] = (from, to) }
        }
        return changes
    }

    private static func scale(_ factor: CGFloat) -> String {
        String(format: "%gx", Double(factor))
    }

    /// The windows crossing onto `rect` that move before they are sized. A
    /// window is crossing when its captured original is less than half on
    /// `rect`, and each one logs its order once per attempt.
    ///
    /// Resize-move-resize is the default: a target that fits the usable
    /// frame of the screen the window stands on is sized there, then moved
    /// whole. Moving first carries the old size across. A 3424-wide
    /// ultrawide window moved first onto the 1512-wide panel also lay over
    /// the portrait next to it. Its position never read back steady, and
    /// the settle used the whole deadline before any size went out.
    ///
    /// A window moves first only when a size written where it stands would
    /// be clamped by that screen: it is parked, hidden or on no screen, or
    /// its target is bigger than the screen. That is the reveal onto the
    /// portrait that settled 1528 tall against an 1874 target.
    ///
    /// A window already on `rect` is never position-first. One whose target
    /// hangs off the screen from where it stands gets a staging origin
    /// instead: see `inPlaceStagingOrigins`.
    private func positionFirstWindowIDs(_ originals: [CGWindowID: CGRect],
                                        layouts: [(HyprWindow, CGRect)],
                                        destination rect: CGRect,
                                        phase: FrameSizingPhase = .candidate) -> Set<CGWindowID> {
        var ids = Set<CGWindowID>()
        for (window, target) in layouts {
            guard let original = originals[window.windowID],
                  !original.isSubstantiallyVisible(on: rect, threshold: 0.5) else { continue }
            let order = crossScreenWriteOrder(from: original, targetSize: target.size)
            hyprLog(.notice, .tiling, "write order: wid=\(window.windowID) \(order) "
                    + (phase == .candidate ? "" : "phase=\(phase.rawValue) ")
                    + String(format: "target=%gx%g", Double(target.width), Double(target.height)))
            if case .sizeFirst = order { continue }
            ids.insert(window.windowID)
        }
        return ids
    }

    /// The rollback's write order for windows the refused pass sent to
    /// another screen: each goes back the way a crossing candidate comes,
    /// position-first and staged when its original size would be clamped by
    /// the screen it was sent to (see `positionFirstWindowIDs`). Sized first
    /// there, the portrait's 1874 tall window was cut to the ultrawide's
    /// height, moved home, and its second size was still held to the
    /// ultrawide's bottom edge: 1528 tall, and the rollback failed too.
    ///
    /// Where a window stands is where the pass sent it, not a read. On macOS
    /// 27 a read right after a write can still show the old frame. A window
    /// the pass never wrote still stands on its original.
    private func restorationWriteOrder(_ originals: [(HyprWindow, CGRect)],
                                       sentTo layouts: [(HyprWindow, CGRect)],
                                       written: Set<CGWindowID>) -> CrossingWrites {
        let sent = Dictionary(layouts.map { ($0.0.windowID, $0.1) }, uniquingKeysWith: { first, _ in first })
        var writes = CrossingWrites()
        for (window, original) in originals {
            // only a window the pass sent to another screen than its own
            guard written.contains(window.windowID), let standing = sent[window.windowID],
                  let home = displayManager.screen(containingMostOf: original),
                  let away = displayManager.screen(containingMostOf: standing), away != home else { continue }
            writes.merge(crossingWrites([window.windowID: standing], layouts: [(window, original)],
                                        destination: displayManager.cgRect(for: home), phase: .restoration))
        }
        return writes
    }

    /// How the windows crossing onto `rect` take their frames, decided from
    /// where each stands: which move first (`positionFirstWindowIDs`), the
    /// size each shrinks to before it moves (`crossingSizes`), where each is
    /// staged on the way (`stagingOrigins`, from the size it carries), and
    /// where a size-first one stands on its own screen while it is sized
    /// (`crossingInPlaceStagingOrigins`). The candidate, its rollback, the
    /// timeout retry and a drag across monitors all take it from here.
    func crossingWrites(_ originals: [CGWindowID: CGRect], layouts: [(HyprWindow, CGRect)],
                        destination rect: CGRect,
                        phase: FrameSizingPhase = .candidate) -> CrossingWrites {
        let ids = positionFirstWindowIDs(originals, layouts: layouts, destination: rect, phase: phase)
        let sizes = crossingSizes(originals, layouts: layouts, positionFirst: ids)
        return CrossingWrites(
            positionFirst: ids,
            staging: Self.stagingOrigins(originals: Self.carried(originals, sizes),
                                         targets: layouts.filter { ids.contains($0.0.windowID) }
                                             .map { ($0.0.windowID, $0.1) },
                                         destination: rect),
            crossingSizes: sizes,
            inPlaceStaging: crossingInPlaceStagingOrigins(originals, layouts: layouts, positionFirst: ids,
                                                          destination: rect))
    }

    /// The size each position-first window shrinks to where it stands,
    /// before it moves: its old length on every axis where that is no
    /// longer than its target's, its target's on the rest. Only a window
    /// that stands on a screen and is longer than its target somewhere gets
    /// one. A parked window keeps its old size until it moves: Ghostty
    /// ignored a size written while it hung off every screen (issue #43).
    ///
    /// Shrunk first, every size write fits the screen the window stands on
    /// when it goes out. The move puts the window wholly inside its target,
    /// on its new screen, and the settle comes before the size that grows
    /// it there. macOS 27 judges a size by the screen holding most of the
    /// window. A 3424-wide ultrawide window, staged at the portrait's left
    /// edge with its old width, still stood mostly on the ultrawide. It was
    /// sized there to 1096x1429 against a 1064x1874 target, crossed only on
    /// its second move, and its last size went out at once, still judged by
    /// the ultrawide. Every swap onto the portrait was refused, and so was
    /// the rollback that sent the other window back.
    ///
    /// Decided from where each window stands, never a read made after a
    /// write: on macOS 27 that read can still show the old frame.
    private func crossingSizes(_ originals: [CGWindowID: CGRect],
                               layouts: [(HyprWindow, CGRect)],
                               positionFirst: Set<CGWindowID>) -> [CGWindowID: CGSize] {
        var sizes: [CGWindowID: CGSize] = [:]
        for (window, target) in layouts {
            guard positionFirst.contains(window.windowID), let original = originals[window.windowID],
                  case .positionFirst = crossScreenWriteOrder(from: original, targetSize: target.size),
                  let size = CrossScreenWriteOrder.crossingSize(from: original.size, to: target.size)
            else { continue }
            hyprLog(.debug, .tiling, "write order: wid=\(window.windowID) shrinks first "
                    + String(format: "%gx%g -> %gx%g", Double(original.width), Double(original.height),
                             Double(size.width), Double(size.height)))
            sizes[window.windowID] = size
        }
        return sizes
    }

    /// Each window's original with the size it carries across the edge.
    static func carried(_ originals: [CGWindowID: CGRect],
                        _ sizes: [CGWindowID: CGSize]) -> [CGWindowID: CGRect] {
        originals.reduce(into: [:]) { result, entry in
            result[entry.key] = sizes[entry.key].map { CGRect(origin: entry.value.origin, size: $0) }
                ?? entry.value
        }
    }

    /// Where each size-first window crossing onto `destination` stands on
    /// its own screen while it is sized, when its target fits that screen
    /// but would hang off its right or bottom edge from where it stands
    /// (see `CrossScreenWriteOrder.decideInPlace`). Sized from there, its
    /// whole target lands before the move. Sized where it stood, it was
    /// clamped at the edge, and its last size went out right after the move,
    /// still judged by the screen it left.
    private func crossingInPlaceStagingOrigins(_ originals: [CGWindowID: CGRect],
                                               layouts: [(HyprWindow, CGRect)],
                                               positionFirst: Set<CGWindowID>,
                                               destination rect: CGRect) -> [CGWindowID: CGPoint] {
        var origins: [CGWindowID: CGPoint] = [:]
        for (window, target) in layouts {
            guard !positionFirst.contains(window.windowID), let original = originals[window.windowID],
                  !original.isSubstantiallyVisible(on: rect, threshold: 0.5),
                  let source = writeOrderSource(for: original),
                  case .sizeFirst = crossScreenWriteOrder(from: original, targetSize: target.size),
                  let order = inPlaceWriteOrder(from: original, targetSize: target.size) else { continue }
            let staged = CrossScreenWriteOrder.sourceStagingOrigin(from: original, targetSize: target.size,
                                                                   source: source.usableFrame)
            guard staged != original.origin else { continue }
            hyprLog(.debug, .tiling, "write order: wid=\(window.windowID) \(order) crossing "
                    + String(format: "target=%gx%g via=(%g,%g)", Double(target.width),
                             Double(target.height), Double(staged.x), Double(staged.y)))
            origins[window.windowID] = staged
        }
        return origins
    }

    /// Where each window that stays on `rect` stands while its size is
    /// written, when its target would hang off the screen from the window's
    /// current origin (see `CrossScreenWriteOrder.decideInPlace`): its
    /// target origin, pulled in just far enough that its old size stands
    /// inside `rect`.
    ///
    /// This is not position-first. The window waits for no settle, and what
    /// it reads back still teaches the size memory: it never left its
    /// screen, so nothing but the app decided its size. Marking these
    /// windows position-first stopped fixed-size hints being recorded.
    private func inPlaceStagingOrigins(_ originals: [CGWindowID: CGRect],
                                       layouts: [(HyprWindow, CGRect)],
                                       destination rect: CGRect) -> [CGWindowID: CGPoint] {
        var origins: [CGWindowID: CGPoint] = [:]
        for (window, target) in layouts {
            guard let original = originals[window.windowID],
                  original.isSubstantiallyVisible(on: rect, threshold: 0.5),
                  original.width <= rect.width, original.height <= rect.height,
                  let order = inPlaceWriteOrder(from: original, targetSize: target.size) else { continue }
            let staged = Self.stagingOrigins(originals: originals,
                                             targets: [(window.windowID, target)],
                                             destination: rect)[window.windowID] ?? target.origin
            hyprLog(.debug, .tiling, "write order: wid=\(window.windowID) \(order) "
                    + String(format: "target=%gx%g via=(%g,%g)", Double(target.width),
                             Double(target.height), Double(staged.x), Double(staged.y)))
            origins[window.windowID] = staged
        }
        return origins
    }

    /// Position-first windows whose target fits the screen they stand on, even
    /// a parked sliver. That screen can't clamp the size, so one read on target
    /// is enough. A target it can't hold still waits: a portrait window sized
    /// too early was clamped to 1528 of its 1874 by the landscape corner screen.
    static func firstReadWindowIDs(originals: [CGWindowID: CGRect],
                                   targets: [(CGWindowID, CGRect)],
                                   screens: [CGRect]) -> Set<CGWindowID> {
        var ids = Set<CGWindowID>()
        for (windowID, target) in targets {
            guard let original = originals[windowID],
                  let holder = screens.first(where: { $0.contains(original.origin) }),
                  target.width <= holder.width, target.height <= holder.height else { continue }
            ids.insert(windowID)
        }
        return ids
    }

    /// Where each position-first window moves before it is sized: its
    /// target origin pulled in just far enough that its old size stands
    /// inside `destination`. On an axis the old size is longer than
    /// `destination`, the window stands at that axis's near edge. Only
    /// windows that would hang off it get one. A staged window is moved to
    /// its target again after the size, so whatever the move did to its
    /// origin is put right.
    /// A Ghostty window parked at the hide corner and moved to a bottom slot
    /// with its old 1708x950 hung below every screen and ignored both size
    /// writes, while the two parked beside it, whose old sizes stood on the
    /// screen, took theirs (issue #43).
    /// A Messages window 1874 tall on the portrait, swapped onto the 1440
    /// tall ultrawide at y=38, was pushed up to the menu bar at y=30 by the
    /// move, because macOS keeps a window on its screen. The size then made
    /// it 1296 tall, nothing moved it back down, and the swap was refused
    /// 8 pt off three times running.
    static func stagingOrigins(originals: [CGWindowID: CGRect],
                               targets: [(CGWindowID, CGRect)],
                               destination: CGRect) -> [CGWindowID: CGPoint] {
        // the near edge when the length can't stand inside the span
        func pulledIn(_ origin: CGFloat, length: CGFloat, min lower: CGFloat, max upper: CGFloat) -> CGFloat {
            max(lower, min(origin, upper - length))
        }
        var origins: [CGWindowID: CGPoint] = [:]
        for (windowID, target) in targets {
            guard let original = originals[windowID] else { continue }
            let staged = CGPoint(
                x: pulledIn(target.minX, length: original.width,
                            min: destination.minX, max: destination.maxX),
                y: pulledIn(target.minY, length: original.height,
                            min: destination.minY, max: destination.maxY))
            if staged != target.origin { origins[windowID] = staged }
        }
        return origins
    }

    private func crossScreenWriteOrder(from original: CGRect,
                                       targetSize: CGSize) -> CrossScreenWriteOrder {
        .decide(from: original, targetSize: targetSize, source: writeOrderSource(for: original),
                sizeSlack: FrameSizingConfiguration().sizeTolerance)
    }

    private func inPlaceWriteOrder(from original: CGRect,
                                   targetSize: CGSize) -> CrossScreenWriteOrder? {
        .decideInPlace(from: original, targetSize: targetSize, source: writeOrderSource(for: original),
                       sizeSlack: FrameSizingConfiguration().sizeTolerance)
    }

    private func writeOrderSource(for original: CGRect) -> CrossScreenWriteOrder.Source? {
        displayManager.screen(containingMostOf: original).map { screen in
            CrossScreenWriteOrder.Source(name: screen.localizedName,
                                         fullFrame: displayManager.cgFullRect(for: screen),
                                         usableFrame: displayManager.cgRect(for: screen))
        }
    }

    // both passes teach the same memory. the adjusted pass is where a
    // window that was given a bigger tile finally accepts a smaller frame
    // than the one it refused, and that accepted readback is the only
    // honest thing to lower the bound to.
    private func reconcile(_ result: FrameReadbackPoller.Result,
                           generation: UInt64) -> FrameReadbackPoller.Result {
        for obs in result.observations {
            // stamp only what was actually written, so a retry's bypass
            // cannot skip an older bound that this pass left alone
            if minSizes.recordObserved(obs.window, target: obs.target, actual: obs.actual,
                                       widthConflict: obs.widthConflict,
                                       heightConflict: obs.heightConflict,
                                       phase: result.progress.phase,
                                       sharedWithApp: !obs.positionFirst) {
                observedMinimumGeneration[obs.window.windowID] = generation
                logDeclaredVersusEnforced(obs)
                logFloorFromUnchangedSize(obs, phase: result.progress.phase)
            }
        }
        for fixed in result.fixedSizes {
            minSizes.recordFixedSize(fixed.window, axis: fixed.axis, length: fixed.length,
                                     target: fixed.target, proven: fixed.proven)
        }
        for (window, size) in result.accepted {
            logDeclaredFloorNotEnforced(window, actual: size)
            logStaleFloor(window, accepted: size)
            // a window whose app hint this pass set aside has now been
            // measured on its own, so its entry stops being somebody else's
            if minimaBypass?[window.windowID] != nil {
                minSizes.adoptOwnEvidence(window, accepted: size)
            }
            minSizes.lowerIfAccepted(window, actual: size)
        }
        return result
    }

    /// A retest set this window's learned floor aside and the window took
    /// a size more than the fit slack under it. `lowerIfAccepted` brings the
    /// floor down to that size right after, so the next press fits without
    /// a retest.
    private func logStaleFloor(_ window: HyprWindow, accepted: CGSize) {
        guard minimaBypass?[window.windowID] == Self.revalidationBypassBefore,
              let entry = minSizes.entry(for: window.windowID),
              entry.provenance == .observed || entry.provenance == .appHint else { return }
        let slack = LayoutFit.slack
        guard accepted.width < entry.size.width - slack || accepted.height < entry.size.height - slack else { return }
        hyprLog(.notice, .tiling, "learned floor was stale: wid=\(window.windowID)"
                + " floor=\(Self.sizeText(entry.size))/\(entry.provenance.rawValue) took=\(Self.sizeText(accepted))"
                + " — lowered to what it took")
    }

    // measurement only: this read feeds nothing. the one use of a declared
    // floor is capping a borrowed hint, see MinSizeMemory.declaredMinimum
    private func logDeclaredVersusEnforced(_ obs: FrameReadbackPoller.Observation) {
        let declared = DeclaredSizeLimits.read(obs.window.windowID)
        let verdict = DeclaredSizeLimits.verdict(declared: declared, enforced: obs.actual,
                                                 widthRefused: obs.widthConflict,
                                                 heightRefused: obs.heightConflict)
        hyprLog(.notice, .tiling, "declared vs enforced: wid=\(obs.window.windowID)"
                + " bundle=\(obs.window.bundleID ?? "none")"
                + " declared=\(declared.map { DeclaredSizeLimits.text($0.min) } ?? "none")"
                + " enforced=\(Self.sizeText(obs.actual)) verdict=\(verdict.rawValue)")
    }

    // measurement only: a floor whose readback is the size the window had
    // before the write. the app may have refused, never taken the size, or
    // be at its real floor. floor= is what was stored. server= is the window
    // list's size, read after the poll, so a late size looks like a stale read
    private func logFloorFromUnchangedSize(_ obs: FrameReadbackPoller.Observation,
                                           phase: FrameSizingPhase) {
        guard let before = obs.preWriteSize else { return }
        let kept = FrameReadbackPoller.keptPreWriteAxes(before: before, actual: obs.actual,
                                                        widthConflict: obs.widthConflict,
                                                        heightConflict: obs.heightConflict)
        guard kept.width || kept.height else { return }
        let server = WindowStacking.bounds(of: obs.window.windowID)
        hyprLog(.notice, .tiling, "floor from an unchanged size: wid=\(obs.window.windowID)"
                + " bundle=\(obs.window.bundleID ?? "none") phase=\(phase.rawValue)"
                + " positionFirst=\(obs.positionFirst)"
                + " axis=\(FrameReadbackPoller.axis(width: kept.width, height: kept.height))"
                + " target=\(Self.sizeText(obs.target)) read=\(Self.sizeText(obs.actual))"
                + " before=\(Self.sizeText(before))"
                + " floor=\(minSizes.entry(for: obs.window.windowID).map { Self.sizeText($0.size) } ?? "none")"
                + " server=\(server.map { Self.sizeText($0.size) } ?? "none")"
                + " — the readback is the size it had before the write")
    }

    // a declared floor the app took less than is the one that would refuse
    // slots it fits. once per window per declared value
    private func logDeclaredFloorNotEnforced(_ window: HyprWindow, actual: CGSize) {
        guard let declared = DeclaredSizeLimits.read(window.windowID),
              declared.min.width > actual.width + 1 || declared.min.height > actual.height + 1,
              declaredFloorReported[window.windowID] != declared.min else { return }
        declaredFloorReported[window.windowID] = declared.min
        hyprLog(.notice, .tiling, "declared floor not enforced: wid=\(window.windowID)"
                + " bundle=\(window.bundleID ?? "none")"
                + " declared=\(DeclaredSizeLimits.text(declared.min)) actual=\(Self.sizeText(actual))")
    }

    // measurement only: how long a new window takes to declare its limits.
    // an empty assign-time read is tried again until one arrives or the
    // schedule runs out. nothing reads the result but the log
    func watchDeclaredLimits(_ window: HyprWindow, readAtAssign: DeclaredSizeLimits?) {
        let assignedAt = ProcessInfo.processInfo.systemUptime
        declaredLimitsAssignedAt[window.windowID] = assignedAt
        guard DeclaredSizeLimits.isEmpty(readAtAssign) else { return }
        rereadDeclaredLimits(window.windowID, bundle: window.bundleID ?? "none",
                             assignedAt: assignedAt, step: 0)
    }

    private func rereadDeclaredLimits(_ windowID: CGWindowID, bundle: String,
                                      assignedAt: TimeInterval, step: Int) {
        let delays = Self.declaredLimitsRereadMilliseconds
        let after = delays[step]
        let wait = after - (step == 0 ? 0 : delays[step - 1])
        scheduleDeclaredLimitsRead(Double(wait) / 1000) { [weak self] in
            // forgotten, or assigned again since
            guard let self, self.declaredLimitsAssignedAt[windowID] == assignedAt else { return }
            let read = DeclaredSizeLimits.read(windowID)
            if let read, !DeclaredSizeLimits.isEmpty(read) {
                hyprLog(.notice, .tiling, "declared limits arrived: wid=\(windowID) bundle=\(bundle)"
                        + " after=\(after)ms \(read.logText)")
            } else if step + 1 == delays.count {
                hyprLog(.notice, .tiling, "declared limits never arrived: wid=\(windowID) bundle=\(bundle)"
                        + " after=\(after)ms last=\(read?.logText ?? "none")")
            } else {
                self.rereadDeclaredLimits(windowID, bundle: bundle, assignedAt: assignedAt, step: step + 1)
            }
        }
    }

    // measurement only, once per window: what it declares when a pass first
    // tries to fit it, before any frame is written
    private func logDeclaredLimitsAtFirstPass(_ window: HyprWindow) {
        guard declaredFirstPassLogged.insert(window.windowID).inserted else { return }
        let age = declaredLimitsAssignedAt[window.windowID].map {
            String(Int(((ProcessInfo.processInfo.systemUptime - $0) * 1000).rounded()))
        } ?? "unknown"
        hyprLog(.notice, .tiling, "declared limits at first pass: wid=\(window.windowID)"
                + " bundle=\(window.bundleID ?? "none") age=\(age)ms"
                + " \(DeclaredSizeLimits.read(window.windowID)?.logText ?? "none")")
    }

    private func overflowingWindows(in layouts: [(HyprWindow, CGRect)]) -> [HyprWindow] {
        layouts.compactMap { window, frame in
            let minSize = minimumSize(for: window)
            if minSize.width > frame.width + TilingConfig.frameToleranceXPx || minSize.height > frame.height + TilingConfig.frameToleranceXPx {
                return window
            }
            return nil
        }
    }

    private func layoutCanAccommodateKnownMinimums(_ tree: BSPTree, rect: CGRect) -> Bool {
        let initial = tree.layout(in: rect, gap: gapSize, padding: outerPadding)
        let conflicts = initial.compactMap { window, frame -> (window: HyprWindow, actual: CGSize)? in
            let minSize = minimumSize(for: window)
            if minSize.width > frame.width + TilingConfig.frameToleranceXPx || minSize.height > frame.height + TilingConfig.frameToleranceXPx {
                return (window: window, actual: minSize)
            }
            return nil
        }

        guard !conflicts.isEmpty else { return true }

        tree.adjustForMinSizes(conflicts, in: rect, gap: gapSize, padding: outerPadding)
        let adjusted = tree.layout(in: rect, gap: gapSize, padding: outerPadding)
        return overflowingWindows(in: adjusted).isEmpty
    }

    @discardableResult
    private func smartInsertFitting(_ window: HyprWindow, into tree: BSPTree,
                                    maxDepth: Int, rect: CGRect,
                                    skippingTenants: Set<CGWindowID> = [],
                                    splitting target: CGWindowID? = nil) -> Bool {
        logDeclaredLimitsAtFirstPass(window)
        return layoutEngine.smartInsertFitting(window, into: tree, maxDepth: maxDepth,
                                        rect: rect, skippingTenants: skippingTenants,
                                        preferringTenant: target,
                                        minimumSize: minimumSize(for:))
    }

    /// The focused tile a membership pass splits first: the source's window,
    /// only while `tree` already holds it as a leaf. A pass filling an empty
    /// tree, or one for another workspace or screen, gets nil and inserts as
    /// it always did.
    private func splitTarget(in tree: BSPTree) -> CGWindowID? {
        guard let id = splitTargetSource(),
              tree.allWindows.contains(where: { $0.windowID == id }) else { return nil }
        return id
    }

    /// A kept length only rules out a slot longer than it. A window opened at
    /// its maximum can still fill a slot at or under that, so it gets the try.
    private func fixedLengthRefuses(_ fixed: FixedSize, _ window: HyprWindow, tree: BSPTree,
                                    maxDepth: Int, rect: CGRect,
                                    splitting target: CGWindowID?) -> Bool {
        let probe = tree.deepClone()
        guard smartInsertFitting(window, into: probe, maxDepth: maxDepth, rect: rect,
                                 splitting: target),
              let slot = probe.layout(in: rect, gap: gapSize, padding: outerPadding)
                .first(where: { $0.0.windowID == window.windowID })?.1 else { return true }
        let length = fixed.axis == .width ? slot.width : slot.height
        return length > fixed.length + TilingConfig.frameToleranceXPx
    }

    private func fittingLeaf(for window: HyprWindow?, in tree: BSPTree,
                             maxDepth: Int, rect: CGRect,
                             noting: ((LayoutEngine.SlotRefusal) -> Void)? = nil) -> BSPNode? {
        layoutEngine.fittingLeaf(for: window, in: tree, maxDepth: maxDepth,
                                 rect: rect, minimumSize: minimumSize(for:), noting: noting)
    }

    private struct TileMembershipResult {
        let key: TilingKey
        let tree: BSPTree
        let rect: CGRect
        let insertedWindows: [HyprWindow]
        /// newcomers a bypassed pass refused outright, so nothing routed them.
        var refusedWindows: [HyprWindow] = []
    }

    /// The order a batch is inserted in: incumbents first, then left to
    /// right by current frame, then by id. The retry's fit check and its
    /// choice of the newcomer to give up on use the same order, so they
    /// judge what the pass will do.
    private func insertionOrder(_ a: HyprWindow, _ b: HyprWindow,
                                frames: [CGWindowID: CGRect], workspace: Int) -> Bool {
        let aIncumbent = admittedWindowIDs[workspace]?.contains(a.windowID) ?? false
        let bIncumbent = admittedWindowIDs[workspace]?.contains(b.windowID) ?? false
        if aIncumbent != bIncumbent { return aIncumbent }
        let fa = frames[a.windowID] ?? .zero
        let fb = frames[b.windowID] ?? .zero
        if fa.origin.x != fb.origin.x { return fa.origin.x < fb.origin.x }
        if fa.origin.y != fb.origin.y { return fa.origin.y < fb.origin.y }
        return a.windowID < b.windowID
    }

    // updateTreeMembership: the shared tree-update path. primes min-sizes, removes
    // gone windows (sibling promotion keeps the tree shape), smart-inserts new
    // windows in a stable order, and resets split ratios. windows that don't fit
    // come back in its result. pure with respect to AX.
    private func updateTreeMembership(_ windows: [HyprWindow],
                                      onWorkspace workspace: Int,
                                      screen: NSScreen, candidate: BSPTree? = nil) -> TileMembershipResult {
        primeMinimumSizes(windows)
        let key = TilingKey(workspace: workspace, screen: screen)
        let t = candidate ?? tree(for: key)
        let rect = layoutRect(for: key, screen: screen)

        // a screen rotated in place keeps its key, so the migration's drop
        // of the axes pinned for the other orientation never ran: the pins
        // stacked a landscape layout on the portrait screen. only a turn
        // drops them: a pin merely against the rect is smart insert's
        // fallback for a pair that did not fit the other way
        t.dropAutomaticSplitOverrides(ifTurnedTo: rect)

        // an incumbent dropped for fit stays out while the recovery floats it
        let heldOut = heldOutForFit(windows, workspace: workspace)
        if !heldOut.isEmpty {
            hyprLog(.debug, .tiling, "retile: ws\(workspace) leaves out \(heldOut.sorted())"
                    + " — dropped for fit, floating at the next turn")
        }
        let tileWindows = windows.filter { !$0.isFloating && !heldOut.contains($0.windowID) }
        // a member whose app re-created its AX element since: this pass
        // must write through the live one, whether or not a poll got there
        Self.adoptRecreatedWindows(in: t, from: tileWindows)
        let treeWindows = t.allWindows
        let currentIDs = Set(tileWindows.map { $0.windowID })
        let treeIDs = Set(treeWindows.map { $0.windowID })

        // a member the caller holds is absent from the list only because its
        // app did not answer; it keeps its leaf
        var removed = 0
        for w in treeWindows where !currentIDs.contains(w.windowID) && !heldWindowIDs.contains(w.windowID) {
            t.remove(w)
            removed += 1
        }

        t.root.pruneEmptyNodes()
        // no compact on removal — BSPNode.remove promotes the sibling with
        // ratios/overrides intact. compacting here rebuilt the whole tree,
        // reshuffling unrelated windows every time anything closed or hid.

        var toInsert = tileWindows.filter { !treeIDs.contains($0.windowID) }

        // reset before insert decisions: fittingLeaf judges candidate rects
        // with live ratios, and a stale pass-2 adjustment (0.85/0.15) from a
        // previous cycle would skew which leaf accepts the window. only when
        // the membership changed: a pass over the same members keeps the
        // ratios the last accepted pass found, so a known minimum is not
        // probed again on every retile.
        if removed > 0 || !toInsert.isEmpty { t.root.resetSplitRatios() }

        // deterministic batch order: incumbents first, then left-to-right by
        // current frame, id tiebreak. AX enumeration order shifts with focus/z churn, which
        // made multi-window inserts land differently every time.
        if toInsert.count > 1 {
            let frames = Dictionary(uniqueKeysWithValues: toInsert.map { ($0.windowID, $0.frame ?? .zero) })
            toInsert.sort { insertionOrder($0, $1, frames: frames, workspace: workspace) }
        }

        // members that left for a poll or two go back where they were. two
        // that left together come back together, and one's remembered
        // neighbour may be the other: the restores run until none is left
        // that can, and the first that cannot is inserted in the batch
        // order, after which the next restore may find its neighbour in
        // the tree. one pass in list order put the second window wherever
        // smart insert found room.
        var insertedWindows: [HyprWindow] = []
        var refusedWindows: [HyprWindow] = []
        var pending = toInsert
        // the focused tile, read once the leavers are gone. each newcomer
        // smart insert places takes it over, as if it had opened and taken
        // focus, so a batch spirals out from the focused tile
        var target = splitTarget(in: t)
        while !pending.isEmpty {
            if let index = pending.firstIndex(where: { w in
                restoreRememberedSlot(for: w, in: t, key: key, rect: rect,
                                      maxDepth: maxDepth(for: screen))
            }) {
                insertedWindows.append(pending.remove(at: index))
                continue
            }
            let w = pending.removeFirst()
            // wherever it lands now is its place; the old one is spent
            slotMemory.removeValue(forKey: w.windowID)
            // a window that keeps its own length fills no slot, and asking
            // again only repeats the resize and rollback the user watched
            if let fixed = minSizes.fixedSize(for: w),
               fixedLengthRefuses(fixed, w, tree: t, maxDepth: maxDepth(for: screen), rect: rect,
                                  splitting: target) {
                refusedWindows.append(w)
                hyprLog(.notice, .tiling, "no fitting tile slot: wid=\(w.windowID) ws\(workspace)"
                        + " keeps its \(fixed.axis.rawValue) at \(String(format: "%g", Double(fixed.length)))"
                        + " — staying in place")
                continue
            }
            let insert = {
                self.smartInsertFitting(w, into: t, maxDepth: self.maxDepth(for: screen), rect: rect,
                                        splitting: target)
            }
            // an unrelated newcomer must not inherit another request's bypass.
            let fits = minimaBypass?[w.windowID] == nil ? withoutMinimaBypass(insert) : insert()
            if fits {
                insertedWindows.append(w)
                if let focused = target {
                    let split = Self.sibling(of: w, in: t)
                    if split == focused {
                        hyprLog(.debug, .tiling, "split focused tile: wid=\(w.windowID) beside \(focused)")
                    } else {
                        hyprLog(.debug, .tiling, "focused tile \(focused) passed over: wid=\(w.windowID)"
                                + " split \(split.map(String.init) ?? "another tile")")
                    }
                    target = w.windowID
                }
            } else {
                refusedWindows.append(w)
                hyprLog(.notice, .tiling, "no fitting tile slot: wid=\(w.windowID) ws\(workspace) — staying in place")
            }
        }

        // a fresh split starts at the default ratio; the splits around it
        // keep what the user set. every manual resize on the workspace used
        // to go with any window that opened or came back
        if !insertedWindows.isEmpty { t.root.resetSplitRatios() }
        t.root.applySavedRatios()

        return TileMembershipResult(key: key, tree: t, rect: rect,
                                    insertedWindows: insertedWindows,
                                    refusedWindows: refusedWindows)
    }

    /// Tile `windows` for `(workspace, screen)`.
    ///
    /// `screen` is supplied explicitly because window positions can be
    /// the hide-corner sliver — physical position is not trustworthy
    /// during a workspace switch. Two-pass: pass 1 lays out and reads
    /// back actual frames; pass 2 (when conflicts are detected)
    /// adjusts split ratios via `MinSizeMemory` and re-applies. If
    /// the adjusted pass fails, restoration is verified and the prior
    /// topology remains live. Only an accepted layout publishes its
    /// membership and ratios; every other outcome keeps the prior tree and
    /// leaves the key's geometry marked unverified.
    ///
    /// The result names the windows this pass inserted and the ones the live
    /// tree ended up holding, so the caller can tell which newcomers were
    /// stranded without reading the failure's window id.
    @discardableResult
    func tileWindows(_ windows: [HyprWindow], onWorkspace workspace: Int, screen: NSScreen,
                     alsoRestoringWithin extraReach: CGRect? = nil) -> AdmissionResult {
        let previousHold = passHeldIDs
        passHeldIDs = passHold(for: windows)
        defer { passHeldIDs = previousHold }
        let generation = beginLayoutGeneration()
        let live = trees[TilingKey(workspace: workspace, screen: screen)]
        let candidate = live?.deepClone() ?? BSPTree()
        let incumbents = admittedWindowIDs[workspace, default: []]
        let m = updateTreeMembership(windows, onWorkspace: workspace, screen: screen, candidate: candidate)
        let key = m.key
        let t = m.tree
        let rect = m.rect
        if let live, !Set(live.allWindows.map(\.windowID)).isSubset(of: t.allWindows.map(\.windowID)) {
            ledger.noteVacated(key)
        }

        let refusedIncumbents = Set(m.refusedWindows.map(\.windowID)).intersection(incumbents)
        if let id = refusedIncumbents.min(), layoutGeneration == generation {
            // publishing only the subset would hide an incumbent from geometry tracking.
            let ids = Set(windows.filter { !$0.isFloating }.map(\.windowID))
            let inserted = Set(m.insertedWindows.map(\.windowID)).subtracting(incumbents)
            ledger.mark(key, windowIDs: ids, insertedIDs: inserted, restored: false)
            return admissionResult(.degraded(candidateReason: .noFittingSlot(id),
                                              restorationReason: nil, restorationAttempted: false,
                                              actualFrames: [:], progress: FrameSizingProgressReport()),
                                   workspace: workspace, screen: screen, key: key,
                                   generation: generation, inserted: inserted,
                                   refused: Set(m.refusedWindows.map(\.windowID)).subtracting(incumbents))
        }
        // a newcomer sent here from another screen rolls back to where it opened
        let reach = m.insertedWindows.compactMap { newcomerOriginSource($0.windowID) }
            .reduce(extraReach) { union, rect in union.map { $0.union(rect) } ?? rect }
        let arrivals = Set(m.insertedWindows.map(\.windowID)).subtracting(incumbents)
        let (outcome, fitDrops) = collectingFitDrops {
            applyTrackedLayout(t, in: rect, generation: generation, key: key,
                               inserted: m.insertedWindows.map(\.windowID).filter { !incumbents.contains($0) },
                               restorationUsableFrame: reach.map { restorationRect(for: rect).union($0) },
                               fitDropsIncumbents: !ScratchpadID.isScratchpad(workspace),
                               topologyRecoveryMaxDepth: admissionTopologyRecovery
                                   && live == nil && incumbents.isEmpty
                                   && m.insertedWindows.count
                                      == windows.filter { !$0.isFloating }.count
                                   ? maxDepth(for: screen) : nil)
        }
        // newcomers the gate found no room for beside the rest: refused, as
        // a newcomer smart insert found no slot for. incumbents it left out
        // float in place through the admission recovery: the attempt's end
        // took them out of the trees and routed them
        let dropped = fitDrops.subtracting(arrivals)
        let keptTimeout = keepsTimedOutAdmission ? Self.timeoutWithoutRollback(outcome) : nil
        if publishes(outcome) || keptTimeout != nil, layoutGeneration == generation {
            publish(candidate, over: live, key: key)
            admit(candidate.allWindows.map(\.windowID), toWorkspace: workspace)
            if let keptTimeout {
                // applyTrackedLayout already marked the key, and only an
                // accepted layout clears that mark
                hyprLog(.notice, .tiling, "admission kept unverified: ws\(workspace) ids=["
                        + candidate.allWindows.map { String($0.windowID) }.joined(separator: ", ")
                        + "] reason=\(keptTimeout) — tiled, key marked unverified")
            }
        }
        retryDrops?.formUnion(dropped)
        // whatever this pass did, its held members are still in the live
        // tree without a frame from it. remember them for the retile that
        // follows the poll that reads them again
        let heldHere = heldWindowIDs.intersection(t.allWindows.map(\.windowID))
        if !heldHere.isEmpty {
            heldByKey[key, default: []].formUnion(heldHere)
            hyprLog(.notice, .tiling, "retile: ws\(workspace) holds \(heldHere.sorted()) — leaves kept, no frame written")
        }

        // clean up empty trees for this workspace on other screens
        for (key, t) in trees where key.workspace == workspace {
            if !t.allWindows.isEmpty { continue }
            if TilingKey(workspace: workspace, screen: screen) != key {
                dropTree(key)
            }
        }

        return admissionResult(outcome, workspace: workspace, screen: screen, key: key,
                               generation: generation,
                               inserted: Set(m.insertedWindows.map(\.windowID)).subtracting(incumbents),
                               refused: Set(m.refusedWindows.map(\.windowID)).subtracting(incumbents)
                                   .union(fitDrops.intersection(arrivals)),
                               dropped: dropped)
    }

    /// The timeout behind a pass that sent every window its frame and
    /// rolled nothing back. Nil for every other outcome.
    private static func timeoutWithoutRollback(_ outcome: LayoutApplicationOutcome) -> FrameSizingFailure? {
        guard case let .degraded(reason, _, _, _, progress) = outcome,
              progress.keptWithoutRollback else { return nil }
        return reason
    }

    /// Every setter returned success for every window the pass lays
    /// out. Not proof any frame landed — only that each window was sent its
    /// whole frame, so there is something to keep. A pass cut off after the
    /// first size write would leave a newcomer resized but still on the
    /// screen it came from, and a capture that timed out wrote nothing; a
    /// tree must not describe either.
    private static func wroteEveryTarget(_ progress: FrameSizingAttempt.Progress) -> Bool {
        progress.phase != .capture && !progress.targetIDs.isEmpty
            && progress.targetIDs.allSatisfy(progress.writesCompleted.contains)
    }

    /// Build the typed admission result from what the live tree holds now.
    ///
    /// `publishedIDs` is read back off the tree rather than assumed from the
    /// outcome, so a superseded pass that published nothing reports the
    /// membership that actually survived.
    private func admissionResult(_ outcome: LayoutApplicationOutcome,
                                 workspace: Int, screen: NSScreen, key: TilingKey,
                                 generation: UInt64,
                                 inserted: Set<CGWindowID>,
                                 refused: Set<CGWindowID>,
                                 dropped: Set<CGWindowID> = []) -> AdmissionResult {
        let published = Set(trees[key]?.allWindows.map(\.windowID) ?? [])
        var failure: FrameSizingFailure?
        var restored: Set<CGWindowID> = []
        switch outcome {
        case .accepted:
            break
        case let .rejectedRestored(reason, _, progress):
            failure = reason
            restored = Set(progress.restoration?.targetIDs ?? [])
        case let .degraded(candidateReason, _, _, _, _):
            failure = candidateReason
        case let .refusedBeforeWriting(conflict):
            failure = .noFittingSlot(conflict)
        }
        // an empty key has no gap to fill
        let vacated = ledger.isVacated(key) && !published.isEmpty
        return AdmissionResult(workspace: workspace, screen: screen, generation: generation,
                               insertedIDs: inserted, publishedIDs: published,
                               failure: failure, restoredIDs: restored, refusedIDs: refused,
                               vacated: vacated, droppedIDs: dropped)
    }

    /// One more admission attempt for `(workspace, screen)`, ignoring for
    /// each id in `bypass` the minima observed before its own generation.
    ///
    /// Everything else is an ordinary tiling pass: fresh generation, private
    /// candidate, same publication gate. Nothing is erased from
    /// `MinSizeMemory` — the bypass lasts exactly as long as this call.
    ///
    /// `refusingImpossibleArrangements` is the bounded recovery's retry. It
    /// asks the structural fit check first, with every tenant's known floor
    /// in hand, and refuses without a single setter when the arrangement
    /// cannot exist. The retry has no reason to probe: every bound it is
    /// honouring came from a guarded readback of the admission it is
    /// retrying, so writing the same frames again would only repeat the
    /// resize the user just watched. An explicit revalidation does not set
    /// it — the user asking by hand is asking for a real attempt.
    ///
    /// The same retry runs another pass when an attempt is refused but
    /// learned a floor that leaves the fit check a slot: the slot the
    /// check found is the placement, and floating the newcomer beside it
    /// throws that away. Only on new evidence, and at most
    /// `learnedFitPasses` times.
    ///
    /// `keepingUnverifiedOnTimeout` is the recovery's last retry after
    /// timeouts. A pass that times out then keeps its writes, publishes its
    /// tree and leaves the key marked unverified: the app never answered,
    /// which is not the app refusing the frames.
    @discardableResult
    func retryAdmission(_ windows: [HyprWindow], onWorkspace workspace: Int, screen: NSScreen,
                        bypassingMinimaBefore bypass: [CGWindowID: UInt64],
                        refusingImpossibleArrangements: Bool = false,
                        keepingUnverifiedOnTimeout: Bool = false,
                        restorationReach: CGRect? = nil) -> AdmissionResult {
        // a pass before the one returned may have dropped an incumbent too
        let outer = retryDrops
        retryDrops = []
        var result = retryPasses(windows, onWorkspace: workspace, screen: screen,
                                 bypassingMinimaBefore: bypass,
                                 refusingImpossibleArrangements: refusingImpossibleArrangements,
                                 keepingUnverifiedOnTimeout: keepingUnverifiedOnTimeout,
                                 restorationReach: restorationReach)
        result.droppedIDs.formUnion(retryDrops ?? [])
        retryDrops = outer.map { $0.union(result.droppedIDs) }
        return result
    }

    private func retryPasses(_ windows: [HyprWindow], onWorkspace workspace: Int, screen: NSScreen,
                             bypassingMinimaBefore bypass: [CGWindowID: UInt64],
                             refusingImpossibleArrangements: Bool,
                             keepingUnverifiedOnTimeout: Bool,
                             restorationReach: CGRect?) -> AdmissionResult {
        let previousHold = passHeldIDs
        passHeldIDs = passHold(for: windows)
        defer { passHeldIDs = previousHold }
        let previous = minimaBypass
        let previousTopologyRecovery = admissionTopologyRecovery
        let previousKeep = keepsTimedOutAdmission
        minimaBypass = bypass
        admissionTopologyRecovery = refusingImpossibleArrangements
        keepsTimedOutAdmission = keepingUnverifiedOnTimeout
        defer {
            minimaBypass = previous
            admissionTopologyRecovery = previousTopologyRecovery
            keepsTimedOutAdmission = previousKeep
        }
        // only the newcomers this retry is for, against the live tree's
        // incumbents. a held window or a second stranded newcomer beside
        // them is not part of the arrangement being judged — the ordinary
        // pass would simply leave it out. in the order the pass inserts, so
        // every check and the choice of the newcomer to give up on judge
        // what the pass will do, and not the order the window server listed
        // the windows in. each frame is read once: a rollback between two
        // checks must not reorder them
        let key = TilingKey(workspace: workspace, screen: screen)
        var orderFrames: [CGWindowID: CGRect] = [:]
        func judged() -> [HyprWindow] {
            let published = Set(trees[key]?.allWindows.map(\.windowID) ?? [])
            let members = windows.filter {
                !$0.isFloating && (published.contains($0.windowID) || bypass[$0.windowID] != nil)
            }
            for window in members where orderFrames[window.windowID] == nil {
                orderFrames[window.windowID] = window.frame ?? .zero
            }
            return members.sorted { insertionOrder($0, $1, frames: orderFrames, workspace: workspace) }
        }
        func newcomers() -> Set<CGWindowID> {
            Set(bypass.keys).subtracting(trees[key]?.allWindows.map(\.windowID) ?? [])
        }
        if refusingImpossibleArrangements {
            let members = judged()
            if !fitWindows(members, onWorkspace: workspace, screen: screen) {
                if let dropped = newcomersToRefuse(members, newcomers: newcomers(),
                                                   onWorkspace: workspace, screen: screen) {
                    return admitAllBut(dropped, of: windows, onWorkspace: workspace, screen: screen,
                                       alsoRestoringWithin: restorationReach)
                }
                return structuralRefusal(Set(bypass.keys), workspace: workspace, screen: screen)
            }
        }
        var learnedFitPasses = 0
        while true {
            let before = minimumSizes(of: windows)
            let result = tileWindows(windows, onWorkspace: workspace, screen: screen,
                                     alsoRestoringWithin: restorationReach)
            // the attempt may have just learned floors that rule the whole set
            // out. at startup every window is a newcomer, and floating them all
            // because two of them cannot share the screen floats the workspace.
            guard refusingImpossibleArrangements, let failure = result.failure,
                  !failure.isTimeout, failure != .superseded,
                  !result.failedInsertedIDs.isEmpty else { return result }
            let members = judged()
            guard fitWindows(members, onWorkspace: workspace, screen: screen) else {
                guard let dropped = newcomersToRefuse(members, newcomers: newcomers(),
                                                      onWorkspace: workspace, screen: screen)
                else { return result }
                return admitAllBut(dropped, of: windows, onWorkspace: workspace, screen: screen,
                                   alsoRestoringWithin: restorationReach)
            }
            // the floors this attempt learned leave a slot the attempt did not
            // try: the Dia under Dia that refused its height, then its width,
            // while the leaf beside Messages had room. place it there before
            // anything floats. another pass only on new evidence, so a refusal
            // that taught nothing cannot repeat the same slot
            let learned = members.contains { minimumSize(for: $0) != before[$0.windowID] }
            guard learned, learnedFitPasses < Self.learnedFitPasses, passBudgetLeft else { return result }
            learnedFitPasses += 1
            hyprLog(.notice, .tiling, "admission retry tries the slot the learned minima fit: ws\(workspace)"
                    + " ids=[" + newcomers().sorted().map(String.init).joined(separator: ", ") + "]"
                    + " cause=\(failure) pass=\(learnedFitPasses) of \(Self.learnedFitPasses)")
        }
    }

    /// Passes a retry may add after a refusal that taught a new minimum and
    /// left a slot the known floors fit. One per axis of a newcomer that
    /// learns both on the way.
    private static let learnedFitPasses = 2

    /// What the fit checks read for each of `windows`, under the current
    /// bypass. A change between two reads is new evidence.
    private func minimumSizes(of windows: [HyprWindow]) -> [CGWindowID: CGSize] {
        Dictionary(windows.map { ($0.windowID, minimumSize(for: $0)) }, uniquingKeysWith: { first, _ in first })
    }

    /// See `NewcomerRefusal`.
    private func newcomersToRefuse(_ judged: [HyprWindow], newcomers: Set<CGWindowID>,
                                   onWorkspace workspace: Int, screen: NSScreen) -> Set<CGWindowID>? {
        NewcomerRefusal.choose(judged, newcomers: newcomers,
                               minimumSize: { minimumSize(for: $0) },
                               fits: { fitWindows($0, onWorkspace: workspace, screen: screen) })
    }

    /// Tile everything but `dropped`, and report `dropped` refused so the
    /// recovery floats only those.
    private func admitAllBut(_ dropped: Set<CGWindowID>, of windows: [HyprWindow],
                             onWorkspace workspace: Int, screen: NSScreen,
                             alsoRestoringWithin restorationReach: CGRect?) -> AdmissionResult {
        hyprLog(.notice, .tiling, "admission retry tiles what fits: refused=["
                + dropped.sorted().map(String.init).joined(separator: ", ") + "] ws\(workspace)"
                + " — the known minima do not fit them beside the rest")
        let result = tileWindows(windows.filter { !dropped.contains($0.windowID) },
                                 onWorkspace: workspace, screen: screen,
                                 alsoRestoringWithin: restorationReach)
        return AdmissionResult(workspace: result.workspace, screen: result.screen,
                               generation: result.generation,
                               insertedIDs: result.insertedIDs, publishedIDs: result.publishedIDs,
                               failure: result.failure, restoredIDs: result.restoredIDs,
                               refusedIDs: result.refusedIDs.union(dropped))
    }

    /// The result of a retry that never ran: the known minima cannot be
    /// arranged in the usable frame, so nothing was written and the live
    /// tree is exactly as the admission left it.
    private func structuralRefusal(_ newcomers: Set<CGWindowID>,
                                   workspace: Int, screen: NSScreen) -> AdmissionResult {
        let key = TilingKey(workspace: workspace, screen: screen)
        let published = Set(trees[key]?.allWindows.map(\.windowID) ?? [])
        let refused = newcomers.subtracting(published)
        hyprLog(.notice, .tiling, "admission retry refused pre-write: ids="
                + "[" + refused.sorted().map(String.init).joined(separator: ", ") + "]"
                + " ws\(workspace) — the known minima do not fit the usable frame")
        return AdmissionResult(workspace: workspace, screen: screen,
                               generation: layoutGeneration,
                               insertedIDs: [], publishedIDs: published,
                               failure: refused.min().map { FrameSizingFailure.noFittingSlot($0) },
                               restoredIDs: [], refusedIDs: refused)
    }

    /// Tile scratchpad `id`'s members into a caller-supplied `rect` on the
    /// layer's `screen`, keyed on `TilingKey(workspace: id.workspace, screen)`.
    ///
    /// Unlike `tileWindows`, the layout rect is passed in (the inset region
    /// inside the layer's monitor) rather than derived from
    /// `displayManager.cgRect(for:)`. Same membership-diff + two-pass min-size
    /// resolution otherwise. Windows that can't be smart-inserted (tree full at
    /// max depth) are returned as rejects — the caller keeps them floating.
    /// Returns scratchpad rejects to its own controller: routing a reject
    /// through the overflow-adopt path would loop back into the scratchpad.
    /// - Returns: the windows that didn't fit (stay floating members).
    @discardableResult
    func tileScratchpad(_ windows: [HyprWindow], id: ScratchpadID, screen: NSScreen,
                        in rect: CGRect) -> [HyprWindow] {
        let previousHold = passHeldIDs
        passHeldIDs = passHold(for: windows)
        defer { passHeldIDs = previousHold }
        let generation = beginLayoutGeneration()
        primeMinimumSizes(windows)
        let key = TilingKey(workspace: id.workspace, screen: screen)
        let live = trees[key]
        let t = live?.deepClone() ?? BSPTree()

        let currentIDs = Set(windows.map { $0.windowID })
        let treeWindows = t.allWindows
        let treeIDs = Set(treeWindows.map { $0.windowID })

        // membership diff: remove gone (sibling promotion keeps shape), insert new
        // a member the caller holds is absent from the list only because its
        // app did not answer; it keeps its leaf
        for w in treeWindows where !currentIDs.contains(w.windowID) && !heldWindowIDs.contains(w.windowID) {
            t.remove(w)
        }
        t.root.pruneEmptyNodes()
        t.root.resetSplitRatios()

        var rejects: [HyprWindow] = []
        for w in windows where !treeIDs.contains(w.windowID) {
            if !smartInsertFitting(w, into: t, maxDepth: maxDepth(for: screen), rect: rect) {
                hyprLog(.notice, .tiling, "scratchpad tile: no fitting slot for '\(w.title ?? "?")' (\(w.windowID)) — stays floating")
                rejects.append(w)
            }
        }

        t.root.resetSplitRatios()
        t.root.applySavedRatios()

        // the caller's region, not verified geometry: a later swap or retile
        // of this key belongs in it even when this layout wasn't accepted
        scratchpadRegions[key] = rect
        let outcome = applyTrackedLayout(t, in: rect, generation: generation, key: key,
                                         restorationUsableFrame: displayManager.cgRect(for: screen),
                                         fitSource: "scratchpad")
        if publishes(outcome), layoutGeneration == generation {
            publish(t, over: live, key: key)
            // discard the old monitor's tree only once the destination holds
            // the candidate frames. only this scratchpad's: another one's
            // tree is its own
            for other in trees.keys where other.workspace == key.workspace && other != key {
                dropTree(other)
                scratchpadRegions.removeValue(forKey: other)
            }
        }
        return rejects
    }

    /// The rect every layout of `key` uses: the inset region a scratchpad
    /// tree was last tiled into, else the screen's usable frame with its
    /// padding overrides applied (`tilingRect`). Swaps,
    /// resizes, split toggles and retiles in the layer read it here, so
    /// they stay inside the region instead of spreading over the monitor.
    private func layoutRect(for key: TilingKey, screen: NSScreen) -> CGRect {
        if ScratchpadID.isScratchpad(key.workspace), let region = scratchpadRegions[key] {
            return region
        }
        return Self.insetBottom(Self.tilingRect(displayManager.cgRect(for: screen), outerPadding: outerPadding,
                                                padding: outerPaddingPerMonitor[screen.localizedName]),
                                by: workspaceBottomInsets[key.workspace])
    }

    /// A padding override moves edges of `rect` off the usable frame,
    /// but a window standing in such a strip before the change still rolls
    /// back there. Any other rect (a scratchpad region) is its own reach.
    private func restorationRect(for rect: CGRect) -> CGRect {
        guard let screen = displayManager.screens.first(where: {
            Self.tilingRect(displayManager.cgRect(for: $0), outerPadding: outerPadding,
                            padding: outerPaddingPerMonitor[$0.localizedName]) == rect
        }) else { return rect }
        return rect.union(displayManager.cgRect(for: screen))
    }

    /// Intended layout rects for scratchpad `id`'s tree, laid out in the
    /// caller's `rect` (the inset region) rather than the full screen.
    /// The controller reads these into `lastShownFrames`.
    func scratchpadTileRects(id: ScratchpadID, screen: NSScreen, in rect: CGRect) -> [CGWindowID: CGRect] {
        let key = TilingKey(workspace: id.workspace, screen: screen)
        guard let t = trees[key] else { return [:] }
        var out: [CGWindowID: CGRect] = [:]
        for (window, frame) in t.layout(in: rect, gap: gapSize, padding: outerPadding) {
            out[window.windowID] = frame
        }
        return out
    }

    /// Test seed: make the (workspace, screen) tree hold `windows` and return
    /// its per-window rects without writing any frames.
    ///
    /// - Returns: `[(window, frame)]` pairs in tree iteration order. Empty
    ///   array if the tree ends up empty.
    func seedTree(_ windows: [HyprWindow], onWorkspace workspace: Int, screen: NSScreen) -> [(HyprWindow, CGRect)] {
        let previousHold = passHeldIDs
        passHeldIDs = passHold(for: windows)
        defer { passHeldIDs = previousHold }
        _ = beginLayoutGeneration()
        let m = updateTreeMembership(windows, onWorkspace: workspace, screen: screen)
        return m.tree.layout(in: m.rect, gap: gapSize, padding: outerPadding)
    }

    /// BSP-computed intended rect for every tiled window across all
    /// `(workspace, screen)` trees, keyed by window ID. This is the layout
    /// the engine *wants* — distinct from the live AX frame, which can be
    /// inflated when an app refuses to shrink to its slot. Use in geometric
    /// pickers (directional focus/swap) so a crammed window doesn't push
    /// its inflated edges past a neighbor's far edge and exclude that
    /// neighbor from the candidate set.
    func intendedTileRects() -> [CGWindowID: CGRect] {
        var out: [CGWindowID: CGRect] = [:]
        // diag: track which (ws, screen) tree last wrote each windowID so a
        // window living in two trees (stale dup) is loud. see directional-focus bug.
        var sourceTree: [CGWindowID: String] = [:]
        for (key, t) in trees {
            // a key whose last attempt was not accepted has no rect to
            // offer. omitting it sends every one of its windows down the
            // caller's actual-frame fallback, together rather than one at
            // a time, which is the only consistent thing to do when the
            // tree and the screen disagree.
            if ledger.isUnverified(key) {
                hyprLog(.debug, .tiling, "intendedRects: tree ws\(key.workspace) sid=\(key.screenID) unverified — omitted (\(t.allWindows.count) windows)")
                continue
            }
            guard let screen = displayManager.screens.first(where: {
                TilingKey(workspace: key.workspace, screen: $0) == key
            }) else {
                hyprLog(.notice, .tiling, "intendedRects: tree ws\(key.workspace) sid=\(key.screenID) matches NO current screen — skipped (\(t.allWindows.count) windows)")
                continue
            }
            let rect = layoutRect(for: key, screen: screen)
            hyprLog(.debug, .tiling, "intendedRects: tree ws\(key.workspace) sid=\(key.screenID) -> '\(screen.localizedName)' rect=\(rect) (\(t.allWindows.count) windows)")
            for (window, frame) in t.layout(in: rect, gap: gapSize, padding: outerPadding) {
                let tag = "ws\(key.workspace)@\(screen.localizedName)"
                if let prev = sourceTree[window.windowID] {
                    hyprLog(.notice, .tiling, "intendedRects: DUP windowID \(window.windowID) '\(window.title ?? "?")' in both [\(prev)] and [\(tag)] — \(tag) wins rect=\(frame)")
                }
                sourceTree[window.windowID] = tag
                out[window.windowID] = frame
            }
        }
        return out
    }

    /// `windowID`'s slot in the `(workspace, screen)` tree's layout, or nil
    /// when that tree does not hold it. The slot the engine wants, not the
    /// live frame, which lags behind a layout that has not landed yet.
    func intendedRect(for windowID: CGWindowID, onWorkspace workspace: Int,
                      screen: NSScreen) -> CGRect? {
        guard let t = trees[TilingKey(workspace: workspace, screen: screen)] else { return nil }
        return t.layout(in: layoutRect(for: TilingKey(workspace: workspace, screen: screen), screen: screen), gap: gapSize, padding: outerPadding)
            .first { $0.0.windowID == windowID }?.1
    }

    /// Remove `window` from its workspace's tree on whichever screen
    /// holds it. Prunes the tree (sibling promotion preserves the
    /// surviving arrangement), then retiles the affected screen.
    func removeWindow(_ window: HyprWindow, fromWorkspace workspace: Int) {
        admittedWindowIDs[workspace]?.remove(window.windowID)
        forgetHeld(window.windowID)
        // an explicit departure: a move, a float, a send. it is a newcomer
        // wherever it lands next
        slotMemory.removeValue(forKey: window.windowID)
        // search all trees for this workspace
        for (key, t) in trees where key.workspace == workspace {
            if t.contains(window) {
                let generation = beginLayoutGeneration()
                t.remove(window)
                t.root.pruneEmptyNodes()
                t.root.resetSplitRatios()
                ledger.noteVacated(key)
                if let screen = displayManager.screens.first(where: {
                    TilingKey(workspace: workspace, screen: $0) == key
                }) {
                    _ = retile(key: key, screen: screen, generation: generation, fitSource: "removal")
                }
                return
            }
        }
    }

    /// Drop every tree member whose workspace assignment now names a
    /// different workspace. Retile All rewrites assignments without touching
    /// trees, and only visible trees are re-diffed afterwards, so a window
    /// reassigned off a hidden workspace stayed in that hidden tree too.
    /// `intendedTileRects` then had two slots for it and the stale one could
    /// win, which sent directional focus and the drift check to the wrong
    /// place. No retile here: a hidden tree is laid out when it is shown, and
    /// the caller retiles the visible ones.
    ///
    /// - Returns: the dropped window ids, in no particular order.
    @discardableResult
    func dropMisassignedMembers(workspaceFor: (CGWindowID) -> Int?) -> [CGWindowID] {
        var dropped: [CGWindowID] = []
        for (key, t) in trees where !ScratchpadID.isScratchpad(key.workspace) {
            let stale = t.allWindows.filter {
                guard let assigned = workspaceFor($0.windowID) else { return false }
                return assigned != key.workspace
            }
            guard !stale.isEmpty else { continue }
            beginLayoutGeneration()
            for w in stale {
                hyprLog(.notice, .tiling, "dropped stale tree member: wid=\(w.windowID) from ws\(key.workspace) sid=\(key.screenID), assigned to ws\(workspaceFor(w.windowID).map(String.init) ?? "?")")
                t.remove(w)
                admittedWindowIDs[key.workspace]?.remove(w.windowID)
                forgetHeld(w.windowID)
                slotMemory.removeValue(forKey: w.windowID)
                if maximized[key] == w.windowID { maximized.removeValue(forKey: key) }
                dropped.append(w.windowID)
            }
            t.root.pruneEmptyNodes()
            t.root.resetSplitRatios()
            ledger.noteVacated(key)
        }
        return dropped
    }

    // MARK: - maximize

    enum MaximizeResult: Equatable {
        case maximized
        /// the window is alone in its tree, so it already fills the display
        case alreadyFills
        case refused
    }

    /// Fill the display with `window`, over the rest of its tree. The tree
    /// keeps its shape and the other tiles keep their frames, so ending this
    /// puts everything back as it was. Every pass on the key keeps writing
    /// the tiles and this window's full frame until then.
    func maximize(_ window: HyprWindow, onWorkspace workspace: Int, screen: NSScreen) -> MaximizeResult {
        let key = TilingKey(workspace: workspace, screen: screen)
        guard let t = trees[key], t.contains(window) else { return .refused }
        guard t.allWindows.count > 1 else { return .alreadyFills }
        if maximized[key] != nil { endMaximize(onWorkspace: workspace, screen: screen) }
        let generation = beginLayoutGeneration()
        guard fillsRect(window, rect: layoutRect(for: key, screen: screen), generation: generation,
                        policy: .user, key: key) else {
            hyprLog(.notice, .tiling, "maximize refused: \(window.windowID) ws\(workspace)")
            return .refused
        }
        maximized[key] = window.windowID
        hyprLog(.notice, .tiling, "maximized: \(window.windowID) ws\(workspace)")
        return .maximized
    }

    /// Put the key's tiles back. False when nothing was maximized there.
    @discardableResult
    func endMaximize(onWorkspace workspace: Int, screen: NSScreen) -> Bool {
        let key = TilingKey(workspace: workspace, screen: screen)
        guard let id = maximized.removeValue(forKey: key) else { return false }
        hyprLog(.notice, .tiling, "maximize ended: \(id) ws\(workspace)")
        if let t = trees[key] {
            _ = applyTrackedLayout(t, in: layoutRect(for: key, screen: screen),
                                   generation: beginLayoutGeneration(), key: key, fitSource: "maximizeEnd")
        }
        return true
    }

    /// End every maximize on a screen that is still connected.
    func endAllMaximized() {
        for key in Array(maximized.keys) {
            guard let screen = displayManager.screens.first(where: {
                TilingKey(workspace: key.workspace, screen: $0) == key
            }) else {
                maximized.removeValue(forKey: key)
                continue
            }
            endMaximize(onWorkspace: key.workspace, screen: screen)
        }
    }

    /// The key whose maximize `id` belongs to, as the window or as one of
    /// the tiles under it.
    func maximizeLocation(involving id: CGWindowID) -> (workspace: Int, screen: NSScreen)? {
        for (key, maximizedID) in maximized {
            guard maximizedID == id || trees[key]?.allWindows.contains(where: { $0.windowID == id }) == true,
                  let screen = displayManager.screens.first(where: {
                      TilingKey(workspace: key.workspace, screen: $0) == key
                  }) else { continue }
            return (key.workspace, screen)
        }
        return nil
    }

    private func noteMaximizeChange(_ key: TilingKey, isOn: Bool) {
        let screen = displayManager.screens.first { TilingKey(workspace: key.workspace, screen: $0) == key }
        onMaximizeChanged(key.workspace, screen, isOn)
    }

    var maximizedWorkspaces: Set<Int> { Set(maximized.keys.map(\.workspace)) }

    func maximizedWindowID(onWorkspace workspace: Int) -> CGWindowID? {
        maximized.first { $0.key.workspace == workspace }?.value
    }

    func maximizedWindowID(onWorkspace workspace: Int, screen: NSScreen) -> CGWindowID? {
        maximized[TilingKey(workspace: workspace, screen: screen)]
    }

    func isMaximized(_ id: CGWindowID) -> Bool {
        maximized.values.contains(id)
    }

    /// True for a tile under a maximized window. It can't be hovered or
    /// clicked, so the hit tests leave it out.
    func isCoveredByMaximized(_ id: CGWindowID) -> Bool {
        guard !maximized.isEmpty else { return false }
        return maximized.contains { key, maximizedID in
            maximizedID != id && trees[key]?.allWindows.contains { $0.windowID == id } == true
        }
    }

    /// What a window alone in the key's tree would get, gaps and padding
    /// included.
    func fullFrame(onWorkspace workspace: Int, screen: NSScreen) -> CGRect {
        let rect = layoutRect(for: TilingKey(workspace: workspace, screen: screen), screen: screen)
        return rect.insetBy(dx: outerPadding, dy: outerPadding)
    }

    /// Each maximized window whose live frame `liveFrame` puts away from
    /// its full frame, by the drift monitor's tolerances.
    func maximizedOffTarget(liveFrame: (CGWindowID) -> CGRect?) -> [(workspace: Int, screen: NSScreen)] {
        var out: [(workspace: Int, screen: NSScreen)] = []
        for (key, id) in maximized {
            guard let screen = displayManager.screens.first(where: {
                TilingKey(workspace: key.workspace, screen: $0) == key
            }), let live = liveFrame(id) else { continue }
            let target = fullFrame(onWorkspace: key.workspace, screen: screen)
            if abs(live.minX - target.minX) > TiledDriftMonitor.positionTolerance
                || abs(live.minY - target.minY) > TiledDriftMonitor.positionTolerance
                || abs(live.width - target.width) > TiledDriftMonitor.sizeTolerance
                || abs(live.height - target.height) > TiledDriftMonitor.sizeTolerance {
                out.append((key.workspace, screen))
            }
        }
        return out
    }

    /// The maximized window for a pass on `key`, or nil after dropping a
    /// state the tree has moved past: the window left, it is alone now, or
    /// a newcomer arrived and the user should see it.
    private func maximizedIDForPass(key: TilingKey, tree: BSPTree,
                                    newcomers: Set<CGWindowID>) -> CGWindowID? {
        guard let id = maximized[key] else { return nil }
        let members = tree.allWindows.map(\.windowID)
        guard members.contains(id), members.count > 1, newcomers.isEmpty else {
            hyprLog(.notice, .tiling, "maximize ended: \(id) ws\(key.workspace) — tree changed")
            maximized.removeValue(forKey: key)
            return nil
        }
        return id
    }

    /// One verified write of the full frame, on a private tree so a refusal
    /// can't touch the real tree's ratios.
    private func fillsRect(_ window: HyprWindow, rect: CGRect, generation: UInt64,
                           policy: LayoutFit.Policy, key: TilingKey) -> Bool {
        let solo = BSPTree()
        guard solo.insert(window) else { return false }
        // one window, nothing to judge, but the action's pass all the same
        if case .accepted = applyVerifiedLayout(solo, in: rect, generation: generation, fitPolicy: policy,
                                                fitSource: "maximizeFill", fitScope: Self.fitScope(key),
                                                keepsPreShape: true) {
            return true
        }
        return false
    }

    private func retile(key: TilingKey, screen: NSScreen,
                        generation suppliedGeneration: UInt64? = nil,
                        fitPolicy: LayoutFit.Policy = .automatic,
                        fitSource: String = "tile") -> LayoutApplicationOutcome {
        let t = tree(for: key)
        primeMinimumSizes(t.allWindows)
        let rect = layoutRect(for: key, screen: screen)
        let generation = suppliedGeneration ?? beginLayoutGeneration()

        t.root.resetSplitRatios()

        return applyTrackedLayout(t, in: rect, generation: generation, key: key,
                                  fitPolicy: fitPolicy, fitSource: fitSource)
    }

    private enum SwapFit {
        case fits
        case revalidatable([CGWindowID: UInt64])
        case refused
    }

    /// One side of a swap: the window and the `(workspace, screen)` tree it
    /// tiles in. Both sides name the same tree for an ordinary swap.
    private struct SwapSide {
        let window: HyprWindow
        let key: TilingKey
        let screen: NSScreen
        let tree: BSPTree
    }

    private func swapSide(_ window: HyprWindow, workspace: Int, screen: NSScreen) -> SwapSide {
        let key = TilingKey(workspace: workspace, screen: screen)
        return SwapSide(window: window, key: key, screen: screen, tree: tree(for: key))
    }

    /// Each distinct tree of a swap once: one for a same-tree swap, two
    /// across screens.
    private func swapTrees(_ a: SwapSide, _ b: SwapSide) -> [SwapSide] {
        a.tree === b.tree ? [a] : [a, b]
    }

    /// Put each window on the other's leaf. On one tree this is `BSPTree.swap`.
    private func exchangeLeaves(_ a: SwapSide, _ b: SwapSide) {
        guard let nodeA = a.tree.root.find(a.window), let nodeB = b.tree.root.find(b.window) else { return }
        nodeA.window = b.window
        nodeB.window = a.window
    }

    private func swapFit(_ a: SwapSide, _ b: SwapSide) -> SwapFit {
        let sides = swapTrees(a, b)
        // prime ALL tree windows, not just [a, b]. siblings still influence
        // whether adjustForMinSizes can resolve conflicts post-swap; if their
        // min sizes are stale or missing in the memory, the fit check produces
        // inconsistent rejections (e.g., a swap that should reject when a
        // sibling has a hard minimum sneaks through because its min wasn't
        // re-synced).
        for side in sides { primeMinimumSizes(side.tree.allWindows) }
        guard a.tree.contains(a.window) && b.tree.contains(b.window) else { return .refused }

        let snapshots = sides.map { $0.tree.snapshot() }
        defer { for (side, snapshot) in zip(sides, snapshots) { side.tree.restore(snapshot) } }

        func trial() -> Bool {
            for (side, snapshot) in zip(sides, snapshots) { side.tree.restore(snapshot) }
            exchangeLeaves(a, b)
            // clear userSetRatio + reset to 50/50 for the test layout: fit is judged
            // at default ratios. the real swap keeps its ratios and the verified
            // pass adjusts them.
            for side in sides {
                side.tree.root.clearUserSetRatios()
                side.tree.root.resetSplitRatios()
            }
            // the gate's own judge, so the pass agrees: some ratio on some
            // free axis. user pins hold. quiet: the swap logs its judgment
            // once, before the glide
            if case .fits = judgeSwapSides(sides, quiet: true) { return true }
            return false
        }
        var bypass: [CGWindowID: UInt64] = [:]
        for side in sides {
            bypass.merge(revalidationBypass(incoming: [a.window.windowID, b.window.windowID], key: side.key)) { $1 }
        }
        // reshape first: a swap that fits as it stands, or once an automatic
        // axis turns, needs no retest. only then are the learned floors
        // set aside, as it stands and then reshaped
        if trial() { return .fits }
        if withMinimaBypass(bypass, trial) { return .revalidatable(bypass) }
        return .refused
    }

    /// `true` when `a` and `b` can be swapped without violating any
    /// recorded min-size constraint.
    ///
    /// Snapshots the tree, performs a trial swap with cleared
    /// user-resize ratios, and asks `LayoutFit` (user policy) whether
    /// the result fits every evidence floor. Restores the
    /// original tree before returning regardless of outcome. Primes
    /// `MinSizeMemory` for every window in the tree first — siblings'
    /// min sizes still influence the post-swap fit decision.
    func canSwapWindows(_ a: HyprWindow, _ b: HyprWindow,
                        onWorkspace workspace: Int, screen: NSScreen) -> Bool {
        canSwapWindows(a, onWorkspace: workspace, screen: screen,
                       with: b, onWorkspace: workspace, screen: screen)
    }

    /// `canSwapWindows` for two windows that may tile in different
    /// `(workspace, screen)` trees: each side is judged on its own screen
    /// with the other's window in its slot.
    func canSwapWindows(_ a: HyprWindow, onWorkspace workspaceA: Int, screen screenA: NSScreen,
                        with b: HyprWindow, onWorkspace workspaceB: Int, screen screenB: NSScreen) -> Bool {
        let fit = swapFit(swapSide(a, workspace: workspaceA, screen: screenA),
                          swapSide(b, workspace: workspaceB, screen: screenB))
        if case .refused = fit { return false }
        return true
    }

    /// Swaps two tiled windows and verifies the layout.
    ///
    /// Snapshots the tree before swapping so a post-readback overflow
    /// — which `canSwapWindows`' seeded mins can miss when an app's
    /// real minimum depends on UI state — can be reverted. Returns
    /// `true` on success, `false` when the swap was rejected up front
    /// or reverted after readback.
    @discardableResult
    func swapWindows(_ a: HyprWindow, _ b: HyprWindow, onWorkspace workspace: Int, screen: NSScreen) -> Bool {
        if case .accepted = swapWindowsOutcome(a, b, onWorkspace: workspace, screen: screen) { return true }
        return false
    }

    /// `swapWindows` with the layout's outcome, so the key can say which
    /// window refused it. nil when the fit check refused before anything
    /// moved.
    func swapWindowsOutcome(_ a: HyprWindow, _ b: HyprWindow, onWorkspace workspace: Int,
                            screen: NSScreen) -> LayoutApplicationOutcome? {
        swapWindowsOutcome(a, onWorkspace: workspace, screen: screen,
                           with: b, onWorkspace: workspace, screen: screen)
    }

    /// `swapWindows` for two windows that may tile in different
    /// `(workspace, screen)` trees, as a keyboard swap past a monitor edge
    /// does. Each window takes the other's leaf; both trees keep their shape.
    /// Both screens are laid out in one generation, and a refusal on either
    /// restores both trees and puts every window back. The engine's
    /// admission identity follows the windows; workspace membership is the
    /// caller's to move on `true`.
    @discardableResult
    func swapWindows(_ a: HyprWindow, onWorkspace workspaceA: Int, screen screenA: NSScreen,
                     with b: HyprWindow, onWorkspace workspaceB: Int, screen screenB: NSScreen) -> Bool {
        if case .accepted = swapWindowsOutcome(a, onWorkspace: workspaceA, screen: screenA,
                                               with: b, onWorkspace: workspaceB, screen: screenB) {
            return true
        }
        return false
    }

    /// The cross-tree `swapWindows` with the layout's outcome: the refusing
    /// screen's when a layout failed, else the last screen's accepted one.
    /// nil when the fit check refused before anything moved, and
    /// `.refusedBeforeWriting` when the judgment of the sides before the
    /// glide did.
    func swapWindowsOutcome(_ a: HyprWindow, onWorkspace workspaceA: Int, screen screenA: NSScreen,
                            with b: HyprWindow, onWorkspace workspaceB: Int,
                            screen screenB: NSScreen) -> LayoutApplicationOutcome? {
        let sideA = swapSide(a, workspace: workspaceA, screen: screenA)
        let sideB = swapSide(b, workspace: workspaceB, screen: screenB)
        let fit = swapFit(sideA, sideB)
        if case .refused = fit { return nil }
        return performSwap(sideA, sideB, fit: fit)
    }

    private func performSwap(_ a: SwapSide, _ b: SwapSide, fit: SwapFit) -> LayoutApplicationOutcome? {
        // both trees as they were before the press, for a parked follow-up
        pressing([a.key, b.key]) { performPressedSwap(a, b, fit: fit) }
    }

    private func performPressedSwap(_ a: SwapSide, _ b: SwapSide, fit: SwapFit) -> LayoutApplicationOutcome? {
        // both windows have to answer. one held, or whose app does not answer
        // now, would keep its leaf unwritten while the other is written onto
        // it. the walk used to keep such a window out of the pick; the pick
        // no longer asks any app (first-swap.log)
        let held = heldWindowIDsSource()
        for window in [a.window, b.window] where held.contains(window.windowID)
            || isInNativeFullScreen(window) == nil {
            hyprLog(.notice, .tiling, "swap: \(window.windowID) did not answer — nothing moved")
            return .degraded(candidateReason: .readFailed(window.windowID, .cannotComplete),
                             restorationReason: nil, restorationAttempted: false,
                             actualFrames: [:], progress: FrameSizingProgressReport())
        }
        let sides = swapTrees(a, b)
        let before = sides.reduce(into: [CGWindowID: CGRect]()) { out, side in
            for (window, frame) in side.tree.layout(in: layoutRect(for: side.key, screen: side.screen),
                                                    gap: gapSize, padding: outerPadding) {
                out[window.windowID] = frame
            }
        }

        // swapFit uses the recorded min sizes which can be seeded
        // (AX-static) rather than confirmed via readback. for windows like
        // Spotify whose actual min depends on current UI state, the seeded
        // values can be too small — swapFit accepts, but the real
        // pass-1 readback after the swap reveals overflow. snapshot the
        // tree first so we can revert on that case.
        let snapshots = sides.map { $0.tree.snapshot() }
        // an accepted side may take the fit's root. a refusal puts the old
        // root back before its snapshot
        let roots = sides.map { ($0.tree.root, $0.tree.lastLayoutRect) }
        func restoreSides() {
            for ((side, snapshot), (root, rect)) in zip(zip(sides, snapshots), roots) {
                side.tree.root = root
                side.tree.lastLayoutRect = rect
                side.tree.restore(snapshot)
            }
        }
        exchangeLeaves(a, b)
        // see swapFit — swap is a structural change, prior manual
        // ratios applied to the OLD occupant of a slot, not the new one.
        for side in sides { side.tree.root.clearUserSetRatios() }
        // a window arriving from the other screen still stands there when
        // the pass captures it, so a rollback must reach that screen too
        let reach: CGRect? = sides.count == 1 ? nil : sides
            .map { restorationRect(for: layoutRect(for: $0.key, screen: $0.screen)) }
            .reduce(CGRect.null) { $0.union($1) }
        // a window arriving from the other screen ends that tree's maximize,
        // as a newcomer does, so it isn't left at tile size under the full
        // frame. a refusal that restores the trees brings the maximize back
        var endedMaximize: [TilingKey: CGWindowID] = [:]
        if sides.count > 1 {
            for side in sides {
                guard let id = maximized.removeValue(forKey: side.key) else { continue }
                endedMaximize[side.key] = id
                hyprLog(.notice, .tiling, "maximize ended: \(id) ws\(side.key.workspace) — swap across screens")
            }
        }
        // both sides are judged before the glide and before any write,
        // under the bypass the passes write under. one that cannot fit
        // refuses the whole swap with nothing moved on either screen
        let judged: SwapJudgment
        if case let .revalidatable(bypass) = fit {
            judged = withMinimaBypass(bypass) { judgeSwapSides(sides, checkingParked: true, reach: reach) }
        } else {
            judged = judgeSwapSides(sides)
        }
        let fitted: [BSPTree]
        switch judged {
        case let .refused(conflict):
            restoreSides()
            for (key, id) in endedMaximize { maximized[key] = id }
            return .refusedBeforeWriting(conflict: conflict)
        case let .fits(trees):
            fitted = trees
        }
        // the glide goes out now, from the trees just judged. each pass
        // reads its members (full screen, the rollback capture) before it
        // writes, and a cold app there held the start back; across screens
        // the first screen's whole pass did too. the readback still settles
        // what lands
        let announce = onTeleportWillWrite
        if let announce {
            announce(plannedSwapMoves(sides, fitted: fitted, before: before))
            onTeleportWillWrite = nil
        }
        defer { if announce != nil { onTeleportWillWrite = announce } }
        let generation = beginLayoutGeneration()
        var accepted: LayoutApplicationOutcome?
        for (index, side) in sides.enumerated() {
            let rect = layoutRect(for: side.key, screen: side.screen)
            let apply = {
                self.applyTrackedLayout(side.tree, in: rect, generation: generation, key: side.key,
                                        restorationUsableFrame: reach,
                                        fitPolicy: .user, fitSource: "swap",
                                        fitDropsIncumbents: !ScratchpadID.isScratchpad(side.key.workspace))
            }
            let outcome: LayoutApplicationOutcome
            switch fit {
            case .fits:
                outcome = apply()
            case let .revalidatable(bypass):
                // the press's one retest
                outcome = retesting(.press) { withMinimaBypass(bypass, apply) }
            case .refused:
                return nil
            }
            switch outcome {
            case .accepted:
                accepted = outcome
            case .rejectedRestored, .degraded, .refusedBeforeWriting:
                guard layoutGeneration == generation else { return outcome }
                hyprLog(.debug, .lifecycle, "swap frame application failed — restoring tree")
                // both sides were judged before any write, so a later side's
                // gate refuses only a parked tenant. the earlier side was
                // already written and is put back: say so, not "before writing"
                var outcome = outcome
                if index > 0, case let .refusedBeforeWriting(conflict) = outcome {
                    outcome = .rejectedRestored(reason: .noFittingSlot(conflict), actualFrames: [:],
                                                progress: accepted?.progress ?? FrameSizingProgressReport())
                }
                restoreSides()
                for (key, id) in endedMaximize { maximized[key] = id }
                // the trees are back: what the follow-up left out leaves
                // them now, before the undo lays them out
                routePressDrops()
                // an earlier screen already took the incoming window; lay
                // both out again so each window goes back to its own tree
                if index > 0 {
                    let again = beginLayoutGeneration()
                    for side in sides {
                        _ = applyTrackedLayout(side.tree, in: layoutRect(for: side.key, screen: side.screen),
                                               generation: again, key: side.key, restorationUsableFrame: reach,
                                               fitPolicy: .user, fitSource: "swapUndo")
                    }
                }
                return outcome
            }
        }
        if sides.count > 1 {
            admit([a.window.windowID], toWorkspace: b.key.workspace)
            admit([b.window.windowID], toWorkspace: a.key.workspace)
            hyprLog(.notice, .tiling, "swap across screens: \(a.window.windowID)→ws\(b.key.workspace) "
                    + "\(b.window.windowID)→ws\(a.key.workspace)")
        }
        return accepted
    }

    private enum SwapJudgment {
        /// each side's tree as `LayoutFit` would write it, in side order
        case fits([BSPTree])
        case refused(CGWindowID)
    }

    /// Each side of a swap judged as its gate will judge it, with the user
    /// policy, before the glide and before any write. No AX.
    ///
    /// No in-place acceptance here: that needs the frames the pass reads.
    /// A swap's windows trade slots, so they rarely stand on the new layout
    /// already, and a refusal here costs nothing.
    ///
    /// `checkingParked` marks the press's retest. A tenant the window
    /// server lists outside `reach` (or its own screen's reach) is parked,
    /// and the gate would refuse that side after the glide, so it is
    /// refused here first.
    private func judgeSwapSides(_ sides: [SwapSide], quiet: Bool = false,
                                checkingParked: Bool = false, reach: CGRect? = nil) -> SwapJudgment {
        var trees: [BSPTree] = []
        let held = heldWindowIDsSource()
        for side in sides {
            let rect = layoutRect(for: side.key, screen: side.screen)
            if checkingParked {
                // the window that crossed from the other tree is a newcomer
                let incoming = Set(sides.filter { $0.tree !== side.tree }.map(\.window.windowID))
                var originals: [CGWindowID: CGRect] = [:]
                for window in side.tree.allWindows where !held.contains(window.windowID) {
                    if let frame = windowServerFrame(window.windowID) { originals[window.windowID] = frame }
                }
                if let parked = RollbackPlan.parkedIncumbents(
                    originalFrames: originals, newcomerIDs: incoming,
                    restorationFrame: reach ?? restorationRect(for: rect),
                    slack: FrameSizingConfiguration().aggregateSafetySlack).first {
                    hyprLog(.notice, .tiling, "layout fit: \(Self.fitScope(side.key)) source=swap verdict=refused"
                            + " conflict=\(parked) — a retest never writes a tenant parked or off screen")
                    return .refused(parked)
                }
            }
            let fit = FitGate(policy: .user, source: "swap", scope: Self.fitScope(side.key),
                              maxDepth: maxDepth(for: side.key))
            let verdict = quiet
                ? LayoutFit.judge(fitRequest(for: side.tree, in: rect, policy: .user, maxDepth: fit.maxDepth))
                : judgeFit(side.tree, in: rect, fit: fit)
            switch verdict {
            case let .fits(tree), let .reshaped(tree, _):
                trees.append(tree)
            case let .refused(conflict):
                return .refused(conflict)
            case let .cannotFit(drop, _):
                // the user policy never drops. if it ever did, refuse
                return .refused(drop.first ?? side.window.windowID)
            }
        }
        return .fits(trees)
    }

    /// Where a swap sends its windows, for the glide, before any pass reads
    /// or writes: each window from where it stands, as the window server
    /// lists it, or its slot before the swap, to the slot its pass will write
    /// first. No AX. Held windows are left out, as a pass leaves them.
    /// `fitted` is each side's judged tree, the one its gate writes.
    private func plannedSwapMoves(_ sides: [SwapSide], fitted: [BSPTree],
                                  before: [CGWindowID: CGRect]) -> [TeleportMove] {
        let held = heldWindowIDsSource()
        var originals: [CGWindowID: CGRect] = [:]
        var targets: [(CGWindowID, CGRect)] = []
        for (side, candidate) in zip(sides, fitted) {
            let rect = layoutRect(for: side.key, screen: side.screen)
            for (window, frame) in candidate.layout(in: rect, gap: gapSize, padding: outerPadding)
            where !held.contains(window.windowID) {
                targets.append((window.windowID, frame))
                originals[window.windowID] = windowServerFrame(window.windowID) ?? before[window.windowID]
            }
        }
        return TeleportPlanner.moves(originals: originals, targets: targets)
    }

    /// Split-direction toggle for `window`'s parent node. Returns the
    /// layout's outcome, so the key can say which window refused it.
    @discardableResult
    func toggleSplit(_ window: HyprWindow, onWorkspace workspace: Int,
                     screen: NSScreen) -> LayoutApplicationOutcome {
        let key = TilingKey(workspace: workspace, screen: screen)
        let t = tree(for: key)
        // the tree as it was before the press, for a parked follow-up
        return pressing([key]) { () -> LayoutApplicationOutcome in
            let rect = layoutRect(for: key, screen: screen)
            let snapshot = t.snapshot()
            t.toggleSplit(for: window, in: rect, gap: gapSize, padding: outerPadding)
            // judged before a generation starts: a refusal cancels nothing
            if case let .refused(conflict) = judgeUserKey(t, rect: rect, key: key, source: "toggleSplit") {
                t.restore(snapshot)
                return .refusedBeforeWriting(conflict: conflict)
            }
            let generation = beginLayoutGeneration()
            let outcome = retile(key: key, screen: screen, generation: generation,
                                 fitPolicy: .user, fitSource: "toggleSplit")
            if case .accepted = outcome { return outcome }
            if layoutGeneration == generation { t.restore(snapshot) }
            return outcome
        }
    }

    /// Resize the focused window by moving the nearest matching-axis split
    /// boundary in `direction`. Walks from the leaf upward to find the first
    /// ancestor whose split direction matches the resize axis, then shifts
    /// its `splitRatio` by `resizeStep` toward the arrow. Flags the ancestor
    /// `userSetRatio = true` so the adjustment survives retiles.
    ///
    /// Returns the layout's outcome, or nil when no split moved.
    @discardableResult
    func resizeInDirection(_ window: HyprWindow, direction: Direction,
                           onWorkspace workspace: Int, screen: NSScreen) -> LayoutApplicationOutcome? {
        let key = TilingKey(workspace: workspace, screen: screen)
        let t = tree(for: key)
        return pressing([key]) { () -> LayoutApplicationOutcome? in
            let rect = layoutRect(for: key, screen: screen)

            guard let leaf = t.root.find(window) else { return nil }
            let snapshot = t.snapshot()

            let axis: SplitDirection = (direction == .left || direction == .right) ? .horizontal : .vertical
            let positive = (direction == .right || direction == .down)

            var node = leaf
            var didResize = false
            var resized: (node: BSPNode, from: CGFloat, span: CGFloat)?
            while let parent = node.parent {
                guard let parentRect = t.rectForNode(parent, in: rect, gap: gapSize, padding: outerPadding) else {
                    node = parent
                    continue
                }
                guard parent.direction(for: parentRect) == axis else {
                    node = parent
                    continue
                }

                // move the split boundary in the arrow direction. ratio is the
                // left/top fraction, so right/down = +, left/up = -. position
                // independent: the focused window's edge on that axis follows
                // the arrow, growing or shrinking as geometry allows.
                let delta: CGFloat = positive ? TilingConfig.resizeStep : -TilingConfig.resizeStep
                let newRatio = min(max(parent.splitRatio + delta, TilingConfig.minRatio), TilingConfig.maxRatio)
                guard newRatio != parent.splitRatio else { break }
                resized = (parent, parent.splitRatio, axis == .horizontal ? parentRect.width : parentRect.height)
                parent.splitRatio = newRatio
                parent.userSetRatio = true
                didResize = true
                hyprLog(.debug, .tiling, "resizeDirection \(direction): ratio → \(String(format: "%.2f", newRatio))")
                break
            }

            guard didResize, let resized else { return nil }
            // judged before a generation starts: a refusal cancels nothing.
            // a resize into a known floor stops at the floor. one that cannot
            // fit, or whose split would move under a point the way the key
            // pressed (held by a floor, pushed back by one, or clamped), is
            // refused before writing, with the shake
            switch judgeUserKey(t, rect: rect, key: key, source: "resize") {
            case let .refused(conflict):
                t.restore(snapshot)
                return .refusedBeforeWriting(conflict: conflict)
            case let .fits(solved, probe):
                if let path = Self.path(to: resized.node, in: t.root),
                   resizeStalled(resized, at: path, axis: axis, toward: positive, solved: solved, in: rect) {
                    // the floor that holds the split, or the focused window when
                    // the press itself asked for less than a point
                    let conflict = splitHolder(at: path, axis: axis, toward: positive, probe: probe, in: rect)
                        ?? window.windowID
                    t.restore(snapshot)
                    hyprLog(.notice, .tiling, "layout fit: \(Self.fitScope(key)) source=resize verdict=refused"
                            + " conflict=\(conflict) — the split would flip or move under a point the way the key pressed")
                    return .refusedBeforeWriting(conflict: conflict)
                }
            }
            let generation = beginLayoutGeneration()
            let outcome = retile(key: key, screen: screen, generation: generation,
                                 fitPolicy: .user, fitSource: "resize")
            if case .accepted = outcome { return outcome }
            if layoutGeneration == generation { t.restore(snapshot) }
            return outcome
        }
    }

    private enum UserKeyJudgment {
        /// the tree the gate will write, and the probe it was judged from
        case fits(BSPTree, probe: BSPTree)
        case refused(CGWindowID)
    }

    /// A toggle's or resize's tree judged as its gate will judge it, on the
    /// ratios `retile` keeps, before any generation or write. Only a refusal
    /// logs here; a press that goes ahead gets its one line from the gate.
    ///
    /// No in-place acceptance: that needs the frames the pass reads. A
    /// toggle or resize changes the layout, so the windows don't stand on
    /// the new one already.
    ///
    /// A maximized member is judged at its tile slot, not the full frame:
    /// the tree has to hold it when the maximize ends.
    private func judgeUserKey(_ tree: BSPTree, rect: CGRect, key: TilingKey, source: String) -> UserKeyJudgment {
        primeMinimumSizes(tree.allWindows)
        let probe = tree.deepClone()
        probe.root.resetSplitRatios()
        let fit = FitGate(policy: .user, source: source, scope: Self.fitScope(key), maxDepth: maxDepth(for: key))
        switch judgeFit(probe, in: rect, fit: fit, refusalsOnly: true) {
        case let .fits(solved), let .reshaped(solved, _):
            return .fits(solved, probe: probe)
        case let .refused(conflict):
            return .refused(conflict)
        case let .cannotFit(drop, _):
            // the user policy never drops. if it ever did, refuse
            return .refused(drop.first ?? probe.allWindows.first?.windowID ?? 0)
        }
    }

    /// Whether the solved split flips its axis, or moves less than a point
    /// the way the key pressed: held by a floor, pushed back by one, or a
    /// press the clamp left under a point.
    private func resizeStalled(_ resized: (node: BSPNode, from: CGFloat, span: CGFloat), at path: [Bool],
                               axis: SplitDirection, toward positive: Bool,
                               solved: BSPTree, in rect: CGRect) -> Bool {
        guard let node = Self.node(at: path, in: solved.root) else { return false }
        // a resize never flips the split it moves
        if let nodeRect = solved.rectForNode(node, in: rect, gap: gapSize, padding: outerPadding),
           node.direction(for: nodeRect) != axis { return true }
        let moved = (node.splitRatio - resized.from) * resized.span
        return (positive ? moved : -moved) < 1
    }
    /// left-or-right steps from `root` down to `node`
    private static func path(to node: BSPNode, in root: BSPNode) -> [Bool]? {
        var steps: [Bool] = []
        var current = node
        while let parent = current.parent {
            steps.append(parent.left === current)
            current = parent
        }
        return current === root ? steps.reversed() : nil
    }

    private static func node(at path: [Bool], in root: BSPNode) -> BSPNode? {
        path.reduce(Optional(root)) { node, left in left ? node?.left : node?.right }
    }

    /// The window whose evidence floor holds the resized split: furthest
    /// over its slot on the pressed axis, on the side the press shrinks,
    /// with the requested ratio. nil when none is over.
    private func splitHolder(at path: [Bool], axis: SplitDirection, toward positive: Bool,
                             probe: BSPTree, in rect: CGRect) -> CGWindowID? {
        guard let node = Self.node(at: path, in: probe.root),
              let shrinking = positive ? node.right : node.left else { return nil }
        let candidates = Set(shrinking.allWindows().map(\.windowID))
        let slack = TilingConfig.minSizeConflictSlackPx
        var worst: (id: CGWindowID, by: CGFloat)?
        for (window, slot) in probe.layout(in: rect, gap: gapSize, padding: outerPadding)
        where candidates.contains(window.windowID) {
            let floor = fitFloor(window)
            guard floor.isEvidence else { continue }
            let by = axis == .horizontal
                ? floor.size.width - slack - slot.width
                : floor.size.height - slack - slot.height
            if by > 0, by > (worst?.by ?? 0) { worst = (window.windowID, by) }
        }
        return worst?.id
    }

    /// What an explicit user request should expect from `(workspace, screen)`.
    ///
    /// Judges the whole tree the pass would build: the window placed as the
    /// pass places it (`projectedInsert`), then `LayoutFit` with the user
    /// policy, the incumbents' floors included. If that refuses, it judges
    /// again with every learned bound for the incoming window and the
    /// destination's tenants set aside, on the same tree and under the same
    /// structural rules. A refusal the second check
    /// does not repeat was a refusal by memory alone, and one attempt would
    /// say whether that memory is still true. A refusal it does repeat is
    /// real, and the facts reported are the ones that survived the bypass.
    ///
    /// A hidden destination's tenants are set aside too. Its retest waits
    /// for the reveal, which writes those tenants on screen anyway.
    ///
    /// The facts are the leaf search's refusals, which name the tenant and
    /// the slot, plus the whole tree's own refusal when the leaf search
    /// found room.
    ///
    /// No AX write and no layout happen here, and the bypass lasts exactly as
    /// long as the second check. Two things are not read-only: priming can pick up a window's
    /// `AXMinimumSize` as a new `seeded` entry, and asking about a workspace
    /// that has no tree yet creates an empty one. Neither touches an
    /// `observed` bound, which is what a revalidation is about.
    func admissionOutlook(_ window: HyprWindow, onWorkspace workspace: Int,
                          screen: NSScreen) -> AdmissionOutlook {
        let key = TilingKey(workspace: workspace, screen: screen)
        let t = tree(for: key)
        if t.root.isEmpty {
            logOutlook([], incoming: window.windowID, workspace: workspace, verdict: "fits")
            return .fits
        }
        var toPrime = t.allWindows
        toPrime.append(window)
        primeMinimumSizes(toPrime)
        let rect = layoutRect(for: key, screen: screen)
        let depth = maxDepth(for: screen)

        func check(_ refusals: inout [FitRefusal]) -> Bool {
            guard let whole = wholeTreeRefusal(window, joining: t, maxDepth: depth, rect: rect, key: key) else {
                return true
            }
            var leaves: [FitRefusal] = []
            let found = fittingLeaf(for: window, in: t, maxDepth: depth, rect: rect,
                                    noting: { leaves.append(self.refusal($0, incoming: window)) })
            refusals += leaves
            if found != nil || leaves.isEmpty { refusals.append(whole) }
            return false
        }
        var honoured: [FitRefusal] = []
        if withoutMinimaBypass({ check(&honoured) }) {
            logOutlook([], incoming: window.windowID, workspace: workspace, verdict: "fits")
            return .fits
        }

        var bypassed: [FitRefusal] = []
        let bypass = revalidationBypass(incoming: [window.windowID], key: key)
        if withMinimaBypass(bypass, { check(&bypassed) }) {
            logOutlook(honoured, incoming: window.windowID, workspace: workspace, verdict: "revalidatable")
            return .revalidatable(honoured)
        }
        logOutlook(bypassed, incoming: window.windowID, workspace: workspace, verdict: "refused")
        return .refused(bypassed)
    }

    /// `window` inserted into a copy of `tree` as the membership pass
    /// inserts it: ratios reset, the focused tile split first (#79), smart
    /// insert's leaf checks. nil when no leaf takes it. The tree itself
    /// when it already holds the window. Float→tile inserts the same way
    /// (`forceInsertWindow`), so both outlooks judge what gets written.
    private func projectedInsert(_ window: HyprWindow, into tree: BSPTree,
                                 maxDepth: Int, rect: CGRect,
                                 skippingTenants: Set<CGWindowID> = []) -> BSPTree? {
        let probe = tree.deepClone()
        guard !probe.contains(window) else { return probe }
        probe.dropAutomaticSplitOverrides(ifTurnedTo: rect)
        probe.root.resetSplitRatios()
        guard smartInsertFitting(window, into: probe, maxDepth: maxDepth, rect: rect,
                                 skippingTenants: skippingTenants,
                                 splitting: splitTarget(in: probe)) else { return nil }
        probe.root.resetSplitRatios()
        return probe
    }

    /// The refusal of the whole tree `window` would make in `tree`, judged
    /// with the user policy, or nil when it fits. A failed insert refuses
    /// too. The facts read the memory, never the bypass, as `refusal`
    /// does: a bound set aside for the check is still why the first one
    /// said no. A refusal with no bound behind it is structural.
    private func wholeTreeRefusal(_ window: HyprWindow, joining tree: BSPTree, maxDepth: Int,
                                  rect: CGRect, key: TilingKey) -> FitRefusal? {
        let incomingMinimum = withoutMinimaBypass { minimumSize(for: window) }
        guard let probe = projectedInsert(window, into: tree, maxDepth: maxDepth, rect: rect) else {
            return FitRefusal(incoming: window.windowID, tenant: nil, slot: .zero,
                              incomingMinimum: incomingMinimum, tenantMinimum: .zero,
                              axis: "insert", source: .structural)
        }
        let conflict: CGWindowID
        switch LayoutFit.judge(fitRequest(for: probe, in: rect, policy: .user, maxDepth: maxDepth)) {
        case .fits, .reshaped:
            return nil
        case let .refused(id):
            conflict = id
        case let .cannotFit(drop, _):
            // the user policy never drops. if it ever did, refuse
            conflict = drop.first ?? window.windowID
        }
        let slot = probe.layout(in: rect, gap: gapSize, padding: outerPadding)
            .first { $0.0.windowID == conflict }?.1.size ?? .zero
        let tenant = conflict == window.windowID ? nil : conflict
        let floor = withoutMinimaBypass {
            probe.allWindows.first { $0.windowID == conflict }.map { minimumSize(for: $0) } ?? .zero
        }
        let slack = LayoutFit.slack
        let source: FitRefusal.Source
        switch floor == .zero ? nil : minSizes.entry(for: conflict)?.provenance ?? .seeded {
        case .observed?: source = .learned
        case .appHint?: source = .appHint
        case .seeded?: source = .seeded
        case nil: source = .structural
        }
        return FitRefusal(incoming: window.windowID, tenant: tenant, slot: slot,
                          incomingMinimum: incomingMinimum,
                          tenantMinimum: tenant == nil ? .zero : floor,
                          axis: FrameReadbackPoller.axis(width: floor.width > slot.width + slack,
                                                         height: floor.height > slot.height + slack),
                          source: source)
    }

    /// Attach provenance to one slot's geometric refusal.
    ///
    /// The memory is read directly, never through the bypass: a bound that is
    /// being ignored for the duration of a check is still the reason the
    /// first check said no. A minimum of zero on the refusing side
    /// contributes nothing, so a slot too small for the gap alone reads as
    /// structural rather than blaming a bound that is not there.
    ///
    /// A nonzero bound with no entry behind it came from the window's own
    /// `AXMinimumSize` mirror, which the memory reads when it holds nothing.
    /// Priming refused that value — at or above `usableMinSizeMaxPx`, or not
    /// finite — and kept no entry for it, but the fit check still honoured
    /// it. It is a hint nothing has tested, so it reads as seeded; calling it
    /// structural would hide an app-declared minimum behind the geometry.
    private func refusal(_ slot: LayoutEngine.SlotRefusal, incoming: HyprWindow) -> FitRefusal {
        var source = FitRefusal.Source.structural
        if !slot.depthExhausted {
            var provenances: [MinSizeProvenance] = []
            if slot.incomingMinimum != .zero {
                provenances.append(minSizes.entry(for: incoming.windowID)?.provenance ?? .seeded)
            }
            if slot.tenantMinimum != .zero, let tenant = slot.tenantID {
                provenances.append(minSizes.entry(for: tenant)?.provenance ?? .seeded)
            }
            if provenances.contains(.observed) {
                source = .learned
            } else if provenances.contains(.appHint) {
                source = .appHint
            } else if provenances.contains(.seeded) {
                source = .seeded
            }
        }
        return FitRefusal(incoming: incoming.windowID, tenant: slot.tenantID, slot: slot.slot,
                          incomingMinimum: slot.incomingMinimum, tenantMinimum: slot.tenantMinimum,
                          axis: slot.axis, source: source)
    }

    private func logOutlook(_ refusals: [FitRefusal], incoming: CGWindowID,
                            workspace: Int, verdict: String) {
        for r in refusals {
            hyprLog(.notice, .tiling, "fit refusal: incoming=\(r.incoming) ws\(workspace)"
                    + " tenant=\(r.tenant.map(String.init) ?? "none") slot=\(Self.sizeText(r.slot))"
                    + " needIncoming=\(Self.sizeText(r.incomingMinimum))"
                    + " needTenant=\(Self.sizeText(r.tenantMinimum))"
                    + " axis=\(r.axis) source=\(r.source.rawValue)")
        }
        hyprLog(.notice, .tiling, "fit outlook: incoming=\(incoming) ws\(workspace)"
                + " verdict=\(verdict) refusals=\(refusals.count)")
    }

    private static func sizeText(_ size: CGSize) -> String {
        String(format: "%gx%g", Double(size.width), Double(size.height))
    }

    /// Run `body` with every observed bound ignored for `incoming` and for
    /// whoever currently holds `key`'s tree.
    ///
    /// Widening it to the incumbents is the point: the bound that refuses an
    /// incoming window is usually the tenant's, not its own — Safari 21611
    /// refused while 26016 was the window trying to get in. The map is
    /// rebuilt per call and dropped on the way out, so nothing outlives the
    /// one check or the one attempt it wraps.
    private func withRevalidationBypass<T>(incoming: Set<CGWindowID>, key: TilingKey,
                                           _ body: () -> T) -> T {
        withMinimaBypass(revalidationBypass(incoming: incoming, key: key), body)
    }

    /// The windows the walk could not hand over although the window server
    /// still shows them: the ones their app did not answer for, and the
    /// ones off the screen their app still lists. Wired by `WindowManager`
    /// to discovery and the walk. Every pass asks it, so no caller of the
    /// engine can forget the hold: a pass that ran over a fresh walk
    /// without it dropped the held member from its tree, grew the
    /// neighbour over its slot, and put it back somewhere else when it
    /// read again.
    var heldWindowIDsSource: () -> Set<CGWindowID> = { [] }

    /// Whether a member is in native full screen (green button, Ctrl-Cmd-F,
    /// Split View), nil when its app could not say in time. Wired by
    /// `WindowManager` to `AXFullScreen`.
    var isInNativeFullScreen: (HyprWindow) -> Bool? = { _ in false }

    /// The window HyprMac last focused, as the tile a new window splits.
    /// Wired by `WindowManager` to the focus record. nil splits by the
    /// right-to-left walk alone (see `splitTarget(in:)`).
    var splitTargetSource: () -> CGWindowID? = { nil }

    /// Where a newcomer HyprMac sent to the cursor's monitor stood when it
    /// opened, so a refused pass rolls it back to that screen instead of
    /// leaving it where the candidate put it. Wired by `WindowManager` to
    /// the discovery pass under way. nil for every other window.
    var newcomerOriginSource: (CGWindowID) -> CGRect? = { _ in nil }

    /// The held members of the pass under way: named by the source and
    /// absent from the list the pass was given. One the list carries is
    /// back, and not held. They keep their leaves, so the other members
    /// keep their slots, and no frame is written to them. A pass given no
    /// list holds what the source names in its tree (`applyTrackedLayout`).
    /// nil outside a pass.
    private var passHeldIDs: Set<CGWindowID>?
    /// set by `keepingPreShape`. no production pass sets it since moves got
    /// their own judge; tests use it to reach the old pre-shape pass
    private var passKeepsPreShape = false

    /// Run `body` with every verified pass inside it keeping the old
    /// pre-shape: no judge, no newcomer drop before writing, no re-ask.
    /// Tests only: every production pass is judged, except the one-window
    /// passes that pass `keepsPreShape` themselves.
    var isKeepingPreShape: Bool { passKeepsPreShape }

    func keepingPreShape<T>(_ body: () -> T) -> T {
        let previous = passKeepsPreShape
        passKeepsPreShape = true
        defer { passKeepsPreShape = previous }
        return body()
    }

    /// A pass that sets learned floors aside to ask the screen once more.
    enum Retest {
        /// a key the user pressed: a move onto a visible workspace, a swap,
        /// a float→tile. user policy. a tenant parked off the screen refuses
        /// it before anything is written
        case press
        /// a parked move's marker spent on its reveal, or a restore's batch
        /// move onto a visible workspace. automatic policy. the reveal
        /// writes its tenants on screen anyway, so their floors are set
        /// aside too, and a refused rollback goes to the parked follow-up
        case automatic
    }

    /// set by `retesting` for the passes of one retest
    private var passRetest: Retest?
    var currentRetest: Retest? { passRetest }

    private func retesting<T>(_ kind: Retest, _ body: () -> T) -> T {
        let previous = passRetest
        passRetest = kind
        defer { passRetest = previous }
        return body()
    }

    /// each pressed key's tree as it stood before the press changed it,
    /// set by `pressing`
    private var pressTrees: [TilingKey: BSPTree] = [:]
    /// the keys a user action owns, set by `pressing`
    private var pressedKeys: Set<TilingKey> = []

    /// Runs a user action (a toggle, a resize, a swap, a move onto a
    /// visible workspace) on `keys`. The action decides the policy and owns
    /// the drops, end to end: every pass on those keys uses the user
    /// policy, a copy of each tree is taken first for the parked follow-up
    /// to write back, and what the passes left out is routed once the
    /// action has put its trees back.
    private func pressing<T>(_ keys: [TilingKey], _ body: () -> T) -> T {
        let previous = pressTrees, previousKeys = pressedKeys
        for key in keys where pressTrees[key] == nil {
            pressTrees[key] = trees[key]?.deepClone()
        }
        pressedKeys.formUnion(keys)
        let owns = pressDrops == nil
        if owns { pressDrops = [] }
        defer {
            if owns {
                routePressDrops()
                pressDrops = nil
            }
            pressTrees = previous
            pressedKeys = previousKeys
        }
        return body()
    }

    /// The tree a user-policy pass on `key` goes back to: the copy
    /// `pressing` took, or the live tree when the pass lays out another
    /// (a float→tile's candidate, a move's retest). nil when the live tree
    /// is the one being laid out and nothing was copied. An empty tree for
    /// a key that had none.
    private func preActionTree(for key: TilingKey, laying tree: BSPTree) -> BSPTree? {
        if let copy = pressTrees[key] { return copy.deepClone() }
        guard let live = trees[key] else { return BSPTree() }
        return live === tree ? nil : live.deepClone()
    }
    /// One maximized window per key. Not saved: a restart re-tiles.
    private var maximized: [TilingKey: CGWindowID] = [:] {
        didSet {
            for key in oldValue.keys where maximized[key] == nil { noteMaximizeChange(key, isOn: false) }
            for key in maximized.keys where oldValue[key] == nil { noteMaximizeChange(key, isOn: true) }
        }
    }
    /// Every start and end of a maximize, whatever caused it. The screen is
    /// nil when its display is gone.
    var onMaximizeChanged: (_ workspace: Int, _ screen: NSScreen?, _ isOn: Bool) -> Void = { _, _, _ in }
    /// The focus glide listens here during one press. A pass's moves go
    /// out right before its first write. Watching only: nothing set here
    /// touches a tree or a frame.
    var onTeleportWillWrite: (([TeleportMove]) -> Void)?
    /// Where the window server draws a window, with no app asked. Wired by
    /// `WindowManager` to the window list; the swap's glide starts from it.
    var windowServerFrame: (CGWindowID) -> CGRect? = { _ in nil }
    /// The maximized window while `applyTrackedLayout` runs the tree's pass.
    private var passMaximizedID: CGWindowID?
    private var heldWindowIDs: Set<CGWindowID> { passHeldIDs ?? [] }
    /// The members of the verified layout under way that are in native
    /// full screen. Not a hold: the walk reads them, and no poll releases
    /// them into a retile.
    private var passFullScreenIDs: Set<CGWindowID> = []

    private func passHold(for windows: [HyprWindow]) -> Set<CGWindowID> {
        heldWindowIDsSource().subtracting(windows.map(\.windowID))
    }

    /// Held members per key, so the poll that reads them again can ask for
    /// the retile that gives them their frames.
    private var heldByKey: [TilingKey: Set<CGWindowID>] = [:]

    /// The held members among `readable`, dropped from the record. The
    /// caller retiles their keys; a retile that already ran this cycle wrote
    /// them, so there is nothing to do for it beyond forgetting the hold.
    func releaseHeldWindows(readable: Set<CGWindowID>) -> Set<CGWindowID> {
        var released: Set<CGWindowID> = []
        for (key, held) in heldByKey {
            let back = held.intersection(readable)
            guard !back.isEmpty else { continue }
            released.formUnion(back)
            let rest = held.subtracting(back)
            if rest.isEmpty { heldByKey.removeValue(forKey: key) } else { heldByKey[key] = rest }
        }
        return released
    }

    /// The held members of `workspace`'s trees: kept in their leaves, no
    /// frame written yet. A switch retries their apps until one answers.
    func heldMembers(onWorkspace workspace: Int) -> Set<CGWindowID> {
        heldByKey.filter { $0.key.workspace == workspace }.values.reduce(into: []) { $0.formUnion($1) }
    }

    private func forgetHeld(_ windowID: CGWindowID) {
        for (key, held) in heldByKey where held.contains(windowID) {
            let rest = held.subtracting([windowID])
            if rest.isEmpty { heldByKey.removeValue(forKey: key) } else { heldByKey[key] = rest }
        }
    }

    /// The targets of a pass without its held members: their leaves stay
    /// reserved, their frames are not written.
    /// Windows a pass neither reads nor writes: the held ones, the ones in
    /// native full screen, and the maximized one, which `applyTrackedLayout`
    /// writes on its own.
    private var unwrittenWindowIDs: Set<CGWindowID> {
        let unwritten = heldWindowIDs.union(passFullScreenIDs)
        guard let passMaximizedID else { return unwritten }
        return unwritten.union([passMaximizedID])
    }

    private func writable(_ layouts: [(HyprWindow, CGRect)]) -> [(HyprWindow, CGRect)] {
        let kept = unwrittenWindowIDs.isEmpty ? layouts : layouts.filter { !unwrittenWindowIDs.contains($0.0.windowID) }
        return withoutFitDrops(kept)
    }

    /// A belt: a window this pass dropped for fit is never written. The
    /// commit point takes it out of every tree the attempt lays out, so
    /// reaching here with one is a bug.
    private func withoutFitDrops(_ layouts: [(HyprWindow, CGRect)]) -> [(HyprWindow, CGRect)] {
        guard !passFitDrops.isEmpty else { return layouts }
        let caught = layouts.filter { passFitDrops.contains($0.0.windowID) }.map(\.0.windowID)
        guard !caught.isEmpty else { return layouts }
        hyprLog(.fault, .tiling, "layout write of a fit drop refused: ids=\(caught.sorted())"
                + " — dropped for fit this pass, yet a layout still held them")
        assertionFailure("layout holds a window dropped for fit: \(caught.sorted())")
        return layouts.filter { !passFitDrops.contains($0.0.windowID) }
    }

    /// Where a member sat when discovery took it out of its tree: the
    /// member it shared a split with, the side it was on, and the split's
    /// axis and ratio. A window that leaves for a poll or two, minimized,
    /// hidden with its app, or unread, goes back beside that member instead
    /// of wherever dwindle finds room.
    private struct SlotMemory {
        let key: TilingKey
        /// the windows of the subtree it shared the split with
        let besideIDs: Set<CGWindowID>
        let wasLeft: Bool
        let direction: SplitDirection?
        /// whether the axis was smart insert's pin, not the user's togglesplit
        let directionIsAutomatic: Bool
        let ratio: CGFloat
        let userSet: Bool

        func naming(_ new: CGWindowID, insteadOf old: CGWindowID) -> SlotMemory {
            SlotMemory(key: key, besideIDs: besideIDs.subtracting([old]).union([new]), wasLeft: wasLeft,
                       direction: direction, directionIsAutomatic: directionIsAutomatic,
                       ratio: ratio, userSet: userSet)
        }
    }

    private var slotMemory: [CGWindowID: SlotMemory] = [:]

    private func rememberSlot(of window: HyprWindow, in tree: BSPTree, key: TilingKey) {
        slotMemory.removeValue(forKey: window.windowID)
        guard let node = tree.root.find(window), let parent = node.parent else { return }
        let wasLeft = parent.left === node
        guard let sibling = wasLeft ? parent.right : parent.left else { return }
        let besideIDs = Set(sibling.allWindows().map(\.windowID))
        guard !besideIDs.isEmpty else { return }
        slotMemory[window.windowID] = SlotMemory(key: key, besideIDs: besideIDs, wasLeft: wasLeft,
                                                 direction: parent.splitOverride,
                                                 directionIsAutomatic: parent.splitOverrideIsAutomatic,
                                                 ratio: parent.splitRatio, userSet: parent.userSetRatio)
    }

    /// Drop only the remembered slot of `windowID`, so its next insert is a
    /// smart insert like a new window's. For a window that came back after
    /// a verified close; its minimums and admission stay.
    func forgetRememberedSlot(_ windowID: CGWindowID) {
        // back after a verified close: a reused id starts clean
        FrameSuspects.shared.forget(windowID: windowID)
        guard slotMemory.removeValue(forKey: windowID) != nil else { return }
        hyprLog(.debug, .tiling, "slot forgotten: \(windowID) reopened after a close")
    }

    /// Put `window` back beside the subtree it left, when those windows
    /// still form one in this tree, with depth and room for the pair. The
    /// memory is spent once its neighbours are in the tree, whatever the
    /// outcome, and by a memory for another key. While the neighbours are
    /// not in the tree it is kept: a window that left together with its
    /// neighbour tries again once the neighbour is back in.
    private func restoreRememberedSlot(for window: HyprWindow, in tree: BSPTree,
                                       key: TilingKey, rect: CGRect, maxDepth: Int) -> Bool {
        guard let memory = slotMemory[window.windowID] else { return false }
        guard memory.key == key else {
            slotMemory.removeValue(forKey: window.windowID)
            return false
        }
        guard let target = tree.node(holdingExactly: memory.besideIDs) else { return false }
        slotMemory.removeValue(forKey: window.windowID)
        guard let deepest = target.allLeavesRightToLeft().map(\.depth).max(), deepest < maxDepth,
              let targetRect = tree.rectForNode(target, in: rect, gap: gapSize, padding: outerPadding)
        else { return false }
        let direction = memory.direction ?? target.direction(for: targetRect)
        // a minimum learned since it left can make the old pair impossible.
        // a subtree is judged by the largest minimum among its members
        let tenantMinimum = target.allWindows().map { minimumSize(for: $0) }.reduce(CGSize.zero) {
            CGSize(width: max($0.width, $1.width), height: max($0.height, $1.height))
        }
        guard layoutEngine.pairFit(tenantMinimum, minimumSize(for: window),
                                   in: targetRect, dir: direction).fits else { return false }
        tree.insert(window, beside: target, onLeft: memory.wasLeft, direction: direction,
                    automatic: memory.direction == nil || memory.directionIsAutomatic,
                    ratio: memory.ratio, userSet: memory.userSet)
        hyprLog(.notice, .tiling, "slot restored: \(window.windowID) back beside "
                + "\(memory.besideIDs.sorted()) on ws\(key.workspace)")
        return true
    }

    private func withMinimaBypass<T>(_ bypass: [CGWindowID: UInt64],
                                     _ body: () -> T) -> T {
        let previous = minimaBypass
        minimaBypass = bypass
        defer { minimaBypass = previous }
        return body()
    }

    /// Run `body` with no bypass at all, whatever pass it is nested in. For
    /// the decisions that belong to some other window than the one being
    /// revalidated.
    private func withoutMinimaBypass<T>(_ body: () -> T) -> T {
        let previous = minimaBypass
        minimaBypass = nil
        defer { minimaBypass = previous }
        return body()
    }

    private func revalidationBypass(incoming: Set<CGWindowID>, key: TilingKey) -> [CGWindowID: UInt64] {
        var bypass: [CGWindowID: UInt64] = [:]
        for id in incoming { bypass[id] = Self.revalidationBypassBefore }
        for window in trees[key]?.allWindows ?? [] {
            bypass[window.windowID] = Self.revalidationBypassBefore
        }
        return bypass
    }

    /// One explicit-request admission attempt for `(workspace, screen)` with
    /// every learned bound for `incoming` and for the destination's tenants
    /// set aside.
    ///
    /// Otherwise an ordinary tiling pass: fresh generation, private
    /// candidate, same publication gate, same reconcile path. An accepted
    /// layout lowers the bounds it disproved; a refused one publishes nothing
    /// and changes the memory only through the guarded learning path — a
    /// window that really refused its slot under the readback guards raises
    /// its own entry, which is fresh evidence rather than the bound this pass
    /// set aside. Nothing here clears an entry.
    ///
    /// `restorationReach` widens the rect a rollback is allowed to write
    /// into. A window being moved from another screen is still standing on
    /// that screen when the attempt captures it. Without the reach the
    /// rollback puts the incumbents back but leaves that newcomer where the
    /// candidate put it, which is right once the move has reassigned it and
    /// wrong for a caller that has not: the window would stand on a screen
    /// its workspace is not on. Pass the screen the newcomer is coming from
    /// and the rollback takes it home too.
    ///
    /// `retest` says whose retest this is. `.press` is a user's move: user
    /// policy, and a parked tenant refuses it before anything is written.
    /// `.automatic` is a marker's retest on reveal or a restore's batch
    /// move: automatic policy, every tenant's floor set aside.
    @discardableResult
    func revalidateAdmission(_ windows: [HyprWindow], incoming: Set<CGWindowID>,
                             onWorkspace workspace: Int, screen: NSScreen,
                             restorationReach: CGRect? = nil,
                             retest: Retest = .automatic) -> AdmissionResult {
        let previousHold = passHeldIDs
        passHeldIDs = passHold(for: windows)
        defer { passHeldIDs = previousHold }
        let key = TilingKey(workspace: workspace, screen: screen)
        let bypass = revalidationBypass(incoming: incoming, key: key)
        hyprLog(.notice, .tiling, "minima revalidation attempt: ws\(workspace)"
                + " incoming=[\(incoming.sorted().map(String.init).joined(separator: ", "))]"
                + " bypassing=[\(bypass.keys.sorted().map(String.init).joined(separator: ", "))]")
        // the judge sees no floor for the bypassed windows, so the screen
        // decides: one visible write, rolled back when refused
        return retesting(retest) {
            retryAdmission(windows, onWorkspace: workspace, screen: screen,
                           bypassingMinimaBefore: bypass,
                           restorationReach: restorationReach)
        }
    }

    /// A user's move onto a visible workspace whose outlook admits it: one
    /// ordinary pass on the destination, before anything about the source
    /// changes, under the move's own policy. The destination is a key the
    /// action owns (`pressing`), so the pass, its re-ask and its follow-ups
    /// use the user policy: no user pin flips, nothing is dropped at the
    /// gate, and a refusal puts the window back on `restorationReach` for
    /// the caller to shake. A batch move (a restore, a relaunch handoff) is
    /// not a press and stays automatic.
    @discardableResult
    func admitByPress(_ windows: [HyprWindow], onWorkspace workspace: Int, screen: NSScreen,
                      restorationReach: CGRect? = nil) -> AdmissionResult {
        pressing([TilingKey(workspace: workspace, screen: screen)]) {
            tileWindows(windows, onWorkspace: workspace, screen: screen, alsoRestoringWithin: restorationReach)
        }
    }

    /// Verify a private one-window destination tree while leaving source and
    /// destination membership untouched. `sourceWindows` are captured in the
    /// same generation so a later abort can restore every frame exactly.
    func prepareSoleWindowTransfer(_ window: HyprWindow, sourceWindows: [HyprWindow],
                                   fromWorkspace sourceWorkspace: Int,
                                   toWorkspace workspace: Int, screen: NSScreen,
                                   restorationReach: CGRect)
        -> SoleWindowTransferResult {
        let generation = beginLayoutGeneration()
        let captured = readbackPoller.captureFrames(sourceWindows, generation: generation)
        guard case .accepted = captured.verdict,
              captured.actualFrames.count == sourceWindows.count,
              let moverOriginal = captured.actualFrames[window.windowID] else {
            return .refusedRestored(captured.verdict.failure ?? .windowUnavailable(window.windowID))
        }
        let candidate = BSPTree()
        primeMinimumSizes([window])
        let key = TilingKey(workspace: workspace, screen: screen)
        let outcome: LayoutApplicationOutcome? = withRevalidationBypass(
            incoming: [window.windowID], key: key
        ) {
            guard smartInsertFitting(window, into: candidate, maxDepth: maxDepth(for: screen),
                                     rect: layoutRect(for: key, screen: screen)) else { return nil }
            return applyVerifiedLayout(
                candidate, in: layoutRect(for: key, screen: screen), generation: generation,
                originalFrames: [window.windowID: moverOriginal],
                restorationUsableFrame: restorationReach, keepsPreShape: true)
        }
        guard let outcome else { return .refusedRestored(.noFittingSlot(window.windowID)) }
        switch outcome {
        case .accepted where layoutGeneration == generation:
            return .prepared(PreparedSoleWindowTransfer(
                generation: generation, workspace: workspace, screen: screen,
                candidate: candidate, originals: captured.actualFrames, windows: sourceWindows,
                restorationReach: restorationReach))
        case let .rejectedRestored(reason, _, _):
            return .refusedRestored(reason)
        case let .refusedBeforeWriting(conflict):
            return .refusedRestored(.noFittingSlot(conflict))
        case let .degraded(reason, _, _, _, progress):
            if !progress.possiblyWritten.isEmpty {
                markWorkspaceGeometryUnverified(
                    sourceWorkspace, screen: screen,
                    windowIDs: Set(sourceWindows.map(\.windowID)))
            }
            return .degraded(reason)
        case .accepted:
            markWorkspaceGeometryUnverified(
                sourceWorkspace, screen: screen,
                windowIDs: Set(sourceWindows.map(\.windowID)))
            return .degraded(.superseded)
        }
    }

    func markWorkspaceGeometryUnverified(_ workspace: Int, screen: NSScreen,
                                         windowIDs: Set<CGWindowID>) {
        let key = TilingKey(workspace: workspace, screen: screen)
        ledger.mark(key, windowIDs: windowIDs, insertedIDs: [], restored: false)
    }

    func commitPreparedSoleWindowTransfer(_ prepared: PreparedSoleWindowTransfer) -> Bool {
        guard layoutGeneration == prepared.generation else { return false }
        let key = TilingKey(workspace: prepared.workspace, screen: prepared.screen)
        guard trees[key]?.allWindows.isEmpty ?? true else { return false }
        trees[key] = prepared.candidate
        admittedWindowIDs[prepared.workspace] = []
        admit(prepared.candidate.allWindows.map(\.windowID), toWorkspace: prepared.workspace)
        clearLayoutMarks(key)
        return true
    }

    func parkPreparedSourceWindows(_ prepared: PreparedSoleWindowTransfer,
                                   excluding windowID: CGWindowID, at position: CGPoint,
                                   displayFrames: [CGRect]) -> SoleWindowParkingResult {
        guard layoutGeneration == prepared.generation else { return .degraded(.superseded) }
        let windows = prepared.windows.filter { $0.windowID != windowID }
        let byID = Dictionary(windows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        let isCurrent = { [weak self] in self?.layoutGeneration == prepared.generation }
        let attempt = ParkAttempt(io: frameSizingIOFactory(byID) { [weak self] in self?.layoutGeneration ?? .max },
                                  isCurrent: isCurrent)
        return attempt.run(windowIDs: windows.map(\.windowID), originals: prepared.originals,
                           at: position, displayFrames: displayFrames)
    }

    func capturedFrame(for windowID: CGWindowID,
                       in prepared: PreparedSoleWindowTransfer) -> CGRect? {
        prepared.originals[windowID]
    }

    func restorePreparedSoleWindowTransfer(_ prepared: PreparedSoleWindowTransfer)
        -> SoleWindowTransferRestoration {
        guard layoutGeneration == prepared.generation else { return .degraded(.superseded) }
        let layouts = prepared.windows.compactMap { window in
            prepared.originals[window.windowID].map { (window, $0) }
        }
        let result = readbackPoller.applyRestoration(
            layouts, usableFrame: prepared.restorationReach,
            gap: gapSize, generation: prepared.generation)
        if case .accepted = result.verdict { return .restored }
        return .degraded(result.verdict.failure ?? .attemptsExhausted)
    }

    /// Remove membership without writing frames. Used by an atomic workspace
    /// transfer: the source is about to be hidden, so visually retiling it
    /// would add a second layout between verification and the switch.
    func removeWindowMembershipOnly(_ window: HyprWindow, fromWorkspace workspace: Int) {
        admittedWindowIDs[workspace]?.remove(window.windowID)
        forgetHeld(window.windowID)
        for (key, tree) in trees where key.workspace == workspace && tree.contains(window) {
            tree.remove(window)
            tree.root.pruneEmptyNodes()
            tree.root.resetSplitRatios()
            ledger.noteVacated(key)
            if tree.allWindows.isEmpty {
                dropTree(key)
            }
        }
    }

    /// A capacity probe for the workspace fit checks. It answers on the
    /// memory as it stands, never on a bypass belonging to whatever pass it
    /// was called from.
    func canFitWindows(_ windows: [HyprWindow], onWorkspace workspace: Int, screen: NSScreen) -> Bool {
        let previousHold = passHeldIDs
        passHeldIDs = passHold(for: windows)
        defer { passHeldIDs = previousHold }
        return withoutMinimaBypass { fitWindows(windows, onWorkspace: workspace, screen: screen) }
    }

    /// `admissionOutlook` for a whole projected membership. `windows` is
    /// everything the workspace would tile once a batch lands, `incoming`
    /// the ones arriving. Windows leaving drop out of the candidate first,
    /// so a full workspace trading one window for another still fits. The
    /// verdict carries no refusal facts; a batch only needs the verdict.
    func projectedAdmissionOutlook(_ windows: [HyprWindow], incoming: Set<CGWindowID>,
                                   onWorkspace workspace: Int, screen: NSScreen) -> AdmissionOutlook {
        let previousHold = passHeldIDs
        passHeldIDs = passHold(for: windows)
        defer { passHeldIDs = previousHold }
        if canFitWindows(windows, onWorkspace: workspace, screen: screen) { return .fits }
        let key = TilingKey(workspace: workspace, screen: screen)
        let bypassed = withRevalidationBypass(incoming: incoming, key: key) {
            fitWindows(windows, onWorkspace: workspace, screen: screen)
        }
        return bypassed ? .revalidatable([]) : .refused([])
    }

    private func fitWindows(_ windows: [HyprWindow], onWorkspace workspace: Int, screen: NSScreen) -> Bool {
        let ids = Set(windows.map(\.windowID))
        guard ids.count == windows.count else { return false }
        let key = TilingKey(workspace: workspace, screen: screen)
        let candidate = trees[key]?.deepClone() ?? BSPTree()
        // a held member is absent from the list only because its app did
        // not answer; the pass keeps its leaf, so the check does too
        for window in candidate.allWindows
        where !ids.contains(window.windowID) && !heldWindowIDs.contains(window.windowID) {
            candidate.remove(window)
        }
        candidate.root.pruneEmptyNodes()
        candidate.root.resetSplitRatios()
        primeMinimumSizes(windows)
        let rect = layoutRect(for: key, screen: screen)
        // the same focused tile and the same hand-over as the pass, so the
        // answer describes what the pass will do
        var target = splitTarget(in: candidate)
        for window in windows where !candidate.contains(window) {
            guard smartInsertFitting(window, into: candidate, maxDepth: maxDepth(for: screen), rect: rect,
                                     splitting: target) else { return false }
            if target != nil { target = window.windowID }
        }
        return true
    }

    /// Insert `window` into an available slot without replacing an incumbent.
    ///
    /// Used by float→tile toggles. Same fit as any insert, on a private
    /// candidate, so it can refuse.
    ///
    /// Everything happens on a private candidate, so a refusal — no leaf
    /// takes the window, or the screen will not accept the layout — leaves
    /// the live tree exactly as it was. `.failed` is an explicit refusal the
    /// caller reports while keeping the incoming window floating.
    ///
    /// When the screen refuses a slot's geometry, the next slot gets a try. A
    /// refusal of up to 20 pt reads as rounding and teaches no minimum, so the
    /// fit check alone would pick the same doomed slot on every toggle while
    /// another one had room. Each failed try shows its resize, so the tries
    /// are capped.
    ///
    /// `bypassingLearnedMinima` is the explicit-revalidation pass: the user
    /// asked a second time after a refusal that only learned bounds produced,
    /// so this one attempt ignores the observed bounds of the window and of
    /// the tenants already in the tree. Structure is untouched — the same
    /// depth, the same slot geometry, no eviction, and the same
    /// publication gate decide it.
    /// `honoringFixedSize`: a window whose kept length (its own record, or
    /// its app's hint at the length it stands at) no slot can hold is
    /// refused before any write, instead of resized and rolled back once
    /// more. The caller lets a repeated ask through without it.
    func forceInsertWindow(_ window: HyprWindow, toWorkspace workspace: Int, on screen: NSScreen,
                           bypassingLearnedMinima: Bool = false,
                           honoringFixedSize: Bool = false) -> ForceInsertResult {
        // the user tiles it: a drop for fit is over
        fitDroppedIDs.removeValue(forKey: window.windowID)
        let key = TilingKey(workspace: workspace, screen: screen)
        guard !bypassingLearnedMinima else {
            // the press's one retest: one visible slot, and a parked tenant
            // refuses it before anything is written
            return retesting(.press) {
                withRevalidationBypass(incoming: [window.windowID], key: key) {
                    forceInsertWindow(window, toWorkspace: workspace, on: screen)
                }
            }
        }
        if honoringFixedSize, trees[key]?.contains(window) != true, let fixed = minSizes.fixedSize(for: window),
           fixedLengthRefuses(fixed, window, tree: trees[key] ?? BSPTree(), maxDepth: maxDepth(for: screen),
                              rect: layoutRect(for: key, screen: screen),
                              splitting: splitTarget(in: trees[key] ?? BSPTree())) {
            hyprLog(.notice, .tiling, "force insert refused before writing: \(window.windowID) keeps its"
                    + " \(fixed.axis.rawValue) at \(String(format: "%g", Double(fixed.length)))")
            return .failed(.keepsFixedSize(fixed))
        }
        minSizes.forgetFixedSize(window)
        primeMinimumSizes([window])
        let live = trees[key]
        let rect = layoutRect(for: key, screen: screen)

        if live?.contains(window) == true { return .alreadyPresent }

        var refusedTenants: Set<CGWindowID> = []
        var lastRefusal: ForceInsertResult = .failed(.noFittingSlot)
        for _ in 0..<Self.forceInsertSlotTries {
            // the outlook's own projection: the same pins, ratios and
            // focused tile, so the press writes the slot it judged
            guard let candidate = projectedInsert(window, into: live ?? BSPTree(),
                                                  maxDepth: maxDepth(for: screen), rect: rect,
                                                  skippingTenants: refusedTenants) else {
                return lastRefusal
            }
            let tenant = Self.sibling(of: window, in: candidate)

            // only now: a refusal above applies nothing, and cancelling an
            // in-flight layout for a pass that never ran is a layout lost for
            // nothing
            let generation = beginLayoutGeneration()
            let commit = commitForceInsert(candidate, live: live, key: key, rect: rect,
                                           window: window, generation: generation)
            // a slot the screen refused outranks one judged out before
            // writing: the caller must not take it for a press that wrote
            // nothing and retest it
            if commit.wrote || lastRefusal == .failed(.noFittingSlot) { lastRefusal = commit.result }
            // a retest writes one slot per press
            guard commit.mayTryAnotherSlot, let tenant, !(commit.wrote && passRetest != nil) else {
                return commit.wrote || passRetest == nil ? commit.result : lastRefusal
            }
            refusedTenants.insert(tenant)
            hyprLog(.notice, .tiling, "force insert slot refused: \(window.windowID) beside \(tenant)")
        }
        return lastRefusal
    }

    // each failed try is a resize the user watches
    private static let forceInsertSlotTries = 3

    private static func sibling(of window: HyprWindow, in tree: BSPTree) -> CGWindowID? {
        guard let node = tree.root.find(window), let parent = node.parent else { return nil }
        return (parent.left === node ? parent.right : parent.left)?.window?.windowID
    }

    /// `wrote` when the pass got as far as writing: anything but a refusal
    /// before writing.
    private func commitForceInsert(_ candidate: BSPTree, live: BSPTree?, key: TilingKey,
                                   rect: CGRect, window: HyprWindow, generation: UInt64)
        -> (result: ForceInsertResult, mayTryAnotherSlot: Bool, wrote: Bool) {
        primeMinimumSizes(candidate.allWindows)
        candidate.root.resetSplitRatios()
        let outcome = applyTrackedLayout(candidate, in: rect, generation: generation, key: key,
                                         inserted: [window.windowID],
                                         fitPolicy: .user, fitSource: "floatToTile",
                                         fitDropsIncumbents: !ScratchpadID.isScratchpad(key.workspace))
        guard publishes(outcome), layoutGeneration == generation else {
            let reason: FrameSizingFailure
            // only a clean rollback leaves the screen fit for another try
            var restored = false
            switch outcome {
            case .accepted: reason = .superseded
            case let .rejectedRestored(r, _, _):
                reason = r
                restored = true
            case let .degraded(r, _, _, _, _): reason = r
            case let .refusedBeforeWriting(conflict):
                // the whole tree can't hold it here. nothing moved, so
                // another slot costs the user nothing to try
                hyprLog(.notice, .tiling, "force insert refused before writing: \(window.windowID)"
                        + " — \(conflict) would not fit the whole tree")
                return (.failed(.noFittingSlot), layoutGeneration == generation, false)
            }
            hyprLog(.notice, .tiling, "force insert refused for \(window.windowID): \(reason)")
            return (.failed(.layoutRejected(reason)),
                    restored && reason.isGeometricRefusal && layoutGeneration == generation, true)
        }
        publish(candidate, over: live, key: key)
        admit(candidate.allWindows.map(\.windowID), toWorkspace: key.workspace)
        return (.inserted, false, true)
    }
}

extension TilingEngine.LayoutApplicationOutcome {
    /// What the attempts behind this outcome are known to have done.
    var progress: FrameSizingProgressReport {
        switch self {
        case let .accepted(_, progress): return progress
        case let .rejectedRestored(_, _, progress): return progress
        case let .degraded(_, _, _, _, progress): return progress
        case .refusedBeforeWriting: return FrameSizingProgressReport()
        }
    }

    /// The frames read back last: the candidate's when accepted, the
    /// rollback's when it ran.
    var actualFrames: [CGWindowID: CGRect] {
        switch self {
        case let .accepted(frames, _): return frames
        case let .rejectedRestored(_, frames, _): return frames
        case let .degraded(_, _, _, frames, _): return frames
        case .refusedBeforeWriting: return [:]
        }
    }
}
