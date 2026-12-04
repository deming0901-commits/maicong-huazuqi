# Harness Light — DeepSeek Harness 状态灯（macOS）

把 DeepSeek Harness 的运行状态映射到 **MCHOSE G87 V3 方向键上方的 12 颗 RGB 侧灯条**和**菜单栏小圆点**，
并把键盘**滚轮**变成 Harness 的模型切换器、**侧键**变成「把 Harness 调到前台」。

这是 `WorkBuddy Light` 的 DeepSeek Harness 移植版：键盘协议、灯效引擎、图标渲染原样保留，
上层从 WorkBuddy 换成了 Harness，并新增一个 DSH Host 插件作为状态与模型的桥接。

## 功能

| 状态 | 灯条 / 菜单栏 | 来源 |
|---|---|---|
| 执行中 | 蓝色流光（#008CFF） | `turn/start`、`tool/call`、assistant 输出、`agent/status: running` |
| 需要回应 | 琥珀呼吸（#FF8400） | `approval/request`、`user-questions/request` |
| 刚完成 | 绿色呼吸（#00FF00），保持 5 秒 | `turn/end`、`agent/status: idle` |
| 空闲 | 流光 + 键盘自带随机配色 | 无活动会话 |

- 多个会话按 `attention > execution > completion` 聚合。
- 颜色、亮度、效果、速度、方向、完成保持时长都可在设置里改，灯条与菜单栏共用同一套相位函数。
- 滚轮：一格 = 一个**推理等级**（Off / Low / High / Max / **智能体团队协作**，两端循环）。
  最后一档会调用 DSH 的 `agentTeams.setEnabled` 开启团队协作，离开该档时自动关闭；
  默认作用在「新会话」页或当前窗口对应的会话上。也可在设置里切回「模型」逐级切换。
  仅在 DeepSeek Harness 位于前台时生效，快速连拨会累积成一次精确移动。
- 侧键：三层唤起（activate → AX 提升窗口 → LaunchServices 重开），跨 Space、最小化都能拉出来；
  随后自动回写键盘的「滚轮模式」，否则下一格滚轮会变成音量键。
  同时支持两种固件事件：2.4G 的 `0x0700`（1792，带滚轮模式）和有线 0.19 的
  `0x0702`（1794，按下/松开按钮事件）。
- 自愈：每 10 秒重写灯效，固件效果每 3 秒 keepalive，占用广播每 4 秒，防止键盘被固件回收。
- 灯光测试、预览、诊断报告、开机启动、中英文界面。

## 安装

1. 打开 `Harness Light.dmg`，把 **Harness Light** 拖进 Applications。
2. 首次运行会请求两个权限：
   - **输入监控**：读取键盘滚轮（`IOHIDManagerOpen`）。
   - **辅助功能**：侧键把 Harness 窗口跨 Space 提升到前台。
3. 安装 DSH 桥接插件（状态与模型切换必需）：
   - 菜单栏图标 → **设置 → DeepSeek Harness → 安装桥接插件…**
   - 点「在 Finder 中显示插件」，把插件复制到固定目录并在 Finder 中显示；
   - 在 DeepSeek Harness 中打开 **插件 → 添加插件**，选择该文件夹；
   - 重启 DeepSeek Harness，回到设置页应显示 **DSH 桥接在线**。
4. 状态文件与心跳位于 `~/Library/Application Support/HarnessLight/`。

> 如果 DSH 里已经有 `harness-light-bridge`（例如开发者代装），第 3 步可跳过，设置页会直接显示在线。

## 键盘手势

- **双击侧键**：在「迈从滑祖器」与「官方模式」之间切换（单击仍然是唤起/最小化）。
  单击/双击用 0.32 秒窗口区分，同时把固件重复报文合并成一次按键。
- **菜单栏圆点**（固定的四状态，不跟随灯条配色）：空闲灰色常亮、执行中蓝色缓慢呼吸、
  等待回应琥珀紧凑呼吸、任务完成绿色长亮；圆点高光持续呼吸。
- **完成保持**：任务完成的绿色不会自动消失，直到你在 DeepSeek Harness 里点击、打字或滚动
  （全局输入监视，仅在 Harness 前台时生效），之后回到空闲灯效；可在「灯条」页关闭。
- **官方模式**：一键让出键盘控制权——停止改写灯条、停止占用设备、停止响应滚轮与侧键，
  滚轮/侧键/灯条全部回到 M HUB 与键盘自身设置；菜单栏和设置里都能切换。
- **开机自启**：首次打开后自动加入登录项（`SMAppService`），设置 → 通用可关闭；
  启动时会与系统状态对齐，若你在系统设置里手动开启也会被采纳。
- **余额不足提醒**：通过 DSH 桥接读取账号钱包余额（充值 + 赠送），低于阈值（默认 8.8 元）
  时灯条亮**红色呼吸灯**；阈值可在设置 → DeepSeek Harness 里改，另有「测试」按钮预览 8 秒。
