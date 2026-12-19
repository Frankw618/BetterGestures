# Verifying a checkout

## Automated checks

Use a full clone with [the build prerequisites](../README.md#build-and-test). The first run needs network access to populate the pinned Karabiner source cache unless it is already present. Run this command at the repository root to exercise the checks below and build an ad hoc signed app without installing or launching it.

```sh
SIGN_IDENTITY=- make verify-build
```

| Target | What it checks |
| --- | --- |
| `make test` | Swift gesture recognition, focus routing and cancellation, configuration, callback lifetime, the C touch bridge, browser-script fixtures and isolated keyboard and drag workers. |
| `make test-tools` | Startup record parsing, fixture construction, test selection, report integrity and rejection of inconsistent historical inputs. |
| `make test-packaging` | The tool checks plus temporary package, signing, rollback and verification fixtures. Release tests simulate notarization. |
| `make verify-build` | The test and packaging targets, release-mode app build, bundle inventory, version and source consistency. |

The verifier writes a new directory beneath `build.noindex/validation/build-<number>/`. Look for `BUILD-PASS` and inspect the test, packaging and build logs in that same run. A check of the signed bundle alone cannot establish that a shortcut reached the intended app.

To isolate the build 82 regression, run `swift test --filter CallbackLifetimeTests`. The two [tests](../Tests/BetterGesturesTests/CallbackLifetimeTests.swift) sample call depth at a fixed call site across repeated focus refreshes and queued gesture notifications. They catch the callback chain growing before it can exhaust the stack.

## Historical comparisons

Some fixtures extract code with Git from builds 31, 33–36 and 39. Keep those revisions available. A ZIP download or a shallow clone may lack them. The [focus protocol](../Support/FocusAcceptance/protocol.rb), [Quick Look builder](../Support/QuickLookAcceptance/build.rb) and [close builder](../Support/RestoreCloseAcceptance/build.rb) identify the exact revisions. The public history retains the original upstream commits and uses privacy-safe contributor metadata for the derivative work. Local commit IDs from the private checkout can differ.

Additional comparisons used frozen source archives for builds 43, 44, 53 and 56–59. Those archives and raw observations stay outside Git. The fixture builders check their exact digests and reject substitutes. The current automated checks use controlled inputs and do not require those historical archives.

## Desktop checks

Only proceed in a desktop session where the following effects are acceptable. Use disposable documents, close unrelated windows and check the [shared installation and settings](usage.md#before-installing). The test fixtures can raise windows, post shortcuts, change the clipboard or pointer position and close test windows. Save any work first.

- **Signed startup**. With a development signing identity, a valid configuration, gestures enabled, a trackpad connected, Accessibility granted and other copies stopped, `make verify` performs the automated checks and launches the candidate. A successful run produces `PASS` for that exact bundle and source snapshot. Do not substitute a `BUILD-PASS` record. Avoid restart overrides on a machine with an active listener.
- [Window routing](../Support/FocusAcceptance/README.md) uses an AppKit receiver to check the actual destination and measure arrival time.
- [Close and return](../Support/RestoreCloseAcceptance/README.md) checks window disappearance, tab successors, interruptions and return to the original window.
- [Quick Look](../Support/QuickLookAcceptance/README.md) uses Finder and requires a matching signed startup record.
- [Gesture settings](../Support/GestureSettingsAcceptance/README.md) exercises the shortcut editor in a separate window.

Physical touch recognition, drag feel, Accessibility prompts, startup registration and Mac–iPad handoff require separate observation. Simulated state transitions only exercise the routing decisions. Keep diagnostics private. When reporting a problem, share the build, steps, expected and observed behavior and a redacted result instead of a raw log or archive.
