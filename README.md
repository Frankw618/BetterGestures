# BetterGestures

This personal macOS menu bar app maps trackpad gestures to shortcuts. With the default mappings, a third finger tapping to the left or right of two resting fingers sends ⌘W or ⌘T to the window under the pointer. A three-finger tap sends a Command-click. The built-in trackpad and Magic Trackpad are supported. Early release and rapid re-drag are optional features for the built-in trackpad.

Settings includes 75 shortcut presets, a live contact display and a gesture history with delivery outcomes. The interface is available in English, Türkçe, Deutsch, Español, Français, 日本語 and 简体中文.

## Current personal build

### Build 40 candidate

Each pointer-targeted ⌘W captures the window under the pointer, verifies that exact window has keyboard focus and posts one native shortcut to its process. The next gesture starts independently, including after an ignored command, an offscreen window, or normal editing in another app. The sender never queues a skipped gesture to close a window later.

If this gesture temporarily moved focus, a short return task can bring back the original window. Across apps it checks the foreground, keyboard window and dialogs. Within one app it also checks whether returning would prematurely change the key window. A new gesture can take over this temporary focus and inherit the original return window. History reports whether the key was posted and where focus ended. The receiving app decides what to close and when.

### Installed build 39

`codex/restore-focus-after-close` starts at `37c8806`, the last commit before build 37. It uses build 36's window targeting. For `focus+cmd+w`, BetterGestures records the focused window, focuses the window under the pointer when needed, and sends one ⌘W. The receiving app decides whether to close its active tab or window, present a dialog, or ignore the shortcut.

When the target window closes, or its selected tab disappears and the remaining tabs can be verified, BetterGestures can return to the original window. Safari toolbar tabs are matched by their accessibility objects and owning window. Across apps, BetterGestures can also return after a short observation period while the temporary focus still belongs to this gesture. This includes apps that retain a closed window offscreen and select another window or have no key window. A save dialog keeps focus, and selecting another window takes precedence over automatic restoration.

A same-app close with no observable completion leaves the current window selected. BetterGestures skips gestures that would automatically select a sibling in that process until it observes completion or the process exits. A shortcut can still go directly to a window you have already selected. Gesture history records delivery and the result of restoration. The earlier background-delivery candidates are preserved on `personal/multitouch-mappings`.

### Previous build 36

Build 36 retries an unsuccessful unnumbered window match once after activation, when focus identifies the original candidate. Queued actions stop waiting when their gesture becomes invalid. Window identity, visibility and balanced input checks still apply.

Three-finger dragging prepares the release event before acquiring the touch lock, then checks the current press, pointer and device at delivery. Gesture recognition reuses contact arrivals to skip a redundant lift search on steady frames. Live pauses display updates when its window is fully covered or minimized and reads the latest frame when it becomes visible again. The local acceptance report is `build.noindex/validation/build-36/acceptance.md`.

The signed candidate at `e63872f` passed the controlled and Finder trials. A physical three-finger drag and same-number re-drag moved the receiver window 53 and 84 points, and both TipTaps reached that window. Two cold starts per version showed similar post-close footprints (about 49 MiB) and transient peaks (about 271 MiB). Peak-time snapshots traced most of the temporary growth to graphics resources charged during window transitions.

On November 29, 2026, build 36 was installed and launched from `~/Applications/BetterGestures.app`. Its signed bundle matched the verified candidate. The running executable UUID matched build 36, the rollback slot matched the previous build 33 installation, and the personal configuration and preferences were preserved. The local installation record is `build.noindex/validation/build-36/installation.json`.

<details>
<summary>Release and validation history, builds 27–35</summary>

### Previous candidate build 35

Focused shortcuts still capture the complete on-screen stack at gesture time. After AppKit identifies the window under the pointer, the second query reads that window and the windows in front of it. The original coordinates, owner and covering-window order must still match. An offscreen or missing target cancels delivery. If the relative query is unavailable, the app checks the complete on-screen stack.

On one stable desktop window, 96 warm samples per implementation put the second production check at 142.44 µs median in build 34 and 94.40 µs in build 35. In the two-order controlled comparison, the ordinary-window dispatch median went from 3.15 to 2.78 ms and first-key receipt from 6.56 to 6.39 ms. End-to-end changes varied by window type and run order. The signed build passed 346 Swift tests, bridge and packaging tests, the controlled recipient checks and Finder Quick Look trials. Local results, including the P95 confirmation run, are in `build.noindex/validation/build-35/acceptance.md`.

### Previous candidate build 34

