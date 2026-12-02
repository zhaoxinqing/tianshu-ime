#!/bin/sh
# One-click preflight & preparation script to build and install Tianshu IME onto a physical iPhone.
# Usage:
#   ./scripts/prepare_iphone_install.sh [custom_bundle_id]
# Example:
#   ./scripts/prepare_iphone_install.sh org.zacard.tianshuime
set -eu

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

CUSTOM_BUNDLE_ID="${1:-}"

if [ -n "$CUSTOM_BUNDLE_ID" ]; then
    NEW_GROUP="group.${CUSTOM_BUNDLE_ID}"
    echo "==> Updating Bundle ID to '${CUSTOM_BUNDLE_ID}' and App Group to '${NEW_GROUP}'..."
    python3 - "$CUSTOM_BUNDLE_ID" "$NEW_GROUP" <<'PY'
import pathlib, plistlib, re, sys

bundle_id, group_id = sys.argv[1], sys.argv[2]
ios_dir = pathlib.Path("platforms/ios")

for plist_path in list(ios_dir.glob("Apps/*/*.plist")) + list(ios_dir.glob("Apps/*/*.entitlements")):
    with plist_path.open("rb") as fp:
        data = plistlib.load(fp)
    changed = False
    if "MigalaAppGroupIdentifier" in data:
        data["MigalaAppGroupIdentifier"] = group_id
        changed = True
    if "com.apple.security.application-groups" in data:
        data["com.apple.security.application-groups"] = [group_id]
        changed = True
    if changed:
        with plist_path.open("wb") as fp:
            plistlib.dump(data, fp, sort_keys=False)

pbx = ios_dir / "MigalaIME.xcodeproj" / "project.pbxproj"
txt = pbx.read_text(encoding="utf-8")
txt = re.sub(r"PRODUCT_BUNDLE_IDENTIFIER = [^;]+\.keyboard;", f"PRODUCT_BUNDLE_IDENTIFIER = {bundle_id}.keyboard;", txt)
txt = re.sub(r"PRODUCT_BUNDLE_IDENTIFIER = [^;]+\.voicewidget;", f"PRODUCT_BUNDLE_IDENTIFIER = {bundle_id}.voicewidget;", txt)
txt = re.sub(r"PRODUCT_BUNDLE_IDENTIFIER = [^;\s]+;", lambda m: m.group(0) if (".keyboard" in m.group(0) or ".voicewidget" in m.group(0)) else f"PRODUCT_BUNDLE_IDENTIFIER = {bundle_id};", txt)
pbx.write_text(txt, encoding="utf-8")
PY
    echo "    Done! All 3 targets & App Group entitlements synchronized."
fi

echo "==> Checking Xcode & iOS SDK environment..."
if [ ! -d "/Applications/Xcode.app" ] && ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
    echo ""
    echo "[!] 尚未检测到完整版 Xcode.app（当前仅安装了 CommandLineTools）。"
    echo "    请先完成以下两步后再重新运行本脚本："
    echo "    1. 打开 Mac 上的「App Store」搜索并安装 Xcode（首次打开按提示勾选下载 iOS Platform 组件）"
    echo "    2. 在终端执行切换命令："
    echo "       sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
    echo "       sudo xcodebuild -license accept"
    exit 1
fi

DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
if [ "$DEV_DIR" = "/Library/Developer/CommandLineTools" ] && [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
    echo "[!] 检测到已安装 /Applications/Xcode.app，但当前激活目录仍为 CommandLineTools。"
    echo "    请先在终端执行："
    echo "      sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
    exit 1
fi

echo "==> Building Rust MigalaFFI.xcframework & staging dictionary assets..."
./scripts/build_ios_xcframework.sh --ios-required

echo "==> Running iOS zero-network compliance check..."
python3 scripts/verify_ios_zero_network.py

echo "==> Opening Xcode project..."
open platforms/ios/MigalaIME.xcodeproj
echo ""
echo "✅ 准备就绪！接下来在打开的 Xcode 窗口中："
echo "   1. 选中左侧顶部的 MigalaIME 工程 -> Signing & Capabilities，为 3 个 Target 选择你的 Apple ID Team；"
echo "   2. 用数据线连接 iPhone，顶部设备栏选择你的 iPhone，按 Cmd + R 即可编译安装！"
