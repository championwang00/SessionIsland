#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="/Users/chaopiwang/Desktop/session 管理"
APP_NAME="SessionIsland"
BUNDLE_ID="com.chaopiwang.SessionIsland"
INSTALL_APP="/Applications/$APP_NAME.app"
SIGN_IDENTITY="F32A6EC191270AA027AE69B62A231D14CBCFBB24"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

cd "$PROJECT_DIR"

echo "0. Running unit tests (CI gate)..."
swift test

echo "1. Compiling Release binary..."
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/$APP_NAME"
if [[ ! -f "$BIN_PATH" ]]; then
  echo "Error: compiled binary not found at $BIN_PATH" >&2
  exit 1
fi

echo "2. Generating AppIcon.icns..."
ICONSET_DIR="$PROJECT_DIR/.build/AppIcon.iconset"
ICNS_PATH="$PROJECT_DIR/.build/AppIcon.icns"
rm -rf "$ICONSET_DIR" "$ICNS_PATH"
swift "$PROJECT_DIR/scripts/generate_icon.swift" "$ICONSET_DIR"
iconutil -c icns "$ICONSET_DIR" -o "$ICNS_PATH"

echo "3. Removing duplicate workspace dist bundle if present..."
if [[ -d "$PROJECT_DIR/dist/$APP_NAME.app" ]]; then
  "$LSREGISTER" -u "$PROJECT_DIR/dist/$APP_NAME.app" >/dev/null 2>&1 || true
fi
rm -rf "$PROJECT_DIR/dist"

echo "4. Staging $APP_NAME.app in temporary directory..."
STAGE_ROOT="$(mktemp -d)"
STAGE_APP="$STAGE_ROOT/$APP_NAME.app"
mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Resources/zh_CN.lproj"

cp "$BIN_PATH" "$STAGE_APP/Contents/MacOS/$APP_NAME"
chmod +x "$STAGE_APP/Contents/MacOS/$APP_NAME"
cp "$ICNS_PATH" "$STAGE_APP/Contents/Resources/AppIcon.icns"

cat > "$STAGE_APP/Contents/Resources/zh_CN.lproj/InfoPlist.strings" <<'STRINGS'
"CFBundleDisplayName" = "Session 灵动岛";
"CFBundleName" = "Session 灵动岛";
STRINGS

cat > "$STAGE_APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>Session 灵动岛</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Session 灵动岛</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
PLIST

echo "5. Installing in-place to $INSTALL_APP and signing with Hardened Runtime..."
pkill -x "$APP_NAME" >/dev/null 2>&1 || true
sleep 0.3
mkdir -p "$INSTALL_APP/Contents/MacOS" "$INSTALL_APP/Contents/Resources/zh_CN.lproj"
cp -f "$STAGE_APP/Contents/MacOS/$APP_NAME" "$INSTALL_APP/Contents/MacOS/$APP_NAME"
chmod +x "$INSTALL_APP/Contents/MacOS/$APP_NAME"
cp -f "$STAGE_APP/Contents/Resources/AppIcon.icns" "$INSTALL_APP/Contents/Resources/AppIcon.icns"
cp -f "$STAGE_APP/Contents/Resources/zh_CN.lproj/InfoPlist.strings" "$INSTALL_APP/Contents/Resources/zh_CN.lproj/InfoPlist.strings"
cp -f "$STAGE_APP/Contents/Info.plist" "$INSTALL_APP/Contents/Info.plist"
rm -rf "$STAGE_ROOT"

codesign --force --options runtime --sign "$SIGN_IDENTITY" "$INSTALL_APP"
codesign --verify --strict --verbose=2 "$INSTALL_APP"

echo "5.5. Running five-provider --selftest gate..."
"$INSTALL_APP/Contents/MacOS/$APP_NAME" --selftest

echo "6. Refreshing unique LaunchServices registration..."
"$LSREGISTER" -f "$INSTALL_APP" >/dev/null 2>&1 || true

echo "7. Launching $INSTALL_APP..."
open "$INSTALL_APP"
echo "Done! Installed exclusively at $INSTALL_APP"
