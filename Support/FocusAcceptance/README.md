# Controlled window-focus acceptance

This fixture compares the working-tree candidate with frozen build 53 or, by default,
build 31 (`81af6f9677eec061e9a7d8a78a90bdef77f52f2c`). It exercises each version's production `ShortcutSender.capture` through
window targeting and `postToPid` delivery, starting after recognition. It runs with a supplied
gesture mapping. Actual Finder Quick Look PDF/TXT behavior is checked separately.

Prepare a new run from the repository root. These commands compile and sign the helpers.

```sh
mkdir -p build.noindex/validation
run_root=$(mktemp -d "$PWD/build.noindex/validation/focus.XXXXXXXX")
prepared="$run_root/controlled"
ruby Support/FocusAcceptance/build.rb "$prepared"
```

Use a new output directory. The builder claims it atomically, snapshots every fixture file into
`fixture/` and both production revisions into `baseline/` and `candidate/` before compiling.
Both variants include their own `WindowFocus.swift`. The baseline GestureCore file list comes
from its Git revision. The builder selects the baseline using the same protocol bytes it saves
in the fixture. After signing, `inputs.json` records source, fixture and executable SHA-256 values.
Failed builds retain partial output and `build-error.txt`; retries use a fresh
output. Concurrent builders cannot mix sources.

For a direct comparison with build 53, prepare two independent packages before running either.
Both use the current fixture bindings and the same production source list for a given version.
Build 53 comes from `build.noindex/validation/build-53/source-inputs.zip`. The builder copies
that archive into each package and checks the pinned SHA-256 from `protocol.rb` before compiling.
The `baseline` and `productionArchiveSHA256` manifest fields contain this digest. Check that the
two packages have identical `variants` and `fixture` digests, and match the candidate source and
fixture inputs to the passing `make verify` manifest before comparing results.

```sh
ruby Support/FocusAcceptance/build.rb "$run_root/forward" 53
ruby Support/FocusAcceptance/build.rb "$run_root/reverse" 53
```

The fixture supplies a coordinate, restricts the resolved target to the expected window/PID,
counts actual production reads of the application's AXWindows attribute, and tags keyboard events
before posting to the validated Receiver bundle/PID. A rejected target or event fails its trial.
All global post endpoints reject input. Focus
resolution, activation, identity, deadlines and modifier handling use production code. There is
no direct-post probe bypassing these gates. The candidate compiles the production routing sources
byte-for-byte with the fixture's restricted system binding. The build 31 adapter and its original
haptic event type are used only to compile the pinned baseline.

Release keyboard modifiers before running. Each trial checks the physical and session modifiers,
records the non-key session bits, and verifies that the two Command transitions preserve them.
The main key events must still carry exactly Command.

After permission to open controlled windows and generate fixture input, use the saved runner:

```sh
zsh "$prepared/fixture/run.zsh" "$prepared"
```

For the two build 53 packages, run these sequentially in the authorized desktop session.

```sh
zsh "$run_root/forward/fixture/run.zsh" "$run_root/forward" full
zsh "$run_root/reverse/fixture/run.zsh" "$run_root/reverse" benchmark-reverse
```

Before opening windows, the runner verifies all four executable hashes, the actual and saved
runner scripts, the saved protocol and report, and the helper bundle signatures.

The run opens Host and Receiver, changes their focus, and leaves the physical pointer alone.
Leave keyboard/trackpad input idle. A held modifier or Caps Lock stops input generation. Both
apps record and swallow tagged events before any shortcut can close a window; any Host receipt
fails acceptance. Successful delivery requires Command-down, main-key down and up, Command-up, exact
device-independent modifier flags, the expected source/recipient PID, and both main-key events
in the precise target window.

Each matrix case runs three times on each version. Build 53 and the candidate follow the
same expectations, including delivery in all four cases below where build 31 refuses.
Both use the close outcome for pointer-targeted ⌘W and the ordinary sent outcome for ⌘T.

| Case | Independently established condition | Expected receipt |
|---|---|---|
| ordinary / empty / custom | Original ordinary-window responder variations | Complete shortcut to target |
| sibling | Same-process sibling initially key; target can become key | Send only after actual target focus |
| sheet | Sheet is pointer and keyboard target | Complete shortcut to sheet |
| panel | Receiver panel key while Host is foreground | Send; Host is foreground before, on every receipt, and after dispatch |
| noValue | System/app focused-element reads return exact `AXError.noValue`; ordinary target key | Complete shortcut to target |
| noValue-sibling | Same absence; sibling initially key; target can become key | Send only after actual target focus |
| noValue-blocked | Sibling key; target refuses key/main status | No events |
| noValue-sheet-parent | Sheet key; pointer on exposed mother-window area; mother refuses key/main | No events |
| noValue-panel-sibling | Same-process panel key; pointer on normal window; target refuses key/main | No events |
| noValue-panel / noValue-panel-t | Receiver's nonactivating panel is the key window while Host is foreground | Build 31 produces zero events. The candidate delivers ⌘W / ⌘T to the panel while Host stays foreground before dispatch, at each receipt and after dispatch |
| noValue-modal | Receiver is in an application-modal session, the AX window reports modal, and its number matches the hit and actual key window | Build 31 produces zero events. The candidate delivers ⌘W to the modal window |
| noValue-sheet | Attached sheet is the pointer and keyboard target and has its own AX window number | Build 31 produces zero events. The candidate delivers ⌘W to the sheet |
| noValue-host-panel | Host panel key while Receiver stays foreground | Classified from independent AX/key-window facts before dispatch |
| noValue-unlisted | Exact ordinary key window exposed by AXFocusedWindow while AXWindows is unavailable | Both builds deliver the complete chord with zero production window-list reads |

