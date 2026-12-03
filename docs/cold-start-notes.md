# 侧键冷启动唤起 DeepSeek Harness —— 故障修复说明

> 范围：只讲**侧键在目标 App 未运行时把它拉起来**这一条链路。灯效、滚轮、模型弹层不在本文范围内，但相关文件在同一份交接包里。
>
> 结论先说：冷启动失败不是"事件没送到"，而是**启动请求只发了一次、且没有做任何校验**——后台附件型 App 的 `NSWorkspace.openApplication` 可能被静默丢弃，Electron 又存在"进程出现 ≠ 窗口出现"的时间差，两者叠加后按下侧键就是"什么都没发生"。

---

## 1. 现象

| 场景 | 修复前 | 修复后 |
|---|---|---|
| Harness **已运行** | 正常，1 帧内到前台 | 正常（不变） |
| Harness **未运行**（冷启动） | 按 Side Key 无任何反应：无进程、无窗口、无报错、无日志后续 | 0.4s 内启动并到前台；极端情况（首通道被丢）1.9s 内由备用通道补上 |

环境：

- macOS 14（arm64）
- 唤起方：后台附件型菜单栏 App（`LSUIElement`，无窗口、无 Dock 图标）
- 目标：DeepSeek Harness 0.2.2-rc.5（Electron，`.app` 在 `/Applications`，bundle id `com.deepseek.dsh`）
- 触发：MCHOSE G87 V3 侧键（固件把它接成"切换滚轮模式"，只发一条 ff80 私有事件 `1792 EVENT_MANUAL_REPORT`，没有 HID keycode）

## 2. 先排除掉的原因

| 怀疑点 | 判定 | 结论 |
|---|---|---|
| 侧键事件没收到 | Harness 运行时同一路径能唤起 | 排除：HID 解析、`SharedVendorDevice` 单句柄、权限都正常 |
| 输入监控 / 辅助功能权限 | 灯效写入与 AX 读取均正常；`accessibility = granted` | 排除 |
| 目标没装 / 路径错 | `urlForApplication` 能返回 `/Applications/DeepSeek Harness.app` | 排除（但见 R3：这个查询会过期） |
| 唤起代码抛错 | 日志里没有任何 error，`openApplication` 的 completion 也没被调用到"已启动" | **问题就在这里：请求根本没落地** |

## 3. 定位过程（三条硬证据）

**证据 A：只发一次请求，之后无人跟踪。**
旧实现的冷启动分支是：

```swift
guard let running = app.running else { launch(app, log: log); return }

private static func launch(...) {
NSWorkspace.shared.openApplication(at: url, configuration: c) { running, error in
    log(error == nil ? "已启动 (pid ...)" : "启动失败 ...")   // 打完日志就结束
}
}
```

请求发出后**既不轮询进程、也不重试、也不引导前台**。请求被丢时 completion 可能根本不回调，日志上就是彻底空白——和用户看到的"没反应"完全一致。

**证据 B：Electron 的时间线远比 0.35s 长。**
实测（`NSWorkspace.openApplication` 成功后轮询）：

| 事件 | 耗时 |
|---|---|
| 主进程出现在 `runningApplications` | **0.12 ~ 0.23s** |
| 主窗口可交互 / 真正到前台 | 0.5 ~ 数秒（首次启动更久，含 pnpm runtime 引导） |

旧代码在 0.35s 处只判断一次"是否在前台"，对 Electron 来说等于在窗口存在之前就下了结论。

**证据 C：`urlForApplication` 返回 nil 被当成"没安装"。**
旧逻辑：

```swift
guard app.url != nil || app.running != nil else {
// 直接回退到备选 App（WorkBuddy）
}
```

长驻进程的 LaunchServices 缓存会过期（目标被移动、更新、重装过），此时 `url` 为 nil 但 App 明明在。表现出来就是：侧键把**另一个 App** 拉到前台，或者用户感觉"打开了错的窗口"。实测该查询在长驻进程里确实会返回 nil，而同一时刻 `/usr/bin/open -b com.deepseek.dsh` 能正常启动。

**证据 D（附带发现）：退出瞬间的目标 App 是"假活"的。**
`killall` 发出后立刻查询：`running == true`、`isTerminated == false`、`isFrontmost == true`，`activate()` 还返回 `true`。旧代码因此报"已在前台"然后收工，而进程 100ms 后消失——用户看到的就是"按了没反应"。

