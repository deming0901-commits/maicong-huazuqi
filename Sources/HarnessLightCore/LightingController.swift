import Foundation

public struct LightingOutcome: Equatable, Sendable {
    public var written: Bool
    public var readbackMatched: Bool?
    public var demo: Bool
    public var message: String?

    public init(written: Bool, readbackMatched: Bool? = nil, demo: Bool = false, message: String? = nil) {
        self.written = written
        self.readbackMatched = readbackMatched
        self.demo = demo
        self.message = message
    }
}

/// Applies aggregate states to the arrow-key RGB bar. The main key backlight
/// is never written. Without visual confirmation the app labels writes as
/// experimental instead of claiming hardware verification.
public final class LightingController {
    private let hid = HIDController()
    private var transport: (any MchoseReportTransport)?
    private var descriptor: HIDDeviceDescriptor?
    private var sequence: UInt8 = 0
    private var wheelModeEnsured = false
    private var logLines: [String] = []
    /// Keeps the log readable: periodic keepalives are noted at most every 20s.
    private var lastKeepaliveLog = Date.distantPast
    private let logURL = SupportPaths.diagnosticsLog
    private var lastState: LightBarState = .off
    private var activePreferences = Preferences()
    private var profileBytes: [UInt8]?
    private var sideModeEnabled = false
    /// Official mode: the keyboard belongs to M HUB. No lighting writes, no
    /// occupancy claim, no wheel-mode forcing.
    private var officialMode = false
    private let logLock = NSLock()

    // M HUB reserves the keyboard with a 0x0022 broadcast every 5 seconds.
    // Mirroring that handshake makes this app the active host instead of
    // having writes ignored while the official driver holds the lock.
    private var occupyTimer: DispatchSourceTimer?
    private let occupyQueue = DispatchQueue(label: "HarnessLight.occupy", qos: .utility)
    private var occupySequence: UInt8 = 0x55
    private let browserID: String = {
        let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyz")
        return String((0..<8).map { _ in alphabet.randomElement()! })
    }()

    // MARK: Animation
    //
    // Firmware-driven effects (流光 / 七彩) are rendered by the keyboard: the
    // app writes the parameters once and the firmware animates. They are not
    // self-sustaining though -- the bar goes dark on its own (the 2.4G link
    // idles, the occupancy mark is refreshed, the side key rewrites the wheel
    // mode), so those effects are re-asserted every few seconds.
    //
    // App-driven looks (progress / breathe) rewrite colour/brightness on a
    // 50 ms timer, because the protocol has no per-LED frame: the whole band is
    // one colour, so "progress" and "breathing" can only be brightness ramps.

    /// How often a firmware-animated effect is re-written. Must stay below the
    /// 4 s occupancy heartbeat, which is the thing that clears it.
    private static let firmwareKeepAlive: TimeInterval = 3.0

    /// The aggregate state the animator is currently rendering.
    private var animatorTarget: AggregateState = .off
    private var animationTimer: DispatchSourceTimer?
    private let animationQueue = DispatchQueue(label: "HarnessLight.animation", qos: .utility)
    private var animationStart = Date.distantPast
    private var animatorEnabled = true
    private var lastWriteAt = Date.distantPast
    /// Which firmware effect the band is currently running; a change needs the
    /// full 512 → 771 → 770 handshake, not just a colour update.
    private var lastEffectMode: UInt8 = QHW.stillEffectMode
    /// A state forced from the settings window for a few seconds, so the user
    /// can check a look without waiting for the real signal.
    private var previewTarget: AggregateState?
    /// A persistent overlay (balance too low). Unlike the preview it stays
    /// until explicitly cleared, and it outranks every other target.
    private var alertTarget: AggregateState?

    private static let animationInterval: TimeInterval = 0.05   // 20 fps

    /// Forwarded from the ff80 reader thread. The side key arrives here as a
    /// vendor EVENT_MANUAL_REPORT, so no second open of the device is needed.
    public var onDeviceReport: (([UInt8]) -> Void)?

    public var connectedDevice: HIDDeviceDescriptor? { descriptor }
    public var discoveredDevices: [HIDDeviceDescriptor] { hid.lastDiscovered }
    public var isVisuallyVerified: Bool {
        guard let descriptor else { return false }
        return verifiedIDs.contains(descriptor.id)
    }
    private var verifiedIDs: [String] = []

