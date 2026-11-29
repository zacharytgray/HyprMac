#!/bin/bash
set -euo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/release.sh"

grep -q '^set -Eeuo pipefail$' "$SCRIPT"
grep -q 'ERROR: Sparkle generate_appcast missing' "$SCRIPT"
# both channels add to main's feed
grep -q 'git show "$APPCAST_BASE:docs/appcast.xml" >"$APPCAST_DIR/appcast.xml"' "$SCRIPT"
grep -q 'git -C "$TEMP_TAP" push origin HEAD:main' "$SCRIPT"
grep -q 'spctl -a -vv -t exec' "$SCRIPT"
grep -q -- '-resolvePackageDependencies' "$SCRIPT"
grep -q -- '-clonedSourcePackagesDirPath "$BUILD_DIR/SourcePackages"' "$SCRIPT"
grep -q 'scripts/test-isolated.sh "$SPARKLE_FRAMEWORK"' "$SCRIPT"
grep -q 'resolved Sparkle artifacts are incomplete' "$SCRIPT"
grep -q 'Executed\\ 0\\ tests' "$SCRIPT"
grep -q 'testWhatsNewDescribesOnlyThe${BASE_VERSION//./}Changes' "$SCRIPT"
grep -q 'ARCHS="arm64 x86_64"' "$SCRIPT"
grep -q 'ONLY_ACTIVE_ARCH=NO' "$SCRIPT"
grep -q 'lipo -archs' "$SCRIPT"
grep -q 'find "$APP_PATH/Contents/Helpers" -maxdepth 1 -name' "$SCRIPT"
grep -q 'git commit -m "Released HyprMac v\$NEW_VERSION"' "$SCRIPT"
grep -q 'git -C "$TEMP_TAP" commit -m "Updated HyprMac to v\$NEW_VERSION"' "$SCRIPT"
if grep -Eq 'read .*Keychain password' "$SCRIPT"; then
    echo "release pipeline still requires an interactive secret prompt" >&2
    exit 1
fi
if grep -Eq 'git .*push.*\|\| true|xcodebuild .*\|.*\|\| true' "$SCRIPT"; then
    echo "release failures can still be swallowed" >&2
    exit 1
fi

clean_line=$(grep -n 'release must start from a clean $BRANCH checkout' "$SCRIPT" | cut -d: -f1)
bump_line=$(grep -n 'sed -i.*MARKETING_VERSION' "$SCRIPT" | cut -d: -f1)
commit_line=$(grep -n 'git commit -m "Released HyprMac v\$NEW_VERSION"' "$SCRIPT" | cut -d: -f1)
push_line=$(grep -n 'git push origin "\$RELEASE_COMMIT:refs/heads/\$BRANCH"' "$SCRIPT" | cut -d: -f1)
tag_line=$(grep -n 'git tag -a "v\$NEW_VERSION"' "$SCRIPT" | cut -d: -f1)
tag_push_line=$(grep -n 'git push origin "refs/tags/v\$NEW_VERSION"' "$SCRIPT" | cut -d: -f1)
release_line=$(grep -n 'gh release create "v\$NEW_VERSION"' "$SCRIPT" | head -1 | cut -d: -f1)
[[ "$clean_line" -lt "$bump_line" ]]
[[ "$commit_line" -lt "$push_line" && "$push_line" -lt "$tag_line" ]]
[[ "$tag_line" -lt "$tag_push_line" && "$tag_push_line" -lt "$release_line" ]]
grep -q -- '--verify-tag' "$SCRIPT"
# one dmg per release: only the stable name is uploaded, and the appcast and cask point at it
if grep 'gh release create' "$SCRIPT" | grep -q '"$DMG_PATH"'; then
    echo "release still uploads the versioned dmg" >&2
    exit 1
fi
[[ "$(grep -c 'gh release create "v\$NEW_VERSION" "\$STABLE_DMG_PATH" --repo' "$SCRIPT")" -eq 1 ]]
grep -q 'enclosure url=\\"$STABLE_DMG_URL\\"' "$SCRIPT"
grep -q 'generate_appcast" "$APPCAST_DIR" "${APPCAST_FLAGS\[@\]}"' "$SCRIPT"
grep -q '^APPCAST_FLAGS=(--maximum-deltas 0)$' "$SCRIPT"
grep -q 'STABLE_DMG_PATH="$APPCAST_DIR/$STABLE_DMG_NAME"' "$SCRIPT"
if grep -q 'generate_appcast" "$DIST_DIR"' "$SCRIPT"; then
    echo "generate_appcast still runs over dist, which rewrites old entry urls" >&2
    exit 1
fi
APPCAST="$(dirname "$SCRIPT")/../docs/appcast.xml"
if grep -q '\.delta"' "$APPCAST"; then
    echo "appcast lists delta updates that are never uploaded" >&2
    exit 1
fi
CASK="$(dirname "$SCRIPT")/../Casks/hyprmac.rb"
grep -qF 'url "https://github.com/zacharytgray/HyprMac/releases/download/v#{version}/HyprMac.dmg"' "$CASK"
if grep -Eq 'notarytool .*\|\| true|stapler .*\|\| true|codesign .*\|\| true|spctl .*\|\| true' "$SCRIPT"; then
    echo "release verification failures can still be swallowed" >&2
    exit 1
fi

# the build number comes from the version, so betas and finals sort right
# across main and next
# shellcheck source=release.sh
source "$SCRIPT"
check_build() {
    local got
    got=$(build_number_for "$1") || got=reject
    if [[ "$got" != "$2" ]]; then
        echo "build number for '$1' is $got, expected $2" >&2
        exit 1
    fi
}
check_build 0.29.1 290199
check_build 0.30.0-beta.1 300001
check_build 0.30.0-beta.2 300002
check_build 0.30.0-beta.98 300098
check_build 0.30.0 300099
check_build 0.30.1 300199
check_build 0.31.0-beta.1 310001
check_build 1.2.3 1020399
for bad in 0.30 0.30.0-beta.0 0.30.0-beta.99 0.30.0-beta.01 0.30.0-rc.1 0.100.0 01.2.3 0.08.0 v0.30.0 ""; do
    check_build "$bad" reject
