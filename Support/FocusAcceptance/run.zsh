#!/bin/zsh
# Requires explicit permission to open these controlled windows and send tagged test input.
set -euo pipefail
if (( $# < 1 || $# > 2 )); then print -u2 'usage: zsh run.zsh OUTPUT_DIRECTORY [full|benchmark]'; exit 2; fi
output=${1:A}
mode=${2:-full}
[[ $mode == full || $mode == benchmark ]]
[[ -f "$output/inputs.json" ]]
# Own the directory before preflight or --prepare can write shared run state. An existing
# file, directory or symlink all mean another run owns it or requires investigation.
if ! mkdir "$output/active" 2>/dev/null; then
    print -u2 'This output already has an active or unfinished controlled run.'
    exit 1
fi
run_started=0
completed=0
cleanup() {
    local exit_code=$1 cleanup_ok=1
    # Signals select the exit status; this is the only cleanup call. Let it finish even if
    # another interrupt arrives while the helpers are retiring.
    trap - EXIT
    trap '' INT TERM
    if (( run_started )); then
        # Exact bundle identity/path cleanup also handles an AppKit sheet delaying normal exit.
        if touch "$output/done" &&
           "$output/CandidateSender.app/Contents/MacOS/sender" --cleanup "$output" > "$output/cleanup.json"; then
            rmdir "$output/active" || cleanup_ok=0
        else
            cleanup_ok=0
        fi
    else
        # A failed preflight or preparation opened no windows and may be retried in place.
        rmdir "$output/active" || cleanup_ok=0
    fi
    if (( ! cleanup_ok )); then
        rm -f "$output/PASS" "$output/BENCHMARK-PASS" || true
        print -u2 'Controlled run cleanup failed; inspect its output before another run.'
        if (( exit_code == 0 )); then exit_code=1; fi
    elif (( completed && exit_code == 0 )); then
        local marker=PASS
        [[ $mode == benchmark ]] && marker=BENCHMARK-PASS
        print 'PASS' > "$output/$marker" || exit_code=$?
        if (( exit_code == 0 )); then
            print "PASS ($mode): declared cases, exact shortcut receipts, ABBA samples and cleanup verified. Review performance.json thresholds; a regression requires confirmation before delivery."
        fi
    fi
    exit "$exit_code"
}
trap 'cleanup $?' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# Recheck completion under the lock, including a run that finished during our acquisition.
[[ ! -e "$output/done" && ! -L "$output/done" ]]
for app in Receiver Host BaselineSender CandidateSender; do
    codesign --verify --strict --deep "$output/$app.app"
done
# These probes request no permission dialogs and run before any controlled window opens.
"$output/BaselineSender.app/Contents/MacOS/sender" --preflight
"$output/CandidateSender.app/Contents/MacOS/sender" --preflight
"$output/CandidateSender.app/Contents/MacOS/sender" --prepare "$output"
run_started=1
open -n "$output/Host.app" --args "$output" host
for attempt in {1..100}; do [[ -s "$output/host.json" ]] && break; sleep 0.02; done
[[ -s "$output/host.json" ]]
open -n -g "$output/Receiver.app" --args "$output" receiver
for attempt in {1..100}; do [[ -s "$output/receiver.json" ]] && break; sleep 0.02; done
[[ -s "$output/receiver.json" ]]
print '{"mode":"'"$mode"'"}' > "$output/run-mode.json"
if [[ $mode == full ]]; then
    "$output/BaselineSender.app/Contents/MacOS/sender" "$output" baseline 1 3 matrix > "$output/baseline.jsonl"
    "$output/CandidateSender.app/Contents/MacOS/sender" "$output" candidate 100 3 matrix > "$output/candidate.jsonl"
fi
# Same immutable sources, alternating process order. Each normal path gets 20 samples
# per version. The known-broken baseline noValue path is only run in the red matrix.
"$output/BaselineSender.app/Contents/MacOS/sender" "$output" baseline 1000 11 benchmark > "$output/benchmark-a1.jsonl"
"$output/CandidateSender.app/Contents/MacOS/sender" "$output" candidate 2000 11 benchmark > "$output/benchmark-b1.jsonl"
"$output/CandidateSender.app/Contents/MacOS/sender" "$output" candidate 3000 11 benchmark > "$output/benchmark-b2.jsonl"
"$output/BaselineSender.app/Contents/MacOS/sender" "$output" baseline 4000 11 benchmark > "$output/benchmark-a2.jsonl"
ruby "$output/fixture/report.rb" "$output"
completed=1
