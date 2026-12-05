# Layout fit authority

Plan for branch `fix/layout-fit-authority`. Written at `67cf0c6` (v0.30.0-beta.4). Every
`file:line` refers to that commit. Files move, so search by symbol once code lands.

"Read" means the code was read at the cited line. "Inferred" means the reasoning follows from
the code, but nobody has seen it happen. "Reviewer note" marks a place where this plan keeps
the binding design but thinks part of it is wrong, with the reason.

Abbreviations: `TE` = `HyprMac/Tiling/TilingEngine.swift`, `WM` = `HyprMac/Core/WindowManager.swift`,
`WO` = `HyprMac/Core/Workspace/WorkspaceOrchestrator.swift`,
`FWC` = `HyprMac/Core/Focus/FloatingWindowController.swift`,
`AD` = `HyprMac/Core/Orchestration/ActionDispatcher.swift`,
`AR` = `HyprMac/Core/Orchestration/AdmissionRecovery.swift`,
`TDT` = `HyprMac/Tiling/TiledDragTransaction.swift`,
`FRP` = `HyprMac/Tiling/FrameReadbackPoller.swift`,
`LR` = `HyprMac/Core/Workspace/LayoutRestorer.swift`,
`LSS` = `HyprMac/Persistence/LayoutSnapshotStore.swift`.

---

## 1. Summary

### The bug in five lines

1. On the MacBook, ws1 held Messages and Todoist side by side. A layout snapshot saved that shape.
2. After an unplug, display-change migration and a hidden layout restore published that shape
   again with no fit check (`TE:1330-1366`, `TE:780-787`).
3. Known floors (Messages 639, Todoist 1064) could not fit side by side in 1496 pt. Every reveal
   wrote a pre-shaped layout it could already prove would fail (`TE:1713-1716`).
4. The originals were parked, so the rollback was refused (`TE:1973-1981`). The candidate frames
   stayed on screen, overlapping by 207 pt, and nothing was scheduled to fix them.
5. Directional focus found no target across the overlap (`AccessibilityManager.swift:972`, `:979`).
   Float then tile fixed it, because insertion is the only path that judges fit.

Todoist's 1064 floor is probably false. It was learned from a parked, position-first reveal whose
readback equaled the window's size before the write.

### The invariant

Every tree `TilingEngine` writes or publishes has been judged by `LayoutFit` against the rect it
will be laid out in. It is written or published only if it fits the evidence floors, or the same
call carries out the defined no-fit outcome: drop to `floatInPlace`, or refuse before writing.
No pass ends with tiles overlapping and nothing scheduled.

### Zach's five decisions

| # | Decision |
|---|---|
| D1 | One fit authority, `LayoutFit`. It is pure. It runs at the write gate in `applyVerifiedLayoutAttempt` and at every place that publishes without writing: display-change migration and collision, hidden rebuild and restore, resume. Every source goes through it. Swap's whole-tree check folds into it. `TilingEngine` alone mutates trees. |
| D2 | When a tree does not fit, reshape first (other axis, or dwindle rebuild). After an automatic event (unplug, restore, resume, reveal), float the fewest windows in place through the existing `floatInPlace` policy, with no shake and one `.notice` line. A user action (toggle, resize, move) that cannot fit is refused with zero writes and the usual shake. Tiles are never left overlapping silently. |
| D3 | A user-chosen split direction (a togglesplit pin) gives way after a display change when it no longer fits. |
| D4 | False floor: no repro, no guess fix. Ship a `.notice` line first, try to reproduce (hub, parked reveal), confirm the cause, and only then stop recording floors from that evidence. If there is no repro: ship the log line, keep behavior, ask. |
| D5 | Never save or restore a layout snapshot under a key with an empty display name. Clean up existing `:1920x1080`-style keys. |

---

## 2. Code map

### 2.1 Every source that changes a tree's shape or rect

"Gate" is `TE.applyVerifiedLayoutAttempt` (`TE:1694-1762`). Its only caller is `applyVerifiedLayout`
(`TE:1486-1528`). `applyTrackedLayout` (`TE:1424-1468`) wraps it and adds the ledger mark.
"Writes" means frames go out through the gate. "Publishes" means a tree becomes live with no
frame write.

