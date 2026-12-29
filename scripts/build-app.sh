#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL=true
case "${1:-}" in
    "")
        DESTINATION="$HOME/Applications"
        if [[ -d /Applications/LessFinder.app ]]; then
            if [[ -d "$DESTINATION/LessFinder.app" ]]; then
                echo "发现两份轻径，请先选定保留的版本：/Applications/LessFinder.app 和 $DESTINATION/LessFinder.app" >&2
                exit 1
            fi
            DESTINATION=/Applications
        fi
        ;;
    --build-only)
        INSTALL=false
        DESTINATION="${2:-$ROOT/build/.staging.noindex}"
        [[ "$DESTINATION" == /* ]] || DESTINATION="$PWD/$DESTINATION"
        if [[ -n "${2:-}" && -e "$DESTINATION/LessFinder.app" ]]; then
            echo "指定输出目录已包含 LessFinder.app：$DESTINATION" >&2
            exit 1
        fi
        ;;
    *) echo "用法：$0 [--build-only [输出目录]]" >&2; exit 1 ;;
esac
TARGET="aarch64-apple-darwin"
export PATH="$HOME/.cargo/bin:$PATH"

if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
    echo "仅支持 Apple 芯片的 macOS。" >&2
    exit 1
fi
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
command -v cargo >/dev/null || { echo "请先按 README.md 安装 Rust。" >&2; exit 1; }
SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export SDKROOT
# The macOS-only package owns the minimum for Swift, Rust, the icon and Launch Services.
MACOSX_DEPLOYMENT_TARGET="$(swift package --package-path "$ROOT/app" dump-package | plutil -extract platforms.0.version raw -)"
export MACOSX_DEPLOYMENT_TARGET
if [[ "$(sw_vers -productVersion | cut -d . -f 1)" -lt "${MACOSX_DEPLOYMENT_TARGET%%.*}" ]]; then
    echo "需要 macOS $MACOSX_DEPLOYMENT_TARGET 或更高版本。" >&2
    exit 1
fi
# Keep the minimum in Cargo's artifact fingerprint; the environment alone can reuse
# dependency objects previously compiled for a newer macOS release.
export RUSTFLAGS="${RUSTFLAGS:+$RUSTFLAGS }-C link-arg=-mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"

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
    -Xswiftc -Xclang-linker -Xswiftc -isysroot -Xswiftc -Xclang-linker -Xswiftc "$SDKROOT"
BIN_DIR="$(swift build -c release --arch arm64 --show-bin-path)"
mkdir -p "$DESTINATION"
TARGET_APP="$DESTINATION/LessFinder.app"
# Assemble on the destination volume so the signed bundle can replace the old one atomically.
STAGING="$(mktemp -d "$DESTINATION/.LessFinder.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT
APP="$STAGING/LessFinder.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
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
xcrun actool "$ROOT/app/Resources/Lightpath.icon" --compile "$APP/Contents/Resources" \
    --platform macosx --minimum-deployment-target "$MACOSX_DEPLOYMENT_TARGET" --app-icon Lightpath \
    --output-partial-info-plist "$ROOT/build/icon-info.plist" >/dev/null
[[ -s "$APP/Contents/Resources/Assets.car" && -s "$APP/Contents/Resources/Lightpath.icns" ]] || { echo "应用图标编译失败：需要 Assets.car 和 Lightpath.icns。" >&2; exit 1; }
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
    <key>CFBundleShortVersionString</key><string>0.1.10</string>
    <key>CFBundleVersion</key><string>11</string>
    <key>CFBundleLocalizations</key><array><string>en</string><string>zh-Hans</string><string>zh-Hant</string></array>
    <key>LSArchitecturePriority</key><array><string>arm64</string></array>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSAppleEventsUsageDescription</key><string>LessFinder needs to read Finder folders and navigate to files. Shut down and restart commands need to control System Events.</string>
</dict></plist>
PLIST
plutil -insert LSMinimumSystemVersion -string "$MACOSX_DEPLOYMENT_TARGET" "$APP/Contents/Info.plist"
SIGN_ARGS=(--force --sign "$IDENTITY_HASH")
if [[ "$IDENTITY_NAME" == "Developer ID Application:"* ]]; then
    SIGN_ARGS+=(--options runtime --timestamp)
else
    SIGN_ARGS+=(--timestamp=none)
fi
# Sparkle's XPC services are only needed for sandboxed apps. Sign the nested
# installer and UI before the framework, then sign the host last.
if [[ -f "$ROOT/app/Sources/LightpathAI/Orchestration/AISearchSession.swift" && -f "$ROOT/app/Sources/LightpathAI/Orchestration/OfficialPrompts.swift" ]]; then
    FRAMEWORK="$APP/Contents/Frameworks/Sparkle.framework"
    mkdir -p "$APP/Contents/Frameworks"
    ditto "$BIN_DIR/Sparkle.framework" "$FRAMEWORK"
    rm -rf "$FRAMEWORK/Versions/B/XPCServices" "$FRAMEWORK/XPCServices"
    for component in "$FRAMEWORK/Versions/B/Autoupdate" "$FRAMEWORK/Versions/B/Updater.app" "$FRAMEWORK"; do
        codesign "${SIGN_ARGS[@]}" "$component"
    done
fi
if [[ -d "$APP/Contents/Frameworks/Sparkle.framework" && -f "$ROOT/app/Resources/SparklePublicKey.txt" ]]; then
    PUBLIC_KEY="$(cat "$ROOT/app/Resources/SparklePublicKey.txt")"
    [[ "$PUBLIC_KEY" =~ ^[A-Za-z0-9+/]{43}=$ ]] || { echo "无效的 Sparkle 公钥。" >&2; exit 1; }
    PLIST="$APP/Contents/Info.plist"
    plutil -insert SUFeedURL -string "https://qingjing.zhaoyoung.me/appcast.xml" "$PLIST"
    plutil -insert LessFinderChineseFeedURL -string "https://qingjing.zhaoyoung.me/appcast-zh.xml" "$PLIST"
    plutil -insert SUPublicEDKey -string "$PUBLIC_KEY" "$PLIST"
    plutil -insert SUEnableAutomaticChecks -bool NO "$PLIST"
    plutil -insert SUAllowsAutomaticUpdates -bool NO "$PLIST"
    plutil -insert SUVerifyUpdateBeforeExtraction -bool YES "$PLIST"
    plutil -insert SURequireSignedFeed -bool YES "$PLIST"
    plutil -insert SURequireFeedBundleIdentifier -bool YES "$PLIST"
fi
plutil -lint "$APP/Contents/Info.plist"
if [[ "$IDENTITY_NAME" == "Developer ID Application:"* ]]; then
    SIGN_ARGS+=(--entitlements "$ROOT/app/Resources/Lightpath.entitlements")
fi
codesign "${SIGN_ARGS[@]}" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

if [[ "$INSTALL" == true ]] && { pgrep -x LessFinder >/dev/null || pgrep -x Lightpath >/dev/null; }; then
    echo "请先从菜单栏退出轻径（LessFinder 或旧版 Lightpath），再运行安装。" >&2
    exit 1
fi
if [[ -e "$TARGET_APP" ]]; then
    if [[ "$(plutil -extract CFBundleIdentifier raw "$TARGET_APP/Contents/Info.plist")" != dev.zhaohua.lightpath ]]; then
        echo "安装位置已被其他应用占用：$TARGET_APP" >&2
        exit 1
    fi
    xcrun swift -e 'import Darwin
        if renamex_np(CommandLine.arguments[1], CommandLine.arguments[2], UInt32(RENAME_SWAP)) != 0 {
            perror("renamex_np")
            exit(1)
        }' "$APP" "$TARGET_APP"
else
    mv "$APP" "$TARGET_APP"
fi
if [[ "$INSTALL" == false ]]; then
    echo "构建完成：$TARGET_APP"
    exit 0
fi
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$TARGET_APP"
echo "已安装：$TARGET_APP"
echo "启动：open \"$TARGET_APP\""
