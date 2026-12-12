#!/bin/zsh
# The builder places this entry point beside the isolated, ad-hoc signed helper.
set -euo pipefail
out=${0:A:h}
app="$out/GestureSettingsAcceptance.app"
codesign --verify --strict "$app"
if (( $# == 1 )) && [[ $1 == --check-fixture ]]; then
    exec "$app/Contents/MacOS/GestureSettingsAcceptance" --check-fixture
fi
(( $# == 0 )) || { print -u2 'usage: GestureSettingsAcceptance [--check-fixture]'; exit 2; }

# A bare command-line process cannot reliably become the key app across Spaces.
# open -W reports launch errors, but a successful launch alone does not prove a pass.
run=$(mktemp -d "$out/window.XXXXXXXX")
print -r -- "Window evidence: $run"
open -n -W --stdout "$run/stdout.log" --stderr "$run/stderr.log" "$app"
cat "$run/stderr.log" >&2
cat "$run/stdout.log"
grep -q '^PASS row menus,' "$run/stdout.log"
