# Debugging

HyprMac logs through `os.Logger`. The subsystem is the running app's
bundle id: `com.zachgray.HyprMac` for release and
`com.zachgray.HyprMac.debug` for the Debug app. The recipes below use
the release id; swap in the debug id when reading the Debug app. This
document covers how to read the logs, how to enable verbose logging in
Release builds for support sessions, and the smaller knobs available
for narrowing the output.

Quick rules:

- Call `/usr/bin/log` by full path. A shell function can shadow `log`,
  especially over SSH.
- Only `.notice` and above persist. `.debug` lines show up only in a
  live stream started before the repro:
  `/usr/bin/log stream --level debug --predicate 'subsystem == "com.zachgray.HyprMac.debug"'`.
- Debug builds also keep a file log at
  `~/Library/Logs/HyprMac/<bundle id>.log` (see below).
- The running build's source is `HyprMacSourceRevision` in the app's
  Info.plist. `scripts/build-debug.sh` fills it in as
  `<sha12>+<content hash>`; other builds leave it empty or `unknown`.
- Intermittent bugs: no repro, no guess fix. Add `.notice` logs at the
  suspect paths, ship them in the Debug app, and fix only once the logs
  confirm a cause. Keep those logs afterward.

## Log tiers

Two tiers, defined in `Shared/Log.swift`:

- **Diagnostic** — `.notice`, `.warning`, `.error`, `.fault`.
  Always emits via `os.Logger`. Visible in Console.app for support
  even on shipping Release builds. Used for fallback / suppression
  decisions, error paths, and anything a user might be asked to
  share when reporting a bug.
- **Trace** — `.debug`, `.info`. Developer-only. In DEBUG builds,
  emits when the level is at or above `LogConfig.traceMinimum` and
  the category is in `LogConfig.enabledCategories`. In Release,
  emits only when the `HyprMacVerboseLogging` `UserDefault` is
  set.

`privacy: .public` is applied to every message, so nothing in a log
line is redacted. Most lines carry only window IDs, workspace numbers,
screen names, action names and durations. Some lines also carry
window titles, such as discovery's `window returned:`, `new window:`,
`FLAP:`, `drift:` and `AX filter dropped:`, and lines from the scratchpad,
workspace moves and the engine. Command text must
not enter log strings.

## Categories

Each log site picks a category from `LogCategory`:

```
orchestration  state         focus         tiling        workspace
discovery      input         mouse         drag          hotkey
floating       ui            border        dimming       overlay
config         persistence   migration     sync          lifecycle
accessibility  space         display
```

Categories surface as the `category` field in Console, so you can
filter by subsystem + category to scope logs to one subsystem
without scrolling through everything.

`LogCategory` has more names than the code uses. These have no log sites today:
`input`, `drag`, `ui`, `dimming`, `overlay`, `migration`, `sync`,
`accessibility`, `space`, `display`.

## Console.app filter recipes

Open Console.app, set the device dropdown to your Mac, and apply
these filters via Action → Search.

### Everything HyprMac

```
subsystem:com.zachgray.HyprMac
```

### One category

Replace `tiling` with the category you want.

```
subsystem:com.zachgray.HyprMac category:tiling
```

### Errors and warnings only

```
subsystem:com.zachgray.HyprMac category:any messageType:error,fault,default
```

(`messageType:default` covers `.notice`. `messageType:debug` covers both
`.info` and `.debug`, since the trace tier all goes out at debug level.)

Save the filter via Action → Save Search so it lands in the sidebar.

## Streaming to a file

```
/usr/bin/log stream --level info --predicate 'subsystem == "com.zachgray.HyprMac"'
```

Use `--level debug` for trace logs (DEBUG builds, or Release with the
verbose toggle below). Pipe through `tee` to keep a copy:

```
/usr/bin/log stream --level info --predicate 'subsystem == "com.zachgray.HyprMac"' | tee hyprmac.log
```

Predicate variants:

```
# one category
--predicate 'subsystem == "com.zachgray.HyprMac" && category == "tiling"'

# multiple categories
--predicate 'subsystem == "com.zachgray.HyprMac" && (category == "tiling" || category == "discovery")'

# warnings and above only
--predicate 'subsystem == "com.zachgray.HyprMac" && (messageType == error || messageType == fault)'
```

## Debug builds keep a file log

macOS never persists os_log `.debug` lines. By the time you run `log
show` after a bug, only `.notice` and above survive — every `retile:
workspace=`, `window gone:` and poll-timing line is already gone. So debug builds also append every `hyprLog` call, at
every level and every category, to a plain text file.

Path (one file per bundle id, so the debug app and a release build
never share):

```
~/Library/Logs/HyprMac/com.zachgray.HyprMac.debug.log
```

One line per call, format stable:

```
2026-09-12T19:41:02.123-0500 [debug] [discovery] window gone: 1304
```

Timestamp, then `[level]`, then `[category]`, then the message.
Levels are `debug info notice warning error fault`; categories are the
`LogCategory` names listed above.

The file rotates at 20 MB: the current file is renamed to
`<name>.log.1` (replacing any previous `.1`) and a fresh one starts.
So the log costs at most ~40 MB on disk.

Tail it from another machine:

```bash
tail -f ~/Library/Logs/HyprMac/com.zachgray.HyprMac.debug.log
```

`WindowManager.start()` logs the exact path at `.notice`, so
`log show` tells you which file the running instance is writing to:

```bash
/usr/bin/log show --predicate 'subsystem BEGINSWITH "com.zachgray.HyprMac"' --last 5m | rg 'file log:'
```

The switch is `LogConfig.persistentFileLog` in `Shared/Log.swift`. It
defaults to `true` under `#if DEBUG`; in Release it follows the same
`HyprMacVerboseLogging` user default as trace logging (below). If the
directory or the file cannot be created the log disables itself
silently — one `.notice` says so and the app runs unchanged.

### Frame write tracing

`FrameSizingAttempt` traces every AX frame write and every readback at
`.debug` under `category: tiling`, so the file log shows what was asked
for and what actually came back — not just the final `verified layout`
verdict. Every line carries `phase=`, one of `candidate`, `adjusted` or
`restoration`: `candidate` is the first try at a layout, `adjusted` the
retry after min-size ratio adjustment, `restoration` the rollback to
captured original frames. The fourth phase, `capture`, writes nothing and
logs no trace line; it appears only in typed results. The line shapes:

- `frame write: wid=<id> phase=<…> target=(x,y,w,h)` — once per window,
  before its writes. The target is the frame the layout asked for.
- `frame write: wid=<id> phase=<…> steps=<label>:<raw>/<n>ms,… complete=<bool>`
  — once per window after its writes, listing every AX setter that went
  out with its raw `AXError` code (0 is success) and how long it took.
  `size2` is the second size write of the resize-move-resize pattern.
  A window that moves first lists `position` first, then
  `settle:ok/<n>ms` or `settle:cut/<n>ms` for the wait on its position.
  `complete=true` means all three setters returned success; it is
  evidence that the writes were issued, not proof the app applied them.
  A window that never got past the EnhancedUI bracket logs `steps=none`.
  With `HyprMacFrameWriteTrace` on (see below), the line ends with
  `frames=<step>→<frame>,…`.
- `frame readback: wid=<id> phase=<…> sample=<n> actual=(x,y,w,h)
  delta=(dw,dh) dx=<>,dy=<> onTarget=<bool> at=<n>ms` — one per
  settle-loop sample that did not land exactly on target. `delta` is
  size (actual minus target), `dx`/`dy` position, `at` the time since
  the attempt started. `onTarget` is the verdict's own tolerant matcher:
  a dwindle split lands on a half point and the app answers on the
  integer, so the sample is off by 0.5 and `onTarget=true`. A
  cell-quantizing app (terminals) shows a steady non-zero delta with
  `onTarget=true` for the same reason. `onTarget=false` on a stable
  sample is what actually costs the settle floor.
- `frame attempt: phase=<…> gen=<n> wids=[…] verdict=<…> written=[…]
  complete=[…] readback=<complete|partial>/<stable|unstable>
  write=<n>ms read=<n>ms settle=<n>ms elapsed=<n>ms headroom=<n>ms` —
  once at the end of every attempt, the restore attempt after a
  rejection included. `written` is every window a setter was issued
  for, `complete` every window whose three setters all returned
  success. `write` covers the write pass, `read` the settle loop,
  `settle` just the sleeps inside it, and `headroom` is what was left
  of the attempt's deadline: 0.36 s, or 1 s for a pass that moves a window
  across a backing scale change, grown for the targets and cut to what is
  left of the two-second pass budget (`docs/tiling-algorithm.md`
  "Two-pass layout").
- `frame attempt: phase=candidate gen=<n> wids=[…] verdict=accepted in
  place — every window is already on its target in two reads, nothing
  written` — at debug, instead of the line above, for a first pass whose
  targets the capture already found in place and a second read
  confirmed. No setter went out and nothing was waited for.

`FrameReadbackPoller` logs one `min evidence:` line per window it treats
as a min-size conflict, under the same category and tier:
`min evidence: wid=<id> phase=<…> target=<w>x<h> actual=<w>x<h>
axis=<width|height|width+height> written=<bool> complete=<bool>
stable=<bool> learn=<bool> refused=<reason> source=readback`. `learn`
is the whole point of the line: `false` means the oversize taught
nothing, and `refused` names the guard — `ioFailure`,
`writesIncomplete`, `readbackIncomplete` or `originMismatch`.
`originMismatch` is the common one: the window is not where it was told
to go, so its size is whatever it already was. `refused=none`
accompanies `learn=true`. The enum has two more cases,
`restorationPhase` and `notRejected`, that this line can never carry:
the line is only reached inside a rejected candidate or adjusted pass,
and a restoration pass classifies nothing, so it logs no `min evidence:`
lines at all.

Every candidate that is refused also logs one line at `.notice` under
`tiling`, so Console shows it without the file log or the trace tier:

```
verified layout candidate failed: reason=geometryMismatch(74) phase=candidate off=[74: target=(1724.0, 38.0, 1708.0, 1394.0) actual=(1724.0, 38.0, 1708.0, 1136.0)] actual=[115: (8.0, 38.0, 1708.0, 1394.0), 74: (1724.0, 38.0, 1708.0, 1136.0)]
verified layout rollback leaves newcomers in place: ids=[74] — their originals are outside the restoration rect
```

`off` lists each window that read back more than a point from its target,
or `actual=unread` when the readback never got it. `phase` is the pass that
failed last: `candidate`, or `adjusted` after a min-size ratio adjustment.
The `verified layout rejected and restored:` and `verified layout
degraded:` lines that follow print the frames after the rollback, which is
why this line exists. The second line names newcomers whose captured
original was off the restoration rect — a window moved in from another
screen, or a parked one. The rollback puts the incumbents back and leaves
those wherever the candidate left them: on the destination if their writes
went out, where they were if the candidate failed before reaching them. An
ordinary tiling pass then reports them stranded, and the admission
recovery's lines follow.

An attempt that times out also logs one `.notice` line with its timings, so
Console shows which call used up the budget without the file log (the numbers
here are made up):

```
frame attempt timed out: phase=candidate gen=812 wids=[59300] reason=deadlineExceeded written=[59300] complete=[59300] read=[] write=190ms readLoop=190ms settle=0ms elapsed=380ms deadline=360ms samples=1 slowestRead=190ms steps=[59300:size:0/2ms,position:0/95ms,size2:0/95ms/total=192ms]
```

`read` lists the windows that read back before the budget ran out.
`steps` is per window: each setter with its raw AX code and duration, then
the window's total, which also covers the Enhanced UI begin. `slowestRead` is the
longest single position-plus-size read. Timeouts are `deadlineExceeded`,
`attemptsExhausted` and `cannotComplete` failures.

A pass that moves a window onto a screen with a different backing scale
logs, before its first write:

```
verified layout scale change: ids=[59300:1x→2x] deadline=1000ms
```

A window crossing onto another screen logs its write order once per attempt,
before its first write. The reason names the screen holding most of its
original:

```
write order: wid=77803 size-first (fits source S34C65xT) target=1496x841
write order: wid=5100 position-first (does not fit source LG BL450) target=3424x1399
write order: wid=5300 position-first (parked) target=1496x928
```

A window that stays on its screen but whose target would hang off it from
where it stands is staged in place. That line is `.debug`, so it is only in
the file log, and its `frame write:` steps start with `position0`:

```
write order: wid=3546 staged in place (hangs off source onn TV from where it stands) target=948x473 via=(964,41)
```

A position-first window whose position does not read back on target twice
within a third of the deadline is sized anyway, and says so:

```
position settle cut short: wid=<id> phase=candidate after=<n>ms samples=<n> last=(x,y) target=(x,y) — writing size anyway
```

A position-first window whose old size, put at its target origin, would hang
off the destination screen moves first to the nearest origin where that old
size stands on the screen, is sized there, then moves to its target. An old
size longer than the screen stands at that edge. Its
`steps=` then read `position,settle,size,position2,settle2,size2`: it settles
again once it crosses. A position-first window that stands on a screen and is
longer than its target shrinks there first. Its `.debug` line is
`write order: wid=<id> shrinks first 3424x1296 -> 1064x1296`, and its steps
read `size0,position,settle,size,position2,size2`. A second settle that is
cut short logs `step=position2` in its `position settle cut short:` line. A
size-first window staged on the screen it leaves logs
`write order: ... staged in place ... crossing`. A rollback that
carries a window back across screens logs `write order: ... phase=restoration`
and writes it the same way. A min-size refusal read from a
position-first window stays that window's: its `min-size record:` line ends in
`shared=false` and the app hint does not move. If its readback is the size it
had before the write, it also logs `floor from an unchanged size:` (see
"Declared size limits from WindowServer"). An open or save panel's
refusal stays the panel's the same way, and its line ends
`shared=false filePanel=true`. So does a window that declares one fixed size
(min equal to max), `shared=false fixedSize=true`.

