# BetterGestures

This independently maintained version of [ozberkdicle/BetterGestures v1.1](https://github.com/ozberkdicle/BetterGestures/tree/v1.1) adds window-specific shortcuts, support for native macOS drag and overview gestures, and optional Mac–iPad keyboard handoff through Universal Control.

[Configuration](#configuration) · [Build and test](#build-and-test) · [Architecture](docs/architecture.md) · [Test results](docs/validation.md#build-84-results)

## Changes from BetterGestures v1.1

| Module | New behavior | Tradeoffs and limits |
| --- | --- | --- |
| [Window targeting](docs/architecture.md#window-targeting) | Each shortcut can follow the keyboard or target the window under the pointer at recognition. | Delivery stops if the target changes or verification takes longer than 500 ms. |
| [Focus restoration](docs/architecture.md#focus-restoration) | After ⌘W closes a window, focus can return to the original window. | Closing a tab alone keeps focus in the target window. A save dialog or manual switch cancels the return. |
| [Focus Follows Mouse](docs/architecture.md#hover-focus) | A stationary pointer can focus a window without clicking its controls. | Gestures take priority over pending hover requests. |
| [Universal Control](docs/architecture.md#universal-control) | Pointer and keyboard locations are tracked separately. Hover and shortcuts share one handoff. | A failed handoff cancels the shortcut. The Mac never retries a remote command locally. |
| [App Exposé and Mission Control](docs/architecture.md#native-overview-gestures) | The target window can receive focus as the native swipe begins. | With both directions enabled, early focus can also occur during a four-finger rest or pinch. |
| [Three-finger drag](docs/architecture.md#three-finger-drag) | Lifting one finger can drop the item and leave two fingers ready for a TipTap. | Enabling early release disables two-finger continuation on the built-in trackpad. |
| [TipTap and palm rejection](docs/architecture.md#contact-recognition) | A fourth finger can tap beside three resting fingers. TipTaps can resume after scrolling. | Three-finger Hold conflicts with the new TipTap. Only the built-in trackpad filters palm contacts at the edges. |
| [Command-click](docs/architecture.md#browser-clicks) | In Safari and Chrome, a three-finger tap on Bilibili web content sends a middle click. Other verified pages keep Command-click. | Mac only. The gesture needs no userscript. If the browser target remains uncertain, the click is cancelled. |

**Removed bindings.** macOS handles swipes, and single taps fire on lift. This version drops custom swipe shortcuts, double taps and the TipTap variant with two simultaneous tappers.

## Configuration

Each binding in `~/.config/better-gestures/config.json` selects its own route. This example assigns the same shortcut to two gestures with different targets.

```json
{
  "gestures": {
    "twoAnchorTipTapRight": "focus+cmd+t",
    "threeAnchorTipTapRight": "cmd+t"
  }
}
```

With hover off, the two-anchor gesture sends ⌘T to the window under the pointer on the Mac or requests a keyboard handoff to the iPad. The three-anchor gesture sends ⌘T wherever the keyboard is active.

[Configuration reference](docs/usage.md#configuration) · [Mac and iPad routing matrix](docs/architecture.md#universal-control) · [Finder, Spotlight, Safari and WeChat compatibility](docs/architecture.md#window-compatibility)

## Build and test

Use an Apple Silicon Mac running macOS 15 or later with Xcode 26+, Swift 6.2+, Git, Ruby and Node.js. The app’s interface is English-only. A full clone is required for tests that read historical revisions. The first build fetches pinned Karabiner headers and [WindowFocusKit 1.1.0](https://github.com/Frankw618/WindowFocusKit/tree/1.1.0). SwiftPM resolves the window and browser library automatically.

```sh
SIGN_IDENTITY=- make verify-build
```

This runs the automated checks and builds an ad hoc signed app without installing or launching it. [Cross-device keyboard delivery](docs/usage.md#mac-and-ipad) requires Karabiner and a team-signed helper. Local gestures work without either.

> [!WARNING]
> Both editions use `~/Applications/BetterGestures.app` and the same configuration. Installing can replace the upstream app. Saving changes in Settings removes retired bindings. [Back up the configuration before switching editions.](docs/usage.md#before-installing)

[Build options](docs/usage.md#build-requirements) · [Default bindings](docs/usage.md#default-bindings) · [Desktop tests](docs/validation.md#desktop-checks)

## License

[MIT](LICENSE). Based on [BetterGestures by ozberkdicle](https://github.com/ozberkdicle/BetterGestures). See [third-party credits](docs/usage.md#third-party-credits) and [license notices](Support/UniversalControl/Notices.txt).
