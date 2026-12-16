# BetterGestures

This personal macOS menu bar app maps trackpad gestures to shortcuts. With the default mappings, a third finger tapping to the left or right of two resting fingers sends ⌘W or ⌘T to the window under the pointer. A three-finger tap sends a Command-click. The built-in trackpad and Magic Trackpad are supported. Early release and rapid re-drag are optional features for the built-in trackpad.

Record a keyboard shortcut for each gesture or choose the ⌘ + Click preset. Settings includes a live contact display and a gesture history with delivery outcomes. The interface is English only from build 58 onward.

## Current personal build


Local shortcuts with Focus off still use the macOS event stream. [Universal Control](#universal-control) adds an optional Karabiner keyboard path for the other device.

[Mappings](#local-multitouch-mappings) · [Settings](#settings-window) · [Configuration](#config) · [Updating the app](#update-the-personal-build) · [Development roadmap](docs/architecture-backlog.md#后续开发计划) · [Build history](#previous-builds)

### Build 81 isolates candidate launches and prevents duplicate listeners

The app takes a per-user lock before initializing SwiftUI, touch capture, haptics or hotkeys. A second launch exits before it can process a gesture. The kernel releases the lock on exit. The file stays in Application Support and should be left in place. The installed app checks its login status at startup. A test copy never queries or changes login or helper registrations. It can connect to the installed keyboard helper through the existing authenticated channel.

Startup checks verified the user login item throughout the test. Eight concurrent launches produced one listener. Installed checks covered attempts from both paths. Gesture timings and Settings preview rules are unchanged.

### Build 80 protects hover and mouse input during a gesture

A delayed mouse event cannot restart a hover that a gesture superseded. New movements keep a separate window lookup budget. Cancelled Settings activations preserve pending focus returns. Mouse button checks now cover middle and side buttons, simultaneous use of the same button across devices and the virtual button used by Universal Control.

Checks include 704 Swift tests, 40 window cases, five close cases and replay of 13,736 frames. Controlled delivery used the same five bindings on builds 79 and 80. The reverse mixed sequence had a slower 95th percentile for repeated Back. The larger Back-only comparison is recorded separately. Installed checks cover Spotlight over News and a separate nonactivating panel. Tests simulated iPad transfers and simultaneous button presses across devices.

### Build 79 combines hover with gesture focus

**Focus Follows Mouse**, each gesture’s **Focus window under pointer first**, the two native overview options and **Restore focus after ⌘W** are independent. Existing saved Focus options take effect while Hover is on. See [window routing](#window-routing-and-focus) and [cross-device focus](#universal-control).

Verification covered 697 Swift tests, the signed settings controls, 40 window cases and five close cases. Touch replay reproduced all 101 mapped events on the same frames. In controlled timing comparisons, both full mixed runs showed higher 95th percentile receipt times for Back. Both larger Back-only comparisons met the original limits. These trials used the same pointer-focused bindings on both builds. They do not measure the old global-key path. Installed checks covered Spotlight over News and a separate nonactivating panel. Device crossings and touch input were simulated.

### Build 78 keeps the original window active under a key panel

When a panel already has keyboard focus, hovering over it leaves the foreground app active. For example, News keeps its colored window controls while Spotlight accepts input. Other windows, including ordinary floating windows, still receive focus on hover.

Validation covered 674 Swift tests, Spotlight over Codex and a separate AppKit panel. Installed checks used synthetic mouse events on the live desktop with a 0.05 second delay. They covered Spotlight over News, the independent panel, an ordinary floating window and a window under a click-through overlay.

### Build 77 stationary hover on both devices


Validation covered 673 Swift tests, three rounds of 86 selected checks, six Mac window transitions and 13,736 replayed frames. Two Mac trials used ten successive movements within a window before stopping. The previous build could request a device change while the pointer was still moving.

### Build 76 consistency and recovery

Ten physical round trips confirmed all 20 keyboard transfers with a 100 ms delay. The median observed ownership change took 114 ms toward iPad and 104 ms back to Mac. These timings include the configured dwell. iPadOS chooses its own window.

Touch recognition, Live and drag handling share checks for invalid samples. Continuous contacts on the same trackpad survive repeated rescans and partial device recovery without creating a second gesture. Window routing shares hit and identity checks, and a click during the last device query cancels a pending Command-click. The app and helper share the same keyboard ownership rules. A cancelled transfer stays cancelled even while the helper is preparing.

The settings editor keeps the original bytes when restoring the last valid configuration without edits. It also accepts a matching edit already made by another editor. Hotkey status follows the actual registration.

Verification includes 659 Swift tests, three additional runs of 282 selected tests, isolated Settings editing, 40 window cases, five ⌘W settings cases and six Mac Hover transitions with the user's 0.10 second delay. Offline replay matched all 101 binding events across 13,736 frames. Device interruptions and invalid sensor samples were simulated.

### Build 75 bidirectional device focus

Six physical round trips confirmed all 12 keyboard transfers with a 90 ms delay. Median pointer-to-keyboard transitions were 103 ms to iPad and 96 ms back to Mac, including the delay. Live sampling could not verify individual window numbers on return. The separate controlled Mac trials checked actual window identity.

[PointerDwell](Sources/BetterGestures/PointerDwell.swift) tracks elapsed time, movement intervals, deadlines, cancellation and resumption for both Mac window focus and Universal Control. The existing Focus delay applies to both directions. A short crossing cancels the device request. If the keyboard is already on the destination device, no virtual button is needed. Returning to Mac still uses the native window hit test.

Verification includes 641 Swift tests, three more passes of the 68 focused tests, six signed Mac Hover transitions and isolated helper tests in both directions. Replay matched the same 101 binding events on 13,736 frames.

### Build 74 device transfer to iPad

Device testing measured keyboard ownership changes 131 ms and 100 ms after entering iPad with a 90 ms delay. Returning to a Mac window could leave the keyboard on iPad even after window activation. A TipTap timed out during that interval.

### Build 73 input and focus reliability

The listener now preserves one-anchor TipTap feedback under Hover and handles interrupted device scans, missing click paths and unnumbered releases during rapid re-drag. A final device ownership check protects local input when a Universal Control notification arrives late. Window activation stops if the target disappears. The ⌘W observer can start while macOS is still updating the frontmost app. An intervening click still cancels focus return.

Verification covered 624 Swift tests, 40 controlled window scenarios, five close-setting cases, ordinary and floating windows in the listener process and six Hover transitions involving Settings at 0.09 seconds. Offline replay matched all 101 binding events across 13,736 saved frames. This round simulated device transfers and touch input. Physical iPad, Bluetooth and haptic behavior need separate observation.

### Build 72 window focus fix

Build 71 could crash when Focus Follows Mouse tried to bring its own Settings window forward. Accessibility writes to the same process can run AppKit on the calling thread. BetterGestures now resolves and activates its own window by number on the main thread. Other apps retain their existing Accessibility route.

Regression checks reproduced the unsafe request in isolated build 71 code by intercepting it before the write. The replacement focused ordinary and floating windows on the main thread. The signed app also completed three round trips between General and a test app with a 0.09 second delay.

### Build 71 verification and installation

**Settings → General → [Focus Follows Mouse](#focus-follows-mouse)** focuses a window after the pointer stops. It starts off and defaults to a 0.05 second delay. **Focus Window Under Pointer** has separate switches for App Exposé and Mission Control. Both start off. See [native overview swipes](#native-overview-swipes) for how they follow Trackpad settings.

Hover trials covered six window transitions after initial positioning, including a floating window and a click-through overlay. At the initial build 71 installation, the preferences had **Focus Follows Mouse** off, both native overview options on and **Restore focus after ⌘W** on. Background checks included 596 Swift tests and a replay of 13,736 frames with 101 matching binding events.

In the real desktop trials, both directions met the entry timing target for the first 20 cross-app entries each. App Exposé showed the expected app in all 36 observed entries. Of 49 cross-app Mission Control entries, one additional entry started 26.9 ms before the Space finished updating focus. The log cannot establish which thumbnail was highlighted.

### Build 70 verification and installation

In the built-in trackpad trials, the signed candidate focused B1 on a four-finger swipe down and a five-finger swipe up. When the pointer moved to B2 or A before swiping out, macOS selected that window. The same exits on build 69 produced the same selections. The automated checks covered 17 focus scenarios with synthetic touches and real windows, plus 40 existing window-routing cases.

### Build 69 verification and installation

Build 69 rechecks device ownership before local delivery and forwards cancellations to the keyboard service while it waits for focus. It also releases Fn if the chord becomes invalid during the Fn delay. A missing virtual pointer can recover on a later request without replaying a gesture.


### Build 68 verification and installation

Build 68 adds [Universal Control keyboard handoff](#universal-control) for focused shortcuts. The device trials established the choice of virtual mouse button 8 and the settling delay. In the installed Safari test, the first focused ⌘W gesture closed the test tab on iPad without a preceding click. The Mac tab stayed open. Actual iPad window selection and custom button bindings depend on the receiving environment.

### Build 67 verification and installation

Build 67 separates the two options in **General → Three-Finger Drag**. The old Optimize setting now controls **Optimize dragging on Mac** only. **Pause during Universal Control** starts off and saves its own value. Both are off on this installation. See the [preference tests](Tests/BetterGesturesTests/ThreeFingerDragPreferencesTests.swift).

### Build 66 verification and installation

Build 66 routes ordinary keyboard shortcuts by keyboard ownership. Previously a remote pointer alone could block a Mac shortcut. With Focus off, the installed trial opened and closed a tab in Mac Safari while the pointer was on iPad. See the [routing table](#universal-control), [tests](Tests/BetterGesturesTests/UniversalKeyboardTests.swift) and acceptance record.

### Build 65 verification and installation

Build 65 rechecks the Universal Control pointer immediately after recovering an interrupted drag override. If it is still remote, the app can suspend Mac three-finger dragging again without waiting for another crossing. It tries once per trip. The keyboard service and gesture mappings are unchanged.

The automated checks include an interrupted worker running with isolated preferences. The desktop trials separately exercise window routing, consecutive gestures, clicks, closing and focus return. See the acceptance record for coverage and limitations.

In the installed iPad trial, the pointer stayed on iPad throughout one forced worker exit. The replacement confirmed suspension about 111 ms after the interruption, without another pointer notification. A three-finger swipe switched apps on iPad. Dragging worked again on the Mac after returning, and all 70 trackpad preferences matched their original values and types.

### Build 64 verification and installation

Local commit `2b4a6d7` preserves all 166 inputs for build 64. The Git and build comparison also checks the 171 inputs for build 65, including executable modes.

Build 64 temporarily switches off native Mac three-finger dragging while the [Universal Control](#universal-control) pointer is on another device. The existing **Optimize three-finger dragging** option controls this behavior. In the iPad comparison, changing the built-in trackpad preference alone left both actions active. Using the macOS master switch let a three-finger swipe switch iPad apps and restored Mac dragging on return. The installed build test confirmed the same behavior, including restoration before the keyboard moved back. See [controller tests](Tests/BetterGesturesTests/NativeDragControllerTests.swift) and verification results.

### Build 63 verification and installation

Build 63 pauses **Optimize three-finger dragging** while the Universal Control pointer is on another device. The saved switch, macOS drag preference, keyboard mappings and Karabiner configuration remain unchanged. [Regression tests](Tests/BetterGesturesTests/OptimizedDragPipelineTests.swift) cover pointer and keyboard movement, rapid returns, pending releases and returning during a drag. See the verification record.

During four trips to iPad and back, all eight changes in pointer ownership paused or resumed optimization as expected. The user still saw dragging and iPad app switching together. Build 63 only controlled BetterGestures' drag behavior.

### Build 62 verification and installation

Build 62 introduced the persistent keyboard connection and replaced build 61 on December 13.

The installed lifecycle check verified that the same keyboard stayed attached across 74 seconds of inactivity, went away when the app quit and returned at startup. In the iPad test, the first ⌘T opened a new Safari tab after 164 seconds of idle time. The app reused its running helper and virtual keyboard.

The candidate record identifies the signed app, helper and pinned driver client. The app initializes the approved helper at startup. [Connection tests](Tests/BetterGesturesTests/KeyboardConnectionTests.swift) cover warm-up, a new session after interruption, an unresponsive helper, wake, shutdown during retry and a lost reply. Driver reconnection trials used a temporary socket and three forced disconnects. The client reinitialized without sending input.

### Build 61 verification and installation


After approval, device testing confirmed that the mapped TipTaps opened a tab and closed two tabs in Safari on iPad with Focus off. macOS saved the virtual keyboard's ANSI layout on first connection. Keyboard Setup Assistant did not reappear when the helper restarted after an idle exit.

The candidate record links the source archive and the pinned Karabiner client revision. Both signed executables passed their peer checks. [Routing tests](Tests/BetterGesturesTests/UniversalKeyboardTests.swift) exercise all four device states, changed shortcuts, connection failures and gesture replay. [Report tests](Tests/UniversalControl/ReportTests.cpp) check virtual key and Fn release with no input to the desktop. These checks are independent of macOS helper approval and actual iPad reception.

### Build 60 verification and installation


The build record identifies the exact source snapshot and signed app. Verification included a real listener startup. The [isolated tests](Tests/BetterGesturesTests/TouchPipelineModeTests.swift) replayed all four TipTaps with foreground changes, no window time budget and an in-memory event sink. [Queue tests](Tests/BetterGesturesTests/WindowRoutingCancellationTests.swift) checked the interaction with a prior focused close. These tests did not send keys to a real application or iPad.

### Build 59 verification and installation


The signed build 59 candidate was installed without rebuilding. Its build record lists the starting revision and local changes. Local commit `e53a4e5` preserves all 151 inputs from the frozen source archive. The [review](docs/architecture-backlog.md#build-59) and offline timing report describe the pre-installation comparison with builds 56 and 58. Build 56 was the daily version during that testing.

- Pointer actions yield to a new physical click even if the same window remains focused. A reported loss of Accessibility access retires earlier work. Restoring access allows new gestures without replaying old ones.
- A newly shown AX window can briefly lack a WindowServer entry. Within the original time budget, the app can recheck a specifically identified original window before a close. It requires fresh focus, identity, owner and visibility checks. A missing focused window still gives no safe place to return. Matching a window by geometry requires an explicitly absent or unsupported number and complete, unambiguous inventories.
- Sleep invalidates pending gestures. Wake refreshes application and permission state before reconnecting devices. A failed event tap can retry immediately. This does not change the native drag preferences.
- Shortcut recording ignores repeats of a key held before recording started. In Live, hover over a timing line to see focus rechecks and the last observed window state when available.

### Independent build 58 candidate

The signed candidate is separate from the installed app. Its build record binds the signature and executable to a frozen archive of the actual build inputs, including uncommitted changes. See the [test record](docs/architecture-backlog.md#build-58) for the controlled receiver, input replays and limits. The offline timing report separates first use, repeated gestures and activation. The first focused keyboard shortcut was faster in these trials. Repeated gestures showed little change in median delivery time, and the slowest repeated close actions warrant monitoring.

On the first window-focused keyboard gesture in the process, build 58 reads the foreground app’s selected window while capturing the WindowServer inventory. Later gestures use the established query order and read all window evidence again. The initial selection can veto a later window change. A fresh focus proof and a visible matching window are still required before posting. The app never primes another application's AX connection on startup. A physical click can interrupt a pending activation. If the exact target disappears while focus is settling, the retry path checks the complete window list before declaring it gone. Hidden windows and inconclusive results retain the original 500 ms budget.

### Independent build 57 candidate

The signed candidate has its own build record and [review](docs/architecture-backlog.md#build-57). Build 56 remained installed during these tests. For a reproducible build use the local source archive and input manifest in that record, including working-tree changes. The Git revision alone identifies the starting point.

Build 57 keeps active finger IDs when the next raw frame on the same device has the same IDs in the same order. The new frame still supplies all positions, phases and timing. Rescanning revokes the old button's authority to generate input. A physical hold can still block gestures until its matching release or a confirmed hardware release. Recovery and installation share the same event tap factory and retry policy. The five personal mappings, tuning, haptics and focus rules are unchanged.

### Build 56 verification and installation

- Verification ran a real signed startup check, keyboard allocation failure tests, a separate queue stress test and five controlled per-gesture delivery cases. At the end of verification, the test runner restored the then-installed build 55.
- Installation subsequently replaced build 55 with the verified build 56 candidate. Build 56 remained in daily use until the build 59 installation. Older timing studies and physical gesture observations retain their original build numbers.

The [engineering follow-up](docs/architecture-backlog.md#build-56-工程复核) used frozen build 53 and 56 sources for 1,422 controlled trials, including five pairs of ABBA and BAAB runs. It also exercised the editor, all 42 close and return cases, Finder previews, simulated built-in device recovery and the archived touch frames. The follow-up changed test tooling and documentation only. No new daily build was installed.

Links under `build.noindex/` refer to local archives kept outside Git. The [module guide](docs/architecture-backlog.md) records current responsibilities, test requirements and follow-up work.

> [!WARNING]
> Raw touches come from Apple's private `MultitouchSupport.framework`. It is not public API and may break with a macOS update. The app is not sandboxed and is not meant for the App Store.

## Local Multitouch mappings

If the configuration file is missing, BetterGestures creates it with the **three gesture bindings** in the first three rows. The last two rows are independent application hotkeys. Updating an existing installation keeps its saved bindings.

| Input | Action |
|---|---|
| Two fingers resting, third finger taps to their left | Focus the window under the pointer and send ⌘W |
| Two fingers resting, third finger taps to their right | Focus the window under the pointer and send ⌘T |
| Three fingers tap together | Command-click at the pointer |
| ⌥⇧Space | Open or activate ChatGPT |
| ⌃⇧Space | Open or activate Terminal |

The saved configuration at the build 56 installation also mapped `tipTapLeft` to `focus+cmd+[` and `tipTapRight` to `focus+cmd+]`. These use one resting finger. The saved `tipTapAnchorMinHold` was 0.10 s, `tipTapAnchorMaxMovement` was 0.02 and `tipTapMaxMovement` was 0.03. The [default](#config) resting time is 0.15 s.

For TipTap, the resting fingers must settle before the tapping finger lands. After scrolling, you can pause with both fingers still down and resume left or right TipTaps. A tap between the resting fingers cancels that attempt and leaves you free to tap again. Lifting all fingers after that rejected attempt skips the three-finger Command-click.

With two resting fingers, one can lift in the same frame as the tapping finger if the other stays steady. When both resting fingers stay down, one may momentarily shift a little farther on the tapper’s release frame. At a 2% resting-finger movement setting, that single-frame limit is 2.75%. Earlier movement and tapping-finger movement use their configured limits.

### Window routing and focus

With both **Focus Follows Mouse** and **Focus window under pointer first** off, ordinary shortcuts follow the keyboard. If the keyboard is on this Mac, BetterGestures sends the shortcut directly to the macOS keyboard event stream even when the pointer is hovering over iPad. macOS chooses the recipient at posting time. Switching between allowed apps or moving just the pointer does not cancel a queued key. Direct keys have no window deadline, foreground PID check or second recipient check between Command and the main key. The serial sender keeps successive chords in order.

With **Focus window under pointer first** on, BetterGestures uses the window that would receive a click at the pointer, including floating panels. This also applies when **Focus Follows Mouse** is on. A gesture can start immediately on the Mac while a pending hover delay is still counting down. A click-through overlay lets the underlying window receive the gesture. Focusing a window does not click its controls. BetterGestures sends the recorded shortcut once and leaves its effect to the app. A Command-click sends the mouse action itself at the captured pointer location. With the pointer on another device, [Universal Control](#universal-control) can transfer keyboard focus to that device. Its operating system chooses the receiving window.

For each window-focused shortcut on the Mac, BetterGestures records the pointer position and the windows covering it when the gesture is recognized. AppKit identifies the window that would receive a click at that point. The result is checked against the original window order during capture. A detached toolbar can route to its document when its control, owning process, parent chain and document identity agree. The relationship is checked again before delivery. Each queued action keeps the captured window number and owner. A later action can target a newly exposed window when its own gesture occurs.

If that window already has keyboard focus, BetterGestures sends the shortcut directly to its process. This also works with sheets and nonactivating panels. When the target is in the background, BetterGestures finds its Accessibility window, requests focus once and waits for the keyboard focus to reach it. If window numbers are unavailable, position and size can identify a unique window among the owner's windows, including offscreen siblings. The 500 ms delivery budget starts at recognition and includes queue time. If the target disappears or the focus change fails, the sender cancels delivery.

**Settings → General → Window Shortcuts → Restore focus after ⌘W** is on by default. It applies only to a window-focused ⌘W gesture on this Mac. With it off, the gesture still focuses the window under the pointer and sends ⌘W once. macOS and the receiving app determine which window takes focus afterward. Turning it off also cancels any pending return.

With the option on, BetterGestures can return the keyboard to the exact original window after it confirms that the target window closed. Only a switch initiated by the gesture creates an origin for automatic return. If hovering already selected the target before the gesture, macOS chooses the next window. If a focus request for BetterGestures Settings is cancelled before activation, the pending return remains intact. Once the shortcut is posted, a separate 500 ms deadline limits when an automatic return may begin. Closing only a tab or ignoring ⌘W does not trigger an automatic return. While that window or its verified native tab group stays selected, a later close gesture can still return to the original window. Typing or clicking inside the target stops the current automatic return. Choosing another window ends the association, including a switch away and back. Each close gesture sends at most one ⌘W. If the target asks whether to save or confirm closing, BetterGestures leaves the dialog focused for you to answer and ends that gesture's automatic return. Manually closing the remaining window never triggers a prior gesture's return.

If the system explicitly reports that its focus API is unsupported, BetterGestures uses its application-level window check. When both the system and the application explicitly return `AXError.noValue` for the focused element, BetterGestures reads the application's `AXFocusedWindow` and `AXFrontmost`. A numbered window or sheet must match the captured PID and window number. A sheet must match its own number. An explicitly minimized target cancels the action. A missing or unsupported minimized attribute can be covered by the WindowServer visibility check. BetterGestures confirms the target is on screen, rereads the focused window and active state, and confirms the target is still on screen before sending.

When the focused window has no readable window number, the double-`noValue` path still requires a unique geometry match, a standard nonmodal window and a valid nonminimized state. Invalid attribute values, conflicting focused elements and expired queries cannot authorize the shortcut. The receiving application decides how to handle each key combination.

For focused shortcuts, window routing finishes before BetterGestures presses Command or another shortcut modifier. All keyboard shortcuts pair the main key press and release. BetterGestures releases only the modifiers it owns.

Command-click sends one left mouse-down and mouse-up with the Command flag at the original pointer position. The last hit test uses the remaining delivery budget. The sender then rechecks the window stack, foreground app and action policy before posting the pair. A background window can receive a Command-click. This action leaves keyboard modifiers under the user's control.

For Bilibili in Safari, copy [Bilibili Recommendation Command Click.user.js](Userscripts/Bilibili%20Recommendation%20Command%20Click.user.js) into your Userscripts save directory, open the extension popup once, and reload the video page. The script lets Safari open Command-clicked recommendation covers and titles using its tab preference. A plain click still switches the video in the current player. The script works with the same gesture mapping and with a physical Command-click. [Userscripts installation and save directory](https://github.com/quoid/userscripts#scripts-directory)

A mapped TipTap with two or three resting fingers gives one haptic pulse when the tapping finger lifts and the gesture is recognized, including in Settings preview. A focused action can still be cancelled if its target changes. A one-anchor TipTap with a Focus binding pulses after successful dispatch, with or without Focus Follows Mouse. A plain key binding stays silent. The default three-finger Command-click gives its pulse after the click is posted. A pre-existing mouse press or drag blocks a new Command-click, including a held middle or side button. A physical trackpad click can replace its own captured press. A separate mouse holding the same button vetoes that replacement. If a rapid re-drag starts after posting, the input filter can still suppress the pair to protect the drag. A Live entry marked sent records posting only.

After a device rescan, contacts still down on the same identified trackpad must lift before they can start a new gesture. When a trackpad's HID path is temporarily missing, a physical press can suppress a conflicting gesture on that trackpad while the system receives the original button event. Known mice and other identified trackpads remain independent. If several paths are missing together, a press of unknown origin can briefly suppress gestures on those trackpads.

The default `excludedBundleIDs` list contains the Chrome web app shown in the [configuration example](#config). Edit gesture actions in **Settings → Gestures**. The two application hotkeys and their target bundle IDs are defined in [ApplicationHotKeys.swift](Sources/BetterGestures/ApplicationHotKeys.swift). **Settings → General → Application Shortcuts** shows their registration status and lets you retry a conflict after the shortcut becomes available.

### Universal Control

Use the existing [Karabiner-Elements](https://karabiner-elements.pqrs.org/) installation with the [VirtualHIDDevice 8.9.0 service](https://github.com/pqrs-org/Karabiner-DriverKit-VirtualHIDDevice/tree/v8.9.0) (client protocol 7). No Karabiner rules or browser userscripts are required for this feature. In the installed BetterGestures app choose **General → Universal Control → Enable Helper**. Approve the background item in **System Settings → General → Login Items & Extensions** if requested. **Remove Helper** unregisters the service. Before rolling back to a version that lacks it, remove the helper from General. The Mac shortcut path works independently of this service.

Connect the iPad with [Universal Control](https://support.apple.com/en-us/102459). With **Focus Follows Mouse** enabled, keyboard focus follows after the pointer stops moving for the configured **Focus delay**. Crossing the edge starts a new visit. Continuing to move restarts the delay on either side. Crossing back before it expires cancels the pending transfer. Mac window focus and device focus share the same motion clock, so the delays do not add up.

With **Focus Follows Mouse** off, the following per-gesture rules apply. For a shortcut with **Focus** enabled, move the pointer to the other device and perform the gesture. BetterGestures can request keyboard focus there without a manual click. For a shortcut with Focus off, the keyboard's current location determines the destination. Check **Live → Gesture history** for the routing result. “Sent to Karabiner” records submission to the virtual keyboard client. Only the receiving device can confirm whether an app handled the shortcut.

**General → Three-Finger Drag → Pause during Universal Control** temporarily turns off native three-finger drag on every Mac trackpad while the pointer is on another device. Returning the pointer to the Mac restores the prior setting. With this switch off, moving the pointer leaves the system setting alone. Changing keyboard focus alone has no effect. This option works independently of **Optimize dragging on Mac** and the Karabiner keyboard service.

Early release and rapid re-drag are local to the Mac. They stop when the pointer leaves, regardless of the pause switch. Disabling **Pause during Universal Control**, disabling gestures, sleeping or quitting releases an active override. If macOS three-finger drag was already off, it stays off.

The [drag worker](Support/UniversalControl/NativeDrag.m) runs as the logged-in user independently of the keyboard service. It watches the pointer and a pipe from the app. Losing the parent closes the pipe and triggers restoration. If both processes are interrupted, the next launch checks `~/Library/Application Support/BetterGestures/NativeDragRestore.plist` for unfinished recovery. The [macOS settings interface](Support/UniversalControl/NativeDragPlatform.m) is private and may change after a system update.

If the worker exits unexpectedly, the [controller](Sources/BetterGestures/NativeDragController.swift) restores any saved settings before checking pointer ownership again. If the pointer is still remote and the option is still enabled, BetterGestures tries once to suspend dragging again without waiting for a new pointer event. A local or unknown pointer, a disabled option or an unsuccessful restore stops that retry. A later trip can start a new attempt. The controller checks again during recovery. A separate status timer checks ownership about every two seconds to recover missed notifications. An unchanged reading never starts a new transfer.

The table below applies with **Focus Follows Mouse** off.

| Pointer | Keyboard | Focus off | Focus on |
|---|---|---|---|
| Mac | Mac | System keyboard event | Mac window under pointer |
| Other device | Mac | System keyboard event on Mac | Request keyboard focus on the other device, then send once if confirmed |
| Other device | Other device | Virtual keyboard | Virtual keyboard |
| Mac | Other device | Virtual keyboard | Mac window under pointer |

**Focus handoff.** The approved helper prepares a virtual pointing device for Focus Follows Mouse or a focused keyboard gesture. For Hover in either direction, the helper sends one press and release of virtual mouse button 8 only when typing remains on the previous device after the delay. Keyboard focus that already followed the pointer needs no input. A per-gesture Focus shortcut can request the same transfer to the remote device when Hover is off. The hover request sends no key, left click, movement or scrolling. The receiving device chooses the window. A device or app that assigns an action to button 8 might respond to it. Turning off both Focus Follows Mouse and per-gesture Focus avoids these requests.

After a side-button request, the [delivery check](Support/UniversalControl/KeyboardDelivery.swift) confirms that the pointer and keyboard stay together on the destination device for at least 180 ms. This applies in both directions. A pending shortcut's 500 ms lifetime includes this wait. If focus cannot be confirmed, the shortcut is skipped. Once the transfer is confirmed, further gestures on that device skip both the side button and the wait.

With Focus Follows Mouse on, plain and focused keyboard gestures wait for the same transfer within the original 500 ms budget. Returning to the Mac, a focused gesture keeps the window captured at recognition. Only one verified virtual pointing-device button pair can account for the transfer. A real click still cancels the gesture. If the virtual button interrupts a return hover, the original timer resumes only after the helper confirms the transfer and the input, pointer location and device ownership checks still pass. Pressing a physical button 8 cannot resume it. If ownership remains split, the transfer fails or the pointer crosses back, the pending shortcut is skipped. Longer hover delays can outlast a shortcut that starts immediately after crossing. With Focus Follows Mouse off, moving the pointer alone preserves an ordinary shortcut waiting for delivery. Before a local action runs, BetterGestures reads keyboard ownership for an ordinary shortcut or pointer ownership for a focused shortcut or Command-click. It cancels the action if that input has left the Mac or its location is unknown. An ordinary shortcut never needs a window lookup.

Entering Settings preview, disabling gestures, changing a binding, switching to an excluded app or rescanning devices also cancels pending remote delivery. The helper checks for cancellation while waiting and again before sending the key, including after the Fn delay. A handoff can complete its own expected keyboard transfer. Cancellation cannot undo a button press or key already submitted to the driver.

Each keyboard gesture uses its current physical key and modifiers. The virtual keyboard handles named keys and supported raw key positions, including function keys, the numeric keypad, ISO and JIS keys. A remote pointer does not receive a synthesized Command-click. When the keyboard service is unavailable or a key has no supported HID usage, the action stops. There is no second attempt on the Mac.

The app uses the undocumented Universal Control input state and the [virtual button technique described by MagicSwipe](https://github.com/sai2729/MagicSwipe/blob/f8379a0e6f2aa3af9d22f0846f482321b3417876/README.md#how-it-works). The state reports whether the pointer and keyboard are remote. It cannot identify a particular remote window, distinguish multiple remote devices or select a specific iPad app in a split view. macOS updates can change this behavior.

Once approved, the signed helper starts with BetterGestures through `SMAppService`. The app opens a persistent XPC connection and initializes a virtual keyboard while the pointer is still on the Mac. The keyboard stays available across idle periods and device changes. Only the current console user's signed BetterGestures client can request a chord. The helper checks remote keyboard ownership at posting time.

Closing Settings leaves the menu bar app running. Quitting the app closes its connection. The helper finishes any key release in progress, exits when its last client disconnects and releases its own virtual keyboard. The original Karabiner service and keyboard continue running. Removing the helper in General stops the connection and unregisters the service.

General shows **Waiting for keyboard** until the registered helper confirms the virtual keyboard is ready. The app reconnects automatically after XPC interruptions. The Karabiner client reconnects independently if the driver service restarts and initializes its keyboard on each new connection. On an existing connection, preparation or a new request can retry a missing keyboard or pointer at most once every two seconds per device. Pointer setup requires Focus Follows Mouse or an active Focus binding. Setup retries never repeat an old shortcut. A gesture that expires before the keyboard becomes ready must be repeated.

## Install the personal build

Use this checkout on an Apple Silicon Mac running macOS 15 or later. Build with Xcode 26 or later for Swift 6.2+ and Icon Composer asset compilation. The userscript tests use Node.js with the built-in test runner. The acceptance tools also use Ruby. The default build signs with an Apple Development certificate. See [signing](#signing-and-accessibility-permission) for the other signing options.

The first build or Universal Control test needs Git and network access to fetch the pinned Karabiner client headers into `build.noindex/dependencies/`. [The helper builder](Support/UniversalControl/build.zsh) reads the selected source trees from that commit. It does not install a driver or register a system service.

1. Open Terminal in the repository and run `make app`. The signed application is written to `build.noindex/BetterGestures.app`. Use [signed startup verification](#signed-startup-check) to run a test copy before installation.
2. Quit BetterGestures from its menu. If the installed copy has a hidden menu bar icon, run `make stop` and wait for it to exit. Run `make install-built` to install that signed bundle into `~/Applications`. If you used a separate `APP_BUILD_DIR` in step 1, pass the same directory to `make install-built`.
3. Open `~/Applications/BetterGestures.app`. Grant that copy access in **System Settings → Privacy & Security → Accessibility**. The menu bar icon is visible by default.

The personal branch descends from upstream v1.1 (`4889439`). Both editions use the same configuration path. Keep a copy of your personal config before switching editions. [Upstream releases](https://github.com/ozberkdicle/BetterGestures/releases)

## Update the personal build

1. From the personal branch, check for upstream changes as described in [AGENTS.md](AGENTS.md). Compare relevant changes with the local implementation and select the commits or parts needed for the task.
2. For an executable or bundled resource change, increment the build number in `Support/Info.plist`. Use a fresh output directory separate from `~/Applications`. For example, from the repository root, set `output="$PWD/build.noindex/candidates/build-$(plutil -extract CFBundleVersion raw Support/Info.plist)"`. If this directory already holds a verified bundle, choose a fresh path so that the old record remains reproducible.
3. Run `make verify APP_BUILD_DIR="$output"` with no listener running. To let the verifier temporarily quit and reopen the running daily app, use `make verify APP_BUILD_DIR="$output" VERIFY_RESTART_DAILY=1` instead. Review the [startup requirements](#signed-startup-check) and the matching acceptance results before installing.
4. Quit the running app and wait for it to exit. Use `make install-built APP_BUILD_DIR="$output"` to install the verified bundle without rebuilding it. Open `~/Applications/BetterGestures.app`. Compare the entire installed bundle to the candidate, including permissions and symlink targets. Verify its signature and that the single running process maps the installed executable. Check configuration, device detection and event tap readiness.
5. Check that the complete rollback app matches the previous healthy installation after an update. An identical retry should leave the rollback copy unchanged. Record both versions and update the [current build](#current-personal-build) and [maintenance guide](docs/architecture-backlog.md#文档与验收记录同步).

The publisher preserves the source app directory's access permissions even under a restrictive `umask`. If only the installed directory mode differs, quit the listener and repeat `make install-built` with the same verified source. This repair keeps the last distinct rollback copy. If macOS refuses to move a read-only app directory, the publisher cleans up its own unpublished copy and leaves the original permissions intact.

### Signed startup check

Run `make verify` in a logged-in desktop session with a valid existing configuration, enabled gestures, a connected trackpad and Accessibility access. A foreground app on the exclusion list can prevent the listener from becoming ready. Choose a time when a short pause in gesture handling is acceptable.

The [startup verifier](Support/StartupAcceptance.swift) opens the signed candidate through LaunchServices with `--test-candidate`. It checks the process and executable paths, the reported binding count, a detected device and the enabled session event tap. All readiness conditions must persist for three seconds. It consumes new device reports throughout that interval. A stopped listener, empty scan or changed binding count fails the check even if a later report in the same sample shows recovery. It then requests a normal quit and checks that the configuration bytes are unchanged. It generates no test gestures.

From build 81, ordinary launches require the personal installation or, if absent, `/Applications/BetterGestures.app`. For a separate interactive trial after quitting the installed listener, use `open "$output/BetterGestures.app" --args --test-candidate --settings`. Quit the candidate before reopening the daily app. The General pane reserves registration controls for the installed app. Avoid launching historical builds that predate the guard in the daily account.

For any desktop trial, check the current user's BetterGestures entry in `sfltool dumpbtm` before testing, while the candidate runs and after restoration. The verifier compares the UUID, path and enabled state separately from LaunchServices. A missing entry must stay absent. A different path or an unreadable snapshot stops verification. A system-wide entry can have a different path from the user entry. Do not reset the background item database.

A running listener blocks the launch unless `VERIFY_RESTART_DAILY=1` is set and the listener belongs to `~/Applications/BetterGestures.app`. With that option, the verifier attempts to restore the daily app even after a failed candidate check. A background listener resumes with the app’s login launch behavior so hiding the menu icon does not open Settings. The verifier checks the LaunchServices default in fresh processes before and after the run. It can remove a newly registered test path only if the candidate has exited and its executable still matches the original file identity. It preserves pre-existing registrations. Restoration failure prevents a full pass.

Each attempt has its own `<APP_BUILD_DIR>/validation/build-<number>/verify.*` directory. A full pass includes `startup.json`, `startup.log`, matching input manifests, `executable.sha256`, matching `bundle-before.json` and `bundle-after.json`, and `PASS`. The bundle checks cover file hashes, directories, permissions, link targets and the executable helpers required by that build. An unreadable inventory stops publication. For an offline run or a first build without permissions, `make verify-build` runs build and test checks without opening the candidate. Its marker is `BUILD-PASS`. Use separate tests for real shortcut recipients and physical gestures.

## Roll back

The rollback slot at `~/Applications/.bettergestures-rollback.noindex/BetterGestures.app` holds the previous healthy installation. On December 12, 2026, build 56 replaced the fixed build 36 copy. Installing build 81 rotated the complete build 80 into the slot. Check the stored version before restoring it.

Build, verification, release, installation and rollback commands reject output destinations inside the daily rollback directory before staging files there. This also covers paths reached through directory symlinks.

Use a separate build directory outside the installed bundle. The verifier also rejects symbolic links at either level of `validation/build-<number>` before creating a run directory.

The publisher never seeds an empty rollback slot from the candidate archives. If a legacy pin is present, it stops before rotating any files. Use the current checkout for updates and restores. Older versions of the publisher may automatically select an archived build.

```sh
plutil -extract CFBundleVersion raw "$HOME/Applications/.bettergestures-rollback.noindex/BetterGestures.app/Contents/Info.plist"
```

Quit BetterGestures, run `make rollback`, and open `~/Applications/BetterGestures.app`. With two healthy bundles, this exchanges the installed app and the rollback copy. Running the same procedure again reverses the exchange. If the installed app is missing or damaged, the publisher restores a copy and keeps the valid backup. Gesture bindings live separately in `~/.config/better-gestures/config.json`.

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
| `make test` | Run the Universal Control, Swift, userscript and multitouch bridge tests |
| `make test-universal-control` | Run the isolated virtual keyboard reports and native drag worker tests only |
| `make test-tools` | Exercise startup readiness, settings launch and cleanup offline, plus the Focus, Quick Look and close/return tools using isolated fixtures |
| `make test-packaging` | Run the tool checks and exercise failed builds, installation and rollback in a temporary directory |
| `make verify` | Verify the signed candidate including [a desktop startup check](#signed-startup-check) |
| `make verify-build` | Test the inputs and signed bundle without launching the candidate |
| `make app` | Build and sign the local app bundle |
| `make install` | Build, sign and install a fresh bundle. To keep the exact tested artifact use `make install-built` |
| `make install-built` | Install the signed bundle already in `APP_BUILD_DIR` to `INSTALL_DIR` (default `~/Applications`) |
| `make rollback` | Exchange the app with its previous signed installation, or restore a missing or damaged installation from the backup |
| `make stop` | Ask the installed copy to quit, including when its menu bar icon is hidden |
| `make run` / `make settings` | Install and launch the app, optionally opening Settings |
| `make debug` / `make logs` | Build, install and launch with raw touch logging, or follow the running app's unified logs |
| `make clean` | Clear SwiftPM build products from its recognized `.build/` cache. Preserve staged apps, releases, ZIP links, validation records, rollbacks and other files under `build/` and `build.noindex/`. |
| `make release` | Build a universal archive for distribution using Developer ID signing and Apple's notary service |

A successful release puts the signed app, matching ZIP, archive checksum and build-input digest together in `build.noindex/releases/<version>-build-<build>/`. The ZIP link for each marketing version points to its highest published build. An identical retry verifies the saved app, archive, source digest and executable before restoring the link. It skips a second notarization. Concurrent attempts to publish the same build share that result. A later build is verified before an older one can be added to the release directory. An unrelated file at the link path is preserved. Changed inputs, including the bundled upstream `LICENSE`, require a new build number. Local builds can continue to use `build.noindex/BetterGestures.app` independently. The installer and rollback command check a destination's bundle identity before replacing it.

### Acceptance runs

`make verify` and `make verify-build` both include `make test-universal-control` through `make test`. The [report test](Tests/UniversalControl/ReportTests.cpp) checks 4,544 in-memory keyboard sequences and an isolated button 8 press and release with no movement. The [delivery tests](Tests/UniversalControl/KeyboardDeliveryTests.swift) exercise focus changes, timeouts and disconnects using a simulated clock. Neither test starts the driver. The [worker tests](Tests/UniversalControl/NativeDragTests.swift) run the production controller and worker with a [file-backed substitute](Tests/UniversalControl/NativeDragFixture.m) linked in place of the macOS settings code. They use a private notification name, a temporary recovery file and disposable processes. No test input reaches the desktop.

The following real-window trials run separately with desktop authorization. A successful startup check alone does not verify window routing.

| Check | What it establishes |
|---|---|
| [Settings editor](Support/GestureSettingsAcceptance/README.md) | Real row interactions and independent readback of a temporary configuration |
| [Window focus](Support/FocusAcceptance/README.md) | Exact recipients, dispatch and event receipt. The five-gesture comparison supports the frozen archives for builds 56–59. Use 59 for the last frozen reference. Build 31 remains the default for the historical matrix |
| [Close and return](Support/RestoreCloseAcceptance/README.md) | Selected windows, tabs, dialogs, user takeover and return to the original window. Check the actual case list in `PASS` |
| [Finder Quick Look](Support/QuickLookAcceptance/README.md) | Closure of sample previews and preservation of Finder windows. Uses build 31 and a matching full verification of the candidate |

The build 31 fixtures require the pinned Git revision `81af6f9`. Local frozen sources and evidence under `build.noindex/` do not travel with a Git clone. The verification manifest includes files under `Support/`, including these guides. Use the saved fixtures and the matching verified app for historical runs. A new Quick Look package needs a matching full verification at the recorded path. After moving the project, create a fresh package and verification there.

The build 56 delivery record covers the five per-gesture keyboard routing cases. The later build 56 evidence separates functional checks, timing gates and replication attempts. The build 54 window study and the earlier physical trackpad session describe their respective historical builds.

The optional queue stress test simulates stalled capture and UI delivery in memory. Run it separately to keep its results.

```sh
stress_dir=$(mktemp -d)
BG_ROUTING_STRESS_OUTPUT="$stress_dir/queue.json" swift test --filter measureBlockedActionBursts
```

Completed controlled runs keep their original receipts and source snapshots. The build 54 helper index identifies its archive at the root of the validation directory. Earlier helper archives use the corresponding build’s `closeout/` directory. The build 50 closeout index includes the archive and original-path restore command for that build. The build 49 index records the paths and ZIP checksums for four focus-race helpers and five helpers in each of two A/B runs.

## Gestures

| Config key | Gesture |
|---|---|
| `threeFingerTap` / `fourFingerTap` / `fiveFingerTap` | Short, still tap with 3 / 4 / 5 fingers |
| `threeFingerHold` / `fourFingerHold` / `fiveFingerHold` | Rest 3 / 4 / 5 fingers within the movement tolerance. Fires while they are still down |
| `tipTapRight` / `tipTapLeft` | One finger rests, another taps to its right / left (repeatable) |
| `twoAnchorTipTapRight` / `twoAnchorTipTapLeft` | Two fingers rest, a third taps to the right / left |
| `threeAnchorTipTapRight` / `threeAnchorTipTapLeft` | Three fingers rest, a fourth finger taps outside them on the right / left |
| `threeFingerClick` / `fourFingerClick` / `fiveFingerClick` | Physically press with 3 / 4 / 5 fingers. The input filter consumes a recognized mapped click from an identified trackpad |

Only active bindings participate in recognition, including in Settings preview. Each completed single tap fires on lift. Two quick three-finger taps produce two separate Command-clicks on the default mapping. macOS handles trackpad swipes.

Each trackpad is tracked separately. Only contacts in the `making` or `touching` phase participate. On the built-in trackpad the palm filter examines the bottom 6%, the outer 6% on either side and the lower corners (outer 8% and bottom 12%). It considers how far apart the contacts are and when they landed. A hand resting at the edge can be confirmed after 100 ms when a small group of fingertips lands well inside the pad. A palm arriving during a gesture needs corroborating finger movement or landing order. Four contacts landing together and remaining still keep their four-finger count.

A two-resting-finger TipTap can temporarily exclude a distant edge contact before it qualifies for all gestures. Live outlines that contact and shows separate TipTap and physical-click counts while they differ. A late correction cannot issue a shortcut by itself. A palm confirmed across gestures stays excluded until lift. External trackpads keep their ordinary finger counting. Magic Mouse is ignored.

A hold requires the fingers to remain inside the movement tolerance throughout the hold. For a TipTap, every resting finger must settle before the tapping finger lands. Tap outside the resting fingers on either side and lift. You can repeat or alternate sides while the resting fingers stay down. An ambiguous four-contact attempt is skipped.

A three-resting-finger TipTap during a stationary left press requires the built-in trackpad, macOS three-finger dragging and a binding for that direction. It works independently of the app’s **Optimize dragging on Mac** switch. The three original fingers must already have settled when the press starts. They must stay within 1.5 mm individually and within 1 mm of average translation. After movement exceeds these bounds, that press cannot qualify again after the movement stops. Other buttons, a mapped physical click, an uncertain palm or a break in the input sequence also block it. The fourth finger still has to make contact and lift inside the configured TipTap duration. Three-finger Hold and the three-resting-finger TipTaps cannot be assigned together. Both TipTap directions can be assigned independently. Physical clicks are attributed to their trackpad using the event’s sending HID service. A mouse or an unidentified press passes through. After a trackpad button is released, fingers that are still resting can support a fresh TipTap.

## Settings window

Choose **Settings…** (⌘,) from the menu bar icon. If the icon is hidden, reopen BetterGestures from Applications.

- **Gestures** groups the actions by gesture type and highlights recognized gestures. Click the field to record a physical key combination or use the adjacent menu to choose **⌘ + Click**. Escape can be recorded. Use **Cancel** or leave the field to abandon a recording. The × button clears the binding. When a keyboard shortcut is assigned, its menu also offers **Focus window under pointer first**. Re-recording preserves that setting. Only an enabled window option with exactly ⌘W can return focus after an entire target window closes. macOS can intercept a shortcut already assigned to a system action. On this Mac, F18 switched input sources and the test window received no F18 events. Changing only the temporary gesture binding to J delivered the key to the window. Physical shortcut test
- **Live** shows finger positions and orders gestures by recognition time. The display wakes on touch, button or device changes, coalesces updates to at most about 60 Hz, and sleeps after the last update. A label shows which trackpad button is held. A queued action updates its original row when it finishes. In build 58, each row shows recognition, total dispatch and any subsequent focus return separately. Hover over the timing line for capture, queue, routing and the longest synchronous step. Dispatch ends at the sender and does not measure when the recipient redraws. An arrow indicates the `sent` outcome. Close gestures show a separate outcome label alongside the keys.
- **Tuning** applies slider changes immediately and saves them when you release the slider.
- **General** includes menu bar settings, permissions, [native overview swipes](#native-overview-swipes), three-finger drag, application shortcuts, Universal Control, launch at login and configuration.

Enable **Settings → General → Status → Hide menu bar icon** to hide the icon while gestures and application shortcuts continue running. Turn the switch off to show the icon again. The preference survives restarts. Launching at login keeps Settings closed.

### Focus Follows Mouse

If macOS cannot start the local pointer monitors, General shows a warning and BetterGestures retries automatically. Focused gestures and native overview entry still work independently.

Turn on **Settings → General → Focus Follows Mouse** to focus the window that would receive a click at the pointer. **Focus delay** runs from 0.01 to 1.00 seconds in 0.01 second steps. Each movement restarts the delay, even within one window. When the pointer stays still, BetterGestures checks the exact window once. If it already has keyboard focus, the current app stays active even when another app owns that window. Otherwise BetterGestures requests focus without clicking buttons or links. If a floating window ignores mouse events, the window underneath can receive focus.

With the [Universal Control helper](#universal-control) enabled, the same stationary delay applies in both directions. BetterGestures chooses the Mac window under the pointer. The iPad chooses its own window. Per-gesture Focus, automatic focus return after ⌘W and both overview options can all stay on. A pointer action or native overview entry cancels an earlier pending hover, including mouse events delivered late on the main thread. A new movement starts its own delay. If a gesture is still running when the pointer settles, the hover gets its 250 ms window lookup budget after the gesture finishes. Moving again, clicking or typing can cancel the request. Shortcuts with Focus off still use keyboard routing without a window lookup. Changing Hover or switching the same keys between the two routes retires pending actions and preserves ongoing drag and touch tracking.

One-finger displacement from the trackpad and nonzero relative mouse X/Y reports feed the same timer. On Mac the app also follows system pointer movement, including external displays. The external mouse monitor runs only when Hover is active and uses existing input access. It never requests permission automatically. If an external mouse cannot report relative motion or access is missing, an unobserved remote arrival cannot trigger a side button. Mac window hover still works through normal pointer events. A temporarily unavailable mouse is retried independently. The motion tracker uses contacts after confirmed palm filtering. Movement of any continuing finger can postpone a pending transfer, but multi-finger movement cannot authorize one.

### Native overview swipes

A fourth contact identified as a palm during a TipTap cannot start overview focus. When additional fingers interrupt a pending TipTap, a clear vertical swipe can still trigger focus. This ambiguous sequence must establish its direction before any activation. Once the app detects that an overview is already open, adding another finger during the same touch cannot bring a window forward.

Open **Settings → General → Focus Window Under Pointer**. Turn on **App Exposé** to focus the window under the pointer as you start swiping down. Turn on **Mission Control** to do the same when swiping up. The two preferences are independent of your shortcut bindings.

Choose each gesture in **System Settings → Trackpad → More Gestures**. BetterGestures reads those assignments and follows changes while running. It accepts five fingers with the four-finger setting on this Mac. Turning a system gesture off suspends its focus behavior without clearing the BetterGestures preference. Keyboard shortcuts and hot corners are unaffected.

When both options and both native gestures are on, BetterGestures can focus the window under the pointer as soon as four or five fingers land. This gives macOS more time to switch focus before opening the overview. Resting those fingers, swiping sideways or pinching can also change focus. BetterGestures does not take over those gestures or send a second focus request when you start moving.

With only one direction enabled, BetterGestures first reads the window stack and waits for matching vertical movement. It can recognize three fingers moving together among four or five contacts. Three-finger system gestures and setups with a competing four- or five-finger binding or a three-anchor TipTap keep their original direction threshold. A short swipe can change focus even if you cancel it.

Floating windows and click-through overlays follow the same pointer rules as window-focused shortcuts. If macOS starts the overview before the desktop finishes switching focus, the previous app can still appear. macOS controls the animation, highlighting, selection and exit. BetterGestures never moves the pointer or restores a previous window for these swipes. An unverified window, a remote pointer, a slow lookup or an already open overview can prevent the request. Settings preview and app exclusions still apply.

### Three-Finger Drag

**Settings → General → Three-Finger Drag** has two independent switches. Both are off by default.

**Optimize dragging on Mac** controls early release and rapid re-drag. With macOS three-finger dragging enabled on the built-in trackpad, turn it on to drop at the pointer when any one of the three fingers lifts. macOS handles the initial drag. If it continues sending movement from a drag that already ended, moving three fingers together again starts a new drag. Keeping two fingers resting and tapping at the side triggers your assigned TipTap. The lift that ends the drag does not trigger a shortcut. This option also applies when you physically press and drag with all three fingers. Switch it off to restore the usual two-finger continuation.

**Pause during Universal Control** controls [automatic suspension on other devices](#universal-control). Leave it off to use the built-in trackpad optimization on Mac without changing the system setting when you move to iPad.

While Settings is in front, recognized trackpad gestures highlight their rows and their shortcuts stay in preview. Preview consumes a physical click only when capture is active and an identified trackpad produces a recognized mapped click. Unassigned clicks and clicks from unidentified devices pass through. Capture requires Accessibility access. Ordinary contacts already on the trackpad must lift before starting another gesture. An active optimized drag can continue across the change of foreground, end on the first lift, and leave the other two fingers available for a fresh TipTap. Disabling gestures, entering preview, changing the bindings, switching to an excluded app or rescanning devices cancels queued gesture actions. A foreground app change also cancels queued Command-clicks. The two global application hotkeys remain active.

## Config

Use `cmd+w` to follow the keyboard or `focus+cmd+w` to follow the pointer. The `focus+` prefix is the per-row keyboard option. Only a focused shortcut with exactly ⌘W on the Mac can start a focus return. See [Universal Control](#universal-control) for cross-device behavior. The pointer preset is written as `cmd+click`.

Gesture bindings, recognition thresholds and excluded application bundle IDs live in `~/.config/better-gestures/config.json`. macOS user preferences store menu bar visibility, gesture enablement, **Focus Follows Mouse** and its delay, the two overview focus switches, **Restore focus after ⌘W** and both **Three-Finger Drag** switches. Only builds through 56 use a saved raw logging preference. macOS controls native three-finger dragging separately under **Accessibility → Pointer Control → Trackpad Options**.

Startup reports active and paused bindings separately. A missing JSON file is initialized with the personal defaults. If the app starts with an unreadable or malformed file, gesture actions and input filtering stay paused. Edit the file and press **Reload** in General to resume. A failed reload during use keeps the last successfully loaded mappings. Before saving a gesture or tuning change over a malformed file in that case, the app backs up its contents to `config.json.bak`.

This abbreviated example uses the three default gesture bindings. The generated file also writes the default `tuning` values.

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

Supported modifiers include `cmd` / `command` / ⌘, `shift` / ⇧, `alt` / `opt` / `option` / ⌥, `ctrl` / `control` / ⌃ and `fn`. Key names refer to physical US ANSI positions. For example, `]` and `keycode:30` identify the same key. On a different layout, record the physical key in Settings or use its raw key code. Arrow, function and numeric keypad keys carry their corresponding hardware flags when sent.

Opening an existing configuration preserves its bytes, active shortcuts, per-row window options and tuning. A subsequent settings edit removes retired swipe, double-tap and two-tapper bindings and their obsolete thresholds. Their actions are never reassigned to a different gesture. If a hand-edited file assigns three-finger Hold and a three-resting-finger TipTap together, Hold remains active. Settings shows the conflicting assignments so you can clear either side.

When saving from Settings, BetterGestures reads the current file and merges edits to different fields. If an external editor changed the same field, Settings keeps the value on disk and identifies the conflict. You can then reapply the change. Recording a shortcut transfers keyboard capture to that field; leaving the window ends recording.

The optional `tuning` section overrides thresholds; missing fields keep their defaults. Times are in seconds. Horizontal distances are fractions of the trackpad width, and vertical distances are fractions of its height. Tuning automatically uses the first external trackpad with known dimensions, falling back to the first measured device. Without dimensions it displays percentages only. Out-of-range numeric thresholds produce a configuration error identifying the field.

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

The local build script selects an Apple Development signing identity by default. Use `SIGN_IDENTITY="<name or SHA-1>" make app` to select another identity or `SIGN_IDENTITY=- make app` for ad-hoc signing. A change in the designated requirement can require a new Accessibility grant. Verify access on the copy you actually launch.

From build 57 onward, ordinary launches ignore the old `debug` preference. To diagnose a single session, quit the existing listener first. Launch the installed app with `open -W --stdout /dev/stdout --stderr /dev/stderr "$HOME/Applications/BetterGestures.app" --args --debug`. For a separate build 81 or later test copy, use its path and pass `--args --test-candidate --debug`. Quit and reopen normally to stop. The diagnostic stream includes raw touch data. Keep it private. `make debug` builds **and installs** the checkout, so avoid that target for an independent candidate.

Builds 57 and later send quick successes to Live history without formatting a routine system log entry. Failures, unusual close outcomes and operations taking at least 100 ms from recognition through dispatch or during focus return retain a summary. The stage identifies the last synchronous step, which may be waiting on other queues. A dash means a stage was not reached. `delivery=` measures time through the prepared action, not receipt by another app. `return=` covers later focus handling. Diagnostic timestamps can overlap. The [pipeline benchmark](Support/FocusAcceptance/README.md#pipeline-comparison) measures actual Receiver entry separately. Build 56 still logs routine dispatch details.

Starting with build 58, a slow operation or failure also reports its longest measured step and, when applicable, the focus retry count, last focus mismatch or AX error and last window presence observation. These values are per action. A blocked focus change and a confirmed missing target produce different outcomes. Use the [interaction trials](Support/FocusAcceptance/README.md#five-gesture-interactions) to compare real Receiver monitor entries, including consecutive gestures and activation. A diagnostic duration alone cannot establish why another app took time to respond. The tool accepts a frozen build 58 reference for build 59 comparisons.

## Project layout

- `Sources/GestureCore/` holds the touch-frame model, palm filtering, gesture recognition, configuration and shortcut parsing. It has no AppKit dependency.
- `Sources/MultitouchBridge/` loads the private framework and delivers contact frames to Swift. While listening, the app schedules a rescan on connection changes or wake. Stopping or restarting invalidates old scan requests. The `MTTouch` layout comes from [OpenMultitouchSupport](https://github.com/Kyome22/OpenMultitouchSupport).
- `AppState` decides when to listen. `TrackpadMonitoring` owns device scans, retries and click maps. `GestureConfigEditor` applies edits through `ConfigStore` for Settings and its isolated test window. The settings list displays configured bindings, including conflicts, but the recognizer receives only active bindings. `ApplicationHotKeys` manages the two independent app-launch shortcuts.
- `TouchPipeline` orders input and mode changes under a lock. Window capture and shortcut delivery occur outside that lock. The initial early release of a native drag pairs the final checks with posting the tagged mouse-up under the lock. `TouchPipeline+Live` coalesces updates for a visible Live pane. The UI does not issue the gesture’s keyboard or mouse events.
- [OverviewSwipe](Sources/BetterGestures/OverviewSwipe.swift) resolves the two native gesture assignments and recognizes the first coordinated vertical movement per trackpad. [OverviewFocus](Sources/BetterGestures/OverviewFocus.swift) can reuse a ready window stack from the same contact sequence. It verifies the live pointer hit and checks for an open overview before each activation step. The 85 ms action budget starts when the focus request is made.
- `InputFilter` and `DragOwnership` match native presses and releases. `TrackpadFrameSample` shares continuity checks between native dragging and stationary three-finger presses. The stationary exception requires numbered frames and retains the original finger identities in `StationaryThreeAnchorPress`. A gap in button observation revokes an old press’s eligibility.
- `GestureActionDispatcher` reserves actions in recognition order. `ShortcutSender` pairs capture with cancellation. `UniversalKeyboard` selects the device and tracks the active remote request. `KeyboardConnection` carries requests and cancellations over XPC. In `Support/UniversalControl/`, `KeyboardDelivery` checks focus and deadlines, and `KeyboardClient.cpp` sends paired reports through Karabiner.
- On the Mac, `ShortcutRouter` selects the route and shares its window coordinator with both input paths. `KeyboardEventSender` balances key chords and `CommandClickSender` posts tagged mouse pairs. Only exact pointer-targeted ⌘W enters the close-and-return path. `WindowLookup` reads Accessibility attributes. `PointerWindow` and `WindowFocus` verify the target. `CloseWindowCoordinator` owns the return decision and `CloseWindowEnvironment` reads live window and dialog state. Keep fresh checks across asynchronous work and focus changes.
- `Support/` contains the bundle metadata and editable Icon Composer document. `build-app.sh` assembles and signs the app, `verify-build.zsh` records the verification run, `publish-app.swift` handles local installation and rollback, and `release.sh` prepares the notarized distribution archive. The menu bar icon is drawn in `Sources/BetterGestures/UI/MenuBarIcon.swift`.

## Previous builds

These are historical observations. Use [current routing behavior](#window-routing-and-focus) for the installed version.

### Build 55 installation record

Build 55 (source baseline `434b300`) fixed an input-thread startup crash by passing explicitly sendable work to the event thread. It added a regression test for the handoff from the main actor to the event run loop and back. The signed candidate and the installed app started successfully on December 11, 2026. Installation · Startup checks

### Build 54 startup failure

Build 54 passed controlled routing tests but crashed during the first installed launch. Its event-thread callback inherited main-actor isolation. Build 53 was temporarily restored. Startup failure

### Build 53 installation record

Build 53 gives the final Command-click window lookup the time remaining in the gesture's 500 ms budget. After that lookup, it rechecks the window stack and foreground application before sending the two mouse events. In a controlled comparison, a 75 ms lookup succeeded on an unchanged target, while a window replacement, a foreground or stack change during the lookup, and a missed deadline each produced zero events. The installation and original build 36 rollback were verified on December 11, 2026. Closeout and verification

### Build 52 installation record


### Build 51 installation record

Build 51 refines two checks on queued pointer-targeted shortcuts. If Accessibility omits a window number, the sender can identify the selected window from unique matching AX and WindowServer geometry. If new input arrives while a gesture is queued, it checks the window that actually owns the keyboard. This lets a nonactivating panel take over even when the menu bar still belongs to the original application. Maintenance verification


### Build 50 installation record

Pointer-targeted shortcuts can follow a full-screen toolbar to its document window. BetterGestures checks the control at the gesture coordinate, the toolbar's window number and its Accessibility parent chain. The keyboard focus may also identify an intermediate group in that same chain. Before posting the shortcut, BetterGestures verifies that the captured toolbar still belongs to the same document and that the document has keyboard focus. A queued shortcut gives way when you select a different window. Candidate and acceptance results


### Build 49 installation record

BetterGestures 1.1.16 build 49 replaced build 47 in `~/Applications` on December 5, 2026. This was a local installation of the personal test build. The daily app runs as a single process. The running executable and complete installed bundle matched the signed candidate. All five bindings loaded and the configuration and preferences files were unchanged. The original build 36 remained pinned at that time. Installation record · [Rollback instructions](#roll-back)

Build 49 keeps build 48’s input and window protections. On a frame with no new fingers, pending TipTap or palm evidence to check, it skips that part of recognition. The recorded touch replay took about 17 ns less per frame with identical actions. A separate attempt to skip a window-focus query did not consistently improve actual key receipt and was discarded. Measurements and verification

Settings and gesture recognition stay in the same process. The memory experiments were diagnostic only. In the December 5 experiment, build 47 started at 15.8 MiB without opening Settings. At 30 and 60 seconds after the first close, it measured 45.5 MiB. A second close settled at 45.9 MiB. The much larger graphics peak during window opening subsided. Cold-process measurement · Repeated window cycles · Heap breakdown and same-process versus separate Settings experiments

### Maintenance candidate build 48

Build 48 revokes uncertain button ownership when the macOS input event tap is interrupted. A held three-finger TipTap cannot use the old permission through that gap. Normal drag handling and the per-gesture window option are unchanged. Build 49 includes this fix. Closeout and verification

### Previous daily build 47

BetterGestures 1.1.16 build 47 replaced build 45 in `~/Applications` on December 4, 2026. At that installation, the running process matched the verified candidate and loaded the four bindings then configured. The formal rollback slot retained the original build 36 app. Installation record · [Rollback instructions](#roll-back)

Build 47 added recognition feedback for a mapped three-resting-finger TipTap, matching the two-resting-finger behavior. When macOS three-finger dragging is enabled on the built-in trackpad, a stationary trio can receive an outside tap even after the trackpad starts reporting the left button down. This path never posts a mouse event. A moving drag keeps its existing behavior. See the build 47 acceptance record.

### Standalone test candidate 46

Build 46 introduced left and right TipTaps with three resting fingers and kept each shortcut’s window option. It was tested separately while build 45 was the daily installation. Candidate acceptance · Built-in trackpad results

### Previous daily build 45

BetterGestures 1.1.16 build 45 was installed in `~/Applications` on December 2, 2026. Its running executable matched the verified signed candidate. The formal rollback slot held the original build 36 at that time. Installation record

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

Build 40 verified the captured window and posted one native shortcut per gesture. A later gesture could proceed independently after an ignored command, an offscreen window or editing in another app. The sender did not queue skipped gestures for later delivery. A new gesture could inherit the original return window if the association was still valid. The receiving app decided what to close and when.

### Previous test build 39

The `codex/restore-focus-after-close` branch began at `37c8806` using build 36's window targeting. In build 39, a verified tab close could trigger a return to the original window. Cross-app restoration could also follow an observation period. A pending same-app close could block gestures that would select a sibling window.

Build 40 removed the pending-close block. Starting with build 44, the automatic return required evidence that the entire target window had closed. The earlier background-delivery candidates are preserved on `personal/multitouch-mappings`.

### Former rollback build 36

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

## Interface language

Starting with build 58, the app uses English labels, help, accessibility text and messages directly in Swift. Keyboard glyphs still follow your active input layout. System dialogs, numeric formatting and date formatting follow macOS settings.

## License

MIT. See [LICENSE](LICENSE).
