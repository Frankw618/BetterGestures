# Verifying a checkout

## Automated checks

Use a full clone with [the build prerequisites](usage.md#build-requirements). The first run needs network access to fetch the pinned WindowFocusKit package and Karabiner headers unless both are cached. Run this command at the repository root to exercise the checks below and build an ad hoc signed app without installing or launching it.

```sh
SIGN_IDENTITY=- make verify-build
```

| Target | What it checks |
| --- | --- |
| `make test` | Swift gesture recognition, focus routing and cancellation, configuration, callback lifetime, website hit tests, modifier restoration, the C touch bridge, browser-script fixtures and isolated keyboard and drag workers. |
| `make test-tools` | Startup record parsing, fixture construction, test selection, report integrity and rejection of inconsistent historical inputs. |
| `make test-packaging` | The tool checks plus temporary package, signing, rollback and verification fixtures. Release tests simulate notarization. |
| `make verify-build` | The test and packaging targets, release-mode app build, bundle inventory, version and source consistency. |

The verifier writes a new directory beneath `build.noindex/validation/build-<number>/`. Look for `BUILD-PASS` and inspect the test, packaging and build logs in that same run. A check of the signed bundle alone cannot establish that a shortcut reached the intended app.

To isolate the build 82 regression, run `swift test --filter CallbackLifetimeTests`. The two [tests](../Tests/BetterGesturesTests/CallbackLifetimeTests.swift) sample call depth at a fixed call site across repeated focus refreshes and queued gesture notifications. They catch the callback chain growing before it can exhaust the stack.

## Build 84 results

On December 20, 2026, the build 84 source passed `SIGN_IDENTITY=- make verify-build` on Apple Silicon with macOS 27.3, Xcode 27.3 and Swift 6.4.4. The app and test targets used WindowFocusKit 1.1.0 from [Package.resolved](../Package.resolved).

- Swift Testing covered 125 GestureCore tests and 601 BetterGestures tests. The queue load test is opt-in. Eight consecutive Debug runs with it enabled passed after isolating the simulated queues. [Click replay](../Tests/BetterGesturesTests/RouteReplayTests.swift) checks expiry both before a queued lookup starts and while a lookup is running. Both cases must produce zero clicks. To include it, set `BG_ROUTING_STRESS_OUTPUT` to a new JSON path outside the repository when running `swift test -c release --force-resolved-versions`.
- Two Node.js tests exercised the optional userscript in a simulated DOM. The keyboard tests verified 4,544 in-memory press and release sequences without starting the driver.
- The focus, Quick Look and close-and-return builders compiled the current window code against the locked package. Historical comparison builds retain their embedded implementations. The candidate manifests include hashes of the shared source files.
- The app and helpers passed strict ad hoc signature checks. The bundled WindowFocusKit license matched the dependency checkout. The packaging tests rejected changes to the lockfile and package sources during verification.

These checks did not launch the gesture listener, install the app, open browser pages or exercise physical gestures. For an authorized browser trial, check a recommendation link in each browser with the userscript disabled, confirm the new tab’s destination and verify that the original video stays selected. Repeat on a different website and check that Command is released.

## Build 82 results

On December 19, 2026, a full local clone at `68f18c7` passed `SIGN_IDENTITY=- make verify-build` on Apple Silicon with macOS 27.3, Xcode 27.3 and Swift 6.4.4. The run used a local copy of the pinned Karabiner Git dependency with network fetches disabled.

| Check | Observed result |
| --- | --- |
| Swift Testing | 125 GestureCore tests and 584 BetterGestures tests passed, including both callback regressions. |
| Browser integration | Both Node.js tests passed with a simulated DOM. Safari was not launched. |
| Keyboard reports | 4,544 in-memory press and release sequences passed without starting the driver. |
| Device and packaging fixtures | Hotplug, cancellation, drag recovery, historical fixture selection, installation and rollback simulations passed. |
| Bundle inspection | The release-mode app and both helpers passed strict ad hoc signature verification. The license and third-party notices matched the checkout. |

This run produced `BUILD-PASS`. It did not launch or install the app, exercise a physical trackpad, perform a live device transfer or submit a notarization request.

## Why overview timing matters

An earlier build 70 desktop trace recorded 56 App Exposé entries. Sixteen selected the previous app. In one example the foreground process changed 26.6 ms before entry, but the active Space updated 0.3 ms after entry. The overview still showed the previous app. This trace explains the decision to start focus earlier when both directions are enabled. It measures one session on an earlier implementation. It does not estimate the current error rate.

For a live retest, place the pointer over a background app, begin the assigned swipe, and record the app selected **at entry**. Track the process and the current Space separately. Looking only at the final Accessibility focus can miss a late switch. [Swipe tests](../Tests/BetterGesturesTests/OverviewSwipeTests.swift) cover direction. [Pipeline tests](../Tests/BetterGesturesTests/OverviewPipelineTests.swift) cover conflicts with other bindings. Neither observes the system animation.

## Historical comparisons

Some fixtures extract code with Git from builds 31, 33–36 and 39. Keep those revisions available. A ZIP download or a shallow clone may lack them. The [focus protocol](../Support/FocusAcceptance/protocol.rb), [Quick Look builder](../Support/QuickLookAcceptance/build.rb) and [close builder](../Support/RestoreCloseAcceptance/build.rb) identify the exact revisions. The public history retains the original upstream commits and uses privacy-safe contributor metadata for the derivative work. Local commit IDs from the private checkout can differ.

Additional comparisons used frozen source archives for builds 43, 44, 53 and 56–59. Those archives and raw observations stay outside Git. The fixture builders check their exact digests and reject substitutes. The current automated checks use controlled inputs and do not require those historical archives.

## Desktop checks

Only proceed in a desktop session where the following effects are acceptable. Use disposable documents, close unrelated windows and check the [shared installation and settings](usage.md#before-installing). These checks can activate apps, select sample files in Finder, send shortcuts and close test windows. Save any work first.

- **Signed startup**. With a development signing identity, an existing valid configuration, gestures enabled, a connected trackpad, Accessibility granted and other copies stopped, `make verify` performs the automated checks, launches the candidate with `--test-candidate` and quits it at the end. The test copy skips login-item and helper registration but reads the shared configuration, registers global hotkeys and can connect to an approved helper. A successful run produces `PASS` for that exact bundle and source snapshot. Keep `BUILD-PASS` separate. Avoid restart overrides on a machine with an active listener.
- [Window routing](../Support/FocusAcceptance/README.md) uses an AppKit receiver to check the actual destination and measure arrival time.
- [Close and return](../Support/RestoreCloseAcceptance/README.md) checks window disappearance, tab successors, interruptions and return to the original window.
- [Quick Look](../Support/QuickLookAcceptance/README.md) uses Finder and requires a matching signed startup record.
- [Gesture settings](../Support/GestureSettingsAcceptance/README.md) exercises the shortcut editor in a separate window.

Physical touch recognition, drag feel, Accessibility prompts, startup registration and Mac–iPad handoff require separate observation. Simulated state transitions only exercise the routing decisions. Keep diagnostics private. When reporting a problem, share the build, steps, expected and observed behavior and a redacted result instead of a raw log or archive.
