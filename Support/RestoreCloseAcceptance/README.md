# Close and return to the original window

This fixture checks which AppKit window receives a shortcut, what the application does with it, and where keyboard focus ends up. The `production` sender starts at `ShortcutSender.capture` with a supplied gesture action and pointer coordinate. It compiles the checked-out [routing sources](../Acceptance/routing_source.rb) with a [restricted event platform](../Acceptance/FixtureRoutingPlatform.swift). Physical gesture recognition, the installed listener and real application behavior need separate checks.

Host has two windows so the test can identify the original key window, usually A2. Receiver creates two to four windows depending on the case. Third can take focus independently. Host, Receiver and Third stay open across the selected cases. The runner starts a separate sender process for each case.

## Prepare a run

From the project root in zsh, choose an unused output directory. The [builder](build.rb) uses Xcode command-line tools and an Apple Development signing identity. It creates the output directory, snapshots the sources under `source/`, signs four helper apps and writes `inputs.json` with source and executable SHA-256 digests. Compilation opens no windows.

```zsh
mkdir -p build.noindex/validation &&
  restore_root=$(mktemp -d "$PWD/build.noindex/validation/restore.XXXXXXXX") &&
  p="$restore_root/package" &&
  ruby Support/RestoreCloseAcceptance/build.rb "$p" production
```

> [!WARNING]
> The desktop trial opens controlled windows, changes focus and sends input. Use an idle
> session where you can test input. Release modifiers and turn off Caps Lock. Run one
> desktop fixture at a time. Several helper bundle IDs are shared with
> [FocusAcceptance](../FocusAcceptance/README.md).

Keep the same zsh session open for the following steps. CandidateSender checks
Accessibility and event-posting permission without prompting.

## Select the cases before launching

This list selects **40 production cases** using process-directed or in-app input. It includes five per-gesture binding checks. Before launching any helper the runner rejects duplicate names and restricts the `unprotected` control to a standalone prototype run.

```zsh
cases=(
  same-window cross-window already same-tab cross-tab cross-sheet
  same-ignore cross-ignore same-late cross-late user-switch origin-gone
  cross-profile rapid-cross failed-after-activation retained-close retained-last-window
  cross-withdrawing cross-withdrawing-sheet cross-withdrawing-takeover
  session-reopen session-replace session-release session-ignore session-delayed-window
  native-tab-chain native-tab-three native-tab-round-trip native-tab-sibling-round-trip
  native-tab-ambiguous native-tab-manual-close native-tab-presentation-change overlapping-windows
  during-input-round-trip during-input-late-close
  binding-same-off binding-same-on binding-cross-off binding-cross-on binding-shift-w
)
```

**Two additional cases require explicit authorization for session-level typing.** Both `during-input-key` and `during-input-click` post a final unmodified **x** through the session event tap after checking the exact Host editor. The character follows live keyboard focus. A focus change during posting could send it to another app. Only with that authorization, run `cases+=(during-input-key during-input-click)` in the same shell before launching to select all 42 cases.

For a narrower check, replace the array with the desired subset. For example, the five repeated-delivery cases use `cases=(session-reopen session-replace session-release session-ignore session-delayed-window)`.

## Run and verify

Use the [runner](run.rb) saved in the prepared package. Pass the complete selection in one invocation.

```zsh
ruby "${p:?Prepare the package first}/source/Support/RestoreCloseAcceptance/run.rb" "$p" "${cases[@]}" &&
  diff -u <(printf '%s\n' "${cases[@]}") "$p/PASS"
```

The runner checks its digest, the four executable digests and the helper signatures. The sender records the original foreground app in `original.json`. It checks helper identities and bundle paths during the trials. The runner allows six seconds for each helper to report its initial state and 15 seconds per scenario. Host, Receiver and Third each have a 180-second lifetime.

- `running/` identifies the current invocation. A failed preflight before helper launch can be retried in the same directory after resolving the cause. Leave another invocation's marker alone.
- Once preparation succeeds and the launch phase starts, the runner writes `done` during cleanup, including after a failed trial. This signals the helpers to exit. Use a fresh build directory for the next run.
- `PASS` lists only the requested cases and is written after successful trials and cleanup. Compare it with the intended selection. Check `cleanup.json` for an empty `remainingPIDs` and `frontAfter` equal to `original.pid`. This checks the original foreground process. Individual window checks use the fixture's own receipts.
- Inspect each `<case>-result.json` for `passed: true` and compare its recipients with the per-process `*-events.jsonl` ledgers. On failure inspect `<case>-error.json` and runner output. A killed sender can time out before writing JSON.

The [runner tests](../../Tests/RestoreCloseAcceptance/runner-tests.rb) in `make test-tools` exercise preflight failures with inert files. The desktop trials above are separate.

## What the cases verify

### Delivery and close outcomes

