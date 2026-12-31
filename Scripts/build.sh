#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:?请提供一个不存在的 app 输出路径}"
VENDOR="$ROOT/Vendor/MediaRemoteAdapter"
FRAMEWORK="$APP/Contents/Frameworks/MediaRemoteAdapter.framework"
SIGN_IDENTITY="${MUSICISLAND_SIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" && -f "$ROOT/.signing-identity" ]]; then
  SIGN_IDENTITY="$(cat "$ROOT/.signing-identity")"
  if [[ -z "$SIGN_IDENTITY" ]]; then
    printf '%s\n' '请在 .signing-identity 中填写代码签名身份。' >&2
    exit 1
  fi
fi
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
if [[ "$SIGN_IDENTITY" == - ]]; then
  printf '%s\n' '当前使用临时签名，重新安装后可能需要再次授予辅助功能权限。要保留授权，请配置固定签名身份。' >&2
fi
if [ -e "$APP" ]; then
  printf "输出路径已存在：%s\n" "$APP" >&2
  exit 1
fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$FRAMEWORK/Versions/A/Resources"
xcrun clang -dynamiclib -arch arm64 -fobjc-arc -fvisibility=default -mmacosx-version-min=14.0 \
  -I "$VENDOR/include" -I "$VENDOR/src" \
  "$VENDOR"/src/adapter/*.m "$VENDOR"/src/private/*.m "$VENDOR"/src/utility/*.m \
  -framework Foundation -framework AppKit -framework UniformTypeIdentifiers \
  -install_name @rpath/MediaRemoteAdapter.framework/Versions/A/MediaRemoteAdapter \
  -o "$FRAMEWORK/Versions/A/MediaRemoteAdapter"
cat > "$FRAMEWORK/Versions/A/Resources/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>org.musicisland.MediaRemoteAdapter</string><key>CFBundleExecutable</key><string>MediaRemoteAdapter</string><key>CFBundlePackageType</key><string>FMWK</string><key>CFBundleVersion</key><string>1</string></dict></plist>
PLIST
ln -s A "$FRAMEWORK/Versions/Current"
ln -s Versions/Current/MediaRemoteAdapter "$FRAMEWORK/MediaRemoteAdapter"
ln -s Versions/Current/Resources "$FRAMEWORK/Resources"
cp "$VENDOR/bin/mediaremote-adapter.pl" "$APP/Contents/Resources/"
cp "$VENDOR/LICENSE" "$APP/Contents/Resources/MediaRemoteAdapter-LICENSE.txt"
cp "$ROOT/ThirdParty/BrightKeys/LICENSE" "$APP/Contents/Resources/BrightKeys-LICENSE.txt"
cp "$ROOT/ThirdParty/QLaunch/LICENSE" "$APP/Contents/Resources/QLaunch-LICENSE.txt"
cp "$ROOT/ThirdParty/QLaunch/NOTICE" "$APP/Contents/Resources/QLaunch-NOTICE.txt"
cp -R "$ROOT/Resources/Launchpad" "$APP/Contents/Resources/Launchpad"
ICONSET="$APP/Contents/Resources/AppIcon.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
xcrun swift "$ROOT/Scripts/icon.swift" "$ICONSET/icon_512x512@2x.png"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$ICONSET/icon_512x512@2x.png" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  if [ "$size" != 512 ]; then
    double=$((size * 2))
    sips -z "$double" "$double" "$ICONSET/icon_512x512@2x.png" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
  fi
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"
xcrun swiftc -O -target arm64-apple-macosx14.0 \
  "$ROOT"/Sources/*.swift "$ROOT"/Sources/Launchpad/*.swift "$ROOT"/Sources/Launchpad/Core/*.swift \
  -o "$APP/Contents/MacOS/MusicIsland" \
  -framework AppKit -framework SwiftUI -framework Combine -framework AudioToolbox -framework CoreAudio -framework ApplicationServices \
  -framework Carbon -framework Metal -framework MetalKit -framework MetalPerformanceShaders
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict>
<key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
<key>CFBundleDisplayName</key><string>LightIsland</string><key>CFBundleName</key><string>LightIsland</string>
<key>CFBundleExecutable</key><string>MusicIsland</string><key>CFBundleIdentifier</key><string>org.musicisland.app</string>
<key>CFBundleIconFile</key><string>AppIcon</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleShortVersionString</key><string>0.1.0</string><key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string><key>LSUIElement</key><true/>
<key>NSLocationUsageDescription</key><string>LightIsland 使用此权限在菜单栏面板显示当前和附近的 Wi-Fi 网络名称。</string>
<key>NSLocationWhenInUseUsageDescription</key><string>LightIsland 使用此权限在菜单栏面板显示当前和附近的 Wi-Fi 网络名称。</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign "$SIGN_IDENTITY" "$FRAMEWORK"
codesign --force --sign "$SIGN_IDENTITY" "$APP"
codesign --verify --deep --strict "$APP"
printf 'Built: %s\n' "$APP"
