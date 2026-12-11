import AppKit
import SwiftUI
import IOKit.hid
import HarnessLightCore

// Hook mode is deliberately headless: no AppKit window, no stdout output.
if CommandLine.arguments.contains("--hook") {
    StatusCLI.run(statusDirectory: SupportPaths.statusDirectory)
    exit(0)
}

// Headless bridge helpers: usable from scripts and from Diagnostics, and the
// only way to test installation without clicking through the UI.
if CommandLine.arguments.contains("--bridge-status") {
    let installer = BridgeInstaller()
    let bridge = BridgeClient()
    let status = installer.status(bridge: bridge)
    let health = bridge.health()
    print("bridge: \(status.online ? "online" : health.isOnline ? "online" : "offline")")
    if let heartbeat = health.heartbeat {
        print("version: \(heartbeat.version)")
        print("current: \(heartbeat.current?.name ?? "?") (\(heartbeat.current?.provider ?? "?")/\(heartbeat.current?.model ?? "?"))")
        print("models: \(heartbeat.models?.map(\.name).joined(separator: ", ") ?? "-")")
    }
    print("installed-in-profile: \(status.inProfile)")
    print("staged: \(status.staged) at \(status.pluginURL.path)")
    print("profile: \(status.profileDirectory.path)")
    print("heartbeat: \(SupportPaths.bridgeHeartbeatFile.path)")
    exit(0)
}

if let flag = CommandLine.arguments.firstIndex(of: "--install-plugin-for-user"),
   flag + 1 < CommandLine.arguments.count {
    let home = URL(fileURLWithPath: CommandLine.arguments[flag + 1], isDirectory: true)
    do {
        let path = try BridgeInstaller().installForUser(home: home)
        print("plugin installed: \(path)")
        exit(0)
    } catch {
        print("plugin install failed: \(error.localizedDescription)")
        exit(1)
    }
}

if CommandLine.arguments.contains("--install-bridge") {
    do {
        let installer = BridgeInstaller()
        let url = try installer.stage()
        print("staged: \(url.path)")
        print("next: DeepSeek Harness → Plugins → Add plugin → choose that folder")
        print("then restart DeepSeek Harness")
        exit(0)
    } catch {
        print("staging failed: \(error.localizedDescription)")
        exit(1)
    }
}

