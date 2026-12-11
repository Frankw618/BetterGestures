# Gesture settings acceptance

Build the helper from the project root with `zsh Support/GestureSettingsAcceptance/build.zsh /path/to/new-build-directory`. The build creates an exclusive directory, snapshots its source inputs, and records their SHA-256 digests. Compiling does not open a window.

Run the printed executable during a desktop test session. It opens a temporary window with the production shortcut editor, records through its local event monitor, and inspects the actual tracking menus. Its accessibility actions and mouse events target its own window. It uses the production config store in a private directory created for this invocation. The directory is printed to stderr immediately and removed on success. If the trial fails or finds an unexpected file in the directory, it keeps the evidence. The build output and any caller-supplied directory remain untouched.

The trial checks recording and clearing assignments, saving bare Escape, canceling by button or clicking away, switching between rows, and preserving the focus option through recording and reload. It also exercises the single click preset, conflicts in both directions through recording and preset selection, imported inactive assignments, and coexistence of both three-anchor TipTaps. It reads the Hold row's accessibility text and checks the directions that need clearing for left-only, right-only and both-side assignments. A failed assertion or timeout exits with status 1.

Pass `--check-fixture` to the built executable for an offline lifecycle check. This creates no window, confirms that unexpected files are preserved, and checks that a successful run removes only its own temporary config directory.
