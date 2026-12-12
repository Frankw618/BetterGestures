# Controlled window-focus acceptance

The default fixture supplies a shortcut and a coordinate to `ShortcutSender.capture` after gesture
recognition. The optional pipeline benchmarks start with synthetic touches. Both check the exact AppKit window that receives the event and measure delivery
time. Use the [close and return fixture](../RestoreCloseAcceptance/README.md) for actual
close behavior and the [Finder trial](../QuickLookAcceptance/README.md) for Quick Look.

**Build 56 coverage.** The local verification record
for `df566b4` covers signed startup and five binding cases in the close and return fixture.
The Focus builder, runner and report passed their offline tests.
The original controlled comparison
used builds 53 and 54. The [engineering follow-up](../../docs/architecture-backlog.md)
tracks separate build 56 measurements and their scope.
Evidence under `build.noindex/` is local and excluded from Git.

## Choose a baseline and compile

Run **one** of the following examples from the repository root. Keep the shell open for
the corresponding desktop commands. Building signs the helpers without launching them.
The builder uses an Apple Development identity by default and accepts `SIGN_IDENTITY`.
The candidate always comes from the working tree, including uncommitted changes.

| Baseline | Required local input | Supported modes |
|---|---|---|
| 31 (default) | Git commit `81af6f9677eec061e9a7d8a78a90bdef77f52f2c` | `full`, `benchmark`, `benchmark-reverse` |
| 33, 34, 35, 36 | Corresponding Git commit pinned in [protocol.rb](protocol.rb) | `benchmark`, `benchmark-reverse` |
| 53 | Local `build.noindex/validation/build-53/source-inputs.zip` | `full`, `benchmark`, `benchmark-reverse` |
| 56 | Local `build.noindex/validation/build-56/source-inputs.zip` | Full matrix, benchmarks and interactions |
| 57 | Local `build.noindex/validation/build-57/source-inputs.zip` | Full matrix, benchmarks and interactions |
| 58 | Local `build.noindex/validation/build-58/source-inputs.zip` | Full matrix, benchmarks and interactions |
| 59 | Local `build.noindex/validation/build-59/source-inputs.zip` | Full matrix, benchmarks and interactions |

### Pipeline comparison

For builds 56, 57, 58 and 59, append `--pipeline` to **both** build commands to include the
recognizer, TouchPipeline, dispatcher, history callback and normal logging policy. For example
`ruby Support/FocusAcceptance/build.rb "$pair_root/forward" 59 --pipeline`. Prepare a fresh
reverse package the same way. Use a matching pair of benchmark or interaction modes below. Keep the full matrix in
separate default packages. A pair must use a single measurement mode.

[PipelineTrial](PipelineTrial.swift) supplies two resting contacts, a left tap and a lift.
It requires exactly one capture and a pending-to-terminal transition in one history row.
Only the input value declarations are extracted from InputFilter. No event tap, trackpad listener,
global event sink, user configuration or haptic feedback is used. The same restricted
platform and independent Receiver ledger checks apply to both variants.

The `pipelineMS` fields include processing of the lift, capture, queue, execution and
lift-to-Receiver time. In this mode `startToReceiver` starts at recognition, `elapsedMS`
ends at the terminal history callback and `firstKeyReceiptMS` includes the lift. Logging
is asynchronous and may finish afterwards. The times overlap. Do not add them together.
P99 is descriptive and equals the maximum for a 20-sample group.

For the default comparison with build 31, prepare one package.

```sh
mkdir -p build.noindex/validation &&
focus_root=$(mktemp -d "$PWD/build.noindex/validation/focus.XXXXXXXX") &&
focus_package="$focus_root/controlled" &&
ruby Support/FocusAcceptance/build.rb "$focus_package"
```

For the installed build 59 reference, prepare two packages for the two benchmark orders.
Set `baseline` to 53, 56, 57 or 58 for an earlier direct routing comparison.
Each archive has its own routing source list. A fresh Git clone needs
the original ZIP at the path above. The builder copies it into each package and checks
its pinned SHA-256 before reading the source list. Missing or mismatched archives stop
the build. The `baseline` and `productionArchiveSHA256` fields both record this digest.

