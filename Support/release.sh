#!/bin/zsh
# builds a universal, developer id signed and notarized zip for a github release.
# one-time setup:
#   - a "Developer ID Application" certificate in the keychain (xcode → settings → accounts →
#     manage certificates → + → developer id application)
#   - a notarytool profile: xcrun notarytool store-credentials BetterGestures --apple-id <apple id> --team-id <team id>
set -euo pipefail

ROOT=${0:A:h:h}
PROFILE=${NOTARY_PROFILE:-BetterGestures}

cd "$ROOT"
OUTPUT=${APP_BUILD_DIR:-$ROOT/build.noindex}
OUTPUT=${OUTPUT:A}
xcrun swift "$ROOT/Support/publish-app.swift" --check-destination "$OUTPUT/BetterGestures.app"
mkdir -p "$OUTPUT"
work=$(mktemp -d "$OUTPUT/.release.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
swift package resolve --force-resolved-versions
kit=.build/checkouts/WindowFocusKit
buildInputs() {
    # The icon compiler may embed build-specific metadata even for identical artwork.
    # Record the inputs themselves, alongside the toolchain used to turn them into resources.
    (export LC_ALL=C; shasum -a 256 LICENSE Package.swift Package.resolved "$kit"/{LICENSE,Package.swift} \
        "$kit"/Sources/**/*.swift(.) Support/{build-app.sh,Info.plist} \
        Sources/**/*.(swift|c|h)(N.) Support/BetterGestures.icon/**/*(.) Support/UniversalControl/*(.) && xcodebuild -version) |
        shasum -a 256 | cut -d' ' -f1
}
inputs=$(buildInputs)
APP="$work/BetterGestures.app"
APP_BUILD_DIR="$work" SIGN_IDENTITY="Developer ID Application" RELEASE=1 ./Support/build-app.sh

VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
ZIP="$work/BetterGestures-$VERSION.zip"

# Convert CFBundleVersion (including Apple's development-stage suffix) into numeric sort fields.
buildOrder() {
    local pattern='^([0-9]+(\.[0-9]+){0,2})((d|a|b|fc)([0-9]+))?$'
    [[ $1 =~ $pattern ]] || return 1
    local version=$match[1] stage=$match[4] revision=${match[5]:-0} rank
    local -a parts=(${(s:.:)version})
    case $stage in d) rank=0;; a) rank=1;; b) rank=2;; fc) rank=3;; '') rank=4;; esac
    print -r -- "$parts[1].${parts[2]:-0}.${parts[3]:-0}.$rank.$revision"
}

archiveHash() { shasum -a 256 "$1" | cut -d' ' -f1; }
fail() { print -u2 -- "$*"; exit 1; }

verifyPair() {
    local directory=$1 number=$2 app="$1/BetterGestures.app" archive="$1/${ZIP:t}"
    [[ -d $directory && ! -L $directory && -d $app && ! -L $app &&
       -f $archive && ! -L $archive && -f "$directory/build-inputs.sha256" && ! -L "$directory/build-inputs.sha256" ]] ||
        fail "Unrecognized release directory: $directory"
    local info="$app/Contents/Info.plist"
    [[ $(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$info") == "$VERSION" &&
       $(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$info") == "$number" ]] ||
        fail "Release directory does not match its bundle version: $directory"
    # Older pairs predate the archive digest. Both formats must still unpack to the signed app.
    if [[ -e "$directory/archive.sha256" || -L "$directory/archive.sha256" ]]; then
        [[ -f "$directory/archive.sha256" && ! -L "$directory/archive.sha256" &&
           $(<"$directory/archive.sha256") == $(archiveHash "$archive") ]] || fail "Archive checksum mismatch: $archive"
    fi
    local unpacked
    unpacked=$(mktemp -d "$work/unpack.XXXXXXXX")
    ditto -x -k "$archive" "$unpacked"
    local -a entries=("$unpacked"/*(DN))
    [[ $#entries == 1 && ${entries[1]:t} == BetterGestures.app && -d $entries[1] && ! -L $entries[1] ]] ||
        fail "Invalid archived app: $archive"
    xcrun swift Support/publish-app.swift --manifest "$app" > "$unpacked/original.json"
    xcrun swift Support/publish-app.swift --manifest "$unpacked/BetterGestures.app" > "$unpacked/archived.json"
    [[ -s "$unpacked/original.json" ]] && cmp -s "$unpacked/original.json" "$unpacked/archived.json" ||
        fail "Archived contents or permissions differ from the signed app: $archive"
    spctl --assess --type execute "$app"
}

BUILD=$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$APP/Contents/Info.plist")
candidateOrder=$(buildOrder "$BUILD") || fail "Invalid CFBundleVersion: $BUILD"
pair="$OUTPUT/releases/$VERSION-build-$BUILD"
ready="$work/pair"
[[ ! -L "$OUTPUT/releases" ]] || fail "Release directory is a symlink"
mkdir -p "$OUTPUT/releases" "$ready"
zmodload zsh/system
autoload -Uz is-at-least
aliasPath="$OUTPUT/${ZIP:t}"
selectLatest() {
    local latestOrder=$candidateOrder saved number order old oldPair
    latest=$pair
    for saved in "$OUTPUT/releases/$VERSION-build-"*(N); do
        number=${saved:t}; number=${number#"$VERSION-build-"}
        order=$(buildOrder "$number") || continue
        if is-at-least "$latestOrder" "$order"; then
            if [[ $latest != "$saved" ]] && is-at-least "$order" "$latestOrder"; then
                fail "Conflicting build numbers: ${latest:t} and ${saved:t}"
            fi
            latest=$saved
            latestOrder=$order
        fi
    done
    if [[ -L $aliasPath ]]; then
        old=$(readlink "$aliasPath")
        oldPair=${old#releases/}; oldPair=${oldPair%"/${ZIP:t}"}
        [[ $old == "releases/$oldPair/${ZIP:t}" && $oldPair == "$VERSION-build-"* && $oldPair != */* &&
           -d "$OUTPUT/releases/$oldPair" && ! -L "$OUTPUT/releases/$oldPair" && -f $aliasPath ]] &&
            buildOrder "${oldPair#"$VERSION-build-"}" >/dev/null || fail "Unrecognized archive link: $aliasPath"
    elif [[ -e $aliasPath ]]; then
        fail "Archive path already exists and is not a managed release link: $aliasPath"
    fi
}

