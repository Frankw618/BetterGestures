# Controlled window-focus acceptance

This helper exercises production `ShortcutSender.capture` through its final focus/hit check and
`postToPid` delivery. It starts after gesture recognition; gesture recognition itself is covered by
the normal tests. It compares pinned build 27 (`1ae1655`) with the current source and never reads or
changes the user's gesture configuration.

Build without opening windows:

```sh
ruby Support/FocusAcceptance/build.rb build.noindex/validation/build-28/focus-acceptance
```

The compiler writes isolated source copies and an input SHA-256 manifest. Only three seams are
changed in the sender copy: a supplied point replaces the physical pointer coordinate, a fixture
identity guard restricts the target, and the post endpoint tags events and permits only keyboard
events to the exact Receiver process. All global post endpoints reject input. Focus resolution,
activation, original-window validation, the final deadline and modifier handling use production
code. `FixtureTypes.swift` supplies only the otherwise unused haptic extension's event type.

After the user approves opening controlled windows and generating test input, run:

```sh
zsh Support/FocusAcceptance/run.zsh build.noindex/validation/build-28/focus-acceptance
```

The run normally takes under a minute. It opens a Host and Receiver, changes focus among their
ordinary windows, a sheet, and a nonactivating panel. It does not move the mouse. The user should
leave keyboard/trackpad input idle during that interval. Keyboard shortcuts are tagged, sent only
to Receiver, and swallowed by its event monitor before any command can close a window. The
Sender saves the original foreground PID and bundle path before LaunchServices opens either app.
The active fixture cooperatively yields activation to the other fixture during setup, and the
sender waits for the actual foreground and key-window state rather than a fixed delay. On exit,
whichever fixture is active yields to the validated original application. Both helpers are asked to
quit normally on completion or after a 90-second timeout. Script cleanup waits two seconds, then
force-terminates only a remaining helper whose exact PID, bundle identifier and bundle path still
match that run, and verifies exit for another two seconds. The result is saved in `cleanup.json`.
No Accessibility grant/reset or automatic permission prompt occurs;
preflight stops before windows open if permission is missing.

Cases include an ordinary text control, a same-process sibling initially holding focus, an empty
window, a custom view as first responder, a sheet, and a cross-process nonactivating panel. The
panel's receiving process must differ from the foreground Host PID before and throughout key
delivery. A baseline that sends only after activating Receiver therefore fails this behavior, even
if it returns `sent`. Candidate must receive exactly one key-down/key-up pair in the requested
window for all 18 trials and preserve Host foreground in panel trials. The receiver records
window numbers, source PIDs, flags and timestamps; it records no personal window titles or text.

`baseline-results.json`, `candidate-results.json`, `receipts.jsonl`, and `inputs.json` are the durable
evidence. `PASS` is written only after candidate checks and the baseline panel regression pass.
An app activation race or missing AX information fails the run rather than silently weakening the
conditions. A failed run should be investigated; rebuild into a fresh directory for another run.

The four helper bundles remain in the output for reproducibility. Their bundle identifiers are
`local.bettergestures.focus28.{host,receiver,baseline,candidate}`. They are temporary validation
tools, never installed in Applications. Any subsequent retirement should target these exact
bundles/registrations and retain the compact evidence above.
