#!/usr/bin/env zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_NAME="MotionTrans"
APP_DIR="$DIST_DIR/$APP_NAME.app"
DMG_ROOT="$DIST_DIR/dmg-root"
DMG_PATH="$DIST_DIR/$APP_NAME.dmg"

cd "$ROOT_DIR"

swift build -c release

rm -rf "$APP_DIR" "$DMG_ROOT" "$DMG_PATH"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources" "$DMG_ROOT"

cp "$ROOT_DIR/.build/release/motiontrans" "$APP_DIR/Contents/Resources/motiontrans"
chmod +x "$APP_DIR/Contents/Resources/motiontrans"

swiftc \
  -O \
  -parse-as-library \
  -target arm64-apple-macos13.0 \
  -framework SwiftUI \
  -framework AppKit \
  -framework AVFoundation \
  -framework ImageIO \
  -framework Photos \
  -framework PhotosUI \
  "$ROOT_DIR/AppSources/MotionTransApp/main.swift" \
  -o "$APP_DIR/Contents/MacOS/MotionTrans"

cat > "$APP_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleDisplayName</key>
  <string>MotionTrans</string>
  <key>CFBundleExecutable</key>
  <string>MotionTrans</string>
  <key>CFBundleIdentifier</key>
  <string>local.motiontrans.app</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>MotionTrans</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSPhotoLibraryAddUsageDescription</key>
  <string>用于将转换后的 Live Photo 和静态照片导入“照片”图库。</string>
  <key>NSPhotoLibraryUsageDescription</key>
  <string>用于读取 iCloud 照片资源并导出为 OPPO / Android 动态照片，同时将导入结果加入 motiontrans 相簿。</string>
</dict>
</plist>
PLIST

cp "$ROOT_DIR/README.md" "$APP_DIR/Contents/Resources/README.md"

codesign --force --deep --sign - "$APP_DIR"

cp -R "$APP_DIR" "$DMG_ROOT/"
ln -s /Applications "$DMG_ROOT/Applications"

hdiutil create \
  -volname "$APP_NAME" \
  -srcfolder "$DMG_ROOT" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

echo "Built:"
echo "  $APP_DIR"
echo "  $DMG_PATH"
