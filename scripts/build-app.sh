#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL=true
case "${1:-}" in
    "") ;;
    --build-only) INSTALL=false ;;
    *) echo "用法：$0 [--build-only]" >&2; exit 1 ;;
esac
TARGET="aarch64-apple-darwin"
export MACOSX_DEPLOYMENT_TARGET=26.0
# Keep the minimum in Cargo's artifact fingerprint; the environment alone can reuse
# dependency objects previously compiled for a newer macOS release.
export RUSTFLAGS="${RUSTFLAGS:+$RUSTFLAGS }-C link-arg=-mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"
export PATH="$HOME/.cargo/bin:$PATH"

if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
    echo "仅支持 Apple 芯片的 macOS。" >&2
    exit 1
fi
if [[ "$(sw_vers -productVersion | cut -d . -f 1)" -lt 26 ]]; then
    echo "需要 macOS 26 或更高版本。" >&2
    exit 1
fi
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
command -v cargo >/dev/null || { echo "请先按 README.md 安装 Rust。" >&2; exit 1; }

source "$ROOT/scripts/signing-identity.sh"

mkdir -p "$ROOT/build/bindings" "$ROOT/app/Sources/LightpathCore" "$ROOT/app/Sources/LightpathCoreFFI"
cd "$ROOT/core"
cargo build --locked --release --target "$TARGET" --workspace
"$ROOT/core/target/$TARGET/release/uniffi-bindgen" generate \
    --library "$ROOT/core/target/$TARGET/release/liblightpath_core.a" \
    --language swift --config "$ROOT/core/lightpath-core/uniffi.toml" \
    --out-dir "$ROOT/build/bindings" --no-format
cp "$ROOT/build/bindings/LightpathCore.swift" "$ROOT/app/Sources/LightpathCore/LightpathCore.swift"
cp "$ROOT/build/bindings/LightpathCoreFFI.h" "$ROOT/app/Sources/LightpathCoreFFI/LightpathCoreFFI.h"

cd "$ROOT/app"
# swiftc links through clang with --sysroot, which records the deployment target as the SDK version.
# -isysroot records the real SDK, so newer macOS releases keep applying their current system behavior.
swift build -c release --arch arm64 \
    -Xswiftc -Xclang-linker -Xswiftc -isysroot -Xswiftc -Xclang-linker -Xswiftc "$(xcrun --show-sdk-path)"
BIN_DIR="$(swift build -c release --arch arm64 --show-bin-path)"
# Keep intermediate app bundles out of Spotlight.
APP="$ROOT/build/.staging.noindex/LessFinder.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
rm -rf "$APP/Contents/Resources/Lightpath_Lightpath.bundle" "$APP/Contents/Resources/Lightpath_LightpathAI.bundle"
cp "$BIN_DIR/LessFinder" "$APP/Contents/MacOS/LessFinder"
ditto "$BIN_DIR/Lightpath_LightpathKit.bundle" "$APP/Contents/Resources/Lightpath_LightpathKit.bundle"
if [[ -f "$ROOT/app/Sources/LightpathAI/Orchestration/AISearchSession.swift" ]]; then
    ditto "$BIN_DIR/Lightpath_LightpathAI.bundle" "$APP/Contents/Resources/Lightpath_LightpathAI.bundle"
fi
for LANGUAGE in en zh-Hans zh-Hant; do
    mkdir -p "$APP/Contents/Resources/$LANGUAGE.lproj"
    cp "$ROOT/app/Resources/$LANGUAGE.lproj/InfoPlist.strings" "$APP/Contents/Resources/$LANGUAGE.lproj/InfoPlist.strings"
done
cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE.txt"
cp "$ROOT/app/Resources/ThirdPartyNotices.txt" "$APP/Contents/Resources/ThirdPartyNotices.txt"
# Compiles the Icon Composer document into Assets.car (Liquid Glass) plus a fallback Lightpath.icns.
# actool exits 0 even when it produces nothing, so the output is checked explicitly.
rm -f "$APP/Contents/Resources/Assets.car" "$APP/Contents/Resources/Lightpath.icns"
xcrun actool "$ROOT/app/Resources/Lightpath.icon" --compile "$APP/Contents/Resources" \
    --platform macosx --minimum-deployment-target 26.0 --app-icon Lightpath \
    --output-partial-info-plist "$ROOT/build/icon-info.plist" >/dev/null
