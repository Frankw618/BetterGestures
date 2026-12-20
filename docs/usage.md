# Using BetterGestures

## Build requirements

Use an Apple Silicon Mac running macOS 15 or later, Xcode 26 or later with Swift 6.2+, and Git. Use a full clone for the [verification tools](validation.md), which also require Ruby and Node.js with its built-in test runner. This checkout builds **BetterGestures 1.1.16, build 84**.

| From the repository root | Effect |
| --- | --- |
| `make test` | Run the Swift, C, userscript and isolated keyboard and drag tests. |
| `SIGN_IDENTITY=- make app` | Build an ad hoc signed bundle under `build.noindex/` without launching it. |
| `SIGN_IDENTITY=- make verify-build` | Run the test and packaging checks, build the app and verify its contents without opening it. |
| `make run`, `make settings`, `make debug` | **Build, install and launch** the app. These commands can replace the installed copy. |

SwiftPM reads [Package.resolved](../Package.resolved) and fetches [WindowFocusKit 1.1.0](https://github.com/Frankw618/WindowFocusKit/tree/1.1.0) for window identity, keyboard focus and browser checks. You can build from this repository alone. The installed app runs independently of the source directories.

The first app build or Universal Control test fetches [Karabiner headers at a pinned revision](../Support/UniversalControl/build.zsh). The build runs locally and does not register a service or install a driver.

This unsandboxed app uses Apple's private `MultitouchSupport.framework`, undocumented Universal Control state and private drag preferences. macOS updates can change these interfaces. Debug output can include raw touch coordinates. Keep it out of issues and public archives.

## Before installing

The app is named **BetterGestures** on disk. It shares the original app’s bundle identifier, installation path, preferences and configuration. Quit the other edition and back up `~/.config/better-gestures/config.json` if it exists. Switching builds can change which copy has Accessibility permission. The two editions are unsuitable for side-by-side use. Opening an existing configuration leaves the file intact. The next settings edit removes retired swipe, double-tap and two-tapper bindings and their obsolete thresholds.

1. Run `make app` with an Apple Development signing identity. For local gestures only, `SIGN_IDENTITY=- make app` produces an ad hoc build. The cross-device keyboard service requires a team signature.
2. To install that build, run `make install-built` and open `~/Applications/BetterGestures.app`. This step can replace another copy at that location. The menu bar icon opens Settings. Double-clicking an uninstalled build exits without starting a listener. The [startup check](validation.md#desktop-checks) supplies the required test flag when verifying a candidate.
3. In **System Settings → Privacy & Security → Accessibility**, grant access to the installed copy for event delivery, focus and input filtering. Ad hoc builds may need a fresh permission grant after rebuilding.
4. Open **Settings → Live** to inspect contacts. While Settings is in front, gestures stay in preview. To try a real shortcut, start with a disposable browser tab and move Settings out of the foreground. A mapped ⌘W can close a window.

The application shortcuts ⌥⇧Space (ChatGPT) and ⌃⇧Space (Terminal) register globally at startup. These fixed bindings are independent of trackpad gestures and remain active during preview. A conflict appears in the menu, where you can retry registration.

## Default bindings

| Input | Action |
| --- | --- |
| Rest two fingers, then tap a third on their left | Focus the window under the pointer and send ⌘W. |
| Rest two fingers, then tap a third on their right | Focus the window under the pointer and send ⌘T. |
| Tap three fingers together | Command-click at the pointer, with a [middle click on Bilibili](#browser-clicks). |

The built-in trackpad and Magic Trackpad support these bindings. Only the built-in pad uses the edge-palm filter and early drag release. The two global application shortcuts remain independent of the gesture settings.

## Choosing the recipient

In **Settings → Gestures**, choose a row and record a shortcut. The **Focus window under pointer first** setting determines what happens when you are typing in one window and pointing at another.

| Action | Example | Behavior |
| --- | --- | --- |
| Keyboard shortcut | `cmd+t` | Send to the current keyboard recipient. |
| Focused shortcut | `focus+cmd+t` | Select the window under the pointer and check the recipient before sending. |
| Command-click preset | `cmd+click` | Check the window and [page under the pointer](#browser-clicks) before posting the click. |

TipTap requires the resting fingers to settle first. Tap outside those fingers on the chosen side. The app also supports taps, holds and physical clicks with three to five fingers. Only configured actions participate. macOS handles swipes. If a native gesture also fires, review the assignments in **System Settings → Trackpad**.

**Restore focus after ⌘W** applies to focused close shortcuts on this Mac. A closed tab can leave the window open. In that case the browser keeps focus. A save dialog or a manual switch also prevents an automatic return. See [window selection and close handling](architecture.md).

### Browser clicks

The default three-finger tap and other `cmd+click` gestures work without a userscript. On the Mac, BetterGestures checks the browser window under the pointer when you make the gesture.

| Target | Action |
| --- | --- |
| Web content on `bilibili.com` or a subdomain in Safari or Google Chrome | Middle click with no Command modifier. On a recommendation link this lets the browser open a tab while the original video stays in place. |
| Another verified page, a recognized toolbar or menu, or an app outside these two browsers | Ordinary Command-click. |
| A browser target that changes or cannot be verified after a retry | Cancel the gesture without sending a click. |

The current page determines the action. A link to Bilibili from another website still gets Command-click. Sites and browser settings control what a middle click does. The check uses Accessibility during the gesture and keeps no browsing history.

Physical mouse clicks are unchanged. The optional [Safari userscript](../Userscripts/Bilibili%20Recommendation%20Command%20Click.user.js) handles physical Command-left-clicks on recommendation links on Bilibili video pages. It requires a userscript extension. BetterGestures never installs or configures extensions.

## Configuration

Settings stores gesture bindings, thresholds and excluded application identifiers in `~/.config/better-gestures/config.json`. This abbreviated example shows the public defaults. The generated file includes a `tuning` section as well.

```json
{
  "gestures": {
    "twoAnchorTipTapLeft": "focus+cmd+w",
    "twoAnchorTipTapRight": "focus+cmd+t",
    "threeFingerTap": "cmd+click"
  },
  "excludedBundleIDs": []
}
```

To exclude an app, add its bundle identifier to the array, save the file and select **Reload** in General. Existing files retain their own exclusions. Keys use physical US ANSI positions. Recording a shortcut in Settings can be easier on a different layout.

A malformed file at startup pauses gesture actions and filtering. Repair it and reload. A failed reload keeps the last working mappings. Before the app saves over a malformed file, it backs up its contents to `config.json.bak`. Keep both files private.

## Optional system features

- **Focus Follows Mouse** waits until the pointer stops moving for the configured delay. Moving again restarts the timer. This changes where you type, even without a click.
- **App Exposé and Mission Control** can focus a window on entry to native overview gestures. If both directions are enabled, focus can move as soon as four or five fingers land, even if you cancel the swipe.
- **Three-Finger Drag** can release a drag early and resume it on the built-in trackpad. Enable native three-finger dragging in **Accessibility → Pointer Control → Trackpad Options** first.
- **Pause during Universal Control** can temporarily disable native three-finger dragging on all Mac trackpads while the pointer is on another device. The worker restores the prior setting on return or exit. This option is independent of keyboard handoff.

## Mac and iPad

Connect the devices with [Universal Control](https://support.apple.com/en-us/102459). For keyboard handoff, use a team-signed build with [Karabiner-Elements](https://karabiner-elements.pqrs.org/) and its [VirtualHIDDevice 8.9.0 service](https://github.com/pqrs-org/Karabiner-DriverKit-VirtualHIDDevice/tree/v8.9.0). In **General → Universal Control**, select **Enable Helper** and approve the background item in System Settings. Check keyboard readiness before trying a gesture. External mouse motion tracking across devices also requires Input Monitoring.

The pointer and keyboard can be on different devices. A plain shortcut follows the keyboard. A focused shortcut can request a transfer to the pointer’s device. The receiving device chooses the window. A sent event in Live cannot confirm that an iPad app acted on it. Use **Remove Helper** before switching to an edition without this service.

## Updates and rollback

Build and verify the replacement separately. Quit the installed app before using `make install-built`. Replacing a healthy, distinct copy preserves the previous signed app in `~/Applications/.bettergestures-rollback.noindex/BetterGestures.app`. Reinstalling identical contents leaves this slot intact. With both copies healthy, quit the app and run `make rollback` to exchange them. Reopen the installed copy and check the version and permissions. The rollback applies to the app bundle. Configuration and preferences are separate.

## Third-party credits

- [BetterGestures v1.1](https://github.com/ozberkdicle/BetterGestures/tree/v1.1) by ozberkdicle provided the original app, input bridge and recognizer. Its four original Git commits and [MIT license](../LICENSE) are preserved.
- [OpenMultitouchSupport](https://github.com/Kyome22/OpenMultitouchSupport) provided the touch structure layout used in the [C bridge](../Sources/MultitouchBridge/MultitouchBridge.c).
- [WindowFocusKit](https://github.com/Frankw618/WindowFocusKit) provides the shared window and browser checks. Its [MIT notice](https://github.com/Frankw618/WindowFocusKit/blob/1.1.0/LICENSE) ships at `Contents/Resources/WindowFocusKit/LICENSE`.
- [MagicSwipe](https://github.com/sai2729/MagicSwipe/blob/f8379a0e6f2aa3af9d22f0846f482321b3417876/README.md#how-it-works) described the virtual mouse button technique used to request a keyboard transfer.
- The [bundled notices](../Support/UniversalControl/Notices.txt) include the OpenMultitouchSupport license and the terms for Karabiner, pqrs, Asio, nod, type_safe and GSL.
