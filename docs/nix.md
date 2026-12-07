# Nix and Home Manager

The flake and Home Manager module are community-maintained. They package the
signed, notarized release DMG, so Accessibility trust survives updates. Version
and SHA-256 come from `Casks/hyprmac.rb`. Managed config files need HyprMac
0.25.0 or later; older builds don't reload a re-pointed link. This flake lands
only after a release that includes that support, so the cask pins 0.25.0 or
later from the start.

## Install

Add `github:zacharytgray/HyprMac` as a flake input. Then either add
`inputs.hyprmac.packages.${pkgs.stdenv.hostPlatform.system}.hyprmac` to
nix-darwin's `environment.systemPackages` (or use `overlays.default` and
`pkgs.hyprmac`), or import `inputs.hyprmac.homeManagerModules.default`:

```nix
programs.hyprmac = {
  enable = true;
  launchd.enable = true;               # start at login; off by default
  extraPackages = [ pkgs.sketchybar ]; # PATH for runCommand and the status hook
  showDockIcon = false;                # null leaves these preferences alone
  menuBarStyle = "compact";            # "full", "compact" or "hidden"
  # updatesManagedExternally = true;   # only for a copy Nix didn't install

  # becomes ~/Library/Application Support/HyprMac/config.json
  settings = {
    gapSize = 10;
    focusFollowsMouse = true;
    keybinds = [
      { keyCode = 36; modifiers = 1; action.launchApp.bundleID = "com.mitchellh.ghostty"; }
    ];
  };

  # becomes monitor-config.json
  monitorSettings.workspaceMonitors."DELL U3225QE" = [ 1 2 3 4 5 ];
  # one mapping per set of connected displays; other sets use workspaceMonitors
  monitorSettings.workspaceMonitorsPerDisplaySet = [
    {
      displays = [ "DELL U3225QE" "LG HDR 4K" ];
      workspaceMonitors = { "DELL U3225QE" = [ 1 2 3 4 5 6 ]; "LG HDR 4K" = [ 7 8 9 10 ]; };
    }
  ];
};
```

Never tile is `settings.excludedBundleIDs`, as before. App tile rules and rules
for one kind of window go in `settings.floatingRules`:

```nix
settings.floatingRules = [
  { bundleID = "us.zoom.xos"; action = "float"; match.titleIs = "Zoom Meeting"; }
  { bundleID = "com.microsoft.teams2"; action = "float"; match.titleContains = "Meeting"; }
];
```

Leave `match` out for a rule that covers the whole app. `match = null` stops
the switch with an error: the module strips nulls before it writes JSON, so the
rule would otherwise cover the whole app.

A rule added from the menu bar or the Hypr+I overlay on a read-only config
applies until the next reload, like any Settings change. Copy it into
`settings` to keep it. A switch that changes the rules reaches new windows,
Hypr+T and Retile All; it doesn't move windows already open. The Hypr+I bind
is added at load when your `keybinds` leave that chord free.

