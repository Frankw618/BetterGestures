# Using TrackpadGestures

## Before installing

The app is named **BetterGestures** on disk. It shares the original app’s bundle identifier, installation path, preferences and configuration. Quit the other edition and back up `~/.config/better-gestures/config.json` if it exists. Switching builds can change which copy has Accessibility permission. The two editions are unsuitable for side-by-side use.

1. From a [full source checkout](../README.md#build-and-test), run `make app` with an Apple Development signing identity. For local gestures only, `SIGN_IDENTITY=- make app` produces an ad hoc build. The cross-device keyboard service requires a team signature.
2. To install that build, run `make install-built` and open `~/Applications/BetterGestures.app`. This step can replace another copy at that location. The menu bar icon opens Settings.
3. In **System Settings → Privacy & Security → Accessibility**, grant access to the installed copy for event delivery, focus and input filtering. Ad hoc builds may need a fresh permission grant after rebuilding.
4. Open **Settings → Live** to inspect contacts. While Settings is in front, gestures stay in preview. To try a real shortcut, start with a disposable browser tab and move Settings out of the foreground. A mapped ⌘W can close a window.

The application shortcuts ⌥⇧Space (ChatGPT) and ⌃⇧Space (Terminal) register globally at startup. They are independent of trackpad gestures and remain active during preview. A conflict appears in the menu, where you can retry registration.

## Choosing the recipient

In **Settings → Gestures**, choose a row and record a shortcut. The **Focus window under pointer first** setting determines what happens when you are typing in one window and pointing at another.

| Action | Example | Behavior |
| --- | --- | --- |
| Keyboard shortcut | `cmd+t` | Send to the current keyboard recipient. |
| Focused shortcut | `focus+cmd+t` | Select the window under the pointer and check the recipient before sending. |
| Command-click preset | `cmd+click` | Post a Command-modified click at the captured pointer position. |

TipTap requires the resting fingers to settle first. Tap outside those fingers on the chosen side. The app also supports taps, holds and physical clicks with three to five fingers. Only configured actions participate. macOS handles swipes. If a native gesture also fires, review the assignments in **System Settings → Trackpad**.

**Restore focus after ⌘W** applies to focused close shortcuts on this Mac. A closed tab can leave the window open. In that case the browser keeps focus. A save dialog or a manual switch also prevents an automatic return. See [window selection and close handling](architecture.md).

For Safari, the optional [Bilibili userscript](../Userscripts/Bilibili%20Recommendation%20Command%20Click.user.js) lets the browser handle Command-clicks on recommendation links. It requires a userscript extension and applies only to Bilibili video pages. Local gestures work without it.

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
