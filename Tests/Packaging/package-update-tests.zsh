#!/bin/zsh
# Work in an isolated project and use stub build tools; no live application is registered or launched.
set -euo pipefail
unsetopt bgnice
repo=${0:A:h:h:h}
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
export CLANG_MODULE_CACHE_PATH=${CLANG_MODULE_CACHE_PATH:-"$fixture/module-cache"}
project="$fixture/test project"
toolsDir="$fixture/tools"
mkdir -p "$project" "$toolsDir" "$fixture/bin"
cp -R "$repo/Support" "$project/Support"
cp "$repo/Makefile" "$project/Makefile"
export FIXTURE_BIN="$fixture/bin"
export PATH="$toolsDir:$PATH"
export SIGN_IDENTITY=-
cp /usr/bin/true "$FIXTURE_BIN/BetterGestures"
cat > "$toolsDir/swift" <<'STUB'
#!/bin/zsh
if [[ " $* " == *' --show-bin-path '* ]]; then print -r -- "$FIXTURE_BIN"; fi
STUB
cat > "$toolsDir/codesign" <<'STUB'
#!/bin/zsh
if [[ ${FAIL_SIGN:-0} == 1 && $1 == --force ]]; then exit 1; fi
if [[ ${MOCK_RELEASE:-0} == 1 && $1 == --force ]]; then exec /usr/bin/codesign -f -s - "${argv[-1]}"; fi
exec /usr/bin/codesign "$@"
STUB
cat > "$toolsDir/xcrun" <<'STUB'
#!/bin/zsh
case $1 in
    notarytool) print 'status: Invalid'; exit 0 ;;
    stapler) exit 1 ;;
esac
exec /usr/bin/xcrun "$@"
STUB
chmod +x "$toolsDir"/{swift,codesign,xcrun}
cd "$project"
./Support/build-app.sh >"$fixture/build.log" 2>&1 || { cat "$fixture/build.log"; exit 1; }
live="$project/build.noindex/BetterGestures.app"
iconName=$(plutil -extract CFBundleIconName raw "$live/Contents/Info.plist")
iconFile=$(plutil -extract CFBundleIconFile raw "$live/Contents/Info.plist")
[[ "$iconName" == BetterGestures && "${iconFile:r}" == "$iconName" ]]
[[ -s "$live/Contents/Resources/Assets.car" && -s "$live/Contents/Resources/$iconName.icns" ]]
print 'OK: the signed app references both the layered icon and its ICNS fallback'
expected=$(shasum -a 256 "$live/Contents/MacOS/BetterGestures" | cut -d' ' -f1)
if FAIL_SIGN=1 ./Support/build-app.sh >/dev/null 2>&1; then
    print -u2 'expected signing failure'; exit 1
fi
actual=$(shasum -a 256 "$live/Contents/MacOS/BetterGestures" | cut -d' ' -f1)
[[ $actual == $expected ]] || { print -u2 'signing failure replaced the previous build'; exit 1; }
/usr/bin/codesign --verify --strict --deep "$live"
print 'OK: build failure preserves the signed app'