| # | Source | Entry | Where the tree changes or becomes live | Writes / publishes | Auto / user | Fit check today | Change |
|---|---|---|---|---|---|---|---|
| 1 | Display change, single tree | `WM.reconcileAfterDisplayChange` `WM:2626` → `TE.handleDisplayChange` `TE:1294` | loop `TE:1330-1367`; automatic pins dropped on a turn `TE:1334`; `trees[newKey] = tree` `TE:1366` | Publishes. Visible keys are then written by `tileAllVisibleSpaces` (`WM:2642`) | Auto | None | P5: `LayoutFit` automatic before `TE:1366`; publish the verdict's tree; queue drops |
| 2 | Display change, tree collision | same, collision block `TE:1344-1364` | donor windows `smartInsertFitting` in the merge loop `TE:1350-1361`; `trees[newKey] = keep` `TE:1362` | Publishes | Auto | Donor windows only (`pairFit` at their leaf). The kept tree is not judged | P5: judge `keep` after the merge, before `TE:1362` |
| 3 | Same key, rect changed (Dock, menu bar, resolution, in-place rotation) | settle → `reconcileAfterDisplayChange` → `tileAllVisibleSpaces` → `tileWindows` `TE:2894` → `updateTreeMembership` `TE:2753` | turn drop on the clone `TE:2766`; publish `TE:2936-2946` on accept | Writes, visible keys only. Hidden keys wait for their reveal | Auto | Pre-shape only (`TE:1713-1716`), post-write verify | P4: gate judges with automatic policy |
| 4 | Layout restore, visible workspace | `WM.restoreLayoutSnapshot` `WM:2716` → `LR.restore` `LR:165` → shape pass `LR:197-232` → `TE.rebuildTree` `TE:710` with `applyFrames: true` (`LR:209-212`) | `LayoutTreeCodec.build` `TE:728-734`; unnamed windows `smartInsertFitting` `TE:751-762`; `applyTrackedLayout` `TE:770`; publish `TE:780` | Writes | Auto (settle `WM:2647-2649`, launch `WM:1264-1266`, relaunch handoff `WM:3034-3036`) or user (manual restore `WM:839`) | Depth only (`TE:736-741`). Saved leaves not judged | P5: judge the rebuilt candidate before `TE:770`; the gate judges again |
| 5 | Layout restore, hidden workspace | same, `applyFrames: false` | publish `TE:780`, ledger mark `TE:783-787` | Publishes | Same as 4 | Depth only | P5: `LayoutFit` automatic before `TE:780` |
| 6 | Resume from Pause | `WM.reconcileAfterResume` `WM:2665` → `handleDisplayChange` | as rows 1-2. Sets `retileAfterNextPoll` (`WM:1288`, consumed `WM:3763`) | Publishes; the next poll writes | Auto | None | P5: through rows 1-2, with `source=resume` |
| 7 | Workspace switch / reveal | `WO.switchWorkspace` `WO:433` → `tileAllVisibleSpaces` `WO:637` → `AdmissionPass.run` (`AR:23-37`) → `tileWindows` | clone + `updateTreeMembership`; publish `TE:2936-2946` | Writes | Auto (the switch itself is a user action, the layout pass is background) | Pre-shape with no re-check. Topology recovery only for an empty key with only newcomers (`TE:2930-2934`) | P4: gate, automatic policy. P6: parked follow-up |
| 8 | Retile All | `WM.retileAllRequested` `WM:4743` → `snapshotAndTile` `WM:2603` | `dropMisassignedMembers` `TE:3394`, then `tileWindows` | Writes, visible keys | User key, but the pass is a retile; also a max-splits change (`WM:1021-1025`) | Insertions only. Incumbents not judged | P4: automatic policy (open question Q1) |
| 9 | Move one window | `WO.moveToWorkspace` `WO:948`; `admissionOutlook` `WO:996` → `TE:3938-3970` | visible target: `retile` `WO:1083` → `tileWindows`; hidden target: assignment only | Writes (visible); hidden waits for row 7 | User | `fittingLeaf` for the incoming window only (`TE:3953-3956`); hidden target also counts (`WO:1011-1028`) | P3: the outlook judges the projected whole tree with user policy |
| 10 | Batch move | `WO.moveWindows` `WO:1381` → `settleBatch` `WO:1487`, `projectedAdmissionOutlook` `WO:1505` → `TE:4426-4437` → `fitWindows` `TE:4439-4463` | `layOutVisibleDestinations` `WO:1540` → `tileWindows` `WO:1565` | Writes | User (multi-move) or auto (the restore's moves) | `fitWindows` inserts only windows not already in the clone (`TE:4457`) | P3: judge the projected whole tree with user policy |
| 11 | Toggle split | `AD.toggleSplit` `AD:1559` → `TE.toggleSplit` `TE:3855-3867` | live tree mutated `TE:3862`; `retile` `TE:3863` | Writes | User | None before the write | P3: refused before writing, shake |
| 12 | Keyboard resize | `AD.resizeInDirection` `AD:1546` → `TE.resizeInDirection` `TE:3877-3921` | live ratio set `TE:3909-3910`; `retile` `TE:3917` | Writes | User | None before the write. The adjusted pass stops it at the floor | P3: ratio solve clamps before writing |
| 13 | Tiled drag, same tree | `TE.dropTiledDrag` `TE:937-1023` → `TDT.drop` | candidate `TDT:582-635`; publish `TE:1019` | Writes through its own `FrameSizingTransaction` | User | Yes, whole tree, pre-write: `adjustedLayouts` `TDT:825-846`, `crowded` `TDT:849-855`, refusal `TDT:304-309`. Floors from `dragMinimumSize` (`TE:520-525`) | P7: `LayoutFit` replaces `adjustedLayouts` + `crowded` |
| 14 | Tiled drag, across monitors | `TE.dropTiledDrag` `TE:962-978` → `TDT.dropAcrossTrees` → `crossLayouts` `TDT:743-749` | `settleAcrossTrees` `TE:1183`; publish `TE:1222-1228` | Writes (own transaction) | User | Yes, both trees (`TDT:745-749`) | P7 |
| 15 | New window | poll → `tileWindows` → `updateTreeMembership` → `smartInsertFitting` `TE:2682-2691` → `LayoutEngine.smartInsertFitting` `LayoutEngine.swift:221-254` | clone; slot memory `restoreRememberedSlot` `TE:4202` (own `pairFit` `TE:4218`); saved ratios applied after the check `TE:2870-2871` | Writes | Auto | `pairFit` for the new pair at its leaf (`LayoutEngine.swift:79-101`, `:147-215`) | P4: placement stays `pairFit`; the whole tree is judged, newcomer dropped first |
| 16 | Float → tile | `FWC.toggle` `FWC:503-551` → `forceInsert` `FWC:653` → `TE.forceInsertWindow` `TE:4491-4536` | clone, `smartInsertFitting` `TE:4518`; `commitForceInsert` `TE:4546-4571` | Writes | User | Local `pairFit`, up to 3 slot tries (`TE:4539`) | P3: whole tree, user policy |
| 17 | Window-rule change to tile | `FWC.applyRuleChange` `FWC:1156` → `retile` `FWC:1194` → `tileWindows` | as row 15 | Writes | Settings or menu (no key) | As row 15 | P4: as row 15 |
| 18 | Swap, same screen | `AD.swapInDirection` `AD:1214`; `canSwapWindows` `AD:1238` → `swapFit` `TE:3611-3644` → `performSwap` `TE:3724` | live trees: `exchangeLeaves` `TE:3752`, `clearUserSetRatios` `TE:3755`, `applyTrackedLayout` `TE:3787` | Writes | User | Whole tree via `layoutCanAccommodateKnownMinimums`, at default ratios with user ratios cleared (`TE:3629-3635`) | P3: `swapFit` → `LayoutFit`; glide plan follows it |
| 19 | Swap, across screens | `AD.swapAcrossMonitorEdge` `AD:1271-1310` | two sides; rollback `TE:3808-3814` | Writes | User | Whole tree, both sides | P3 |
| 20 | Gap / outer padding / tutorial inset | `onLayoutGeometry` `WM:1015-1020`; `onOuterPaddingOverride` `WM:1033-1037`; `setTutorialBottomInset` `WM:3139-3144` | `retile()` → `tileAllVisibleSpaces` | Writes, visible keys. Hidden trees get the new rect on reveal | Config | Pre-shape only. Incumbents not judged | P4 |
| 21 | Max splits | `onMaximumSplits` `WM:1021-1025` → `snapshotAndTile` | as Retile All | Writes | Config | Depth on inserts only. A deeper existing tree is kept (inferred) | P4 judges fit. Depth stays as today (open question Q8) |
| 22 | Workspace monitor mapping, disabled monitors | `onWorkspaceMonitors` `WM:1038-1044`; `handleDisabledMonitorChange` `WM:2542` → `reconcileAfterDisplayChange` | as rows 1-3 | As rows 1-3 | Config | None (migration) | P5 through rows 1-2 |
| 23 | Admission retry | `retryAdmission` `TE:3046-3130`, pre-write structural check `TE:3088-3098` | `tileWindows` `TE:3102` | Writes | Auto | `fitWindows` for judged members; topology recovery for an empty key | P4: the gate's automatic ladder replaces the gated recovery |
| 24 | Scratchpad tile | `tileScratchpad` `TE:3199` → `applyTrackedLayout` `TE:3237` | clone | Writes | User (show) | Insert `pairFit` only. Never drops automatic pins | P4: gate judges. No drops (`AR.note` skips scratchpads, `AR:283`); open question Q6 |
| 25 | Move to next empty workspace | `WO.moveToNextEmptyWorkspace` `WO:184` → `prepareSoleWindowTransfer` `TE:4297` (`applyVerifiedLayout` `TE:4317`) → `commitPreparedSoleWindowTransfer` `TE:4352` (`trees[key] =` `TE:4356`) | private one-window tree | Writes | User | n/a (one window) | Gate judges a single leaf. No change in behavior |
| 26 | Maximize | `maximize` `TE:3432` → `fillsRect` `TE:3557-3564`; `endMaximize` `TE:3449` (`applyTrackedLayout` `TE:3454`, live tree) | shape unchanged | Writes | User or auto | None | P4: gate judges with automatic policy, no drops (see 3.7) |
| 27 | Removals | `removeWindowID` `TE:430`, `removeWindowMembershipOnly` `TE:4397-4409`, `dropMisassignedMembers` `TE:3394`, `removeWindow` `TE:3359-3381` (retiles) | promotion keeps ratios and pins (`BSPNode.remove`) | Only `removeWindow` writes | Auto | None | Removal only frees room. `removeWindow`'s retile passes the gate like any pass |

### 2.2 Paths that do not reach the gate

Each needs its own `LayoutFit` call:

1. `handleDisplayChange` single migration, `trees[newKey] = tree` (`TE:1366`).
2. `handleDisplayChange` collision, `trees[newKey] = keep` (`TE:1362`).
3. `rebuildTree` with `applyFrames == false`, `publish` (`TE:780`). This covers hidden restore,
   launch restore and relaunch handoff.
4. `reconcileAfterResume`, through 1 and 2 (`WM:2665-2672`).
5. Tiled drag, both kinds (`TE:1019`, `TE:1222-1228`). It has its own pre-write check with its own
   floor rule.
6. Removal-only mutators (`TE:430`, `TE:3394`, `TE:4397`). They only free room. No call needed.
7. `commitPreparedSoleWindowTransfer` (`TE:4356`) publishes a tree the gate already verified.

### 2.3 Existing fit helpers and their floor rules

They disagree. `LayoutFit` replaces the first three as the judge of fit.

| Helper | Where | Floors that count | Slack | Notes |
|---|---|---|---|---|
| `knownMinimumConflicts` | `TE:2209-2211` (tree), `TE:2215-2224` (layouts) | entry must exist and be `observed` or `appHint`. `seeded` and the no-entry mirror are skipped (`TE:2218`) | 5 (`minSizeConflictSlackPx`) | bypass-aware. Callers: pre-shape `TE:1713`, adjusted recheck `TE:1854`, `TE:1859`, swap glide `TE:3839`. Policy stated at `TE:2207-2208`: "A seeded guess still goes out as the plain layout." |
| `layoutCanAccommodateKnownMinimums` / `overflowingWindows` | `TE:2663-2678`, `TE:2653-2661` | everything `minimumSize(for:)` returns, seeded and mirror too | 20 (`frameToleranceXPx`) final; 5 inside the adjust | **Mutates its argument** (`adjustForMinSizes` at `TE:2675`). One ancestor per axis per conflict, so it can say "no" for a deep tree that fits. Callers: `swapFit` `TE:3634`, `topologyRecoveredTree` `TE:2197` |
| `LayoutEngine.pairFit` | `LayoutEngine.swift:79-101` | whatever closure it gets; the engine passes `minimumSize(for:)`, so seeded counts | 1 (`rectComparisonSlackPx`) | caps each child at `maxRatio` 0.85. Placement only. Stays as is |
| drag `adjustedLayouts` / `crowded` | `TDT:825-855` | `dragMinimumSize` (`TE:520-525`): app hint → 0, seeded counts | 5 / 20 | P7 |
| `topologyRecoveredTree` | `TE:2182-2198` | via smart insert + `layoutCanAccommodate…` | — | gated to an empty key (`TE:2930-2934`, `TE:1887-1889`). Takes `attempt.windows`, which excludes held, full-screen and maximized members |
| `NewcomerRefusal.choose` | `NewcomerRefusal.swift:10-30` | closure | — | pure. Newcomers only |
| `TilingEngine.minimumSize(for:)` | `TE:508-514` | `MinSizeMemory.minimumSize` unless `minimaBypass` covers the window (`bypasses` `TE:538-549`) | — | the one floor lookup the engine should use |

Provenances: only `seeded`, `observed`, `appHint` exist (`MinSizeMemory.swift:24-26`). A declared
floor is not a provenance; it only caps a borrowed hint (`MinSizeMemory.swift:97`, `:429-445`).
`HyprWindow.minSizeProvenance` defaults to `.seeded` (`HyprWindow.swift:68`).

### 2.4 Claimed → actual

The investigation was read on the `next` worktree at the same commit. These are the scouts'
corrections, merged and spot-checked against this tree.

| Investigation claimed | Actual at 67cf0c6 |
|---|---|
| pre-shape `TE:1712-1717` / `:1713-1717` | comment `TE:1710-1712`, code `TE:1713-1716`, `firstLayouts` `TE:1717`; shaped ratios snapshotted as `firstRatios` at `TE:1749` |
| adjusted pass `TE:1854-1866` | adjusted pass `TE:1846-1885`; known-floor recheck `TE:1854-1860`; `adjusted layout skipped` log `TE:1862-1867` |
| `answerRefusal` topology block `TE:1887-1904` | function `TE:1840-1910`; topology block `TE:1886-1907` |
| `finishRefusedAttempt` `TE:1914-2025` | `TE:1914-2027` |
| `RollbackPlan.make` call `TE:1971-1973` | call `TE:1970-1972`; `.refused` branch `TE:1973-1981` |
| `publishes(outcome)` `TE:2936` | `publishes` is defined at `TE:1571-1574`; `TE:2936-2946` is `tileWindows`' publish gate |
| `adoptFirstRatios` only on acceptance `TE:1753-1754` | also on a kept timeout (`TE:1934` via `terminal.adopt`), the AX-timeout retry (`TE:1951`) and the AX-timeout recovery (`TE:2049`). Definition `TE:2228-2231` |
| `layoutCanAccommodateKnownMinimums` is a read-only whole-tree check | lines right (`TE:2663-2678`), but it mutates its argument (`TE:2675`) |
| `knownMinimumConflicts` `TE:2215-2223` | tree overload `TE:2209-2211`, layouts overload `TE:2215-2224`. It also skips any window with no `MinSizeMemory` entry (`TE:2218`) |
| `swapFit` `TE:3611-3645` | `TE:3611-3644` |
| collision `TE:1342-1363`, merge `:1349-1357` | collision block `TE:1344-1364`, merge loop `TE:1350-1361` |
| `BSPTree.swift:281-285` | `BSPTree.swift:281-286` |
| `fitWindows` `TE:4426-4462` | `projectedAdmissionOutlook` `TE:4426-4437`; `fitWindows` `TE:4439-4463` (`:4457` right) |
| `forceInsertWindow` `TE:4491-4535`, smart insert `:4521` | `TE:4491-4536`; smart insert at `TE:4518` |
| `commitForceInsert` `TE:4546-4570` | `TE:4546-4571` |
| `admissionOutlook` `TE:3938-3975` | `TE:3938-3970` |
| `resizeInDirection` `TE:3877-3922` | `TE:3877-3921` |
| `retryAdmission` `TE:3088-3130` | function `TE:3046-3130`; pre-write structural check `TE:3088-3098` |
| `AR:102-108` (`.floatInPlace`) | enum `AR:102-105`, policy var `AR:108` |
| `hiddenOriginalFixture` `TilingEngineVerifiedLayoutTests.swift:657-690` | fixture at `:762-788`; the test is `:674-691` |
| provenances "observed, appHint, seeded, declared" | only `seeded`, `observed`, `appHint` |
| Tiled drag has no whole-tree pre-check (from the docs) | it has one, before any write: `adjustedLayouts` then `crowded` (`TDT:304-309`, `:825-855`), both trees across monitors (`TDT:745-749`). Its floor rule differs (`dragMinimumSize`) |
| Same-key rect change (`TE:2766`): no fit check | the turn drop runs on `tileWindows`' clone, so visible keys get the pre-shape and post-write check like a reveal. Hidden keys get nothing until shown |
| The `:1920x1080` snapshot was created at 15:55:26 | it existed before: the 15:55:24.927 restore under that key found it. 15:55:26.092 overwrote it |
| "current screens: []" means no screens | inferred: one screen with an empty `localizedName`; the line joins names (`WM:4587`) |
| The automatic pins were dropped migrating to the built-in display | they were dropped at 15:55:24.647, migrating to the empty-name 1920x1080 screen at sid 0. The built-in shares sid 0, so 15:55:28 had no second migration |
| A restore keeps a togglesplit pin as such and fallbacks as fallbacks | `LayoutTreeCodec.build` assigns `splitOverride`, whose `didSet` clears `isAutomatic` (`BSPNode.swift:48-52`). Every restored override, fallbacks included, becomes a user pin |
| User pins come from togglesplit only | tiled-drag edge inserts make them too (`BSPTree.split`, `BSPTree.swift:206-207`) |
| Resume is a source like migration | same publish-without-write. It writes nothing itself; `retileAfterNextPoll` (`WM:1288`, `WM:3763`) makes the next poll write |
| Retile All | also triggered by a max-splits change (`WM:1021-1025`) |
| Swap "yes, whole tree" | yes, judged at default ratios with user ratios cleared (`TE:3629-3635`); the real swap also clears them (`TE:3755`) |
| float→tile toggle `FWC:524-551` | function starts at `FWC:503`; the branch is `:524-551` as claimed. `applyRuleChange` is at `FWC:1156` |
| `LSS.displayKey` at `:196-201` (scout C) | `LSS:190-195`. `load()` is `LSS:272-294` |

Verified as stated (sample): `TE:125-128`, `AR:291-292`, `TE:1581-1593`, `TE:3322-3325`, `TE:2182-2198`,
`TE:2930-2934`, `TE:1522-1525`, `TE:2559-2565`, `TE:1294`, `TE:1330-1366`, `TE:1334`, `TE:728-787`,
`TE:3855-3867`, `RollbackPlan.swift:28-41`, `MinSizeMemory.swift:281`, `:315-343`,
`LayoutEngine.swift:79-101`, `:147-215`, `:221-254`, `BSPNode.swift:353-356`, `NewcomerRefusal.swift:5-31`,
`AD:1583`, `HandleDisplayChangeTests.swift:86-107`, `docs/tiling-algorithm.md:728-730`,
`docs/debugging.md:2552-2562`.

---

## 3. Design

### 3.1 `LayoutFit` API

New file `HyprMac/Tiling/LayoutFit.swift`. Pure: no AX, no engine state, no logging. It never
mutates the tree it is given. It works on a clone, made lazily, only when it has to change
something.

```swift
enum LayoutFit {
    /// one window's floor, with where it came from. nil provenance means
    /// MinSizeMemory has no entry: the HyprWindow mirror, a seeded guess
    struct Floor: Equatable {
        var size: CGSize
        var provenance: MinSizeProvenance?
        /// observed or appHint. only these decide fits, refusals and drops
        var isEvidence: Bool { provenance == .observed || provenance == .appHint }
    }

    enum Policy: String {
        /// toggle, resize, swap, move, batch move, float→tile, tiled drag:
        /// ladder steps 1-2, never drop a user pin, never rebuild, never drop
        case user
        /// every background pass and publish point: the full ladder
        case automatic
    }

    struct Request {
        let tree: BSPTree                       // judged on tree.allWindows
        let rect: CGRect                        // the layout rect, before padding
        let gap: CGFloat
        let padding: CGFloat
        let maxDepth: Int                       // for the rebuild step
        let minSlotDimension: CGFloat           // smart insert's pass 0
        let policy: Policy
        let protectedIDs: Set<CGWindowID>       // the focused window
        let newcomerIDs: Set<CGWindowID>
        let floor: (HyprWindow) -> Floor        // built by the engine through minimumSize(for:)
    }

    enum Reshape: String {
        case flippedAxes, droppedUserPins, rebuilt
    }

    enum Verdict {
        /// fits, ratios maybe moved. the tree is the input when nothing moved
        case fits(BSPTree)
        case reshaped(BSPTree, how: Reshape)
        /// nothing fits all of them. drop these; `rest` fits without them
        case cannotFit(drop: [CGWindowID], rest: BSPTree)
        /// user policy only: no fitting shape within steps 1-2
        case refused(conflict: CGWindowID)
    }

    static func judge(_ request: Request) -> Verdict

    // pure pieces with their own tests
    static func minimumExtent(_ node: BSPNode, direction: (BSPNode) -> SplitDirection,
                              gap: CGFloat, floor: (HyprWindow) -> CGSize) -> CGSize
    static func solveRatios(_ tree: BSPTree, in rect: CGRect, gap: CGFloat, padding: CGFloat,
                            floor: (HyprWindow) -> CGSize) -> BSPTree?
    static func standsOn(_ layouts: [(HyprWindow, CGRect)],
                         originals: [CGWindowID: CGRect], tolerance: CGFloat) -> Bool
}
```

The engine builds the floor closure from `minimumSize(for:)` (`TE:508-514`), so the bypass rules
still apply, and reads the provenance from `minSizes.entry(for:)`. A bypassed window gets
`Floor(size: .zero, provenance: nil)`.

The engine also adds one private helper, `fitRequest(for tree:, key:, policy:, newcomers:)`, so
every call site builds the request the same way.

### 3.2 The floor rule

One rule, used for every verdict:

- **Evidence floors decide.** Only `observed` and `appHint` floors can make a tree "not fit". Only
  they can cause a refusal, a reshape or a drop.
- **Seeded floors steer.** A `seeded` floor, or a window with no `MinSizeMemory` entry, never
  causes a refusal, a reshape or a drop. It is consulted only when `LayoutFit` already has to
  change something. Then, among choices that satisfy the evidence floors, it prefers one that
  also satisfies the seeded floors. When the current tree fits the evidence floors unchanged,
  seeded floors are not read. This keeps today's "a seeded guess still goes out as the plain
  layout" (`TE:2207-2208`).
- **One slack constant.** `TilingConfig.minSizeConflictSlackPx` (5 pt). A window fits its slot
  when `floor.width <= slot.width + 5` and the same for height. This is the slack the pre-shape
  uses today, so the common path does not change.
- `pairFit` keeps its own closure and slack for placement only. It decides which leaf a newcomer
  goes into, as today. `LayoutFit` then judges the whole tree.

### 3.3 The recursive fit check

`BSPNode.layout` (`BSPNode.swift:365-411`) splits a rect of extent `W` along the split axis at
`W * ratio`, and takes `gap / 2` from each side. So for a split with ratio `r`:

- left extent = `W * r - gap / 2`
- right extent = `W * (1 - r) - gap / 2`

Given each child's minimum extent along the axis (`a` for the left or top, `b` for the right or
bottom), the ratios that fit form an interval:

