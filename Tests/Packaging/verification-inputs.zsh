#!/bin/zsh
# Changes to tested scripts or bundled resources invalidate the evidence set.
set -eu
root=${0:A:h:h:h}
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
cd "$fixture"
mkdir -p Sources Tests Support Userscripts bin
cp "$root/Support/verify-build.zsh" "$root/Support/publish-app.swift" "$root/Support/Info.plist" Support/
mkdir -p .build/checkouts/WindowFocusKit/{Sources/WindowFocusKit,Tests}
touch .build/checkouts/WindowFocusKit/{LICENSE,Package.swift,Sources/WindowFocusKit/Focus.swift}
cat > bin/swift <<'STUB'
#!/bin/sh
[ "$*" = 'package resolve --force-resolved-versions' ]
STUB
chmod +x bin/swift
touch LICENSE Makefile Package.swift Package.resolved Support/helper.swift 'Userscripts/Companion Script.user.js'
cat > bin/make <<'STUB'
#!/bin/sh
if [ "$1" = test-packaging ]; then echo 'changed during tests' >> "$MUTATE_INPUT"; fi
STUB
chmod +x bin/make
build=$(plutil -extract CFBundleVersion raw Support/Info.plist)
mkdir -p guarded/validation reserved
for link in "guarded/validation/build-$build" "alias/validation"; do
    mkdir -p "${link:h}"
    ln -s "$fixture/reserved" "$link"
    if PATH="$fixture/bin:$PATH" APP_BUILD_DIR="$fixture/${link%%/*}" zsh Support/verify-build.zsh --build-only >check.log 2>&1; then
        print -u2 "Accepted redirected verification directory $link"; exit 1
    fi
    grep -q 'Unsafe validation directory' check.log && [[ -z $(ls -A reserved) ]] ||
        { cat check.log >&2; print -u2 "Followed $link"; exit 1; }
done
print 'OK: verification refuses redirects at either level before writing evidence'
for input in Package.resolved .build/checkouts/WindowFocusKit/Sources/WindowFocusKit/Focus.swift Support/helper.swift LICENSE 'Userscripts/Companion Script.user.js'; do
    if PATH="$fixture/bin:$PATH" APP_BUILD_DIR="$fixture/output" MUTATE_INPUT="$input" zsh Support/verify-build.zsh >check.log 2>&1; then
        print -u2 "Verification accepted a change to $input"
        exit 1
    fi
    grep -q 'Inputs changed during verification' check.log || { print -u2 "Untracked verification input: $input"; exit 1; }
done
[[ -z $(find output -name PASS) ]]
print 'OK: changing build or test inputs during verification prevents a passing manifest'

# Exercise the real verifier's decision to publish PASS without launching an app.
xcrun swiftc Support/publish-app.swift -o bin/publisher
cat > bin/make <<'STUB'
#!/bin/sh
set -eu
if [ "$1" = app ]; then
    app="$APP_BUILD_DIR/BetterGestures.app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cp Support/Info.plist "$app/Contents/"
    for name in BetterGestures BetterGesturesKeyboard BetterGesturesDrag; do
        cp /usr/bin/true "$app/Contents/MacOS/$name"
    done
    echo "fixture" > "$app/Contents/Resources/notice"
    chmod 644 "$app/Contents/Resources/notice"
    /usr/bin/codesign --force --sign - "$app"
fi
STUB
cat > bin/xcrun <<'STUB'
#!/bin/sh
set -eu
case "$1" in
    swift) shift 2; exec bin/publisher "$@" ;;
    swiftc)
        while [ "$1" != -o ]; do shift; done
        cp bin/fixture-probe "$2"
        chmod +x "$2" ;;
    *) exit 2 ;;
esac
STUB
cat > bin/fixture-probe <<'STUB'
#!/bin/sh
set -eu
touch "$APP_BUILD_DIR/started"
case "$TRIAL" in
    crash) exit 1 ;;
    missing) exit 0 ;;
    input) echo modified >> Support/helper.swift ;;
    replacement) echo replacement >> "$1/Contents/MacOS/BetterGestures" ;;
    mode) chmod 600 "$1/Contents/Resources/notice" ;;
    nonexec) chmod 644 "$1/Contents/MacOS/BetterGesturesKeyboard" ;;
    helper) cp /usr/bin/false "$1/Contents/MacOS/BetterGesturesDrag" ;;
    resource) echo replaced >> "$1/Contents/Resources/notice" ;;
esac
# Two valid signatures do not imply that the bundle stayed the same.
case "$TRIAL" in
    helper|resource) /usr/bin/codesign --force --sign - "$1" ;;
esac
echo '{}' > "$2"
STUB
chmod +x bin/{make,xcrun}
for trial in crash missing input replacement mode nonexec helper resource offline success; do
    out="$fixture/$trial"
    verify_args=()
    if [[ $trial == offline ]]; then verify_args+=(--build-only); fi
    result=0
    PATH="$fixture/bin:$PATH" APP_BUILD_DIR="$out" TRIAL=$trial zsh Support/verify-build.zsh "${verify_args[@]}" >check.log 2>&1 || result=$?
    case $trial in
        offline) [[ $result == 0 && ! -e "$out/started" && -z $(find "$out" -name PASS) && -n $(find "$out" -name BUILD-PASS) ]] ;;
        success) [[ $result == 0 && -e "$out/started" && -n $(find "$out" -name PASS) ]] ;;
        *) [[ $result != 0 && -e "$out/started" && -z $(find "$out" -name PASS) ]] ;;
    esac || { print -u2 "Unexpected verification result for $trial"; cat check.log >&2; exit 1; }
    case $trial in
        mode|helper|resource) grep -q 'signed bundle or its permissions changed' check.log || { cat check.log >&2; exit 1; } ;;
        nonexec) grep -q 'Missing executable' check.log || { cat check.log >&2; exit 1; } ;;
        success) cmp "$out"/validation/build-*/verify.*/bundle-{before,after}.json ;;
    esac
done
print 'OK: only a stable, successful launch publishes PASS and offline builds remain distinct'
