#!/bin/bash
# full release pipeline: bump, test, sign, notarize, publish, appcast, and cask.
# a stable release runs from main. a --beta release runs from next, and its
# appcast item and beta cask still land on main, which the feed and nix read
set -Eeuo pipefail

# the build number comes from the version, so it sorts across both branches:
# major*1,000,000 + minor*10,000 + patch*100 + stage, where stage is the beta
# number (1-98) or 99 for a final. 0.29.1 is 290199, 0.30.0-beta.1 is 300001
build_number_for() {
    [[ "$1" =~ ^(0|[1-9][0-9]*)\.([0-9]|[1-9][0-9])\.([0-9]|[1-9][0-9])(-beta\.([1-9]|[1-8][0-9]|9[0-8]))?$ ]] || return 1
    echo $(( BASH_REMATCH[1] * 1000000 + BASH_REMATCH[2] * 10000 + BASH_REMATCH[3] * 100 + ${BASH_REMATCH[5]:-99} ))
}

# 0.30.0 for 0.30.0-beta.2. betas share their final's What's New
base_version_of() {
    echo "${1%%-beta.*}"
}

# a beta tags next, then writes its feed item and beta cask on main and
# pushes the tap. check all of that before anything is built or pushed:
# beta_preflight <main ref> <next ref> <head commit> <tap url>
beta_preflight() {
    local main_ref=$1 next_ref=$2 head=$3 tap_url=$4 cask tap problem
    local problems=()
    if ! git rev-parse -q --verify "$next_ref^{commit}" >/dev/null; then
        problems+=("$next_ref doesn't exist. Push next first.")
    elif [[ "$(git rev-parse "$next_ref^{commit}")" != "$head" ]]; then
        problems+=("this checkout is not at $next_ref. Push or pull next so they match.")
    fi
    if ! git rev-parse -q --verify "$main_ref^{commit}" >/dev/null; then
        problems+=("$main_ref doesn't exist.")
    else
        if ! git cat-file -e "$main_ref:docs/appcast.xml" 2>/dev/null; then
            problems+=("$main_ref has no docs/appcast.xml for the beta's feed item.")
        fi
        if ! cask=$(git show "$main_ref:Casks/hyprmac.rb" 2>/dev/null); then
            problems+=("$main_ref has no Casks/hyprmac.rb to make the beta cask from.")
        elif ! grep -q '^cask "hyprmac" do$' <<<"$cask" \
            || ! grep -qF 'conflicts_with cask: "hyprmac@beta"' <<<"$cask" \
            || ! grep -qF 'releases/download/v#{version}/HyprMac.dmg"' <<<"$cask"; then
            problems+=("$main_ref's Casks/hyprmac.rb isn't channel-aware (no conflicts_with cask: \"hyprmac@beta\"). Release the stable with the beta switch from main first.")
        fi
        if ! git show "$main_ref:HyprMac/App/UpdateState.swift" 2>/dev/null | grep -qF 'static let betaChannel = "beta"' \
            || ! git show "$main_ref:HyprMac/App/UpdateController.swift" 2>/dev/null | grep -qF 'func allowedChannels(for updater: SPUUpdater)'; then
            problems+=("$main_ref doesn't have the beta channel code. Release the stable with the beta switch from main first.")
        fi
    fi
    # a dry-run push asks the tap for push access without changing it
    tap=$(mktemp -d "${TMPDIR:-/tmp}/homebrew-hyprmac-check.XXXXXX")
    if ! git clone -q --depth 1 "$tap_url" "$tap/tap" >/dev/null 2>&1; then
        problems+=("the Homebrew tap $tap_url can't be cloned.")
    elif ! git -C "$tap/tap" push -q --dry-run origin HEAD:main >/dev/null 2>&1; then
        problems+=("the Homebrew tap $tap_url won't take a push from here.")
    fi
    rm -rf "$tap"
    if [[ ${#problems[@]} -gt 0 ]]; then
        echo "ERROR: this beta can't be released yet:" >&2
        for problem in "${problems[@]}"; do echo "  - $problem" >&2; done
        return 1
    fi
}

# test-release-pipeline.sh sources this file for the helpers above
[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"

USAGE="Usage: ./scripts/release.sh [--beta | --hotfix] <version> [release-notes-file]"
CHANNEL=stable
HOTFIX=0
POSITIONAL=()
for arg in "$@"; do
    case "$arg" in
        --beta) CHANNEL=beta ;;
        --hotfix) HOTFIX=1 ;;
        -*) echo "$USAGE" >&2; exit 2 ;;
        *) POSITIONAL+=("$arg") ;;
    esac
