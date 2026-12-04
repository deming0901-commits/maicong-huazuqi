# AI 可读关键信息（v0.3.0）

这份文件的目标：**换一台机器、换一个 AI、换一款迈从键盘时，不用重新逆向**。
每条事实都标了可信度：

- ✅ **已验证**：本机 G87 V3 实测（有线 0.19 / 2.4G 0.29）
- 🟡 **来源可信、未在本机验证**：来自 M HUB 2.0 Web 驱动 / 原 WorkBuddy Windows 包
- ❓ **待确认**：换型号时必须先用探针确认

配套机器可读版本：[`device-profiles.json`](device-profiles.json)
换型号步骤：[`PORTING-OTHER-MODELS.md`](PORTING-OTHER-MODELS.md)
冷启动硬规则：[`COLD-START-RULES.md`](COLD-START-RULES.md)

---

## 1. 工程与构建

- SwiftPM，macOS 13+，Swift 5.9，无 Xcode（只用 Command Line Tools）
- 构建：`swift build -c release --disable-sandbox` → `./tools/build-app.sh` → `./tools/build-dmg.sh`
- 自检：`./.build/release/SelfTest`（含冷启动结构断言）
- App bundle id：`cn.harnesslight.app`（改名后仍保留，为了 TCC 授权不丢）

目录职责：

| 路径 | 职责 |
|---|---|
| `Sources/HarnessLightCore/MchoseProtocol.swift` | QHW 帧、命令、灯效 payload、占用帧、旧版 0x13 帧 |
| `Sources/HarnessLightCore/HIDController.swift` | IOHID 枚举、接口选择、传输、优先有线 |
| `Sources/HarnessLightCore/LightingController.swift` | 灯效写入、动画循环、灯效保活、余额提醒覆盖层 |
| `Sources/HarnessLightCore/KeyboardMonitor.swift` | 滚轮、侧键、Consumer 键、F13–F20、1792/1794 解析 |
| `Sources/HarnessLightCore/HarnessApp.swift` | 冷启动状态机、窗口/前台、Dock、单实例 |
| `Sources/HarnessLightCore/DSHSingleton.swift` | Electron 单实例锁、进程枚举、悬空链接 |
| `Sources/HarnessLightCore/Bridge.swift` | 文件桥 JSON 协议（心跳/命令/响应） |
| `Sources/HarnessLightCore/ModelSwitcher.swift` | 滚轮手势 → 一档、桥接调用、会话定位 |
| `Sources/HarnessLightCore/Model.swift` | Preferences、档位外观、深呼吸曲线、本地化 |
| `bridge-plugin/index.js` | DSH Host 插件：心跳、档位、团队、余额、默认选择持久化 |

---

## 2. HID 接口

### 2.1 VID / PID

| 事实 | 值 | 可信度 |
|---|---|---|
| 迈从 VID（QHW 代） | `0x3837` | ✅ |
| G87 V3 有线 | `0x2029`（产品名 `MCHOSE G87 V3 (8K)`） | ✅ |
| G87 V3 2.4G 接收器 | `0x1015`（产品名 `MCHOSE G87 V3 2.4G`） | ✅ |
| G98 V3 / K87 V3 | `0x2025` / `0x2023` | 🟡 |
| 迈从 V1 代 VID | `0x41E4`；产品 `0x2001` G87、`0x2004` G87 V2/2.4G | 🟡 |
| 另一个被枚举到的 VID | `0x3554` | 🟡（仅加入发现列表，未实测） |

> ⚠️ 不要只按 `0x3837` 认键盘：迈从鼠标/耳机也用这个 VID。当前代码还会看
> 产品名里的 `g87`，以及 `g87V3ProductIDs = {0x2029, 0x1015}`。

### 2.2 接口（同一把键盘会枚举出多个 HID collection）

| 用途 | usage page / usage | 可信度 |
|---|---|---|
| QHW 灯效/厂商控制 | `0xFF80 / 0x0001` | ✅ |
| 标准鼠标（滚轮 + 侧键前进） | `0x0001 / 0x0002` | ✅ |
| Consumer（静音键映射） | `0x000C / 0x0001` | ✅ |
| 键盘（F13–F20 映射） | `0x0001 / 0x0006` | ✅ |
| 迈从 V1 厂商接口 | `0xFF02 / 0x0002` | 🟡 |

