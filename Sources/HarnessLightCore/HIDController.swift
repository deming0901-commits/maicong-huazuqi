import Foundation
import IOKit
import IOKit.hid

public protocol MchoseReportTransport: AnyObject {
    func send(_ report: [UInt8]) throws
    func receive(timeout: TimeInterval) throws -> [UInt8]?
    /// Sends a QHW command and waits for the device's input report. The read
    /// runs off the calling thread with a hard deadline so a silent device
    /// can never freeze the UI.
    func request(command: UInt16, payload: [UInt8], sequence: UInt8, timeout: TimeInterval) -> [UInt8]?
    /// Every input report the device sends, delivered on the reader thread.
    /// Used to pick up the side key's vendor event without opening the device a
    /// second time (a second registration would replace the reader's own).
    var onInputReport: (([UInt8]) -> Void)? { get set }
}

/// Enumerates MCHOSE vendor HID interfaces. Enumeration uses the IORegistry
/// directly: IOHIDManagerCopyDevices can return an empty set for devices that
/// are already claimed by another process, which made connected keyboards look
/// disconnected. Every HID device is collected for diagnostics; selection is a
/// separate, testable step.
public final class HIDController {
    private var devicesByID: [String: IOHIDDevice] = [:]

    /// MCHOSE USB vendor IDs seen across product generations.
    public static let vendorIDs: [UInt16] = [0x3837, 0x41e4, 0x3554]

    /// G87 V3 wired and its 2.4G receiver, confirmed against M HUB 2.0.
    public static let g87V3ProductIDs: Set<UInt16> = [0x2029, 0x1015]

    /// Last enumeration result, including devices that did not match. Used by
    /// diagnostics to explain why a connected keyboard was rejected.
    public private(set) var lastDiscovered: [HIDDeviceDescriptor] = []

    public init() {}

    deinit {
        closeAll()
    }

    public func resetDiscovery() {
        closeAll()
        lastDiscovered = []
    }

