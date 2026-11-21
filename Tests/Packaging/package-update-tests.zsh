#!/bin/zsh
# Work in an isolated project and use stub build tools; no live application is registered or launched.
set -euo pipefail
unsetopt bgnice
# The fixture owns every build/install destination, including defaults used by nested make.
unset APP_BUILD_DIR INSTALL_DIR MAKEFLAGS MAKEOVERRIDES MFLAGS GNUMAKEFLAGS
repo=${0:A:h:h:h}
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
export CLANG_MODULE_CACHE_PATH=${CLANG_MODULE_CACHE_PATH:-"$fixture/module-cache"}
project="$fixture/test project"
toolsDir="$fixture/tools"
mkdir -p "$project" "$toolsDir" "$fixture/bin"
cp -R "$repo/Support" "$project/Support"
cp -R "$repo/Sources" "$project/Sources"
cp "$repo/Package.swift" "$project/Package.swift"
cp "$repo/LICENSE" "$project/LICENSE"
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
    notarytool)
        print submit >> "$MOCK_NOTARY_LOG"
        [[ ${MOCK_REFUSE_SUBMIT:-0} == 0 ]] || exit 1
        print "status: ${MOCK_NOTARY_STATUS:-Invalid}"; exit 0 ;;
    stapler) [[ ${MOCK_NOTARY_STATUS:-} == Accepted ]]; exit ;;
esac
if [[ $1 == swift && $3 == --check-debug && -n ${MOCK_DEBUG_DIR:-} ]]; then
    [[ ! -e "$MOCK_DEBUG_DIR/running" ]]; exit
fi
exec /usr/bin/xcrun "$@"
STUB
cat > "$toolsDir/spctl" <<'STUB'
#!/bin/zsh
[[ ${MOCK_NOTARY_STATUS:-} == Accepted ]]
STUB
chmod +x "$toolsDir"/{swift,codesign,xcrun,spctl}
cd "$project"
./Support/build-app.sh >"$fixture/build.log" 2>&1 || { cat "$fixture/build.log"; exit 1; }
live="$project/build.noindex/BetterGestures.app"
iconName=$(plutil -extract CFBundleIconName raw "$live/Contents/Info.plist")
iconFile=$(plutil -extract CFBundleIconFile raw "$live/Contents/Info.plist")
[[ "$iconName" == BetterGestures && "${iconFile:r}" == "$iconName" ]]
[[ -s "$live/Contents/Resources/Assets.car" && -s "$live/Contents/Resources/$iconName.icns" ]]
cmp LICENSE "$live/Contents/Resources/LICENSE"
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

# A signed, unrelated app and a plain directory at the destination both keep their contents.
mv "$target" "$fixture/known.app"
for kind in foreign directory symlink; do
    case $kind in
        foreign) ditto "$wrong" "$target" ;;
        directory) mkdir "$target"; print 'unrelated' > "$target/keep" ;;
        symlink) ln -s "$fixture/known.app" "$target" ;;
    esac
    beforePrevious=$(version "$previous")
    for operation in install-built rollback; do
        if make -s "$operation" APP_BUILD_DIR="$fixture/build-3" INSTALL_DIR="$installed" >"$fixture/refused.log" 2>&1; then
            print -u2 "Unexpected $operation over $kind"; exit 1
        fi
        case $kind in
            foreign) diff -qr "$wrong" "$target" ;;
            directory) [[ $(cat "$target/keep") == unrelated ]] ;;
            symlink) [[ -L "$target" && $(readlink "$target") == "$fixture/known.app" ]] ;;
        esac
        [[ $(version "$previous") == "$beforePrevious" ]]
    done
    mv "$target" "$fixture/preserved-$kind"
