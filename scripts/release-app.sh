#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ ! -f "$ROOT/app/Sources/LightpathAI/Orchestration/AISearchSession.swift" || ! -f "$ROOT/app/Sources/LightpathAI/Orchestration/OfficialPrompts.swift" ]]; then
    echo '官方发布需要私有搜索组件，请使用官方完整工作树。' >&2
    exit 1
fi
source "$ROOT/scripts/signing-identity.sh"
if [[ "$IDENTITY_NAME" != "Developer ID Application:"* ]]; then
    echo '请通过 SIGNING_IDENTITY 指定 Developer ID Application 证书名称。' >&2
    exit 1
fi
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
PROFILE="${NOTARY_PROFILE:-Lightpath-Notary}"
SPARKLE_BIN="$ROOT/app/.build/artifacts/sparkle/Sparkle/bin"
ACCOUNT=dev.zhaohua.lightpath
KEY_FILE="$ROOT/app/Resources/SparklePublicKey.txt"
[[ -s "$KEY_FILE" ]] || { echo "官方发布需要配置 Sparkle 公钥。请参阅发布手册。" >&2; exit 1; }
swift package --package-path "$ROOT/app" --force-resolved-versions resolve
PUBLIC_KEY="$("$SPARKLE_BIN/generate_keys" --account "$ACCOUNT" -p)"
[[ -n "$PUBLIC_KEY" && "$PUBLIC_KEY" == "$(cat "$KEY_FILE")" ]] || { echo "钥匙串中的 Sparkle 密钥与发布公钥不匹配。" >&2; exit 1; }
mkdir -p "$ROOT/build"
STAGING="$(mktemp -d "$ROOT/build/.release.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT
"$ROOT/scripts/build-app.sh" --build-only "$STAGING"
APP="$STAGING/LessFinder.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
OUTPUT="$ROOT/build/releases/$VERSION"
mkdir -p "$OUTPUT"

# Submit the app first so the final archive contains a stapled app ticket.
ditto -c -k --keepParent "$APP" "$OUTPUT/LessFinder-notarization.zip"
xcrun notarytool submit "$OUTPUT/LessFinder-notarization.zip" \
    --keychain-profile "$PROFILE" --wait --timeout 30m
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
spctl --assess --type execute --verbose=2 "$APP"
ditto -c -k --keepParent "$APP" "$OUTPUT/LessFinder-$VERSION-arm64.zip"

ln -s /Applications "$STAGING/Applications"
cp "$ROOT/LICENSE" "$STAGING/LICENSE.txt"
hdiutil create -volname "LessFinder $VERSION" -srcfolder "$STAGING" \
    -format UDZO -ov "$OUTPUT/LessFinder-$VERSION-arm64.dmg"
codesign --force --sign "$IDENTITY_HASH" --timestamp "$OUTPUT/LessFinder-$VERSION-arm64.dmg"
xcrun notarytool submit "$OUTPUT/LessFinder-$VERSION-arm64.dmg" \
    --keychain-profile "$PROFILE" --wait --timeout 30m
xcrun stapler staple "$OUTPUT/LessFinder-$VERSION-arm64.dmg"
xcrun stapler validate "$OUTPUT/LessFinder-$VERSION-arm64.dmg"
spctl --assess --type open --context context:primary-signature --verbose=2 "$OUTPUT/LessFinder-$VERSION-arm64.dmg"
(cd "$OUTPUT" && shasum -a 256 "LessFinder-$VERSION-arm64.zip" "LessFinder-$VERSION-arm64.dmg" > SHA256SUMS.txt)
# Feed generation scans the entire input folder. Isolate the final stapled disk
# image from both ZIPs, and never write a feed directly to the live channel.
mkdir "$STAGING/updates"
cp "$OUTPUT/LessFinder-$VERSION-arm64.dmg" "$STAGING/updates/"
for feed in appcast.xml appcast-zh.xml; do
    prefix="https://github.com/enhay/lightpath/releases/download/v$VERSION/"
    if [[ "$feed" == appcast-zh.xml ]]; then prefix="https://assets.yunyazu.com/public/lessfinder/v$VERSION/"; fi
    "$SPARKLE_BIN/generate_appcast" --account "$ACCOUNT" --maximum-deltas 0 \
        --download-url-prefix "$prefix" -o "$STAGING/$feed" "$STAGING/updates"
    "$SPARKLE_BIN/sign_update" --account "$ACCOUNT" --verify "$STAGING/$feed"
    [[ "$(xmllint --xpath 'string(//enclosure/@url)' "$STAGING/$feed")" == "${prefix}LessFinder-$VERSION-arm64.dmg" ]]
    signature="$(xmllint --xpath 'string(//enclosure/@*[local-name()="edSignature"])' "$STAGING/$feed")"
    "$SPARKLE_BIN/sign_update" --account "$ACCOUNT" --verify "$OUTPUT/LessFinder-$VERSION-arm64.dmg" "$signature"
done
mv "$STAGING/appcast.xml" "$STAGING/appcast-zh.xml" "$OUTPUT/"
echo "发布文件：$OUTPUT"