Version **1.1.16 (build 34)** uses a single 500 ms deadline for the mouse-up acknowledgment that ends a rapid three-finger re-drag. An acknowledgment at the deadline can still permit another re-drag. A later one settles the button once and ends the sequence, whichever callback runs first.

The controlled receiver and Finder Quick Look trials compile the candidate's gesture and window routing sources unchanged. The trial supplies its own system binding for the pointer coordinate, permitted target and event delivery. The original build 31 sources and adapter remain available for the comparison. See the [controlled receiver](Support/FocusAcceptance/README.md) and [Finder trial](Support/QuickLookAcceptance/README.md) for the acceptance commands.

The signed build from `666ec25` passed 343 Swift tests, the C bridge and packaging checks. Across build 31 and the candidate, 234 controlled trials and all ten Finder previews passed on macOS 27.3. The Host app received zero events and every underlying Finder window was preserved. All three dispatch timing comparisons met their thresholds. The gesture recognition and re-drag tests used synthetic input. The local acceptance report is `build.noindex/validation/build-34/acceptance.md`.

### Previous installation of build 33

On November 29, 2026, the verified build 33 was installed and launched from `~/Applications/BetterGestures.app`. The installed bundle matched the signed candidate, and the rollback slot matched the build 31 bundle that had been running before the update. The personal configuration checksum was unchanged. The local installation record is `build.noindex/validation/build-33/installation.json`.

Version **1.1.16 (build 33)** resolves a focused control to its nearest window, sheet or drawer when the Accessibility provider omits its top-level element. It follows the parent chain within the gesture deadline. If a parent link is missing, an ordinary window can still identify itself by listing the last known element as its direct child. This prevents a sheet's text field from authorizing a shortcut to its mother window.

For a numbered target with two explicit `noValue` responses, build 33 checks on-screen ownership both before and after the final Accessibility reads. A target that disappears during those reads cancels the shortcut before any modifier is pressed.

On November 29, 2026, the signed candidate passed 336 Swift tests and 234 controlled trials against build 31 on macOS 27.3. The independent report checked 816 Receiver events after both helpers exited. Host received zero events. Both versions closed all five Finder sample previews while preserving the underlying window. The Finder check requires the original preview number to disappear in two consecutive complete window inventories. Local case results, timing and cleanup records are summarized in `build.noindex/validation/build-33/acceptance.md`. The sheet control with a missing top-level attribute was reproduced using an injected Accessibility hierarchy in the production resolver.

### Previous candidate build 32

Version **1.1.16 (build 32)** can send a focused shortcut to a numbered panel, modal window or attached sheet when both the system and the application report no focused Accessibility element. The app checks the captured window's owner, number and on-screen state, then rereads the application's focused window and active state. An already focused nonactivating panel can receive its shortcut while another app stays in the foreground.

On November 29, 2026, the build 32 verification run on macOS 27.3 passed 329 Swift tests. The controlled receiver completed 234 trials across builds 31 and 32. Build 31 posted zero events for the double-`noValue` panel (⌘W and ⌘T), modal window and sheet. Build 32 delivered the complete chord to the intended window in all 12 attempts. The panel preserved the original foreground app at every receipt. Both versions closed the Finder Quick Look preview from all five PDF and text locations while preserving its underlying window. Both fixtures supplied coordinates to the routing code after gesture recognition.

The three benchmark paths met the dispatch thresholds. On the ordinary double-`noValue` path, median dispatch rose from 3.02 to 4.02 ms and median first-key receipt from 5.48 to 9.58 ms. The development checkout keeps the full acceptance report at `build.noindex/validation/build-32/acceptance.md`. Git excludes the generated `build.noindex/` and `rollbacks.noindex/` directories.

### Previous build 31

Version **1.1.16 (build 31)** keeps the focused-window shortcut working when an application can identify its key window but does not expose a list of all its windows. A background target still requires a successful focus change. Finder Quick Look continues to use the captured window directly.

On macOS 27.3 the controlled receiver exposed its key window and returned `AXError.noValue` for its window list. Build 30 rejected all three attempts. Build 31 delivered all three chords to the intended window with zero window-list reads. The full comparison passed 216 trials, including 27 expected refusals that produced zero keyboard events. All 320 Swift tests passed. Per-path dispatch and key-receipt timing is recorded in `build.noindex/validation/build-31/focus-acceptance-final/performance.json`.

Finder Quick Look closed the sample preview from all five tested PDF and text locations on each version. The underlying Finder window stayed open each time. The test windows were removed and the original foreground application was restored. The verified build 31 was installed on November 25, 2026. Its files and modes matched the signed candidate, the rollback slot matched the prior build 30, and the personal configuration checksum was unchanged. Local records are in `build.noindex/validation/build-31/quick-look-v2/run/` and `build.noindex/validation/build-31/installation.json`.

