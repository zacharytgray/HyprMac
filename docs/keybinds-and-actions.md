# Keybinds and actions

Keybinds map a key chord to an `Action`. The `Action` enum is the
protocol between `HotkeyManager` (which produces values) and
`ActionDispatcher` (which applies them). This document is the
reference for the wire format and the schema-stability contract.

## Action enum

```swift
enum Action: Equatable {
    case focusDirection(Direction)
    case swapDirection(Direction)
    case switchWorkspace(Int)
    case moveToWorkspace(Int)
    case moveToWorkspaceAndFollow(Int)
    case moveWindowToMonitor(Direction)
    case focusMonitor(Direction)
    case toggleFloating
    case toggleSplit
    case showKeybinds
    case showWorkspaceOverview
    case launchApp(bundleID: String)
    case focusMenuBar
    case focusFloating
    case moveToNextEmptyWorkspace
    case toggleMaximize
    case closeWindow
    case cycleWorkspace(Int)
    case cycleWindowFocus(Int)
    case resizeDirection(Direction)
    case toggleScratchpad
    case moveToScratchpad
    case toggleCustomScratchpad(Int)
    case toggleTiling
    case runCommand(label: String, command: String)
    case saveLayout
    case restoreLayout
    case retileAll
    case showWindowRules
    case toggleWorkspaceFloating
}
```

`Direction` is `enum Direction: String, Codable { left, right, up, down }`.

`cycleWorkspace(Int)` takes `+1` (next occupied workspace on the
current monitor) or `-1` (previous). The keybind and the action link step
on the monitor under the cursor, through the workspaces homed there that
hold a window (hidden ones count), and wrap at both ends. The trackpad
swipe (Settings → Mouse) is not a cycle: a flick switches to the
neighboring card in the overview's order, and a slower swipe opens the
overview and picks from all ten workspaces (see `docs/architecture.md`). `moveWindowToMonitor` honors all
four directions: it moves the focused window to the visible workspace of
the nearest enabled monitor that lies wholly in that direction, left and
right for side-by-side arrangements, up and down for stacked ones. The
pick is `WorkspaceOrchestrator.nearestScreenIndex`, a pure function over
`NSScreen.frame` rectangles: nearest along the axis wins, a tie goes to
the monitor sharing the most extent with the source on the cross axis.
Nothing that way beeps and flashes. Defaults are Hypr+Ctrl+arrow. It
ignores key autorepeat, as do `swapDirection`, `moveToWorkspace`,
`moveToWorkspaceAndFollow`, `toggleFloating`, `toggleSplit` and
`toggleWorkspaceFloating`: holding the chord does it once. `focusDirection`, `cycleWindowFocus`, `focusMonitor` and
`resizeDirection` still repeat. The case was repurposed from the old workspace-to-monitor move, which static
anchoring made a permanent no-op; its wire key is unchanged (see below).

`focusDirection(Direction)` picks the nearest window that way on any visible
screen, so it crosses monitors. It asks no app: the candidates are
`stateCache.cachedWindows` plus the visible trees' own objects, less floaters,
hidden windows and held windows (only the layer's members while the
scratchpad is up). One window-list read drops the ones no longer on screen.
Each is judged by its intended rect, so a maximized window keeps its tile's
place, else by the window list's frame (`DirectionalGeometry.frame`). Only a
window the list can't size is asked for its AX frame. It used to walk every
app first, which cost 41–67 ms a press on the MacBook (Debug).

A display with tiling off (Settings → Monitors, `disabledMonitors`) has no
workspace, and every window on it floats. It still counts as one candidate:
the window focus enters it on, judged by the display's visible frame
(`DirectionalGeometry.withUntiledDisplays`). That window is the one focused
there last, while it is still on screen there, else the frontmost
(`DirectionalGeometry.entryWindow`). A focused window on such a display is
judged by that frame too, so Hypr+Right from it lands on the nearest tile of
the display to its right. Floaters on a tiled display stay out, and while the
scratchpad is up the pick is unchanged. A display with tiling off has no tree,
so the candidate collection skips it instead of asking `workspaceForScreen`,
which logged a warning, re-ran `initializeMonitors` and fell back to
workspace 1 on every press.

The window an action applies to (`FocusResolver.currentFocusedWindow`) and
the bare Hypr repair (`ensureFocus`) are scoped to the cursor's workspace. With
the cursor on a display with tiling off, what that display shows stands in for
it (`FocusResolution.resolveOnUntiledDisplay`). The border, the last focused or
the AX focused window counts when that display shows it, or by the rule a
tiled display uses: a visible floater anywhere, a Cmd-Tab that still holds.
So a floater Cmd-Tab brought forward on another display with tiling off stays
the one Hypr+W closes. Then the one focused there last, else the frontmost. A
display that shows nothing resolves nothing. The tiles of another display
never count there, which the workspace 1 fallback used to allow.
`cycleWorkspace` from such a display beeps and shakes the focused window
there, or flashes at the cursor when it shows none: no workspace has its home
there.
The layout keys on a floater there ask for no workspace either
(`tilingContext` gives nil): `toggleMaximize` refuses as it always has
(`canFill`), and `toggleFloating`, `toggleSplit` and `cycleWindowFocus` do
nothing.

`focusMonitor(Direction)` (issue #131) moves focus to the nearest display that
way, tiling on or off. The neighbor is the one `moveWindowToMonitor` picks
(`WorkspaceOrchestrator.nearestScreenIndex`), with displays that have tiling
off included. It counts from the display under the cursor, so an empty display
it just went to is where the next press starts. It lands on the window focused
there last, while it is still on screen there, else the frontmost, tiled or
floating (`DirectionalGeometry.entryWindow`). `FocusStateController.recentIDs`
holds the last 32 focused windows for that. A tile under a maximized window
doesn't count. It lands like `focusDirection` (`landKeyboardFocus`: border, app
focus, cursor warp) and glides as a traversal. A display with no window takes
the cursor the way a switch to an empty workspace does
(`WorkspaceOrchestrator.landOnEmptyScreen`): the cursor goes to the middle of
its visible frame and the focus marks go, the Hypr-held brackets included.
Nothing that way beeps and shakes the focused window on the cursor's display,
or flashes at the cursor when it has none ("No monitor to the left"). While the scratchpad is up it puts
the layer away first, like a workspace switch. Defaults are Hypr+Shift+[ for
left and Hypr+Shift+] for right; up and down have no default. An existing config
gets the two defaults once, on free chords (see Default keybinds). No
`ConfigMigration` step is involved.

```json
{"action":{"focusMonitor":{"_0":"left"}},"keyCode":33,"modifiers":3}
```

