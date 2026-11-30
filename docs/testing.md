# Testing

## The test gate

`scripts/test-isolated.sh` is the test gate for contributors and for
`scripts/release.sh`. It generates a separate project that builds HyprMac as a
testable library. It never starts the window manager or reads live settings.
Home, cache, and tmp are redirected under `build/sizing/isolated-tests/`. The
test run itself takes about 35 seconds. The build comes on top of that. Each
run deletes the isolated config first and passes `-iCloudSyncEnabled '<false/>'`, because a debug build would
otherwise inherit the release app's real preference.

```bash
./scripts/test-isolated.sh --debug-variant                  # full suite, no Sparkle
./scripts/test-isolated.sh --debug-variant BSPTreeTests     # one class
./scripts/test-isolated.sh --debug-variant BSPTreeTests/testName
./scripts/test-isolated.sh /path/to/Sparkle.xcframework     # release variant, as release.sh runs it
```

## Supported environments

The suite is maintained and verified on the hub: macOS 15.8 with Xcode 26.3,
through `./scripts/test-isolated.sh --debug-variant`. That run gives 2339
tests, 35 skipped, 0 failures. macOS 26 or 27 and Xcode 27 are
welcome, but the maintainer has not verified them.

The harness loads the test library through rpaths. It runs `xctest` directly
and needs no `DYLD_*` variables.

## Traps

- The second argument goes straight to `xctest -XCTest`. It must start with
  a bare class name. A `HyprMacTests/` prefix runs 0 tests and still exits 0.
  Always check that `Executed N tests` shows a nonzero N and `0 failures`.
- After config schema or `Action` changes, also run
  `KeybindDecoderToleranceTests` and `ConfigMigrationTests` by name.

## Headless runs

The hub runs tests with no display. Tests that need a real `NSScreen` throw
`XCTSkip`, so skips are expected. Engine tests still run: they pass a
synthetic screen through `DisplayManager(screenSource:)`. New test screens
subclass `SyntheticScreen` in `HyprMacTests/BSPTestSupport.swift`, never
`NSScreen` directly: on macOS 26 and 27 AppKit traps on `localizedName`,
`isEqual:`, `deviceDescription` and `backingScaleFactor` of a detached
`NSScreen`, and `SyntheticScreen` answers those four (a unique screen number
from 1000 up, scale 1, identity equality). Override `frame` and
`visibleFrame` as before. Examples: `TilingEngineTiledDragTests`,
`FullscreenWorkspaceOrchestratorTests`.

Snapshot tests render only on request: `HYPRMAC_RENDER_UI=<dir>` for
`InterfaceSnapshotTests`, `HYPRMAC_RENDER_OVERVIEW=1` for
`WorkspaceOverviewPresentationTests`.

## Other builds

Release universal build, unsigned (resolves Sparkle over the network):

```bash
xcodebuild -project HyprMac.xcodeproj -scheme HyprMac -configuration Release \
  -derivedDataPath build/release-check ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO \
  CODE_SIGNING_ALLOWED=NO build
lipo -archs build/release-check/Build/Products/Release/HyprMac.app/Contents/MacOS/HyprMac
```

Static analyzer:

```bash
xcodebuild -project HyprMac.xcodeproj -scheme HyprMac -configuration Debug \
  -derivedDataPath build/analyze CODE_SIGNING_ALLOWED=NO build analyze
```

Lint: `.swiftlint.yml` exists, but `swiftlint` is not installed on the hub and
the last recorded baseline already had errors. Do not claim a lint pass.

Tests do not prove window behavior. For behavior changes, run the Debug app on
the MacBook ([laptop-debug-deployment.md](laptop-debug-deployment.md)).

## Testing the update flow

The updater can be tested end to end on the MacBook without the real
appcast, the real EdDSA key or a GitHub release.

`./scripts/build-update-test.sh /path/to/Sparkle.xcframework` builds into
`build/update-test/`:

- `old/HyprMac Debug.app`, version 0.0.1. It has the debug bundle id, so it
  uses the Debug app's Accessibility grant and its own defaults domain, but
  it is built with Sparkle and without `HYPRMAC_DEBUG_VARIANT`.
- `feed/`, a fake appcast offering version 99.0.0, the signed archive, and
  `serve.py`. The key is made for that run and thrown away.

