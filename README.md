# BetterGestures

This personal macOS menu bar app maps trackpad gestures to shortcuts. With the default mappings, a third finger tapping to the left or right of two resting fingers sends ⌘W or ⌘T to the window under the pointer. A three-finger tap sends a Command-click. The built-in trackpad and Magic Trackpad are supported. Early release and rapid re-drag are optional features for the built-in trackpad.

Record a keyboard shortcut for each gesture or choose the ⌘ + Click preset. Settings includes a live contact display and a gesture history with delivery outcomes. The interface is available in English, Türkçe, Deutsch, Español, Français, 日本語 and 简体中文.

## Current personal build

Build 55 is the daily installation. The local build 55 source baseline is `434b300`. Build 56 is a separate verification candidate with keyboard event construction tests and a signed startup check. Links under `build.noindex/` refer to local validation archives kept outside Git.

### Installed build 55 and stable rollback

Build 55 (1.1.16) was installed on December 11, 2026. It keeps the per-gesture routing options, timing thresholds and configuration format. The signed candidate and the installed app both started with all five bindings, the built-in trackpad and a ready event filter. The original build 36 remains pinned. Installation record · Startup checks · [Module guide](docs/architecture-backlog.md)

## Previous builds

### Build 54 startup failure

Build 54 crashed during input-filter installation because its event-thread callback inherited main-actor isolation. Build 53 was temporarily restored. Build 55 passes explicitly sendable work to the event thread and adds a run-loop regression test. Use build 55 for the refactor. Startup failure · Build 54 controlled routing measurements

### Build 53 installation record

Build 53 gives the final Command-click window lookup the time remaining in the gesture's 500 ms budget. After that lookup, it rechecks the window stack and foreground application before sending the two mouse events. In a controlled comparison, a 75 ms lookup succeeded on an unchanged target, while a window replacement, a foreground or stack change during the lookup, and a missed deadline each produced zero events. The installation and original build 36 rollback were verified on December 11, 2026. Closeout and verification

### Build 52 installation record


### Build 51 installation record

Build 51 refines two checks on queued pointer-targeted shortcuts. If Accessibility omits a window number, the sender can identify the selected window from unique matching AX and WindowServer geometry. If new input arrives while a gesture is queued, it checks the window that actually owns the keyboard. This lets a nonactivating panel take over even when the menu bar still belongs to the original application. Maintenance verification


### Build 50 installation record

Pointer-targeted shortcuts can follow a full-screen toolbar to its document window. BetterGestures checks the control at the gesture coordinate, the toolbar's window number and its Accessibility parent chain. The keyboard focus may also identify an intermediate group in that same chain. Before posting the shortcut, BetterGestures verifies that the captured toolbar still belongs to the same document and that the document has keyboard focus. A queued shortcut gives way when you select a different window. Candidate and acceptance results


### Build 49 installation record