### Previous build 30

Version **1.1.16 (build 30)** targets the window selected by each gesture. Finder Quick Look can receive ⌘W anywhere in its PDF preview, including page content whose Accessibility element does not expose a containing window.

On macOS 27.3, the build 29 production sender reproduced the PDF body failure in Finder. Build 30 closed the preview from the PDF center, upper page, title bar and edge, and from the center of a text preview. Each build 30 trial kept the underlying Finder window open and recorded one AppKit hit and one system focus read. The Finder trials supplied sample coordinates to the production routing code. Local evidence is under `build.noindex/validation/build-30/quick-look/`.

On November 25, 2026, the verified build 30 was installed and launched from `~/Applications/BetterGestures.app`. The installed bundle matched the signed candidate, the rollback bundle matched the prior build 29 installation, and the configuration checksum was unchanged. All 315 Swift tests passed. The controlled receiver completed 210 trials across both builds. For an ordinary window, median time to first W receipt fell from 9.16 ms to 5.19 ms, and P95 from 12.22 ms to 9.87 ms over 20 warm samples per build. The other measured paths and receiver results are in `build.noindex/validation/build-30/focus-acceptance-v2/performance.json`.

After installation, the user also tested the physical left TipTap with the pointer over the center of a PDF page in Finder Quick Look. The preview closed and the Finder window behind it stayed open.

### Previous build 29

Version **1.1.16 (build 29)** adds a restricted compatibility check for ordinary windows when both the system and the target application explicitly report no focused Accessibility element. It verifies that the application's key window is exactly the original pointer target, requires a frontmost application and a standard, nonmodal, nonminimized window, and rechecks the key window and frontmost state before accepting the proof. All shortcut events remain directed to the original process. This addresses the observed WeChat case without using an application-name exception.

Build 29 preferred the system-focused surface for Spotlight, sheets and nonactivating panels and retained the original target checks, exclusions, modifier ownership and 500 ms / 35 ms deadlines. On November 24, 2026, the verified build was installed and launched from `~/Applications/BetterGestures.app`. Its bytes and modes matched the signed candidate. At installation the rollback slot held build 28, build 27 had a separate recovery ZIP, and the configuration checksum was unchanged. Validation and delivery records are under `build.noindex/validation/build-29/`.

All 318 Swift tests passed for build 29. The controlled Receiver completed 188 declared trials, including reproduced system/app `noValue`, same-process sheet/panel rejection and cross-process event routing. Its candidate noValue dispatch median/P95 were 6.73/12.91 ms over 20 warm samples; ordinary-window and panel paths met the defined build-28 comparison threshold. These are fixture measurements, distinct from real-app timing and the user acceptance below. See `build.noindex/validation/build-29/implementation.md` for the evidence and the corrected initial sheet-fixture setup failure.


### Previous build 28

On November 23, 2026, **1.1.15 (build 28)** was installed from the verified local candidate. At installation the rollback slot held the unchanged **1.1.15 (build 27)** executable, and the personal configuration checksum was unchanged.

- Window-focused shortcuts now use the system's actual focused surface. A nonactivating panel can receive its shortcut while another application remains frontmost; sheets retain their own identity instead of being replaced by their containing window.
- All 296 Swift tests, the C touch bridge and 18 packaging/input-integrity checks passed. A controlled receiver passed **18/18** trials across ordinary windows, a same-process sibling, an empty window, a custom responder, a sheet and a nonactivating panel. Each received the complete key pair in the intended window. The panel kept the other process frontmost throughout delivery.
- In the same receiver, build 27 rejected the sheet (`targetChanged`) and the panel (`focusFailed`). The panel received only the paired modifier transitions, confirming the main key was cancelled. On November 24, 2026, the user also confirmed that Spotlight worked in their own test. This build adds no Spotlight-specific behavior.
- Evidence is under `build.noindex/validation/build-28/implementation.md`. The [controlled receiver instructions](Support/FocusAcceptance/README.md) document the production-path fixture and its scope.
- November 24 closeout kept the installed app unchanged and hardened the acceptance tools: exclusive build/run ownership, cancellation with one cleanup path, and immutable source snapshots with a matching replay runner. The tool regressions run without opening apps through `make test-tools`.

### Earlier build 27 validation

On November 20, 2026, the installed **1.1.15 (build 27)** bundle matched the verified local build. At that time the rollback slot held build 26.

