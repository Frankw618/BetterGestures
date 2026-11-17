# BetterGestures

This personal build of BetterGestures adds window-focused TipTap shortcuts, Command-click, and two application hotkeys. It supports the built-in trackpad and Magic Trackpad. Build from the `personal/multitouch-mappings` branch for the mappings below.

![Upstream Gestures pane with example bindings](docs/settings.png)

- Assign a shortcut by recording it or by picking one of ~75 presets (tabs, browser, editing, windows, Spaces, screenshots…).
- The Live view draws your fingers and shows recent gesture recognition and shortcut delivery results.
- Three-finger scrolling can be blocked, so three fingers only ever mean a gesture.
- Localized in English, Türkçe, Deutsch, Español, Français, 日本語 and 简体中文.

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

The TipTaps skip the shortcut if the window under the pointer changes while the action is queued or its focus cannot be verified. When an app reports that Accessibility lookup at the pointer is unimplemented, BetterGestures can identify its window by matching its position and size. This applies to WeChat and other apps that expose readable window geometry. The match must be unique within the app, including offscreen windows. Each window-focused shortcut keeps its own 500 ms deadline through queueing, window matching and the final focus check.

Command-click presses Command 80 ms before sending the mouse click and releases it immediately afterward. This timing lets a three-finger tap open a Bilibili recommendation in a new Safari tab while the original video keeps playing. If Command is already held, the gesture sends the click immediately and leaves the key held.

The click uses the original pointer position. If the window receiving the click or the foreground app changes before mouse-down, BetterGestures cancels it without haptic feedback. A window in the background can still receive a Command-click. Keyboard shortcuts also borrow requested modifiers that are already held.

The three default gesture actions give alignment haptic feedback when sent. The config's `excludedBundleIDs` list contains the individual Chrome web app excluded in the original settings. Edit gesture actions in **Settings → Gestures**. The two application hotkeys and their target bundle IDs are defined in [ApplicationHotKeys.swift](Sources/BetterGestures/ApplicationHotKeys.swift). **Settings → General → Application Shortcuts** shows their registration status and lets you retry a conflict after the shortcut becomes available.

## Install the personal build

