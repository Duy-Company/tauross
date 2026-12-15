<p align="center">
  <img src="docs/icon.png" width="100" alt="Tauross icon">
</p>

<h1 align="center">Tauross</h1>
<p align="center">Your phone, on your Mac.</p>
<p align="center">
  <a href="https://github.com/Duy-Company/tauross/releases/latest">Download</a> ·
  <a href="https://github.com/Duy-Company/tauross/issues">Report an issue</a>
</p>

Tauross is a lightweight macOS app for mirroring Android devices, iPhones and iPads. It has a compact, English-only interface with a white background and moss green accents.

## Features

- **Android over USB or Wi-Fi** — connect authorized devices, pair using Android 11+ Wireless debugging, or use a running Android emulator.
- **Android control** — click, drag, scroll, and type from your Mac. Back, Home, and Recent Apps are also available in the Device menu.
- **Android clipboard** — text copied on Android automatically becomes available to paste on your Mac. Use **⌘V** in the mirror to paste Mac clipboard text on Android, including Unicode; **⌘C**, **⌘X**, and **⌘A** copy, cut, and select all in the Android app. Requires input control.
- **Android stream settings** — choose resolution, frame rate, and video bitrate; enable input control and stay-awake.
- **iPhone and iPad** — experimental Wi-Fi and USB control for paired devices running iOS or iPadOS 27+ with Xcode 27.2. USB view-only capture remains available through CoreMediaIO and AVFoundation.
- **Location** — run a device scenario, choose a preset, search Apple Maps or create a route with multiple pins.
- **Separate mirror window** — resize by dragging its edges, keep the correct video aspect ratio, and use the standard macOS window controls.
- **Multiple devices at once** — each device has its own macOS window, toolbar, input, screenshots, and recording. Mirror windows remain separate even when macOS is set to always open windows as tabs; each has native close, minimize, and zoom controls and its own entry in the app's window list. Clicking Mirror again brings that device's existing window forward, including when minimized. Closing or disconnecting one device leaves the others running.
- **PNG screenshots** — save the current device screen with **⌘S**.
- **Mirror tools** — a companion toolbar sits outside the mirror window, with Android power, volume, navigation, rotation, and notifications; both platforms have screenshot and recording buttons.
- **Video recording** — save H.264 or HEVC video in MP4 or MOV, with separate resolution, frame rate, and bitrate settings for Android and iOS. Android shares one capture between mirroring and recording, at the higher quality requested by either output.
- **Local capture folder** — screenshots and recordings are saved under `~/tauross/screenshots` and `~/tauross/recordings` by default. Existing `~/.tauross` folders remain in use after updating. Choose another folder in **Settings → Saved Captures → Change Capture Folder…**, or open it from Settings or the Device menu. The selection is remembered; existing captures and recordings already in progress keep their original location.
- **In-app updates** — check for updates from the Tauross menu, with signed update feeds and downloads powered by Sparkle.
- **Bundled tools** — Tauross includes ADB, scrcpy-server, Sparkle and the iOS bridge. iOS control and location simulation require Xcode 27.2.

## Install

Requires **macOS 14 or later**, on **Apple Silicon or Intel**.

