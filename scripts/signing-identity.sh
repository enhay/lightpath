#!/bin/bash
# Shared by local builds and releases; callers enable errexit and pipefail.
SIGNING_IDENTITIES="$(security find-identity -v -p codesigning)"
IDENTITY_NAME="${SIGNING_IDENTITY:-}"
if [[ -z "$IDENTITY_NAME" ]]; then
    DEVELOPER_IDENTITIES="$(printf '%s\n' "$SIGNING_IDENTITIES" | awk -F '"' '$2 ~ /^Developer ID Application:/ { print $2 }')"
    DEVELOPER_COUNT="$(printf '%s\n' "$DEVELOPER_IDENTITIES" | awk 'NF { count++ } END { print count+0 }')"
    case "$DEVELOPER_COUNT" in
        0) IDENTITY_NAME="Lightpath Local Signing" ;;
        1) IDENTITY_NAME="$DEVELOPER_IDENTITIES" ;;
        *) echo '存在多张有效 Developer ID Application 证书，请通过 SIGNING_IDENTITY 指定完整证书名称。' >&2; exit 1 ;;
    esac
fi
IDENTITY_HASH="$(printf '%s\n' "$SIGNING_IDENTITIES" | awk -F '"' -v name="$IDENTITY_NAME" '$2 == name { print $1 }' | awk '{ print $2 }')"
IDENTITY_COUNT="$(printf '%s\n' "$IDENTITY_HASH" | awk 'NF { count++ } END { print count+0 }')"
if [[ "$IDENTITY_COUNT" != 1 ]]; then
    echo "需要唯一有效的 $IDENTITY_NAME 签名身份，当前数量：${IDENTITY_COUNT}。参见 docs/runbooks/local-signing.md。" >&2
    exit 1
fi
export SIGNING_IDENTITY="$IDENTITY_NAME"
echo "签名身份：$IDENTITY_NAME"
