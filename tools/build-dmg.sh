#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h:h}"
APP="$ROOT/dist/Harness Light.app"
DMG="$ROOT/dist/Harness Light.dmg"
STAGE="$ROOT/dist/dmg-stage"

[ -d "$APP" ] || { echo "build the app first: tools/build-app.sh"; exit 1; }

echo "==> Preparing DMG staging area"
rm -rf "$STAGE"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
cp "$ROOT/bridge-plugin/README.md" "$STAGE/Harness Light 桥接插件说明.md"
cat > "$STAGE/安装说明.txt" <<'TXT'
Harness Light — DeepSeek Harness 状态灯（迈从 G87 V3）

1. 把 Harness Light 拖到 Applications，首次打开时按提示授予：
   - 输入监控：读取键盘滚轮
   - 辅助功能：侧键把 DeepSeek Harness 窗口跨 Space 提到前台
2. 安装桥接插件（状态与模型切换必需）：
   - 菜单栏图标 → 设置 → DeepSeek Harness → 「安装桥接插件…」
   - 点「在 Finder 中显示插件」，插件会被复制到
     ~/Library/Application Support/HarnessLight/bridge-plugin
   - 在 DeepSeek Harness 的「插件 → 添加插件」中选择该文件夹
   - 重启 DeepSeek Harness，回到设置页应显示「DSH 桥接在线」
3. 使用：
   - 侧键：把 DeepSeek Harness 调到前台
   - 滚轮：Harness 前台时，一格切换一级推理等级
     （Off / Low / High / Max / 智能体团队协作；可在设置里改为切模型）
   - 侧键：在 M HUB 里把侧键映射为「鼠标前进」即可无线唤起；也支持 F13–F20、静音键、有线 0x0702
   - 全局唤起：⌃⌥⇧D（有线/无线、DSH 退出后都可用）
   - 灯条：执行中蓝色流光 / 需要回应琥珀呼吸 / 刚完成绿色呼吸 / 空闲流光

状态文件只包含会话状态与模型标识，位于
~/Library/Application Support/HarnessLight/
TXT

echo "==> Creating compressed DMG"
rm -f "$DMG"
hdiutil create -volname "Harness Light" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"
echo "==> Built: $DMG"
ls -lh "$DMG"