    public init() {}

    public func update(preferences: Preferences) {
        activePreferences = preferences
        verifiedIDs = preferences.verifiedDeviceIDs
    }

    public func refreshConnection() -> Result<HIDDeviceDescriptor, DeviceSelectionError> {
        do {
            let devices = try hid.discover()
            let selected = Self.select(devices)
            switch selected {
            case .success(let device):
                if descriptor?.id != device.id {
                    stopOccupyHeartbeat()
                    transport = nil
                    profileBytes = nil
                    sideModeEnabled = false
                    descriptor = device
                    do {
                        // One handle for the whole process. Opening ff80 a
                        // second time (lighting + key monitor) starved both
                        // readers: writes worked, no report ever arrived.
                        try SharedVendorDevice.shared.openIfNeeded()
                        let opened = SharedVendorTransport()
                        opened.onInputReport = { [weak self] bytes in
                            self?.onDeviceReport?(bytes)
                        }
                        transport = opened
                        log("opened \(device.redactedDescription)")
                        // Put the wheel back into "wheel" mode. The side key
                        // toggles volume/brightness/wheel in firmware, and in
                        // the first two the wheel produces no scroll events at
                        // all -- the model switching would silently stop.
                        if !officialMode {
                            wheelModeEnsured = forceWheelMode(2)
                            log("wheel mode -> 2 (\(wheelModeEnsured ? "ok" : "no reply"))")
                        } else {
                            log("official mode: leaving the wheel alone")
                        }
                        // Do NOT read the profile here. The 2.4G receiver does
                        // not answer read commands, and waiting for one blocks
                        // the caller for the whole timeout. The official
                        // setLightConfigSide sequence (512 -> 771 -> 770) does
                        // not need a profile snapshot at all.
                    } catch {
                        log("open failed: \(error)")
                    }
                    if !officialMode { startOccupyHeartbeat() }
                }
            case .failure(let error):
                if descriptor != nil {
                    log("device rejected: \(error), saw \(devices.count) HID interface(s)")
                }
                descriptor = nil
                transport = nil
                profileBytes = nil
                sideModeEnabled = false
                stopOccupyHeartbeat()
            }
            return selected
        } catch {
            descriptor = nil
            transport = nil
            stopOccupyHeartbeat()
            log("enumeration failed: \(error)")
            return .failure(.notFound)
        }
    }

    private func startOccupyHeartbeat() {
        stopOccupyHeartbeat()
        let timer = DispatchSource.makeTimerSource(queue: occupyQueue)
        timer.schedule(deadline: .now(), repeating: .seconds(4))
        timer.setEventHandler { [weak self] in
            guard let self, let transport = self.transport else { return }
            let frame = MchoseFrame.occupyFrame(
                browserID: self.browserID,
                expiresAt: Date().addingTimeInterval(5),
                sequence: self.occupySequence
            )
            self.occupySequence = self.occupySequence &+ 1
            do {
                try transport.send(frame)
                self.log("occupy mark sent")
            } catch {
                self.log("occupy mark failed: \(error)")
            }
        }
        timer.resume()
        occupyTimer = timer
    }

    private func stopOccupyHeartbeat() {
        occupyTimer?.cancel()
        occupyTimer = nil
    }

    public static func select(_ devices: [HIDDeviceDescriptor]) -> Result<HIDDeviceDescriptor, DeviceSelectionError> {
        HIDController.select(devices)
    }

