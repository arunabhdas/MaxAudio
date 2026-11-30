# MaxAudio for iOS

A native SwiftUI app (iOS 27+, iPhone and iPad) with a Rust signal-processing core.

- **Listen** – MaxAudio's own Live Listen: microphone to headphones with up to +48 dB of boost, EQ and a limiter. Runs in the background and can be toggled from Control Center, the Lock Screen, the Action Button, Siri and Shortcuts.
- **Boost** – a library of audio and video files and DRM-free Music library tracks, played through the same boost, with export of boosted copies (video is copied without re-encoding).
- **Devices** – the live audio route, the system output picker, microphone selection, and scan / connect / disconnect / auto-reconnect / battery for Bluetooth LE devices.

## What iOS does not allow

These are platform limits, not missing features:

- Apps cannot connect or disconnect classic Bluetooth audio devices (AirPods, most headphones and speakers). Only the system can; the Output row opens the system picker.
- Apps cannot toggle Apple's own AirPods Live Listen. MaxAudio provides its own instead.
- Apps cannot boost other apps' audio or phone calls. Boost applies to sound MaxAudio plays itself.
- Boost cannot exceed the hardware's maximum output or iOS's headphone-safety limit. It makes quiet audio much louder; a limiter prevents clipping.

## Build

Requirements: Xcode 27, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and Rust with the iOS targets.

```sh
# One-time
rustup target add aarch64-apple-ios aarch64-apple-ios-sim

# Build the Rust core into Frameworks/MaxAudioDSP.xcframework
# (repeat whenever anything under dsp/ changes)
./Scripts/build-dsp.sh

# Generate MaxAudio.xcodeproj (repeat whenever project.yml or the file list changes)
xcodegen generate

open MaxAudio.xcodeproj
```

In Xcode, select your team for both the **MaxAudio** and **MaxAudioControls** targets (Signing & Capabilities), then run on a device. Both targets use the app group `group.com.offsideai.maxaudio`, which the Control Center toggle needs to show the right on/off state.

The simulator has no Bluetooth and no headphones, so Live Listen, the Bluetooth LE list and the Control Center toggle must be tried on a real iPhone or iPad. The simulator build targets Apple Silicon Macs only.

## Test

```sh
# Rust DSP core (runs on the Mac)
cd dsp && cargo test

# Swift tests (simulator)
xcodebuild test -project MaxAudio.xcodeproj -scheme MaxAudio \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' CODE_SIGNING_ALLOWED=NO
```

## Layout

| Path | Contents |
|---|---|
| `dsp/` | Rust crate: high-pass, 3-band EQ, gain, look-ahead limiter, meters, C header |
| `Scripts/build-dsp.sh` | Builds the crate for device and simulator and packages the XCFramework |
| `MaxAudio/Audio/` | Audio session, Live Listen engine, boost Audio Unit, player tap, exporter |
| `MaxAudio/Library/` | The persistent Boost library |
| `MaxAudio/Bluetooth/` | Bluetooth LE manager |
| `MaxAudio/Features/`, `MaxAudio/UI/` | SwiftUI screens and shared controls |
| `Shared/` | Code compiled into both the app and the extension (intents, shared state) |
| `MaxAudioControls/` | Widget extension: Control Center toggle and Live Activity |
| `MaxAudioTests/` | Swift tests |

`MaxAudio.xcodeproj` and `Frameworks/` are generated and not checked in.

## Not built yet

Apple Watch remote control (Phase 2).