选择规则（`HIDController.select`）：

1. 先按 VID/PID/产品名筛出目标键盘；
2. 有线 `0x2029` 与 2.4G `0x1015` 同时在线时**优先有线**（供电、固件会转发侧键厂商事件、不休眠）；
3. 其他 PID 同时存在 → 判定「多把键盘」并报错，不猜；
4. 优先 usagePage ≥ `0xFF00` 的厂商接口，其次看 output report ≥ 20 的接口；
5. 蓝牙接口排除（只支持 USB 线 / 2.4G 接收器）。

---

## 3. QHW 报文

### 3.1 帧格式 ✅

```
[0]     0x4D            report ID
[1]     0x01            version
[2]     0x03            flags
[3]     payloadLength
[4..5]  command         小端
[6]     0x00            bizCode
[7]     sequence        自增，回包必须匹配
[8..]   payload
[last]  checksum        XOR of bytes[2 .. 8+len-1]（不含 report ID、不含校验字节）
```

- 帧长度 = `9 + payload.count`（不是固定 64 字节；官方驱动就是这样发）✅
- HID 写入前会先做一次握手：`[0xAA,0x55,0xAA,0x55,0xAA,0x55]`，然后 drain 32 次 ✅
- 每条命令之间至少 **70ms**，连续写会被固件丢掉 ✅

### 3.2 命令表 ✅（G87 V3）

| 命令 | 十进制 | 作用 |
|---|---|---|
| `0x0022` | 34 | 占用广播（occupy mark），声明本机控制键盘 5 秒 |
| `0x0200` | 512 | getLightEffectParams：**打开灯效槽**，771 之前必须先发 |
| `0x0205` | 517 | getProfileConfig：读 profile 配置（含 sideRGBMode 等） |
| `0x0302` | 770 | setLightEffectMode：**真正点亮灯条**，缺这帧只存颜色不亮 |
| `0x0303` | 771 | setLightEffectParams：写颜色/亮度/速度/方向 |
| `0x030B` | 779 | setProfileConfig：写回 profile（含 side 灯使能位） |
| `0x030F` | 783 | 设置滚轮模式：0=音量 / 1=亮度 / 2=滚轮 |

### 3.3 灯效写入顺序 ✅

```
512 (open slot, payload [configIndex, effectMode, 1])
771 ([configIndex, effectMode, enabled, lightness, speed, colorIndex, direction, r,g,b])
770 ([profileIndex=0, bandIndex=2, effectMode])   ← 必须
779 (可选：有 profile 快照时回写 sideRGBMode / side 使能位)
```

- `configIndex = (profileIndex & 0x1F) | (bandIndex << 5)`
- G87 V3 的箭头灯条是 **side band，bandIndex = 2**
- 灯珠数 **12**；主键区背光从不写
- `colorIndex = 9` 自定义 RGB；`8` 随机/彩虹
- 灯条会自己熄灭（固件事件、2.4G 休眠、占用刷新），需要每 3 秒重写一次

### 3.4 固件灯效模式 ✅

| 值 | 效果 | 由谁渲染 |
|---|---|---|
| 3 | 常亮 solid | 固件（写一次颜色） |
| 1 | 流光 flowing | 固件 |
| 2 | 七彩循环 neon | 固件 |
| 4 | 呼吸 breathing | 固件 |

> 当前 App 的 `breathe`/`progress` 是**应用侧亮度渐变**（50ms 写 771，still 模式），
> 因为要按业务状态精确控亮度；固件模式 4 存在但未用于普通状态。

### 3.5 占用（occupy）帧 ✅

```
payload = [0x00] + 8 字节 browserId + 8 字节 base36(expiry_ms)
每 4 秒发一次（官方驱动 5 秒）
```

没有它时，M HUB 或固件会忽略本机的灯效写入。

### 3.6 旧版协议 🟡

20 字节 report `0x13`，`[1]=0x31 [2]=0x02 [3]=mode [4]=brightness [5..7]=rgb [8]=ledCount`，
`[19]=bytes[0..19] 的累加和`。对应 V1 代键盘，未在本机验证。

