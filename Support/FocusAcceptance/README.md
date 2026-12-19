# Window targeting and shortcut delivery

This fixture checks which AppKit window receives a keyboard shortcut. The sender passes
a shortcut and a point to `ShortcutSender.capture` after gesture recognition.
A separate Receiver process records events. It consumes the test shortcuts, so the
[close and return fixture](../RestoreCloseAcceptance/README.md) and the
[Finder trial](../QuickLookAcceptance/README.md) cover actual window closure.

## Build from a full Git clone

Use a Mac with Xcode, Ruby and an Apple Development signing identity. Run the following
commands from the repository root in the same shell. Compilation signs four helpers
and opens no windows. The builder accepts `SIGN_IDENTITY` as a signing override.
The candidate includes local edits in the working tree.

The default baseline is build 31 at
`81af6f9677eec061e9a7d8a78a90bdef77f52f2c`. It requires Git history.
A source ZIP or a shallow checkout missing that revision cannot build the comparison.

```sh
mkdir -p build.noindex/validation &&
focus_root=$(mktemp -d "$PWD/build.noindex/validation/focus.XXXXXXXX") &&
focus_package="$focus_root/controlled" &&
ruby Support/FocusAcceptance/build.rb "$focus_package"
```

The [builder](build.rb) creates a new output directory, snapshots the fixture and both
source sets, and records digests in `inputs.json`. A failed build preserves diagnostics.
Use a new directory on retry. To inspect the planned trial order without launching helpers, run

```sh
ruby "${focus_package:?Build the package first}/fixture/protocol.rb" "$focus_package/inputs.json" full
```

The [protocol](protocol.rb) also pins Git baselines 33 through 36. To use one, pass its
number after the output directory to `build.rb` and replace `full` in the preview and
desktop commands with `benchmark` or `benchmark-reverse`. Builds 31 and 33 use a
historical adapter and event shim. Later baselines and the candidate compile the
routing code with [restricted event delivery](../Acceptance/FixtureRoutingPlatform.swift).

## Run the desktop trial

> [!WARNING]
> The next command opens Host and Receiver, changes the foreground app and sends
> tagged key events to Receiver. Use an idle desktop where you can run input tests.
> Release modifiers and turn off Caps Lock. Run only one fixture at a time.

The runner verifies its saved scripts, helper signatures and executable hashes.
Both senders check Accessibility and event-posting permission without prompting.
The sender verifies the recipient PID, bundle path and target window before posting.
The fixture rejects global posts and leaves the physical pointer in place.

```sh
zsh "${focus_package:?Build the package first}/fixture/run.zsh" "$focus_package" full
```

A successful keyboard delivery requires Command-down, the main key down and up, and
Command-up in order, with the correct sender, recipient and modifier flags. Both
main-key events must reach the expected window. A tagged event in Host fails the trial.

## Functional matrix

In `full` mode, each version runs 17 cases three times before the benchmark.
The build 31 baseline rejects four cases that the candidate can safely target.
The optional archive baselines follow the candidate's expected results.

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

The `noValue` cases use an `NSApplication` subclass that returns nil for the
focused UI element. The sender independently checks for the raw `AXError.noValue`
on both system and application reads. It compares the focused window’s PID and
number to the Receiver's own key-window observation. A sheet must expose a focused
`AXSheet` identity. Missing evidence fails the trial.

In `noValue-host-panel`, a competing Host panel is key. Delivery requires Receiver
to be frontmost and to report the exact ordinary target as both its actual and AX
focused window. The target must also be standard, nonmodal and visible. Classification
uses the independent observations before dispatch. In `noValue-unlisted`, even a
successful empty list would invalidate the setup. The `windowListReads` counter
measures target enumeration in the router, excluding the fixture's own checks.

## Interpreting results

A `PASS` marker for `full` or `BENCHMARK-PASS` for a benchmark confirms the selected
cases, receipt ledgers, sample completeness and cleanup. Inspect `performance.json`
separately for timing regressions. The [report](report.rb) keeps each run's order intact.

