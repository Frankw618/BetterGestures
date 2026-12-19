# TrackpadGestures

In [BetterGestures v1.1](https://github.com/ozberkdicle/BetterGestures/blob/488943900d54fbf18c820b0c4d01aaa942874350/Sources/BetterGestures/ShortcutSender.swift), ⌘W follows the keyboard. I added a second path that follows the pointer. If I’m typing in an editor and pointing at a browser, a TipTap can close the browser’s active tab. When that browser window closes, focus can return to the editor. If the target disappears before delivery, the queued ⌘W is discarded.

I also removed custom swipes and double taps. That leaves swipe handling to macOS and lets a tap fire on lift. I changed the recognizer to distinguish a deliberate side tap from the end of a scroll, a three-finger drag or the start of App Exposé.

[Universal Control](#universal-control) · [Native Mac gestures](#native-mac-gestures) · [TipTap and palm rejection](#tiptap-and-palm-rejection) · [Window targeting](#window-targeting) · [Tradeoffs](#tradeoffs) · [Tests](#verification)

## Universal Control

Moving the pointer to an iPad can leave the keyboard on the Mac. I track both independently. With hover focus off, [each binding picks its route](Sources/BetterGestures/UniversalKeyboard.swift).

| Pointer | Keyboard | Plain `cmd+w` | Pointer-focused `focus+cmd+w` |
| --- | --- | --- | --- |
| Mac | Mac | Current keyboard recipient | Verified Mac window under the pointer |
| iPad | Mac | Mac | Request keyboard handoff, confirm it, then send once |
| iPad | iPad | iPad via virtual keyboard | iPad via virtual keyboard |
| Mac | iPad | iPad via virtual keyboard | Capture and focus the Mac window under the pointer |

**Getting the first key through.** In early iPad trials, virtual mouse buttons 32 and 16 failed to transfer focus. [Button 8](https://github.com/sai2729/MagicSwipe/blob/f8379a0e6f2aa3af9d22f0846f482321b3417876/README.md#how-it-works) worked. In one trial, sending ⌘T about 18 ms after the reported transfer produced no visible tab. The [Karabiner client](Support/UniversalControl/KeyboardClient.cpp) now presses button 8 for 12 ms without moving the pointer or scrolling. The [delivery check](Support/UniversalControl/KeyboardDelivery.swift) allows 180 ms for ownership to change, then requires 180 ms of stability. Both waits count toward the focused shortcut’s 500 ms deadline. When the keyboard is already there, the helper skips the pulse and both waits.

**Crossing back.** With Focus Follows Mouse enabled, [hover and the first shortcut](Tests/BetterGesturesTests/DeviceHoverTests.swift) share one transfer. On return to the Mac, a pointer-focused gesture captures its window before waiting for the keyboard. Crossing back again, losing the helper or missing the deadline cancels the shortcut. A failed remote ⌘W never falls back to the Mac.

**Limits.** iPadOS chooses the receiving window. The Mac cannot confirm the app acted on a key or synthesize a remote Command-click. A custom button-8 mapping can react to the handoff.

## Native Mac gestures

### App Exposé and Mission Control

I wanted a downward swipe over a background window to open App Exposé for **that app**. In a [build 70 trace](docs/validation.md#why-overview-timing-matters), **16 of 56 entries** showed the previous app. The foreground process had switched, but the current Space still identified the old app at swipe entry. Checking focus after the animation missed the error.

The [overview recognizer](Sources/BetterGestures/OverviewSwipe.swift) reads the system’s gesture assignments separately for the built-in and Bluetooth trackpads. Each entry gets at most one focus request and an 85 ms deadline.

- **Both overview directions enabled.** With a four-finger system assignment and no competing binding, four or five fingers landing can initiate focus before direction is known. This buys time for the Space to update. Resting four fingers, pinching or swiping sideways can also change focus.
- **One direction enabled.** The app can look up the target early but waits for matching vertical motion before activating it. Three fingers moving together can establish direction even if a fourth lags.
- **Conflicting input.** A four- or five-finger binding or a three-anchor TipTap disables early activation. Native three-finger drag rules out the three-finger overview path. A fourth contact already identified as a palm for TipTap cannot start overview focus. [Conflict tests](Tests/BetterGesturesTests/OverviewPipelineTests.swift)

### Three-finger drag

macOS starts the drag. Early release and re-drag share a switch for the built-in trackpad. Cross-device suspension has its own switch.

| Problem | Decision and consequence |
| --- | --- |
| Lifting one finger can leave two fingers dragging the item. | [Early release](Sources/BetterGestures/NativeDragReleaseTracker.swift) drops on the first verified lift. Two fingers can stay down for a new TipTap. The lift itself cannot send ⌘W. |
| macOS may still emit drag events after the drop. | To re-drag, all three fingers must move together on the same pad, each advancing at least 1 mm along their shared direction. Residual events alone cannot pick the item up again. [Re-drag tests](Tests/BetterGesturesTests/OptimizedDragPipelineTests.swift) |
| The pointer leaves the Mac during Universal Control. | An optional [worker](Support/UniversalControl/NativeDrag.m) saves and temporarily disables native drag across Mac trackpads. It restores the old settings on return or parent exit. If both processes stop, the [controller](Sources/BetterGestures/NativeDragController.swift) checks for unfinished recovery on the next launch. |

### Focus follows a stationary pointer

AppKit can stop reporting movement once the pointer leaves the Mac. [One dwell timer](Sources/BetterGestures/PointerDwell.swift) combines local pointer events, single-finger displacement and relative X/Y reports from a physical mouse. Multi-finger scrolling can postpone a handoff but cannot initiate one. A gesture cancels older hover work by event timestamp. A newer movement gets a fresh 250 ms to look up the window after the gesture finishes.

## TipTap and palm rejection

Upstream supported one or two resting fingers. I added a third resting finger so a fourth can tap either side. The harder cases start while fingers are already on the pad.

| Input sequence | How the recognizer decides |
| --- | --- |
| Scroll, pause, then tap to either side | The resting fingers settle again for 150 ms by default. A tap between them is rejected without firing a three-finger Command-click. The next side tap can succeed without lifting the resting fingers. [Recognition tests](Tests/GestureCoreTests/GestureRecognizerTests.swift) |
| One resting finger lifts with the tapper | The other resting finger must stay steady. If both stay down, one may drift slightly farther on the release frame alone. Earlier movement keeps the usual threshold. |
| Hold a physical left press and tap a fourth finger | On the built-in pad with native three-finger drag enabled, the three fingers must settle before the press. A mapped physical click takes priority. Each can move at most 1.5 mm, with at most 1 mm of mean translation. Once movement disqualifies that press, stopping again cannot rearm it. [Stationary press tests](Tests/BetterGesturesTests/StationaryTipTapPipelineTests.swift) |
| A palm rests near a lower corner | The [built-in palm filter](Sources/GestureCore/CornerPalmFilter.swift) considers contact order, separation and movement. A distant edge contact can be ignored for TipTap before it is safe to change the physical-click count. Four fingers landing together still count as four. Magic Trackpad keeps ordinary counting. |
| A mouse clicks while fingers rest on a trackpad | [HID attribution](Sources/BetterGestures/TrackpadClickSource.swift) ties the button to its input device. A mouse click passes through even with three fingers on a trackpad. An unknown press cannot authorize a mapped click. After a rescan, continuing contacts must lift before starting a new gesture. |

When dragging out of [Settings preview](Tests/BetterGesturesTests/PreviewDragHandoffTests.swift), an active optimized drag survives the switch to another app. An unfinished preview tap is discarded so it cannot send a key to that app.

On a mapped two- or three-anchor TipTap, a haptic pulse marks recognition, even in preview. [Live history](Sources/BetterGestures/GestureHistory.swift) records delivery separately because a window can disappear after the pulse.

## Window targeting

[Capture](Tests/BetterGesturesTests/QueuedPointerShortcutTests.swift) records the pointer position, the window that would receive a click and the stack covering that point. The [sender](Sources/BetterGestures/ShortcutRouter.swift) checks the owner and window again before pressing modifiers. If a window vanishes while ⌘W is queued, the newly exposed window cannot inherit that command.

A slow Accessibility query must not stall touch recognition. The [dispatcher](Sources/BetterGestures/GestureActionDispatcher.swift) reserves a place in the queue at recognition, then performs window lookups outside the lock. Two trackpads can finish their lookups out of order. Their shortcuts still run in recognition order, even if waiting costs the second shortcut its deadline.

| macOS behavior | Adaptation |
| --- | --- |
| A browser closes a tab but keeps its window. | [Close tracking](Sources/BetterGestures/CloseFocusContinuity.swift) retains the original editor across verified tab changes. Each close needs a new gesture. A return requires a focus switch caused by the gesture and a confirmed window closure. A save sheet or user focus change blocks it. |
| Finder can leave the desktop focused after its last window closes. | [Finder-specific checks](Sources/BetterGestures/CloseWindowEnvironment.swift) distinguish the desktop from a dialog. The [Quick Look trial](Support/QuickLookAcceptance/README.md) tests whether closing PDF and text previews leaves the Finder window intact. |
| Spotlight can own the keyboard while another app remains active. | Check the actual key panel before activating an app. Click-through overlays allow the underlying window to receive the gesture. [Focus tests](Tests/BetterGesturesTests/WindowFocusTests.swift) |
| A full-screen Safari toolbar can have a different window number from its document. | Follow the Accessibility hierarchy to a unique document in the same process. Recheck the relationship before posting. A detached toolbar cannot silently switch the shortcut to another document. [Toolbar tests](Tests/BetterGesturesTests/ToolbarWindowBindingTests.swift) |
| Both Accessibility queries can return `noValue`, as observed in WeChat. | [Recheck the key window and foreground owner](Tests/BetterGesturesTests/WindowNoValueFocusTests.swift). Without a window number, require a unique geometry match on an ordinary, nonmodal, unminimized window. Conflicting evidence cancels delivery. |

For [Command-click](Sources/BetterGestures/CommandClickSender.swift), I put the Command flag on paired mouse events so the user’s keyboard modifiers stay untouched. Bilibili recommendation cards intercept clicks in page JavaScript. An [optional Safari userscript](Userscripts/Bilibili%20Recommendation%20Command%20Click.user.js) stops those handlers only for Command-clicks on same-site recommendation covers and titles, preserving Safari’s native tab behavior.

## Tradeoffs

- **Fewer competing bindings.** Two quick taps now fire twice. I removed the variant where two fingers tap together beside one resting finger. A three-finger Hold would fire while waiting for a fourth finger, so the editor treats Hold and three-anchor TipTap as mutually exclusive.
- **Per-binding cost.** A focused shortcut can expire while checking its target. With hover off, a plain shortcut skips window lookup and follows the keyboard even if the pointer crosses to another device.
- **Compatibility.** The UI is English-only, down from seven languages. The development build targets Apple Silicon. Cross-device typing needs Karabiner and a team-signed XPC helper. Local gestures work without either.

## Verification

[Build 82 checks](docs/validation.md) passed 709 Swift tests, two userscript tests and 4,544 in-memory keyboard report sequences in a clean checkout. Separate desktop fixtures measure [which window received a key](Support/FocusAcceptance/README.md) and [where focus went afterward](Support/RestoreCloseAcceptance/README.md). They require a live session. See [queue ordering, cancellation and callback lifetime](docs/architecture.md).

[Build and usage guide](docs/usage.md) · Both editions share the app identity and configuration. Installing can replace BetterGestures. Editing an old configuration removes retired bindings.

Derived from [BetterGestures v1.1 by ozberkdicle](https://github.com/ozberkdicle/BetterGestures/tree/v1.1) · [MIT license](LICENSE) · [Third-party credits](docs/usage.md#third-party-credits)
