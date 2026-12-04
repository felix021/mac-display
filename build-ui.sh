#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$ROOT_DIR/build"
APP_NAME="MacControl"
APP_VERSION="1.2.0"
APP_BUILD_VERSION="4"
COMMIT="unknown"
if [ "$(git -C "$ROOT_DIR" rev-parse --show-toplevel 2>/dev/null || true)" = "$ROOT_DIR" ]; then
  COMMIT="$(git -C "$ROOT_DIR" rev-parse --short HEAD)"
  if [ -n "$(git -C "$ROOT_DIR" status --porcelain)" ]; then
    COMMIT="$COMMIT (working tree)"
  fi
fi
APP_DIR="$BUILD_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
EXECUTABLE="$MACOS_DIR/$APP_NAME"
ICONSET_DIR="$BUILD_DIR/MacControl.iconset"
ICON_FILE="$RESOURCES_DIR/MacControl.icns"
SOURCE_APP_ICON="$ROOT_DIR/assets/MacControlIcon.png"
TRAY_IMAGE="$RESOURCES_DIR/MacControlTray.png"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

if [ ! -f "$SOURCE_APP_ICON" ]; then
  echo "Missing icon source: $SOURCE_APP_ICON" >&2
  exit 1
fi

clang \
  -fobjc-arc \
  -fblocks \
  -framework Foundation \
  -framework AppKit \
  -framework ApplicationServices \
  -framework AudioToolbox \
  -framework Carbon \
  -framework CoreAudio \
  -framework CoreGraphics \
  -framework CoreLocation \
  -framework CoreWLAN \
  -framework IOKit \
  -framework ServiceManagement \
  -framework WebKit \
  "$ROOT_DIR/ui/main.m" \
  "$ROOT_DIR/ui/Localization.m" \
  "$ROOT_DIR/ui/MouseScroll.m" \
  "$ROOT_DIR/ui/WiFiTrigger.m" \
  "$ROOT_DIR/ui/WindowMover.m" \
  -o "$EXECUTABLE"

sips -z 44 44 "$SOURCE_APP_ICON" --out "$TRAY_IMAGE" >/dev/null
cp -R "$ROOT_DIR/ui/settings" "$RESOURCES_DIR/settings"
cp "$SOURCE_APP_ICON" "$RESOURCES_DIR/settings/app-icon.png"
cp -R "$ROOT_DIR/ui/localization" "$RESOURCES_DIR/localization"
for catalog in "$RESOURCES_DIR/localization/"*.json; do
  locale="$(basename "$catalog" .json)"
  plist_dir="$RESOURCES_DIR/$locale.lproj"
  mkdir -p "$plist_dir"
  location_reason="$(/usr/bin/plutil -extract locationUsage raw -o - "$catalog")"
  /usr/bin/plutil -create xml1 "$plist_dir/InfoPlist.strings"
  /usr/bin/plutil -insert NSLocationUsageDescription -string "$location_reason" "$plist_dir/InfoPlist.strings"
  /usr/bin/plutil -insert NSLocationWhenInUseUsageDescription -string "$location_reason" "$plist_dir/InfoPlist.strings"
  if finder_reason="$(/usr/bin/plutil -extract finderAutomationUsage raw -o - "$catalog" 2>/dev/null)"; then
    /usr/bin/plutil -insert NSAppleEventsUsageDescription -string "$finder_reason" "$plist_dir/InfoPlist.strings"
  fi
done

rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"
sips -z 16 16 "$SOURCE_APP_ICON" --out "$ICONSET_DIR/icon_16x16.png" >/dev/null
sips -z 32 32 "$SOURCE_APP_ICON" --out "$ICONSET_DIR/icon_16x16@2x.png" >/dev/null
sips -z 32 32 "$SOURCE_APP_ICON" --out "$ICONSET_DIR/icon_32x32.png" >/dev/null
sips -z 64 64 "$SOURCE_APP_ICON" --out "$ICONSET_DIR/icon_32x32@2x.png" >/dev/null
sips -z 128 128 "$SOURCE_APP_ICON" --out "$ICONSET_DIR/icon_128x128.png" >/dev/null
sips -z 256 256 "$SOURCE_APP_ICON" --out "$ICONSET_DIR/icon_128x128@2x.png" >/dev/null
sips -z 256 256 "$SOURCE_APP_ICON" --out "$ICONSET_DIR/icon_256x256.png" >/dev/null
sips -z 512 512 "$SOURCE_APP_ICON" --out "$ICONSET_DIR/icon_256x256@2x.png" >/dev/null
sips -z 512 512 "$SOURCE_APP_ICON" --out "$ICONSET_DIR/icon_512x512.png" >/dev/null
sips -z 1024 1024 "$SOURCE_APP_ICON" --out "$ICONSET_DIR/icon_512x512@2x.png" >/dev/null
iconutil -c icns "$ICONSET_DIR" -o "$ICON_FILE"

cat >"$CONTENTS_DIR/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>$APP_NAME</string>
  <key>CFBundleIdentifier</key>
  <string>com.felix021.macdisplay.control</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>$APP_NAME</string>
  <key>CFBundleDisplayName</key>
  <string>MacControl</string>
  <key>MacDisplayCommit</key>
  <string>$COMMIT</string>
  <key>CFBundleIconFile</key>
  <string>MacControl</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>$APP_VERSION</string>
  <key>CFBundleVersion</key>
  <string>$APP_BUILD_VERSION</string>
  <key>LSMinimumSystemVersion</key>
  <string>11.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSLocationWhenInUseUsageDescription</key>
  <string>MacControl uses Location Services to read the connected Wi-Fi name.</string>
  <key>NSLocationUsageDescription</key>
  <string>MacControl uses Location Services to read the connected Wi-Fi name.</string>
  <key>NSAppleEventsUsageDescription</key>
  <string>MacControl asks Finder for the current folder when you use the New File shortcut.</string>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
PLIST

if [ -n "${MAC_DISPLAY_SIGN_PEM:-}" ]; then
  "${MAC_DISPLAY_RCODESIGN:-rcodesign}" sign --pem-file "$MAC_DISPLAY_SIGN_PEM" --timestamp-url none "$APP_DIR"
else
  /usr/bin/codesign --force --sign "${MAC_DISPLAY_SIGN_IDENTITY:--}" "$APP_DIR"
fi
/usr/bin/codesign --verify --strict "$APP_DIR"

echo "$APP_DIR"