For noValue cases, a fixture `NSApplication` subclass returns nil from
`accessibilityApplicationFocusedUIElement`. This alone is **not** a successful reproduction:
Sender reads system-wide and app AX across processes and requires raw `AXError.noValue` for both.
Success plus nil or malformed output never qualifies. It verifies window owner/number and
strictly typed frontmost, role, subrole, modal and minimized metadata where available. Both sheet cases
require a valid focused `AXSheet` identity. Sheets need not provide ordinary-window
subrole/modal/minimized attributes. The ordinary/sibling
cases must agree with Receiver's independently reported actual key window. Unestablished
premises abort with evidence instead of PASS. System focused-application PID is recorded for
inspection, never used as a substitute for target identity.

For the competing Host panel, delivery is expected only if Receiver still reports the exact
target as both actual and AX focused window, is frontmost, and exposes valid standard,
nonmodal, nonminimized window metadata. Otherwise rejection is expected. Classification never
uses the candidate outcome. Host must receive no event either way. Both versions must deliver
the existing positive noValue cases to the exact target window. In the unlisted case, Receiver
returns nil for its accessibility window list. Sender reads AXWindows and AXFocusedWindow from
the separate process before dispatch. A successful list read, including an empty list, fails
the precondition. The production lookup counter excludes this independent observation.

ABBA blocks then run baseline, candidate, candidate, baseline. Each has one excluded first
iteration plus ten measured iterations on ordinary, panel and noValue. This gives **20 warm
samples per path per version**. Two first-iteration samples per path are listed separately.
Timings cover production capture through dispatch and monotonic first-main-key receipt. Setup activation,
artifact writes and receipt polling are outside the measured interval.

`performance.json` reports median and p95 for dispatch and first main-key receipt. The
build 53 comparison gates three metrics independently on each path. `startToReceiver` ends
on entry to the Receiver's key-down monitor. `firstKeyReceipt` includes the following
event metadata reads. `dispatch` ends when the prepared action returns. Older comparisons
retain the dispatch gate. An increase in any gated statistic above
`max(2 ms, 20% of the corresponding baseline statistic)` sets `needsRepeat: true` and
`meetsThreshold: false`. Confirm with a fresh immutable output from identical inputs:

```sh
zsh /absolute/path/to/fresh-output/fixture/run.zsh /absolute/path/to/fresh-output benchmark
```

Benchmark-only mode writes `BENCHMARK-PASS`, never the full `PASS`. Confirmed regression blocks
delivery. PASS checks behavior and sample completeness; it does not override the timing gate
or constitute real-app acceptance. Twenty warm samples are not a p99 guarantee.

The builder also accepts `33`, `34`, `35`, or `36` for timing comparisons only.
Run `benchmark` (ABBA) and a separately prepared package in `benchmark-reverse` order
(BAAB). Both exercise the same three routes and verify the independent event ledger.
The close path can continue observing the target after the key arrives. Use the first-key
receipt for delivery latency and elapsed dispatch time for the whole operation.

To preview the block order and trial IDs for a prepared package without starting the helpers, run `ruby "$prepared/fixture/protocol.rb" "$prepared/inputs.json" benchmark-reverse`.

Successful benchmark rows contain `stagesMS`. Both processes use the monotonic uptime clock. `captureCall` ends when the initial capture call returns; `targetResolved` measures from route entry until the original window has been locked and its stack checked. The second measurement includes the first. `targetToFirstPost` includes the fixture target guard, focus and permission checks, and event creation. `firstPostToMainPost` ends immediately before posting the main key. `mainPostToReceiver` ends on entry to the receiver's local event monitor, and `startToReceiver` covers that entire route. These intervals start after gesture recognition and end before any visual window animation.

The runner claims `active/` before preflight; existing ownership/completion prevents reuse.
Permission checks request no dialogs and stop before windows open if missing. Original foreground
PID/path is saved before either helper opens. Setup uses cooperative activation and verifies
actual foreground/key-window state. Helpers restore the validated original app where possible
and quit on completion or their 180-second lifetime limit. Cleanup first waits for normal exit,
then force-terminates only remaining helpers matching this run's exact PID, bundle ID and path.
Signals use the same cleanup path. Once both helpers have exited, the report compares the complete event ledger with the individual trial records. A PASS marker requires successful cleanup and a matching ledger.

Retain `inputs.json`, `run-mode.json`, per-block `*-results.json`, `receipts.jsonl`,
`host-receipts.jsonl`, `performance.json`, any precondition failure and `cleanup.json`. Use the
saved runner/report with matching helpers. Historical artifacts use their saved protocols.
The helper bundle IDs stay at `local.bettergestures.focus29.{host,receiver,baseline,candidate}`
to reuse their existing signing and Accessibility identities. They are never
installed in Applications. Retirement targets only these exact fixture bundles/registrations.

`make test-tools` uses inert compiler/signer/app substitutes. It covers immutable inputs, build-31
source inclusion, ownership, ABBA warm-up counts, benchmark-only scope, report failure, signals
and cleanup. The report checks the complete event ledger, negative cases, OS attribute premises,
lookup counts, exact shortcut receipts and dispatch timing thresholds. The tool tests open no
real apps and generate no input.
They also run as part of `make test-packaging`.
