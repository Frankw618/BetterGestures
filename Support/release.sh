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
mkdir -p "$OUTPUT"
OUTPUT=${OUTPUT:A}
work=$(mktemp -d "$OUTPUT/.release.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
buildInputs() {
    # The icon compiler may embed build-specific metadata even for identical artwork.
    # Record the inputs themselves, alongside the toolchain used to turn them into resources.
    (export LC_ALL=C; shasum -a 256 LICENSE Package.swift Support/{build-app.sh,Info.plist,Localizable.xcstrings} \
        Sources/**/*.(swift|c|h)(N.) Support/BetterGestures.icon/**/*(.) && xcodebuild -version) |
        shasum -a 256 | cut -d' ' -f1
}
inputs=$(buildInputs)
APP="$work/BetterGestures.app"
APP_BUILD_DIR="$work" SIGN_IDENTITY="Developer ID Application" RELEASE=1 ./Support/build-app.sh

VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
ZIP="$work/BetterGestures-$VERSION.zip"

ditto -c -k --keepParent "$APP" "$ZIP"
echo "notarizing, this usually takes a minute or two…"
RESULT=$(xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait)
echo "$RESULT"
if ! grep -q "status: Accepted" <<< "$RESULT"; then
    echo "notarization failed; see the log: xcrun notarytool log <id> --keychain-profile $PROFILE" >&2
    exit 1
fi

# staple the ticket into the app so it opens offline too, then zip the stapled app again.
xcrun stapler staple "$APP"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
spctl --assess --type execute --verbose "$APP"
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
    [[ $#entries == 1 && ${entries[1]:t} == BetterGestures.app && -d $entries[1] && ! -L $entries[1] &&
       -x "$unpacked/BetterGestures.app/Contents/MacOS/BetterGestures" ]] || fail "Invalid archived app: $archive"
    diff -qr "$app" "$unpacked/BetterGestures.app" >/dev/null
    codesign --verify --deep --strict "$app"
    spctl --assess --type execute "$app"
}

BUILD=$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$APP/Contents/Info.plist")
latestOrder=$(buildOrder "$BUILD") || fail "Invalid CFBundleVersion: $BUILD"
pair="$OUTPUT/releases/$VERSION-build-$BUILD"
ready="$work/pair"
[[ ! -L "$OUTPUT/releases" ]] || fail "Release directory is a symlink"
mkdir -p "$OUTPUT/releases" "$ready"
mv "$APP" "$ZIP" "$ready/"
[[ $(buildInputs) == "$inputs" ]] || fail "Build inputs changed during release"
print -r -- "$inputs" > "$ready/build-inputs.sha256"
archiveHash "$ready/${ZIP:t}" > "$ready/archive.sha256"
zmodload zsh/system
touch "$OUTPUT/.release.lock"
zsystem flock "$OUTPUT/.release.lock"

# Resolve the highest published build even when a previous publisher never updated the link.
autoload -Uz is-at-least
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

aliasPath="$OUTPUT/${ZIP:t}"
if [[ -L $aliasPath ]]; then
    old=$(readlink "$aliasPath")
    oldPair=${old#releases/}; oldPair=${oldPair%"/${ZIP:t}"}
    [[ $old == "releases/$oldPair/${ZIP:t}" && $oldPair == "$VERSION-build-"* && $oldPair != */* &&
       -d "$OUTPUT/releases/$oldPair" && ! -L "$OUTPUT/releases/$oldPair" && -f $aliasPath ]] &&
        buildOrder "${oldPair#"$VERSION-build-"}" >/dev/null || fail "Unrecognized archive link: $aliasPath"
elif [[ -e $aliasPath ]]; then
    fail "Archive path already exists and is not a managed release link: $aliasPath"
fi

if [[ -e $pair || -L $pair ]]; then
    verifyPair "$pair" "$BUILD"
    # Only strip disposable copies so notarization timestamps can differ on a retry.
    for copy in saved new; do
        location=$pair
        if [[ $copy == new ]]; then location=$ready; fi
        cp "$location/BetterGestures.app/Contents/MacOS/BetterGestures" "$work/$copy-code"
        /usr/bin/codesign --remove-signature "$work/$copy-code"
    done
    if ! cmp -s "$work/saved-code" "$work/new-code" || ! cmp -s "$pair/build-inputs.sha256" "$ready/build-inputs.sha256"; then
        fail "Release $VERSION build $BUILD has different or unverifiable build inputs"
    fi
    print "Reusing verified release $pair"
else
    verifyPair "$ready" "$BUILD"
    mv "$ready" "$pair"
fi

if [[ $latest != "$pair" ]]; then
    number=${latest:t}
    verifyPair "$latest" "${number#"$VERSION-build-"}"
fi
ln -s "releases/${latest:t}/${ZIP:t}" "$work/archive-link"
mv -fh "$work/archive-link" "$aliasPath"
echo "ready: $pair/BetterGestures.app and $aliasPath (${latest:t})"
