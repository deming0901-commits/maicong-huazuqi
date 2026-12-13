# 移植套件 · 换一把键盘（AI 阅读版）

> **给 AI 的指令**：你的任务是把本工程改成支持另一把键盘。请**先读完本文档**，
> 再按第 4 节的顺序替换第 3 节点名的文件/函数。**第 5 节是硬件无关层，不要动。**
> 每一步都有"验收标准"，不满足不要进入下一步。

---

## 1. 这套代码在做什么

```
┌─────────────────────────────────────────────────────────────┐
│  DeepSeek Harness（Electron，外部进程）                        │
└───────────────▲───────────────────────────┬─────────────────┘
                │ 文件桥 JSON                │ 状态事件
                │ ~/Library/.../bridge/      │
┌───────────────┴───────────────────────────▼─────────────────┐
│  bridge-plugin/  （纯 Node，跑在 DSH 里，硬件无关）             │
└───────────────▲─────────────────────────────────────────────┘
                │ heartbeat.json / commands / responses
┌───────────────┴─────────────────────────────────────────────┐
│  菜单栏 App（Swift）                                          │
│  ┌──────────────────────┐   ┌────────────────────────────┐  │
│  │ 硬件无关层（不要动）    │   │ 硬件适配层（你要改这里）      │  │
│  │ StatusStore          │   │ HIDController  ← 发现/传输   │  │
│  │ AppState             │   │ MchoseProtocol ← 报文格式    │  │
│  │ ModelSwitcher        │   │ KeyboardMonitor← 输入解析    │  │
│  │ HarnessApp           │   │ LightingController← 灯效写入 │  │
│  │ Views / StatusIcon   │   │ Model.swift 的常量           │  │
│  └──────────────────────┘   └────────────────────────────┘  │
└───────────────▲─────────────────────────────────────────────┘
                │ HID（IOHIDManager）
         ┌──────┴──────┐
         │   键盘       │
         └─────────────┘
```

**核心思想**：应用层的输入是一个 `AggregateState`（执行中/等待回应/完成/空闲），
输出是 `KeyboardEvent`（滚轮/侧键）。适配层只负责把这两者翻译成具体键盘的报文。
**只要保持这两个类型的语义不变，上层一行都不用改。**

---

## 2. 硬件契约（换键盘必须满足的能力）

新键盘至少要提供下表中的能力。缺哪一项就按"降级策略"处理。

| # | 能力 | 必需 | 缺失时的降级 |
|---|---|---|---|
| C1 | 能枚举到设备（VID/PID 可识别） | ✅ | 无法工作 |
| C2 | 能向设备写入报文 | ✅ | 只能做按键，无灯效 |
| C3 | 能读取设备的上行报文 | ⚠️ | 只能做灯效，滚轮/侧键失效 |
| C4 | 灯效：能设置颜色+亮度 | 推荐 | 关闭灯效，仅保留按键功能 |
| C5 | 滚轮：能读到滚动增量 | 推荐 | 关闭滚轮切等级 |
| C6 | 侧键：能读到某个按下事件 | 推荐 | 用全局快捷键 ⌃⌥⇧D 代替 |
| C7 | 有"模式"概念（如滚轮模式） | 视型号 | 跳过 `forceWheelMode` |

### 契约的代码化形式

```swift
// 输出侧：应用想要的一帧画面（硬件无关）
public struct LightBarState {
    var on: Bool
    var color: SignalColor        // r/g/b 0...255
    var brightness: Int           // 0...100
    var pattern: SignalPattern    // steady / slowFlash
    var effectMode: UInt8         // 3=常亮；1=流光；2=七彩；4=呼吸
    var speed: UInt8; var direction: UInt8; var colorIndex: UInt8
    let ledCount: Int = 12        // ← 换键盘时改这里
}

// 输入侧：应用想收到的事件（硬件无关）
public enum KeyboardEvent {
    case wheel(delta: Int)              // +1 上滚 / -1 下滚
    case sideKey(wheelMode: UInt8)      // 侧键按下，0xFF 表示"无模式信息"
    case summon(previousMuted: Bool?)   // 被映射成多媒体键的侧键
    case sideKeyLongPress               // 长按（本项目最终未启用）
}
```

---

## 3. 你必须替换/新增的东西（按文件）

### 3.1 设备发现与选择 — `Sources/HarnessLightCore/HIDController.swift`

| 位置 | 现在是什么 | 你要做什么 |
|---|---|---|
| `vendorIDs` (L27) | `[0x3837, 0x41e4, 0x3554]` | 换成新键盘的 VID |
| `g87V3ProductIDs` (L30) | `{0x2029, 0x1015}` | 换成新键盘的 PID |
| `isG87V3(_:)` (L171) | 按产品名/VID+PID 判定 | 改成你的判定逻辑 |
| `select(_:)` (L123) | 多设备时的优先级 | 保留结构，改优先级规则（有线优先等） |
| `discover()` (L54) | IOHID 枚举 | **一般不用改**，改上面的常量即可 |

