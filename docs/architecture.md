# Input routing architecture

[BetterGestures](../README.md) routes an input through three stages. The recognizer identifies a gesture on one device, the dispatcher captures its target, and the sender verifies that target before posting an event. A recognized gesture can therefore end in cancellation.

[Contact recognition](#contact-recognition) · [Native overview gestures](#native-overview-gestures) · [Three-finger drag](#three-finger-drag) · [Window targeting](#window-targeting) · [Hover focus](#hover-focus) · [Universal Control](#universal-control)

## Contact recognition

The [C bridge](../Sources/MultitouchBridge/MultitouchBridge.c) loads `MultitouchSupport.framework` at runtime. [TouchSource](../Sources/BetterGestures/TouchSource.swift) supplies per-device frames to [GestureCore](../Sources/GestureCore/). In a TipTap, the fingers that stay down are the anchors. Another finger taps to their left or right.

| Transition | Recognition rule |
| --- | --- |
| [Scrolling to TipTap](../Tests/GestureCoreTests/GestureRecognizerTests.swift) | Motion resets the settling interval, which defaults to 150 ms. The fingers can stay down. A tap between the anchors is rejected without falling back to a three-finger Command-click. |
| [Two anchors and a shared lift](../Sources/GestureCore/GestureRecognizer.swift) | One anchor can lift with the tapper if the other stays steady. When both stay down, one can drift slightly farther on the release frame alone. This keeps earlier motion checks strict. |
| [Three anchors during a physical press](../Tests/BetterGesturesTests/StationaryTipTapPipelineTests.swift) | With native three-finger dragging enabled on the built-in trackpad, the anchors must settle before the left press. A mapped physical click takes priority. Movement over 1.5 mm for any anchor or 1 mm of mean translation disqualifies the rest of the press. |
| [Palm at an edge](../Sources/GestureCore/CornerPalmFilter.swift) | The built-in trackpad filter uses landing order, separation and movement. TipTap can ignore a distant edge contact before the physical-click count changes. Four still fingers landing together retain their count. External trackpads skip this filter. |
| [Simultaneous mouse and trackpad input](../Sources/BetterGestures/TrackpadClickSource.swift) | The sending HID service identifies the device. Mouse and unidentified presses pass through. After a rescan, continuing contacts on the same device must lift before starting another gesture. |

Three-finger Hold can fire while the user is still waiting to tap with a fourth finger. The [configuration resolver](../Sources/GestureCore/GestureConfig.swift) keeps Hold active and pauses conflicting three-anchor TipTaps if both appear in a hand-edited file.

For a mapped two- or three-anchor TipTap, a haptic pulse signals recognition, including in Settings preview. [GestureHistory](../Sources/BetterGestures/GestureHistory.swift) updates the pending row by recognition ID when delivery finishes. A late result cannot overwrite another gesture or restore a cleared row.

## Native overview gestures

[OverviewSwipe](../Sources/BetterGestures/OverviewSwipe.swift) reads Dock preferences and the built-in and Bluetooth trackpad assignments independently. App Exposé uses the downward direction and Mission Control uses the upward direction. macOS handles animation, selection and exit.

A foreground process change can precede the current Space’s update. [Earlier measurements](validation.md#why-overview-timing-matters) explain why activation timing matters. The [dispatcher](../Sources/BetterGestures/GestureActionDispatcher.swift) allows at most one focus request per touch sequence, with an 85 ms deadline.

- **Both directions enabled.** With a four-finger system assignment and no conflicting binding, focus can start as soon as four or five fingers land. This leaves more time for the Space to update. Resting the fingers, pinching or swiping sideways can also change focus.
- **One direction enabled.** A read-only lookup can start early. Activation waits for matching vertical motion. Three moving fingers can establish direction while a fourth lags.
- **Competing gestures.** Four- and five-finger tap, hold or click bindings and three-anchor TipTaps disable early activation. Native three-finger drag disables the three-finger overview path. An isolated palm cannot supply the extra finger for early activation. See [pipeline tests](../Tests/BetterGesturesTests/OverviewPipelineTests.swift).

## Three-finger drag

macOS starts the drag. On the built-in trackpad, the optional [release tracker](../Sources/BetterGestures/NativeDragReleaseTracker.swift) ends it on the first verified lift. The two remaining fingers can anchor a new TipTap. That lift alone cannot issue a shortcut.

After a drop, trailing macOS drag events can arrive while fingers regroup. [Rapid re-drag](../Tests/BetterGesturesTests/OptimizedDragPipelineTests.swift) requires three fingers on the same device, each advancing at least 1 mm along the shared direction. An active optimized drag can [continue out of Settings](../Tests/BetterGesturesTests/PreviewDragHandoffTests.swift). Unfinished preview taps are discarded.

A separate [drag worker](../Support/UniversalControl/NativeDrag.m) can temporarily suspend native three-finger drag on all Mac trackpads while the pointer is remote. It records the prior settings and restores them when the pointer returns or the parent exits. If both processes terminate, the [controller](../Sources/BetterGestures/NativeDragController.swift) checks for interrupted recovery at startup.

## Window targeting

[WindowFocusKit 1.1.0](https://github.com/Frankw618/WindowFocusKit/tree/1.1.0) checks ownership, window numbers, geometry, keyboard focus and input counters. [WindowLookup](../Sources/BetterGestures/WindowLookup.swift) supplies Accessibility reads and deadlines. [PointerWindow](../Sources/BetterGestures/PointerWindow.swift) binds those checks to the window under the pointer. BetterGestures decides when to activate a window, deliver a shortcut or return focus.

[TouchPipeline](../Sources/BetterGestures/TouchPipeline.swift) reserves a place in the dispatch queue under the recognition lock. Window lookups run outside that lock and can overlap across trackpads. The [sender](../Sources/BetterGestures/GestureActionDispatcher.swift) preserves recognition order even if a later lookup finishes first. Entering preview or changing bindings invalidates queued actions.

| Binding | Mac delivery path |
| --- | --- |
| `cmd+w` | With hover off, verify local keyboard ownership and let macOS select the current recipient. No window lookup is required. |
| `focus+cmd+w` | [Capture](../Tests/BetterGesturesTests/QueuedPointerShortcutTests.swift) records the pointer position, the window that would receive a click and the stack through that window. [ShortcutRouter](../Sources/BetterGestures/ShortcutRouter.swift) rechecks the owner and focused window before pressing modifiers. A newly exposed sibling cannot inherit the command. |
| `cmd+click` | [CommandClickSender](../Sources/BetterGestures/CommandClickSender.swift) verifies the captured window, checks for conflicting mouse input and chooses the [button and modifier](#browser-clicks) for that target. |

A focused shortcut’s **500 ms deadline** starts at recognition. Time spent in the queue, looking up the window or acquiring focus counts against the same deadline. If the app detects loss of Accessibility access after pressing a synthetic modifier, it releases that modifier and skips the main key. See [cancellation tests](../Tests/BetterGesturesTests/WindowRoutingCancellationTests.swift).

### Window compatibility

| Case | Selection rule |
| --- | --- |
| [Finder desktop](../Sources/BetterGestures/CloseWindowEnvironment.swift) | After the last window closes, Finder can report the desktop as focused. Check the Finder owner, desktop role and absence of a backing window before accepting this result. A save sheet blocks restoration. |
| [Finder Quick Look](../Support/QuickLookAcceptance/README.md) | A preview’s content can lack an Accessibility window. The desktop trial verifies that ⌘W closes PDF or text previews while the underlying Finder window stays open. |
| [Spotlight and floating panels](../Tests/BetterGesturesTests/WindowFocusTests.swift) | A panel can own the keyboard while another app remains active. Check the actual key panel before activating an application. A click-through overlay leaves the underlying window eligible. |
| [Full-screen Safari](../Tests/BetterGesturesTests/ToolbarWindowBindingTests.swift) | A detached toolbar can have its own window number. Follow its Accessibility hierarchy to a unique document in the same process and verify that relationship again before posting. |
| [Missing focus data observed in WeChat](../Tests/BetterGesturesTests/WindowNoValueFocusTests.swift) | If both system and app return `noValue`, recheck the key window and foreground owner. Without a window number, require a unique geometry match on a standard, nonmodal, unminimized window. A timeout or conflicting evidence cancels delivery. |

### Browser clicks

[WebsiteClick](../Sources/BetterGestures/WebsiteClick.swift) runs only for a mapped Command-click. It checks the process and window under the original pointer location, including a background window. [WindowFocusKit](https://github.com/Frankw618/WindowFocusKit/blob/1.1.0/Sources/WindowFocusKit/BrowserApplication.swift) reads Safari’s top-level web area or Chrome’s window document.

1. Use the current HTTP or HTTPS page to match `bilibili.com` and its subdomains. A lookalike host, link destination or URL in a query cannot select a middle click.
2. Require a web-content hit and confirm the same page again before sending an unmodified middle click. Confirmed browser controls and other verified pages keep Command-left-click.
3. A temporary failure allows one retry shared by the initial read and final check. The worker waits 15 ms within the original 500 ms deadline. A conflicting window, a changed known page or a still-unreadable target cancels delivery. No retry runs after a press.

[ShortcutRoutingPlatform](../Sources/BetterGestures/ShortcutRoutingPlatform.swift) sends the tagged press and release at the session event tap. Quartz can retain Command after a synthetic release. When needed, a tagged mouse event with zero movement restores the current modifiers without posting a key. A real modifier change during the click takes priority. [HoverFocus](../Sources/BetterGestures/HoverFocus.swift) ignores that event.

The [optional userscript](usage.md#browser-clicks) is independent of the gesture path.

### Focus restoration

[CloseWindowCoordinator](../Sources/BetterGestures/CloseWindowCoordinator.swift) records an origin only for a focus switch caused by the gesture. A separate **500 ms** interval starts when ⌘W is posted and limits when restoration can begin.

- Closing the target window can restore the original window after closure is confirmed.
- Closing one tab keeps focus on the target. [Focus continuity](../Sources/BetterGestures/CloseFocusContinuity.swift) tracks the same window or a verified tab successor for subsequent closes. Each close requires a new gesture.
- A save dialog or a user-initiated switch prevents the pending return.

## Hover focus

AppKit can stop reporting movement after the pointer leaves the Mac. [PointerDwell](../Sources/BetterGestures/PointerDwell.swift) combines local pointer events, single-finger displacement and [relative mouse movement](../Sources/BetterGestures/MouseMotionMonitor.swift) in one timer. Multi-finger scrolling can delay a handoff but cannot initiate one.

An explicit gesture invalidates older movement using the event timestamp, so a delayed mouse event cannot restart a stale hover. A newer movement gets its own 250 ms lookup budget once the gesture finishes.

## Universal Control

[UniversalKeyboard](../Sources/BetterGestures/UniversalKeyboard.swift) tracks pointer and keyboard ownership independently. With automatic hover focus off, these are the routes for a Mac and an iPad.

| Pointer | Keyboard | Plain shortcut | Pointer-focused shortcut |
| --- | --- | --- | --- |
| Mac | Mac | Current keyboard recipient | Verified Mac window under the pointer |
| iPad | Mac | Mac | Transfer keyboard focus, confirm it and send once |
| iPad | iPad | Virtual keyboard on iPad | Virtual keyboard on iPad |
| Mac | iPad | Virtual keyboard on iPad | Capture and focus the Mac window under the pointer |

The [XPC helper](../Support/UniversalControl/KeyboardService.swift) checks the app’s signing identity and current console user. A transfer uses a [virtual button 8 press](../Support/UniversalControl/KeyboardClient.cpp) lasting 12 ms with zero motion or scrolling. In early trials, buttons 32 and 16 failed to transfer focus. Button 8 worked, but in one trial sending ⌘T about 18 ms after the reported switch produced no visible tab.

[KeyboardDelivery](../Support/UniversalControl/KeyboardDelivery.swift) allows 180 ms for the ownership change, then requires 180 ms of stability. Both waits count against the focused shortcut’s 500 ms deadline. If the keyboard is already on the target device, the helper skips the pulse and both waits.

With hover enabled, [hover and the first shortcut](../Tests/BetterGesturesTests/DeviceHoverTests.swift) share one transfer. On return to the Mac, a focused gesture captures its window before waiting for the keyboard. Crossing back, losing the helper or missing the deadline cancels delivery. A failed remote shortcut never falls back to the Mac.

The receiving device chooses its window. The Mac cannot confirm that the remote app acted on a key. Remote Command-click is unsupported, and a custom button-8 mapping can react to the transfer.

## Test coverage

| Question | Evidence |
| --- | --- |
| Did a changed window stack or delayed lookup cancel the action? | [Route replay tests](../Tests/BetterGesturesTests/RouteReplayTests.swift) vary hit tests, input and permission changes with a simulated event sink. |
| Were key presses and releases paired? | [Report tests](../Tests/UniversalControl/ReportTests.cpp) enumerate 142 key usages × 32 flag combinations in memory. [Delivery tests](../Tests/UniversalControl/KeyboardDeliveryTests.swift) advance a simulated clock through handoff failures. |
| Was the intended click selected and paired? | [Website tests](../Tests/BetterGesturesTests/WebsiteClickTests.swift) cover site boundaries, ambiguous hits and page changes. [Delivery tests](../Tests/BetterGesturesTests/ClickDeliveryTests.swift) check button pairs and modifier changes with an in-memory sink. |
| Which window received the key? | The [controlled AppKit receiver](../Support/FocusAcceptance/README.md) records the receiving window independently. A “sent” entry in Live only confirms submission. |
| Did closing a window return focus? | The [close and return fixture](../Support/RestoreCloseAcceptance/README.md) observes selection after the shortcut. |

Build 82 also addresses a crash that could emerge after repeated focus polling. Reading an optional Swift closure through a lock's mutable state could add a wrapper to the callback on each read. [CallbackSlot](../Sources/BetterGestures/CallbackSlot.swift) stores the handler in an immutable entry, copies that entry under the lock and returns the handler after unlocking. [Regression tests](../Tests/BetterGesturesTests/CallbackLifetimeTests.swift) compare stack depth across 128 focus refreshes and 128 gesture notifications.

See [validation](validation.md) for test prerequisites and the distinction between isolated tests and desktop sessions.
