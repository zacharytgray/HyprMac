# HyprMac Architecture

HyprMac is a keyboard-driven tiling window manager for macOS. One
physical key acts as the "Hypr" modifier. It defaults to Caps Lock,
which HyprMac remaps to F18 at the IOKit driver level through
`hidutil`; every other choice is a key the event tap already sees.
Hotkeys feed into a thin orchestration layer that delegates to focused
subsystems for tiling, focus, workspaces, floating, drag, and
discovery.

`CLAUDE.md` holds the hard rules, the verify commands and the doc map.
This document is the structural narrative.

## Module layout

```
HyprMac/
├── App/                      lifecycle, settings shell, menu bar
├── Core/
│   ├── Chrome/               focus border and brackets, dim, drop preview, overlays
│   ├── Discovery/            AX bridge, discovery diff, AX observers, admission filter, drift
│   ├── Focus/                focus resolving and routing, window stack, floating windows
│   ├── Input/                hotkeys, Hypr remap, mouse tracking, verified tiled drags
│   ├── Orchestration/        action dispatch, polling, admission recovery, config routing, status export
│   ├── State/                window state cache, suppressions
│   ├── Workspace/            workspaces, displays, scratchpad, placement, layout restore
│   └── WindowManager.swift   wires everything together
├── Tiling/                   BSP trees, layout, the fit judge (LayoutFit), frame readback
├── Models/                   windows, keybinds, actions, persisted config
├── Persistence/              config I/O, schema migration, layout snapshots
├── Settings/                 SwiftUI settings panes
├── Welcome/                  onboarding + what's new
├── Shared/                   logging, constants, design system, coordinate helpers, asserts
├── Resources/                bundled assets
└── PrivateAPI/               bridging header + CGS/SkyLight declarations
```

## Component map

A map for first reading. It shows the main types and how they connect, not every
call. `WindowManager` builds all of them, so most types also reach back to it
through closures. A solid line is a direct reference. A dashed line goes through
a closure or a callback that `WindowManager` wires up. `FrameSizingAttempt` reaches
windows through an injected `FrameSizingIO`, which the engine supplies.

```mermaid
flowchart TD
    Keys(["Hypr key chords"]) --> Hotkey["HotkeyManager"]
    Links(["Menu bar, hyprmac:// links"]) --> WM
    Mouse(["Mouse and NSWorkspace events"]) --> WM
    AppEvents(["AX events"]) --> AXN

    subgraph Config["Configuration and state"]
        Settings["SettingsView"] --> UC["UserConfig"]
        UC --> CS["ConfigStore"]
        CUC["ConfigUpdateCoordinator"] --> UC
        LSS["LayoutSnapshotStore"]
        Cache["WindowStateCache"]
        FS["FocusStateController"]
    end

    subgraph Coord["User interaction and coordination"]
        Hotkey -.-> WM["WindowManager"]
        WM --> AD["ActionDispatcher"]
        WM --> MT["MouseTrackingManager"]
        MT -.-> TFR["TiledFocusRouter"]
        WM --> TDC["TiledDragController"]
        TDC --> TDH["TiledDragHandler"]
        AD --> FWC["FloatingWindowController"]
        AD --> Run["AppLauncherManager, CommandRunner"]
    end

    subgraph Workspaces["Workspaces"]
        WO["WorkspaceOrchestrator"] --> WSM["WorkspaceManager"]
        Scratch["ScratchpadController"] --> WSM
        LR["LayoutRestorer"] --> WO
        WSM --> DM["DisplayManager"]
    end

    subgraph Tiling["Tiling engine"]
        TE["TilingEngine"] --> BSP["BSPTree, LayoutEngine"]
        TE --> MSM["MinSizeMemory"]
        TE --> FRP["FrameReadbackPoller"]
        TE --> TDT["TiledDragTransaction"]
        FRP --> FSA["FrameSizingAttempt"]
        TDT --> FSA
        TDT --> FST["FrameSizingTransaction"]
        FST --> FSA
    end

    subgraph Discovery["Window discovery and accessibility"]
        AXN["AXNotificationService"] -.-> PS["PollingScheduler"]
        WDS["WindowDiscoveryService"] --> AX["AccessibilityManager"]
        WDS --> Cache
        AX --> HW["HyprWindow"]
    end

    subgraph Chrome["Visual layer"]
        FB["FocusBorder, FocusBrackets"]
        DO["DimmingOverlay"]
    end

    CUC -. "settings changes" .-> WM
    PS -. "poll" .-> WM
    WM -- "walk" --> AX
    WM -- "computeChanges" --> WDS
    WM -- "applyChanges" --> AD
    WM --> FB
    WM --> DO
    WM -- "save, restore" --> LSS
    WM -- "restore" --> LR
    LR -- "rebuildTree" --> TE
    AD --> WO
    AD -. "scratchpad" .-> Scratch
    AD --> TE
    WO --> TE
    Scratch --> TE
    AD --> FS
    TDH -. "capture, drop" .-> TE
    WM -- "tile passes" --> TE
    WM --> WO
    WM --> Scratch
    WM --> CUC
    WM --> AR["AdmissionRecovery"]
    AR -. "retry, float" .-> TE
    FSA -- "FrameSizingIO" --> HW
    HW --> OS(["macOS windows"])
```

Three paths to follow:

- **Hotkey:** `HotkeyManager` → `WindowManager` → `ActionDispatcher` → the service
  that owns the action. See "Hot path".
- **Discovery:** an app event reaches `PollingScheduler`, then
  `WindowManager.pollWindowChanges` walks the windows, `WindowDiscoveryService`
  computes the diff, and `ActionDispatcher.applyChanges` applies it.
- **Tiled drag:** `TiledDragHandler` runs the gesture through
  `TiledDragController` closures. `TiledDragTransaction` builds candidate trees and writes frames through
  `FrameSizingTransaction`, and `TilingEngine` publishes one only when it verifies. Nothing else changes a tree.

Update this map when wiring changes. Its edges were checked against the code at
`ff910c8`.

## Long-lived services

`WindowManager` constructs the dependency graph at app launch and
holds the only strong reference to most subsystems. The graph stays
live for the entire app lifetime. The process-wide singletons are
`UserConfig.shared`, `MenuBarState.shared`, `UpdateState.shared`,
`UpdateController.shared`, `LayoutSnapshotStore.shared` and
`DebugLogFile.shared`.

