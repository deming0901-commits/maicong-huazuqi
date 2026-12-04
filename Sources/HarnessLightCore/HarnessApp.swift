import AppKit
import ApplicationServices

/// Bringing DeepSeek Harness to the front -- and, when it is not running,
/// starting it.
///
/// `NSRunningApplication.activate` is not enough on its own. Measured on the
/// original WorkBuddy build, and true for Electron apps generally: the app
/// becomes *active* (its name shows in the menu bar) while not one pixel of
/// its window appears, because the window lives on another Space and macOS 14
/// no longer lets a background accessory app pull focus. DeepSeek Harness has
/// the same shape, so activation is done in layers and every layer is verified:
///
/// 1. `unhide()` + `activate` -- the ordinary path.
/// 2. Accessibility: set `AXFrontmost`, un-minimise every window and `AXRaise`
///    it. This is what actually crosses a Space or restores a minimised window.
/// 3. `dsh://open` -- DSH's URL handler calls `window.show()`, which is the only
///    way back from its "close the window" (it hides, it does not quit).
/// 4. LaunchServices reopen, when AX reports no windows at all (Electron).
///
/// Cold start is a separate problem, and the one that produced "the side key
/// does nothing". See `coldStart` for the measured failure modes.
public enum HarnessApp {
    public static let bundleID = "com.deepseek.dsh"

    // MARK: - Locating the app

