#!/bin/bash
set -euo pipefail

IDENTITY_NAME="Lightpath Local Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
if security find-certificate -c "$IDENTITY_NAME" >/dev/null 2>&1; then
    echo "已存在 $IDENTITY_NAME 证书；保留原证书。请按手册检查私钥和信任设置。" >&2
    exit 1
fi

umask 077
CERT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/lightpath-signing.XXXXXX")"
cleanup() {
    local temporary_file
    for temporary_file in openssl.cnf key.pem certificate.pem identity.p12 import-password; do
        if [[ -f "$CERT_DIR/$temporary_file" ]]; then
            unlink "$CERT_DIR/$temporary_file"
        fi
    done
    rmdir "$CERT_DIR"
}
trap cleanup EXIT
cat > "$CERT_DIR/openssl.cnf" <<'CONFIG'
[req]
distinguished_name = name
x509_extensions = extensions
prompt = no
[name]
CN = Lightpath Local Signing
[extensions]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CONFIG

/usr/bin/openssl req -new -newkey rsa:2048 -nodes -x509 -sha256 -days 3650 \
    -config "$CERT_DIR/openssl.cnf" -keyout "$CERT_DIR/key.pem" \
    -out "$CERT_DIR/certificate.pem"
# macOS 27 的 security import 无法验证 LibreSSL 生成的空密码 PKCS12。
/usr/bin/openssl rand -hex 24 > "$CERT_DIR/import-password"
/usr/bin/openssl pkcs12 -export -name "$IDENTITY_NAME" \
    -inkey "$CERT_DIR/key.pem" -in "$CERT_DIR/certificate.pem" \
    -out "$CERT_DIR/identity.p12" -passout "file:$CERT_DIR/import-password"

echo '现在导入登录钥匙串并设置用户级代码签名信任。系统可能要求解锁钥匙串或确认信任。'
IMPORT_PASSWORD="$(cat "$CERT_DIR/import-password")"
security import "$CERT_DIR/identity.p12" -k "$KEYCHAIN" -P "$IMPORT_PASSWORD" -T /usr/bin/codesign
unset IMPORT_PASSWORD
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$CERT_DIR/certificate.pem"
security find-identity -v -p codesigning
echo '证书已保存在登录钥匙串。请按手册确认唯一有效身份，并备份证书及私钥。'