## 4. 根因

| # | 根因 | 后果 |
|---|---|---|
| R1 | 冷启动只发一次 `openApplication`，没有备用通道 | 请求被静默丢弃时彻底无动作 |
| R2 | 启动后只做一次 0.35s 的"是否前台"判定 | Electron 窗口还没出现，判定必然为假；且之后不再重试 |
| R3 | `url == nil` 直接判定"未安装"并回退到别的 App | 缓存过期时打开错误的 App / 行为不可预测 |
| R4 | 把"刚退出"的 `NSRunningApplication` 当成活目标 | 上报成功、实际什么都没发生 |

四条各自都能造出"按下没反应"，实测它们在同一台机器上**同时**成立。

## 5. 修复设计

一句话：**把"发一次请求"改成"发请求 → 盯进程 → 抢前台"的闭环，并且每一环都有独立的兜底通道。**

```
按键
 └─ activate(app)
     ├─ 进程在跑? ── 是 → bringForward()（多轮抢前台，最多 6 次 / ~8s）
     └─ 否 → coldStart()
              ├─ 已有在飞启动? → 只等待，不再发第二次
              └─ 通道 1: NSWorkspace.openApplication(activates: true)
                  └─ 每 0.35s 轮询进程（上限 8s）
                      ├─ attempt 5  (≈1.75s 仍无进程) → 通道 2: /usr/bin/open -b <bundleID>
                      ├─ attempt 15 (≈5.25s 仍无进程) → 通道 3: /usr/bin/open -a <path>
                      └─ 进程出现 → bringForward()
                          ├─ 前台? → 0.6s 后确认一次（防"假活"），活着就结束
                          └─ 不在前台 → unhide + activate + AXRaise
                                        └─ AX 提不动窗口（Electron 无窗口）→ 隔轮 LaunchServices reopen 聚焦主窗口
```

关键参数（都是实测调出来的，不是拍脑袋）：

| 参数 | 值 | 依据 |
|---|---|---|
| 轮询间隔 | 0.35s | 通道 1 成功时 0.12~0.23s 就有进程，0.35s 足够快也不烧 CPU |
| 通道 2 触发点 | ≈1.75s | 通道 1 若被丢弃，1.75s 内一定无进程；正常路径不会触发，避免"两次启动" |
| 通道 3 触发点 | ≈5.25s | 覆盖"bundle id 能解析但启动失败"的残余情况 |
| 启动上限 | 8s | Electron 首次启动 3~6s；超过 8s 基本可判失败 |
| 前台引导轮次 | 6 次，间隔 0.25 / 0.6 / 1.2 / 2.2 / 3.6s | 覆盖窗口晚出现的整个区间，同时 8s 内必然收敛 |
| 迟到确认 | 0.6s | 大于"退出瞬间"假活窗口（~0.1s），又不会拖慢体感 |
| 去重键 | bundle id | 连按两下侧键只允许一个启动在飞、一个轮询循环 |

## 6. 代码

以下为**实际上线代码**（从源文件按函数抽取，未改写；仅把类成员的 4 空格缩进去掉以便阅读）。依赖 `import AppKit` 与 `import ApplicationServices`。完整文件：`Sources/WorkBuddyLightCore/WorkBuddyApp.swift`（442 行，含 `CompanionApp` / `AppActivator` / `AX` 封装）。

### 6.0 状态与常量（全部只在主线程访问）

```swift
public enum AppActivator {
    /// Cold starts in flight, keyed by bundle id. Main thread only: every
    /// caller (side key, test hook, probe) hops there first.
    private static var launching: [String: Date] = [:]

    /// Waits between foreground passes. A cold Electron window shows up late,
    /// so one shot 0.35 s after the request is not a verdict.
    private static let retryDelays: [TimeInterval] = [0.25, 0.6, 1.2, 2.2, 3.6]

    /// How long a launch may take before it is called a failure.
    private static let launchDeadline: TimeInterval = 8

    /// Poll interval while waiting for the process to appear.
    private static let pollInterval: TimeInterval = 0.35

    /// Bundles with a poll loop already running: a second key press must not
    /// start a second loop, or the reserve launch channels would fire twice.
    private static var polling: Set<String> = []

    /// Bundles whose `open -b` came back with an error, i.e. LaunchServices
    /// really cannot find them. Only then is the fallback app worth opening --
    /// a slow start must not put a *different* app in front of the user.
    private static var unresolvable: Set<String> = []

}
```

