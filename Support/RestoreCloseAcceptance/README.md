# Close and return to the original window

The controlled Receiver has two AppKit windows. A tagged ⌘W queues a delayed responder-chain action using NSApplication's normal nil-target selection. If the app deactivates and AppKit has no key window, the Receiver uses its last observed key window to model an app which continues handling background commands. The window handling the action records its own ID before closing itself, closing its selected NSTabView tab, displaying a sheet, or deliberately ignoring the shortcut. The helper keeps servicing AX and setup requests during the delay. Host has two distinct windows, so a successful return identifies both the process and its key window. Third allows an independent application to take focus.

Build without opening desktop windows. Use a fresh directory under the project's ignored build area.

```sh
build=$(plutil -extract CFBundleVersion raw Support/Info.plist)
p="$PWD/build.noindex/validation/build-$build/restore/new-run"
ruby Support/RestoreCloseAcceptance/build.rb "$p" production
```

With desktop access authorized, use the saved runner from that package. Supply all required cases in one invocation. The runner marks the directory complete when its helpers exit. For another invocation, build a fresh directory. The bundle paths, identities and executable digests restrict shortcut delivery to this run's controlled windows. The runner captures the original foreground app, opens the three helpers, and verifies their exit and the original foreground PID. Keep other GUI checks idle.

The `during-input-key` and `during-input-click` cases also send an ordinary **x** through the session event tap after checking the exact Host editor. This final character follows the live keyboard focus, so a foreground change during posting could deliver it to another app. Include those two cases only with authorization for session-level typing. The remaining cases use process-directed or in-app test input.

```sh
ruby "$p/source/Support/RestoreCloseAcceptance/run.rb" "$p" \
  same-window cross-window already same-tab cross-tab cross-sheet \
  same-ignore cross-ignore same-late cross-late user-switch origin-gone \
  cross-profile rapid-cross failed-after-activation retained-close retained-last-window \
  cross-withdrawing cross-withdrawing-sheet cross-withdrawing-takeover \
  session-reopen session-replace session-release session-ignore session-delayed-window \
  native-tab-chain native-tab-three native-tab-round-trip native-tab-sibling-round-trip \
  native-tab-ambiguous native-tab-manual-close native-tab-presentation-change overlapping-windows \
  during-input-key during-input-click during-input-round-trip during-input-late-close
```

Build mode `baseline43` compiles the frozen build 43 routing sources from the verified installation archive with the current test assertions. A failure on that build and a pass on the candidate expose a change in behavior. For historical build 39 expectations, use `baseline39`. The obsolete `fenced-late`, `fenced-user-selected` and `retained-order-out` cases exercise its former pending-close policy. The `unprotected` control intentionally selects the source before a delayed responder action and checks that the source closed. Other rows enter production ShortcutSender.capture after gesture recognition and check application handling, window or tab state, and independent keyboard focus.

The rapid-cross case starts a close in a different application while the first target still owns focus. It checks both keyboard recipients and checks that the second gesture uses the first target as its new origin. The cross-profile case reproduces missing system and app AX focused-element values using the account-free Receiver. The sheet case dismisses its own test sheet after verifying the prompt result and checks whether the sibling can then receive ⌘T.

Build mode `baseline44` uses the archived build 44 sources. Its input-interruption tests compile a separate copy of the close environment with one physical-counter read routed through the fixture. The manifest records both source checksums. In `during-input-*` an ordinary tagged character or mouse click reaches the active Receiver field within 200 ms of W. The test checks the actual window receipt and field state. If the process-directed event leaves the hardware counter unchanged, it advances the fixture counter once after that receipt and records both raw and effective counts. These cases measure the routing decision with an observed ordinary input. Physical trackpad gestures are a separate test.

In `native-tab-presentation-change` the surviving native tab changes its title and frame while retaining its exact window number and the keyboard. The next gesture closes that window and checks that Host's original key window receives a character.

The retained-close and retained-last-window cases keep the closed NSWindow alive. They independently check that Host is frontmost, A2 is key, and a marked unmodified key reaches A2's window handler. Same-window and cross-window check the returned origin. Same-tab, cross-tab, same-ignore and cross-ignore verify that the target stays key and receives the marked character.