`cycleWindowFocus(Int)` (issue #124) takes `+1` (Focus Next Window) or `-1`
(Focus Previous Window). It walks the tiles of the focused window's tree, or
of the tree on the screen under the cursor, clockwise for next and
counterclockwise for previous, and wraps at the ends. The order is
`ActionDispatcher.clockwiseOrder`: the angle of each tile's center around the
center of the tiles' bounding box, starting from the top-left tile (top edge
first, then left edge). Equal angles go by window id. The rects are the
tree's intended rects (`knownFrame`), so a maximized window keeps its tile's
place. The tree's leaf order is not used: a new window splits the focused
tile, so leaf order can run counterclockwise on screen (top left, bottom left,
right in the 2026-11-30 hub check). The candidates are
`swapCandidates`: floaters, hidden windows and held windows are out, and while
the scratchpad is up the layer's members are the cycle. From a focused floater
next enters at the first tile and previous at the last
(`ActionDispatcher.cycleTarget`). One tile or none is a no-op. It lands like
`focusDirection` (`landKeyboardFocus`: border, app focus, cursor warp), and glides
as a traversal. The defaults are Hypr+] for next and Hypr+[ for previous.
An existing config gets them once, on free chords (see Default keybinds). The decoder keeps only the sign of a
hand-edited step, so `0` or `3` reads as `+1`. Don't confuse it with
`FloatingWindowController.cycleFocus`, which is `focusFloating`.

## Maximize, dedicated workspace and workspace 10

`toggleMaximize` defaults to Hypr+F and encodes as `{"toggleMaximize":{}}`. It
is unavailable while paused or while the scratchpad is up, and ignores keyboard
autorepeat. See "Maximize" in `docs/tiling-algorithm.md`.

`moveToNextEmptyWorkspace` encodes as `{"moveToNextEmptyWorkspace":{}}`. It has
had no default chord since config v2, when `ConfigMigration` moved Hypr+F to
`toggleMaximize` for anyone still on the old default. It stays bindable, and
its link still works. A chord on it set after v2 is left alone, which is why
that migration is gated on the saved `version`. `focusFloating` defaults to
Hypr+Shift+T. `moveToNextEmptyWorkspace` is unavailable while paused and
ignores keyboard autorepeat. It selects the actual AX-focused managed window,
not the cursor's monitor, and moves it to the next empty workspace anchored to
its physical display. See `docs/architecture.md` for eligibility and failure behavior.

Regular workspace IDs are 1–10. The physical 0 key maps to ID 10:
Hypr+0 switches, and Hypr+Shift+0 sends. Their wire values remain
`{"switchDesktop":{"_0":10}}` and `{"moveToDesktop":{"_0":10}}`.
Internal workspace 0 still means the main scratchpad (`ScratchpadID.main`). No
workspace renumbering or schema migration is involved.

`mergeNewDefaults` first runs the legacy Shift+T Toggle Float migration, then
the narrow F-to-Shift+T Cycle Floating migration. The latter requires one exact
old default, an unambiguous F chord, a free Shift+T chord, and no saved dedicated
workspace action. Default injection then fills free chords for missing actions.
Custom and conflicting bindings survive unchanged. Startup/reload migration is
idempotent and is persisted on the next normal settings save; no schema-version
flag is added. An explicitly chosen binding identical to a legacy default cannot
be distinguished from that default.

## Move and follow

`moveToWorkspaceAndFollow(N)` moves the focused window to workspace N and
switches there with that window focused. It defaults to Hypr+Ctrl+Shift+1–9,
and Hypr+Ctrl+Shift+0 for workspace 10. No offered Hypr key is Control or
Shift, so the chord works under all of them.

Hypr+Shift+N (`moveToWorkspace`) does the same while
`followWindowToWorkspace` is on, the default (Settings → Workspaces →
Sending windows). `ActionDispatcher` reads it at each move, so a
`hyprmac://action/moveToWorkspace` link obeys it too. Off, the move is
silent: it follows only when the destination is already showing on another
monitor. Hypr+Ctrl+Shift+N follows either way.

It encodes under its own key, `{"moveToWorkspaceAndFollow":{"_0":N}}`,
with the same payload as `moveToDesktop`. The key is frozen like the others.

`WorkspaceOrchestrator.moveToWorkspace(N, follow: true)` runs the same checks
as the silent move and never switches when the move does not happen: a
refusal beeps and shakes, and no focused window or a window already on N
does nothing. Both moves ignore a number outside 1–10 with a beep; a hand
edit is the only way to get one. After that:

- **Destination showing on another monitor:** the same as the silent move.
  The window is placed there, focused, and the cursor follows. No switch HUD.
- **Destination hidden:** the window leaves the source tree without a
  relayout and is not parked. `switchWorkspace(N, preferredWindowID:)` then
  hides the old workspace on the destination's monitor, lays out every
  visible workspace in one pass, and focuses the moved window. When the
  destination is on the source's monitor, the source is hidden as it
  stood. When it is on the other monitor, the source stays up and closes
  the gap in that same pass.
- **Floaters and Quick Look previews** stay floating, except a floater
  coming off a disabled monitor, which tiles as it does with the silent
  move. A floater bound for the other monitor is carried there first.

The cursor goes to where the window is going: its slot in the destination
tree, else the frame a floater was carried to, else its live frame. It
takes the first of those that lies on the destination screen, and falls
back to the middle of that screen. A `follow warp:` line at `.notice` says
which one it used. The live frame can still read the
source screen when the first layout attempt fails, and `ensureFocus` picks
from the screen under the cursor. So a follow that trusted it handed the
next Hypr press to a tile on the wrong monitor. The silent move's follow to
a showing workspace, and a window picked in the overview, use the same rule.

`mergeNewDefaults` injects the ten binds onto free chords only. A chord the
user already bound keeps the user's bind; that number then has no follow bind
until the user adds one in Settings, and the skip logs at `.notice`. A follow
action the user already bound to another chord is not injected again.

Downgrade: a build with per-keybind tolerance (v0.12.0 and later) that
reads a config holding these binds drops only them, then its next save
writes the file without them. This build re-injects the defaults on its
next launch; a customized follow chord is lost. A build older than v0.12.0
resets the whole config instead, as "Per-element tolerance" describes. No `ConfigMigration` step is involved, as with
`runCommand`, `moveToNextEmptyWorkspace`, `saveLayout` and `restoreLayout`.

## Save and restore layout

`saveLayout` and `restoreLayout` default to Hypr+Ctrl+S and Hypr+Ctrl+R
and encode as `{"saveLayout":{}}` and `{"restoreLayout":{}}`. Neither
chord is used by another default (`testEveryDefaultUsesUniqueChord`).
`mergeNewDefaults` injects each one only onto a free chord, so a user
who already bound Hypr+Ctrl+S or Hypr+Ctrl+R keeps that bind and can
bind the layout action by hand. Both actions are dropped, with a beep,
while a display transition is settling (`ActionPolicy.isDroppedMidDisplayTransition`).
The workspace actions are dropped the same way.
The launch toggle is `restoreLayoutOnLaunch` in `config.json`, off by
default. What save and restore do is in `docs/architecture.md`
("Layout persistence").

Downgrade risk: a build older than per-keybind tolerance that shares
`config.json` over iCloud fails the whole decode on the unknown
`saveLayout` key and falls back to defaults, as described under
"Per-element tolerance" below. That is not fixable from this side.
Keep every machine sharing a config on a tolerant build.

## Retile all spaces

`retileAll` defaults to Hypr+R and encodes as `{"retileAll":{}}`.
It runs the same pass as the menu bar's "Retile all spaces": it hides the
scratchpad, redistributes every window, and applies window rules (below).
It ignores key autorepeat, is unavailable while tiling is paused, and is
dropped, with a beep, while a display transition is settling.
`mergeNewDefaults` injects it only onto a free chord. No `ConfigMigration` step is involved.

```json
{"retileAll":{}}
{"action":{"retileAll":{}},"keyCode":15,"modifiers":1}
```

## Workspace floating mode

`toggleWorkspaceFloating` defaults to Hypr+L and encodes as
`{"toggleWorkspaceFloating":{}}`. It acts on the workspace showing on the
display under the cursor, like Hypr+Tab.

```json
{"toggleWorkspaceFloating":{}}
{"action":{"toggleWorkspaceFloating":{}},"keyCode":37,"modifiers":1}
```

- **Floating.** Every window on the workspace floats where it stands: no
  frame is written, nothing is centered. A maximized tile goes back to its
  slot first. From then on, any window that reaches the workspace tiled
  floats too: a new window, one back from minimize or Cmd-H, one moved or
  dragged in. Hypr+Shift+N onto it, or `moveToNextEmptyWorkspace` when it
  is the next empty one, carries the window over as a floater at its size,
  on the destination's display even when that workspace is hidden. Windows
  that open there together all stay: the per-display tile cap sends none on.
  A tile dragged onto it from another monitor shows no slot and floats where
  it is dropped. Only a real move counts: a click, a text selection or a
  resize that ends over it leaves the window where it was. Floating a tile
  also takes it out of the tiling set, so tiling again later treats it as a
  newcomer. Hypr+T on a window there is refused with the red shake ("Every
  window floats on this workspace"). The workspace stays floating when you
  switch away and back, and across display changes, sleep and pause.
- **Tiled.** Pressing it again retiles that workspace fresh, picking the
  windows the way Retile All does: every listed floater on it tiles, except
  pop-ups, Open and Save panels, windows whose size can't be set, and
  windows a float rule or Never tile covers. A window floated by hand with
  Hypr+T tiles, as it does on Retile All (its hand choice is kept, as
  there). A window that doesn't fit floats in place through the admission
  recovery, as on any pass. A window that was hidden at the time keeps its
  float and comes back floating, as with Retile All.
- **Memory only.** The mode is never saved and has no Settings row. A
  relaunch tiles every workspace. An update relaunch writes the windows
  that would tile again as tiles still to place on their workspace, hidden
  workspaces included, so they come back tiled there; what floats on its
  own stays a floater. Retile All
  (Hypr+R, or the menu bar) turns the mode off on every workspace before
  its pass. A layout restore (Hypr+Ctrl+R, a new display set settling, the
  launch restore) turns it off on each workspace the snapshot lays out,
  before it matches windows, so the saved layout is what you get. A window
  the mode let go that the snapshot places nowhere is tiled by a fresh pass.
- **Refused.** On a display with tiling off (Settings → Monitors), or while
  a scratchpad is up, it does nothing but beep and shake. While tiling is
  paused it does nothing, like every key but pause and the two overlays. It
  is dropped with a beep while a display transition is settling.

Each press shows the switch HUD: the workspace's name, or "WORKSPACE 3",
over "Floating" or "Tiled". The pass that floats the stragglers is
`FloatingWindowController.floatStrays`, run by `tileAllVisibleSpaces`
before each visible workspace's pass; the picks are pure functions in
`WorkspaceFloatMode`. `mergeNewDefaults` injects Hypr+L only onto a free
chord, and no `ConfigMigration` step is involved.

## Window rules

`windowRules` in `config.json` pins an app to a workspace, to the main
scratchpad with `"workspace": 0`, or to a custom scratchpad with its ID (101
and up, see "Custom scratchpads (config)"). That number is the app's one home
(`WindowRule.home`). Settings → Workspaces → "Pin apps" and the scratchpad
cards edit it, one rule per app:

```
"windowRules": [
  { "bundleID": "com.apple.Terminal", "workspace": 2 }
]
```

- **Scratchpad pins.** A new window joins the scratchpad and brings it up
  (`ScratchpadController.adoptPinned`). At launch and on Retile All, the app's
  open windows park in it with the layer down, so it fills again after a
  restart. A build without this option reads `0` as a pin to nothing.
- **New windows.** `ActionDispatcher.assignNewWindows` uses the pin as the
  preferred workspace instead of the one visible where the window opened.
  A pin also wins over opening an app's first window on the monitor under
  the pointer (see the initial assignment paragraphs under "Forced
  insertion" in `docs/tiling-algorithm.md`).
  A full pinned workspace spills onward, like any admission. If the pin
  sent the window somewhere else, HyprMac switches to that workspace and
  focuses the window afterwards, the Hyprland default. With several such
  windows in one pass it follows the focused one.
- **Reopened windows.** Some apps (Mail, Teams, Mimestream, Slack) reuse a
  closed window's id, so discovery reports the reopen as a return of the
  ghost. When a verified close comes back on screen while its recorded
  workspace is hidden, discovery drifts it onto the visible workspace,
  floating or tiled, and
  marks it (`WindowChanges.reopenedOntoHiddenWorkspace`). For a pinned app
  that drift is dropped and the window goes through `assignNewWindows` like
  a new window: its pin, the same spill and the same follow. A scratchpad
  pin adopts it. The log reads `window rule: <bundle> (<id>) reopened,
  pinned to ws<N>`. Any other return keeps its workspace, including a
  reopen or flap on its own visible workspace. An unpinned app's reopen
  still drifts to the visible workspace.
- **Never tile apps, and windows a float rule covers.** They stay floating
  and still go to their pin.
  `WorkspaceOrchestrator.placePinnedFloater` carries the floater to the
  workspace's display, and parks it with that frame saved when the
  workspace is hidden. A reopened one starts from the frame it reopened at,
  not one its ghost saved before the close.
- **Retile All.** `WindowPlacement.startupPlacement` gives pinned windows
  their own batches ahead of the screen batches, so they claim their
  workspace first. Pinned floaters move too. Hidden windows and scratchpad
  members keep their workspace. Startup and a Maximum splits change run
  the same pass.
- **Skipped:** Quick Look previews (they belong to whichever app opened
  them), windows on a disabled monitor, a rule naming a number that is
  neither a workspace (1–10) nor a scratchpad, and windows that come back from a minimize, Cmd-H or an unreadable
  hold (they keep their workspace). A new pinned window that
  finds every workspace full stays on the one where it opened.

Between those moments a pin is not a tether: a window moved elsewhere
stays there until the next Retile All. The array decodes per element,
like `keybinds`: a malformed rule is logged and dropped, and an
unreadable `windowRules` value costs only the rules.

Downgrade: an older build sharing `config.json` over iCloud ignores
`windowRules` and writes the file without it on its next save, so the
pins are lost on every machine. Keep machines that share a config on a
build with window rules. No `ConfigMigration` step is involved.

## Custom scratchpads (config)

A custom scratchpad is three facts, each in the list that already owns
that kind of fact (`Models/ScratchpadDefinition.swift`):

```
"scratchpads": [ { "id": 101, "name": "Terminal" } ],
"windowRules": [ { "bundleID": "com.apple.Terminal", "workspace": 101 } ],
"keybinds":    [ { "keyCode": 17, "modifiers": 1,
                   "action": { "toggleCustomScratchpad": { "_0": 101 } } } ]
```

- **IDs** start at 101 (`ScratchpadID.firstCustom`). The ID is also the
  pseudo-workspace number its rules name. A new one is one past every ID
  a definition, rule or key uses.
- **Apps** are window rules naming the ID. An app has one rule, so one
  home. `UserConfig.setHome` is the one edit for it.
- **The key** is a `toggleCustomScratchpad(id)` keybind, so every key
  reader sees it. Two binds on one scratchpad both work; the first is its
  key. A scratchpad with no key is valid.
- **Decode** is per element. Dropped: a malformed entry, an ID below 101
  and a second entry for one ID. An empty name reads as "Scratchpad". A
  `toggleCustomScratchpad` naming an ID below 101 drops that bind.
- **Reconcile on every load** (`ScratchpadConfig.reconcile`). Every ID a
  rule or key names gets a definition. A missing one comes back as
  "Scratchpad N" (N = ID − 100).
- **Delete** removes the definition, its rules and its keys in one save.
- **Settings** (Workspaces → Scratchpads) shows each scratchpad as a card:
  its name, its key and its apps. The cards and Pin apps edit the same
  rules, so a pin shows on both. Adding an app that has a home elsewhere
  asks before moving it. The key sheet goes through the shared conflict
  checker and won't save a taken chord. The Keys tab names a scratchpad's
  key "Toggle <name>".
- **At runtime** an app's windows live in its scratchpad: open ones park
  there at launch and on Retile All, and a new one (a Dock launch too)
  brings the layer up. One layer is up at a time; showing another swaps.
  A real click outside every member puts the layer away. A press from
  before the show never does (`ScratchpadPress`, event timestamp against
  the show on the `systemUptime` clock): while the main thread is stuck in
  a slow AX walk, a Dock click's own mouse-down arrives after the show it
  caused.
  When an app moves to another scratchpad its windows go there, parked.
  When an app leaves for no scratchpad, or the scratchpad is deleted, its
  windows are released onto the workspace under the cursor. An update
  relaunch keeps them in the handoff's optional `customScratchpads`.
- **The key** (`ScratchpadKeyPlan`): with the layer up it puts it away.
  Otherwise each app is left with one window on screen. A window of its
  apps elsewhere (a workspace, a hidden one, another scratchpad) comes back
  first, then the layer shows. An app with no usable window is revived: not
  running or windowless is opened (a running app gets "reopen"), Cmd-H is
  unhidden, a minimized window is un-minimized. With nothing to show yet,
  a HUD says "Opening <App>…", any other layer goes away, and the layer
  comes up with the first window, waiting 5 s for a returning one. A
  scratchpad with no apps beeps with a HUD. The key ignores autorepeat and
  waits out a display transition. An activation by one of the up
  scratchpad's apps never dismisses it, so a launch does not close the
  layer. It has no `hyprmac://` link.
- **Hypr+Shift+S** (`ScratchpadSend`) stays a toggle. A window on a
  workspace goes to its app's custom scratchpad, banner "→ <Name>", else to
  main as before (an app pinned to a workspace too). A member on screen in
  a scratchpad its app does not live in goes home, parked; one at home is
  ejected.
- **Resets.** Reset all and the Workspaces reset remove every custom
  scratchpad and its keys. Reset keybinds keeps each scratchpad key on a
  chord no default uses.

`scratchpads` is written only when there is one, so a config without any
is written as before. No `ConfigMigration` step and no schema bump: nothing
old is rewritten. `windowRules` keeps its shape, `scratchpads` is a new
optional key, and the new action is one more keybind that older builds skip
(see "Per-element tolerance").

Downgrade: 0.17.0 to 0.29.0 keep the rules (a rule naming 101 pins
nothing there), but drop `scratchpads` and the `toggleCustomScratchpad`
binds and write the file without them on their next save. The names and
keys are then lost on every machine. Reconcile brings each scratchpad back
as "Scratchpad N" with its apps and no key. Before 0.17.0 the rules go too.

## Float and tile rules

The user's word on what floats. Settings → Tiling → "Float and tile rules"
lists every rule, with a Float/Tile switch and a remove button on each row.

- **App float** is Never tile: the app's bundle id in `excludedBundleIDs`,
  the list that has always held it. Configs and Nix modules that set it
  work unchanged. There is no migration.
- **App tile and window rules** live in `floatingRules`, written only when
  there is at least one:

```
"floatingRules": [
  { "bundleID": "us.zoom.xos", "action": "float", "match": { "titleIs": "Zoom Meeting" } },
  { "bundleID": "com.microsoft.teams2", "action": "tile", "match": { "titleContains": "Meeting" } },
  { "bundleID": "com.apple.FaceTime", "action": "tile", "match": { "titleIs": "FaceTime" } }
]
```

`action` is `float` or `tile`. `match` holds exactly one criterion: `titleIs`
(the exact title) or `titleContains` (ignoring case). With no `match` the rule
covers the app. There is no rule for windows above normal windows
(picture-in-picture, call pop-ups): discovery binds only layer-0 windows, so
those are never managed and already float.

**Precedence**, highest first: Quick Look previews and windows on a disabled
monitor (always float, outside rules); the user's own choice for that window
(below); a window rule, the first that matches in list order; the app's rule;
HyprMac's automatic logic (a window whose size AX can't set floats). A hand
edit that puts an app in `excludedBundleIDs` and gives it an app tile rule
floats it, as before tile rules existed. Settings never makes that state:
picking one removes the other.

A first Hypr+T on a window that keeps a length no slot can hold (its own
fixed-size record, or its app's hint at the length it stands at) is refused
with the shake before anything moves; a second within 5 s tries for real, in
case the app let go of it. The pill names the user's own Toggle Floating bind
("Hypr+T again to try anyway"), or says no key is set. A floater whose size AX can't set is refused before
anything moves every time ("This window can't be resized, so it stays
floating"): no slot can take it, and trying only moved it and its neighbours.

**The user wins.** A direct action on a window beats every rule for it, Never
tile included, until the window closes: Hypr+T, tiling
or untiling it in the scratchpad, and the dedicated workspace move
(`FloatingWindowController.noteManualChoice`). No rule refuses those. Only a
window that can't take a tile fails, as before: the red shake, or a float in
place, with no retry loop. Rules then leave that window alone: a rule edit
skips it, the late-title re-check skips it, and Retile All keeps a window the
user tiled by hand tiled. A window floated by hand goes back to tiling on
Retile All, as it always did. The choice is forgotten when the window closes
(fully forgotten, its app quit, or reopened after a verified close).

A tile rule never tiles a window HyprMac can't resize. At admission it stays
floating with one `.notice` line; from the overlay or the menu it gets the red
shake and no rule is saved. The same precedence answers at every place that
asked about Never tile: admission (`WindowDiscoveryService.admitNew`), startup
and Retile All (`FloatingWindowController.autoFloatReason`), a move to a
workspace and the scratchpad (`isNeverTile`, `floatRule(for:)`).

**The window rules overlay**, `showWindowRules`, default Hypr+I:

```json
{"showWindowRules":{}}
{"action":{"showWindowRules":{}},"keyCode":34,"modifiers":1}
```

A small card over the focused window, fixed when the key is pressed. It
shows the app, the window's title and the rule that covers it, and offers
permanent rules only (floating or tiling one window once is Hypr+T): always
float or always tile all of the app's windows (the one in effect is not offered again); always
float or always tile windows whose title is, or contains, the text in an
editable field prefilled with the window's title, which the user trims (a
Teams chat window carries the chat's name, so "Chat |" or the app name is the
usual edit); and forget the rule that covers it. Up and Down choose, Return
applies, Esc closes, and a mouse works. The title field and its is/contains
switch appear only under a picked title row; the field takes the typing and
Tab switches is/contains. Until then, the title rows say "edit title…". A click
on an app row or Forget applies it at once. A click on a title row picks it
and opens the field, like the arrow keys; a second click on the row (its ↩
chip included) or Return applies it. Hypr+I again closes it, and so does moving on: a
click elsewhere, another app coming forward, any other HyprMac action, or the
window going away. It is the same glass card, type and key chips as Hypr+K,
and it never activates HyprMac: a non-activating key panel takes the keys,
and closing hands focus back to the window. A new
rule goes ahead of the app's older ones. Forget removes the rule that decides
the window: a title rule, the app tile rule, or the app from Never tile. Any
rule set here for a window also drops the user's hand choice for it: it is the
newest word. Hypr+I is added for existing configs by `mergeNewDefaults` only
when the chord is free; no `ConfigMigration` step is involved.

**After a failed tile.** When HyprMac tried to tile a new window, failed, and
floated it in place (`AdmissionRecovery`), it offers once per app, a moment
later: "<App> window couldn't tile. Always float windows like this?" with
"Choose…" (the overlay on that window) and "Not now". It is HyprMac's own
panel, takes no focus, needs no notification permission, and hides after
10 s. Not shown when the window tiled meanwhile, a rule covers it, or the user
toggled it; not for a window that is simply not resizable. Asked apps are kept
per Mac in UserDefaults (`FailedTilePromptedApps`), not in the config.

**Live, for edits on this Mac.** A change made in Settings, the menu bar or the
overlay (`UserConfig.floatingRulesEdited`) re-applies to open windows whose
verdict changed (`FloatingWindowController.applyRuleChange`). A change that
arrives by reload, from iCloud, a Nix rebuild or a hand edit, or from Reset
all settings (`floatingRulesReloaded`), moves nothing open, as Never tile
edits never did: it reaches new windows, Hypr+T and Retile All. Mid display
transition a local edit waits until the screens settle, and a window it moves
leaves any maximize first. On a local edit, one that a rule now floats
floats, back to its pre-tile frame when that is on its screen; one that a
tile rule now covers, or whose float rule is gone, tiles if it can. A window
with a hand choice, scratchpad members, hidden windows and windows on a
disabled monitor keep what they have. A window on a hidden workspace changes
state now and shows it on reveal.

**Windows that hide on close.** Mail and Teams keep a closed window's id and
show it again on reopen, so HyprMac sees it return, not arrive. Back after a
verified close, it gets the current rules like a new window: a rule that
floats it floats it, a tile rule tiles it when HyprMac can resize it, and the
late-title re-check starts again, so a rule added while it was closed counts.
With no rule it keeps what it had: one a since-removed float rule floated
stays floating until Hypr+T or Retile All. A window back from a minimize,
Cmd-H, another Space or a native full-screen app in front is the same window
and keeps its state and the user's choice. Logs: `reopen: <id> <rule> — floating it` (or `tiling it`).

**Late titles.** Apps often name a window a moment after it opens. A new
window of an app with title rules, that no window rule matched at first sight,
is asked again at 0.5, 1, 2 and 4 s when its title has changed. The first
match applies once, and later title changes are ignored. A window the user
floated or tiled in between is skipped. Logs: `title rule re-check: <id> now
matches …`.

Downgrade: an older build ignores `floatingRules` and drops it on its next
save, like `windowRules`. App floats survive, since they are
`excludedBundleIDs`. The array decodes per element: a rule with an unknown
action or a malformed match (including `"match": null` and an unknown key such
as `raised`, which an unreleased build wrote) is logged and dropped alone. Nix
strips nulls before it writes the file, so the Home Manager module stops the
switch on a `match = null` instead (`docs/nix.md`).

## Workspace names

`workspaceNames` in `config.json` gives workspaces 1–10 an optional name.
Settings → Workspaces → "Names and icons" edits it:

```
"workspaceNames": { "4": "term" }
```

A set name replaces the number in the switch HUD, the menu bar panel
(buttons, tooltips), the workspace pickers in Settings and the
"is full" flash. Overview cards show it after the number (the digit
keys still switch by number) and its search matches it. The Compact
menu bar style puts a name that is one Latin letter or digit (SF Symbols
has badge symbols only for those) in the badge in place of the number
(`w.square`, filled as the number would be). Any other name
replaces the badge with text, in full, beside the fullscreen icon while
the workspace has a maximized window. The Full menu bar numbers, the
keybind list and log lines keep the number. All readers go through
`UserConfig.workspaceDisplayName`; a missing or blank name falls back to
the number. Keys other than "1"…"10" and empty names are dropped on load,
and an unreadable value costs only the names. An older build ignores the
key and drops it on its next save. No `ConfigMigration` step is involved.

## Workspace icons

`workspaceIcons` in `config.json` gives workspaces 1–10 an optional icon: one
of these. Settings → Workspaces → "Names and icons" edits it:

- an emoji
- `symbol:` and the name of an SF Symbol
- `app:` and the bundle ID of an installed app
- `image:` and a file name in `workspace-icons/`, beside `config.json`

```
"workspaceIcons": { "2": "symbol:globe", "3": "app:com.apple.Terminal", "9": "🎵" }
```

A picked picture is copied there as a 256-pixel PNG (`WorkspacePictures`),
named by its contents. Pictures stay on this Mac: only `config.json` syncs. A
black or white drawing on a clear background is saved as `glyph-…` and takes
the text's color, like a symbol. HyprMac doesn't delete a picture no
workspace uses any more, since a kept copy of the config may still name it.

The icon shows beside the number or name in the switch HUD and on overview
cards. `menuBarWorkspaceIcons` picks what the menu bar shows for such a
workspace: `icon` in place of the number, `iconAndNumber`, or `number`. The
strip is a template image until an icon with its own colors is in it; then
its ink is the label color of the menu bar it is drawn in.
`menuBarIconsInBarColor` keeps it a template: `WorkspaceIconGlyph` turns an app
icon, emoji or picture into a plain shape, without the tile behind an app's
mark. The HUD and the overview keep the colors.
A workspace without one looks as it always did. `showWorkspaceIcons` set to
`false` hides them all and keeps them saved. All readers go through
`UserConfig.workspaceIcon`. A symbol, app or picture this Mac doesn't have stays
saved and draws nothing, and the menu bar shows the number: a synced config may
come from another Mac. Keys other
than "1"…"10" and values that are no icon are dropped on load, and an
unreadable value costs only the icons. An older build ignores these keys and
drops them on its next save. No `ConfigMigration` step is involved.

## JSON wire format

The `Codable` implementation in `Models/Action.swift` preserves the
v0.4.2 synthesized format byte-for-byte. Each case encodes as a
single-key object with the case name as the key and the payload as
the value:

```json
{ "switchDesktop": { "_0": 3 } }
{ "moveToWorkspaceAndFollow": { "_0": 3 } }
{ "focusDirection": { "_0": "left" } }
{ "launchApp": { "bundleID": "com.apple.Terminal" } }
{ "runCommand": { "label": "Screenshot", "command": "/usr/sbin/screencapture -i ~/Desktop/shot.png" } }
{ "toggleFloating": {} }
```

Cases without payloads still encode as `{ "case_name": {} }` —
nested empty containers, matching the synthesized format Swift
produces for cases with no associated values.

## Frozen case keys

The JSON case keys are an API guarantee. The `switchWorkspace` /
`moveToWorkspace` / `moveWindowToMonitor` cases were renamed in code
(formerly `switchDesktop` / `moveToDesktop` /
`moveWorkspaceToMonitor`); the JSON wire format keeps the legacy
names indefinitely:

```swift
private enum CaseKey: String, CodingKey {
    case switchWorkspace     = "switchDesktop"
    case moveToWorkspace     = "moveToDesktop"
    case moveWindowToMonitor = "moveWorkspaceToMonitor"
    // ...
}
```

The decoder also accepts the new names as aliases, so a hand-edited
config using `switchWorkspace` or `moveWindowToMonitor` decodes
cleanly. The encoder always writes the canonical (legacy) name. End
result: existing user configs never see noisy churn after an
in-code rename — and existing `Hypr+Ctrl+arrow` binds picked up the
new move-window semantics with no config change.

This pattern generalizes — any future case rename should add an
alias entry rather than break the wire format.

A case added later is frozen at the key it first shipped with, such as
`moveToNextEmptyWorkspace`, `moveToWorkspaceAndFollow`, `retileAll`,
`cycleWindowFocus`, `focusMonitor` or `toggleWorkspaceFloating`.

The `hyprmac://action/<name>` link names (`ExternalCommand.actionNames`,
`docs/external-control.md`) are a second frozen list. They use the Swift
case names, not these wire keys, and `ExternalCommandTests` pins them.

## `AnyKey`

`Action.swift` declares a small file-private `AnyKey: CodingKey`
type that lets the decoder read the outer case-name key without
pre-declaring every accepted alias as a `CodingKey` case. It is
five lines and earns its keep by enabling the alias-map lookup. If
a similar dynamic-key reader appears elsewhere, it can move to
`Shared/`.

## Decoder tolerance

Malformed payloads are handled defensively rather than crashing.

- **Direction**: `Action.decodeDirection` accepts a `String`,
  returns the matching `Direction` when valid, and falls back to
  `.right` with a `.warning` log when the value is unknown. A typo
  in a hand-edited config does not take the app down.
- **Action case**: a payload key that matches neither the canonical
  spelling nor an alias throws a `DecodingError.dataCorruptedError`.
  One `Keybind` either decodes exactly or not at all. The
  containing `SavedConfig` then drops just that keybind. See
  "Per-element tolerance" below.
- **Optional `SavedConfig` fields**: missing fields decode as `nil`
  and the runtime applies the matching default from
  `UserConfigDefaults`. So does a value this build can't read: a case a
  newer build added, a changed type, a typo. That field is treated as
  missing and logs at `.notice`, and every other field decodes normally.
  `ConfigMigrationTests` pins each field. Two older exceptions do not
  log: an unreadable `overlayAppearance` decodes as `.system`, and an
  unreadable `focusBracketStyle` decodes as `.rounded`, because the key's
  presence marks the new bracket schema.
- **Core fields**: the `keybinds` array, `gapSize`, `outerPadding` and
  `enabled` stay strict, since every build since v0.4.2 writes them with
  these types. `version` stays strict too, because it picks which
  migrations run.

## Per-element tolerance

`SavedConfig` decodes its `keybinds` array one element at a time.
An element that throws is skipped with a `.warning` log (the
action key itself stays out of the log because it is hand-editable
text); every other keybind and every other field decodes normally. The custom `init(from:)` lives in an extension in
`Persistence/ConfigStore.swift`, so the memberwise initializer
still exists and `encode(to:)` is still synthesized. The wire
format is untouched.

This matters because `config.json` is shared across machines over
iCloud Drive. When a newer build adds an `Action` case and
`UserConfig.mergeNewDefaults` injects its default keybind, an older
build sharing the file meets a case key it has never heard of.
Before per-element tolerance, that one unknown key threw, the whole
file counted as unreadable, and the
older machine silently reset gaps, colors, excluded bundles and
every keybind to defaults, then pushed the reset back through
iCloud on its next save.

If every keybind is skipped, `keybinds` is empty and
`UserConfig.mergeDefaults` repopulates the full default table, even when
`offeredDefaultKeys` lists them, so the user gets working binds rather than
none.

Remaining caveat: an older build that skips a newer action and then
saves writes the shared file without that keybind. The newer
build's `mergeNewDefaults` re-injects the default bind on its next
launch, but a *customized* chord for that action is lost. Nothing
else in the config is touched.

`KeybindDecoderToleranceTests` pins both halves:
`testUnknownActionKeyThrows` for the strict single-keybind decode,
and the `testSavedConfig...` cases for the skip-and-keep-going
behavior plus the unchanged encoded key set.
`testLayoutSnapshotActionsRoundTripThroughSavedConfig` and
`testUnknownLayoutActionBesideKnownOnesKeepsTheRest` cover the two
layout actions.

## Schema versioning

`config.json` carries a top-level `version`. The current schema is 2
(`ConfigMigration.currentVersion`), and every save writes it:
`UserConfig.makeSavedConfig` sets `version: ConfigMigration.currentVersion`.

`SavedConfig.version` is an `Int?` so older files still decode. A file with no
`version` key reads as version 1 (`ConfigMigration.schemaVersion(of:)`), which
covers every config written before the bump.

Steps gated on the version run only when the loaded file is older:

- v1 → v2: Hypr+F moved from `moveToNextEmptyWorkspace` to `toggleMaximize`
  (`ConfigMigration.migrateHyprFToMaximize`). It rewrites the bind only while
  Hypr+F is still the shipped default and nothing else is bound to maximize.
  The next save writes `version: 2`, so it runs once.

Other keybind moves (`migrateToggleFloating`, `migrateFocusFloating`) are not
gated on the version. They run on every load and leave a customized bind alone.

A file without `version` runs the v1 → v2 step on every load until a save
writes the key. Hand-written and Nix-managed files should set `version = 2`;
the Nix module adds it when `settings` leaves it out.

An older build that predates the bump reads `version` as an unknown key and
drops it on its next save, so the file reads as v1 again. That is safe: the
new build runs the v1 → v2 step again, and it changes only a Hypr+F that is
still the old default.

Custom scratchpads (0.30.0) needed no bump: they add an optional key and a
keybind action, and change no old value. Neither did `offeredDefaultKeys`
(see Default keybinds): a file without it loads as before.

A future bump raises `currentVersion`, adds a step in `ConfigMigration` gated
on the old version, and updates `ConfigMigrationTests` and
`KeybindDecoderToleranceTests` for both shapes.

## Monitor-config split

Two on-disk files:

- `~/Library/Application Support/HyprMac/config.json` — main config.
  Synced via iCloud Drive when the user enables sync (resolves to
  a symlink into `~/Library/Mobile Documents/com~apple~CloudDocs/HyprMac/`).
- `~/Library/Application Support/HyprMac/monitor-config.json` —
  per-machine settings. Local only, never synced.
  `maxSplitsPerMonitor`, `disabledMonitors`,
  `outerPaddingPerMonitor`, `workspaceMonitors` and
  `workspaceMonitorsPerDisplaySet` live here. The first two
  used to live in `config.json`, but per-machine settings round-tripping
  through iCloud Drive clobbered each machine's setup. The status bar
  export keys `statusExportEnabled` and `statusHookCommand` live here
  too, set in Settings → Advanced → Other apps (see [status-bar.md](status-bar.md)).
  So does `externalControlEnabled`, which the same card turns on and off
  (see [external-control.md](external-control.md)).
  HyprMac watches this file too and reloads it on change.

A file HyprMac can't decode is copied to `<name>.unreadable` before a save
overwrites it. A file that exists but won't open is not overwritten at all: the
save is skipped until it opens again. `<name>.replaced` holds
what iCloud set up or a reset replaced, including Keys → Reset keybinds and every section's reset. Reading never touches the file: HyprMac
runs on defaults until a save would replace it. With iCloud sync on, a launch
that can't read the linked file holds `config.json` saves instead. A launch can
also replace a regular local file with the link, keeping it as `<name>.replaced`.
If the `.unreadable` copy fails, the save is skipped. If a reset can't keep its
`.replaced` copy, it changes nothing. A copy
never overwrites an older one. Different content goes to `<name>.unreadable.2`,
then `.3`, and identical content is not copied twice. See Persistence in [architecture.md](architecture.md).

`ConfigMigration.resolveMonitorConfig` handles the migration: if
the local file is absent and the synced config has the old fields,
it adopts the synced values and returns `needsLocalWrite: true` so
the caller persists a local file. After one launch, the local file
is the source of truth and the synced fields are ignored.

`workspaceMonitors` is optional and maps a monitor name
(`NSScreen.localizedName`) to the workspaces that live on it, e.g.
`{"DELL U3225QE": [1, 2, 3], "LG HDR 4K": [4, 5], "Built-in Retina Display": [6, 7]}`.
Absent or empty means the formula homes, `(N - 1) % enabledMonitorCount`.
Unlisted workspaces, and workspaces listed under a monitor that is not
connected or is disabled, keep their formula home. A number listed under
two monitors goes to the one that is connected and enabled; under two of
those, to the name that sorts first, with one notice in the log. Numbers
outside 1–10 are ignored. A mapping that would leave an enabled monitor
with no workspace is ignored for that layout. Keys 1–9 and 0 still mean
workspaces 1–10. It decodes tolerantly like the other monitor fields: a
value this build can't read costs only `workspaceMonitors`. It was
local-only from the start, so there is no `ConfigMigration` step.

`workspaceMonitorsPerDisplaySet` is optional too. It is a list of the same
mapping, one per set of connected displays, and it is what Settings writes:
`[{"displays": ["DELL U4021QW", "LG SDQHD"], "workspaceMonitors": {"DELL U4021QW": [1, 2, 3, 4, 5, 6], "LG SDQHD": [7, 8, 9, 10]}}]`.
`displays` lists every connected display by name, disabled ones too, in any
order; list a name twice for two displays of one model. The entry whose
`displays` match the connected set exactly applies, even an empty mapping
(the formula on that set). Any other set uses `workspaceMonitors`, which
Settings no longer writes. So once a set has an entry, a hand edit of
`workspaceMonitors` no longer changes that set. The first Settings edit on
a set creates its entry from the mapping it had. A bad entry costs only
itself; a value that isn't a list costs only this field; a second entry
for one set loses to the first. The field is additive and missing means
`workspaceMonitors` everywhere, so there is no `ConfigMigration` step. A
build from before it ignores the field, uses `workspaceMonitors`, and drops
the field on its next save.

## Default keybinds

`Models/DefaultKeybinds.swift` holds the built-in keybind table. New
default actions go there; the merge handles the rest.

Each default is offered to a config once. `config.json` keeps
`offeredDefaultKeys`, the defaults it has been offered, by
`Action.defaultKeyName`: the frozen wire key plus any payload values, like
`switchDesktop(1)` (the legacy key for `switchWorkspace`), `toggleMaximize` or
`cycleWindowFocus(-1)`. At load, `UserConfig.mergeDefaults`:

- skips every default on the list. Kept, moved to another chord or deleted,
  it is the user's call now, so a deleted default never comes back on its own.
- adds a default not on the list only when no bind has its action and its
  chord is free. A taken chord is skipped with a `.notice` log.

Every save writes this build's whole default list, added or skipped. A
skipped default is not retried when its chord frees up later; Restore
Default Keys adds it. Names from a newer build are not kept: an older build
drops the binds of actions it doesn't know, so the newer build should offer
those defaults again. An empty `keybinds` (every bind failed to decode)
ignores the list and gets every default.

The list is saved with the next save, like any setting. A file without it,
from before 0.30.0 or written by an older build, loads the old way: every
missing default goes in on a free chord. That first load seeds the list
with every default, so nothing visible changes for someone who never
deleted one, and Hypr+] and Hypr+[ (Focus Next and Previous Window, new in
0.30.0) arrive once where their chords are free. A deleted default that an
older build would have put back comes back once on that load, as it always
did, and stays deleted after that.

Hypr+Shift+[ and Hypr+Shift+] (Focus Monitor, added after 0.30.1) arrive the
same way: a saved list without them offers each once, on its chord when no
bind holds it. A user's own bind on either chord stays, and that side gets no
default (`testFocusMonitorDefaultsNeverTakeAUsersChord`).

Read-only configs, such as the Nix module's, are never saved, so they never
get the list. Every load adds every missing default on a free chord, as
before. To drop a default there, bind its chord to something else, or write
`offeredDefaultKeys` into the file yourself.

An older build (0.29.x) sharing the file over iCloud ignores the key and
drops it on its next save. The next load here is then the first-load case
again: defaults deleted on this Mac come back once.

Settings → Keys has two buttons under the list. **Restore Default Keys**
(`UserConfig.restoreDefaultKeys`, planned by `restoreDefaultKeysPlan`) adds
each default whose action has no bind, on its own chord when the chord is
free. It keeps every other bind, asks first when it would add something, and
says in words which defaults it left out: "Focus Next Window wasn't added:
Hypr+] is used by Retile All Spaces." With nothing to add it says so and
asks nothing. **Reset keybinds to defaults** replaces the whole list,
launchers and commands included, after keeping a copy of the file.

The workspace number keys carry three families: Hypr+N switches,
Hypr+Shift+N moves the window, following it unless
`followWindowToWorkspace` is off, and Hypr+Ctrl+Shift+N moves it and always
follows. `testEveryDefaultUsesUniqueChord` keeps every default on its own
chord. The Hypr+K overlay and Settings → Keys fold each complete family
into one row (`KeybindOverlayGrouping.workspaceRun`); a family with a
customized key is listed bind by bind.

No screen shows a fixed chord for a bindable action. The Hypr+K overlay's
header shows the bind for `showKeybinds` (`KeybindOverlayContent.openChord`),
and the hints under Settings rows (`ShortcutHint`: pause, save and restore a
layout, the scratchpad, window rules) show the user's own bind. With no bind
they say so in words: "No key opens this list", "Save a layout: no key set.
Add one in Keys."

## Shortcut conflicts

Every chord recorder (the Keys tab editor and the app launcher sheet) asks
`KeyConflict.check` before Save. A taken chord can't be saved, and the caption
says what holds it: "Taken by Hypr+3: Switch to Workspace 3", "Taken by macOS:
Show Spotlight search", or "Taken by a macOS shortcut" when the holder has no
name we trust. The checks run in this order:

1. A key on its own needs Hypr, Control, Option or Command. Bare F-keys pass.
2. Another HyprMac bind on the same chord.
3. A macOS shortcut that is on. A Hypr chord can't clash unless the Hypr key is
   a real modifier (left Command and so on); then it stands in for that
   modifier.

Only a new chord, or one the user changed, is checked. Keeping the edited
bind's chord never blocks, and saved binds are never rewritten.

`Core/Input/SystemShortcuts.swift` reads macOS shortcuts with
`CopySymbolicHotKeys`, keeping entries that are on and have a key. It reads
again when a sheet opens and when HyprMac becomes active. The API gives no
names, so a chord is named from `com.apple.symbolichotkeys` (shortcuts the user
moved or turned off) and the `named` table of default chords. Each id in that
table was checked on macOS 15.8.3 by turning it off and on and watching its
API entry flip; names are the ones System Settings shows. Shortcuts that need
the Globe key get no default chord: a recorder can't produce Globe, and on
arrows WindowServer stores Globe+Control+arrow the same as Control+arrow. A
fixed list adds the app menu chords (Quit, Close Window, Copy, Lock Screen,
Force Quit and so on).

If `CopySymbolicHotKeys` fails, the read returns nil, the failure is logged
(`input`, notice), the sheet shows a muted line, and only HyprMac binds are
checked. Another app's global hotkeys (Raycast, Alfred) and the front app's own
menu shortcuts can't be read; macOS has no API for either.

## Run a command

`runCommand(label:command:)` binds a chord to a program of the
user's choosing. The payload is two strings: `command` is the
command line, and `label` is the name shown in the settings list and
the `Hypr+K` overlay. An empty label falls back to `Run <program
basename>`. `command` is required — a keybind without it is skipped
by the per-element tolerance in `SavedConfig`. A missing `label`
decodes as `""`.

**No shell.** `CommandRunner` tokenizes the line in-process and hands
`Process` an executable URL plus an argument array. Nothing is passed
to `/bin/sh`, so pipes, `;`, `&&`, redirects, globs and `$VAR` are
inert — they arrive at the program as ordinary arguments. Point the
keybind at a script when you need any of those.

**Quoting.** Whitespace (including a non-breaking space) separates
arguments. `"..."` and `'...'` group an argument that contains spaces.
A backslash escapes the next character outside single quotes, so a
line cannot end in one. A leading `~` or `~/` expands to the home
directory, only at the start of an argument and only when unquoted.

**Program lookup.** A token containing `/` is used as the path; a
relative one is taken from the home directory, which is also the
child's working directory. A bare name is searched for in the app's own `PATH` first, then in
`/opt/homebrew/bin`, `/usr/local/bin`, `/usr/bin`, `/bin`,
`/usr/sbin`, `/sbin` — the fallbacks matter because a GUI-launched
app inherits a minimal `PATH`. The match must be a regular
executable file.

**Runtime.** The child starts asynchronously from the home directory
with the app's environment; stdout, stderr and stdin go to
`/dev/null`. Nothing about the command — its text, arguments, paths
or output — is written to the log. A non-zero exit logs only the
status number (`runCommand exited with status 3`).

There is no default binding. The action ignores key autorepeat, so
holding the chord runs the program once, and — like Launch App — it
is unavailable while tiling is paused.

## Hypr key

`hyprKey` in `config.json` holds a `HyprKey` raw value. The Settings →
Keys picker offers `HyprKey.pickerChoices`: `capsLock` (the default),
`backslash`, `f13` through `f20`, `leftOption`, `rightOption`,
`leftCommand` and `rightCommand`.

`tab`, `grave`, `leftShift`, `rightShift`, `leftControl` and
`rightControl` are no longer offered. Tab and backtick are the keys of
default binds (Hypr+Tab and Hypr+Shift+Tab cycle workspaces, Hypr+`
focuses the menu bar), so either one as the Hypr key blocks them.
Default binds add Shift (Hypr+Shift+…) and Control (Hypr+Ctrl+…) on top
of Hypr, so either one as the Hypr key makes those binds unreachable or
awkward.

No default bind adds Option or Command on top of Hypr, and Apple
keyboards have both on each side, so both sides are offered. With a
left-hand key as Hypr, that key plus any key HyprMac binds goes to
HyprMac instead of the app: ⌘S, ⌘T, ⌘W and ⌘1–9, or ⌥← and ⌥→. Unbound
chords pass through unchanged. `HyprKey.leftModifierNote` says this under
the picker and points to the right-hand key for those shortcuts.

The dropped cases stay in the enum with their raw values, so a config
that already names a dropped key keeps it and keeps working.
`HyprKey.pickerRows(for:)` appends that key to the picker so the
selection still has a matching row, and `HyprKey.notRecommendedNote`
explains in one sentence why it is no longer recommended. The row goes
away once the user picks another key. There is no migration.

An unknown `hyprKey` value, such as a key a newer build added, decodes
as `nil` with a `.notice` log. This build then uses the default Hypr key,
Caps Lock, and keeps every other setting. With iCloud sync on, its next
save writes `capsLock` over the unknown value, and the newer machine
picks that up. Before this, an unknown value failed the whole decode,
`ConfigStore.loadSavedConfig` returned nil, and every setting reset.

Never remove a `HyprKey` case or change a raw value: its users would
silently move to Caps Lock. `HyprKeyPickerTests` pins the offered list,
the kept row, both notes, the default binds the notes name, decoding of
every dropped value, and the fallback for an unknown one. Modifier Keys guidance
(`HyprKeySystemGuidance`) covers Caps Lock, Option and Command, plus
Control for older configs.

### Double-tap Hypr to toggle Caps Lock

`doubleTapHyprTogglesCapsLock` in `config.json` is the
toggle of the same name in Settings → Keys. With Caps Lock as the Hypr key
there is otherwise no way to turn Caps Lock on while HyprMac is active.
A new install starts with it on: no `config.json`, and no
`hasSeenOnboarding` or `lastSeenVersion` in defaults. An upgrader who never
changed a setting has no `config.json` either, and keeps it off. Every
reset turns it on: Reset all settings in Settings → Advanced, and Reset keybinds in
Keys. A saved config without the key predates it and reads as off.

`HyprDoubleTap` (in `HotkeyManager.swift`) decides. A tap is a press and
release of the Hypr key within 300 ms with no other key or modifier going
down. Two taps count when the second press starts within 300 ms of the
first release. Then `KeyRemapper.toggleCapsLock` flips the lock state, LED
included, through `IOHIDSetModifierLockState`. It works for every Hypr key
choice.

- A chord (Hypr plus a key), a hold, or a key between the taps starts over,
  so fast Hypr chords never toggle. Four taps toggle twice.
- Only a real release counts. A reset after a wake, a tap timeout or a
  pause is not a release.
- It is off while tiling is paused. Caps Lock is then a plain Caps Lock
  anyway (see "Caps Lock remap" in `architecture.md`).
- It does not work while secure input is on (a password field, or an app
  that leaves secure input on). macOS delivers no key events to the event
  tap then, so HyprMac never sees the taps. The Settings text says so.
- Mouse buttons are not in the tap's event mask, so a click between two
  taps does not start over.

Pinned by the double tap tests in `PhysicalCapsLockTests`.

## Hex color storage

`UserConfig.focusBorderColorHex`, `floatingBorderColorHex` and
`overlayAccentHex` are `String?` — `nil` means "use the system default", a hex string like
`"007AFF"` means "use this exact color".

`NSColor.fromHex` returns `nil` on malformed input and logs a
`.warning`. Invalid color strings fall back to the system default
silently rather than crashing.

## Config key reference

Every key HyprMac reads from its two config files. "Range" is what Settings
offers; a hand-edited value outside it is noted where HyprMac treats it
differently. A missing optional key uses its default. "File only" means no
Settings control writes it. Tabs and panels are named as Settings shows them.

### `config.json`

Synced over iCloud when sync is on.

| Key | Type | Range | Default | Changed in Settings |
| --- | --- | --- | --- | --- |
| `version` | integer | 2 | written as 2; missing reads as 1 | File only (see "Schema versioning") |
| `keybinds` | array of keybinds | — | required; built-in binds not yet offered are added at load | Keys |
| `offeredDefaultKeys` | array of strings | `Action.defaultKeyName` values | missing: every absent default is added at load, then the list is seeded | Keys (written with the keybinds; see "Default keybinds") |
| `gapSize` | number (px) | 0–32, step 2 | required; 8 | Tiling → Gaps → Between windows |
| `outerPadding` | number (px) | 0–32, step 2 | required; 8 | Tiling → Gaps → Screen edges |
| `enabled` | boolean | — | required; `true` | General → Status → Tiling, the menu bar, Hypr+P |
| `hyprKey` | string | `capsLock`, `backslash`, `f13`…`f20`, `leftOption`, `rightOption`, `leftCommand`, `rightCommand`; also `tab`, `grave`, `leftShift`, `rightShift`, `leftControl`, `rightControl` (not recommended) | `capsLock` | Keys → Hypr key |
| `doubleTapHyprTogglesCapsLock` | boolean | — | `false`; a new install and every reset turn it on | Keys → Hypr key |
| `focusFollowsMouse` | boolean | — | `true` | Mouse → Focus |
| `mouseHoverPollHz` | integer (Hz) | 60, 120, 240; other values show as Custom, below 30 runs at 30 | 120 | Mouse → Focus → Hover speed |
| `keepCursorOnWorkspaceSwitch` | boolean | — | `false` | Mouse → Pointer |
| `keepFloatingWindowsInFront` | boolean | — | `false`; onboarding preselects it on, 0.29.0's What's New offered Turn On | Tiling → Floating windows |
| `excludedBundleIDs` | array of bundle IDs | — | `com.apple.FaceTime`, `com.apple.systempreferences` | Tiling → Float and tile rules (Always float an app) |
| `floatingRules` | array of rules | see "Float and tile rules" | none | Tiling → Float and tile rules, Hypr+I |
| `windowRules` | array of rules | see "Window rules" | none | Workspaces → Pin apps |
| `scratchpads` | array of `{id, name}` | see "Custom scratchpads (config)" | none | Workspaces → Scratchpads |
| `followWindowToWorkspace` | boolean | — | `true` | Workspaces → Sending windows |
| `workspaceNames` | object, `"1"`…`"10"` → name | non-empty names | none | Workspaces → Names and icons |
| `workspaceIcons` | object, `"1"`…`"10"` → icon | an emoji, or `symbol:`, `app:` or `image:` and a name | none | Workspaces → Names and icons |
| `showWorkspaceIcons` | boolean | — | `true` | Workspaces → Names and icons → Show workspace icons |
| `menuBarWorkspaceIcons` | string | `icon`, `iconAndNumber`, `number` | `icon` | Workspaces → Names and icons → In the menu bar |
| `menuBarIconsInBarColor` | boolean | — | `false` | Workspaces → Names and icons → Match the menu bar's color |
| `restoreLayoutOnLaunch` | boolean | — | `false` | General → Startup |
| `overlayAppearance` | string | `system`, `light`, `dark` | `system` | Appearance → Overlays → Overlay look |
| `overlayAccentHex` | hex color | — | none (cyan and magenta) | Appearance → Overlays → Overlay accent |
| `showWorkspaceSwitchHUD` | boolean | — | `true` | Appearance → Overlays → Workspace switch HUD |
| `showFocusBorder` | boolean | — | `false` | Appearance → Focus indicator |
| `focusBracketStyle` | string | `rounded`, `off` | `rounded` | Appearance → Focus indicator |
| `focusBracketColorHex` | hex color | — | none (black) | Appearance → Colors → Corner marks |
| `focusBracketRadius` | number (pt) | 0–32 | 20 | Appearance → Corner marks → Roundness |
| `focusBracketThickness` | number (pt) | 1–6, step 0.5 | 4.5 | Appearance → Corner marks → Thickness |
| `focusBracketLength` | number (pt) | 4–40; a file value is clamped to it | 15 | Appearance → Corner marks → Length |
| `focusBorderColorHex` | hex color | — | none (cyan) | Appearance → Colors → Border on tiled windows |
| `floatingBorderColorHex` | hex color | — | none (magenta) | Appearance → Colors → Floating windows |
| `showFloatingBorders` | boolean | — | none: on, but off while `keepFloatingWindowsInFront` is `true` or there is no focus indicator | Appearance → Windows → Floating window borders; its Default button removes the key |
| `focusBorderFlash` | boolean | — | `true` | Appearance → Focus indicator → Flash on focus change |
| `animateFocusIndicator` | boolean | — | `true` | Appearance → Focus indicator → Animate focus moves |
| `dimInactiveWindows` | boolean | — | `true` | Appearance → Dimming |
| `dimIntensity` | number, 0–1 | 0–0.27; higher is file only | 0.135 | Appearance → Dimming → Amount |
| `chromeFadeDurationSec` | number (s) | 0–1 | 0.13 | Appearance → Windows → Fade duration |
| `windowCornerRadius` | number (pt) | 0–32 | none (16 on macOS 26 and later, 10 before) | Appearance → Windows → Window corner rounding |
| `scratchpadTileByDefault` | boolean | — | `true` | Workspaces → Scratchpads → Layout → Tile windows in scratchpads |
| `scratchpadRegionInset` | number, fraction | 0–0.15 | 0.06 | Workspaces → Scratchpads → Layout → Scratchpad margin |
| `showMenuBarIndicator` | boolean | — | `true` | Legacy. File only; read once to pick the first menu bar style, then ignored |

Corners and window borders at once (`focusBracketStyle` `rounded` with
`showFocusBorder` `true`) is the "Corners and borders" choice.

### `monitor-config.json`

Per Mac, never synced. Monitor names are `NSScreen.localizedName`, as
Settings shows them.

| Key | Type | Range | Default | Changed in Settings |
| --- | --- | --- | --- | --- |
| `maxSplitsPerMonitor` | object, name → integer | 1–7 | 3 | Monitors → Max splits |
| `disabledMonitors` | array of names | — | none | Monitors → Tile windows on this display |
| `outerPaddingPerMonitor` | object, name → `top`/`left`/`bottom`/`right` | each side optional | none (`outerPadding`) | Monitors → Room for a bar or Dock |
| `workspaceMonitorsPerDisplaySet` | array of `{displays, workspaceMonitors}` | workspaces 1–10 | none | Monitors → Workspaces on this display |
| `workspaceMonitors` | object, name → workspaces | 1–10 | none (formula homes) | File only; the fallback for display sets with no entry. Monitors notes when the file has one |
| `externalControlEnabled` | boolean | — | `false` | Advanced → Other apps → Allow other apps to control HyprMac |
| `statusExportEnabled` | boolean | — | `false` | Advanced → Other apps → Status bar export (see [status-bar.md](status-bar.md)) |
| `statusHookCommand` | string | — | none | Advanced → Other apps → Run after each change, while the export is on |

Legacy keys, read for a one-time migration and never written:
`maxSplitsPerMonitor` and `disabledMonitors` in `config.json` (see
"Monitor-config split"), and `topPaddingPerMonitor` in `monitor-config.json`.

### Per-Mac preferences

Per-Mac options that are not in either file live in HyprMac's preferences
(`com.zachgray.HyprMac`), never synced. iCloud sync and the update switches
live there too.

| Key | Type | Range | Default | Changed in Settings |
| --- | --- | --- | --- | --- |
| `showDockIcon` | boolean | — | `false` | General → Menu bar and Dock → Show in Dock |
| `menuBarStyle` | string | `full`, `compact`, `hidden` | `full` | General → Menu bar and Dock → Menu bar item |
| `HyprMacVerboseLogging` | boolean | — | `false` | Advanced → Files and logging → Detailed logging. Never reset |
| `HyprMacUpdatesManagedExternally` | boolean | — | `false` | `defaults` only; read at launch. `true` turns off the in-app updater for a copy something else updates (see README) |

## Hand-editing config.json

Config lives at `~/Library/Application Support/HyprMac/config.json`
(delete to reset to defaults). Keybind entries look like:

```json
{ "keyCode": 123, "modifiers": 1, "action": { "focusDirection": { "_0": "left" } } }
```

`ConfigStore` watches both files and reloads on change. It holds each file
open, so an edit in place shows at once. Every two seconds it also checks
which file each path reaches, so an atomic save, a re-pointed link (Home
Manager, Stow, chezmoi) or a swapped folder is picked up too. If an edit does
not show up, restart HyprMac.

A config file HyprMac can't write, such as a link into the Nix store, still
loads. Settings shows a read-only notice, and changes made there last until
the next reload. HyprMac never replaces a read-only file, even in a writable
folder. The iCloud switch stays off while the config is read-only, or while
another tool's link or linked folder puts it where it is. If an edit leaves the file unreadable, HyprMac keeps
its current settings. A copy of the broken file goes to `config.json.unreadable`
before the next save replaces it. A restart with the broken file runs on
defaults. Example — bind Hypr+B to launch Safari:

```json
{ "keyCode": 11, "modifiers": 1, "action": { "launchApp": { "bundleID": "com.apple.Safari" } } }
```

Example — bind Hypr+Ctrl+Shift+3 to move the window to workspace 3 and follow it:

```json
{ "keyCode": 20, "modifiers": 11, "action": { "moveToWorkspaceAndFollow": { "_0": 3 } } }
```

Example — bind Hypr+5 to an interactive screenshot:

```json
{ "keyCode": 23, "modifiers": 1, "action": { "runCommand": { "label": "Screenshot", "command": "/usr/sbin/screencapture -i ~/Desktop/shot.png" } } }
```

**Modifier values**: `modifiers` is a bare number, the bitwise OR of
the modifiers in the chord (see `Models/Keybind.swift`): `1` Hypr, `2`
Shift, `4` Option, `8` Control, `16` Command. Hypr+Shift = `3`,
Hypr+Ctrl = `9`, Hypr+Ctrl+Shift = `11`. An object such as
`{ "rawValue": 1 }` does not decode, and HyprMac drops that keybind.
`KeybindDecoderToleranceTests.testDocumentedJSONExamplesDecode` decodes
every JSON example in this file.

**Key codes** (decimal, Carbon `kVK_*`):

- Arrows: Left=123, Right=124, Up=126, Down=125
- Letters: A=0, S=1, D=2, F=3, H=4, G=5, Z=6, X=7, C=8, V=9, B=11,
  Q=12, W=13, E=14, R=15, Y=16, T=17, O=31, U=32, I=34, P=35, L=37,
  J=38, K=40, N=45, M=46
- Numbers: 1=18, 2=19, 3=20, 4=21, 5=23, 6=22, 7=26, 8=28, 9=25, 0=29
- Return=36, Space=49, Tab=48, Delete=51, Escape=53, Grave/Backtick=50

**Other config fields** (all keys, with types and defaults, are in
"Config key reference" above): `gapSize`, `outerPadding`, `enabled`,
`focusFollowsMouse`, `excludedBundleIDs` (Never tile: bundle IDs that
always float — auto-float on discovery; Hypr+T still tiles one by hand, and
a window tile rule can take one window out, see "Float and tile rules"),
`floatingRules` (app tile and window rules, see "Float and tile rules"),
`windowRules` (per-app workspace pins, see "Window rules"), `disabledMonitors` (in `monitor-config.json`: monitor names
matching `NSScreen.localizedName`, excluded from tiling entirely),
`outerPaddingPerMonitor` (in `monitor-config.json`: per-side outer
padding per monitor name, e.g.
`{"DELL U3225QE": {"top": 37, "left": 8}, "Built-in Retina Display": {"right": 60}}`;
`top`, `left`, `bottom` and `right` are each optional, and a missing side
or monitor uses `outerPadding`. An unreleased build wrote a top-only
`topPaddingPerMonitor` map; it still loads as top overrides when
`outerPaddingPerMonitor` is absent, and the next save drops it),
`scratchpadTileByDefault` (windows sent to the scratchpad tile into
the layer instead of floating; no-fit windows float regardless),
`scratchpadRegionInset` (per-edge inset fraction of the scratchpad's
tiled region, 0–0.15; 0.06 default keeps the scrimmed border visible,
0 is edge-to-edge).

Find any app's bundle ID:
`mdls -name kMDItemCFBundleIdentifier /Applications/AppName.app`

### Keeping the config in a dotfiles checkout

Keep `~/Library/Application Support/HyprMac` a real folder and link only
`config.json` and `monitor-config.json` into the checkout. Changes made in
Settings are saved through those links. HyprMac's generated files stay in the
real folder, out of the checkout.

Linking the whole folder also works, but then the generated files land in the
checkout. Ignore these:

```gitignore
# generated state, rewritten by HyprMac
state.json
layout-snapshots.json
fixed-size-hints.json
relaunch-handoff.json
tutorial-desk.json
instance.lock

# copies kept before HyprMac replaces a file
*.unreadable
*.unreadable.*
*.replaced
*.replaced.*

# temporary files from turning iCloud sync on or off
config.json.tmp-*
config.json.link-*
```

Don't link the generated files one by one. HyprMac replaces or deletes
most of them, and that breaks the link.