// Opens every VID 0x3837 interface directly and prints all input reports.
if let flag = CommandLine.arguments.firstIndex(of: "--vendor-dump") {
    setvbuf(stdout, nil, _IOLBF, 0)
    let seconds = flag + 1 < CommandLine.arguments.count ? (Double(CommandLine.arguments[flag + 1]) ?? 30) : 30
    let matching = IOServiceMatching("IOHIDDevice")
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == kIOReturnSuccess else {
        print("enumerate failed"); exit(1)
    }
    var devices: [IOHIDDevice] = []
    var buffers: [UnsafeMutablePointer<UInt8>] = []
    var service = IOIteratorNext(iterator)
    while service != 0 {
        let current = service
        service = IOIteratorNext(iterator)
        defer { IOObjectRelease(current) }
        let vid = (IORegistryEntryCreateCFProperty(current, kIOHIDVendorIDKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.intValue ?? 0
        guard vid == 0x3837 else { continue }
        guard let device = IOHIDDeviceCreate(kCFAllocatorDefault, current) else { continue }
        let page = (IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? NSNumber)?.intValue ?? -1
        let usage = (IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? NSNumber)?.intValue ?? -1
        let result = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        print(String(format: "open page=%04X usage=%04X -> 0x%08X", page, usage, result))
        guard result == kIOReturnSuccess else { continue }
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 1024)
        buffers.append(buffer)
        IOHIDDeviceRegisterInputReportCallback(device, buffer, 1024, vendorDumpCallback, nil)
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        devices.append(device)
    }
    IOObjectRelease(iterator)
    print("dumping \(devices.count) interfaces for \(Int(seconds))s — press the side key and turn the wheel once")
    fflush(stdout)
    CFRunLoopRunInMode(CFRunLoopMode.defaultMode, seconds, false)
    exit(0)
}

// Listens on every VID 0x3837 interface for a few seconds and prints reports
// that are not our own QHW commands. Used to find which interface carries the
// side-key event on a given firmware.
func vendorDumpCallback(
    _ context: UnsafeMutableRawPointer?,
    _ result: IOReturn,
    _ sender: UnsafeMutableRawPointer?,
    _ type: IOHIDReportType,
    _ reportID: UInt32,
    _ report: UnsafeMutablePointer<UInt8>,
    _ length: CFIndex
) {
    guard let sender, length > 0 else { return }
    let device = Unmanaged<IOHIDDevice>.fromOpaque(sender).takeUnretainedValue()
    let page = (IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? NSNumber)?.intValue ?? -1
    let usage = (IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? NSNumber)?.intValue ?? -1
    let bytes = Array(UnsafeBufferPointer(start: report, count: Int(length)))
    let head = bytes.prefix(16).map { String(format: "%02X", $0) }.joined(separator: " ")
    print("DUMP page=\(String(format: "%04X", page)) usage=\(String(format: "%04X", usage)) id=\(reportID) len=\(length) [\(head)]")
    fflush(stdout)
}

let probeKnownCommands: Set<Int> = [34, 512, 770, 771, 779, 783]
if let flag = CommandLine.arguments.firstIndex(of: "--vendor-probe") {
    setvbuf(stdout, nil, _IOLBF, 0)
    let seconds = flag + 1 < CommandLine.arguments.count ? (Double(CommandLine.arguments[flag + 1]) ?? 20) : 20
    let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    IOHIDManagerSetDeviceMatching(manager, [kIOHIDVendorIDKey: 0x3837] as CFDictionary)
    let opened = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    print("probe open: \(opened)")
    guard opened == kIOReturnSuccess else { exit(1) }
    let callback: IOHIDReportCallback = { _, _, sender, _, reportID, report, length in
        guard let sender, length > 0 else { return }
        let device = Unmanaged<IOHIDDevice>.fromOpaque(sender).takeUnretainedValue()
        let page = (IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? NSNumber)?.intValue ?? -1
        let usage = (IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? NSNumber)?.intValue ?? -1
        let bytes = Array(UnsafeBufferPointer(start: report, count: Int(length)))
        let command = bytes.count > 5 ? Int(bytes[4]) | Int(bytes[5]) << 8 : -1
        if probeKnownCommands.contains(command) { return }
        let head = bytes.prefix(32).map { String(format: "%02X", $0) }.joined(separator: " ")
        print("report page=\(String(format: "%04X", page)) usage=\(String(format: "%04X", usage)) id=\(reportID) len=\(length) cmd=\(command) [\(head)]")
    }
    IOHIDManagerRegisterInputReportCallback(manager, callback, nil)
    IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
    print("listening \(Int(seconds))s — press the side key and turn the wheel once")
    fflush(stdout)
    CFRunLoopRunInMode(CFRunLoopMode.defaultMode, seconds, false)
    exit(0)
}

if let flag = CommandLine.arguments.firstIndex(of: "--wheel-test"),
   flag + 1 < CommandLine.arguments.count,
   let delta = Int(CommandLine.arguments[flag + 1]) {
    let switcher = ModelSwitcher()
    let done = DispatchSemaphore(value: 0)
    switcher.onLog = { print("log: \($0)") }
    switcher.onResult = { message in
        print("result: \(message)")
        done.signal()
    }
    switcher.step(delta, field: "reasoning")
    _ = done.wait(timeout: .now() + 6)
    exit(0)
}

if let flag = CommandLine.arguments.firstIndex(of: "--wheel-burst"),
   flag + 2 < CommandLine.arguments.count,
   let count = Int(CommandLine.arguments[flag + 1]),
   let gap = UInt32(CommandLine.arguments[flag + 2]) {
    // Simulates one continuous slide: N notches spaced `gap` ms apart.
    let switcher = ModelSwitcher()
    let done = DispatchSemaphore(value: 0)
    var results = 0
    switcher.onLog = { print("log: \($0)") }
    switcher.onResult = { message in
        results += 1
        print("result #\(results): \(message)")
        done.signal()
    }
    for _ in 0..<count {
        switcher.step(1, field: "reasoning")
        usleep(gap * 1000)
    }
    _ = done.wait(timeout: .now() + 6)
    print("notches=\(count) results=\(results) (expected 1 for one slide)")
    exit(0)
}

if CommandLine.arguments.contains("--balance") {
    let client = BridgeClient()
    switch client.sendBalance() {
    case .success(let response):
        let amount = response.balance.map { String(format: "%.2f", $0) } ?? "?"
        print("balance: \(amount) \(response.currency ?? "")")
    case .failure(let error):
        print("balance failed: \(error.localizedDescription)")
    }
    exit(0)
}

if let flag = CommandLine.arguments.firstIndex(of: "--model-step"),
   flag + 1 < CommandLine.arguments.count,
   let delta = Int(CommandLine.arguments[flag + 1]) {
    let bridge = BridgeClient()
    let heartbeat = bridge.health().heartbeat
    let pid = HarnessApp.runningApplication()?.processIdentifier
    let title = pid.flatMap { HarnessApp.currentWindowTitle(pid: $0) }
    let sessionId = heartbeat?.sessionId(forWindowTitle: title)
    print("window title: \(title ?? "-")")
    print("target session: \(sessionId ?? "auto")")
    switch bridge.sendStep(delta: delta, field: "reasoning", sessionId: sessionId) {
    case .success(let response):
        print("ok: \(response.summary) (\(response.provider ?? "?")/\(response.model ?? "?"))")
        exit(0)
    case .failure(let error):
        print("failed: \(error.localizedDescription)")
        exit(1)
    }
}

if CommandLine.arguments.contains("--hotkey-test") {
    let source = CGEventSource(stateID: .hidSystemState)
    let down = CGEvent(keyboardEventSource: source, virtualKey: 0x02, keyDown: true) // kVK_ANSI_D
    down?.flags = [.maskControl, .maskAlternate, .maskShift]
    down?.post(tap: .cghidEventTap)
    usleep(80_000)
    let up = CGEvent(keyboardEventSource: source, virtualKey: 0x02, keyDown: false)
    up?.flags = [.maskControl, .maskAlternate, .maskShift]
    up?.post(tap: .cghidEventTap)
    exit(0)
}

if CommandLine.arguments.contains("--ax-probe") {
    print("accessibility trusted: \(AXIsProcessTrusted())")
    print("app url: \(HarnessApp.applicationURL()?.path ?? "nil")")
    if let running = HarnessApp.runningApplication() {
        print("pid: \(running.processIdentifier) hidden=\(running.isHidden) active=\(running.isActive)")
        print("window titles: \(HarnessApp.windowTitles(pid: running.processIdentifier))")
        for line in HarnessApp.probeWindows(pid: running.processIdentifier) { print("AX window: \(line)") }
    } else {
        print("DeepSeek Harness not running")
    }
    exit(0)
}

if let flag = CommandLine.arguments.firstIndex(of: "--launch-test") {
    let next = flag + 1 < CommandLine.arguments.count ? CommandLine.arguments[flag + 1] : nil
    if let id = next, !id.hasPrefix("-") {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else {
            print("no url for \(id)")
            exit(1)
        }
        print("url: \(url.path)")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { app, error in
            print("launched pid=\(app?.processIdentifier ?? -1) error=\(error?.localizedDescription ?? "none")")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                print("frontmost: \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none")")
                exit(0)
            }
        }
        RunLoop.main.run()
    }

    // No bundle id: trace our own cold start exactly as the side key runs it.
    // `killall "DeepSeek Harness"` first; the log shows whether a process
    // appeared, how long it lived, and what each launch channel did.
    let start = Date()
    func stamp() -> String { String(format: "%6.2fs", Date().timeIntervalSince(start)) }
    print("[\(stamp())] processes: \(HarnessApp.processes().map { $0.pid })")
    print("[\(stamp())] url: \(HarnessApp.applicationURL()?.path ?? "nil")")
    HarnessApp.launch { message in
        print("[\(stamp())] \(message)")
    }
    RunLoop.main.run(until: Date().addingTimeInterval(20))
    print("[\(stamp())] processes: \(HarnessApp.processes().map { $0.pid })")
    print("[\(stamp())] frontmost: \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none")")
    exit(0)
}