---

## 4. 侧键

### 4.1 事件格式

| 形态 | 识别 | 可信度 |
|---|---|---|
| 2.4G 厂商事件 | cmd **1792 (0x0700)**，flags 1，bitmap bit `0x4000`，byte26 = 新滚轮模式 | ✅ |
| 有线 0.19 按钮事件 | cmd **1794 (0x0702)**，`bytes[3]>=2`，`bytes[8]==1 && bytes[9]==1` 为按下 | ✅ |
| M HUB 映射为 Consumer 静音 | page `0x000C`，usage `0x00E2` | ✅ |
| M HUB 映射为 F13–F20 | keyboard 报文里出现 usage `0x68..0x6F` | ✅ |
| M HUB 映射为鼠标前进 | mouse 报文 buttons byte bit `0x10` | ✅ |

### 4.2 滚轮模式与回显 ✅

- 侧键在固件里 = 「切换滚轮模式」，所以没有 HID keycode；
- 模式：`0` 音量 / `1` 亮度 / `2` 滚轮；
- 发 783 把模式设回 2；
- ⚠️ **固件会把本机自己的 783 写入回显成 1792 事件**。必须用 `WheelModeGuard`
  在写入后 0.6 秒内忽略 1792，否则会每 5 秒自动唤起一次；
- ⚠️ 不要周期性写 783（会周期性触发回显）；只在启动、真实侧键事件后写。

### 4.3 滚轮输入 ✅

- 键盘滚轮走**标准鼠标接口**（`0001/0002`）的 5 字节报文；
- **不产生 macOS 滚轮事件** → `CGEventTap` 看不到，必须直读 HID；
- 第 5 字节（index 4）= ±1；硬件去抖 4ms；
- 手势：累积齿数，停手 **220ms** 提交，**整段滑动只切换一档**（方向由总和符号决定）。

---

## 5. 推理等级与桥接

### 5.1 阶梯 ✅

```
Off → Low → High → Max → 智能体团队协作（= 智能体 MAX）
```

- 两端**锁定**，不回绕；
- 团队档由 `agentTeams.setEnabled(agent, true/false)` 控制；
- 所有档位切换应用到「目标会话 + 所有空白草稿会话」，保证新会话页同步。

### 5.2 文件桥 JSON ✅

目录（macOS）：`~/Library/Application Support/HarnessLight/bridge/`

```
heartbeat.json            插件每 2s 写；updated 超过 20s 视为离线
commands/cmd-<uuid>.json   App 写，插件 40ms 轮询
responses/res-<uuid>.json  插件写，App 轮询后删除
status/<session>.json      每会话状态：execution / attention / completion
```

命令：

```json
{"id":"...","cmd":"step","delta":1,"field":"reasoning","sessionId":null,"at":1790000000}
{"id":"...","cmd":"balance","at":1790000000}
{"id":"...","cmd":"diagnose","at":1790000000}
```

响应：`{id, ok, effort, effortName, index, count, error, balance, currency, at}`

### 5.3 默认选择持久化 ✅

- `agentDefaultModel.saveSelection()` 在插件里必然失败（`HMR transactions cannot be nested`）；
- 正确做法：直接原子写 `~/.dsh/profiles/desktop/cordis.patch.yml` 里
  `- id: agent-default-model` 的 `provider/model/reasoningEffort`；
- Loader 会热加载该文件（实测 1–3 秒生效）。

### 5.4 会话定位 ✅

1. App 取 **AX 焦点窗口**标题（不是“第一个窗口”）；
2. 去掉 ` — DeepSeek Harness` 后缀；
3. 空标题/`DeepSeek Harness`/`新会话` → 空白草稿会话；
4. 精确匹配 → 前缀匹配；
5. 匹配失败 → 插件回退「最近活跃会话」，**不要**默认空白页（会把滚轮改到 home 页）。

---

## 5.5 侧键行为（v0.4.0）✅

侧键是**切换键**，不再是单向唤起：

- DSH 在前台且**有可见窗口** → **最小化**（AX `kAXMinimized = true`）；
- 其他情况（在后台、窗口被关成隐藏、完全退出）→ 恢复 / 显示 / 冷启动。

