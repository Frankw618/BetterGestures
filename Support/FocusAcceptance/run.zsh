#!/bin/zsh
# Requires explicit permission to open these controlled windows and send tagged test input.
set -euo pipefail
if (( $# < 1 || $# > 2 )); then print -u2 'usage: zsh run.zsh OUTPUT_DIRECTORY [full|benchmark|benchmark-reverse|interactions|interactions-reverse]'; exit 2; fi
output=${1:A}
mode=${2:-full}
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
        if ! "$output/CandidateSender.app/Contents/MacOS/sender" --cleanup "$output" > "$output/cleanup.json"; then
            # The verifier may have failed to launch. Still ask existing helpers to quit.
            touch "$output/done" || true
            cleanup_ok=0
        fi
    fi
    if (( cleanup_ok && completed && exit_code == 0 )); then
        # Both ledger writers have exited. Keep ownership until the final reads finish.
        trap 'exit_code=130' INT
        trap 'exit_code=143' TERM
        ruby "$output/fixture/report.rb" "$output" || exit_code=$?
        trap '' INT TERM
    fi
    if (( cleanup_ok )); then
        rmdir "$output/active" || cleanup_ok=0
    fi
    if (( ! cleanup_ok )); then
        rm -f "$output/PASS" "$output/BENCHMARK-PASS" || true
        print -u2 'Controlled run cleanup failed; inspect its output before another run.'
        if (( exit_code == 0 )); then exit_code=1; fi
    elif (( completed && exit_code == 0 )); then
        local marker=PASS
        [[ $mode != full ]] && marker=BENCHMARK-PASS
        print 'PASS' > "$output/$marker" || exit_code=$?
        if (( exit_code == 0 )); then
            print "PASS ($mode): declared cases, exact shortcut receipts, benchmark samples and cleanup verified. Review performance.json thresholds; a regression requires confirmation before delivery."
        fi
    fi
    exit "$exit_code"
}
trap 'cleanup $?' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# Recheck completion under the lock, including a run that finished during our acquisition.
[[ ! -e "$output/done" && ! -L "$output/done" ]]
# Check the saved protocol before loading it. Signatures alone cannot distinguish two valid senders.
plan=$(ruby -rjson -rdigest - "$output" "${0:A}" "$mode" <<'RUBY'
directory, runner, mode = ARGV
inputs = JSON.parse(File.read(File.join(directory, 'inputs.json')))
abort 'Pipeline packages do not support full' if inputs['pipeline'] && mode == 'full'
abort 'Interaction runs require --pipeline' if mode.start_with?('interactions') && inputs['pipeline'] != true
fixture = inputs.fetch('fixture')
verify = lambda do |path, expected|
  abort "Replay input differs from inputs.json: #{path}" unless Digest::SHA256.file(path).hexdigest == expected
end
%w[run.zsh protocol.rb report.rb].each do |name|
  verify.call(File.join(directory, 'fixture', name), fixture.fetch(name))
end
unless File.identical?(runner, File.join(directory, 'fixture/run.zsh'))
  verify.call(runner, fixture.fetch('run.zsh'))
end
require File.join(directory, 'fixture/protocol.rb')
executables = inputs.fetch('executables')
FocusAcceptanceProtocol::EXECUTABLES.each do |path|
  verify.call(File.join(directory, path), executables.fetch(path))
end
FocusAcceptanceProtocol.blocks(inputs.fetch('baseline'), mode).each { |block| puts block.join(' ') }
RUBY
)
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
while read -r variant first repeats phase log; do
    "$output/${(C)variant}Sender.app/Contents/MacOS/sender" "$output" "$variant" "$first" "$repeats" "$phase" < /dev/null > "$output/$log.jsonl"
done <<< "$plan"
completed=1
