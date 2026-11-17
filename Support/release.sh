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
    (export LC_ALL=C; shasum -a 256 Package.swift Support/{build-app.sh,Info.plist,Localizable.xcstrings} \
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
# Publish the verified pair with one same-volume rename. Local app builds use a separate path.
BUILD=$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$APP/Contents/Info.plist")
pair="$OUTPUT/releases/$VERSION-build-$BUILD"
ready="$work/pair"
mkdir -p "$OUTPUT/releases" "$ready"
mv "$APP" "$ZIP" "$ready/"
[[ $(buildInputs) == "$inputs" ]] || { print -u2 "Build inputs changed during release"; exit 1; }
print -r -- "$inputs" > "$ready/build-inputs.sha256"
zmodload zsh/system
touch "$OUTPUT/.release.lock"
zsystem flock "$OUTPUT/.release.lock"
[[ ! -d "$OUTPUT/${ZIP:t}" ]] || { print -u2 "Archive path is a directory"; exit 1; }
if [[ -e "$pair" || -L "$pair" ]]; then
    # A previous run may have published the pair before updating the convenient ZIP link.
    # Verify the saved pair itself: new notarization timestamps can differ on a retry.
    [[ -d "$pair" && ! -L "$pair" && -f "$pair/${ZIP:t}" && ! -L "$pair/${ZIP:t}" ]] ||
        { print -u2 "Unrecognized release directory: $pair"; exit 1; }
    ditto -x -k "$pair/${ZIP:t}" "$work/verify-pair"
    diff -qr "$pair/BetterGestures.app" "$work/verify-pair/BetterGestures.app" >/dev/null
    codesign --verify --deep --strict "$pair/BetterGestures.app"
    spctl --assess --type execute "$pair/BetterGestures.app"
    # Compare all executable slices without the signature timestamps. Only strip disposable copies.
    for copy in saved new; do
        location=$pair
        if [[ $copy == new ]]; then location=$ready; fi
        cp "$location/BetterGestures.app/Contents/MacOS/BetterGestures" "$work/$copy-code"
        /usr/bin/codesign --remove-signature "$work/$copy-code"
    done
    if ! cmp -s "$work/saved-code" "$work/new-code" || ! cmp -s "$pair/build-inputs.sha256" "$ready/build-inputs.sha256"; then
        print -u2 "Release $VERSION build $BUILD has different or unverifiable build inputs"; exit 1
    fi
    print "Reusing verified release $pair"
else
    mv "$ready" "$pair"
fi
# Keep the documented ZIP path. A retry can repair this alias after an interruption.
ln -s "releases/${pair:t}/${ZIP:t}" "$work/archive-link"
mv -fh "$work/archive-link" "$OUTPUT/${ZIP:t}"
echo "ready: $pair/BetterGestures.app and $OUTPUT/${ZIP:t}"
