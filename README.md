# SleepMode

SleepMode is a small, local-only macOS menu bar app for keeping your Mac awake when you need it and returning to normal sleep behavior when you do not.

With coding agents, the usual move is to leave the laptop slightly open so a long-running job does not sleep when you walk away. Stay Awake is the closed-lid version of that. The Mac keeps running, the display turns off when you close the lid, and you do not have to carry a computer that is cracked open.

<img src="docs/software-engineers-before-vs-after-agents.png" width="512" alt="Software engineers before vs after agents">

[Cormac (@cormachayden_)](https://x.com/cormachayden_), *software engineers before vs after agents*

## Features

- **Stay Awake** — prevent system sleep from the menu bar.
- **Normal** — restore standard macOS sleep and lid behavior.
- **Lid-close display control** — while Stay Awake is active, closing the lid turns the display off without putting the Mac to sleep. macOS still controls when your password is required.
- **Wi-Fi during sleep** — optionally turn Wi-Fi off when macOS actually starts sleeping and restore it after wake.
- **Bluetooth during sleep** — optionally turn Bluetooth off during sleep and restore it after wake.
- **Launch at Login** — start SleepMode automatically when you sign in.
- **Remember selected mode** — optionally restore the last confirmed mode when the app opens.
- **Safe recovery** — verify changes against the live macOS state and restore settings SleepMode changed when it quits or starts again.
- **Private by design** — no accounts, analytics, cloud services, or network connection.

## Getting started

Download `SleepMode.app` from [Releases](https://github.com/kryspyy/SleepMode/releases). The published build is **locally signed, not notarized**: it does not have a Developer ID signature, so macOS Gatekeeper may warn when you open it.

1. Unzip the release and move `SleepMode.app` to `/Applications`.
2. Open SleepMode. When macOS says it was not opened, click **Done**.
3. Open **System Settings → Privacy & Security**, scroll to **Security**, and click **Open Anyway**.
4. Click the SleepMode icon in the menu bar.
5. Choose **Stay Awake** or **Normal**.
6. Use the **Wi-Fi** and **Bluetooth** switches if you want those radios turned off while the Mac sleeps.

The first time you choose **Stay Awake**, macOS asks for administrator authorization to set up SleepMode’s helper. An app update can require approval again. Ordinary switches between Stay Awake and Normal do not need another password. If macOS asks you to allow the helper in **System Settings → Login Items & Extensions → Allow in the Background**, approve SleepMode there.

## Modes

### Stay Awake

SleepMode prevents system sleep and watches for lid changes. When the lid closes, it turns the display off while keeping the Mac awake. Set **System Settings → Lock Screen → Require password after screen saver begins or display is turned off** to **Immediately** if you want the Mac to require authentication as soon as the display turns off.

### Normal

SleepMode returns the Mac to standard macOS sleep behavior and stops lid monitoring. Quit also restores Normal mode.

## Sleep-time radio controls

The **Off while asleep** switches are available in the menu bar popover. SleepMode only changes a radio after macOS reports that the Mac is going to sleep. It records whether it made the change and restores that radio after wake, when the app opens, when the option is disabled, or when the app quits.

If Wi-Fi or Bluetooth was already off, SleepMode leaves it off. It only restores a radio that it turned off itself.

## Settings

Open **Settings…** from the menu bar popover to configure:

- **Launch at Login** — open SleepMode automatically when you sign in.
- **Remember selected mode** — restore the last confirmed mode when SleepMode launches. When this is disabled, the app starts in Normal mode.

## Safety and privacy

SleepMode reads the live macOS state before and after important changes, so the menu does not claim a mode or radio state that was not confirmed. If an operation fails, the app shows the error in the menu instead of silently pretending it succeeded.

SleepMode is entirely local. It does not create an account, collect analytics, or contact a server. The app's only persistent system change is the sleep setting used by Stay Awake, and it explicitly restores that setting to Normal when you switch modes or quit.

## Requirements

- macOS 26.0 or later
- A copy of `SleepMode.app` from [Releases](https://github.com/kryspyy/SleepMode/releases), or a build from source

## Build from source

SleepMode is a native SwiftUI project with no third-party dependencies.

1. Open `SleepMode.xcodeproj` in Xcode.
2. Select the **SleepMode** target and choose your Development Team under **Signing & Capabilities** if you are making a distributable build.
3. Build the **SleepMode** scheme.
4. Move the resulting app to `/Applications` before testing the one-time helper installation.

From Terminal, the equivalent build and test commands are:

```sh
xcodebuild \
  -project SleepMode.xcodeproj \
  -scheme SleepMode \
  -destination 'platform=macOS' \
  -derivedDataPath /tmp/SleepModeDerivedData \
  build

xcodebuild \
  -project SleepMode.xcodeproj \
  -scheme SleepMode \
  -destination 'platform=macOS' \
  -derivedDataPath /tmp/SleepModeDerivedData \
  test
```

The test suite covers confirmed mode transitions, authorization failures, lid-close handling, sleep/wake radio ownership and recovery, remembered mode, launch-at-login, and shutdown cleanup.

## Technical overview

- The menu bar UI is built with SwiftUI `MenuBarExtra`.
- Stay Awake uses a small privileged helper to apply the fixed `pmset` sleep-setting changes required by macOS. Developer ID builds use the bundled `SMAppService` helper. Locally signed builds use an administrator-approved helper that only accepts connections from the approved app build.
- Lid changes are observed through public IOKit notifications with a live-state polling fallback. The display is turned off with macOS's `/usr/bin/pmset displaysleepnow` command.
- Sleep and wake events come from `NSWorkspace`. Wi-Fi uses CoreWLAN and `networksetup`; Bluetooth uses `IOBluetooth`.
- System operations run away from the main UI thread, and state changes are confirmed from the live system before the UI is updated.
- The app uses Hardened Runtime and is intentionally not sandboxed because it integrates with IOKit, CoreWLAN, IOBluetooth, Service Management, and macOS power/network tools. It does not need Accessibility permissions. Locally signed builds use the standard macOS authorization prompt to install the helper.

## License

SleepMode is available under the [MIT License](LICENSE). Codex and Cursor wrote all of it, so being precious about the code would be kinda weird.