**验收**：`--probe` 能列出新键盘，且 `select` 选中预期接口。

> ⚠️ **不要只按 VID 认设备**。同一厂商的鼠标/耳机常共享 VID。
> 一定要叠加 PID、产品名字符串或 usage page 做二次过滤。

### 3.2 报文格式 — `Sources/HarnessLightCore/MchoseProtocol.swift`

这是**唯一**与协议强绑定的文件。整体替换成新键盘的协议实现。

| 位置 | 作用 | 说明 |
|---|---|---|
| `QHW` 枚举 (L66) | 所有命令号与常量 | 换成新协议的命令表 |
| `qhwFrame(command:payload:sequence:)` (L128) | 组帧 | 长度、校验、字节序都不同 |
| `qhwChecksum` | XOR 校验 | 换算法 |
| `sideBarReports(state:profileBytes:sequence:)` (L188) | 一次灯效写入的完整帧序列 | 见下方"写入顺序" |
| `occupyFrame` | 占用广播 | 新键盘可能不需要 |
| `legacyReport` | 旧版 20 字节帧 | 可删 |

**验收**：用 `--vendor-dump` 观察，写入后设备有应答，灯真的变化。

> ⚠️ **写入顺序通常是关键**。本项目顺序是
> `512（开槽）→ 771（写参数）→ 770（点亮）→ 779（回写配置）`。
> 少任何一帧都可能"颜色写进去了但不亮"或"完全不生效"。
> **新键盘的顺序必须实测，不要照抄。**

### 3.3 输入解析 — `Sources/HarnessLightCore/KeyboardMonitor.swift`

| 函数 | 作用 | 你要做什么 |
|---|---|---|
| `start()` (L112) | 注册 IOHIDManager 匹配 | 改成匹配新键盘的接口 |
| `handleWheelReport(_:from:)` (L212) | 鼠标接口上的滚轮/按钮 | 按新键盘的报文布局解析 |
| `handleVendor(_:)` (L433) | 厂商接口上行事件 | 换成新协议的事件解析 |
| `VendorEvent` 结构 | 侧键事件的判定 | 按实测的 bitmap/命令号重写 |
| `handleConsumerReport` | 多媒体键 | 若新键盘侧键映射成媒体键则用这条 |

**关键点**：滚轮和侧键可能出现在**完全不同的接口**上（本项目滚轮在标准鼠标接口
`0x0001/0x0002`，侧键在厂商接口 `0xFF80/0x0001`）。先用 `--vendor-dump` 分清。

**验收**：按侧键出现 `side key pressed`，滚轮出现 `wheel ±1`。

### 3.4 灯效写入 — `Sources/HarnessLightCore/LightingController.swift`

| 位置 | 作用 | 改不改 |
|---|---|---|
| `refreshConnection()` (L104) | 连上后握手/写模式 | 可能要改握手 |
| `reports(for:...)` (L483) | 生成一帧的帧序列 | 调用你的协议实现 |
| `writeAnimationFrame(_:)` | 逐帧写（呼吸/进度） | 一般不改 |
| `startOccupyHeartbeat()` (L145) | 每 4 秒占用广播 | 新键盘不需要就删 |
| `forceWheelMode(_:)` (L132) | 回写滚轮模式 | 新键盘无此概念就删 |

**必须保留的两个节拍**（否则灯会自己灭掉）：

1. **灯效保活**：固件动画（流光/呼吸）每 3 秒重写一次
2. **空闲重写**：状态没变化时每 10 秒重写一次（`AppState.reassertLight`）

### 3.5 常量与默认值 — `Sources/HarnessLightCore/Model.swift`

- `LightBarState.ledCount` = 12 → 新键盘的灯珠数
- `Preferences.init()` 里的默认配色/效果
- `SignalEffect.firmwareMode` → 新固件支持哪些效果

---

## 4. 移植步骤（严格按顺序）

```
第 0 步  记录现状
        └─ 用 --probe / --vendor-dump / WebHID 调试台 抓一遍原始报文
           产出：接口清单（usagePage/usage）、命令号、payload 布局

第 1 步  设备能认出来
        └─ 改 3.1 的常量和判定
           验收：--probe 显示 "opened <你的键盘>"，select 成功

第 2 步  灯能亮
        └─ 重写 3.2 的协议 + 3.4 的 reports(for:)
           验收：--demo execution 5 键盘亮蓝色流光

第 3 步  灯能自己保持
        └─ 确认保活节拍（3 秒/10 秒）有效
           验收：静置 1 分钟，灯不灭

第 4 步  侧键能读
        └─ 改 3.3 的 handleVendor / VendorEvent
           验收：按侧键，日志出现 side key pressed

第 5 步  滚轮能读
        └─ 改 3.3 的 handleWheelReport
           验收：滚轮出现 wheel +1/-1

第 6 步  跑自检
        └─ .build/release/SelfTest
           验收：ALL CHECKS PASSED（若断言绑定了旧协议，改成新协议的断言）
```