- **侧键**：切换 DeepSeek Harness——在前台时最小化，在后台/隐藏/退出时恢复或冷启动。推荐在 M HUB 里把侧键映射为「鼠标前进」——
  无线/有线都可用，App 监听鼠标按钮字节的 `0x10`。也支持固件原生 `0x0700`（2.4G）/
  `0x0702`（有线）、F13–F20、以及静音键（触发后自动恢复静音状态）。
- **⌃⌥⇧D**：全局唤起 DeepSeek Harness。有线/无线、DSH 已退出都可用，作为 2.4G 下侧键的兜底。
- **滚轮**：Harness 前台时，一格切换一级推理等级（默认）或一个模型（设置可切换）。

## 排障

- **关闭窗口/退出后唤起**：DSH 的关闭按钮是 `preventDefault + window.hide()`，**窗口仍留在 AX 树里**
  但屏幕上看不见。判断“已打开”必须看 **CGWindowList 的 onScreen 窗口**，不能看 AX 窗口数；
  `focusPrimaryWindow()` 又只在 `dsh://open`、`second-instance` 或 Dock 激活（无可见窗口）时被调用。
  Harness Light 现在：激活后总是发 `dsh://open`（其 open-url 处理器会 `window.show()`），
  再按 onScreen 窗口数判断；没有可见窗口就持续 `activate` + `dsh://open` + 点 Dock 图标，
  直到窗口真正出现。退出 DSH 时只启动一次，等待后端 ready（实测冷启动约 10–30 秒）。
- **侧键没反应**：先在 M HUB 里把侧键映射成「鼠标前进」（推荐）。App 会在键盘鼠标接口上识别
  按钮字节 `0x10`；同时兼容固件原生 `0x0700`（2.4G）/`0x0702`（有线）、F13–F20、静音键。
  如果仍然没反应，可以用下面的探针确认键盘到底发了什么：

  ```bash
  "/Applications/Harness Light.app/Contents/MacOS/HarnessLight" --vendor-dump 30
  ```

  按侧键时应看到 `page=FF80 usage=0001 ... cmd=1794`；只有滚轮报文而没有侧键报文时，检查
  连接方式或 M HUB 里的侧键映射。2.4G 下建议直接用 ⌃⌥⇧D。
- **滚轮突然失效（无线）**：侧键在固件里可能切换滚轮模式（音量/亮度/滚轮），模式停在音量/亮度时
  滚轮不再产生鼠标报文。App 在启动时以及每次真实侧键事件后写回模式 2；不要改成周期性写入——
  固件会把 App 自己的 0x030F 写入回显成 1792 侧键事件，造成反复自动唤起。重启 App 可立即恢复。
- **滚轮切换只在前台生效**：这是有意为之，避免在别的 App 里滚页面时误改 Harness 设置。
- **模型/等级切换没有反映到页面**：确认设置页显示「DSH 桥接在线」。App 用 **AX 焦点窗口**的标题
  定位当前会话（不用“第一个窗口”，隐藏/辅助窗口会让目标错位）；标题无法匹配时桥接插件回退到
  最近活跃会话，而不是空的「新会话」页。

## 从源码构建

```bash
# 需要 Command Line Tools（Swift 5.9+ / macOS 13+）
./tools/build-app.sh     # 产出 dist/Harness Light.app（内嵌桥接插件）+ 签名
./tools/build-dmg.sh     # 产出 dist/Harness Light.dmg
./.build/release/SelfTest  # 协议 / 聚合 / 桥接 / 会话路由 / 双固件侧键断言
```

`build-app.sh` 会优先使用本地证书 **WorkBuddy Light Local Signer**，
并用固定的 Designated Requirement（`identifier "cn.harnesslight.app"`）签名，
这样重新编译后辅助功能 / 输入监控授权不会失效。

## 结构

```
Sources/HarnessLightCore/     协议、HID、灯效、聚合、桥接、Harness 唤起
Sources/HarnessLight/         菜单栏、设置、图标、状态机
Sources/SelfTest/             离线断言
bridge-plugin/                DSH Host 插件（状态上报 + 模型步进）
tools/                        图标、打包、DMG
```

## 桥接协议

```
~/Library/Application Support/HarnessLight/
  status/<session>.json        { session, owner, state, updated }
  bridge/heartbeat.json        { version, updated, pid, current, models }
  bridge/commands/*.json       { id, cmd: "step", delta }
  bridge/responses/<id>.json   { ok, provider, model, name, index, count }
```

- 心跳每 2 秒刷新；超过 20 秒未刷新，App 认为 Harness 已退出，忽略所有状态记录，
  避免「进程被杀后琥珀灯亮一小时」。
- 命令与响应都是原子写入；App 只等待 3 秒，超时会明确报告。
- 插件只读取：会话标识、会话状态、turn/approval 边界、模型标识。
  **不读取提示词、对话正文、工具参数或文件内容。**

