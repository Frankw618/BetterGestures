# TrackpadGestures

A macOS menu bar app that sends trackpad shortcuts to the window under the pointer. Rest two fingers on the trackpad and tap a third finger to their left to send ⌘W. If the gesture brought a different window forward and closed it, the app can return keyboard focus to the window you were using.

This is an independently maintained derivative of [BetterGestures v1.1](https://github.com/ozberkdicle/BetterGestures/tree/v1.1) by [ozberkdicle](https://github.com/ozberkdicle). The original commits and [MIT license](LICENSE) are preserved. The app bundle still uses the name **BetterGestures** (1.1.16, build 82).

[Usage](docs/usage.md) · [Architecture](docs/architecture.md) · [Testing](docs/validation.md)

## What changed from upstream

BetterGestures provided the multitouch bridge, gesture recognizer, shortcut recorder, live contact view and menu bar app. This version adds control over which window or device receives an action, and how to handle a change of focus while that action is queued.

| Area | Changes in this version |
| --- | --- |
| [Window routing](Sources/BetterGestures/ShortcutRouter.swift) | Capture the window under the pointer when a gesture is recognized. Check its identity and keyboard focus before sending a shortcut. Cancel if the target disappears. |
| [Focus after ⌘W](Sources/BetterGestures/CloseWindowCoordinator.swift) | Distinguish a window closing from a tab closing or a save dialog appearing. Restore focus only when the gesture caused the switch and the window closed. |
| [Universal Control](Sources/BetterGestures/UniversalKeyboard.swift) | Track pointer and keyboard location separately across a Mac and iPad. Cancel stale requests and avoid retrying a remote action on the Mac. |
| [Hover](Sources/BetterGestures/HoverFocus.swift) and [dragging](Sources/BetterGestures/DragOwnership.swift) | Optionally focus a window when the pointer stops moving. On a built-in trackpad, support early release and rapid re-drag during native three-finger drags. |
| [Testing](docs/validation.md) | Simulate interrupted input and device changes, then use separate AppKit fixtures to check which window actually received a key. |

## Default gestures

The built-in trackpad and Magic Trackpad both support these bindings. A new configuration starts with three actions.

| Gesture | Action |
| --- | --- |
| Rest two fingers, tap a third on the left | Focus the window under the pointer and send ⌘W |
| Rest two fingers, tap a third on the right | Focus the window under the pointer and send ⌘T |
| Tap three fingers together | Command-click at the pointer |

**Settings → Gestures** lets you record a shortcut and choose whether it follows the keyboard or the pointer. **Live** shows the contacts and the outcome of each gesture. While Settings is in front, gesture actions stay in preview. Two [global shortcuts](Sources/BetterGestures/ApplicationHotKeys.swift) remain active for ChatGPT (⌥⇧Space) and Terminal (⌃⇧Space).

## Build and test

Use an Apple Silicon Mac running macOS 15 or later, Xcode 26 or later with Swift 6.2+, and Git. Tests also use Node.js with the built-in test runner and Ruby. Use a **full Git clone** for the verification tools, which read earlier revisions. The first app build or Universal Control test fetches [pinned Karabiner headers](Support/UniversalControl/build.zsh). Building the app does not register a service or install a driver.

Run these commands from the repository root.

| Command | Result |
| --- | --- |
| `make test` | Run Swift, multitouch bridge, userscript and isolated Universal Control tests. |
| `SIGN_IDENTITY=- make app` | Build an ad hoc signed copy at `build.noindex/BetterGestures.app`. |
| `SIGN_IDENTITY=- make verify-build` | Run the test and packaging checks, build the bundle and record its inventory without launching the app. |

Omit `SIGN_IDENTITY=-` to use an Apple Development identity. The optional keyboard helper requires the app and helper to share a signing team. Ad hoc signing disables that connection. The [validation guide](docs/validation.md) separates automated checks from desktop tests and historical comparisons that require local archives.

> [!WARNING]
> Both editions use `dev.ozberk.BetterGestures`, `~/Applications/BetterGestures.app` and `~/.config/better-gestures/config.json`. Installing this version can replace an existing copy. Back up your configuration before switching. **`make run`, `make settings` and `make debug` all install the app.** See the [usage guide](docs/usage.md) before launching or installing.

## Permissions and limits

- Grant **Accessibility** to the copy you launch for shortcut delivery, input filtering and window focus. Cross-device hover with an external mouse also needs **Input Monitoring**.
- Local gestures work without Karabiner. Optional cross-device keyboard delivery requires [Universal Control](https://support.apple.com/en-us/102459), [Karabiner-Elements](https://karabiner-elements.pqrs.org/) with VirtualHIDDevice 8.9.0, and approval of the signed helper. The receiving device chooses its own window.
- This unsandboxed app uses Apple's private `MultitouchSupport.framework` and undocumented system interfaces. macOS updates can change their behavior. Debug output contains raw touch data. Keep logs and diagnostic archives private.

## Credits and license

[MIT](LICENSE). The touch structure layout comes from [OpenMultitouchSupport](https://github.com/Kyome22/OpenMultitouchSupport). [MagicSwipe](https://github.com/sai2729/MagicSwipe/blob/f8379a0e6f2aa3af9d22f0846f482321b3417876/README.md#how-it-works) describes the virtual button technique used for keyboard handoff. See the [third-party notices](Support/UniversalControl/Notices.txt) for OpenMultitouchSupport, Karabiner and its dependencies.