On the MacBook, back up `~/Library/Application Support/HyprMac/`, quit the
running HyprMac, copy both folders over, and run the test app from a folder
outside `/Applications`. Quit every copy first, release or Debug: the test
app shares the single-instance lock (`instance.lock`), so beside another
copy it exits at launch with one log line and nothing on screen. Check
`ps` for a lone HyprMac and `hidutil property --get UserKeyMapping` after
each launch.

```bash
/usr/bin/python3 feed/serve.py &              # 127.0.0.1:18765
defaults write com.zachgray.HyprMac.debug updateIdleInstallSeconds 20
/usr/bin/open 'old/HyprMac Debug.app'
```

Use the system Python for the feed. On macOS 27 a Homebrew Python opens the
Local Network permission dialog and its listener times out until someone
answers it.

- With the defaults as shipped, the app downloads 99.0.0 at launch, the
  menu bar shows the dot, and the install runs once the Mac has been idle
  for 20 seconds. The file log has `update:` and `relaunch handoff` lines.
  The bottom of the Settings sidebar shows "Restart to Update".
- `defaults write com.zachgray.HyprMac.debug SUAutomaticallyUpdate -bool false`
  gives the window path instead. `serve.py --appcast-delay 8` makes the
  launch check finish late, so the find takes the scheduled path: a dot and
  no window. The Settings sidebar shows "Show Update".
- A `DEBUG` build runs the menu's update row on the distributed
  notification `com.zachgray.HyprMac.test.activateUpdate`, for driving it
  over SSH.

Afterwards delete the test folders and the `SU*` and
`updateIdleInstallSeconds` keys from the debug domain, and start the usual
app again.

### Channels

`./scripts/build-update-test.sh --channels /path/to/Sparkle.xcframework`
builds the beta channel's test instead, with build numbers worked out from the
versions as `release.sh` does:

- `old/HyprMac Debug.app`, stable 0.0.1 (build 199).
- `old-beta/HyprMac Debug.app`, 0.1.0-beta.1 (build 10001).
- `feed/appcast.xml`, a stable 0.0.2 (build 299) and the beta 0.1.0-beta.1
  with `<sparkle:channel>beta</sparkle:channel>`. A copy is kept as
  `appcast-stable-and-beta.xml`.
- `feed/appcast-with-final.xml`, the same plus the final 0.1.0 (build 10099).
  Copy it over `appcast.xml` to publish the final.

Turn off automatic installs first
(`defaults write com.zachgray.HyprMac.debug SUAutomaticallyUpdate -bool false`),
so a find shows Sparkle's window and installs nothing. Each check logs
`update: found <version> (<build>) on <channel>, beta updates on|off` or
`update: none found`. The switch is `HyprMacBetaUpdates` in the debug domain;
quit, `defaults write` it, and launch again, or flip it in Settings, which
checks again at once.

| Run | Switch | Feed | Offered |
| --- | --- | --- | --- |
| `old` | off (unset) | stable and beta | 0.0.2 |
| `old` | on | stable and beta | 0.1.0-beta.1 |
| `old-beta` | unset (counts as on) | with final | 0.1.0 |
| `old-beta` | off | with final | 0.1.0 |
| `old-beta` | off | stable and beta | none |

Delete `HyprMacBetaUpdates` with the `SU*` keys afterwards.

## Live acceptance checklist

Unit tests do not cover these. Run them on the MacBook with the Debug app, after
live setting changes are approved. There are ten workspaces; Hypr+0 selects 10.

Closing and lifecycle:

1. Tile three windows from two apps and leave the pointer still. Close the
   focused window with Hypr+W, then with the title-bar button, then with the
   app's close command. The other windows should grow into the freed slot with
   no hover or focus action. Repeat for app quit, minimize, restore, and a batch
   close while the app stays alive. A cancelled unsaved-document close must
   leave the document tiled.

Borders and scratchpad:

2. Turn persistent borders off. Send a window to the scratchpad, summon and
   dismiss it, and trigger a rejected operation. Turn borders off again during a
   focus, floating, info or error fade. No persistent colored border should
   stay or come back. The red rejection shake is expected and must end.
3. With the scratchpad tiled default on, send a new member to a hidden layer and
   to a visible one, then summon it. It should tile. Float a member by hand,
   hide and show the layer, and check the choice holds. Repeat with the default
   off, and with a layer too full for another tile.

