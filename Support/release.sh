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
# Keep concurrent releases from publishing another build's archive after the app changes.
zmodload zsh/system
touch "$OUTPUT/.release.lock"
zsystem flock "$OUTPUT/.release.lock"
xcrun swift "$ROOT/Support/publish-app.swift" "$APP" "$OUTPUT/BetterGestures.app"
mv -f "$ZIP" "$OUTPUT/${ZIP:t}"
echo "ready: $OUTPUT/${ZIP:t}"
