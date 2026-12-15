#!/bin/bash
# 统一编译并签名 macOS 界面 App（安装器 / 打包脚本 / 应用内更新共用）
# 用法: bash scripts/build-app.sh <repo_root> <output_app_path> [version] [fallback_icns] [arch]
set -euo pipefail

REPO_ROOT="${1:?用法: build-app.sh <repo_root> <output_app_path> [version] [fallback_icns] [arch]}"
APP_OUT="${2:?用法: build-app.sh <repo_root> <output_app_path> [version] [fallback_icns] [arch]}"
VERSION="${3:-1.0}"
FALLBACK_ICNS="${4:-}"
ARCH="${5:-${CLAUDE_SWITCHER_ARCH:-$(uname -m)}}"
BUILD_VERSION="$VERSION"
[ "$VERSION" = "1.0" ] && BUILD_VERSION="1"

case "$ARCH" in
    arm64|x86_64) ;;
    *)
        echo "FAIL:不支持的 macOS 目标架构: $ARCH (仅支持 arm64 或 x86_64)" >&2
        exit 1
        ;;
esac

if ! command -v swiftc >/dev/null 2>&1; then
    echo "FAIL:未检测到 swiftc,无法编译界面 App" >&2
    exit 1
fi

mkdir -p "$APP_OUT/Contents/MacOS" "$APP_OUT/Contents/Resources"

# 必须带 -target,否则新 SDK 编出的二进制在老系统被拒启动
# shellcheck disable=SC2086
if ! swiftc -O -parse-as-library ${CLAUDE_SWITCHER_SWIFTC_FLAGS:-} \
    -target "$ARCH-apple-macos13.0" \
    "$REPO_ROOT/app/main.swift" \
    -o "$APP_OUT/Contents/MacOS/ClaudeSwitcher" \
    -framework SwiftUI -framework AppKit; then
    exit 1
fi

PNG="$REPO_ROOT/assets/icon-2048.png"
PREBUILT_ICNS="$REPO_ROOT/assets/AppIcon.icns"
OUT_ICNS="$APP_OUT/Contents/Resources/AppIcon.icns"
if [ -f "$PNG" ] && command -v sips >/dev/null 2>&1 && command -v iconutil >/dev/null 2>&1; then
    ICON_WORK="$(mktemp -d "${TMPDIR:-/tmp}/claude-switcher-icon.XXXXXX")"
    ICONSET="$ICON_WORK/AppIcon.iconset"
    mkdir -p "$ICONSET"
    for sz in 16 32 128 256 512; do
        sips -s dpiWidth 72 -s dpiHeight 72 -z "$sz" "$sz" "$PNG" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null 2>&1 || true
        sips -s dpiWidth 72 -s dpiHeight 72 -z $((sz * 2)) $((sz * 2)) "$PNG" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null 2>&1 || true
    done
    iconutil -c icns "$ICONSET" -o "$OUT_ICNS" 2>/dev/null || true
    rm -rf "$ICON_WORK"
fi
if [ ! -s "$OUT_ICNS" ] && [ -s "$PREBUILT_ICNS" ]; then
    cp "$PREBUILT_ICNS" "$OUT_ICNS" 2>/dev/null || true
fi
if [ ! -s "$OUT_ICNS" ] && [ -n "$FALLBACK_ICNS" ] && [ -s "$FALLBACK_ICNS" ]; then
    cp "$FALLBACK_ICNS" "$OUT_ICNS" 2>/dev/null || true
fi
if [ ! -s "$OUT_ICNS" ]; then
    echo "FAIL:AppIcon.icns 未能生成或复制，已中止构建以免产生无图标应用包" >&2
    exit 1
fi

APP_SHA="$(shasum -a 256 "$REPO_ROOT/app/main.swift" | awk '{print $1}')"
cat > "$APP_OUT/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key><string>ClaudeSwitcher</string>
	<key>CFBundleIdentifier</key><string>local.claude-switcher</string>
	<key>CFBundleName</key><string>Claude Switcher</string>
	<key>CFBundleDisplayName</key><string>Claude Switcher</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>$VERSION</string>
	<key>CFBundleVersion</key><string>$BUILD_VERSION</string>
	<key>LSMinimumSystemVersion</key><string>13.0</string>
	<key>CFBundleIconFile</key><string>AppIcon.icns</string>
	<key>ClaudeSwitcherSourceSHA256</key><string>$APP_SHA</string>
	<key>NSHighResolutionCapable</key><true/>
	<key>NSAppleEventsUsageDescription</key><string>用于在您选择的项目文件夹中打开终端并启动 Claude Code。</string>
	<key>LSUIElement</key><true/>
</dict>
</plist>
EOF

# 签名与落盘前统一规范化权限并清除隔离属性，防止严格 umask 或 sudo 安装导致系统图标服务无权读取 AppIcon.icns
/usr/bin/xattr -cr "$APP_OUT" 2>/dev/null || true
chmod -R u+rwX,go+rX "$APP_OUT"
chmod 755 "$APP_OUT/Contents/MacOS/ClaudeSwitcher"

if ! codesign --force --deep -s - "$APP_OUT" >/dev/null 2>&1 || ! codesign --verify --deep --strict "$APP_OUT" >/dev/null 2>&1; then
    echo "FAIL:App 签名或校验失败" >&2
    exit 1
fi