    private func closeAll() {
        for device in devicesByID.values {
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        devicesByID.removeAll()
    }

    public func discover() throws -> [HIDDeviceDescriptor] {
        let matching = IOServiceMatching("IOHIDDevice")
        var iterator: io_iterator_t = 0
        let status = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard status == kIOReturnSuccess else {
            throw HarnessLightError.writeFailed("IOServiceGetMatchingServices: \(status)")
        }
        defer { IOObjectRelease(iterator) }

        // Do NOT close existing device handles here. LightingController keeps
        // an open transport backed by one of them; closing it mid-enumeration
        // made every subsequent write fail and could block the main thread.
        // Handles are closed only in resetDiscovery/deinit or when the owning
        // transport is released.
        var collected: [HIDDeviceDescriptor] = []

        var service = IOIteratorNext(iterator)
        while service != 0 {
            let current = service
            service = IOIteratorNext(iterator)
            defer { IOObjectRelease(current) }

            let vid = UInt16(truncatingIfNeeded: number(current, kIOHIDVendorIDKey) ?? 0)
            let pid = UInt16(truncatingIfNeeded: number(current, kIOHIDProductIDKey) ?? 0)
            let product = string(current, kIOHIDProductKey) ?? ""
            let usagePage = UInt16(truncatingIfNeeded: number(current, kIOHIDPrimaryUsagePageKey) ?? 0)
            let usage = UInt16(truncatingIfNeeded: number(current, kIOHIDPrimaryUsageKey) ?? 0)
            let maxOut = number(current, kIOHIDMaxOutputReportSizeKey) ?? 0
            let transportName = string(current, kIOHIDTransportKey)

            var registryID: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(current, &registryID)

            let descriptor = HIDDeviceDescriptor(
                id: String(registryID),
                vendorID: vid,
                productID: pid,
                product: product,
                bus: bus(transportName),
                usagePage: usagePage,
                usage: usage,
                maxOutputReportSize: maxOut
            )
            collected.append(descriptor)

            // Reuse an already-created handle for plausible MCHOSE interfaces.
            // Creating a fresh IOHIDDevice on every 2-second poll would leak
            // handles and, worse, replace the one an open transport uses.
            if Self.vendorIDs.contains(vid) || Self.looksLikeG87(product) {
                if devicesByID[descriptor.id] == nil,
                   let device = IOHIDDeviceCreate(kCFAllocatorDefault, current) {
                    devicesByID[descriptor.id] = device
                }
            }
        }

        // Drop handles for interfaces that disappeared (e.g. unplugged). The
        // owning transport, if any, is released by LightingController when
        // selection fails and closes the handle in its deinit.
        let present = Set(collected.map(\.id))
        for stale in devicesByID.keys.filter({ !present.contains($0) }) {
            devicesByID.removeValue(forKey: stale)
        }

        lastDiscovered = collected
        return collected
    }

    /// Pure selection logic, kept separate for tests.
    public static func select(_ devices: [HIDDeviceDescriptor]) -> Result<HIDDeviceDescriptor, DeviceSelectionError> {
        let g87 = devices.filter(isG87V3)
        guard !g87.isEmpty else { return .failure(.notFound) }

        // One physical keyboard exposes several HID interfaces. Group by
        // VID/PID before checking ambiguity, otherwise the standard keyboard
        // collection and the vendor interface look like two keyboards.
        let productIDs = Set(g87.map(\.productID))
        // The wired keyboard (0x2029) and its 2.4G receiver (0x1015) are the
        // same G87 V3 and can be connected at once. Prefer the cable: it is
        // powered, its firmware forwards the side-key vendor event, and it
        // does not sleep. A third PID is a genuinely different keyboard.
        let sameKeyboardIDs: Set<UInt16> = [0x2029, 0x1015]
        if productIDs.count > 1 {
            if productIDs.isSubset(of: sameKeyboardIDs) {
                let preferred = productIDs.contains(0x2029) ? 0x2029 : 0x1015
                return select(g87.filter { $0.productID == preferred })
            }
            return .failure(.ambiguous(g87.map(\.redactedDescription)))
        }

        // Vendor-defined page is the primary signal. Only when firmware exposes
        // no vendor page at all, fall back to a non-standard interface with a
        // large output report. Bluetooth is excluded: this app only drives the
        // USB dongle / cable path.
        let vendorPages = g87.filter { $0.usagePage >= 0xff00 && $0.bus != .bluetooth }
        let controls = vendorPages.isEmpty
            ? g87.filter { $0.maxOutputReportSize >= 20 && $0.usagePage != 1 && $0.bus != .bluetooth }
            : vendorPages
        if controls.isEmpty {
            return .failure(.unsupportedInterface(g87.map(\.redactedDescription)))
        }

        // Prefer the QHW control interface, then the largest output report.
        let selected = controls.max { a, b in
            let aQhw = isQhwControl(a)
            let bQhw = isQhwControl(b)
            if aQhw != bQhw { return aQhw }
            return a.maxOutputReportSize < b.maxOutputReportSize
        }!
        return .success(selected)
    }

    public static func looksLikeG87(_ product: String) -> Bool {
        let compact = product.filter { !$0.isWhitespace && $0 != "-" && $0 != "_" }
        return compact.localizedCaseInsensitiveContains("g87")
    }

    public static func isG87V3(_ descriptor: HIDDeviceDescriptor) -> Bool {
        // Do not match on the "MCHOSE" brand alone: other MCHOSE devices
        // (mice, headsets) share VID 0x3837 and would be mistaken for a
        // second keyboard, producing a false "multiple keyboards" error.
        if looksLikeG87(descriptor.product) { return true }
        return descriptor.vendorID == 0x3837 && g87V3ProductIDs.contains(descriptor.productID)
    }

    /// The QHW light-bar control interface on G87 V3 is usage page 0xFF80,
    /// usage 0x0001. Prefer it over other vendor pages on the same device.
    private static func isQhwControl(_ descriptor: HIDDeviceDescriptor) -> Bool {
        descriptor.usagePage == 0xff80 && descriptor.usage == 0x0001
    }

    /// Raw handle access for diagnostics (LightProbe). Writing through this
    /// exposes the IOReturn that the normal transport converts into an error,
    /// which is the only way to tell "firmware ignored it" apart from
    /// "the kernel never delivered it".
    public func handle(for descriptor: HIDDeviceDescriptor) -> IOHIDDevice? {
        devicesByID[descriptor.id]
    }

    public func openHandle(for descriptor: HIDDeviceDescriptor, seize: Bool = false) -> IOReturn {
        guard let device = devicesByID[descriptor.id] else { return kIOReturnNoDevice }
        let options = seize ? kIOHIDOptionsTypeSeizeDevice : kIOHIDOptionsTypeNone
        return IOHIDDeviceOpen(device, IOOptionBits(options))
    }

    public func open(_ descriptor: HIDDeviceDescriptor) throws -> any MchoseReportTransport {
        guard let device = devicesByID[descriptor.id] else {
            throw HarnessLightError.deviceNotConnected
        }
        let result = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else {
            throw HarnessLightError.writeFailed("device open: \(result)")
        }
        return SystemMchoseTransport(device: device)
    }

    private func number(_ service: io_object_t, _ key: String) -> Int? {
        guard let value = IORegistryEntryCreateCFProperty(
            service, key as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() else { return nil }
        return (value as? NSNumber)?.intValue
    }

    private func string(_ service: io_object_t, _ key: String) -> String? {
        guard let value = IORegistryEntryCreateCFProperty(
            service, key as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() else { return nil }
        return value as? String
    }

    private func bus(_ transport: String?) -> HIDBus {
        switch transport?.lowercased() {
        case "usb": return .usb
        case "bluetooth", "bluetooth low energy": return .bluetooth
        default: return .other
        }
    }
}

/// Owns one IOHIDDevice and pumps its input reports on a dedicated thread.
///
/// This is the difference that made the light bar work in the browser but not
/// here. QHW firmware is request/response: an accepted command is answered
/// with an IN report. Chromium keeps the device scheduled on a live run loop
/// and reads those reports continuously; our old code only turned the run loop
/// while waiting for a reply, so acknowledgements piled up, the IN endpoint
/// stalled, and the firmware silently dropped the following OUT commands —
/// even though IOHIDDeviceSetReport kept returning kIOReturnSuccess (that only
/// means "queued", not "delivered").
final class HIDReaderLoop: NSObject {
    private let device: IOHIDDevice
    private let buffer: UnsafeMutablePointer<UInt8>
    private let bufferSize: Int
    private let ready = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var inbox: [[UInt8]] = []
    private(set) var runLoop: CFRunLoop?

    init(device: IOHIDDevice, buffer: UnsafeMutablePointer<UInt8>, bufferSize: Int) {
        self.device = device
        self.buffer = buffer
        self.bufferSize = bufferSize
        super.init()
    }

    private static let callback: IOHIDReportCallback = { context, _, _, _, _, report, length in
        guard let context, length > 0 else { return }
        let loop = Unmanaged<HIDReaderLoop>.fromOpaque(context).takeUnretainedValue()
        loop.store(Array(UnsafeBufferPointer(start: report, count: Int(length))))
    }

    @objc func main() {
        guard let loop = CFRunLoopGetCurrent() else { return }
        runLoop = loop
        IOHIDDeviceScheduleWithRunLoop(device, loop, CFRunLoopMode.commonModes.rawValue)
        IOHIDDeviceRegisterInputReportCallback(
            device, buffer, bufferSize, Self.callback, Unmanaged.passUnretained(self).toOpaque()
        )
        ready.signal()
        CFRunLoopRun()
    }

    func waitUntilReady() -> Bool {
        ready.wait(timeout: .now() + 2) == .success
    }

    func stop() {
        if let runLoop { CFRunLoopStop(runLoop) }
        IOHIDDeviceRegisterInputReportCallback(device, buffer, bufferSize, nil, nil)
        if let runLoop {
            IOHIDDeviceUnscheduleFromRunLoop(device, runLoop, CFRunLoopMode.commonModes.rawValue)
        }
    }

    /// Set from the owning transport; called on the reader thread for every
    /// input report, before it is queued.
    var onReport: (([UInt8]) -> Void)?

    private func store(_ bytes: [UInt8]) {
        lock.lock()
        inbox.append(bytes)
        if inbox.count > 64 { inbox.removeFirst(inbox.count - 64) }
        lock.unlock()
        onReport?(bytes)
    }

    func takeReport() -> [UInt8]? {
        lock.lock()
        defer { lock.unlock() }
        return inbox.isEmpty ? nil : inbox.removeFirst()
    }

    func waitForReport(timeout: TimeInterval) -> [UInt8]? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let report = takeReport() { return report }
            usleep(3_000)
        } while Date() < deadline
        return nil
    }
}

final class SystemMchoseTransport: MchoseReportTransport {
    var onInputReport: (([UInt8]) -> Void)? {
        didSet { reader.onReport = onInputReport }
    }