- In a built-in trackpad test, the first native title-bar drag was followed by **six rapid re-drags** under the same native mouse event number. All six moved the Settings window and received a paired mouse-down and mouse-up. The application log subsequently recorded **two right and three left TipTaps** in Settings preview.
- In the idle Live pane, average CPU dropped from **12.91% on build 26 to 0.025% on build 27**, using one CPU core as 100%. Each build had 57 one-second samples after the pane settled. The foreground app was Codex.
- The verification and hardware records are local to this checkout, under `build.noindex/validation/build-27/`. Start with `implementation.md` for the test scope, the isolated action-receiver results and the signed installation comparison. Finder file drops, text selection and Magic Trackpad were outside this build's hands-on acceptance run.

</details>

> [!WARNING]
> Raw touches come from Apple's private `MultitouchSupport.framework`. It is not public API and may break with a macOS update. The app is not sandboxed and is not meant for the App Store.

## Local Multitouch mappings

The first launch creates these gesture bindings if the configuration file is missing. Existing configurations keep their saved bindings. The two application hotkeys register independently.

| Input | Action |
|---|---|
| Two fingers resting, third finger taps to their left | Focus the window under the pointer and send ⌘W |
| Two fingers resting, third finger taps to their right | Focus the window under the pointer and send ⌘T |
| Three fingers tap together | Command-click at the pointer |
| ⌥⇧Space | Open or activate ChatGPT |
| ⌃⇧Space | Open or activate Terminal |

For TipTap, the resting fingers must settle before the tapping finger lands. After scrolling, you can pause with both fingers still down and resume left or right TipTaps. A tap between the resting fingers cancels that attempt and leaves you free to tap again. Lifting all fingers after that rejected attempt skips the three-finger Command-click.

With two resting fingers, one can lift in the same frame as the tapping finger if the other stays steady. When both resting fingers stay down, one may momentarily shift a little farther on the tapper’s release frame. At a 2% resting-finger movement setting, that single-frame limit is 2.75%. Earlier movement and tapping-finger movement use their configured limits.

For each window-focused shortcut, BetterGestures records the pointer position and the windows covering it when the gesture is recognized. AppKit identifies the window that would receive a click at that point. The result is checked against the original window order during capture. Each queued action keeps the captured window number and owner. A later action can target a newly exposed window when its own gesture occurs.

If that window already has keyboard focus, BetterGestures sends the shortcut directly to its process. This also works with sheets and nonactivating panels. When the target is in the background, BetterGestures finds its Accessibility window, requests focus once and waits for the keyboard focus to reach it. If window numbers are unavailable, position and size can identify a unique window among the owner's windows, including offscreen siblings. The 500 ms deadline starts at recognition and includes queue time. A disappeared target or an unsuccessful focus change cancels delivery.

If the system explicitly reports that its focus API is unsupported, BetterGestures uses its application-level window check. When both the system and the application explicitly return `AXError.noValue` for the focused element, BetterGestures reads the application's `AXFocusedWindow` and `AXFrontmost`. A numbered window or sheet must match the captured PID and window number. A sheet must match its own number. An explicitly minimized target cancels the action. A missing or unsupported minimized attribute can be covered by the WindowServer visibility check. BetterGestures confirms the target is on screen, rereads the focused window and active state, and confirms the target is still on screen before sending.

When the focused window has no readable window number, the double-`noValue` path still requires a unique geometry match, a standard nonmodal window and a valid nonminimized state. Invalid attribute values, conflicting focused elements and expired queries cannot authorize the shortcut. The receiving application decides how to handle each key combination.

Window routing finishes before BetterGestures presses Command or another shortcut modifier. The main key gets a paired press and release, and BetterGestures releases only the modifiers it owns. Ordinary foreground shortcuts retain their own recipient checks.

Command-click uses the original pointer position. If BetterGestures needs to press Command, it waits 80 ms before the mouse click and releases Command afterward. A Command key already held by the user skips this wait and stays held. Both paths check the receiving window, foreground app and action policy immediately before mouse-down. A background window can receive a Command-click. Keyboard shortcuts also borrow requested modifiers that are already held.

A mapped two-resting-finger TipTap gives one haptic pulse when the tapping finger lifts and the gesture is recognized, including in Settings preview. The action can still be cancelled if its target changes. The default three-finger Command-click gives its pulse after the click is sent.

The config's `excludedBundleIDs` list contains the individual Chrome web app excluded in the original settings. Edit gesture actions in **Settings → Gestures**. The two application hotkeys and their target bundle IDs are defined in [ApplicationHotKeys.swift](Sources/BetterGestures/ApplicationHotKeys.swift). **Settings → General → Application Shortcuts** shows their registration status and lets you retry a conflict after the shortcut becomes available.

## Install the personal build