BetterGestures 1.1.16 build 49 replaced build 47 in `~/Applications` on December 5, 2026. This was a local installation of the personal test build. The daily app runs as a single process. The running executable and complete installed bundle matched the signed candidate. All five bindings loaded and the configuration and preferences files were unchanged. The original build 36 remains pinned as the stable rollback. Installation record · [Rollback instructions](#roll-back)

Build 49 keeps build 48’s input and window protections. On a frame with no new fingers, pending TipTap or palm evidence to check, it skips that part of recognition. The recorded touch replay took about 17 ns less per frame with identical actions. A separate attempt to skip a window-focus query did not consistently improve actual key receipt and was discarded. Measurements and verification

Settings and gesture recognition stay in the same process. The memory experiments were diagnostic only. In the December 5 experiment, build 47 started at 15.8 MiB without opening Settings. At 30 and 60 seconds after the first close, it measured 45.5 MiB. A second close settled at 45.9 MiB. The much larger graphics peak during window opening subsided. Cold-process measurement · Repeated window cycles · Heap breakdown and same-process versus separate Settings experiments

### Maintenance candidate build 48

Build 48 revokes uncertain button ownership when the macOS input event tap is interrupted. A held three-finger TipTap cannot use the old permission through that gap. Normal drag handling and the per-gesture window option are unchanged. Build 49 includes this fix. Closeout and verification

### Previous daily build 47

BetterGestures 1.1.16 build 47 replaced build 45 in `~/Applications` on December 4, 2026. At that installation, the running process matched the verified candidate and loaded the four bindings then configured. The formal rollback slot retains the original build 36 app. Installation record · [Rollback instructions](#roll-back)

Build 47 added recognition feedback for a mapped three-resting-finger TipTap, matching the two-resting-finger behavior. When macOS three-finger dragging is enabled on the built-in trackpad, a stationary trio can receive an outside tap even after the trackpad starts reporting the left button down. This path never posts a mouse event. A moving drag keeps its existing behavior. See the build 47 acceptance record.

### Standalone test candidate 46

Build 46 introduced left and right TipTaps with three resting fingers and kept each shortcut’s window option. It was tested separately while build 45 was the daily installation. Candidate acceptance · Built-in trackpad results

### Previous daily build 45

BetterGestures 1.1.16 build 45 was installed in `~/Applications` on December 2, 2026. Its running executable matched the verified signed candidate. The formal rollback slot still holds the original build 36 App. Installation record

If you type or click in the same target window immediately after a close gesture, that gesture stops trying to return focus. A subsequent gesture can still return to the original window once the entire target closes. A verified surviving native tab keeps its identity when its window moves or its title changes. Switching away and back clears the association. Build 45 passed 37 controlled AppKit scenarios and five automated Messages-to-Finder trials. Acceptance report

### Previous test candidate 44

Build 44 introduced whole-window close detection and focus recovery from Finder's desktop after its last window closes. It was validated as a separate candidate while build 43 was installed. Build 44 acceptance

### Previous installed test build 43

Build 43 was the daily installation before build 45. At installation its running executable matched the signed candidate, and the stable rollback slot retained build 36. Build 43 installation record

During a close animation, WindowServer can still list the target after it has disappeared from the application's accessibility window list. If this prevents the first focus-return write, build 43 checks again within the original gesture's 500 ms observation period. A save sheet or a user-selected window keeps focus. If the initial system keyboard-focus query returns `cannotComplete`, BetterGestures can read it again within the existing 90 ms origin-capture budget and verify the exact window before activation. The local acceptance record is `build.noindex/validation/build-43/acceptance.md`.

### Previous test build 42

Build 42 checked for a save dialog before making the original window main, bringing its app forward, and raising the window. A visible dialog or an inconclusive check stopped the remaining steps. These checks shared the existing focus-return deadline. The local installation record is `build.noindex/validation/build-42/installation.json`.

### Previous test build 41

BetterGestures 1.1.16 build 41 recorded the gesture recognition time before looking up windows and checked for a save dialog before the first focus-return write. The signed candidate passed 377 Swift tests, the touch bridge tests and the packaging suite. The local installation record is `build.noindex/validation/build-41/installation.json`.

### Previous test build 40

During build 40 acceptance a single signed listener handled three physical left TipTaps from Messages, including a new close while the previous ChatGPT window was still listed offscreen. Each target closed, its sibling stayed open, and focus returned to the same Messages window. The build 40 installation record is `build.noindex/validation/build-40/installation.json`.

Each pointer-targeted ⌘W captures the window under the pointer, verifies that exact window has keyboard focus and posts one native shortcut to its process. The next gesture starts independently, including after an ignored command, an offscreen window, or normal editing in another app. The sender never queues a skipped gesture to close a window later.

If this gesture temporarily moved focus, a short return task can bring back the original window. Across apps it checks the foreground, keyboard window and dialogs. Within one app it also checks whether returning would prematurely change the key window. A new gesture can take over this temporary focus and inherit the original return window. History reports whether the key was posted and where focus ended. The receiving app decides what to close and when.

### Previous test build 39

`codex/restore-focus-after-close` starts at `37c8806`, the last commit before build 37. It uses build 36's window targeting. For `focus+cmd+w`, BetterGestures records the focused window, focuses the window under the pointer when needed, and sends one ⌘W. The receiving app decides whether to close its active tab or window, present a dialog, or ignore the shortcut.

When the target window closes, or its selected tab disappears and the remaining tabs can be verified, BetterGestures can return to the original window. Safari toolbar tabs are matched by their accessibility objects and owning window. Across apps, BetterGestures can also return after a short observation period while the temporary focus still belongs to this gesture. This includes apps that retain a closed window offscreen and select another window or have no key window. A save dialog keeps focus, and selecting another window takes precedence over automatic restoration.

A same-app close with no observable completion leaves the current window selected. BetterGestures skips gestures that would automatically select a sibling in that process until it observes completion or the process exits. A shortcut can still go directly to a window you have already selected. Gesture history records delivery and the result of restoration. The earlier background-delivery candidates are preserved on `personal/multitouch-mappings`.

### Stable rollback build 36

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

For `focus+cmd+w`, BetterGestures can return the keyboard to the exact original window after it confirms that the target window closed. Closing one tab or ignoring ⌘W leaves focus on the target. While that window or its verified native tab group stays selected, a later close gesture can still return to the original window. Typing or clicking inside the target stops the current automatic return. Choosing another window ends the association, including a switch away and back. Each close gesture sends at most one ⌘W. If the target asks whether to save or confirm closing, BetterGestures leaves the dialog focused for you to answer and ends that gesture's automatic return. Manually closing the remaining window never triggers a prior gesture's return.

If the system explicitly reports that its focus API is unsupported, BetterGestures uses its application-level window check. When both the system and the application explicitly return `AXError.noValue` for the focused element, BetterGestures reads the application's `AXFocusedWindow` and `AXFrontmost`. A numbered window or sheet must match the captured PID and window number. A sheet must match its own number. An explicitly minimized target cancels the action. A missing or unsupported minimized attribute can be covered by the WindowServer visibility check. BetterGestures confirms the target is on screen, rereads the focused window and active state, and confirms the target is still on screen before sending.

When the focused window has no readable window number, the double-`noValue` path still requires a unique geometry match, a standard nonmodal window and a valid nonminimized state. Invalid attribute values, conflicting focused elements and expired queries cannot authorize the shortcut. The receiving application decides how to handle each key combination.

Window routing finishes before BetterGestures presses Command or another shortcut modifier. The main key gets a paired press and release, and BetterGestures releases only the modifiers it owns. Ordinary foreground shortcuts retain their own recipient checks.

Starting with build 52, Command-click sends one left mouse-down and mouse-up with the Command flag at the original pointer position. It checks the receiving window, foreground app and action policy before posting the pair. A background window can receive a Command-click. This action leaves keyboard modifiers under the user's control.

For Bilibili in Safari, copy [Bilibili Recommendation Command Click.user.js](Userscripts/Bilibili%20Recommendation%20Command%20Click.user.js) into your Userscripts save directory, open the extension popup once, and reload the video page. The script lets Safari open Command-clicked recommendation covers and titles using its tab preference. A plain click still switches the video in the current player. The script works with the same gesture mapping and with a physical Command-click. [Userscripts installation and save directory](https://github.com/quoid/userscripts#scripts-directory)

A mapped TipTap with two or three resting fingers gives one haptic pulse when the tapping finger lifts and the gesture is recognized, including in Settings preview. The action can still be cancelled if its target changes. The default three-finger Command-click gives its pulse after the click is sent.

The config's `excludedBundleIDs` list contains the individual Chrome web app excluded in the original settings. Edit gesture actions in **Settings → Gestures**. The two application hotkeys and their target bundle IDs are defined in [ApplicationHotKeys.swift](Sources/BetterGestures/ApplicationHotKeys.swift). **Settings → General → Application Shortcuts** shows their registration status and lets you retry a conflict after the shortcut becomes available.

## Install the personal build

Use this checkout on an Apple Silicon Mac running macOS 15 or later. Build with Xcode 26 or later for Swift 6.2+, Icon Composer asset compilation, and the string catalog compiler. The userscript tests use Node.js with the built-in test runner. The default build signs with an Apple Development certificate. See [signing](#signing-and-accessibility-permission) for the other signing options.

1. Open Terminal in the repository and run `make app`. The signed application is written to `build.noindex/BetterGestures.app`. If you launched the app directly from this directory, quit it first or choose a separate `APP_BUILD_DIR`.
2. Quit BetterGestures from its menu. If the installed copy has a hidden menu bar icon, run `make stop` and wait for it to exit. Run `make install-built` to install that signed bundle into `~/Applications`. If you used a separate `APP_BUILD_DIR` in step 1, pass the same directory to `make install-built`.
3. Open `~/Applications/BetterGestures.app`. Grant that copy access in **System Settings → Privacy & Security → Accessibility**. The menu bar icon is visible by default.

The personal branch descends from upstream v1.1 (`4889439`). Both editions use the same configuration path. Keep a copy of your personal config before switching editions. [Upstream releases](https://github.com/ozberkdicle/BetterGestures/releases)

## Update the personal build

1. From the personal branch, check for upstream changes as described in [AGENTS.md](AGENTS.md). Compare relevant changes with the local implementation and select the commits or parts needed for the task.
2. For a change to the executable or bundled resources, increment the build number in `Support/Info.plist`. Run `make verify` in a logged-in desktop session with an existing valid configuration, enabled gestures, a connected trackpad and Accessibility access. Use a separate candidate directory. The default is `build.noindex`. If the daily listener is running and you want verification to quit and reopen it, use `make verify VERIFY_RESTART_DAILY=1`. Otherwise the startup check leaves a running copy alone and reports the conflict.

### Signed startup check

`make verify` runs the tests, builds the signed app and uses LaunchServices to start the candidate on its own. It sends no test gestures. The check consumes only the startup configuration count and device report. It checks the actual session event tap and process for three seconds after readiness, asks that app to quit, and checks that the personal configuration bytes are unchanged. The optional restart applies only to the running app at `~/Applications/BetterGestures.app`. It restores that app on failure as well as success. Run this check when a short pause in gesture handling is acceptable.

Each attempt has a fresh `<APP_BUILD_DIR>/validation/build-<number>/verify.*` directory. A full pass includes `startup.json`, `startup.log`, matching input manifests, `executable.sha256` and `PASS`. For a headless session, a first build without permissions or uninterrupted use of the installed listener, `make verify-build` runs the offline checks and creates only the `BUILD-PASS` marker. The desktop check covers launch and listener readiness. Physical touch recognition and actual shortcut recipients have their own tests.

## Roll back


Build, verification, release, installation and rollback commands reject output destinations inside the daily rollback directory before staging files there. This also covers paths reached through directory symlinks. The normal `make rollback` command reads the stable copy from that directory and restores it to `~/Applications`.

The publisher recognizes the stable bundle by its build, executable digest and signature and pins it under the daily installation's rollback directory. The verified copy in `build.noindex/candidates/build-36/BetterGestures.app` can seed a missing slot. An established pin prevents further rotation if the stable bundle is unavailable. A clean machine with no pin and no copy of that personal baseline uses the ordinary installation flow. To install an archived test build, run `make install-built` from this checkout with `APP_BUILD_DIR` pointing to the archived bundle's parent. Historical publisher scripts rotate the slot.

```sh
plutil -extract CFBundleVersion raw "$HOME/Applications/.bettergestures-rollback.noindex/BetterGestures.app/Contents/Info.plist"
```

Quit BetterGestures, run `make rollback`, and open `~/Applications/BetterGestures.app`. For the pinned daily installation the publisher restores a copy of build 36 and keeps the stable bundle in its slot. Ordinary build directories and unpinned installations use the previous signed version as a rotating rollback. Gesture bindings live separately in `~/.config/better-gestures/config.json`.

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
| `make test-tools` | Check the Focus and Quick Look builders, the controlled runner, and the close/return runner’s preflight recovery with isolated fixtures |
| `make test-packaging` | Run the tool checks and exercise failed builds, installation and rollback in a temporary directory |
| `make verify` | Verify the signed candidate including [a desktop startup check](#signed-startup-check) |
| `make verify-build` | Test the inputs and signed bundle without launching the candidate |
| `make app` | Build and sign the local app bundle |
| `make install-built` | Install the signed bundle already in `APP_BUILD_DIR` to `INSTALL_DIR` (default `~/Applications`) |
| `make rollback` | Restore the signed copy in the rollback slot; the pinned daily slot keeps build 36 |
| `make stop` | Ask the installed copy to quit, including when its menu bar icon is hidden |
| `make run` / `make settings` | Install and launch the app, optionally opening Settings |
| `make debug` / `make logs` | Build, install and launch with raw touch logging, or follow the running app's unified logs |
| `make clean` | Clear SwiftPM build products from its recognized `.build/` cache. Preserve staged apps, releases, ZIP links, validation records, rollbacks and other files under `build/` and `build.noindex/`. |
| `make release` | Build a universal archive for distribution using Developer ID signing and Apple's notary service |

A successful release puts the signed app, matching ZIP, archive checksum and build-input digest together in `build.noindex/releases/<version>-build-<build>/`. The ZIP link for each marketing version points to its highest published build. An identical retry verifies the saved app, archive, source digest and executable before restoring the link, and skips a second notarization. Concurrent attempts to publish the same build share that result. A later build is verified before an older one can be added to the release directory. An unrelated file at the link path is preserved. Changed inputs, including the bundled upstream `LICENSE`, require a new build number. Local builds can continue to use `build.noindex/BetterGestures.app` independently. The installer and rollback command check a destination's bundle identity before replacing it.

### Acceptance runs

To review build 47 on this machine, start with the acceptance record and its offline verification of the manual trackpad session. These files live in the local build archive. For a new check of the shortcut editor and row menus, use the [isolated settings window](Support/GestureSettingsAcceptance/README.md).

For repeated ⌘W gestures, use the controlled AppKit windows to verify which window receives each key, what closes, and where keyboard focus ends up. [Close and return acceptance](Support/RestoreCloseAcceptance/README.md)

The controlled receiver and Finder Quick Look trials default to build 31. For matching modern routing behavior, the controlled receiver also supports the verified build 53 source archive. See its instructions for the two benchmark orders. Use a checkout containing commit `81af6f9` and a fresh output directory. After moving the checkout to another Mac, run `make verify` there so the Finder trial can verify the signed executable at the absolute path recorded by the build. These trials check event recipients and timing, and whether closing a sample preview preserves the Finder window behind it. [Controlled receiver](Support/FocusAcceptance/README.md) · [Finder Quick Look](Support/QuickLookAcceptance/README.md)

The optional queue stress test simulates stalled capture and UI delivery in memory. To run it separately and keep its results:

```sh
stress_dir=$(mktemp -d)
BG_ROUTING_STRESS_OUTPUT="$stress_dir/queue.json" swift test --filter measureBlockedActionBursts
```

Completed controlled runs keep their original receipts and source snapshots. The build 54 helper index identifies its archive at the root of the validation directory. Earlier helper archives use the corresponding build’s `closeout/` directory. The build 50 closeout index includes the archive and original-path restore command for that build. The build 49 index records the paths and ZIP checksums for four focus-race helpers and five helpers in each of two A/B runs.

## Gestures

| Config key | Gesture |
|---|---|
| `threeFingerTap` / `fourFingerTap` / `fiveFingerTap` | Short, still tap with 3 / 4 / 5 fingers |
| `threeFingerHold` / `fourFingerHold` / `fiveFingerHold` | Rest 3 / 4 / 5 fingers without moving; fires while they are still down |
| `tipTapRight` / `tipTapLeft` | One finger rests, another taps to its right / left (repeatable) |
| `twoAnchorTipTapRight` / `Left` | Two fingers rest, a third taps to the right / left |
| `threeAnchorTipTapRight` / `threeAnchorTipTapLeft` | Three fingers rest, a fourth finger taps outside them on the right / left |
| `threeFingerClick` / `fourFingerClick` / `fiveFingerClick` | Press the trackpad down (physical click) with 3 / 4 / 5 fingers on it. When mapped, the click itself never reaches the app |

Only assigned gestures are recognized, including in Settings preview. Each completed single tap fires on lift. Two quick three-finger taps produce two separate Command-clicks on the default mapping. macOS handles trackpad swipes.

Each trackpad is tracked separately. Only contacts in the `making` or `touching` phase participate. On the built-in trackpad the palm filter examines the bottom 6%, the outer 6% on either side and the lower corners (outer 8% and bottom 12%). It considers how far apart the contacts are and when they landed. A hand resting at the edge can be confirmed after 100 ms when a small group of fingertips lands well inside the pad. A palm arriving during a gesture needs corroborating finger movement or landing order. Four contacts landing together and remaining still keep their four-finger count.

A two-resting-finger TipTap can temporarily exclude a distant edge contact before it qualifies for all gestures. Live outlines that contact and shows separate TipTap and physical-click counts while they differ. A late correction cannot issue a shortcut by itself. A palm confirmed across gestures stays excluded until lift. External trackpads keep their ordinary finger counting. Magic Mouse is ignored.

A hold requires the fingers to remain inside the movement tolerance throughout the hold. For a TipTap, every resting finger must settle before the tapping finger lands. Tap outside the resting fingers on either side and lift. You can repeat or alternate sides while the resting fingers stay down. An ambiguous four-contact attempt is skipped. For a left press on the built-in trackpad, the three original fingers must already have settled when the press starts. They must stay within 1.5 mm individually and within 1 mm of average translation. After movement exceeds these bounds, that press cannot trigger the exception, even after it stops. Other buttons, a mapped physical click, an uncertain palm or a break in the input sequence also block it. A deliberate stationary left press followed by the same outside tap can qualify. The fourth finger still has to make contact and lift inside the configured TipTap duration. Three-finger Hold and the three-resting-finger TipTaps cannot be assigned together. Both TipTap directions can be assigned independently. Physical clicks are attributed to their trackpad using the event’s sending HID service. A mouse or an unidentified press passes through. After a trackpad button is released, fingers that are still resting can support a fresh TipTap.

## Settings window

Choose **Settings…** (⌘,) from the menu bar icon. If the icon is hidden, reopen BetterGestures from Applications.

- **Gestures** groups the actions by gesture type and highlights recognized gestures. Click the field to record a physical key combination or use the adjacent menu to choose **⌘ + Click**. Escape can be recorded. Use **Cancel** or leave the field to abandon a recording. The × button clears the binding. When a keyboard shortcut is assigned, its menu also offers **Focus window under pointer first**. Re-recording preserves that setting. Only an enabled window option with exactly ⌘W can return focus after an entire target window closes. macOS can intercept a shortcut already assigned to a system action. On this Mac, F18 switched input sources and the test window received no F18 events. Changing only the temporary gesture binding to J delivered the key to the window. Physical shortcut test
- **Live** shows finger positions and orders gestures by recognition time. The display wakes on touch, button or device changes, coalesces updates to at most about 60 Hz, and sleeps after the last update. A label shows which trackpad button is held. A queued action updates its original row when it finishes. The row shows the action, the delivery or rejection reason, and the elapsed time for each stage reached: recognition, capture, queue and dispatch. Terminal gesture logs also include capture, queue and dispatch durations; a dash means the stage was not reached. An arrow beside the keys means BetterGestures posted the shortcut.
- **Tuning**: recognition thresholds as sliders, applied immediately.
- **General** shows menu bar, permission, launch at login, device, configuration and debug logging settings.

Enable **Settings → General → Status → Hide menu bar icon** to hide the icon while gestures and application shortcuts continue running. Turn the switch off to show the icon again. The preference survives restarts. Launching at login keeps Settings closed.

**Settings → General → Optimize three-finger dragging** is off by default. With macOS three-finger dragging enabled on the built-in trackpad, turn it on to drop at the pointer when any one of the three fingers lifts. macOS handles the initial drag. If it continues sending movement from a drag that already ended, moving three fingers together again starts a new drag. Keeping two fingers resting and tapping at the side triggers your assigned TipTap. The lift that ends the drag does not trigger a shortcut. This option also applies when you physically press and drag with all three fingers. Switch it off to restore the usual two-finger continuation.

While Settings is in front, recognized trackpad gestures highlight their rows and their shortcuts stay in preview. Assigned physical clicks are consumed in preview. Unassigned clicks pass through to macOS. Ordinary contacts already on the trackpad must lift before starting another gesture. An active optimized drag can continue across the change of foreground, end on the first lift, and leave the other two fingers available for a fresh TipTap. Disabling gestures, entering preview, changing the bindings, switching to an excluded app or rescanning devices cancels queued gesture actions. A foreground app change also cancels ordinary queued shortcuts. The two global application hotkeys remain active.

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

Opening an existing configuration preserves its bytes, active shortcuts, per-row window options and tuning. A subsequent settings edit removes retired swipe, double-tap and two-tapper bindings and their obsolete thresholds. Their actions are never reassigned to a different gesture. If a hand-edited file assigns three-finger Hold and a three-resting-finger TipTap together, Hold remains active. Settings shows the conflicting assignments so you can clear either side.

When saving from Settings, BetterGestures reads the current file and merges edits to different fields. If an external editor changed the same field, Settings keeps the value on disk and identifies the conflict. You can then reapply the change. Recording a shortcut transfers keyboard capture to that field; leaving the window ends recording.

The optional `tuning` section overrides thresholds; missing fields keep their defaults. Times are in seconds. Horizontal distances are fractions of the trackpad width, and vertical distances are fractions of its height. Tuning shows both physical distances for the selected reference device. Invalid thresholds produce a configuration error that identifies the field.

| Field | Default | Meaning |
|---|---|---|
| `tapMaxDuration` | 0.35 | Tap: first finger down → last finger up |
| `tapMaxMovement` | 0.03 | Tap: maximum movement of any finger |
| `holdDuration` | 0.5 | Hold: time to stay still |
| `holdMaxMovement` | 0.03 | Hold: maximum movement of any finger |
| `tipTapAnchorMinHold` | 0.15 | Time the resting fingers must stay within the movement tolerance before a TipTap |
| `tipTapAnchorMaxMovement` | 0.02 | Movement tolerance for each resting finger before and during a TipTap |
| `tipTapMaxDuration` | 0.30 | TipTap: maximum time the tapping finger stays down |
| `tipTapMaxMovement` | 0.03 | TipTap: maximum movement of the tapping finger |

## Signing and Accessibility permission

macOS ties the Accessibility permission to the code signature's *designated requirement*. With ad-hoc signing that is the binary's hash, so every build loses the permission. `Support/build-app.sh` signs with your `Apple Development` certificate instead; the requirement then is the bundle id plus the certificate name and stays the same across builds.

To use another identity: `SIGN_IDENTITY="<name or SHA-1>" make install`. Without a certificate use `SIGN_IDENTITY=- make install` (ad-hoc) and grant the permission again after each build.

`make debug` builds the current checkout, installs it, then launches that copy through LaunchServices with raw touch logging enabled and streams its output to Terminal. Accessibility permission belongs to the signed application. Quit from the menu bar to end the debug session. To inspect a copy already running, enable raw touch logging in General and use `make logs`.

## Project layout

- `Sources/GestureCore/` holds the touch-frame model, palm filtering, gesture recognition, configuration and shortcut parsing. It has no AppKit dependency.
- `Sources/MultitouchBridge/` loads the private framework and delivers contact frames to Swift. The app rescans devices on connection changes or wake. The `MTTouch` layout comes from [OpenMultitouchSupport](https://github.com/Kyome22/OpenMultitouchSupport).
- `AppState` decides when to listen. `TrackpadMonitoring` owns device scans, retries and click maps. `GestureConfigEditor` applies edits through `ConfigStore` for Settings and its isolated test window. The settings list displays configured bindings, including conflicts, but the recognizer receives only active bindings. `ApplicationHotKeys` manages the two independent app-launch shortcuts.
- `TouchPipeline` orders input and mode changes under a lock. It releases that lock before window capture or shortcut delivery. `TouchPipeline+Live` coalesces updates for a visible Live pane. The UI does not issue the gesture’s keyboard or mouse events.
- `InputFilter` and `DragOwnership` match native presses and releases. `TrackpadFrameSample` shares continuity checks between native dragging and stationary three-finger presses. The stationary exception requires numbered frames and retains the original finger identities in `StationaryThreeAnchorPress`. A gap in button observation revokes an old press’s eligibility.
- `GestureActionDispatcher` reserves actions in recognition order. `ShortcutSender` pairs capture with cancellation. `ShortcutRouter` selects the route and shares its window coordinator with both input paths. `KeyboardEventSender` balances key chords and `CommandClickSender` posts tagged mouse pairs. Only exact pointer-targeted ⌘W enters the close-and-return path. `WindowLookup` reads Accessibility attributes. `PointerWindow` and `WindowFocus` verify the target. `CloseWindowCoordinator` owns the return decision and `CloseWindowEnvironment` reads live window and dialog state. Keep fresh checks across asynchronous work and focus changes.
- `Support/` contains the bundle metadata, string catalog and editable Icon Composer document. `build-app.sh` assembles and signs the app, `verify-build.zsh` records the verification run, `publish-app.swift` handles local installation and rollback, and `release.sh` prepares the notarized distribution archive. The menu bar icon is drawn in `Sources/BetterGestures/UI/MenuBarIcon.swift`.

<details>
<summary>Earlier personal builds and validation</summary>

Local evidence for these builds is kept under `build.noindex/validation/build-<number>/` when available.

| Build | Record |
|---|---|
| 24–26 | Build 24 introduced early release. Build 25 recovered rapid three-finger movement while macOS was still sending the previous drag number. Its built-in trackpad trial produced six re-drags and its app log recorded **14 preview TipTaps** (9 right, 5 left). Build 26 added cleanup for interrupted or late mouse events and reproduced all six re-drags offline. |
| 21–23 | Build 21 was tested on hardware for left/right TipTaps, haptic feedback and three-finger dragging. Build 22 consolidated snapshot locking and passed 218 Swift tests, plus a separate 49-test Thread Sanitizer run. Build 23 passed 221 Swift tests and the bridge and packaging checks. Its recorded palm/control inputs and derived variations were replayed offline. |
| 17–19 | Build 18 passed 201 Swift tests and recovered three left and three right TipTaps from the recorded palm sequence. A dedicated AppKit receiver accepted 48 actions per version in the build 17/18 comparison. Build 19 passed 207 Swift tests and reproduced the same six TipTaps on both the palm and control recordings. Builds 18 and 19 also passed their bridge and packaging suites. |
| 13–16 | Build 16 passed 181 Swift tests, the C bridge tests and isolated packaging/recovery checks. On macOS 27.3 a dedicated receiver took one ⌘W, one ⌘T and one Command-click performed on the built-in trackpad. Build 13 (`personal/v1.1.8-build.13`) passed the Safari/Bilibili playback check for the earlier keyboard-based Command-click. |

The [historical upstream Settings screenshot](docs/settings.png) shows the original edition’s example bindings, Double tap and swipe groups. For the four gesture groups and shortcut editor in the installed personal version, see [Gestures](#gestures) and [Settings window](#settings-window).

</details>

## Translations

UI strings are keyed by their Turkish source text in `Support/Localizable.xcstrings`. After changing UI text run `make strings` to add new keys to the catalog, then translate them in Xcode or by editing the JSON.

## License

MIT. See [LICENSE](LICENSE).
