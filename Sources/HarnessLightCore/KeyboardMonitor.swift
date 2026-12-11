import Foundation
import AppKit
import CoreGraphics
import IOKit
import IOKit.hid

/// Something the user did on the keyboard that the app cares about.
public enum KeyboardEvent: Equatable, Sendable {
    /// One notch of the keyboard's wheel (+1 up, -1 down).
    case wheel(delta: Int)
    /// The side key was pressed; carries the new firmware wheel mode.
    case sideKey(wheelMode: UInt8)
    /// A consumer-control key the user mapped to the side key (M HUB's mute).
    /// Carries the mute state seen when the report arrived, so the app can put
    /// the audio back after using the key as a summon gesture.
    case summon(previousMuted: Bool?)
}

/// Parsing for the side key's vendor event.
///
/// The firmware wires the side key as "toggle the wheel mode", so it has no HID
/// keycode: it emits an EVENT_MANUAL_REPORT (command 1792, flags 1) on the ff80
/// interface whose change bitmap has bit 0x4000 set and whose byte 26 carries
/// the new wheel mode (0 volume / 1 brightness / 2 wheel).
public enum VendorEvent {
    /// 2.4G firmware: command 0x0700 (1792), flags 1, bitmap bit 0x4000, new
    /// wheel mode in byte 26.
    public static func sideKeyWheelMode(in bytes: [UInt8]) -> UInt8? {
        guard bytes.count >= 27, bytes[0] == 0x4D, bytes[2] == 0x01 else { return nil }
        let command = Int(bytes[4]) | Int(bytes[5]) << 8
        guard command == 1792 else { return nil }
        let bitmap = UInt16(bytes[8]) | UInt16(bytes[9]) << 8
        guard bitmap & 0x4000 != 0 else { return nil }
        // The host's own 0x030F (783) wheel-mode write can be echoed back as a
        // 1792 event; that is not a key press.
        guard !WheelModeGuard.isEcho else { return nil }
        return bytes[26]
    }

    /// Wired firmware 0.19: command 0x0702 (1794), payload `[key=0x01,
    /// state]`. One press emits state 0x01 followed by state 0x00; only the
    /// press is the trigger. The frame carries no wheel mode, so callers force
    /// mode 2 after handling it.
    public static func sideKeyButtonPressed(in bytes: [UInt8]) -> Bool {
        guard bytes.count >= 10, bytes[0] == 0x4D, bytes[2] == 0x01 else { return false }
        let command = Int(bytes[4]) | Int(bytes[5]) << 8
        guard command == 1794 else { return false }
        guard Int(bytes[3]) >= 2 else { return false }
        return bytes[8] == 0x01 && bytes[9] == 0x01
    }
}

/// Watches the keyboard's own wheel and side key.
///
/// **Wheel** -- read directly from HID, NOT from a scroll event tap. Measured
/// on this machine, the keyboard's wheel travels on a standard mouse interface
/// (`usage page 0x0001 / usage 0x0002`) as a 5-byte report whose 5th byte is
/// ±1, and -- critically -- it does **not** produce a macOS scroll-wheel event
/// at all. A `CGEventTap` therefore never sees the keyboard wheel, while it
/// *does* see the physical mouse's wheel (cont=0, with acceleration: -1, -2,
/// -9, -13...). That is exactly the bug: the tap was eating the mouse wheel
/// and calling it "switch model".
///
/// The two devices share VID 0x3837 and usage 0001/0002, so they are told
/// apart by product name: the keyboard reports "MCHOSE G87 V3 ...", the mouse
/// "MCHOSE A5 V3 Ultra+". Only the G87 mouse interface is opened and read.
///
/// **Side key** -- a dedicated reader on the ff80 vendor interface, shared
/// process-wide via `SharedVendorDevice` (opening ff80 twice from one process
/// starves both readers).
public final class KeyboardMonitor {
    public var onEvent: ((KeyboardEvent) -> Void)?
    /// Called when the wheel is clearly in media mode (it is sending volume
    /// keys instead of scroll deltas). The owner writes the wheel mode back.
    public var onWheelModeDrift: (() -> Void)?
    public var onDiagnostic: ((String) -> Void)?