> 说明：6.2 ~ 6.8 的函数都写在 `AppActivator` 内部（`public enum AppActivator`），这里为了可读性去掉了类成员的缩进。

### 6.1 目标应用描述

```swift
public struct CompanionApp: Sendable {
public let bundleID: String
public let displayName: String

public init(bundleID: String, displayName: String) {
    self.bundleID = bundleID
    self.displayName = displayName
}

public static let workBuddy = CompanionApp(
    bundleID: "com.tencent.workbuddy.mac", displayName: "WorkBuddy"
)
public static let deepSeekHarness = CompanionApp(
    bundleID: "com.deepseek.dsh", displayName: "DeepSeek Harness"
)

/// Where the side key sends you. Change this one line to retarget the key.
public static let sideKeyTarget = CompanionApp.deepSeekHarness

/// Tried in order when the primary target is not installed at all.
public static let sideKeyFallbacks: [CompanionApp] = [.workBuddy]

public var url: URL? {
    NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
}

public var running: NSRunningApplication? {
    NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
}

public var isFrontmost: Bool {
    NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID
}
}
```

要点：`url` / `running` / `isFrontmost` 都是**现查**，不缓存——缓存就是 R3 的来源。

### 6.2 入口：区分"在跑"和"没跑"

```swift
/// Activate `app`, or the first fallback that is actually installed.
/// Reports what each layer did so a "the key does nothing" report can be
/// answered from the log.
public static func activate(_ app: CompanionApp, log: @escaping (String) -> Void) {
    // A press that lands mid-launch must not start a second launch; it
    // just keeps waiting (and re-tries the foreground pass, which is what
    // the user is asking for).
    if let running = app.running, !running.isTerminated {
        bringForward(app, running, attempt: 0, log: log)
        return
    }
    if let startedAt = launching[app.bundleID] {
        log("\(app.displayName) 正在启动（已 \(String(format: "%.1f", Date().timeIntervalSince(startedAt)))s），继续等待窗口")
        startPolling(app, log: log)
        return
    }
    // Not running. Note that `url == nil` is NOT proof of "not installed":
    // the in-process LaunchServices query can miss an app that was installed
    // or moved after this process started, so a launch by bundle id is still
    // attempted before giving up on it.
    coldStart(app, log: log)
}
```

### 6.3 冷启动：通道 1

```swift
private static func coldStart(_ app: CompanionApp, log: @escaping (String) -> Void) {
    launching[app.bundleID] = Date()
    log("冷启动 \(app.displayName) [\(app.bundleID)]")

    // Channel 1: NSWorkspace. Friendly, carries the running app back, and
    // works for most targets -- but it can be silently dropped for a
    // background accessory app, so its result is a hint, not a promise.
    if let url = app.url {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { running, error in
            DispatchQueue.main.async {
                if let error {
                    log("NSWorkspace 启动失败：\(error.localizedDescription)")
                } else if let running {
                    log("NSWorkspace 已拉起 \(app.displayName) (pid \(running.processIdentifier))")
                } else {
                    log("NSWorkspace 没有返回应用")
                }
            }
        }
    } else {
        log("LaunchServices 查不到 \(app.bundleID) 的路径，先试 open -b")
    }

    // Channels 2 and 3 stay in reserve: firing them immediately would mean
    // two launch requests for one key press.
    startPolling(app, log: log)
}
```

### 6.4 盯进程 + 备用通道

