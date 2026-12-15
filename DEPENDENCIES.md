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