```
lo = max(minRatio, (a + gap/2) / W)
hi = min(maxRatio, 1 - (b + gap/2) / W)
fits iff lo <= hi
```

with `minRatio = 0.15` and `maxRatio = 0.85` (`TilingConfig.swift:35-36`). So a node's minimum
extent, bottom up, is:

- leaf: its floor, less the 5 pt slack on each axis (floored at zero).
- horizontal split: `minW = max(a.w + b.w + gap, (a.w + gap/2) / 0.85, (b.w + gap/2) / 0.85)`,
  `minH = max(a.h, b.h)`.
- vertical split: the same with the axes swapped.

The root's minimum extent is compared with `rect.insetBy(padding)`.

This is exact for a fixed set of split directions. It is one pass over the nodes: O(n) for n
leaves. It does not mutate anything. It fixes the deep-tree false "no" of
`layoutCanAccommodateKnownMinimums`, which moves one ancestor per axis per conflict.

**Directions.** A pinned node uses its pin. An unpinned node uses `BSPNode.direction(for:)`
(`BSPNode.swift:353-356`): the longer axis of its rect. That rect depends on the ancestors'
ratios, so an unpinned axis can change when a ratio moves. Step 1 handles this as follows:

1. Read every node's direction top down at the tree's current ratios, the way `layout` does.
2. Judge and solve with those directions held fixed.
3. After solving, recompute each unpinned node's rect. Where `direction(for:)` at the solved rect
   differs from the direction the fit assumed, set an automatic pin to the assumed direction.

So the layout always equals the shape that was judged. This is the documented approximation for
aspect-derived axes. It never yields a layout that breaks a floor. It can miss a fit that a
different automatic axis would give; step 2 covers that. Its test is
`testAutomaticAxesTheFitAssumedArePinned`.

### 3.4 The ratio solve

Top down. At each split, given the node's rect and direction, compute `[lo, hi]` from the
children's minimum extents (3.3) and set `ratio = clamp(current, lo, hi)`. The children's minimum
extents do not depend on the parent's ratio, so a greedy top-down solve is exact. Every ratio
that already fits stays as it is. A user ratio that fits is kept.

When some ratio must move, the solve runs twice: first with seeded floors added to the evidence
floors, then with evidence floors only. It keeps the first result that fits. That is the only
place seeded floors steer a ratio.

The solve sets `userSetRatio` only where it was already set. It never marks a ratio as the
user's.

### 3.5 The reshape ladder

`judge` stops at the first step that fits.

| Step | What it tries | User policy | Automatic policy |
|---|---|---|---|
| 1 | Ratios only, directions as read (3.3, 3.4) | yes | yes |
| 2 | Flip unpinned and automatic-pinned axes | yes | yes |
| 3 | Also flip user pins that block fit (D3) | no | yes |
| 4 | Dwindle rebuild by smart insert in floor order | no | yes |
| 5 | Drop the fewest windows, then judge the rest from step 1 | no | yes |

**Step 2: which axes to flip.** Each node gets a shape curve: the Pareto-minimal set of
`(minW, minH)` pairs over the direction choices its subtree allows. A leaf has one point. A node
with an allowed direction set D combines its children's curves per direction (a merge of two
staircases, at most `|A| + |B|` points) and keeps the non-dominated union. Then a top-down pass
picks, at each node, its current direction if a fitting choice exists under it, else the other.
So axes flip only where they must, top first. Flipped unpinned nodes get automatic pins, as
smart insert does (`LayoutEngine.swift:246-249`).

Complexity. Each node's curve is capped at 64 points. With the cap the step is O(n · 64 log 64).
Max depth is 1 to 7 per monitor (`TilingConfig.swift:21-23`), so n is at most 128 leaves and in
practice 2 to 8. The cap is the second documented approximation. It can only miss a fit, never
claim one, and step 4 still runs after it. Its test is `testCurveCapStillFindsAFitForEightLeaves`.

**Step 3.** Same as step 2, but user pins are allowed to flip. The top-down pass keeps a pin
whenever a fitting choice exists under it, so only pins that block fit give way. A pin that gives
way becomes an automatic pin on the new axis. This is greedy, not a global minimum. The plan
accepts that.

**Step 4.** Generalize `topologyRecoveredTree` (`TE:2182-2198`) into `LayoutFit.rebuilt(...)`. It
takes `tree.allWindows` (not `attempt.windows`, trap A5), builds a fresh `BSPTree`, orders windows
by evidence floor (widest, then tallest, then seeded floor, then tree order), and inserts each with
`LayoutEngine.smartInsertFitting` (pure, `LayoutEngine.swift:221-254`) using the evidence floor
closure and `maxDepth`. The engine wrapper's `logDeclaredLimitsAtFirstPass` (`TE:2643-2651`) is not
called from here, since `LayoutFit` must stay pure. Then the result is judged with steps 1-2.

**Step 5.** Generalize `NewcomerRefusal.choose` (`NewcomerRefusal.swift:10-30`) into
`LayoutFit.chooseDrops`. The candidate order is:

1. newcomers, biggest evidence floor area first;
2. then incumbents that are not protected, biggest evidence floor area first;
3. protected windows only if nothing else is left.

As today, it first prefers a single candidate whose removal makes the rest fit, else the first in
order, and repeats. `fits` is steps 1-4 on the tree with those leaves removed (`BSPNode.remove`
promotion, as removal does today). The output is `.cannotFit(drop:, rest:)`.
`NewcomerRefusal.choose` stays as a thin wrapper for `retryAdmission`, or is deleted if P4 makes
it unused.

Complexity of step 5: at most n drops, each trying at most n candidates, each a fit of
O(n · 64 log 64). Fine for n ≤ 16. For larger trees it is still polynomial.

### 3.5a Decisions made during P2 review

Four fresh reviews of P2 found defects where rules met in separate code paths. These decisions
replace the parts of 3.3-3.5 they touch.

- **No curve cap.** Steps 1-3 are exact. Real trees hold 2 to 8 windows.
- **Three stages, each its own function with its own invariant.**
  - A, unplaceable windows: a window whose evidence floor is larger than the padded rect is
    dropped first, newcomer or not. Every remaining window then fits alone.
  - B, shape: axes, user pins giving way, the dwindle rebuild and drops. Evidence floors only.
    Step 5 drops one window at a time and judges the rest again with steps 1-3, so it always
    keeps at least one window when stage A left any. It never rebuilds after a drop
    (provisional, pending Zach).
  - C, ratios: the only stage that reads seeded floors. A ratio whose range already holds it in
    full stays. One that holds only within the 5 pt slack moves to the nearest value that meets
    the full floors. A ratio that must move is clamped into the seed range when one exists,
    else to the nearest value that meets the full floors, else into the slack range. Seeds are
    kept only when they leave every pin as the evidence alone does. A property test guards
    this; a source scan is a tripwire.
- **One tolerance.** 0.001 pt. Stages A and B and the holds check allow it once. Stage C's
  ratio ranges and the final check allow it twice, so C is always looser than B. Every tree
  returned as fitting is checked on its real layout. A breach asserts in Debug, logs one
  `.fault` line, and in Release counts that candidate as not fitting.
- **Arrivals.** Steps 1-2 run on the whole tree. If they fail, the newcomers are dropped, since
  placement already judged them, and only the incumbents get steps 3-5. Newcomers are not
  added back. A focused newcomer is dropped with the other newcomers, as admission does
  today (provisional, pending Zach). A key with only newcomers treats them as incumbents and gets the full ladder,
  as today's empty-key topology recovery does.
- **Never move what fits, and the layout equals the judged shape.** These two rules can
  conflict: when a ratio must move, a child split's longer axis can turn. The judged shape wins
  for axes: the child gets an automatic pin on the axis it had. A split keeping its direction
  when a neighbor resizes is the stable result the user expects, and the automatic pin is how
  that is kept. "Never move what fits" stays exact for ratios, and for a whole tree that already
  holds in full on its current axes, which comes back identical. A tree that holds only within
  the slack does not count as holding; its slack-only ratios move toward the full floors.
- **Property tests** over random 2-8 window trees, with newcomers, floors larger than the rect
  and slack-only fits: identity when the tree holds in full; seeds never change an axis, a pin
  or a drop; the layout equals the judged shape; at least one window is kept when any fits
  alone; the user policy never flips a user pin, rebuilds or drops.

### 3.6 Policies by source

| Source | Policy | Ladder | On no fit |
|---|---|---|---|
| Display-change migration and collision, resume | automatic | 1-5 | publish `rest`, queue drops, `.notice` |
| Hidden rebuild, launch restore, relaunch handoff | automatic | 1-5 | same |
| Visible restore | automatic | 1-5 | the gate writes `rest`, drops queued |
| Reveal / workspace switch, same-key rect change, gap/padding/inset change, Retile All, max splits, drift re-apply, admission retry | automatic | 1-5 | `tileWindows` writes `rest`, drops in `AdmissionResult` |
| New window, rule change to tile | automatic, with newcomers | placement by `pairFit` as today; then 1-5, step 5 drops newcomers first | the newcomer is refused (existing admission outcome). An arrival never floats an incumbent |
| Toggle split, keyboard resize, swap (same and cross screen), float → tile | user | 1-2 | refuse before any write, shake via existing refusal feedback |
| Move one window, batch move | user, in the outlook (before the assignment changes) | 1-2 on the projected tree | refused move: beep + `flashError` as today (`WO:999-1006`) |
| Tiled drag (P7) | user | 1-2 | `.preflight(.noRoom)` as today |
| Scratchpad tile, end maximize, `removeWindow` retile | automatic | 1-4 | refuse before writing and mark the key; the next `tileWindows` on the key owns any drop (open question Q6) |

**Arrivals (coordinator decision, Q4).** When a key holds both newcomers and incumbents, the
ladder tries "drop the newcomers" right after step 2. Steps 3-4 run only if the incumbents alone
still do not fit. So an arrival never makes a user pin give way or rebuilds the incumbents' shape
to make room for itself. Today an arrival never rearranges incumbents either, except into an
empty key. With only newcomers in the key, steps 3-4 run first, which is today's empty-key
topology recovery.

### 3.7 The write gate

`applyVerifiedLayoutAttempt` gains a `fitPolicy: LayoutFit.Policy` and a `fitSource: String`
parameter, threaded from `applyTrackedLayout` and `applyVerifiedLayout`. `topologyRecoveryMaxDepth`
is removed in P4; the automatic ladder replaces it.

Order inside the gate:

1. `windows`, `restorationFrame`, capture of originals: unchanged (`TE:1701-1707`). A failed capture
   still returns its pre-write `.degraded`.
2. `candidate = tree.deepClone()` (`TE:1709`).
3. **In-place check first (trap A1).** `LayoutFit.standsOn(writable(candidate.layout(...)),
   originals:, tolerance: 1)`. This is the pure half of `FrameSizingAttempt.alreadyApplied`
   (`FrameSizingTransaction.swift:135-152`). If every window already stands on the plain layout,
   skip the judge and go on as today. `runFirstPass` then does the two-read in-place acceptance
   (`FRP:248-262`), and `reconcile` lowers any false floor through `lowerIfAccepted` (`TE:2579`).
4. Otherwise `verdict = LayoutFit.judge(fitRequest(...))`, on `tree.allWindows` (trap A5).
5. Act on the verdict. This replaces the pre-shape at `TE:1713-1716`:
   - `.fits(t)`: `candidate = t`. If anything changed, keep `t` as `attempt.fitTree`.
   - `.reshaped(t, how)`: `candidate = t`, `attempt.fitTree = t`, `.notice` line.
   - `.cannotFit(drop, rest)`: only when the caller allows drops (`tileWindows`, `rebuildTree`).
     `candidate = rest`, `attempt.fitTree = rest`, `passFitDrops = drop`, `.notice` line. Callers
     that do not allow drops get the user-style refusal below. Before P6 this branch keeps today's
     behavior (see P4).
   - `.refused(conflict)`: return `.refusedBeforeWriting(conflict:)` at once. No glide, no write,
     no mark.
6. `firstLayouts` from `candidate` (`TE:1717`), the glide announcement (`TE:1738-1741`), then
   `VerifiedAttempt` with `firstRatios` replaced by `fitTree`.
7. `runFirstPass`, `answerRefusal`, `finishRefusedAttempt` as today, with the changes in 3.8 and 3.9.

**The new outcome.** Add a case to `LayoutApplicationOutcome` (`TE:64-75`):

```swift
case refusedBeforeWriting(conflict: CGWindowID)
```

- `progress` is an empty `FrameSizingProgressReport`, `actualFrames` is `[:]` (extension `TE:4574-4593`).
- `publishes` returns false (`TE:1571-1574`).
- `noteGeometry` returns without marking (`TE:1581-1593`).
- `TilingEngine.failure(of:)` (`TE:809`) returns `.noFittingSlot(conflict)`.
- `ActionDispatcher.refusalTarget` (`AD:1583-1603`) returns `conflict`, so `showRefusal` shakes that
  window with "Won't fit this layout".
- `toggleSplit` and `resizeInDirection` already restore their snapshot on any non-accepted outcome
  (`TE:3864-3865`, `TE:3918-3919`), so they need no extra undo.
- The compiler lists every exhaustive switch. At 67cf0c6 they are in `TE` (about 20 `case` sites),
  `WO` (5), `AD` (2), the tiled-drag files and tests. Each gets an explicit arm, not a `default`.

