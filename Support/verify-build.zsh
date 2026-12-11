#!/bin/zsh
set -eu
set -o pipefail
cd "${0:A:h:h}"
output=${APP_BUILD_DIR:-build.noindex}
output=${output:A}
xcrun swift Support/publish-app.swift --check-destination "$output/BetterGestures.app"
build=$(plutil -extract CFBundleVersion raw Support/Info.plist)
mkdir -p "$output/validation/build-$build"
run=$(mktemp -d "$output/validation/build-$build/verify.XXXXXXXX")
print "Verifying build $build in $run"

inputs() {
    { printf '%s\0' LICENSE Makefile Package.swift; find Sources Tests Support Userscripts -type f ! -name .DS_Store -print0; } |
        LC_ALL=C sort -z | xargs -0 shasum -a 256 --
}

inputs > "$run/inputs-before.sha256"
make test > "$run/tests.log" 2>&1 || { tail -40 "$run/tests.log" >&2; exit 1; }
make test-packaging > "$run/packaging.log" 2>&1 || { tail -40 "$run/packaging.log" >&2; exit 1; }
make app APP_BUILD_DIR="$output" > "$run/build.log" 2>&1 || { tail -40 "$run/build.log" >&2; exit 1; }
inputs > "$run/inputs-after.sha256"
if ! cmp -s "$run/inputs-before.sha256" "$run/inputs-after.sha256"; then
    print -u2 'Inputs changed during verification. See the two manifests in this run.'
    exit 1
fi
app="$output/BetterGestures.app"
[[ $(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist") == "$build" ]]
codesign --verify --deep --strict "$app"
shasum -a 256 -- "$app/Contents/MacOS/BetterGestures" > "$run/executable.sha256"
print "Build $build verified" > "$run/PASS"
print "Passed: $run"