done
mv "$fixture/known.app" "$target"
print 'OK: install and rollback preserve unrelated destinations'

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
for kind in directory symlink; do
    case $kind in
        directory) mkdir "$rollbackDir/transaction" ;;
        symlink)
            mkdir "$fixture/unrelated-transaction"
            ln -s "$fixture/unrelated-transaction" "$rollbackDir/transaction"
            ;;
    esac
    print 'keep' > "$rollbackDir/transaction/keep.txt"
    for operation in install-built rollback; do
        if make -s "$operation" APP_BUILD_DIR="$fixture/build-3" INSTALL_DIR="$installed" >"$fixture/refused.log" 2>&1; then
            print -u2 "Unexpected $operation with unrelated transaction $kind"; exit 1
        fi
        [[ $(cat "$rollbackDir/transaction/keep.txt") == keep && "$(version "$target")/$(version "$previous")" == "$pair" ]]
    done
    mv "$rollbackDir/transaction" "$fixture/preserved-transaction-$kind"
done
print 'OK: install and rollback preserve unrelated transaction contents'

transaction="$rollbackDir/transaction"
stage="$transaction/BetterGestures.app"
journal="$transaction/previous-inode"
for collision in foreign-app journal-directory journal-text stage-link journal-link dangling-stage foreign-inode marker-link; do
    mkdir "$transaction"
    case $collision in
        foreign-app) mkdir "$stage"; print keep > "$stage/keep.txt" ;;
        journal-directory) mkdir "$journal"; print keep > "$journal/keep.txt" ;;
        journal-text) print keep > "$journal" ;;
        stage-link) ln -s "$target" "$stage" ;;
        journal-link) print 123 > "$fixture/valid-inode"; ln -s "$fixture/valid-inode" "$journal" ;;
        dangling-stage) ln -s "$fixture/absent" "$stage" ;;
        foreign-inode)
            mkdir "$stage"; print keep > "$stage/keep.txt"
            stat -f '%i' "$stage" > "$journal"
            ;;
        marker-link)
            mkdir "$stage"; print keep > "$stage/keep.txt"
            marker="$transaction/.publisher-v1-$(stat -f '%i' "$transaction")-$(stat -f '%i' "$stage")"
            ln -s "$rollbackDir/lock" "$marker"
            ;;
    esac
    for operation in install-built rollback; do
        if make -s "$operation" APP_BUILD_DIR="$fixture/build-3" INSTALL_DIR="$installed" >"$fixture/refused.log" 2>&1; then
            print -u2 "Unexpected $operation after $collision"; exit 1
        fi
        case $collision in
            foreign-app) [[ $(cat "$stage/keep.txt") == keep ]] ;;
            journal-directory) [[ $(cat "$journal/keep.txt") == keep ]] ;;
            journal-text) [[ $(cat "$journal") == keep ]] ;;
            stage-link) [[ -L "$stage" && $(readlink "$stage") == "$target" ]] ;;
            journal-link) [[ -L "$journal" && $(cat "$journal") == 123 ]] ;;
            dangling-stage) [[ -L "$stage" ]] ;;
            foreign-inode) [[ $(cat "$stage/keep.txt") == keep && -f "$journal" ]] ;;
            marker-link) [[ $(cat "$stage/keep.txt") == keep && -L "$marker" ]] ;;
        esac
        [[ "$(version "$target")/$(version "$previous")" == "$pair" ]]
    done
    mv "$transaction" "$fixture/preserved-$collision"
done
print 'OK: legacy transaction recovery preserves unknown apps, journals and links'

