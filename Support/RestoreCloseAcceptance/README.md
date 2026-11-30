# Close and return to the original window

The controlled Receiver has two AppKit windows. A tagged ⌘W queues a delayed responder-chain action using NSApplication's normal nil-target selection. If the app deactivates and AppKit has no key window, the Receiver uses its last observed key window to model an app which continues handling background commands. The window handling the action records its own ID before closing itself, closing its selected NSTabView tab, displaying a sheet, or deliberately ignoring the shortcut. The helper keeps servicing AX and setup requests during the delay. Host has two distinct windows, so a successful return identifies both the process and its key window. Third allows an independent application to take focus.

Build without opening desktop windows. Use a fresh directory under the project's ignored build area.

```sh
p="$PWD/build.noindex/validation/build-39/restore/new-run"
ruby Support/RestoreCloseAcceptance/build.rb "$p" production
```

With desktop access authorized, use the saved runner from that package. The bundle paths, identities and executable digests restrict event delivery to this run's controlled windows. The runner captures the original foreground app, opens the three helpers, and verifies their exit and the original foreground PID. Keep other GUI checks idle.

```sh
ruby "$p/source/Support/RestoreCloseAcceptance/run.rb" "$p" \
  unprotected same-window cross-window already same-tab cross-tab \
  cross-sheet same-ignore cross-ignore same-late cross-late fenced-late \
  user-switch origin-gone cross-profile rapid-cross failed-after-activation fenced-user-selected retained-close retained-last-window retained-order-out
```

The unprotected control intentionally selects the source window before the delayed responder action. It expects the source to close and the target to remain visible. This demonstrates a real application-level race in the controlled AppKit implementation. Other rows enter production ShortcutSender.capture after gesture recognition. Positive results require an independent window handler, the expected window or tab state and observed keyboard focus. An unresolved close checks the timeout and late handling separately. fenced-late attempts a second selection in the same process and delivers a separately tagged ⌘T to Third before the earlier handler runs.

The rapid-cross case recognizes a second close while the first target still owns focus, checks both window handlers, and checks the final key window in Host. The cross-profile case reproduces missing system and app AX focused-element values using the account-free Receiver. The sheet case dismisses its own test sheet after verifying the prompt result and checks whether the sibling can then receive ⌘T.

The retained-close and retained-last-window cases keep the closed NSWindow alive. Both independently check that Host is frontmost, A2 is key, and a marked unmodified key reaches A2's window handler. The retained-order-out case hides B2 while its close action is still queued, then checks that a new request cannot select B1 in the background process.

Review each case's result/error JSON and the separate per-process event ledgers. A complete matrix needs PASS and cleanup.json with no remaining helper PIDs. The manifest identifies the compiled source snapshots and the signed executables. Physical gestures and Finder/Safari outcomes are covered by separate acceptance runs.
