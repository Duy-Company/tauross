# Bundled dependencies

| Artifact | Version | Source used for this checkout | SHA-256 |
|---|---|---|---|
| `Tauross/Resources/Tools/adb` | 35.0.2-12147458 | Installed Google Android SDK `platform-tools/adb` | `9e78ca23f20ce357d156704d0eb706f90056d15310524881a1aec532be3acec3` |
| `Tauross/Resources/Tools/scrcpy-server` | 3.3.4 | Installed Homebrew scrcpy 3.3.4, upstream Genymobile | `8588238c9a5a00aa542906b6ec7e6d5541d9ffb9b5d0f6e1bc0e365e2303079e` |

Runtime does not depend on either installation. Both artifacts are copied into the app's resources. The adb binary is universal (arm64 and x86_64); the scrcpy server is Android DEX/JAR. macOS frameworks are linked from the OS. No third-party Swift packages are fetched during builds.

ADB notices: `Tauross/Resources/Licenses/Android-NOTICE.txt`.
scrcpy Apache 2.0 license: `Tauross/Resources/Licenses/scrcpy-LICENSE`.

Upstream: [ADB source](https://android.googlesource.com/platform/packages/modules/adb/), [Android Platform Tools](https://developer.android.com/tools/releases/platform-tools), [scrcpy v3.3.4](https://github.com/Genymobile/scrcpy/releases/tag/v3.3.4).

`Scripts/build.sh` ad-hoc signs the embedded ADB copy, which changes its file checksum in the built app. The checksums above identify the source artifacts in this repository.

## Update framework

**Sparkle 2.10.1** is fetched at build time from the official repository, pinned in `Tauross.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` to revision `ab7d71291238df6e0492143b120c9b696a35f603`. SwiftPM verifies its binary artifact checksum. The framework and its updater helpers are embedded in the shipped app; end users do not install it separately.

Sparkle's license is bundled at `Tauross/Resources/Licenses/Sparkle-LICENSE.txt`. See [Sparkle 2.10.1](https://github.com/sparkle-project/Sparkle/releases/tag/2.10.1).

## iOS developer bridge (experimental)

Xcode builds `Helpers/IOSBridge.m` into `Contents/Helpers/TaurossIOSBridge` for both Mac architectures. The helper uses the CoreDevice installation provided by Xcode and AVConference from macOS. No Apple private frameworks or third-party executables are copied into the application for this feature.

- Media negotiation, frame delivery and absolute pointer reports are adapted from [ipb](https://github.com/ipbtools/ipb/tree/8c227a10710dad479852aa0203de729fed57471b), MIT. See `Tauross/Resources/Licenses/ipb-LICENSE`.
- The HID request format and reports in the helper and `IOSRemoteSession.swift` are based on [iphone-use](https://github.com/shelken/iphone-use/tree/6bf94902f1c30aac712ae594a9a3a08136157a48), MIT. See `Tauross/Resources/Licenses/iphone-use-LICENSE`.

The bridge's `--check` option verifies the local framework symbols without connecting to a device. It cannot verify the private wire format or operating-system compatibility on a phone.

## Built-in iOS control and location (experimental)

`Scripts/build-location.sh` builds `Helpers/Location` with Go 1.27.5 and [go-ios](https://github.com/danielpaulus/go-ios/tree/ce32daee2115b3d25eebb1f23cfa892df0e82503) (MIT). Go and module caches are local to `build/location-tools`. The Go archives are pinned by SHA-256 and the project records module hashes in `go.sum`. The app includes `Contents/Helpers/TaurossLocation` and `Contents/Resources/TaurossLocation-LICENSES.txt`. Run `./Scripts/build-location.sh --test` for offline tests once the build dependencies are cached.

The tunnel, video negotiation, RTP handling and related test fixtures in `Helpers/Location` adapt [Pinky](https://github.com/DIYgod/pinky/tree/be245c046b89e27f1a0a27c48065743d936a3f5d/internal/driver/ios) under Apache 2.0. See `Tauross/Resources/Licenses/Pinky-LICENSE`. Tauross receives video in a gVisor network stack, sends AVC or HEVC access units to VideoToolbox and reuses the Swift input reports.

Discovery reads the local usbmuxd inventory. The helper opens a temporary userspace tunnel for the selected USB or Wi-Fi connection on demand. Wi-Fi setup is an explicit action over USB. Wireless connections require an existing pairing record.

The app does not ship Apple developer disk images. When a device needs one, the helper first checks installed support. With user confirmation it can fetch the matching 27B52 files from [doronz88/DeveloperDiskImage](https://github.com/doronz88/DeveloperDiskImage/tree/a9ae4c1c47105d195d860badf04c0e2a835b99d8/PersonalizedImages) and cache them in `~/Library/Caches/com.tauross.mac/Location`. Each file is checked against the hashes in `image.go`. The disk images and firmware match the Xcode 27.2 installation used for development. The mirror's manifests use different relative filenames. The helper uses the device’s developer services and Apple's signing service for personalization.