## 与原 WorkBuddy Light 的差异

| 接缝 | 原实现 | 现在 |
|---|---|---|
| A. 状态源 | 轮询 WorkBuddy JSONL / hooks（从未触发） | DSH Host 插件按事件写状态记录 |
| B. 唤起 | `com.tencent.workbuddy.mac` 三层 AX | `com.deepseek.dsh` 三层 AX，逻辑不变 |
| C. 模型切换 | Chromium 模型弹层 AX hover + AXPress | 桥接命令 → `AgentModel.select()`，无需辅助功能 |
| D. 打包 | `cn.workbuddy.light` | `cn.harnesslight.app`，固定签名与 DR |

键盘协议（QHW 0x4D / 512→771→770 / 64 字节填充 / 70ms 间隔）、单句柄侧键通道、
相位函数、图标画法、聚合优先级、TCC 固定 DR 的做法全部原样保留。

## 隐私

本地运行，无网络请求，无遥测。状态目录只含会话 ID 与三态，不含任何对话内容。

## 硬规则

- **侧键冷启动**：改动 `HarnessApp.swift` / `DSHSingleton.swift` 前必读
  [`docs/COLD-START-RULES.md`](docs/COLD-START-RULES.md)。那四条规则对应四类已经修过
  一次的故障，`SelfTest` 里有结构断言守着，`.git/hooks/pre-commit` 会拒绝自检不过的提交。

## 换型号 / 移植

- [`docs/AI-KEY-FACTS.md`](docs/AI-KEY-FACTS.md)：协议、HID 接口、侧键、灯效、桥接、
  余额、冷启动的结构化事实（带可信度标记），给 AI 或新同事看的第一份文件。
- [`docs/device-profiles.json`](docs/device-profiles.json)：机器可读的型号/协议/命令表。
- [`docs/PORTING-OTHER-MODELS.md`](docs/PORTING-OTHER-MODELS.md)：适配 G98 V3 /
  K87 V3 / V1 代键盘的逐步确认清单。

## 滑动变祖皮肤联动

滚轮每完成一次从左到右的滑动，皮肤会在约 **0.9–1.4 秒**内从当前人物渐变到下一档人物。
时间曲线是**线性**的（缓动会让中间帧挤在一起），并且替换图片时会**保留上一张 160ms 交叉淡化**——
皮肤本身只替换单个 `<img>`、没有淡入，所以这一步是顺滑的关键。

- 宿主插件新增 `/harness-light/wheel-anim` 路由，返回本次滑动的时间线
  `{seq, from, to, startedAt, durationMs}`（0–240 帧，对应 0–30 档）。
- 皮肤是一个客户端插件，使用原生 `<input type="range">`，其 `onInput` 只做预览、
  `pointerup` 才提交。`tools/patch-liang-wheel.js` 会在这份已安装皮肤的
  `lib/client.js` 末尾追加一个轮询器，驱动中间帧；**完全退出并重开 DSH** 后生效。
- 皮肤更新后需要重新运行：`node tools/patch-liang-wheel.js`
- 若客户端插件（`bridge-plugin/lib/client.js`）也被加载，两者用
  `globalThis.__harnessLightWheelBridge` 互斥，只会有一个驱动。
- 验证：重开 DSH 后滚轮滑动，日志应出现 `wheel client loaded: patch`
  （或 `plugin`），并可在 `bridge/wheel-anim.json` 看到时间线。

## 分发（给别人用）

```bash
./tools/build-release.sh
```

产出 `dist/迈从滑祖器 安装包.dmg`，内含：

| 文件 | 说明 |
|---|---|
| `迈从滑祖器 安装包.pkg` | 一键安装：装 App 到 /Applications，并把桥接插件装进当前用户的 DSH desktop profile |
| `使用说明书.pdf` | 2 页图文说明（安装 / 使用 / 常见问题 / 卸载 / 隐私） |
| `快速开始.txt` | 三步上手 |

安装器行为（`tools/build-pkg.sh` 里的 postinstall）：

1. 复制 App 到 `/Applications`；
2. 清除下载隔离标记（本应用使用本地签名，未做苹果公证，否则 Gatekeeper 会拦“已损坏”）；
3. 调用 `HarnessLight --install-plugin-for-user <home>`，把插件复制到
   `~/.dsh/profiles/desktop/node_modules/harness-light-bridge`，
   并把依赖与 bundle 写进该 profile 的 `package.json`（保留其它插件与皮肤）；
4. 若 DSH 还没打开过（没有 profile），跳过插件安装并提示用 App 里的「安装桥接插件」。

单独构建：`./tools/build-pkg.sh`；只出 PDF：`swiftc -O tools/make-manual.swift -o /tmp/m && /tmp/m docs/使用说明书.md out.pdf`
