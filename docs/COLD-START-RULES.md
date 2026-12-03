# 硬规则：侧键冷启动（不可回退）

这份文件记录已经踩过、也已经修好的坑。**任何一次改动都必须先读完它。**
`./.build/release/SelfTest` 里有对应的结构断言，破坏其中任何一条，自检就会失败。

## 背景

侧键（M HUB 映射「鼠标前进」/ 1792 / 1794 / F13–F20 / 静音键）在 **DSH 完全退出**时
要把它冷启动起来。这条链路踩过四类坑，每一类单独出现时的表现都是
「按了侧键，图标跳一下，什么也没发生」。

## 四条硬规则

### 1. 不能只发一次启动请求

对后台附件型 App（`LSUIElement`），`NSWorkspace.openApplication` 可能被**静默丢弃**：
没有 error、没有 completion、没有进程。

- 必须**轮询进程表**（`proc_listpids`，0.2 秒一次）来判断「是否起来了」；
- 必须准备**四条通道**：`NSWorkspace` → `open -n -b` → `open -n -a` → 直接执行二进制；
  - 每 0.9 秒换一条；8 次 / 20 秒上限。

### 2. 「进程出现」≠「启动成功」

实测：Electron 会出现 **pid -1** 的 completion，进程起来后**约 0.1 秒就退出**（exit 0，
无崩溃报告）。原因通常是请求被转交给了**仍在退出的旧实例**，或者撞上 profile 单实例锁。

- 进程必须**持续存活 1.2 秒**才算真的启动；
- `pid -1` → **立刻换通道重试**，不要干等；
- 已记录 `vanished`（起来又没了）→ 清理残留的 `SingletonLock` 再试；
- ⚠️ **不要**在「进程已出现、窗口还没有」的阶段调用 LaunchServices `open`/`reopen`：
  那会让 launchd 反复 spawn 新实例（实测一分钟 16 次），互相抢单实例锁，
  真正那个被拖慢甚至顶掉。要引导窗口就用 `dsh://open`（DSH 的 open-url 处理器
  会调用 `window.show()`）。

### 3. 冷启动要等得起，但窗口期要单独算

实测：进程 0.1–0.2 秒注册，但窗口要 **8–10 秒**才出现。

- 启动判定上限 **20 秒**（旧的 8 秒会放弃还在起来的实例）；
- 进程稳定后单独追窗口：`[0.25, 0.6, 1.2, 2.2, 3.6, 5.0]` 秒六轮；
- 前台判定后 **0.6 秒复查**：刚退出的 App 会在约 0.1 秒内仍报 「frontmost」。

### 4. 单实例锁要按「进程」而不是「文件」清

`SingletonLock` 可能已经消失，但残留的 DSH 主进程或它的 Host 子进程还占着
Electron 的 `SingletonSocket`；符号链接也可能是**悬空**的。

- 判定「还有没有实例」用 `DSHSingleton.harnessProcesses()`（枚举进程表）；
- `cleanStaleLock()` 返回 `Bool` 并处理**悬空符号链接**；
- 只在**没有任何存活实例**时清理，绝不打断正常启动中的实例。

## 相关代码

| 文件 | 作用 |
|---|---|
| `Sources/HarnessLightCore/HarnessApp.swift` | `LaunchAttempt` 状态机、四通道、进程表采样、窗口期 |
| `Sources/HarnessLightCore/DSHSingleton.swift` | 单实例锁 / 进程枚举 / 悬空链接处理 |
| `Sources/HarnessLight/main.swift` | `--launch-test`（无参自追踪，复现侧键路径） |

## 自检守卫

`Sources/SelfTest/main.swift` 里「Cold-start regression guards」一节会读源码断言：

- 轮询 0.2s、稳定存活 1.2s、上限 20s、四通道、`pid -1` 换通道、ghost 清单例锁、
  按进程表等待、`cleanStaleLock` 返回 `Bool`、悬空链接处理。

改这些参数时**同步改断言**是允许的；让断言变红而不管，才是真正的回退。

## 验证方法

```bash
# 1) 完全退出 DSH 后，用 CLI 复现侧键路径（不需要真按键盘）
killall 'DeepSeek Harness'
/Applications/迈从滑祖器.app/Contents/MacOS/HarnessLight --launch-test

# 2) 真按键：⌘Q 退出 DSH，按一次侧键；日志里应看到
#    冷启动 → 进程已出现(pid) → 窗口已出现 → 已在前台
grep "side key" ~/Library/Application\ Support/HarnessLight/lighting.log | tail -20
```