verifyReuse() {
    local candidate=$1 name original fresh
    verifyPair "$pair" "$BUILD"
    # Only strip disposable copies so notarization timestamps can differ on a retry.
    [[ $(<"$pair/build-inputs.sha256") == "$inputs" ]] ||
        fail "Release $VERSION build $BUILD has different or unverifiable build inputs"
    for name in BetterGestures BetterGesturesKeyboard BetterGesturesDrag; do
        original="$pair/BetterGestures.app/Contents/MacOS/$name"
        fresh="$candidate/Contents/MacOS/$name"
        [[ -e $original || -e $fresh ]] || continue
        cp "$original" "$work/saved-code"
        cp "$fresh" "$work/new-code"
        /usr/bin/codesign --remove-signature "$work/saved-code"
        /usr/bin/codesign --remove-signature "$work/new-code"
        cmp -s "$work/saved-code" "$work/new-code" ||
            fail "Release $VERSION build $BUILD has different or unverifiable build inputs ($name)"
    done
    print "Reusing verified release $pair"
}

verifyLatest() {
    if [[ $latest != "$pair" ]]; then
        local number=${latest:t}
        verifyPair "$latest" "${number#"$VERSION-build-"}"
    fi
}
linkLatest() {
    ln -s "releases/${latest:t}/${ZIP:t}" "$work/archive-link"
    mv -fh "$work/archive-link" "$aliasPath"
    echo "ready: $pair/BetterGestures.app and $aliasPath (${latest:t})"
}

# Keep each lock inode stable for waiting publishers. Different builds can notarize concurrently.
publicationLock="$OUTPUT/.release.lock"
buildLock="$OUTPUT/releases/.${pair:t}.lock"
[[ ! -L $publicationLock && ! -L $buildLock ]] || fail "Release lock is a symlink"
touch "$publicationLock" "$buildLock"
zsystem flock -f buildFD "$buildLock"
# Both the initial reuse decision and the final publication need a fresh
# inspection under the same lock. Keep it released during notarization.
lockPublication() {
    zsystem flock -f publicationFD "$publicationLock"
    [[ $(buildInputs) == "$inputs" ]] || fail "Build inputs changed during release"
    selectLatest
    verifyLatest
}
lockPublication
if [[ -e $pair || -L $pair ]]; then
    verifyReuse "$APP"
    linkLatest
    exit 0
fi
zsystem flock -u $publicationFD

ditto -c -k --keepParent "$APP" "$ZIP"
echo "notarizing, this usually takes a minute or two…"
RESULT=$(xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait)
echo "$RESULT"
if ! grep -q "status: Accepted" <<< "$RESULT"; then
    fail "notarization failed; see the log: xcrun notarytool log <id> --keychain-profile $PROFILE"
fi
xcrun stapler staple "$APP"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
spctl --assess --type execute --verbose "$APP"
mv "$APP" "$ZIP" "$ready/"
print -r -- "$inputs" > "$ready/build-inputs.sha256"
archiveHash "$ready/${ZIP:t}" > "$ready/archive.sha256"
verifyPair "$ready" "$BUILD"

lockPublication
if [[ -e $pair || -L $pair ]]; then
    # Also tolerate an older release script that only takes the publication lock.
    verifyReuse "$ready/BetterGestures.app"
else
    mv "$ready" "$pair"
fi
linkLatest
