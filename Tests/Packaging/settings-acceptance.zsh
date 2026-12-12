#!/bin/zsh
# Build the isolated editor, but never open a window or issue global input.
set -euo pipefail
repo=${0:A:h:h:h}
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
out="$work/Settings check"
zsh "$repo/Support/GestureSettingsAcceptance/build.zsh" "$out"
(cd "$out/inputs" && shasum -a 256 -c ../inputs.sha256 > /dev/null)
mkdir "$work/bin"
cat > "$work/bin/open" <<'SH'
#!/bin/sh
set -eu
test "$1" = -n && test "$2" = -W && test "$3" = --stdout && test "$5" = --stderr || exit 3
test "$7" -ef "$OUTPUT/GestureSettingsAcceptance.app"
touch "$OUTPUT/attempted"
: > "$6"
case "$TEST_LAUNCH" in
    pass) echo "PASS row menus, fixture" > "$4" ;;
    empty) : > "$4" ;;
    fail) echo "FAIL setup" > "$6"; echo "Isolated config" > "$4" ;;
    *) exit 2 ;;
esac
SH
chmod +x "$work/bin/open"
export PATH="$work/bin:$PATH" OUTPUT="$out" TEST_LAUNCH=pass
runner="$out/GestureSettingsAcceptance"
"$runner" --check-fixture
[[ ! -e "$out/attempted" ]]
if "$runner" --unknown > /dev/null 2>&1; then exit 1; fi
[[ ! -e "$out/attempted" ]]
"$runner" > "$work/good.log"
grep -q '^PASS row menus,' "$work/good.log"
for mode in empty fail; do
    if TEST_LAUNCH=$mode "$runner" > "$work/$mode.log" 2>&1; then
        print -u2 "An incomplete settings run inherited a previous pass"
        exit 1
    fi
done
grep -q '^FAIL setup' "$work/fail.log"
print 'OK: isolated settings checks stay offline and each window trial requires its own result'