[Receiver](Receiver.m) records each tagged chord. The native window cases record the actual recipient in `performKeyEquivalent` and keep that recipient for delayed work. The delayed responder-chain controls resolve a nil target when the action executes. If resolution fails after deactivation with no key window, the helper can use the last visible key window. This models an application choosing a different recipient after delivery.

- `same-window` and `cross-window` check the return to the original window. `already` starts with the target focused. `retained-close` and `retained-last-window` keep the closed NSWindow alive and check that a marked key reaches Host A2.
- With the current policy, `same-tab`, `cross-tab`, `same-ignore` and `cross-ignore` leave the target window focused and verify a marked key there. The tab cases use an NSTabView inside one window. `same-late` and `cross-late` verify that the target still has focus at the end of the observation period and closes later.
- `cross-profile` exercises missing system and app AX focused-element values with an available focused window. `cross-sheet` checks the save prompt, dismisses it and checks that a sibling can receive ⌘T.
- `rapid-cross` closes a second target in another process while the first target owns focus. The second gesture uses the first target as its origin. `user-switch` and `origin-gone` cover user takeover and an unavailable origin. `failed-after-activation` simulates a Command-state change and expects zero posted events and a verified return.
- In `cross-withdrawing`, Receiver selects B1 and temporarily omits B2 from AX while WindowServer still shows B2. The test checks that B2 alone closes and Host A2 receives a marked key. The `-sheet` and `-takeover` variants hold the transition open until the trial observes the disagreement, then check the save sheet or Third's selected window beyond the close deadline.

### Native tabs and repeated delivery

[PersistentTrial.swift](PersistentTrial.swift) checks actual AppKit tab-group membership and distinct NSWindow numbers. `native-tab-chain` and `native-tab-three` follow the surviving member after each close. The last close returns to Host when the group has continuously held focus. `native-tab-presentation-change` changes the survivor's frame and title while preserving its identity and keyboard focus.

`native-tab-round-trip` and `native-tab-sibling-round-trip` switch to Third or an independent Receiver window and back. `native-tab-ambiguous` introduces an independent hidden window matching the inactive tab's geometry. All three prevent reuse of an unproven return target. In `native-tab-manual-close` the app closes the survivor itself. A fresh gesture uses the current sibling's focus. `overlapping-windows` checks that two visible independent windows with identical frames still permit a return to Host.

Each `session-*` sequence keeps one sender PID and one Receiver PID. `session-reopen`, `session-replace` and `session-release` close a target three times, respectively reusing its window number, replacing the window while keeping the old object, or releasing each previous window. Host A2 receives a local click and a process-directed character between gestures. Under the current policy, `session-ignore` edits Receiver after the first ignored ⌘W and returns to Host A2 after the second closes the window. The historical build 39 trial edits Host instead. `session-delayed-window` sends two chords to different siblings before the first deferred action executes and checks that the original sibling survives.

### Intervening input and per-gesture bindings

[DuringCloseInputTrial.swift](DuringCloseInputTrial.swift) checks a tagged key or click in Receiver's editor and a corresponding input-counter change within 200 ms of ⌘W. If the physical counter stays unchanged, the fixture increments its own counter once after observing the receipt. Results include physical and effective counts. The round-trip and late-close cases check that a subsequent close cannot reclaim an obsolete origin. The two session-typing cases additionally verify an edit in Host after the second close.

[BindingWindowTrial.swift](BindingWindowTrial.swift) starts with different key and pointer windows. Unchecked ⌘W goes to the verified foreground fixture PID, letting AppKit choose its key window. Checked ⌘T and checked ⇧⌘W go to the pointer target. Each binding case expects one window handler, the correct chord and an ordinary sent outcome. The helper consumes the shortcut without performing an application action.

## Historical comparisons

Choose a build mode in place of `production` and select compatible cases before running.

| Mode | Inputs and scope |
| --- | --- |
| `production` | Current routing sources. Only this mode supports the five `binding-*` cases. |
| `baseline39` | Pinned Git revision `cf6eeea4526c46ef5cfd277beba8e929eafa2036`. Only this mode accepts `fenced-late`, `fenced-user-selected` and `retained-order-out` for the retired pending-close policy. |
| `baseline43` | Local build 43 source archive with the current trial assertions. |
| `baseline44` | Local build 44 source archive. The builder routes one counter read in a separate copy of the close environment through the fixture and records both checksums. Only this mode and `production` support `during-input-*`. |
| `prototype` | Use only `unprotected`. The control deliberately reselects the source before a delayed action and expects the source to close. |

A full Git clone includes the revision required for `baseline39`. The original builds 43 and 44 used local source archives excluded from Git. These two modes require `build.noindex/validation/build-<number>/source-inputs.zip` with the exact SHA-256 pinned in the builder. Use `production` for the current implementation. The 42-case production selection excludes the three retired cases and the `unprotected` control.

Keep raw logs and manifests local. They can include the original foreground application path and process identifiers.