Run `native-tab-chain`, `native-tab-round-trip`, `native-tab-sibling-round-trip`, `native-tab-ambiguous` and `overlapping-windows` with the same runner. The Receiver reports AppKit's actual tab-group membership for distinct NSWindow numbers. The first close removes the selected native tab and leaves the remaining tab active. Closing the final tab returns to Host when the same group has continuously owned focus. Selecting Third or another Receiver window and then returning to the group cancels this association. The ambiguous fixture retains an independent hidden window with the same frame and title as the inactive tab and checks that a later gesture cannot return to an unverified origin. The overlapping-windows control uses two visible independent NSWindows with the same frame and checks that closing the front one returns to Host.

In `cross-withdrawing`, AppKit delivers ⌘W to B2. The Receiver makes B1 key and temporarily omits B2 from its accessibility window list while B2 remains visible on screen. It then closes B2. The sender requires independent AX and WindowServer evidence of that transition, a single B2 close, a surviving B1, and a marked character handled by Host A2 after the return. The same fixture can be built against an archived router to distinguish the regression from a test setup failure.

`native-tab-three` starts with three NSWindows in one tab group. After each close the runner follows the surviving member that AppKit actually selected, checks its group membership, and directs the next gesture there. The test requires two retained-focus outcomes followed by an exact return to Host after the third close.

In `native-tab-manual-close` one gesture closes a tab. Receiver then closes the surviving window itself through `performClose:`. Its independent sibling must keep the keyboard beyond the old gesture's observation limit. A fresh gesture closes that sibling and checks that it used its current focus.

In `cross-withdrawing-sheet` and `cross-withdrawing-takeover`, Receiver holds the same transition open. Once the trial observes the AX and Quartz disagreement while the close is pending, it releases B2's queued action. In the first case B2 presents a save sheet. In the second, the trial selects Third's first window before B2 closes. Each case checks the original ⌘W recipient and the final keyboard window beyond the close gesture's deadline.

Review each case's result/error JSON and the separate per-process event ledgers. A complete matrix needs PASS and cleanup.json with no remaining helper PIDs. The manifest identifies the compiled source snapshots and the signed executables. Physical gestures and Finder/Safari outcomes are covered by separate acceptance runs.

## Repeated native window delivery

Build mode `baseline39` compiles the historical production router from the pinned build 39 revision using the same signed sample apps. Build mode `production` compiles the checked-out router.

```sh
build=$(plutil -extract CFBundleVersion raw Support/Info.plist)
p="$PWD/build.noindex/validation/build-$build/session/new-run"
ruby Support/RestoreCloseAcceptance/build.rb "$p" production
ruby "$p/source/Support/RestoreCloseAcceptance/run.rb" "$p" \
  session-reopen session-replace session-release session-ignore session-delayed-window
```

One sender PID and one target application PID remain alive throughout each sequence. The candidate sends the marked chord through the production capture path. The receiving application passes it to normal AppKit event dispatch. The independently selected NSWindow records its own window number in performKeyEquivalent, then implements its application-defined response.

The first three scenarios close three actual windows in succession while retaining the same window number across reopen, replacing it with a new number while retaining the prior object, or fully releasing each previous window. Host A2 receives an AppKit click and an ordinary character between gestures, with independent first-responder and edited text checks. In the fourth scenario Receiver ignores the first W, keeps the keyboard through an edit in its own field, then closes on the next W and returns to Host A2. The fifth sends two W gestures to two different siblings before the first window's deferred action has executed. Later actions belong to the actual receiving windows. The original sibling stays open. Each result separates posted edges, the true window-level handler and the application's later close action.

The earlier delayed nil-target responder scenarios are historical routing stress controls. An application may receive W in its target and subsequently choose a different first responder when performing a delayed action. The physical Messages-to-ChatGPT gesture session belongs to build 40. Build 44's real-window acceptance exercised Messages-to-Finder through the post-recognition dispatch path. See each build's acceptance report for real-app and physical-input coverage.

## Per-gesture window option

Include `binding-same-off`, `binding-same-on`, `binding-cross-off`, `binding-cross-on` and `binding-shift-w` in a production run to check actual AppKit key-equivalent receipts. In each case the initial key window and the window at the supplied pointer coordinates differ. The unchecked ⌘W, checked ⌘T and checked ⇧⌘W must finish with the ordinary sent outcome. The fixture consumes their tagged shortcuts without performing an app action. The unchecked route restricts the final post to the verified foreground fixture PID and lets AppKit choose its own key window. No unrestricted HID event is posted.