    private let device: IOHIDDevice
    private let inputBuffer: UnsafeMutablePointer<UInt8>
    private let inputBufferSize = 1024
    private let reader: HIDReaderLoop
    private var thread: Thread?

    init(device: IOHIDDevice) {
        self.device = device
        inputBuffer = .allocate(capacity: inputBufferSize)
        inputBuffer.initialize(repeating: 0, count: inputBufferSize)
        reader = HIDReaderLoop(device: device, buffer: inputBuffer, bufferSize: inputBufferSize)

        let thread = Thread(target: reader, selector: #selector(HIDReaderLoop.main), object: nil)
        thread.name = "workbuddylight.hid-reader"
        thread.stackSize = 512 * 1024
        thread.start()
        self.thread = thread
        _ = reader.waitUntilReady()
    }

    deinit {
        reader.stop()
        inputBuffer.deinitialize(count: inputBufferSize)
        inputBuffer.deallocate()
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    /// True when the reader thread's run loop came up and it registered for
    /// input reports. False means writes still work but the device can never
    /// talk back -- which is exactly the state that made the side key dead.
    var readerReady: Bool { reader.runLoop != nil }

    /// Total output report length declared by the descriptor (ID byte + data).
    private lazy var reportLength: Int = {
        let value = IOHIDDeviceGetProperty(device, kIOHIDMaxOutputReportSizeKey as CFString) as? NSNumber
        let total = value?.intValue ?? 0
        return total > 0 ? total : 64
    }()

    func send(_ report: [UInt8]) throws {
        // Verified against the hardware. The ff80 interface declares report ID
        // 0x4D with a total output length of 64 bytes (1 ID + 63 data) and NO
        // feature report. The kernel does not prepend the ID, so this buffer has
        // to carry 0x4D itself and be padded to exactly 64 bytes.
        //
        // Everything else returns kIOReturnSuccess and is silently dropped by
        // the firmware: no IN acknowledgement, no light change. Sending the
        // payload without the ID byte, or sending 8..19 bytes, or padding to
        // 128 bytes, all look "successful" from the kernel and do nothing.
        var bytes = report
        let rid = report.first ?? QHW.reportID
        if bytes.count < reportLength {
            bytes.append(contentsOf: [UInt8](repeating: 0, count: reportLength - bytes.count))
        }
        if bytes.count > reportLength {
            bytes = Array(bytes.prefix(reportLength))
        }
        let result = bytes.withUnsafeBytes { raw -> IOReturn in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return kIOReturnError }
            return IOHIDDeviceSetReport(
                device, kIOHIDReportTypeOutput, CFIndex(rid), base, bytes.count
            )
        }
        guard result == kIOReturnSuccess else {
            throw HarnessLightError.writeFailed("setReport: \(result)")
        }
    }

    func receive(timeout: TimeInterval) throws -> [UInt8]? {
        // The reader thread owns the run loop and drains every acknowledgement,
        // so receiving here is just a queue read.
        reader.waitForReport(timeout: timeout)
    }

    /// Sends a command and waits for its reply. Any stale reports queued from a
    /// previous command are dropped first so callers cannot match the wrong
    /// response.
    func request(command: UInt16, payload: [UInt8], sequence: UInt8, timeout: TimeInterval) -> [UInt8]? {
        let frame = MchoseFrame.qhwFrame(command: command, payload: payload, sequence: sequence)
        do {
            try send(frame)
        } catch {
            return nil
        }
        _ = reader.takeReport()   // drop anything stale
        return reader.waitForReport(timeout: timeout)
    }
}

// MARK: - Shared vendor handle

/// The single owner of the ff80 interface for the whole process.
///
/// Opening that interface twice from one process silently starves both readers:
/// each open reset the queue, so the lighting transport could write but never
/// received a report, and the side-key monitor registered successfully
/// (`maxInput=64`) yet saw nothing -- while a *separate* process using the same
/// interface received frames immediately. One handle, one reader, everyone
/// subscribes.
public final class SharedVendorDevice: @unchecked Sendable {
    public static let shared = SharedVendorDevice()

