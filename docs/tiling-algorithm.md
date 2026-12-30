# Tiling algorithm

HyprMac uses a binary space partition (BSP) tree with dwindle layout.
This document is the algorithm walkthrough; for the orchestration
surface that drives it, see `docs/architecture.md`.

## Refusals, incumbents and slot memory

Geometry-fit refusals return as data and leave assigned windows
on their workspace. A preflight-refused newcomer floats at the scheduled
recovery turn without another sizing attempt. Count-based initial assignment
is a separate policy (see "Forced insertion"). Float-to-tile never evicts a
neighbor into scratchpad.

Verified incumbent identity survives temporary tree removal and display
migration. It ends when the window leaves by an explicit move or is
admitted to another workspace, so a window that drifted to another screen
and is moved back is a newcomer again. Returning incumbents take slots
before newcomers and never become admission fallback targets. If returning
incumbents cannot all fit, the engine
writes nothing and keeps the whole key unverified. Adjustment uses guarded
refusal evidence and skips an adjusted write when the proposed frames cannot
accommodate the refused axes within the existing candidate allowance.

When an automatic change leaves no layout that holds every incumbent, the
fewest windows leave the tree. Automatic changes are a retile, a reveal, a
restore, a display change and a resume. The judge writes next's tree
when it fits, and reshapes first when it does not. Only when no shape fits
does it drop, and the dropped windows float in place through
the admission recovery at the next turn (`cause=fitDrop`). There is no shake
and no rule prompt, and one notice line names them. A dropped window keeps
its workspace. Tiles are never left overlapping without a drop. The last
window of a tree is never dropped: a lone tile overlaps nothing, so a
window wider than the screen stays tiled, overflowing, with its key marked
unverified. When every window fits nowhere alone, the one `LayoutFit`
drops last stays and the rest float. A dropped window that stands mostly
off its screen, such as one still parked in the hide corner, is centered
on that screen at its own size, clamped to the usable frame, before it
floats. One already on screen floats where it stands. A newcomer the fit
check turned away is centered the same way. Every other recovery float (a
fixed size, a newcomer smart insert refused) floats where it stands, also
on another display, and is centered on its workspace's screen only when no
display shows it. User actions run as in 67cf0c6 and never drop.

Display fingerprints refresh their input and are the sorted list of each
display's name and frame, plus the usable bounds. The physical display id
is not part of them, since it changes on some wakes without the desk
changing. Two displays cannot share a frame, so the name and frame identify
one. Every display reconcile invalidates active sizing, including a mode
change that leaves tree keys unchanged. Focus and informational actions keep
pending admission recovery.

A window discovery takes out of a tree for a poll or two — an AX read
that failed, a minimize, Cmd-H, a Space — remembers its slot: the subtree
it shared a split with, the side it was on, and the split's axis and
ratio (`TilingEngine.SlotMemory`). It goes back beside that subtree when
it returns, so the tree's shape stays the same; two that leave together come
back together, the restores running until none is left that can. A ratio the
user did not set is reset by the pass right after the restore. A memory is
kept while its neighbours are not in the tree. It is spent once they are, when
it belongs to another key, by the membership pass's smart insert, or by
`removeWindow`, which makes the window a newcomer wherever it lands next.
`removeWindowMembershipOnly`, which ordinary moves use, keeps it. A pin the user
set with `togglesplit` comes back as the user's pin.

A window that comes back after a verified close does not use its slot. Its app
no longer listed it when it went, so discovery never reserved it, and some apps
(Teams) reuse the id when the window reopens. A window on a Space its display
does not show is not a close, though its app does not list it either: the
window server still has it on that Space (see `docs/architecture.md`). Discovery reports it in
`WindowChanges.reopenedAfterClose`. `ActionDispatcher.applyChanges` drops the
memory with `TilingEngine.forgetRememberedSlot` before the retile, and the
window is placed like a new window: the focused tile first, then the walk. A
window back from a minimize, a Cmd-H, another Space or an app that did not
answer still goes back to its slot. A background tab shown again in its
group's frame is a tab switch instead (see **Native tabs**).

When such a return is on screen while its recorded workspace is hidden,
discovery drifts it to the workspace visible on the screen it opened on
(`WindowChanges.reopenedOntoHiddenWorkspace`). Drift skips floaters
otherwise, but not this one. A floater keeps the frame its app gave it, with
no tile, and `applyChanges` drops any floating frame its ghost saved before
the close. Left on the hidden workspace, the window reads visible there, and
the park repair (`WindowPlacement.repairParkedWindows`, after the pass) parks
it in the corner. That hid never-tile apps like Spotify on reopen.

A tiling pass resets ratios only when the membership changes. A split toggle,
a keyboard resize and every scratchpad pass also reset ratios the user did not
set. A pass over the same
members keeps the ratios the last accepted pass found, so a known minimum
is not probed again on every retile, and user-set ratios survive every
reset. A removal before the pass — discovery's, or an explicit one —
resets them itself, so a split skewed for a min-size app does not stay
skewed after that app is gone.

Smart insert pins the axis it chose at the split, so a later ratio change
cannot flip a stack into columns; the pin is automatic, not saved unless it is a fallback axis the rect would not
give back (that one is restored as a user pin), and
dropped when the tree's screen turns to the other orientation, by
migration or in place. A user pin, a restored fallback pin included,
gives way after a display change or a restore only when it blocks the
fit (below, "Trees published without a write").

## Tree shape

One `BSPTree` per `(workspace, screen)` pair, owned by
`TilingEngine`. Each `BSPNode` is either a leaf carrying a
`HyprWindow` or an internal node with two children and a
`splitRatio` in `[0.15, 0.85]`. Leaves and internal nodes are
distinguished by:

- **leaf** = `window != nil` or both children are `nil`
- **internal** = both children are non-nil

Empty leaves are a transient state used during compact and prune;
outside those paths every populated tree has window-bearing leaves.

`splitRatio` is enforced at the property setter — direct writes
clamp to `[TilingConfig.minRatio, TilingConfig.maxRatio]`. Out-of-bounds
ratios would put the layout math into states it is not designed for.

## Dwindle layout

A new window splits the focused tile when the pair fits there. Otherwise
it splits the deepest-right tile that fits (see **Smart insert**). Each
split picks the longer axis of the parent rect. The new window goes on
the right (horizontal split) or bottom (vertical split) of the tile it
splits. The one exception is a slot restoring a remembered boundary,
where the new window takes the side the old one vacated (see
**Ratio memory**). Windows opened one after another, each taking focus,
produce the characteristic dwindle spiral on wide monitors:

```
   +---------+
   | A       |
   |         |
   +----+----+
   | B  | C  |
   |    +----+
   |    | D  |
   |    | etc|
   +----+----+
```

`togglesplit` (`Hypr+J`) overrides the dwindle direction on the
focused leaf's parent via `splitOverride`. The override survives
until the next sibling restructure (insert / remove on that node).

### A refused layout key