**Root swap on every accept or keep path (trap A4).** `firstRatios` plus `copyVerifiedRatios`
(`TE:2228-2241`) walk two trees of the same shape. A reshaped tree, a rebuilt tree, a dropped
window or a new automatic pin breaks that. So whenever `attempt.fitTree` is set, every path that
calls `adoptFirstRatios` swaps the root instead: `tree.root = fitTree.root`. Those paths are the
first-pass accept (`TE:1754`), the kept timeout (`TE:1934` via `terminal.adopt`), the AX-timeout
retry (`TE:1951`) and the AX-timeout recovery (`TE:2049`). A plain ratio change still copies
ratios, as today.

**Traps from scout A and how the design handles each.**

| # | Trap | Handling |
|---|---|---|
| A1 | The in-place shortcut must stay first; it is one of the two ways a false floor is lowered | Gate step 3 runs the pure in-place check before the judge. If it says "stands on", the judge is skipped |
| A2 | The floor rules disagree (5, 20, 1 pt; seeded counted or not; mirror counted or not) | One rule (3.2). Floors read through `minimumSize(for:)` so bypasses apply. No-entry mirror = seeded |
| A3 | `layoutCanAccommodateKnownMinimums` and `adjustForMinSizes` mutate their tree | `LayoutFit` never mutates its input. `swapFit` and topology recovery stop calling the old helper. It is deleted in P4 if unused |
| A4 | Ratio adoption assumes the same topology | Root swap on all four accept/keep paths when `fitTree` is set |
| A5 | Held, full-screen and maximized members are in the tree but not in `attempt.windows` | Judge and rebuild on `tree.allWindows`; write with `writable` (`TE:4144-4146`) |
| A6 | The glide fires before the first write; swap announces earlier still from its own pre-shape copy | `.refused` returns before the glide. `plannedSwapMoves` (`TE:3832-3851`) uses `LayoutFit`'s tree, not `knownMinimumConflicts` |
| A7 | `noteGeometry` marks on every non-accepted outcome | `.refusedBeforeWriting` is skipped in `noteGeometry` |
| A8 | Retile paths pass the live tree; a reshape adopted there is live at once | Accepted: intended. Refused: toggle and resize restore snapshots. `removeWindow` and `endMaximize` do not, so they get no reshape that can be adopted without acceptance: the root swap runs only on accept/keep paths |
| A9 | Incumbents are filtered out of `refusedIDs`; `finish` will not float a window still in a tree | Incumbent channel (3.11) |
| A10 | `.noFittingSlot` is not a geometric refusal but is a refusing id for the shake | Used on purpose: the shake names the conflict; background callers never call `showRefusal` |
| A11 | `RollbackPlan.make` only spares newcomers; a parked incumbent original always refuses the rollback | The gate catches known floors before writing. Unknown floors are handled by the parked follow-up (3.9) |
| — | An empty `.accepted` publishes (`candidateVerified` is true for an empty target set) | A pre-write refusal is never encoded as an empty `.accepted`. An empty `.accepted` still publishes for a workspace that lost its last window, as today |

> **Reviewer note (empty accepted).** The design says "an empty `.accepted` must not publish". Today
> an empty `.accepted` publishes on purpose: that is how a workspace that lost its last window
> empties its tree (comment at `TE:1568-1570`). The plan reads the rule as "a pre-write refusal
> must never be an empty `.accepted`", and adds a test for that. It does not change the
> empty-workspace path.

### 3.8 `answerRefusal`: ask again after a refusal

The adjusted pass stays (`TE:1846-1885`). The gated topology block (`TE:1886-1907`) is replaced:

- Automatic policy: if the adjusted pass did not resolve, ask `LayoutFit.judge` again with the
  floors this refusal just recorded (`reconcile` has run). If the verdict differs from what was
  written, run one later pass with `laterPass(attempt.poller, "layout fit re-ask", budget:
  attempt.budget)`. Accepted → root swap, `.accepted`. `.cannotFit` → write `rest` the same way and
  set `passFitDrops`.
- User policy: the refusal stands. Rollback and shake as today.

This removes the "empty key only" gate (`TE:2930-2934`) and the `admission topology recovery`
log lines. `docs/debugging.md` "Admission topology recovery" (`:2552-2562`) is rewritten.

### 3.9 The parked-original rollback branch

`finishRefusedAttempt`'s `.refused` branch (`TE:1973-1981`) is the dead end from the bug. New rule,
automatic policy only:

1. Ask `LayoutFit.judge` once more, with the floors the refusal taught.
2. If the verdict's layout differs from the written one and `laterPass` gives budget, write it.
   Accepted → root swap, `.accepted`.
3. If it is the same layout (nothing new was learned), do not write it again.
4. Then check the frames left on screen (`terminalResult.actualFrames`) for overlapping tiles. If
   two tiles overlap, pick drops with `LayoutFit.chooseDrops` over the windows that overlap, set
   `passFitDrops`, and return `.degraded`. The dropped windows float in place at the next turn,
   and the recovery's `retileWhatIsLeft` (`AR:716-730`) retiles the rest. Something is scheduled.
5. If nothing overlaps, return `.degraded` as today.

User policy keeps today's branch: it never reaches here with a known floor, because the gate
refused first.

`testHiddenOriginalsAreNotRestoredAfterKnownPositionRefusal` (`TilingEngineVerifiedLayoutTests.swift:674-691`)
is changed on purpose in P6. Its comment and assertions say "the candidate writes stay visible",
which pins the dead end as the contract. The new contract: the re-ask runs; no rewrite without new
evidence; no drop without overlap; still `.degraded` with `outsideUsableFrame(401)` and
`attempted: false`.

> **Reviewer note (that test).** In this fixture the windows land 5 pt off on x (a position
> refusal). No floor is learned and the two 496 pt tiles do not overlap (the gap is 8 pt). So the
> new branch changes nothing this test can observe: 4 size writes, no hidden writes, frames
> visible. The rewrite is still worth it, because it pins the new rule in the comment and adds the
> "no drop, no rewrite" assertions. The real coverage is the new sibling tests in P6, where floors
> are learned at the reveal.

### 3.10 Swap

- `swapFit` (`TE:3611-3644`) keeps its shape: prime, snapshot, trial swap, bypass retry. The trial
  calls `LayoutFit.judge` with user policy for each side, at default ratios with user ratios
  cleared (as today, `TE:3629-3635`), instead of `layoutCanAccommodateKnownMinimums`.
- `.fits` when both sides return `.fits` or `.reshaped(.flippedAxes)`. `.revalidatable(bypass)` and
  `.refused` as today.
- `plannedSwapMoves` (`TE:3832-3851`) runs `LayoutFit.judge` on each side's clone and plans the
  glide from the verdict's tree. The pass then judges the same live tree in the gate and gets the
  same answer, so the glide aims at the frames the pass writes.
- The dispatcher's pre-check stays (`AD:1238`, `AD:1366-1372`): beep and shake on the focused window.

### 3.11 Publish points without writes

- **`handleDisplayChange`.** Before `trees[newKey] = tree` (`TE:1366`): judge `tree` in
  `layoutRect(for: newKey, screen:)` with automatic policy. Publish the verdict's tree. Queue drops.
  For a collision (`TE:1362`): keep the donor merge (placement by `pairFit`, so
  `testCollidingMigrationsDoNotMergeWindowsWhoseKnownMinimumsCannotFit` stays green), then judge
  `keep` and publish the verdict's tree. `handleDisplayChange` gains `source: String = "displayChange"`;
  `reconcileAfterResume` passes `"resume"`.
- **`rebuildTree`.** After the depth guard and the unnamed-window inserts (`TE:736-767`), judge the
  candidate with automatic policy. With `applyFrames == false`, publish the verdict's tree at
  `TE:780` and keep the unverified mark. With `applyFrames == true`, hand the verdict's tree to
  `applyTrackedLayout`; the gate judges again and finds it fits.
- **Pins after a display change (D3).** Automatic policy allows step 3, so a user pin that no longer
  fits gives way. Restored overrides are user pins (`LayoutTreeCodec.build`), so a restored
  fallback pin gives way the same way.
- **Tiled drag** keeps its own transaction. P7 replaces `adjustedLayouts` + `crowded` with
  `LayoutFit.judge` (user policy) over the drop's candidate trees, with the drag's floor closure.

### 3.12 The no-fit outcome and the incumbent channel

Drops reach `AdmissionRecovery`'s `floatInPlace` (`AR:769-806`, policy point `AR:102-108`) through a
new channel. Four changes (scout A section 3):

1. **A channel for incumbents.** `AdmissionResult` (`TE:99-132`) gets
   `droppedIDs: Set<CGWindowID>`, included in `strandedIDs`. `AR.note` records them with
   `attempted = true`, so `run` goes straight to `finish` after 250 ms (`AR:494-498`). Publish
   points that return no `AdmissionResult` (`handleDisplayChange`, `rebuildTree`) put their drops
   in an engine queue, `pendingFitDrops`, drained by `takeFitDrops()`. `WindowManager` drains it
   into `admissionRecovery.noteDropped(_:)` right after `handleDisplayChange` (`WM:2626`, `WM:2665`)
   and after `restoreLayoutSnapshot` (`WM:2716`).
2. **Out of the tree before the float.** `finish` will not float a window `isTiled` says is in a tree
   (`AR:784-787`). The published tree is `rest`, which already excludes the dropped windows.
3. **Out of admission and slot memory.** At the drop, clear `admittedWindowIDs[workspace]` and
   `slotMemory` for the window, as `removeWindow` does (`TE:3359-3365`).
4. **No rule prompt for this cause.** The wiring offers a rule prompt for every cause except the
   fixed-size one (`WM:4862-4870`). Add `AdmissionRecovery.fitDropCause` and skip the prompt for it.

**Hidden workspaces.** `readiness` returns `.notYet` while the workspace is hidden (`AR:748`), so a
drop made at a hidden publish point waits in `awaitingEvidence`. `offerRecoveryEvidence` (`WM:4909`)
runs after the reveal's retile, and the window floats then. Until then it keeps its workspace, is
in no tree and is not floating. Occupancy counts assignment, so the ghost-window rules do not
change.

**Scratchpads.** `AR.note` skips scratchpad keys (`AR:283`). Scratchpad layouts never drop (3.6).
Any new check uses `ScratchpadID.isScratchpad(_:)`, never a comparison to 0.

**Re-insertion (coordinator decision).** Clearing admission and slot memory alone does not keep a
retile inside the 250 ms from re-inserting the window: once out of admission, it is a tileable
newcomer to `updateTreeMembership` (`TE:2753-2876`). So P6 adds a `fitDroppedIDs` set that
`updateTreeMembership` skips, like `heldWindowIDs`. It is cleared when the window floats, closes,
moves to another workspace, or the user tiles it. Test:
`testRetileWithin250msDoesNotWriteTheDroppedWindow`.

### 3.13 Logs

All on the `.tiling` category unless noted.

```
layout fit: ws=<n> key=sid<screenID> source=<source> verdict=reshaped(<flippedAxes|droppedUserPins|rebuilt>) floors=[<id>:<w>x<h>/<observed|appHint>, …]
layout fit: ws=<n> key=sid<screenID> source=<source> verdict=cannotFit drop=[<ids>] kept=[<ids>] floors=[…]
layout fit: ws=<n> key=sid<screenID> source=<source> verdict=refused conflict=<id> floor=<w>x<h> slot=<w>x<h>
```

`.notice` for those three. `.debug` for a plain fit:

```
layout fit: ws=<n> key=sid<screenID> source=<source> verdict=fits ratios=<kept|moved> took=<µs>µs
```

`source` is one of `tile`, `restore`, `hiddenRestore`, `displayChange`, `collision`, `resume`,
`toggleSplit`, `resize`, `swap`, `move`, `batchMove`, `floatToTile`, `scratchpad`, `maximizeEnd`,
`removal`, `reask`, `parkedFollowUp`, `drag`.

`AdmissionRecovery` keeps its lines. A drop's `note` logs
`admission refusal judged: <id> … — floating in place at the next turn` as today, with
`cause=fitDrop`. `finish` logs `admission recovery fallback: policy=floatInPlace floated <id> in place on ws<N> …`
as today.

Between P4 and P6 only, an automatic `.cannotFit` logs the same `.notice` with the suffix
` — no drop channel yet, kept as before`. P6 removes the suffix.

### 3.14 The snapshot-key fix (D5)

As built in P1 (the predicate form):

- `displayKey` stays a `String`. A new predicate, `LSS.hasUnnamedDisplay(_ key: String) -> Bool`,
  is true when any `|` segment's name (everything before the last `:`, trimmed) is empty. An empty
  key (no displays) does not count. A name that holds `|` is not handled; a comment says so.
- `LSS.save` refuses an unnamed key, which covers the departing auto-save and the manual save.
  A refused manual save shows a "Couldn't save" HUD, decided from the predicate, not from `save`'s
  result, since `pruneOldest` can also drop a new manual save.
- Restore (auto and manual) and the relaunch handoff write and launch take skip with a `.notice`
  line. The tutorial desk is not a reusable snapshot, so it is always taken back.
- `settledDisplayKey` still settles on an unnamed key. Keeping the old key instead would let the
  next departing save file the transient desk under the real setup. The save guard refuses it.
- `LSS.load()` drops every entry, decoded or unreadable, under an unnamed key, persists once, and
  logs `layout snapshots: dropped <n> saved under a display with no name: '<key>', …`.
- The per-display-set workspace map (`UserConfig.setWorkspaces`) keys on display names too, but
  only a Settings edit writes it, so an unplug cannot save it under an empty name.

### 3.15 The false-floor notice line (D4)

Behavior does not change. Scout C's design:

- `FRP.Observation` (`FRP:13-24`) gets `var preWriteSize: CGSize?`, filled at its only
  construction site (`FRP:366-372`) from `originalFrames[window.windowID]?.size`. The adjusted pass,
  topology recovery and the timeout retry pass no originals, so their observations carry nil.
- A pure predicate, `FRP.keptPreWriteAxes(before:actual:widthConflict:heightConflict:) -> (width: Bool, height: Bool)`,
  with the same 1 pt rule `fixedAxis` uses (`FRP:424-450`).