```sh
mkdir -p build.noindex/validation &&
baseline=59 &&
pair_root=$(mktemp -d "$PWD/build.noindex/validation/focus-pair.XXXXXXXX") &&
ruby Support/FocusAcceptance/build.rb "$pair_root/forward" "$baseline" &&
ruby Support/FocusAcceptance/build.rb "$pair_root/reverse" "$baseline"
```

Each builder claims a fresh output directory, snapshots `fixture/`, `baseline/` and
`candidate/` before compilation, then writes `inputs.json` with source, fixture and executable
hashes. Failed builds retain partial output and diagnostics. Use a new directory for a retry.
Builds 31 and 33 use the historical adapter and event shim. Later baselines and the candidate
compile their routing sources unchanged with the restricted `FixtureRoutingPlatform.swift`.

Before comparing the two benchmark orders, check that their `inputs.json` files have
identical `variants` and `fixture` digests. To associate a result with a signed app,
match candidate routing hashes against its `inputs-after.sha256` from
`make verify-build` or `make verify`. Record any later instrumentation and documentation
changes separately. Only claim identical fixtures when those hashes also match. The fixture keys are filenames. Look up
`routing_source.rb` and `FixtureRoutingPlatform.swift` under `Support/Acceptance/`
and the remaining files under `Support/FocusAcceptance/`.
The Focus runner checks the helper package directly and takes no app verification directory.
Only [full verification](../../README.md#signed-startup-check) launches the signed app.

## Run with desktop permission

Get authorization to open Host and Receiver, change focus and send tagged keyboard events and, for interactions, tagged mouse events.
Keep the desktop idle. The sender verifies the target window and Receiver PID and bundle
path before directing input to that process. A rejected target or post fails the trial.
The fixture rejects global posts and leaves the physical pointer in place.

Release keyboard modifiers before running. Each trial checks the physical and session modifiers,
records the non-key session bits, and verifies that the two Command transitions preserve them.
The main key events must still carry exactly Command.

For the build 31 package, use its saved runner.

```sh
zsh "${focus_package:?Prepare the build 31 package first}/fixture/run.zsh" "$focus_package" full
```

For the two archive-based packages, run these sequentially in the authorized desktop session.

```sh
zsh "${pair_root:?Prepare the two packages first}/forward/fixture/run.zsh" "$pair_root/forward" full &&
zsh "$pair_root/reverse/fixture/run.zsh" "$pair_root/reverse" benchmark-reverse
```

### Five gesture interactions

Prepare two new packages with `--pipeline`. For the original three-path TipTap
comparison use `benchmark` and `benchmark-reverse`. For the five bindings run the
following two commands in the authorized desktop session. A completed package
cannot be reused.

```sh
zsh "${pair_root:?Build two pipeline packages}/forward/fixture/run.zsh" "$pair_root/forward" interactions &&
zsh "$pair_root/reverse/fixture/run.zsh" "$pair_root/reverse" interactions-reverse
```

Each of four sender processes starts one pipeline with five fixed actions,
one unrelated exclusion and a 100 ms resting-finger threshold. Both versions have
the same 100 ms interval after the fixture activates. There are 11 rounds per process. Each round exercises ⌘W, ⌘T,
⌘[, ⌘] and Command-click twice on the same receiver window. Each TipTap pair
keeps the same anchors. The last gesture in every round sends ⌘] to a window
while a sibling initially owns the keyboard. Before that lift the receiver
confirms the same key window twice, then the sender compares fresh AppKit
and AX observations. Setup is outside the measured interval. If the window
changes during setup, the trial stops before any shortcut is sent.
A new pair starts at least 330 ms
after the previous onset. Repeats are scheduled 160 ms after the first onset.
The ledger checks actual start times, receiver monitor entry, the input sequence
and the complete history transition. Each order produces 484 observations.
Only the first close in each process is a process-first sample. The other
first-round observations are warmups. Report both separately from warm timings.

Mouse trials validate the original command flag, count, tag and captured point
before adapting each edge to a window-numbered AppKit event for the verified
Receiver PID. Neither the live global sink nor the physical pointer is used.
The receiver must report down then up in the exact expected window. For clicks
the primary event is mouse-down, `targetResolved` ends at the adapter after the
final hit check, and `firstKeyReceiptMS` measures lift to its monitor entry.
These samples do not time macOS global mouse delivery. Neither mode measures
drawing, browser navigation or a physical haptic pulse.