[[ -s "$APP/Contents/Resources/Assets.car" ]] || { echo "应用图标编译失败：未生成 Assets.car。" >&2; exit 1; }
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>dev.zhaohua.lightpath</string>
    <key>CFBundleName</key><string>LessFinder</string>
    <key>CFBundleDisplayName</key><string>LessFinder</string>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleExecutable</key><string>LessFinder</string>
    <key>CFBundleIconFile</key><string>Lightpath</string>
    <key>CFBundleIconName</key><string>Lightpath</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.7</string>
    <key>CFBundleVersion</key><string>8</string>
    <key>CFBundleLocalizations</key><array><string>en</string><string>zh-Hans</string><string>zh-Hant</string></array>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>LSArchitecturePriority</key><array><string>arm64</string></array>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSAppleEventsUsageDescription</key><string>LessFinder needs to read Finder folders and navigate to files. Shut down and restart commands need to control System Events.</string>
</dict></plist>
PLIST
plutil -lint "$APP/Contents/Info.plist"
if [[ "$IDENTITY_NAME" == "Developer ID Application:"* ]]; then
    codesign --force --sign "$IDENTITY_HASH" --options runtime --timestamp \
        --entitlements "$ROOT/app/Resources/Lightpath.entitlements" "$APP"
else
    codesign --force --sign "$IDENTITY_HASH" --timestamp=none "$APP"
fi
codesign --verify --strict --verbose=2 "$APP"

if [[ "$INSTALL" == false ]]; then
    echo "构建完成：$APP"
    exit 0
fi
if pgrep -x LessFinder >/dev/null || pgrep -x Lightpath >/dev/null; then
    echo "请先从菜单栏退出轻径（LessFinder 或旧版 Lightpath），再运行安装。构建结果：$APP" >&2
    exit 1
fi
INSTALL_DIR="$HOME/Applications"
if [[ -d /Applications/LessFinder.app ]]; then
    if [[ -d "$INSTALL_DIR/LessFinder.app" ]]; then
        echo "发现两份轻径，请先选定保留的版本：/Applications/LessFinder.app 和 $INSTALL_DIR/LessFinder.app" >&2
        exit 1
    fi
    INSTALL_DIR=/Applications
fi
INSTALL_PATH="$INSTALL_DIR/LessFinder.app"
mkdir -p "$INSTALL_DIR"
# Swap the whole bundle so a failed copy leaves the installed app intact and
# switching editions never mixes resources or notarization tickets.
STAGING="$(mktemp -d "$INSTALL_DIR/.LessFinder.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT
NEXT="$STAGING/LessFinder.app"
ditto "$APP" "$NEXT"
codesign --verify --strict --verbose=2 "$NEXT"
if [[ -e "$INSTALL_PATH" ]]; then
    if [[ "$(plutil -extract CFBundleIdentifier raw "$INSTALL_PATH/Contents/Info.plist")" != dev.zhaohua.lightpath ]]; then
        echo "安装位置已被其他应用占用：$INSTALL_PATH" >&2
        exit 1
    fi
    xcrun swift -e 'import Darwin
        if renamex_np(CommandLine.arguments[1], CommandLine.arguments[2], UInt32(RENAME_SWAP)) != 0 {
            perror("renamex_np")
            exit(1)
        }' "$NEXT" "$INSTALL_PATH"
else
    mv "$NEXT" "$INSTALL_PATH"
fi
# ditto keeps the bundle's old mtime, so LaunchServices would keep serving a cached (possibly blank) icon.
touch "$INSTALL_PATH"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$INSTALL_PATH"
echo "已安装：$INSTALL_PATH"
echo "启动：open \"$INSTALL_PATH\""
