#!/bin/zsh
# Exercise the real runner with inert helpers. No app or event-posting code is launched.
set -euo pipefail
unsetopt bgnice
runner=${0:A:h:h:h}/Support/FocusAcceptance/run.zsh
fixture=$(mktemp -d "${TMPDIR:-/tmp}/focus-runner-tests.XXXXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
mkdir "$fixture/bin"

cat > "$fixture/bin/codesign" <<'STUB'
#!/bin/zsh
exit 0
STUB
cat > "$fixture/bin/open" <<'STUB'
#!/bin/zsh
set -euo pipefail
for argument in "$@"; do
    case "$argument" in
        */Host.app) output=${argument:h}; kind=host ;;
        */Receiver.app) output=${argument:h}; kind=receiver ;;
    esac
done
print "open:$kind" >> "$FOCUS_TEST_LOG"
print ready > "$output/$kind.json"
if [[ $kind == host && -n ${FOCUS_TEST_SIGNAL:-} ]]; then
    kill -${FOCUS_TEST_SIGNAL} $PPID
fi
STUB
cat > "$fixture/sender" <<'STUB'
#!/bin/zsh
set -euo pipefail
case $0 in *BaselineSender.app/*) role=baseline ;; *) role=candidate ;; esac
case ${1:-} in
    --preflight)
        print "preflight:$role" >> "$FOCUS_TEST_LOG"
        if [[ -n ${FOCUS_TEST_PREFLIGHT_SIGNAL:-} ]]; then
            kill -${FOCUS_TEST_PREFLIGHT_SIGNAL} $PPID
        fi
        exit ${FOCUS_TEST_PREFLIGHT_EXIT:-0}
        ;;
    --prepare)
        print prepare >> "$FOCUS_TEST_LOG"
        if [[ ${FOCUS_TEST_HOLD_PREPARE:-0} == 1 ]]; then
            touch "$FOCUS_TEST_STATE/preparing"
            for attempt in {1..500}; do
                [[ -e "$FOCUS_TEST_STATE/release" ]] && exit 0
                sleep 0.01
            done
            exit 90
        fi
        ;;
    --cleanup)
        print cleanup >> "$FOCUS_TEST_LOG"
        : > "$FOCUS_TEST_STATE/done"
        if [[ ${FOCUS_TEST_LATE_RECEIPT:-0} == 1 ]]; then
            print '{"trial":4000}' >> "$FOCUS_TEST_STATE/host-receipts.jsonl"
        fi
        exit ${FOCUS_TEST_CLEANUP_EXIT:-0}
        ;;
    *)
        print "run:$role" >> "$FOCUS_TEST_LOG"
        print "block:$role:$3:$4:$5" >> "$FOCUS_TEST_LOG"
        if [[ $role == baseline ]]; then exit ${FOCUS_TEST_BASELINE_EXIT:-0}; fi
        exit ${FOCUS_TEST_CANDIDATE_EXIT:-0}
        ;;
esac
STUB
chmod +x "$fixture/bin/codesign" "$fixture/bin/open" "$fixture/sender"

failures=0
check() {
    if ! "$@"; then
        print -u2 "FAIL [$case_name]: $*"
        failures=$((failures + 1))
    fi
}
write_manifest() {
    ruby -rjson -rdigest -e '
        Dir.chdir(ARGV.fetch(0))
        executable_paths = %w[Receiver.app/Contents/MacOS/receiver Host.app/Contents/MacOS/receiver
                              BaselineSender.app/Contents/MacOS/sender CandidateSender.app/Contents/MacOS/sender]
        executables = executable_paths.to_h { |name| [name, Digest::SHA256.file(name).hexdigest] }
        fixtures = %w[run.zsh protocol.rb report.rb].to_h { |name| [name, Digest::SHA256.file("fixture/" + name).hexdigest] }
        baseline = ARGV.fetch(1)
        inputs = { baseline: baseline, executables: executables, fixture: fixtures }
        inputs[:productionArchiveSHA256] = baseline if baseline.length == 64
        inputs[:pipeline] = true if ARGV[2] == "pipeline"
        File.write("inputs.json", JSON.generate(inputs))
    ' "$output" "${1:-81af6f9677eec061e9a7d8a78a90bdef77f52f2c}" "${2:-direct}"
}
new_case() {
    case_name=$1
    run_mode=full
    output="$fixture/$case_name"
    mkdir "$output"
    : > "$output/events"
    : > "$output/host-receipts.jsonl"
    for app in Host Receiver BaselineSender CandidateSender; do
        mkdir -p "$output/$app.app/Contents/MacOS"
    done
    cp "$fixture/sender" "$output/BaselineSender.app/Contents/MacOS/sender"
    cp "$fixture/sender" "$output/CandidateSender.app/Contents/MacOS/sender"
    print '# candidate binary' >> "$output/CandidateSender.app/Contents/MacOS/sender"
    for app in Host Receiver; do
        print -r -- "# inert $app receiver" > "$output/$app.app/Contents/MacOS/receiver"
    done
    mkdir "$output/fixture"
    cp "$runner" "${runner:h}/protocol.rb" "$output/fixture"
    cat > "$output/fixture/report.rb" <<'STUB'
File.open(ENV.fetch('FOCUS_TEST_LOG'), 'a') { |file| file.puts('report') }
directory = ARGV.fetch(0)
abort 'Ledger is not final' unless File.file?(File.join(directory, 'done')) && File.directory?(File.join(directory, 'active'))
abort 'Late Host receipt' unless File.zero?(File.join(directory, 'host-receipts.jsonl'))
Process.kill('TERM', Process.ppid) if ENV['FOCUS_TEST_REPORT_SIGNAL'] == 'TERM'
exit ENV.fetch('FOCUS_TEST_REPORT_EXIT', '0').to_i
STUB
    write_manifest
    run_script="$output/fixture/run.zsh"
}
invoke() {
    env PATH="$fixture/bin:$PATH" FOCUS_TEST_LOG="$output/events" FOCUS_TEST_STATE="$output" \
        "$@" zsh "$run_script" "$output" "$run_mode"
}
capture() {
    result=0
    invoke "$@" > "$output/stdout" 2> "$output/stderr" || result=$?
}
count() { awk -v event="$1" '$0 == event { count++ } END { print count + 0 }' "$output/events"; }

# The codesign stub always accepts both senders. Their recorded digests must still bind each
# executable to its role, including the first --preflight and failure/cleanup entry points.
expect_no_start() {
    capture
    check test "$result" -ne 0
    check test ! -s "$output/events"
    check test ! -e "$output/active"
    check test ! -e "$output/PASS"
}
new_case swapped_sender
cp "$output/BaselineSender.app/Contents/MacOS/sender" "$output/CandidateSender.app/Contents/MacOS/sender"
expect_no_start

new_case missing_receiver_digest
ruby -rjson -e 'f = ARGV.fetch(0); m = JSON.parse(File.read(f)); m.fetch("executables").delete("Receiver.app/Contents/MacOS/receiver"); File.write(f, JSON.generate(m))' "$output/inputs.json"
expect_no_start

for name in run.zsh protocol.rb report.rb; do
    new_case "changed_$name"
    print '# changed replay input' >> "$output/fixture/$name"
    if [[ $name == protocol.rb ]]; then
        print -r -- 'File.open(ENV.fetch("FOCUS_TEST_LOG"), "a") { |f| f.puts("protocol-loaded") }' >> "$output/fixture/$name"
    fi
    expect_no_start
done

new_case wrong_runner
run_script="$output/different-runner.zsh"
cp "$runner" "$run_script"
print '# runner from a different build' >> "$run_script"
expect_no_start

new_case normal
capture
check test "$result" -eq 0
check test -f "$output/PASS"
check test ! -e "$output/active"
check test -f "$output/done"
check test "$(count cleanup)" -eq 1
check test "$(count run:baseline)" -eq 3
check test "$(count run:candidate)" -eq 3
check test "$(count report)" -eq 1
check test "$(tail -n 2 "$output/events")" = $'cleanup\nreport'
expected_blocks=$'block:baseline:1:3:matrix\nblock:candidate:100:3:matrix\nblock:baseline:1000:11:benchmark\nblock:candidate:2000:11:benchmark\nblock:candidate:3000:11:benchmark\nblock:baseline:4000:11:benchmark'
check test "$(rg '^block:' "$output/events")" = "$expected_blocks"
capture
check test "$result" -ne 0
check test "$(count prepare)" -eq 1
check test "$(count cleanup)" -eq 1
check test -f "$output/PASS"
check test ! -e "$output/active"

new_case sender_failure
capture FOCUS_TEST_BASELINE_EXIT=37
check test "$result" -eq 37
check test ! -e "$output/PASS"
check test ! -e "$output/active"
check test "$(count cleanup)" -eq 1
check test "$(count run:candidate)" -eq 0

new_case report_failure
capture FOCUS_TEST_REPORT_EXIT=31
check test "$result" -eq 31
check test ! -e "$output/PASS"
check test ! -e "$output/active"
check test "$(count cleanup)" -eq 1

new_case late_receipt
capture FOCUS_TEST_LATE_RECEIPT=1
check test "$result" -ne 0
check test ! -e "$output/PASS"
check test ! -e "$output/active"
check test "$(count report)" -eq 1
check rg -q 'Late Host receipt' "$output/stderr"

new_case report_signal
capture FOCUS_TEST_REPORT_SIGNAL=TERM
check test "$result" -eq 143
check test ! -e "$output/PASS"
check test ! -e "$output/active"
check test "$(count cleanup)" -eq 1

new_case benchmark_repeat
run_mode=benchmark
capture
check test "$result" -eq 0
check test ! -e "$output/PASS"
check test -f "$output/BENCHMARK-PASS"
check test "$(count run:baseline)" -eq 2
check test "$(count run:candidate)" -eq 2
check test "$(count report)" -eq 1
check test "$(count cleanup)" -eq 1

new_case benchmark_reverse
write_manifest b0a1bcf82573f899cc0319b45b9bb42e48d6e734
run_mode=benchmark-reverse
capture
check test "$result" -eq 0
check test ! -e "$output/PASS"
check test -f "$output/BENCHMARK-PASS"
check test "$(rg '^block:' "$output/events")" = $'block:candidate:1000:11:benchmark\nblock:baseline:2000:11:benchmark\nblock:baseline:3000:11:benchmark\nblock:candidate:4000:11:benchmark'

for build in 53 56 57 58 59; do
    new_case "archived_full_$build"
    archive_digest=$(ruby -r "${runner:h}/protocol.rb" -e 'print FocusAcceptanceProtocol::BASELINES.fetch(ARGV.fetch(0))' "$build")
    write_manifest "$archive_digest"
    capture
    check test "$result" -eq 0
    check test -f "$output/PASS"
    check test "$(rg '^block:' "$output/events")" = "$expected_blocks"
    if [[ $build == 53 ]]; then
        new_case unsupported_pipeline_benchmark
        write_manifest "$archive_digest" pipeline
        run_mode=benchmark
        expect_no_start
    fi
done

new_case mismatched_archive
write_manifest "$archive_digest"
ruby -rjson -e 'f=ARGV[0]; File.write(f, JSON.generate(JSON.parse(File.read(f)).merge("productionArchiveSHA256"=>"0"*64)))' "$output/inputs.json"
expect_no_start

new_case missing_archive_digest
write_manifest "$archive_digest"
ruby -rjson -e 'f=ARGV[0]; m=JSON.parse(File.read(f)); m.delete("productionArchiveSHA256"); File.write(f, JSON.generate(m))' "$output/inputs.json"
expect_no_start

new_case full_pipeline_rejected
write_manifest "$archive_digest" pipeline
expect_no_start

new_case interactions_without_pipeline
write_manifest "$archive_digest"
run_mode=interactions
expect_no_start

new_case interactions_with_pipeline
write_manifest "$archive_digest" pipeline
run_mode=interactions-reverse
capture
check test "$result" -eq 0
check test -f "$output/BENCHMARK-PASS"
check test "$(rg '^block:' "$output/events")" = $'block:candidate:1000:11:interactions\nblock:baseline:2000:11:interactions\nblock:baseline:3000:11:interactions\nblock:candidate:4000:11:interactions'

new_case modern_full_rejected
write_manifest 666ec25f16d6b4a400124ef8f01208ec52e573b3
capture
check test "$result" -ne 0
check test ! -s "$output/events"
check test ! -e "$output/active"

new_case cleanup_failure
capture FOCUS_TEST_CLEANUP_EXIT=9
check test "$result" -ne 0
check test ! -e "$output/PASS"
check test -e "$output/active"
check test "$(count cleanup)" -eq 1
check test "$(count report)" -eq 0

new_case original_failure_and_cleanup_failure
capture FOCUS_TEST_BASELINE_EXIT=37 FOCUS_TEST_CLEANUP_EXIT=9
check test "$result" -eq 37
check test ! -e "$output/PASS"
check test -e "$output/active"

new_case preflight_retry
capture FOCUS_TEST_PREFLIGHT_EXIT=2
check test "$result" -eq 2
check test ! -e "$output/active"
check test ! -e "$output/done"
check test "$(count prepare)" -eq 0
check test "$(count cleanup)" -eq 0
check test "$(count open:host)" -eq 0
capture
check test "$result" -eq 0
check test -f "$output/PASS"

new_case preflight_signal
capture FOCUS_TEST_PREFLIGHT_SIGNAL=TERM
check test "$result" -eq 143
check test ! -e "$output/active"
check test ! -e "$output/done"
check test "$(count prepare)" -eq 0
check test "$(count cleanup)" -eq 0
check test "$(count open:host)" -eq 0

for signal in INT TERM; do
    new_case "signal_${signal:l}"
    capture FOCUS_TEST_SIGNAL=$signal
    expected=130
    [[ $signal == TERM ]] && expected=143
    check test "$result" -eq "$expected"
    check test "$(count cleanup)" -eq 1
    check test "$(count open:receiver)" -eq 0
    check test "$(count run:baseline)" -eq 0
    check test "$(count run:candidate)" -eq 0
    check test ! -e "$output/PASS"
    check test ! -e "$output/active"
done

new_case concurrent_run
invoke FOCUS_TEST_HOLD_PREPARE=1 > "$output/first.stdout" 2> "$output/first.stderr" &
first=$!
for attempt in {1..500}; do
    [[ -e "$output/preparing" ]] && break
    sleep 0.01
done
check test -e "$output/preparing"
capture
check test "$result" -ne 0
check test "$(count prepare)" -eq 1
check test "$(count open:host)" -eq 0
check test "$(count cleanup)" -eq 0
touch "$output/release"
first_result=0
wait "$first" || first_result=$?
check test "$first_result" -eq 0
check test "$(count prepare)" -eq 1
check test "$(count open:host)" -eq 1
check test "$(count cleanup)" -eq 1
check test -f "$output/PASS"

if (( failures )); then
    print -u2 "$failures focus runner assertions failed"
    exit 1
fi
print 'Passed inert focus runner tests (success, failures, signals, retry, concurrency).'
ruby "${runner:h:h:h}/Tests/FocusAcceptance/report-tests.rb"