if CommandLine.arguments.contains("--ax-minimize") {
    guard let running = HarnessApp.runningApplication() else { print("not running"); exit(1) }
    _ = HarnessApp.setMinimized(pid: running.processIdentifier, true) { print($0) }
    exit(0)
}

if CommandLine.arguments.contains("--activate-test") {
    HarnessApp.activate { print("activate: \($0)") }
    RunLoop.main.run(until: Date().addingTimeInterval(2.5))
    print("frontmost: \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none")")
    exit(0)
}

if CommandLine.arguments.contains("--toggle-test") {
    HarnessApp.toggle { print("toggle: \($0)") }
    RunLoop.main.run(until: Date().addingTimeInterval(3.0))
    print("frontmost: \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none")")
    exit(0)
}

if let flag = CommandLine.arguments.firstIndex(of: "--official-mode") {
    let action = flag + 1 < CommandLine.arguments.count ? CommandLine.arguments[flag + 1] : "status"
    var prefs = PreferencesStore.load()
    let target = action == "on" ? true : (action == "off" ? false : prefs.officialMode)
    if action == "on" || action == "off" {
        prefs.officialMode = target
        PreferencesStore.save(prefs)
    }
    let controller = LightingController()
    controller.update(preferences: prefs)
    _ = controller.refreshConnection()
    controller.setOfficialMode(target, preferences: prefs)
    print("official mode: \(target)")
    RunLoop.main.run(until: Date().addingTimeInterval(1.0))
    controller.persistLogs()
    exit(0)
}

