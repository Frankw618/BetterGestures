#!/bin/zsh
set -eu
set -o pipefail
cd "${0:A:h:h}"
if (( $# > 1 )) || [[ $# == 1 && "${1:-}" != --build-only ]]; then
    print -u2 'usage: verify-build.zsh [--build-only]'
    exit 2
fi
output=${APP_BUILD_DIR:-build.noindex}
output=${output:A}
if [[ "$output" == "${HOME:A}/Applications" ]]; then
    print -u2 'Choose a candidate output directory separate from the daily installation.'
    exit 2
fi
xcrun swift Support/publish-app.swift --check-destination "$output/BetterGestures.app"
build=$(plutil -extract CFBundleVersion raw Support/Info.plist)
[[ "$build" == <-> ]] || { print -u2 "Invalid build number"; exit 2; }
# The app destination check covers the root, not aliases below it. Reject even
# dangling links before following either component or creating any evidence.
for dir in "$output/validation" "$output/validation/build-$build"; do
    if [[ -L "$dir" || ( -e "$dir" && ! -d "$dir" ) ]]; then
        print -u2 "Unsafe validation directory: $dir"
        exit 2
    fi
done
mkdir -p "$dir"
[[ ${dir:A} == "$dir" ]] || { print -u2 "Unsafe validation directory: $dir"; exit 2; }
run=$(mktemp -d "$dir/verify.XXXXXXXX")
print "Verifying build $build in $run"

# Resolve before capturing inputs so a first build and a cached build cover the same files.
swift package resolve --force-resolved-versions
kit=.build/checkouts/WindowFocusKit
inputs() {
    { printf '%s\0' LICENSE Makefile Package.swift Package.resolved "$kit"/{Package.swift,LICENSE}
      find Sources Tests Support Userscripts "$kit"/{Sources,Tests} -type f ! -name .DS_Store -print0
    } |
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
xcrun swift Support/publish-app.swift --manifest "$app" > "$run/bundle-before.json"
[[ -s "$run/bundle-before.json" ]]
shasum -a 256 -- "$app/Contents/MacOS/BetterGestures" > "$run/executable.sha256"
if [[ ${1:-} == --build-only ]]; then
    print "Build $build verified without launch" > "$run/BUILD-PASS"
    print "Build checks passed, startup untested: $run"
    exit 0
fi

# Store no raw app output. A full PASS belongs only to the exact bundle that ran.
probe=$(mktemp -d)
trap 'rm -rf -- "$probe"' EXIT
xcrun swiftc -swift-version 6 -parse-as-library Support/StartupAcceptance.swift -o "$probe/startup"
"$probe/startup" "$app" "$run/startup.json" > "$run/startup.log" 2>&1 || {
    tail -20 "$run/startup.log" >&2
    exit 1
}
[[ -s "$run/startup.json" ]]
inputs > "$run/inputs-after.sha256"
cmp -s "$run/inputs-before.sha256" "$run/inputs-after.sha256" || {
    print -u2 'Inputs changed during startup verification.'
    exit 1
}
xcrun swift Support/publish-app.swift --manifest "$app" > "$run/bundle-after.json"
cmp -s "$run/bundle-before.json" "$run/bundle-after.json" || {
    print -u2 'The signed bundle or its permissions changed during startup verification.'
    exit 1
}
print "Build $build verified including startup" > "$run/PASS"
print "Passed: $run"
