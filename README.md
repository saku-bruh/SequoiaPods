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
- Bluetooth permission. On first launch, SequoiaPods waits for the Bluetooth decision before requesting optional microphone access for Instant AirPods Mic. Granting access leaves your Instant Mic setting unchanged.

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

## Reconnecting after another device

With **Connect to This Mac Automatically** enabled, sustained playback on the built-in speakers triggers a connection attempt to the paired AirPods Pro 3. SequoiaPods retries once if the other device is slow to release them. It leaves external outputs alone and waits during microphone activity. **Connect AirPods** in the menu starts a manual attempt.

## Notes on AACP

macOS normally manages the AirPods control channel. **Hearing Protection** and **Adaptive Volume** can be changed directly. SequoiaPods opens a temporary AACP session if necessary, waits for a matching device report, then closes the channel without cycling Bluetooth. An existing session stays open. If the AirPods do not echo a write, SequoiaPods requests one fresh settings snapshot. The menu distinguishes an unchanged value from a missing response.

Features that consume live events, including heart rate and sleep detection, still use the persistent session. While SequoiaPods owns the channel, native Handoff and Control Center controls can be unavailable. Turning off a persistent session resets the Bluetooth link to restore native control.

## Verification

Run `swift test` for the hardware scheduling and call tests and `swift run AirPodsPro3Tests` for the protocol and playback checks.

## Credits

AACP opcodes and control-command IDs follow the protocol work by [LibrePods](https://github.com/librepods-org/librepods).
