#!/bin/zsh
# Requires explicit permission to open these controlled windows and send tagged test input.
set -euo pipefail
if (( $# != 1 )); then print -u2 'usage: zsh Support/FocusAcceptance/run.zsh OUTPUT_DIRECTORY'; exit 2; fi
output=${1:A}
[[ -f "$output/inputs.json" && ! -e "$output/active" && ! -e "$output/done" ]]
for app in Receiver Host BaselineSender CandidateSender; do
    codesign --verify --strict --deep "$output/$app.app"
done
# These probes request no permission dialogs and run before any controlled window opens.
"$output/BaselineSender.app/Contents/MacOS/sender" --preflight
"$output/CandidateSender.app/Contents/MacOS/sender" --preflight
"$output/CandidateSender.app/Contents/MacOS/sender" --prepare "$output"
touch "$output/active"
cleanup() {
    touch "$output/done"
    # Exact bundle identity/path cleanup also handles an AppKit sheet delaying normal exit.
    if "$output/CandidateSender.app/Contents/MacOS/sender" --cleanup "$output" > "$output/cleanup.json"; then
        rm -f "$output/active"
    else
        rm -f "$output/PASS"
        print -u2 'Controlled helper cleanup failed; inspect cleanup.json before another run.'
        return 1
    fi
}
trap cleanup EXIT INT TERM
open -n "$output/Host.app" --args "$output" host
for attempt in {1..100}; do [[ -s "$output/host.json" ]] && break; sleep 0.02; done
[[ -s "$output/host.json" ]]
open -n -g "$output/Receiver.app" --args "$output" receiver
for attempt in {1..100}; do [[ -s "$output/receiver.json" ]] && break; sleep 0.02; done
[[ -s "$output/receiver.json" ]]
"$output/BaselineSender.app/Contents/MacOS/sender" "$output" baseline 1 1 > "$output/baseline.jsonl"
"$output/CandidateSender.app/Contents/MacOS/sender" "$output" candidate 100 3 > "$output/candidate.jsonl"
print 'PASS: candidate received each key pair in its exact target; the nonactivating panel preserved the other foreground process.'
print 'PASS' > "$output/PASS"