    public static func applicationURL() -> URL? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return url
        }
        // LaunchServices occasionally forgets an installed app after an
        // upgrade; the standard locations are cheap fallbacks.
        let candidates = [
            "/Applications/DeepSeek Harness.app",
            NSHomeDirectory() + "/Applications/DeepSeek Harness.app",
        ]
        for path in candidates where FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    /// The bundle's real executable, read from its Info.plist so a renamed
    /// bundle or a different product name still resolves.
    static func executableURL(in bundle: URL) -> URL? {
        guard let name = Bundle(url: bundle)?.object(forInfoDictionaryKey: "CFBundleExecutable") as? String
        else { return nil }
        let url = bundle.appendingPathComponent("Contents/MacOS/\(name)")
        guard FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }

    // MARK: - Is it there?

    /// Every live process whose executable sits inside the bundle: the Electron
    /// main process plus its desktop-host child.
    ///
    /// Read from the kernel on purpose. `NSRunningApplication` is not enough --
    /// measured here, a freshly spawned DSH had a pid and was already writing
    /// its Chromium profile while `runningApplications(withBundleIdentifier:)`
    /// still returned an empty array, and `NSWorkspace.openApplication`'s
    /// completion handed back an application object whose `processIdentifier`
    /// was **-1** (already exited). Polling pids answers the only question that
    /// matters: "is there a process?".
    public static func processes() -> [(pid: pid_t, path: String)] {
        DSHSingleton.harnessProcesses()
    }

    /// The app object to activate. Falls back to the kernel pid list when
    /// LaunchServices has not associated the fresh process with the bundle id
    /// yet.
    public static func runningApplication() -> NSRunningApplication? {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first(where: { !$0.isTerminated }) {
            return app
        }
        guard let pid = processes().map({ $0.pid }).min() else { return nil }
        return NSRunningApplication(processIdentifier: pid)
    }

    public static var isFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID
    }

    public static var isRunning: Bool {
        !processes().isEmpty
    }

    // MARK: - Windows

    /// Number of real, on-screen windows belonging to `pids`.
    ///
    /// CGWindowList is used instead of the AX tree because DSH's close button
    /// only calls `window.hide()`: the AX tree keeps reporting the window, so
    /// "AX says it has a window" cannot tell visible from hidden. Layer 0 and a
    /// minimum size filter out the 1px helper windows.
    private static func visibleWindowCount(pids: [pid_t]) -> Int {
        guard !pids.isEmpty,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
        else { return 0 }
        return list.filter { window in
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
                  (window[kCGWindowLayer as String] as? Int) == 0,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let height = bounds["Height"] as? Double,
                  let width = bounds["Width"] as? Double
            else { return false }
            return height > 100 && width > 100
        }.count
    }

    /// Title of the window the user is actually looking at: the AX focused
    /// window first, then the frontmost on-screen window, then any window.
    /// Taking `windowTitles().first` picked a hidden/auxiliary window and made
    /// the wheel target the wrong session.
    public static func currentWindowTitle(pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        if let raw = AX.copy(app, kAXFocusedWindowAttribute) {
            let focused = raw as! AXUIElement
            if let title = AX.string(focused, kAXTitleAttribute), !title.isEmpty {
                return title
            }
        }
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] {
            // CGWindowList is ordered front to back; take the frontmost large window.
            for window in list {
                guard (window[kCGWindowOwnerPID as String] as? pid_t) == pid,
                      (window[kCGWindowLayer as String] as? Int) == 0,
                      let bounds = window[kCGWindowBounds as String] as? [String: Any],
                      (bounds["Width"] as? Double ?? 0) > 100,
                      (bounds["Height"] as? Double ?? 0) > 100,
                      let name = window[kCGWindowName as String] as? String, !name.isEmpty
                else { continue }
                return name
            }
        }
        return windowTitles(pid: pid).first
    }

    /// Candidate titles for "the window the user is looking at", most likely
    /// first: the AX focused window, then every other window of the app.
    ///
    /// The wheel uses this to pick a session. One title was not enough: with a
    /// hidden session page still focused over Accessibility, the first title
    /// belongs to a window nobody can see.
    public static func candidateWindowTitles(pid: pid_t) -> [String] {
        var titles: [String] = []
        if let focused = currentWindowTitle(pid: pid) { titles.append(focused) }
        for title in windowTitles(pid: pid) where !titles.contains(title) {
            titles.append(title)
        }
        return titles
    }

    /// Titles of the app's windows, visible or minimised. The Web UI puts the
    /// current session title in the window title, which is the only outside
    /// hint about which session the user is looking at.
    public static func windowTitles(pid: pid_t) -> [String] {
        // CGWindowList needs no accessibility grant and includes minimised
        // windows when `.optionAll` is used.
        var titles: [String] = []
        if let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] {
            for window in list {
                guard (window[kCGWindowOwnerPID as String] as? pid_t) == pid,
                      (window[kCGWindowLayer as String] as? Int) == 0
                else { continue }
                if let name = window[kCGWindowName as String] as? String, !name.isEmpty {
                    titles.append(name)
                }
            }
        }
        if !titles.isEmpty { return titles }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 3.0)
        if let windows = AX.copy(app, kAXWindowsAttribute) as? [AXUIElement] {
            titles = windows.compactMap { AX.string($0, kAXTitleAttribute) }.filter { !$0.isEmpty }
        }
        return titles
    }

    /// Force every window into (or out of) the Dock. Used by the internal
    /// window test and by nothing else.
    @discardableResult
    public static func setMinimized(pid: pid_t, _ minimized: Bool, log: @escaping (String) -> Void) -> Int {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 3.0)
        guard let windows = AX.copy(app, kAXWindowsAttribute) as? [AXUIElement], !windows.isEmpty else {
            log("AX 里没有窗口")
            return 0
        }
        var changed = 0
        for window in windows {
            if AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, minimized ? kCFBooleanTrue : kCFBooleanFalse) == .success {
                changed += 1
            }
        }
        log("窗口最小化 -> \(minimized)：\(changed)/\(windows.count)")
        return changed
    }

    /// Diagnostic description of the app's AX windows.
    public static func probeWindows(pid: pid_t) -> [String] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 3.0)
        var out: [String] = []
        if let windows = AX.copy(app, kAXWindowsAttribute) as? [AXUIElement] {
            for window in windows {
                out.append([
                    "role=\(AX.string(window, kAXRoleAttribute) ?? "?")",
                    "title=\(AX.string(window, kAXTitleAttribute) ?? "")",
                    "minimized=\(AX.bool(window, kAXMinimizedAttribute) ?? false)",
                    "subrole=\(AX.string(window, kAXSubroleAttribute) ?? "")",
                ].joined(separator: " "))
            }
        }
        return out
    }

    /// Dock press: the one action that reliably restores a minimised window,
    /// even when the AX application element is unresponsive.
    private static func pressDockIcon(log: @escaping (String) -> Void) {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else {
            log("找不到 Dock 进程")
            return
        }
        let dockElement = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(dockElement, 2.0)
        let appName = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)?
            .deletingPathExtension().lastPathComponent ?? "DeepSeek Harness"
        guard let items = AX.copy(dockElement, kAXChildrenAttribute) as? [AXUIElement] else {
            log("Dock 不可读")
            return
        }
        for list in items {
            for item in AX.children(list) {
                let label = AX.string(item, kAXTitleAttribute) ?? AX.label(item)
                if label.contains(appName) || label.contains("DeepSeek") {
                    let pressed = AX.press(item)
                    log("Dock 图标 \(label) press -> \(pressed)")
                    return
                }
            }
        }
        log("Dock 里没有找到 \(appName)")
    }

    // MARK: - Activate / cold start

    /// One in-flight cold start. A separate object per attempt means a timer
    /// left over from an older attempt can never drive the newer one, and a
    /// second key press can tell "already starting" from "nothing happening".
    private final class LaunchAttempt {
        let startedAt = Date()
        var pid: pid_t?                 // process seen in the current sample
        var pidSince: Date?             // first sample that saw it
        var vanished = 0                // appeared, then exited without a window
        var launches = 0
        var nextChannel = 0
        var lastLaunchAt = Date.distantPast
        var finished = false
        var directProcess: Process?
    }

    private enum Channel: String {
        case workspace, openBundle, openPath, direct
    }

    /// Tried in this order, then cycled. NSWorkspace first because it is the
    /// cheapest and activates the app in one step; the `open` variants because
    /// they work when the in-process request is dropped; direct exec last
    /// because it bypasses LaunchServices entirely.
    private static let channelOrder: [Channel] = [.workspace, .openBundle, .openPath, .direct]

    private static var current: LaunchAttempt?
    private static let pollInterval: TimeInterval = 0.2
    /// Between two launch requests while nothing is alive. A LaunchServices
    /// launch shows its process within 0.1-0.25s, so 0.9s is long enough to
    /// avoid spawning a duplicate, short enough that a swallowed request costs
    /// less than a second.
    private static let launchGap: TimeInterval = 0.9
    /// Retries per key press. Eight attempts cover ~7s of "spawn and die"; if it
    /// still refuses, the problem is not timing any more.
    private static let maxLaunches = 8
    /// A process has to survive this long before it counts as "started".
    /// Electron can spawn, forward the request to an instance that is still
    /// quitting, and exit 0 in about 50ms; with a 0.35s poll that ghost was
    /// invisible and the launch looked like it had never happened.
    private static let stableWindow: TimeInterval = 1.2
    /// Measured on this machine: a cold Electron start registered its process in
    /// 0.1-0.2s but took 8-10s to produce a window. The previous 8s ceiling
    /// abandoned launches that were still coming up.
    private static let launchDeadline: TimeInterval = 20
    private static let bringForwardDelays: [TimeInterval] = [0.25, 0.6, 1.2, 2.2, 3.6, 5.0]

    /// Side-key behaviour: when DSH is frontmost with a visible window, the
    /// key minimises it; otherwise it summons (restore / show / cold start).
    public static func toggle(log: @escaping (String) -> Void) {
        if let running = runningApplication(), !running.isTerminated,
           isFrontmost,
           visibleWindowCount(pids: [running.processIdentifier]) > 0 {
            let changed = setMinimized(pid: running.processIdentifier, true, log: log)
            log("侧键：DeepSeek Harness 在前台 -> 最小化（\(changed) 个窗口）")
            if changed > 0 { return }
        }
        activate(log: log)
    }

    /// Activate DeepSeek Harness, or cold start it.
    public static func activate(log: @escaping (String) -> Void) {
        if let running = runningApplication(), !running.isTerminated {
            bringForward(running, attempt: 0, log: log)
            return
        }
        if let attempt = current {
            log("DeepSeek Harness 正在启动（\(attempt.pid == nil ? "还没见到进程" : "进程已出现")），继续等待窗口")
            return
        }
        coldStart(log: log)
    }

    /// Same as `activate`, kept for the CLI (`--launch-test`) and for callers
    /// that explicitly want the launch path.
    public static func launch(log: @escaping (String) -> Void) {
        activate(log: log)
    }

    /// Cold start: launch, watch the process table, and only then try to pull a
    /// window forward.
    ///
    /// Three measured failure modes are handled here, and any one of them alone
    /// looks exactly like "the side key does nothing":
    ///
    /// * **The request is dropped.** For a background accessory app a single
    ///   `NSWorkspace.openApplication` can vanish with no error and no process.
    /// * **The process appears and dies in ~0.1s.** Seen here: the completion
    ///   reported **pid -1** and a 0.35s poll never saw the process at all.
    ///   That is Electron handing the request to the instance that is still
    ///   shutting down (or refusing on its profile lock), then exiting 0 -- no
    ///   crash report, no window. So a process only counts once it has been
    ///   alive for `stableWindow`, and a launch that dies is retried.
    /// * **"Process exists" is not "window exists".** Electron registers the
    ///   process long before it has a window, so the window is chased for up to
    ///   ~13s after the process settles.
    private static func coldStart(log: @escaping (String) -> Void) {
        let attempt = LaunchAttempt()
        current = attempt
        let alive = processes()
        log("冷启动 DeepSeek Harness [\(bundleID)]\(alive.isEmpty ? "" : "（已有 \(alive.count) 个进程）")")

        // A lock left by the instance that just quit makes the new process exit
        // about 0.1s after spawn. Only cleared when nothing is alive, so a
        // running instance can never be disturbed.
        if DSHSingleton.cleanStaleLock() {
            log("清掉了上次退出留下的单例锁（当前没有存活实例）")
        }

        launchNext(attempt, log: log)
        schedulePoll(attempt, log: log)
    }

    private static func schedulePoll(_ attempt: LaunchAttempt, log: @escaping (String) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + pollInterval) {
            poll(attempt, log: log)
        }
    }

    private static func launchNext(_ attempt: LaunchAttempt, log: @escaping (String) -> Void) {
        guard attempt.launches < maxLaunches else { return }
        let channel = channelOrder[attempt.nextChannel % channelOrder.count]
        attempt.nextChannel += 1
        attempt.launches += 1
        attempt.lastLaunchAt = Date()
        launchChannel(channel, attempt: attempt, log: log)
    }

    private static func poll(_ attempt: LaunchAttempt, log: @escaping (String) -> Void) {
        guard current === attempt, !attempt.finished else { return }
        let now = Date()

        // The bundle's main process is the first one spawned, so the lowest pid
        // is it. Taking `first` instead made the pid flip between the main
        // process and its desktop-host child on every sample, which reset the
        // stability timer and left the launch looking unstable forever.
        if let pid = processes().map({ $0.pid }).min() {
            if attempt.pid != pid {
                attempt.pid = pid
                attempt.pidSince = now
                log("看到进程 \(pid)，先确认它不会马上退出")
            }
            guard let since = attempt.pidSince, now.timeIntervalSince(since) >= stableWindow else {
                schedulePoll(attempt, log: log)
                return
            }
            log("进程稳定存活 \(String(format: "%.1f", now.timeIntervalSince(since)))s (pid \(pid))，开始引导到前台")
            let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .first(where: { !$0.isTerminated })
                ?? NSRunningApplication(processIdentifier: pid)
            guard let app else {
                // LaunchServices has not published the app object yet; the
                // process is alive and stable, so just keep watching.
                log("进程在跑，但还拿不到应用对象，继续等")
                schedulePoll(attempt, log: log)
                return
            }
            bringForward(app, attempt: 0, log: log)
            return
        }

        // Nothing alive. A pid that was here a moment ago and is gone again is
        // the "spawn and die" signature described above.
        if let pid = attempt.pid {
            attempt.pid = nil
            attempt.pidSince = nil
            attempt.vanished += 1
            log("进程 \(pid) 启动后立即退出（第 \(attempt.vanished) 次）——上一个实例可能还在退出，继续重试")
            if DSHSingleton.cleanStaleLock() {
                log("清理了它留下的单例锁")
            }
        }

        if now.timeIntervalSince(attempt.lastLaunchAt) >= launchGap {
            launchNext(attempt, log: log)
        }

        // Out of retries: every launch so far died without leaving a process.
        // Waiting longer cannot help, and a slow start would have registered a
        // process within 0.25s.
        if attempt.pid == nil, attempt.launches >= maxLaunches {
            finish(attempt, reason: "连续 \(maxLaunches) 次启动都是一启动就退出", log: log)
            return
        }
        if now.timeIntervalSince(attempt.startedAt) > launchDeadline {
            finish(attempt, reason: "\(Int(launchDeadline))s 内没有出现窗口", log: log)
            return
        }

        schedulePoll(attempt, log: log)
    }

    private static func launchChannel(_ channel: Channel, attempt: LaunchAttempt, log: @escaping (String) -> Void) {
        switch channel {
        case .workspace:
            launchViaWorkspace(attempt, log: log)
        case .openBundle:
            log("通道 2：open -n -b \(bundleID)")
            runOpen(["-n", "-b", bundleID], log: log)
        case .openPath:
            guard let url = applicationURL() else {
                log("通道 3 跳过：查不到应用路径")
                return
            }
            log("通道 3：open -n -a \(url.path)")
            runOpen(["-n", "-a", url.path], log: log)
        case .direct:
            launchDirect(attempt, log: log)
        }
    }

    /// Channel 1: NSWorkspace. Its completion is only a hint (it can report a
    /// pid of -1 for a process that already exited); the poll loop decides.
    private static func launchViaWorkspace(_ attempt: LaunchAttempt, log: @escaping (String) -> Void) {
        guard let url = applicationURL() else {
            log("LaunchServices 查不到路径，交给 open -n -b")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        // A menu-bar app passes its own environment on to what it opens, and an
        // inherited ELECTRON_RUN_AS_NODE / NODE_OPTIONS turns an Electron app
        // into a Node script that exits immediately. Hand over a filtered copy.
        configuration.environment = childEnvironment()
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { running, error in
            DispatchQueue.main.async {
                if let error {
                    log("NSWorkspace 启动失败：\(error.localizedDescription)")
                    // Treat it as a failed attempt so the next channel fires on
                    // the normal 0.9s cadence instead of waiting out the gap.
                    attempt.lastLaunchAt = .distantPast
                } else if let running, running.processIdentifier > 0 {
                    log("NSWorkspace 已拉起 (pid \(running.processIdentifier))")
                } else {
                    log("NSWorkspace 返回 pid -1（进程起来就退了），马上换通道重试")
                    // -1 means the process was already gone when the completion
                    // fired, so there is nothing to wait for.
                    attempt.lastLaunchAt = .distantPast
                }
            }
        }
    }

    /// Channel 4: run the bundle's executable ourselves. This is the only
    /// channel that bypasses LaunchServices entirely (it cannot help once it
    /// believes the app is already running), and the only one that can keep the
    /// child's stderr, which is where Electron says why it refused to start.
    private static func launchDirect(_ attempt: LaunchAttempt, log: @escaping (String) -> Void) {
        guard let bundle = applicationURL(), let executable = executableURL(in: bundle) else {
            log("通道 4 跳过：找不到可执行文件")
            return
        }
        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = bundle.deletingLastPathComponent()
        process.environment = childEnvironment()
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            for line in text.split(separator: "\n") where !line.isEmpty {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { continue }
                log("子进程输出: \(trimmed.prefix(300))")
            }
        }
        process.terminationHandler = { finished in
            DispatchQueue.main.async {
                let how = finished.terminationReason == .uncaughtSignal ? "被信号" : "退出码"
                log("直接启动的进程结束：\(how) \(finished.terminationStatus)")
            }
        }
        do {
            try process.run()
            attempt.directProcess = process
            log("通道 4：直接执行 \(executable.lastPathComponent) (pid \(process.processIdentifier))，开始捕获输出")
        } catch {
            log("通道 4 失败：\(error.localizedDescription)")
        }
    }

    /// Environment for anything we spawn. Electron reads a handful of variables
    /// that change what the binary does; a developer terminal (or an IDE) that
    /// started this app hands them down to every child it opens.
    private static func childEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let poison: Set<String> = [
            "ELECTRON_RUN_AS_NODE", "ELECTRON_NO_ATTACH_CONSOLE",
            "NODE_OPTIONS", "NODE_ENV", "NODE_PATH",
            "DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH", "DYLD_FRAMEWORK_PATH",
            "DYLD_PRINT_LIBRARIES", "MallocStackLogging", "OS_ACTIVITY_MODE",
        ]
        for key in poison {
            environment.removeValue(forKey: key)
        }
        return environment
    }

    @discardableResult
    private static func runOpen(_ arguments: [String], log: @escaping (String) -> Void) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = arguments
        process.environment = childEnvironment()
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            log("/usr/bin/open 无法执行：\(error.localizedDescription)")
            return -1
        }
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        log("/usr/bin/open \(arguments.joined(separator: " ")) -> \(process.terminationStatus)\(output.isEmpty ? "" : " \(output)")")
        return process.terminationStatus
    }

    private static func finish(_ attempt: LaunchAttempt, reason: String, log: @escaping (String) -> Void) {
        guard current === attempt, !attempt.finished else { return }
        attempt.finished = true
        current = nil
        if let process = attempt.directProcess, process.isRunning {
            // Its output is still useful, so leave it; just stop tracking it.
            attempt.directProcess = nil
        }
        log("DeepSeek Harness 没能打开（\(reason)），再按一次会重试")
    }

    private static func stopLaunch() {
        guard let attempt = current else { return }
        attempt.finished = true
        current = nil
    }

    // MARK: - Bringing it forward

    /// Pulls a running app forward and keeps checking: "started" is not
    /// "visible". DSH's close button only hides its window, and its AX tree
    /// still reports that hidden window, so both the on-screen count and a
    /// LaunchServices reopen are used.
    private static func bringForward(_ running: NSRunningApplication, attempt: Int, log: @escaping (String) -> Void) {
        guard !running.isTerminated else {
            log("拿到的实例已经退出")
            stopLaunch()
            coldStart(log: log)
            return
        }
        let pid = running.processIdentifier
        let windowPids = [pid] + processes().map { $0.pid }.filter { $0 != pid }
        let visible = visibleWindowCount(pids: windowPids)

        if isFrontmost, visible > 0 {
            log("DeepSeek Harness 已在前台")
            // Frontmost is not the same as alive: a quitting app keeps
            // reporting frontmost for a fraction of a second. Confirm, then
            // start over if it really was on its way out.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                guard processes().isEmpty else {
                    stopLaunch()
                    return
                }
                log("刚才报告前台的实例已经退出，重新启动")
                stopLaunch()
                coldStart(log: log)
            }
            return
        }

        if running.isHidden { running.unhide() }
        let activated = running.activate(options: [.activateAllWindows])
        let raised = raiseWindows(pid: pid, log: log)
        // The open-url handler calls window.show(), which reveals a window
        // hidden by DSH's close button.
        openURL("dsh://open", log: log)
        // Electron can expose no AX windows; a LaunchServices reopen is then
        // the only lever that focuses the main window.
        if visible == 0 && raised == 0 {
            reopen(log: log)
        }
        log("activate=\(activated) axRaise=\(raised)（第 \(attempt + 1) 次尝试）")

        guard attempt < bringForwardDelays.count else {
            log("DeepSeek Harness 仍然没能到前台，请手动切一次")
            stopLaunch()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + bringForwardDelays[attempt]) {
            if let again = runningApplication() {
                bringForward(again, attempt: attempt + 1, log: log)
            } else {
                log("引导过程中进程退出了，重新冷启动")
                stopLaunch()
                coldStart(log: log)
            }
        }
    }

    private static func openURL(_ string: String, log: @escaping (String) -> Void) -> Bool {
        guard let url = URL(string: string) else { return false }
        let opened = NSWorkspace.shared.open(url)
        log("open \(string) -> \(opened)")
        return opened
    }

    private static func reopen(log: @escaping (String) -> Void) {
        guard let url = applicationURL() else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        configuration.environment = childEnvironment()
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
            DispatchQueue.main.async {
                if let error { log("重新打开失败：\(error.localizedDescription)") }
                let name = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "未知"
                log("当前前台：\(name)")
            }
        }
    }

    /// Un-minimise and raise every window. `AXRaise` also pulls the window's
    /// Space forward, which plain activation does not. Returns how many
    /// windows answered (0 means the app is windowless or not responding).
    @discardableResult
    private static func raiseWindows(pid: pid_t, log: @escaping (String) -> Void) -> Int {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 3.0)
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)

        // Retry: an Electron window can take a moment to answer after a wake
        // or a Space switch. Reporting "no windows" on the first try skipped
        // the un-minimise step exactly when it was needed.
        var windows: [AXUIElement] = []
        for attempt in 0..<4 {
            if let value = AX.copy(app, kAXWindowsAttribute) as? [AXUIElement], !value.isEmpty {
                windows = value
                break
            }
            if attempt < 3 { Thread.sleep(forTimeInterval: 0.15) }
        }
        guard !windows.isEmpty else {
            log("AX 里没有窗口（可能被关闭或尚未响应），尝试重新打开")
            return 0
        }
        var restored = 0
        for window in windows {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            if AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success { restored += 1 }
        }
        AXUIElementSetAttributeValue(app, kAXFocusedWindowAttribute as CFString, windows[0])
        log("已提升 \(windows.count) 个窗口（其中 \(restored) 个 AXRaise 成功）")
        return windows.count
    }
}