With `defaults write <bundle id> HyprMacFrameWriteTrace -bool YES` (off by
default in every build, since the reads run inside the write deadline), each
window's frame is also read before its writes and after every setter. A
refused attempt then logs one line per window its failure names (issue #43):

```
frame write trace: wid=9256 phase=candidate gen=12 reason=outsideUsableFrame(9256) target=(-956,10,946,1060) frames=[before→(-1920,0,1920,1080),size→(…),position→(…),size2→(…)] read=(-956,10,946,1080) positionFirst=false
```

A setter whose own frame is already off says the app or macOS clamped it
there; frames on target after `size2` with an off `read` say the app undid
the write afterwards.

The admission recovery's narrowing lines, all `[notice] [tiling]`:

- `admission retry tiles what fits: refused=[…] ws<N> — the known minima
  do not fit them beside the rest` — the retry dropped the fewest
  newcomers the known floors rule out and ran the pass for the rest,
  before writing or after an attempt that learned the floors. The dropped
  ones come back refused and float without another attempt, as
  `noFittingSlot`.
- `admission recovery narrowed: floating […] ws<N> cause=<failure> —
  retrying […] without them (round <n> of 3)` — the retry was refused on
  some of its newcomers: those float, the rest get the pass again inside
  the same retry. After three rounds the rest float as before.
- `admission retry tries the slot the learned minima fit: ws<N> ids=[…]
  cause=<failure> pass=<n> of 2` — the attempt was refused but taught a
  new minimum, and the fit check with it found a slot. The pass runs again
  into the unchanged incumbent tree before anything floats.

The admission recovery's timeout lines, all `[notice] [tiling]`:

- `admission retry timed out: ids=[…] ws<N> cause=<failure> — not a refusal,
  retrying in <ms>ms` — another retry is armed (500 ms, then 1000 ms).
- `admission retry attempt: ws<N> bypassMinimaBefore=[…] keepOnTimeout=true`
  — the last retry the bound allows. Any attempt that follows a narrowing
  round also ends with `narrowed=<n>`.
- `verified layout kept unverified: reason=<failure> phase=<…> ids=[…] — a
  timeout, not a refusal; no rollback`, then `admission kept unverified:
  ws<N> ids=[…] reason=<failure> — tiled, key marked unverified`, then
  `admission recovery resolved: <id> (kept tiled unverified after <n>
  timed-out retries, last=<failure>)`.
- `admission recovery held: ids=[<id>] ws<N> — last retry timed out without
  a complete write (<failure>); in no tree, not floated` — some window did
  not get all three setters back, so the last retry had nothing to keep. A
  later layout that tiles the window releases it.

A setter that answers -25205, all `[notice] [tiling]`:

- `size write refused: wid=<id> pid=<pid> size=<w>x<h> — resent after a 1pt
  nudge: <code> server=(…)`: the first answer, the code the resend got, and
  where the window server had the window right after. The server trails the
  app by a few tens of ms, so an old size here is not yet a failed write.
  With `the window has it, nothing resent` (`.debug`) the server showed the
  size after the first answer.
- `size write answered -25205 before its resend: wid=<id> phase=<phase>
  target=(…): the window server judges this window`: the resend got a success
  code. The readback still comes from the window server.
- `size write answered -25205: wid=<id> phase=<phase> target=(…): the window
  server judges this window` (also `position`, `size2`, `position2`): the
  resend was answered -25205 too. The attempt goes on.
- `refused <size|position|size+position> write judged by the window server:
  wid=<id> phase=<phase> target=(…) server=(…): on target`, or `: off target,
  write failed`: the verdict for the attribute whose last setter was still
  answered -25205. Off target ends in the usual
  `verified layout candidate failed: reason=writeFailed(<id>, -25205)`.
- `window server has no frame for wid=<id> phase=<phase> twice running:
  unavailable, not refused`: the window closed during the readback.
- `admission retry lost window <id>: ids=[…] ws<N> cause=<failure> — not a
  refusal, retrying in <ms>ms with a fresh window walk`: the retry could
  not find a window that is not one of its newcomers. It shares the timeout
  retries. Each retry walks the windows again and the engine removes a tree
  member the walk no longer lists, so it gets another chance to see a close;
  nothing promises the window is gone by then. If the last retry still
  loses a window, the newcomers float.

The trigger inside Dia is not known. Each refusal followed a change of Dia's
main window, and a standalone AX client could not cause one. To separate the
candidates, log at the refusal: the app's `AXEnhancedUserInterface` value and
whether this batch toggled it (it read false on 2026-11-18), the window's
`AXMain` and whether the app is frontmost, the time since the last
`focusWithoutRaise` and the last observer registration for that pid, and the
time since the previous setter to the same window.

`MinSizeMemory` then logs what it did with that evidence under
`category: lifecycle`, in these shapes:

- `min-size record: wid=<id> old=none new=<w>x<h> axis=width+height
  source=<seeded|appHint|observed>` — the mirror on a window being picked
  up as a starting estimate. No `target=` or `actual=`: nothing was
  measured in this step. `source=appHint` means the number came from
  another window of the same app; `seeded` is the ordinary case
  (`AXMinimumSize` or a per-bundle-id guess); it could only read
  `observed` for a window object that outlived the memory being told to
  forget it.
- `min-size app hint: bundle=<id> old=<none|<w>x<h>> new=<w>x<h>
  from=<id>` — one of the app's windows refused something no earlier
  window of that app had, so the app's hint rose. Per-axis max, and only
  real readback evidence ever writes it.
- `min-size app hint: bundle=<id> old=<w>x<h> new=<<w>x<h>|none> from=<id>
  source=accepted` — the same hint coming down: a window of that app took a
  size below it, which is the app saying one window's floor is not the
  app's. `from=` may be a window with no `min-size` entry of its own; any
  accepted pass counts. Hints are session-only and move both ways; an empty
  bundle id never gets one.
- `min-size app hint: bundle=<id> old=<w>x<h> kept from=<id> actual=<w>x<h>
  source=accepted filePanel=true` — an open or save panel took a size below
  the hint, and the hint stayed: the panel's sizes are its own. A window
  that declares one fixed size logs `fixedSize=true` here instead.
- `min-size app hint capped: wid=<id> old=<w>x<h> new=<w>x<h>
  source=declared` (`.notice`) — the window has declared a floor of its own
  below the hint it borrowed, so the borrowed entry came down to it.
- `min-size record: wid=<id> old=<w>x<h> new=<w>x<h> actual=<w>x<h>
  source=own-measurement was=appHint` — an explicit request set the app's
  hint aside, the attempt was accepted, and the entry became this window's
  own record at the size it actually took.
- `min-size record: wid=<id> old=<none|<w>x<h> source=<seeded|observed|appHint>>
  new=<w>x<h> target=<w>x<h> actual=<w>x<h> axis=<…> phase=<…>
  source=readback` — guarded refusal evidence. The `old=` field names
  the provenance of the entry being replaced, because observed evidence
  replaces a seeded hint rather than merging with it. An app hint's axis
  the readback did not refuse is kept, and the line ends
  `kept-hint=<width|height>`. When the new value
  fails the sanity check the line ends `refused=unusable` and carries no
  `new=`.
- `min-size lower: wid=<id> old=<w>x<h> new=<<w>x<h>|none> actual=<w>x<h>
  axis=<…> source=accepted was=<seeded|observed>` — an accepted readback
  relaxing a bound. `was=` is the provenance the entry keeps.

### Why a move or a float→tile was refused

`TilingEngine.admissionOutlook` logs the whole question at `.notice` under
`category: tiling`, one line per leaf the search tried and then a verdict:

```
fit refusal: incoming=<id> ws<N> tenant=<id|none> slot=<w>x<h>
  needIncoming=<w>x<h> needTenant=<w>x<h>
  axis=<width|height|width+height|depth> source=<learned|appHint|seeded|structural>
fit outlook: incoming=<id> ws<N> verdict=<fits|revalidatable|refused> refusals=<n>
```

`source` is where the bound that said no came from. `learned` is
`observed` provenance — the app actually refused that size once. `appHint`
is a bound another window of the same app refused, carried across; an
explicit request sets it aside the way it sets a `learned` bound aside, so
it reads as `revalidatable` rather than `refused`. `seeded`
is an `AXMinimumSize` value nothing has tested, and it
covers a bound `MinSizeMemory` holds no entry for: priming refuses a value at
or above `usableMinSizeMaxPx` or one that is not finite, and the fit check
still reads it off the window's own mirror. That is the app talking, not
geometry.
`structural` is the depth ceiling, or a slot too small for the gap alone
whatever the memory says. `needIncoming` or `needTenant` reading `0x0`
means that side has no recorded bound on the axis in question.

There is one line per leaf on purpose. Which leaf can take a window depends
on the split direction, the ratios and the tenant already sitting there, so
a single "largest free slot" figure would be a fiction. `minSlotDimension`
never appears as a source: `fittingLeaf`'s second pass ignores it, so it is
a preference rather than a refusal.

`verdict=revalidatable` means only learned bounds or app hints refused, and
the request gets one attempt with them set aside. Look for what follows:

- `minima revalidation attempt: ws<N> incoming=[…] bypassing=[…]` — the
  attempt itself. `bypassing` is the incoming window plus every tenant of
  the destination tree.
- `minima revalidation parked: <id> → ws<N> from ws<M> — verified when that
  workspace is shown` — a hidden destination. Nothing was written.
- `minima revalidation revealed: spent=[…] tiled=[…]` — the marker being
  spent on the reveal. Ids in `spent` but not `tiled` were stranded, and
  the next line for them is `admission retry scheduled:`.
- `minima revalidation cancelled: <id> reason=<…>` — the marker dropped
  before its reveal.
- `float→tile revalidation: <id> ws<N>` — the toggle's one bypassed
  `forceInsertWindow`.
- `split focused tile: wid=<id> beside <focused>` (`.debug`, tiling) — a
  newcomer split the focused tile. `focused tile <focused> passed over:
  wid=<id> split <tile>` is the same pass sending it elsewhere: the pair did
  not fit beside the focused tile, or another tile had room above the slot
  floor and the focused one did not. Neither line appears when the
  pass had no focused tile in its tree (see "Smart insert" in
  `docs/tiling-algorithm.md`).
- `open on cursor monitor: '<title>' (<id>) opened on <screen> → ws<N> on
  <cursor screen>` (notice, orchestration) — an app's first window sent to the
  monitor under the pointer. `open on cursor monitor skipped: '<title>' (<id>)
  on <screen>, cursor on <cursor screen>: <reason>` (`.debug`) is a new or
  reopened window on another monitor left where it opened. The reason is one
  of `pinned`, `floating`, `quick look panel`, `app has a window on screen`,
  `workspace full`, `reconcile poll`, `display transition` or `cursor monitor
  disabled`. `open on cursor monitor refused: (<id>) ws<N> would not take it,
  back to ws<M> on <screen>` (notice) is the pointer's monitor refusing it;
  an `admission retry cancelled` line for the same id follows.
- `window returned: '<title>' (<id>) — reopened after a close` (notice,
  discovery) — a window back after a verified close. The app reused the id
  (Teams does). `slot forgotten: <id> reopened after a close` (`.debug`,
  tiling) follows when the window had a remembered slot, and the retile
  places it like a new window instead of logging `slot restored:`.
  `reopen: <id> <bundle> <match> — floating it` (or `tiling it`; notice,
  discovery) is a rule applied to that reopen, as admission would. `reopen:
  <id> a tile rule covers it but it is not resizable — stays floating,
  re-checked` is the refusal. It gets the fixed-size re-checks admission gives,
  so a window that turns resizable a moment later is tiled then
  (`auto-float re-check: … is resizable now — handing it back to tiling`).
- `drift: '<title>' (<id>) ws<A> → ws<B> (now on <screen>) [reopened onto
  hidden ws]` (notice, discovery) — that reopen came back while ws<A> was
  hidden, so it moves to ws<B>, the workspace visible where it opened. A
  floater reads `[reopened onto hidden ws, floating]`. A pinned app's goes to
  its pin instead (`window rule: … reopened, pinned to ws<N>`).
- `park repair: '<title>' (<id>) on hidden ws<N> reads visible — re-parking`
  (notice, lifecycle) — a window on a hidden workspace was back on screen and
  went to the hide corner again. Right after `window returned` for the same
  id, with no `drift:` line between, it is a reopen that was not moved off
  its hidden workspace. Through v0.24.0 that was every floater, so a
  never-tile app (Spotify) opened into the corner.
- `no fitting tile slot: wid=<id> ws<N> — staying in place` — the pass could
  not smart-insert that window into the BSP tree for that workspace. Any
  tiling pass can log it, not just a bypassed one. Nothing routes the window
  anywhere: a fit refusal never sends a window to another workspace. It stays
  on its assigned workspace, where it already is, and `AdmissionRecovery`
  decides what becomes of it: its recovery turn checks ownership and floats
  without another sizing attempt.
- `adjusted layout cannot resolve observed constraints — restoring` — an
  impossible adjusted layout. There is no adjusted write.
- `adjusted layout skipped: wid=<id> floor=<w>x<h> slot=<w>x<h> — a known
  minimum rules it out` — the adjusted layout would put `wid` in `slot`,
  below a floor an earlier pass already learned, even after one more
  adjustment. It comes just before the line above, the topology recovery or the
  layout fit re-ask.
- An incompatible returning incumbent produces `noFittingSlot(id)` and keeps
  the whole key unverified without writing. It is excluded from recovery
  fallback IDs.

The workspace-full check uses the same vocabulary on its own line:
`workspace <N> full: incoming=<id> tiled=<n> max=<m> axis=count
source=structural — rejected move`.

`WindowManager` logs one `gesture:` line per left-mouse release under
`category: mouse`: `gesture: sawDragEvent=<bool> travel=<n>
threshold=8 drag=<bool>`. macOS fires `.leftMouseDragged` on a pixel of
hand jitter, so `sawDragEvent=true drag=false` is an ordinary click that
travelled less than the threshold. A completed tiled drag adds
`tiled drag result: dragged=<id> members=[…] outcome=<…>` under
`category: tiling`.

A degraded drop adds `written=[...]`, the ids either the candidate or the
rollback issued a setter for. Those, plus the dragged id, are the entries
every drag cache drops; the members not listed keep their cached frames.

`AXFrameWriteBatch` logs its AXEnhancedUserInterface toggle at `.debug`,
under `category: tiling`, and only when it fails: `enhanced ui: pid=<pid> begin disable
err=<raw>`, plus the `begin timeout`, `begin toggle timeout`, `begin
read`, `begin read gave a non-boolean` and `end` variants. A healthy run
logs none of them.

Window ids only; no titles.

### The `layout fit:` lines

Every background pass, a move and its retest included, goes through the
write gate before any write. User actions (toggle split, the keyboard
resize, swap and its undo, float→tile, the maximize fill) keep next's
pre-shape and log no `layout fit:` line. The gate logs under `category:
tiling`:

```
layout fit: ws=<n> key=sid<screenID> source=<source> verdict=fits next=<plain|preShaped|adjustedPass>
layout fit: ws=<n> key=sid<screenID> source=<source> — next's tree leaves an evidence floor short, the ladder decides
layout fit: ws=<n> key=sid<screenID> source=<source> verdict=fits ratios=<kept|moved> took=<µs>µs
layout fit: ws=<n> key=sid<screenID> source=<source> verdict=reshaped(<flippedAxes|droppedUserPins|rebuilt>) floors=[<id>:<w>x<h>/<observed|appHint>, …]
```

The first is next's own tree, written unchanged. `next=adjustedPass`
means the pre-shape leaves a floor short but next's adjusted pass would
settle it after the refusal, so the pass writes it and that refusal and
adjusted pass follow, as in next. Only after the second does `LayoutFit`
judge the tree. `source` is `tile` for most background
passes (reveal, switch, Retile All, admission and its retry, a move,
drift, gap and rect changes), `retest` for a move's or a reveal's retest
pass, `restore`, `scratchpad`, `maximizeEnd`, `removal` or `reask`. A tree
published without a write logs `displayChange` (a tree migrated to its
workspace's new home), `collision` (the tree kept when two trees of one
workspace meet there, judged before the other's windows are placed into
it and again after), `resume` (the same migration after Pause, a kept
collision tree included) or `hiddenRestore` (a layout restore on a hidden
workspace). A visible restore logs `restore` from its pass's gate. The
parked follow-up logs `parkedFollowUp` (see the re-ask below). A
background pass or a publish point can also log
`verdict=cannotFit drop=[<id>, …] kept=[<id>, …] floors=[…]`. With no
suffix, the windows in `drop` leave the tree: newcomers are refused, and
incumbents float in place at the next turn with `cause=fitDrop` (see the
admission recovery lines below). Two suffixes say the drop did not
happen:

- `— kept as before: only a retile, a reveal, a restore, a display change or a resume drops a window`:
  a scratchpad tile, the end of a maximize or the retile after a removal.
  The pass writes the old pre-shaped layout instead, and a scratchpad
  tree is published unchanged.
- `— newcomers only: the rollback strands them`: the re-ask. The refused
  pass already wrote them, so the rollback runs and the admission
  recovery takes them.

`drop=[]` with `— the last window stays, overflowing` is a lone window
that fits nowhere alone. The last window of a tree is never dropped, so it
stays tiled and its key stays unverified.

The `fits` lines and the ladder line are `.debug`, so they show only in
the file log or a live stream. The others are `.notice`. `ratios=moved`
means the judge kept the shape but slid a split so a floor fits. `took` is
how long the judge ran. When next's tree is short but every window
already stands on its plain layout, the gate accepts in place and the
judge logs nothing.

The sole-window transfer keeps its own lines and does not go through the
judge. A maximized member is judged at its tile slot, not the full frame.

An accepted retest can log one more line:

```
learned floor was stale: wid=<id> floor=<w>x<h>/<observed|appHint> took=<w>x<h> — lowered to what it took
```

The window took a size more than 10 pt under a floor the retest had set
aside (`lowerMinSizeAcceptedDeltaPx`), so the floor comes down to it. The `MinSizeMemory` lowering line
follows it.

After every verified-layout attempt, except one a newer pass superseded or one that wrote nothing (its originals could
not be read), one check looks for a tree member no layout of the attempt
placed. It logs at `.notice`:

```
layout unplaced: ws=<n> key=sid<screenID> source=<source> gen=<generation> ids=[<id>, …] — in the tree, but no layout of this attempt placed them
```

Held, full-screen and maximized members and the windows the pass dropped
for fit are not counted. The check is detection only: it changes nothing.
Such a window stands wherever it was, often still parked in the hide
corner, while the tree claims it. It should never appear. When it does,
the lines just before it from the same `source` show how the attempt ended.

A `.fault` line `layout write of a fit drop refused: ids=[…] — dropped for
fit this pass, yet a layout still held them` means a layout reached a write
still holding a window the pass dropped for fit. The write skips that
window. Debug builds stop on an assertion there. It should never appear.

### Declared size limits from WindowServer

AppKit tells WindowServer each window's min, max and preferred frame size.
`DeclaredSizeLimits.read` (`PrivateAPI/SkyLightFunctions.swift`) reads it
with `SLSWindowQueryWindows`, `SLSWindowQueryResultCopyWindows`,
`SLSWindowIteratorAdvance` and `SLSWindowIteratorGetConstraints`, all looked
up with `dlsym` at first use. It is logged, to measure how far the
declared floor can be trusted. Its one use is to cap a hint a window borrows
from another window of its app (`MinSizeMemory.declaredMinimum`, see
`docs/tiling-algorithm.md`); it never raises a bound or refuses a slot on
its own. Six `[notice] [tiling]` lines:

```
declared limits: wid=<id> bundle=<id> min=<w>x<h> max=<w>x<h> pref=<w>x<h>
declared limits arrived: wid=<id> bundle=<id> after=<ms>ms min=<w>x<h> max=<w>x<h> pref=<w>x<h>
declared limits never arrived: wid=<id> bundle=<id> after=6400ms last=<min=… max=… pref=…|none>
declared limits at first pass: wid=<id> bundle=<id> age=<ms|unknown>ms min=<w>x<h> max=<w>x<h> pref=<w>x<h>
declared vs enforced: wid=<id> bundle=<id> declared=<w>x<h> enforced=<w>x<h> verdict=<…>
declared floor not enforced: wid=<id> bundle=<id> declared=<w>x<h> actual=<w>x<h>
```

The first comes once, when a new window is assigned a workspace. It reads
`none` when the read failed. A brand-new window often reads empty here:
`none`, or a min of 1x1 or less on both axes. Then
`TilingEngine.watchDeclaredLimits` reads it again on the main queue about
50, 100, 200, 400, 800, 1600, 3200 and 6400 ms after assignment. The
first non-empty read logs `declared limits arrived` once, with the nominal
delay. If every read is empty it logs `declared limits never arrived` once,
with the last read. A window that cannot resize reads all zeros, so it
always ends there. A window forgotten first logs neither. `declared limits
at first pass` comes once per window, the first time any pass tries to fit
it into a tree (`smartInsertFitting`), before any frame is written. `age`
is the time since assignment, or `unknown` for a window tiled without
one.

`declared vs enforced` comes each time a refusal records an observed
minimum. `verdict` compares the declared minimum with the
refused size on the refused axes: `match` within 1 pt, `declaredLow`,
`declaredHigh`, `undeclared` (a declared min of 1 or less) or `unreadable`.
`declaredHigh` wins when two axes disagree. `declared floor not enforced`
comes when an accepted layout leaves a window more than 1 pt below its declared minimum,
once per window and declared value. That is the direction that would make
the declared value refuse slots the app takes: Fantastical declared 838 pt
wide and took 541.

Next to `declared vs enforced`, one more `[notice] [tiling]` line flags a
floor that may be false:

```
floor from an unchanged size: wid=<id> bundle=<id> phase=<phase> positionFirst=<bool> axis=<width|height|width+height> target=<w>x<h> read=<w>x<h> before=<w>x<h> floor=<w>x<h> server=<w>x<h|none> — the readback is the size it had before the write
```

It comes when a refusal records an observed minimum and, on a refused axis,
the readback is within 1 pt of the window's size before the write. That
floor may be the old size and not the app's. The app may have refused the
size, never taken it, or put the old size back. `floor` is the minimum
stored after the record. It can be larger than `read` on an axis, since
the stored floor keeps the larger of the old floor and the readback.

The line is evidence to weigh, not proof of a false floor. It also comes on
a true floor: a size-first window already at its real minimum, given a
smaller slot, reads back its old size because it cannot go smaller. Such a
window logs `positionFirst=false`. With `positionFirst=true` the floor is
provisional: it counts, and an accepted size below it drops it (see "What may
teach a minimum" in `docs/tiling-algorithm.md`). With `positionFirst=false` it
is recorded as any other.

`before` is the frame the candidate pass started from, so the line only
comes from a candidate pass. The adjusted pass and the layout fit re-ask have
no such frame. Neither does the timeout retry: it logs `phase=candidate`
but is not handed the frames it started from, so the line stays silent
there.

`server` is the window list's size (`WindowStacking.bounds`). It is read
after the pass has finished polling, not with the readback. If it shows
the target while `read` shows the old size, either the AX read was stale or
the app applied the size late. If it shows the old size, the window still
had it at that moment. Pair it with `HyprMacFrameWriteTrace` to tell these
apart.

To tell a size the app never took from one it took and undid, turn on
`HyprMacFrameWriteTrace` (see "Frame write tracing"). Its `frame write
trace:` line for the same window shows the frame after each setter.
`size→` already at the old size means the app never took it. `size→` and
`size2→` on target with the old size in `read` means it took the size and
undid it. The trace only covers the window the failure names.

Sizes include the title bar. No limit reads as 0x0 or 1x1 for min and
100000 or `inf` for max. A window that cannot resize reads all zeros.

## On-demand state dump

`WorkspaceStatusPresenter.dumpState(reason:)` logs a `.notice` block under
`category: lifecycle` describing workspace, cache and tree state. It
runs once at startup right after the initial tile (`reason: startup`)
and on every `SIGUSR1`:

```bash
kill -USR1 $(pgrep -x 'HyprMac Debug')
```

Then read the file log. The block looks like:

```
state dump (SIGUSR1)
screen=Built-in Retina Display visible=ws1
screen=S34C65xT visible=ws2
ws1 home=Built-in Retina Display visible=true assigned=[104, 118] hidden=[] reserved=[] floating=[118] tree(Built-in Retina Display)=[104]
ws2 home=S34C65xT visible=true assigned=[221] hidden=[] reserved=[] floating=[] tree(S34C65xT)=[221]
scratchpad=[319]
scratchpad101=[402] visible=false hidden=[] floating=[]
minima=[104:400x260(seeded), 118:938x0(appHint), 221:1496x841(observed)]
recovery pending=[] unverified=[221]
known=4 hidden=0 reserved=0 floating=1
```

Screens first, then each workspace 1–10 that has at least one window
(empty workspaces are omitted), then the main scratchpad, then a
`scratchpad<ID>` line for each custom scratchpad (one with no windows
still gets a line; `visible` is whether its layer is up), then learned
minima, then recovery state, then cache totals. `tree(...)` is the leaf
membership of that workspace's BSP tree on its home screen — compare it
against `assigned` minus `floating` minus `hidden` to spot a window that
holds a workspace slot but is missing from the tree. Window ids only;
titles never enter the dump.

`minima` is everything `MinSizeMemory` believes, with the evidence
behind each entry in brackets: `observed` is a bound the app refused to
shrink below, `seeded` a hint from `AXMinimumSize` or a per-bundle-id
guess that nothing has tested, and `appHint` a bound another window of the
same app refused, carried over so this one does not have to prove it again.
A window refused by a fit check should have an entry here explaining why,
and the source says how much that entry is worth. Zero on an axis means
nothing has refused anything there.

`unverified` lists every window under a `(workspace, screen)` whose last
layout attempt did not end accepted — a partial write, an unreadable or
unsettled readback, a cleanup error, a window that stopped short of its
slot, or a tiled drag that did not commit. Those windows advertise no
intended rect, so directional focus and swap judge them by their live
frames instead. The mark clears when a layout for that key is accepted, or
when the key itself goes away. A window listed here is one the tree cannot
speak for; compare it against `tree(...)` to see whether the tree even
holds it.

`recovery pending` reports newcomers a failed admission left outside the
tree and that admission recovery has not finished with. A window is listed
while its one retry is armed, and while it is waiting for evidence — it was
unreadable, its workspace was hidden, the screens were being reconfigured,
or the session was locked or asleep when its turn came. It leaves the
list when the retry tiles it, when a later layout tiles it, when the
fallback floats it in place, when the user acts on it, or when it goes
away. An id that stays here across several dumps is a window nothing can
read; check whether its app is alive.

The recovery's own lines, all `[notice] [tiling]`:

```
admission retry scheduled: ids=[26016] ws2 in 250ms cause=geometryMismatch(21611)
admission refusal judged: ids=[26017] ws2 — floating in place at the next turn cause=geometryMismatch(21611)
admission retry attempt: ws2 bypassMinimaBefore=[26016:418]
admission retry refused pre-write: ids=[26016] ws2 — the known minima do not fit the usable frame
admission retry cancelled: ids=[26016] reason=later press
admission recovery pending: 26016 not judgeable yet — waiting for evidence
admission recovery held: ids=[26018] ws2 — in no tree, not floated
admission recovery resolved: 26016 (retry tiled it)
admission recovery policy routeToFittingWorkspace is not wired — floating 26016 in place instead
admission recovery fallback: policy=floatInPlace floated 26016 in place on ws2 first=geometryMismatch(21611) retry=geometryMismatch(21611)
admission fit drop: ids=[26019] ws2 — no layout holds them with the rest, floating in place at the next turn cause=fitDrop
admission recovery: 26019 stands off screen at (2399.0, 1599.0, 1400.0, 900.0) — centered on its screen before it floats
admission recovery fallback: policy=floatInPlace floated 26019 in place on ws2 cause=fitDrop
```

The `stands off screen` line comes before the float of a window that no
display shows, such as one still parked in the hide corner. A window the
fit check left out (a fit drop, or a newcomer it turned away) gets it too
when it stands on another display than its workspace's. A `floating frame write: wid=… reason=recovery float, off screen` line from
`[floating]` follows with the frame it got.

`cause=fitDrop` is an incumbent dropped because no layout could hold it
with the rest: a retile, a reveal, a restore, a display change, a
resume, or a parked follow-up whose tiles overlapped. The `layout fit: … verdict=cannotFit` line
just before it names the floors that ruled it out. It gets no retry and no
rule prompt, and it never shakes. It floats where it stands, and the key
gets one ordinary retile. On a hidden workspace it waits for the reveal
(`admission recovery pending:`). Until it floats, a retile logs
`retile: ws<n> leaves out … — dropped for fit, floating at the next turn`
at `.debug` and writes it nothing.

One stranded window gets one of the first two lines, never both.
`admission retry scheduled:` names the windows with a bounded retry armed
about 250 ms out. `admission refusal judged:` names the windows that get no
retry at all: the pass already judged them with the bounds it was told to
ignore, so a second attempt would decide the same way. Their next turn floats
them where they stand. A newcomer the fit check turned away (not smart
insert) from a pass that was otherwise accepted, such as a move settled at
the reveal, logs `cause=noFittingSlot(<id>)` here and
`first=noFittingSlot(<id>)` on its float. One smart insert refused logs no
cause, as in next.

A window that closes or moves away leaves a gap its neighbours grow into. When
that pass fails on an AX error (a setter, read or cleanup error, or a
timeout), the rollback puts the neighbours back around the gap. The key then
gets up to three more ordinary passes, 0.25, 0.5 and 1 s apart. They wait out
a drag or a move's transition and stop if the workspace is hidden. All lines
are `[notice] [tiling]`:

```
vacated layout retry scheduled: ws2 in 250ms cause=writeFailed(33023, -25204)
vacated layout retry 1: ws2 filled the gap
vacated layout retry 1 failed: ws2 cause=writeFailed(33023, -25204) — again in 500ms
vacated layout retry gave up: ws2 after 3 passes cause=writeFailed(33023, -25204)
vacated layout retry settled: ws2 — another pass filled it
vacated layout retry dropped: ws2 — workspace hidden
```

A pass can also end with `vacated layout retry <n>: ws<N> ended: <failure>`
when it fails with something other than an AX error, or strands a newcomer.
A retry is dropped, instead of run, when the workspace is hidden, the screen
changed, a display transition is pending, the session is interrupted or the
layout stayed suspended.
`vacated layout retry cancelled: ws[…] reason=<…>` appears when a stop, a
display change or a later key press clears the retries.

Same-screen drift has two lines of its own, both `[notice] [tiling]`:

```
tiled drift: 32913 ws1 actual=(0,0,1512,900) intended=(8,41,744,841) — re-applying the layout once
tiled drift: 32913 ws1 took its frame back after the re-apply — leaving ws1 unverified rather than fighting the app
unverified mark set for ws1: 32913 drifted again after its one re-apply
```

The first needs two consecutive polls reading the same drifted frame, and
there is exactly one per workspace per poll. The second needs two of its own
after the re-apply, so a layout still landing does not read as the app
fighting back. It is the bound: the app won, and the key stops advertising
intended rects until a layout for it is accepted. Neither fires while a mouse button is down, while a tiled drag
is settling, during a display change or a workspace transition, or on a poll
that retiled anyway.

A tiled window in native full screen is never written (issue #104). Two
`[notice] [tiling]` lines say so:

```
tiled drift: 36088 ws3 is in native full screen — left alone, its tile kept
layout: [36088] in native full screen — leaves kept, no frame written
```

The first is once per stay in full screen. The second is every pass on its
workspace while it lasts. Before the fix, the first was
`tiled drift: … — re-applying the layout once` with the display's frame as
`actual`, then a `frame write` to that window, and the app left full screen.

`admission recovery held:` is the other end of the fallback. After the
fallback floats a workspace's newcomers, one ordinary retile runs for that
key. A window this line names is visible, not floating, and in no tree even
after that retile. It is held: no timer, no float, an explicit record so the
state dump's `recovery pending=` shows it. It clears when a later layout for
that key publishes it, when the window is removed, or when it is forgotten.

`admission retry refused pre-write:` is a retry that wrote nothing. Every
bound it was honouring came from a guarded readback of the admission it was
retrying, and with all of them in hand the arrangement does not fit the
usable frame. It goes straight to the fallback instead of repeating the
resize the user just watched. There is no `frame write:` line between this
and the fallback.

`cause` and `first`/`retry` are the layout failures, which name whichever
window refused — usually an incumbent, not the newcomer being recovered.
`bypassMinimaBefore` maps each newcomer in the attempt to the generation
*below* which it ignores observed minima — normally its own admission's
generation, so anything that admission learned still counts and only older,
possibly stale evidence is set aside. One reach per window, because two
newcomers retried together were admitted at different times.
`policy=` on the fallback line names the end-state policy that applied;
`floatInPlace` is the only one wired. Cancellation
reasons are `stop`, `later press`, `display change`, `moved workspace`,
`screen changed` and `user floated it`; showing another workspace is not one
of them. A separate `unverified mark kept for wsN: a rollback did not
verify` line says the fallback floated a window but the key still cannot
speak for its incumbents.

## `--probe-frame` (debug builds)

One AX frame write against one window, in isolation, with the window
manager and the key remap not started. Use it when a window reads back
a size nobody asked for and you want to know whether the app or the
layout is responsible.

```
--probe-frame <windowID> <x> <y> <w> <h> [--order size-position-size|position-size|size-only] [--out <path>] [--wrapper] [--restore]
```

It reads the AX minimum size if the app exposes one, reads position and
size, performs the writes in the requested order with a 1.0 s messaging
timeout, reads back twice — at 0.3 s and at 1.0 s after the last write,
each line stamped with its own `t=`— and records every screen's `frame`
and `visibleFrame` in both NS and CG coordinates. The report goes to
`--out` (default `/tmp/hyprmac-probe-frame.txt`). Exit status is 0 on a
clean run and 1 when any AX call failed — the raw error code is in the
file either way. The default order, `size-position-size`, is the one
`FrameSizingAttempt` uses.

Two opt-in flags, both off by default so an old invocation behaves
exactly as before:

- `--wrapper` brackets the writes in the same `AXEnhancedUserInterface`
  toggle production uses (`AXFrameWriteBatch`), so a probe and a real
  layout differ only in timing. The report gains `wrapper begin=…` and
  `wrapper end=…` lines, and a failed begin or end fails the probe.
  Without it the probe writes raw, as it always has.
- `--restore` writes the frame read before the probe back at the end,
  in the resize-move-resize order, then reads it back. Its lines are
  prefixed `restore` and it carries its own `restore result=ok|error`.
  A failed restoration fails the whole probe on its own, so a good
  measurement with a window left in the wrong place is never reported
  as a clean run. With no readable baseline the probe refuses to
  restore rather than guessing.

`ax minimum=` reports `AXMinimumSize`/`AXMinSize` when the app exposes a
usable one and `unreadable` otherwise. Most apps do not expose one —
that is why `MinSizeMemory` learns the floor from readback — so
`unreadable` is normal and does not fail the probe.

Launch it through Launch Services, not by exec'ing the binary: the
Accessibility grant belongs to the bundle, and a direct exec from SSH
comes back untrusted (see
[laptop-debug-deployment.md](laptop-debug-deployment.md)).

```bash
/usr/bin/open -n -W --stdout /tmp/probe.out --stderr /tmp/probe.err \
  '/Applications/HyprMac Debug.app' \
  --args --probe-frame <wid> <x> <y> <w> <h>
cat /tmp/hyprmac-probe-frame.txt
```

Window ids come from the state dump above, or from
`frame write:` lines in the file log.

## Verbose logging in Release

Trace-tier logs (`.debug`, `.info`) are gated off by default in
Release builds. To enable for a support session, turn on Settings →
Advanced → "Detailed logging", or from a shell:

```
defaults write com.zachgray.HyprMac HyprMacVerboseLogging -bool YES
```

After the shell command, relaunch HyprMac. The `LogConfig.verboseInRelease` getter reads the
`UserDefault` on every `hyprLog` call so the toggle takes effect on
the next emission — no further configuration needed.

To turn it back off:

```
defaults write com.zachgray.HyprMac HyprMacVerboseLogging -bool NO
```

(or `defaults delete com.zachgray.HyprMac HyprMacVerboseLogging` to
remove the key entirely.)

## DEBUG-only knobs

Two compile-time knobs in `LogConfig`. `traceMinimum` applies only in DEBUG builds; `enabledCategories` also filters Release verbose logging:

- `LogConfig.traceMinimum` — raises the trace-tier ceiling.
  Setting it to `.info` suppresses every `.debug` log;
  `.notice` would suppress every trace-tier log.
- `LogConfig.enabledCategories` — narrows trace output to a subset
  of categories. Diagnostic-tier logs always emit regardless.

Both default to "everything emits". Adjust them in `Log.swift` (or
ad hoc in `AppDelegate.applicationDidFinishLaunching`) when chasing
a noisy bug.

## Common debugging recipes

### "Why did focus end up there?"

```
subsystem:com.zachgray.HyprMac category:focus
```

Every `FocusStateController.recordFocus` call logs the `from → to`
transition at `.debug`, so read it in the file log or a live stream. It
carries a short reason tag (`ensureFocus-tiled`,
`syncTracker-floating`, `cycleFocus`, etc.). Walk the log
backwards from the unexpected focus state to find the trigger.
`new-window` is a tiled newcomer that macOS gave the keyboard taking the
record after its discovery pass, so the next new window splits it.
`syncTracker-recovery` is the click hit-test landing on a newcomer in
admission recovery: it is drawn over the tiles like a floater but it is
not floating, so it gets its own tag rather than borrowing
`syncTracker-floating`.
`new-pop-up` is the same for a floating pop-up. A switch made for a
user activation logs what the app reported right before its focus, at
`.notice`: `switch: ws<n> for the activation of pid=<pid>: its key
window <id> (listed, alpha 1.0, ws <n>, read in <ms>ms) — pick <id>:
<decision>`. `pickAlreadyKey` writes no focus, `keep(<id>)` leaves
another window the app made key alone, and `focusPick` focuses as
before (#126). A key window with `not listed on screen, ws none` is one
the app just opened: it is kept, since the window list shows it about
20 ms after the app makes it key. A kept window logs `switchWorkspace-after-show-kept-key`
when it is admitted already; otherwise the switch records the pick, and
the admission's `new-pop-up` moves the record.
The same switch then logs where it put the cursor: `switch: ws<n>
cursor for the activation of pid=<pid>: follow(<id>) at (x,y), a window
it makes key next takes it`. The cursor goes onto the window focus lands
on: a kept window when it is admitted, else the pick (`follow` for the
window the caller asked for, `center` for another one, `screenOnly` with
the keep-cursor setting, which warps onto no window). A window of that
app that turns key later (`new-pop-up`, `new-window`, or the kept window
admitted after the switch) logs what happened to the cursor: `new-pop-up
<id> of pid=<pid>: cursor (x,y) → (x,y), off <id> where the switch put
it`, or `cursor stays at (x,y): <why>`. `cursor moved since the switch`
means the user moved it first, and it stays. `cursor already on it`
means it needs no move. A kept window with `ws none` in the switch line
is not admitted yet, even when the switch's walk read it, so the switch
warps onto the pick and the window takes the cursor once it is tiled. The first such window of
the app spends the switch's claim. Any later switch, or another app
coming forward (`switch cursor claim for pid=<pid> dropped`), drops it.
Left on the pick, the cursor sat over the window behind the pop-up, and
the next small move focused that window by hover (`ffm-topmost`) and
raised it over the pop-up.
`user-activation` and `ensureFocus-frontApp` are the user bringing a
window forward (Cmd-Tab, a Dock click). That focus holds on any screen
until another window is recorded. A bare Hypr press then logs
`router focus: wid=<that window> reason=ensureFocus` and no transition,
never `ensureFocus-tiled` for the tile under the cursor on the other
monitor.

### Hover focus feels slow

Each hover focus logs its main-thread cost at `.debug`:

```
ffm <id>: focus 12ms, chrome 9ms
```

`focus` runs from the hover to the synthetic click going out: the floater
raise, the focus writes, and the click. `chrome` is the border, outlines and
dim that follow. Neither waits on an AX frame read when the window list has
the window (`HyprWindow.onScreenFrame`). The full-screen check still asks the
front app over AX, with a 0.25 s timeout per read.

### Focus bounces between two tiles on every click

Look for `focus A → B (refocus-under-cursor)` about 200 ms after a mouse-up,
followed by `focus B → A (ffm-topmost)` on the next mouse move. Hover reads the
window list. The refocus after a click used to read only `tiledPositions`, so a
stale cache made the two name different windows for one pointer position.

The cache went stale because a layout pass writes and reads back through the
trees' own `HyprWindow` objects, while `updatePositionCache(windows:)` was handed
the walk taken before the pass. On 2026-11-20 a second HyprMac copy had swapped
two tiles, the drift re-apply put them back, and the cache kept the swapped
frames until the app quit.

Two things prevent it now:

- `updatePositionCache` takes, per window, the `cachedFrame` that was set last:
  the walk's or the tree object's (`HyprWindow.adoptNewerCachedFrame`).
- `refocusUnderCursor` asks the window list first, like hover. The cached rects
  decide only when the list has no tile there.

If the cache is stale again, the refocus still follows the window list and one
notice line names it:

```
refocus under cursor: window list has tile <id> at (x,y), cached rect <rect> does not hold the point, cache names [<ids>] — stale layout cache, following the window list
```

It logs once per disagreement. Find what moved the window without a cache
refresh: the last `frame attempt`, `tiled drift` or drag line before it.

To reproduce the old loop, swap two tiles from outside HyprMac (System Events
`set position` and `set size` on both), wait for `tiled drift: … re-applying the
layout once`, then click inside one of them and move the mouse.

### A window stopped taking hover focus, and drags get the red shake

An app can re-create a window's AX element and keep the window id. Ordering
the window out and straight back in does it, and so does an app that hides its
window on close and shows it again within the off-screen hold. The old element
answers -25202 (`kAXErrorInvalidUIElement`) from then on.

The log shows the re-creation as one burst:

```
ax event: windowDestroyed pid=<pid>
ax event: windowCreated pid=<pid>
AX window unbound: bundle=<id> pid=<pid> wid=<id> reason=idOffScreen frame=(…)
holding 1 window(s) off the screen in place: [<id>] — …
off-screen hold ended: [<id>]
```

The window was never gone for discovery, so nothing re-inserted it. The trees
and `cachedWindows` are the two places that keep a `HyprWindow` across walks, and
before the fix they kept the one on the dead element:

- `focusWithoutRaise(<id>) ax main=-25202 focused=-25202` and
  `focusViaSyntheticClick(<id>) no frame` on every hover of that window.
- `tiled drag capture failed: reason=windowUnavailable(<id>)` and the red shake on
  a drag of any tile on its workspace, since the capture reads each tile
  through the tree.
- `frame attempt` verdicts of `windowUnavailable(<id>)` on the next layout.

Now the poll that sees the new element swaps the object in both places
(`WindowManager.adoptRecreatedElements`), and a tile pass does the same for the
walk it is handed. Usually the destroy poll of the old element adopts it
first. A create look that finds the held element dead walks for that reason
alone (`ax windowCreated pid=<pid>: AX element re-created for
<id>`), even with nothing new on screen. One notice line per window:

```
AX element re-created: wid=<id> bundle=<id> — window object replaced (tree=true cache=true)
```

If the symptoms show without that line, the walk never returned the new
element: look for `AX window unbound` lines that keep repeating for the id.

### Same-app tiled/floating focus flicker

`raiseBehind` skips floaters of the focused tile's own app. Safari can reorder
sibling windows when focus returns to a tile, so raising a same-app floater
fights the selected tile. Cross-app raising and explicit Hypr+Shift+T remain
available. Hover can select a visible topmost floater by its window ID. A
delayed restore must still refer to the current, visible, known tiled focus
target, and does not run during menu tracking or scratchpad display.

Actual reconciliation writes log `raise behind: wids=[…] under=[…] focus=<id>
front=<pid>`, `raise behind failed: wid=<id> rc=<AXError>`, and
`raise behind restore: wid=<id> (front moved <pid> → <pid>)` at notice level. Same-app passes that write
nothing stay silent. Correlate these with `ffm-topmost-floating`, ordinary
`ffm-topmost`, `cycleFocus`, and `ax event: focusedWindowChanged pid=<pid>`.

Live acceptance requires two overlapping Safari windows, one tiled and one
floating after admission refusal. Hover each exposed window in turn, move
to another app, then press Hypr+Shift+T. Check exact AX window identity and stable
z-order as well as the visible result; unit tests cannot establish macOS AX
behavior. Keep existing logs before restarting the app.

### Floaters and open menus (issue #10)

The rule, decided November 2: the focused window sits above a floater wherever they
overlap, and a floater is on top of every other tile. It applies to hover and click
alike. True always-on-top isn't available: a window level needs SIP off, and raising
the floater after each click blinked on every click and took the keyboard for a moment.
With "Keep floating windows in front" on, the raises described below are off and
stand-ins keep covered floaters visible instead (see the next section).

Tried on 2026-11-22 and not shipped: keeping floaters that float on their own (fixed
size, a float rule, Never tile) above tiles. Skipping the lift on hover and Hypr+Arrow
lost to app activation, which brought the tile above the floater anyway. Re-raising a
same-app floater after a click kept it on top, but the keys stayed on the floater.

Two facts drive the guards. Chrome's bookmark folders are not NSMenus. They are windows
at `kCGPopUpMenuWindowLevel` (101), so the HIToolbox menu-tracking guard does not see
them. And `focusWithoutRaise` is not raise-free: it writes kAXMain, may call
`NSRunningApplication.activate`, and posts key-window events, which bring the app's
windows forward and can dismiss menus. The hover path adds a synthetic title-bar click.

How it works:

- `WindowStacking` reads the window list. An open popup is a window of the frontmost
  app at layer 101 or above (below the screen saver). Hover focus,
  `refocusUnderCursor`, both raises, the focus invariant and the focus repair on a bare
  Hypr press all stand down while one is open. A popup-level window open longer than
  30 s is treated as part of its app and stops counting. A raised window of the
  frontmost app under the pointer (a menu, a floating panel) is never hit-tested
  through, unless it is click-through: when the window server would give a click there
  to a window further down the list, the raised one is skipped. Dia can leave a
  display-sized window at layer 26 that takes no mouse, and it froze hover and left the
  focus tracker stale on clicks while Dia was in front. Other apps' high windows are
  still skipped, so a click-through overlay does not freeze focus.
- `TiledFocusRouter` handles hover, Hypr+Arrow, Hypr keydown, the focus invariant and
  the focus repair. It calls `raiseFloatersBeforeFocus`, then the usual focus, which
  lifts the target. Order matters. A floater under the old tile goes up first, so it
  moves straight from over that tile to under the new one and never shows over the
  window taking focus.
  The usual focus lifts only some apps (Dia, not Terminal), so `liftOverFloaters` then
  raises the target if a floater is still over it, and checks once more 60 ms later.
- `raiseBehind` is the backstop, on an app activation, after a click's mouse-up, and on
  each poll. It ignores the focused tile, so a floater only it covers is left alone. If
  a click lifted the new tile before anything could run (no hover first), it raises the
  floater and lifts the tile again in the same turn, which shows as a blink of about
  70 ms over that tile.
- Chrome's extension popups are the exception to the layer 101 rule. They are layer 0
  windows of a kind HyprMac doesn't manage, and they close when another app comes to the
  front. The raise after the click ran about 100 ms before the popup was on screen, so
  no window list check could see it (issue #132). `raiseBehind` now asks AX what the last
  click landed on when it is about to front another app. If that is a pop-up or menu
  button of the front app, the raise waits 2 s for the popup, then for as long as an
  unmanaged layer 0 window of that app sits in front of the focused tile, up to 30 s
  after the click. It looks again every 0.5 s, so the floater comes back up right after
  the popup closes. Without such a click nothing is held: a sheet or a helper window
  alone never counts. A popup opened from the keyboard, or from a control that isn't a
  pop-up button to AX, is not covered.
- AXRaise on another app's window does nothing on macOS 27 (`raise behind ineffective`),
  so both raises front the floater's app first (`frontApp`, SkyLight with no activate).
  Keys go to the front app, so a raise waits 250 ms after the last key and for the last
  raise's 400 ms hand-off, and never runs during a mouse press. Keys typed in the short
  time the floater's app is in front land there.
- A fronted raise gets up to 230 ms to land. A miss rests 1 s, then 2 and 4, retrying
  after each until three in a row, then waits for the next click. A plain raise, with
  another app in front, cools the pair for 30 s or after 4 raises in 5 s, and a fronted
  raise clears that.
- The dim cuts a floater's hole only where the floater is in front. For each floater,
  `WindowStacking.occluders` lists the tiles stacked above it, and `DimmingOverlay`
  takes them back out of the hole. The cutouts are redrawn when the stack can change.
  `scheduleRestackRefresh` coalesces each burst into one refresh, and it runs only while
  a floater is visible.

Log lines, all at notice level:

| Line | Category | Meaning |
|---|---|---|
| `ffm paused: popup wid=<id> pid=<pid> layer=<n> bounds=<rect>` | mouse | hover focus stopped for an open menu |
| `ffm resumed: popup <id> gone` | mouse | hover focus back |
| `ffm blocked <n>s: <reason>` | mouse | hover refused for one reason for 5 s. The reason is a held button, a menu, the Dock, a HyprMac panel (the menu bar panel or an overlay, which the hit test sees through), the quiet window after an action, a raised window of the front app, an unmanaged window on top, or an app's pop-up on top (`pop-up <id> on top`) |
| `ffm unblocked after <n>s: <reason>` | mouse | that reason ended |
| `screenshot picker open\|closed: <reason>` | lifecycle | the dim comes down while macOS's picker is up. The picker stops at the dim panel over an inactive window, whatever its `ignoresMouseEvents` and `sharingType` say |
| `press state stuck with no button held — clearing` | mouse | a mouse-up never arrived. Hover and window polling would have stood down until the next real click |
| `ignoring popup <id> pid=<pid> layer=<n>: open 30s, treated as part of the app` | mouse | a menu-level window that never closes no longer counts for any guard |
| `refocus under cursor skipped: popup …` | mouse | post-click refocus held off |
| `AX element re-created: wid=<id> bundle=<id> — window object replaced (tree=… cache=…)` | discovery | the app re-created the window's AX element under the same id; the tree and the window cache now hold the live one |
| `refocus under cursor: window list has tile <id> at (x,y) … stale layout cache, following the window list` | mouse | `tiledPositions` has that tile somewhere else. See "Focus bounces between two tiles on every click" |
| `raise before focus: wids=[…] under=[…] focus=<id>` | floating | floaters raised from under the old tile before the new one lifts |
| `raise behind: wids=[…] under=[…] focus=<id> front=<pid>` | floating | floaters raised by the backstop, and the tiles that covered them |
| `raise behind deferred: popup wid=<id> pid=<pid> layer=<n>` | floating | raise held until the menu closes |
| `raise behind held: pop-up button clicked pid=<pid>` | floating | the click may be opening a popup; the raise waits for it to open and close |
| `raise before focus failed: wid=<id> rc=<AXError>` | floating | the pre-focus raise of a floater failed |
| `raise behind cooldown: pair=<…> reason=<…> for <n>s` | floating | a plain raise for that pair is paused |
| `raise behind ineffective: wid=<id> still under <id> — cooldown <n>s` | floating | the raise didn't land |
| `raise behind kept focus: wid=<id> front=<pid>` | floating | no backstop restore needed |
| `raise behind restore: wid=<id> (front moved <pid> → <pid>)` | floating | the floater's app still had the front, so it went back |
| `raise behind restore skipped: popup wid=<id> layer=<n>` | floating | a menu opened meanwhile, so focus stayed where it was |
| `focus invariant skipped: popup …` | focus | the invariant held off |
| `ensureFocus skipped: popup …` | focus | a bare Hypr press left the menu open |

Floating-level floaters. AppKit puts a floating panel (a Quick Look preview, an
inspector) at the floating level, CG layer 3, while its app is active, and drops it to
layer 0 when the app deactivates. A window HyprMac manages as a floater counts on layer
0 or layer 3 in raise-behind and the dim cutouts. A layer-3 floater is above every tile,
so its cutout is whole. Unmanaged layer-3 windows are still ignored, and a raised window
of the front app that we do not manage still blocks hover. Hovering a managed floater at
layer 3 is a hit on that floater, and so is a click on it.

### Keep floating windows in front (the floater stand-in)

A clicked tile always rises over a floater, and HyprMac can't keep another app's window
on top (see the section above). Settings → Tiling → "Keep floating windows in front"
(`keepFloatingWindowsInFront`, off by default, on from onboarding) hides that with a stand-in. While a tile
covers a floater, `FloaterStandIn` puts a HyprMac panel on the floater's frame at the
`.floating` level, above the tiles and the dim, just below the floater's outline. The
floater looks like it stayed on top. `FloaterStandInPlan` decides which floaters get one:
managed floaters on a visible workspace, not scratchpad members, not an app's pop-up
(#114), with a tile stacked above them where they overlap. With the switch off there are no
panels, no streams and no mouse-down tap.

**The panel goes up before the tile rises, never after.** Every way a tile can rise has a
hook that runs first:

- HyprMac's own focus (hover, refocus under the cursor, Hypr+Arrow, the focus invariant)
  goes through `TiledFocusRouter`, whose `raiseFloatersBeforeFocus` hook now puts up the
  stand-ins of the floaters the tile overlaps first (`trigger=pre-raise`). On macOS 27 the
  tile rises from `focusViaSyntheticClick`, 20 to 110 ms after the focus starts; the panel
  is up before either goes out.
- A real click: the NSEvent global monitor hears a mouse-down only after the clicked app
  has it. `StandInPressTap` is an active event tap on its own thread that hears it first. It
  hit-tests the press against a snapshot of tiles and ready panels, sets the panel's alpha
  in the window server (`SLSSetWindowAlpha`), then hands the event on. The main thread
  shows the panel properly right after (`trigger=mouseDown on tile N`). The monitor path
  stays as a fallback (`trigger=press monitor`).
- A workspace switch puts the floaters back before its retile brings the tiles back, so
  their kept pictures go up right then (`trigger=workspace reveal`), and the switch's own
  focus pick gets `trigger=switch focus`.

A guess only goes up when the panel already has a real picture. It stays up while the
button is down and for at least 250 ms, then the next refresh decides.

**The panel comes down only once the real floater is on top.** Every hide that isn't
forced (switch, full screen, closed) reads the window list each frame and needs two reads
in a row with the floater above every tile it overlaps (`trigger=confirmed-on-top after
…`). A cover seen in between keeps it up, so show, hide, show within a few frames can't
happen. Hover onto the panel and a focus of the floater go through the same confirm.

**Overlapping floaters follow the real order.** `FloaterStandInPlan.chromeCuts` decides what
each floater's outline and picture leave out: the tiles above it (unless it stands in) and
every floater above it, cut by its rounded frame, so no corner of a back outline shows around
a rounded front window. `refreshFloaterChrome` applies the cuts from one fresh window-list
read and stacks the panels back to front: back picture, back outline, front picture, front
outline. A stand-in never goes over a floater that is really on top; where a picture is cut
for a real window in front, a click passes through to that window. A floater changing place
(a press on it, a focus, Hypr+Shift+T, a hand-off) and the real floaters it overlaps cut each
other until the window list shows where it landed (`floater order unsettled` / `settled` in
the log), so no frame draws the old order or the new one ahead of the windows.

**One gate for every stand-in.** `FloaterStandInPlan.standInBlock` decides whether a floater
may have a stand-in right now, and every path asks it: the refresh, the workspace reveal, the
pre-raise show, the press monitor and the mouse-down tap (against the window list it hit-tests
with). HyprMac's floater list alone can hold a closed window: Teams hides a closed window and
keeps its id, and a ghost keeps its workspace, while discovery may call it hidden only seconds
later. So the window list must show the floater on screen. A floater parked for a hidden
workspace still is (in the hide corner, full size), so it keeps its picture for the return; a
closed, minimized or app-hidden one is ordered out and is not. A reveal shows a kept picture
only for a floater the gate lets through that a tile of the incoming workspace will cover
(`intendedTileRects`). The AX destroyed and miniaturized events, an app hide and every refresh
drop the panel and picture of a floater the gate stops (`stand-in dropped wid=… reason=…`).

**A switch takes the outgoing chrome down with its windows.** Right before the park writes,
the outgoing outlines are dropped and the outgoing stand-ins go, flushed: the main thread
stays busy until the switch ends, and an outline dropped without a flush stayed on the new
workspace that long. The incoming kept pictures still go up at the reveal.

**No window churn.** Each floater's panel is made once, the first time a tile overlaps it,
stays ordered in at the floating level, and is shown and hidden with its alpha and
`ignoresMouseEvents`. It goes for good only when the window stops being a managed floater
or the switch goes off. The stream's surfaces are reused, so when a stream stops the view
keeps a copy of the last picture as a `CGImage`. A return to a workspace shows that
picture at once, then the stream takes over. The picture keeps its shape during a resize
(`contentsGravity = .resizeAspect`) until a frame of the new size arrives.

**The old z-order repairs are off while the switch is on.** `raiseBehind`,
`raiseFloatersBeforeFocus` and `liftOverFloaters` front the floater's app for a moment to
restack the real windows. With stand-ins they only churned the stack: on the hub the same
scripted session fronted the floater's app 20 times with them and 7 times without (6 of
those 7 are hand-offs), and the floater stayed visible either way. Switch off, they run as
before. Debug builds can keep them on to compare:

```bash
defaults write com.zachgray.HyprMac.debug floaterStandInKeepRepairs -bool YES
defaults delete com.zachgray.HyprMac.debug floaterStandInKeepRepairs
```

The panel sets `ignoresMouseEvents = false` outright when shown. A clear window otherwise
lets a click through wherever its backing is clear, and the live picture is a layer.

Touching the panel hands off to the real window. A click focuses the floater the way the
floater cycle does, waits up to 400 ms for two window-list reads with the floater on top,
takes the panel down, then posts the click at the same point 20 ms later. With the button
still held only the mouse-down is posted, so a drag that started on the panel drags the
window. A scroll or a right click brings the floater up without passing anything on. With
focus follows mouse on, hovering the panel focuses the floater like hovering it does.

The panel also comes down when the floater is closed, minimized, hidden, parked or starts a
tile attempt, on a workspace switch, when the scratchpad comes up, in native full screen,
when displays change, and when HyprMac pauses or quits. It follows moves through the
outline's hooks (`followMovedWindows`). While it shows, the dim keeps the floater's whole
cutout and the outline draws whole.

Two looks. Screen Recording picks one; turning the switch on asks for it
(`CGRequestScreenCaptureAccess`), and so does a launch with the switch on. macOS shows its
prompt only once.

- `live`: a ScreenCaptureKit picture of the floater, with Screen Recording. A stream runs
  for each floater a tile overlaps, in front or behind, because the first picture takes
  150 to 375 ms after a stream starts. A floater on a hidden workspace has no stream but
  keeps its last picture. macOS marks a captured window (a purple badge in its title bar)
  and shows its recording indicator while streams run.
- `card`: the app icon and the window title on a quiet background tinted with the
  floater color. No permission. In `live` it shows only before a floater's first picture.

The permission is read again at most every 2 s, so a grant switches to `live` without a
restart when macOS reports it to the running app. If it does not, quit and reopen.

Where the switch gets turned on, and what each place shows (`ScreenRecordingAccess`):

- Onboarding's Make it yours has it preselected on, marked Recommended. It writes the
  config only when the step ends, so macOS asks for Screen Recording then. Without a
  usable grant the step turns into "One more step: Screen Recording" (the stage drops to
  the normal level so System Settings shows), with Back, Continue Without It, and Reopen
  HyprMac. Picking the tutorial sets `openTutorialAfterReopen` in local defaults, so a
  reopen, ours or macOS's own Quit & Reopen, lands in it.
- Settings → Tiling shows the state under the switch while it's on.
- 0.29.0's What's New had a Turn On button for upgraders, who never see onboarding.

The three states are `granted` (this copy reads yes), `notGranted`, and `needsReopen`.
A running copy can keep reading no after the grant, so on a no HyprMac runs its own
binary again with `--check-screen-recording`. That copy exits 0 or 1 in
`HyprMacApp.init`, before the single-instance lock or anything else starts, and its
answer is fresh. Yes there and no here is `needsReopen`. The views ask again every 2 s
while shown and whenever HyprMac comes to the front. Reopen HyprMac writes the relaunch
handoff, as an update does, and a `/bin/sh` child waits for this pid to end before it
runs `open` on the bundle. From the shell:

```bash
"/Applications/HyprMac Debug.app/Contents/MacOS/HyprMac Debug" --check-screen-recording; echo $?
```

Debug builds only, to see each state on a Mac that granted it (the stand-in still reads
the real answer):

```bash
defaults write com.zachgray.HyprMac.debug screenRecordingPretend notGranted   # or needsReopen, granted
defaults delete com.zachgray.HyprMac.debug screenRecordingPretend
```

macOS answers Screen Recording for the responsible process. A binary started from a
shell inherits the terminal's grant, so it reads granted even when HyprMac has none; a
copy opened through LaunchServices (Finder, `open`, Reopen HyprMac) reads its own and
asks for itself at launch with the switch on. Check the real grant flow on an `open`ed
copy.

Log lines: `screen recording state granted|notGranted|needsReopen` (`floating`),
`onboarding: floaters in front on, waiting on screen recording`,
`what's new: keep floating windows in front turned on`,
`reopen: quitting, <path> opens once this copy is gone`, and
`tutorial after reopen: opening, settled after 1.0 s` (`lifecycle`). The tutorial after a
reopen waits for the first tile and the relaunch handoff; before that every workspace
looks empty and practice could take one the user's windows come back to.

Debug builds only, to see the card on a Mac that granted Screen Recording:

```bash
defaults write com.zachgray.HyprMac.debug floaterStandInLook card
defaults delete com.zachgray.HyprMac.debug floaterStandInLook
```

Log lines, all `.notice` in the `floating` category:

```text
stand-in switch on
stand-in mode live
stand-in screen recording granted
stand-in mouse-down tap on
stand-in shown wid=1234 trigger=pre-raise of tile 567 look=live frame=(100,200 300x400)
stand-in shown wid=1234 trigger=mouseDown on tile 567 look=live frame=...
stand-in shown wid=1234 trigger=workspace reveal look=live frame=...
stand-in shown wid=1234 trigger=covered look=card frame=...
stand-in hidden wid=1234 trigger=confirmed-on-top after pre-raise of the floater, 111 ms
stand-in hidden wid=1234 trigger=workspace switch     # or full screen, closed, ...
stand-in stream started wid=1234 in 120 ms 600x800
stand-in stream first picture wid=1234 after 310 ms
stand-in stream stopped wid=1234 reason=no overlap, picture kept
stand-in hand-off wid=1234 touch=click at=(150,260)
stand-in hidden wid=1234 trigger=confirmed-on-top after hand-off, 60 ms
stand-in hand-off wid=1234 real window up after 60 ms; click passed on to wid=1234
```

```bash
/usr/bin/log show --last 10m --info --predicate \
  'subsystem BEGINSWITH "com.zachgray.HyprMac" AND eventMessage CONTAINS "stand-in"'
```

How it was measured (hub, 2026-11-24): `~/Scratch/hyprmac-floaters-on-top/standin/measure.sh`
runs one scripted session with solid-color test windows and focus follows mouse on, and a
ScreenCaptureKit stream of a 4×4 region inside the floater logs its color with wall-clock
times (`tools/scpix`). `analyze2.py` sums, per event, the time the tile's color showed
where the floater should be. ffmpeg on the hub captures only about 25 fps, so it is for
looking, not counting.

### A floater changed size or left the screen

HyprMac writes no frame for a plain title-bar drag of a floater: the drag
capture is ineligible under a floater, discovery's screen drift skips floaters,
and the floater keeps its workspace.

Every frame HyprMac writes to a floater goes through
`FloatingFramePlacement` (`HyprWindow.placeFloating`). It logs one
`[notice] [floating]` line and clamps the frame into the destination
screen's usable frame, shrinking it if it is too big and moving it in if it
hangs off an edge:

```
floating frame write: wid=<id> reason=<why> from=(x, y, w, h) on '<screen>' @<n>x to=(x, y, w, h) on '<screen>' @<n>x [clamped from (x, y, w, h) into usable (x, y, w, h)]
```

The reasons are `workspace reveal, saved frame`, `carry to another screen`,
`float toggle, original frame`, `float toggle, centered (no usable
original)`, `float toggle, centered, position only (frame unreadable)`, `focus cycle, off-screen floater`, `scratchpad show`,
`scratchpad untile`, `all workspaces full, original frame`, `stop, original
frame` and `stop, cascade onto the main screen`. The `position only` reason logs `wid` and `reason` with no frames. Parking in the hide corner
is position-only and does not log here.

A floater drag also logs, 0.18 s after the release:

```
floater drag: wid=<id> from=(x, y, w, h) on '<screen>' @<n>x to=(x, y, w, h) on '<screen>' @<n>x resized=<bool> fitsUsable=<bool>
```

and `floater drag +1s: …` if the frame is still changing a second later.
A `floater drag` line with `resized=true` and no `floating
frame write` line before it means the app or macOS changed the size, not
HyprMac. A `floating frame write` line names the path that did it.

The `floater drag` frames come from the window list, like the drag outline.

### The border or pointer lands beside a window

Some windows stop updating their AX frame. CARROT Weather's floating window
keeps its first centered position after every drag. The chrome (focus border,
floater outlines, brackets, dim holes), the pointer warp, the synthetic focus
click and the floater drag follow use the window list instead
(`HyprWindow.onScreenFrame`). Frame writes and readback stay on AX. AX is
asked only when the list lacks the window. To catch a stale AX frame anyway,
HyprMac reads it at most once per window every 30 s, on a later main-loop turn
so the focus or warp does not wait for it. When the two disagree by more than 4
points, it logs:

```
[notice] [border] frame disagreement: wid=<id> ax=(x, y, w, h) windowList=(x, y, w, h); chrome and pointer follow the window list
```

A window that logs this and also misbehaves under a frame write is an app
whose AX frame cannot be trusted.

The tiled drag press asks the window list too. A press counts as on a floater
only when the list has that floater in front. A stale AX frame used to refuse
the drag of a tile under the floater's old spot, and the tile stayed where it
was dropped. When the list overrides an AX frame that holds the press, it logs:

```
[notice] [tiling] tiled drag press: window list has <tile> in front at (x,y), floater <id>'s AX frame (x, y, w, h) also holds it; following the window list
```

A refused `togglesplit` or keyboard resize logs one more line under
`orchestration` after the rollback lines: `toggleSplit refused: shaking
wid=<id> reason=<failure>` with the red shake on that window, or
`toggleSplit refused without a shake: reason=<failure> — nothing turned
the layout down` for a timeout or a superseded pass
(`docs/tiling-algorithm.md`, "A refused layout key"). The keyboard resize
says `resizeDirection` instead, and a keyboard swap refused after its
readback says `swapDirection`.

### The outline trails a floater or sits beside it

The chrome follows a window's AX moved and resized notifications
(`ChromeFrameFollow`), so an app's own move, another tool's AX write, a drag
and a frame HyprMac wrote all move the outline, the border and the brackets.
Each follow reads the window list, not AX. An app posts the move a few
milliseconds before the window server has it, so a window the list still
shows at the old spot is read again a frame later, up to six times. The
occlusion masks and the dim's carves are cut again 0.12 s after the last
move. A drag reads the list on every drag event; a mouse-up reads it once
more, since the last event can land a step behind the window.

A Hypr+T tile attempt on a floater blocks the main thread while the window
tries its slots. Its outline, the border or brackets on it, the dim, and a
red flash still up from the last refused Hypr+T on it go before the attempt
and come back on the frames it settles on (`TileAttemptChrome`). The
scratchpad scrim stays: it has no carves. The red flash for a refusal is
drawn on the window-list frame and follows the window like the outline does,
so it stays on the window while it moves and resizes back into place. A
flash cleared by the next press logs `error feedback cancel: wid=<id>`.

A floater whose size AX can't set (the iOS Simulator's device window) is
refused before anything moves: no retile, no frame write, and the neighbours
stay put. The pill says "This window can't be resized, so it stays floating"
and the log has:

```
[notice] [floating] float→tile refused up front: <id> (This window can't be resized, so it stays floating)
```

Any other refused attempt puts the floater back on the frame the window list
had for it before Hypr+T, past a screen edge too. The verified layout's own
rollback leaves a newcomer whose original lies off the screen where its slot
put it, and a later slot try reads that as its original, so without this the
floater came back resized and moved. The window list can lag the attempt's
last write, so a fresh AX frame that moved also triggers the restore. The
rollback writes size before position and stops at a refused size, which left
a moved window at the slot's corner. The write logs:

```
[notice] [floating] floating frame write: wid=<id> reason=float→tile refused, back to its frame before Hypr+T from=… to=…
```

If an outline still lags, check that the app took the move subscriptions.
An app that refuses them logs, after five tries:

```
[notice] [discovery] AX observer for <bundle> pid=<pid> has no AXWindowMoved subscription after 5 tries (err <n>) — the chrome follows its windows' moves only at the next refresh
```

To measure, sample the window list from outside: HyprMac's floater panel
sits 10 pt outside the window on every side (`floaterPanelExpansion`: half the
1.5 pt stroke plus 9 pt of glow room, up to a whole point so AppKit never snaps
the panel to the pixel grid), so its bounds minus that should equal the
window's. The outline layer sits 9.25 pt in, 0.75 pt past the window edge. On the hub, 2026-11-23, with
a test window: an app's own jump and another tool's AX write were followed
within one 25–40 ms sample (before: not until the next unrelated refresh,
seconds later), and the outline was off the window for 0 samples during a
tile attempt (before: 1.1–1.3 s at up to 605 pt).

### Rejected drag feedback and source restoration

Persistent border refreshes defer to the bounded error feedback interval.
Explicit teardown (fullscreen, workspace changes, shutdown, or disabling chrome)
still cancels it. Natural completion resolves current focus afresh; it does not
replay a captured window or frame. Notice lines `error feedback
begin/end/cancel: wid=<id>` tell completion from cancellation. The message holds
still for 1.15 s after the shake. The error panel does not supply focus identity
during that interval; keyboard actions follow the latest recorded focus.
Float-to-tile feedback tells no fitting slot from an app returning different
geometry: the latter says it did not accept the tile size.

A resized no-target release whose frame center is outside the source usable frame
restores the captured source frames without replacing its tree. Drag candidates
adjust their private ratios for known minimum sizes before any AX write, then
pass through the usual readback and restoration checks.

### Tiled drag decisions and drops across monitors

Every tiled release logs its decision under `category: tiling`, in this
order. Points and frames are global CG coordinates (top-left origin). A plain
click is a release that never moved, so its lines are trace tier (`.debug`).
The `release` line is always `.debug`. The `mode` line is `.debug` when the
mode is `none`. The `settle read` line is `.debug` when the gesture is
`unmoved`. Turn on `HyprMacVerboseLogging` (see Log tiers) to see them in a
Release build. Everything else is `.notice`.

- `tiled drag release: dragged=<id> point=cg(<x>,<y>) source=ws<N> on
  '<name>' display=<n> full=<rect> sourceTiles=<rect> onSourceTiles=<bool>
  release='<name>' display=<n> full=<rect> sameTree=<id edge|none>`. When
  the point is on the source tiles it adds `tiles=[…]`, one entry per source
  tile.
- `tiled drag mode: dragged=<id> swap=<bool> mode=<insert(<id> <edge>)|swap(<id>)|resize|crossMonitor|none …>`.
- `tiled drag resize gave way: dragged=<id> refused=<id>:<w>x<h>,…` when another
  window refused its slot in a manual resize and the divider went back to fit
  that size. The result line that follows says whether the retry was accepted.
- The two resize switches log under `category: mouse`: `divider tap on:
  left=<bool> right=<bool> scroll=<bool>` and `divider tap off`; `divider drag: ws<N>
  <axis> leaf=<id> from=<n> range=<n>...<n>`, then `divider drop: ws<N>
  leaf=<id> asked=<n> line=<n>`, where the line stopped short of the pointer
  if the two differ; `alone=<id> <edge>` with any `steps=[…]` when only one
  tile's edge moves; `divider even: …` for a double-click; `tile drag: ws<N>
  window=<id> x=<left|right|none> y=<top|bottom|none>` for Hypr + right-drag.
  Each drop then logs `divider drop: outcome=<…> minimums=[<id>:<w>x<h>, …]`
  under `category: tiling`, with the sizes remembered for the next drag. No
  outcome line means the line was already there.
- For `crossMonitor`, `TiledDragController` may log `tiled drag across monitors
  refused on <name>: <reason>` (a disabled monitor, the scratchpad). The
  engine then logs either `tiled drag across monitors declined: …
  reason=<…>`, and the release restores, or `tiled drag across monitors
  target: … ws<N> on '<name>' members=[…]`.
- `tiled drag settle read: dragged=<id> original=<rect> read=<rect> dw=<n>
  dh=<n> press=cg(<x>,<y>) pressEdges=[<edges>]|unknown
  oppositeDrift=[<edge>:<n>,…] gesture=unmoved|move|resize
  centerOnSource=<bool> decision=<…>`. This is the read 100 ms after release.
  `oppositeDrift` is how far the edge opposite each grabbed one moved. A
  resize needs a press in an edge's band, every drift within 3 points, and a
  grabbed axis changed by more than 4. One centred off the source tiles
  restores. A failed read logs `tiled drag settle read failed: …
  reason=<trace>` instead.
- For a plain move across monitors:
  - `tiled drag across monitors targets: dragged=<id> point=cg(…) tiles=[<id>
    frame=(x,y,w,h) dist=<d> l=<> r=<> t=<> b=<>; …] chosen=<id> <edge>`. The
    frames are the release tree's layout slots, the same ones the live drop
    preview uses. The four fractions are the normalized distances to each
    edge, measured from
    the point clamped into that tile. The smallest picks the edge, with ties
    going left, right, top, bottom.
  - Then `tiled drag across monitors: … placement=<edge> of <id>|swap with
    <id>|root`.
- Other `.notice` lines of the same family: `tiled drag across monitors
  scale change: <from>→<to> deadline=<ms>ms`, `… committed: ws<N>=[…]
  ws<M>=[…] moves=[…]`, `… no room for <id> min=<…> slot=<…>`, `… ws<N> →
  ws<M> refused: <rejection>`, `… accepted but not fully written: <failure> —
  restoring both trees` and `… release screen read failed reason=<…> —
  restoring the source`.

Failure reasons print raw AX codes, for example `writeFailed(77705, -25204)`
(`-25204` is `kAXErrorCannotComplete`, what an AX messaging timeout
returns). A drag call that times out gets one longer try, logged as `frame
attempt AX timeout recovery: phase=<capture|candidate|restoration>
reason=<trace> ids=[…] timeout=250ms deadline=<ms>`, then `… accepted` or
`… refused: reason=<trace>`. The deadline is 750ms, or 1000ms when the drop
runs under the scale-change budget. Once the drop's 2.5-second budget is
spent, the longer try is cut instead: `frame attempt AX timeout recovery
skipped: phase=<…> reason=<trace> ids=[…] — the drop's time budget is spent`.

A verified layout whose window arriving from another screen times out logs
`verified layout AX timeout retry: reason=<trace> pause=150ms ids=[…]`, then
`… retry accepted` or `… retry refused: reason=<trace> off=[…]` before the
rollback. A rollback that times out logs `verified layout rollback AX
timeout: reason=<trace> — once more in 150ms`, then `verified layout
rollback retry accepted` or `… refused: reason=<trace>`.

### Tab detach followed by a false restoration warning

A tab detach during a drag can fail the release read and the restoration, then
recover in the discovery pass that follows. `PollingScheduler` keeps discovery
suppressed until the drag completes, so degraded drag feedback waits for the
post-drag discovery poll. Only a newer result for the same workspace and display
can resolve it, and it needs accepted, complete membership including newcomers.
A successful retile of only the old incumbents does not hide a floating fallback.
A persistent failure warns once. A later accepted transaction cancels a warning
still showing, by that flash's render token, so it cannot hide a newer error.
Failure logs and cache invalidation stay immediate.

### "Why didn't a swap take effect?"

```
subsystem:com.zachgray.HyprMac (category:tiling || category:orchestration)
```

Both refusals log under `category: orchestration` at `.debug`, so the file
log is where you will find them. Watch for `swap overflows min-size
constraints (post-readback) — rejected swap` (the seeded min lied) or `swap
would violate min-size constraints — rejected swap` (rejected up front by
`canSwapWindows`).

Keyboard swaps revalidate refusals based on old observed or app-hint minima
through a bounded AX attempt. Seeded and structural constraints remain hard
preflight limits. Accepted readback can update the remembered minimum;
failed attempts restore the original tree and frames. Prepared swaps keep
this revalidation scope only through their matching final application.

### "Why is dimming wrong?"

```
subsystem:com.zachgray.HyprMac (category:focus || category:lifecycle)
```

The dim mask reacts to focus changes; mismatches usually trace back
to `WindowStateCache.tiledPositions` going stale between
poll/retile cycles. A poll that changes nothing does not refresh it. `WindowManager.currentTiledRects` re-reads live
AX before `refreshDimming` and `refreshBorderOcclusion` to avoid
the "half-dim" artifact — if you see stale-rect dimming, that read
path is the place to look first.

A bright hole on a tile, or a dimmed floater, means the floater
cutout followed an old stack. The cutouts come from the window list
through the mouse tracker's 80 ms cache, and `scheduleRestackRefresh`
drops that cache first. A z-order change none of its triggers sees
stays wrong until the next focus change or poll.

### "Why did discovery think this was a new window?"

```
subsystem:com.zachgray.HyprMac category:discovery
```

`window returned`, `new window`, `window hidden`, and `window
gone` log every transition. `new window` and `window gone` are
`.debug`, so they are only in the file log. `WindowStateCache.knownWindowIDs`
tracks the "seen since launch" set; a window appearing as `new`
when the user un-hides it usually means it was forgotten too
aggressively (e.g. on app terminate before the visibility change
flowed through).

Two trace lines measure the gap between "the OS told us" and "we
looked", which only the file log keeps:

- `ax event: windowDestroyed pid=1304` — one per AX notification, kind
  and pid only.
- `poll: 14 windows, 213ms since last, trigger create+focus, waited 200ms`
  — at the top of every `pollWindowChanges`, with the snapshot size, the
  elapsed wall clock since the previous poll, and what asked for this one
  (`PollTrigger`; `reconcile` is the 10 s timer, `hold` an off-screen
  hold running out, `ax-retry` discovery's own look again at a window or
  app that was not ready, `direct` a call outside the scheduler).

### A new window took seconds to tile

```
subsystem:com.zachgray.HyprMac category:discovery
```

The create-to-admission chain logs at `[notice] [discovery]`, so a Release
log shows where the time went. A normal window open is two lines:

```
ax windowCreated pid=1159: unknown on screen [4628] at +201ms — poll due in 0ms
new-window watch pid=1159 (windowCreated): admitted [4628] 210ms after the event, retries 0, poll (create, waited 0ms)
```

A create first gets a look, not a walk (`CreatedWalkGate`): 0.2 s after
the event, and once more 0.3 s later. The first line says why the look
walks: `unknown on screen [ids]` (a window of the app discovery neither
knows nor filtered out, on layer 0, 3 or 8), `AX element re-created for
<id>` (a known window whose held element no longer answers) or `window id
unread`, and at
`+Nms` after the event. A create the looks found nothing for logs only at
`.debug`, and walks nothing:

```
ax windowCreated pid=1159 wid=4630: look due in 200ms
ax windowCreated pid=1159 [4630]: nothing new on screen by +502ms — no walk
```

`rides the pending look` means a second create joined the first's look.
A window that shows after both looks is the window-list tick's (below).

The poll part of the first line also reads `rides the pending poll (due
in 40ms)`, `pending poll (due in 10ms) kept, trailing poll due in 0ms` (a
poll already due runs first and a second one at once), or `pending poll
moved up`. `, polls held: workspace transition (900ms left)`
(or `mouse button down`, `tiled drag finishing`) means a suppression holds
polls at that moment. The `poll (…)` part of the second line names the poll's
triggers, its wait, and `deferred 900ms by workspace transition (…)` when a
suppression held it.

A window opened right after a workspace switch is admitted under the
switch's hold, once the switch is done, by the admit-only pass:

```
ax windowCreated pid=1159: unknown on screen [4628] at +200ms — poll due in 0ms, polls held: workspace transition (1490ms left)
admitted [4628] during workspace transition (1290ms left on the hold), create, waited 200ms, admit-only during the switch hold
discovery retile: new=[4628] (admitted during the workspace transition hold)
new-window watch pid=1159 (windowCreated): admitted [4628] 210ms after the event, retries 0, poll (create, waited 200ms, admit-only during the switch hold)
poll deferred: workspace transition (1200ms left) (trigger create)
```

The full poll still runs when the hold ends. No `admitted … during
workspace transition` line under a switch hold means the gate stayed shut:
the hold was also a move's, the scratchpad's, a display change's or a
wake's, a reveal retry was still running, or a button was held.
`admit-only pass skipped: tiled [ids] missing from the walk` means a tiled
window of a visible workspace did not answer the walk, so the pass left
everything to the poll after the hold.

A poll that ran but did not admit the window, and the retries after it:

```
poll deferred: workspace transition (1200ms left) (trigger create)
new-window watch pid=1159 (windowCreated): poll (create, waited 210ms) admitted nothing — AX 1, CG 2, unknown on screen [4628], unreadable 0; retry 1/3 in 300ms
new-window watch pid=1159 (windowCreated): nothing admitted after 3 retries, 2310ms — AX 1, CG 2, unknown on screen [4628], unreadable 0; left to the reconcile
```

`AX` counts the app's windows the walk kept, `CG` its on-screen layer-0
windows, `unknown on screen` the ones discovery does not know (40 pt or
larger), and `unreadable` those the walk could not read. `CG` above `AX`
with the window in `unknown` means AX did not list or answer for it. A
window the walk's filter dropped is left out of `unknown`, unless its role
read did not answer. A window a watch gave up on is no evidence for the
next watch while it stays on screen, so a later create from the same app
whose look walks for it gets its blind retry and then `nothing unknown on
screen`. The last line ends `ax retry still
due for [4628]` instead of `left to the reconcile` when the walk's own quick
looks at an unbound or unreadable window are not done yet. A create whose window a focus poll
already admitted ends with a `.debug` `nothing unknown on screen` line
after one extra look.

A focus or main-window change that names a known window still polls when
the app has an unknown window on screen that no poll has seen yet. A poll
has seen a window only when its walk looked at it: the window was in the
walk's snapshot of the window list and its app answered. A window of a
stalled or skipped app, or one that showed while the poll ran, is still
asked for:

```
ax axMain pid=1159: window(s) [4628] on screen that no poll has seen — poll due in 150ms
```

Some apps post no AX event at all when they open a window (BetterTouchTool's
settings). Two more sources catch those (`UnseenWindowWatch`). Hover asks
when the window on top under the pointer is one discovery does not know, at
most once a second per window. A tick every 0.5 s diffs the window server's
on-screen ids against what discovery holds and asks for a new layer-0
window of a regular app, or one at least 104.5 pt a side of any app (the
walk asks an accessory app once it owns such a window). A closed window
shown again under its old id counts as new for both: BetterTouchTool reuses
its settings window's id. A minimized or Cmd-H'd window keeps its slot and
its own return path. Each window logs once, then the usual
`new-window watch` lines follow. The tick also polls once when a known
window leaves the screen, for an app that sends no destroy event
(`window list: known window(s) [<id>] left the screen — poll due in 50ms`):

```
hover pid=44495: window(s) [64801] on screen that no poll has seen — poll due in 50ms
window list pid=44495: window(s) [64801, 64810] on screen that no poll has seen — poll due in 50ms
```

If the 10 s reconcile timer is what found a window, one line says whether
the app sent anything:

```
reconcile poll found new window(s) [4628] of pid=1159: on screen at least 4650ms; last ax event from it: windowCreated 4600ms ago; last windowCreated 4600ms ago
reconcile poll found new window(s) [4630] of pid=812: no earlier poll or focus check saw it on screen; no ax event from it since launch; no windowCreated
```

The first shape is the event path failing after the event arrived; the
retry lines above it say why. The second is a missed or never-sent event.
A press whose mouse-up never arrived used to defer every poll until the
pointer moved; a deferral now clears it after two checks with no button
held, `[notice] [mouse]`:

```
press state stuck with no button held — clearing so the deferred poll runs
```

### Windows rearranged after a lock or sleep

A locked session, sleeping displays and a switched-out user session all
empty the on-screen window list. `WindowDiscoveryService` holds every
missing window from the start of such a span to its end. A poll that finds
a known window missing does nothing else: nothing is marked hidden, nothing
leaves its tree, and no retile, drift re-apply, park repair or recovery
attempt runs from it. All `[notice] [discovery]`:

```
session interruption began (locked) — missing windows are not marked gone until it ends
session interruption: 5/5 known windows missing — holding them, nothing marked gone
session interruption: screens asleep ended after 142s, still locked
session interruption ended (locked) after 205s
session interruption ended by hotkey press (was locked)
session interruption ended by action (was locked)
session interruption cap reached after 43200s (locked) — missing windows count again
```

The spans are `com.apple.screenIsLocked` to `screenIsUnlocked`,
`screensDidSleep` to `screensDidWake`, and `sessionDidResignActive` to
`sessionDidBecomeActive`. The span ends when every reason has ended. The
holding line is `.notice` once per span and `.debug` after that. A span
whose end notification never came also ends on a stop, on the 12-hour cap,
on any bound hotkey firing, or on anything that goes through
`handleAction`: a workspace button or the Keybinds or Workspace overview
row in the menu-bar menu, or choosing a workspace in the overview. A bare
Hypr press does not end it, and neither does choosing a window in the
overview.

The admission recovery's own 250 ms retry waits for the span too. A retry
that comes due inside it runs no attempt, floats nothing and retiles
nothing, because `getAllWindows()` is partial then. The window logs
`admission recovery pending: … not judgeable yet` and waits for evidence.
The first poll or retile after the span ends gives it its one attempt;
after an unlock, that poll comes once the 4-second hold below is over.

Every notification listed above, and `didWake`, goes through
`systemInterruption`. Each one arms the 4-second `discovery suppressed`
hold, resets the hotkey state, clears a stuck Dock flag, ends menu tracking
and hides the scratchpad. So display
sleep on its own does all of that as well.

A wake or an unplug that moved a workspace's home also migrates its tree,
and a resume from Pause does the same when the displays changed while
paused. Each migrated tree is judged on its new screen before it is
published, with nothing written. A tree whose known floors no longer fit
(a side-by-side pair on a narrower screen) is published stacked, and a
split direction you chose gives way when only the other one fits. One
`[notice] [tiling]` line per reshaped tree:

```
layout fit: ws=1 key=sid0 source=displayChange verdict=reshaped(flippedAxes) floors=[812:639x480/observed, 4127:1064x520/observed]
layout fit: ws=1 key=sid0 source=collision verdict=reshaped(flippedAxes) floors=[812:639x480/observed, 4127:1064x520/observed]
layout fit: ws=1 key=sid0 source=resume verdict=reshaped(droppedUserPins) floors=[812:639x480/observed, 4127:1064x520/observed]
```

A tree kept when two trees of one workspace meet logs `collision` on a
display change and `resume` on a resume. `droppedUserPins` is the split
you chose giving way. A tree that still
fits logs `verdict=fits` at `.debug` only. The layout restore that often
follows a display change judges a hidden workspace's saved shape the same
way, with `source=hiddenRestore`.

### No displays at all

With every display off or unplugged (a closed laptop with nothing attached),
`DisplayManager.screenUnderCursor()` returns nil and its callers do nothing:
the focus catch-all after a poll, Hypr+Tab, cycling floaters, new-window
placement on the cursor's monitor, and workspace switches. Only a switch
logs it, `[notice] [workspace]`:

```
switch to 3 skipped: no screens
```

### A layout saved or restored under a display with no name

While a display is unplugged, macOS can list a display with an empty name
for a moment. The display key built then reads `:1920x1080`. HyprMac does
not save, restore or hand off a layout across an update relaunch under such
a key. The tutorial's desk is still put back. Each skip logs one
`[notice] [lifecycle]` line:

```
layout auto-save skipped — a display has no name in ':1920x1080'
layout save skipped — a display has no name in 'BL450:1080x1920|:1920x1080'
layout restore ':1920x1080' (auto) skipped — a display has no name
relaunch handoff not saved — a display has no name in ':1920x1080'
relaunch handoff: ignored, a display has no name in ':1920x1080'
```

A manual save or restore also shows the `Couldn't save` or `Couldn't
restore` HUD. Older builds saved such keys. The first load drops them,
rewrites `layout-snapshots.json` once, and logs:

```
layout snapshots: dropped 1 saved under a display with no name: ':1920x1080'
```

If that rewrite fails, `layout snapshots: cleanup not written: <error>`
follows at `.warning`.

### A window vanished for a poll and came back somewhere else

Two kinds of missing window are held rather than judged: kept known, on
their workspace and in their tree, with no frame written to them, so the
neighbours keep their slots and the return is usually a pass whose frames
already stand, accepted in place. All `[notice] [discovery]`:

```
holding 1 unreadable window(s) in place: [21915] — on screen, but their app did not answer AX
unreadable window(s) readable again: [21915]
holding 2 window(s) off the screen in place: [15173, 21915] — their app still lists them (another Space, full screen, or a stale snapshot); hidden if not back within 5s
off-screen hold ended: [15173, 21915]
holding 4 window(s) behind a full-screen Space in place: [32918, 34425, 34464, 35441] — on a desktop Space their display does not show; held until it does
full-screen hold ended: [32918, 34425, 34464, 35441]
holding 5 window(s) on another desktop in place: [52338, 52341, 52344, 52350, 52351] — nothing here needs their slots
other-desktop hold ended: [52338, 52341, 52344, 52350, 52351]
```

The first is an app that failed the walk's window-list or frame read
while the window server still shows the window (`AX window-list read
FAILED for <bundle>` precedes it). The second is a window the window
server no longer shows on screen while its app still lists it, neither
minimized nor hidden with the app: a Space switched away or a stale
snapshot. That hold lasts five seconds, and a poll is scheduled for when it
runs out; a window still missing then is `window hidden` as before, with
its slot reserved.

An app does not list its windows on a Space the display does not show
(seen on macOS 15 and 27), so AX alone reads them as closed. Discovery asks the window
server which Spaces such a window is on (`SLSCopySpacesForWindows`). The
third line is every desktop window while a native full-screen app is in
front: held, with no time limit, until the display shows their Space
again. The fourth is every window on another desktop Space (issue #146):
held with no time limit too, so a trip to an empty desktop changes nothing.
A tiled window over there gives up its slot only when a tile on the desktop
shown now belongs to the same workspace. Then it is hidden in that same poll,
`window hidden: <id> (<bundle>) — on another Space, reserved`, and the tiles
here get the room. Such a window does not count toward the mass-gone guard,
and its return is not a `FLAP`. A desktop change asks for a poll 50 ms
later. Before this, these windows were held five seconds, the mass-gone guard
then skipped polls, everything was hidden, and the return logged one `FLAP`
per window and retiled. A Hypr switch made while the other desktop was shown
also dropped tiles from their tree and left them in the hide corner. If a
window is closed while it is there, `hidden window <id> is on no hidden Space and
its app no longer lists it — verified closed, releasing its workspace
reservation` follows once the window server has it on no hidden Space. Neither
comes back as `reopened after a close`. Before this, each full-screen exit
logged `window returned: … — reopened after a close` for every desktop
window, and a window its app put back on screen was moved with `drift: …
[reopened onto hidden ws]` to the workspace showing. While an app is in
full screen, macOS pulls its other windows from the park corner onto the
screen of their Space; on the way back `park repair: '<title>' (<id>) on
hidden ws<N> reads visible — re-parking` puts each back, which is expected.
The full-screen window itself, back on the desktop while it stays in full
screen on its own Space, logs

```
on their own full-screen Space: [36088] — hidden from the desktop now, not held
window hidden: 36088 (<bundle>) — on another Space, reserved
```

in the poll that shows the desktop again. It keeps its workspace and comes
back as `window returned` (no reopen) when its Space is shown, with
`slot restored: … back beside […]`, while the desktop tiles are held and
written nothing. Before this, it was held five seconds as `leaving native
full screen` on every return to the desktop. Its leaf kept a slot, so the
`held windows readable again — retiling` pass wrote the tile beside it
(often the focused one) at half size, and that tile grew back when the hold
ran out. The window server tells the two apart: a window really leaving
full screen is on no hidden Space, while one still in full screen is on a
full-screen Space (type 4) the display does not show.
The full-screen window itself, on its way out of full screen, logs

```
leaving native full screen: [36088] — not listed by their app for a moment; held in place, not a close
```

with the off-screen hold line, and `off-screen hold ended` when it is back.
Before this (issue #104), a notched MacBook logged `window hidden` and then
`window returned: … — reopened after a close` for it on every exit. A
wider screen often hid the gap by luck: the transition window stood in the
full-screen frame and took a tab hold.
`FLAP: … returned <n>ms after vanishing` on the return is the diagnostic
for a window that was not held and came back within five seconds; with
both holds in place it should be rare. Every tile pass logs
`retile: ws<N> holds […] — leaves kept, no frame written` for the members
it kept out of the pass.

### A native tab switch moved tiles or focus

Switching tabs in an app with native window tabs is one window leaving and
another of the same app taking its frame (`docs/tiling-algorithm.md`,
"Native tabs"). A recognised switch logs one `.notice` line and no
`discovery retile`. A held key makes about ten a second, so the two lines
around it are `.debug`:

```
[debug]  [discovery] native tab switch: 30535 → 32188 — the shown tab takes its place
[debug]  [tiling] tab switch: 32188 takes the leaf of 30535 on ws2 — tree and ratios kept, nothing written
[notice] [discovery] tab switch: 30535 → 32188 (com.apple.Terminal) ws2, leaf handed over
```

When the walk has not read the shown tab yet, the tab that left is held:

```
[discovery] holding 30535 in place for a tab switch (standIn(32188))
[discovery] tab hold ended: 30535
[discovery] tab hold ran out: 30535 (orderedOut) — handled as a close
```

A window its app ordered out with its AX element gone is a close at once,
with no hold:

```
[notice] [discovery] 64810 ordered out with its AX element gone — a close, not a tab switch
```

`holding` is `.notice` when a hold begins and `.debug` when its reason
changes, which a held key does several times a second.
The reason is `standIn(<id>)` (a window of the app is on screen in the
frame, unread), `unsized(<id>)` (a new tab still 0×0) or `orderedOut`
(nothing in the frame yet, the window server still has the tab off
screen, and its AX element still answers). `tab hold ended` follows a pair
or a hold that ran out.

A switch that still logs `window hidden` plus `assignNewWindow` or
`window returned` for the same app was not paired. The shown tab stood
more than 4 points off the tile's last read frame, two windows left or
appeared in that frame, the app called the window that left minimized, or
the hold ran out before the app answered. `tab switch: … frame off the
tile` is a pair whose shown tab had another size, and one
`discovery retile: tab=[…]` follows it.

To count a held key: `discovery retile`, `assignNewWindow` and `FLAP`
should all stay at zero for the app while the tabs cycle.

### A window stayed parked after a workspace switch

The switch's walk found its app busy, so the switch could not reveal it.
The reveal retry asks that app every 100 ms, 15 times. All
`[notice] [lifecycle]`:

```
switch: 1 tile(s) held on ws1, their app did not answer: [16020], retrying their app, repair poll requested
reveal retry: attempt 1 ran 4ms late, pid 812 list read failed in 51ms for [16020]
reveal retry: tile 16020 readable on attempt 2, retiled 230ms after the switch (ran 3ms late, list read 12ms, walk 80ms, retile 40ms)
```

A floater logs `switch: N floater(s) to reveal not readable` and
`reveal retry: <id> readable on attempt N, restored its saved frame`
instead. Other lines:

- `reveal retry: tile <id> listed on attempt N but the walk did not read
  it` — the app answered the retry's read, then failed the walk. It is
  asked again.
- `reveal retry: [ids] still not readable after 15 attempts (… after the
  switch), left to the repair poll, poll requested` — the retry gave up.
  The poll after the transition hold releases a tile
  (`held windows readable again: […] — retiling`) or restores a floater
  (`reveal repair:`) once the app answers.

`ran Nms late` large means something else held the main thread after the
switch. `list read` and `walk` large mean the app's own replies were slow.
A switch over 250 ms also logs `switch: ws<N> took …ms (walk, retile,
focus and rest; park N a-bms, retile c-dms)`. Faster switches log the same
line at debug.

### The wallpaper showed between two workspaces (#101)

The spans in that line are milliseconds from the switch's start. A switch
between two occupied workspaces should retile first and park after:

```
switch: ws4 took 371ms (walk 57ms, retile 169ms, focus and rest 145ms; park 2 227-350ms, retile 58-227ms)
```

A park that ends before the retile does (`park 2 60-183ms, retile
183-349ms`) left the screen bare from the park's end to the retile's end.
Only a switch to a workspace with nothing to show should park first. To
measure what the screen showed, sample the window list during the switch
and look for spans where no app window covers the screen.

### A new window was found late, or got the wrong id

The walk pairs each standard AX window with its CG id
(`AXWindowMatcher`). The id `_AXUIElementGetWindow` names is used when that
window is on screen and free. When it names a real window that is off
screen or already held, the element stays out of the snapshot; it is never
handed another window's id. Only an element whose SPI failed, or named no
window the app has, falls back to the nearest unused on-screen window,
within 64 points of summed origin and size difference. Each of these logs
once while it lasts, `[notice] [discovery]`:

```
AX window unbound: bundle=com.example.App pid=812 wid=4630 reason=idOffScreen frame=(100,80,900,700)
AX window unbound: bundle=com.example.App pid=812 wid=none reason=fallbackTooFar nearest=4611 distance=812 frame=(100,80,900,700)
AX position fallback bound: bundle=com.example.App pid=812 wid=4611 spi=failed distance=4 frame=(100,80,900,700) cg=(100,80,900,704)
```

`reason` is one of:

- `noOnScreenWindow`: the app lists the window, but the window server shows
  nothing of the app. A Cmd-H'd app is skipped and does not log.
- `frameUnreadable`: the window's position or size read failed. It is held
  like an unreadable window.
- `idOffScreen`: the SPI named a real window that is not on screen: not
  shown yet, alpha 0 while it fades in, or on another Space.
- `idTaken`: the SPI named an on-screen window another element already holds.
- `noFallbackCandidate`: the SPI failed and no unused on-screen window is left.
- `fallbackTooFar`: the SPI failed and the nearest unused on-screen window
  is past the limit. `nearest` and `distance` name it.

`spi=` on a fallback line is `failed`, or `<id> (not a window)` when the
SPI named an id the window server does not know for the app.

No event follows when such a window becomes usable. So a new window that
was unbound, or on screen but unreadable, gets up to four quick polls, at
0.25, 0.5, 1 and 2 s gaps (`WindowDiscoveryService.readinessDelays`).
After that it waits for events and the 10 s reconcile. These polls, and
the backoff and budget polls below, carry the `ax-retry` trigger. One that
admits a window of an app with no new-window watch logs `[notice]
[discovery] ax retry pid=<pid>: admitted [<id>], poll (ax-retry, waited
250ms)`; a watched app gets the watch's `admitted` line instead.

An app whose window-list read timed out is skipped until its backoff ends.
A poll is scheduled for then, so its held windows and any window it opened
are read without waiting for the reconcile. One due app is asked per walk,
the one asked longest ago. `AX window-list read FAILED for <bundle>` now
logs for an app with no window on screen too, so an app opening its first
window shows its failure.

The walk also keeps a 500 ms budget. Past it, only apps whose last read
took under 100 ms are asked. The rest are held like a stalled app's, asked
first on the next walk, and a poll follows in a second:

```
AX walk over its 500ms budget: skipped ["com.example.Slow"] — their windows are held, and they are asked first next walk
AX walk within its budget again
```

A new window whose size is not settable floats, and is asked again 0.5, 1.5
and 3.5 s later. So does one whose app declares one fixed size, min equal to
max on both axes (BetterTouchTool's About window, 1015x639), even though AX
calls its size settable. Its line says `(declares one fixed size)`. Hypr+T,
tile rules and maximize refuse it the same way. A new window often reads
no limits for its first 100 ms or so, so one found that fast can still take
one refused pass. The admission retry asks again and floats it where it is,
with no second pass and no "always float" prompt:
`admission recovery: <id> declares one fixed size — floated in place on ws<n> without a retry`. If it became resizable and is still floating, not on the
scratchpad, and not on a disabled monitor, it goes back to tiling through
the next retile. Its `discovery retile:` line names it as `unfloated=[…]`.

```
auto-float window is not resizable: 'Untitled' (4630) com.example.App — re-checked 3 times over 3.5s
auto-float window is not resizable (declares one fixed size): 'About BetterTouchTool' (64832) com.hegenberg.bettertouchtool-setapp — re-checked 3 times over 3.5s
auto-float re-check: 'Untitled' (4630) is resizable now — handing it back to tiling
```

A floater whose size is not settable and that has no title and no close
button is marked as one of its app's pop-ups, such as Outlook's text color
grid (#114). It stays managed: outline and workspace hiding. Hover
does not focus it, because the AX main write and the synthetic click close
it. Hover over it is blocked as for an unmanaged popover, and the refocus
after a click leaves it alone as for any floater on top. A click on it still
records focus. The mark is made at first sight and asked again on the
fixed-size re-checks (0.5, 1 and 2 s later), for any floating reason, Never
tile included. Apps often set a window's title or add its close button a
moment after it opens, and such a window loses the mark. The mark also
clears when the window becomes resizable.

```
auto-float window is not resizable: '' (9354) com.example.App — re-checked 3 times over 3.5s; a pop-up, hover leaves it alone
auto-float excluded app: 9354 is a pop-up, hover leaves it alone
pop-up re-check: 9354 has a title or close button now — hover focuses it again
```

An app's Open or Save panel (AX identifier `open-panel` or `save-panel`)
floats on admission where the app put it, with one `[notice] [discovery]`
line. No line means a title rule decided, or the app was too busy to answer
the identifier read (it then tiles). A floated panel gets no fixed-size
re-check.

```
auto-float open or save panel: 'Open' (5120) com.apple.TextEdit
```

The observer side retries each registration on its own. Every poll asks
again for an app-level add an app refused, and for an observer that could
not be created, up to five tries. A window counts as subscribed only once
its destroy, miniaturize and deminiaturize adds all took; a failure is
retried on later polls, up to five in a row. An app-level add the app
leaves unanswered (`-25204`) ends that pass: the names after it are not
asked, keep their tries and wait a second, and the next pass starts with
`AXWindowCreated`. So an attach line can end with all five still owed and
the next poll takes them together. Running out logs once:

```
AX observer for com.example.App pid=812 has no AXWindowCreated subscription after 5 tries (err -25204) — its new windows wait for a focus event or the reconcile poll
AX observer attach gave up for pid=812 after 5 tries (create err -25211) — reconcile poll covers it
window 4630 AX subscriptions incomplete after 5 tries (destroy err 0, miniaturized err -25207, deminiaturized err 0) — its close or minimize may wait for the reconcile poll
```

### "Why isn't this window managed?" (filtered windows, pop-ups, Quick Look)

Discovery keeps only what `WindowAdmissionFilter` admits: standard windows,
pop-ups (dialogs, alerts, palettes, fixed-size windows of apps that are not
regular), which always float, and Quick Look panels, which always float too.
A resizable standard window on layer 0 tiles even when its app is an
accessory app (BetterTouchTool's settings); `app=notRegular` on a
`pop-up admitted` line for a resizable `AXStandardWindow` is a bug.
Everything else is dropped before it can claim a CG id. Each dropped window
logs once per window id per launch, `[notice] [discovery]`:

```
AX filter dropped: wid=19142 pid=29181 bundle=com.google.Chrome reason=tooSmall role=AXWindow subrole=AXDialog roleDesc=dialog ident=_NS:8 modal=false title='Window' frame=(308,204,52,20) cg=layer0 alpha=1.00 size=52x20
```

`reason` is one of:

- `role`: not an `AXWindow` (a sheet, menu, popover, help tag);
- `subrole`: `AXUnknown` (helper and overlay windows; TextEdit keeps a
  display-sized one) or `AXSiriUIAffordance`;
- `noVisibleWindow`: a pop-up or Quick Look panel with no own CG window on
  screen, or one at alpha 0;
- `tooSmall`: a pop-up under `minimumPopUpSide` (104.5 pt, the smallest
  side the focus marks fit on) on a side: Chrome's and Word's 52x20
  `Window`, Granola's 42x70 call widget;
- `layer`: a pop-up above the layers it may use: 0, 3 or 8 for a regular
  app, 0 for any other;
- `siriAffordance`: the Siri button beside selected text, a 280x168
  `AXDialog` whose only content is a button with the identifier `siri`;
- `modal` or `fullScreen`: a Quick Look panel only.

`cg` is the window's own CG entry with its size, or `none` when it has none
on layer 0, 3 or 8. Minimized windows are skipped before the filter and do
not log.

A pop-up logs its admission once per window id per launch, then its float,
both `[notice] [discovery]`. `app=notRegular` marks an app that is not
regular (About This Mac):

```
pop-up admitted: wid=20540 pid=19026 bundle=local.example subrole=AXDialog modal=true layer=8 frame=(830,217,260,204) — floats
auto-float pop-up: '' (20540) local.example subrole=AXDialog modal=true — floats where its app put it
pop-up gone: 20540 (local.example) — forgotten with its floating state, no ghost
```

When the focused pop-up closes, `[notice] [focus]` says HyprMac left the
keyboard where macOS put it instead of refocusing under the cursor:

```
focused pop-up 20540 gone — focus left to macOS
pop-up closed: following macOS to 20539
```

While a modal pop-up is up, a focus HyprMac asks of another window of the
same app writes nothing to that window, `[notice] [focus]`. `app
activated` means the app was not active and HyprMac activated it, as a
click would, so macOS fronts its dialog. Keyboard focus lands on the
dialog, or does nothing when the dialog has it:

```
focusWithoutRaise(20539) left to macOS: modal 20546 holds pid 19026; app activated
focusInDirection: held by modal 20546 — focusing the modal
focusInDirection: 20539 held by modal 20546, which has the focus — nothing to do
```

Hypr+T on a modal pop-up or a palette logs `float→tile refused up front:
<id> (A modal dialog stays floating until it closes)` or `(This panel stays
above other windows, so it stays floating)` at `[notice] [floating]`.

A window with the Quick Look subrole and a readable id logs its verdict
instead, when the verdict changes, so once per opening while it stays
admitted:

```
quick look panel admitted: wid=812 pid=431 bundle=com.apple.finder cg=layer3 alpha=1.00 frame=(555,238,810,543) — floats
quick look panel not admitted: wid=812 pid=431 bundle=com.apple.finder reason=noVisibleWindow cg=layer3 alpha=0.00 frame=(555,238,810,543)
quick look panel gone: 812 (com.apple.finder) — forgotten with its floating state, no ghost
```

`not admitted` reasons are `modal`, `fullScreen` (native full screen) and
`noVisibleWindow` (no own CG window, alpha 0 as in Quick Look's own
full-screen view, or a layer other than 0 or 3). `gone` means discovery
forgot the panel instead of keeping it as a ghost. An admitted panel also
logs `auto-float quick look preview` at `[debug] [discovery]` (file log
only), and Hypr+T on it logs `float→tile refused: <id> is a quick look
preview` at `[notice] [floating]`.

To learn what a preview reports on a new macOS, open one and read the file
log:

```bash
grep -E 'AX filter dropped|quick look' ~/Library/Logs/HyprMac/com.zachgray.HyprMac.debug.log
```

If the panel shows up as `AX filter dropped` with some other subrole, the
subrole changed; `WindowAdmissionFilter.quickLookSubrole` is the one value
to update.

### Hypr ended early after a Control shortcut (#81)

With Caps Lock as the Hypr key, macOS sends an F18 release when Control
comes up while Caps Lock is still held. `PhysicalKeyMonitor` reads the key
itself and ignores that release (see "Physical Caps Lock read" in
[architecture.md](architecture.md)). When the monitor isn't running, Hypr
ends there and the next arrow is a plain arrow. All `[hotkey]`, `.notice`
unless noted:

```
physical key monitor started
physical key monitor failed to open (0xe00002e2)
physical key monitor stopped — Hypr key is Tab
physical key monitor stopped — keyboard access was revoked
ignoring Hypr release — Caps Lock is still physically held
Caps Lock physically released — ending Hypr
keyboard holding Caps Lock was removed — treating it as released
physical Caps Lock down (held=true)          (.debug, every press)
physical Caps Lock up (held=false)           (.debug, every press)
```

An early end shows as `hypr ↑` right after a Control `flagsChanged`, with
no "ignoring Hypr release" line before it. No "physical key monitor started"
line since launch means the monitor isn't running: the Hypr key isn't Caps
Lock, or the keyboard access check said no. The open failure logs once per
error code; the 5 s health check keeps retrying quietly. The launch line
`Input Monitoring access=granted|denied|unknown` is `.debug` (`[lifecycle]`).

The keyboard access check is ListenEvent, shown in System Settings as Input
Monitoring. macOS answers it from Accessibility: HyprMac never asks for it
and needs no entry in the Input Monitoring list. Confirmed on macOS 27.2.1
with the Debug app. After `tccutil reset ListenEvent
com.zachgray.HyprMac.debug` the check still said granted and the monitor
started. With Accessibility turned off it said denied.

`IOHIDCheckAccess` answers for the calling process, so ask the app, not a
shell (Debug app only):

```sh
/usr/bin/open -n -W --stdout /tmp/hyprmac-im.log \
  '/Applications/HyprMac Debug.app' --args --check-input-monitoring
cat /tmp/hyprmac-im.log   # granted or denied
```

To see the monitor follow Accessibility, turn Accessibility off for the app
and run the check (denied), then turn it back on (granted, and
"physical key monitor started" within 5 s).

### Caps Lock is plain Caps Lock after a wake (#103)

`UserKeyMapping` lives in two places: the system-wide list, and a copy in
each keyboard. Only the copy changes what a key does. A write copies the
list into every keyboard present. A keyboard the system makes later (on
wake, a plug-in, a Bluetooth reconnect) gets no copy, so the list reads
fine while Caps Lock on that keyboard is still Caps Lock. Compare both:

```bash
hidutil property --get UserKeyMapping
hidutil property --matching '{"PrimaryUsagePage":1,"PrimaryUsage":6}' --get UserKeyMapping
```

A keyboard showing `(null)` while the list has Caps Lock (30064771129) →
F18 (30064771181) is the #103 state. HyprMac checks each keyboard after a
wake, an unlock and the session becoming active, and one and four seconds
after a keyboard arrives, and gives the list to a keyboard with `(null)`
only. A keyboard showing its own list (even `()`) was set by someone with
`hidutil --matching` or another tool, and HyprMac leaves it alone. A
system-wide write (install, remove, putting the entry back) would replace
such a list, so HyprMac reads them first and puts each back after the
write. All `[lifecycle]`:

```
keyboard arrived — checking the Caps Lock remap                 (.notice)
keyboard watch started — checking the Caps Lock remap           (.notice)
keyboard <name> (0x…) had no UserKeyMapping, so Caps Lock on it
  was still Caps Lock — gave it the list (N entries)            (.notice)
keyboard <name> (0x…) has no UserKeyMapping and didn't take the
  list; Caps Lock on it is still Caps Lock                      (.error)
could not watch for keyboards arriving (<code>)                 (.error)
kept keyboard <name>'s own UserKeyMapping (N entries)           (.notice)
keyboard <name> (0x…) didn't take its own UserKeyMapping back;
  it has the list until the next check tries again              (.error)
keyboard <name> (0x…) is gone; its own UserKeyMapping went
  with it                                                       (.notice)
keyboard <name> (0x…) had its own UserKeyMapping that HyprMac
  can't read; the write replaced it with the list               (.error)
```

`hidutil list --matching keyboard` maps a RegistryID to a product name.

### Caps Lock went down but Hypr did nothing

The keyboard reader saw the press, but the tap got no F18 for it. Since
the missed-press check (see "Missed Hypr presses" in
[architecture.md](architecture.md)), each such press logs, `.notice`,
`[hotkey]`, at most once per 10 s:

```
hypr miss: Caps Lock went down with no hypr ↓ within 150 ms (miss 1 of this run) —
  secureInput=on holder=SecureTest(96415) tap=enabled tapLastKey=9.10s ago
  mouse hid=up session=up hyprmac=up menuTracking=false lastSyntheticClick=never
  remap=present keyTaps=[SiriNCService(2220) session; Siri(1085) session] front=SecureTest(96415)
secure input notice: SecureTest pid=96415 holds secure input
hypr works again after 2 missed press(es) over 14.6s
```

Read it field by field:

- `secureInput=on holder=…`: another app holds Secure Event Input. Event
  taps get no keys until it lets go. Password fields do this, and some apps
  leave it on. The notice names the app. `ioreg -l -w 0 | grep
  SecureInputPID` names it from a shell too.
- `tap=DISABLED`: the tap was off with no disable event. HyprMac turns it
  back on and logs `missed Hypr press found event tap disabled`.
- `tapLastKey`: when the tap last saw any key. If it's old while the user
  was typing, the tap got nothing at all.
- `mouse hid/session`: the window server's left button state. `hyprmac` is
  HyprMac's own mouse-down state. None of them gates the Hypr path; they
  are there to spot a stuck press.
- `lastSyntheticClick`: HyprMac's last `focusViaSyntheticClick`. It posts
  to the app's pid, so it never shows in the button state or in HyprMac's
  mouse monitors.
- `remap=missing|unreadable` or `keyboardsWithoutRemap=[…]`: the Caps
  Lock → F18 entry is gone. HyprMac puts it back at once (see #103 above).
- `keyTaps`: other apps' active taps that take key downs. One of them can
  drop keys before HyprMac's tap. `hid` ones run before HyprMac's session
  tap; ` off` means macOS turned that tap off. Granola's `DictationUtils`
  holds an active `hid` tap during meetings. All three misses of
  2026-11-30 with it present came while Universal Control had the keyboard
  (below), so nothing yet says it drops F18.
- `front=Universal Control(<pid>)`: the keyboard is with Universal
  Control. See "Keys go nowhere after Universal Control".

Checked on the hub (macOS 15.8, 2026-11-30): with secure input held by a
test app, front or not, a session tap saw 0 of the posted F18 events and
the app got all of them. A `focusViaSyntheticClick`, even a down with no
up, left the window server's button state up and the tap still saw F18.

Debug builds take a stand-in keyboard press for live checks on a Mac nobody
types on. HyprMac then logs `debug: stand-in physical Caps Lock down`:

```bash
# Swift: DistributedNotificationCenter.default().postNotificationName(
#   .init("com.zachgray.HyprMac.debug.capsLockPressed"), object: nil, userInfo: nil, deliverImmediately: true)
```

### Keys go nowhere after Universal Control

The pointer came back from an iPad or another Mac, hover still moved the dim,
but typing went nowhere and Hypr presses missed until a click. The
`hypr miss` line said `front=Universal Control(<pid>)` and `tapLastKey` was
old: no key reached the tap at all.

It happens only after a click on the other device. A pointer that goes over
and comes back with no click there never takes the keyboard.

What Universal Control does (bundle id `com.apple.universalcontrol`), from
its own log on a MacBook, 54 keyboard trips over 2026-11-29 and 30:

1. A click on the other device moves the keyboard there (`FocusMove
   pointer=false keyFocus=true`). It filters this Mac's keyboard at the HID
   level (`set masks: filter=20848`) and makes itself the front app
   (`SetFrontProcess`).
2. When the pointer comes back (`Move Target to Local`), it lets the pointer
   go but keeps the keyboard (`filter=8`).
3. The keyboard comes back only with a real click on this Mac: `local button
   click, processing keyfocus change`, then `Move Target to IDS …, keyboard
   true` and `filter=0`. That was 53 of 53 hand-backs; the 54th trip ended in
   a disconnect. No timeout: one waited 55 s after the pointer came back. A
   key press goes to the other device, and a pointer move does nothing.
4. `Skipping key focus activation (no longer front-most)` only means another
   app took the front before that click. It changes nothing: the keys stay
   away either way. HyprMac's own `focusViaSyntheticClick` (posted to the
   app's pid) never counted as the click.

The 1.1 s hand-back an earlier fix waited for was a disconnect: the iPad
dropped 1.10 s after the pointer came back, and `Re-activating key focus
appearance` is what Universal Control logs then.

It publishes where the keys and pointer are on the notify key
`user.uid.<uid>.com.apple.universalcontrol.inputstate`: `0x1` keyboard away,
`0x2` pointer away. So `0x3` after a click there, `0x1` once the pointer is
back, `0x0` after the click here, and `0x2` for a visit with no click.

HyprMac watches that key (`UniversalControlHold`). Until it has published
anything in a run, Universal Control being the front app stands in for bit
`0x1`. While the keyboard is away:

- hover keeps the dim, the border and the focus record on the window under
  the pointer, and leaves the front app alone. Fronting a window would only
  make it look ready for keys that go to the other device;
- the user's click here hands the keyboard back and lands as usual, with no
  synthetic click from HyprMac on top of it;
- a hand-back with no click here (a disconnect) fronts the window under
  the pointer 0.15 s later, unless a keyboard action ran in that moment or
  hover fronted a window itself since.
  Universal Control fronts the app it took the keys from on its way out,
  and that activation can pull the record away first.

Log lines, `.notice`, `[focus]`:

```
Universal Control has the keyboard (a click on the other device); hover keeps the dim on the window under the pointer and leaves the front app
Universal Control: pointer back on this Mac; the keyboard stays on the other device until a click here
Universal Control handed the keyboard back, 3.06s after the pointer came back; front com.stablyai.orca pid=11209, by a click here
Universal Control: a click here took the keyboard; it lands as usual
Universal Control: no click; fronting the window under the pointer (hover picked 52676)
```

At `.debug`: `ffm <id>: front switch waits for Universal Control` for each
hover pick, and `Universal Control input state <old> -> <new>`.

To read Universal Control's side on the Mac it happened on:

```bash
/usr/bin/log show --last 1h --style compact --predicate 'process == "UniversalControl" AND
  (eventMessage CONTAINS[c] "keyfocus" OR eventMessage CONTAINS[c] "key focus" OR
   eventMessage CONTAINS "Move Target" OR eventMessage CONTAINS "inputstate" OR
   eventMessage CONTAINS "SetFrontProcess")'
notifyutil -g user.uid.$(id -u).com.apple.universalcontrol.inputstate   # read-only
```

Debug builds take a stand-in for live checks on a Mac with no iPad. Post the
distributed notification `com.zachgray.HyprMac.debug.universalControlStandIn`
with userInfo `bundleID` (an app that plays Universal Control as the front
app; empty ends it) and `inputStateName` (a notify key read in place of
Universal Control's; empty puts its own back). Then drive the test key with
`notifyutil -s <key> 3 -p <key>`. HyprMac logs `debug: Universal Control
stand-in = <id>` and `debug: Universal Control input state read from <key>`.
The stand-in proves HyprMac's side only; Universal Control's keyboard filter
needs an iPad.

Checked on the hub (macOS 15.8, 2026-11-30) with a windowless stand-in app
as the front app and the test key driven by `notifyutil`: with the key at
`0x1`, hover moved the dim from tile A to tile B and the stand-in stayed
front. A title-bar click on B with the key going to `0` fronted B through
the click alone, with no HyprMac focus after it. The key going to `0` with
no click fronted the tile under the pointer 0.22 s later. A `0x2` visit
held nothing. With only the front app as the signal, a stand-in handing the
front back with no click left B front once.

`focusWithoutRaise(<id>) activate dropped` at `.debug` is not this. It shows
after nearly every hover focus to an inactive app: about 2,000 times in
that MacBook's day, and focus went through on almost all of them. HyprMac is a background app, so macOS 14 and later treat its
`NSRunningApplication.activate` as a request that the active app has to
yield to, and drop it. The SkyLight front-process call and the synthetic
click are what move focus; the line only says `activate()` did nothing on
its own.

### HyprMac quit right after launch

A copy that starts while another is running quits before it starts anything,
with exit code 0 and one `.notice` under `lifecycle`:

```
HyprMac is already running (com.zachgray.HyprMac, pid 4321); this copy (com.zachgray.HyprMac.debug) is quitting
```

The release and the Debug app count as the same app here, so a Debug launch
quits this way while the release is running, and the other way round. Quit
the running copy first. `/usr/bin/open` still exits 0 and prints nothing, so
check the log, or that the new pid is still there after 3 s:

```sh
/usr/bin/log show --last 1m --predicate \
  'subsystem BEGINSWITH "com.zachgray.HyprMac" AND eventMessage CONTAINS "already running"'
```

It first waits up to 3 s for the other copy to finish quitting, so the process
can be seen for that long. `single-instance lock unavailable at <path>;
running without it` means the lock file could not be used and the copy runs
unguarded. To see who holds the lock:

```sh
cat ~/Library/Application\ Support/HyprMac/instance.lock     # bundle id and pid
lsof ~/Library/Application\ Support/HyprMac/instance.lock    # the process itself
```

The text in the file is what the holder wrote when it started. It stays after
the holder quits, so trust it only while `lsof` shows a process. If the line
says `another copy of HyprMac is running` with no name, the holder had not
written it yet. See "Single instance" in `docs/architecture.md`.

### Settings opened at login (#135)

No code in a launch opens Settings, and a stand-in app with the same scenes
stayed closed on macOS 15 and 27, with a simulated login-item launch too.
Without a click in HyprMac, only a reopen opens it
(`applicationShouldHandleReopen`). macOS sends one when a second launch request reaches a copy that is running or still
starting. Two requests at login therefore open Settings with nobody asking.
Things that can send the second one:

- Show in Dock is on, so macOS puts HyprMac on its list of apps to reopen at
  login, and Launch at login starts it too. With Show in Dock off it isn't on
  that list.
- the Nix launchd agent and Launch at login are both on (`docs/nix.md`)
- another tool or script opens HyprMac at login

None of these has been watched on a real login yet. Each reopen logs a
`.notice` under `lifecycle`:

```
reopen: opening Settings, 0.0 s after launch, launched as a login item, sent by loginwindow (pid 412)
```

Read it after the login:

```sh
/usr/bin/log show --last 10m --predicate \
  'subsystem BEGINSWITH "com.zachgray.HyprMac" AND eventMessage BEGINSWITH "reopen:"'
```

A small age means the two requests came together. The sender is who asked; a
short-lived one such as `open` reads `pid <n>, name unknown`. No line at all
means the window came some other way.

## Retile churn / full-screen flicker

Symptom: two tiled windows, one keeps snapping full-screen and back
every ~1 s while the other stays put; dimming redraws with each snap.
Mechanism: a window marked gone→hidden promotes its sibling's node, which
retiles to the full rect; the next healthy cycle returns it and retiles
back. An app whose main thread stalls does not cause this: windows
the window server still shows are held in place (`holding N unreadable
window(s)`, see "A window vanished for a poll"). Notice-tier evidence chain (all `category: discovery`):

- `AX window-list read FAILED for <bundle>` / `AX window-list read recovered
  for <bundle> after N failed cycle(s)` — the root cause, logged on outage
  edges only.
- `AX frame read FAILED for N window(s) of <bundle>` — per-window
  variant of the same failure.
- `AX window list answered but N element(s) did not: bundle=… listed=…
  onScreen=… roleErrors=[…] — holding […]` — the list read worked but an
  element's role (or its id and frame) did not; the app's unread on-screen
  windows stay held. Logged once per episode.
- `window hidden: <id> (<bundle>)` / `window returned` — the
  discovery transitions.
- `FLAP: '<title>' (<id>) returned <ms>ms after vanishing` — a return within
  5 s of vanishing, i.e. almost certainly not a real minimize.
- `discovery retile: new=[...] gone=[...] returned=[...] drift=[...] unfloated=[...]` — one line per
  discovery-driven re-layout naming its cause. Only the causes that apply are printed.

Pull with:

```bash
/usr/bin/log show --predicate 'subsystem == "com.zachgray.HyprMac" AND category == "discovery"' --last 10m --info
```

## Where the logs come from

- `WindowManager` lifecycle — `category: lifecycle`.
- Action dispatch and routing — `category: orchestration`.
- Focus transitions — `category: focus`.
- Tile mutations and drag decisions — `category: tiling`. Swap refusals are in `orchestration`.
- Workspace switches and moves — `category: workspace`.
- Discovery diff results — `category: discovery`.
- Hover and clicks — `category: mouse`.
- The event tap and Hypr key — `category: hotkey`.
- Floating window operations — `category: floating`.
- Border and error feedback — `category: border`.
- Suppression registry decisions — `category: state`.
- Config load/save — `category: config`.
- `state.json` and layout snapshots — `category: persistence` and `lifecycle`.

`grep -rn 'hyprLog(.notice\|hyprLog(.warning\|hyprLog(.error\|hyprLog(.fault' HyprMac/`
gives an index of diagnostic-tier sites. It misses a level chosen at run time.

## Admission topology recovery

Smart insertion tries the alternate axis when the preferred aspect-ratio split
cannot satisfy both windows. If an automatic retry starts from an empty live key
and its first write learns constraints that ratio adjustment cannot resolve, it
gets one private topology rebuild using that evidence: `admission topology
recovery: ids=…`, then `admission topology recovery accepted` if the rebuilt
layout passes normal verified readback. Otherwise the usual rollback runs.
Ordinary retiles, explicit insertion, drag, incumbent trees, saved split
directions, hidden windows, disabled windows and scratchpad layouts do not use
this rebuild.

## Layout fit re-ask

The re-ask runs only at the parked dead end. A background pass whose
candidate was refused, whose adjusted pass cannot resolve or is refused
too, and whose originals are parked has no rollback. It asks `LayoutFit`
again about the tree it judged first. By then the refusals have taught
their floors. The re-ask logs one `layout fit:` line with `source=reask`.
When its verdict fits or reshapes, one later pass writes it, inside the
same pass budget, and a notice follows:

```
layout fit re-ask accepted: ws=<n> key=sid<screenID>
```

No notice means the later pass was refused. A `.debug` line says when the
re-ask would only repeat the candidate or the adjusted layout:

```
layout fit re-ask: ws=<n> key=sid<screenID> — a layout already written, nothing new to write
```

A `refused` re-ask, and a `cannotFit` that drops only newcomers, writes
nothing. A `cannotFit` that drops an incumbent writes the rest in a
retile, a reveal or a visible restore.

When the refused pass's originals are parked, or more than the slack off
screen, the parked follow-up runs after that. It judges with no bypass
and may write one later pass:

```
layout fit parked follow-up accepted: ws=<n> key=sid<screenID>
layout fit: ws=<n> key=sid<screenID> source=parkedFollowUp verdict=cannotFit drop=[<id>] kept=[<id>, …] floors=[…] — the originals are parked and these tiles overlap
layout fit: ws=<n> key=sid<screenID> source=parkedFollowUp — the floors fit, nothing dropped for an overlap
```

The first means its re-ask was accepted. The second means the follow-up
could not write a fitting layout, no shape holds the evidence floors, and
the tiles on screen overlapped, so it left the fewest out. They float in
place with `cause=fitDrop`. The third is `.debug`: the floors fit, so an
overlap came from a tile that landed in the wrong spot, and the pass
ends degraded as in next. It acts only when the attempt learned a size
conflict and did not end on a timeout.

Each layout attempt logs one `.debug` line:

```
layout attempt: ws=<n> key=sid<screenID> source=<source> preShape=<true|false> gen=<n>
layout fit drops [<id>, …] outlived their attempt — cleared
```

`preShape=true` is a pass that keeps next's pre-shape: a user action
(`toggleSplit`, `resize`, `swap`, `swapUndo`, `floatToTile`,
`maximizeFill`) or the sole-window transfer. Such a pass logs no `layout
fit:` line and never reaches the re-ask or the parked follow-up. The
second line is a `.fault`: an attempt started with drops a past attempt
never routed. It is a bug, and Debug builds stop on it.

A move onto a workspace runs as in 67cf0c6, and its passes go through the
automatic gate. When its outlook refuses, it logs `workspace <n> can't fit
<id> on <screen> — rejected move`. When the retest on a visible
destination is refused, it logs `moveToWorkspace(<n>): revalidation refused
incoming=<id> — <id> stays on ws<m>`. Both beep and shake ("Won't fit on
workspace <n>").

The re-ask never runs for a pass that keeps the pre-shape, or for a retest
(`minima revalidation attempt:`). A retest whose rollback is refused still
goes to the parked follow-up, with its bypass lifted.

A refused rollback can still end degraded with tiles overlapping. That
happens for a pass that keeps the pre-shape, as in next. It also happens
when the follow-up's write is refused or the budget has run out and the
pass may not drop (a scratchpad, the end of a maximize, the retile after
a removal). With none of the lines above, the outcome stays degraded and
the next retile lays the key out again.