if let flag = CommandLine.arguments.firstIndex(of: "--demo"),
   flag + 1 < CommandLine.arguments.count {
    // Light show: `--demo execution 4` asks the running app to show one state
    // for N seconds. It writes a request file, never the device, because a
    // second HID writer would fight the app for the keyboard.
    let kind = CommandLine.arguments[flag + 1]
    let seconds = flag + 2 < CommandLine.arguments.count
        ? (Double(CommandLine.arguments[flag + 2]) ?? 4) : 4
    let request: [String: Any] = ["kind": kind, "until": Date().timeIntervalSince1970 + seconds]
    let dir = SupportPaths.applicationSupport
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    if let data = try? JSONSerialization.data(withJSONObject: request) {
        try? data.write(to: SupportPaths.demoRequestFile, options: .atomic)
        print("demo: \(kind) for \(Int(seconds))s")
        exit(0)
    }
    print("demo: could not write the request")
    exit(1)
}

if CommandLine.arguments.contains("--side-log") {
    // Prints the side-key trail from the diagnostics log: the fastest way to
    // see whether a press reached the app, and how far apart two presses were.
    let path = SupportPaths.diagnosticsLog
    if let text = try? String(contentsOf: path, encoding: .utf8) {
        let keys = ["侧键", "side key", "双击", "间隔"]
        let lines = text.components(separatedBy: .newlines)
            .filter { line in keys.contains { line.contains($0) } }
            .suffix(30)
        print(lines.joined(separator: "\n"))
    } else {
        print("no log at \(path.path)")
    }
    exit(0)
}

if let flag = CommandLine.arguments.firstIndex(of: "--login-item") {
    let action = flag + 1 < CommandLine.arguments.count ? CommandLine.arguments[flag + 1] : "status"
    switch action {
    case "on", "off":
        let result = LoginLaunch.setEnabled(action == "on")
        print("login item -> \(result)")
    default:
        print("login item status: \(LoginLaunch.status)")
    }
    exit(0)
}

if CommandLine.arguments.contains("--version") {
    print("迈从滑祖器 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")")
    exit(0)
}