done
if [[ ${#POSITIONAL[@]} -lt 1 || ${#POSITIONAL[@]} -gt 2 ]]; then
    echo "$USAGE" >&2
    exit 2
fi

APP_NAME="HyprMac"
BUILD_DIR="$PROJECT_DIR/build"
DIST_DIR="$PROJECT_DIR/dist"
APP_PATH="$BUILD_DIR/Build/Products/Release/$APP_NAME.app"
REPO="zacharytgray/HyprMac"
TAP_URL="https://github.com/zacharytgray/homebrew-hyprmac.git"
SPARKLE_BIN="$BUILD_DIR/SourcePackages/artifacts/sparkle/Sparkle/bin"
SPARKLE_FRAMEWORK="$BUILD_DIR/SourcePackages/artifacts/sparkle/Sparkle/Sparkle.xcframework"
NEW_VERSION="${POSITIONAL[0]}"
RELEASE_NOTES_FILE="${POSITIONAL[1]:-}"
BASE_VERSION=$(base_version_of "$NEW_VERSION")
DMG_NAME="$APP_NAME-$NEW_VERSION.dmg"
DMG_PATH="$DIST_DIR/$DMG_NAME"
# the release uploads only this stable-named copy, so /releases/latest/download
# keeps working. generate_appcast runs on a folder holding just this file: with
# older archives beside it, it rewrites every old entry's url to the new tag.
APPCAST_DIR="$BUILD_DIR/appcast-staging"
STABLE_DMG_NAME="$APP_NAME.dmg"
STABLE_DMG_PATH="$APPCAST_DIR/$STABLE_DMG_NAME"
STABLE_DMG_URL="https://github.com/$REPO/releases/download/v$NEW_VERSION/$STABLE_DMG_NAME"
# a stable release reaches everyone over 3.5 days: sparkle's 7 groups, 12 h apart
PHASED_ROLLOUT_INTERVAL=43200
SOURCE_COMMIT="$(git rev-parse HEAD)"

if ! NEW_BUILD=$(build_number_for "$NEW_VERSION"); then
    echo "ERROR: version must look like 0.30.1, or 0.30.0-beta.1 with --beta (beta 1-98): $NEW_VERSION" >&2
    exit 1
fi
if [[ "$CHANNEL" == beta ]]; then
    BRANCH=next
    if [[ "$NEW_VERSION" != *-beta.* ]]; then
        echo "ERROR: a --beta release needs a beta version such as $NEW_VERSION-beta.1." >&2
        exit 1
    fi
    if [[ "$HOTFIX" == 1 ]]; then
        echo "ERROR: --hotfix is for stable releases; betas have no phased rollout." >&2
        exit 1
    fi
else
    BRANCH=main
    if [[ "$NEW_VERSION" == *-beta.* ]]; then
        echo "ERROR: $NEW_VERSION is a beta. Release it with --beta from next." >&2
        exit 1
    fi
fi
if [[ -z "${DEVELOPMENT_TEAM:-}" ]]; then
    echo "ERROR: DEVELOPMENT_TEAM not set." >&2
    exit 1
fi
if [[ -n "$RELEASE_NOTES_FILE" && ! -s "$RELEASE_NOTES_FILE" ]]; then
    echo "ERROR: release notes file is missing or empty: $RELEASE_NOTES_FILE" >&2
    exit 1
fi
if [[ -n "$(git status --porcelain)" || "$(git branch --show-current)" != "$BRANCH" ]]; then
    echo "ERROR: release must start from a clean $BRANCH checkout." >&2
    exit 1
fi
git fetch --prune origin
if [[ "$CHANNEL" == beta ]]; then
    beta_preflight origin/main origin/next "$SOURCE_COMMIT" "$TAP_URL" || exit 1
fi
if [[ "$SOURCE_COMMIT" != "$(git rev-parse "origin/$BRANCH")" ]]; then
    echo "ERROR: origin/$BRANCH moved or this checkout is not at origin/$BRANCH." >&2
    exit 1
fi
if git rev-parse -q --verify "refs/tags/v$NEW_VERSION" >/dev/null \
    || git ls-remote --exit-code --tags origin "refs/tags/v$NEW_VERSION" >/dev/null 2>&1; then
    echo "ERROR: tag v$NEW_VERSION already exists." >&2
    exit 1
fi
if gh release view "v$NEW_VERSION" --repo "$REPO" >/dev/null 2>&1; then
    echo "ERROR: GitHub release v$NEW_VERSION already exists." >&2
    exit 1
fi
# a test name can't hold a dash, and betas share their final's What's New
WHATS_NEW_TEST="testWhatsNewDescribesOnlyThe${BASE_VERSION//./}Changes"
if ! grep -q "func $WHATS_NEW_TEST" HyprMacTests/WelcomeContentTests.swift; then
    echo "ERROR: $WHATS_NEW_TEST not found. Update What's New for v$BASE_VERSION first." >&2
    exit 1
fi

echo "=== HyprMac Release v$NEW_VERSION ($CHANNEL, from $BRANCH) ==="

echo "[1/8] Bumping version to $NEW_VERSION, build $NEW_BUILD"
OLD_BUILD=$(grep 'CURRENT_PROJECT_VERSION' project.yml | head -1 | sed 's/.*"\(.*\)".*/\1/')
if [[ ! "$OLD_BUILD" =~ ^[0-9]+$ ]] || (( NEW_BUILD <= OLD_BUILD )); then
    echo "ERROR: build $NEW_BUILD for $NEW_VERSION is not above the current build $OLD_BUILD." >&2
    exit 1
fi
sed -i '' "s/MARKETING_VERSION: \".*\"/MARKETING_VERSION: \"$NEW_VERSION\"/" project.yml
sed -i '' "s/CURRENT_PROJECT_VERSION: \"$OLD_BUILD\"/CURRENT_PROJECT_VERSION: \"$NEW_BUILD\"/" project.yml

echo "[2/8] Regenerating Xcode project"
xcodegen generate
echo "       Resolving Sparkle for the isolated test and Release builds"
xcodebuild -resolvePackageDependencies \
    -project HyprMac.xcodeproj \
    -scheme HyprMac \
    -clonedSourcePackagesDirPath "$BUILD_DIR/SourcePackages"
if [[ ! -d "$SPARKLE_FRAMEWORK" || ! -x "$SPARKLE_BIN/generate_appcast" ]]; then
    echo "ERROR: resolved Sparkle artifacts are incomplete under $BUILD_DIR/SourcePackages." >&2
    exit 1
fi

echo "[3/8] Running tests"
TEST_OUT=$(mktemp)
trap 'rm -f "${TEST_OUT:-}" "${BUILD_OUT:-}"' EXIT
if ! scripts/test-isolated.sh "$SPARKLE_FRAMEWORK" >"$TEST_OUT" 2>&1; then
    tail -80 "$TEST_OUT" >&2
    echo "ERROR: test build or test execution failed." >&2
    exit 1
fi
SUMMARY=$(grep -E '^[[:space:]]*Executed [0-9]+ tests' "$TEST_OUT" | tail -1)
if [[ -z "$SUMMARY" || "$SUMMARY" != *"0 failures"* || "$SUMMARY" =~ Executed\ 0\ tests ]]; then
    tail -80 "$TEST_OUT" >&2
    echo "ERROR: passing test summary not found." >&2
    exit 1
fi
echo "       $SUMMARY"

echo "[4/8] Building, signing, packaging, and notarizing"
mkdir -p "$DIST_DIR"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
if [[ -n "${KEYCHAIN_PASSWORD:-}" ]]; then
    echo "       Unlocking keychain"
    KC_PASS="$KEYCHAIN_PASSWORD"
    security unlock-keychain -p "$KC_PASS" "$KEYCHAIN"
    security set-key-partition-list -S apple-tool:,apple:,codesign:,productbuild:,timestamp: \
        -s -k "$KC_PASS" "$KEYCHAIN" >/dev/null
    unset KC_PASS
else
    echo "       Using existing unlocked keychain authorization"
    security show-keychain-info "$KEYCHAIN" >/dev/null
fi

BUILD_OUT=$(mktemp)
if ! xcodebuild \
    -project HyprMac.xcodeproj \
    -scheme HyprMac \
    -configuration Release \
    -derivedDataPath "$BUILD_DIR" \
    -clonedSourcePackagesDirPath "$BUILD_DIR/SourcePackages" \
    DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
    CODE_SIGN_IDENTITY="Developer ID Application" \
    CODE_SIGN_STYLE=Manual \
    ARCHS="arm64 x86_64" \
    ONLY_ACTIVE_ARCH=NO \
    ENABLE_HARDENED_RUNTIME=YES \
    OTHER_CODE_SIGN_FLAGS="--timestamp --keychain $KEYCHAIN" \
    CODE_SIGN_ENTITLEMENTS="$PROJECT_DIR/HyprMac/HyprMac-Release.entitlements" \
    build >"$BUILD_OUT" 2>&1; then
    tail -100 "$BUILD_OUT" >&2
    echo "ERROR: release build failed." >&2
    exit 1
fi
test -d "$APP_PATH"
APP_ARCHS=$(lipo -archs "$APP_PATH/Contents/MacOS/$APP_NAME")
for required_arch in arm64 x86_64; do
    if [[ " $APP_ARCHS " != *" $required_arch "* ]]; then
        echo "ERROR: Release executable is missing $required_arch (found: $APP_ARCHS)." >&2
        exit 1
    fi
done

SIGN_ID="Developer ID Application: Zachary Gray (WYY8494SWG)"
echo "       Re-signing nested code"
while IFS= read -r -d '' bin; do
    codesign --force --sign "$SIGN_ID" --keychain "$KEYCHAIN" --timestamp --options runtime "$bin"
done < <(find "$APP_PATH/Contents/Frameworks" -type f \( -perm +111 -o -name '*.dylib' \) -print0)
while IFS= read -r -d '' bundle; do
    codesign --force --deep --sign "$SIGN_ID" --keychain "$KEYCHAIN" --timestamp --options runtime "$bundle"
done < <(find "$APP_PATH/Contents/Frameworks" \( -name '*.xpc' -o -name '*.app' \) -print0)
while IFS= read -r -d '' framework; do
    codesign --force --sign "$SIGN_ID" --keychain "$KEYCHAIN" --timestamp --options runtime "$framework"
done < <(find "$APP_PATH/Contents/Frameworks" -name '*.framework' -print0)
# the tutorial's practice windows app
while IFS= read -r -d '' helper; do
    codesign --force --sign "$SIGN_ID" --keychain "$KEYCHAIN" --timestamp --options runtime "$helper"
done < <(find "$APP_PATH/Contents/Helpers" -maxdepth 1 -name '*.app' -print0)
codesign --force --sign "$SIGN_ID" --keychain "$KEYCHAIN" --timestamp --options runtime \
    --entitlements "$PROJECT_DIR/HyprMac/HyprMac-Release.entitlements" "$APP_PATH"
codesign --verify --deep --strict --verbose=2 "$APP_PATH"

rm -f "$DMG_PATH"
STAGING="$BUILD_DIR/dmg-staging"
rm -rf "$STAGING"
mkdir -p "$STAGING"
cp -R "$APP_PATH" "$STAGING/"
ln -s /Applications "$STAGING/Applications"
hdiutil create -volname "$APP_NAME" -srcfolder "$STAGING" -ov -format UDZO "$DMG_PATH"
rm -rf "$STAGING"

xcrun notarytool submit "$DMG_PATH" --keychain-profile HyprMac --wait
xcrun stapler staple "$DMG_PATH"
xcrun stapler validate "$DMG_PATH"
VERIFY_MOUNT=$(mktemp -d "${TMPDIR:-/tmp}/hyprmac-release-verify.XXXXXX")
hdiutil attach -readonly -nobrowse -mountpoint "$VERIFY_MOUNT" "$DMG_PATH"
codesign --verify --deep --strict --verbose=2 "$VERIFY_MOUNT/$APP_NAME.app"
spctl -a -vv -t exec "$VERIFY_MOUNT/$APP_NAME.app"
hdiutil detach "$VERIFY_MOUNT"
rm -rf "$APPCAST_DIR"
mkdir -p "$APPCAST_DIR"
cp "$DMG_PATH" "$STABLE_DMG_PATH"
xcrun stapler validate "$STABLE_DMG_PATH"
echo "       Signed, notarized, and stapled"

echo "[5/8] Generating and validating Sparkle appcast and cask"
if [[ ! -x "$SPARKLE_BIN/generate_appcast" ]]; then
    echo "ERROR: Sparkle generate_appcast missing at $SPARKLE_BIN" >&2
    exit 1
fi
# the feed lives on main for both channels. a beta adds its item to main's copy
git fetch --prune origin
APPCAST_BASE=$(git rev-parse origin/main)
git show "$APPCAST_BASE:docs/appcast.xml" >"$APPCAST_DIR/appcast.xml"
cp "$APPCAST_DIR/appcast.xml" "$BUILD_DIR/appcast-before.xml"
APPCAST_FLAGS=(--maximum-deltas 0)
if [[ "$CHANNEL" == beta ]]; then
    APPCAST_FLAGS+=(--channel beta)
elif [[ "$HOTFIX" == 0 ]]; then
    APPCAST_FLAGS+=(--phased-rollout-interval "$PHASED_ROLLOUT_INTERVAL")
fi
# no deltas: the release uploads only the dmg
"$SPARKLE_BIN/generate_appcast" "$APPCAST_DIR" "${APPCAST_FLAGS[@]}" \
    --download-url-prefix "https://github.com/$REPO/releases/download/v$NEW_VERSION/"
test -s "$APPCAST_DIR/appcast.xml"
APPCAST="$APPCAST_DIR/appcast.xml"
grep -q "<sparkle:shortVersionString>$NEW_VERSION</sparkle:shortVersionString>" "$APPCAST"
grep -q "<sparkle:version>$NEW_BUILD</sparkle:version>" "$APPCAST"
grep -qF "enclosure url=\"$STABLE_DMG_URL\"" "$APPCAST"
if grep -q '\.delta"' "$APPCAST"; then
    echo "ERROR: appcast lists delta updates, which are not uploaded." >&2
    exit 1
fi
grep -q 'sparkle:edSignature="[^"]\+"' "$APPCAST"
# the new item sits on the right channel, and the other channel's items survive
python3 -I - "$BUILD_DIR/appcast-before.xml" "$APPCAST" "$NEW_BUILD" "$CHANNEL" "$HOTFIX" "$PHASED_ROLLOUT_INTERVAL" <<'PY'
import sys
import xml.etree.ElementTree as ET
before, after, build, channel, hotfix, interval = sys.argv[1:]
S = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
def items(path):
    found = {}
    for item in ET.parse(path).getroot().iter("item"):
        found[item.findtext(S + "version")] = (item.findtext(S + "channel") or "stable", item.findtext(S + "phasedRolloutInterval"))
    return found
old, new = items(before), items(after)
if build not in new:
    sys.exit(f"ERROR: appcast has no item for build {build}")
got_channel, got_interval = new[build]
want_interval = None if channel == "beta" or hotfix == "1" else interval
if got_channel != channel or got_interval != want_interval:
    sys.exit(f"ERROR: build {build} is on {got_channel} with rollout {got_interval}; wanted {channel} with {want_interval}")
other = "stable" if channel == "beta" else "beta"
lost = sorted(b for b, (c, _) in old.items() if c == other and b not in new)
# a stable may drop betas older than itself, but never the newest beta
if channel == "stable" and lost:
    newest_beta = max((b for b, (c, _) in old.items() if c == "beta"), key=int)
    superseded = [b for b in lost if int(b) < int(build) and b != newest_beta]
    lost = [b for b in lost if b not in superseded]
    if superseded:
        print(f"       dropped superseded beta builds {', '.join(superseded)}")
if lost:
    sys.exit(f"ERROR: the new appcast dropped {other} builds {', '.join(lost)}")
print(f"       appcast: {sum(c == 'stable' for c, _ in new.values())} stable and {sum(c == 'beta' for c, _ in new.values())} beta items")
PY

DMG_SHA=$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')
if [[ "$CHANNEL" == stable ]]; then
    cp "$APPCAST" "$PROJECT_DIR/docs/appcast.xml"
    sed -i '' "s/version \".*\"/version \"$NEW_VERSION\"/" Casks/hyprmac.rb
    sed -i '' "s/sha256 \".*\"/sha256 \"$DMG_SHA\"/" Casks/hyprmac.rb
    grep -q "version \"$NEW_VERSION\"" Casks/hyprmac.rb
    grep -q "sha256 \"$DMG_SHA\"" Casks/hyprmac.rb
    grep -qF 'releases/download/v#{version}/HyprMac.dmg"' Casks/hyprmac.rb
fi

echo "[6/8] Committing, pushing $BRANCH, and publishing final tag"
git fetch --prune origin
if [[ "$SOURCE_COMMIT" != "$(git rev-parse "origin/$BRANCH")" ]]; then
    echo "ERROR: origin/$BRANCH moved during the release; refusing to publish." >&2
    exit 1
fi
if [[ "$CHANNEL" == stable ]]; then
    git add project.yml HyprMac.xcodeproj/project.pbxproj Casks/hyprmac.rb docs/appcast.xml \
        scripts/release.sh scripts/test-release-pipeline.sh docs/release.md
else
    # next carries only the version. the feed and the beta cask go to main in step 8
    git add project.yml HyprMac.xcodeproj/project.pbxproj
fi
git commit -m "Released HyprMac v$NEW_VERSION"
RELEASE_COMMIT=$(git rev-parse HEAD)
git push origin "$RELEASE_COMMIT:refs/heads/$BRANCH"
git tag -a "v$NEW_VERSION" -m "HyprMac v$NEW_VERSION" "$RELEASE_COMMIT"
git push origin "refs/tags/v$NEW_VERSION"
test "$(git rev-list -n 1 "v$NEW_VERSION")" = "$RELEASE_COMMIT"

echo "[7/8] Creating GitHub Release v$NEW_VERSION"
# a prerelease is never GitHub's latest, so /releases/latest/download stays stable
RELEASE_FLAGS=(--title "HyprMac v$NEW_VERSION" --verify-tag)
if [[ "$CHANNEL" == beta ]]; then
    RELEASE_FLAGS+=(--prerelease)
fi
if [[ -n "$RELEASE_NOTES_FILE" ]]; then
    RELEASE_FLAGS+=(--notes-file "$RELEASE_NOTES_FILE")
else
    RELEASE_FLAGS+=(--generate-notes)
fi
gh release create "v$NEW_VERSION" "$STABLE_DMG_PATH" --repo "$REPO" "${RELEASE_FLAGS[@]}"

echo "[8/8] Updating the feed on main and the Homebrew tap"
TEMP_TAP=$(mktemp -d "${TMPDIR:-/tmp}/homebrew-hyprmac.XXXXXX")
git clone --depth 1 "$TAP_URL" "$TEMP_TAP"
if [[ "$CHANNEL" == stable ]]; then
    cp Casks/hyprmac.rb "$TEMP_TAP/Casks/hyprmac.rb"
    git -C "$TEMP_TAP" add Casks/hyprmac.rb
    git -C "$TEMP_TAP" commit -m "Updated HyprMac to v$NEW_VERSION"
else
    # the appcast item and the beta cask go to main through a temporary
    # worktree, after the release exists, so the feed never points at a
    # missing dmg
    MAIN_WORKTREE=$(mktemp -d "${TMPDIR:-/tmp}/hyprmac-main.XXXXXX")
    git fetch --prune origin
    if ! git diff --quiet "$APPCAST_BASE" origin/main -- docs/appcast.xml Casks; then
        echo "ERROR: main's appcast or casks changed during the release. The beta is tagged and" >&2
        echo "       published; merge $APPCAST into main's docs/appcast.xml by hand." >&2
        exit 1
    fi
    git worktree add --detach "$MAIN_WORKTREE" origin/main
    cp "$APPCAST" "$MAIN_WORKTREE/docs/appcast.xml"
    BETA_CASK="$MAIN_WORKTREE/Casks/hyprmac@beta.rb"
    grep -q 'conflicts_with cask: "hyprmac@beta"' "$MAIN_WORKTREE/Casks/hyprmac.rb"
    sed -e 's/^cask "hyprmac" do$/cask "hyprmac@beta" do/' \
        -e "s/version \".*\"/version \"$NEW_VERSION\"/" \
        -e "s/sha256 \".*\"/sha256 \"$DMG_SHA\"/" \
        -e 's/conflicts_with cask: "hyprmac@beta"/conflicts_with cask: "hyprmac"/' \
        "$MAIN_WORKTREE/Casks/hyprmac.rb" >"$BETA_CASK"
    grep -q '^cask "hyprmac@beta" do$' "$BETA_CASK"
    grep -q "version \"$NEW_VERSION\"" "$BETA_CASK"
    grep -q "sha256 \"$DMG_SHA\"" "$BETA_CASK"
    grep -q 'conflicts_with cask: "hyprmac"$' "$BETA_CASK"
    grep -qF 'releases/download/v#{version}/HyprMac.dmg"' "$BETA_CASK"
    git -C "$MAIN_WORKTREE" add docs/appcast.xml Casks/hyprmac@beta.rb
    git -C "$MAIN_WORKTREE" commit -m "Published HyprMac v$NEW_VERSION to the beta channel"
    git -C "$MAIN_WORKTREE" push origin HEAD:refs/heads/main
    # the stable cask goes too, so the tap has conflicts_with both ways
    cp "$MAIN_WORKTREE/Casks/hyprmac.rb" "$BETA_CASK" "$TEMP_TAP/Casks/"
    git worktree remove "$MAIN_WORKTREE"
    git -C "$TEMP_TAP" add Casks/hyprmac.rb Casks/hyprmac@beta.rb
    git -C "$TEMP_TAP" commit -m "Updated HyprMac Beta to v$NEW_VERSION"
fi
git -C "$TEMP_TAP" push origin HEAD:main
rm -rf "$TEMP_TAP"

echo "=== Release v$NEW_VERSION ($CHANNEL) complete ==="
echo "DMG SHA-256: $DMG_SHA"
echo "Release: https://github.com/$REPO/releases/tag/v$NEW_VERSION"