判定必须用 **onScreen 窗口数**，不能用 AX 窗口数：最小化/隐藏的窗口仍在 AX 树里。
最小化后 `frontmost` 可能仍是 DSH，第二次按下会走恢复路径（`activate` 会
`kAXMinimized=false` + `dsh://open`）。

## 6. 余额提醒 ✅

- Host 服务：`ctx.get('deepseekAccount').getBalance({version, locale, timezoneOffsetSeconds})`
- 返回 `{status:'ready', value:[{balance, currency}], bonusWallets:[...]}`；
- 余额 = `value + bonusWallets` 里同币种求和（CNY）；
- 低于阈值（默认 8.8）→ `LightingController.setAlert()` 覆盖层：纯红 `#FF0000`，
  亮度 26%–99% 深呼吸（周期约 2.3s），优先级高于普通状态和预览；
- 每分钟查一次；阈值可在设置里改；「测试」按钮强制显示 8 秒。

---

## 7. 冷启动（四类坑，详见 COLD-START-RULES.md）

1. 单次 `NSWorkspace.openApplication` 可能被静默丢弃 → 0.2s 进程表采样 + 四通道；
2. 进程起来 0.1s 就退出（pid -1 / ghost）→ 稳定存活 1.2s 才算数；
3. 进程出现 ≠ 窗口出现 → 单独追窗口 `[0.25,0.6,1.2,2.2,3.6,5.0]s`，0.6s 假活复查；
4. 单实例锁按**进程**判定（`DSHSingleton.harnessProcesses()`），悬空符号链接要处理。

⚠️ 不要在“进程已出现、窗口还没有”的阶段用 LaunchServices `open/reopen`：
会反复 spawn 新实例抢锁（实测一分钟 16 次）。

---

## 8. 已知型号与差异（换型号先看这张表）

| 型号 | PID | 协议 | 灯条 | 侧键 | 可信度 |
|---|---|---|---|---|---|
| G87 V3 有线 | 0x2029 | QHW | side band 2，12 灯 | 1794 按钮事件 | ✅ |
| G87 V3 2.4G | 0x1015 | QHW | 同上 | 1792 模式事件 | ✅ |
| G98 V3 | 0x2025 | QHW | ❓ band / 灯数 | ❓ | 🟡 |
| K87 V3 | 0x2023 | QHW | ❓ | ❓ | 🟡 |
| G87（V1） | 0x2001 | 旧版 0x13 | ❓ | ❓（无厂商事件） | 🟡 |
| G87 V2 / 2.4G | 0x2004 | 旧版 0x13 | ❓ | ❓ | 🟡 |

**换型号时必须重新确认的项**：接口 usage、side band 索引、灯珠数、profile 字节布局、
侧键事件命令/bitmap、滚轮模式命令语义、是否需要 occupy 帧。

---

## 9. 探针与验证命令

```bash
# 枚举所有 HID 接口（VID/PID/usage/output size）
--probe

# 侧键/厂商事件原始字节（换型号时最重要）
--vendor-dump

# 选择逻辑自检（不改设备）
--vendor-probe

# 冷启动：不按键盘也能复现侧键路径
--launch-test

# 余额
--balance

# 滚轮：模拟一段连续滑动
--wheel-burst 5 20

# 灯效/窗口/AX
--ax-probe  --ax-minimize  --hotkey-test
```

日志：`~/Library/Application Support/HarnessLight/lighting.log`（5000 行）

---

## 10. 移植到 Windows 时

| macOS | Windows |
|---|---|
| IOHIDManager | hidapi / SetupAPI + `WM_INPUT` |
| NSWorkspace | `ShellExecuteEx` + `CreateProcess` |
| AX 窗口标题/窗口数 | `EnumWindows` + `GetWindowText` |
| CGEvent / NSEvent | 低级钩子或直读 HID |
| 进程表 `proc_listpids` | `CreateToolhelp32Snapshot` |

可直接复用：`bridge-plugin/`（纯 Node）、QHW 帧格式、桥接 JSON、档位与余额逻辑、
冷启动四条规则。原 WorkBuddy Windows 包（Python + QHW HID）可作灯效层参考。