Use this checkout on an Apple Silicon Mac running macOS 15 or later. Build with Xcode 26 or later for Swift 6.2+, Icon Composer asset compilation, and the string catalog compiler. The default build signs with an Apple Development certificate. See [signing](#signing-and-accessibility-permission) for the other signing options.

1. Open Terminal in the repository and run `make app`. The signed application is written to `build.noindex/BetterGestures.app`. If you launched the app directly from this directory, quit it first or choose a separate `APP_BUILD_DIR`.
2. Quit BetterGestures from its menu. If the installed copy has a hidden menu bar icon, run `make stop` and wait for it to exit. Run `make install-built` to copy the verified bundle into `~/Applications`. If you used a separate `APP_BUILD_DIR` in step 1, pass the same directory to `make install-built`.
3. Open `~/Applications/BetterGestures.app`. Grant that copy access in **System Settings → Privacy & Security → Accessibility**. The menu bar icon is visible by default.

The [original author's releases](https://github.com/ozberkdicle/BetterGestures/releases) distribute the upstream edition. Both editions use the same configuration path. Keep a copy of your personal config before switching editions.

## Update the personal build

1. From the personal branch, check for upstream changes as described in [AGENTS.md](AGENTS.md). Compare relevant changes with the local implementation and select the commits or parts needed for the task.
2. For an update that changes the executable or bundled resources, increment the build number in `Support/Info.plist` before building. Run `make test` and `make app`. For build or installation changes, also run `make test-packaging`. Use `make app APP_BUILD_DIR=/absolute/path/to/output` to build beside an active copy.
3. Quit the currently running BetterGestures and run `make install-built` to install the exact bundle you just verified. If you specified `APP_BUILD_DIR` in step 2, pass the same directory here. Launch the installed copy. Confirm that each TipTap acts on the window under the pointer, that a three-finger tap Command-clicks, and that each application hotkey opens the expected application. Keep the known-good rollback until the new version passes this check.

## Roll back

The November 17, 2026 update installed **1.1.8 (build 13)** from local tag `personal/v1.1.8-build.13` after a physical three-finger tap on a Bilibili recommendation in Safari opened one new tab and kept the original video playing. Its rollback copy was **1.1.7 (build 12)**. Build 10 is also archived under `rollbacks.noindex/bettergestures-personal-1.1.5-build-10-ad7e0e3.zip` with an adjacent SHA-256 file. Later updates can replace the rollback slot. To check which build is available before rolling back, run:

```sh
plutil -extract CFBundleVersion raw "$HOME/Applications/.bettergestures-rollback.noindex/BetterGestures.app/Contents/Info.plist"
```

Quit BetterGestures, run `make rollback`, and open `~/Applications/BetterGestures.app`. This restores the previous installed bundle. Your saved gesture bindings live separately in `~/.config/better-gestures/config.json`.

The last personally tested version before the icon update, **1.1.1 (3)**, is archived under `rollbacks.noindex/` and tagged `personal/v1.1.1-build.3`. The first tested version, **1.1 (2)**, is also archived there. Each ZIP has an adjacent SHA-256 file. These local backups survive `make clean`. To restore build 3 from its archive, quit BetterGestures and run the following from the repository:

```sh
(cd rollbacks.noindex && shasum -a 256 -c bettergestures-personal-1.1.1-build-3-b6ddd77.zip.sha256) && (
  restore_dir=$(mktemp -d) || exit 1
  trap 'rm -rf "$restore_dir"' EXIT
  ditto -x -k rollbacks.noindex/bettergestures-personal-1.1.1-build-3-b6ddd77.zip "$restore_dir" &&
    codesign --verify --strict --deep "$restore_dir/BetterGestures.app" &&
    make install-built APP_BUILD_DIR="$restore_dir"
)
```

## Development commands

| Command | Effect |
|---|---|
| `make test` | Run the regression tests |
| `make test-packaging` | Exercise failed builds, installation and rollback in a temporary directory |
| `make app` | Build and sign the local app bundle |
| `make stop` | Ask the installed copy to quit, including when its menu bar icon is hidden |
| `make run` / `make settings` | Install and launch the app, optionally opening Settings |
| `make debug` / `make logs` | Print raw touch frames in Terminal or follow the app's unified logs |
| `make clean` | Delete the project's `.build/`, `build/` and `build.noindex/` directories. The installed app and local ZIP archives are retained. |
| `make release` | Build a universal archive for distribution using Developer ID signing and Apple's notary service |

## Gestures

| Config key | Gesture |
|---|---|
| `threeFingerTap` / `fourFingerTap` / `fiveFingerTap` | Short, still tap with 3 / 4 / 5 fingers |
| `threeFingerDoubleTap` / `fourFingerDoubleTap` / `fiveFingerDoubleTap` | Two taps in a row. When mapped, the single tap with the same finger count waits `doubleTapWindow` for the second tap |
| `threeFingerHold` / `fourFingerHold` / `fiveFingerHold` | Rest 3 / 4 / 5 fingers without moving; fires while they are still down |
| `tipTapRight` / `tipTapLeft` | One finger rests, another taps to its right / left (repeatable) |
| `twoAnchorTipTapRight` / `Left` | Two fingers rest, a third taps to the right / left |
| `twoFingerTipTapRight` / `Left` | One finger rests, two fingers tap together to the right / left |
| `threeFingerSwipeLeft` / `Right` / `Up` / `Down`, same for `fourFinger…` and `fiveFinger…` | Swipe with 3 / 4 / 5 fingers; fires once, as soon as the distance is reached |
| `threeFingerClick` / `fourFingerClick` / `fiveFingerClick` | Press the trackpad down (physical click) with 3 / 4 / 5 fingers on it. When mapped, the click itself never reaches the app |

Unmapped gestures add no delay: a single tap waits for a possible second tap only when that double tap has a shortcut.

Only contacts in the `making`/`touching` phase count as fingers; hovering fingers and palm edges do not. Each trackpad is tracked separately. A Magic Mouse is ignored.

## Settings window

Choose **Settings…** (⌘,) from the menu bar icon. If the icon is hidden, reopen BetterGestures from Applications.

- **Gestures** groups the actions by gesture type and highlights recognized gestures. Click a field to record a physical key combination, or use its adjacent menu to choose a preset or **⌘ + Click**. When a keyboard shortcut is assigned, that menu also offers **Focus window under pointer first**.
- **Live** shows finger positions and recent gestures. A rejected gesture includes the recognition reason. A recognized gesture with a mapped shortcut shows the keys and “not sent” if delivery was skipped, including during Settings preview. An arrow beside the keys means BetterGestures posted the shortcut.
- **Tuning**: recognition thresholds as sliders, applied immediately.
- **General**: menu bar visibility, permission, scroll blocking, launch at login, devices, config file, debug logging.

Enable **Settings → General → Status → Hide menu bar icon** to hide the icon while gestures and application shortcuts continue running. Turn the switch off to show the icon again. The preference survives restarts. Launching at login keeps Settings closed.

While Settings is in front, recognized trackpad gestures highlight their rows. Leaving the preview discards pending taps and waits for fingers still touching the trackpad to lift. The two global keyboard shortcuts remain active.

**Block scrolling with 3 or more fingers** (on by default): with the system's three-finger gestures turned off, macOS turns three fingers into a scroll. This option swallows every scroll event of a touch that had three or more fingers on the trackpad, including the scroll that starts while fingers lift and the momentum. Two-finger scrolling and mouse wheels are not affected.

## Config

Gesture bindings, recognition thresholds, and excluded application bundle IDs live in `~/.config/better-gestures/config.json`. Menu bar visibility, gesture enablement, scroll blocking, and debug logging are saved in macOS user preferences. A missing JSON file is initialized with the personal defaults. If the app starts with an unreadable or malformed file, gesture actions and input filtering stay paused. Edit the file and press **Reload** in General to resume. A failed reload during use keeps the last successfully loaded mappings. Before saving a gesture or tuning change over a malformed file in that case, the app backs up its contents to `config.json.bak`.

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

Modifiers: `cmd`, `shift`, `alt`/`opt`, `ctrl`, `fn`. Keys are physical ANSI positions (for example `]` is the key where `]` is on a US keyboard); `keycode:30` gives a raw key code. On non-US layouts prefer layout-independent keys such as `tab`, arrows and letters. Arrow and function keys are sent with the same `fn` flag a real keyboard sets, so system shortcuts like `ctrl+right` (move one Space) match.

The optional `tuning` section overrides thresholds; missing fields keep their defaults. Distances are normalized (trackpad width = 1), times are in seconds.

| Field | Default | Meaning |
|---|---|---|
| `tapMaxDuration` | 0.35 | Tap: first finger down → last finger up |
| `tapMaxMovement` | 0.03 | Tap: maximum movement of any finger |
| `doubleTapWindow` | 0.25 | Double tap: maximum gap between the two taps |
| `holdDuration` | 0.5 | Hold: time to stay still |
| `holdMaxMovement` | 0.03 | Hold: maximum movement of any finger |
| `tipTapAnchorMinHold` | 0.15 | TipTap: the resting finger must be down this long before the tap (tells it apart from a two-finger tap) |
| `tipTapAnchorMaxMovement` | 0.02 | TipTap: maximum movement of the resting finger |
| `tipTapMaxDuration` | 0.30 | TipTap: maximum time the tapping finger stays down |
| `tipTapMaxMovement` | 0.03 | TipTap: maximum movement of the tapping finger |
| `tipTapPairWindow` | 0.08 | Two-finger TipTap: the second tapping finger must land within this time |
| `swipeMinDistance` | 0.12 | Swipe: average distance that triggers it |
| `swipeMaxOffAxisRatio` | 0.6 | Swipe: maximum cross-axis / main-axis ratio (rejects diagonal swipes) |
| `swipeMinFingerAgreement` | 0.5 | Swipe: each finger must move at least this share of the average in the same direction (rejects pinch and rotate) |

## Signing and Accessibility permission

macOS ties the Accessibility permission to the code signature's *designated requirement*. With ad-hoc signing that is the binary's hash, so every build loses the permission. `Support/build-app.sh` signs with your `Apple Development` certificate instead; the requirement then is the bundle id plus the certificate name and stays the same across builds.

To use another identity: `SIGN_IDENTITY="<name or SHA-1>" make install`. Without a certificate use `SIGN_IDENTITY=- make install` (ad-hoc) and grant the permission again after each build.

`make debug` runs the binary as a child of your terminal, so macOS checks the **terminal's** Accessibility permission. Use `make run` when testing shortcuts.

## Project layout

- `Sources/GestureCore`: pure logic with no AppKit dependency: touch frame model, the gesture recognizer state machine (`GestureRecognizer`), config and shortcut parsing. Covered by `swift test`.
- `Sources/MultitouchBridge`: a small C bridge to `MultitouchSupport.framework` (loaded with `dlopen`). It listens to every connected trackpad and rescans on plug/unplug and wake. The `MTTouch` layout comes from [OpenMultitouchSupport](https://github.com/Kyome22/OpenMultitouchSupport).
- `Sources/BetterGestures`: the menu bar app. Touch pipeline, shortcut sender (CGEvent), event tap that filters scrolls and clicks, SwiftUI settings window.
- `Support/BetterGestures.icon`: editable Icon Composer document with a pine-green trackpad and three sage-green fingertip contacts for the Finder and Dock icon. The build compiles the layered asset and a fallback icon for earlier macOS releases. The monochrome status item is drawn in `Sources/BetterGestures/UI/MenuBarIcon.swift`.
- `Support/`: `Info.plist`, the string catalog `Localizable.xcstrings`, and `build-app.sh`, which assembles, localizes and signs the `.app`.

## Translations

UI strings are keyed by their Turkish source text in `Support/Localizable.xcstrings`. After changing UI text run `make strings` to add new keys to the catalog, then translate them in Xcode or by editing the JSON.

## License

MIT. See [LICENSE](LICENSE).