```swift
/// Polls until the process exists, then hands over to `bringForward`.
///
/// Timing measured on this machine: channel 1 registers the process in
/// ~0.15 s when it works at all, so 1.7 s of silence means it was dropped.
/// Channel 2 (`/usr/bin/open -b`) asks LaunchServices from a separate
/// process that is never refused; channel 3 (`open -a <path>`) is the
/// belt-and-braces repeat for a bundle whose registration is stale.
private static func waitForLaunch(_ app: CompanionApp, attempt: Int, log: @escaping (String) -> Void) {
    guard let startedAt = launching[app.bundleID] else {
        polling.remove(app.bundleID)
        return
    }
    if let running = app.running, !running.isTerminated {
        polling.remove(app.bundleID)
        log("\(app.displayName) 进程已出现 (pid \(running.processIdentifier))，开始引导到前台")
        bringForward(app, running, attempt: 0, log: log)
        return
    }
    let waited = Date().timeIntervalSince(startedAt)
    // LaunchServices itself rejected the bundle id: waiting for the
    // deadline would only delay the fallback app.
    if app.url == nil, unresolvable.contains(app.bundleID) {
        abandon(app, reason: "LaunchServices 找不到这个 App", log: log)
        return
    }
    if waited > launchDeadline {
        abandon(app, reason: "\(Int(launchDeadline))s 内没出现", log: log)
        return
    }

    switch attempt {
    case 5: openByBundleID(app, log: log)
    case 15: openByURL(app, log: log)
    default: break
    }

    DispatchQueue.main.asyncAfter(deadline: .now() + pollInterval) {
        waitForLaunch(app, attempt: attempt + 1, log: log)
    }
}

/// Starts the one poll loop allowed per bundle id.
private static func startPolling(_ app: CompanionApp, log: @escaping (String) -> Void) {
    guard !polling.contains(app.bundleID) else { return }
    polling.insert(app.bundleID)
    waitForLaunch(app, attempt: 0, log: log)
}
```

### 6.5 通道 2 / 3：用独立进程问 LaunchServices

```swift
/// `/usr/bin/open -b`: LaunchServices from outside this process. This is the
/// channel that survives when the in-process request is swallowed, and the
/// only one that can start a target whose URL our LS cache does not know.
private static func openByBundleID(_ app: CompanionApp, log: @escaping (String) -> Void) {
    log("改用 open -b \(app.bundleID) 再启动一次")
    runOpen(["-b", app.bundleID], app: app, log: log)
}

private static func openByURL(_ app: CompanionApp, log: @escaping (String) -> Void) {
    guard let url = app.url else { return }
    log("改用 open -a 再启动一次")
    runOpen(["-a", url.path], app: app, log: log)
}

private static func runOpen(_ arguments: [String], app: CompanionApp, log: @escaping (String) -> Void) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    process.arguments = arguments
    let pipe = Pipe()
    process.standardError = pipe
    process.terminationHandler = { finished in
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        DispatchQueue.main.async {
            if finished.terminationStatus == 0 {
                unresolvable.remove(app.bundleID)
                log("open \(arguments.joined(separator: " ")) -> ok")
            } else {
                if arguments.first == "-b" { unresolvable.insert(app.bundleID) }
                log("open \(arguments.joined(separator: " ")) 失败（\(finished.terminationStatus)）\(text)")
            }
        }
    }
    do {
        try process.run()
    } catch {
        log("无法执行 open：\(error.localizedDescription)")
    }
}
```

要点：`/usr/bin/open` 是 Apple 自己的工具，**没有"后台 App 无激活上下文"的限制**，所以它能在进程内请求被丢弃时照样启动目标；同时它是唯一能仅凭 bundle id 启动的通道（不需要 `url`）。

### 6.6 放弃与回退

```swift
/// Gives up on this launch. A slow start is not a missing app, so the
/// fallback only opens when the target is genuinely absent.
private static func abandon(_ app: CompanionApp, reason: String, log: @escaping (String) -> Void) {
    launching[app.bundleID] = nil
    polling.remove(app.bundleID)
    let missing = app.url == nil && unresolvable.contains(app.bundleID)
    if missing, let fallback = CompanionApp.sideKeyFallbacks.first(where: { $0.url != nil || $0.running != nil }) {
        log("\(app.displayName) 不可用（\(reason)），改用 \(fallback.displayName)")
        activate(fallback, log: log)
    } else if missing {
        log("\(app.displayName) 不可用（\(reason)），也没有备选应用")
    } else {
        log("\(app.displayName) 启动较慢（\(reason)），先不打扰；可再按一次侧键")
    }
}
```

要点：回退到备选 App **只在 LaunchServices 明确解析失败时**发生（`open -b` 退出码非 0 且 `url == nil`），2.2s 内完成；单纯的"启动慢"不会把别的 App 顶到用户面前。

### 6.7 抢前台：多轮引导