- In `TE.reconcile`, inside the `if minSizes.recordObserved(...)` block, right after
  `logDeclaredVersusEnforced(obs)` (`TE:2565`), call `logFloorFromUnchangedSize(obs, phase:)`:

```
floor from an unchanged size: wid=<id> bundle=<id> phase=<phase> positionFirst=<bool> axis=<width|height|width+height> target=<w>x<h> read=<w>x<h> before=<w>x<h> server=<w>x<h|none> — the readback is the size it had before the write
```

`server=` is `WindowStacking.bounds(of:)` (`WindowStacking.swift:120-126`), read right after. If it
says the target while AX said the old size, the AX read was stale (H3). If it says the old size,
the window really kept it (H1 or H2). It fires for size-first windows too, with
`positionFirst=false`.

For 15:28:06 it would have read:
`floor from an unchanged size: wid=35441 bundle=com.todoist.mac.Todoist phase=candidate positionFirst=true axis=width target=528x933 read=1064x933 before=1064x933 server=<?>`.

---

## 4. Phases

### Rules for every phase

- Tests are written first and fail on the old code, except where a phase only refactors.
- One commit per phase. Docs go in the same commit as the code they describe.
- After each phase: the full verify block, then a fresh Opus review of the diff (given the code,
  not this plan's conclusion). Fix what it finds before the commit.
- A new source or test file needs `xcodegen generate`. Never hand-edit `project.pbxproj`. Compare
  `git diff --stat HyprMac.xcodeproj` with the files you added.
- Commit subjects are plain past or present tense. No session or transcript links anywhere.
- Record the suite total (tests, skipped, failures) at 67cf0c6 before P1. Each commit body gives
  the new total, and lists every existing assertion it changed and why.
- `Action` wire keys, `config.json` and its schema do not change. No `ConfigMigration` step.

### The verify block

```bash
git diff --check
xcodegen generate            # only when files were added or removed
plutil -lint HyprMac.xcodeproj/project.pbxproj
for s in scripts/*.sh; do bash -n "$s"; done
bash scripts/test-release-pipeline.sh
./scripts/test-isolated.sh --debug-variant                 # full suite
./scripts/test-isolated.sh --debug-variant <BareClassName> # each new or changed class
```

A class argument must be a bare class name. A `HyprMacTests/` prefix runs 0 tests and exits 0, so
check that `Executed N tests` is nonzero. `swiftlint` is not installed; do not claim a lint pass.
Tests do not prove window behavior. Each commit body says whether the change was checked live.

### P0: this plan

- **Goal:** commit this file alone.
- **Files:** `plans/2026-12-04-layout-fit-authority.md`.
- **Verify:** `git diff --check`.
- **Exit:** committed alone on `fix/layout-fit-authority`.

### P1: snapshot key fix (D5)

- **Goal:** no save, restore or handoff under a key with an unnamed display. Clean old keys once.
- **Files:** `HyprMac/Persistence/LayoutSnapshotStore.swift`, `HyprMac/Core/WindowManager.swift`
  (the seven call sites), `HyprMac/Persistence/RelaunchHandoff.swift`,
  `HyprMacTests/LayoutSnapshotStoreTests.swift`, `HyprMacTests/RelaunchHandoffTests.swift`.
- **Tests first** (`LayoutSnapshotStoreTests`, temp `fileURL`; `SyntheticScreen` subclass with
  `localizedName` `""` and `"  "`):
  - `testAnEmptyNameMakesTheKeyUnnamed` (single screen, `:1920x1080`, `"  :1920x1080"`)
  - `testAnEmptyNameInAMultiDisplayKeyMakesItUnnamed`
  - `testANameWithAColonIsStillANamedDisplay` (`LG: UltraFine:2560x1440`)
  - `testNoScreensIsNotAnUnnamedDisplay` (keeps today's `""` meaning; `testDisplayKeyEmptyScreens`
    at `LayoutSnapshotStoreTests.swift:56-58` stays unless the optional form is chosen, in which
    case it changes on purpose)
  - `testAutoSaveUnderAnUnnamedKeyIsSkipped`, `testManualSaveUnderAnUnnamedKeyIsSkipped`
  - `testLoadDropsUnnamedEntriesAndPersistsOnce` (decoded entry)
  - `testLoadDropsAnUnreadableEntryUnderAnUnnamedKey`
  - `testLoadKeepsNamedEntriesUntouched`
  - `RelaunchHandoffTests`: `testHandoffUnderAnUnnamedDisplayIsIgnored`
- **Docs:** `docs/architecture.md` "Layout persistence" and "Relaunch handoff": unnamed keys are
  never saved, restored or kept. `docs/debugging.md`: the two new lines, next to the layout
  save/restore lines.
- **Exit:** suite green; `layout-snapshots.json` with a `:1920x1080` entry loses it on the first
  launch, checked in a unit test with a temp file. Live check optional (L1 harness can drop a
  `:1920x1080` entry into the scratch file and read it back after launch).

### P1b: false-floor notice line (D4, behavior unchanged)

- **Goal:** a `.notice` line whenever a floor is recorded from a readback equal to the window's
  size before the write.
- **Files:** `HyprMac/Tiling/FrameReadbackPoller.swift`, `HyprMac/Tiling/TilingEngine.swift`
  (`reconcile`, new `logFloorFromUnchangedSize`), `HyprMacTests/FrameReadbackPollerTests.swift`,
  `HyprMacTests/TilingEngineVerifiedLayoutTests.swift`.
- **Tests first:**
  - `FrameReadbackPollerTests.testObservationCarriesThePreWriteSize`: anchored on
    `testAPositionFirstRefusalIsMarkedSoItNeverBecomesTheAppsHint` (`:139-151`), the `Ghostty` fake
    (`:79-101`) keeps the parked width 1708; assert `preWriteSize?.width == 1708` and
    `actual.width == 1708`.
  - `testObservationFromAPassWithoutOriginalsHasNoPreWriteSize` (the `applyFinal` path).
  - `testKeptPreWriteAxesFlagsAWidthEqualToTheOldWidth`, `testKeptPreWriteAxesAllowsOnePoint`,
    `testKeptPreWriteAxesIgnoresAnAxisWithNoConflict`, `testKeptPreWriteAxesNeedsAPreWriteSize`.
  - `TilingEngineVerifiedLayoutTests.testParkedRevealThatKeepsItsOldWidthStillRecordsAnObservedFloor`:
    scout C's false-floor fake (`DisplayManager(screenSource: { [] })`, `frameSizingIOFactory` that
    ignores a size write after a move for one window), a parked original 1064x933, target 528.
    Assert `engine.knownMinimumSizes[35441]` is `.observed` with width 1064. This pins today's
    behavior, so P8 can change it on purpose.
- **Docs:** `docs/debugging.md` "Declared size limits from WindowServer" (`:582-627`): add the line
  next to `declared vs enforced`, and one sentence beside the position-first note (`:318-326`). Add
  the `HyprMacFrameWriteTrace` pairing from "Frame write tracing" (`:173`).
- **Exit:** suite green; no behavior change (no existing assertion changes).

### L1: live, on the hub, before any fit code

See section 5. Two parts:

- **L1a** reproduces the overlap on a 67cf0c6 Debug build, through a saved-layout restore.
- **L1b** attempts the false floor with the P1b build.

Exit: L1a's log lines and `hmt wins` frames are saved in the run folder and summarized in the P2
commit body. L1b's result decides P8: cause confirmed, or "no repro", which means ask Zach.

### P2: `LayoutFit`, pure, no wiring

- **Goal:** the type in 3.1-3.5 with exhaustive unit tests. Nothing calls it yet.
- **Files:** new `HyprMac/Tiling/LayoutFit.swift`; new `HyprMacTests/LayoutFitTests.swift`;
  `xcodegen generate`.
- **Tests first** (`LayoutFitTests`; plain `BSPTree`s of `makeWindow` windows, no engine, no
  screens; floors given by a dictionary closure):
  - Extents: `testLeafNeedsItsFloorLessTheSlack`, `testHorizontalSplitNeedsBothWidthsPlusTheGap`,
    `testRatioBoundsRaiseTheMinimumExtent`, `testVerticalSplitNeedsBothHeightsPlusTheGap`,
    `testOuterPaddingIsCounted`.
  - Deep trees: `testADeepTreeThatFitsIsNotRefused` (a depth-3 case where moving one ancestor per
    axis fails but a full solve fits).
  - Ratios: `testRatiosThatFitAreKept`, `testSolvedRatioIsClosestToTheCurrentOne`,
    `testAFittingUserRatioIsKept`, `testSolveNeverMarksARatioAsTheUsers`.
  - Floor rule: `testSeededFloorsNeverRefuse`, `testSeededFloorsAreIgnoredWhenNothingMustMove`,
    `testSeededFloorsSteerARatioThatMustMove`, `testAFloorWithNoEntryCountsAsSeeded`,
    `testAZeroFloorFromABypassDoesNotCount`.
  - The bug's case: `testMessagesAndTodoistStackInTheBuiltInRect` (observed 639 and 1064,
    rect 1512x982 minus the menu bar, side by side → `.reshaped(.flippedAxes)`, vertical).
  - Axes: `testAutomaticAxesTheFitAssumedArePinned`, `testOnlyTheAxesThatMustFlipAreFlipped`,
    `testCurveCapStillFindsAFitForEightLeaves`.
  - Policies: `testUserPolicyNeverFlipsAUserPin`, `testUserPolicyNeverRebuilds`,
    `testUserPolicyRefusesNamingTheBiggestOverflow`, `testAutomaticPolicyFlipsAUserPinThatBlocksFit`,
    `testAutomaticPolicyKeepsAUserPinThatFits`, `testRebuildFindsAShapeNoFlipFinds`.
  - Drops: `testCannotFitDropsTheFewestWindows`, `testNewcomersAreDroppedFirst`,
    `testTheBiggestEvidenceFloorIsDroppedFirst`, `testAProtectedWindowIsDroppedOnlyWithoutAChoice`,
    `testRestFitsWithoutTheDroppedWindows`.
  - Purity: `testJudgeNeverMutatesItsInput` (snapshot the tree before and after),
    `testHeldMembersKeepTheirLeaves` (judged on `allWindows`).
  - Agreement: `testRandomSmallTreesAgreeWithBruteForce` (fixed seed; up to 5 leaves; random
    evidence floors; brute force over every axis assignment and a 1% ratio grid; `LayoutFit` must
    never claim a fit the brute force rejects, and must find one whenever the brute force finds one
    with margin above the grid step).
  - `testStandsOnUsesOnePointTolerance`.
- **Docs:** `docs/architecture.md` "Module layout" and "Tiling": the new type, that it is pure, and
  that it is the one judge of fit. Nothing in `docs/tiling-algorithm.md` yet, since nothing calls it.
- **Exit:** suite green, `LayoutFitTests` all pass, `Executed N tests` nonzero for the class.

### P3: write gate + user policy

- **Scope as built (coordinator decision after two reviews).** P3 covers toggle split and keyboard
  resize only, plus the gate itself (`.refusedBeforeWriting`, root adoption, `lastLayoutRect`).
  Swap, move, batch move and float→tile keep their shipped behavior, d224eb5's one visible retest
  included. They move to P3b, after P6, because a retest whose rollback cannot restore needs P6's
  no-fit outcome. Automatic callers, layout restore's moves among them, keep the leaf-only outlook
  until P4. A refused toggle or resize writes nothing, skips the maximize follow-up, and starts no
  new layout generation. A resize that cannot move the split at least 1 pt in the key's direction
  shakes. The full first P3 diff is kept outside the repo for P3b.

- **Goal:** the gate judges before writing. User actions that cannot fit are refused with zero
  writes and a shake. Swap folds in.
- **Files:** `TE` (gate, `.refusedBeforeWriting`, `noteGeometry`, `failure(of:)`, extension, `swapFit`,
  `plannedSwapMoves`, `toggleSplit`, `resizeInDirection`, `admissionOutlook`,
  `projectedAdmissionOutlook`/`fitWindows`, `forceInsertWindow`), `AD` (`refusalTarget`),
  `WO` (switch arms), `FWC` (switch arms if any), tests.
- **Interim rule:** callers that are not user actions pass `fitPolicy: .automatic` but, in this phase,
  the gate does for them exactly what the pre-shape did: step 1 ratios only, and on any verdict
  other than `.fits` it writes the step-1 layout as today. That keeps P3 to user actions.
- **Tests first:**
  - `RefusedLayoutFeedbackTests` (`MisfitFrameIO`, real first screen, skips without one; floors set
    with `observedMinSize` + `minSizeProvenance = .observed`):
    `testKnownInfeasibleToggleWritesNothingAndShakesTheMisfit` (`io.sizeWrites == 0`, `shakes.map(\.id) == [misfit]`),
    `testKnownInfeasibleToggleLeavesTheKeyVerified`,
    `testResizeIntoAKnownFloorStopsAtTheFloorWithNoRefusedWrite`,
    `testToggleThatFitsAfterAnAutomaticFlipIsAccepted`.
  - `TilingEngineVerifiedLayoutTests`: `testRefusedBeforeWritingAnnouncesNoGlide`
    (`onTeleportWillWrite` not called), `testRefusedBeforeWritingNeitherPublishesNorMarks`,
    `testPreWriteRefusalIsNeverAnEmptyAccepted`,
    `testInPlaceAcceptanceStillLowersAFalseFloor` (windows already stand on the plain layout; an
    observed floor above their width; accepted, zero writes, floor lowered in `knownMinimumSizes`).
  - `SwapRepeatAndRetryTests` / `EngineTreeMutationTests`: `testSwapRefusedByAKnownFloorWritesNothing`,
    `testSwapGlideAimsAtTheFramesThePassWrites`, `testCrossScreenSwapJudgesBothTrees`,
    `testSwapStillRevalidatesUnderABypass`, `testSwapNoLongerRefusedByASeededFloor` (behavior change,
    on purpose).
  - Moves (`WorkspaceBatchMoveTests` or a new `LayoutFitMoveTests`): `testMoveOutlookJudgesTheWholeDestinationTree`,
    `testBatchMoveOutlookJudgesIncumbents`.
  - `ForceInsertWindowFallbackTests`: `testFloatToTileRefusedWhenTheWholeTreeCannotFit`.
  - `TilingEngineTypesTests`: the new case's `progress`, `actualFrames`, `failure(of:)`.
