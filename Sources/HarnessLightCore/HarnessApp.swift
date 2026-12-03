import AppKit
import ApplicationServices

/// Bringing DeepSeek Harness to the front.
///
/// `NSRunningApplication.activate` is not enough on its own. Measured on the
/// original WorkBuddy build, and true for Electron apps generally: the app
/// becomes *active* (its name shows in the menu bar) while not one pixel of
/// its window appears, because the window lives on another Space and macOS 14
/// no longer lets a background accessory app pull focus. DeepSeek Harness has
/// the same shape (Electron, `LSUIElement`-free but usually behind), so
/// activation is done in layers and every layer is verified:
///
/// 1. `unhide()` + `activate` -- the ordinary path.
/// 2. Accessibility: set `AXFrontmost`, un-minimise every window and `AXRaise`
///    it. This is what actually crosses a Space or restores a minimised window.
/// 3. LaunchServices `openApplication(activates: true)` -- re-opens the app,
///    which also rebuilds a window the user closed. Only used if 1+2 failed.
public enum HarnessApp {
    public static let bundleID = "com.deepseek.dsh"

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

    public static func runningApplication() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
    }

    public static var isFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID
    }

    public static var isRunning: Bool {
        runningApplication() != nil
    }

    private static func visibleWindowCount(pid: pid_t) -> Int {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return 0
        }
        return list.filter { window in
            guard (window[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (window[kCGWindowLayer as String] as? Int) == 0,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let height = bounds["Height"] as? Double,
                  let width = bounds["Width"] as? Double
            else { return false }
            // Ignore the 1px helper/tooltip windows.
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

    /// Start DeepSeek Harness and make sure it presents a window.
    ///
    /// A cold Electron start here takes ~8-10 seconds (observed: launched at
    /// 13:27:36, the process appeared at 13:27:45). Declaring failure after two
    /// seconds and firing four more launches only made the Dock icon bounce and
    /// left the eventually-started app un-focused. So: launch once, wait, and
    /// only then activate/raise it.
    /// Start DeepSeek Harness and wait for its window.
    ///
    /// Launch through NSWorkspace/open, not `dsh://`: measured here, a URL
    /// request alone could sit for 28 seconds without starting a cold app,
    /// while `open -b` started it immediately. The URL is then used only to
    /// nudge the *running* app into showing its window.
    private static var launching: [String: Date] = [:]
    private static var polling: Set<String> = []
    private static var unresolvable: Set<String> = []
    private static let retryDelays: [TimeInterval] = [0.25, 0.6, 1.2, 2.2, 3.6]
    private static let launchDeadline: TimeInterval = 8
    private static let pollInterval: TimeInterval = 0.35

    /// Activate DeepSeek Harness, or cold start it with a polled, multi-channel
    /// launch. A single `openApplication` can be silently dropped for a
    /// background accessory app, and Electron registers the process before it
    /// has a window, so "request sent" and "one 0.35s check" are not verdicts.
    public static func activate(log: @escaping (String) -> Void) {
        if let running = runningApplication(), !running.isTerminated {
            bringForward(running, attempt: 0, log: log)
            return
        }
        if let startedAt = launching[bundleID] {
            log("DeepSeek Harness 正在启动（已 \(String(format: "%.1f", Date().timeIntervalSince(startedAt)))s），继续等待窗口")
            startPolling(log: log)
            return
        }
        coldStart(log: log)
    }

    public static func launch(log: @escaping (String) -> Void) {
        if launching[bundleID] != nil {
            startPolling(log: log)
            return
        }
        coldStart(log: log)
    }

    /// Channel 1: NSWorkspace. Its completion is only a hint; the poll loop
    /// decides whether the process actually exists.
    private static func coldStart(log: @escaping (String) -> Void) {
        launching[bundleID] = Date()
        log("冷启动 DeepSeek Harness [\(bundleID)]")
        if let url = applicationURL() {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.createsNewApplicationInstance = false
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { running, error in
                DispatchQueue.main.async {
                    if let error {
                        log("NSWorkspace 启动失败：\(error.localizedDescription)")
                    } else if let running {
                        log("NSWorkspace 已拉起 DeepSeek Harness (pid \(running.processIdentifier))")
                    } else {
                        log("NSWorkspace 没有返回应用")
                    }
                }
            }
        } else {
            // LaunchServices cache can be stale; a nil URL is not proof that
            // the app is missing. Channel 2 launches by bundle id regardless.
            log("LaunchServices 查不到 DeepSeek Harness 路径，先试 open -b")
        }
        startPolling(log: log)
    }

    private static func startPolling(log: @escaping (String) -> Void) {
        guard !polling.contains(bundleID) else { return }
        polling.insert(bundleID)
        waitForLaunch(attempt: 0, log: log)
    }

    private static func waitForLaunch(attempt: Int, log: @escaping (String) -> Void) {
        guard let startedAt = launching[bundleID] else {
            polling.remove(bundleID)
            return
        }
        if let running = runningApplication(), !running.isTerminated {
            polling.remove(bundleID)
            log("DeepSeek Harness 进程已出现 (pid \(running.processIdentifier))，开始引导到前台")
            bringForward(running, attempt: 0, log: log)
            return
        }
        let waited = Date().timeIntervalSince(startedAt)
        if applicationURL() == nil, unresolvable.contains(bundleID) {
            abandon(reason: "LaunchServices 找不到这个 App", log: log)
            return
        }
        if waited > launchDeadline {
            abandon(reason: "\(Int(launchDeadline))s 内没出现", log: log)
            return
        }
        switch attempt {
        case 5:
            openByBundleID(log: log)
        case 15:
            openByURL(log: log)
        default:
            break
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + pollInterval) {
            waitForLaunch(attempt: attempt + 1, log: log)
        }
    }

    private static func openByBundleID(log: @escaping (String) -> Void) {
        log("改用 open -b \(bundleID) 再启动一次")
        let status = runOpen(["-b", bundleID], log: log)
        if status == 0 {
            unresolvable.remove(bundleID)
        } else {
            unresolvable.insert(bundleID)
        }
    }

    private static func openByURL(log: @escaping (String) -> Void) {
        guard let url = applicationURL() else { return }
        log("改用 open -a 再启动一次")
        runOpen(["-a", url.path], log: log)
    }

    private static func abandon(reason: String, log: @escaping (String) -> Void) {
        launching[bundleID] = nil
        polling.remove(bundleID)
        log("DeepSeek Harness 启动较慢（\(reason)），先不打扰；可再按一次侧键")
    }

    /// Pulls a running app forward and keeps checking: "started" is not
    /// "visible". DSH's close button only hides its window, and its AX tree
    /// still reports that hidden window, so both the on-screen count and a
    /// LaunchServices reopen are used.
    private static func bringForward(_ running: NSRunningApplication, attempt: Int, log: @escaping (String) -> Void) {
        guard !running.isTerminated else {
            if launching[bundleID] == nil { coldStart(log: log) }
            return
        }
        let visible = visibleWindowCount(pid: running.processIdentifier)
        if isFrontmost, visible > 0 {
            log("DeepSeek Harness 已在前台")
            // Frontmost is not the same as alive: a quitting app can report
            // frontmost for a fraction of a second.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                guard let still = runningApplication(), !still.isTerminated else {
                    log("DeepSeek Harness 刚才已经退出，重新启动")
                    launching[bundleID] = nil
                    polling.remove(bundleID)
                    coldStart(log: log)
                    return
                }
                launching[bundleID] = nil
                polling.remove(bundleID)
            }
            return
        }

        if running.isHidden { running.unhide() }
        let activated = running.activate(options: [.activateAllWindows])
        let raised = raiseWindows(pid: running.processIdentifier, log: log)
        // The open-url handler calls window.show(), which reveals a window
        // hidden by DSH's close button.
        openURL("dsh://open", log: log)
        // Electron can expose no AX windows; a LaunchServices reopen is then
        // the only lever that focuses the main window.
        if visible == 0 && raised == 0 {
            reopen(log: log)
        }
        log("activate=\(activated) axRaise=\(raised)（第 \(attempt + 1) 次尝试）")

        guard attempt < retryDelays.count else {
            log("DeepSeek Harness 仍然没能到前台，请手动切一次")
            launching[bundleID] = nil
            polling.remove(bundleID)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelays[attempt]) {
            if let again = runningApplication() {
                bringForward(again, attempt: attempt + 1, log: log)
            } else if launching[bundleID] != nil {
                startPolling(log: log)
            }
        }
    }

    private static func openURL(_ string: String, log: @escaping (String) -> Void) -> Bool {
        guard let url = URL(string: string) else { return false }
        let opened = NSWorkspace.shared.open(url)
        log("open \(string) -> \(opened)")
        return opened
    }

    /// Last-resort launcher: `/usr/bin/open` is the same path Finder uses and
    /// does not depend on our NSWorkspace configuration.
    @discardableResult
    private static func runOpen(_ arguments: [String], log: @escaping (String) -> Void) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = arguments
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
        log("/usr/bin/open \(arguments.joined(separator: " ")) -> \(process.terminationStatus) \(output)")
        return process.terminationStatus
    }

    private static func reopen(log: @escaping (String) -> Void) {
        guard let url = applicationURL() else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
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