`togglesplit`, the keyboard resize and the keyboard swap run the same
verified pass as any other layout, and only an accepted pass publishes. When the pass is refused,
the tree goes back to its snapshot and the windows to their frames (issue
#102 asked to keep the misfit layout instead; the rollback stays). So the
key does not look dead, `ActionDispatcher` gives the red shake once per
press, after the pass and all of its recoveries are done
(`ActionDispatcher.refusalTarget`):

- One window refused (`geometryMismatch`, `outsideUsableFrame`, or a
  setter it turned down, like Dia's -25205): the shake goes on that
  window, where the rollback left it. It need not be the focused one.
- An overlap or an eaten gap names a pair that matched their own tiles one
  by one, so neither is the misfit: the shake goes on the focused window.
- A timeout (`cannotComplete`, a spent deadline, readback samples run
  out), a gone or unreadable window, or a superseded pass refused
  nothing: no shake. The press may work the next time.

A refusal the adjusted pass fixes is accepted, not refused: a resize that
asks a window to shrink below what it takes stops at that width, with no
shake. Background passes (discovery retiles, admissions, the recovery's
retries, drift re-applies) never shake.

That stop also ends the hold: the engine reports it (`onResizeStopped`), and
`ResizeRepeatGate` skips the remaining key repeats and the presses queued
right behind it in that direction. A press queued after a step the other way
or another key still runs, and so does one made after the focus moved to
another window. The next real press tries again, because an app's minimum can
change. A pass nothing refused, such as a timeout, does not end the hold.
Repeats are also dropped while a resize is queued or
running, so none are left to run after the key comes up. Before, each repeat
wrote the too-narrow layout and put it back, and the queue kept two windows
bouncing for seconds.

Toggle split and the keyboard resize run as in 67cf0c6. They start a
layout generation, change the tree and retile with next's pre-shape
(`keepsPreShape`). Next's adjusted pass may settle a refusal, and may give
way on a user-set ratio to do it. When the outcome is not accepted, the
tree goes back to its snapshot and the shake follows, as above. Their
passes never reach the `LayoutFit` ladder.

Swap and float→tile run as in next, and their passes keep the pre-shape
too. The tiled drag runs as in next and does not pass through the gate at
all. Moves go through the automatic gate like any background pass (see
[Two-pass layout](#two-pass-layout)). A batch move's
callers, a layout restore and a relaunch, are automatic. Its outlook stays
the leaf-only check, and the restore's own judge shapes the rebuilt tree
(`judgeForPublish`).

The keyboard swap follows the same rule after its readback, with its own
text ("Not enough room to swap here") and a beep. A swap the fit check
refuses before anything moves still shakes the focused window: the known
minima rule out the swap as a whole and name no window. A move to a
workspace has its own red shake and is unchanged.

With no tile beyond the focused one on its own screen, the keyboard swap
continues past the monitor edge (#105): it swaps with the nearest tile on
the nearest enabled monitor that way, the one `Hypr+Ctrl+arrow` would move
to. Each window takes the other's leaf and workspace, and both trees keep
their shape. The fit check judges both screens, both are laid out in one
generation, and a refusal on either restores both trees and puts both
windows back, with the shake rule above. With no monitor that way, no tiled
window on its visible workspace, or the scratchpad layer up, the key does
nothing, as before. The target is picked only from that screen's tree, so a
window not admitted yet is never picked. Each arriving window ends a Hypr+F
maximize on its new screen, as a newcomer does; a refusal that restores the
trees brings the maximize back. It has no setting; 0.30 betas had it behind
the Experimental switch "Swap across monitors", and the
`HyprMacExperimental.swapAcrossMonitors` key it may have left is never read.

The swap asks no app before its glide starts. The target comes from the
focused window's tree (or the other screen's tree), judged by the trees'
intended rects, then the last frame read, then the window list. Held
windows are left out. The two swapped windows must answer a full-screen
read; one held or not answering ends the press with nothing moved and no
shake. Then the engine sends the glide every window's planned move, from the
tree alone, before any pass reads its members or writes a frame. Across
screens that is before both passes. The readback and rollback still decide
what lands. The pick used to walk every app, and the first
swap after an app went idle waited out its AX timeout (about 300 ms; across
screens the first screen's whole pass came before the glide too).
`Hypr+Ctrl+arrow` and the other moves to a workspace retile with the windows
already known (the last snapshot, less what the window list no longer shows
on screen and what is held) instead of a walk. Discovery admits anything
new on its own schedule.

The swap and the window moves fire once per press. Held past the first
key repeat (about 270 ms), one Hypr+Shift+arrow used to swap twice: the
second swap took the window on past the monitor edge while its app was
still applying the first, the app timed out, and the swap was undone
(swap-retry.log). Presses never overlap: each runs on the main thread after
the one before it returns. A timeout on a window arriving from another
screen (a cross-screen swap, `Hypr+Ctrl+arrow`) gets its retry before any
rollback: the pass waits 150 ms and writes the same frames again on the
timeout recovery's budget, as a tiled drag does. Other passes keep the
rollback-first recovery (`verified layout AX timeout recovery`).

## Ratio memory

A Cmd-H looks like a close followed by an open a poll or two later.
Without help, the window comes back at 50/50 and the user's manual
resize is gone. A native tab switch takes no window out of its tree (see
**Native tabs**); this memory covers a switch discovery could not pair.

When a leaf leaves a split, `BSPNode.remove` promotes the sibling and,
if the vanishing split was user-set and the sibling is a leaf, records
the boundary on it: `savedSplitRatio`, `savedChildWasLeft`, and
`savedSplitOverride`. The next `insert` on that leaf puts the new
window on the side the old one vacated and stashes the ratio in
`pendingSplitRatio` / `pendingSplitOverride`.
`TilingEngine.updateTreeMembership` calls `applySavedRatios` last, after
`resetSplitRatios`, so the restored boundary survives the reset and comes
back flagged `userSetRatio`.

Three limits are deliberate:

- **Only user-set ratios.** `adjustAxisRatio` writes min-size fudges
  without setting `userSetRatio`, and removals run before
  `resetSplitRatios`. Remembering those would pin a fudge forever. The exception is a fudge written
  onto a split the user already set (`givingWayOnUserSet`), which is remembered.
- **Only leaves.** An internal sibling already carries its own split.
  Saving the outer ratio onto it would push the boundary into an
  unrelated pair of windows.
- **Only the pending fields are consumed.** A node that inherited a
  leaf's saved boundary on the way up is never a restore target, so a
  promoted subtree keeps the split it already had.

The memory has no expiry, so a Cmd-H and an unhide seconds later both
work. Whichever window next inserts into that slot takes the boundary (a drag
drop clears the memory instead), which is the intended trade: the slot is remembered, not the window.

## Native tabs

Every native window tab (Terminal, Finder, any app with "Prefer tabs") is
its own window, and only the selected one is on screen. A background tab is
ordered out and missing from its app's AX window list, so it reads as
closed. macOS gives the selected tab the group's frame. A tab switch is
therefore one window leaving and another of the same app standing in its
frame. Treated as a close and an open, it retiled, put the shown tab in
another slot, and with focus follows mouse on sent focus to whatever tile
ended up under the pointer (#85).

A tab group is one tile. `WindowDiscoveryService.computeChanges` pairs the
two sides (`TabSwitchPairing`):

- A **leaver** is a known window missing from the walk, not held as
  unreadable, whose app runs and does not call it minimized or hidden with
  the app.
- An **arrival** is a window the walk read that discovery does not know:
  new, or a ghost back from hidden.
- They pair when they belong to one app and the arrival stands where the
  leaver was last read (`tiledPositions`, or the last walk that read it):
  origin within 4 points, width within 8, height within 32, since the tab
  bar comes and goes when the tab count crosses one. A leaver or an arrival
  with two candidates pairs with none and takes the ordinary path.

A pair is reported in `WindowChanges.tabSwitches`, in neither `goneIDs` nor
`newWindows` nor `returned`. The hidden tab becomes a ghost that holds no
slot, and the shown one takes its floating state.
`ActionDispatcher.applyTabSwitches` gives the shown tab the hidden one's
workspace and calls `TilingEngine.handOverLeaf`: the leaf gets the shown
window, with no removal, no insert and no retile. A maximize, the verified
admission and the slot memories that name the hidden tab move with the
leaf, as do a floater's maximize and saved frame and the scratchpad's
member record. The focus record and the border follow when the hidden tab
had them, and `refocusUnderCursor` does not run. A retile follows only when
the shown tab's frame is off the one the hidden tab had. Learned minimum
sizes stay per window. Switching back pairs the other way round.

Under key repeat the two sides often land in different polls. A leaver
with no arrival is held like an unreadable window (kept known and in its
tree, nothing written to it) for one of three reasons
(`TabHoldReason`), and `heldWindowIDs` carries it to the engine:

| Reason | Evidence | Lasts |
|---|---|---|
| `standIn` | The window server shows a window of the app in the leaver's frame that discovery does not know and the walk did not read: the app is busy. | 5 s per stand-in. Another window in the frame starts it again, so a held key on a busy app keeps the tile. |
| `unsized` | The walk read a new window of the app at 0×0: a new tab not sized yet. It is kept out of `newWindows` meanwhile. | 1 s |
| `orderedOut` | Nothing stands in the frame, the app does not list the leaver, the window server still has it off screen beside another off-screen window of the app (`WindowStacking.isOrderedOut`), and its AX element still answers. | 0.5 s |

Selecting a background tab sends only a main-window change. That event
polls when the app's focused window is one discovery holds as hidden, so
the tile takes the shown tab within a poll instead of at the next
reconcile. The window a hold waits on gets the quick re-polls, and
`secondsUntilAHoldEnds` asks for the poll that ends it. A hold that runs
out is a close.

A window ordered out with its AX element gone is a close, not a tab, and
closes in the same poll. AppKit destroys a window's element when the app
orders it out, but a background tab keeps its own. BetterTouchTool orders
its settings window out on close, beside other off-screen windows of its
own, and every close waited out the half-second hold. The off-screen
window's frame can't tell them apart: a background tab keeps the frame it
had when it was last shown, so after a tile pass resizes the group it
stands somewhere else.

What stays ordinary: a window its app destroyed with nothing in its frame
closes in the same poll (the last tab, or any plain close), and so does a
window its app keeps after a close when the app has nothing else off
screen. A close of a kept window beside another off-screen window of its
app (a minimized one counts) frees its space half a second late. Merge All
Windows is several leavers and one arrival, so nothing pairs. Dragging a
tab out leaves nothing missing. The admit-only pass during a workspace
switch leaves a new window in a missing known window's frame to the full
poll.

Known gap: while a tab is held, the caches still name it. A keyboard focus
move onto that tile focuses the background tab, and the app selects it
again. Hover cannot: the shown tab is the window under the pointer, and
it is not managed until it reads.

## Smart insert

A membership pass places each newcomer in this order:

1. **Remembered slot.** A window that left for a poll or two goes back
   where it was (see **Ratio memory**). A window back after a verified close
   has no remembered slot and is placed like a new window.
2. **The focused tile.** The window HyprMac last focused
   (`TilingEngine.splitTargetSource`, wired to the focus border's window
   or else `FocusStateController.lastFocusedID`), when the pair fits there.
3. **The walk.** The other leaves, deepest-right first.

`LayoutEngine.smartInsertFitting` walks the leaves right to left
(`allLeavesRightToLeft`), twice. The focused tile goes to the front of the
list, so the order is the focused tile then the rest in the first pass, and
the same again in the second. The first pass skips any leaf where the
resulting children would fall below `TilingConfig.minSlotDimension` (500 px)
on either axis. The second pass drops that preference. In both, the leaf
must be above the depth limit, the two windows' known minimums must fit the
split (`pairFit`), and a leaf with no axis pin or saved boundary may use the
other axis when the longer one does not fit. The first leaf that fits accepts
the insert. So a focused tile too small for the first pass loses to a roomier
tile, and wins the second pass only when no tile passed the first. On a
vertical 1440 px-wide display, the walk typically backtracks past the
deepest-right leaves and produces a 2×2 grid layout instead of a degenerate
dwindle spiral.

The focused tile counts only when the pass's tree already holds it once the
leavers are gone. A pass that fills an empty tree (startup, Retile All, a
layout restore) and a pass for another workspace or screen than the focused
window's insert by the walk alone. Within one pass, each newcomer smart insert
places becomes the focused tile for the next, as if it had opened and taken
focus. Several windows arriving together spiral out from the focused tile.
The fit checks that predict a pass (`canFitWindows`, the admission retry's
check, and the kept-length probe) use the same focused tile and hand-over.

Other inserts use the walk alone: a float-to-tile toggle and a move to
another workspace (the window being inserted is the focused one), the
tree of a scratchpad (main or custom), a rebuild, and a display change.

Two `.debug` tiling lines say which happened: `split focused tile: wid=<new>
beside <focused>` and `focused tile <focused> passed over: wid=<new> split
<tile>`. The `.debug` lifecycle line `smart insert fit at depth <n>` gives
the depth and slot size of every insert, probes included.

A newcomer macOS gives the keyboard takes HyprMac's focus record once it is
tiled (`ActionDispatcher.adoptFocusedNewcomer`, reason `new-window`). Without
that, a second window opened from the keyboard split the old tile again,
because the record only followed a hover or a click. It does not apply while
the scratchpad is up, while a menu is tracking, when a pin takes the user to
another workspace, or to a newcomer the pass refused.

Smart insert only proposes a slot. The automatic write gate (see
[Two-pass layout](#two-pass-layout)) then judges the whole tree before any
write:

- To fit an arrival, the judge may move ratios and flip free or automatic
  axes anywhere in the tree, the incumbents' included (steps 1 and 2).
- When those steps cannot fit the newcomers with the incumbents, the
  newcomers are dropped before any write and reported as refused. The
  incumbents alone then go on to steps 3 to 5. Those can flip their user
  pins, rebuild, or drop one of them, but only when the incumbents do not
  fit by themselves, for example after a gap change in the same pass.
- So an arrival never floats an incumbent, and never flips a user pin
  that only the arrival blocks.

A tree with no incumbents, such as startup into an empty key, takes the
whole ladder.

A move, a batch move and a revalidation retest go through the gate like
any pass. A retest's own pass is judged with the floors it sets aside read
as zero (see "Explicit revalidation"). Float→tile does not: it runs next's
smart insert on the live ratios, and its pass keeps the pre-shape.

If no leaf fits — every leaf is at the depth limit, or known minimums rule
out each pair — the pass logs `no fitting tile slot: wid=<id> ws<N> — staying
in place` and reports the window as refused on its `AdmissionResult`. The
window is not routed to another workspace and it is not floated on the spot.
It stays on its assigned workspace, exactly where it is, and
`AdmissionRecovery` decides what becomes of it.

A float-to-tile toggle gets one more chance than that. When the screen refuses
the slot's geometry, `forceInsertWindow` rolls back and tries the next leaf, up
to three in all, and logs `force insert slot refused: <id> beside <tenant>`. A
refusal of 20 pt or less reads as rounding and teaches no minimum, so the fit
check alone would choose the same slot on every toggle. A window that arrives
on its own gets a narrower version in its admission retry: another pass when a
refusal taught a new minimum and the fit check then finds a slot (see
[Admission recovery](#admission-recovery)). A refusal that taught nothing
still ends in the float.

## Max depth

`TilingConfig.defaultMaxDepth` is 3. A depth-3 tree has 8 leaves;
the smallest slot is 1/8 of the screen. Beyond the screen's depth, smart insert
returns no fitting leaf, and the window takes the refusal path above.

Per-monitor overrides live in `TilingEngine.maxSplitsPerMonitor`,
keyed by `NSScreen.localizedName`. The settings picker offers 1 to 7,
which is 2 to 128 tiles a workspace.

`TilingEngine.outerPaddingPerMonitor` overrides `outerPadding` per side,
keyed the same way, for a monitor with something on an edge that
`visibleFrame` does not keep out: a custom bar (sketchybar), the menu bar
set to hide, or an auto-hidden Dock on the left or right. The notch needs
nothing here, since `visibleFrame` already sits below it. Each side is
optional, and a side without an override, or a monitor without an entry,
pads with `outerPadding`. `TilingEngine.tilingRect` moves each overridden
edge of the usable frame by `override - outerPadding` (CG, y down: top is
`minY`, bottom is `maxY`), so the symmetric inset in `BSPTree` lands that
edge at the override. Each side clamps to half its screen dimension, and
two opposing sides that would meet keep 1 pt between them, so the rect
never inverts. `layoutRect(for:screen:)` hands that rect to every path:
tiling, smart-insert capacity, drop and insertion previews, verified
sizing, and `intendedTileRects`, which the drift monitor compares against.
A rollback still reaches the whole usable frame (`restorationRect(for:)`),
so a window standing in the strip of a raised edge goes back where it was.
Every scratchpad layer, main or custom, keeps its own inset region and ignores the override.

## Two-pass layout

No public macOS API predicts whether another app's window will accept a
rectangle. The model is transactional: propose, attempt, read back, then
publish or restore.

macOS apps with hard min-size constraints (Spotify, Messages, Xcode)
refuse to shrink past their floor. The first pass writes target
frames and reads back what the OS actually accepted. When pass 1
reveals an oversize, pass 2 redistributes the parent's split ratio.

The engine first captures every affected window's actual position and
size. A first pass whose every target is where its window already stands,
within one point in position and in size, and whose captured frames pass
the aggregate checks as they are, is accepted from that capture once a
second read finds every window exactly where the capture did. Nothing is
written and nothing is waited for (`verdict=accepted in place`, a debug
`frame attempt` line). Most passes are this: a workspace switch retiles
the other screen, a move retiles its source twice, a poll re-applies a
tree.  Any window off its target
runs the ordinary pass for the whole key. The tiled drop never takes that
shortcut: its originals are the press-time capture, not where the windows
stand at the release, and a drop always changes the layout.
`FrameSizingAttempt` applies each requested frame in resize–move–resize
order, retains AX write errors, and reads the complete layout back. Two
stable samples are required. Position may differ by at most one AX point.
Candidate size may differ by at most twenty points in either direction, which
covers apps that round a target to whole character cells, and the observed
frame is retained. Restoration uses one point in both size directions.
Aggregate safety does not borrow that tolerance. It runs on a separate
one-point slack, which is room for a readback that lands a fraction off a
half-point target. Containment holds the origin to one point and the far
edges to the slack, measured against the unpadded tiling rect (the usable
frame with any padding override applied), so a
rounded-up window grows into its own outer padding and stops there. Two
frames that overlap by more than the slack on both axes are rejected however
well each matched its own target. Gap erosion is capped at
`min(sizeOvershootTolerance, max(0, gap - slack))`: a rounded-up window may
eat a positive gap down to one point and no further, contact is a
`gapViolation`, past contact is an `overlap`, and a zero gap asks for no
separation at all.

The budget follows the gap, so a small gap leaves little room to round into.
Gap 2 tolerates one point; gap 1 tolerates none, and is only reachable from a
hand-edited config, since the settings slider runs 0 to 32 in steps of two. At
gap 0 there is no gap to erode and the pair falls to the overlap check, which
rejects an intersection over one point on both axes — and two tiles sharing a
full edge always share the other axis. So an app that quantizes its frame to
character cells will not hold a verified tiling at gap 0. At the shipping 8 pt
gap the budget is 7, which is one point short of the +8 height rounding this
repo measured from Terminal.app: a terminal on the shared axis of a top/bottom
split is refused, while the same rounding in a left/right split goes into the
window's own padding and passes.

Each attempt has a 0.36-second monotonic deadline and a 12-sample limit.
Time inside AX calls counts toward that deadline. Individual AX calls use
a 0.1-second messaging timeout; synchronous calls cannot be interrupted by
the Swift deadline. A window stable off its target waits at least 0.24
seconds before it is judged, counted from when its own last setter
returned. Slow writes to the windows before it do not spend that wait, so
a stale size read right after its write (Dia reports its old size for a
while) is never judged a refusal or learned as a minimum. The one thing
that may run past the deadline is that wait: when every window is stable
and only an off-target window's settle is still running, the readback
goes on until the last window's settle and two samples past it, within the
pass's cap. Without that room, writes that ran long left a real refusal no
time to be judged. A slow read or a window still moving gets no extra
time. Failed reads and superseded work
never become accepted geometry.

A call that AX gives up on after using nearly all of its messaging timeout
returns `cannotComplete`. That covers a setter, a frame read, or the
enhanced-UI read that opens a window's writes. Such a call is a timeout,
not a refusal, and gets one more try with a 0.25-second call timeout and a
0.75-second deadline (`withTimeoutRecoveryBudget`). A verified layout takes
that try after its rollback verifies. Its rollback runs on the same
0.25-second call timeout from the start, so it can wait out the write that
timed out (see **Restoration correspondence is not tiled validity**). A
tiled drag takes the try straight away,
on the settle read, the release screen's read, each candidate and each
rollback. A `cannotComplete` that comes back at once is AX refusing, and
gets no second try.

A pass that moves a window onto a screen with a different backing scale
factor gets a 1-second deadline instead, with the sample limit raised to
match. The engine compares the scale of the screen holding most of each
captured original with the scale of the destination screen. The app redraws
everything at the new scale while the attempt's calls wait behind it.  The per-call messaging timeout does not change. A rollback gets the
longer deadline only when it carries such a window back. A parked window
counts for the screen it is parked on, and hidden windows all park in one
corner of the rightmost screen, so on the MacBook desk every reveal onto the
2x panel gets the longer deadline and logs the scale change. The budget only
costs time when the app is slow to answer.

A window crossing screens picks its write order per window. It is crossing
when its captured original is less than half on the destination. Each one
logs a `write order:` notice. Resize-move-resize stays the default: when the
target size fits the usable frame of the screen holding most of the
original, the window is resized there, moved whole, and resized again. It
moves first only when it is parked, hidden or on no screen, or when its
target is bigger than that screen. A size written there would be clamped by
it, which is how a parked reveal onto the portrait settled 1528 tall against
1874. The size-first default exists for the other case: a 3424-wide
ultrawide window moved first onto the 1512-wide panel lay over the portrait
next to it on the way.

A position-first window whose old size, put at its target origin, would hang
off the destination screen moves first to a staging origin where that size
stands on the screen, is sized there, then moves to its target and is sized
again (`stagingOrigins`). On an axis where the old size is longer than the
screen, the staging origin sits at that axis's near edge, and the second
position write puts right whatever the move did. macOS keeps a window on its
screen: a 1874-tall portrait window swapped to y=38 on the 1440-tall
ultrawide was pushed up to the menu bar at y=30. Unstaged, the size made it
1296 tall there and nothing moved it back down, so the swap was refused 8 pt
off.

A position-first window that stands on a screen and is longer than its
target on some axis shrinks first, where it stands, to the shorter of its
old and target length on each axis (`crossingSizes`, `size0` in the trace).
Its staging origin is then decided from that size, so it needs none: the
move puts it wholly inside its target, on its new screen, and it settles
there before the size that grows it. A last position and size follow. macOS
27 judges a size by the screen holding most of the window, and only after a
move has landed. A 3424-wide ultrawide window staged at the portrait's left
edge with its old width still stood mostly on the ultrawide. It was sized
there to 1096x1429 against a 1064x1874 target, crossed only on its second
move, and its last size went out at once, still judged by the ultrawide.
Every swap onto the portrait was refused, and so was the rollback that sent
the other window back, which left both on the ultrawide. A parked window
can't shrink first (issue #43), so a staged one settles again after its
second move (`settle2`) before its last size.

A size-first window crossing screens whose target fits the screen it stands
on, but would hang off that screen's right or bottom edge from where it
stands, is staged on that screen first (`crossingInPlaceStagingOrigins`):
it moves to a spot there where both its old and target size stand, is sized,
moves, and is sized again. Sized where it stood, it was clamped at the edge,
and the last size went out right after the move, still judged by the screen
it left.

The candidate, its rollback, the AX timeout retry and a tiled drag across
monitors all take these decisions from `TilingEngine.crossingWrites`.

A rollback writes a window the refused pass sent to another screen the same
way. Where it stands is where the pass sent it, not a read, and the crossing
order is decided from there (`restorationWriteOrder`). Sized first on the
ultrawide, that portrait window was cut to the ultrawide's height, moved
home, and its second size was still held to the ultrawide's bottom edge:
1528 tall against 1874, so the rollback failed too. Its `write order:` line
says `phase=restoration`.

A window that stays on its screen is staged too when its target size, put
at its current origin, would hang past the usable frame's right or bottom
edge (`CrossScreenWriteOrder.decideInPlace`, `inPlaceStagingOrigins`).
AppKit clamps a size written there at that edge: a 900-wide write at
x=1300 on the hub's 1920 screen landed 620 wide, and a tall one stopped at
the Dock. The plain order's last size then has to cross the whole gap, and
an app that changes its own frame on that write is not corrected. Telegram
takes 32 pt off its height when a size carries it across its layout switch,
so every togglesplit back to a stack was refused (issue #99). Staged, the
window moves first to its target origin pulled in until its old size
stands inside the rect, then takes size, position and size again
(`position0`, `size`, `position`, `size2` in the trace). The crossing write
is then the first size, and the last one puts the height back. This is not
position-first: there is no settle wait, and its readback still teaches the
size memory, since the window never left its screen. The AX timeout
recovery's retry stages the same way, from where the rollback put the
windows. The adjusted pass, the topology recovery, the layout fit re-ask and
the tiled drag size in place as before. The staging is logged at `.debug`, in the file log only.

A setter can answer `attributeUnsupported` (-25205) whatever the app did with
it. Dia gives that answer to size writes it carried out (seen live 2026-11-18:
the window server had the new size when the answer came back) and to a close
press that closed the window. A note from 2026-10-30 also has it not applying
an equal write. So the code is not evidence either way.

`HyprWindow.writeSize` asks the window server first. A window that has the
size already is not written again: most are on a reveal, where only the
position changes. The first size after a move to another display is resent
whatever the server shows: it may still show the size from before the move
(`needsNoResend`). A parked window stands on no display, so a reveal is no
such move. A window without the size gets one point narrower and then the
target (`resendRefusedSize`). The target follows a refused nudge too, since a
refused write can land: Gemini refuses every size and takes it. Either way
the window becomes a suspect.

Suspects live in `FrameSuspects`, keyed by owner pid and window id. The key is
not the `HyprWindow` wrapper, because a fresh window walk builds new wrappers
and an admission retry or a rollback must still find the mark. A mark is
recorded as soon as the setter's answer returns, before any deadline check,
and it lasts as long as the window does. Nothing expires and no pass clears
it. It is retired only when discovery forgets the window
(`forgetMinimumSize`) or the window comes back after a verified close
(`forgetRememberedSlot`), so a reused id starts clean. Hiding, minimizing and
leaving a tree keep it. The cost of a lasting mark is a 0.2 ms server lookup
in place of two AX calls.

Each window has one frame reader per operation (`FrameSizingAttempt.FrameSource`),
used for every read of it: the capture, the in-place confirmation, the
position settle, the readback and the rollback's readback. A suspect reads the
window server (`FrameSizingIO.serverFrame`, a lookup by window id of the whole
window bounds, in the same global coordinates as AX) and is never asked
through AX, so a failing or slow AX read cannot veto or starve the verdict.
Every other window reads AX. The one change of reader inside an operation is a
setter answering -25205 during it, which moves that window to the server for
the rest of it. So a rollback restores a suspect to what was on screen, and a
layout still skips its writes when every window confirms on target through
its own reader.

- Only the attribute whose last setter still answered -25205 is held against
  its target (`refusedSizes`, `refusedPositions`). Off target on the server
  after `serverMismatchSettle` (360 ms from the window's last setter), the
  attempt fails with `writeFailed(-25205)`, never as a geometry mismatch, so
  no minimum is learned from it and no adjusted layout runs. The admission
  recovery then floats the waiting newcomers after its retry: the refused
  window itself when it is the newcomer, and the newcomers beside it when it
  is an incumbent.
- Everything else is judged like any other window, on the server's frame. A
  size short of its target after a size setter that got a success code is
  still a geometry mismatch, and still teaches the minimum. That holds when
  only the position was refused, and when the last size setter succeeded.
- A marked window can pass alone and still be on its way: 412 wide against a
  400 target lies over its neighbour until the server catches up. An overlap,
  gap or containment rejection that names a marked window waits for that
  window's settle and judges the whole layout again. A valid layout returns
  at once.
- The pass budget ends first: `deadlineExceeded`, a timeout the admission
  recovery retries.
- The window server has no description twice running (the window closed):
  `windowUnavailable`, not a refusal. A setter that returns
  `invalidUIElement` is the same. When that window is an incumbent, the
  admission recovery retries on the timeout backoff instead of floating the
  newcomers at once (`AdmissionRecovery.unavailableIncumbent`).

The capture before a pass reads an unmarked window through AX. The window
server trails the app by tens of ms, so a server capture taken right after
another pass's write could return the frame from before that write, and a
rollback would then restore the wrong one. So a window that gets its first
mark in the middle of a pass is rolled back to the frame AX gave before the
refusal, which is the frame HyprMac last laid it out at. The next capture
reads the server. The lookup costs about 0.2 ms (p99 0.25 ms over 3980 calls
on the hub) and runs once per suspect window per sample.

A position-first window whose target fits the screen it stands on sizes as
soon as its first position read is on target, because that screen cannot clamp
the size (`position settle: first read on target`, a debug line). Any other
position-first window, or one whose first read is off target, waits for two
stable on-target position reads before its size goes out, but for at most a
third of the deadline. After
that the size goes out anyway and the readback judges.  The cap is per window, and
the deadline grows by it for every position-first target, so a reveal of
several parked windows has the time their settles take.  A cut wait ends with the readback's verdict, and a `geometryMismatch` there is a refusal, which can float the window.

The deadline grows by 100 ms for every target past three and by the
position settle budget for every position-first target, and the sample
limit with it. 100 ms is two stable samples of a window's position and
size at 25 ms a read; at 80 ms, eight such windows timed out after their
writes. The capture before the first pass grows the same way, 100 ms
for every window past three, up to `PassBudget.total`: it reads every
window's position and size in turn, and eight windows at 25 ms a read ran
out of the base 0.36 seconds before a single write. A tiled drag's press
capture, its occluder capture and the release screen's read on a drop
across monitors use the same per-window deadline
(`FrameReadbackPoller.captureConfiguration`).

The forward passes of one attempt share one cap (`PassBudget.total`,
two seconds): the candidate, its adjusted pass, the topology recovery, the
layout fit re-ask and
the timeout recovery's retry. Each pass's deadline is cut to what is left
when it starts, and a pass after the candidate with less than a quarter
second left does not start.  The rollbacks sit outside the cap.
A rollback is the safety net, and one cut short stops mid-write with some
windows still on candidate frames, so each keeps its own deadline of 0.75
seconds plus 100 ms per target past three. The worst case for one attempt
of eight windows is about 4.1 seconds: the capture, two seconds of passes,
and one last rollback. Admission recovery's narrowing rounds for a key
share one such cap between them, and stop narrowing once it is spent.

The write gate in `applyVerifiedLayoutAttempt` decides the first pass.

**User actions** keep next's pre-shape (`keepsPreShape: true`): toggle
split, resize, swap and its undo, float→tile, and the maximize fill. Their
pass is next's flow, as in 67cf0c6. It never reaches the `LayoutFit`
ladder, the re-ask or the parked follow-up. The sole-window transfer keeps
the pre-shape too: one window, nothing to judge.

**A tiled drag** does not pass through the gate. It runs next's own
known-minimum check before its first write (see "Pointer target
insertion").

**Background passes** go through the gate. They are the reveal and
workspace switch, a rect change under the same key, a gap or padding
change, Retile All and max splits, the drift re-apply, a new window or a
rule change to tile, the admission and its retry, a move and its retest,
a visible restore, the scratchpad tile, the end of a maximize, and the
retile after a removal. Each logs its own `source=` (`docs/debugging.md`).

Next first. The gate builds the tree the pass would have written before
the fit authority (`nextShape`): the tree as it stands, with aspect turns
and saved ratios as they fall, pre-shaped by `adjustForMinSizes` for every
known floor that overflows its slot. When that tree meets every evidence
floor within the 5 pt slack, the pass writes it unchanged. It adds no
pin, nudges no ratio and forgets no saved boundary. The `.debug` line is
`verdict=fits next=plain` or `next=preShaped`. A pre-shape that leaves an
evidence floor short still counts as next's tree when next's own adjusted
pass would settle it (`nextAdjustedPassSettles`). That pass is the one
`answerRefusal` runs after a refusal: each window whose evidence floor
overflows its slot refuses at that floor, `adjustForMinSizes` gives way
on a user ratio, it tries once more for the known floors it still breaks,
and the result must pass next's `resolves` check and hold every evidence
floor. When it does, the pass writes the pre-shape unchanged (`.debug`
`verdict=fits next=adjustedPass`). Next's refusal and adjusted pass then
run as in 67cf0c6, with the same writes and rounds. A hand-set ratio that
blocks the pre-shape is the usual case. Only when next's flow would still
end short or overlapping (`— next's tree leaves an evidence floor short,
the ladder decides`) does the rest of the gate run. The in-place check comes
first: when every window already stands on the plain layout within a
point, the pass is accepted in place and the judge is skipped. That
acceptance is one of the two ways a false floor comes down. Otherwise
`LayoutFit` judges the tree on the floors the memory knows (`observed` or
`appHint`), as below. Windows that truly can't fit are the only case where
a background pass differs from 67cf0c6.

- A tree whose floors are only seeded guesses is never reshaped. It
  writes its saved shape unchanged.
- A fit that moved only ratios writes the solved ratios, and every path
  that accepts or keeps the first layouts copies them back.
- A reshape (a flipped free axis, a flipped pin or a rebuild) writes the
  solved tree. Every accept or keep path takes its root whole: the first
  pass, the AX timeout recovery's retry, the timeout recovery, and a
  timed-out pass the admission recovery keeps. The root is marked as laid
  out in this rect (`lastLayoutRect`): a later pass on the same rect keeps
  the new automatic pins, and a turned rect still drops them. A reshape
  also forgets the
  saved boundaries in the tree, so a later insert cannot bring back the
  shape the judge replaced.
- A verdict that drops only newcomers drops them before any write. They
  are reported as refused and never written. The admission recovery
  treats them like a smart-insert refusal: no retry pass. When its timer
  fires, about 250 ms later, it floats each one in place, unless a later
  pass tiled it meanwhile. When the incumbents keep their shape, their
  saved boundaries for a reopen stay. They are forgotten only when the
  incumbents were rebuilt or flipped.
- A verdict that drops an incumbent writes the rest when the pass may
  drop one: a retile, a reveal or a visible restore (`dropsIncumbents`).
  The dropped incumbents leave the key's trees before the first write
  (`commitGateDrops`), so every exit of the attempt has them out:
  accepted, rolled back, degraded, parked, timed out or superseded. They
  are never written, and the rollback leaves them out too, so a parked
  one cannot refuse the others' rollback. From that point the attempt is
  the verdict's rest: the tree it publishes and the tree every re-ask,
  adjusted pass, retry and follow-up judges. None of them can bring a
  dropped window back. As a belt, a layout about to be written that still
  holds a window dropped for fit this pass is not written for that window. They lose their admission and
  slot memory, the caller reports them in `droppedIDs` whatever the
  outcome, and they float in place through the admission recovery (see
  [Admission recovery](#admission-recovery)).
  A scratchpad tile, the end of a maximize and the retile after a removal
  may not drop. They keep the old pre-shape and log `— kept as before:
  only a retile, a reveal, a restore, a display change or a resume drops
  a window`. A
  `refused` verdict keeps the pre-shape too.

**Trees published without a write.** Three places publish a tree with
no pass of their own: a display-change migration (and a resume from
Pause, which runs the same migration), the tree kept when two trees of
one workspace meet on a screen, and a layout restore on a hidden
workspace. Each judges the tree first, with the automatic policy, in the
rect the tree will be laid out in (`judgeForPublish`). Next first, as at
the gate: when `nextShape` holds every evidence floor, or next's
adjusted pass would settle it at the reveal, the tree is published
unchanged. So is a tree `LayoutFit` finds fitting; the
reveal's own pass settles its ratios. Only a reshape or a `cannotFit`
changes the tree. A reshape goes into the tree in place: its root, and the rect it was judged for as
`lastLayoutRect`. So the tree keeps its identity, held and
parked members keep their leaves, and the reveal's own pass finds the
tree already fits and keeps the pins chosen for that rect. A reshape
forgets the saved boundaries, as at the write gate. A user pin that
blocks the fit gives way: a split direction chosen on one screen must not
force an overlap on another. So does a pin a restore brought back. A pin that still fits stays the
user's. A `cannotFit` publishes the rest. A newcomer it leaves out
(a hidden restore's) is refused through the restore's hand-off. An
incumbent it leaves out leaves the tree at once and waits in
`takeFitDrops()`. `WindowManager` hands those to the admission recovery
right after `handleDisplayChange` (both the display change and the
resume), and `LayoutRestorer.restore` right after each rebuild. A
scratchpad tree is never dropped from; it is published unchanged.
In a collision the guest tree's windows are merged into the kept tree by
smart insert's `pairFit` first, as in 67cf0c6, and the merged tree is
judged once after. A guest window `pairFit` finds no room for waits for
the next tile pass, as before. A visible restore is not one
of these: its own pass's gate judges the restored shape, next first, as
for any reveal. When that pass is refused, the live tree stays. Only a
newcomer the gate dropped for fit goes to the admission recovery. A
newcomer smart insert found no slot for is left where it stands, as in
67cf0c6. Every judge, at the gate and at these
publish points, rebuilds (step 4) within the key's screen's max splits,
the same limit smart insert uses.

Before the judge runs, automatic pins chosen for a rect of the other
orientation are dropped on a copy (`dropAutomaticSplitOverrides(ifTurnedTo:)`),
so the judge sees the tree that will be laid out.

Every user action keeps the pre-shape (`keepsPreShape`), the maximize's
full-frame write included. So does the sole-window transfer: one window,
nothing to judge. So do a scratchpad, the maximize's end and a removal
when the verdict would drop an incumbent they may not drop. Moves and
revalidation retests are judged. `TilingEngine.keepingPreShape` is left
as a test seam only; no production pass runs inside it. In the
pre-shape, a minimum the memory already knows (`observed` or `appHint`
provenance) shapes the first pass: the candidate is adjusted for it before
any frame is written, and its ratios are kept while the membership stays
the same. The
hint counts because it is what another window of the app just refused:
without it the second Dia window was asked for the 413.5 pt its sibling had
refused, and refused it too. A `seeded` guess does not shape the pass, and an
explicit request's bypass reads a hint as zero here as everywhere. Every path
that accepts or keeps those first layouts publishes the ratios they were
laid out from: the first pass, the AX timeout recovery's retry, and a
timed-out pass the admission recovery keeps.

A window that rounds its size up by less than the size tolerance passes
its own match and can still fail the pair or the screen: a terminal a
cell wider than its slot eats the gap. Such an aggregate rejection
records a conflict at the aggregate slack, so the adjusted pass runs with
room for the rounding. It teaches no minimum, since a cell of rounding is
not a floor.

Only a known, stable size conflict permits a second pass.
`BSPTree.adjustForMinSizes` adjusts constrained ratios, and the final
adjusted layout goes through the same complete verification. A split the
user set by hand is left alone as long as another ancestor on the axis
can make room. When none can, the verified pass lets it give way by the
minimum, since the alternative is a layout refused and rolled back on
every retile. Fit checks never ask for that, so a hand-set ratio still
refuses a swap or an arrival up front.

The adjusted layout must also clear every minimum the memory already
knows, by the same rule that shapes the first pass. Adjusting only for the
pass's own refusals can push another window back under a floor an earlier
pass taught. Fantastical arriving under Orca had its 480 pt floor from the
slot under Teams, yet the adjusted pass wrote it at 427 pt to make room for
Orca's 400 pt. When a known floor is crossed, `answerRefusal` adjusts once
more for those windows and recomputes. If a known floor is still crossed,
or the pass's own refusals no longer fit, the adjusted write is skipped
with an `adjusted layout skipped: wid=… floor=… slot=…` notice, and the
attempt goes on to the re-ask or the rollback as before. A
layout that clears every known floor goes out exactly as it did before
this check.

**After a refusal.** A background pass that is refused runs next's flow:
the adjusted pass, then the rollback, with newcomers stranded for the
admission recovery's 250 ms retry. An admission into an empty key where
every window is a newcomer, on the retry that refuses impossible
arrangements, runs next's topology recovery (`topologyRecoveredTree`)
after the adjusted pass, under next's exact condition.

**The re-ask.** It runs only at the parked dead end: a background pass
whose adjusted pass is refused again while an original is parked, so no
rollback can put the frames back. It asks `LayoutFit` once more about the
same tree it judged first. By now the refusals have taught their floors. When the verdict
fits or reshapes, and its layout differs from every layout this attempt
has written (the candidate and the adjusted pass), one later pass writes
it within the same `PassBudget` (`layout fit re-ask accepted`). A pass
that keeps the pre-shape gets no re-ask, as in 67cf0c6. Neither does a
retest: under its bypass the judge would only repeat the refused
candidate. A retest whose rollback is refused, because an original was
parked, still goes to the parked follow-up with the bypass lifted (see
"Parked originals"). An accepted re-ask takes its tree whole.
A refused one goes to the rollback, and so does a pass the re-ask cannot
help: the same layout again, a `refused`, or a `cannotFit` that drops only
newcomers (logged `— newcomers only: the rollback strands them`). The
refused pass has already written those newcomers, so the rollback strands
them for the admission recovery as before. A `cannotFit` that drops an
incumbent writes the rest when the pass may drop one. Accepted, the
dropped incumbents float in place as at the gate. A reveal whose parked
windows nobody knew the floors of until its first write still ends
stacked, with no tile overlap.

The second
pass runs on the apparent conflict; what the memory is allowed to learn
from it is a narrower question, decided per window under "Min-size
memory" below. Membership and
adjusted ratios are prepared privately and publish only after acceptance.
Failed first tiles do not create a live tree; failed scratchpad migrations keep
the source tree. The engine checks captured
original frames against the usable screen before writing them back. Parked
workspace frames are not valid restoration targets for a visible workspace;
the result remains degraded without moving windows back offscreen. For a
pass that does not keep the pre-shape, the parked follow-up runs first (see
[Restoration correspondence is not tiled validity](#restoration-correspondence-is-not-tiled-validity)). An
original is a restoration target when it lies within the restoration rect
by the same one-point slack the rollback's own validation grants its
readback, so a half-point rounding or a window a point past the Dock
edge still goes back where it was. The one
exception is a newcomer the pass itself inserted, one neither in the live
tree nor admitted to the workspace: its off-screen original says nothing
about the tree being rolled back. It stays wherever the candidate left it,
and the incumbents are restored and verified without it. An ordinary tiling
pass reports it stranded for the admission recovery. Valid
original frames are written once and restoration is verified. Scratchpad
restoration uses the full display bounds, even when its candidate layout uses
an inset region. Results distinguish
accepted geometry, rejected geometry with verified restoration, and a
degraded state whose restoration could not be verified. Superseded work
does not restore frames over a newer operation.

### What may publish

Only an accepted layout becomes the live tree. Acceptance is the one state
that carries every condition at once: all three setters returned success for
every target (or, for an accepted-in-place pass, every window stood on its
target in two matching reads and nothing was written), the final readback
was complete and stable, every window
matched its target within the per-window tolerances, and the aggregate
geometry passed. The caller's generation check is the ownership half of the
gate. There is no exception for a candidate whose originals were parked:
those frames are on screen, but nothing verified them, so the prior
membership and the prior ratios stay. A partial write, an unreadable or
unsettled readback, a cleanup error after frames that read back fine, and a
window that stops hundreds of points short of its slot all keep the prior
tree. A layout with no targets publishes, because that is how a workspace
that lost its last window empties its tree; an empty target set is never
treated as evidence that writes completed.

Any residual overlap reads as broken tiling. When two tiled windows overlap,
the window server draws the lower window's drop shadow across the upper one,
and HyprMac's dim overlay makes that visible.

### Restoration correspondence is not tiled validity

A rollback asks every window to go back exactly where it was. It is verified
per window against the strict one-point size and position bound. It gets
at least the timeout recovery's 0.75-second deadline, not the candidate's
0.36, and the attempt's pass cap never cuts it. Its AX calls use the
recovery's 0.25-second timeout, not 0.1. A rollback often runs right after a
setter that timed out, and the app is still carrying that write out. AX
gave up on it at 100 ms, but the app applies it anyway and answers nothing
else until it has. On a 100 ms timeout the rollback then timed out on the
same window, before a single setter, and left the layout half-applied
(issue #99: Telegram took 100 to 251 ms to narrow). It is the safety net: a rollback that
fails leaves the candidate's frames under the old tree. It returns as soon
as its frames read back stable, so the longer deadline and timeout cost a
healthy rollback nothing. A rollback that still times out (a direct -25204
after most of its 250 ms) waits 150 ms (`timeoutRetryPause`) and runs once
more. Live, Orca timed out on a write at 101 ms, the rollback sent at once
timed out at 250 ms, and Orca answered 36 ms later. The
pairwise checks are not verdicts on it: two originals that overlapped before
the candidate ran still overlap after it, and calling that a failed rollback
would be a lie about correspondence. The overlap is reported separately on
the result and in the `verified layout ...` log line as `originalOverlap=`.
Restored originals are never published as a tiled layout — the publication
gate only accepts a candidate — so a verified rollback onto overlapping
frames says the windows are back where they were, and nothing more.

**Parked originals.** A refused pass whose originals are parked, or
more than the slack off screen, has no rollback: the frames it wrote stay
on screen. The pass then runs the parked follow-up (`parkedFollowUp`),
the one routing point for this case. It judges with no bypass:

1. Only when the attempt learned a size conflict and did
   not end on a timeout. A timeout teaches nothing, so the outcome stays
   degraded with nothing dropped, as in 67cf0c6, and the next pass fixes
   the frames. Otherwise it asks `LayoutFit` once more with the floors the
   refusals taught (`source=parkedFollowUp`). When the layout differs from
   every layout the attempt wrote and the `PassBudget` has room, one later
   pass writes it. Accepted, the tree takes it (`layout fit parked
   follow-up accepted`).
2. Otherwise, for a pass that may drop, `LayoutFit` judges the pass's
   tree on the evidence floors. Only a `cannotFit` goes on: the floors
   are why the tiles overlap. A tile that landed in the wrong spot
   overlaps too, but every floor fits, so the outcome stays degraded with
   nothing dropped, as in 67cf0c6 (`.debug` `— the floors fit, nothing
   dropped for an overlap`). When tiles on screen overlap,
   `LayoutFit.chooseDrops` picks the fewest to leave out among them. Up
   to 8 tiles (`exactDropLimit`) it tries every set: the smallest wins,
   then the one with the fewest protected windows, then the fewest
   unprotected incumbents. Past 8 it is greedy, and may leave out one more
   than it needs: newcomers first, then unprotected incumbents, then the
   window with the most overlaps. One notice line names them
   (`source=parkedFollowUp verdict=cannotFit … — the originals are parked
   and these tiles overlap`). The attempt owns them. When it ends, on any
   exit, `endAttemptDrops` takes them out of the live tree (`dropForFit`)
   and hands them to the admission recovery, which floats them in place,
   centered when off screen. Newcomers among them
   go back to their caller as refused instead. A drop set still filled
   when the next attempt starts is a bug: it logs a fault and clears.
3. The outcome stays degraded, so nothing is published as verified.

A pass that keeps the pre-shape skips the follow-up and ends degraded, as
in 67cf0c6. That is every user action (toggle, resize, swap, float→tile,
the maximize fill) and the sole-window move. A pass that may not drop (a
scratchpad, the end of a maximize, the retile after a removal) skips
step 2. Those two, and a follow-up write that is refused or finds no
budget, can still end degraded with tiles overlapping until the next
retile.

### Unverified geometry

Every layout attempt records, per `(workspace, screen)`, whether it left
verified geometry behind. An accepted layout clears the mark; every other
outcome sets it, including a rejection whose rollback verified, because the
frames the tree describes are not the frames the screen ended up with. A
superseded attempt records nothing: a newer generation already owns the key.
A key's mark is dropped when the key is, on display-change pruning or when
an empty tree is removed. A tree that *migrates* to another screen carries
its mark to the new key: the claim belongs to the tree, not to the
coordinates, and a migrated tree has still never had a layout accepted.
The judge that runs on a migrated tree, or on a hidden restore's tree,
changes its shape only. It writes nothing, so it neither sets nor clears
a mark. A hidden restore marks its key as before.

`intendedTileRects` omits every window under a marked key. Directional focus
and directional swap then fall back to the window's own frame for all of
them together (for directional focus, the window list's frame, which asks no
app), which is the only consistent thing to do when the tree and the
screen disagree. A visible nonfloating window that is in no tree at all — a
newcomer stranded by a discarded candidate — is never dropped from the
candidate set for having no intended rect; it is picked on its actual frame.

`TilingEngine.unverifiedLayouts` exposes the marked keys with their window
ids and the ids the failed attempt had just inserted, and
`clearUnverifiedGeometry(forWorkspace:screen:)` drops one. The state dump
prints the ids as `unverified=`.

### Admission recovery

A tiling pass that inserted a new window and was then refused keeps its
prior tree, which leaves the newcomer visible, assigned, not floating and in
no tree at all. `TilingEngine.tileWindows` reports that as an
`AdmissionResult`: the ids the pass inserted, the ids the live tree holds
afterwards, and the difference between them — the newcomers it stranded.
The newcomer is never read off the failure's own window id. A candidate
fails on whichever window refused its frame, and that is usually an
incumbent: Safari 21611 refused while 26016 was the window that had just
opened.

`AdmissionRecovery` finishes those windows in at most two steps, or a few
more when the app does not answer in time (step 3).

1. **One retry, about 250 ms later**, through an injected scheduler and
   under a fresh generation. It honours everything the failed attempt
   observed. That readback passed the learning guards — complete writes, a
   complete stable readback at the target origin, a geometric refusal — so
   it is the best thing anyone knows about the window, and writing the same
   frames again only repeats the resize the user just watched. What the
   retry does ignore is an observed bound recorded *before* its own
   admission: evidence old enough that the app may have changed its mind
   since. The reach is per window: two newcomers retried together were
   admitted at different generations, and neither inherits the other's.
   Seeded hints, app hints and every other window's memory all still count,
   and `MinSizeMemory` is never cleared.

   A newcomer the write gate leaves out is in `refusedIDs` as well, never
   written. The retry that refuses impossible arrangements runs next's
   topology recovery for an admission into an empty key (see
   [Two-pass layout](#two-pass-layout)), so the floors one refusal teaches
   can stack the tree in the same attempt.

   The retry the verified layout itself runs after an AX messaging
   timeout (`verified layout AX timeout recovery`) is reconciled like
   every other pass, so a floor it reads back is known to this retry.

   With every tenant's floor in hand the retry runs the structural fit check
   first, over the newcomers it is retrying and the live tree's incumbents
   and nothing else: a held window or a second stranded newcomer sitting on
   the same workspace is not part of the arrangement being judged, and the
   ordinary pass would simply leave it out. When the arrangement cannot exist — the Outlook case, where a
   938 pt floor, a 574 pt floor, the gap and the padding do not fit in
   1496 pt of usable width — it resolves there, without a single setter, and
   logs `admission retry refused pre-write`. When only some of the newcomers
   are the problem, the retry drops the fewest the known floors rule out —
   the one whose removal makes the rest fit, else the one with the biggest
   floor, and again — tiles the rest in the same pass, and reports the
   dropped ones as `refusedIDs` (`admission retry tiles what fits`); it does
   the same after an attempt that learned the floors itself.

   An attempt that learned a new floor and still fits gets another pass.
   On 2026-11-15 Messages held the left half and Dia the right, and a second
   Dia window opened with nothing known about Dia's 500x446 floor. The
   admission split Dia's leaf top and bottom and learned the height. The
   retry split the same leaf side by side and learned the width. The fit
   check after it found the slot beside Messages, and the newcomer floated
   anyway. Now that check's verdict is run: one more ordinary pass into the
   unchanged incumbent tree, with the floors just learned
   (`admission retry tries the slot the learned minima fit`). A pass runs
   only when the attempt before it changed a judged window's minimum, at most
   `learnedFitPasses` (two) times, and only while the shared pass budget has
   room. A refusal that taught nothing would only repeat its slot, so it
   takes the fallback as before. Before acting the recovery
   re-checks the assignment, the workspace's home screen, whether the
   workspace is visible, whether the app is running, whether the window
   still exists and can be read, and whether the user has floated it.
2. **The recovery outcome.** A second failure — geometry, I/O, or a
   pre-write refusal — ends in the outcome policy, `AdmissionRecovery.Outcome`.
   `.floatInPlace` is the default and the only one wired: a readable visible
   newcomer is left floating exactly where it is, with both floating flags
   set and the cause and the policy logged. It is not sent to another
   workspace. `.routeToFittingWorkspace` is the placeholder for the other
   answer; nothing implements it, and selecting it still floats the window
   so nothing is left untracked. One named policy point, one line to change.

   A second failure that names some of the newcomers still waiting and not
   all of them — the window that would not take its frame, both of an
   overlapping pair, plus whatever the engine refused pre-write — floats
   those and runs the pass again for the rest without them, inside the same
   retry and without a new timer, up to `narrowingRounds` (three) times.
   Every round floats at least one window, so the loop ends on its own; the
   bound keeps a key that refuses every arrangement from becoming a visible
   resize storm. A failure that names an incumbent or nobody says nothing
   about which newcomer to give up on, and a timeout is not a refusal;
   neither narrows (`admission recovery narrowed`). A newcomer the engine
   dropped pre-write floats as `noFittingSlot`, its own reason, not the
   verdict of the pass that tiled the rest. A pending window that the
   fallback retile or a newer layout tiled meanwhile is resolved, never
   floated off its tile. The pre-write check and the check after a failed
   attempt both take the windows in the order the pass inserts them
   (incumbents first, then left to right), from frames read once, so neither
   verdict changes with the window server's z-order. The pass restores
   slot memories first and the check does not model them, so a live slot memory
   can change the order.

   The recovery then asks the engine to drop the key's unverified
   mark, and the engine decides: `clearUnverifiedGeometry` drops it only if
   every attempt on that key since the last accepted layout put its own
   originals back. A restoration restores the frames it captured when it
   started, not the tree's layout, so once one rollback fails, every later
   one faithfully restores wherever that left the incumbents. The mark then
   stands until a layout for the key is accepted, which is the one thing
   that redeems it.
3. **A timeout is not a refusal.** `FrameSizingFailure.isTimeout` covers
   `deadlineExceeded`, `attemptsExhausted`, and read, write or cleanup
   failures with `cannotComplete`, which is what an AX messaging timeout
   returns. A retry that fails that way gets another retry, 500 ms later,
   and then one more after 1 s (`timeoutRetryDelays`). The last one runs
   with `keepingUnverifiedOnTimeout`. If it times out too, and all three
   setters returned success for every window it lays out, the engine skips
   the rollback,
   publishes the tree with the newcomer in it and leaves the key marked
   unverified. Only an accepted layout clears that mark. A last retry that
   timed out before every window got its whole frame (in the capture, or
   after a newcomer's first size write) has nothing to keep: the window is
   held, as below, and never floated. A held window is a newcomer to every
   later pass on its key, so the next one that tiles it releases it.
   Two limits: a readback that never settles counts as a timeout, so an app
   that refuses its size too slowly to settle is kept rather than floated;
   and keeping skips the AX timeout recovery's relaxed retry. A
   refusal on any retry, before or after a timeout, still takes step 2.

The retry cannot re-arm itself except after a timeout, which step 3
bounds, and a window already in recovery does not collect a second one from
a later failed pass. A newcomer that is
unreadable, or whose workspace is hidden, when its turn comes keeps its
place in the pending set and waits for a real discovery event or a
workspace reveal rather than a renewed timer; no frame is invented for it.
A close, a stop, a later key press, a display change, a workspace move, a
user float, or a later layout that tiles the window all cancel the pending
work. Switching or cycling workspaces is the exception: a reveal is the
evidence a parked newcomer is waiting for, so those two actions leave the
records alone. Focus and informational presses leave them alone too, and so
do resize, swap and split-toggle presses: those only rework the live tree,
which never holds a stranded window, so nothing they do would ever give it
another attempt.  A retry that
comes due while the screens are being reconfigured waits as well, rather
than tiling into keys that are about to move. So does one that comes due
while the session is locked, the displays sleep or the user session is
switched out: the window list is partial then, and an attempt from it would
lay the key out without the windows it is missing. It gets its attempt from
the first poll or retile after the span ends. Scratchpad tiling never enters
this path.

**Incumbents dropped for fit.** An automatic change that leaves no layout
for every incumbent drops the fewest (see
[Refusals, incumbents and slot memory](#refusals-incumbents-and-slot-memory)).
They reach the recovery two ways. A pass that writes reports them in
`AdmissionResult.droppedIDs`, which counts as stranded. A publish point,
which writes nothing, queues them for `takeFitDrops()` (see "Trees
published without a write"). The recovery records each one with its one
attempt already spent, so it gets no retry: the judge already said no.
At its turn, about 250 ms later, it floats in place with the reason
`fitDrop`. That reason gets no rule prompt and no shake. Every float the
recovery makes first checks the window's frame: one that stands mostly off
its workspace's screen (`isSubstantiallyVisible`) is moved to the center
of that screen's usable frame, at its own size clamped to it
(`placeFloating`), so it never floats in the hide corner. The check uses
the workspace's own screen, the one in the record, not the screen the
window stands on. So a newcomer the fit check turned away that its app
moved to another display is brought back to its workspace's screen before
it floats. A float for any other reason stays on that display. Then the key gets
the same ordinary retile as after any float. A window on a hidden
workspace waits for the reveal, like a parked newcomer. A dropped window
keeps its workspace, so occupancy still counts it. Until it floats,
`tileWindows` leaves it out of the tree (`fitDroppedIDs`), so a retile
inside the 250 ms writes it nothing. That skip ends when the window
floats, closes, moves to another workspace, is tiled by the user, or the
recovery lets it go, so a cancelled record never strands a window.

Every visible nonfloating assignment is therefore a verified tile, a window
under a marked key, or a tracked recovery member. The state dump's
`recovery pending=` lists the last group.

A newcomer in recovery is drawn over the tiles, so a click is hit-tested
against it before the tiled rects — otherwise the click lands on the
incumbent whose slot it overlaps and `syncTracker-tiled` pulls focus away
from the window the user just clicked.

### Filling a vacated gap

A window that closes or moves away leaves a gap its neighbours grow into. When
that pass fails on an AX error, the rollback puts them back around the gap, and
`AdmissionRecovery` gives the key up to three more ordinary passes, 0.25, 0.5
and 1 s apart (`vacatedRetryDelays`). They wait out a drag or a transition and
stop if the workspace is hidden. `docs/debugging.md` has the log lines.

### Same-screen drift

An accepted layout is not a promise the app will stay put. Safari's Start Page takes its own saved frame back a moment after the write verifies. Discovery's `drift` covers only a window that changed screens.

`TiledDriftMonitor` watches the other case, on the ordinary discovery poll
and with no timer of its own. A window is offered to it only if it is a
member of a published tree on a visible workspace and is not floating;
`intendedTileRects` omits an unverified key whole, so a window whose geometry
the engine cannot speak for never produces a reading, and the scratchpad
layer is skipped outright. A poll that retiled is skipped too — that retile
is the re-apply.

Drift is more than a point of position or twenty points of size away from the
intended rect, the same tolerances a candidate pass accepts. One reading is
never enough: two consecutive polls must agree on the drifted frame, so a
window mid-animation is not chased. Then one re-apply of that workspace's
layout goes out through the ordinary verified path — one per workspace per
poll, however many of its windows drifted, because the pass lays out the
whole key.

The bound is the point. If the app takes its frame back again within five
seconds — two consecutive polls agreeing on the drifted frame, the same rule
the entry uses, so a layout still landing is not mistaken for a fight — the
monitor stops and marks the key unverified instead of trading writes with
it. A window back on its tile ends the episode, and a window that
drifts again long after the re-apply held gets a fresh one. Nothing runs
while something else owns the geometry: a mouse press, a tiled drag settling,
a display reconfiguration, or a workspace transition.

### Native full screen

A tiled window in native full screen (the green button, Ctrl-Cmd-F, Split
View) is never written. It stands at the display's frame, and a size write
takes it out of full screen (issue #104). It keeps its leaf, so its
neighbours keep their slots, and its tile is there when it comes back.
That holds while its Space is shown. When the user goes back to the desktop
and the window stays in full screen, discovery hides it at once, slot
reserved, and the desktop is laid out without it: its neighbours are not
shrunk around a slot nobody on the desktop can see. Its Space shown again,
it returns to its remembered slot while the desktop tiles are held, so
nothing is written to them.

- **Drift.** A drifted reading asks `AXFullScreen` before it counts. One in
  full screen ends its episode and asks for nothing. Only a drifted window is
  asked, so the AX read is not spent on every tile every poll. Leaving full
  screen starts from scratch: macOS puts the window back on its tile, and if
  the tile moved meanwhile, the usual two polls ask for one re-apply.
- **Passes.** `applyVerifiedLayout` asks `TilingEngine.isInNativeFullScreen`
  of every member and leaves the ones in full screen out of the attempt
  (`unwrittenWindowIDs`), like a held member: nothing read, nothing written.
  It is not a hold. The walk reads the window, so no poll releases it into a
  retile, and the next pass after it leaves writes it like any member. A
  member whose app could not answer the read in time (`-25204`) is left out
  the same way, logged `full screen unknown — leaves kept, no frame written`,
  and the next pass writes it once the app answers. This covers the pass that
  ends the tutorial's desk restore, which tiles every member again.
- **Parking.** A workspace switch parks the windows of the workspace it
  leaves. `WorkspaceManager.hideInCorner` skips one in full screen: it lives
  on its own Space, and the park write can take it out of full screen. When
  the app does not answer the `AXFullScreen` read in time (`-25204`, a busy
  app), no write goes out on the guess: the park counts as failed, logs
  `full screen unknown, no write`, and the repair poll tries again. A window
  with no such attribute answers no and is parked as before. The reveal and
  the tutorial's desk restore follow the same rule: a reveal keeps the saved
  frame and asks for a poll, whose reveal repair tries again, and the desk
  restore waits for the next poll, up to three times, then leaves that
  window alone like a full-screen one. The
  park repair skips a full-screen window too, so a full-screen window on a hidden workspace is
  not re-parked every poll. A floater hidden in full screen keeps no saved
  frame, and a reveal drops a saved frame instead of writing it while the
  floater is in full screen. One that leaves full screen while its
  workspace is hidden comes back on the desktop, and the park repair parks
  it. With no saved frame, the repair saves the frame it reads first, so
  the reveal brings it out of the corner. A frame already saved stays.

### Forced insertion

`forceInsertWindow` is the float→tile entry point. It works on a private
candidate and returns `.alreadyPresent`, `.inserted` or `.failed(reason)`.
It never evicts anyone. It looks for a free slot with the same walk an
ordinary insert uses, without the focused tile first, since the window being
inserted is the focused one. The only thing it adds is that the user asked explicitly,
so a capacity refusal from smart insert is worth one attempt anyway.

Two things can refuse it. `.failed(.noFittingSlot)` means no leaf took the
window. `.failed(.layoutRejected(reason))` means the tree took it but the
screen would not accept the frames. Either way the candidate is discarded
whole, so the live tree survives untouched, and the caller's window stays
floating with both flags set and the existing rejection flash. Nothing is
written until the layout is accepted.

A new window that no leaf fits is a different path, and nothing routes it.
It stays on the workspace it was assigned, the pass logs `no fitting tile
slot`, and `AdmissionRecovery` gives it one bounded retry and then floats it
in place. It is never offered to another workspace, and no other workspace is
probed, activated or retiled on its behalf.

Initial assignment is a separate policy. Choosing which workspace a brand-new
window belongs to happens before any fit check, and it counts windows rather
than measuring them. Discovery fills the active workspace up to `2^maxDepth`,
then visits every regular workspace in cyclic numeric order. This sequence
crosses monitor homes: overflow from workspace 2 goes to workspace 3 before
workspace 4. Each destination uses its home monitor's configured capacity.
Only new IDs are assigned; existing workspace membership, floating windows,
and scratchpad members are preserved. New windows assigned to a hidden
workspace retain that destination's home assignment while parked. A visible
destination is tiled on its home monitor in the discovery pass. Startup and
Retile All first fill each monitor's visible workspace in stable screen,
focus, and frame order. Only the excess probes later workspace numbers across
monitor homes, wrapping after workspace 10.

The starting workspace is the visible workspace of the monitor the window
opened on, with one exception: an app's first window opens on the monitor
under the pointer. A window that opened on another monitor goes to the
visible workspace of the pointer's monitor when all of these hold
(`ActionDispatcher.cursorPlacement`):

- it is new, or back after a verified close (`reopenedAfterClose`), and not
  adopted by the scratchpad or opened on a disabled monitor;
- it is not floating and is not a Quick Look panel;
- its app has no workspace pin and no scratchpad pin;
- its app has no other window on screen: none on a visible workspace or in the
  scratchpad layer while it is up. Floaters count. Quick Look panels do not.
  Windows of the same app found in the same poll do not count, so an app that
  restores three windows at launch brings all three;
- the poll is not the reconcile tick, and no display change is in progress;
- the pointer's monitor is enabled and has room by the admission count above.

Otherwise the window stays on the monitor it opened on, as before. Startup,
Retile All and the display reconcile do not use this rule. Nor does a second
window of an app that already has one on screen.

A moved window is placed by the normal tile pass on the pointer's monitor, so
it splits the focused tile there. Discovery leaves it out of drift while it is
on its way (`WindowDiscoveryService.exemptFromDrift`): the exemption ends once
the window stands mostly on its workspace's screen, after two seconds, or when
the window is forgotten. Other windows and other polls are not held.

If the pointer's monitor refuses it, the window goes back. The pass rolls a
failed layout back to where the window opened (`TilingEngine.newcomerOriginSource`
adds that screen to the restoration reach). When the result names the window
as refused or stranded, `ActionDispatcher` cancels its admission retry,
assigns it to the visible workspace of the monitor it opened on, and runs one
more retile, which places it there by the normal rules. A timeout is not a
refusal: its retry keeps the window on the pointer's monitor.

A window rule changes only the starting workspace. A new window of a pinned
app starts at its pinned workspace instead of the active one and spills the
same way; if every workspace is full it stays on the active one, as it would
unpinned. A pinned app's reopened window (a verified close whose id the app
reused) that discovery would drift off its hidden workspace takes the same
path instead of drifting onto the active one. A floater does too, and
`placePinnedFloater` carries it from the frame it reopened at.
Startup and Retile All place pinned windows in their own batches
ahead of the per-monitor ones, so a pin claims its workspace first. See
"Window rules" in `docs/keybinds-and-actions.md`. This count limit does not guarantee
that every application's dimensions will fit.
Reserved hidden nonfloating windows (minimized, app-hidden, off-Space) hold
capacity in admission and startup packing. Verified-closed ones do not.
Discovery events wait until the initial snapshot completes. A tiled drop
adjusts ratios only for known minimums, then makes one candidate pass and one
possible restoration. It never evicts or floats a window.

## Min-size memory

`MinSizeMemory` is the per-window record of each window's size
floor. macOS apps do not expose reliable `AXMinimumSize`; the engine
learns the floor from readback.

**What may teach a minimum.** `FrameReadbackPoller.learningRefusal`
decides, per window, whether a readback is evidence at all. All of the
following must hold, or the window teaches nothing and the `min
evidence:` line says which guard stopped it:

- the pass is a candidate or adjusted tiling pass, never a restoration;
- the attempt ended in a geometric refusal, not a write, cleanup or read
  error, a supersession or a deadline;
- all three frame setters for *this* window returned success;
- every target read back, and every target reached its stable sample
  count;
- this window sits at the origin it was given, within the one-point
  position tolerance;
- its actual size exceeds its target by more than the overshoot
  tolerance (20 px) on that axis.

The verdict is judged per window. An aggregate rejection names one id,
but another window in the same pass may still have refused its own size,
and a window that fails a guard is skipped without silencing the rest. A
window that never moved is the case this exists for: its size is whatever
it already was, and reading it as a minimum is how a stale full-screen
bound gets invented.

A position-first window that is over its target on one axis and more than
the undershoot tolerance (20 px) short on the other may not have settled
(`Observation.unsettled`). Neither may one whose refused axis reads back,
within a point, the length it had before the write. Its floor is recorded
exactly as any other, so every fit check, the adjusted pass, the recovery and
a tiled drag honour it, but the memory marks that axis provisional and logs `min-size provisional:`.
The mark only changes how the floor comes down: when the window later takes
a size more than 10 pt below it on that axis, the floor goes back to the
window's own bound from before the provisional raise (none, usually)
instead of to the size taken, and `min-size provisional dropped:` is logged.
A settled refusal on the axis confirms the floor (`min-size provisional
confirmed:`), and from then on it only lowers. Orca, parked and then written
1064x1874 onto the portrait display, read back 1096x1429. Before this, the
retry 250 ms later lowered its 1096 floor to the 1064 it took, and every
layout and drag kept it at 1064 or wider while it declares 600. Now the
retry's accept drops the floor. Outlook, parked at 2544 wide and written 1268
on a reveal, read back 2544 and took 2158 on the retry. The floor stayed at
2158, and every drag that made it narrower was refused. A window that really
cannot be smaller never takes a size below its floor, so it keeps it; one that is short on
its other axis on every write (a terminal rounding to rows, an
aspect-locked window) is learned as before.

**Provenance.** Each entry records one of three things. `seeded` is an
`AXMinimumSize` value or a per-bundle-id guess, which nothing has refused.
`observed` is a bound the app actually refused to shrink below. `appHint`
is another window of the same app's `observed` bound, carried across.
Fit checks read all three the same way; the state dump and the logs print
the source. A bypass keys on `observed`, and an explicit user request — a
float→tile, a move, the fit diagnostic, a tiled drag — sets an `appHint` aside as well,
because a hint is somebody else's evidence and the window it is refusing has
never been asked. Real evidence *replaces* a `seeded` guess rather than
merging with it, so the axis a readback did not refuse goes back to unknown
instead of inheriting a guess under an `observed` label. An `appHint` is
another window's refusal, so its axis the readback did not refuse is kept,
carried, unless the window just took a size at least
`lowerMinSizeAcceptedDeltaPx` (10 pt) below it there. Dropping it reopened the
admission trap: Dia's next window refused the height, forgot the hinted 500 width, and
was split the other way into a width it refused too. A carried axis counts in
every fit check, and the window's own refusal on that axis replaces it, but it
never feeds the app's hint, which only real refusals raise.

**Per-app hints.** Every `observed` bound also raises a per-bundle-id hint,
the per-axis max of what that app's windows have refused. One exception
is a bound read back from a position-first window (a reveal from the hide
corner): it stays with that window and does not raise the hint. Another is
an open or save panel (`HyprWindow.isFilePanel`, AppKit's `open-panel` and
`save-panel` identifiers): the panel reports `AXStandardWindow`, so it can
tile, but its floor is sized for its file browser and says nothing about the
app's other windows. Zed's Open panel refused 829 pt and every Zed window
then started there. The last is
`adoptOwnEvidence`, which creates an `observed` entry without raising the hint. A new window of
that app with no entry of its own is primed from the hint, marked `appHint`,
so the structural fit check can refuse it before a single frame is written —
the second Outlook window does not have to prove the same 938 pt floor with
its own visible resize. The hint outranks the `AXMinimumSize` seed: one of
the app's own windows really refused that size, while the seed is a number
the app published without being asked. An empty bundle id names no app and
gets no hint.

A window's own declared floor (`DeclaredSizeLimits`, from WindowServer)
caps a hint it borrows, per axis: Zed's main window declares 360 pt, so a
sibling's 829 cannot hold it wider. The cap only lowers. A declared floor
is not proof, so it never raises a hint or creates an entry, and an axis
declared as 0 or 1 pt keeps the hint. A declared value often arrives after
the window does, so every prime caps a borrowed entry again and logs
`min-size app hint capped: wid=<id> old=<w>x<h> new=<w>x<h> source=declared`
when it comes down.

A hint is session-only, it moves both ways, and the user can always step
past it:

- **It rises** on a window's `observed` refusal, per axis, and only on real
  readback evidence — a hint never feeds a hint, so it cannot ratchet itself
  upward window after window.
- **It falls** when any window of that app accepts a size below it, by the
  same `lowerMinSizeAcceptedDeltaPx` margin the per-window bound uses, per
  axis and only down. The window's own entry does not matter: one with an
  `observed`, `appHint` or `seeded` entry lowers it, and so does one with
  no entry at all. Zed's main window had no entry, took 659 pt, and the
  hint used to stay at the 829 an earlier window refused. Only an accepted
  pass counts, and a pass is accepted only after a complete, stable
  readback. An open or save panel's accept never moves the hint, the same
  way its refusal never raises it. One stubborn window's floor is not the
  app's floor: Safari has many kinds of window, and the one that refused
  938 is not the Start Page.
- **An explicit user action sets it aside** for one attempt: a float→tile,
  a move, and the fit diagnostic all ignore the `appHint` the way they
  ignore an `observed` bound, so the window is probed for real instead of
  being refused on a sibling's word. When that attempt is accepted the entry
  becomes the window's own `observed` record at the size it took, and the
  app's hint comes down with it. A tiled drag (resize or drop) reads a
  borrowed `appHint` as zero too (`dragMinimumSize`). An accepted drop lowers
  each borrowed entry, and the app's hint, to the size the window took, and
  keeps it `appHint`, so the next drag can still go smaller and the next
  ordinary pass does not pull the tile back out. A drop the app refuses is
  restored like any refused drop; the drag path records no minimum. Without this a hinted window could never
  get back into a tree — the recovery floats it, and a floating window never
  reaches the code that would lower anything.
- **It is gone on restart**, because a floor depends on the UI state the
  window was in.

Watch `min-size app hint: bundle=…` at `[debug] [lifecycle]` to see a hint
rise (`from=<id>`) or fall (`source=accepted`).

Per-axis evidence stays per axis, and zero means unknown: a window with a
1200-point width floor and no height evidence is remembered as `1200x0`,
and a fit check reads the zero as no constraint.

Hysteresis on both ends:

- **Record (raise the floor):** when a guarded oversize is observed, the
  recorded min is `max` of the existing *observed* value and the observed
  size, on the affected axis only. Sentinels above
  `usableMinSizeMaxPx` (10 000 px) are rejected — apps occasionally
  report `INT_MAX` when AX cannot resolve.
- **Lower (relax the floor):** the 10 px
  `lowerMinSizeAcceptedDeltaPx` gate is an *either-axis* trigger. When
  one axis comes at least that far below the bound, the new floor is the
  per-axis `min` of the bound and the accepted size, so the other axis
  can come down by less than the delta in the same step. A floor 5 to
  10 pt over an accepted size stays, as in next. That is not the
  hysteresis it looks like, but it is not wrong either: the window did
  accept that size, so a floor above it was false. What the gate stops is
  a purely sub-pixel accept relaxing anything at all. Lowering keeps the
  entry's provenance: relaxing an estimate is not the same as watching
  the app refuse something. A provisional axis is the one exception: it
  drops back to the bound it had before the provisional raise (see "What
  may teach a minimum").

Both tiling passes reconcile against the memory. The adjusted pass is
where a window that was given a bigger tile finally accepts a frame
smaller than the one it refused, so its accepted readback lowers the
bound — the readback, never the tile that was asked for. A whole-slot
accept changes nothing: a window that only ever fits its whole slot
accepts its whole slot, which is not evidence it can be smaller. A
minimum is never capped against the screen either; a constraint wider
than most of a display still fits above or below something.

The memory mirrors back onto each `HyprWindow.observedMinSize` and
`HyprWindow.minSizeProvenance`. Only the memory reads them: `prime` takes
the mirror as the seed for a window with no entry, and `minimumSize` falls
back to it. The fit checks, the swap check and the floating toggle all
ask the memory.

### Fixed sizes

The opposite case has its own record. Raycast's Settings window moves where
it is told and takes its height, but stays 960 wide in a 1708 slot. The
candidate is rejected and rolled back, the recovery's retry does exactly the
same, and only then is the window floated: four visible resizes for a window
no slot could ever hold.

A Screen Sharing window is locked to its aspect ratio. It opened 850x530 in an
850x1300 slot, so its width was already on target and could not show the app
took the write. `FrameReadbackPoller.unprovenFixedAxis` covers this case: the
kept length, the other axis on target, and a real move to the target origin. A
slow app could still catch up, so `MinSizeMemory` records it only when the retry
shows the same length again.

`FrameReadbackPoller.fixedAxis` calls a window fixed on an axis when it is
short of its target there by more than the undershoot tolerance, within a
point of the length it had before the write, and on target on the other axis
after really moving there. The `learningRefusal` guards apply as for a
minimum: a rejected candidate or adjusted pass, all three setters done, a
complete stable readback, the window at its target origin. A slow app that has
not taken the other axis yet is not fixed, and neither is one that stops
short wherever it is asked (the portrait Terminal), since it does not stay at
its old length. A window moved before it was sized is skipped: its old
length is the parked one. A maximum size between the old length and the
slot is not caught.

`MinSizeMemory` keeps the record per window, dropped with the window, and as
a per-app hint of bundle id, axis and length, capped at 64 with the oldest
out. The hints stay on this Mac in `fixed-size-hints.json` and survive a restart. A newcomer with its own record, or of a hinted app
standing at the hinted length, is refused in the tree membership step when its
slot would be longer than that length, before
any frame is written (`no fitting tile slot: … keeps its width at 960`), so
the recovery floats it without a retry. The first Settings window costs one
rejected candidate, every later one none. A float→tile by hand
(`forceInsertWindow`) clears both records first; a window that refuses again
records them again. Each record logs `fixed-size record:` at notice, and the
state dump prints the hints as `fixed=[bundle:axis=length]`.

### Explicit revalidation

A learned bound is a memory of one refusal, and every later fit check treats
it as a standing fact. Two things get to ask the app again, and only these
two: the admission recovery's one retry, and the user's own explicit
request. Ordinary polling and ordinary retiles never do — that is how a
recovery turns into an unlimited min-size probe.

"Learned" means `observed` provenance. A `seeded` entry is an
`AXMinimumSize` value or a per-bundle guess that nothing has tested, and
setting it aside would mean writing a frame the app said up front it will
not take. The refusal diagnostics name `learned`, `appHint`, `seeded` and
`structural` separately for the same reason.

`TilingEngine.admissionOutlook` is the question. It runs the ordinary fit
check, and if that refuses, runs it again with every observed bound for the
incoming window and for the destination's tenants set aside. Widening it to
the tenants is the point: the bound that refuses an incoming window is
usually a tenant's, not its own. The answer is `.fits`, `.revalidatable` —
memory alone refused, so one real attempt would settle it — or `.refused`,
which the bypass did not change. Both checks read the same tree under the
same structural rules — depth, slot geometry and topology — and no frame is
written either way. The workspace count limit is not one of them. That
check lives in the caller, `WorkspaceOrchestrator.moveToWorkspace`, and it
runs only when the destination workspace is hidden.
Priming can still record a new `seeded` entry and asking about an untiled
workspace still creates its empty tree — both inherited from the plain fit
check — but no `observed` bound is touched.

Where the bypass reaches differs by who is asking. Both spell it as one
generation per window, and both set aside observed bounds recorded *below*
it. The admission retry passes its own admission's generation, so what that
admission learned stands and only older evidence is distrusted. An explicit
request passes `revalidationBypassBefore`, which is past every generation
there will ever be, because the user asking by hand is distrusting the whole
observed record for those ids. Neither erases anything: the entries stand
unless an attempt is accepted and lowers them through the ordinary reconcile
path. The retry is also the only one that can refuse before writing: an
explicit request is a request for a real attempt, so it always makes one.

The bypass belongs to the request, not to the pass. A window the request
never named — an unrelated newcomer that happens to be assigned to the same
workspace — is judged by the ordinary rules, with the bypass suspended for
that decision. Only the request's own windows are inserted under it.

A window that still does not fit is a structural no-fit. It is reported on
the `AdmissionResult` as `refusedIDs` and the caller finishes it. There is no
overflow router to hand it to: a fit refusal never moves a window to another
workspace, in a bypassed pass or an ordinary one.

### Moving a window to another workspace

`WorkspaceOrchestrator.moveToWorkspace` asks for the outlook before it
touches anything. A structural or seeded refusal beeps and flashes as it
always has, without a single frame write. A `.revalidatable` refusal takes
one of two paths.

**Visible destination.** The window is laid out into the destination
alongside its tenants before anything about the source changes, and only a
published layout commits the move. A refusal rolls back: the incumbents go
back on their originals, the window goes back to the screen it came from, it
keeps its place in the source tree, its floating flag goes back, and the
ordinary rejection happens.

The rollback has to be told it may reach that far. A visible destination is
always a different screen, so the window is standing on the source screen
when the attempt captures its original frame. A newcomer whose original is
outside the restoration rect is left where the candidate put it. Left alone
that would strand the window on the destination screen while it is still
assigned to the source, which the next poll reads as screen drift and acts
on — completing the move the user was just told was impossible.
`revalidateAdmission` takes a `restorationReach` for this, and the
orchestrator passes the source screen's rect.

**Visible destination, ordinary move.** A window that fits takes the other
order: it leaves the source tree, is reassigned, and the retile that
follows lays out the destination with it. By then the destination is where
it belongs, so a refused layout does not send it back. The incumbents are
restored and verified; the mover stays where the candidate left it, in no
tree, and the admission recovery retries it about 250 ms later. When the
candidate's writes reached the mover, that is the destination screen and
the retry is a same-screen write: a terminal that settled short after a 2x
to 1x hop (issue #19, 1366×1136 against a 1394 target) gets its second
write on the screen it now stands on. When the candidate failed on an
incumbent before reaching the mover, the mover is still on the source
screen and the retry is its first write. If the retry is refused too, the
window floats in place and the fallback retile gives the incumbents their
slots back. Rolling it back across the screens instead
would leave a nonfloating window on a screen that does not show its
workspace, and the rollback would be a second scale hop that can land short
of the strict restoration bound itself.

**Hidden destination.** Nothing is written. Unparking a hidden workspace's
tenants over the visible one to run an experiment is not what the user
asked for. The move follows the existing assignment and parking, and
`MinimaRevalidation` holds a marker carrying the destination, its screen and
the source. The first retile after that workspace is shown spends the
marker, as one `revalidateAdmission` pass. Accepted, the disproved bound is
lowered. The reveal's retest sets the tenants' learned floors aside too:
the reveal writes them on screen anyway. When its rollback is refused
because an original was parked, the pass goes to the parked follow-up (see
"Parked originals"). Refused, the newcomer is stranded and the bounded
admission recovery takes it from there — one retry, then a float in place, or the
timeout path in step 3 when the app did not answer in time.

The marker is spent by that one reveal whatever the answer, and only by a
pass that can actually judge the window: an id AX did not return keeps its
marker instead. It is dropped when the window is moved again, when it is
forgotten, on a display change and on a stop. Reassignment and a user float
drop it too, but lazily — the reveal notices rather than the action. It
deliberately survives a later key press, unlike an armed admission retry:
the key press it is waiting for is the workspace switch.

The float→tile toggle asks the same question, but only when
`forceInsertWindow` returns `.failed(.noFittingSlot)` — the tree refusing
the window. `.failed(.layoutRejected)` is the screen refusing real frames,
which is evidence rather than memory, and buys nothing. The outlook and
forced insertion ask the same structural question — the same depth ceiling,
the same slot geometry, no eviction on either side — so a tree out of depth
reads as structural on both and buys no retry.

### Parking the source in a sole-window transfer

`moveToNextEmptyWorkspace` hides the source workspace's other
windows with `ParkAttempt`, after the moved window's destination layout has
verified and before ownership changes. `ParkAttempt` writes position only,
with no resize, and each write goes through the same begin and end frame
write as any other. It then reads position and size every 0.03 seconds for
up to 0.36 seconds. A window counts as parked after two matching hidden
reads in a row, within one point of each other. Hidden means no display
holds more than one point of its width. A write or read error, a failed cleanup, a
superseded pass, or a window not read hidden twice by the deadline
(`geometryMismatch`) degrades the park. The caller then restores the captured
originals, unless the pass was superseded. Then it writes nothing and marks the
source unverified. `ParkAttempt` checks no size: a window taller than the corner screen comes back cut to that
height, and the next show retiles it.

### Refusal diagnostics

A refusal reports one line per leaf the search tried, with the incoming id,
the tenant that refused, the slot, both required sizes, the axis and the
source. There is deliberately no single "largest free slot" figure: which
leaf can take a window depends on the split direction, the ratios and the
tenant already sitting there, so one number would be a fiction.
`minSlotDimension` never appears as a source, because `fittingLeaf`'s second
pass ignores it — it is a preference, not a refusal.

## Swap

Direction swap (`Hypr+Shift+Arrow`) goes through
`canSwapWindows` first. The check:

1. Snapshot the tree.
2. Trial-swap the two windows with cleared `userSetRatio` flags.
3. Reset every internal node's `splitRatio` to the default so the
   trial layout matches what the actual swap will produce.
4. Ask `TilingEngine.layoutCanAccommodateKnownMinimums` whether the
   resulting layout fits every recorded min size.
5. If it does not, run the trial again with the observed bounds of both
   windows and the tree's tenants set aside (`swapFit`). A pass here means
   only memory refused, so the real swap runs under that bypass.
6. Restore the snapshot and return the answer. Only a refusal by both trials
   refuses the swap.

The check counts every floor `minimumSize(for:)` reads, a `seeded` guess
and a window's own mirror included, with a 20 pt margin, as in 67cf0c6. So
a seeded floor can refuse a swap. Each side's pass keeps
next's pre-shape (`source=swap`) and never reaches the `LayoutFit` ladder.
A refusal on the second side after the first was written rolls both
back, and the undo pass logs `source=swapUndo`.

The synchronous `swapWindows` path returns true only after verified
acceptance. A rejected attempt restores the prior tree and captured actual
frames, with restoration verified separately. Keyboard rejection retains
its existing feedback behavior.

## Pointer target insertion

`TiledDragHandler` owns a press snapshot and a deferred release. It captures
the actual frames of the source tree and visible floating occluders once.
A press must hit exactly one tile and no occluder. A press that hits no tile
and no occluder takes the tile whose edge is within the outer band below,
the nearest one when two are, and none when two are equally near. macOS
starts an edge resize a few points outside the window, which is the gap
between tiles. Floating and scratchpad presses do not start tiled insertion.

The mouse-up event supplies the release point. The mouse lifecycle latches the
logical Hypr key when it is held at press, pressed during the drag, or still
held at release. After the 100 ms settle delay, a bounded read of the captured dragged window
separates manual resizing from movement (`TiledDragSnapshot.gesture`). The
window is unmoved when its position and size are each within a point of the
captured frame, so text selection does not rearrange unmoved windows. It is a
resize only when all three of these hold:

- The press landed on the window's resize border. The border is a band just
  inside the captured frame: 8 points at the left, right and bottom edges and
  4 at the top, corners giving two edges. The top band is narrow because the
  title bar starts right below it. An outer band of 5 points, capped at half
  the gap so a press in the gap belongs to one side, counts the same as the
  inner band (`TiledDragSnapshot.outsideBand`). With no gap there is no outer
  band.
- The edge opposite every grabbed edge stayed within 3 points: maxX for a
  left edge, minY for a bottom edge, and so on.
- At least one grabbed axis changed size by more than 4 points.

Anything else is a move. A size change on an axis nobody grabbed counts
neither way. An aspect-locked side resize moves the other axis, and a corner
press the band reads as one edge is still that edge's resize. A small resize
reads as one from its first few points, which keeps the live preview from
flashing at the start of an edge drag.

A real edge or corner drag keeps the far edge still. A move keeps no edge
still, even when the app changes its own size on the way. Messages changes
its height by up to 279 points when it is dragged onto the ultrawide. Reading
that as a resize rejected the drop, or grew its tile on the source, and a
press in the top of the title bar would still have done it under a band
alone. A capture by window id has no press point, so size alone decides
there, a change over 20 points as before.

An ordinary move chooses a target from the release point within the source
workspace and physical display. The nearest normalized target edge selects
left, right, top, or bottom insertion; ties use that order. A latched Hypr
gesture requests a same-tree swap instead. A release on
the source display without a target restores and verifies the captured
frames, silently: nothing was written before the refusal, the window goes
back to its slot, and the key keeps speaking for its geometry. Every other
refusal beeps and flashes, and one that wrote frames also marks the key
unverified. A release on another display is a drop across monitors,
described below.

`BSPTree.candidateTree` clones the source, removes the dragged leaf, and
splits the target on the selected side. Horizontal splits create columns;
vertical splits create rows. The candidate preserves unrelated node state
and exact membership. Every leaf must satisfy Max Splits before candidate
writes. Restoration writes remain available when a candidate fails preflight.
This hard limit also applies to Hypr swaps and manual resize candidates;
an existing tree deeper than a newly lowered limit is restored rather than
applied. Keyboard swapping retains its existing path.

A resize candidate moves only the splits whose lines the dragged edges
were (`BSPTree.applyResizeDelta`). Each edge of a leaf lies on at most one
split: the lowest ancestor on that axis with the leaf on that side. A higher
split on the same axis sits past a sibling, so it keeps its ratio. On an
ultrawide `[A | [B | C]]` with both splits horizontal, dragging C's left
edge moves only the inner split; the old walk also moved the root to C's
edge and squeezed B to 417 pt. A corner drag moves at most one split per
axis. An edge the drag left within 3 points of where it was
(`TiledDragSnapshot.heldEdgeTolerance`) moves nothing, even if the window
was not exactly on its slot: a terminal 12 pt short of its slot, dragged by
its right edge, used to move the split under its bottom edge too. A split
line that would move less than a point stays
(`TilingConfig.manualResizeMinimumMove`), and one never moves against the
drag: that terminal dragged 8 pt wider still ends 4 pt inside the line, which
stays where it is. Where no two ancestors share an axis, as in a three-window dwindle,
the ratios are the same as before.

A manual resize that squeezes another window below what it takes stops
there, as a keyboard resize does, with no shake. The known-minimum
adjustment below cannot do it alone: the divider the drag moved is flagged
hand-set, and the adjustment looks past those. So `BSPTree.yieldResize`
moves that divider back just far enough, never past where the drag found it:

- For a known minimum, before the first write.
- For a size nobody knew, after the refusal. The windows are not rolled back
  first. The refused readback, held to the same guards as a learned minimum
  (`FrameReadbackPoller.learningRefusal`), gives the size, and the new layout
  gets one try (phase `adjusted`), if the drop's 2.5-second budget is not
  spent. A second refusal restores the originals and shakes.

The dragged window's own minimum never moves the divider back. A window with
no room to give leaves the layout as it was. Nothing is recorded as a
minimum. Inserts, swaps and drops across monitors do not give way like this.

### Resizing by the divider

Two Experimental switches move a split without the app's own resize, so the
user sees where it stops before letting go. Nothing is written until then:
the drag moves outlines, and the release is one resize drop
(`TilingEngine.dropTiledDrag` with a `TileResize`) with the same retry,
rollback and shake as a window's own edge drag.

- **Resize handle between tiles.** A press in the gap, or up to 4 pt over the
  tiles beside it, is held until it moves 3 pt. Across the line it is a
  divider drag. A click, or a drag along the line, goes to the app with the
  held press first. The second press of a double-click never does: macOS
  stretches a window whose edge is double-clicked over its neighbor.
  Letting it go puts the line in the middle of its split.
- **Resize with Hypr and right-drag.** A press anywhere in a tile moves its
  nearest edge on each axis that is a divider, so near a corner it moves two.
  On a trackpad two sliding fingers scroll
  and leave the pointer still, so there the scroll is the drag, pressed or
  not (`ResizePress`).
  Every tile the drop would change gets an outline. A right click that never
  moves goes to the app.

A line with stacked tiles beside it is one split, or several that line up.
Where the press lands decides what moves (`BSPTree.grips`):

- **Near the spot where two of them meet, the whole line.** On the handle that
  is a quarter of the shorter tile to each side, at most 80 pt; inside a tile,
  a quarter of that tile. Lines that belong to separate splits move together.
- **Anywhere else, the edge of the closest tile alone.** If its row lines up
  on both sides of the line, as in a two by two, the tree is first regrouped
  so that the row has its own split, with every frame kept (`splitRow`). The
  edge then slides. Otherwise nothing could fill the space beside the tile at
  an arbitrary width, so the edge goes in steps (`stepped`): out over the
  next columns, which move up or down beside the rest of the stack, or back to
  a line in the next tile of the stack, whose other half grows into the gap.
  A step is taken a third of the way there. Until then the tile's outline
  follows the pointer in orange, and letting go does nothing.

A tile that fills the width or height has no line at the screen's edge, so it
gets a grip there for its way back. The middle tile of three has no edge of
its own: two others would have to fill in for it. If both edges of a corner
press are a tile's own, the one dragged further moves. No step is offered
that needs a ratio outside 0.15 to 0.85 or passes Max Splits. A refused step
has no older ratio to give way to, so it goes back with the shake.

The bar on the line is as long as what would move, and the knob where tiles
meet is filled while the pointer is on the part that moves all of it. With
Hypr held the same bars show inside a tile, for a right-drag from there.

`BSPTree.dividers` gives each line the range the known minimums leave it, on
both sides and through nested splits, whose own ratios are kept. A size
nobody knew is found only on release, by the retry above. `movesDivider` on
the snapshot lets the retry count the drop's own window too: its app never
resized it. `TiledDragController` remembers a refused size for the next drag,
apart from the min-size memory, until the window takes less or is gone.

The tap asks the window server which window a press would reach
(`NSWindow.windowNumber(at:belowWindowWithWindowNumber:)`). The window list
alone is not enough: HazeOver keeps a click-through window on layer 0 over
every inactive tile.

The candidate's layout gets the known-minimum ratio adjustment. If a known
minimum still overflows its slot by more than 20 points
(`TilingConfig.frameToleranceXPx`), the drop is refused (`noRoom`) before
any candidate write, and the captured frames are restored. Two windows with
a 446 pt minimum height cannot stack in an 835 pt column, for example. This
covers inserts, Hypr swaps and manual resizes. The cross-monitor drop uses
the same check (`crowded`).

The engine applies the candidate through the verified sizing transaction
and replaces the mapped tree only after all resulting frames are accepted.
Failure leaves the old topology in place and verifies actual pre-drag frame
restoration. Failed restoration is reported as degraded; stale work stops
without overwriting newer geometry. Anything short of a committed drop marks
the `(workspace, screen)` geometry unverified.

A finished drag decides, per member, what its cached geometry is worth, and
every cache holding drag geometry takes the same decision, so the tiled
positions and the per-window frame cache cannot drift apart. A committed drop
and a verified rollback refresh every member from the readback. A degraded
drop invalidates every id either attempt may have written, plus the dragged
id — macOS moved that one, so an unverified outcome says nothing about where
it is — and preserves the members nothing touched. A degraded drop that
carries no provenance clears every member, because then nothing is provably
untouched. Clearing only the dragged id would be wrong: a rollback writes
every captured original. The finishing flag suppresses polling
through the settle delay and transaction, without a fixed expiry timer.

### Dropping on another monitor

A plain move released on another display lands in the workspace visible
there (`WorkspaceManager.workspaceForScreen`). The release screen is the one
whose whole display frame holds the point, menu bar and Dock included. The
drop places the window the way a same-tree drop does:

- Over a tile, the window is split in beside it on the nearest normalized
  edge, with the same edge rule and the same split.
- In a gap or the padding, the nearest tile takes it, the lower id on a tie.
  The edge is measured from the point clamped into that tile.
- A latched Hypr gesture swaps it with that tile. The
  two windows trade leaves, trees and workspaces. Both topologies stay as
  they were. Ratios move only for a known-minimum conflict, as on any drop.
- A workspace with no tiles takes the window as its tree root, swap or not.

The source tree loses the window the way it would on a close, and a source
tree left empty is dropped. Visible floaters on the release screen do not
block the drop. The same-tree release ignores them too.

The release screen's tree is read before anything is written, and its
members' actual frames become its originals for a rollback. The target tile is
chosen from that tree's own layout slots, the same ones the live preview uses.
Both candidates are private clones from `BSPTree`, built in the engine's drop
path. Each must stay within its own screen's Max Splits. Each layout gets the
same known-minimum ratio adjustment and refusal as a same-tree drop. If a
known minimum still overflows its slot by more than 20 points
(`TilingConfig.frameToleranceXPx`, the overshoot a readback may show), the
drop is refused (`noRoom`) before any candidate write. The release screen's
frames go out first, then the source's. Each screen has its own
`FrameSizingAttempt` against its own usable frame. A window crossing screens
takes the engine's write order, and two displays with different backing
scales get the scale-change budget. Both trees publish together, and only
after every frame on both screens was accepted.

A call that times out on either screen gets its one longer try first.
 All of a drop's attempts share
one 2.5-second budget for those longer tries (`TiledDragBudget`). Once it is
spent, a timeout gets no longer try, and the drop goes on with its plain
attempts to its plain outcome. The cut logs `frame attempt AX timeout
recovery skipped`. The budget bounds the retries, not the drop. Each
capture, candidate and rollback still runs with its own deadline of 0.36
seconds, or 1 second under the scale-change budget. So a drop that ends up
rolling both trees back can still hold the main thread past 2.5 seconds.

A refusal before the first write puts back only the source. The release
screen was read but never written. These refusals are no target, no room,
Max Splits, and an invalid candidate, and they report as an ordinary
same-tree restore that marks only the source key.

A sizing failure after the writes began puts both trees back. The source's
captured originals go first, the dragged window's among them, then the
release screen's. Each set is verified against its own screen. Neither
topology changes, and every key that has a tree is marked unverified. A
release screen with no tree has no key to mark. So does a commit whose frames
were accepted but whose setters did not all return success
(`unverifiedCommit`). The dragged window may already stand on the release
screen, and publishing nothing while it stays there would leave the source's
tree and membership claiming it. Superseded work writes nothing more, on
either screen, as on a same-tree drop: a newer operation owns the geometry.
A failure whose drop went stale before the rollback is reported degraded
without one. The cache rules above cover both trees' members, and deferred
degraded feedback waits for both keys to verify again.

Workspace membership changes only on a commit, through
`WorkspaceManager.moveWindow`, for the dragged window and for a swapped one.
It moves in the same synchronous step that published the trees, before the
drop is reported. After a commit the dragged window keeps focus, and the
border is drawn on its verified frame rather than on a live AX read.

These cases restore exactly as a release without a target always has: a
disabled release screen, the scratchpad layer up on any screen, a scratchpad
source, a point on no screen, and a resize candidate, which keeps the
same-tree resize rule. A window that did not move is still ignored.

### Live drop preview

While a tiled drag is in progress, a translucent highlight shows where the
window will land. It uses the focus color the user picked, at low alpha: the
bracket color when brackets are on, else the focus border color when the
border is on, else brand cyan (`UserConfig.resolvedDropPreviewColor`). It has a
thin border and the window corner radius. It appears only after all of these
hold:

- the press was captured as a tiled press
- the pointer has passed the drag threshold
- the drag is a move by the drop's own rule (`TiledDragSnapshot.gesture`),
  applied to the dragged window's frame from the window list
  (`CGWindowListCreateDescriptionFromArray`, not AX) at every update. A press
  that selects text leaves the window unmoved, and an edge drag becomes a
  resize, so neither shows a preview. The drop reaches the same verdict from
  its settle read.

What it shows:

- **Plain insert, on either monitor:** the rect the dragged window would get.
  That is its slot in the candidate tree the drop would build, with the same
  known-minimum adjustment.
- **Swap (Hypr latched or held):** the whole target tile.
- **An empty workspace on another monitor:** that screen's tiling rect, inside
  the outer padding.
- **Nothing** wherever the drop would restore: a gap on the source, a disabled
  monitor, the scratchpad, a point on no screen, past Max Splits, or no room
  for a known minimum.

Preview and drop cannot disagree, because both come from the same parts:

- `TiledDropPlanner` picks the target and edge. The drop calls it too: its
  same-tree target at release, and its target on another monitor.
- The source tiles are the press capture, which the drop resolves against as
  well.
- Another monitor's tiles are that tree's own layout slots
  (`TiledDropPlanner.slots`), not a live read. The drop picks its target
  from those slots too. It still reads that screen's frames first, for the
  rollback.
- The rect comes from `TiledDragTransaction.previewFrame`, which builds the
  same candidates as `drop` and `dropAcrossTrees`.

No AX call runs while the pointer moves. Another monitor's tree is kept
between updates only while its workspace is still the one visible there and
the tree is unchanged. A workspace switch, the scratchpad, or any layout since
the press (which supersedes the drop) shows through at the next update. A
workspace change or a hotkey action also asks again straight away. Updates come at most 60
times a second. A move inside that interval is held and applied when it ends,
so the last position always shows. The panel redraws only when the rect
changes. A Hypr press asks again at the last point. The
highlight hides at mouse-up, on a stop, and when there is nowhere to land.
Nothing keeps running after the drag: one held update at most, and it does
nothing once the drag has ended.

## Maximize

`toggleMaximize` (Hypr+F) fills the display with one window over its workspace.
It is not native fullscreen, which would open a new Space. The window gets the
frame it would have alone in the tree: the tiling rect inset by the outer
padding, with the menu bar still showing.

`TilingEngine` keeps one maximized window per key. The tree does not change, so
ending the maximize puts every window back in its slot with its ratios intact.

- **Passes.** `applyTrackedLayout` runs the tree's pass without the maximized
  window (`unwrittenWindowIDs`), then writes its full frame with a verified pass on a
  private one-window tree. A refusal there can't touch the real tree's ratios. It
  ends the maximize and writes the tree again.
- **Staying maximized.** A workspace switch keeps it. Coming back, the switch
  focuses that window before any other tile, and the pass restores both frames.
  A tile closing under it keeps it too.
- **Ending it.** Pressing the chord again. Focus reaching a tile under it
  (`endMaximizeIfFocusLeft`). A drag or resize of it, checked on mouse up with the
  drift tolerances. A newcomer in the tree, a window swapped in from another
  screen, the window leaving the tree, or the window being left alone in it. Any action in `ActionPolicy.endsMaximize`, which
  ends it first and then runs on the restored layout. A pause, a stop or a display change.
- **Other readers.** Tiles under it leave `tiledPositions`, so hover and click
  hit-tests only find the maximized window. Their intended rects stay, and
  directional focus uses them, so an arrow key reaches a neighbor and ends the
  maximize. `TiledDriftMonitor` skips the maximized window, and a press on the
  key takes no tiled drag capture.

A floating window has no tree, so `FloatingWindowController` keeps its frame and
puts it back on the second press. Moved to another display in between, it fills
that display instead. The state is not saved: a restart re-tiles.

While a display showing now has a maximized window, the Full menu bar label shows one
icon in place of the workspace numbers, after the scratchpad mark when it shows one. Compact fills its one badge instead
(`3.square.fill`) while the workspace it shows has one. A workspace name shown
as text, anything but one Latin letter or digit (SF Symbols has badge symbols
only for those), gets the icon beside it. Every start and end shows the switch HUD
with `FULLSCREEN` and On or Off, whatever caused it (`TilingEngine.onMaximizeChanged`).
Workspaces that aren't showing stay quiet.

A window alone in its tree already fills the display, so the action does nothing.
A window whose size can't be set, or that won't take the frame, gets the error flash.

## Known limitations

### Squishy-sibling swap rejection

When a swap squishes a "squishy" sibling — an app with no
AX-reported or readback-confirmed minimum size (Sidenote in the
canonical user setup) — the mathematical layout fits,
`overflowingWindows` reports no conflict, and the swap accepts. The
resulting compression may look visually wrong even though the
geometry is technically valid.

A "comfort band" rejection criterion was investigated and
deliberately deferred. Arbitrary thresholds risk false-rejecting
layouts that genuinely fit — Spotify needing 67 % of screen width
on a 1200 px monitor is a legitimate split, not a comfort
violation. The behavior is acceptable for now; future work would
either learn a per-app comfort minimum from accepted layouts or
expose a per-app override.

### Restored ratio versus the smart-insert fit check

Smart insert judges whether a leaf has room by splitting its rect
50/50, but a restored boundary is applied afterwards by
`applySavedRatios`. A remembered 0.85 can therefore starve the small
side of a slot that the fit check passed. This is the same exposure a
manual resize already has, so it is left alone.

### Incumbents the judge drops

The automatic judge can find that an incumbent fits nowhere: its floor
and its neighbors' floors cannot share the rect in any shape. A retile,
a reveal, a restore, a display change and a resume then drop the fewest
windows, and those float in place (see [Admission recovery](#admission-recovery)).
Two gaps remain:

- A scratchpad tile, the end of a maximize and the retile after a removal
  keep the old pre-shape and do not drop. The next retile of the key does.
- Every user action (toggle split, resize, swap, float→tile, the
  maximize fill) and the tiled drag run as in 67cf0c6. They never drop
  and never reach the parked follow-up. A refused write over a parked
  original ends degraded, as in next, and the next retile of the key
  settles it.

### A drag whose write and rollback both fail

A tiled drag that is refused after its writes began, and whose rollback is
refused too, still ends `degraded`, as before. It does not go to the no-fit
outcome that floats the fewest windows. The key is marked unverified and
the next accepted layout settles it.

### Seeded floors at startup

Only evidence floors steer the judge. A window whose floor is still a
seeded guess is laid out as if it had none, so the first pass at startup
can write it below the guess and be refused. That refusal turns the guess
into an observed floor. From there the pass recovers as next did: the
adjusted pass, then the rollback. The re-ask runs only when an original
stands parked, so a startup pass with its windows on screen never takes
it.

### Tiling tree keying

`TilingKey` keys on screen-origin coordinates
(`x * 10000 + y`). If two monitors swap physical positions during a
reconnect, trees follow the position rather than the physical
display. Migrating to `displayID` keying is tracked but not done —
the change is risky in isolation because it interacts with
`WorkspaceManager.screenID` (also coordinate-based) and the
home-screen migration path in `handleDisplayChange`.
