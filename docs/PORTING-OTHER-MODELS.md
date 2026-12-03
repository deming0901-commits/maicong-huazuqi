# 适配其它迈从键盘（G98 V3 / K87 V3 / V1 代）

目标：换型号时按固定顺序确认，不重新逆向。
先读 [`AI-KEY-FACTS.md`](AI-KEY-FACTS.md)，机器可读数据在 [`device-profiles.json`](device-profiles.json)。

## 0. 先判断它属于哪一代

| 现象 | 大概率 |
|---|---|
| VID `0x3837`，接口 usage page `0xFF80` | QHW 代（G87 V3 / G98 V3 / K87 V3） |
| VID `0x41E4`，usage page `0xFF02` | V1 代（G87 / G87 V2） |
| 只有标准键盘接口，没有厂商页 | 不支持灯效，只能做普通键盘 |

```bash
--probe        # 列出 VID/PID/usage/output 大小
--vendor-dump  # 按侧键、拧滚轮，抓原始厂商报文
```

## 1. 确认接口与产品 ID

需要记录的字段（填进 `device-profiles.json`）：

- VID / PID（有线、2.4G 各一个）
- 厂商控制接口：usage page / usage（QHW 是 `0xFF80/1`）
- 鼠标接口：`0x0001/0x0002`（滚轮与「鼠标前进」侧键）
- Consumer：`0x000C/0x0001`（静音键映射）
- 键盘：`0x0001/0x0006`（F13–F20 映射）

然后改 `Sources/HarnessLightCore/HIDController.swift`：

```swift
public static let g87V3ProductIDs: Set<UInt16> = [0x2029, 0x1015]  // 加新型号
public static func isG87V3(_ d: HIDDeviceDescriptor) -> Bool { ... } // 放宽匹配
```

> 注意：同 VID 的迈从鼠标/耳机也会枚举出来，**不要只按 VID 认键盘**；
> 也不要把“多把键盘”误判成同一把——只有已知的「有线+2.4G 成对 PID」才合并。

## 2. 确认灯条属于哪个 band、多少灯珠

QHW 的 `configIndex = (profile & 0x1F) | (band << 5)`，G87 V3 的箭头灯条是 **band 2**。

- 先用 M HUB 把灯条调成一个明显颜色；
- 依次试 `band = 1/2/3` 写 512 → 771 → 770，看哪一组点亮目标灯条；
- 灯珠数用于应用侧动画的分段（G87 V3 = 12）。

改 `MchoseProtocol.swift` 里的 `sideBandIndex` / `lightConfigIndex`，
或在 `device-profiles.json` 里登记，再让代码按型号查表（推荐后者，避免写死）。

## 3. 抓侧键事件

按侧键，`--vendor-dump` 抓报文字节，确认走哪条：

- cmd **1792**：`bytes[2]==1`，bitmap `bytes[8..9]` 含 `0x4000`，`bytes[26]` 是新滚轮模式；
- cmd **1794**：`bytes[8]==1 && bytes[9]==1` 为按下；
- 都没有 → 该型号侧键不发厂商事件，改用 M HUB 映射：
  - 映射「鼠标前进」→ 读鼠标接口 bit `0x10`；
  - 映射 F13–F20 → 读键盘 usage `0x68..0x6F`；
  - 映射静音 → Consumer `0x00E2`（App 会还原静音状态）。

新格式要加进 `KeyboardMonitor.swift` 的 `VendorEvent`，并在 `SelfTest` 里加解析用例。

## 4. 确认滚轮模式命令（783）

- 侧键若会切换音量/亮度/滚轮，说明 783 语义相同，继续用 `forceWheelMode(2)`；
- 若固件回显 1792（写 783 后立刻收到 1792），必须保留 `WheelModeGuard` 的 0.6s 抑制；
- 若写 783 会让灯条熄灭，记得写完后 `reassertLight()`。

## 5. 确认灯效写入顺序

QHW 固定顺序：`512 → 771 → 770`（可选 `779`）。

- 512 是「打开灯效槽」，缺了 771 会被静默丢弃；
- 770 才真正点亮，缺了只存颜色不亮；
- 779 只有在有 profile 快照时才安全（不同型号 profile 字节布局可能不同，
  **不要照搬 G87 V3 的字节索引**，先 `517` 读回再改对应位）。

不同型号的 profile 布局不同 → 把 `sideRGBMode` / `side` 使能位的位置做成
「型号 → 偏移/掩码」表，不要硬编码。

## 6. 电源与链路

- 有线与 2.4G 同时在线：优先有线（侧键事件稳定、不休眠）；
- 2.4G 空闲会休眠，唤醒后灯效可能丢 → 已用 3 秒保活重写；
- 蓝牙：当前不支持（接口与协议都不同）。

## 7. 验证清单

- [ ] `--probe` 能看到目标键盘的厂商接口
- [ ] `--vendor-dump` 能抓到侧键（或确认改用 Consumer/F13/鼠标前进）
- [ ] 512→771→770 能点亮目标灯条
- [ ] 灯条在 3 秒保活后仍亮
- [ ] 滚轮能切推理等级（`--wheel-burst`），且整段滑动只走一档
- [ ] 侧键能唤起 DSH；完全退出后冷启动正常（见 COLD-START-RULES）
- [ ] 余额低于阈值时红色呼吸（`--balance` + 设置阈值）
- [ ] `SelfTest` 全绿；新解析/新型号补了用例

## 8. 不要做的事

- 不要按 VID 认键盘（鼠标/耳机同 VID）；
- 不要周期性写 783（会周期性回显 1792，造成自动唤起）；
- 不要在无窗口期用 LaunchServices `open/reopen`（会 spawn 抢锁）；
- 不要把 G87 V3 的 profile 字节偏移直接套到别的型号；
- 不要假设所有型号的侧键都发厂商事件。