After both orders, revalidate the completed runs and print one JSON report.

```sh
ruby "$pair_root/forward/fixture/report.rb" --pair "$pair_root/forward" "$pair_root/reverse"
```

This checks the pinned baseline, matching source and fixture digests in both manifests,
the local report and protocol hashes, run order, completion markers and original receipt
ledgers. The output retains both source lists. The pair report does not reread source ZIPs. Exit status 0 means both
orders passed their timing gates. Status 2 lists the orders requiring a fresh measurement
in `repeatOrders`. An invalid or incomplete comparison fails with status 1. The two orders
stay separate. This command accepts builds 53, 56, 57, 58 and 59 as baselines. It does not infer
a candidate version from the checkout. Compare its source hashes with the intended archive.

Before opening windows, the runner verifies all four executable hashes, the actual and saved
runner scripts, the saved protocol and report, and the helper bundle signatures. Both the runner
and the offline report check that a frozen baseline matches the recorded archive digest and
that the requested mode is supported by the package.

A held modifier or Caps Lock stops input generation. Both
apps record and swallow tagged events before any shortcut can close a window. Any Host receipt
fails acceptance. Successful delivery requires Command-down, main-key down and up, Command-up, exact
device-independent modifier flags, the expected source/recipient PID, and both main-key events
in the precise target window.

## Functional matrix

Each of the 17 cases runs three times on each version. The archive builds and the candidate follow the
same expectations, including delivery in all four cases below where build 31 refuses.
Both use the close outcome for pointer-targeted ⌘W and the ordinary sent outcome for ⌘T.

| Case | Independently established condition | Expected receipt |
|---|---|---|
| ordinary / empty / custom | Original ordinary-window responder variations | Complete shortcut to target |
| sibling | The sibling named by setup is still the key window in both AppKit and AX immediately before the trial | Send only after actual target focus. An already-focused outcome invalidates the trial |
| sheet | Sheet is pointer and keyboard target | Complete shortcut to sheet |
| panel | Receiver panel key while Host is foreground | Deliver while Host stays foreground before, during and after dispatch |
| noValue | System and app focused-element reads return `AXError.noValue` while the ordinary target is key | Complete shortcut to target |
| noValue-sibling | Same absence with a sibling initially key and a target that can become key | Send only after actual target focus |
| noValue-blocked | A sibling is key and the target refuses key/main status | No events |
| noValue-sheet-parent | A sheet is key and the pointer is on its exposed parent, which refuses key/main status | No events |
| noValue-panel-sibling | A same-process panel is key and the normal window under the pointer refuses key/main status | No events |
| noValue-panel / noValue-panel-t | Receiver's nonactivating panel is the key window while Host is foreground | Build 31 produces zero events. The candidate delivers ⌘W / ⌘T to the panel while Host stays foreground before dispatch, at each receipt and after dispatch |
| noValue-modal | Receiver is in an application-modal session, the AX window reports modal, and its number matches the hit and actual key window | Build 31 produces zero events. The candidate delivers ⌘W to the modal window |
| noValue-sheet | Attached sheet is the pointer and keyboard target and has its own AX window number | Build 31 produces zero events. The candidate delivers ⌘W to the sheet |
| noValue-host-panel | Host panel key while Receiver stays foreground | Classified from independent AX/key-window facts before dispatch |
| noValue-unlisted | Exact ordinary key window exposed by AXFocusedWindow while AXWindows is unavailable | Both builds deliver the complete chord with `windowListReads == 0` |

For noValue cases, a fixture `NSApplication` subclass returns nil from
`accessibilityApplicationFocusedUIElement`. The sender independently reads system-wide
and app AX across processes and requires raw `AXError.noValue` for both.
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
the precondition. `windowListReads` counts target-surface enumeration in the router.
The independent fixture observation and separate window-list reads during close observation
are outside that counter.

## Timing and interpretation

The `full` mode runs the matrix and ABBA for 234 trials. The two benchmark-only modes
run 132 trials each. ABBA runs baseline, candidate, candidate, baseline. BAAB reverses
the roles. Each block has one excluded first iteration plus ten measured iterations
on ordinary, panel and noValue. This gives **20 warm
samples per path per version**. Two first-iteration samples per path are listed separately.
Timings cover production capture through dispatch and monotonic first-main-key receipt.
Setup activation, sender result writes and receipt polling are outside the measured interval.

