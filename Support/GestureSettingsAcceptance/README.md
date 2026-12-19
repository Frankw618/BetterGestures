# Gesture settings acceptance

This helper opens an isolated AppKit window with the production shortcut recorder, row menus and [GestureConfigEditor](../../Sources/BetterGestures/GestureConfigEditor.swift). It uses [ConfigStore](../../Sources/BetterGestures/ConfigStore.swift) with a fresh temporary configuration for each invocation. It does not start the installed app, register global shortcuts, listen to the trackpad or send shortcuts to other applications.

## Build and check the fixture offline

Use Xcode with Swift 6 and zsh from the repository root. Keep the same shell open. The [builder](build.zsh) creates a fresh package directory, copies source inputs to `inputs/` and compiles from that snapshot. The output contains a dedicated ad-hoc signed test app and
a [launcher](run.zsh). The following commands open no windows.

```zsh
mkdir -p "$PWD/build.noindex" &&
  trial_root=$(mktemp -d "$PWD/build.noindex/gesture-settings.XXXXXXXX") &&
  out="$trial_root/package" &&
  zsh Support/GestureSettingsAcceptance/build.zsh "$out" &&
  (cd "$out/inputs" && shasum -a 256 -c ../inputs.sha256) &&
  "$out/GestureSettingsAcceptance" --check-fixture
```

`--check-fixture` loads the temporary configuration and checks cleanup. It adds a sentinel file, verifies that cleanup refuses to remove either file, removes the sentinel, then verifies that the helper removes its own configuration and directory. A passing run prints `PASS owned-directory cleanup and retention of unexpected files`. Run the window trial separately to exercise controls.

## Run the window trial

Run the launcher without arguments only in a desktop session where you can open test windows. It opens a new instance of the isolated editor through LaunchServices. Leave keyboard and pointer input idle while the menus open.

```zsh
"${out:?Build the settings fixture first}/GestureSettingsAcceptance"
```

[Window.swift](Window.swift) posts key and mouse events to its own AppKit event queue. The recorder uses a local event monitor. [Controls.m](Controls.m) walks the helper's in-process accessibility tree to press buttons and read row notices. On startup the helper requests its own window list, allowing SwiftUI to expose the controls.
Before each step it waits up to five seconds for its foreground key window, five laid-out rows
and their recording buttons. Only the readiness check repeats. The trial does not request
permission or send input to another app.

The trial checks the following behaviors.

- Record and clear shortcuts, save bare Escape, cancel with the button or by clicking away, and switch recording between rows without changing unrelated assignments.
- Toggle the per-row pointer-window option in both directions, preserve it through re-recording, and inspect the ⌘ + Click preset and the options available for each action.
- Load a conflicting assignment as inactive. Reject conflicting three-finger Hold and three-anchor TipTap assignments in both directions through recording and preset selection. Allow both TipTap directions together once Hold is cleared.
- Read the Hold row's accessibility text and verify the occupied directions and their order for left-only, right-only and both-side assignments.

The editor loads once at initialization. After each attempted edit, the helper independently decodes the saved JSON, compares the resolved bindings and warnings with the editor, and checks specific stored shortcut strings at selected steps. The same editor stays alive throughout the trial. Delivery to an actual window is covered by the [binding trials](../RestoreCloseAcceptance/README.md#intervening-input-and-per-gesture-bindings).

## Results and cleanup

Each launch writes its own `window.*/stdout.log` and `stderr.log` in the output directory.
The launcher requires the current run’s `PASS row menus, …` line and exits with status 0 on success. A failed assertion or the 30-second timeout exits with status 1. Each invocation prints its private directory to stderr as soon as it is created. On failure, inspect that directory and stderr. Cleanup verifies directory identity and expects only `config.json` before removing it. It leaves unexpected files and the compiled output directory in place.

The [automated test](../../Tests/Packaging/settings-acceptance.zsh) in `make test-tools`
runs the fixture check and uses an inert launcher to exercise success and failure paths.
Only the separate window trial exercises the UI. Keep the logs local because they can
contain temporary file paths.