    public enum Failure: Error, CustomStringConvertible {
        case notFound(String)
        case openFailed(IOReturn)
        case noDevice

        public var description: String {
            switch self {
            case .notFound(let detail): return "找不到 ff80 接口（\(detail)）"
            case .openFailed(let code): return String(format: "IOHIDDeviceOpen=0x%08X", code)
            case .noDevice: return "设备未打开"
            }
        }
    }

    private var listeners: [UUID: ([UInt8]) -> Void] = [:]

    /// Adds a listener instead of replacing one. The lighting module and the
    /// side-key monitor both need these frames; a single `onReport` meant the
    /// last writer silently muted the other.
    @discardableResult
    public func addListener(_ body: @escaping ([UInt8]) -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        listeners[token] = body
        lock.unlock()
        return token
    }

    public func removeListener(_ token: UUID) {
        lock.lock()
        listeners.removeValue(forKey: token)
        lock.unlock()
    }

    private let lock = NSLock()
    private var inbox: [[UInt8]] = []
    private var device: IOHIDDevice?
    private var buffer: UnsafeMutablePointer<UInt8>?
    private let bufferSize = 1024
    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private let ready = DispatchSemaphore(value: 0)
    private var reportLength: Int = 64
    private var opened = false
    private var manager: IOHIDManager?
    /// PID of the interface the shared handle currently drives.
    private var openedProductID: UInt16?

