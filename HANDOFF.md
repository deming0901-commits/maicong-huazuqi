# Harness Light 交接说明（给 WorkBuddy）

Harness Light 是 DeepSeek Harness 的菜单栏伴侣 App：MCHOSE G87 V3 灯效、滚轮调推理等级、
侧键唤起 DSH，以及一个 DSH Host 插件（桥接会话/推理等级）。

- 工程：`harness-light/`（SwiftPM，macOS 13+，Swift 5.9，无 Xcode，仅 Command Line Tools）
- App bundle id：`cn.harnesslight.app`
- 目标 App bundle id：`com.deepseek.dsh`
- 插件包名：`harness-light-bridge`
- 关键参考文档：`docs/cold-start-notes.md`（WorkBuddy 提供的闭环冷启动说明）

## 1. 构建 / 测试

```bash
cd harness-light
swift build -c release --disable-sandbox
./tools/build-app.sh      # 生成 dist/Harness Light.app（内含桥接插件 Resources/HarnessLightBridge）
./tools/build-dmg.sh      # 生成 dist/Harness Light.dmg
./.build/release/SelfTest # 65 项自检
```

已安装位置：`/Applications/Harness Light.app`。
桥接插件通过符号链接装到 `~/.dsh/profiles/desktop/node_modules/harness-light-bridge`
→ `harness-light/bridge-plugin`；改动插件后需要在 DSH「插件」里禁用/启用一次
（CLI 不能管理 desktop profile）。

日志：

- App：`~/Library/Application Support/HarnessLight/lighting.log`（内存 5000 行，启动/每 30s 落盘）
- 桥接：`~/Library/Application Support/HarnessLight/bridge/bridge.log`
- 心跳：`~/Library/Application Support/HarnessLight/bridge/heartbeat.json`
- 插件（DSH 侧）：`~/.dsh/profiles/desktop/...`

## 2. 当前两个未解决问题

### 2.1 完全退出 DSH 后，侧键冷启动仍然失败

已按 `docs/cold-start-notes.md` §5/§6 移植闭环状态机
（`Sources/HarnessLightCore/HarnessApp.swift`：`activate` / `coldStart` / `waitForLaunch` /
`startPolling` / `openByBundleID` / `openByURL` / `abandon` / `bringForward`）：

- 通道 1：`NSWorkspace.openApplication`；0.35s 轮询进程；8s 上限
- 通道 2：第 5 次轮询（≈1.75s）`/usr/bin/open -b com.deepseek.dsh`
- 通道 3：第 15 次轮询（≈5.25s）`/usr/bin/open -a <path>`
- 进程出现 → `bringForward`：6 轮 `[0.25, 0.6, 1.2, 2.2, 3.6]s`，0.6s 假活复查；
  `dsh://open`（DSH 的 open-url 处理器会 `window.show()`）+ AXRaise + LaunchServices reopen
- 连按去重：`launching` / `polling` 按 bundle id
- `urlForApplication == nil` 不再当“未安装”

本机实测仍然失败，日志（19:28:08）：

```
side key: 冷启动 DeepSeek Harness [com.deepseek.dsh]
side key: NSWorkspace 已拉起 DeepSeek Harness (pid -1)     ← 注意 pid -1
side key: 改用 open -b com.deepseek.dsh 再启动一次
side key: /usr/bin/open -b com.deepseek.dsh -> 0
side key: 改用 open -a /Applications/DeepSeek Harness.app 再启动一次
side key: /usr/bin/open -a /Applications/DeepSeek Harness.app -> 0
side key: DeepSeek Harness 启动较慢（8s 内没出现），先不打扰；可再按一次侧键
```

关键疑点：`NSWorkspace.openApplication` 的 completion 返回了一个 **pid = -1** 的应用对象，
之后 `runningApplication()` 一直为 nil；`open -b` / `open -a` 返回 0 但进程没有出现。
系统日志显示这些启动请求可能被 LaunchServices 丢弃，或 DSH 进程 spawn 后在 ~0.1s 内退出
（旧版本观察到 24354/24358/24361 都是 spawn 后立即 termination）。
需要 WorkBuddy 侧确认：后台附件型 App 上 `NSWorkspace.openApplication` 返回 pid -1 的含义，
以及为什么 `open -b/-a` 在本机不落地（与说明中 0.4s/1.9s 的实测环境差异）。
可用的复现：`killall 'DeepSeek Harness'` 后运行
`"/Applications/Harness Light.app/Contents/MacOS/HarnessLight" --launch-test`，
看日志和 `ps`。

注意：`--launch-test` 调用的 `HarnessApp.launch` 已改为 `coldStart`（带去重）。

