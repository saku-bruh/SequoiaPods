<p align="center">
  <img src="Assets/AppIcon.png" width="128" height="128" alt="SequoiaPods Icon">
</p>

<h1 align="center">SequoiaPods</h1>

<p align="center">
  Native AirPods Pro 3 menu bar controls &amp; 1:1 Desktop / Notification Center Battery Widgets for <strong>macOS Sequoia (15.x)</strong>.
</p>

---

A menu bar app and WidgetKit extension that brings **AirPods Pro 3** support to **macOS Sequoia (15.x)**, which shipped before the Pro 3 existed. Sequoia pairs with them and plays audio, but it has no Pro 3 glyphs (`airpods.pro.gen3` / `airpods.pro.gen3.chargingcase.wireless.fill`) and falls back to generic over-ear headphone icons in widgets. SequoiaPods adds the SF Symbols 7 AirPods Pro 3 glyphs, 1:1 Desktop & Notification Center battery widgets, and native noise-control UI.

## What it does

- **1:1 macOS Sequoia Battery Widgets (`Small`, `Medium`, `Large`):** Desktop and Notification Center widgets built with WidgetKit that match Apple's native `Batteries` widget pixel-for-pixel, featuring SF Symbols 7 AirPods Pro 3 headphone (`airpods.pro.gen3`, `.left`, `.right`) and buttonless U2 MagSafe Case (`airpods.pro.gen3.chargingcase.wireless.fill`) icons, charging bolt cutouts, and persistent last-known Case battery tracking.
- **Battery Telemetry:** Left, right, and case percentages in 1% steps with charging state, combining `IOPSCopyPowerSourcesByType(0)`, `CBClassicPeer`, and brief non-duplicate passive BLE (`0x07`) case peeks.
- **Noise Control:** Off, Transparency, Adaptive, and Noise Cancellation as four buttons using the same `CBClassicPeer` system path Control Center uses, so switching here and in Control Center stay in sync.
- **Volume:** A Sequoia-style sound slider in the popover and in Settings that follows changes from the keyboard or Control Center.
- **Settings:** Noise Cancellation with One AirPod, Off listening mode, ear detection, automatic connection to this Mac, microphone side, and widget earbud ring grouping (`Automatic`, `Combined`, `Split L / R`).
- **Pro 3 Glyphs:** Vector copies of the SF Symbols 7 AirPods Pro 3 and case glyphs, which Sequoia's SF Symbols 6 doesn't have.

It keeps `bluetoothd`'s native control session intact during normal operation, so **handoff between your Mac, iPhone, and iPad keeps working**, along with audio ownership and Control Center.

## Requirements

- macOS 15.0 (Sequoia) or later, Apple silicon
- AirPods Pro 3 (`A3063` / `A3064`, case `A3122`), paired with the Mac
- Bluetooth permission for the app (prompted on first launch)

## Build & Install

```bash
swift build -c release
bash Scripts/build_app_bundle.sh   # builds app + WidgetKit .appex, generates AppIcon.icns, ad-hoc signs, installs to /Applications, and registers widget
```

With full Xcode installed this works as-is. With only the Command Line Tools on a macOS 27 machine, point the build at an older SDK if needed:

```bash
export SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
bash Scripts/build_app_bundle.sh
```

The app is ad-hoc signed. On first launch, right-click it and choose Open, or run `xattr -cr /Applications/SequoiaPods.app`.

## Why there's no Adaptive strength slider, Conversational Awareness or Heart Rate in default mode

On macOS 26 and later, System Settings has an Adaptive strength slider (0–100%), Conversational Awareness, and heart-rate readings for the Pro 3.

**How these features travel.** AirPods talk to their host over a Bluetooth control channel called AACP (L2CAP PSM `0x1001`). Adaptive strength is control command `0x2E`, Conversational Awareness is `0x28`, and heart rate and speech events (`0x4B`) travel over the same channel.

**macOS owns that channel.** As soon as the AirPods connect, `bluetoothd` opens its own AACP session for handoff to your iPhone and iPad, audio ownership, battery updates, and Control Center's noise control. The AirPods accept one AACP host per device.

**The proper route is Apple-only.** macOS 26+ changes these settings through `CBController.modifyDevice:settings:completion:` and `AADeviceManager.sendDeviceConfig:`. Calling either from a third-party app is refused with `Missing entitlement: com.apple.bluetooth.system` and `Missing entitlement 'com.apple.AudioAccessoryServices'`.

So SequoiaPods keeps handoff and system stability intact by routing mode switches through `CBClassicPeer`, while keeping the AACP protocol builders (`AACPPacketBuilder`, `RTBuddyHeartRateMachine`) in the source tree.

## Credits

The AACP opcodes and control-command IDs follow the protocol work done by the [LibrePods](https://github.com/librepods-org/librepods) project.
