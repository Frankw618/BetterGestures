#!/bin/zsh
# Changes to tested scripts or bundled resources invalidate the evidence set.
set -eu
root=${0:A:h:h:h}
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
cd "$fixture"
mkdir -p Sources Tests Support Userscripts bin
cp "$root/Support/verify-build.zsh" "$root/Support/publish-app.swift" "$root/Support/Info.plist" Support/
touch LICENSE Makefile Package.swift Support/helper.swift 'Userscripts/Companion Script.user.js'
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
for input in Support/helper.swift LICENSE 'Userscripts/Companion Script.user.js'; do
    if PATH="$fixture/bin:$PATH" APP_BUILD_DIR="$fixture/output" MUTATE_INPUT="$input" zsh Support/verify-build.zsh >check.log 2>&1; then
        print -u2 "Verification accepted a change to $input"
        exit 1
    fi
    grep -q 'Inputs changed during verification' check.log || { print -u2 "Untracked verification input: $input"; exit 1; }
done
[[ -z $(find output -name PASS) ]]
print 'OK: changing build or test inputs during verification prevents a passing manifest'

# Exercise the real verifier's decision to publish PASS without launching an app.
cat > bin/make <<'STUB'
#!/bin/sh
set -eu
if [ "$1" = app ]; then
    app="$APP_BUILD_DIR/BetterGestures.app"
    mkdir -p "$app/Contents/MacOS"
    cp Support/Info.plist "$app/Contents/"
    echo "inert sender" > "$app/Contents/MacOS/BetterGestures"
fi
STUB
cat > bin/codesign <<'STUB'
#!/bin/sh
exit 0
STUB
cat > bin/xcrun <<'STUB'
#!/bin/sh
set -eu
case "$1" in
    swift) exit 0 ;;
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
esac
echo '{}' > "$2"
STUB
chmod +x bin/{make,codesign,xcrun}
for trial in crash missing input replacement offline success; do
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
done
print 'OK: only a stable, successful launch publishes PASS and offline builds remain distinct'