---

## 5. 不要改动的层（硬件无关）

| 文件 | 职责 |
|---|---|
| `StatusStore.swift` | 聚合状态记录，`attention > execution > completion` 优先级 |
| `Bridge.swift` | 与 DSH 插件的文件桥 JSON 协议 |
| `ModelSwitcher.swift` | 滚轮手势 → 一档、会话定位 |
| `HarnessApp.swift` | DSH 的启动/唤起/最小化（纯 macOS，与键盘无关） |
| `DSHSingleton.swift` | DSH 单实例锁处理 |
| `UserActivity.swift` | "完成后保持绿色直到用户操作" |
| `Views.swift` / `StatusIcon.swift` | 界面与菜单栏圆点 |
| `bridge-plugin/index.js` | DSH 侧插件，**跨键盘复用** |

这层的验证方式是 `SelfTest`：它断言的是"状态聚合、冷启动、手势时序"等逻辑，
与具体键盘无关。移植时这些断言应保持通过。

---

## 6. 排障工具（移植必备）

| 工具 | 用途 |
|---|---|
| `--probe` | 列出所有 HID 接口（VID/PID/usagePage/usage/outSize） |
| `--vendor-dump` | 打印所有接口的原始上行报文（最重要） |
| `--vendor-probe` | 只走选择逻辑，不写设备 |
| `tools/hid-desk/` | **WebHID 网页调试台**：浏览器里实时看报文并自动解码 |
| `--demo <kind> <秒>` | 让运行中的 App 演示某个灯效 |
| `--balance` / `--side-log` / `--toggle-test` | 单项功能验证 |
| `SelfTest` | 回归断言 |

日志：`~/Library/Application Support/HarnessLight/lighting.log`
（注意：**每次启动会重置**，重启后历史清空）

---

## 7. 已知陷阱（都是踩过的）

1. **一个物理按键可能同时产生多种报文**：本项目侧键在原生映射下发 `783`（滚轮模式变化），
   在鼠标映射下发 `0x10` 按钮位，在早期固件下发 `1792`。**不要只认一种**。
2. **自己的写入会被回显**：写"模式"命令后，设备可能把这次写入当成一条"按键事件"回传。
   必须加时间窗（本项目 0.25 秒）忽略自己的回显，否则会周期性自动触发。
3. **半数的状态切换会落在"默认值"上**：若用"值 ≠ 默认值"来判定按键，
   当切换正好落回默认值时就会漏掉——**本项目因此每两次按键失效一次**。
   正确做法：**除了自己的回显，任何状态变化都算一次事件**。
4. **"进程出现"≠"窗口出现"**（这条属于 DSH 唤起，与键盘无关但要保留）。
5. **灯会自己灭**：固件事件、无线休眠、占用刷新都会清掉自定义灯效，必须周期性重写。
6. **不要按 VID 认设备**：同厂商的鼠标/耳机常共享 VID。
7. **profile 字节布局因型号而异**：本项目 `779` 帧里改的字节索引**不能**套用到别的型号。

---

## 8. 接口速查（Swift 签名）

```swift
// 传输层：新键盘只需实现这 4 个方法
public protocol MchoseReportTransport: AnyObject {
    func send(_ report: [UInt8]) throws
    func receive(timeout: TimeInterval) throws -> [UInt8]?
    func request(command: UInt16, payload: [UInt8], sequence: UInt8, timeout: TimeInterval) -> [UInt8]?
    var onInputReport: (([UInt8]) -> Void)? { get set }
}

// 应用 → 键盘
extension LightingController {
    func refreshConnection() -> Result<HIDDeviceDescriptor, DeviceSelectionError>
    func apply(_ state: AggregateState, preferences: Preferences, flashLit: Bool) -> LightingOutcome
    func preview(_ state: AggregateState)
    func setAlert(_ state: AggregateState?)
    func forceWheelMode(_ mode: UInt8 = 2) -> Bool
}

// 键盘 → 应用
extension KeyboardMonitor {
    var onEvent: ((KeyboardEvent) -> Void)? { get set }
    var onDiagnostic: ((String) -> Void)? { get set }
    var onWheelModeDrift: (() -> Void)? { get set }
    func start()
    func stop()
}
```

---

## 9. 交付检查表

移植完成后逐项确认：

- [ ] `--probe` 能识别新键盘，`select` 选中正确接口
- [ ] `--demo execution 5` 灯条亮蓝色（或你定义的"执行中"）
- [ ] 静置 1 分钟灯不灭
- [ ] 按侧键 → `side key pressed`，且能唤起 DSH
- [ ] 再按一次 → 最小化
- [ ] 滚轮 → `wheel +1/-1`，能切推理等级
- [ ] 滚轮不会变成音量/亮度模式（若有该概念）
- [ ] 上述按键操作**不产生**周期性的自动唤起
- [ ] 余额低于阈值时红灯呼吸
- [ ] `SelfTest` 全绿
- [ ] `docs/hardware-contract.json` 已更新为新键盘的数值