- **Docs:** `docs/tiling-algorithm.md` "Refusals, incumbents and slot memory", "Two-pass layout" (the
  pre-shape paragraph becomes the gate), "What may publish", "Swap", "Moving a window to another
  workspace", "Refusal diagnostics". `docs/debugging.md`: the `layout fit:` lines (user sources),
  "Why didn't a swap take effect?", "Why a move or a float→tile was refused".
- **Exit:** suite green. Each changed existing assertion is listed with its reason (expected: tests
  that counted a refused first write on a toggle now count zero writes).

### P4: write gate, automatic policy

- **Goal:** every background pass gets the full ladder at the gate. Ask again after a refusal.
  Root swap on every accept and keep path.
- **Files:** `TE` (gate, `answerRefusal`, `tileWindows`, `retryAdmission`, `topologyRecoveredTree` →
  `LayoutFit.rebuilt`, `adoptFirstRatios` paths, `layoutCanAccommodateKnownMinimums` deleted if
  unused), `NewcomerRefusal.swift` (wrapper or deleted), tests.
- **Interim rule until P6:** an automatic `.cannotFit` does what the pre-shape did: write the
  step-1 layout, with the "no drop channel yet" log suffix. Nothing floats yet.
- **Tests first** (`TilingEngineVerifiedLayoutTests` with `hiddenOriginalFixture` plus a new
  `HiddenOriginalTrace` mode `.floors([CGWindowID: CGFloat])` that clamps width in `writeSize`;
  `AdjustedPassKnownFloorTests`; `TilingEngineMembershipTransactionTests`; `AdmissionRecoveryTests`):
  - `testRevealOfAKnownInfeasibleSplitStacksBeforeAnyWrite` (observed floors 400 and 600 in the
    fixture's 1000-wide rect; the first size writes are already stacked; no `.degraded`).
  - `testRevealWithOnlySeededFloorsWritesTheSavedShape`.
  - `testRefusalReaskReshapesAnIncumbentTree` (no floors known; the fake clamps; the first pass is
    refused; the re-ask stacks; the later pass is accepted; the root was swapped).
  - `testReshapeSwapsTheRootOnAKeptTimeout`, `…OnTheTimeoutRetry`, `…OnTheTimeoutRecovery`.
  - `testHeldMemberKeepsItsLeafThroughAReshape`.
  - `testAdmissionIntoAnEmptyKeyStillRecoversItsTopology` (the old gated path still works).
  - `testArrivalNeverFloatsAnIncumbent`.
  - `testGapChangeRejudgesIncumbents`, `testSmallerRectOnTheSameKeyRejudgesIncumbents`.
  - `testUserPolicyNeverReachesTheRebuild` (toggle).
- **Docs:** `docs/tiling-algorithm.md` "Two-pass layout", "Admission recovery", "Smart insert" (placement
  versus the whole-tree judge), "Known limitations" ("Restored ratio versus the smart-insert fit
  check" may be resolved: say so or keep it). `docs/debugging.md` "Admission topology recovery"
  (`:2552-2562`) rewritten as the re-ask; "A new window took seconds to tile" if its lines change.
  `docs/architecture.md` "Hot path": the gate's new step and its cost.
- **Exit:** suite green. No `admission topology recovery` lines remain in code, or the docs say
  why one stays.
- **Scope as built.** Swap, forced insert, the sole-window transfer, the maximize fill, and every
  pass inside `keepingPreShape` (single move, batch move, the retest) keep HEAD's pre-shape until
  P3b. The re-ask never runs under the revalidation bypass and never writes a layout already
  written in the same attempt. An automatic verdict that would drop an incumbent keeps the
  pre-shape and logs `— no drop channel yet, kept as before` until P6. Seeded floors no longer
  choose axes at startup, so a portrait startup can take a re-ask plus a rollback (up to four
  batches where topology recovery needed two). Saved boundaries are cleared only when the
  incumbents' shape changed.

### P5: publish points

- **Goal:** no tree is published without a judge. User pins give way after a display change.
- **Files:** `TE` (`handleDisplayChange`, `rebuildTree`, `pendingFitDrops`/`takeFitDrops`), `WM`
  (`reconcileAfterResume` passes `source: "resume"`), `LR` if it reports reshapes, tests.
- **Interim rule until P6:** `.cannotFit` at a publish point publishes the tree unchanged, as today,
  with the "no drop channel yet" suffix.
- **Tests first** (`HandleDisplayChangeTests` with `MigrationScreen`/`CollisionScreen` and
  `DisplayManager(screenSource:)`, a copy of `MigrationTrace` with a `floors` dict;
  `LayoutRestorerTests` with `RestorerRig`, plus a `floors` dict for a size-only clamp, since
  `ignoresWrites` keeps the whole frame):
  - `testPortraitToLandscapeMigrationStacksAKnownInfeasibleSplit` (portrait 1080x1920 home, then a
    1512x982 landscape; observed 639 and 1064; after `handleDisplayChange` the root is vertical
    with zero writes).
  - `testMigrationLeavesAFittingTreeAlone`.
  - `testCollisionJudgesTheKeptTree`; `testCollidingMigrationsDoNotMergeWindowsWhoseKnownMinimumsCannotFit`
    stays green unchanged.
  - `testAUserPinGivesWayAfterADisplayChange`, `testAUserPinThatStillFitsSurvivesADisplayChange`.
  - `testResumeJudgesTreesLikeADisplayChange`.
  - `testHiddenRebuildOfAnInfeasibleSnapshotPublishesStacked` (`RestorerRig`, 2400-wide screens,
    observed 1400 and 1400).
  - `testHiddenRebuildOfAFittingSnapshotKeepsItsShape`.
  - `testVisibleRestoreReshapesBeforeWriting`.
  - `testARestoredFallbackPinGivesWayWhenItBlocksFit`.
- **Docs:** `docs/tiling-algorithm.md` "Two-pass layout" restoration paragraph, "Unverified geometry",
  "Tiling tree keying" if it mentions migration. `docs/architecture.md` "Layout persistence" (hidden
  restore is judged), "Workspaces" (display change). `docs/debugging.md` "Windows rearranged after a
  lock or sleep": the new `source=displayChange|resume` lines.
- **Exit:** suite green.

### P6: the no-fit outcome

- **Routing point for P3b.** A retest whose rollback is refused must reach this phase's no-fit
  outcome. The point is `TilingEngine.finishRefusedAttempt`, the `case let .refused(invalidOriginalID):`
  arm of `switch RollbackPlan.make(`, which returns `.degraded` with `outsideUsableFrame` today.

- **Goal:** drops float in place through `AdmissionRecovery`. The parked dead end gets its
  follow-up. Remove the interim suffixes.
- **Carried from P5.** The hidden restore publishes a newcomer-only `.cannotFit` unchanged (the
  incumbents keep an unfit shape until the reveal gate fixes it). Route it like the visible gate:
  publish `rest` and refuse the newcomers through the existing hand-off. Every publish point's
  `.cannotFit` with an incumbent drop goes to the new channel.
- **P5 as built.** A visible restore is not pre-judged; it goes to the gate so the in-place
  shortcut stays first and can lower a false floor. Every judge uses the screen's own max depth.
  A collision judges the kept tree before and after the donor merge.
- **P6 as built.** The gate commits its drops before the first write (`commitGateDrops`), and
  `leaveOutFitDrops` removes them from the attempt's tree, judged tree, windows and rollback
  frames, so no later re-ask, retry or follow-up sees them. A belt (`withoutFitDrops`) refuses any
  write that names a dropped window, with a `.fault` line. `chooseDrops` is exact up to 8 tiles and
  greedy above. The last window of a tree is never dropped; a lone window too wide for the screen
  stays tiled and overflowing, as before. A recovery float whose window is not substantially
  visible on its workspace's screen is centered there first. `layout unplaced:` is a detection-only
  notice. Known limit (open for Zach): fewest holds per judgment, not per pass. A gate drop made on
  a stale low floor is final, so when the write then teaches the real floor, the re-ask can drop a
  second window where dropping only that one would have been enough.
- **Files:** `TE` (`AdmissionResult.droppedIDs`, drop bookkeeping, `finishRefusedAttempt` branch,
  `tileWindows`), `AR` (`noteDropped`, `fitDropCause`), `WM` (drain `takeFitDrops`, skip the prompt),
  tests.
- **Tests first:**
  - `TilingEngineVerifiedLayoutTests`: `testParkedRevealWhereNothingFitsDropsOneAndLeavesNoTileOverlap`
    (three windows; `.floors` mode such that only two fit; after the call no two tile frames overlap),
    `testParkedRefusalReasksAndStacksWithinTheBudget`,
    `testParkedFollowUpWithoutBudgetDropsTheOverlap`,
    `testRetileWithin250msDoesNotWriteTheDroppedWindow`.
  - **Changed on purpose:** `testHiddenOriginalsAreNotRestoredAfterKnownPositionRefusal`
    (`:674-691`). Its comment and assertions stop saying the candidate writes simply stay. It now
    asserts the re-ask ran with no rewrite (still 4 size writes), no drop, no overlap, and the same
    `.degraded(geometryMismatch(401), outsideUsableFrame(401), attempted: false)`. Reason: the
    `.refused` branch is no longer a dead end (3.9). The commit body says so.
  - `AdmissionRecoveryTests`: `testADroppedIncumbentFloatsInPlaceAtTheNextTurn`,
    `testADroppedIncumbentGetsNoRulePrompt`, `testADroppedIncumbentOnAHiddenWorkspaceWaitsForTheReveal`,
    `testADroppedIncumbentNeverShakes`.
  - `HandleDisplayChangeTests.testMigrationWhereNothingFitsQueuesADrop`;
    `LayoutRestorerTests.testHiddenRebuildWhereNothingFitsDropsTheFewest`.
  - `RefusedLayoutFeedbackTests` background retile still never shakes (`:122` stays green).
- **Docs:** `docs/tiling-algorithm.md` "Refusals, incumbents and slot memory" (an incumbent can now
  float in place, and why), "Restoration correspondence is not tiled validity" and the sentence at
  `:728-730` (parked originals: re-ask, overlap check, drop), "Admission recovery" (the incumbent
  channel), "Known limitations". `docs/debugging.md`: the drop lines and how to read
  `cause=fitDrop`.
- **Exit:** suite green. No interim suffix left (`grep "no drop channel yet"` is empty).

### P3b: swap, move and float→tile (after P6)

- **Goal (coordinator decision, provisional pending Zach).** Two tiers. Toggle and resize refuse
  before writing (P3). Swap, move, batch move and float→tile keep d224eb5's one visible retest per
  press, with learned floors set aside for the incoming or swapped windows and the destination's
  tenants. A real refusal rolls back and shakes.
- **Conditions.** A retest never writes a parked or hidden tenant on screen. A retest whose rollback
  is refused goes to P6's no-fit outcome (reshape, then float the fewest), never a degraded overlap.
  When a retest is accepted under a learned floor, log `learned floor was stale: …` and make sure the
  floor is lowered, so the next press needs no retest.
- **Findings carried from the P3 reviews.** The float→tile outlook and `forceInsertWindow` must place
  the window the same way, with one visible slot per press. `lowerIfAccepted` lowers only more than
  10 pt under a floor while `LayoutFit` accepts within 5 pt; align them. `wholeTreeRefusal` must
  refuse on a failed insert or `.cannotFit`, label structural refusals, and read the incoming floor
  without the bypass. Swap judges both sides before the glide and before any write. The move outlook
  judges the tree the pass builds (the focused tile's split target, #79).
- **The P4 move scope.** P4 runs `moveToWorkspace`, `moveWindows` and `revalidateAdmission` inside
  `TilingEngine.keepingPreShape`, so they keep HEAD's pre-shape. The scope is wider than the move's
  own pass: a follow switch onto a hidden target reveals the destination's incumbents unjudged, and
  a reveal that carries a parked mover pre-shapes the whole workspace. A hidden side-by-side tree
  that only fits stacked, revealed by a move with follow, still writes side by side. That is the
  bug's shape. P3b narrows the scope to the mover's own pass (or the destination key), judges the
  follow reveal, and removes the scope when the two tiers are in. It also flips
  `testAMovePassWritesTheSameFramesAsBeforeTheGate`, which records HEAD behavior.
- **P3b as built.** The policy an attempt starts with is set once on the attempt and every
  follow-up reads it; it never changes from user to automatic partway. A user action (toggle,
  resize, swap, single move onto a visible workspace, float→tile, maximize) that can't fit writes
  the pre-press tree back, shakes and never returns accepted; only if that write fails does the
  no-fit outcome run. Each attempt owns its drops: `endAttemptDrops` routes them on every exit and
  an attempt asserts it starts with none. Swap order: as it stands, reshaped (steps 1-2), retest
  under the bypass, reshaped under the bypass; a swap refused for a parked or off-screen tenant
  shows no glide and writes nothing. A move or batch move onto a hidden workspace keeps d224eb5
  (settled at the reveal). Batch move (restore, relaunch handoff) stays automatic, with HEAD's
  leaf-only outlook; the gate judges its pass whole. Float→tile inserts into the tree its outlook
  judged. Lowering uses the 5 pt slack. `layoutCanAccommodateKnownMinimums` is gone;
  `keepingPreShape` is a test seam; `NewcomerRefusal` remains for the startup path. Two last fixes
  (a cross-screen swap drop routed by the tree that holds it; the maximize end leaving out drops)
  have no test that reaches them.
- **Start from** the first P3 diff, kept at `~/Scratch/hyprmac-layout-fit/p3-full/`.
- **Tests:** the visible retest that refuses (rollback, shake, no overlap); the parked-tenant case (no
  tenant written on screen); a refused rollback reaching the no-fit outcome; an accepted retest
  clearing the stale floor for the next press.

### P7: tiled drag on the shared rule

- **Goal:** the drag's whole-tree check uses `LayoutFit` and the shared floor rule.
- **What changes for the user.** Today the drag counts seeded floors and sets app hints aside
  (`dragMinimumSize`, `TE:520-525`), with 5 pt slack in the adjust and 20 pt in `crowded`. With the
  shared rule, seeded floors stop refusing drops, and the margin becomes 5 pt. The drag keeps its
  own floor closure, so app hints stay set aside, as the drag's doc comment requires. That is a
  material change at the margins, so it stays its own phase. If Zach wants no change to drag
  behavior, defer P7 and keep `adjustedLayouts` + `crowded` (open question Q7).
- **Files:** `TDT`, `TE` (`dropTiledDrag` passes the closure), tests.
- **Tests first** (`TiledDragTransactionTests`, `TilingEngineTiledDragTests`):
  `testDropRefusedWhereCrowdedRefusedOnEvidenceFloors` (parity), `testDropNeverFlipsTheAxisTheDragChose`
  (the drag's edge insert is a user pin), `testASeededFloorNoLongerRefusesADrop` (change, on purpose),
  `testCrossMonitorDropJudgesBothTrees`.
- **Docs:** `docs/tiling-algorithm.md` "Pointer target insertion", "Dropping on another monitor".
  `docs/debugging.md` "Tiled drag decisions and drops across monitors".
- **Exit:** suite green; live drag check in L2.

- **P7 as built.** The drag judges with `LayoutFit` user policy through its own floor closure
  (`dragFitFloor`: a borrowed app hint reads as none). Preview, same-tree drop and cross-monitor
  drop share one `fit`; a cross drop judges the release tree, then the source, before any write.
  Seeded floors no longer refuse; the margin is 5 pt (the old `crowded` accepted drops up to 20 pt
  short). A swap or drop, which makes no pin, can turn free splits to fit, like the keyboard swap.
  A drag resize changes ratios only: it stops at a floor, and is refused with the old feedback
  when it cannot move or would need an axis turn. `adjustedLayouts`, `crowded` and
  `dragMinimumSize` are gone. A drop whose write and restore both fail still ends degraded.

### L2: live, on the hub, after P7

See section 5. Exit: every item passes, or a failure is written up with its log lines before any
merge.

### P8: false-floor behavior fix (conditional)

- **Runs only if** L1b, or a later MacBook capture, confirmed the cause. Without a confirmed
  cause, P8 does not run: ship P1b's line, keep behavior, and ask Zach (D4).
- **Shape depends on the cause.** If H1 or H2 (the window kept its old size after a parked,
  position-first write): a floor whose readback equals the pre-write size on that axis is not
  recorded as `observed` from a position-first pass. It is retested on the next same-screen pass
  by not pre-shaping for it. If H3 (stale read): treat a `server=` mismatch as `.unknown`, not a
  refusal.
- **Tests first:** flip `testParkedRevealThatKeepsItsOldWidthStillRecordsAnObservedFloor` on purpose;
  add `MinSizeMemoryTests` and `FrameReadbackPollerTests` cases with `LaggingSizeApp`
  (`FrameReadbackPollerTests.swift:1073-1121`, `sizeLag` above the 240 ms settle).
- **Docs:** `docs/debugging.md` (what the line means now), `docs/tiling-algorithm.md` "Min-size memory".

---

## 5. Live checks on the hub

The hub is `zacharys-mac-mini`: macOS 15, one display, 1920x1080, usable `0,25,1920,970`, named
`Built-in Display` (from `hmt screens`), so the key is `Built-in Display:1920x1080`. Check it again
with `hmt screens` before writing the snapshot.

Tools: `~/Scratch/hyprmac-macbook-tests/bin/hmt` and `HMTest.app` (built by `build-tools.sh`).
`hmt app <pid> open <title> <w> <h> <minW> <minH>` opens a resizable window with that
`contentMinSize`. `hmt wins <pid>` reads frames. The harness scripts in
`~/Scratch/hyprmac-min-hint-live/` (`lib.sh`, `backup.sh`, `cleanup.sh`, `hold-lock.py`) are the
newest template.

### Safety recipe (every live run)

1. **Lock.** `mkdir ~/Scratch/hyprmac-hub-lock || exit 1`, then write an owner file with the branch
   and time. If `mkdir` fails, someone else holds it: wait and retry. Never remove a lock you did
   not take. Never chain the lock with `;`.
2. **Back up.** `tar` the real `~/Library/Application Support/HyprMac/`. Save
   `hidutil property --get UserKeyMapping`. `defaults export com.zachgray.HyprMac.debug` and
   `com.zachgray.HyprMac` to files (note if one is missing). Copy the iCloud `config.json` and its
   mtime. `winsnap save`.
3. **Scratch home `H`.** Create `$H/Library/Application Support/HyprMac`,
   `$H/Library/Mobile Documents/com~apple~CloudDocs/HyprMac`, `$H/Library/Logs/HyprMac`. Copy
   `config.json` to both config spots. Edit it: `windowRules = []`, and `excludedBundleIDs` plus every
   running foreground bundle except `com.zachgray.hmtest`.
4. **External control.** Copy `monitor-config.json` into `$H/Library/Application Support/HyprMac/` with
   `"externalControlEnabled": true`. Without it every link is ignored.
5. **Instance lock holder.** `python3 hold-lock.py "$HOME/Library/Application Support/HyprMac/instance.lock" &`,
   so a stray real-home copy started by a link quits.
6. **One HyprMac at a time.** `pgrep -xl "HyprMac Debug"; pgrep -xl HyprMac` must be empty before
   launch.
7. **Launch.** `CFFIXED_USER_HOME=$H nohup "$APP/Contents/MacOS/HyprMac Debug" >> out/stdout.log 2>&1 &`.
   Wait for `first poll` in `$H/Library/Logs/HyprMac/com.zachgray.HyprMac.debug.log`.
8. **Drive by links only.** `open -g -a "$APP" "hyprmac://action/<name>"`. Use ws4 and ws5. Never
   switch to ws1 before quitting: it focuses Messages.
9. **Quit.** `open -a Finder` first. Quit test apps. `kill -TERM <exact HyprMac pid>`. Never
   `kill -9`. Kill the lock holder.
10. **Restore and verify.** Import both defaults domains. `winsnap restore`. `diff -r` the real App
    Support against the backup. Compare the iCloud `config.json`. `hidutil property --get UserKeyMapping`
    must match the backup (empty on the hub). Then remove the lock you took.

### Builds

- **67cf0c6 build** for L1a: `scripts/build-debug.sh` on a clean checkout of 67cf0c6 (this
  worktree before P1). Copy `HyprMac Debug.app` into `~/Scratch/hyprmac-layout-fit/67cf0c6/`.
- **P1b build** for L1b, **P7 build** for L2: the same way, into their own folders.
- Per-run output (logs, `hmt wins` dumps) stays in `~/Scratch/hyprmac-layout-fit/runs/<date>-<item>/`.
  Nothing from a run goes into the repo.

### L1a: the overlap on 67cf0c6

1. Before launch, write `$H/Library/Application Support/HyprMac/layout-snapshots.json`. It is loaded
   once at init (`LSS:181-184`).

   ```json
   {
     "Built-in Display:1920x1080": {
       "schemaVersion": 1,
       "displayKey": "Built-in Display:1920x1080",
       "timestamp": "2026-12-04T18:00:00Z",
       "isManual": true,
       "workspaces": [
         { "workspace": 4,
           "root": { "split": { "ratio": 0.5, "userSet": false,
                                "left":  { "leaf": { "bundleID": "com.zachgray.hmtest", "title": "A" } },
                                "right": { "leaf": { "bundleID": "com.zachgray.hmtest", "title": "B" } } } } }
       ]
     }
   }
   ```

   No `override` key means no pin. `isManual: true` keeps an auto-save from replacing it.
2. Launch. `switchWorkspace?n=4`.
3. Start `HMTest` and open `A` and `B`, each `1000 400 1000 300` (min 1000x300). 1000 + 1000 + gap
   is wider than the usable tile width, so only a stack fits. Each stacked tile is about 473 tall,
   above 300. Record how admission placed them (expected: stacked).
4. `switchWorkspace?n=5`. Both park at the hide corner.
5. `restoreLayout`. ws4 is hidden, so the restore publishes side by side, unverified.
6. `switchWorkspace?n=4`.
7. Expected on 67cf0c6: `write order: … position-first (parked) target=<~948>x…` for both,
   `verified layout candidate failed`, then `adjusted layout cannot resolve observed constraints — restoring`
   or `adjusted layout skipped`, then
   `verified layout degraded: … restoration=outsideUsableFrame(<id>) attempted=false actual=[…]`.
   `hmt wins` shows the two frames overlapping.
8. Round 2 (floors now known): `switchWorkspace?n=5`, `restoreLayout`, `switchWorkspace?n=4`. Expected:
   the pre-shaped candidate and `adjusted layout skipped: … a known minimum rules it out`, then the same
   degraded overlap. This is the 15:58 shape.
9. Optional: `focusDirection?dir=left` from the right window. Expected: no focus change.
10. Note in the run folder whether the floors were `seeded` or `observed` before step 6 (the
    `.debug` `min-size record:` lines in the file log).

### L1b: the false-floor attempt (P1b build)

- Todoist is not installed on the hub (checked 2026-12-04). Installing it is Zach's call. Without it,
  a synthetic app only shows the mechanism, not Todoist's cause.
- Synthetic app `SizeHold` (new, in `~/Scratch`, not the repo; about 60 lines of AppKit, scout C's
  sketch): flags `--title`, `--frame`, `--min w,h`, `--hold-after-move-ms N`, `--mode revert|defer`.
  After a move out of the hide-corner sliver it either puts its old size back (revert, H2) or applies
  the new size late (defer, H1). It must not use a temporary `minSize`, which would show in the
  declared limits.
- Steps: harness as above, plus `defaults write com.zachgray.HyprMac.debug HyprMacFrameWriteTrace -bool YES`
  (export before, import after). Open two `SizeHold` windows on ws4, stacked. `switchWorkspace?n=5`. Make
  the next reveal narrower: `restoreLayout` with a side-by-side snapshot, or move a third window to
  ws4. `switchWorkspace?n=4`.
- Expected: `declared vs enforced … verdict=declaredLow`, the new
  `floor from an unchanged size: … positionFirst=true … before=… read=…`, and
  `frame write trace: … frames=[before→…,position→…,size→…,size2→…]`.
- What it proves: that the line fires and what it prints for H1 and H2. It does not prove Todoist's
  cause. The hub has one display, so it cannot reproduce the cross-screen reveal (H6). Confirming
  the cause needs a capture on the MacBook with Todoist, the P1b line and the write trace. Ask Zach
  before deploying a Debug build there (`docs/laptop-debug-deployment.md`).

### L2: the fix and regressions (P7 build)

Fix:
1. Repeat L1a steps 1-6. Expected: no `verified layout degraded` line; a `layout fit: ws=4 … verdict=reshaped(…)`
   line (from the re-ask if the floors were seeded, else from the gate before any write); `hmt wins`
   shows A over B with no overlap.
2. Repeat L1a step 8. Expected: the gate stacks before any write. No refused write in the log.
3. Traversal: `focusDirection?dir=up` and `dir=down` move focus between A and B.
4. Nothing fits: three windows `1000 500 1000 450` with a three-way side-by-side snapshot. Expected:
   two stacked, one floated in place, no shake, one `layout fit: … verdict=cannotFit drop=[<id>]`
   line and one `admission recovery fallback: policy=floatInPlace floated <id> in place …` line,
   no rule prompt.

Regressions (each with its log lines saved):
- New window: open `C` with a small min on ws4. It tiles; nothing else floats.
- Swap: `swapDirection?dir=down` between A and B; a swap a known floor rules out beeps, shakes, and
  writes nothing.
- Toggle: `toggleSplit` on the stack. Expected: `toggleSplit refused: shaking wid=…` and no
  `write order` line for that press.
- Resize: `resizeDirection` toward a floor stops at the floor with no shake.
- Move: `moveToWorkspace?n=5` and back; a move into a workspace that cannot fit is refused with a beep.
- Float toggle: `toggleFloating` twice.
- Switches: ws4 ↔ ws5 several times. No overlap, no `degraded`.
- Hover focus: move the pointer over each tile (`hmt move`, only while HMTest is front). Focus follows.
- Tiled drag (P7): one drop inside ws4 with `hmt axdrag`.
- Pause and resume: `toggleTiling` twice. Expected: `layout fit: … source=resume` only if something
  changed; no overlap.

### What the hub cannot check

- A real unplug, display migration between screens, and tree collisions. Unit tests with
  `SyntheticScreen` and `DisplayManager(screenSource:)` cover them.
- A cross-screen reveal from a hide corner on another screen (H6), and so Todoist's real cause.
- A portrait screen and a screen turned in place.
- macOS 27 behavior.
- Todoist itself (not installed).

These need the MacBook and its displays. That is Zach's call after L2.

---

## 6. Rollback

Each phase is one commit with its tests and docs. Revert with `git revert <sha>`, newest first.

| Phase | Revert | Depends on it |
|---|---|---|
| P0 | `git revert` | nothing |
| P1 | `git revert`. Entries `load()` already dropped from a user's `layout-snapshots.json` stay gone. They named no real setup | nothing |
| P1b | `git revert` | P8 |
| P2 | `git revert` (nothing calls it) | P3-P7 |
| P3 | revert P7, P6, P5, P4 first | P4-P7 |
| P4 | revert P7, P6, P5 first. P3 alone gives today's behavior for background passes | P5-P7 |
| P5 | revert P6 first. Publish points go back to publishing unjudged trees | P6 |
| P6 | `git revert`. P4 and P5 fall back to the interim rule: logged, today's behavior, nothing floats | nothing |
| P7 | `git revert`. The drag goes back to `adjustedLayouts` + `crowded` | nothing |
| P8 | `git revert`. Floors are recorded from that evidence again | nothing |

A revert that removes or adds a file needs `xcodegen generate` in the same commit.

---

## 7. Risks

- **The hot path.** The gate runs on every pass: every reveal, poll retile and drift re-apply. The
  common case is "fits as is". It must cost one O(n) pass with no clone, no allocation per node
  beyond the extents, and no log above `.debug`. The `.debug` line carries `took=<µs>`. Check on the
  hub in L2 that it stays well under 100 µs for 8 windows. The in-place check must stay first (A1).
- **Policy change: an incumbent can float.** Today geometry refusals "leave assigned windows on their
  workspace" (`docs/tiling-algorithm.md:9-13`). After P6, an automatic event can float an incumbent in
  place when nothing fits. It keeps its workspace, and nothing shakes.
- **Policy change: a user pin breaks after a display change** (D3), including restored fallback pins,
  which `LayoutTreeCodec.build` turns into user pins.
- **The false floor still reshapes until P8.** With Todoist's 1064, the gate stacks Messages and Todoist
  where side by side would have fit. That is better than an overlap, but it is still a wrong layout from
  bad evidence. Only the in-place acceptance or an accepted smaller size lowers it. P8 is conditional.
- **Swap margins move.** `swapFit` counted seeded floors with 20 pt tolerance. The shared rule ignores
  seeded floors and uses 5 pt slack. Some swaps refused today will go through, and a few at the margin
  will be refused. Tests in P3 pin both.
- **Drag margins move** if P7 lands (same reason). It can be deferred.
- **Arrivals may rearrange incumbents** if the design's ladder order is kept (reviewer note in 3.6).
- **A dropped window on a hidden workspace** sits in no tree, not floating, until the reveal. If the
  reveal never comes it stays that way. Occupancy counts assignment, so the menu bar and Hypr+F do
  not change. Ghost windows keep their workspace, as the hard rule says.
- **Callers with no drop owner** (`endMaximize`, `removeWindow`'s retile, `tileScratchpad`) refuse before
  writing and mark the key on `.cannotFit`. The next `tileWindows` owns the drop, but nothing
  schedules it (open question Q6).
- **Root swaps on live trees.** On `retile` paths the attempt tree is the live tree (A8). A reshape
  adopted there becomes live at once, which is right on acceptance. A wrong root swap on a keep path
  would publish an unverified shape; tests cover all four paths.
- **Overlap with `refactor/window-handle-owner`.** That branch (local, unmerged, "no merge until done")
  changes: `FloatingWindowController`, `HyprWindow`, `WindowManager`, `WorkspaceManager` (the
  `revealWrite` signature), `WorkspaceOrchestrator`, `ActionDispatcher`, `AccessibilityManager`,
  `FrameSizingFailure` (a new case, `.enhancedUIUnreadable`), `FrameSizingIO`, `FrameSizingTransaction`,
  `FrameReadbackPoller` (one line in `learningRefusal`, `FRP:466`), `AXFrameWriteBatch`, `ParkAttempt`,
  one line in `TilingEngine` near `:2767` (inside `updateTreeMembership`), `HandleDisplayChangeTests`,
  the three docs, and `project.pbxproj`. Conflict points with this plan:
  - `FrameSizingFailure`: its new case must get an arm in `refusingWindowIDs` and in every switch this
    plan touches. This plan adds no failure case, only an outcome case.
  - `FrameReadbackPoller`: P1b edits `Observation` and its construction site; that branch edits
    `learningRefusal`. Different lines.
  - `TilingEngine` `updateTreeMembership`: P6's possible skip set edits the same function.
  - `ActionDispatcher.refusalTarget`, `WorkspaceOrchestrator` switch arms, `WindowManager` wiring,
    `FloatingWindowController` float paths: small, mechanical conflicts.
  - `HandleDisplayChangeTests`: P5 adds tests there.
  - The three docs: both branches add sections. Merge by hand.
  - `project.pbxproj`: never merge by hand. After a rebase, run `xcodegen generate`.
  Decide the merge order before P3 (open question Q9).

---

## 8. Open questions

| # | Question | Default in this plan |
|---|---|---|
| Q1 | Retile All (Hypr+R): automatic or user policy? It is a key press, but its pass is a retile of every visible workspace. Automatic can float a window | **Provisional, pending Zach:** automatic. Retile All is the user asking HyprMac to fix the layout, so a refusal with a shake would leave him stuck |
| Q2 | Seeded floors only steer, and only when something must move. Is that the meaning of "rank otherwise-fitting shapes and ratios"? | **Provisional, pending Zach:** yes, as in 3.2. Seeded guesses stay advisory, as today |
| Q3 | Should a move's user policy allow automatic axis flips in the destination (ladder step 2), which rearranges tiles the user did not touch? | **Provisional, pending Zach:** yes, steps 1-2. Moves keep the user-action rule: never a user pin, never a float, else refuse with a shake |
| Q4 | Arrival order: drop newcomers before dropping user pins or rebuilding incumbents? | Decided by the coordinator: yes (3.6) |
| Q5 | A keyboard resize that cannot move at all (the current ratio is already at the floor): silent, as today's adjusted pass, or a shake? | silent, as today |
| Q6 | `.cannotFit` on paths with no drop owner (`endMaximize`, `removeWindow` retile, `tileScratchpad`): schedule a `tileWindows` for the key, or wait for the next poll or reveal? Scratchpad keys never reach `AdmissionRecovery` | refuse before writing, mark, wait |
| Q7 | P7: move the drag onto the shared rule (seeded floors stop refusing drops; 5 pt margin), or keep the drag's own check? | P7 as a separate phase; defer if Zach prefers no change |
| Q8 | A max-splits change leaves deeper trees as they are. Should `LayoutFit`'s rebuild step also enforce the new depth? | no; depth unchanged |
| Q9 | Merge order with `refactor/window-handle-owner`: land it first and rebase this branch, or the other way? | decide before P3 |
| Q10 | Should `LayoutTreeCodec.build` restore fallback pins as automatic pins instead of user pins? It is a separate bug, found by scout B | out of scope; note only |
| Q11 | Snapshot key form: predicate on the key string, or an optional `displayKey`? | Decided: predicate, built in P1 (3.14) |
| Q12 | The incumbent drop on a hidden workspace waits for the reveal. Acceptable, or float it at once since `floatInPlace` only flips state? | wait, as the design says |
| Q13 | L1b without Todoist only shows the mechanism. Install Todoist on the hub, or go straight to a MacBook capture? | Decided by the coordinator: a synthetic repro does not confirm the cause. Ship the line, keep the behavior, ask Zach. The MacBook is not touched |

---

## 9. Round 2 (next first), as built

Everyday behavior now matches 67cf0c6 unless windows truly can't fit.
"Truly can't fit" means next's own tree leaves an evidence floor short by
more than 5 pt, or tiles overlap or can't be placed.

- **Gate.** An automatic pass builds next's tree (`nextShape`): the tree as
  it stands, pre-shaped by `adjustForMinSizes` for known floors. When it
  meets every evidence floor, the pass writes it through next's path. No
  adopted root, no new automatic pin, no ratio nudge, no forgotten
  boundaries. Next's in-place order is back (A8 reverted). The ladder,
  Stage C included, runs only when that tree breaks.
- **After a refusal.** Next's flow is back: adjusted pass, rollback,
  stranded newcomers, the 250 ms retry. `topologyRecoveredTree` is back
  under next's exact condition (`admissionTopologyRecovery`, empty key,
  every window a newcomer). The re-ask stays only for the parked dead end.
- **Parked follow-up (A9).** It re-asks and drops only when the attempt
  learned a size conflict and did not time out. After a timeout it stays
  degraded, as next does, and the next pass fixes the frames.
- **Publish points.** A tree that fits is published unchanged. Only a
  reshape or a `cannotFit` changes it. The collision pre-merge judge and
  its automatic-pin drop are gone; the merged tree is judged once.
- **Kept.** The automatic gate ("next first", then the ladder: reshape,
  then drop), the parked follow-up and the re-ask for automatic passes,
  attempt-owned fit drops (`passFitDrops`, `endAttemptDrops`,
  `routeFitDrops`, `fitDroppedIDs`, `takeFitDrops`), the publish points
  (`judgeForPublish`), and the log-only lines. MinSizeMemory lowering,
  AdmissionRecovery centering and the restore hand-off are next's again
  except for fit drops (step I-3 below). The user-action gates are gone
  (step I-2 below).
- **Unnamed display key (D5).** Commit 613124b is reverted on this branch.
  Snapshots save and restore under a key with an empty display name, as
  in next. The change lives on the local branch
  `fix/unnamed-display-snapshot-key`.
- **Tests.** `NextParityTests` passes on 67cf0c6 and on this branch
  with the same expected strings (50 scenarios after step I-4).

### Step I-2: user actions as next

The branch's user-action changes (P3, P3b, P7) are reverted to 67cf0c6.
Everyday behavior is next's except where windows truly can't fit, and
that fix lives only in the automatic passes (892cde4).

- **User actions keep next's pre-shape.** Toggle split, the keyboard
  resize, swap and its undo, float→tile and the maximize fill pass
  `keepsPreShape: true`. They never reach the ladder, the re-ask or the
  parked follow-up. The debug line is now `layout attempt: … source=…
  preShape=<true|false> gen=…`.
- **Toggle split and resize write as next.** They start a generation,
  change the tree and retile. Next's adjusted pass may settle a refusal.
  When the outcome is not accepted, the snapshot comes back and the red
  shake follows. There is no refuse-before-writing check and no
  `.refusedBeforeWriting` outcome. A resize does not stop at a floor, and
  a no-op resize starts a generation again, as in next.
- **Swap, drag and moves are next's.** The swap preflight is
  `layoutCanAccommodateKnownMinimums` again, so a seeded floor can refuse
  a swap. `TiledDragTransaction.swift`, `WorkspaceOrchestrator.swift` and
  `ActionDispatcher.swift` are next's files, with `dragMinimumSize` and
  the 20 pt crowded check. Moves go through the automatic gate.
  `retesting` only marks a retest's passes as `source=retest`.
- **Removed.** `FitGate.policy`, `FitGate.retest`, `FitGate.preAction`,
  `pressDrops`, `routePressDrops`, `admitByPress`, `Retest`, `pressing`,
  `pressTrees`, `preActionTree`, the `fitPolicy` parameters and
  `dragFitFloor`. `LayoutFit.Policy.user` stays, with no engine caller;
  its tests pin steps 1 and 2 alone.

### Step I-3: floors, recovery floats and restores as next

- **Floor lowering.** `lowerIfAccepted` and `lowerAppHint` use next's
  `lowerMinSizeAcceptedDeltaPx` (10 pt) again. A floor 5 to 10 pt over
  an accepted size stays, and the next pass pre-shapes its slot for it,
  as next does. Nothing else needed the 5 pt rule: presses are next's
  flows since I-2. The `learned floor was stale` line uses the same 10 pt
  gate, so it never claims a floor came down when it did not.
- **Centering.** `AdmissionRecovery.bringOnScreen` runs only for a
  window the fit check left out: a fit drop (`record.fitDrop`) or a
  newcomer it turned away (`record.fitRefused`, from
  `AdmissionResult.fitRefusedIDs`). A fixed-size window, a newcomer the
  retry gave up on and one smart insert refused float where they stand,
  as next.
- **Restore hand-off.** `LayoutRebuildOutcome.rejected` has next's shape
  again. The engine names a rebuild's fit-dropped arrivals in
  `rebuildFitDroppedNewcomers`. A refused visible rebuild hands off only
  those. A newcomer smart insert turned away is left where it stands, as
  next.
- **Unnamed display key.** Reverted (see above).
- **Left in place.** The `keepingPreShape` test seam has three callers
  whose windows are wider than the screen, so removing it means rewriting
  those tests. `LayoutFit.Policy.user` pins steps 1 and 2 in 17 solver
  tests. Both stay, with no production caller.
- **P3b tests.** The maximize end's drop filter
  (`applyTrackedLayout`) matters only for a parked follow-up's own
  `chooseDrops`, whose drop is still in the pass's tree.
  `testAMaximizeEndAfterAParkedDropNeverWritesTheDroppedWindow` reaches
  it and fails with the filter removed. The cross-screen swap's drop
  routing is gone: swap and its undo pass `keepsPreShape: true`, and
  every drop site skips such a pass. `routeFitDrops` still looks for the
  holder's tree, but no swap reaches it.
- **Open.** A parked newcomer that smart insert turns away on a reveal
  (never admitted, no room beside the rest) floats where it stands, in
  the hide corner, as next. The branch used to center it.
  `testAWindowSmartInsertLeftOutOfARevealFloatsWhereItStands` now pins
  next's outcome. Centering it again would need a decision.
- **Tests.** `NextParityTests` has 47 scenarios and passes on 67cf0c6
  and on this branch with the same expected strings.

### Step I-4: next's adjusted pass decides first

- **Adjusted pass counts as next's tree.** Next's pre-shape never moves a
  hand-set ratio. Next writes it, is refused, and its adjusted pass gives
  the ratio way (`givingWayOnUserSet`) and fits. The branch sent that
  case to the ladder, so it wrote fewer setters in fewer rounds. Now
  `nextShape` also asks `nextAdjustedPassSettles`: next's adjusted pass
  run on the pre-shape at the known evidence floors, with next's
  `resolves` check and every evidence floor held. When it settles, the
  pass writes the pre-shape and next's refusal and adjusted pass follow
  unchanged. `judgeForPublish` publishes such a tree unchanged. The
  ladder runs only when next's flow would still end short or
  overlapping, so a side-by-side that truly can't fit still stacks:
  Messages and Todoist (639 + 1064 on 1496), or 1100 + 850 on 1904.
- **Parked drops need the floors.** The parked follow-up drops only when
  `LayoutFit` finds no shape that holds the evidence floors. An overlap
  from a tile that landed in the wrong spot ends degraded, as next.
- **Log cause.** `noFittingSlot(<id>)` is recorded and logged only for a
  newcomer the fit check turned away (`fitRefusedIDs`). One smart insert
  refused logs no cause, as next.
- **Tests.** `NextParityTests` has 50 scenarios (three user-ratio cases
  the adjusted pass settles) and passes on 67cf0c6 and on this branch.