    // MARK: Wheel (keyboard mouse interface, HID manager read)

    private var wheelManager: IOHIDManager?
    private var wheelThread: Thread?
    private var wheelRunLoop: CFRunLoop?
    private var lastWheelAt = Date.distantPast
    private var lastForwardButton = false
    /// Time of the last accepted Forward-button press, and the one before it,
    /// so the diagnostic line can report the real interval between presses.
    private var lastForwardFire = Date.distantPast
    private var lastForwardPress: Date?
    /// Last buttons byte seen, so press/release edges can be logged verbatim.
    private var lastButtonsByte: UInt8 = 0
    private var lastDriftFix = Date.distantPast
    private var buttonChanges = 0
    private var harnessFrontmost = false
    private var frontmostTimer: Timer?
    /// Mute state sampled before a consumer side-key press, so the app can put
    /// the audio back after using the key as a summon gesture.
    private var lastKnownMute: Bool?
    private var mutePollTimer: Timer?

    // MARK: Side key (vendor reader)

    private var vendorListener: UUID?
    private var lastSideKeyAt = Date.distantPast
    private var lastPermissionNotice = Date.distantPast

    private static let harnessBundleID = HarnessApp.bundleID

    public init() {}

    public var isRunning: Bool { wheelManager != nil }

    public func start() {
        guard wheelThread == nil else { return }

        // Frontmost tracking needs the main run loop; the wheel reader thread
        // only reads the flag.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.frontmostTimer == nil {
                self.frontmostTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                    self?.harnessFrontmost =
                        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.harnessBundleID
                }
            }
            // Sample mute continuously: when the mute key report arrives the
            // system may already have toggled the device, so the state read at
            // that instant is unusable. The previous sample is the pre-press
            // state.
            self.lastKnownMute = SystemAudio.isMuted
            if self.mutePollTimer == nil {
                self.mutePollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                    self?.lastKnownMute = SystemAudio.isMuted
                }
            }
        }

        startWheelReader()
        startVendorReader()
    }

    public func stop() {
        stopWheelReader()
        stopVendorReader()

        DispatchQueue.main.async { [weak self] in
            self?.frontmostTimer?.invalidate()
            self?.frontmostTimer = nil
            self?.mutePollTimer?.invalidate()
            self?.mutePollTimer = nil
        }
    }

    deinit { stop() }

    // MARK: - Wheel reader (HID)

    private func startWheelReader() {
        // The keyboard's wheel is a boot-mouse interface (usage 0001/0002)
        // held by the HID system under exclusive access, so IOHIDDeviceOpen
        // returns kIOReturnExclusiveAccess (0xE00002E2). IOHIDManagerOpen,
        // however, is granted under Input Monitoring and delivers those
        // reports via a manager-level input callback -- exactly what the probe
        // proved. The physical mouse shares VID 0x3837 and the same usage, so
        // the callback filters by the device's product name ("G87").
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, [kIOHIDVendorIDKey: 0x3837] as CFDictionary)
        let opened = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard opened == kIOReturnSuccess else {
            // Retry quietly: the log should not repeat the same line every two
            // seconds while the user is still in System Settings.
            if Date().timeIntervalSince(lastPermissionNotice) > 30 {
                lastPermissionNotice = Date()
                onDiagnostic?("滚轮监听等待输入监控权限…（在系统设置里开启后会自动生效）")
            }
            scheduleWheelRetry()
            return
        }
        // Keep the manager alive for the life of the process; closing it stops
        // the reports.
        self.wheelManager = manager

        let thread = Thread(target: self, selector: #selector(runWheelReader), object: nil)
        thread.name = "harnesslight.wheel-reader"
        thread.stackSize = 512 * 1024
        thread.start()
        wheelThread = thread
        onDiagnostic?("滚轮监听已启用（HID 直读键盘滚轮）")
    }

    private func scheduleWheelRetry() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, self.wheelManager == nil, self.wheelThread == nil else { return }
            self.startWheelReader()
        }
    }

    @objc private func runWheelReader() {
        wheelRunLoop = CFRunLoopGetCurrent()
        guard let loop = wheelRunLoop, let manager = wheelManager else { return }
        IOHIDManagerRegisterInputReportCallback(
            manager, Self.wheelCallback, Unmanaged.passUnretained(self).toOpaque()
        )
        IOHIDManagerScheduleWithRunLoop(manager, loop, CFRunLoopMode.commonModes.rawValue)
        CFRunLoopRun()
    }

    private static let wheelCallback: IOHIDReportCallback = { context, _, sender, _, _, report, length in
        guard let context, let sender, length > 0 else { return }
        let monitor = Unmanaged<KeyboardMonitor>.fromOpaque(context).takeUnretainedValue()
        let device = Unmanaged<IOHIDDevice>.fromOpaque(sender).takeUnretainedValue()
        let bytes = Array(UnsafeBufferPointer(start: report, count: Int(length)))
        monitor.handleWheelReport(bytes, from: device)
    }

    /// Only the G87's own mouse interface counts. The manager matches every
    /// VID 0x3837 device, so this callback also receives the ff80/ff81/ff70
    /// vendor interfaces (whose QHW echo reports are 64 bytes and whose 5th
    /// byte is a command byte, not a wheel). Two guards keep those out:
    ///   * the report's device must be usage page 0x0001 / usage 0x0002 (a
    ///     mouse), and
    ///   * its product name must be the keyboard ("G87"), not the physical
    ///     mouse ("MCHOSE A5 ...") which shares VID 0x3837.
    private func handleWheelReport(_ bytes: [UInt8], from device: IOHIDDevice) {
        let page = (IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? NSNumber)?.intValue
        let usage = (IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? NSNumber)?.intValue

        // M HUB can map the side key to a consumer key (the user chose Mute).
        // Consumer interface: usage page 0x000C / usage 0x0001; the usage list
        // starts after the report ID and is little-endian.
        if page == 0x000C {
            handleConsumerReport(bytes, usagePage: page ?? 0, usage: usage ?? 0)
            return
        }
        // The side key can be mapped to a normal key in M HUB. F13-F20
        // (usages 0x68...0x6F) are the best target: macOS has no default
        // action for them and they cause no audio/media side effect.
        if page == 0x0001, usage == 0x0006 {
            let head = bytes.prefix(10).map { String(format: "%02X", $0) }.joined(separator: " ")
            let signature = "kbd:\(head)"
            if !loggedConsumerIds.contains(signature) {
                loggedConsumerIds.insert(signature)
                DispatchQueue.main.async { [weak self] in
                    self?.onDiagnostic?("侧键 keyboard 报文 [\(head)]")
                }
            }
            handleFunctionKeyReport(bytes)
            return
        }

        guard page == 0x0001, usage == 0x0002 else { return }

        let product = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? ""
        guard product.localizedCaseInsensitiveContains("g87") else { return }

        // The side key can be mapped to the mouse Forward button (button 5,
        // bit 0x10 of the buttons byte).
        //
        // Edge detection is not enough: if the firmware's release report is
        // coalesced away (or the interface only reports on change and we miss
        // the up), the bit stays set and a second press is invisible. Gate on
        // time instead, so "pressed again later" always registers.
        if bytes.count >= 2 {
            let buttons = bytes[1]
            // Log every change of the buttons byte, press AND release: without
            // the release line there is no way to tell "the key never reports
            // again" apart from "we dropped the second press".
            if buttons != lastButtonsByte {
                lastButtonsByte = buttons
                buttonChanges += 1
                let index = buttonChanges
                let head = bytes.prefix(6).map { String(format: "%02X", $0) }.joined(separator: " ")
                DispatchQueue.main.async { [weak self] in
                    self?.onDiagnostic?(
                        String(format: "侧键 鼠标报文变化 #%d buttons=0x%02X [%@]", index, buttons, head)
                    )
                }
            }
            // A short report (id 3, one usage) carrying a Consumer usage means
            // the wheel is in volume/brightness mode: scrolling is emitting
            // media keys instead of scroll deltas, so the reasoning-level
            // gesture is silently dead. Heal the mode instead of waiting for a
            // side-key press that may never come.
            if bytes.count <= 4, buttons == 0xE9 || buttons == 0xEA || buttons == 0xE2 {
                let now = Date()
                if now.timeIntervalSince(lastDriftFix) > 3 {
                    lastDriftFix = now
                    DispatchQueue.main.async { [weak self] in
                        self?.onDiagnostic?(String(format: "滚轮处于媒体模式（usage=0x%02X），写回滚轮模式 2", buttons))
                        self?.onWheelModeDrift?()
                    }
                }
            }
            let forwardPressed = (buttons & 0x10) != 0
            let now = Date()
            if forwardPressed, now.timeIntervalSince(lastForwardFire) > 0.06 {
                lastForwardFire = now
                let delta = lastForwardPress.map { now.timeIntervalSince($0) } ?? 0
                lastForwardPress = now
                DispatchQueue.main.async { [weak self] in
                    self?.onDiagnostic?(
                        String(format: "侧键 鼠标前进键按下（距上次 %.0f ms）", delta * 1000)
                    )
                    self?.onEvent?(.summon(previousMuted: nil))
                }
            }
            lastForwardButton = forwardPressed
        }

        // A 5-byte boot mouse report: [id, buttons, dx, dy, wheel]. The wheel
        // is the 5th byte, ±1 per notch. A 4-byte report is a move/button.
        guard bytes.count >= 5 else { return }
        let wheel = Int8(bitPattern: bytes[4])
        guard wheel != 0 else { return }

        let delta = wheel > 0 ? 1 : -1
        let now = Date()
        // One report can carry one detent; some firmware sends a follow-up
        // ±1 for the same detent, so only exact duplicates within 4 ms are
        // dropped. Anything slower than that is a real notch and must step.
        guard now.timeIntervalSince(lastWheelAt) > 0.004 else { return }
        lastWheelAt = now

        // Only drive the model picker while DeepSeek Harness is frontmost; the
        // keyboard wheel is a global HID read and must not hijack other apps.
        guard harnessFrontmost else {
            noteFrontmostMissOnce()
            return
        }

        deliver(.wheel(delta: delta))
    }

    // MARK: Consumer keys (side key mapped to a media key)

    private var lastConsumerAt = Date.distantPast
    private var loggedConsumerIds: Set<String> = []

    /// Mute is 0x00E2 in the Consumer page. One press reports the usage, the
    /// release reports an empty list; only the press triggers.
    private static let consumerMute: UInt16 = 0x00E2

    private func handleConsumerReport(_ bytes: [UInt8], usagePage: Int, usage: Int) {
        let head = bytes.prefix(8).map { String(format: "%02X", $0) }.joined(separator: " ")
        let signature = "\(usagePage)/\(usage):\(head)"
        if !loggedConsumerIds.contains(signature) {
            loggedConsumerIds.insert(signature)
            DispatchQueue.main.async { [weak self] in
                self?.onDiagnostic?("侧键 media 报文 page=\(String(format: "%04X", usagePage)) usage=\(String(format: "%04X", usage)) [\(head)]")
            }
        }
        var pressed = false
        var index = 1
        while index + 1 < bytes.count {
            let value = UInt16(bytes[index]) | UInt16(bytes[index + 1]) << 8
            if value == Self.consumerMute { pressed = true; break }
            index += 2
        }
        guard pressed else { return }
        let now = Date()
        guard now.timeIntervalSince(lastConsumerAt) > 0.4 else { return }
        lastConsumerAt = now
        let previousMuted = lastKnownMute ?? SystemAudio.isMuted
        DispatchQueue.main.async { [weak self] in
            self?.onDiagnostic?("侧键静音键 -> 唤起 DeepSeek Harness（静音状态 \(previousMuted.map { $0 ? "muted" : "unmuted" } ?? "?")）")
            self?.onEvent?(.summon(previousMuted: previousMuted))
        }
    }

    // MARK: Function keys (side key mapped to F13-F20)

    private var lastFunctionKeyAt = Date.distantPast
    private static let functionKeyUsages: ClosedRange<Int> = 0x68...0x6F

    private func handleFunctionKeyReport(_ bytes: [UInt8]) {
        // Boot-keyboard report: report id, modifiers, then up to six usages.
        // F13-F20 do not collide with printable/media usages.
        let pressed = bytes.dropFirst().contains { Self.functionKeyUsages.contains(Int($0)) }
        guard pressed else { return }
        let now = Date()
        guard now.timeIntervalSince(lastFunctionKeyAt) > 0.4 else { return }
        lastFunctionKeyAt = now
        DispatchQueue.main.async { [weak self] in
            self?.onDiagnostic?("侧键 F13-F20 -> 唤起 DeepSeek Harness")
            self?.onEvent?(.summon(previousMuted: nil))
        }
    }

    private var loggedFrontmostMiss = false

    private func noteFrontmostMissOnce() {
        guard !loggedFrontmostMiss else { return }
        loggedFrontmostMiss = true
        DispatchQueue.main.async { [weak self] in
            self?.onDiagnostic?("滚轮已接通：切模型仅在 DeepSeek Harness 为前台窗口时生效")
        }
    }

    private func stopWheelReader() {
        if let runLoop = wheelRunLoop { CFRunLoopStop(runLoop) }
        if let manager = wheelManager {
            IOHIDManagerRegisterInputReportCallback(manager, nil, nil)
            if let runLoop = wheelRunLoop {
                IOHIDManagerUnscheduleFromRunLoop(manager, runLoop, CFRunLoopMode.commonModes.rawValue)
            }
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        wheelManager = nil
        wheelRunLoop = nil
        wheelThread = nil
    }

    private func deliver(_ event: KeyboardEvent) {
        DispatchQueue.main.async { [weak self] in self?.onEvent?(event) }
    }

    // MARK: - Side key

    /// Subscribes to the process-wide ff80 handle instead of opening its own.
    ///
    /// Two opens of the same interface from one process starve each other: both
    /// report success, neither receives a report. Measured here -- the lighting
    /// transport wrote fine and the monitor logged `maxInput=64`, yet zero
    /// frames arrived, while a separate process on the same interface got them
    /// instantly.
    private func startVendorReader() {
        do {
            try SharedVendorDevice.shared.openIfNeeded()
        } catch {
            onDiagnostic?("侧键监听未启用：\(error)")
            return
        }
        vendorListener = SharedVendorDevice.shared.addListener { [weak self] bytes in
            self?.handleVendor(bytes)
        }
        onDiagnostic?("侧键监听已启用")
    }

    private func stopVendorReader() {
        if let vendorListener { SharedVendorDevice.shared.removeListener(vendorListener) }
        vendorListener = nil
    }

    private var vendorReportCount = 0
    /// Commands already described in the log. Logging every alternation
    /// between 512/770/771 flooded the 500-line buffer and evicted the rare
    /// side-key lines; each command shape is now described once.
    private var loggedVendorCommands: Set<Int> = []

    private func handleVendor(_ bytes: [UInt8]) {
        vendorReportCount += 1
        let command = bytes.count > 5 ? (Int(bytes[4]) | Int(bytes[5]) << 8) : -1
        if vendorReportCount == 1 || vendorReportCount % 300 == 0 {
            let count = vendorReportCount
            DispatchQueue.main.async { [weak self] in
                self?.onDiagnostic?("侧键通道收到上报 cmd=\(command)（第 \(count) 条）")
            }
        }
        // Anything that is not one of the commands this app writes is foreign
        // input: a key, a knob, a firmware notification. Log every occurrence
        // (they are rare) so a press can never be invisible.
        let hostCommands: Set<Int> = [34, 512, 517, 770, 771, 779, 783]
        if !hostCommands.contains(command), bytes.count > 1 {
            let head = bytes.prefix(16).map { String(format: "%02X", $0) }.joined(separator: " ")
            DispatchQueue.main.async { [weak self] in
                self?.onDiagnostic?("设备主动上报 cmd=\(command) [\(head)]")
            }
        }
        if !loggedVendorCommands.contains(command), bytes.count > 1 {
            loggedVendorCommands.insert(command)
            let length = bytes.count
            let head = bytes.prefix(12).map { String(format: "%02X", $0) }.joined(separator: " ")
            DispatchQueue.main.async { [weak self] in
                self?.onDiagnostic?("侧键通道新报文 cmd=\(command) len=\(length) head=[\(head)]")
            }
        }
        // Wired firmware 0.19 reports a short 0x0702 (1794) event instead of
        // the 0x0700 (1792) frame documented for the 2.4G generation. Print
        // every one of them (payload included) so the meaning of the payload
        // bytes can be read off a few key presses.
        if command == 1794 {
            let length = Int(bytes.count > 3 ? bytes[3] : 0)
            let payloadEnd = min(bytes.count, 8 + length)
            let payload = bytes.count > 8 ? Array(bytes[8..<payloadEnd]) : []
            let hex = payload.map { String(format: "%02X", $0) }.joined(separator: " ")
            let raw = bytes.prefix(16).map { String(format: "%02X", $0) }.joined(separator: " ")
            DispatchQueue.main.async { [weak self] in
                self?.onDiagnostic?("侧键事件 1794：len=\(length) payload=[\(hex)] raw=[\(raw)]")
            }
        }
        // The side key is the one event we must never lose silently: log its
        // raw shape whenever the firmware reports command 1792, whether or not
        // it parses, so a future mismatch is visible in Diagnostics.
        // The firmware reports a wheel-mode change with command 783 as well:
        // payload[0] is the new mode. Our own writes always carry mode 2, so a
        // frame carrying anything else came from the keyboard -- that is the
        // side key (which the firmware wires to "toggle the wheel mode").
        if command == 783, bytes.count > 8 {
            let mode = bytes[8]
            DispatchQueue.main.async { [weak self] in
                self?.onDiagnostic?("设备报告滚轮模式 -> \(mode)")
            }
            // The firmware toggles between 2 (wheel) and 0 (volume), so half
            // the presses land on mode 2. Filtering on "mode != 2" therefore
            // dropped every other press. Only our own write's immediate echo is
            // ignored now; any other report is a key press whatever the mode.
            if !WheelModeGuard.isEcho {
                DispatchQueue.main.async { [weak self] in
                    self?.onEvent?(.sideKey(wheelMode: mode))
                }
            }
            return
        }
        if command == 1792 {
            let bitmap = bytes.count > 9 ? (Int(bytes[8]) | Int(bytes[9]) << 8) : -1
            let mode = bytes.count > 26 ? Int(bytes[26]) : -1
            let length = bytes.count
            DispatchQueue.main.async { [weak self] in
                self?.onDiagnostic?("侧键事件 1792：len=\(length) flags=\(bytes.count > 2 ? bytes[2] : 0) bitmap=0x\(String(bitmap, radix: 16)) byte26=\(mode)")
            }
        }
        let mode: UInt8
        if command == 1792, WheelModeGuard.isEcho {
            let ms = WheelModeGuard.sinceLastWrite * 1000
            DispatchQueue.main.async { [weak self] in
                self?.onDiagnostic?(String(format: "侧键事件 1792 被当作回显忽略（距上次写入 %.0f ms）", ms))
            }
        }
        if let wheelMode = VendorEvent.sideKeyWheelMode(in: bytes) {
            mode = wheelMode
        } else if VendorEvent.sideKeyButtonPressed(in: bytes) {
            // 0xFF marks "button event without a mode byte"; the handler forces
            // the wheel back to mode 2 either way.
            mode = 0xFF
        } else {
            return
        }
        let now = Date()
        guard now.timeIntervalSince(lastSideKeyAt) > 0.4 else { return }
        lastSideKeyAt = now
        deliver(.sideKey(wheelMode: mode))
    }
}
