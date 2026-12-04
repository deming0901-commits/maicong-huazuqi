#!/bin/zsh
set -euo pipefail

# Builds the distributable disk image:
#   迈从滑祖器 安装包.pkg   one-click installer (app + DSH plugin)
#   使用说明书.pdf          user manual
#   快速开始.txt            the three steps people actually need

ROOT="${0:A:h:h}"
BUILD="${TMPDIR:-/tmp}harness-light-build"
DMG="$ROOT/dist/迈从滑祖器 安装包.dmg"
STAGE="$ROOT/dist/release-stage"

echo "==> 1/4 Building the app"
"$ROOT/tools/build-app.sh"

echo "==> 2/4 Building the installer package"
"$ROOT/tools/build-pkg.sh"

echo "==> 3/4 Rendering the manual"
mkdir -p "$BUILD"
swiftc -O "$ROOT/tools/make-manual.swift" -o "$BUILD/make-manual"
"$BUILD/make-manual" "$ROOT/docs/使用说明书.md" "$ROOT/dist/使用说明书.pdf"

echo "==> 4/4 Assembling the disk image"
rm -rf "$STAGE"
mkdir -p "$STAGE"
cp "$ROOT/dist/迈从滑祖器 安装包.pkg" "$STAGE/"
cp "$ROOT/dist/使用说明书.pdf" "$STAGE/"
cat > "$STAGE/快速开始.txt" <<'TXT'
迈从滑祖器 —— 三步开始使用

1. 双击「迈从滑祖器 安装包.pkg」完成安装。
   （如果提示无法验证开发者：右键安装包 → 打开）

2. 打开「迈从滑祖器」，按提示授予
   「辅助功能」和「输入监控」两项权限，然后重启本应用一次。

3. 在 M HUB 驱动里把键盘侧键映射为「鼠标前进」，保存到设备。
   然后完全退出 DeepSeek Harness（⌘Q）再打开一次。

完成。之后：
   · 侧键 —— 切换 DeepSeek Harness（前台最小化 / 后台拉回 / 退出时启动）
   · 滚轮 —— DeepSeek Harness 在前台时，完整滑动一次切换一档推理等级
   · 灯条 —— 蓝色流光=执行中，琥珀呼吸=需要回应，绿色呼吸=刚完成
   · 余额 —— 低于 8.8 元时红灯呼吸（阈值可在设置里改）
   · 开机自启 —— 登录 macOS 后自动运行（可在「设置 → 通用」里关闭）

详细说明见「使用说明书.pdf」。
TXT

rm -f "$DMG"
hdiutil create -volname "迈从滑祖器" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"

echo "==> Built: $DMG"
ls -lh "$DMG" "$ROOT/dist/迈从滑祖器 安装包.pkg" "$ROOT/dist/使用说明书.pdf"
shasum -a 256 "$DMG"