- `full` runs 234 trials, including 132 timing observations. Each benchmark-only mode
  runs 132 observations across ordinary windows, panels and the missing-focus case.
- The forward order is baseline, candidate, candidate, baseline (ABBA). The reverse
  order is BAAB. For each path, the report excludes the first iteration of each block
  and measures 20 warm samples per version. With 20 samples, p99 equals the maximum.
- `stagesMS.startToReceiver` ends at the Receiver's key-down monitor.
  `firstKeyReceiptMS` includes the following event metadata reads. `dispatch` ends
  when the prepared action returns, which can include close observation. These times
  overlap. The default fixture excludes physical recognition, display updates,
  setup activation and file writes.
- The report flags a repeat when the median or p95 increases by more than
  `max(2 ms, 20% of baseline)` for a gated metric. Git baselines gate dispatch.
  The archive baselines also gate first key receipt and start-to-Receiver time.
  Repeat a flagged order with identical source inputs in a fresh package.

To compare a trial with a signed build, match the candidate routing hashes against
`inputs-after.sha256` from [build verification](../../docs/validation.md).
The Focus runner takes its own package as input and does not verify a full app.

## Historical experiments requiring local archives

A public clone contains the Git comparisons above. The original build 53 and 56–59
ZIPs were local captures and are excluded from Git. The archive modes are useful
only with the exact `build.noindex/validation/build-<number>/source-inputs.zip`
matching the SHA-256 in [protocol.rb](protocol.rb). A checkout of the same version
cannot replace those bytes.

The builder accepts the archive build number after the output directory. Use two
fresh packages with matching fixture and source digests for a paired comparison.

| Comparison | Forward run | Reverse run | Build options |
|---|---|---|---|
| Direct routing | `full` or `benchmark` | `benchmark-reverse` | 53 or 56–59 |
| Synthetic TipTap | `benchmark` | `benchmark-reverse` | 56–59 with `--pipeline` |
| Five gesture bindings | `interactions` | `interactions-reverse` | 56–59 with `--pipeline` |

[PipelineTrial](PipelineTrial.swift) checks synthetic touches, the recognizer,
dispatcher and history callback without a live trackpad listener. In pipeline mode,
`startToReceiver` starts at recognition. The `pipelineMS` fields include lift
processing, capture, queue, execution and lift-to-Receiver timing.

Interaction mode adds tagged mouse input and exercises ⌘W, ⌘T, ⌘[, ⌘] and Command-click
twice per round, plus a sibling-window activation case. Four blocks of 11 rounds yield
484 observations per order. The mouse adapter checks the original Command flag, click
count, location and tag before creating a window-specific AppKit event. These trials
measure directed input and exclude global mouse delivery, physical haptics and navigation.

Run the archived `report.rb --pair FORWARD_DIRECTORY REVERSE_DIRECTORY` with Ruby.
It checks both manifests, order, completion markers and ledgers. Exit status 0 means
both orders passed timing checks. Status 2 lists the requested repeats in
`repeatOrders`. Status 1 indicates an invalid or incomplete comparison.

## Cleanup and saved evidence

The runner claims `active/` before preflight. If preflight fails and releases the
lock before `done` exists, resolve the cause and retry. A remaining `active/` needs
investigation. After `done`, prepare a fresh package.

The helpers try to restore the original foreground app, exit on completion and
have a 180-second lifetime limit. Cleanup only force-terminates helpers matching
this run's PID, bundle ID and path. Inspect `cleanup.json`, the per-block results,
`receipts.jsonl`, `host-receipts.jsonl` and `performance.json` together. The package
can include the original foreground app path and process identifiers. Keep these
artifacts local. The helpers remain in the package, outside Applications.

The Focus portion of `make test-tools` exercises the builder, runner and report
with inert compiler, signing and app substitutes. It opens no desktop windows.
