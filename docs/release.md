# Release pipeline

`scripts/release.sh` is the single entry point for a HyprMac release. It tests,
builds, signs, notarizes, publishes, updates Sparkle, and updates Homebrew. The
script stops on the first failed command; it does not offer a bypass for a
failed test, signature, notarization, or Gatekeeper check.

Releases run on the Mac mini hub, the same machine as all other repository
work.

## Channels

HyprMac has two update channels in one feed, `docs/appcast.xml` on `main`:

- **Stable**, the default. Released from `main`. Its appcast items have no
  channel, and each one rolls out over about 3.5 days.
- **Beta**, opt-in through Settings → General → Updates → "Get beta updates".
  Released from `next` with `--beta`. Its items carry
  `<sparkle:channel>beta</sparkle:channel>`, and only an app whose
  `allowedChannels(for:)` returns `["beta"]` sees them. Its GitHub release is a
  prerelease, so `/releases/latest/download/HyprMac.dmg` always gives stable.

A beta version reads `0.30.0-beta.1` everywhere, the app included. Its final
is `0.30.0`. What's New shows once per base version, so all of 0.30.0's betas
and its final share one entry and one test name.

The build number (`CFBundleVersion`, what Sparkle compares) is worked out from
the version, never counted:

```
major·1,000,000 + minor·10,000 + patch·100 + stage
stage = the beta number (1–98), or 99 for a final
```

| Version | Build |
| --- | --- |
| 0.29.1 | 290199 |
| 0.30.0-beta.1 | 300001 |
| 0.30.0-beta.2 | 300002 |
| 0.30.0 | 300099 |
| 0.30.1 | 300199 |
| 0.31.0-beta.1 | 310001 |

So a final outranks all its betas, and a stable hotfix never outranks the
next beta. `UpdateChannel.buildNumber(for:)` in the app does the same sum.

Fixes for stable go on `main` as a patch release, then get merged into `next`
the same day. Version bumps for betas stay on `next`: the Nix check compares
`main`'s cask with `main`'s `project.yml`.

## Experimental switches

A change to existing behavior (focus, placement, tiling) ships behind a
switch in Settings → Advanced → Experimental. Add an `ExperimentalFeature` to
`ExperimentalFeature.all` in `HyprMac/App/ExperimentalFeature.swift` with an
id, title, one-sentence summary, icon and `introducedIn` (`"0.30"`), and gate
the change on `ExperimentalSettings.shared.isOn(_:)`. The card and its search
entries appear once the list has one. 0.31 has `tileDivider` and
`hyprRightDrag`. The beta switches of 0.30 (`floatFilePanels`,
`returnToLeftWindow`, `swapAcrossMonitors`) became always on.

The default follows the build: on in any beta, off in the first stable of
`introducedIn` (0.30.x), and on from the next minor version (0.31.0-beta.1
and 0.31.0). A switch is stored in UserDefaults
(`HyprMacExperimental.<id>`) only once the user flips it, and that choice
then beats the default. Never rename a shipped id. Keep two or three at a
time; once a switch has been on for everyone for a cycle, drop it and keep
the behavior. A dropped switch's stored key is left alone and never read;
there is no cleanup step. Don't reuse its id.

## Before you release: What's New

