# Controlled window-focus acceptance

This fixture compares pinned build 28 (`5552f3749cc76431ca0bd3eb477be6f25be92636`) with the
current source. It exercises production `ShortcutSender.capture` through its final focus/hit
check and `postToPid` delivery, starting after gesture recognition. It never reads or changes
personal gesture configuration. Real WeChat and Spotlight acceptance remains manual.

Build and sign without opening windows:

```sh
ruby Support/FocusAcceptance/build.rb build.noindex/validation/build-29/focus-acceptance-new
```

Use a new output directory. The builder claims it atomically, snapshots every fixture file into
`fixture/` and both production revisions into `baseline/` and `candidate/` before compiling.
Both variants include their own `WindowFocus.swift`. The baseline GestureCore file list comes
from its Git revision. `inputs.json` records SHA-256 values and is written only after signing
both variants. Failed builds retain partial output and `build-error.txt`; retries use a fresh
output. Concurrent builders cannot mix sources.

Only three seams differ from production: a supplied coordinate replaces the pointer, an exact
fixture target guard restricts window/PID, and a restricted endpoint tags keyboard events and
posts only to the validated Receiver bundle/PID. All global post endpoints reject input. Focus
resolution, activation, identity, deadlines and modifier handling use production code. There is
no direct-post probe bypassing these gates. `FixtureTypes.swift` supplies only an unused haptic
extension's event type.

After permission to open controlled windows and generate fixture input, use the saved runner:

```sh
zsh build.noindex/validation/build-29/focus-acceptance-new/fixture/run.zsh \
    build.noindex/validation/build-29/focus-acceptance-new
```

The run opens Host and Receiver, changes their focus, and leaves the physical pointer alone.
Leave keyboard/trackpad input idle. A held modifier or Caps Lock stops input generation. Both
apps record and swallow tagged events before any shortcut can close a window; any Host receipt
fails acceptance. Successful delivery requires Command-down, W-down, W-up, Command-up, exact
device-independent modifier flags, the expected source/recipient PID, and both main-key events
in the precise target window.

Each matrix case runs three times on baseline and candidate:

| Case | Independently established condition | Candidate expectation |
|---|---|---|
| ordinary / empty / custom | Original ordinary-window responder variations | Complete shortcut to target |
| sibling | Same-process sibling initially key; target can become key | Send only after actual target focus |
| sheet | Sheet is pointer and keyboard target | Complete shortcut to sheet |
| panel | Receiver panel key while Host stays foreground | Send; preserve Host foreground throughout |
| noValue | System/app focused-element reads return exact `AXError.noValue`; ordinary target key | Complete shortcut to target |
| noValue-sibling | Same absence; sibling initially key; target can become key | Send only after actual target focus |
| noValue-blocked | Sibling key; target refuses key/main status | No main key |
| noValue-sheet-parent | Sheet key; pointer on exposed mother-window area; mother refuses key/main | No main key |
| noValue-panel-sibling | Same-process panel key; pointer on normal window; target refuses key/main | No main key |
| noValue-panel | Nonactivating Receiver panel target; another app initially foreground | No main key |
| noValue-host-panel | Host panel key while Receiver stays foreground | Classified from independent AX/key-window facts before dispatch |

For noValue cases, a fixture `NSApplication` subclass returns nil from
`accessibilityApplicationFocusedUIElement`. This alone is **not** a successful reproduction:
Sender reads system-wide and app AX across processes and requires raw `AXError.noValue` for both.
Success plus nil or malformed output never qualifies. It verifies window owner/number and
strictly typed frontmost, role, subrole, modal and minimized metadata. The sheet-parent negative
case instead requires a valid focused `AXSheet` identity; sheets need not provide ordinary-window
subrole/modal/minimized attributes. The ordinary/sibling
cases must agree with Receiver's independently reported actual key window. Unestablished
premises abort with evidence instead of PASS. System focused-application PID is recorded for
inspection, never used as a substitute for target identity.

For the competing Host panel, delivery is expected only if Receiver still reports the exact
target as both actual and AX focused window, is frontmost, and exposes valid standard,
nonmodal, nonminimized window metadata. Otherwise rejection is expected. Classification never
uses the candidate outcome. Host must receive no event either way. Build 28 must reject all
reproduced noValue cases while retaining its existing normal/panel successes. Positive noValue
baseline failures establish the regression.

ABBA blocks then run baseline, candidate, candidate, baseline. Each has one excluded first
iteration plus ten measured iterations: **20 warm samples per shared ordinary/panel path** for
each version, and 20 for candidate noValue. The two first-iteration samples per path are listed
separately; these are not a claim about application cold-start latency. Baseline noValue only
runs three matrix repetitions, avoiding twenty redundant half-second failures. Timings cover
production capture through dispatch and monotonic first-main-key receipt. Setup activation,
artifact writes and receipt polling are outside the measured interval.

`performance.json` reports median and p95. An ordinary/panel increase above
`max(2 ms, 20% of the corresponding baseline statistic)` sets `needsRepeat: true` and
`meetsThreshold: false`. Confirm with a fresh immutable output from identical inputs:

```sh
zsh /absolute/path/to/fresh-output/fixture/run.zsh /absolute/path/to/fresh-output benchmark
```

Benchmark-only mode writes `BENCHMARK-PASS`, never the full `PASS`. Confirmed regression blocks
delivery. PASS checks behavior and sample completeness; it does not override the timing gate
or constitute real WeChat/Spotlight acceptance. Twenty warm samples are not a p99 guarantee.

The runner claims `active/` before preflight; existing ownership/completion prevents reuse.
Permission checks request no dialogs and stop before windows open if missing. Original foreground
PID/path is saved before either helper opens. Setup uses cooperative activation and verifies
actual foreground/key-window state. Helpers restore the validated original app where possible
and quit on completion or their 180-second lifetime limit. Cleanup first waits for normal exit,
then force-terminates only remaining helpers matching this run's exact PID, bundle ID and path.
Signals use the same cleanup path. PASS markers require report validation and verified cleanup.

Retain `inputs.json`, `run-mode.json`, per-block `*-results.json`, `receipts.jsonl`,
`host-receipts.jsonl`, `performance.json`, any precondition failure and `cleanup.json`. Use the
saved runner/report with matching helpers. Historical build-28 artifacts use their own protocol.
Bundles use `local.bettergestures.focus29.{host,receiver,baseline,candidate}` and are never
installed in Applications. Retirement targets only these exact fixture bundles/registrations.

`make test-tools` uses inert compiler/signer/app substitutes. It covers immutable inputs, build-28
source inclusion, ownership, ABBA warm-up counts, benchmark-only scope, report failure, signals
and cleanup. Report tests reject fake noValue premises, wrong shortcut flags/recipients, invalid
outcome classification, and verify timing gates. They open no real apps and generate no input.
They also run as part of `make test-packaging`.
