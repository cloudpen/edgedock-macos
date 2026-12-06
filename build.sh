#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

echo "[1/4] Compiling EdgeDock (release) ..."
swift build -c release --disable-sandbox

echo "[2/4] Compiling MediaRemote adapter dylib ..."
swiftc -emit-library -o "$ROOT/Adapter/libnowplaying.dylib" "$ROOT/Adapter/nowplaying.swift"

APP="$ROOT/EdgeDock.app"
BIN="$APP/Contents/MacOS"
RES="$APP/Contents/Resources"
mkdir -p "$BIN" "$RES"
cp "$ROOT/.build/release/EdgeDock" "$BIN/EdgeDock"
cp "$ROOT/AppIcon.icns" "$RES/AppIcon.icns"
# MediaRemote 适配器：perl 脚本 + dylib，供实时读取系统「正在播放」。
cp "$ROOT/Adapter/now-playing.pl" "$RES/now-playing.pl"
cp "$ROOT/Adapter/libnowplaying.dylib" "$RES/libnowplaying.dylib"
chmod +x "$RES/now-playing.pl"

echo "[3/4] Writing bundle metadata ..."
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>EdgeDock</string>
    <key>CFBundleIdentifier</key>
    <string>edu.ntvu.edgedock</string>
    <key>CFBundleName</key>
    <string>EdgeDock</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleDisplayName</key>
    <string>边缘 Dock</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>12.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

echo "[4/4] Signing (ad-hoc) ..."
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true

echo "OK -> $APP"
