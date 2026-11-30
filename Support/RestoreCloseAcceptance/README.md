# Close and return to the original window

The controlled Receiver has two AppKit windows. A tagged ⌘W queues a delayed responder-chain action using NSApplication's normal nil-target selection. If the app deactivates and AppKit has no key window, the Receiver uses its last observed key window to model an app which continues handling background commands. The window handling the action records its own ID before closing itself, closing its selected NSTabView tab, displaying a sheet, or deliberately ignoring the shortcut. The helper keeps servicing AX and setup requests during the delay. Host has two distinct windows, so a successful return identifies both the process and its key window. Third allows an independent application to take focus.

Build without opening desktop windows. Use a fresh directory under the project's ignored build area.

```sh
p="$PWD/build.noindex/validation/build-40/restore/new-run"
ruby Support/RestoreCloseAcceptance/build.rb "$p" production
```

With desktop access authorized, use the saved runner from that package. The bundle paths, identities and executable digests restrict event delivery to this run's controlled windows. The runner captures the original foreground app, opens the three helpers, and verifies their exit and the original foreground PID. Keep other GUI checks idle.

```sh
ruby "$p/source/Support/RestoreCloseAcceptance/run.rb" "$p" \
  same-window cross-window already same-tab cross-tab cross-sheet \
  same-ignore cross-ignore same-late cross-late user-switch origin-gone \
  cross-profile rapid-cross failed-after-activation retained-close retained-last-window
```

For separate build 39 historical runs, use build mode `baseline39`. The obsolete `fenced-late`, `fenced-user-selected` and `retained-order-out` results describe its former pending-close policy. The separate `unprotected` control intentionally selects the source window before the delayed responder action. It expects the source to close and the target to remain visible. This demonstrates a real application-level race in the controlled AppKit implementation. Other rows enter production ShortcutSender.capture after gesture recognition. Positive results require an independent window handler, the expected window or tab state and observed keyboard focus. An unresolved close checks the timeout and late handling separately. fenced-late attempts a second selection in the same process and delivers a separately tagged ⌘T to Third before the earlier handler runs.

The rapid-cross case recognizes a second close while the first target still owns focus, checks both window handlers, and checks the final key window in Host. The cross-profile case reproduces missing system and app AX focused-element values using the account-free Receiver. The sheet case dismisses its own test sheet after verifying the prompt result and checks whether the sibling can then receive ⌘T.

The retained-close and retained-last-window cases keep the closed NSWindow alive. Both independently check that Host is frontmost, A2 is key, and a marked unmodified key reaches A2's window handler. The retained-order-out case hides B2 while its close action is still queued, then checks that a new request cannot select B1 in the background process.

Review each case's result/error JSON and the separate per-process event ledgers. A complete matrix needs PASS and cleanup.json with no remaining helper PIDs. The manifest identifies the compiled source snapshots and the signed executables. Physical gestures and Finder/Safari outcomes are covered by separate acceptance runs.

## Repeated native window delivery

Build mode `baseline39` compiles the historical production router from the installed 39 revision using the same signed sample apps. Build mode `production` compiles the checked-out router.

```sh
p="$PWD/build.noindex/validation/build-40/session/new-run"
ruby Support/RestoreCloseAcceptance/build.rb "$p" production
ruby "$p/source/Support/RestoreCloseAcceptance/run.rb" "$p" \
  session-reopen session-replace session-release session-ignore session-delayed-window
```

One sender PID and one target application PID remain alive throughout each sequence. The candidate sends the marked chord through the production capture path. The receiving application passes it to normal AppKit event dispatch. The independently selected NSWindow records its own window number in performKeyEquivalent, then implements its application-defined response.

The first three scenarios close three actual windows in succession while retaining the same window number across reopen, replacing it with a new number while retaining the prior object, or fully releasing each previous window. Host A2 receives a real AppKit click and ordinary character between gestures, with independent first-responder and edited text checks. The fourth ignores one W in its actual window handler and handles the next by closing that window. The fifth sends two W gestures to two different siblings before the first window's deferred action has executed. Later actions belong to the actual receiving windows. The original sibling stays open. Each result separates posted edges, the true window-level handler and the application's later close action.

The earlier delayed nil-target responder scenarios are historical routing stress controls. An application may receive W in its target and subsequently choose a different first responder when performing a delayed action. Report that behavior separately from window delivery. The physical Messages/ChatGPT session is a separate check using the actual signed candidate.
