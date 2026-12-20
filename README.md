<p align="center">
  <img src="Assets/AppIcon.png" width="176" height="176" alt="SequoiaPods Icon">
</p>

<h1 align="center">SequoiaPods</h1>

<p align="center">
  Native AirPods Pro 3 menu bar controls &amp; 1:1 Desktop / Notification Center Battery Widgets for <strong>macOS Sequoia (15.x)</strong>.
</p>

<p align="center">
  <img src="Assets/screenshot-widgets.png" alt="SequoiaPods Desktop and Notification Center Battery Widgets (Default Gray & AMOLED Black)" width="820">
</p>

<p align="center">
  <img src="Assets/screenshot-popover.png" alt="SequoiaPods Menu Bar Popover (Active Noise Control & In-Case Optimized Charging)" width="760">
</p>

---

A menu bar app and WidgetKit extension that brings **AirPods Pro 3** support to **macOS Sequoia (15.x)**, which shipped before the Pro 3 existed. Sequoia pairs with them and plays audio, but it has no Pro 3 glyphs (`airpods.pro.gen3` / `airpods.pro.gen3.chargingcase.wireless.fill`) and falls back to generic over-ear headphone icons in widgets. SequoiaPods adds the SF Symbols 7 AirPods Pro 3 glyphs, 1:1 Desktop & Notification Center battery widgets, and native noise-control UI.

## What it does

- **1:1 macOS Sequoia Battery Widgets (`Small`, `Medium`, `Large`):** Desktop and Notification Center widgets built with WidgetKit featuring SF Symbols 7 AirPods Pro 3 headphone (`airpods.pro.gen3`, `.left`, `.right`) and buttonless U2 MagSafe Case (`airpods.pro.gen3.chargingcase.wireless.fill`) icons, smooth charging bolt & Optimized Charging plug cutouts, and persistent last-known Case battery tracking.
- **Default Gray & AMOLED Black Widget Backgrounds:** Toggle between native macOS Sequoia gray and pure `#000000` AMOLED Black right from **Settings → Batteries Widget**.
- **macOS Accent Color Aware:** Follows System Settings → Appearance → Accent color automatically — stays native green/red in **Multicolor**, matches **Blue, Purple, Pink, Red, Orange, Yellow, Green, or Graphite** when selected, and preserves the low-battery warning color switch (red across non-red schemes, high-contrast Low Power amber-yellow for the Red accent scheme).
- **Strict AirPods Pro 3 Filtering & 1% Telemetry:** Matches only genuine AirPods Pro 3 (`0x2027` / `0x2028`) and the A3122 U2 MagSafe Case (`0x2029`), ignoring other AirPods models and rejecting encrypted over-the-air BLE ciphertext so battery levels stay accurate when the case is closed.
- **Optimized Battery Charging (80% Limit):** Displays a dedicated plug indicator and `"80% Limit"` / `"Optimized"` status when macOS or AirPods pause charging at 80%.
- **Smart Noise Control & In-Case Detection:** Off, Transparency, Adaptive, and Noise Cancellation buttons route through `CBClassicPeer` (staying in sync with Control Center and preserving Apple handoff), automatically lock when both buds are in the case, and unlock as soon as at least one AirPod is in your ear.
- **Volume & Settings:** A Sequoia-style sound slider that tracks keyboard/Control Center volume changes, Noise Cancellation with One AirPod, Off listening mode, ear detection, automatic connection, microphone side, Open at Login, and widget earbud ring grouping (`Automatic`, `Combined`, `Split L / R`).
- **Minimal Permissions:** Requests only Bluetooth (no Full Disk Access or Motion permissions).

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
