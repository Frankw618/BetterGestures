# From a touch frame to a shortcut

Suppose you are typing in an editor while the pointer rests over a browser. A left TipTap should send ⌘W to that browser window. By the time the keyboard event is ready, the browser may have opened a dialog, switched tabs or lost the window entirely. The app needs to remember what the gesture targeted and decide whether it is still safe to act.

## Recognize in order, capture outside the lock

1. The [C bridge](../Sources/MultitouchBridge/MultitouchBridge.c) loads the private multitouch framework at runtime. [TouchSource](../Sources/BetterGestures/TouchSource.swift) converts contacts from each trackpad into frames for [GestureCore](../Sources/GestureCore/). The recognizer can run without AppKit.
2. [TouchPipeline](../Sources/BetterGestures/TouchPipeline.swift) orders recognition and changes to input policy under a lock. It checks the device, contact continuity, active bindings and preview state. A recognized action reserves its place in the dispatch queue before the pipeline releases the lock.
3. [GestureActionDispatcher](../Sources/BetterGestures/GestureActionDispatcher.swift) lets captures from different trackpads overlap. A slow window lookup cannot hold the recognition lock. The serial sender processes reservations in recognition order, even when a later capture finishes first. Entering preview or changing bindings invalidates queued work.

[GestureHistory](../Sources/BetterGestures/GestureHistory.swift) uses the recognition ID to update a pending row when the action finishes. A late result cannot replace another gesture or bring back a cleared row.

## Decide where the event belongs

[ShortcutRouter](../Sources/BetterGestures/ShortcutRouter.swift) selects the local path from the binding.

| Binding | Target | Check before posting |
| --- | --- | --- |
| `cmd+w` | Current keyboard recipient | Verify local keyboard ownership. macOS selects the window when it processes the key. |
| `focus+cmd+w` | Mac window under the pointer at recognition | Match the captured window to the focused window. If needed, request focus and wait for confirmation. |
| `cmd+click` | Original pointer location | Check the hit target, window stack and conflicting mouse input. Post paired mouse events with the Command flag. |

A frontmost application can own several windows. A floating panel can also have keyboard focus while another application remains active. The focused path checks the owner and window number. If Accessibility cannot supply a window number, [window lookup](../Sources/BetterGestures/WindowLookup.swift) can use geometry only when it identifies a unique candidate. An ambiguous match cancels the shortcut.

The **500 ms** delivery deadline for a focused shortcut starts at recognition. Waiting in the queue and acquiring focus consume that same budget. If the app detects a loss of Accessibility access after a synthetic modifier goes down, the sender releases what it pressed and skips the main key. See the [routing cancellation tests](../Tests/BetterGesturesTests/WindowRoutingCancellationTests.swift).

## Decide whether to return focus

In the editor example, [CloseWindowCoordinator](../Sources/BetterGestures/CloseWindowCoordinator.swift) captures the original window before changing focus. Once it posts ⌘W, a separate **500 ms** window limits when a return can start.

- **Window closed.** If the gesture moved focus and the target closure is confirmed, the coordinator can restore the editor.
- **Only a tab closed.** Focus stays with the browser. [Focus continuity](../Sources/BetterGestures/CloseFocusContinuity.swift) can retain the original editor for a later close gesture while the same window or a verified tab successor remains selected.
- **A save dialog opened or the user selected another window.** The coordinator leaves the new selection alone.

Retaining an origin does not authorize a second ⌘W. Each additional close requires a new gesture.

## Cross the device boundary

[UniversalKeyboard](../Sources/BetterGestures/UniversalKeyboard.swift) tracks the pointer and keyboard separately. A pointer crossing to an iPad can leave typing on the Mac. With hover off, a plain shortcut follows that keyboard. A focused shortcut can request a transfer through the optional [XPC helper](../Support/UniversalControl/KeyboardService.swift).

The helper checks the calling app's signing identity and the current console user. When a transfer is needed, it sends a virtual mouse button 8 press and release. [KeyboardDelivery](../Support/UniversalControl/KeyboardDelivery.swift) requires the pointer and keyboard to stay together at the destination for **180 ms** after that request. This wait counts toward the original shortcut deadline. If the pointer comes back, the helper disconnects or the deadline expires, the app skips the shortcut. It never retries a failed remote action on the Mac. The iPad chooses the receiving window.

## Verify each boundary

| Question | Evidence |
| --- | --- |
| Did a changed window stack or delayed lookup cancel the action? | [Route replay tests](../Tests/BetterGesturesTests/RouteReplayTests.swift) vary hit tests, input and permission changes with a simulated event sink. |
| Were key presses and releases paired? | [Report tests](../Tests/UniversalControl/ReportTests.cpp) enumerate 142 key usages × 32 flag combinations in memory. [Delivery tests](../Tests/UniversalControl/KeyboardDeliveryTests.swift) advance a simulated clock through handoff failures. |
| Which window received the key? | The [controlled AppKit receiver](../Support/FocusAcceptance/README.md) records the receiving window independently. A “sent” entry in Live only confirms submission. |
| Did closing a window return focus? | The [close and return fixture](../Support/RestoreCloseAcceptance/README.md) observes selection after the shortcut. |

Build 82 also addresses a crash that could emerge after repeated focus polling. Reading an optional Swift closure through a lock's mutable state could add a wrapper to the callback on each read. [CallbackSlot](../Sources/BetterGestures/CallbackSlot.swift) stores the handler in an immutable entry, copies that entry under the lock and returns the handler after unlocking. [Regression tests](../Tests/BetterGesturesTests/CallbackLifetimeTests.swift) compare stack depth across 128 focus refreshes and 128 gesture notifications.

See [validation](validation.md) for test prerequisites and the distinction between isolated tests and desktop sessions.
