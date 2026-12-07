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
# 窗口动画 shader（移植自 Exit, MIT）：标题栏三色按钮 Vacuum/Glint 特效。
mkdir -p "$RES/Effects"
cp "$ROOT/Resources/Effects/"*.metal "$RES/Effects/"
cp "$ROOT/Resources/Effects/LICENSE-Exit.txt" "$RES/Effects/"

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
    <string>1.1.2</string>
    <key>CFBundleVersion</key>
    <string>1.1.2</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

echo "[4/4] Signing (fixed identity) ..."
# 使用固定自签名证书，使 TCC（辅助功能等）授权的 code requirement 稳定：
# 代码变更后重新签名不会改变签名身份，授权长期有效，无需每次重勾。
# 证书由 tools/make-signing-cert.sh 生成并导入钥匙串、设为信任。
SIGN_ID="EdgeDock Signing"
if security find-identity -v -p codesigning 2>/dev/null | grep -q "\"$SIGN_ID\""; then
    codesign --force --deep --sign "$SIGN_ID" "$APP"
    echo "signed with: $SIGN_ID"
else
    echo "WARN: 未找到签名身份 '$SIGN_ID'，回退 ad-hoc（授权可能失效）" >&2
    codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true
fi

echo "OK -> $APP"