# Model a crash during ditto and a replacement of that exact, marked stage.
mkdir -p "$stage"
marker="$transaction/.publisher-v1-$(stat -f '%i' "$transaction")-$(stat -f '%i' "$stage")"
(umask 077; touch "$marker")
print 'partial copy' > "$stage/part"
mv "$stage" "$fixture/owned-partial"
mkdir "$stage"; print keep > "$stage/keep.txt"
if rollback_fixture >"$fixture/refused.log" 2>&1; then print -u2 'Unexpected rollback with replaced stage'; exit 1; fi
[[ $(cat "$stage/keep.txt") == keep && -f "$marker" && "$(version "$target")/$(version "$previous")" == "$pair" ]]
mv "$stage" "$fixture/preserved-replacement"
mv "$fixture/owned-partial" "$stage"
install_fixture "${target:h}" recover-partial
[[ ! -e "$transaction" && "$(version "$target")/$(version "$previous")" == "$pair" ]]
print 'OK: a bound staging marker recovers an interrupted copy and preserves a replacement'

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
export MOCK_NOTARY_LOG="$fixture/notary-calls"
touch "$MOCK_NOTARY_LOG"
releaseVersion=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$releaseDir/BetterGestures.app/Contents/Info.plist")
archive="$releaseDir/BetterGestures-$releaseVersion.zip"
if APP_BUILD_DIR="$releaseDir" MOCK_RELEASE=1 ./Support/release.sh >"$fixture/release.log" 2>&1; then
    print -u2 'expected notarization rejection'; exit 1
fi
grep -q 'notarization failed' "$fixture/release.log"
[[ ! -e "$archive" && $(version "$releaseDir/BetterGestures.app") == 1 ]]
print 'OK: notarization rejection preserves the existing app and leaves no release archive'

print 'archived version' > "$archive"
if APP_BUILD_DIR="$releaseDir" MOCK_RELEASE=1 MOCK_NOTARY_STATUS=Accepted ./Support/release.sh >"$fixture/alias-collision.log" 2>&1; then
    print -u2 'replaced an unrelated file at the archive alias'; exit 1
fi
[[ $(cat "$archive") == 'archived version' ]]
mv "$archive" "$fixture/unrelated-file"
ln -s "$fixture/unrelated-file" "$archive"
if APP_BUILD_DIR="$releaseDir" MOCK_RELEASE=1 MOCK_NOTARY_STATUS=Accepted ./Support/release.sh >"$fixture/link-collision.log" 2>&1; then
    print -u2 'replaced an unrelated symlink at the archive alias'; exit 1
fi
[[ $(readlink "$archive") == "$fixture/unrelated-file" ]]
unlink "$archive"
missingTarget="releases/$releaseVersion-build-99/${archive:t}"
ln -s "$missingTarget" "$archive"
if APP_BUILD_DIR="$releaseDir" MOCK_RELEASE=1 MOCK_NOTARY_STATUS=Accepted ./Support/release.sh >"$fixture/missing-target.log" 2>&1; then
    print -u2 'replaced a link to a missing newer build'; exit 1
fi
[[ $(readlink "$archive") == "$missingTarget" ]]
unlink "$archive"

submitsBefore=$(wc -l < "$MOCK_NOTARY_LOG")
APP_BUILD_DIR="$releaseDir" MOCK_RELEASE=1 MOCK_NOTARY_STATUS=Accepted ./Support/release.sh >"$fixture/accepted.log" 2>&1 & firstRelease=$!
APP_BUILD_DIR="$releaseDir" MOCK_RELEASE=1 MOCK_NOTARY_STATUS=Accepted ./Support/release.sh >"$fixture/same-build.log" 2>&1 & sameRelease=$!
wait "$firstRelease" || { cat "$fixture/accepted.log"; exit 1; }
wait "$sameRelease" || { cat "$fixture/same-build.log"; exit 1; }
(( $(wc -l < "$MOCK_NOTARY_LOG") == submitsBefore + 1 ))
releasePair="$releaseDir/releases/$releaseVersion-build-3"
[[ -L "$archive" && $(version "$releasePair/BetterGestures.app") == 3 && $(version "$releaseDir/BetterGestures.app") == 1 ]]
ditto -x -k "$archive" "$fixture/unpacked"
diff -qr "$fixture/unpacked/BetterGestures.app" "$releasePair/BetterGestures.app"
archiveHash=$(shasum -a 256 "$archive")
[[ $(<"$releasePair/archive.sha256") == ${archiveHash%% *} ]]
cmp LICENSE "$fixture/unpacked/BetterGestures.app/Contents/Resources/LICENSE"
unlink "$archive"
APP_BUILD_DIR="$releaseDir" MOCK_RELEASE=1 MOCK_NOTARY_STATUS=Accepted MOCK_REFUSE_SUBMIT=1 ./Support/release.sh >"$fixture/retry-release.log" 2>&1 ||
    { cat "$fixture/retry-release.log"; exit 1; }
