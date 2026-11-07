#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL=true
case "${1:-}" in
    "") ;;
    --build-only) INSTALL=false ;;
    *) echo "用法：$0 [--build-only]" >&2; exit 1 ;;
esac
IDENTITY_NAME="Listary Local Signing"
TARGET="aarch64-apple-darwin"
export MACOSX_DEPLOYMENT_TARGET=27.0
export PATH="$HOME/.cargo/bin:$PATH"

if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
    echo "仅支持 Apple 芯片的 macOS。" >&2
    exit 1
fi
if [[ "$(sw_vers -productVersion | cut -d . -f 1)" -lt 27 ]]; then
    echo "需要 macOS 27 或更高版本。" >&2
    exit 1
fi
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
command -v cargo >/dev/null || { echo "请先按 docs/runbooks/local-signing.md 安装 Rust。" >&2; exit 1; }

IDENTITIES="$(security find-identity -v -p codesigning | awk -F '"' -v name="$IDENTITY_NAME" '$2 == name { print $1 }' | awk '{ print $2 }')"
IDENTITY_COUNT="$(printf '%s\n' "$IDENTITIES" | awk 'NF { count++ } END { print count+0 }')"
if [[ "$IDENTITY_COUNT" != 1 ]]; then
    echo "需要唯一有效的 $IDENTITY_NAME 签名身份，当前数量：$IDENTITY_COUNT。参见 docs/runbooks/local-signing.md。" >&2
    exit 1
fi

mkdir -p "$ROOT/build/bindings" "$ROOT/app/Sources/ListaryCore" "$ROOT/app/Sources/ListaryCoreFFI"
cd "$ROOT/core"
cargo build --locked --release --target "$TARGET" --workspace
"$ROOT/core/target/$TARGET/release/uniffi-bindgen" generate \
    --library "$ROOT/core/target/$TARGET/release/liblistary_core.a" \
    --language swift --config "$ROOT/core/listary-core/uniffi.toml" \
    --out-dir "$ROOT/build/bindings" --no-format
cp "$ROOT/build/bindings/ListaryCore.swift" "$ROOT/app/Sources/ListaryCore/ListaryCore.swift"
cp "$ROOT/build/bindings/ListaryCoreFFI.h" "$ROOT/app/Sources/ListaryCoreFFI/ListaryCoreFFI.h"

cd "$ROOT/app"
swift build -c release --arch arm64
BIN_DIR="$(swift build -c release --arch arm64 --show-bin-path)"
APP="$ROOT/build/Listary.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Listary" "$APP/Contents/MacOS/Listary"
# Compiles the Icon Composer document into Assets.car (Liquid Glass) plus a fallback Listary.icns.
# actool exits 0 even when it produces nothing, so the output is checked explicitly.
rm -f "$APP/Contents/Resources/Assets.car" "$APP/Contents/Resources/Listary.icns"
xcrun actool "$ROOT/app/Resources/Listary.icon" --compile "$APP/Contents/Resources" \
    --platform macosx --minimum-deployment-target 27.0 --app-icon Listary \
    --output-partial-info-plist "$ROOT/build/icon-info.plist" >/dev/null
[[ -s "$APP/Contents/Resources/Assets.car" ]] || { echo "应用图标编译失败：未生成 Assets.car。" >&2; exit 1; }
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>dev.zhaohua.listary</string>
    <key>CFBundleName</key><string>Listary</string>
    <key>CFBundleDisplayName</key><string>Listary</string>
    <key>CFBundleExecutable</key><string>Listary</string>
    <key>CFBundleIconFile</key><string>Listary</string>
    <key>CFBundleIconName</key><string>Listary</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleLocalizations</key><array><string>zh-Hans</string><string>en</string></array>
    <key>LSMinimumSystemVersion</key><string>27.0</string>
    <key>LSArchitecturePriority</key><array><string>arm64</string></array>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSAppleEventsUsageDescription</key><string>Listary 需要读取 Finder 的文件夹并切换文件位置；关机和重启命令需要控制 System Events。</string>
</dict></plist>
PLIST
plutil -lint "$APP/Contents/Info.plist"
codesign --force --sign "$IDENTITIES" --timestamp=none "$APP"
codesign --verify --strict --verbose=2 "$APP"

if [[ "$INSTALL" == false ]]; then
    echo "构建完成：$APP"
    exit 0
fi
if pgrep -x Listary >/dev/null; then
    echo "请先从菜单栏退出 Listary，再运行安装。构建结果：$APP" >&2
    exit 1
fi
INSTALL_PATH="$HOME/Applications/Listary.app"
mkdir -p "$HOME/Applications"
ditto "$APP" "$INSTALL_PATH"
codesign --verify --strict --verbose=2 "$INSTALL_PATH"
# ditto keeps the bundle's old mtime, so LaunchServices would keep serving a cached (possibly blank) icon.
touch "$INSTALL_PATH"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$INSTALL_PATH"
echo "已安装：$INSTALL_PATH"
echo '请通过 open "$HOME/Applications/Listary.app" 启动，使系统权限归属 Listary。'