Custom scratchpads (back up `~/Library/Application Support/HyprMac/` first):

- Make one in Settings → Workspaces with one app and a key. With the app not
  running, press the key: the app launches and the layer comes up with its
  window focused. Press again: it goes away and focus goes back.
- Two apps, one not running: the first shows at once and the second joins. The
  layer must not drop and come back.
- Close every window, minimize, or Cmd-H the app, then press the key: a window
  comes back in the layer.
- With it up, Hypr+S swaps to main with no scrim flash, and the key swaps back.
  Hypr+Shift+3 moves a member out; the key brings it back. Hypr+Shift+S on a
  member sitting on a workspace sends it home with "→ <Name>".
- Sleep and wake, a monitor unplug, a HyprMac quit and relaunch, and Retile All
  with a member moved out: windows park again and tile in the inset region.
- Record a taken chord in the key sheet, the Keys tab and the app launcher: each
  refuses it and names the holder. Cmd+Space is refused while Spotlight's
  shortcut is on and free once it is off.
- Delete a scratchpad with its windows parked: they come back to a workspace.

Retile All (Hypr+R):

4. With two monitors, spread windows over workspaces 1 to 10 and switch to
   workspace 4. Press Hypr+R. Each screen's windows should fill the workspace
   showing on that screen first, and only the excess goes to the next workspaces
   in numeric order.
   Windows a window rule pins should land on the pinned workspace. Changing the
   visible workspace changes the result, and changing focus can change which
   windows overflow. Scratchpad, minimized, excluded and disabled-monitor windows
   keep their own handling.
5. Repeat with vertically stacked monitors, one disabled monitor, a native
   fullscreen Space, and a monitor unplug and replug.

Hypr+F (maximize):

- Maximize a tile and press again. It goes back to its slot and the other tiles
  did not move. Repeat with a floater.
- Switch away and back: still maximized and focused. Arrow key to a neighbor,
  Cmd-Tab to another window on the workspace, or a drag of the window: each puts
  the layout back. Open a new window or close the maximized one: same.
- Hover and click stay on the maximized window. Dim and the focus border follow it.
- Each start and end shows the FULLSCREEN HUD. The Full menu bar shows the icon while a
  showing workspace has a maximized window, and the numbers again otherwise. Compact
  fills its badge while the workspace it shows has one, or puts the icon beside a
  workspace name shown as text: anything but one Latin letter or digit (SF Symbols
  has badge symbols only for those).
- Try Screen Sharing or another fixed-size window: red flash, nothing moves.

Move to dedicated workspace (no default chord; bind it in Settings → Keys):

6. Move tiled and floating windows. Only the focused window moves. It fills the
   padded usable area, keeps focus, and the destination HUD shows. If the app
   has several windows, its siblings stay on the source workspace.
7. Put the pointer on a different monitor. The destination follows the focused
   window's display, not the pointer.
8. With two and three monitors, the scan stays on the window's display, wraps,
   and reaches its highest anchored workspace (10 on the display that owns it).
9. A workspace holding only hidden windows (minimized, app-hidden, closed but
   the app still running) counts as empty and can be the destination. A
   workspace with a floating window does not, and neither does one already
   showing on a screen. With no empty workspace,
   expect error feedback and no move.
10. Excluded, system, modal, fixed-size, minimized, fullscreen and scratchpad
    windows refuse safely. None becomes native fullscreen or changes scratchpad
    membership.
11. Hold F, then press it again. Auto-repeat must not keep moving the window. A
    sole window on its workspace stays put.
12. Revoke Accessibility, or unplug, rearrange or disable a display during the
    action. There should be no false success, no rollback onto a stale
    coordinate, and the next reconcile should recover.

Overview and settings:

13. Close windows while their apps keep running. The overview should drop the
    closed entries and keep live and minimized ones.
14. On a small and a large display the overview shows ten cards in two rows of
    five, search works, heavy content scrolls, and key 0 selects workspace 10.
15. With an existing config, old default shortcuts migrate. Occupied F,
    Shift+T, 0 and Shift+0 chords keep their custom bindings.

A short real sleep can run long on the hub: `Thread.sleep(0.03)` measured about 210 ms there in November 2026, against 35 ms on the MacBook. A test that races a sleep against a wall-clock deadline fails on some runs. Give it a virtual clock through `FrameSizingIO`.