[[ -L "$archive" && $(shasum -a 256 "$archive") == "$archiveHash" ]]
(( $(wc -l < "$MOCK_NOTARY_LOG") == submitsBefore + 1 ))
print 'OK: identical concurrent releases submit once and a verified retry restores the alias without notarizing'
# Reusing a build number for different code must not silently return an older signed release.
cp /usr/bin/false "$FIXTURE_BIN/BetterGestures"
if APP_BUILD_DIR="$releaseDir" MOCK_RELEASE=1 MOCK_NOTARY_STATUS=Accepted ./Support/release.sh >"$fixture/conflicting-release.log" 2>&1; then
    print -u2 'a different executable was reported as the previously published release'; exit 1
fi
grep -q 'different or unverifiable build inputs' "$fixture/conflicting-release.log"
cp /usr/bin/true "$FIXTURE_BIN/BetterGestures"
/usr/libexec/PlistBuddy -c 'Set CFBundleDisplayName ChangedFixture' Support/Info.plist
if APP_BUILD_DIR="$releaseDir" MOCK_RELEASE=1 MOCK_NOTARY_STATUS=Accepted ./Support/release.sh >"$fixture/conflicting-resources.log" 2>&1; then
    print -u2 'different bundle metadata was accepted as the same release'; exit 1
fi
grep -q 'different or unverifiable build inputs' "$fixture/conflicting-resources.log"
[[ $(shasum -a 256 "$archive") == "$archiveHash" ]]
diff -qr "$fixture/unpacked/BetterGestures.app" "$releasePair/BetterGestures.app"
print 'OK: the released app and its ZIP are published together, independently of local builds'

/usr/libexec/PlistBuddy -c 'Set CFBundleDisplayName BetterGestures' Support/Info.plist
cp LICENSE "$fixture/original-license"
print 'changed notice' >> LICENSE
if APP_BUILD_DIR="$releaseDir" MOCK_RELEASE=1 MOCK_NOTARY_STATUS=Accepted ./Support/release.sh >"$fixture/license-conflict.log" 2>&1; then
    print -u2 'a changed license was accepted under the old build number'; exit 1
fi
grep -q 'different or unverifiable build inputs' "$fixture/license-conflict.log"
mv "$fixture/original-license" LICENSE

# Two source trees publish to the same directory. Each build reads its own stable plist and source.
newProject="$fixture/newer project"
mkdir "$newProject"
cp -R Support Sources Package.swift LICENSE "$newProject/"
/usr/libexec/PlistBuddy -c 'Set CFBundleVersion 10' "$newProject/Support/Info.plist"
publishFixture() {
    APP_BUILD_DIR="$releaseDir" MOCK_RELEASE=1 MOCK_NOTARY_STATUS=Accepted "$1/Support/release.sh"
}
publishFixture "$newProject" >"$fixture/newer.log" 2>&1 & newerPID=$!
publishFixture "$project" >"$fixture/older.log" 2>&1 & olderPID=$!
wait "$newerPID" || { cat "$fixture/newer.log"; exit 1; }
wait "$olderPID" || { cat "$fixture/older.log"; exit 1; }
newPair="$releaseDir/releases/$releaseVersion-build-10"
expectedLink="releases/${newPair:t}/${archive:t}"
[[ $(readlink "$archive") == "$expectedLink" ]]
newHash=$(shasum -a 256 "$archive")
publishFixture "$project" >"$fixture/older-retry.log" 2>&1
[[ $(readlink "$archive") == "$expectedLink" && $(shasum -a 256 "$archive") == "$newHash" ]]
unlink "$archive"
publishFixture "$project" >"$fixture/older-recover.log" 2>&1
[[ $(readlink "$archive") == "$expectedLink" && $(shasum -a 256 "$archive") == "$newHash" ]]
# A higher-number path cannot stand in for a verified pair.
mkdir "$releaseDir/releases/$releaseVersion-build-11"
if publishFixture "$project" >"$fixture/invalid-pair.log" 2>&1; then
    print -u2 'an invalid newer pair was published'; exit 1