    @discardableResult
    public func apply(_ state: AggregateState, preferences: Preferences, flashLit: Bool = true) -> LightingOutcome {
        update(preferences: preferences)
        // Official mode owns nothing: never fight M HUB for the LEDs.
        if officialMode {
            animatorTarget = state
            return LightingOutcome(written: false, readbackMatched: nil, message: "official mode")
        }
        // Hand the new state to the animator; it takes over colour/brightness
        // from here, so the change-driven write below only fires to hand off
        // ownership (and to cover the disabled path).
        if state != animatorTarget {
            animatorTarget = state
            animationStart = Date()
        }

        if preferences.demoMode {
            lastState = state.appearanceOrOff(preferences: preferences)
            log("demo write: \(description(lastState))")
            return LightingOutcome(written: true, readbackMatched: nil, demo: true)
        }

        guard let transport else {
            return LightingOutcome(written: false, readbackMatched: nil, message: "device not connected")
        }

        // When animation is on, the timer owns the bar: `apply` just records
        // the target and makes sure the timer is running. It never writes a
        // static frame, or the two would fight over the LEDs.
        if animatorEnabled {
            startAnimatorIfNeeded()
            return LightingOutcome(written: true, readbackMatched: nil)
        }

        // Animation disabled: fall back to the original static behaviour.
        let barState = state.appearanceOrOff(preferences: preferences)
        let presentation: LightBarState
        if barState.on && barState.pattern == .slowFlash && !flashLit {
            presentation = LightBarState(on: false, color: barState.color, brightness: barState.brightness, pattern: barState.pattern)
        } else {
            presentation = barState
        }

        if presentation == lastState { return LightingOutcome(written: true, readbackMatched: nil) }

        let reports = Self.reports(
            for: presentation, preferences: preferences,
            sequence: sequence, profileBytes: profileBytes,
            sideModeEnabled: sideModeEnabled
        )
        do {
            try sendSequence(reports)
            if !reports.isEmpty { sideModeEnabled = true }
            sequence = sequence &+ UInt8(reports.count)
            lastState = presentation
            log("write \(preferences.protocolMode.rawValue): \(description(presentation)) [\(reports.count) frame(s)] \(commandList(reports))")
            return LightingOutcome(written: true, readbackMatched: nil)
        } catch {
            log("write failed: \(error)")
            return LightingOutcome(written: false, message: "\(error)")
        }
    }

    /// The official SDK issues each QHW command as a request and waits for the
    /// device's answer before sending the next one. Writing all frames back to
    /// back makes the firmware drop every frame after the first, which is why
    /// the bar stayed dark. Keep a gap between frames.
    private func sendSequence(_ frames: [[UInt8]]) throws {
        for (index, frame) in frames.enumerated() {
            if index > 0 { Thread.sleep(forTimeInterval: 0.07) }
            try transport?.send(frame)
        }
    }

    private func commandList(_ frames: [[UInt8]]) -> String {
        frames.compactMap { frame -> String? in
            guard frame.count >= 6 else { return nil }
            let command = UInt16(frame[4]) | (UInt16(frame[5]) << 8)
            return "0x" + String(format: "%04X", command)
        }.joined(separator: " ")
    }

    // MARK: - Animation driver

    public func setAnimatorEnabled(_ enabled: Bool) {
        animatorEnabled = enabled
        if !enabled { stopAnimator() }
    }

