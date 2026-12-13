# 迈从滑祖器 · Harness Light

> 把 **DeepSeek Harness** 的运行状态映射到 **迈从（MCHOSE）G87 V3 的 RGB 侧灯条**与**菜单栏圆点**，
> 并把键盘的**滚轮**变成推理等级切换器、**侧键**变成 DeepSeek Harness 的唤起/最小化键。

macOS 13+ · SwiftPM · 无需 Xcode

---

## 功能

### 灯条（键盘方向键上方 12 颗灯珠）

| 状态 | 灯条 | 菜单栏圆点 |
|---|---|---|
| 执行中 | 蓝色流光 `#008CFF` | 蓝色，缓慢呼吸（2.4s） |
| 等待回应 | 琥珀呼吸 `#FFFE00` | 琥珀色，紧凑呼吸（1.0s） |
| 刚完成 | 绿色呼吸 `#00FF00` | 绿色，常亮 |
| 空闲 | 键盘自带流光 | 灰色，常亮 |

- 多会话按 `attention > execution > completion` 聚合
- **完成保持**：绿色一直亮到你回到 Harness 里点击/打字/滚动，才回到空闲
- 颜色、亮度、效果、速度、完成保持时长都可在设置里改

### 滚轮：切换推理等级

`Off → Low → High → Max → 智能体团队协作`

- 从左到右**完整滑动一次 = 切换一档**，两端锁定不回绕
- 最后一档会调用 DSH 的 `agentTeams.setEnabled` 开启团队协作，离开自动关闭
- 仅在 DeepSeek Harness 在前台时生效，避免在别的应用里误改
- 可在设置里改为按「模型」逐级切换

### 侧键：唤起 / 最小化

- Harness 在前台 → **最小化**
- 在后台 / 窗口被关成隐藏 → **拉回前台**
- 已完全退出 → **冷启动**（多通道重试，20 秒窗口）

支持四种映射：鼠标前进键、厂商事件 `1792`、有线按钮事件 `1794`、以及固件通过 `783` 回报的滚轮模式变化。

### 其他

- **余额提醒**：账号余额低于阈值（默认 8.8 元）时灯条红色呼吸
- **官方模式**：一键把灯条 / 滚轮 / 侧键交还 M HUB 与键盘自身设置
- **开机自启**：默认开启，可在设置里关闭
- 灯光测试、诊断报告、中英文界面

---

## 安装

### 一键安装包（推荐）

下载 `迈从滑祖器 安装包.dmg` → 双击里面的 `.pkg` → 输入管理员密码。

安装器会自动：

1. 把 App 装到 `/Applications`
2. 把桥接插件装进当前用户的 DeepSeek Harness（保留你已有的插件和皮肤）
3. 去掉下载隔离标记（本应用为本地签名，未做 Apple 公证）

> 首次打开若被 Gatekeeper 拦住：右键安装包 → **打开**，或到「系统设置 → 隐私与安全性」点「仍要打开」。

### 首次设置

1. 打开 App，按提示授予**辅助功能**与**输入监控**，然后重启一次 App
2. 在 **M HUB** 里把侧键映射为「鼠标前进」，保存到设备
3. 完全退出 DeepSeek Harness（⌘Q）再打开，让它加载桥接插件
4. 回到 App 设置页，应显示「**DSH 桥接在线**」

### 从源码构建

```bash
swift build -c release --disable-sandbox
./tools/build-app.sh          # dist/迈从滑祖器.app
./tools/build-pkg.sh          # dist/迈从滑祖器 安装包.pkg
./tools/build-release.sh      # 含安装包 + 说明书的 DMG
./.build/release/SelfTest     # 自检
```

---

## 兼容性

| 型号 | PID（有线 / 2.4G） | 状态 |
|---|---|---|
| MCHOSE G87 V3 | `0x2029` / `0x1015` | ✅ 已验证 |
| G98 V3 | `0x2025` | 🟡 同协议族，未实测 |
| K87 V3 | `0x2023` | 🟡 同协议族，未实测 |
| G87 / G87 V2 | `0x2001` / `0x2004` | 🟡 旧版协议，未实测 |

- 支持 USB 有线与 2.4G 接收器，**不支持蓝牙**
- 两者同时在线时优先有线
- 换型号请读 [`docs/PORTING-OTHER-MODELS.md`](docs/PORTING-OTHER-MODELS.md)

---

## 项目结构

```
Sources/HarnessLight/          菜单栏 App（UI、事件处理、CLI）
Sources/HarnessLightCore/      QHW 协议、HID、灯效引擎、冷启动、桥接
Sources/SelfTest/              自检（含冷启动/灯效/手势的回归断言）
bridge-plugin/                 DeepSeek Harness Host 插件（纯 Node）
tools/                         构建脚本、图标生成、WebHID 调试台
docs/                          关键资料（见下）
```

### 关键文档

| 文件 | 内容 |
|---|---|
| [`docs/AI-KEY-FACTS.md`](docs/AI-KEY-FACTS.md) | 协议、HID 接口、侧键、灯效、桥接、余额的结构化事实（带可信度标记） |
| [`docs/device-profiles.json`](docs/device-profiles.json) | 机器可读的型号 / 命令 / 接口表 |
| [`docs/PORTING-KIT.md`](docs/PORTING-KIT.md) | **换任意键盘的移植套件（给 AI 读）**：硬件契约、适配点、步骤、验收、陷阱 |
| [`docs/hardware-contract.json`](docs/hardware-contract.json) | 机器可读的硬件契约（能力、接口、命令、代码位置、陷阱） |
| [`docs/porting/AdapterSkeleton.swift`](docs/porting/AdapterSkeleton.swift) | 填空式适配层骨架 |
| [`docs/PORTING-OTHER-MODELS.md`](docs/PORTING-OTHER-MODELS.md) | 适配其它迈从型号的步骤与验证清单 |
| [`docs/COLD-START-RULES.md`](docs/COLD-START-RULES.md) | 侧键冷启动的四条硬规则（踩过的坑） |
| [`docs/使用说明书.md`](docs/使用说明书.md) | 面向使用者的说明书 |
| [`tools/hid-desk/`](tools/hid-desk/) | WebHID 调试台：浏览器里直接看灯光/滚轮/侧键报文 |

---

## 技术要点

- **QHW 协议**：`reportId 0x4D`，命令在 byte 4–5（小端），XOR 校验
- **灯效写入顺序**：`512`（开槽）→ `771`（写参数）→ `770`（点亮）→ `779`（回写配置）
- **占用广播**：每 4 秒发一次 `0x0022`，否则固件会忽略本机的灯效写入
- **侧键**：固件把它接成「切换滚轮模式」，没有 HID keycode；写完模式要回写 `783 = 2`，
  且要忽略固件把这次写入回显成的事件，否则会周期性自动唤起
- **冷启动**：进程表轮询 + 四通道重试 + 稳定存活判定（详见 COLD-START-RULES）

---

## 隐私

本应用只在本机工作，不联网上传任何内容。状态记录仅包含会话 ID、状态与模型标识，
**不包含对话内容**，保存在：

```
~/Library/Application Support/HarnessLight/
```

---

## 致谢

- 键盘协议与灯效引擎源自 **WorkBuddy Light**
- 皮肤联动参考 **滑动变祖（@leon___/dsh-client-liang-intensity-skin）**

## License

MIT，见 [LICENSE](LICENSE)。