```swift
/// Pulls an already-running `app` forward and keeps checking for a few
/// seconds, because "started" is not "visible".
private static func bringForward(
    _ app: CompanionApp, _ running: NSRunningApplication, attempt: Int,
    log: @escaping (String) -> Void
) {
    guard !running.isTerminated else {
        // It quit while we were retrying: start over, once.
        if launching[app.bundleID] == nil { coldStart(app, log: log) }
        return
    }
    if app.isFrontmost {
        log("\(app.displayName) 已在前台")
        // "Frontmost" is not the same as "alive": pressing the key while
        // the target is quitting still reports it as frontmost for a
        // fraction of a second, and the naive check then reports success
        // for an app that is about to be gone. One confirmation pass
        // catches that without fighting the user over focus.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard let still = app.running, !still.isTerminated else {
                log("\(app.displayName) 刚才已经退出，重新启动")
                launching[app.bundleID] = nil
                polling.remove(app.bundleID)
                coldStart(app, log: log)
                return
            }
            launching[app.bundleID] = nil
            polling.remove(app.bundleID)
        }
        return
    }

    if running.isHidden { running.unhide() }
    let activated = running.activate(options: [.activateAllWindows])
    let raised = raiseWindows(
        pid: running.processIdentifier, displayName: app.displayName,
        announce: attempt == 0, log: log
    )
    log("activate=\(activated) axRaise=\(raised)（第 \(attempt + 1) 次尝试）")

    guard attempt < retryDelays.count else {
        log("\(app.displayName) 仍然没能到前台，请手动切一次")
        launching[app.bundleID] = nil
        polling.remove(app.bundleID)
        return
    }
    // Measured: DeepSeek Harness (Electron 0.2.2) exposes NO windows over
    // Accessibility -- its app element has only AXMenuBar as a child and
    // AXWindows returns 0 elements -- so AXRaise can never help it. For
    // those apps a LaunchServices reopen is the only lever that focuses the
    // main window, and Electron treats it as "activate", not "new window".
    // Only used every other pass, so a stubborn app is not hammered.
    if !raised && attempt % 2 == 0 {
        reopen(app, log: log)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + retryDelays[attempt]) {
        if let again = app.running {
            bringForward(app, again, attempt: attempt + 1, log: log)
        } else if launching[app.bundleID] != nil {
            startPolling(app, log: log)
        }
    }
}
```

### 6.8 辅助：AX 提升窗口 / 二次 open

```swift
private static func raiseWindows(
    pid: pid_t, displayName: String, announce: Bool = true,
    log: @escaping (String) -> Void
) -> Bool {
    let element = AXUIElementCreateApplication(pid)
    AXUIElementSetAttributeValue(element, kAXFrontmostAttribute as CFString, kCFBooleanTrue)

    guard let windows = AX.copy(element, kAXWindowsAttribute) as? [AXUIElement],
          !windows.isEmpty else {
        if announce { log("\(displayName) 的 AX 里没有窗口（可能被关闭），等待重新打开") }
        return false
    }
    for window in windows {
        AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    }
    AXUIElementSetAttributeValue(element, kAXFocusedWindowAttribute as CFString, windows[0])
    if announce { log("已提升 \(windows.count) 个窗口") }
    return true
}
```

```swift
/// A second LaunchServices open of a running app is how its main window is
/// focused (and rebuilt when the user closed it). Kept quiet unless it
/// fails: it runs on a timer and would otherwise flood the log.
private static func reopen(_ app: CompanionApp, log: @escaping (String) -> Void) {
    guard let url = app.url else { return }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = true
    configuration.createsNewApplicationInstance = false
    NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
        DispatchQueue.main.async {
            guard let error else { return }
            log("重新打开失败：\(error.localizedDescription)")
        }
    }
}
```

> 返回 `false` 表示这个 App 的 AX 树里**没有窗口**（Electron 常见，`AXWindows` 返回 0 个元素、`AXMainWindow` 报 -25212），此时 `AXRaise` 无从下手，调用方应改为隔轮走 LaunchServices reopen。

`AX.copy` 是薄封装（`AXUIElementCopyAttributeValue` 的判空版）：

```swift
public static func copy(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
        return nil
    }
    return value
}
```

## 7. 验证结果（均为签名版本 + 包内探针实测）

