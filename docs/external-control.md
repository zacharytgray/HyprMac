# Control from other apps

Other apps can run HyprMac actions by opening a `hyprmac://action/…` link.
Anything that can run a shell command works: BetterTouchTool, LeaderKey,
Raycast, Karabiner-Elements, skhd, a script.

```sh
open -g 'hyprmac://action/cycleWorkspace?delta=1'
```

`-g` keeps the calling app in front.

## Turning it on

Settings → Advanced → Other apps → "Allow other apps to control HyprMac". It is
off by default. While it is off, every action link is ignored.

The setting is per Mac. It is saved as `externalControlEnabled` in
`~/Library/Application Support/HyprMac/monitor-config.json`, which never
syncs over iCloud, so turning it on here does not turn it on for your other
Macs. Off writes no key.

## Links

A link runs exactly like the keybind for the same action. While tiling is
paused, only `toggleTiling`, `showKeybinds` and `showWorkspaceOverview` run.
While a display transition is pending, a workspace action, `restoreLayout` and
`retileAll` are dropped with a beep, as are `toggleMaximize` and `toggleWorkspaceFloating`. A workspace action closes the scratchpad first, and so does
`focusMonitor`. `moveToNextEmptyWorkspace` and `toggleMaximize` beep and do nothing while it is up, and
`toggleWorkspaceFloating` beeps and shakes.

| Link | Does |
|---|---|
| `focusDirection?dir=left` | focus the window to the left (`left`, `right`, `up`, `down`) |
| `swapDirection?dir=left` | swap with the window to the left |
| `resizeDirection?dir=left` | move the nearest split one step left |
| `moveWindowToMonitor?dir=left` | move the window to the monitor on the left |
| `focusMonitor?dir=left` | focus the monitor on the left, tiling on or off (`left`, `right`, `up`, `down`) |
| `switchWorkspace?n=3` | go to workspace 3 (1–10) |
| `moveToWorkspace?n=3` | send the window to workspace 3, and go there while Settings → Workspaces → Follow a window to its new workspace is on (the default) |
| `moveToWorkspaceAndFollow?n=3` | send the window to workspace 3 and go there, whatever that setting says |
| `cycleWorkspace?delta=1` | next occupied workspace on this monitor (`-1` for previous) |
| `cycleWindowFocus?delta=1` | focus the next tile clockwise on this workspace, wrapping (`-1` for counterclockwise) |
| `toggleFloating` | float or tile the focused window |
| `toggleSplit` | flip the split direction |
| `showKeybinds` | open the keybind list (Hypr+K) |
| `showWorkspaceOverview` | open the workspace overview |
| `focusMenuBar` | move the pointer to the menu bar |
| `focusFloating` | cycle focus through floating windows |
| `moveToNextEmptyWorkspace` | move the window to the next empty workspace |
| `toggleMaximize` | fill the display with the window, or put it back |
| `closeWindow` | close the focused window |
| `toggleScratchpad` | show or hide the scratchpad |
| `moveToScratchpad` | send the window to the scratchpad |
| `toggleTiling` | pause or resume tiling |
| `restoreLayout` | restore the saved layout |
| `retileAll` | retile every workspace |
| `toggleWorkspaceFloating` | float every window on the workspace under the pointer, or tile it again |

Each link starts with `hyprmac://action/`. Names and `dir` values ignore
case. Extra query keys are ignored, so a tool can tag its links. A wrong
name, a missing or repeated argument, or a value out of range does nothing
and logs `hyprmac:// link not understood: <link>` at `.notice`
(`docs/debugging.md` has the log commands).

The names are frozen once shipped, the same as the keybind JSON keys. They
are the action names, not the legacy JSON keys: use `switchWorkspace`, not
`switchDesktop`.

### Not available

`runCommand`, `launchApp`, `saveLayout`, `toggleCustomScratchpad` and
`toggleOverlaysInCaptures` have no link. A web page can open a `hyprmac://`
link once the browser asks you, so no link may run a program or overwrite
saved state. A custom scratchpad's key launches its apps when they are not
running. The overlays key changes what others see on a shared screen.

## Examples

**Trackpad swipes.** HyprMac has its own three-finger swipe, on by
default: Settings → Mouse → Swipe between workspaces. A quick flick
switches straight to the next or previous workspace on the focused
display, with no overview. A slower swipe, or one that stays down, opens
the workspace overview there: keep sliding to pick any of the ten, which
wrap, and lift to switch. Lifting on the current workspace, or Esc,
switches nothing. The direction is Inverted (the selection moves with your
fingers, the default) or Natural (the cards move with your fingers, so
left brings up the next workspace), set in the same row. It needs no
permission beyond Accessibility. It does nothing while macOS three-finger
drag is on. macOS's own three-finger swipe between full-screen apps, or
between pages, still fires with it. The Settings row shows either conflict
in red with a button to the right pane, and HyprMac shows a one-time
notice for each kind it finds. Move the macOS swipe to four fingers (or
two, for pages).

For a plain one-step cycle on another finger count or gesture, use a tool
such as BetterTouchTool with a "run terminal command" action on a swipe
left and right. A
BetterTouchTool three-finger swipe and the built-in one would both fire,
so use one or the other:

```sh
open -g 'hyprmac://action/cycleWorkspace?delta=1'    # swipe left
open -g 'hyprmac://action/cycleWorkspace?delta=-1'   # swipe right
```

These links step on the display under the cursor, as the Hypr keys do.

**Over Universal Control.** A swipe on the other Mac's trackpad does not
switch workspaces on this one, neither with the built-in swipe nor with a
swipe tool. Universal Control does not pass the other Mac's trackpad
touches, and it drops keystrokes that a tool there sends (tested with
BetterTouchTool, every send method). Only physical key presses arrive. To
switch from the other Mac's keyboard, bind `cycleWorkspace` with delta 1
and -1 to a chord without the Hypr key, such as Control+Option+Command+Right
and Left. For the Hypr key itself, see "Caps Lock over Universal Control"
in the README.

**A mouse wheel or side buttons.** Point a mouse tool's two actions at the
focus cycle. Scrolling up walks clockwise through the tiles and scrolling
down walks counterclockwise:

```sh
open -g 'hyprmac://action/cycleWindowFocus?delta=1'    # wheel up
open -g 'hyprmac://action/cycleWindowFocus?delta=-1'   # wheel down
```

A tool that sends keystrokes can send Hypr+] and Hypr+[ instead, the
default keys for Focus Next Window and Focus Previous Window.

**LeaderKey or Raycast.** Give a key sequence or a script command any line
from the table:

```sh
open -g 'hyprmac://action/switchWorkspace?n=4'
open -g 'hyprmac://action/toggleScratchpad'
```

## Status bar links

The two older links, `hyprmac://workspace?n=4` and
`hyprmac://focus?workspace=4`, run with either this setting or the status
bar export on. See `docs/status-bar.md`.