| Service | Responsibility |
|---|---|
| `WindowManager` | Orchestrator. Wires services, drives lifecycle, owns mouse monitors and observers, the display settle's timer, and the focus chrome refresh. |
| `HotkeyManager` | Session-level CGEventTap on a dedicated thread. Translates Hypr-key chords into `Action` values, dispatched to main. |
| `KeyRemapper` | hidutil-driven Caps Lock → F18 remap so the Hypr key produces clean keyDown/keyUp events. Adds and removes only its own `UserKeyMapping` entry, and gives the list to a keyboard that arrived without a copy (see "Caps Lock remap"). |
| `PhysicalKeyMonitor` | IOHIDManager read of the physical Caps Lock key, on the tap thread. Lets `HotkeyManager` ignore the F18 release macOS sends on Control up (see "Physical Caps Lock read"). Its keyboard access comes with Accessibility. |
| `HyprMissWatch`, `HyprMissResponder`, `SecureInputNoticeController` | A physical Caps Lock press with no `hypr ↓` within 150 ms: one rate-limited log line naming the likely cause, a fix for a disabled tap or a lost remap, and a notice when another app holds secure input (see "Missed Hypr presses"). |
| `AccessibilityManager` | AX bridge. Enumerates windows, resolves the focused window, picks directional neighbors. |
| `DisplayManager` | NSScreen tracking and CG ↔ NS coordinate conversion. |
| `ActionPolicy`, `ScratchpadActionRoute` | Pure gates a pressed action passes before `ActionDispatcher`. `WindowManager.handleAction` runs the effects. |
| `DisplaySettle` | Pure decisions behind the display-change debounce. `WindowManager` keeps the timer, suppressions and reconcile. |
| `FocusResolution` | Which window an action applies to, and what counts as selectable. Candidates are scoped to the cursor's workspace, except a held user activation (`heldUserActivation`). |
| `FocusResolver` | Runs those queries against live state, and repairs focus on a bare Hypr press. A window the user brought forward (Cmd-Tab, a Dock click, recorded with `FocusStateController.recordUserActivation`) stays the target on any visible screen while its app is in front and nothing else took focus. Otherwise the press used to focus the tile under the cursor on the other monitor. |
| `WindowPlacement` | Classifies windows, distributes them across workspaces, and keeps hidden workspaces parked. |
| `WorkspaceStatusPresenter` | Read-only views of workspace state: menu bar, overview, status export, state dump. |
| `TiledDragController` | Capture and drop wiring for `TiledDragHandler`, the live drop preview, and what a finished drop owes. |
| `TiledDragFeedbackCoordinator` | Holds a degraded drop's error until a later layout settles it. |
| `FloatingDimDragTracker` | Keeps the dim's carve and the floater outline on a floater while it is dragged. `FloaterDragFollow` decides which of the two follow. Reads the floater's frame from the window list (`WindowStacking.bounds(of:)`) on every drag event, not from AX. The cursor delta off the press stands in only when a read misses: the window server holds a dragged window under the menu bar and above the Dock, and an app that drags its own window lags the cursor. |
| `ChromeFrameFollow` | Moves the chrome with a window that moved or resized: the app's own move, another tool's AX write, a drag, or a frame HyprMac wrote landing late. `AXNotificationService` hands it each move and resize. One follow per run loop turn reads the window list for each window with chrome; a window the list still shows at the old spot is read again a frame later, up to six times. A full refresh (occlusion, dim) runs 0.12 s after the last move. No timer runs between events. |
| `DockAffordance` | What an outside app activation (Cmd-Tab, a Dock click) does when none of that app's windows are on screen: switch to the workspace of the window macOS made key, else the app's lowest hidden one. `UserActivationFocus` in the same file names the window HyprMac focuses after it: the key window, on a switch and on the same workspace alike. A switch's remembered tile never replaces it (#123), and a bare Hypr press keeps it, even with the cursor on another screen. The switch passes the app's pid (`activatedPID`). Right before it focuses its pick, it asks that app for its key window again (`UserActivationFocus.switchKey`, #126). When that is the pick, macOS already made it key, and the switch writes no focus: a write there took the keyboard back from a pop-up the app made key a moment later. When the app made another window key meanwhile (a pop-up it opened as it came forward, or a new window), the switch neither focuses nor raises the pick, and the window keeps the keyboard and stays in front. An admitted window counts only while it is on screen. A window not admitted yet always counts: an app can make a new window key about 20 ms before the window list shows it, and a switch that waited for the list took the keyboard back. With no key window, or one parked on a hidden workspace, the switch focuses the pick as before. An admitted window takes the record and border at once; one not yet admitted takes them on admission (`new-pop-up`, `new-window`). Applies to any window the app made key, not only pop-ups. The cursor goes where that focus lands (`UserActivationFocus.switchWarp`): onto an admitted kept window instead of the pick. Left on the pick, it sat over the window behind the pop-up, and hover focus took that window on the next small move. Admitted here means HyprMac gave the window a workspace. The switch's walk also reads a window the app just opened, and a new tile's frame there is where the app put it before HyprMac tiled it. A kept window not yet admitted has no settled frame, so the switch warps onto the pick and leaves a claim (`WorkspaceOrchestrator.switchCursorClaim`). The app's next window to turn key (`adoptFocusedNewcomer`: the kept window, a late pop-up, a new window) takes the cursor, but only while it is still where the switch put it (`UserActivationFocus.newKeyCursor`). The window the switch warped onto counts too, unless the cursor is still on it. A user who moved it keeps it. Another switch, or another app coming forward, drops the claim. The keep-cursor setting applies as before: when the switch warps onto no window, nothing is claimed. A Hypr+number switch has no `activatedPID` and is unchanged. |
| `WorkspaceManager` | HyprMac's ten virtual workspaces, screen↔workspace mapping, home-screen affinity. |
| `TilingEngine` | One BSP tree per `(workspace, screen)`, verified sizing, smart insert, keyboard swap, and candidate drag commit. |
| `FloatingWindowController` | Float / tile toggle, cycle, raise-behind (with `RaiseBehindThrottle`), the click re-raise, auto-float predicate, and the live re-apply of a float or tile rule change (`applyRuleChange`). |
| `FloatingRuleCommands` | The rule edits behind the window rules overlay (Hypr+I) and the failed-tile prompt. Each acts on the window id it was opened for. Edits the config only; `WindowManager` watches the rule lists and re-applies (see "Float and tile rules"). |
| `WindowRulesOverlayController` | The Hypr+I card over one window. `WindowRulesOverlayModel` holds its rows and keyboard and click state. |
| `FailedTilePromptController` | The once-per-app offer after admission recovery floated a new window in place. `FailedTilePromptPolicy` decides. |
| `ScreenRecordingAccess` | Screen Recording for Keep floating windows in front, as onboarding, Settings and What's New show it: granted, not granted, or granted but waiting on a reopen (a fresh `--check-screen-recording` copy of the binary answers that). Holds the Reopen HyprMac hook `AppDelegate.reopen` sets. |
| `OwnPanelTracker` | HyprMac's own panels (menu bar panel, rules overlay); hover focus pauses while one is visible. |
| `UniversalControlHold` | Where Universal Control has the keyboard, from its notify key (`…universalcontrol.inputstate`, bit 0x1), or from it being the front app until that key publishes. While the keys are on the other device, hover moves only the dim, border and record; the front switch waits. A click here hands the keys back and lands as usual; a hand-back with no click fronts hover's pick (debugging.md, "Keys go nowhere after Universal Control"). |
| `MouseTrackingManager` | Focus-follows-mouse, refocus-under-cursor, menu and popup suppression. Hover and clicks stop at a HyprMac window that takes the click (Settings, the Colors panel); click-through chrome and stand-ins are looked through. |
| `TrackpadSwipeTap`, `SwipePicker`, `SwipeRing`, `SwipeDirection`, `TrackpadGestureSettings` | Settings → Mouse → Swipe between workspaces. A listen-only session tap on gesture events, installed only while the switch is on and HyprMac runs (pause and quit remove it, and cancel a swipe in flight). Three non-resting fingers moving mostly sideways past a 4% dead zone start a pick on the focused display (`WorkspaceStatusPresenter.focusedScreen`, the compact badge's rule). `SwipePicker` (pure, no AppKit; constants and reasons in `SwipePicker.Tuning`) turns finger travel into steps: detents with hysteresis, and velocity gain up to 1.6× once the overview shows. The overview stays hidden until the swipe is clearly a pick: past the 0.2 s flick window with fingers down, and either slow for 0.15 s or two steps out and still heading out (a timer covers still fingers that send no frames). A lift before that is a flick: at most one step, switched straight along `workspaceOverviewRing` with no overview, and a flick out and back switches nothing. Once shown (`WorkspaceOverviewController.beginSwipe`), every finger up opens what is shown. Both go through `performUserAction(.switchWorkspace)` and so every gate. `SwipeRing` walks the overview's cards in their order (1–10) and wraps. `SwipeDirection` (Natural: the cards move with the fingers; Inverted: the selection does) turns the steps. Lift on the current workspace, Esc, a fourth finger, or a display change (`screenParametersChanged`, or the display gone at lift) switch nothing. With macOS three-finger drag on it does nothing. `TrackpadGestureSettings` reads both trackpad domains for the Settings row's red conflict line and for `SwipeConflictNotice`, a one-time HUD per conflict kind (UserDefaults `SwipeConflictNoticesShown`), checked at launch, on activation and when the stage closes, never while onboarding or the tutorial shows. Needs only Accessibility, like the physical Caps Lock read. |
| `TiledFocusRouter` | Focus for hover, Hypr+Arrow, Hypr keydown and the focus invariant. Puts floaters an old tile covers back on top, then focuses and lifts the target. |
| `WindowStacking` | Rules over the CG window list: the frontmost app's open popup, pointer hit-test, floaters above or below a tile, the tiles covering each floater, and the rect-strip `subtract` that `FocusBorder` shares. Pure apart from `onScreen()` and `bounds(of:)`, which read the list. `bounds(of:)` returns one window's current frame. |
| `TiledDragHandler` | Owns captured press/release state, cancellation, and verified cache updates. |
| `LayoutTreeCodec` | A tree's shape to and from its saved form. Builds fresh nodes only. |
| `PassBudget` | The time one verified attempt's forward passes share. Rollbacks stay outside it. |
| `RollbackPlan` | Which windows a refused layout's rollback puts back. |
| `CrossScreenWriteOrder` | Whether a window crossing screens is sized before it moves, or moved first. |
| `NewcomerRefusal` | Which newcomers an admission retry leaves out. |
| `LayoutFit` | Whether a tree fits its rect on the windows' known floors, and a change that makes it fit. Pure. Background passes run its ladder when next's tree can't fit (see "Tiling"). |
| `GeometryLedger` | The unverified and vacated marks on each tree's key. |
| `ParkAttempt` | Parks windows by position and checks they stay hidden. |
| `TiledDragTransaction` | Builds isolated insertion, swap, or resize candidates, within one tree or across two monitors' trees, and verifies frames before commit. |
| `TiledDragTargetResolver` | Finds the tile under a pointer, or the nearest tile for a release on another monitor, and the edge of it. `TiledDropPlanner` calls it. |
| `TiledDropPlanner` | Picks a tiled drop's target tile and edge. The drop and its live preview both call it, so they cannot disagree. |
| `TiledDragPreviewSession` | Throttles the live drop preview: at most 60 updates a second, the last move held, a redraw only when the landing rect changes. |
| `TiledDropPreviewPanel` | The click-through, floating-tier panel that draws the drop preview in the user's focus color. |
| `FrameSizingAttempt` | Bounded AX writes and complete frame readback through an injected clock and IO surface. |
| `FrameSizingTransaction` | A candidate attempt, then a rollback to the original frames when it fails, with one retry after an AX timeout when the caller asks. `TiledDragTransaction` uses it. |
| `AXFrameWriteBatch` | Brackets a window's frame writes: sets the app's AX messaging timeout and turns `AXEnhancedUserInterface` off for the writes, then restores it. |
| `FocusBorder` | Visual focus indicator. Persistent panels at `.floating` level with occlusion masking; a mark on a window above that level (a modal dialog on layer 8) goes one level above the window (`ChromeLevel`). Also owns one outline panel per visible floater, when `UserConfig.floaterMarks` says so (`FloaterMarkStyle.resolve`: the user's choice, else a default from the stand-in switch and the focus indicator). `WindowManager.refreshFloatingBorders` feeds it one floater set and one occlusion pass; `ChromeFrameFollow` moves one outline, the border, the brackets or the red flash between those. Before a floater's Hypr+T tile attempt its outline, the border or brackets on it, the dim and a red flash still up on it (`TileAttemptChrome`) are ordered out with no fade and a `CATransaction.flush()`, because the attempt blocks the main thread and AppKit hands window ordering to the window server only at the transaction's commit. The reason pill on a red flash (`flashError`) or an info flash (`flashInfo`) is sized by `MessagePillLayout`: one line when the text fits the window's width less 12 pt margins, otherwise wrapped onto more lines, never narrower than 160 pt and never wider than the screen. A pill wider or taller than its window grows the flash panel around it while the red border keeps the window's rect. |
| `FocusBrackets` | Corner brackets shown around the focus target while the Hypr key is held. They take the floating color on a floater (`FocusMarkColor`). `CornerMarkGeometry` builds the corner paths. |
| `DimmingOverlay` | Dim mask over non-focused tiled windows; one panel per display at `.floating - 1`. A floater's cutout covers only the part of it that is in front. |
| `CursorManager` | Cursor warp via `CGWarpMouseCursorPosition` + reassociate dance. |
| `AppLauncherManager` | Launch-or-focus path for the `launchApp` action. |
| `CommandRunner` | Runs the `runCommand` action's command line directly through `Process` — tokenize, resolve the program, launch. Never a shell. |
| `KeybindOverlayController` | HUD panel listing every active keybind (`Hypr+K`). |
| `ScratchpadController` | The scratchpad layer: windows on a scratchpad's pseudo-workspace, parked until summoned. One layer is up at a time (`activeID`, from `WorkspaceManager.visibleScratchpad`). The summoned set, last shown frames, shown screen and focus before the show belong to that layer; the MRU is kept per `ScratchpadID`. `members(of:)` is a scratchpad's assigned windows, parked or not; `summonedIDs` is what is on screen; `contains` means "in any scratchpad". Showing one while another is up swaps them: the other parks, the scrim stays, and focus before the first show is kept for the put-away. A window of an app a scratchpad owns is adopted there (`adoptPinned`, which `enroll`s and then parks or shows), and a new one brings its layer up. A swap parks the old layer only after the new one is lit above the scrim, so the scrim never shows empty, and `show` refuses a scratchpad with no member on screen. A custom scratchpad's key (`pressKey`, the tables in `ScratchpadKeyPlan.swift`) brings its strays back and shows, or revives its apps and waits on `pendingSummon` for a returning window. `reconcileHomes` moves windows whose app moved to another scratchpad there, and releases the rest left in a custom scratchpad their app no longer lives in onto the workspace under the cursor; `ConfigUpdateCoordinator.onScratchpadHomes` runs it when a custom scratchpad's apps change. |
| `ScratchpadID` | Names a scratchpad by its pseudo-workspace number: main is 0, custom ones start at 101, and 11 to 100 is no scratchpad. `isScratchpad(_:)` answers "any scratchpad" from the number alone; code that means "this one" compares IDs. Nothing compares a workspace number to 0. Custom ones come from `config.scratchpads` (`docs/keybinds-and-actions.md`). |
| `WorkspaceOverviewController` | The overview panel (`Hypr+O`), the workspace-switch HUD and the status HUD. |
| `ScreenshotPickerWatcher` | Says when macOS's screenshot picker is open, from the `screencaptureui` launch, or a fork of an app that runs `screencapture` itself (CleanShot), and the picker's overlay in the window list. The dim stays down until it closes. |
| `WindowCornerRadius` | The one global window corner radius for borders and dim cutouts. |
| `StatusExporter` | Off by default. Writes `state.json` and runs the optional hook (`docs/status-bar.md`). |
| `AlertHosts` | The second window macOS 27 draws each standard alert in, read as the alert itself (see "Pop-ups"). |
| `WindowAdmissionFilter` | Decides which AX windows discovery keeps, and which float as pop-ups (see "Pop-ups" and "Quick Look previews"). |
| `TabSwitchPairing` | Pairs a window that left with one of the same app that took its frame: a native tab switch. Discovery reports it in `WindowChanges.tabSwitches`, and `TilingEngine.handOverLeaf` hands the leaf over (`docs/tiling-algorithm.md`, "Native tabs"). |
| `DestroyRecheck` | Bounded re-poll after a destroy notification whose poll saw nothing gone: up to 2 more polls, 0.35 s apart. |
| `KeyConflict`, `SystemShortcuts` | The check every chord recorder runs before Save (the scratchpad key sheet, the Keys tab, the app launcher). A taken chord can't be saved, and the caption names its holder: a HyprMac bind or a macOS shortcut. `SystemShortcuts` reads the macOS list. See "Shortcut conflicts" in `docs/keybinds-and-actions.md`. |
| `SettingsWindow`, `SettingsRoute` | Opens Settings from AppKit code (a reopen, What's New). `show(_:at:)` picks a section and scrolls to a `SettingsAnchor` in it. |
| `ExternalCommand` | Parses `hyprmac://` links (`docs/external-control.md`). `WindowManager.handleExternalURL` runs them. |
| `LoginItemController` | Launch at login through `SMAppService.mainApp`. |
| `SingleInstance` | Lets one copy run per user, release or Debug. A second copy quits in `HyprMacApp.init` (see "Single instance"). |
| `UpdateController` | Owns the Sparkle updater and is its delegate (see "Updates"). Not in the debug variant. |
| `UpdateState` | The pending-update notice the menu bar shows, plus `IdleInstallPolicy` and `UpdateWindows`. No Sparkle, so every variant builds it. |
| `ExperimentalFeature`, `ExperimentalSettings` | The switches in Settings → Advanced → Experimental. `ExperimentalFeature.all` is the one list the card, its search entries and the checks read; the card hides while it's empty. A check calls `ExperimentalSettings.shared.isOn(_:)`. See "Experimental switches" in `docs/release.md`. |
| `RelaunchHandoffStore` | Owns `relaunch-handoff.json`: where every window was when an update quit HyprMac. Read once at the next launch. |
| `FrameReadbackPoller` | Runs candidate, adjusted and restoration passes over `FrameSizingAttempt` and classifies the readback into conflicts and min-size evidence. |

Tiled drags use `TiledDragHandler`. `ProbeFrame` is a Debug-only `--probe-frame` diagnostic.

## Orchestration layer (Core/Orchestration + Core/State + Core/Focus + Core/Discovery)

These types decompose what would otherwise be a monolithic
`WindowManager`. Each owns one concern and exposes a small surface:

- **`WindowStateCache`** holds the eight window-keyed stores that
  classify a window's lifecycle: `knownWindowIDs`,
  `floatingWindowIDs`, `originalFrames`, `windowOwners`,
  `hiddenWindowIDs`, `reservedHiddenWindowIDs`, `tiledPositions`,
  `cachedWindows`.
- **`FocusStateController`** owns the canonical "last focused" id and
  passes through the focus-border tracked id.
- **`SuppressionRegistry`** is a tiny date-gated key-value store for
  short-lived "don't react to X for Y seconds" flags
  (`activation-switch`, `mouse-focus`, `workspace-transition`). It also
  holds one-shot notes (`expectActivation`), so an app activation HyprMac
  caused is not read as the user's.
- **`PollingScheduler`** owns a slow (10s) reconcile timer plus a
  coalescing token that funnels event-driven `schedule(after:)` requests
  down to a single in-flight call. A request for an earlier fire moves
  that call up, so a hold's five-second expiry poll never delays an event
  poll. The timer is a safety net — it catches
  apps that refuse AX observers, notifications the observer layer missed,
  and external moves nothing else reports; `AXNotificationService` events
  are the primary trigger. WindowManager suppresses polling while the mouse
  is down, a tiled release is finishing, or a workspace transition is active.
  The drag finishing flag lasts through the deferred settle and verified
  transaction rather than expiring after a fixed timeout. A suppressed fire
  is deferred, not dropped: it asks again every 0.3 s, or at the end of the
  workspace transition when that comes sooner. A deferral that finds the
  press flag set with no button physically down twice, 0.25 s apart, clears
  the stale press (a missed mouse-up) so the poll can run.
  A window create walks only when a look says a walk can do something
  (`CreatedWalkGate`). Most creates can't: 673 of 799 create walks on a
  MacBook found nothing. The look runs at the old 0.2 s debounce, with a
  burst sharing one look, and again 0.3 s later, where the create poll's
  blind retry ran. It reads the on-screen ids, describes only the ones
  discovery does not hold, and checks the event's own element. It walks for
  an on-screen window of the app that discovery neither knows nor filtered
  out, on any layer the walk reads (0, 3 and 8, so dialogs and file panels
  count); for a known window whose held AX element no longer answers (an
  app that ordered it out and back in; only a walk adopts the new element);
  or when the element's id does not read. The event's own element is no
  test for that: TextEdit's differs from the one the walk lists, and both
  answer. The walk is then a *trailing* poll: when a poll is
  already due sooner, that one still runs and a second runs at once. A
  window that shows after both looks meets the 0.5 s window-list tick, as
  it met nothing but the tick after the blind retry before. A deminiaturize
  still polls at 0.2 s without a look. Each poll
  carries its triggers (`PollTrigger`) for the log lines. New-window work
  (`create`, `new-window`, `follow-up`, `focus`, `ax-retry`) also gets its own
  attempt at its deadline: under a finished workspace switch's hold it runs
  the admit-only pass instead of waiting (see "Suppression timing").
- **`DiscoveryFollowUp`** watches an app after a create look decides to
  walk (or a focus
  or main-window event that showed an unseen window) until a poll admits a
  window of that app. A poll that misses asks for another at 0.3, 0.6 and
  1.2 s. The first retry after a create is blind; later ones need an
  on-screen layer-0 window of the app that discovery does not know. Two
  kinds of window are not that evidence: one the last walk read and its
  filter dropped (`AccessibilityManager.filteredWindowIDs`; a role read the
  app did not answer is no filter answer and stays unknown), and one an
  earlier watch gave up on, while it stays on screen. A
  focus or main-window event on an already known window polls only when the
  app has such a window that no poll has walked past yet, so a window
  discovery rejects costs one poll, not one per focus change. Walked past
  means the walk looked at it (`AccessibilityManager.lookedAtWindowIDs`):
  it was in the walk's own window-list snapshot and its app's window list
  answered. A window that showed after that snapshot, or one of an app the
  walk skipped or that stalled, stays askable by hover, focus and the tick.
- **`UnseenWindowWatch`** finds windows no event announced, for apps that
  post no AX event when a window opens. Hover reports the unknown layer-0
  window on top under the pointer (`MouseTrackingManager
  .onUnmanagedTopmost`), at most once a second per window. A 0.5 s tick
  (`PollingScheduler.onListCheck`) reads the on-screen ids only
  (`WindowStacking.onScreenIDs`, `CGWindowListCreate`, about 0.1 ms of
  CPU) and describes just the ids discovery does not hold and the tick has
  not settled. Both go through `DiscoveryFollowUp.ask`, so each window costs
  one `new-window` poll and one watch. A closed window back on screen
  under its old id counts as unknown (`DiscoveryFollowUp.heldIDs` leaves
  out only hidden windows that keep a slot), and the tick asks for an
  accessory app's window once it is big enough for the walk to read. The
  tick also polls once when a known window leaves the on-screen list
  (`departures`), so a close from an app that sends no destroy event
  doesn't wait for the reconcile.
- **`AXNotificationService`** owns one `AXObserver` per regular app, plus
  one for any other app as soon as discovery admits a window of it, and
  translates their AX notifications (window created / destroyed /
  miniaturized / deminiaturized, focused-window changed, main-window
  changed) into `schedule(after:)` calls on `PollingScheduler`. Window
  moved and resized go to `ChromeFrameFollow` with the window's id and
  never schedule a poll. Apps
  report changes instead of being polled, so the discovery diff runs
  only when something changed. App-level subscriptions attach on
  `attachToRunningApps` / `attach(pid:)`; window-level ones attach lazily
  via `ensureWindowSubscriptions(for:)` after each discovery pass. Each
  refused registration is retried on its own on later polls, up to five
  tries, and running out logs at notice. The app element gets the walk's
  0.25 s messaging timeout, so an app still launching costs a quarter
  second per pass, not five full timeouts. A pass stops at the first add
  the app leaves unanswered; the names it did not ask keep their tries, and
  polls leave that app alone for a second. Retries ask in
  `appNotifications` order, window-created first (#119). Same
  architecture as yabai / AeroSpace.
- **`WindowDiscoveryService`** runs the diff between the previous and
  current AX snapshot. Owns the lifecycle/classification cache
  mutations on the discovery path; surfaces the rest in a
  `WindowChanges` value the dispatcher applies.
- **`WorkspaceOrchestrator`** sequences the workspace switch, the moves to a
  workspace or a monitor, the dedicated workspace transfer and a layout restore's batched
  moves, on top of `WorkspaceManager` and `TilingEngine`. It also makes the
  checks those moves need first, such as the count limit on a hidden
  destination.
- **`ActionDispatcher`** routes `Action` values to the services that
  handle them and runs the post-discovery apply-loop
  (`applyChanges`).
- **`AdmissionRecovery`** finishes newcomers a failed tile pass stranded:
  bounded retries, then a float in place. It also retries a key whose
  gap-filling pass failed on an AX error (`docs/tiling-algorithm.md`).
- **`MinimaRevalidation`** holds the markers for a learned minimum that a
  move to a hidden workspace will test on its reveal.
- **`TiledDriftMonitor`** re-applies a layout once when an app takes back a
  frame on the same screen. The poll drives it; it has no timer.
- **`ConfigUpdateCoordinator`** routes settings changes to layout or chrome.
- **`RetileAllPlanner`** and **`WorkspaceHomeResolver`** are pure rules for
  redistribution and for each workspace's home screen.

## Hot path

Hotkey trigger:

```
HotkeyManager.eventTap (CGEventTap, dedicated thread → dispatched to main)
  → WindowManager.performUserAction  (pause rule, toggleTiling)
  → WindowManager.handleAction       (display-settle drop, scratchpad rules, overview)
  → ActionDispatcher.dispatch
    ├ WorkspaceOrchestrator      (workspace switch / move)
    ├ FloatingWindowController   (toggle / cycle / raise)
    ├ ScratchpadController       (show / hide / send)
    ├ TilingEngine               (swap / split toggle / resize / retile)
    ├ AppLauncherManager         (launch / focus)
    └ CommandRunner              (runCommand)
        ↓
WindowStateCache and FocusStateController mutations
        ↓
TilingEngine.applyVerifiedLayout (verified passes via FrameReadbackPoller and FrameSizingAttempt)
        ↓
FocusBorder, FocusBrackets, DimmingOverlay (visual layer)
```

The write gate in `applyVerifiedLayout` first builds the tree 67cf0c6
would write and checks it against the evidence floors. When it meets
them, the pass writes it and the `LayoutFit` ladder never runs, so a
steady retile or poll adds no judge work. When it does not, the gate
checks whether every window already stands on its plain layout, and
accepts the pass in place when they do. Only a pass that has to reshape
pays for the judge. The `took=` field of its `layout fit:` line says how
long that took.

The menu bar calls `handleAction` directly, and `hyprmac://action` links call `performUserAction`.
A `togglesplit`, keyboard resize or keyboard swap the engine refuses and
rolls back gets one red shake from `ActionDispatcher`, on the window that did not fit
(`docs/tiling-algorithm.md`, "A refused layout key"). Background passes never shake.

Polling / discovery (parallel):

```
AXNotificationService (per-app AXObserver)     ┐
NSWorkspace notifications (launch/hide/…)       ├→ PollingScheduler.schedule(after:)
PollingScheduler.timer (10s reconcile net)     │        (coalesced)
UnseenWindowWatch (hover, 0.5s id diff)        ┘
  → WindowManager.pollWindowChanges
    → AccessibilityManager.getAllWindows
    → AXNotificationService.ensureWindowSubscriptions   (window-level subs)
    → WindowDiscoveryService.computeChanges
    → ActionDispatcher.applyChanges
    → TiledDriftMonitor (only when the poll did not retile)
    → WindowPlacement.repairParkedWindows
    → DiscoveryFollowUp.afterPoll  (re-poll an announced window still missing)

  under a finished workspace switch's hold, for new-window work only:
  → WindowManager.admitNewWindowsDuringHold
    → AccessibilityManager.getAllWindows
    → WindowDiscoveryService.computeAdmissions   (never-known ids only)
    → ActionDispatcher.applyAdmissions           (assign, retile, focus)
    → DiscoveryFollowUp.afterPoll
```

Per-app AXObserver notifications are the primary discovery trigger; the
10s timer only backstops missed events and observer-refusing apps.
A window the walk could not read — its app failed the window-list read,
or its frame read failed — is reported on
`AccessibilityManager.unreadableWindowIDs` while the window server still
shows it. Discovery holds such a window in every store: not gone, not
hidden, not returned. The tile pass keeps its leaf and writes no frame to
it, and the poll that reads it again retiles its key once. A later walk
that reads the window ends discovery's hold on it too, without waiting for
that poll (`AccessibilityManager.readWindowIDs`). A switch does not wait
for the poll at all, see "Reveal retry" below. When the list answers but
one of its elements does not (its role read fails with anything but "no
such attribute", "no value" or "element gone", or its id and frame both
fail), the walk can't tell which window that element is, so every
on-screen window of the app it did not read is held the same way (#98).
A role read that timed out used to count as "not a window", which hid a
window right after its app recovered. The walk sets
a 0.25 s messaging timeout on the elements it reads, so a stalled app
costs a quarter second and is held rather than judged. An app whose
window list timed out is not asked again until a backoff is up, half a
second doubling to eight (`StallBackoff`), and only one stalled app is
asked per walk, the one asked longest ago, so a walk pays at most one
timeout however many apps are stalled and no app starves another. A
stalled app the window server shows with a window discovery does not know
(seen by a poll, a `windowCreated`, hover or the window list tick) is asked
on the next walk, backoff or not, ahead of stalled apps with nothing new;
up to two such apps a walk, two quarter-second timeouts inside the budget.
Each new window earns one early ask, and a failed early ask leaves the
backoff where it was, so an app napping behind a window it already showed
is asked no more often than before. A walk
also has a 500 ms budget (`WalkPacing`): past it, only apps known to
answer fast are asked, and the rest are held and go first next walk. The
walk logs its duration and what it
skipped at debug (`AX walk:`). `AXWindowMatcher` pairs AX windows with
CG ids: an id the SPI names is used only when that window is on screen and
free, and never swapped for another when it is real; only an element whose
SPI failed falls back to the nearest on-screen window, within 64 points.
Nothing reports when a skipped app can be asked again or a window that
was not ready becomes ready, so `WindowDiscoveryService.secondsUntilARetryIsDue`
tells the poll when to run again: a backoff's end, a budget skip, a few
quick looks at a new window that was unbound or unreadable, and the
re-checks of a window floated for a fixed size, which goes back to tiling
if it turns resizable. A missing
window its app still lists, neither minimized nor hidden with the app —
another Space, a stale snapshot — is held
the same way for five seconds (`WindowDiscoveryService.listedHoldSpan`)
and hidden once it passes; a tile pass in between keeps its
leaf, so the excursion leaves the layout untouched, and the poll that
ends the hold is asked for when it runs out. An app's AX window list holds
only the current Space's windows, so a missing window AX calls absent is
also asked of the window server (`WindowSpaces.answers`, SkyLight): one on
a Space its display does not show is not a close. Behind a native
full-screen Space it is held for as long as that Space is in front. On
another desktop Space it is held the same way (`heldOnOtherDesktopIDs`),
unless a tile on the desktop shown now belongs to its workspace: then it is
hidden at once with its slot reserved (`makingRoom`), and floaters never are.
A switch that runs before any poll has judged the missing windows asks the
window server itself, once per walk (`WalkSpaceMisses`), so its tile pass
keeps their leaves. A window in native full screen on its own Space, with
the desktop shown, gets no hold: it is hidden with its slot reserved in the
poll that shows the desktop, so its leaf is gone before the desktop tiles are
written again (`OffSpaceStanding.onHiddenFullScreen`, from the Space type
SkyLight reports). Either way it comes back as the same window: no
reopen, no drift, its slot and hand choice kept. The full-screen window
itself has a gap of its own: leaving full screen, its app lists none of its
windows for up to a few seconds while the window is on no hidden Space, so
AX reads it as closed. Discovery remembers which known windows the last
poll found on a shown full-screen Space
(`WindowSpaces.onShownFullScreenSpace`, one window-server question per poll
unless such a Space is shown), and one of those that goes missing gets the
five-second hold whatever AX says. It comes back with no reopen, so the
window rules do not run again and its slot and floating choice stay. One
still missing after the hold is a close as before. A reserved hidden window
still asked about carries one `ReservationCheck`: `unverified` (AX could not
answer when it went) or `offSpace` (the window server had it on another
Space). `ReservationCheck.step` is the only transition: seen on another
Space it stays `offSpace`, a failed Space question keeps an `offSpace`
window, and otherwise AX decides, so once the window server has the window
on no hidden Space and AX does not list it, it is a close and the slot
goes. A window on screen that the walk could not read is not judged that
cycle. What the window server said is sticky: a missing window it once had
on another Space keeps that standing (and its hold) through a failed or
missing answer, and a reservation takes an off-Space answer even while the
walk backs off its app. Only an answer placing the window elsewhere, its
return, or the existing timeouts end it. A
window on no Space (ordered out, destroyed) is judged by AX as before, and
so is one the window server did not answer for: a failed query never reads
as more closed than AX alone did before Spaces were asked. An expired
five-second hold keeps its start time, so the mass-gone guard's skipped
polls do not restart it. `TilingEngine` owns the
hold: `heldWindowIDsSource` names the windows the walk could not hand
over, every pass asks it and holds the members its list does not carry,
so a retile, a move onto the workspace, a scratchpad show, the recovery's
passes and the drift re-apply all keep the held leaf, and no caller can
forget it. What discovery holds is not collected from the reasons above:
`heldWindowIDs` is every known window the last walk missed. One the cycle
judged gone is no longer known, so nothing can be missing, known and not
held, whichever path the cycle took. A cycle the mass-gone guard skips
holds all it missed. `DiscoveryModelTests` checks that over every short
sequence of events. A pass given no list (a removal such as a send to the
scratchpad, a resize, a swap, a split toggle, a force insert) holds every
member of its tree the source names, so it neither reads a hung app's
window nor writes to one on another Space. A layout restore keeps a held
member of the live tree as an incumbent instead of dropping its leaf.
While the session is locked, the displays sleep, or the user session is
switched out, `computeChanges` treats a missing window as no evidence and
skips the cycle, and `pollWindowChanges` stops there. It does so before
any hold is looked at: a hold is a span of time, and one still open when
the interruption begins starts over after it. Until it ends every known
window counts as held, so an app that quits before the first poll of a
lock retiles nothing away;
`WindowManager.systemInterruption` opens and closes that span.

### Reveal retry

A switch reveals the incoming workspace from the walk it took first. An
app busy at that moment (a browser handling "back to tab" from picture in
picture, Messages activating from a Dock click) fails that walk, and its
windows stay in the hide corner: a floater has no handle to restore, and a
tile is held by the switch's tile pass. The poll that would repair them
waits out the 1.5 s transition hold and the app's stall backoff, which
left a tile parked for up to eight seconds.

`WorkspaceOrchestrator.retryReveal` asks just those apps again, every
100 ms for 15 tries, with a 50 ms timeout
(`AccessibilityManager.revealRetryWindows`). A tile joins when the engine
holds it on the incoming workspace (`TilingEngine.heldMembers`) and the
switch's walk could not read it, so a tile held as off on another Space
does not. When the app answers, its stall backoff ends
(`noteWindowListAnswered`). A floater gets its saved frame back. A tile
gets its frame from the engine: the retry walks again, and if the walk
reads the tile, releases the engine's hold record and retiles the visible
workspaces from that walk. The retry runs no drift detection and no park
repair, since frames read inside the transition hold are not settled. A
window moved, closed, hidden again or on a workspace another switch hid
leaves the retry, and a ghost never joins it. The switch asks for a repair
poll when it starts a retry (`onRevealMissed`), and again when the retry
gives up. `isSwitchSettled` stays false while a retry is pending. The
switch's focus pick is unchanged: a held tile does not take focus when it
comes back.

The switch focuses, in order: the window the caller asked for
(`preferredWindowID`), the floater that had focus when that workspace was
last left (`departedFocusedFloater`), the maximized tile, the tile that had
focus when it was left (`departedFocusedTile`), the first tile, then any
window. The floater comes back in front, the way the user left it. A tile
focused when the workspace was left clears the floater's entry, so the
floaters tuck behind it as usual. "Left" means hidden by a switch while
focused, or focus moving to a window on another workspace: a switch to the
workspace showing on another monitor, the mouse or a direction key
(`noteFocusLeft`, fed by `FocusStateController.onMove`). A press for a
workspace already showing keeps the window that has focus there. When focus
is on another monitor, it takes the same remembered floater or tile instead,
ahead of the first tile. Neither has
a setting; 0.30 betas had them behind the Experimental switch "Return to the
window you left", and the `HyprMacExperimental.returnToLeftWindow` key it
may have left is never read. A floater whose reveal kept its saved frame (its app could
not say whether it is in full screen) is still parked, so the switch skips it
and takes the usual pick. `stop()` puts such a floater back on its saved frame
(`WorkspaceManager.pendingRevealFloaters`), the same as a window on a hidden
workspace.

## Ownership rules

- **`WindowStateCache`** is the only owner of window-keyed
  classification / lifecycle dicts. Other services read it directly
  and mutate it through the cache.
- **`FocusStateController`** is the only place "last focus intent"
  lives. Every focus action records its result here.
- **`SuppressionRegistry`** owns date-gated suppressions and expected-activation notes only.
  Same-stack reentrancy guards (e.g.
  `FloatingWindowController.isRaising`) and in-flight coalescing
  tokens (e.g. `PollingScheduler.pendingPoll`) deliberately do not
  live here.
- **`TilingEngine`** owns the BSP trees. Nothing else mutates
  `tree.root`. Outside state reaches it through closures `WindowManager`
  wires: `heldWindowIDsSource` (the hold), `pendingRecoverySource` (the
  recovery's pending set) and `splitTargetSource` (the focus record, the
  tile a new window splits).
- **`WorkspaceManager`** owns the workspace↔screen mapping. Nothing
  else writes `monitorWorkspace`. Homes are not stored: they are computed
  through `WorkspaceHomeResolver`.
- **`FixedSizeHintStore`** owns `fixed-size-hints.json`, the per-app lengths windows
  kept. Per machine, not synced. Deleting it clears them.
- **`LayoutSnapshotStore`** owns `layout-snapshots.json`. It never
  sees a tree — `LayoutRestorer.capture` asks `TilingEngine.layoutTree`
  to serialise one and `WindowManager` hands the result across.

## Updates

Sparkle does the checking, downloading and installing. `UpdateController`
(`App/UpdateController.swift`) adds four things a menu bar window manager
needs. `Info.plist` turns automatic checks and automatic installs on for
a new install; a choice already stored in the user's defaults wins.

- **The updater's windows float.** Sparkle opens its windows at the
  normal level, and a scheduled check opens them without making HyprMac
  active. Among tiles that put the window behind the focused tile, and
  every later raise buried it further. `UpdateWindows` lifts each one to
  `Constants.interfaceWindowLevel`, the level Settings and the overlays
  use, and orders it front. That level is above every tile and floater
  and outside the two layers discovery reads.
- **Discovery never walks HyprMac itself**
  (`AccessibilityManager.isWalked`). With Show in Dock on HyprMac is a
  regular app, and a normal-level updater window would otherwise be
  tiled like any other.
- **A scheduled find is a notice, not a window.** HyprMac implements
  Sparkle's gentle reminders: `UpdateState.shared.notice` becomes
  `.available`, the menu bar item shows `MenuBarUpdateDot` (a bullet;
  a menu bar label takes one image and one line of text, nothing
  else), and the menu's update row opens the window. Sparkle still shows the window
  itself right after launch.
- **A downloaded update installs while the Mac is idle.** Sparkle
  normally waits for a quit, and a window manager is rarely quit.
  `updater(_:willInstallUpdateOnQuit:immediateInstallationBlock:)` keeps
  Sparkle's install block and sets the notice to `.ready`. A 30-second
  timer asks `IdleInstallPolicy`, and the menu row calls the same block.
  Quitting still installs, as before.
- **The Settings sidebar mirrors the menu's update row.** At the
  bottom of the sidebar, `SidebarUpdateRow` shows "Check for Updates", or "Show Update" /
  "Restart to Update" while a notice is set, and calls `activate()` like
  the menu row. The version (and build) is under the logo. A check is
  disabled while Sparkle's `canCheckForUpdates` is false. That is a
  background download, and also the whole time Sparkle holds a
  downloaded update, so the row says "Checking…" only with no notice. A
  `.ready` install stays enabled. `UpdatePresentation` holds the text.
  This is how someone with the menu bar item hidden and no Dock icon
  checks or installs. Settings → General → Updates keeps only the two
  switches. Nix installs show neither.

`IdleInstallPolicy` installs after five minutes with no keyboard or
pointer input, and only when the screen is unlocked, the display is
awake and no native fullscreen window is in front. Display-sleep
assertions are not read: a keep-awake tool holds one all day and must
not hold updates back. The
wait is under macOS's default ten-minute display sleep on purpose: a
launch behind a lock or a sleeping display gets a partial window list
from AX and would lay out only what it saw.

### Relaunch handoff

A normal launch spreads the open windows across workspaces from scratch.
After an update the user should find the desk as it was, so every
Sparkle relaunch (`updaterWillRelaunchApplication`) first calls
`WindowManager.saveRelaunchHandoff`. It writes `relaunch-handoff.json`:
each monitor's visible workspace, the focused window, every regular
workspace's tree, every floater with its workspace and frame, and the
scratchpad's members. Windows are saved by window id and owning pid.
The other apps keep running across HyprMac's relaunch, so the ids stay
valid, and they are exact where a layout snapshot's bundle id and title
are a best guess.

The next `start()` takes the file after its launch tile, whatever
`restoreLayoutOnLaunch` says, and deletes it. It is used only when it is
under ten minutes old and names the current display key. The restore
switches each monitor to its saved workspace, puts scratchpad members
back through `ScratchpadController.adoptPinned`, takes the floaters out
of the trees the launch tile put them in and moves them through
`WorkspaceOrchestrator.moveWindows`, then runs `LayoutRestorer` with
id-based refs for the tiled windows. A scratchpad member comes back by
the tile-by-default rule, not with its old slot.

The updater starts in `HyprMacApp.init`, right after the single-instance
guard: `UpdateController.shared` is first touched there, never as a
property default. Sparkle starts the new version only once the old
process is gone, so the relaunch takes the lock without waiting.

Quitting still brings hidden workspaces' windows on screen first
(`restoreAllWindows`), so a relaunch that never comes back strands
nothing. The cost is a visible shuffle of a second or two at relaunch.

## Layout persistence

A snapshot covers every regular workspace on every monitor, keyed by
a fingerprint of the connected displays. Each workspace saves its BSP
shape — a `LayoutNode` (leaf, or split with override / ratio /
user-set flag) — plus `unplaced`: windows assigned to it that have not
joined its tree yet, such as one sent to a hidden workspace that has
not been shown since. Frames are not stored. Floaters, scratchpad
members and closed-but-alive windows are never saved. Titles are
stored with Terminal's trailing ` — 120×30` size dropped, since it
changes on every resize. Restore rearranges open windows only; it
never launches an app.

`Hypr+Ctrl+S` saves manually. The first `didChangeScreenParameters`
notification of a transition auto-saves under the departing key —
before macOS shuffles windows onto surviving screens and before the
trees migrate; later fires in the same debounce do not save again. An
automatic save never replaces a manual snapshot, and pruning evicts
automatic snapshots first.

`Hypr+Ctrl+R`, a settled reconcile whose display key differs from the
one it replaced, and the first start of the process (opt-in via
`restoreLayoutOnLaunch`; resuming from pause is not a launch) restore.
A settle under the same key (Dock resize, arrangement drag, primary
change) does not restore. Display keys are sorted `name:WxH` pairs, so
identical monitor models at the same size alias regardless of
arrangement.

A key with an empty display name (`:1920x1080`, or one such segment in
a multi-display key) is never saved or restored. macOS can list a
display with no name for a moment while one is unplugged, and a key
built then names no real setup. `LayoutSnapshotStore.hasUnnamedDisplay`
is the check. Saves, restores, and the relaunch handoff all skip such a
key: `saveRelaunchHandoff` writes nothing, and the launch ignores a handoff
it took under one. The tutorial's desk is not skipped. It is not kept for
later reuse, and it must come back whenever the tutorial ends. `settledDisplayKey` still settles on it: the next
departing save refuses it, while keeping the old key would file the
transient desk under the real setup. Loading the file drops entries
saved under such keys by older builds and rewrites the file once.

Both actions are dropped
while a display transition is settling. `LayoutRestorer`
(`Core/Workspace/LayoutRestorer.swift`) runs the restore and returns a
`LayoutRestoreOutcome`; `WindowManager` only looks up the snapshot,
refreshes the position cache, logs, and shows the HUD.

1. `LayoutMatcher` pairs saved leaves with live windows. Bundle ID is
   required. Exact non-empty title matches are reserved first across
   the whole snapshot, so a missing earlier leaf can't take a window a
   later leaf names exactly. Remaining leaves then take any unclaimed
   window of the same app, the one already on the leaf's workspace
   first. Every window is claimed once. Floaters and scratchpad
   members are never candidates.
2. `WorkspaceOrchestrator.moveWindows` applies the workspace moves.
   It uses the same suppressions and park/place steps as
   `Hypr+Shift+N`, but lays out and verifies each visible destination
   before any assignment changes, and drops windows from their source
   trees by membership only, with one retile at the end. A destination
   that refuses is laid out again with its old members, so its windows
   return to their tiles even when the arrival was parked. Each destination is judged on its projected
   membership once the whole batch lands, so two full workspaces can
   trade windows. A destination takes all of its arrivals or none;
   refusals (`full`, `wontFit`, `sizingRefused`, disabled monitors,
   scratchpad) come back per window.
3. `TilingEngine.rebuildTree` replaces each saved workspace's tree with
   the saved shape. Workspaces whose home monitor is disabled are
   skipped. A leaf whose window is gone collapses its split as a close
   would. Windows the snapshot never named smart-insert around the
   restored shape, incumbents first. A saved tree deeper than the
   screen's max depth is left alone. An already-admitted window that
   would find no slot rejects the rebuild and the live tree stays. A
   newcomer that finds none is left out; the restorer hands it to
   `AdmissionRecovery` the way a tile pass hands over its refused
   newcomers, so it floats in place instead of sitting untracked.
   Publishing removes the restored windows from any other screen's
   tree for the same workspace, so no window ends up in two trees.
   The saved shape is then judged against this screen: a hidden
   workspace's before it is published, a visible one's by its pass's
   gate. Next first, as at the gate: next's pre-shaped tree goes out
   when it meets every evidence floor. A shape whose known floors no
   longer fit is reshaped by `LayoutFit`'s automatic policy, and a saved
   pin (restored as a user pin, fallback pins included) gives way when it
   blocks the fit.
   Visible workspaces go through the same verified sizing as any tile
   and publish only on acceptance. A hidden workspace's windows are
   parked, so its judged shape is published with the key marked
   unverified, and the accepted tile on its next show clears the mark.

The outcome is one of: no snapshot for this display setup, already in
place, complete, partial, or failed. Complete means every matched
window reached its saved workspace and every shape was rebuilt.
Partial means some of it applied and some was refused (a refused move,
a shape kept live, or a refused newcomer). Failed means something was
asked and none of it applied. Saved windows that are not open do not
make a restore partial; the log counts them, and the manual HUD
mentions them. A manual save or restore shows the workspace-switch
HUD (`WorkspaceOverviewController.showStatusHUD`) on the screen under
the cursor, with a title for each case and a short detail line.
Automatic restores are silent and
log the outcome at `.notice`. The Settings monitor toggle reuses the
reconcile under an unchanged key and does not restore.

The snapshot file keeps each tiled window's raw title, on this Mac
only. Deleting `layout-snapshots.json` (and any `.unreadable` copy)
while HyprMac is quit clears every snapshot.

## Suppression timing

`SuppressionRegistry` holds one expiry per `SuppressionKey`. A new suppression only ever extends it.

| Key | Delay | Set by |
|---|---|---|
| `mouseFocus` | 0.15 s | Keyboard actions, workspace switches, drags, floater raises |
| `activationSwitch` | 0.5 s | Programmatic focus and raises |
| `workspaceTransition` | 1.5 s | Workspace switches, moves, scratchpad changes |
| `workspaceTransition` | 3 s | Display notification, reconcile, the retile after a transition |
| `workspaceTransition` | 4 s | Sleep, wake, lock, unlock |
| `workspaceTransition` | 3 or 6 s | A display timer that waits again: the stability window plus 1 s |
| `workspaceTransition` | 6 s | A change within 20 s of a wake: `DisplaySettle.wakeSettleWindow` plus 1 s |

`workspaceTransition` holds every discovery poll: a poll mid-transition
reads windows at frames the switch or macOS has not settled yet, and screen
drift would move them to the wrong workspace. A poll deferred by it runs
10 ms after it ends, not on the next 0.3 s step.

A workspace switch's own hold lets brand-new windows in early. The switch
tags its suppression `source: .workspaceSwitch`; every other caller is
`.other`, and `SuppressionRegistry.isHeldOnlyByWorkspaceSwitch` is true
only while no `.other` hold is live. `SwitchHoldAdmission.allows` then also
needs `WorkspaceOrchestrator.isSwitchSettled` (no `switchWorkspace` call
under way, so its walk, retile and focus steps are done, and no reveal
retry still pending), no held button or finishing drag, no pending
display change and no session interruption. While all of that holds, a
new-window request runs `admitNewWindowsDuringHold` at its deadline instead
of waiting:

- `WindowDiscoveryService.computeAdmissions` takes only ids that are not
  known, not hidden (ghosts, minimized, Cmd-H'd), not unreadable and not
  on any workspace. Known windows the switch parked or revealed, gone and
  returning windows, drift and fixed-size re-checks are not looked at.
- The pass is skipped when a tiled member of a visible workspace is missing
  from the walk and not held: the retile would drop it from its tree, and
  whether it closed is the full poll's call.
- `ActionDispatcher.applyAdmissions` assigns the newcomer with the normal
  rules (the workspace now on its screen, or its window rule) and retiles
  the visible workspaces with the walk's known windows only, through the
  normal verified pass.
- The deferred poll still runs in full once the hold ends.

Moves, the scratchpad, display settle and wake keep holding new windows
until their hold ends. So does a move that follows its window, since the
move's own hold is `.other`.

## Threading

All window management runs on the main thread. `DebugLogFile` and
`StatusFilePublisher` write on their own serial queues and touch no window
state. The CGEventTap lives on its own dedicated thread (`HyprMac.EventTap`). It
is an *active* tap — macOS holds all system keyboard input until the
hosting run loop services the callback — so it must never share a run
loop with the synchronous AX work on main. The callback is O(1) chord
matching (mutable state guarded by a lock) and dispatches every action
to the main queue. `PhysicalKeyMonitor`'s IOHIDManager is scheduled on
the same run loop, so a busy main thread can't delay a Caps Lock release
either. Mouse monitors and `NSWorkspace` notifications
still fire on the main run loop. `FocusBorder`, `FocusBrackets`,
`DimmingOverlay`, `KeybindOverlayController`, `TiledDropPreviewPanel`,
`CursorManager`, `MouseTrackingManager` and `AXNotificationService` call
`mainThreadOnly()` on entry so an off-main caller crashes loudly in DEBUG.

There is no `async/await` in HyprMac today.

## Logging

Two-tier `os.Logger`-backed logging in `Shared/Log.swift`:

- **Trace** (`.debug` / `.info`) — developer-only, gated by build
  configuration. Emits in DEBUG by default; in Release only when the
  `HyprMacVerboseLogging` `UserDefault` is set, for support sessions.
- **Diagnostic** (`.notice` / `.warning` / `.error` / `.fault`) —
  always emits via `os.Logger`. Visible in Console.app filtered by
  subsystem and any of the categories in `LogCategory`. The subsystem is the
  bundle id: `com.zachgray.HyprMac`, or `com.zachgray.HyprMac.debug` for the
  Debug app.

Debug builds, and Release with `HyprMacVerboseLogging` set, also write every
line to `~/Library/Logs/HyprMac/` through `DebugLogFile`.

See `docs/debugging.md` for filter recipes and the verbose-logging
toggle.

## AX errors

One function decides what an `AXError` means:
`AXFault.classify(error, kind)` in `Core/Discovery/AXFault.swift`. The kind is
the call that answered: `read`, `write`, `action` or `subscribe`. Every rule
that tells stale, busy, denied, unsupported or refused apart goes through it.
Each caller keeps its own outcome type. A plain check that asks only whether
the call succeeded may stay raw (`== .success`).

| `AXError` | Code | read | write | action | subscribe |
|---|---|---|---|---|---|
| `success` | 0 | none | none | none | none |
| `failure` | -25200 | other | other | other | other |
| `illegalArgument` | -25201 | other | other | other | other |
| `invalidUIElement` | -25202 | stale | stale | stale | stale |
| `invalidUIElementObserver` | -25203 | other | other | other | other |
| `cannotComplete` | -25204 | busy | busy | busy | busy |
| `attributeUnsupported` | -25205 | unsupported | refused | other | other |
| `actionUnsupported` | -25206 | other | other | unsupported | other |
| `notificationUnsupported` | -25207 | other | other | other | unsupported |
| `notImplemented` | -25208 | other | other | other | other |
| `notificationAlreadyRegistered` | -25209 | other | other | other | none |
| `notificationNotRegistered` | -25210 | other | other | other | other |
| `apiDisabled` | -25211 | denied | denied | denied | denied |
| `noValue` | -25212 | unsupported | other | other | other |
| `parameterizedAttributeUnsupported` | -25213 | other | other | other | other |
| `notEnoughPrecision` | -25214 | other | other | other | other |
| any other code | | other | other | other | other |

The cells are narrow on purpose. `unsupported` on a read is exactly -25205 and
-25212, and `refused` is exactly -25205 on a write, because those are the only
codes a rule singles out. Everything else is `other`.

Three rules key on one exact code and stay raw where they are:

- `AXNotificationService` tells -25209 (already registered) from success when
  it keeps a window's element. Both count as registered. On success the new
  element is stored. On -25209 the element already stored stays, since it is
  the one the observer holds.
- `AXFrameWriteBatch` reads -25208 on the enhanced-UI disable as "nothing to
  restore". No other code means that.
- Failure payloads such as `writeFailed(id, error)` and `readFailed(id, error)`
  keep the raw code for the logs. The classifier decides only the branch.

Some codes are made up by HyprMac, not answered by an app. A pass's IO answers
-25202 for an id missing from its map (`FrameSizingIO`, `ProbeFrame`). A swap
names a window that did not answer with -25204. A failed `AXValueCreate` gives
-25201. A refused write that the window server judges off target fails as
-25205 (`FrameSizingTransaction`). A drop whose target did not finish its
writes fails as -25200 (`TiledDragTransaction`), as does a frame value of the
wrong type (`AXFrameWriteBatch`). These still go through the same rules today.

## Workspaces

HyprMac maintains ten virtual workspaces in userspace. macOS native
Spaces are bypassed — use one native Space per monitor. Inactive
workspaces park their windows at a single global hide position: 1 px
inside the bottom-right corner of the **rightmost** monitor (a 1 px
sliver remains visible; macOS limitation). The rightmost edge has no
neighbor, so the parked window's off-screen extension never overlaps
another monitor and macOS's rescale-to-neighbor bug cannot fire. When
monitors share the rightmost edge, the lowest one holds the corner: a
monitor below it would catch the extension, and macOS would pull the
window onto it under its menu bar, shrunk to its height.

A switch to a hidden workspace (`WorkspaceOrchestrator.switchWorkspace`)
restores the incoming floaters and retiles first, then parks the outgoing
windows, then focuses. A park is one position write that lands at once.
The reveal moves, resizes and verifies each window in turn. Parked first,
the screen showed only the wallpaper for the whole reveal (#101). Now the
outgoing windows stay up until the incoming ones are placed. A switch to a
workspace with nothing to show (empty, or only hidden windows) parks first,
since there is nothing to wait for. The switch takes the outgoing windows'
handles before the retile: the walk's, or the window cache's for a window
whose app missed the walk. The retile rebuilds that cache with visible
windows only. A floater left on screen would be parked later by the park
repair, which saves no frame, so it never came back. After the park the window-list cache is
dropped (`windowsParked`): a list read during the retile still has the
outgoing windows on screen, and hover would hit them.

Every workspace is **statically anchored** to a home screen:
`enabledScreens[(N - 1) % enabledScreens.count]`, left to right.
Two screens on one x, a stacked desk, keep the order `NSScreen.screens`
lists them in, which puts the primary display first, so a stacked desk
keeps the homes it had. Retile All fills the screens in the same order.

The user can put workspaces on monitors by name (Settings → Monitors →
Workspaces on this display). The mapping is saved per set of connected displays
(`workspaceMonitorsPerDisplaySet` in `monitor-config.json`), so a laptop
keeps one mapping docked and another on the road. A set is every connected
display by name, disabled ones too, in any order; two displays of one model
count twice, and resolution is not part of it. A set with no entry uses
`workspaceMonitors`, the hand-written fallback that Settings no longer
writes. A Settings edit changes only the connected set's entry. The first
edit on a set seeds its entry from the mapping in force for its monitors,
so every other home stays put (`WorkspaceHomeResolver.editing`). One pure function,
`WorkspaceHomeResolver.resolve`, decides every home from the enabled
screens and the mapping in force (`WorkspaceManager.mappingInForce`, read
from the live screens on every call, so a plug or unplug needs no extra
step), and `WorkspaceManager.homeScreenForWorkspace` and
`workspacesAnchoredTo` are its only callers; every other consumer (the dedicated workspace move,
cycling, `initializeMonitors`, the overview, the menu bar, the switch HUD,
moves, window rules, layout restore, Retile All) goes through those two. A
workspace mapped to a connected, enabled monitor lives there. Every other
one, unmapped or mapped to a monitor that is missing or disabled, keeps its
formula home, so every workspace always has a home and an empty mapping is
the formula exactly. A number under two monitors goes to the one that is
connected and enabled; under two of those, to the name that sorts first.
A Settings toggle takes a number off the other connected monitors only.
Numbers outside 1–10 are ignored. Two displays that share a
name take the mapping on the leftmost of them. If the mapping would leave an
enabled monitor with no workspace, it is ignored for that layout and the
formula decides everything; Settings says so in one line. A mapping change
runs the same `reconcileAfterDisplayChange` as a monitor plug or unplug, so
trees move to their new homes and window membership never changes.
Switching to workspace N always lands on its home; workspaces cannot
move between monitors, so workspace identity never drifts. The
`moveWindowToMonitor` action (`Hypr+Ctrl+arrow`) moves the focused
*window* to the visible workspace of the nearest monitor in that
direction instead.

`Hypr+Shift+N` moves the focused window to workspace N and switches there
with the window focused. With `followWindowToWorkspace` off it stays put,
unless N is showing on another monitor, where focus follows the window.
`Hypr+Ctrl+Shift+N` (`moveToWorkspaceAndFollow`) follows whatever the
setting says. Both go through `WorkspaceOrchestrator.moveToWorkspace`,
and a follow warps the cursor to where the window is going rather than to
its live frame. See "Move and follow" in `docs/keybinds-and-actions.md`.

`WorkspaceOrchestrator.moveToNextEmptyWorkspace` implements the dedicated workspace move. It resolves
the actual AX-focused standard window and its physical display, then asks
`WorkspaceManager.nextEmptyWorkspace` for the next empty anchored workspace,
wrapping numerically. A floating window reserves a workspace. A hidden one
does not: closed-but-alive, minimized and Cmd-H'd windows keep their
assignment but hold no slot here. The source and any workspace showing on a
screen are never candidates.
A sole assigned window is already dedicated, so the action returns without moving it.
Workspace 10 belongs to the same anchoring formula; keyboard 0 selects it,
while internal workspace 0 remains the main scratchpad (`ScratchpadID.main`).

The transfer captures source frames, verifies a private one-window candidate,
then verifies position-only source-window parking before publishing destination membership.
Parking accepts the macOS titlebar clamp when every physical display sees
at most the normal one-pixel right-edge sliver. A window taller than the corner
screen comes back cut to that screen's height. The next show retiles it.
A park counts as done after two hidden readbacks in a row that agree to one
point, so a window macOS is still moving does not pass between two steps.
Generation, display, and membership checks guard the commit. Ordinary failures
restore captured geometry through verified AX writes. Superseded or changed
display state must not receive stale-coordinate restoration. The mover is
never parked, and unrelated monitors are not retiled. Floating movers become
tiled and retain their captured floating frame for a later Toggle Float.
This fills the padded usable area without entering native macOS fullscreen.

The overview presents ten workspaces in two rows of five. Its window list
intersects assignment with fresh discovery, deliberate hidden reservations,
and unhidden known/cached windows. Verified-closed hidden entries are omitted
without deleting workspace reservations as a presentation side effect.

Monitor connect/disconnect runs `WindowManager.reconcileAfterDisplayChange`:
visible-workspace mapping refreshes (`initializeMonitors`), BSP trees
migrate to each workspace's current home
(`TilingEngine.handleDisplayChange`, which judges each migrated tree on
its new screen before publishing it, so a pair whose floors only fit
stacked there is published stacked), hidden-workspace windows
re-park at the (possibly moved) global corner, and visible workspaces
retile. Each display remembers the workspace it last showed, by name, and
also by name and frame for two displays of one model. A display that
comes back shows that workspace again when it is still one of its own;
otherwise it falls back to its lowest home workspace. The fingerprint that
gates the reconcile is the sorted list of display names and frames plus
usable bounds. A display id that changes across a wake, or
`NSScreen.screens` in another order, is the same desk. When the desk
comes back with the fingerprint it had before the transition, the
visible workspaces still retile once, since macOS moved windows while a
display was away; over frames that already stand that pass only reads.

Within twenty seconds of a sleep, wake, lock or unlock the settle beat is
five seconds instead of two, since displays reattach one at a time. A
reconcile that comes due while the session is still locked or the
displays sleep waits and settles again; when the interruption ends, the
beat restarts from there. Polls are held off for the whole beat, every
time it is re-armed, and workspace and layout actions pressed meanwhile
are dropped with a beep. A park write that fails asks for the repair poll for the
first three failures in a row only; after that the ordinary poll retries.

Workspace assignments and the floating set are preserved across a display
change. Full redistribution (`distributeWindowsAcrossWorkspaces`) runs on
the first `start()` of the process, on a Max Splits change, and on "Retile
All". Discovery polling is
suppressed through the settle window so drift detection cannot
reassign windows from their OS-shuffled mid-transition positions.

Resuming from pause keeps the desk too. `stop()` puts every window of a
hidden workspace on screen (a floater at its saved frame) and leaves
assignments, floating and hand choices, the scratchpad and the trees in
place. `reconcileAfterResume` re-parks those windows on their workspaces
and migrates trees if the displays changed while paused, judged as on a
display change (`source=resume`). Then one ordinary
reconcile poll diffs the walk against the desk as it was at the pause: a
window opened meanwhile is admitted on its screen's active workspace, a
closed one is dropped, and one behind a native full-screen Space is held on
its own workspace until the Space leaves. That poll always retiles the
visible workspaces. The launch restore does not run on a resume.

See `docs/desktop-switching-notes.md` for why workspaces are virtual.

## Tiling

BSP dwindle layout. Each split picks the longer axis of the parent
rect by default; `togglesplit` overrides per-node. Smart insert
(`LayoutEngine.smartInsertFitting`) backtracks to shallower leaves when the
default deepest-right split would create slots below
`TilingConfig.minSlotDimension` (500 px), producing 2×2 grids on
constrained vertical monitors.

Max BSP depth is 3 by default (smallest slot = 1/8 of screen), and each
monitor can set 1 to 7 in Settings. Beyond that, smart
insert finds no fitting leaf. The pass reports the window as refused on its
`AdmissionResult`; nothing routes it elsewhere, and `AdmissionRecovery`
gives it one bounded retry and then floats it where it stands, or centered
on its screen when no display shows it. A retry
refused on some of its newcomers floats only those and runs the pass again
for the rest, at most three times.

Layout runs in verified passes (`TilingEngine.applyVerifiedLayout`, through
`FrameReadbackPoller` and `FrameSizingAttempt`):
1. The candidate pass writes target frames and reads the complete layout back.
2. When that reveals a min-size conflict (Spotify, Messages, etc.),
   `BSPTree.adjustForMinSizes` moves an ancestor's split ratio
   to give the constrained app more room (clamped to
   `[TilingConfig.minRatio, TilingConfig.maxRatio]`), and an adjusted pass
   re-applies and verifies again.
3. Only an accepted pass publishes. Anything else restores the original frames.

`LayoutFit` (`Tiling/LayoutFit.swift`) is meant to be the one judge of fit.
It is pure: no AX, no engine state, and it never changes the tree it is
given. Its one log line is a `.fault` when a tree it would return breaks a
floor (see "Tolerance"). Its rebuild step calls smart insert with `logging: false`,
so that stays silent too. The engine logs the `layout fit:` lines around
it (`docs/debugging.md`).

Every background pass (reveal, switch, admission, retiles, drift,
restores, scratchpad, maximize end, removal, moves and their retests)
goes through the write gate in `applyVerifiedLayoutAttempt`, next first:
the gate builds the tree 67cf0c6 would write (`nextShape`, pre-shaped by
`adjustForMinSizes` for known floors) and writes it unchanged when it
meets every evidence floor. A pre-shape that next's own adjusted pass
would settle after its refusal counts as next's tree too
(`nextAdjustedPassSettles`), so next's refusal and adjusted pass run
unchanged. Only when it truly can't fit does `LayoutFit` run its ladder. After a refusal, `answerRefusal` runs next's adjusted
pass, topology recovery and rollback. It asks `LayoutFit` once more (the
re-ask) only when an original is parked, so no rollback exists.
`TilingEngine.retesting(_:)` only marks a retest's passes, so the gate
logs them as `source=retest`.

User actions keep next's pre-shape (`keepsPreShape: true`) and never
reach the ladder, the re-ask or the parked follow-up: toggle split, the
keyboard resize, swap and its undo, float→tile and the maximize fill.
They run as in 67cf0c6. The swap check is still
`layoutCanAccommodateKnownMinimums`, the move outlook is still the
leaf-only `admissionOutlook`, and the tiled drag is next's
`TiledDragTransaction` with `dragMinimumSize`. `WorkspaceOrchestrator` is
next's file. The sole-window transfer keeps the pre-shape too, and
`TilingEngine.keepingPreShape` remains as a test seam. The places that
publish a tree without writing (a display change, a resume, a collision,
a hidden restore) judge it too (`judgeForPublish`). A tree that fits is
published unchanged; only a reshape or a `cannotFit` changes it.

When a retile, a reveal, a restore, a display change or a resume finds no
layout for every incumbent, the fewest leave the tree. A pass that writes
takes them out before its first write, so every exit of the attempt has
them out, and reports them in `AdmissionResult.droppedIDs`. A publish point queues them for
`TilingEngine.takeFitDrops()`, which `WindowManager` and `LayoutRestorer`
drain into `AdmissionRecovery.noteDropped(_:)` right after the call. The
recovery floats them in place at its next turn (`cause=fitDrop`), with no
retry, rule prompt or shake. A window the fit check left out that stands
mostly off its screen is centered on it first: a fit drop, or a newcomer
in `AdmissionResult.fitRefusedIDs` (the recovery's `fitRefused`). Every
other recovery float stays where it stands, on another display too, and is
centered on its screen only when no display shows it. A rebuild names
the arrivals it left out for fit in `rebuildFitDroppedNewcomers`. When
its visible pass is refused (`.rejected`, next's shape), only those go to
the recovery. A newcomer smart insert found no slot for is not handed
off then, as in next. A refused pass whose originals are parked
has no rollback, so `parkedFollowUp` asks once more and, when tiles still
overlap, picks the drops with `LayoutFit.chooseDrops`. It does so only
when the attempt learned a size conflict, did not time out, and
`LayoutFit` finds no shape that holds the evidence floors. After a
timeout, or an overlap from a tile that landed in the wrong spot, it
stays degraded, as next does. A pass that keeps the
pre-shape skips it and ends degraded, as in next.

Drops belong to the attempt that chose them. `applyVerifiedLayout` checks
at its start that `passFitDrops` is empty (a `.fault` and an
`assertionFailure` if not) and runs `endAttemptDrops` in a `defer`, so it
fires on every exit. That helper hands the drops to a caller inside
`collectingFitDrops` (`tileWindows` and the rebuild, which report
newcomers as refused and incumbents in `droppedIDs`). It routes the
incumbents through `dropForFit` and the fit-drop queue, then calls
`fitDropsQueued`, which `WindowManager` wires to drain into
`AdmissionRecovery.noteDropped(_:)`. The recovery skips an id it
already holds as a fit drop on that workspace.

- **The attempt's gate.** The gate sets `FitGate` once in
  `VerifiedAttempt.fit`, and every follow-up (the adjusted pass, the
  re-ask, the parked follow-up, the timeout retry) reads it from there.
  No follow-up picks its own source or pre-shape choice.
- **Floors.** Only evidence floors (`observed`, `appHint`) decide whether a
  tree fits, and only they choose axes, pins, the rebuild order and the
  drops. A seeded floor, or a window with no `MinSizeMemory` entry, is a
  guess. A zero floor (a bypass) never counts. The slack is
  `minSizeConflictSlackPx` (5 pt). "In full" means with no slack.
- **As it is.** A tree whose layout already meets every evidence floor in
  full comes back unchanged. Any other goes through three stages.
- **Stage A, `dropUnplaceable`.** Under `.automatic`, every window that fits
  nowhere alone goes first, newcomer, incumbent or focused alike. Every
  window left fits alone. The last window never goes: when all of them fit
  nowhere alone, the one dropped last (incumbents after newcomers,
  protected last) stays, overflowing. A lone window comes back as
  `cannotFit` with nothing dropped.
- **Stage B, `shape`.** The ladder, on evidence floors only. It stops at the
  first step that fits: ratios only, then flip automatic axes, then let
  user pins give way, then a dwindle rebuild by smart insert, then drops.
  Every pass the engine judges uses `.automatic` and gets all five.
  `.user` gets the first two steps and is refused after that. It has no
  engine caller; its tests pin steps 1 and 2 alone. The first three steps are
  exact: if some choice of free axes and ratios fits, they find it.
- **Arrivals.** When the first two steps fail for a pass with both new and
  existing windows, every newcomer goes: placement already judged them.
  Only the existing windows take steps 3 to 5. A newcomer never makes a
  user pin give way or the other windows rebuild. A tree of only newcomers,
  such as an empty key's, takes steps 3 to 5 whole.
- **Drops.** Windows go one at a time, biggest floor area first and the
  focused window last, and the rest is judged after each with the first
  three steps, until it fits. Since every window left fits alone, at least
  one stays. The order is not a search: it can drop more windows than
  needed.
- **Stage C, `settleRatios`.** One ratio pass on the shape stage B judged,
  and the only place a guess is read. A ratio that holds its children's full
  floors stays, a user's included. One that holds them only within the
  slack moves to the nearest ratio that holds them in full. Any other moves
  to the nearest ratio that fits, in full where it can, else within the
  slack, aimed at the guesses where they leave a choice. Aimed ratios are
  kept only when they leave every pin as the evidence alone does. A
  property test checks that guesses never change an axis, a pin or a drop;
  a source scan is a tripwire on top.
- **Axes.** The layout is the shape that was judged. A split whose own
  aspect would turn it in its final frame gets an automatic pin to the axis
  it was judged on. A split keeping its direction when a neighbor resizes
  is the stable result the user expects, and the pin keeps it.
- **Tolerance.** `LayoutFit.tolerance` (0.001 pt) is the one float
  allowance. Stage A, stage B and the holds check allow it once. Stage C's
  ratio ranges and the final check allow it twice, so stage C is always
  looser than stage B, which compares in points where C compares in ratios.
  A ratio stays only inside its raw bounds plus the tolerance. Every tree
  returned as fitting passes `meetsEvidenceFloors` on its real layout. A
  tree that fails is a bug: an assertion in Debug, one `.fault` line, and in
  Release that candidate counts as not fitting and the ladder goes on.
- **Verdicts.** `.fits`, `.reshaped`, `.cannotFit(drop:rest:)` and
  `.refused(conflict:)`. `.fits` carries the input itself only when it
  already held in full.
- **Cost.** In a Debug build, trees of 2 to 8 windows take a median of
  0.24 ms, 1 ms at the 99th percentile and 1.6 ms at most. 128 windows
  where nothing fits take up to 0.53 s, and random trees of 113 to 128
  windows up to 0.66 s, because the rest is judged again after each drop.

`MinSizeMemory` records observed minimums so subsequent layout
decisions know which apps cannot shrink. Min sizes lower only when
the app accepts a tighter resize by at least
`lowerMinSizeAcceptedDeltaPx` (10 px) — sub-pixel accepts cannot
ratchet the floor down.

See `docs/tiling-algorithm.md` for the full algorithm walkthrough.

## Pop-ups

Only standard windows tile. Every other real window is a pop-up and
floats, so a dialog can't end up buried behind a tile.
`WindowAdmissionFilter.classify` (`Core/Discovery`) decides, with plain
values in:

- **Standard** (tiles as always): role `AXWindow`, subrole
  `AXStandardWindow` or none, not modal, and its app is regular. An app
  that is not regular gets the same when the window is on layer 0 and
  resizable (`HyprWindow.isResizable`, AX can't say counts as yes):
  BetterTouchTool's settings and configuration windows. BTT flips between
  regular and accessory while its settings are open, and the same window
  used to swap between tile and pop-up with it.
- **Pop-up** (always floats): any other `AXWindow`. That covers dialogs
  and alerts (`AXDialog`, modal or not), Open and Save panels run with
  `runModal()` (they report `AXDialog` and `AXModal`, unlike the
  non-modal ones), palettes (`AXFloatingWindow`), system dialogs, and
  the fixed-size windows of an app that is not regular, such as About
  This Mac (System Information running as a UI element,
  `AXStandardWindow`, its size not settable).
- **Kept out**: roles other than `AXWindow` (sheets, menus, popovers,
  help tags); subroles in `deniedSubroles` (`AXUnknown`, which helper and
  overlay windows report, and `AXSiriUIAffordance`); and any pop-up whose
  own CG window, found by `_AXUIElementGetWindow` and never by position,
  is missing, invisible (alpha 0.01 or less), smaller than
  `minimumPopUpSide` on a side, or on a layer pop-ups don't use.
  `minimumPopUpSide` is `CornerMarkGeometry.smallestMarkedSide`, the
  smallest side the default focus marks fit on: two corners of inset 14,
  arc radius 20 and leg 15, plus one 6.5 pt outline stroke between their
  caps, 104.5 pt. A smaller pop-up is left alone as before pop-ups
  floated: not admitted, not outlined, not focused on hover. That covers
  helpers (Chrome and Word keep a 52x20 one on screen) and tiny call
  widgets (Granola's 42x70 "Nub"). Standard windows have no such floor.
  The Siri button macOS 27 shows beside selected text is also kept out.
  Its window is a plain 280x168 `AXDialog`, clear except for a 25x23
  button, so neither size nor subrole tells. `isSiriAffordance` reads the
  content of a non-modal dialog that would otherwise get in: one button
  with the identifier `siri` and nothing else.

Layers (`popUpLayers`): a regular app's pop-up may sit on layer 0, the
floating layer 3 (a palette while its app is active) or the modal panel
layer 8 (a modal dialog while its app is active; it drops to 0 when the
app isn't). A non-regular app's only on layer 0, so launchers, banners,
Spotlight and capture overlays, which sit higher, stay out.

The walk (`AccessibilityManager.getAllWindows`) asks regular apps as
before, and an app that is not regular only when the window list shows it
owning a visible layer-0 window at least `minimumPopUpSide` on a side
(`isWalkedOtherApp`). Most menu bar apps own none, so the walk asks them
nothing. A pop-up is matched by its own id, claimed before the position
fallback, like a Quick Look panel. Its kind goes on
`HyprWindow.popUp` (subrole, modal, layer).

Standard alerts on macOS 27. An `NSAlert` is two windows there. AX and
`_AXUIElementGetWindow` name the alert's own, which the window server never
shows on screen. What is on screen is a second window of the app, its host,
75 pt larger on every side for the shadow, that AX does not list. Read by its
own id alone, every alert looks like a dialog that is not up yet. So when a
dialog's own window is not on screen, the walk looks for its host
(`AlertHosts.host(of:among:named:)`): same app, same layer, visible, not a
window AX names, and larger by one margin on all four sides. An alert zooms
in as it opens, and the window server reports both windows at sizes on the
way, so that margin is never kept: the alert's frame is its AX size (final
from the start) centered in its host, and the stand-in sizes its capture
again until the host settles. The pair is
kept while the host lives, and every window list HyprMac reads turns the
host's entry into the alert's, id and frame both (`WindowStacking.decode`,
`onScreenIDs`), so nothing else knows about it. Two things do need the
host: the stand-in captures it, over the window color because the alert is
glass, and crops the shadow off; and the window
server's mouse target (`mouseTargetAt`) is turned back into the alert.

As a floater a pop-up:

- floats where its app put it: admission writes no frame
  (`FloatingAdmissionPolicy` reason `.popUp`), and no rule tiles it,
  title tile rules included. Startup and Retile All keep it floating;
- stays in front of the tiles like any floater (raise-behind, stand-ins);
- gets its marks drawn on it, not under it. Every mark panel (the focus
  border, the red flash, the floater outline, the Hypr-key brackets) takes
  its level from the marked window's live CG layer (`ChromeLevel`): the
  floating level for a window on layer 0 or 3, as always, and one level
  above the window for a modal dialog on layer 8, so 9. Nothing goes
  higher, so menus, the Dock and the menu bar stay on top. The layer is
  read on each show and outline refresh, so a dialog that drops to layer
  0 when its app deactivates takes its marks back down;
- is left alone by hover, like a #114 pop-up (`MouseTrackingManager`'s
  `isPopupWindow`), but is not put in `popupWindowIDs`, which would also
  keep it out of the keep-in-front logic;
- is forgotten when it closes, not kept as a ghost, and is never paired as
  a native tab. When the focused one closes there is no refocus under the
  cursor: macOS already gave the keyboard to the window it chose, and the
  focus record and border follow that window with no focus write
  (`WindowChanges.focusedPopUpGone`, `followFocusAfterPopUp`);
- takes the focus record and border when it opens only if macOS made it
  key (`adoptFocusedNewcomer`); admission itself writes no focus;
- tiles with Hypr+T when it is a plain dialog on layer 0. A modal one or a
  palette (`PopUp.staysAbove`) is refused up front with the red shake,
  since it sits above every tile while its app is active.

Modal dialogs and focus. While a modal dialog is up, macOS gives its app's
keyboard to the dialog and refuses its other windows, but an AX raise of
one of them still makes it main and key under the modal session. So
`HyprWindow.modalHolder` (wired to `WindowManager.modalPopUp(holding:)`)
names the modal pop-up that holds a window's app, after one AX read that
it is still modal. Every focus primitive (`focus`, `focusWithoutRaise`,
`raise`, `makeMain`, `makeFrontAndKeyWithoutRaise`, the synthetic click)
then writes nothing to the held window; it only activates the app when the
app is not active, as a click on the window would, and macOS puts its
dialog in front. Keyboard focus (`ActionDispatcher.keyboardFocusTarget`)
lands on the dialog, or does nothing when the dialog has the focus
already: no shake, no retry. A workspace switch's focus pick
(`WorkspaceOrchestrator.modalHolder`) lands on the dialog the same way.
Hover onto a held window does nothing and records nothing.
Another app's windows are never held, so focus moves off a modal dialog to
another app's tile as usual. Admitting a pop-up never moves focus.

## Quick Look previews

A Quick Look preview (select a file, press Space) is a `QLPreviewPanel`.
It is one long-lived panel inside whichever app opened it (Finder,
Messages, Mail), not a window of a Quick Look process.

`WindowAdmissionFilter` (`Core/Discovery`) is the one place that decides
which AX windows discovery keeps. It admits a Quick Look panel when all
of these hold:

- role `AXWindow` and subrole exactly `Quick Look`. That is what the panel
  reported on macOS 15.7. Its role description (`window`), identifier,
  title and document are generic or empty, so the subrole is the only
  Quick Look signal;
- not modal, and not in native full screen (`AXFullScreen`);
- its own CG window, found through `_AXUIElementGetWindow` and never by
  position, is visible on layer 0 or layer 3. The panel sits at the
  floating level (layer 3) while its app is active.

An admitted panel is always a floater (`FloatingAdmissionPolicy` reason
`quick look preview`) and never enters a BSP tree:

- **Opening** is a new floating window, assigned to the visible workspace
  on the screen where it opened. Floaters use no tile slot, so a full
  workspace does not route it anywhere. Startup and Retile All ask the same
  policy, so they keep it floating too.
- **Floating logic** treats it like any floater: Hypr+Shift+T cycles to it,
  and raise-behind lifts it when a tile covers it. While its app is active
  it sits on layer 3, above every tile, so nothing covers it then.
- **Hypr+T** does not tile it. The toggle refuses up front with the red
  shake ("Quick Look previews stay floating") and nothing is laid out.
  Sending it to the scratchpad beeps, and moving it off a disabled monitor
  keeps it floating.
- **Arrowing to another file** resizes the panel to fit the item. That is
  left alone: floaters get no drift re-apply.
- **Closing** (Space, Esc, the close button) orders the panel out. The app
  stops listing it, and the next preview comes back with the same id.
  Discovery forgets it outright, floating flag and all, instead of keeping
  a ghost, so the next preview is new. The same happens if it disappears
  for any other reason: its app hidden or deactivated, or Quick Look's own
  full-screen view.
- **Full screen** is never managed. Native full screen is refused by the
  rule. Quick Look's own full-screen view sets the panel's alpha to 0 and
  draws on higher layers, so the panel leaves the snapshot until it
  returns.

macOS 27 behaviour is unconfirmed. `docs/debugging.md` lists the log lines
that show what the panel reports there.

## Float and tile rules

`FloatingRuleBook` (`Models/FloatingRule.swift`) reads `excludedBundleIDs`
(Never tile, the app float) and `floatingRules` (app tile and window rules)
together and answers one window: float, tile or nothing. A window rule beats
the app's rule, which beats the automatic logic. `FloatingAdmissionPolicy`
turns that answer into a float reason, and a tile answer never tiles a window
whose AX size can't be set. Every place that used to ask about Never tile asks
the book: discovery's admission and late-title re-check, startup and Retile
All (`autoFloatReason`), moves to a workspace, and the scratchpad
(`floatRule(for:)` and `isNeverTile`). Above the book sits the user's hand
choice (`FloatingWindowController.manualChoices`): Hypr+T, the scratchpad
toggle and the dedicated workspace move record it, no
rule refuses them, and rules skip that window until it closes. A window back
after a verified close with the same id (Mail, Teams) is a new life:
discovery asks the book again (`reapplyRules(toReopened:)`) and the
dispatcher forgets the old choice.

Open and Save panels. An app's `NSOpenPanel` or `NSSavePanel` floats on
admission (reason `.filePanel`), where the app put it. There is no
setting; 0.30 betas had an Experimental switch, and the
`HyprMacExperimental.floatFilePanels` key it may have left in UserDefaults
is never read. The panel reports `AXStandardWindow`, so its AX identifier
(`open-panel`, `save-panel`; `HyprWindow.isFilePanel`) is the only sign.
`FloatingAdmissionPolicy.floatsAsFilePanel` reads it once, at first sight,
and only when no title rule or float verdict decides.
Discovery marks the window in `WindowStateCache.filePanelWindowIDs`, so
startup and Retile All (`autoFloatReason`) keep it floating without asking
the app again. A title tile rule beats the panel float, as does the late
title re-check; an app tile rule does not name the panel, so it floats.
Hypr+T tiles one as usual, and the hand choice then keeps it tiled.
A panel run modally (Word's Cmd-O) reports `AXDialog` and `AXModal`; it
is a pop-up (see "Pop-ups"), so no rule tiles it and Hypr+T refuses it.

`FloatingRuleSync` routes changes. An edit on this Mac (Settings, the menu,
an action) reaches `FloatingWindowController.rulesChanged`, which measures from
the rules last applied and moves only the open windows whose answer changed,
in one retile, after a display transition settles and after ending any
maximize they are in. A reload (iCloud, Nix, a hand edit) or a reset only
moves that baseline, so nothing open moves. Windows that leave a tree for a float
come back to their pre-tile frame when it is on their screen. The full rules
are in `docs/keybinds-and-actions.md`, "Float and tile rules".

Floating workspaces (Hypr+L). `FloatingWindowController.floatingWorkspaces`
holds the workspaces where every window floats, in memory only. Nothing else
asks a window "tile or float" for it: `tileAllVisibleSpaces` calls
`floatStrays` before each visible workspace's pass, and that floats in place
whatever reached the workspace tiled, so the tree never sees it. It also
drops the window's tree membership and admitted entry through
`TilingEngine.removeWindowMembershipOnly`, as Hypr+T does, so a later pass
with less room admits it as a newcomer instead of rejecting the whole set
over a refused incumbent. The toggle itself is one such pass. Three places
ask the flag up front because they plan before any pass:
`WorkspaceOrchestrator.moveToWorkspace` treats the window as a floater, the
cursor placement of a new window skips a floating workspace, and
`ActionDispatcher.assignNewWindows` lifts the tile cap there so nothing
spills on. `moveToNextEmptyWorkspace` hands the window it already resolved
to the same move body, and the batch `moveWindows` floats a tile arriving
from a visible workspace (a parked one is left to `floatStrays`). A tile
parked on a hidden floating workspace on another display saves its frame
carried onto that display (`carriedFloaterFrame`). A tiled drag released on
a floating workspace goes through `TilingEngine.dropTiledDrag` with a
`floatingRelease` closure, so the transaction's gesture check runs first:
only a real move reaches it, and `TiledDragController` then sends the
window with `moveWindows`. There is no preview. Ending the mode is
`endFloatingMode`, shared by the toggle and `LayoutRestorer.restore`; the
restore runs a tiling pass for unfloated windows left in no tree. The
update relaunch handoff writes `relaunchTiles(windows:)` as `unplaced`
refs, from a fresh window walk because the position cache holds only what
is on screen. The behavior is in `docs/keybinds-and-actions.md`,
"Workspace floating mode".

## Coordinate systems

CG (CoreGraphics) uses a top-left origin; NS (AppKit) uses
bottom-left. Conversion anchors on the primary screen height:

```
ns_y = primaryScreenHeight - cg_y - height
cg_y = primaryScreenHeight - ns_y - height
```

`DisplayManager.primaryScreenHeight` is cached and refreshed on
`didChangeScreenParameters`. Every visible-tile / mouse-coordinate
calculation routes through it.

See `docs/coordinate-systems.md` for the multi-monitor edge cases
and the monitor identity contract (user-facing config keys by
`localizedName`; internal state keys by `displayID`).

## Persistence

`UserConfig` (the `@Published` SwiftUI-observable surface) →
`ConfigStore` (raw I/O + iCloud sync) → JSON on disk at
`~/Library/Application Support/HyprMac/config.json`.

Config safety, all in `ConfigStore`:

| Situation | What happens |
|---|---|
| File missing | Defaults. Normal on a first run |
| File unreadable (truncated, garbage, wrong type in a core field) | Log a `.warning` with the reason, never the values. At launch use defaults; while running keep current settings. The file is left alone, since a read mid sync can look unreadable |
| Any save over a file that exists but won't open | Skip the save and log a `.warning`, so nothing replaces bytes HyprMac could not copy. iCloud setup and repair stop the same way |
| Any save over a file that doesn't decode | Copy it to `<name>.unreadable` first, for `config.json` and `monitor-config.json`. If the copy fails, the save is skipped |
| Any save | Atomic, written to the real file behind a symlink so the iCloud link survives. A failure is logged with its error code and the old file stays |
| Any save to a file or folder HyprMac can't write | Skipped. `access(W_OK)` on the resolved file and its folder, so a 0444 file in a writable folder isn't renamed over. Settings shows a read-only notice |
| Something that isn't a regular file at the path (a pipe) | Unreadable, checked with one `stat` before the read, so launch can't block on it |
| A file iCloud hasn't downloaded (`SF_DATALESS`) | Not read on the main thread. It counts as unreadable, so a link to it holds saves. A background read brings it down, and owners reload when it lands |
| A link or linked folder another tool made (Nix, Stow, chezmoi) | Saves go through it if it's writable. The iCloud switch never replaces or moves it, and turns back off, at launch or when the watcher sees the path change |
| Launch finds a link it can't read | Hold `config.json` saves so defaults never reach other Macs. A good file arriving ends the hold, and so does turning sync off or on. `monitor-config.json` still saves. A file lost while running isn't held, because memory holds real settings |
| Launch finds a regular file where the iCloud link belongs | Copy it to `config.json.replaced` if it differs, link, then reload before anything can save |
| Enable sync over a readable iCloud file | When the two differ, Settings asks which to keep. iCloud's: the launch-repair path, so the local file goes to `config.json.replaced`, the path links to iCloud, and the shared settings load. This Mac's: the upload path below. Launch repair never asks; iCloud wins |
| Enable sync that sets nothing up (an iCloud copy not downloaded, a write that fails) | The switch and its preference go back off |
| Enable sync over an iCloud file that doesn't decode, or choosing this Mac's settings | The local file goes up. The bad iCloud file is copied to `config.json.replaced` first, and the local file goes only after iCloud holds its data |
| Toggle sync on a private file | The mode carries across, so a 0600 file stays 0600 in iCloud and back |
| Reset all settings | One update, after a confirmation in Settings → Advanced. Both files are copied to `<name>.replaced` first. When a file is there and no copy can be kept, nothing resets and the log says why. Double tap goes on, as on a new install |
| Keys → Reset keybinds | Asks first, then replaces every keybind, launchers and commands too, and turns double tap on. `config.json` is copied to `config.json.replaced` first; nothing is copied when both are already the defaults. No copy, no reset, as above |
| A section's reset (General, Tiling, Workspaces, Monitors, Mouse, Appearance) | Asks first. `UserConfig.resetToDefaults(_:)` (Appearance: `resetAppearanceToDefaults`) resets only that section's keys, after copying both files like Reset all. Per-Mac preferences (Dock, menu bar, login item, iCloud, updates, logging) are never reset |

Copies live beside the local path and never sync. Each takes the mode of the
file it copies, so a 0600 file gives a 0600 copy. An older copy is never
overwritten: new bytes get `.2`, `.3` and so on, and the same bytes aren't
copied twice. Nothing reads or prunes them. They are there for a person.

The watcher covers both files. Off the main queue it checks every 2 s which
entry, folder and file each path reaches (`FileMark`: device, inode, size,
mtime, ctime), and holds the reached file open for events so an edit in place
shows at once. Main compares each mark with the one taken at the last read or
save, so only outside changes reload, and a change made while stopped shows at
the next start. A re-pointed Home Manager link, a swapped folder and a file
that appears late all show up this way. A save of `config.json` still reports
once, because the reload that follows a save is existing behavior: it re-merges
default keybinds and pins the bracket length.

Known limits: on macOS 13, an evicted iCloud file is a `.config.json.icloud`
placeholder that nothing here asks to download, so that link stays held and
launch repair treats iCloud as empty. A hold is only in the log, with nothing in
Settings. Unknown keybinds a newer build wrote are still dropped on save.

`ConfigMigration` handles one-time data migrations and schema
versioning: the monitor-config split (per-machine `maxSplitsPerMonitor`
and `disabledMonitors` moved out of the synced config into
`monitor-config.json`), the bracket color split from the border color, and
the toggle-floating and focus-floating keybind moves.

`ConfigUpdateCoordinator` observes one post-mutation signal from `UserConfig`
and compares complete snapshots against the initial configuration. Disk reloads
emit after all properties have been stored. Geometry and monitor changes route
to layout callbacks; appearance changes route only to chrome updates. This
avoids first-reload retiles, stale `@Published` reads, and duplicate listeners
after restart. Hover response and focus-follows-mouse are read on each mouse
event and need no update callback. See [settings polish](settings-polish.md).

The on-disk JSON wire format for keybinds is frozen — see
`docs/keybinds-and-actions.md` for the contract.

## Caps Lock remap

`hidutil`'s `UserKeyMapping` is one system-wide list. Users with their
own system-wide mappings (from a LaunchAgent or a script) share it with
HyprMac, so
`KeyRemapper` never writes the whole list from scratch. It reads the list
through IOKit (`IOHIDEventSystemClientCopyProperty`), changes only its own
Caps Lock → F18 entry, and writes the result with `hidutil property --set`.
The rules are the pure `KeyMappingMerge`, pinned by `KeyRemapperTests`:

- Install adds the entry once. Every other entry keeps its place.
  Repeated launches never add a second copy, and a list that already
  matches is not written.
- Remove (at quit, on pause, when the Hypr key changes away from Caps
  Lock, and at launch when it is not Caps Lock or HyprMac starts paused)
  takes out only that entry. It never writes `[]` over other entries.
- A user entry whose source is Caps Lock (Caps Lock → Escape, say)
  cannot coexist with ours. While Caps Lock is the Hypr key, ours takes
  its place in the list, and the user's entry is held in the
  `heldCapsLockKeyMappings` default. The hold is stored before the write
  and cleared only after a successful one. Remove puts it back where ours
  was. If something else has mapped Caps Lock by then, or ours is already
  gone, the hold is dropped instead. Taking over, putting back and
  dropping each log at `.notice`.
- A list with an entry HyprMac can't reproduce exactly (not a plain
  src/dst pair of whole numbers) is left alone. Nothing is written, and
  the skip logs at `.error`. With Caps Lock as the Hypr key, that leaves
  the Hypr key dead until the list is fixed.
- An entry identical to ours counts as ours, whoever added it.

It reads through IOKit instead of parsing `hidutil property --get`: the
key is public (`kIOHIDUserKeyUsageMapKey`), the value comes back typed, and
the `--get` output is a CoreFoundation description string with no stable
format. A missing property (nothing set since boot) reads as an empty
list. If that read ever came back empty while our entry was set, remove
would write nothing and leave F18 in place.

The entry is in the list only while Caps Lock is the Hypr key and HyprMac
is active (`KeyRemapper.wantsRemap`). Pausing, from the menu bar, Settings,
Hypr+P, a `hyprmac://action/toggleTiling` link or a config file change,
removes it, so Caps Lock is a plain Caps Lock while paused (#94) and a held
user mapping such as Caps Lock → Escape is back in place. Resuming installs
it again. All of these go through `ConfigUpdateCoordinator.onEnabled`.

Right after an install is written, `KeyRemapper.turnCapsLockOff` turns the
Caps Lock state off if it is on (`IOHIDSetModifierLockState`). The key has
just stopped being Caps Lock, so a lock left on while paused or before
launch could not be turned off otherwise. An install that writes nothing
leaves the lock alone.

While HyprMac is active the only way to Caps Lock is the optional double
tap of the Hypr key (`doubleTapHyprTogglesCapsLock`, on for new installs, off for configs saved
before it existed; see
"Hypr key" in `keybinds-and-actions.md`).

While paused the event tap also stops swallowing the Hypr key.
`HyprKey.keepsShortcutsWhilePaused` splits the choices:

- Caps Lock, Tab, backtick and backslash are not Hypr at all while paused.
  They type or toggle again, and Hypr+P, Hypr+K and Hypr+O do not run.
  Resume from the menu bar, Settings or a link.
- F13 to F20 and the modifier keys pass through to macOS and are still
  watched, so Hypr+P, Hypr+K and Hypr+O keep working.

Exit paths:

| Exit | Remap |
|---|---|
| Quit (menu, Sparkle relaunch, logout) | Removed in `applicationWillTerminate` |
| SIGTERM (`kill`, launchd, the deploy recipe) | `AppDelegate.quitCleanlyOnSIGTERM` turns it into a normal quit, so it is removed and hidden windows come back on screen. A hung main thread no longer dies on SIGTERM |
| SIGKILL, a crash | Left in place. The next launch removes it if Caps Lock is no longer the Hypr key or HyprMac starts paused, and the next quit or pause removes it otherwise. A restart of the Mac clears the whole list. By hand: quit HyprMac, then `hidutil property --set '{"UserKeyMapping":[]}'` (this clears every mapping in the list) |

The Debug and Release apps have separate defaults domains, so each holds
its own displaced entry. Running one after the other while an entry is
held can put back a mapping the user no longer has. Quit one variant
before starting the other.

### Each keyboard's copy (#103)

The list is not what a key reads. Each keyboard service holds its own
copy, and only the copy changes what the key does. A system-wide write
copies the list into every keyboard present. A keyboard the event system
makes later (a plug-in, a Bluetooth reconnect, a keyboard rebuilt on wake)
gets no copy, so its value reads `(null)` and Caps Lock on it is still
Caps Lock, while the list still says Caps Lock → F18.

`KeyRemapper.reassertHyprKey` checks each keyboard when the list already
has our entry (`IOHIDEventSystemClientCopyServices`, keyboards only). A
keyboard with no copy gets the current list through
`IOHIDServiceClientSetProperty` on that keyboard alone, then reads it back.
The system list and every other keyboard stay as they are. A keyboard with
any list of its own, even an empty one or one without our entry, was set
by someone (`hidutil --matching`, another tool), so it is left alone. It
runs on the wake, unlock and session-active notifications, and one and
four seconds after keyboards stop arriving (`KeyboardArrivalWatcher`, a
registry notification on `IOHIDEventService` with keyboard usage, started
and stopped with `WindowManager`). The second look catches a keyboard the
event system lists late, or one that refused the list the first time; a
burst of arrivals replaces the checks still waiting. Starting the watcher
runs one check too: a keyboard plugged in between the launch write and the
registration is no arrival. It also gets the same one- and four-second looks,
for a keyboard already there that the event system lists late. Pinned by the #103 tests in
`KeyRemapperTests`.

A service client works only while the event system client that listed it
is alive. A call on one after its client is released aborts the process
(`os_unfair_lock` unowned abort inside `IOHIDServiceClientCopyProperty`),
so `withKeyboardServices` holds the client for the whole read or write.
`testLiveKeyboardReadOutlivesItsClient` is the one live read in the tests.

Per-keyboard mappings set with `hidutil --matching` are not in the list,
and each system-wide write replaces them: on macOS 15.8 a write, even of
an identical list, put the list over a keyboard's own mapping. So
`KeyRemapper.update` reads every keyboard before a write. A keyboard whose
copy differs from the list gets its own mapping back right after the
write, exactly as it was, so install, remove and the wake check change
only HyprMac's entry. A keyboard with no copy isn't one of them; the write
gives it the list. An own mapping HyprMac can't parse is replaced, and
that logs at `.error`.

A put-back is confirmed by reading it back. One the keyboard refuses stays
owed in `PendingOwnMappings`. Every later check (the 4 s arrival check,
wake, unlock, session active, paused or not) and every later write try it
again. Only reading it back, or the keyboard going away (its own mapping
goes with its service), clears it. The store lives in memory: a put-back
still owed when HyprMac quits is lost.

Checked on the hub (macOS 15.8, 2026-11-23): an unentitled process can set
and read back one keyboard's copy, and the set leaves the other keyboard
and the list untouched. A null value is refused, so the `(null)` state
can't be made by hand; it needs a new keyboard service. Apple's TN2450
says mappings go away when a keyboard service is removed; the issue's
evidence shows a new service on wake with `(null)` beside older ones that
kept the copy.

## Physical Caps Lock read

With Caps Lock as the Hypr key, letting go of Control while Caps Lock is
still held makes macOS send an F18 keyUp in the same millisecond (#81). It
looks exactly like a real release: same event source fields, and the HID
system state also says F18 is up. No second keyUp comes on the real
release. The event tap can't tell them apart, so Hypr used to end early and
the next arrow went through as a plain arrow.

`PhysicalKeyMonitor` reads the key itself. It opens every keyboard through
`IOHIDManager` without seizing it, with input values matched to Caps Lock
only (page 7, usage 0x39), so no other key reaches HyprMac. The pure
`PhysicalKeyHoldState` tracks which keyboards hold it: held on two, one up,
still held; the holding keyboard unplugged counts as released.
`HotkeyManager` takes the reader through `PhysicalCapsLockReading`, so tests
drive it with a fake.

- An F18 keyUp while Caps Lock is physically held is ignored. The physical
  up then ends Hypr. On a normal press the physical up lands 1–5 ms before
  the F18 keyUp, so presses end on time.
- The monitor runs only while Caps Lock is the Hypr key, the tap is
  running, and `IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)` says
  granted. `refreshPhysicalKeyMonitor` decides, on start, on a Hypr key
  change and on each 5 s health-check tick. Anything else means no
  keyboard is opened and the tap behaves as before.
- Reading a keyboard needs ListenEvent access, the one System Settings
  lists as Input Monitoring. macOS grants it to an app that has
  Accessibility, so HyprMac never asks for it and shows no UI for it.
  Confirmed on macOS 27.2.1 with the Debug app: after
  `tccutil reset ListenEvent`, with no Input Monitoring entry at all, the
  check said granted and `IOHIDManagerOpen` succeeded. Accessibility off
  made the check say denied; back on, granted again and the monitor
  started. HyprMac never calls `IOHIDRequestAccess`.
- If the open fails, it logs once per error code and the tap keeps the
  old behavior. The health check retries quietly.
- Missed ups can't leave Hypr stuck for long: a tap interruption, sleep,
  wake, lock or unlock resets the held state; a keyboard removal releases
  its hold; revoked access (Accessibility turned off) stops the monitor
  and ends a press whose F18 release was ignored. If an up is missed
  anyway, the next Caps Lock press ends it.

### Missed Hypr presses

The keyboard reader also checks that each Caps Lock press reached the tap.
`PhysicalKeyMonitor.onPress` fires on every down. `HotkeyManager` then
waits `HyprMissWatch.grace` (150 ms) on main. If no `hypr ↓` came within
that time (or up to 50 ms before the press), the press missed. On a MacBook,
507 presses in one day reached the tap 0–31 ms after the keyboard's down.

- No check runs while tiling is paused (no remap, no F18), for another Hypr
  key, or when Hypr is already held.
- `HyprMissResponder` logs one line per 10 s at most, and counts the rest.
  If the tap is off, it turns the tap back on. If the remap is gone, it
  calls `KeyRemapper.reassertHyprKey`.
- With Secure Event Input on, macOS gives no event tap any key. The app
  still gets the key. HyprMac can't override this. The check needs the
  keyboard reader to see the press; whether IOHIDManager still sees keys
  under secure input is not yet confirmed on a real keyboard. Instead `SecureInputNoticeController` shows "Keyboard
  shortcuts are paused while <App> has secure input on" once per run of
  misses. A run ends at the next `hypr ↓`. The panel takes no clicks and
  never takes focus.
- The holder pid comes from the registry's `IOConsoleUsers` entry for this
  user. `CGSessionCopyCurrentDictionary` has the same key, but on macOS 15
  it names the frontmost app, whoever holds secure input.
- Pinned by `HyprMissWatchTests`, `HyprMissReportTests`,
  `HyprRemapStateTests` and `HotkeyManagerMissedPressTests`.

## Single instance

Two copies of HyprMac must never run together. Each has its own event tap
and tiling engine, so they move the same windows against each other, and
the first to quit takes the Hypr key remap away from the other. That holds
for the release beside the Debug app too: they are the same window manager
under two bundle ids.

macOS does not prevent it. LaunchServices folds a second launch into the
running app only when the launch goes through it and names the same bundle
path. Then the running app gets a reopen, which shows Settings, even when
the two launches come together at login (`docs/debugging.md`, "Settings
opened at login"). These all
start a second process instead:

- a launchd agent that runs `Contents/MacOS/HyprMac` directly, as the Home
  Manager module's does (`docs/nix.md`), while a login item or a hand
  launch has already started the app
- a copy at another path with the same bundle id
- the Debug app (`com.zachgray.HyprMac.debug`) beside the release
- `open -n`, or the binary run from a shell

`LSMultipleInstancesProhibited` does not stop a directly run binary, so
`Info.plist` does not set it.

`SingleInstance.claimOrExit()` is the first thing `HyprMacApp.init` does,
before Sparkle, the menu bar item or `AppDelegate` exist. It takes an
exclusive, non-blocking `flock` on
`~/Library/Application Support/HyprMac/instance.lock` and keeps the
descriptor open for the life of the process. Every build uses that one
file. Both apps are unsandboxed, so both resolve the same folder.

The holder writes `<bundle id> <pid>` into the file. The text is only a
label; the lock is the `flock`. A copy that can't get the lock reads the
label, logs one `.notice` under `lifecycle` and calls `exit(0)`:

```
HyprMac is already running (com.zachgray.HyprMac, pid 4321); this copy (com.zachgray.HyprMac.debug) is quitting
```

Nothing is shown, and the running copy is not told. A Debug build also
writes the line to the file log.

| Case | What happens |
|---|---|
| Two copies start at the same moment (a login item and a launchd agent at login) | The kernel gives the lock to one. No start times or pids are compared |
| The old copy is still quitting (a quit followed at once by a reopen) | The new copy retries every 0.1 s for up to 3 s (`quitGrace`), then takes over. Sparkle starts the new version only after the old process is gone, so an update does not normally wait at all |
| The holder crashed or was killed | The kernel freed the lock with the process. There is no stale lock and nothing to clean up |
| A launchd agent started the second copy | Exit code 0 is a successful exit, so `KeepAlive = { SuccessfulExit = false; }` does not start it again |
| The Debug app beside the release | They share the lock, so whichever started first runs and the other quits. To switch, quit the running copy first (`docs/laptop-debug-deployment.md`) |
| Both are login items | The kernel picks one at login. Keep "Launch at login" on in one of them only |
| An XCTest host (any `XCTest…` environment variable) | Not guarded and no lock taken, so hosted tests run while any HyprMac is open, and a HyprMac can start while they run. The isolated harness never runs `HyprMacApp.init` |
| `--check-accessibility`, `--request-accessibility`, `--check-input-monitoring` (Debug app), `--preview-overlays`, `--probe-frame` (`DEBUG` builds) | Not guarded and no lock taken. They answer and quit without starting the window manager, and are meant to run beside it. A new one-shot flag must be added to `SingleInstance.isOneShotDiagnostic` |
| The lock file can't be opened or locked (a read-only folder, a file system without `flock`) | The copy runs unguarded and logs a `.notice`. A broken lock must never keep HyprMac from starting |
| A command HyprMac starts (`runCommand`, the status hook, `hidutil`) | The descriptor is opened `O_CLOEXEC`, so a child can't inherit the lock and hold it after HyprMac quits |

The lock is per user, since the folder is in the home directory. Two users
on one Mac each run their own copy.

## Permissions

- **Accessibility** (System Settings → Privacy → Accessibility) —
  required for AX queries and CGEventTap.
  `AppDelegate.applicationDidFinishLaunching` checks it. Without it, the
  stage opens at its Access step (`Welcome/AccessStep.swift`, see "First
  launch, updates and the tutorial") and AppDelegate polls once a second;
  a grant starts HyprMac with no relaunch.
  Grant, on the Access step or in Settings → General, never fires the
  system prompt:
  `AccessibilityDragHelper` (`App/AccessibilityDragHelper.swift`) opens the
  Accessibility list and floats a small panel under the System Settings
  window, with the panel's icon in line with the icons in the list. That
  window is the largest one of System Settings in the window list, so the
  password dialog doesn't pull the panel away. The link is sent
  again when that window first shows, since a System Settings still
  launching can drop it and open on Wi-Fi. The panel's HyprMac icon drags
  the app bundle's file URL, so dropping it on the list adds HyprMac
  switched on. It follows the window while System Settings is in front.
  The flow ends on the grant, or gives up on the panel's ×, when System
  Settings quits, or after 15 s with no System Settings window on screen.
  The panel flies in from the Grant click on its first show. The window
  that pressed Grant stays on screen, moved beside System
  Settings when its window first shows, and says it is waiting, with Open
  Again in place of Grant: a user who looked away comes back to it. On the
  grant the panel goes at once, and the rest waits 1 s so HyprMac can be
  seen landing in the list: then that window comes to the front with the
  check, and System Settings quits if Grant launched it; a second Grant
  after × still counts that launch. The Access step's own poll leaves the
  check alone while the flow runs. The panel is navy in light and dark,
  for every caller.
  Accessibility also covers the physical Caps Lock read above: macOS
  treats an app with Accessibility as having Input Monitoring, so there is
  no second permission to grant.
- **Caps Lock set to "⇪ Caps Lock"** in System Settings → Keyboard →
  Keyboard Shortcuts… → Modifier Keys — that pane applies in the HID
  event system, before the `hidutil` user mapping and before any
  CGEvent exists, so "No Action" (or any other choice) swallows the key
  before `KeyRemapper` or the event tap sees it. It is per keyboard.
  The same holds for Option and Command on either side, and for
  Control, which older configs may still use (see "Hypr key" in
  `docs/keybinds-and-actions.md`). Shift, Tab, backtick, backslash and
  F13–F20 are not in that pane. macOS exposes no supported way to read or change this,
  so HyprMac never claims it is verified: `HyprKeySystemGuidance`
  supplies the copy and the deep link shown in onboarding's Hypr key step,
  the tutorial's first lesson, and Settings → Keys.

HyprMac runs without disabling SIP, but is not App Store compatible —
it uses private SkyLight APIs (`_SLPSSetFrontProcessWithOptions`,
`SLPSPostEventRecordTo`, and the `SLSWindowQuery…` calls behind
`DeclaredSizeLimits`, which only feed logs), a private AX API
(`_AXUIElementGetWindow`), and runs `hidutil` as a process. The public API replacements do not exist.
Only the standalone `tools/space-test.swift` probe calls the CGS Space functions.

## First launch, updates and the tutorial

`AppDelegate` decides once per launch, before it writes its own flags,
whether this Mac is already set up (`RuntimeVariant.alreadyOnboarded`).
Any one sign counts: `hasSeenOnboarding` (the Debug app also reads the
release domain's), a `lastSeenVersion` from any earlier launch, or a
config.json that was there when `UserConfig` loaded it
(`UserConfig.hadConfigFileAtLoad`, true even for an unreadable file).

| Launch | What shows |
| --- | --- |
| Fresh install, no access | The stage: onboarding from Access, then Hypr key, Make it yours, and the tutorial offer |
| Fresh install, access already there | Onboarding from Hypr key |
| Set up, no access (revoked, or a new copy) | The Access step alone (`StageSession.accessOnly`), with Done, then nothing else |
| Set up, new version | What's New (`Welcome/WhatsNewView.swift`), release app only |
| Set up, same version | Nothing |

Upgraders never see Hypr key or Make it yours, so onboarding can't change
their settings. Every launch then writes `hasSeenOnboarding` and
`lastSeenVersion`. The tutorial (`StageSession.tutorial`) opens from the
menu bar, Hypr+K's Tutorial button and Settings → General's Replay the
tutorial, all through `AppDelegate.showTutorial`. It runs on the HyprMac
Practice helper's windows (`Contents/Helpers`) and leaves the user's own
windows alone. Practice starts only on an empty workspace of the pointer's
screen that tiles at least four windows (Max splits, and the display tiling
at all), and only once the switch there has landed. Lesson 3 sends to a
second empty workspace, picked when lesson 3 opens. Without them, lessons 2
to 5 show why in place of their tasks, and each later lesson tries again.
Lesson 4 starts from three tiled practice windows: one away on lesson 3's
other workspace, or floating, closes and opens again tiled. It follows
Keep floating windows in front. On, it's float two, click the tile (they
stay in front), tile one back. Off, the floaters tuck behind the tile you
go back to, so bringing each back with Hypr+Shift+T comes before tiling one
back. The last why line names Hypr+Shift+T either way.
Make it yours preselects Keep floating windows in front and writes it as
onboarding ends, so macOS asks for Screen Recording then; without a usable
grant the step shows the permission first (see docs/debugging.md, "Keep
floating windows in front"). Upgraders to 0.29.0 got it from What's New's
Turn On button (`WhatsNewAction`). A row's button can also open Settings at
a place in it: 0.30.0's Set One Up opens Workspaces at the scratchpads
(`SettingsWindow.show(_:at:)`, `SettingsRoute`).
When the tutorial starts (a replay, or onboarding leading into it),
`WindowManager.snapshotDeskForTutorial` writes the user's desk the way an
update relaunch does (`tutorial-desk.json` in Application Support): trees,
floaters and their frames, the scratchpad, each screen's workspace and the
focused window. Every way out (Done, Skip Tutorial, Leave, quitting)
puts it back after the practice cleanup (`restoreDeskAfterTutorial`).
Windows opened since stay put, closed ones are skipped, an unchanged desk
is left alone, and settings picked in Make it yours stay. A desk left by a
crash is dropped at the next launch.
Esc on a lesson asks first, in the card: "Leave the tutorial? You can pick
up here later." Keep Going (Return) or Esc again carries on; Leave exits.
Esc in Hypr+K or Hypr+I only closes that panel. Leaving early (Leave, Skip
Tutorial, or HyprMac quitting mid-lesson) keeps the lesson in local
defaults (`tutorialResumeLesson`, never the synced config), and the
tutorial opens there next time with a Start over link. Done clears it.
Each lesson can start on its own: practice opens its windows, and a
practice window the user closes opens again (window 4 floating, in
lesson 5).
Lesson 7 records whether tiling was on when it opened. Only an on-to-off
change during it is its own, kept in local defaults
(`tutorialPausedTiling`, never the synced config). Ending the tutorial,
or the next launch after a crash, turns tiling back on only then.
The stage fills the screen, but its bars and the lesson bar inset by the
visible frame, so the Dock never covers them. In the Debug app, `--force-onboarding` runs onboarding on a
Mac that's set up; Make it yours then writes real settings, so back up
the config first. `--force-whats-new` shows What's New, which the Debug
app otherwise never shows.

## Known limitations

These are documented in detail in their respective `docs/` files;
this list is the index.

- **1 px hide-corner sliver** — hidden workspace windows leave a
  one-pixel visible corner. macOS limitation.
- **Floating windows can sit behind tiled windows** — without SIP
  disabled, HyprMac cannot reliably set another process's window
  level. `Hypr+Shift+T` cycles and raises floaters, and `raiseBehind` runs
  on app activation and after discovery. It raises only floaters a tile
  overlaps, stands down while the frontmost app has a menu open, and cools a
  pair down when a raise does nothing. The focused window sits above a floater
  wherever they overlap, and a floater is on top of every other tile. See
  `docs/debugging.md` "Floaters and open menus".
- **A visible move's rollback can degrade** — if a restoration write or its
  readback fails, `applyVerifiedLayoutAttempt` returns `.degraded` and the
  window can stay on the destination screen while it is assigned to the
  source. The next poll reads it as drift and completes the move the user saw
  refused. No recovery owns the failed restoration; admission recovery acts only
  if the drift retile fails.
- **Two-axis ratio adjustment can flip a split's axis** — when a window needs
  more than its slot in width and height, and a split on the way up has no
  pinned axis, the width pass can turn that split and leave the height pass
  nothing to adjust. Smart insert pins the axis, but a turn or a move to a
  screen of the other orientation drops the automatic pins
  (`BSPTree.dropAutomaticSplitOverrides`). `HyprMacTests/BSPTreeTests.swift`
  skips this case.
- **Squishy-sibling swap rejection** — when a swap squishes a
  sibling app that has no AX-reported or readback-confirmed minimum
  size (the canonical case in the user's setup is Sidenote), the
  mathematical layout fits and the swap accepts even though the
  resulting compression may look wrong. See
  `docs/tiling-algorithm.md` "Known limitations".
- **Two physical monitors with identical localized names cannot be
  configured separately** — user-facing per-monitor config keys by
  `localizedName`. See `docs/coordinate-systems.md` for the contract.

## Known cleanup

These are not bugs:

- **Code with no production caller:** `BSPTree.compact`, `BSPTree.smartInsert`
  and `RetileAllPlanner.pack`. Only tests call them.
- **Forgetting a window is split in two** —
  `WindowStateCache.forget(_:)` clears cache state and
  `applyForgottenIDExternalCleanup(_:)` runs the engine / workspace
  / focus side. Intentional: the discovery apply-loop calls them
  separately so it can clear cache state for a batch in one pass
  and run external cleanup per id.

## Where to look next

- `CLAUDE.md` — hard rules, verify commands, doc map.
- `docs/tiling-algorithm.md` — BSP algorithm, smart insert, two-pass
  layout, min-size memory.
- `docs/coordinate-systems.md` — CG ↔ NS, multi-monitor edge cases,
  monitor identity contract.
- `docs/keybinds-and-actions.md` — `Action` enum, Codable contract,
  frozen JSON case keys.
- `docs/debugging.md` — Console.app filters, verbose-logging toggle.
- `docs/desktop-switching-notes.md` — why workspaces are virtual.
- `docs/testing.md` — test harness traps, headless runs, Release build.
- `docs/status-bar.md` — `state.json`, hook, status links.
- `docs/external-control.md` — `hyprmac://action` links.