Use this checkout on an Apple Silicon Mac running macOS 15 or later. Build with Xcode 26 or later for Swift 6.2+, Icon Composer asset compilation, and the string catalog compiler. The default build signs with an Apple Development certificate. See [signing](#signing-and-accessibility-permission) for the other signing options.

1. Open Terminal in the repository and run `make app`. The signed application is written to `build.noindex/BetterGestures.app`. If you launched the app directly from this directory, quit it first or choose a separate `APP_BUILD_DIR`.
2. Quit BetterGestures from its menu. If the installed copy has a hidden menu bar icon, run `make stop` and wait for it to exit. Run `make install-built` to install that signed bundle into `~/Applications`. If you used a separate `APP_BUILD_DIR` in step 1, pass the same directory to `make install-built`.
3. Open `~/Applications/BetterGestures.app`. Grant that copy access in **System Settings → Privacy & Security → Accessibility**. The menu bar icon is visible by default.

The personal branch descends from upstream v1.1 (`4889439`). Both editions use the same configuration path. Keep a copy of your personal config before switching editions. [Upstream releases](https://github.com/ozberkdicle/BetterGestures/releases)

## Update the personal build

1. From the personal branch, check for upstream changes as described in [AGENTS.md](AGENTS.md). Compare relevant changes with the local implementation and select the commits or parts needed for the task.
2. For an update that changes the executable or bundled resources, increment the build number in `Support/Info.plist` before building. Run `make verify` for the Swift, bridge and packaging suites and a signed local build. Each attempt gets a directory matching `<APP_BUILD_DIR>/validation/build-<number>/verify.*`. A successful run contains `PASS`, the before/after input manifests, logs and `executable.sha256`. The default `APP_BUILD_DIR` is `build.noindex`. Choose another output directory to build beside an active copy.
3. Quit the currently running BetterGestures and run `make install-built` to install the exact bundle you just verified. If you specified `APP_BUILD_DIR` in step 2, pass the same directory here. Launch the installed copy. Confirm that each TipTap acts on the window under the pointer, that a three-finger tap Command-clicks, and that each application hotkey opens the expected application. Keep the known-good rollback until the new version passes this check.

## Roll back

The previous installed bundle is available to `make rollback`. Later updates can replace this slot. Check its build number before restoring it.

```sh
plutil -extract CFBundleVersion raw "$HOME/Applications/.bettergestures-rollback.noindex/BetterGestures.app/Contents/Info.plist"
```

Quit BetterGestures, run `make rollback`, and open `~/Applications/BetterGestures.app`. When both bundles are healthy, the command swaps the two copies, so the other version becomes the new rollback. Your saved gesture bindings live separately in `~/.config/better-gestures/config.json`.

<details>
<summary>Restore an older signed archive</summary>

Local ZIPs for builds 2, 3, 10, 17, 18 and 27 are kept under `rollbacks.noindex/`, each with an adjacent SHA-256 file. Build 27 was additionally archived before preparing the build 29 update, so rotating the regular rollback slot will not discard it. These backups survive `make clean`. Build 3, tagged `personal/v1.1.1-build.3`, is the last personally tested version before the icon update. To restore it, quit BetterGestures and run these commands from the repository.

```sh
(cd rollbacks.noindex && shasum -a 256 -c bettergestures-personal-1.1.1-build-3-b6ddd77.zip.sha256) && (
  restore_dir=$(mktemp -d) || exit 1
  trap 'rm -rf "$restore_dir"' EXIT
  ditto -x -k rollbacks.noindex/bettergestures-personal-1.1.1-build-3-b6ddd77.zip "$restore_dir" &&
    codesign --verify --strict --deep "$restore_dir/BetterGestures.app" &&
    make install-built APP_BUILD_DIR="$restore_dir"
)
```

</details>

## Development commands

| Command | Effect |
|---|---|
| `make test` | Run the regression tests |
| `make test-tools` | Check both acceptance builders and the controlled runner with inert compiler, signer and app-launch substitutes |
| `make test-packaging` | Run the tool checks and exercise failed builds, installation and rollback in a temporary directory |
| `make verify` | Test and sign a local candidate, then verify that its inputs stayed identical throughout the run |
| `make app` | Build and sign the local app bundle |
| `make install-built` | Install the signed bundle already in `APP_BUILD_DIR` to `INSTALL_DIR` (default `~/Applications`) |
| `make rollback` | Restore the previous signed copy from the rollback slot beside the installed app |
| `make stop` | Ask the installed copy to quit, including when its menu bar icon is hidden |
| `make run` / `make settings` | Install and launch the app, optionally opening Settings |
| `make debug` / `make logs` | Build, install and launch with raw touch logging, or follow the running app's unified logs |
| `make clean` | Clear SwiftPM build products from its recognized `.build/` cache. Preserve staged apps, releases, ZIP links, validation records, rollbacks and other files under `build/` and `build.noindex/`. |
| `make release` | Build a universal archive for distribution using Developer ID signing and Apple's notary service |

A successful release puts the signed app, matching ZIP, archive checksum and build-input digest together in `build.noindex/releases/<version>-build-<build>/`. The ZIP link for each marketing version points to its highest published build. An identical retry verifies the saved app, archive, source digest and executable before restoring the link, and skips a second notarization. Concurrent attempts to publish the same build share that result. A later build is verified before an older one can be added to the release directory. An unrelated file at the link path is preserved. Changed inputs, including the bundled upstream `LICENSE`, require a new build number. Local builds can continue to use `build.noindex/BetterGestures.app` independently. The installer and rollback command check a destination's bundle identity before replacing it.

### Acceptance runs

For a new acceptance run, use a checkout containing the build 31 Git commit `81af6f9` and a fresh output directory. After moving the checkout to another Mac, run `make verify` there so the Finder trial can verify the signed executable at the absolute path recorded by the build. The [controlled receiver](Support/FocusAcceptance/README.md) checks event recipients and timing. The [Finder Quick Look trial](Support/QuickLookAcceptance/README.md) checks that ⌘W closes a sample preview and leaves the Finder window behind it open.

The optional queue stress test simulates stalled capture and UI delivery in memory. To run it separately and keep its results:

```sh
stress_dir=$(mktemp -d)
BG_ROUTING_STRESS_OUTPUT="$stress_dir/queue.json" swift test --filter measureBlockedActionBursts
```

Completed controlled runs keep their original receipts and source snapshots. When a test run is retired, its four signed helper apps are archived under that build's `closeout/helpers/`. The adjacent `index.json` records their original paths and ZIP checksums.

## Gestures

| Config key | Gesture |
|---|---|
| `threeFingerTap` / `fourFingerTap` / `fiveFingerTap` | Short, still tap with 3 / 4 / 5 fingers |
| `threeFingerDoubleTap` / `fourFingerDoubleTap` / `fiveFingerDoubleTap` | Two taps in a row. When mapped, the single tap with the same finger count waits `doubleTapWindow` for the second tap |
| `threeFingerHold` / `fourFingerHold` / `fiveFingerHold` | Rest 3 / 4 / 5 fingers without moving; fires while they are still down |
| `tipTapRight` / `tipTapLeft` | One finger rests, another taps to its right / left (repeatable) |
| `twoAnchorTipTapRight` / `Left` | Two fingers rest, a third taps to the right / left |
| `twoFingerTipTapRight` / `Left` | One finger rests, two fingers tap together to the right / left |
| `threeFingerClick` / `fourFingerClick` / `fiveFingerClick` | Press the trackpad down (physical click) with 3 / 4 / 5 fingers on it. When mapped, the click itself never reaches the app |

Only assigned gestures are recognized, including in Settings preview. With just the single tap assigned, two quick three-finger taps produce two separate Command-clicks on the default mapping. Assigning the corresponding double tap enables its waiting window. macOS handles trackpad swipes.

Each trackpad is tracked separately. Only contacts in the `making` or `touching` phase participate. On the built-in trackpad the palm filter examines the bottom 6%, the outer 6% on either side and the lower corners (outer 8% and bottom 12%). It considers how far apart the contacts are and when they landed. A hand resting at the edge can be confirmed after 100 ms when a small group of fingertips lands well inside the pad. A palm arriving during a gesture needs corroborating finger movement or landing order. Four contacts landing together and remaining still keep their four-finger count.

A two-resting-finger TipTap can temporarily exclude a distant edge contact before it qualifies for all gestures. Live outlines that contact and shows separate TipTap and physical-click counts while they differ. A late correction cannot issue a shortcut by itself. A palm confirmed across gestures stays excluded until lift. External trackpads keep their ordinary finger counting. Magic Mouse is ignored.

A hold requires the fingers to remain inside the movement tolerance throughout the hold. A two-finger TipTap requires a frame where both tapping fingers are down. Physical clicks are attributed to their trackpad using the event’s sending HID service. A mouse or an unidentified press passes through. After a trackpad button is released, fingers that are still resting can support a fresh TipTap.

## Settings window

Choose **Settings…** (⌘,) from the menu bar icon. If the icon is hidden, reopen BetterGestures from Applications.

- **Gestures** groups the actions by gesture type and highlights recognized gestures. Click a field to record a physical key combination, or use its adjacent menu to choose a preset or **⌘ + Click**. When a keyboard shortcut is assigned, that menu also offers **Focus window under pointer first**.
- **Live** shows finger positions and orders gestures by recognition time. The display wakes on touch, button or device changes, coalesces updates to at most about 60 Hz, and sleeps after the last update. While a trackpad button is held, a label on that trackpad shows why TipTap is paused. A queued action updates its original row when it finishes. The row shows the action, the delivery or rejection reason, and the elapsed time for each stage reached: recognition, capture, queue and dispatch. Terminal gesture logs also include capture, queue and dispatch durations; a dash means the stage was not reached. An arrow beside the keys means BetterGestures posted the shortcut.
- **Tuning**: recognition thresholds as sliders, applied immediately.
- **General** shows menu bar, permission, launch at login, device, configuration and debug logging settings.

Enable **Settings → General → Status → Hide menu bar icon** to hide the icon while gestures and application shortcuts continue running. Turn the switch off to show the icon again. The preference survives restarts. Launching at login keeps Settings closed.

**Settings → General → Optimize three-finger dragging** is off by default. With macOS three-finger dragging enabled on the built-in trackpad, turn it on to drop at the pointer when any one of the three fingers lifts. macOS handles the initial drag. If it continues sending movement from a drag that already ended, moving three fingers together again starts a new drag. Keeping two fingers resting and tapping at the side triggers your assigned TipTap. The lift that ends the drag does not trigger a shortcut. This option also applies when you physically press and drag with all three fingers. Switch it off to restore the usual two-finger continuation.

While Settings is in front, recognized trackpad gestures highlight their rows and their shortcuts stay in preview. Assigned physical clicks are consumed in preview. Unassigned clicks pass through to macOS. Leaving preview discards pending taps. Ordinary contacts already on the trackpad must lift before starting another gesture. An active optimized drag can continue across the change of foreground, end on the first lift, and leave the other two fingers available for a fresh TipTap. Disabling gestures, entering preview, changing the bindings, switching to an excluded app or rescanning devices cancels queued gesture actions. A foreground app change also cancels ordinary queued shortcuts and any lifted tap still waiting for a possible double tap. The two global application hotkeys remain active.

## Config

Gesture bindings, recognition thresholds and excluded application bundle IDs live in `~/.config/better-gestures/config.json`. macOS user preferences store menu bar visibility, gesture enablement, debug logging and the app’s **Optimize three-finger dragging** switch. macOS controls native three-finger dragging separately under **Accessibility → Pointer Control → Trackpad Options**.

A missing JSON file is initialized with the personal defaults. If the app starts with an unreadable or malformed file, gesture actions and input filtering stay paused. Edit the file and press **Reload** in General to resume. A failed reload during use keeps the last successfully loaded mappings. Before saving a gesture or tuning change over a malformed file in that case, the app backs up its contents to `config.json.bak`.

```json
{
  "gestures": {
    "threeFingerTap": "cmd+click",
    "twoAnchorTipTapLeft": "focus+cmd+w",
    "twoAnchorTipTapRight": "focus+cmd+t"
  },
  "excludedBundleIDs": ["com.example.ExcludedApp"]
}
```

Supported modifiers are `cmd`, `shift`, `alt`/`opt`, `ctrl` and `fn`. Key names refer to physical US ANSI positions. For example, `]` and `keycode:30` identify the same key. On a different layout, record the physical key in Settings or use its raw key code. Arrow, function and numeric keypad keys carry their corresponding hardware flags when sent.

Older configurations load with their existing tap, TipTap, hold and click bindings. A subsequent settings edit removes retired swipe entries while preserving unrelated fields.

When saving from Settings, BetterGestures reads the current file and merges edits to different fields. If an external editor changed the same field, Settings keeps the value on disk and identifies the conflict. You can then reapply the change. Recording a shortcut transfers keyboard capture to that field; leaving the window ends recording.

The optional `tuning` section overrides thresholds; missing fields keep their defaults. Times are in seconds. Horizontal distances are fractions of the trackpad width, and vertical distances are fractions of its height. Tuning shows both physical distances for the selected reference device. Invalid thresholds produce a configuration error that identifies the field.

| Field | Default | Meaning |
|---|---|---|
| `tapMaxDuration` | 0.35 | Tap: first finger down → last finger up |
| `tapMaxMovement` | 0.03 | Tap: maximum movement of any finger |
| `doubleTapWindow` | 0.25 | Double tap: maximum gap between the two taps |
| `holdDuration` | 0.5 | Hold: time to stay still |
| `holdMaxMovement` | 0.03 | Hold: maximum movement of any finger |
| `tipTapAnchorMinHold` | 0.15 | Time the resting fingers must stay within the movement tolerance before a TipTap |
| `tipTapAnchorMaxMovement` | 0.02 | Movement tolerance for each resting finger before and during a TipTap |
| `tipTapMaxDuration` | 0.30 | TipTap: maximum time the tapping finger stays down |
| `tipTapMaxMovement` | 0.03 | TipTap: maximum movement of the tapping finger |
| `tipTapPairWindow` | 0.08 | Two-finger TipTap: the second tapping finger must land within this time |

## Signing and Accessibility permission

macOS ties the Accessibility permission to the code signature's *designated requirement*. With ad-hoc signing that is the binary's hash, so every build loses the permission. `Support/build-app.sh` signs with your `Apple Development` certificate instead; the requirement then is the bundle id plus the certificate name and stays the same across builds.

To use another identity: `SIGN_IDENTITY="<name or SHA-1>" make install`. Without a certificate use `SIGN_IDENTITY=- make install` (ad-hoc) and grant the permission again after each build.

`make debug` builds the current checkout, installs it, then launches that copy through LaunchServices with raw touch logging enabled and streams its output to Terminal. Accessibility permission belongs to the signed application. Quit from the menu bar to end the debug session. To inspect a copy already running, enable raw touch logging in General and use `make logs`.

## Project layout

- `Sources/GestureCore/` holds the touch-frame model, palm filtering, gesture recognition, configuration and shortcut parsing. It has no AppKit dependency.
- `Sources/MultitouchBridge/` loads the private framework and delivers contact frames to Swift. The app rescans devices on connection changes or wake. The `MTTouch` layout comes from [OpenMultitouchSupport](https://github.com/Kyome22/OpenMultitouchSupport).
- In `Sources/BetterGestures/`, `TouchPipeline.swift` coordinates each device’s touch and button state. `TouchPipeline+Live.swift` delivers changed snapshots to the Live pane. `NativeDragReleaseTracker.swift` checks finger movement, while `InputFilter.swift` and `DragOwnership.swift` route the original and generated mouse sequences.
- `GestureActionDispatcher.swift` reserves actions in recognition order, coordinates target capture and dispatches them on the serial shortcut queue. `ShortcutSender.swift` and `PointerWindow.swift` validate the recipient and send the input. `ConfigStore.swift` merges configuration edits. `ApplicationHotKeys.swift` manages the two app-launch shortcuts.
- `Support/` contains the bundle metadata, string catalog and editable Icon Composer document. `build-app.sh` assembles and signs the app, `verify-build.zsh` records the verification run, `publish-app.swift` handles local installation and rollback, and `release.sh` prepares the notarized distribution archive. The menu bar icon is drawn in `Sources/BetterGestures/UI/MenuBarIcon.swift`.

<details>
<summary>Earlier personal builds and validation</summary>

Local evidence for these builds is kept under `build.noindex/validation/build-<number>/` when available.

| Build | Record |
|---|---|
| 24–26 | Build 24 introduced early release. Build 25 recovered rapid three-finger movement while macOS was still sending the previous drag number. Its built-in trackpad trial produced six re-drags and its app log recorded **14 preview TipTaps** (9 right, 5 left). Build 26 added cleanup for interrupted or late mouse events and reproduced all six re-drags offline. |
| 21–23 | Build 21 was tested on hardware for left/right TipTaps, haptic feedback and three-finger dragging. Build 22 consolidated snapshot locking and passed 218 Swift tests, plus a separate 49-test Thread Sanitizer run. Build 23 passed 221 Swift tests and the bridge and packaging checks. Its recorded palm/control inputs and derived variations were replayed offline. |
| 17–19 | Build 18 passed 201 Swift tests and recovered three left and three right TipTaps from the recorded palm sequence. A dedicated AppKit receiver accepted 48 actions per version in the build 17/18 comparison. Build 19 passed 207 Swift tests and reproduced the same six TipTaps on both the palm and control recordings. Builds 18 and 19 also passed their bridge and packaging suites. |
| 13–16 | Build 16 passed 181 Swift tests, the C bridge tests and isolated packaging/recovery checks. On macOS 27.3 a dedicated receiver took one ⌘W, one ⌘T and one Command-click performed on the built-in trackpad. The Safari/Bilibili playback check was last performed with build 13 (`personal/v1.1.8-build.13`). |

The [upstream Settings screenshot](docs/settings.png) illustrates the original edition’s example bindings.

</details>

## Translations

UI strings are keyed by their Turkish source text in `Support/Localizable.xcstrings`. After changing UI text run `make strings` to add new keys to the catalog, then translate them in Xcode or by editing the JSON.

## License

MIT. See [LICENSE](LICENSE).
