#!/bin/zsh
set -euo pipefail

# 生成并导入 EdgeDock 固定代码签名证书。
# 作用：让 TCC（辅助功能）授权绑定稳定的签名身份，代码更新后无需重新授权。
# 只需在新机器上执行一次。

SIGNDIR="$HOME/Library/Application Support/EdgeDock/signing"
KC="$HOME/Library/Keychains/login.keychain-db"
CERT_NAME="EdgeDock Signing"
P12_PASS="edgedock"

if security find-identity -v -p codesigning 2>/dev/null | grep -q "\"$CERT_NAME\""; then
    echo "已存在有效签名身份 '$CERT_NAME'，无需重复生成。"
    security find-identity -v -p codesigning | grep "$CERT_NAME"
    exit 0
fi

mkdir -p "$SIGNDIR"
cd "$SIGNDIR"

echo "[1/3] 生成自签名代码签名证书（有效期 30 年）..."
openssl req -x509 -newkey rsa:2048 -keyout key.pem -out cert.pem -days 10950 -nodes \
  -subj "/CN=EdgeDock Signing/OU=EdgeDock/O=DaMai/L=Shanghai/C=CN" \
  -addext "basicConstraints=critical,CA:FALSE" \
  -addext "keyUsage=critical,digitalSignature" \
  -addext "extendedKeyUsage=codeSigning" 2>/dev/null

openssl pkcs12 -export -out edgedock-signing.p12 -inkey key.pem -in cert.pem \
  -passout pass:"$P12_PASS" 2>/dev/null
chmod 600 key.pem edgedock-signing.p12

echo "[2/3] 导入钥匙串..."
security import "$SIGNDIR/edgedock-signing.p12" -k "$KC" -P "$P12_PASS" -A -T /usr/bin/codesign

echo "[3/3] 设为受信任的根证书..."
security add-trusted-cert -d -r trustRoot -k "$KC" "$SIGNDIR/cert.pem"

echo "完成。当前有效签名身份："
security find-identity -v -p codesigning | grep "$CERT_NAME"
echo
echo "提示：证书私钥保存在 $SIGNDIR/key.pem，请妥善保管；丢失后需重新授权。"