/// Thin wrappers so the AX code reads like the tree it walks.
public enum AX {
    public static func copy(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value
    }

    public static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        copy(element, attribute) as? String
    }

    public static func bool(_ element: AXUIElement, _ attribute: String) -> Bool? {
        copy(element, attribute) as? Bool
    }

    public static func children(_ element: AXUIElement) -> [AXUIElement] {
        copy(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    public static func set(_ element: AXUIElement, _ attribute: String, _ value: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(element, attribute as CFString, value) == .success
    }

    public static func press(_ element: AXUIElement) -> Bool {
        AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    /// Concatenated title/description/value -- the only reliable label a
    /// Chromium node offers, and the one a model name lives in.
    public static func label(_ element: AXUIElement) -> String {
        [string(element, kAXTitleAttribute),
         string(element, kAXDescriptionAttribute),
         string(element, kAXValueAttribute)]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Chromium keeps its accessibility tree as a stub until a client asks for
    /// manual accessibility. Still needed for any Harness UI probed over AX.
    @discardableResult
    public static func enableFullTree(_ root: AXUIElement) -> Bool {
        var enabled = false
        func walk(_ element: AXUIElement, _ depth: Int) {
            guard depth <= 12, !enabled else { return }
            if string(element, kAXRoleAttribute) == "AXWebArea" {
                if set(element, "AXManualAccessibility", kCFBooleanTrue) { enabled = true }
            }
            for child in children(element) { walk(child, depth + 1) }
        }
        walk(root, 0)
        if !enabled {
            enabled = set(root, "AXManualAccessibility", kCFBooleanTrue)
        }
        return enabled
    }
}