### 2.2 滚轮有时只在 MAX ↔ 智能体团队协作之间切换

- 滚轮入口：`KeyboardMonitor`（IOHIDManager，G87 鼠标接口）→ `ModelSwitcher.step`
- 会话定位：`HarnessApp.currentWindowTitle`（AX focused window）→
  `BridgeHeartbeat.sessionId(forWindowTitle:)`；匹配失败时插件回退最近活跃会话
- 插件档位：`bridge-plugin/index.js`，`[off, low, high, max, 智能体团队协作]`，
  团队档通过 `agentTeams.setEnabled(agent, bool)` 开关

19:30 的日志里 wheel target 指向空白会话 `session-6e53e927`（当前可见窗口却是工作会话）：

```
model: wheel target: session-6e53e927-...
model: reasoning step -2 -> High · 3/5
```

而 19:26 用新构建运行 `--model-step 0` 时已正确解析到工作会话
`session-c5e82a82`（effort=team）。因此怀疑两种可能：

1. 事件发生时 AX focused window 是 Home/空白页（或焦点窗口标题匹配失败），
   插件落到空白会话，页面上的可见会话不更新，用户只看到别处的 MAX/团队变化；
2. 插件安装的符号链接/热重载版本与工作区不一致，回退顺序仍是“空白优先”。

建议排查：

- `bridge-plugin/index.js` 的 `pickAgent`：当前回退顺序应为“显式 session → 最近活跃 → 空白”；
- `ModelSwitcher.resolveVisibleSession` 使用 `HarnessApp.currentWindowTitle`；
- 对比 `heartbeat.json` 的 `sessions[].title` 与实际 AX 焦点窗口标题；
- `bridge.log` 里每次 step 的 session id。

## 3. 已实现且不要回退的行为

- **侧键映射**：M HUB 把侧键映射为「鼠标前进」（按钮字节 bit `0x10`），
  `KeyboardMonitor` 识别；同时兼容固件 `0x0700/1792`（2.4G）、`0x0702/1794`（有线）、
  F13–F20、Consumer 静音键（触发后还原静音状态）。
- **隐藏窗口恢复**：DSH 关闭按钮只是 `window.hide()`，AX 仍报告窗口；判定必须用
  **CGWindowList onScreen**，并发送 `dsh://open`（其处理器 `focusPrimaryWindow →
  window.show()`），再必要时点 Dock。
- **滚轮模式自愈**：侧键会切换固件的滚轮模式（音量/亮度），App 在启动和真实侧键事件后
  写回 `783 = 2`；**不要周期性写**——固件会把 App 自己的 783 写入回显成 1792 侧键事件，
  造成每 5 秒自动唤起（已用 `WheelModeGuard` 0.6s 回显窗口抑制）。
- **滚轮只在前台生效**，避免在别的 App 滚页面时误改设置。
- **Mock/调试 CLI**：`--activate-test`、`--launch-test`、`--probe`、`--ax-probe`、
  `--model-step`、`--wheel-test`、`--vendor-probe`、`--vendor-dump`、`--hotkey-test`。

## 4. 关键文件

| 文件 | 作用 |
|---|---|
| `Sources/HarnessLightCore/HarnessApp.swift` | 冷启动闭环、抢前台、AX/窗口辅助 |
| `Sources/HarnessLightCore/HIDController.swift` | 厂商 HID 句柄、命令/帧、优先有线 |
| `Sources/HarnessLightCore/LightingController.swift` | 灯效、783 滚轮模式、灯效重写 |
| `Sources/HarnessLightCore/KeyboardMonitor.swift` | 滚轮/侧键/Consumer/F13/1792/1794 |
| `Sources/HarnessLightCore/WheelModeGuard.swift` | 自家 783 写入的 1792 回显抑制 |
| `Sources/HarnessLightCore/ModelSwitcher.swift` | 滚轮步进、会话定位、桥接调用 |
| `Sources/HarnessLightCore/Bridge.swift` | 心跳/命令/响应模型、窗口标题→会话 |
| `Sources/HarnessLight/AppState.swift` | 状态、桥接健康、设置持久化 |
| `Sources/HarnessLight/main.swift` | 菜单栏入口、CLI、侧键/热键处理 |
| `bridge-plugin/index.js` | DSH Host plugin：心跳、步进档位、团队开关 |
| `tools/build-app.sh` / `build-dmg.sh` | 打包（含插件、图标、签名） |

## 5. 交接包内容

```
Package.swift
README.md
HANDOFF.md
Sources/
bridge-plugin/
tools/
docs/
```

不含 `.build/`、`dist/`、`.git/`、已签名的 App/DMG 二进制；这些用第 1 节命令重新生成。