1. Download the universal `.dmg` or `.zip` from [Releases](https://github.com/Duy-Company/tauross/releases/latest).
2. Copy **Tauross.app** to **Applications** before opening it.
3. Select a device and click **Mirror**.

The initial release is ad hoc signed and is not Apple notarized. Sparkle's dedicated Ed25519 signatures protect update feeds and archives; these are separate from Apple's Developer ID signing.

## Connect a device

### Android

Enable **Developer options → USB debugging**, connect a data-capable USB cable, unlock your phone, and accept **Allow USB debugging**. Authorized Android emulators appear in the same device list.

For Wi-Fi, use **Tauross → Settings… → Android → Connect over Wi-Fi…**. On Android 11+, pair with the six-digit code from **Wireless debugging → Pair device with pairing code**, then connect with the IP address and **connection port** from the main Wireless debugging screen. The pairing and connection ports are different. Your phone and Mac need a reachable shared network.

### iPhone / iPad

For **Control**, install and launch Xcode 27.2, enable Developer Mode, and pair the unlocked device in Device Hub. Keep the Mac and the device on the same Wi-Fi network or connect via USB. Tauross lists paired devices even without a cable. Select **Wi-Fi · Control** and click **Mirror**. If the transport is still unknown, **Paired · Control** opens the connection on demand. Offline and older devices show their status in the list. Click to tap, hold or drag to swipe, type basic Latin keys, or use **Home**. No camera permission is needed for this stream.

If CoreDevice reports that the device is locked, Tauross waits for you to unlock it and then reconnects automatically. Click **Cancel** to stop waiting. In **Settings → iOS**, **Show pointer on hover** sends pointer moves to the controlled device. This is on by default and takes effect immediately. CoreDevice negotiates stream quality automatically. The **Video Recording** controls affect saved files only.

For **USB · View only**, connect with a data-capable USB cable, unlock the device, and choose **Trust This Computer**. Allow Tauross access to **Camera** when macOS asks: the iOS screen is exposed as a capture source. Close QuickTime if it is using that source.

### Simulate location

Open **Location** from the right toolbar on a paired iOS mirror. A device scenario starts immediately. For a static location, select a city, search for a place or click on the map, then choose **Set Location**. Use **Route** to add points in order, choose a speed and click **Start Route**. The device travels along straight segments. Apple Maps search requires network access.

Simulation affects the device and can outlast the window. Click **Stop** to restore the real location. If disconnected, reconnect and click **Stop** or clear the simulation in Device Hub. The available scenarios and simulation support depend on the device and Xcode.

## Controls

| Action | Control |
|---|---|
| Mirror a device | Select it, then click **Mirror** |
| Android touch / swipe / scroll | Click / drag / scroll in the mirror window |
| Android Back | Esc or right-click |
| Android copy / cut / paste / select all | **⌘C** / **⌘X** / **⌘V** / **⌘A** in the mirror window |
| Stream settings | **⌘,** |
| Refresh devices | **⌘R** |
| Save screenshot | **⌘S** |
| Start / stop recording | **⇧⌘R** |
| Recording quality and format | **⌘,** → Android or iOS → **Video Recording** |
| Stop mirroring | Close the mirror window or **⌘.** |
| Stop every mirror | **Device → Stop All Mirroring** |
| Show device list | **⌘N** |
| Check for updates | **Tauross → Check for Updates…** |

Changes to an active Android stream take effect with **Apply & Restart** in Settings. Applying restarts the named device's mirror and closes Settings. Automatic update checks can be toggled in the Tauross menu; installing an update requires your confirmation.

Device commands and keyboard shortcuts target the focused mirror, or the selected device when using the device list. Settings identifies the device that will be restarted when applying stream changes. Stream defaults apply to newly opened mirrors; existing devices keep their active settings until explicitly restarted. Quitting Tauross finishes every device's active recording before exiting.

Recording settings are saved separately for each platform and apply to the next recording. Android uses a single shared capture and decoder; it briefly reconnects the mirror if capture quality needs to change when recording starts or stops. While recording, the capture resolution, frame rate, and bitrate satisfy the higher stream/recording requirements, while the saved video uses its own output settings. HEVC with a lower bitrate can reduce file size; changing the MP4/MOV container alone does not reduce it. iOS recording quality is limited by the active capture source. Recordings contain video only. If the device rotates during recording, the new orientation fits inside the initial video dimensions with letterboxing. Closing the mirror or quitting Tauross finishes the recording before exit.

## Current limitations

- One mirror window per source; there is no fixed app limit on the number of devices mirrored simultaneously.
- The experimental CoreDevice stream and input rely on undocumented Apple interfaces. They still need physical-device validation and may break across Xcode or OS updates. Use the separate USB view-only entry if unavailable. Earlier iOS versions support USB viewing only.
- iOS input covers single-touch gestures and basic US keyboard keys. Multi-touch and input method composition are unsupported.
- Audio forwarding and recording audio are not included.
- Android keyboard text input has limitations with complex Unicode and input methods; use clipboard paste for Unicode text. Clipboard sharing supports text, not images or files. Paste and injected copy/cut require Android 7 or later and an app that supports those actions. Mac clipboard text is sent when you paste in the mirror; Android clipboard changes sync automatically while mirroring.
- USB debugging / Wireless debugging authorization is required by Android itself.

## Build from source

Requires **Xcode 16 or later** with Swift 6. Open `Tauross.xcodeproj` and select the **Tauross** scheme. Xcode resolves the pinned Sparkle package; end users receive the embedded framework.

```sh
./Scripts/build.sh Release
```

The app is generated at `build/DerivedData/Build/Products/Release/Tauross.app`. Builds include both `arm64` and `x86_64`.

```sh
./Scripts/test.sh
./Scripts/test-updates.sh
python3 -m unittest discover -s Tests -p '*Tests.py'
# Optional: stream test against an authorized device or emulator
TAUROSS_TEST_DEVICE=emulator-5554 ./Scripts/test.sh --filter AndroidIntegrationTests
```

Run `python3 Scripts/generate-project.py` after adding or removing Swift source files. See [UPDATES.md](UPDATES.md) for release and updater configuration, and [DEPENDENCIES.md](DEPENDENCIES.md) for bundled tool versions and third-party licenses.

## Acknowledgments

Android mirroring uses [scrcpy-server](https://github.com/Genymobile/scrcpy) and [ADB](https://android.googlesource.com/platform/packages/modules/adb/), with native VideoToolbox decoding on macOS. Updates use [Sparkle](https://sparkle-project.org/). Third-party license notices are included in the app.
