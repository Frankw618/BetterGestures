#!/bin/zsh
# builds the .app and signs it with a STABLE identity.
# the tcc (accessibility) permission is tied to the code signature's "designated requirement".
# with ad-hoc signing that's the binary's hash, which changes every build; with an apple
# development certificate it's bundle id + certificate name, so it stays the same and the
# permission survives rebuilds.
set -euo pipefail

ROOT=${0:A:h:h}
CONFIG=${CONFIG:-release}
if [[ -z ${SIGN_IDENTITY:-} ]]; then
    SIGN_IDENTITY="Apple Development"
    # Renewed certificates can have the same name. codesign requires a fingerprint in that case.
    # Leave the choice explicit when the keychain contains developers with different names.
    fingerprint=$(security find-identity -v -p codesigning | awk -F'"' '
        $2 ~ /^Apple Development:/ {
            if (name && name != $2) ambiguous = 1
            if (!name) { name = $2; split($1, fields, " "); hash = fields[2] }
            count++
        }
        END { if (count > 1 && !ambiguous) print hash }')
    if [[ -n $fingerprint ]]; then SIGN_IDENTITY=$fingerprint; fi
fi
# RELEASE=1: universal binary, hardened runtime and a secure timestamp, as notarization needs.
RELEASE=${RELEASE:-0}
OUTPUT=${APP_BUILD_DIR:-$ROOT/build.noindex}

if [[ $RELEASE == 1 ]]; then
    ARCH_FLAGS=(--arch arm64 --arch x86_64)
    SIGN_FLAGS=(--options runtime --timestamp)
else
    ARCH_FLAGS=(--arch arm64)
    SIGN_FLAGS=(--timestamp=none)
fi

cd "$ROOT"
OUTPUT=${OUTPUT:A}
xcrun swift "$ROOT/Support/publish-app.swift" --check-destination "$OUTPUT/BetterGestures.app"
mkdir -p "$OUTPUT"
swift build -c "$CONFIG" $ARCH_FLAGS
BIN_DIR=$(swift build -c "$CONFIG" $ARCH_FLAGS --show-bin-path)

work=$(mktemp -d "$OUTPUT/.assemble.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
APP="$work/BetterGestures.app"
mkdir -p "$APP/Contents/MacOS"
cp Support/Info.plist "$APP/Contents/Info.plist"
cp "$BIN_DIR/BetterGestures" "$APP/Contents/MacOS/BetterGestures"

RESOURCES="$APP/Contents/Resources"
mkdir -p "$RESOURCES"
cp LICENSE "$RESOURCES/LICENSE"
# Compile the layered icon and its backwards-compatible ICNS from the same artwork.
minimumSystem=$(plutil -extract LSMinimumSystemVersion raw "$APP/Contents/Info.plist")
xcrun actool "$ROOT/Support/BetterGestures.icon" --compile "$RESOURCES" \
    --platform macosx --target-device mac --minimum-deployment-target "$minimumSystem" \
    --app-icon BetterGestures --standalone-icon-behavior all \
    --output-partial-info-plist "$work/icon-info.plist" --output-format human-readable-text --warnings --errors
(cd "$work" && /usr/libexec/PlistBuddy -c 'Merge icon-info.plist' "$APP/Contents/Info.plist")

# Compile the string catalog into .lproj files (xcstringstool comes with Xcode).
if xcrun --find xcstringstool >/dev/null 2>&1; then
    xcrun xcstringstool compile Support/Localizable.xcstrings --output-directory "$RESOURCES"
    # keys are turkish; without tr.lproj the system picks english for turkish users.
    mkdir -p "$RESOURCES/tr.lproj"
else
    echo "warning: xcstringstool not found (comes with xcode); the app will only be in turkish" >&2
fi

codesign --force $SIGN_FLAGS --sign "$SIGN_IDENTITY" "$APP"

xcrun swift "$ROOT/Support/publish-app.swift" "$APP" "$OUTPUT/BetterGestures.app"
echo "signed: $OUTPUT/BetterGestures.app"
codesign -d --requirements - "$APP" 2>/dev/null | sed -n 's/^designated => /  designated requirement: /p'