    private init() {}

    public var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return opened }

    public func openIfNeeded() throws {
        lock.lock()
        let alreadyOpened = opened
        let currentPID = openedProductID
        lock.unlock()
        if alreadyOpened {
            // Both the cable (0x2029) and the 2.4G receiver (0x1015) can be
            // present at once. If the cable appears after we opened the
            // receiver, move to it: its firmware forwards the side-key vendor
            // event and it does not sleep. If the held link disappeared
            // (cable unplugged), reopen on whatever is left.
            let currentPresent = currentPID.flatMap { ff80Device(preferring: $0) != nil } ?? false
            let betterWired = currentPID == 0x1015 && ff80Device(preferring: 0x2029) != nil
            if currentPresent && !betterWired { return }
            close()
        }

        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, [kIOHIDVendorIDKey: 0x3837] as CFDictionary)
        _ = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        // Keep the manager alive: closing it also closes the IOHIDDevice objects
        // it handed out, so writes then fail with 0xE00002CD while the open
        // still reports success.
        self.manager = manager

        guard let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else {
            throw Failure.notFound("枚举失败")
        }
        // Prefer the wired keyboard's ff80 interface; fall back to the 2.4G
        // receiver when the cable is not connected.
        let candidates = devices.filter { candidate in
            let page = (IOHIDDeviceGetProperty(candidate, kIOHIDPrimaryUsagePageKey as CFString) as? NSNumber)?.intValue
            let usage = (IOHIDDeviceGetProperty(candidate, kIOHIDPrimaryUsageKey as CFString) as? NSNumber)?.intValue
            return page == 0xFF80 && usage == 0x0001
        }
        let target = candidates.first { candidate in
            (IOHIDDeviceGetProperty(candidate, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue == 0x2029
        } ?? candidates.first
        guard let target else {
            throw Failure.notFound("共 \(devices.count) 个接口")
        }
        let targetPID = (IOHIDDeviceGetProperty(target, kIOHIDProductIDKey as CFString) as? NSNumber)?.uint16Value
        let result = IOHIDDeviceOpen(target, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else { throw Failure.openFailed(result) }

        reportLength = (IOHIDDeviceGetProperty(target, kIOHIDMaxOutputReportSizeKey as CFString)
            as? NSNumber)?.intValue ?? 64
        if reportLength <= 0 { reportLength = 64 }

        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        buffer.initialize(repeating: 0, count: bufferSize)

        lock.lock()
        self.device = target
        self.buffer = buffer
        self.openedProductID = targetPID
        lock.unlock()

        let thread = Thread(target: self, selector: #selector(run), object: nil)
        thread.name = "workbuddylight.vendor-reader"
        thread.stackSize = 512 * 1024
        thread.start()
        self.thread = thread
        _ = ready.wait(timeout: .now() + 2)

        lock.lock()
        opened = true
        lock.unlock()
    }

    @objc private func run() {
        runLoop = CFRunLoopGetCurrent()
        defer { ready.signal() }
        guard let loop = runLoop, let device, let buffer else { return }
        IOHIDDeviceRegisterInputReportCallback(
            device, buffer, bufferSize, Self.callback,
            Unmanaged.passUnretained(self).toOpaque()
        )
        IOHIDDeviceScheduleWithRunLoop(device, loop, CFRunLoopMode.commonModes.rawValue)
        CFRunLoopRun()
    }

    /// Finds an ff80 interface with a preferred product ID without opening it.
    private func ff80Device(preferring productID: UInt16) -> IOHIDDevice? {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, [kIOHIDVendorIDKey: 0x3837] as CFDictionary)
        _ = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        defer { IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone)) }
        guard let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else { return nil }
        return devices.first { candidate in
            let page = (IOHIDDeviceGetProperty(candidate, kIOHIDPrimaryUsagePageKey as CFString) as? NSNumber)?.intValue
            let usage = (IOHIDDeviceGetProperty(candidate, kIOHIDPrimaryUsageKey as CFString) as? NSNumber)?.intValue
            let pid = (IOHIDDeviceGetProperty(candidate, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue
            return page == 0xFF80 && usage == 0x0001 && pid == Int(productID)
        }
    }

    public func close() {
        lock.lock()
        let device = self.device
        let buffer = self.buffer
        self.device = nil
        self.buffer = nil
        self.openedProductID = nil
        opened = false
        inbox.removeAll()
        lock.unlock()

        if let runLoop { CFRunLoopStop(runLoop) }
        if let device {
            if let buffer {
                IOHIDDeviceRegisterInputReportCallback(device, buffer, bufferSize, nil, nil)
            }
            if let runLoop {
                IOHIDDeviceUnscheduleFromRunLoop(device, runLoop, CFRunLoopMode.commonModes.rawValue)
            }
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        runLoop = nil
        thread = nil
        if let manager {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            self.manager = nil
        }
    }

    private static let callback: IOHIDReportCallback = { context, _, _, _, _, report, length in
        guard let context, length > 0 else { return }
        let owner = Unmanaged<SharedVendorDevice>.fromOpaque(context).takeUnretainedValue()
        let bytes = Array(UnsafeBufferPointer(start: report, count: Int(length)))
        owner.store(bytes)
    }

    private func store(_ bytes: [UInt8]) {
        lock.lock()
        inbox.append(bytes)
        if inbox.count > 64 { inbox.removeFirst(inbox.count - 64) }
        let handlers = Array(listeners.values)
        lock.unlock()
        for handler in handlers { handler(bytes) }
    }

    public func take() -> [UInt8]? {
        lock.lock()
        defer { lock.unlock() }
        return inbox.isEmpty ? nil : inbox.removeFirst()
    }

    public func wait(timeout: TimeInterval) -> [UInt8]? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let report = take() { return report }
            usleep(3_000)
        } while Date() < deadline
        return nil
    }

    public func send(_ report: [UInt8]) throws {
        lock.lock()
        let device = self.device
        let length = reportLength
        lock.unlock()
        guard let device else { throw Failure.noDevice }

        var bytes = report
        let rid = bytes.first ?? QHW.reportID
        if bytes.count < length {
            bytes.append(contentsOf: [UInt8](repeating: 0, count: length - bytes.count))
        }
        if bytes.count > length { bytes = Array(bytes.prefix(length)) }
        let result = bytes.withUnsafeBytes { raw -> IOReturn in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return kIOReturnError }
            return IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(rid), base, bytes.count)
        }
        guard result == kIOReturnSuccess else {
            throw HarnessLightError.writeFailed("setReport: \(result)")
        }
    }
}

/// Transport backed by the shared handle, so the lighting module and the key
/// monitor never open the interface twice.
final class SharedVendorTransport: MchoseReportTransport {
    private var token: UUID?

    var onInputReport: (([UInt8]) -> Void)? {
        didSet {
            if let token { SharedVendorDevice.shared.removeListener(token) }
            guard let onInputReport else { token = nil; return }
            token = SharedVendorDevice.shared.addListener(onInputReport)
        }
    }

    func send(_ report: [UInt8]) throws {
        try SharedVendorDevice.shared.send(report)
    }

    func receive(timeout: TimeInterval) throws -> [UInt8]? {
        SharedVendorDevice.shared.wait(timeout: timeout)
    }

    func request(command: UInt16, payload: [UInt8], sequence: UInt8, timeout: TimeInterval) -> [UInt8]? {
        let frame = MchoseFrame.qhwFrame(command: command, payload: payload, sequence: sequence)
        do { try send(frame) } catch { return nil }
        _ = SharedVendorDevice.shared.take()
        return SharedVendorDevice.shared.wait(timeout: timeout)
    }
}