installed="$fixture/Installed Apps"
target="$installed/BetterGestures.app"
previous="$installed/.bettergestures-rollback.noindex/BetterGestures.app"
version() { /usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$1/Contents/Info.plist"; }
install_fixture() {
    make -s install-built APP_BUILD_DIR="$1" INSTALL_DIR="$installed" >"$fixture/install-$2.log" 2>&1 ||
        { cat "$fixture/install-$2.log"; return 1; }
}
rollback_fixture() { make -s rollback INSTALL_DIR="$installed"; }

# Build three signed variants from the same fixture without touching the default build location.
for build in 1 2 3; do
    /usr/libexec/PlistBuddy -c "Set CFBundleVersion $build" Support/Info.plist
    APP_BUILD_DIR="$fixture/build-$build" ./Support/build-app.sh >"$fixture/build-$build.log" 2>&1 ||
        { cat "$fixture/build-$build.log"; exit 1; }
done
install_fixture "$fixture/build-1" first
install_fixture "$fixture/build-2" second
[[ $(version "$target") == 2 && $(version "$previous") == 1 ]]
install_fixture "$fixture/build-2" retry
[[ $(version "$previous") == 1 ]]
print 'OK: verified install and identical retry preserve the previous version'

# A tampered signed source and a missing source exercise verification and copy failures.
ditto "$fixture/build-3" "$fixture/damaged"
print 'broken' >> "$fixture/damaged/BetterGestures.app/Contents/Info.plist"
ditto "$fixture/build-3" "$fixture/wrong-app"
wrong="$fixture/wrong-app/BetterGestures.app"
/usr/libexec/PlistBuddy -c 'Set CFBundleIdentifier example.wrong-app' "$wrong/Contents/Info.plist"
/usr/bin/codesign -f -s - "$wrong" 2>/dev/null
for invalid in "$fixture/damaged" "$fixture/missing" "$fixture/wrong-app"; do
    if make -s install-built APP_BUILD_DIR="$invalid" INSTALL_DIR="$installed" >"$fixture/failure.log" 2>&1; then
        print -u2 "unexpected install success for $invalid"; exit 1
    fi
    [[ $(version "$target") == 2 && $(version "$previous") == 1 ]]
    /usr/bin/codesign --verify --deep --strict "$target"
done
rollback_fixture
[[ $(version "$target") == 1 && $(version "$previous") == 2 ]]
rollback_fixture
[[ $(version "$target") == 2 && $(version "$previous") == 1 ]]
print 'OK: failed copies and bad signatures preserve both versions; rollback exchanges them'

# Both publishers must finish. Each complete version appears exactly once in the final pair.
install_fixture "$fixture/build-1" parallel-first & firstPID=$!
install_fixture "$fixture/build-3" parallel-third & thirdPID=$!
wait "$firstPID"; wait "$thirdPID"
pair="$(version "$target")/$(version "$previous")"
[[ $pair == 1/3 || $pair == 3/1 ]]
/usr/bin/codesign --verify --deep --strict "$target"
/usr/bin/codesign --verify --deep --strict "$previous"
print 'OK: concurrent installs keep two complete signed versions'

# A dead publisher left the old target at the staging path immediately after the atomic exchange.
rollbackDir="$installed/.bettergestures-rollback.noindex"
mkdir "$rollbackDir/transaction"
mv "$previous" "$rollbackDir/transaction/BetterGestures.app"
stat -f '%i' "$rollbackDir/transaction/BetterGestures.app" | tr -d '\n' > "$rollbackDir/transaction/previous-inode"
install_fixture "${target:h}" recovered
[[ -d "$previous" && ! -e "$rollbackDir/transaction" ]]
print 'OK: the next invocation completes an interrupted rollback rotation'

print 'broken' >> "$target/Contents/Info.plist"
rollback_fixture >"$fixture/repair.log" 2>&1 || { cat "$fixture/repair.log"; exit 1; }
/usr/bin/codesign --verify --deep --strict "$target"
/usr/bin/codesign --verify --deep --strict "$previous"
print 'OK: a verified rollback recovers a damaged installation'

releaseDir="$fixture/build-1"
releaseVersion=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$releaseDir/BetterGestures.app/Contents/Info.plist")
archive="$releaseDir/BetterGestures-$releaseVersion.zip"
print 'archived version' > "$archive"
if APP_BUILD_DIR="$releaseDir" MOCK_RELEASE=1 ./Support/release.sh >"$fixture/release.log" 2>&1; then
    print -u2 'expected notarization rejection'; exit 1
fi
grep -q 'notarization failed' "$fixture/release.log"
[[ $(cat "$archive") == 'archived version' && $(version "$releaseDir/BetterGestures.app") == 1 ]]
print 'OK: notarization rejection preserves both the existing app and archive'

mkdir -p rollbacks.noindex
print 'retained' > rollbacks.noindex/fixture
make -s clean
[[ -f rollbacks.noindex/fixture ]]
print 'OK: cleaning build outputs retains archived rollbacks'