`performance.json` reports median and p95 for dispatch and first main-key receipt. The
archive-based comparison gates three metrics independently on each path. `startToReceiver` ends
on entry to the Receiver's key-down monitor. `firstKeyReceipt` includes the following
event metadata reads. `dispatch` ends when the prepared action returns. Older comparisons
retain the dispatch gate. An increase in any gated statistic above
`max(2 ms, 20% of the corresponding baseline statistic)` sets `needsRepeat: true` and
`meetsThreshold: false`. For any archive, confirm in an authorized desktop session with a new package from identical inputs
and the same benchmark order. For a BAAB repeat, use `benchmark-reverse` on the last line.

```sh
mkdir -p build.noindex/validation &&
repeat_root=$(mktemp -d "$PWD/build.noindex/validation/focus-repeat.XXXXXXXX") &&
repeat_package="$repeat_root/controlled" &&
ruby Support/FocusAcceptance/build.rb "$repeat_package" "${baseline:?Choose 53, 56, 57, 58 or 59}" &&
zsh "$repeat_package/fixture/run.zsh" "$repeat_package" benchmark
```

The runner writes `PASS` for `full` and `BENCHMARK-PASS` for benchmark-only runs.
These markers cover the requested cases, receipt checks, sample completeness and cleanup.
Review `performance.json` separately. A confirmed regression blocks delivery.
Twenty warm samples provide limited information about the slowest events.

For a timing-only baseline, substitute its build number in the two preparation
commands above and use `benchmark` for the forward package. The close path can keep observing
the target after the key arrives. Use `startToReceiver` for delivery latency and
`dispatch` for the whole operation.

To preview block order and starting trial IDs without launching helpers, run
`ruby "$pair_root/reverse/fixture/protocol.rb" "$pair_root/reverse/inputs.json" benchmark-reverse`
after preparing the pair.

Successful benchmark rows contain `stagesMS`. Both processes use the monotonic uptime clock.
`captureCall` ends when the initial capture call returns. `targetResolved` includes
`captureCall` and ends at entry to the final `Probe.permits` check, after any toolbar
lookup. `targetToFirstPost` includes the fixture target guard, focus and permission checks
and event creation. `firstPostToMainPost` ends immediately before posting the main key.
`mainPostToReceiver` ends on entry to the receiver's local event monitor.
`startToReceiver` covers that entire route from capture. These measurements exclude
gesture recognition and do not measure visual completion.

## Cleanup and saved evidence

The runner claims `active/` before preflight. Missing permissions stop the run before
windows open, without requesting permission dialogs. A preflight failure that releases
`active/` and leaves no `done` marker allows a retry. Once `done` exists, prepare a fresh
package. A cleanup failure leaves `active/` for investigation. Original foreground
PID/path is saved before either helper opens. Setup uses cooperative activation and verifies
actual foreground/key-window state. Helpers restore the validated original app where possible
and quit on completion or their 180-second lifetime limit. Cleanup first waits for normal exit,
then force-terminates only remaining helpers matching this run's exact PID, bundle ID and path.
Signals use the same cleanup path. Once both helpers have exited, the report compares the complete event ledger with the individual trial records. A PASS marker requires successful cleanup and a matching ledger.

Retain `inputs.json`, `run-mode.json`, per-block `*-results.json`, `receipts.jsonl`,
`host-receipts.jsonl`, `performance.json`, any precondition failure and `cleanup.json`. Use the
saved runner and report with matching helpers. Historical evidence belongs to its saved
protocol and source snapshots. A package built from the current HEAD is a new comparison.
The helper bundle IDs stay at `local.bettergestures.focus29.{host,receiver,baseline,candidate}`
to reuse their existing signing and Accessibility identities. They are never
installed in Applications. Archiving helpers and retiring registrations are separate
maintenance steps. The runner leaves the compiled helpers in their package.

The Focus tests in `make test-tools` use inert compiler, signer and app substitutes.
They cover pinned Git and archive inputs, ownership, both benchmark orders, warm-up
counts, performance gates, report failures, signals and cleanup. They also run as part
of `make test-packaging` and open no desktop windows.
