#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/SequoiaPods.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
PLUGINS_DIR="$CONTENTS_DIR/PlugIns"
WIDGET_BUNDLE="$PLUGINS_DIR/AirPodsPro3WidgetExtension.appex"
WIDGET_MACOS_DIR="$WIDGET_BUNDLE/Contents/MacOS"
WIDGET_RESOURCES_DIR="$WIDGET_BUNDLE/Contents/Resources"

echo "==> Building SequoiaPods via Swift Package Manager..."
swift build -c release --package-path "$ROOT_DIR"

BIN_DIR="$(swift build -c release --package-path "$ROOT_DIR" --show-bin-path)"
SDK_PATH="$(xcrun --show-sdk-path)"

echo "==> Generating SequoiaPods AppIcon.icns..."
mkdir -p "$DIST_DIR"
xcrun swiftc \
  -sdk "$SDK_PATH" \
  -parse-as-library \
  "$ROOT_DIR/Sources/AirPodsPro3Core/UI/AirPodsPro3Symbols.swift" \
  "$ROOT_DIR/Scripts/generate_icon.swift" \
  -o "$DIST_DIR/generate_icon"
"$DIST_DIR/generate_icon" "$DIST_DIR/AppIcon.iconset"
iconutil -c icns "$DIST_DIR/AppIcon.iconset" -o "$DIST_DIR/AppIcon.icns"
rm -f "$DIST_DIR/generate_icon"

echo "==> Assembling macOS Application Bundle: $APP_BUNDLE"
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$PLUGINS_DIR" "$WIDGET_MACOS_DIR" "$WIDGET_RESOURCES_DIR"

cp "$BIN_DIR/AirPodsPro3Sequoia" "$MACOS_DIR/AirPodsPro3Sequoia"
cp "$ROOT_DIR/Sources/AirPodsPro3SequoiaApp/Info.plist" "$CONTENTS_DIR/Info.plist"
cp "$DIST_DIR/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"

echo "==> Compiling 1:1 macOS Sequoia WidgetKit Extension: AirPodsPro3WidgetExtension.appex..."
xcrun swiftc \
  -O \
  -sdk "$SDK_PATH" \
  -target arm64-apple-macosx15.0 \
  -parse-as-library \
  -framework WidgetKit \
  -framework SwiftUI \
  -framework AppKit \
  -framework IOKit \
  -Xlinker -e -Xlinker _NSExtensionMain \
  "$ROOT_DIR/Sources/AirPodsPro3Core/Models/AirPodsPro3Models.swift" \
  "$ROOT_DIR/Sources/AirPodsPro3Core/Storage/SharedBatteryStore.swift" \
  "$ROOT_DIR/Sources/AirPodsPro3Core/UI/AirPodsPro3Symbols.swift" \
  "$ROOT_DIR/Sources/AirPodsPro3Core/UI/SequoiaBatteryWidgetViews.swift" \
  "$ROOT_DIR/Sources/AirPodsPro3WidgetExtension/AirPodsPro3BatteriesWidget.swift" \
  -o "$WIDGET_MACOS_DIR/AirPodsPro3WidgetExtension"

cp "$ROOT_DIR/Sources/AirPodsPro3WidgetExtension/Info.plist" "$WIDGET_BUNDLE/Contents/Info.plist"
cp "$DIST_DIR/AppIcon.icns" "$WIDGET_RESOURCES_DIR/AppIcon.icns"

echo "==> Signing App Bundle and Embedded WidgetKit Extension..."
codesign --force --sign - \
  --entitlements "$ROOT_DIR/Sources/AirPodsPro3WidgetExtension/AirPodsPro3WidgetExtension.entitlements" \
  "$WIDGET_BUNDLE"

codesign --force --sign - "$APP_BUNDLE"

if [[ "${1:-}" == "--no-install" ]]; then
    echo "Built $APP_BUNDLE"
    exit 0
fi

echo "==> Installing to /Applications/SequoiaPods.app and registering WidgetKit extension..."
owner=$(defaults read com.saku.AirPodsPro3Sequoia SequoiaPods.AACPOwnerPID 2>/dev/null || true)
if [[ -n "$owner" ]] && pgrep -x AirPodsPro3Sequoia | grep -Fxq "$owner"; then
    echo "Built in dist. Installation deferred while SequoiaPods owns the AirPods control channel."
    exit 2
fi
pkill -TERM -x AirPodsPro3Sequoia || true
pkill -TERM -f "AirPodsPro3WidgetExtension" || true
sleep 0.5
if pgrep -x AirPodsPro3Sequoia >/dev/null; then
    echo "SequoiaPods is still running. Leaving the installed app intact."
    exit 2
fi
pkill -9 -f "AirPodsPro3WidgetExtension" || true
sleep 0.5
rm -rf "/Applications/SequoiaPods.app"
cp -R "$APP_BUNDLE" "/Applications/SequoiaPods.app"

/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
  -f "/Applications/SequoiaPods.app" || true

pluginkit -a "/Applications/SequoiaPods.app/Contents/PlugIns/AirPodsPro3WidgetExtension.appex" || true
pluginkit -e use -i com.saku.AirPodsPro3Sequoia.WidgetExtension || true

echo "==> Launching /Applications/SequoiaPods.app..."
open -n "/Applications/SequoiaPods.app"