    private func startAnimatorIfNeeded() {
        guard animatorEnabled, animationTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: animationQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            self?.tickAnimation()
        }
        timer.resume()
        animationTimer = timer
    }

    private func stopAnimator() {
        animationTimer?.cancel()
        animationTimer = nil
    }

    /// Computes one animation frame and writes it. Runs at ~20 fps on a
    /// background queue; every write is a 3-frame QHW sequence (512 -> 771 ->
    /// 770), so 20 fps is capped in practice by the firmware's throughput and
    /// the 0.07 s inter-frame gap -- the visual result is a smooth-enough
    /// sweep without flooding the device.
    private func tickAnimation() {
        guard transport != nil else { return }
        let elapsed = Date().timeIntervalSince(animationStart)
        let target = alertTarget ?? previewTarget ?? animatorTarget
        writeAnimationFrame(target.appearanceOrOff(preferences: activePreferences, at: elapsed))
    }

    /// Shows a state for a moment even though it is not the live aggregate.
    public func preview(_ state: AggregateState) {
        guard !officialMode else { return }
        previewTarget = state
        animationStart = Date()
        // Force the next tick to write even if the frame looks unchanged.
        lastState = .off
        startAnimatorIfNeeded()
    }

    public func clearPreview() {
        previewTarget = nil
        animationStart = Date()
        lastState = .off
        startAnimatorIfNeeded()
    }

    /// Shows (or clears) a persistent alert such as "balance too low". The
    /// overlay wins over previews and the live aggregate until cleared.
    public func setAlert(_ state: AggregateState?) {
        alertTarget = state
        animationStart = Date()
        lastState = .off
        startAnimatorIfNeeded()
        if let state {
            log("balance alert -> \(description(state.appearanceOrOff(preferences: activePreferences)))")
        } else {
            log("balance alert cleared")
        }
    }

    public var isPreviewing: Bool { previewTarget != nil }

    /// Writes one animation frame, bypassing the change-driven dedup in
    /// `apply` (an animation writes even when the logical state is unchanged).
    ///
    /// A frame is a single 771 (setLightEffectParams) write. The 512 "open
    /// slot" and 770 "enable mode" frames are one-time configuration already
    /// sent by the initial `apply`; resending them every 50 ms would flood the
    /// device and slow the sweep to a crawl.
    private func writeAnimationFrame(_ state: LightBarState) {
        guard let transport else { return }
        let now = Date()
        let firmwareDriven = state.on && state.effectMode != QHW.stillEffectMode
        // A firmware effect's frame never changes, so the dedupe below would
        // write it exactly once -- and the bar goes dark on its own a while
        // later. Re-assert it on a timer; that is the difference between "idle
        // flowing light stays on" and "it works for a minute".
        let stale = firmwareDriven && now.timeIntervalSince(lastWriteAt) > Self.firmwareKeepAlive

        if state == lastState && !stale { return }

        // First frame after connecting (or after a firmware event cleared the
        // mode) must re-enable the side band with the full 512 -> 771 -> 770
        // sequence. Switching between a firmware effect (idle flowing light)
        // and a still colour needs the same handshake: 770 is the frame that
        // tells the firmware which effect to run. Same-mode frames stay a
        // single 771 colour/brightness update.
        let modeChanged = state.effectMode != lastEffectMode
        if !sideModeEnabled || modeChanged || stale {
            let reports = Self.reports(
                for: state, preferences: activePreferences,
                sequence: sequence, profileBytes: profileBytes,
                sideModeEnabled: false
            )
            do {
                try sendSequence(reports)
                if !reports.isEmpty { sideModeEnabled = true }
                sequence = sequence &+ UInt8(reports.count)
                lastState = state
                lastWriteAt = now
                if modeChanged || (stale && Date().timeIntervalSince(lastKeepaliveLog) > 20) {
                    lastEffectMode = state.effectMode
                    if stale { lastKeepaliveLog = Date() }
                    log("effect -> mode \(state.effectMode) \(description(state)) [\(reports.count) frame(s)] \(commandList(reports))\(stale ? " (keepalive)" : "")")
                }
            } catch {
                // silent; retried next tick
            }
            return
        }

        let payload = MchoseFrame.setSideEffectPayload(state: state)
        let frame = MchoseFrame.qhwFrame(command: QHW.cmdSetLightEffectParams, payload: payload, sequence: sequence)
        do {
            try transport.send(frame)
            sequence = sequence &+ 1
            lastState = state
            lastWriteAt = now
        } catch {
            // Drop the frame silently; the next tick retries.
        }
    }

    /// Hands the keyboard back to the official driver, or takes it again.
    ///
    /// Entering: restore the user's own idle look once (so the bar is not left
    /// frozen on a status colour), then stop the animator and stop claiming the
    /// device. Leaving: claim it again, put the wheel back into wheel mode and
    /// resume the current state.
    public func setOfficialMode(_ enabled: Bool, preferences: Preferences) {
        update(preferences: preferences)
        guard officialMode != enabled else { return }
        officialMode = enabled
        if enabled {
            log("official mode ON: releasing the keyboard")
            if let transport, sideModeEnabled || lastState.on {
                let target = preferences.protocolMode == .qhw
                    ? preferences.idle.barState(at: 0)
                    : .off
                let frames = Self.reports(
                    for: target, preferences: preferences, sequence: sequence,
                    profileBytes: profileBytes, sideModeEnabled: sideModeEnabled
                )
                sequence = sequence &+ UInt8(frames.count)
                lastState = target
                do {
                    try sendSequence(frames)
                    log("official mode: restored the configured look")
                } catch {
                    log("official mode: restore failed: \(error)")
                }
            }
            stopAnimator()
            stopOccupyHeartbeat()
            sideModeEnabled = false
        } else {
            log("official mode OFF: taking the keyboard back")
            if transport != nil {
                wheelModeEnsured = forceWheelMode(2)
                log("wheel mode -> 2 (\(wheelModeEnsured ? "ok" : "no reply"))")
                startOccupyHeartbeat()
            }
            lastState = .off
            startAnimatorIfNeeded()
        }
    }

    public var isOfficialMode: Bool { officialMode }

    /// Puts the bar back the way the keyboard was configured before this app
    /// touched it: the flowing-light effect while the app is idle, a plain off
    /// only for the legacy protocol (where "on" always means a solid colour).
    /// Safe to call from application termination.
    public func shutdown() {
        stopOccupyHeartbeat()
        stopAnimator()
        let target: LightBarState = activePreferences.protocolMode == .qhw
            ? activePreferences.idle.barState(at: 0)
            : .off
        if let transport, lastState != target {
            let frames = Self.reports(
                for: target, preferences: activePreferences, sequence: sequence,
                profileBytes: profileBytes, sideModeEnabled: sideModeEnabled
            )
            sequence = sequence &+ UInt8(frames.count)
            lastState = target
            do {
                try sendSequence(frames)
                log("shutdown: \(target == .off ? "off" : "idle flowing light restored")")
            } catch {
                log("shutdown write failed: \(error)")
            }
        }
        persistLogs()
    }

    private static func reports(
        for state: LightBarState, preferences: Preferences, sequence: UInt8,
        profileBytes: [UInt8]?, sideModeEnabled: Bool
    ) -> [[UInt8]] {
        switch preferences.protocolMode {
        case .qhw:
            // Only send the profile-mode frame once. It is a configuration
            // write and repeatedly resending it is unnecessary.
            return MchoseFrame.sideBarReports(
                state: state,
                profileBytes: sideModeEnabled ? nil : profileBytes,
                sequence: sequence
            )
        case .legacy13:
            return [MchoseFrame.legacyReport(state: state)]
        }
    }

    public func markVisuallyVerified(_ id: String, in preferences: inout Preferences) {
        if !preferences.verifiedDeviceIDs.contains(id) {
            preferences.verifiedDeviceIDs.append(id)
        }
        update(preferences: preferences)
    }

    /// Forces the wheel mode back to "wheel" (2).
    ///
    /// The side key is wired in firmware as "cycle the wheel mode", so pressing
    /// it also flips the wheel to volume or brightness. In those modes the wheel
    /// reports consumer keys instead of a mouse wheel, which would silently kill
    /// the app's wheel listener. Command 783 sets it back.
    @discardableResult
    public func forceWheelMode(_ mode: UInt8 = 2) -> Bool {
        guard let transport else { return false }
        sequence = sequence &+ 1
        let frame = MchoseFrame.qhwFrame(command: 783, payload: [mode], sequence: sequence)
        do {
            try transport.send(frame)
            WheelModeGuard.lastHostWrite = Date()
            return true
        } catch {
            return false
        }
    }

    /// Forces the next write to be a full handshake. Called periodically as a
    /// backstop, and right after anything that can clear the bar (side key,
    /// reconnect, settings change).
    public func forceRewrite() {
        lastState = .off
        sideModeEnabled = false
        lastWriteAt = .distantPast
    }

    public func logs() -> String {
        logLock.lock()
        defer { logLock.unlock() }
        return logLines.suffix(3000).joined(separator: "\n")
    }

    /// Lets other subsystems leave a note in the same log the diagnostics
    /// window shows, so a "nothing happened" report has an audit trail.
    public func note(_ message: String) {
        log(message)
    }

    public func persistLogs() {
        let text = logs()
        try? text.write(to: logURL, atomically: true, encoding: .utf8)
    }

    private func description(_ state: LightBarState) -> String {
        state.on
            ? "on \(state.color.hex) \(state.brightness)% \(state.pattern.rawValue) \(state.ledCount) LEDs"
            : "off"
    }

    private func log(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "\(formatter.string(from: Date())) \(message)"
        logLock.lock()
        logLines.append(line)
        if logLines.count > 5000 { logLines.removeFirst(logLines.count - 5000) }
        logLock.unlock()
    }
}