// Headless HID probe: prints every enumerated interface and which one the
// matcher picks. Lets a user explain a "keyboard disconnected" report.
if CommandLine.arguments.contains("--probe") {
    let controller = HIDController()
    do {
        let devices = try controller.discover()
        for descriptor in devices {
            print(String(
                format: "%04x:%04x usage=%04x/%04x out=%3d bus=%@ %@",
                descriptor.vendorID, descriptor.productID,
                descriptor.usagePage, descriptor.usage,
                descriptor.maxOutputReportSize, descriptor.bus.rawValue,
                descriptor.product
            ))
        }
        switch HIDController.select(devices) {
        case .success(let descriptor):
            print("SELECTED: \(descriptor.redactedDescription)")
        case .failure(let error):
            print("SELECT FAILED: \(error)")
        }
    } catch {
        print("ENUMERATION FAILED: \(error)")
    }
    exit(0)
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let state = AppState()
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var settingsWindow: NSWindow?
    private var diagnosticsWindow: NSWindow?
    private var previewPanel: NSPanel?
    private var imageTimer: Timer?
    /// Signature of the last dot that was drawn; lets a steady look skip redraws.
    private var lastStatusSignature = ""
    private var keyRescanTimer: Timer?
    private let keyboardMonitor = KeyboardMonitor()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        buildStatusItem()
        state.start()
        applyStyle()
        startKeyboardMonitor()

        // 20 fps: the dot animates with the same phases as the bar, so it needs
        // the same frame rate. Steady looks are skipped inside the tick.
        imageTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 20.0, repeats: true) { [weak self] _ in
            self?.refreshStatusImage()
        }
        imageTimer?.tolerance = 0.01
        NotificationCenter.default.addObserver(
            self, selector: #selector(openSettings), name: .openSettings, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(openDiagnostics), name: .openDiagnostics, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(openPreview), name: .openPreview, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(summonHarness), name: GlobalHotKey.pressed, object: nil
        )
        GlobalHotKey.shared.register { [weak self] message in
            self?.state.lighting.note(message)
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(previewPanelWillClose(_:)),
            name: NSWindow.willCloseNotification, object: nil
        )
        refreshStatusImage()

        // Internal verification hook: exercises the real quit path so a
        // regression in termination can be caught without clicking the menu.
        if ProcessInfo.processInfo.environment["HARNESS_TEST_STATUS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, let button = self.statusItem.button, let window = button.window else {
                    print("status item: no window")
                    NSApp.terminate(nil)
                    return
                }
                print("status item: visible=\(window.isVisible) frame=\(window.frame) image=\(String(describing: button.image?.size)) screen=\(String(describing: window.screen?.frame))")
                NSApp.terminate(nil)
            }
        }
        if ProcessInfo.processInfo.environment["WBL_TEST_QUIT"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.state.quit()
            }
        }
        // Internal: renders the status dot sheet (all four looks at 6x) to a
        // file and quits, so the icon can be inspected without the menu bar.
        if let path = ProcessInfo.processInfo.environment["WBL_TEST_ICON_SHEET"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self else { return }
                let sheet = StatusIcon.sheet(
                    preferences: self.state.preferences,
                    time: Date().timeIntervalSinceReferenceDate
                )
                if let tiff = sheet.tiffRepresentation,
                   let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path))
                    print("icon sheet -> \(path)")
                }
                NSApp.terminate(nil)
            }
        }
        // Internal: pins the dot to one state so each look can be inspected in
        // the real menu bar (idle / execution / attention / completion).
        if let name = ProcessInfo.processInfo.environment["WBL_TEST_ICON_STATE"] {
            let pinned: AggregateState
            switch name {
            case "execution": pinned = .signal(.execution, state.preferences.appearance(for: .execution))
            case "attention": pinned = .signal(.attention, state.preferences.appearance(for: .attention))
            case "completion": pinned = .signal(.completion, state.preferences.appearance(for: .completion))
            default: pinned = .off
            }
            state.previewState = pinned
        }
        // Internal: open the settings window straight away, so the layout can be
        // screenshotted without clicking through the status item.
        if ProcessInfo.processInfo.environment["WBL_TEST_SETTINGS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.openSettings()
            }
        }
        // Opens the light-test panel, then quits while it is still on screen:
        // reproduces the reported freeze scenario end to end.
        if ProcessInfo.processInfo.environment["WBL_TEST_PREVIEW_QUIT"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                self.openPreview()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    self.state.quit()
                }
            }
        }
    }

    /// The side key opens DeepSeek Harness, the wheel steps through its model
    /// catalog. Both gestures come from the keyboard itself, so they also work
    /// while Harness Light is in the background.
    private func startKeyboardMonitor() {
        state.modelSwitcher.onResult = { [weak self] message in
            self?.state.modelResult = message
        }
        state.modelSwitcher.onLog = { [weak self] message in
            self?.state.lighting.note("model: \(message)")
        }

        keyboardMonitor.onDiagnostic = { [weak self] text in
            self?.state.lighting.note(text)
        }
        keyboardMonitor.onEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .wheel(let delta):
                // Official mode: the wheel belongs to M HUB / the keyboard.
                guard !self.state.preferences.officialMode else { return }
                guard self.state.preferences.modelSwitchEnabled else { return }
                let action = self.state.preferences.wheelAction
                self.state.lighting.note("wheel \(delta) -> \(action.rawValue) step")
                self.state.modelSwitcher.step(delta, field: action.rawValue)
            case .sideKey(let mode):
                guard !self.state.preferences.officialMode else {
                    self.state.lighting.note("side key ignored (official mode)")
                    return
                }
                self.handleSideKey(wheelMode: mode)
            case .summon(let previousMuted):
                guard !self.state.preferences.officialMode else {
                    self.state.lighting.note("consumer side key ignored (official mode)")
                    return
                }
                self.state.lighting.note("consumer side key -> open DeepSeek Harness")
                // The system processes the mute key too; put the audio back.
                if let previousMuted {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        if let current = SystemAudio.isMuted, current != previousMuted {
                            let restored = SystemAudio.setMuted(previousMuted)
                            self.state.lighting.note("audio mute restored to \(previousMuted ? "muted" : "unmuted") -> \(restored)")
                        }
                    }
                }
                HarnessApp.toggle { [weak self] message in
                    self?.state.lighting.note("side key: \(message)")
                }
            }
        }
        keyboardMonitor.onWheelModeDrift = { [weak self] in
            self?.state.lighting.forceWheelMode(2)
        }
        keyboardMonitor.start()
        state.refreshPermissions()

        // Ask once, with the system prompt, when Accessibility is missing.
        // Without this the app never appears in the list on a fresh install and
        // the user has no way to switch it on. Tests can suppress the prompt so
        // a screenshot is not covered by a modal dialog.
        let suppressPrompt = ProcessInfo.processInfo.environment["HARNESS_TEST_NO_PROMPT"] == "1"
        if !PermissionCenter.accessibility.isGranted, !suppressPrompt {
            PermissionCenter.requestAccessibility()
        }
        // The wheel is read through IOHIDManager, which needs Input Monitoring.
        // The side key (direct IOHIDDeviceOpen) does not; this prompt is for the
        // wheel only.
        if !PermissionCenter.inputMonitoring.isGranted, !suppressPrompt {
            PermissionCenter.requestInputMonitoring()
        }
    }

    /// Global shortcut fallback: the 2.4G firmware does not report the side
    /// key, so this is the only wired-or-wireless way to summon Harness.
    @objc private func summonHarness() {
        state.lighting.note("global hotkey -> open DeepSeek Harness")
        HarnessApp.activate { [weak self] message in
            self?.state.lighting.note("hotkey: \(message)")
        }
    }

    private var lastSideKeyAt = Date.distantPast
    private var sideKeySuppressedUntil = Date.distantPast

    /// The side key opens DeepSeek Harness.
    ///
    /// The firmware repeats the frame while the key is held, and writing the
    /// wheel mode back produces the same report, so both are debounced here.
    private func handleSideKey(wheelMode: UInt8) {
        let now = Date()
        guard now >= sideKeySuppressedUntil else { return }
        guard now.timeIntervalSince(lastSideKeyAt) > 0.4 else { return }
        lastSideKeyAt = now
        let modeText = wheelMode == 0xFF ? "button event" : "wheel mode \(wheelMode)"
        state.lighting.note("side key pressed (\(modeText)) -> toggle DeepSeek Harness")
        HarnessApp.toggle { [weak self] message in
            self?.state.lighting.note("side key: \(message)")
        }
        // Restore "wheel" mode, otherwise the next wheel notch reports as a
        // volume key and the model switching stops working.
        sideKeySuppressedUntil = now.addingTimeInterval(1.2)
        state.lighting.forceWheelMode(2)
        // The mode command rewrites device state; put the bar back on the
        // current signal instead of leaving it to the firmware.
        state.reassertLight()
    }

    private func buildStatusItem() {        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePopover)
        popover = NSPopover()
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 300, height: 310)
        popover.contentViewController = NSHostingController(
            rootView: MenuBarContent().environmentObject(state)
        )
    }

    private func refreshStatusImage() {
        // A preview wins over the live state, so the dot shows exactly what the
        // keyboard is being told to show right now.
        let shown = state.previewState ?? state.aggregate
        let animated = StatusIcon.isAnimated(shown, preferences: state.preferences)
        let signature = statusSignature(for: shown)
        let changed = signature != lastStatusSignature
        lastStatusSignature = signature

        // A steady dot only needs redrawing when it actually changes; an
        // animated one (flow / progress / breathe) is redrawn every tick.
        guard animated || changed || statusItem.button?.image == nil else { return }

        statusItem.button?.image = StatusIcon.image(
            for: shown,
            preferences: state.preferences,
            time: Date().timeIntervalSinceReferenceDate,
            appearance: statusItem.button?.effectiveAppearance
        )
        if changed { statusItem.button?.toolTip = statusTooltip(for: shown) }
    }

    private func statusSignature(for aggregate: AggregateState) -> String {
        let look: SignalAppearance
        let name: String
        switch aggregate {
        case .off:
            look = state.preferences.idle
            name = "idle"
        case .signal(let kind, let appearance):
            look = appearance
            name = kind.rawValue
        }
        return [
            name, look.enabled ? "1" : "0", look.color.hex, "\(look.brightness)",
            look.effect.rawValue, "\(look.speed)", "\(look.direction)",
            look.randomPalette ? "1" : "0",
        ].joined(separator: "|")
    }

    private func statusTooltip(for aggregate: AggregateState) -> String {
        let key: String
        switch aggregate {
        case .off: key = "menu.off"
        case .signal(let kind, _):
            switch kind {
            case .execution: key = "menu.execution"
            case .attention: key = "menu.attention"
            case .completion: key = "menu.completion"
            }
        }
        return "\(state.tr("app.name")) · \(state.tr(key))"
    }

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown { popover.performClose(nil) }
        else {
            state.refreshPermissions()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    @objc func openSettings() {
        popover.performClose(nil)
        if settingsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 520, height: 520),
                styleMask: [.titled, .closable, .miniaturizable],
                backing: .buffered, defer: false
            )
            window.title = "迈从滑祖器"
            window.center()
            window.contentViewController = NSHostingController(
                rootView: SettingsView().environmentObject(state)
            )
            window.isReleasedWhenClosed = false
            settingsWindow = window
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openDiagnostics() {
        popover.performClose(nil)
        if diagnosticsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                styleMask: [.titled, .closable],
                backing: .buffered, defer: false
            )
            window.title = "Diagnostics"
            window.center()
            window.contentViewController = NSHostingController(
                rootView: DiagnosticsView().environmentObject(state)
            )
            window.isReleasedWhenClosed = false
            diagnosticsWindow = window
        }
        diagnosticsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openPreview() {
        popover.performClose(nil)
        // Reuse the panel if one is already open; never stack modal sessions.
        if let existing = previewPanel, existing.isVisible {
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 330),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        panel.title = "Light test"
        panel.isReleasedWhenClosed = false
        panel.contentViewController = NSHostingController(
            rootView: PreviewView().environmentObject(state)
        )
        panel.center()
        previewPanel = panel
        // A plain, non-modal panel keeps the menu bar and Quit responsive.
        // runModal()/beginSheet() blocked termination when the test was open.
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func previewPanelWillClose(_ notification: Notification) {
        guard let panel = notification.object as? NSPanel, panel === previewPanel else { return }
        previewPanel = nil
        state.stopPreview()
    }

    private func applyStyle() {
        switch state.preferences.style {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // A menu-bar app can be left with a transient popover or a sheet in flight.
    // Never let those delay an explicit quit.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        imageTimer?.invalidate()
        imageTimer = nil
        keyRescanTimer?.invalidate()
        keyRescanTimer = nil
        popover.performClose(nil)
    }
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.run()