done
[[ "$(base_version_of 0.30.0-beta.12)" == 0.30.0 && "$(base_version_of 0.30.1)" == 0.30.1 ]]
if grep -q 'NEW_BUILD=$((OLD_BUILD' "$SCRIPT"; then
    echo "the build number is still a counter" >&2
    exit 1
fi
grep -q 'is not above the current build' "$SCRIPT"

# a beta runs from next, lands on the beta channel as a prerelease, and its
# feed item and cask reach main only after the release exists
grep -q 'BRANCH=next' "$SCRIPT"
grep -q 'APPCAST_FLAGS+=(--channel beta)' "$SCRIPT"
grep -q 'RELEASE_FLAGS+=(--prerelease)' "$SCRIPT"
[[ "$(grep -c -- '--prerelease' "$SCRIPT")" -eq 1 ]]
grep -q 'git worktree add --detach "$MAIN_WORKTREE" origin/main' "$SCRIPT"
grep -q 'git -C "$TEMP_TAP" commit -m "Updated HyprMac Beta to v\$NEW_VERSION"' "$SCRIPT"
grep -q 's/conflicts_with cask: "hyprmac@beta"/conflicts_with cask: "hyprmac"/' "$SCRIPT"
main_push_line=$(grep -n 'git -C "$MAIN_WORKTREE" push origin' "$SCRIPT" | cut -d: -f1)
tap_push_line=$(grep -n 'git -C "$TEMP_TAP" push origin' "$SCRIPT" | cut -d: -f1)
[[ "$release_line" -lt "$main_push_line" && "$main_push_line" -lt "$tap_push_line" ]]
# a stable rolls out over 3.5 days unless it is a hotfix
grep -q '^PHASED_ROLLOUT_INTERVAL=43200$' "$SCRIPT"
grep -q 'elif \[\[ "$HOTFIX" == 0 \]\]; then' "$SCRIPT"
grep -q 'APPCAST_FLAGS+=(--phased-rollout-interval "$PHASED_ROLLOUT_INTERVAL")' "$SCRIPT"

# the stable and beta casks refuse to install over each other
grep -qF 'conflicts_with cask: "hyprmac@beta"' "$CASK"
BETA_CASK="$(dirname "$SCRIPT")/../Casks/hyprmac@beta.rb"
if [[ -f "$BETA_CASK" ]]; then
    grep -q '^cask "hyprmac@beta" do$' "$BETA_CASK"
    grep -qF 'conflicts_with cask: "hyprmac"' "$BETA_CASK"
    grep -q 'version "[0-9.]*-beta\.[0-9]*"' "$BETA_CASK"
fi
# the feed holds only stable items and beta items
if grep '<sparkle:channel>' "$APPCAST" | grep -qv '<sparkle:channel>beta</sparkle:channel>'; then
    echo "appcast has an item on a channel other than beta" >&2
    exit 1
fi

# run release.sh's appcast check on small feeds
CHECK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/hyprmac-appcast-check.XXXXXX")
trap 'rm -rf "$CHECK_DIR"' EXIT
sed -n "/^python3 -I - .*<<'PY'\$/,/^PY\$/p" "$SCRIPT" | sed '1d;$d' >"$CHECK_DIR/check.py"
grep -q 'dropped' "$CHECK_DIR/check.py"
# feed <file> <build>:<channel>:<rollout interval> ...
feed() {
    local out=$1 item build channel interval
    shift
    {
        echo '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0"><channel>'
        for item in "$@"; do
            IFS=: read -r build channel interval <<<"$item"
            echo "<item><sparkle:version>$build</sparkle:version>"
            if [[ -n "$channel" ]]; then echo "<sparkle:channel>$channel</sparkle:channel>"; fi
            if [[ -n "$interval" ]]; then echo "<sparkle:phasedRolloutInterval>$interval</sparkle:phasedRolloutInterval>"; fi
            echo "</item>"
        done
        echo '</channel></rss>'
    } >"$CHECK_DIR/$out"
}
# check_feed pass|fail <build> <channel> <hotfix>
check_feed() {
    local expect=$1 got=fail
    shift
    if python3 -I "$CHECK_DIR/check.py" "$CHECK_DIR/before.xml" "$CHECK_DIR/after.xml" "$@" 43200 >/dev/null 2>&1; then
        got=pass
    fi
    if [[ "$got" != "$expect" ]]; then
        echo "appcast check: expected $expect for $*" >&2
        exit 1
    fi
}
feed before.xml 290199::43200 117::
feed after.xml 300001:beta: 290199::43200 117::
check_feed pass 300001 beta 0
feed after.xml 300001:beta: 290199::43200
check_feed fail 300001 beta 0   # a beta dropped a stable item
feed after.xml 300001:: 290199::43200 117::
check_feed fail 300001 beta 0   # a beta landed on stable
feed before.xml 300001:beta: 290199::43200
feed after.xml 290299::43200 300001:beta: 290199::43200
check_feed pass 290299 stable 0
feed after.xml 290299:: 300001:beta: 290199::43200
check_feed fail 290299 stable 0 # a stable lost its rollout
check_feed pass 290299 stable 1 # unless it is a hotfix
feed after.xml 290299::43200 290199::43200
check_feed fail 290299 stable 0 # a stable dropped a beta item

echo "release pipeline invariants verified"