Update `WhatsNewFeatures.current` in `HyprMac/Welcome/WelcomeContent.swift`
from `git log v<previous>..HEAD --oneline`. List user-facing changes only.
Each entry needs an SF Symbol, a short title, a one-line description, and a
tint (`.cyan` by default, `.magenta` for floating or scratchpad). Add
`credit:` with the GitHub handle of an outside contributor. A new setting
that's off by default can get a button on its row with `action:` (a
`WhatsNewAction`: title, done title, `isDone`, `perform`, and an optional
detail under the row once it's done), since upgraders never see onboarding.
A button can also open Settings at a place with
`SettingsWindow.show(_:at:)` and a `SettingsAnchor`, like Set One Up.
Update
`WelcomeContentTests.testWhatsNewDescribesOnlyThe<version>Changes` to match,
with the dots removed from the base version (`0201` for 0.20.1, `0300` for
0.30.0-beta.2, since a test name can't hold a dash). The script refuses to
start if that test is missing, and the test gate fails if it does not match. Commit and push this before starting the
script, which refuses a dirty checkout.

## Usage

A stable release starts from a clean `main` checkout at exactly `origin/main`.
A beta starts from a clean `next` checkout at exactly `origin/next`. Either
way there must be no local or remote `v<version>` tag and no GitHub Release
for that version.

Before a beta builds or pushes anything, `beta_preflight` checks what its
last step needs. `origin/next` must exist and match the checkout. `origin/main`
must have `docs/appcast.xml`, a channel-aware `Casks/hyprmac.rb` (with
`conflicts_with cask: "hyprmac@beta"`) and the beta channel code. The tap must
clone and accept a dry-run push. It lists every gap and stops. So the stable
release with the beta switch has to be on `main` before the first beta.

```sh
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
export DEVELOPMENT_TEAM=WYY8494SWG
./scripts/release.sh <version> [release-notes-file]           # stable, from main
./scripts/release.sh --hotfix <version> [release-notes-file]  # stable, no phased rollout
./scripts/release.sh --beta <x.y.z-beta.N> [release-notes-file] # beta, from next
```

`--hotfix` skips the phased rollout, so every stable user is offered the fix
at their next daily check. Use it for a fix to real breakage in the stable
that just shipped. `--beta` refuses a version without `-beta.N`, and stable
refuses one with it.

If supplied, the release-notes file must exist and be nonempty. Set
`KEYCHAIN_PASSWORD` when the login keychain needs unlocking. Otherwise the
script requires the keychain to be unlocked already; it never prompts for a
secret. A locked keychain makes `codesign` fail with `errSecInternalComponent`.

The keychain password lives in 1Password, readable only with the app's
approval (Touch ID) on the machine you sit at. Start the release from there
with [yonder](https://github.com/zacharytgray/yonder). It reads the password
after one approval and hands it to the script's environment on the hub, never
its command line or log. `--detach` keeps the run going if your machine sleeps:

```sh
yonder run <hub> --detach --secret KEYCHAIN_PASSWORD -- \
  'cd ~/GitHub/HyprMac && export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH" DEVELOPMENT_TEAM=WYY8494SWG && ./scripts/release.sh <version>'
yonder jobs <hub> <id>    # the run's output so far
```
Pick a `<version>` above the current `MARKETING_VERSION` in `project.yml`.

## Prerequisites

- `xcodegen`, `xcodebuild`, `xcrun`, `hdiutil`, `codesign`, `spctl`, `lipo`,
  `gh`, and `git` on `PATH`.
- Apple team `WYY8494SWG` and the Developer ID Application identity in the
  login keychain.
- A `notarytool` keychain profile named `HyprMac`.
- `gh` authenticated for `zacharytgray/HyprMac`.
- Permission to push `main`, the final tag, and the Homebrew tap.

Commit all release content before starting. The pipeline intentionally refuses
a dirty checkout and verifies `origin/main` again immediately before it makes
the release commit.

## The eight steps

### 1. Bump the version

The script sets `MARKETING_VERSION` in `project.yml` and sets
`CURRENT_PROJECT_VERSION` to the build number worked out from the version
(see Channels). It stops if that number isn't above the current one.

### 2. Generate the project and resolve Sparkle

It regenerates the Xcode project, explicitly resolves packages into
`build/SourcePackages`, and requires both `Sparkle.xcframework` and
`generate_appcast`. Missing Sparkle artifacts are fatal.

### 3. Run isolated tests

The release gate calls `scripts/test-isolated.sh` with the resolved
`Sparkle.xcframework`. This builds a testable library instead of launching the
window-manager app host, and runs under an isolated home, cache, and temporary
directory. The script requires both a zero exit status and an XCTest summary
with zero failures.

### 4. Build, sign, package, and notarize

The Release build explicitly targets `arm64` and `x86_64`, uses the same
resolved package directory, and must report both architectures through `lipo`.
The pipeline re-signs Sparkle's nested code, signs the app last with the Release
entitlements, and verifies the signature. It then creates the DMG, submits it
to Apple, staples and validates the ticket, mounts the DMG read-only, and runs
both `codesign` and Gatekeeper verification against the packaged app. It then
copies the stapled `HyprMac-<version>.dmg` to
`build/appcast-staging/HyprMac.dmg` and validates that copy's ticket as well.
That copy is the only DMG the release uploads. The versioned file in `dist/` is
a local record only.

### 5. Generate and validate update metadata

Sparkle's `generate_appcast` runs on `build/appcast-staging/`, which holds only
`HyprMac.dmg` and a copy of `docs/appcast.xml` from `origin/main`, for both
channels. It adds a signed entry whose
download URL is `releases/download/v<version>/HyprMac.dmg`. It leaves older
entries alone because their archives are not in that folder. Do not point it at
`dist/`: with older DMGs beside the new one, it rewrites every old entry's URL
to the new tag, and those files do not exist there. It runs with
`--maximum-deltas 0` because the release uploads no delta files. A stable
release adds `--phased-rollout-interval 43200`: Sparkle splits users into seven
groups and offers the update to one more group every 12 hours. Only scheduled
checks wait; "Check for Updates" gets it at once. `--hotfix` leaves the
interval out. A beta adds `--channel beta` instead.

`generate_appcast` keeps three items per channel and drops older ones. The
pipeline verifies the short version, build number, stable download URL, and
EdDSA signature, and fails if the appcast lists any `.delta` file. It then
checks that the new item sits on the right channel with the right rollout, and
that every item of the other channel survived. One exception: a stable release
may drop beta builds below its own build number, except the newest beta. Beta
users see stable items too, so the new stable replaces them. The pipeline
prints the dropped builds. A stable release also updates
the in-repository Homebrew cask with the DMG SHA-256 and verifies the new
version, hash, and `v#{version}/HyprMac.dmg` URL.

### 6. Commit, push the branch, and publish the final tag

After fetching `origin` again and confirming it has not moved, the script
creates the `Released HyprMac v<version>` commit, pushes that exact commit to
`main` (stable) or `next` (beta), creates the annotated tag on that final
commit, and pushes the tag. A stable tag contains the final project version,
appcast, and cask metadata. A beta tag contains only the version: the feed
and the beta cask go to `main` in step 8.

### 7. Create the GitHub Release

The script creates the release from the already-pushed tag with `--verify-tag`
and uses either the supplied notes file or generated notes. A beta is created
with `--prerelease`, which keeps it out of GitHub's "latest". It uploads one
asset, `HyprMac.dmg`. The Sparkle appcast and the Homebrew cask point at it
under `releases/download/v<version>/`, and
`https://github.com/zacharytgray/HyprMac/releases/latest/download/HyprMac.dmg`
stays a permanent download link. Releases up to v0.23.0 also carry
`HyprMac-<version>.dmg`, the same bytes. Leave those assets alone; the
v0.23.0 appcast entry and older casks still point at them.

### 8. Update the feed on `main` and the Homebrew tap

A stable release clones `zacharytgray/homebrew-hyprmac` into a temporary
directory, copies the validated cask, commits `Updated HyprMac to v<version>`,
and pushes that commit to the tap's `main` branch.

A beta first checks out `origin/main` in a temporary worktree. It stops if
`main`'s appcast or casks changed since step 5. It copies the new appcast,
writes `Casks/hyprmac@beta.rb` from `main`'s `Casks/hyprmac.rb` (new name,
version and hash, `conflicts_with cask: "hyprmac"`), commits `Published HyprMac
v<version> to the beta channel`, and pushes it to `main`. This runs after the
GitHub release exists, so the feed never points at a missing DMG. It then
copies both casks to the tap, so `conflicts_with` holds both ways there, and
commits `Updated HyprMac Beta to v<version>`.

The official `Homebrew/homebrew-cask` `hyprmac` cask is bumped by Homebrew's
bot from the appcast. Its `livecheck` must skip items with a channel, or the
bot would ship a beta to every Homebrew user. That filter has to be merged
there before the first beta.

## Failure and recovery

Do not blindly rerun the script after a failure. It has no resume mode, and a
failure after step 1 leaves a deliberately dirty checkout. Inspect the exact
state first.

- **Before the step 6 push:** no public repository state has changed. Preserve
  useful logs or artifacts, then restore or replace the release checkout and
  restart from a clean `main` at `origin/main`.
- **After `main` was pushed but before the tag:** the release commit is public
  but untagged. Inspect `main` and finish the missing operation deliberately;
  do not rebuild different bytes under the same version.
- **After the tag was pushed but before the GitHub Release:** verify that the
  tag points to the release commit, then create the GitHub Release from that
  existing tag and upload `build/appcast-staging/HyprMac.dmg`, the stable copy of the exact
  notarized DMG. Do not upload the versioned file.
- **After the GitHub Release but before the tap push:** verify the published
  DMG hash, then update the tap with the already-validated cask.
- **A beta stopped in step 8 because `main`'s feed changed:** the beta is
  tagged and released but not in the feed. Merge the new item from
  `build/appcast-staging/appcast.xml` into `main`'s `docs/appcast.xml` by hand,
  write the beta cask, push, then update the tap.

Published tags and releases are immutable release history. Do not delete or
replace them to make a rerun pass. If published artifacts are wrong, fix the
cause and ship a new patch version.

Useful diagnostics include the tail printed from the test or build log and
`xcrun notarytool log <submission-id> --keychain-profile HyprMac` for a failed
notarization.

## Manual acceptance

As a separate acceptance gate before running this publishing script, install a
signed candidate built from the same commit on the target macOS version. Check
normal drag insertion, Hypr-held drag swapping,
directional focus and swap, workspace switching and moves, HYPR+T float
toggling, app quit/reopen, and the post-update What's New panel.
