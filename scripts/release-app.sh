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
"$ROOT/scripts/build-app.sh" --build-only
APP="$ROOT/build/.staging.noindex/LessFinder.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
OUTPUT="$ROOT/build/releases/$VERSION"
mkdir -p "$OUTPUT"

# Submit the app first so the final archive contains a stapled app ticket.
ditto -c -k --keepParent "$APP" "$OUTPUT/LessFinder-notarization.zip"
xcrun notarytool submit "$OUTPUT/LessFinder-notarization.zip" \
    --keychain-profile "$PROFILE" --wait --timeout 30m
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
codesign --verify --strict --verbose=2 "$APP"
spctl --assess --type execute --verbose=2 "$APP"
ditto -c -k --keepParent "$APP" "$OUTPUT/LessFinder-$VERSION-arm64.zip"

STAGING="$(mktemp -d "${APP%/*}/lightpath-dmg.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT
ditto "$APP" "$STAGING/LessFinder.app"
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
echo "发布文件：$OUTPUT"