fi
[[ $(readlink "$archive") == "$expectedLink" ]]
rmdir "$releaseDir/releases/$releaseVersion-build-11"
cp "$newPair/${archive:t}" "$fixture/known-archive"
print -n 'damaged' >> "$newPair/${archive:t}"
submitsBefore=$(wc -l < "$MOCK_NOTARY_LOG")
/usr/libexec/PlistBuddy -c 'Set CFBundleVersion 7' Support/Info.plist
if publishFixture "$project" >"$fixture/invalid-checksum.log" 2>&1; then
    print -u2 'a damaged newer archive passed recovery'; exit 1
fi
grep -q 'Archive checksum mismatch' "$fixture/invalid-checksum.log"
[[ $(readlink "$archive") == "$expectedLink" && ! -e "$releaseDir/releases/$releaseVersion-build-7" ]]
(( $(wc -l < "$MOCK_NOTARY_LOG") == submitsBefore ))
/usr/libexec/PlistBuddy -c 'Set CFBundleVersion 3' Support/Info.plist
mv "$fixture/known-archive" "$newPair/${archive:t}"
print 'OK: old and concurrent releases preserve the highest verified build and restore its link'

# Never launch the fixture app. Check the refusal and the exact single-instance launcher invocation.
export MOCK_DEBUG_DIR="$fixture/debug"
mkdir "$MOCK_DEBUG_DIR"
cat > "$toolsDir/open" <<'STUB'
#!/bin/zsh
print -rl -- "$@" > "$MOCK_DEBUG_DIR/open-arguments"
STUB
chmod +x "$toolsDir/open"
touch "$MOCK_DEBUG_DIR/running"
if make -s -o install debug INSTALL_DIR="$installed" >"$fixture/debug-refused.log" 2>&1; then
    print -u2 'debug launch proceeded despite a running listener'; exit 1
fi
[[ ! -e "$MOCK_DEBUG_DIR/open-arguments" ]]
unlink "$MOCK_DEBUG_DIR/running"
make -s -o install debug INSTALL_DIR="$installed"
print -rl -- -W --stdout /dev/stdout --stderr /dev/stderr "$target" --args --debug > "$fixture/expected-open"
cmp "$fixture/expected-open" "$MOCK_DEBUG_DIR/open-arguments"
print 'OK: debug refuses a running listener and uses the single-instance LaunchServices route'

mkdir -p rollbacks.noindex build build.noindex/validation/build-18 build.noindex/releases
touch rollbacks.noindex/fixture build/unknown build.noindex/validation/build-18/gesture-timing.csv
touch build.noindex/releases/fixture.zip build.noindex/unrecognized
ln -s releases/fixture.zip build.noindex/fixture.zip
mkdir -p .build/out
print 'Signature: 8a477f597d28d172789f06886806bc55' > .build/CACHEDIR.TAG
print '# This file is a cache directory tag created by (Swift Package Manager).' >> .build/CACHEDIR.TAG
touch .build/out/product .build/unrecognized
make -s clean
[[ -f .build/unrecognized ]]
unlink .build/unrecognized
# Use the real SwiftPM cleaner rather than the fixture's build stub.
PATH=${PATH#"$toolsDir:"} make -s clean
[[ ! -e .build/out/product && -f rollbacks.noindex/fixture && -f build/unknown &&
   -f build.noindex/validation/build-18/gesture-timing.csv && -f build.noindex/unrecognized &&
   -f build.noindex/releases/fixture.zip && -L build.noindex/fixture.zip && -d "$live" ]]
print 'OK: cleaning removes SwiftPM products and preserves releases, rollback, evidence and unrelated files'