| 用例 | 操作 | 结果 |
|---|---|---|
| 冷启动 | 目标关闭，触发一次 | 0.38s 到前台，日志 `冷启动 → NSWorkspace 已拉起(pid) → 进程已出现 → 已在前台` |
| 通道 1 被丢 | 人为让通道 1 不发请求 | 1.90s `open -b -> ok`，2.10s 到前台 |
| 连按两下 | 0.6s 内触发两次 | 只发一次启动；第二次日志 `正在启动（已 0.6s），继续等待窗口` |
| 退出瞬间按 | `killall` 后 0ms 触发 | 判定 `已在前台` → 0.63s 后 `刚才已经退出，重新启动` → 0.63s 起重新冷启动成功 |
| 目标真的没装 | 用假 bundle id | 1.9s `open -b` 失败（`LSCopyApplicationURLsForBundleIdentifier() failed`）→ 2.2s 回退备选 App |
| 退出码 / 回归 | `SelfTest` | ALL CHECKS PASSED（协议、聚合、设备选择、侧键解析等 41 项） |

复现方式（**不需要真键盘**，两条都走真实代码路径）：

```bash
# 1) 纯探针：直接跑一次「侧键」唤起
killall 'DeepSeek Harness'
"/Applications/WorkBuddy Light.app/Contents/MacOS/LightProbe" --open target

# 2) 真 App 内路径：启动 3s 后自己走一次 handleSideKey
WBL_TEST_SIDEKEY=1 "/Applications/WorkBuddy Light.app/Contents/MacOS/WorkBuddyLight"
```

日志落在 `~/Library/Application Support/WorkBuddyLight/lighting.log`（App 每 30s 落盘一次，正常退出时必定落盘）。

## 8. 移植清单（Harness 侧自己实现同等逻辑时）

必须做的：

1. **不要只发一次启动请求**，且不要在同一个 tick 里同时发三个——先发最友好的，超时再补下一个，否则一次按键会启动两次。
2. **判定"起来了"要轮询进程**，不能用"completion 回调成功"当结论（回调可能永远不来）。
3. **判定"到前台了"要在窗口期之后**：Electron 用"进程出现 + 0.5~2s"给窗口的时间，期间不要放弃。
4. **`urlForApplication` 只当提示**，拿不到就 `open -b <bundleID>`，不要立刻认为"没安装"。
5. **退出瞬间要复查**：前台判定后隔 0.5~0.8s 再确认进程是否还在，否则会误报成功。
6. **按 bundle id 做去重**，侧键 / 快捷键都会连发，连发不能变成多次启动。
7. **所有等待都走 main queue 的 `asyncAfter`**，不要 `sleep`/`Thread.sleep`——会卡住菜单栏动画和 HID 写入。

不要照抄的地方：

- 你如果**就是 Harness 自己**，不需要 `AXRaise` / reopen 那一套（那是"外部 App 把别人顶到前台"要用的），直接 `NSApp.activate(ignoringOtherApps:)` + `makeKeyAndOrderFront` 即可。
- 同理"回退到备选 App"是客户侧逻辑，Harness 内部把它改成"记录失败原因 + 允许用户重试"更合适。

## 9. 已知边界

- 目标在**首次冷启动**且系统正在做公证/SIP 校验时，可能超过 8s：此时按下侧键会记录"启动较慢，可再按一次"，不会误开其他 App；再按一次会重新走完整链路。
- 通道 2/3 依赖 `/usr/bin/open`，沙盒（App Sandbox）下需允许 `NSWorkspace` / 子进程执行；本实现未启用 App Sandbox。
- 侧键本身由固件定义成"切换滚轮模式"，按下后必须回写模式（`783`，值 2）否则下一格滚轮会变成音量键；这部分在客户侧 `handleSideKey` 里，与本链路独立。

---

**相关文件**

- 实现：`WorkBuddyLight/WorkBuddyLight/Sources/WorkBuddyLightCore/WorkBuddyApp.swift`
- 完整交接包（架构 / 协议 / 灯效 / 按键 / 陷阱 / 四个接缝）：`WorkBuddyLight-DeepSeek-Harness-Handoff.md`（§8 陷阱 16~18 即本文三条根因）
- 触发点：`Sources/WorkBuddyLight/main.swift` → `handleSideKey(wheelMode:)`；配置一行：`CompanionApp.sideKeyTarget`