`settings` and `monitorSettings` are attribute sets written as JSON. See
[Config key reference](keybinds-and-actions.md#config-key-reference) for every key. The module adds
`version = 2`, `keybinds = [ ]`, `gapSize = 8`, `outerPadding = 8` and
`enabled = true` for any you leave out. Set `settings.version` to override the
schema version. Missing built-in keybinds are added at load on free chords.
A config HyprMac can save remembers which defaults it offered, so one you
delete stays deleted. A read-only Nix config is never saved, so every load
adds any default missing from `keybinds`. To drop one, bind its chord to
something else.

`showDockIcon`, `menuBarStyle` and `updatesManagedExternally` are per-Mac
preferences, not config keys. Nix sets them on every switch, so a change in
Settings lasts until the next one. `showMenuBarIcon` is deprecated: HyprMac reads it only once, on its first
launch. The module now writes it as `menuBarStyle`, `true` as `"full"` and
`false` as `"hidden"`, and warns. Use `menuBarStyle` instead.

In `workspaceMonitorsPerDisplaySet`, `displays` lists every connected display
by the name Settings shows, disabled ones too. That entry applies only when
exactly those displays are connected; any other set uses `workspaceMonitors`.

Turn on `targets.darwin.copyApps`. It keeps a real copy in
`~/Applications/Home Manager Apps`, which is what macOS grants Accessibility
to. Running straight from the store path can hit the macOS 26.3 code signature
problem Home Manager
[worked around](https://github.com/nix-community/home-manager/commit/e82d4a4ecd18363aa2054cbaa3e32e4134c3dbf4).

The launchd agent restarts HyprMac after a crash, but not after you quit it. It
runs the copied app when `copyApps` is on, and the store path otherwise. The
agent hasn't been tested by the HyprMac maintainers.

Only one copy of HyprMac runs at a time: a second copy quits as it starts. So
you can turn on `launchd.enable` while HyprMac is open, and the agent can't
double up with the in-app "Launch at login". One of the two is enough. With
both on, the Settings window may open at login, because the login item's launch
reaches the copy the agent already started; this hasn't been checked on a real
login. A Debug build you made yourself counts as a copy too, so quit the Nix
one before you run it. The single copy needs a HyprMac version after 0.25.1. On 0.25.1 and
earlier, keep "Launch at login" off, and quit HyprMac before the switch that
first turns on `launchd.enable`.

After a switch that updates HyprMac, quit it and open it again. With `copyApps`
the agent isn't restarted, so the old version keeps running.

## Beta

`packages.<system>.hyprmac-beta` installs the latest beta. It reads its version and SHA-256 from
`Casks/hyprmac@beta.rb` on `main`, which the release script writes with each beta. Until the
first beta ships, that file doesn't exist and the flake has no `hyprmac-beta`. Use it as the
Home Manager module's `package`:

```nix
programs.hyprmac.package = inputs.hyprmac.packages.${pkgs.stdenv.hostPlatform.system}.hyprmac-beta;
```

A Nix install never shows the in-app "Get beta updates" switch; picking the package is the
switch. `hyprmac-beta` stays on the last beta until the next one ships, even after a newer
stable. Switch back to `hyprmac` when you want stable again.

## Read-only behavior

An empty `settings` or `monitorSettings` leaves that file alone, so Settings
can still save it. A non-empty one becomes a read-only link into `/nix/store`:

- Settings shows a read-only notice. Changes made there apply until the next
  reload, and aren't saved.
- HyprMac reloads both files within about two seconds of a switch. No restart.
- The iCloud sync switch stays off.
- In-app updates are off when HyprMac runs from the store, "Nix Apps" or
  "Home Manager Apps". Update through Nix. A copy elsewhere, for example one
  from Homebrew with `package = null`, can turn them off with
  `updatesManagedExternally = true` (the `HyprMacUpdatesManagedExternally`
  preference). Quit and reopen HyprMac after the switch.

## An existing config file

If `config.json` or `monitor-config.json` already exists as a regular file,
Home Manager stops the switch rather than replace it. Move the file aside, or
run `home-manager switch -b backup`. To carry your current settings over, copy
values from the old file into `settings`.

An iCloud sync link at `config.json` blocks the switch the same way. Turn off
Settings → Advanced → "Sync settings via iCloud" first. That puts a regular file
back at the path, which you can then move aside as above.

## Caps Lock

HyprMac remaps Caps Lock to F18 itself through `hidutil`, and takes the
mapping out again while tiling is paused. With nix-darwin's
`system.keyboard.enableKeyMapping`, don't turn on `remapCapsLockToControl`,
`remapCapsLockToEscape` or `swapCapsLockAndEscape` while `hyprKey` is
`"capsLock"`. Each `darwin-rebuild switch` overwrites that mapping. In System
Settings → Keyboard → Keyboard Shortcuts → Modifier Keys, Caps Lock must stay
"⇪ Caps Lock".
