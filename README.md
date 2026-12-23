<p align="center">
  <img src="Assets/AppIcon.png" width="176" height="176" alt="SequoiaPods Icon">
</p>

<h1 align="center">SequoiaPods</h1>

<p align="center">
  Native AirPods Pro 3 menu bar controls &amp; 1:1 Desktop / Notification Center Battery Widgets for <strong>macOS Sequoia (15.x)</strong>.
</p>

<p align="center">
  <img src="Assets/screenshot-widgets.png" alt="SequoiaPods Desktop and Notification Center Battery Widgets" width="820">
</p>

<p align="center">
  <img src="Assets/screenshot-popover.png" alt="SequoiaPods Menu Bar Popover" width="760">
</p>

---

macOS Sequoia shipped before AirPods Pro 3 existed, so it lacks Pro 3 glyphs (`airpods.pro.gen3` / `airpods.pro.gen3.chargingcase.wireless.fill`), Desktop battery widgets, and newer AirPods Pro 3 controls. SequoiaPods fills that gap with a lightweight menu bar app and WidgetKit extension.

## Features

- **1:1 Battery Widgets (`Small`, `Medium`, `Large`):** Desktop & Notification Center widgets with SF Symbols 7 AirPods Pro 3 & U2 MagSafe Case icons, Default Gray and pure `#000000` AMOLED Black backgrounds, and automatic macOS Accent Color matching.
- **Accurate AirPods Pro 3 Telemetry:** Filters strictly to AirPods Pro 3 (`0x2027` / `0x2028`) and the A3122 case (`0x2029`). Reads live per-bud battery levels from `audioaccessoryd` BLE broadcasts so stale `CBClassicPeer` caches don't get stuck.
- **Spatial Audio & Dolby Atmos:** Native CoreAudio control for **Off / Fixed / Head Tracked** across Dolby Atmos, Dolby Audio, Multichannel, and Stereo — zero AACP takeover during normal playback.
- **Noise Control & Adaptive Audio Slider:** Off, Transparency, Adaptive, and ANC over `CBClassicPeer` (preserving Apple handoff and Control Center sync). When Adaptive Audio (AACP) is active, the bar expands into a continuous **Adaptive strength slider**.
- **Adaptive Audio (AACP) Features:** Toggle on-demand for **Conversational Awareness**, **Adaptive Volume**, **Hearing Protection** (shows the device-reported EN 352 limit, e.g. `82 dBA`), **Heart Rate Monitor** (live BPM via RTBuddy), and **Optimized Charge Limit (80%)** with *Charge to Full Until Tomorrow*.
- **Audio Transport & Latency:** **Use MacBook Mic** (saved across restarts; pauses Stereo Call Audio and restores it when the lid closes), **Instant AirPods Mic**, **Stereo Call Audio** (48 kHz HFP), and **Low Latency** (`60 ms`).

## Requirements

- macOS 15.0 (Sequoia) or later, Apple silicon
- AirPods Pro 3 (`A3063` / `A3064`, case `A3122`) paired with the Mac
- Bluetooth permission (microphone permission is optional, only for Instant AirPods Mic)

## Build & Install

```bash
swift build -c release
bash Scripts/build_app_bundle.sh
```

The script builds the app and embedded WidgetKit extension, generates `AppIcon.icns`, ad-hoc signs both, installs to `/Applications/SequoiaPods.app`, and registers the widget.

If macOS blocks the ad-hoc signed build on first launch:

```bash
xattr -cr /Applications/SequoiaPods.app
```

## Notes on AACP

In default mode, `bluetoothd` owns the AirPods' AACP channel (L2CAP PSM `0x1001`), keeping handoff, Head Tracking, and Control Center working. When you toggle an AACP-only feature on, SequoiaPods briefly takes over that channel; toggling **Adaptive Audio (AACP)** off hands control back to macOS.

## Credits

AACP opcodes and control-command IDs follow the protocol work by [LibrePods](https://github.com/librepods-org/librepods).
