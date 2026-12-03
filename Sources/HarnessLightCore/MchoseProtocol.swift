import Foundation

/// The visual state of the RGB light bar above the arrow keys.
/// The main key backlight is never touched by this integration.
public struct LightBarState: Equatable, Sendable {
    public var on: Bool
    public var color: SignalColor
    public var brightness: Int
    public var pattern: SignalPattern
    public let ledCount: Int = 12

    /// Which built-in firmware effect the band should run. Mode 3 is a solid
    /// colour (all app-driven signals use it); mode 1 is the keyboard's own
    /// "flowing light" animation, which the firmware renders itself -- one
    /// write, no per-frame traffic.
    public var effectMode: UInt8
    /// Only meaningful for firmware effects: 0 for a still colour.
    public var speed: UInt8
    /// Only meaningful for firmware effects (e.g. the flow direction).
    public var direction: UInt8
    /// Preset palette slot. 9 = the custom RGB below, 8 = random/rainbow.
    public var colorIndex: UInt8

    public init(
        on: Bool,
        color: SignalColor,
        brightness: Int,
        pattern: SignalPattern,
        effectMode: UInt8 = QHW.stillEffectMode,
        speed: UInt8 = 0,
        direction: UInt8 = 0,
        colorIndex: UInt8 = QHW.customColorIndex
    ) {
        self.on = on
        self.color = color
        self.brightness = min(100, max(0, brightness))
        self.pattern = pattern
        self.effectMode = effectMode
        self.speed = speed
        self.direction = direction
        self.colorIndex = colorIndex
    }

    public init(_ appearance: SignalAppearance) {
        self.init(
            on: true,
            color: appearance.color,
            brightness: appearance.brightness,
            pattern: appearance.pattern
        )
    }

    public static let off = LightBarState(on: false, color: SignalColor(red: 0, green: 0, blue: 0), brightness: 0, pattern: .steady)

    public var perLEDColors: [SignalColor] {
        guard on else { return Array(repeating: SignalColor(red: 0, green: 0, blue: 0), count: ledCount) }
        return Array(repeating: color, count: ledCount)
    }
}

/// QHW protocol constants reverse-engineered from M HUB 2.0's Web driver
/// (mchose.com.cn `cz-main` bundle). G87 V3 is a QHW keyboard whose arrow-key
/// bar is the `side` light band. The driver controls it by writing the side
/// band's still-effect color and then enabling the side RGB mode in the
/// profile config — NOT by sending a raw LED frame.
public enum QHW {
    public static let reportID: UInt8 = 0x4d
    public static let version: UInt8 = 0x01
    public static let flags: UInt8 = 0x03
    public static let bizCode: UInt8 = 0x00

    // Command IDs (little-endian in bytes 4..5).
    public static let cmdBroadcastEvent: UInt16 = 34          // 0x0022 — occupy mark
    public static let cmdGetLightEffectParams: UInt16 = 512   // 0x0200
    public static let cmdGetProfileConfig: UInt16 = 517       // 0x0205
    public static let cmdSetLightEffectMode: UInt16 = 770     // 0x0302 — enable effect mode (REQUIRED)
    public static let cmdSetLightEffectParams: UInt16 = 771   // 0x0303
    public static let cmdSetProfileConfig: UInt16 = 779       // 0x030b

    // Side light band index and custom color index per the driver.
    public static let sideBandIndex: UInt8 = 2
    public static let customColorIndex: UInt8 = 9
    public static let randomColorIndex: UInt8 = 8
    public static let stillEffectMode: UInt8 = 3

    /// Side-band effect modes, read from M HUB 2.0's effect table
    /// (`qhw-side-light-*` → value). The keyboard renders these itself, so an
    /// idle "flowing light" costs one write instead of a 20 fps frame stream.
    public static let flowingEffectMode: UInt8 = 1   // 流光
    public static let neonEffectMode: UInt8 = 2      // 七彩循环
    public static let breathingEffectMode: UInt8 = 4 // 呼吸

    /// configIndex = profileIndex (low 5 bits) | bandIndex << 5
    public static func lightConfigIndex(profile: UInt8 = 0, band: UInt8 = sideBandIndex) -> UInt8 {
        (profile & 0x1f) | ((band & 0x07) << 5)
    }

    /// M HUB claims exclusive control of the keyboard with a 0x0022 broadcast
    /// every 5 seconds. Payload (confirmed by a real driver capture):
    ///   [0x00] + browserId[0..<8] padded with NUL + expiry(ms).base36 padded with NUL
    public static func occupyMarkPayload(browserID: String, expiresAt: Date) -> [UInt8] {
        let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyz")
        var value = UInt64(max(0, expiresAt.timeIntervalSince1970 * 1000))
        var digits = [Character]()
        repeat {
            digits.insert(alphabet[Int(value % 36)], at: 0)
            value /= 36
        } while value > 0
        let expiry = String(digits)

        func eight(_ text: String) -> [UInt8] {
            let chars = Array(text.prefix(8))
            return (0..<8).map { i in i < chars.count ? UInt8(chars[i].asciiValue ?? 0) : 0 }
        }
        return [0x00] + eight(browserID) + eight(expiry)
    }
}

public enum MchoseFrame {
    /// Builds an exact-length QHW vendor report. A real M HUB capture proved
    /// the driver sends 8 header bytes + payload + 1 checksum (not a padded
    /// 64-byte report), so we mirror that length exactly.
    /// Layout (full report, including the HID report ID at index 0):
    ///   [0]=0x4D [1]=version [2]=flags [3]=payloadLength
    ///   [4..5]=command LE [6]=bizCode [7]=sequence [8..]=payload [last]=xor
    /// Checksum is XOR of bytes 2..(8+len-1): everything after version,
    /// excluding the report ID and the checksum byte itself.
    public static func qhwFrame(command: UInt16, payload: [UInt8], sequence: UInt8) -> [UInt8] {
        var report = [UInt8](repeating: 0, count: 9 + payload.count)
        report[0] = QHW.reportID
        report[1] = QHW.version
        report[2] = QHW.flags
        report[3] = UInt8(truncatingIfNeeded: payload.count)
        report[4] = UInt8(truncatingIfNeeded: command)
        report[5] = UInt8(truncatingIfNeeded: command >> 8)
        report[6] = QHW.bizCode
        report[7] = sequence
        for (i, byte) in payload.enumerated() {
            report[8 + i] = byte
        }
        report[8 + payload.count] = qhwChecksum(report, payloadLength: payload.count)
        return report
    }

    public static func qhwChecksum(_ report: [UInt8], payloadLength: Int) -> UInt8 {
        guard report.count >= 8 + payloadLength else { return 0 }
        return report[2..<(8 + payloadLength)].reduce(UInt8(0), ^)
    }

    /// getLightEffectParams (command 512) payload.
    /// The official SDK always issues this BEFORE writing 771: it selects the
    /// effect slot and returns the current parameters, which the driver then
    /// modifies and writes back. Firmware treats 512 as "open this slot for
    /// editing" — sending 771 without it is silently ignored.
    ///   [configIndex, effectMode, 1]
    public static func selectEffectPayload(
        profile: UInt8 = 0, band: UInt8 = QHW.sideBandIndex, effect: UInt8 = QHW.stillEffectMode
    ) -> [UInt8] {
        [QHW.lightConfigIndex(profile: profile, band: band), effect, 1]
    }

    /// setLightEffectParams (command 771) payload for the side band:
    ///   [configIndex, effectMode] + toLightConfigBytes(8 bytes)
    /// toLightConfigBytes = [isEnabled, lightness, speed, colorIndex, direction, r, g, b]
    public static func setSideEffectPayload(state: LightBarState, customOpcode: UInt16? = nil) -> [UInt8] {
        _ = customOpcode // retained for advanced override compatibility
        let enabled: UInt8 = state.on ? 1 : 0
        let brightness = UInt8(truncatingIfNeeded: state.on ? max(1, state.brightness) : 0)
        // Slow flash is approximated by a low lightness steady color because
        // the driver's still effect (mode 3) has no per-blink parameter here.
        // For firmware effects (flowing/breathing) the speed and direction
        // bytes carry the animation, so they are passed through verbatim.
        let config: [UInt8] = [
            enabled,
            brightness,
            state.on ? state.speed : 0,
            state.colorIndex,
            state.direction,
            state.color.red,
            state.color.green,
            state.color.blue,
        ]
        return [QHW.lightConfigIndex(), state.effectMode] + config
    }

    /// Build the full command bundle used by the driver to show a solid color
    /// on the G87 V3 side bar. Each element is a separate HID report.
    public static func sideBarReports(
        state: LightBarState,
        profileBytes: [UInt8]?,
        sequence: UInt8
    ) -> [[UInt8]] {
        var reports: [[UInt8]] = []
        // 1) Select the side band's effect slot (command 512). This mirrors
        //    getLightEffectParams in the official SDK and is REQUIRED before
        //    the parameter write: firmware opens the slot here, and a 771
        //    sent without it is dropped.
        reports.append(qhwFrame(
            command: QHW.cmdGetLightEffectParams,
            payload: selectEffectPayload(effect: state.effectMode),
            sequence: sequence
        ))
        // 2) Write the side band's still effect color (command 771).
        reports.append(qhwFrame(
            command: QHW.cmdSetLightEffectParams,
            payload: setSideEffectPayload(state: state),
            sequence: sequence &+ 1
        ))
        // 3) Enable the side band's effect mode (command 770).
        //    payload = [profileIndex, bandIndex, effectMode]; the driver's
        //    "qhw-side-light-constant-on" uses effectMode=3. WITHOUT THIS
        //    FRAME the keyboard stores the color but never lights the bar.
        reports.append(qhwFrame(
            command: QHW.cmdSetLightEffectMode,
            payload: [0, QHW.sideBandIndex, state.effectMode],
            sequence: sequence &+ 2
        ))
        // 4) If we have a profile config snapshot, set sideRGBMode to
        //    normalEffect=3 (custom still) and mark the side band enabled
        //    (command 779). toEffectTypeValue packs "side" (2) in the low
        //    nibble and the enabled flags in the high nibble, where the side
        //    bit is 0x20.
        if var profile = profileBytes, profile.count >= 10 {
            profile[5] = state.effectMode          // sideRGBMode.normalEffect
            let effectByte = profile[9]
            let lightConfigType = effectByte & 0x0f
            profile[9] = (effectByte & 0xf0) | 0x20 | lightConfigType
            reports.append(qhwFrame(
                command: QHW.cmdSetProfileConfig,
                payload: profile,
                sequence: sequence &+ 3
            ))
        }
        return reports
    }

    /// 0x0022 broadcast that claims the keyboard for this host for five
    /// seconds. The official driver refreshes it while its window is focused.
    public static func occupyFrame(browserID: String, expiresAt: Date, sequence: UInt8) -> [UInt8] {
        qhwFrame(
            command: QHW.cmdBroadcastEvent,
            payload: QHW.occupyMarkPayload(browserID: browserID, expiresAt: expiresAt),
            sequence: sequence
        )
    }

    /// Older MCHOSE keyboards: 20-byte report 0x13, additive checksum.
    public static func legacyReport(state: LightBarState) -> [UInt8] {
        let mode: UInt8 = !state.on ? 0x00 : (state.pattern == .slowFlash ? 0x02 : 0x01)
        var report = [UInt8](repeating: 0, count: 20)
        report[0] = 0x13
        report[1] = 0x31
        report[2] = 0x02
        report[3] = mode
        report[4] = UInt8(truncatingIfNeeded: state.brightness)
        report[5] = state.color.red
        report[6] = state.color.green
        report[7] = state.color.blue
        report[8] = UInt8(truncatingIfNeeded: state.ledCount)
        report[19] = report[0..<19].reduce(UInt8(0), &+)
        return report
    }

    public static func legacyChecksum(_ report: [UInt8]) -> UInt8 {
        guard report.count == 20 else { return 0 }
        return report[0..<19].reduce(UInt8(0), &+)
    }

    /// Best-effort readback check for command 771 responses.
    public static func echoedState(
        in response: [UInt8],
        mode: MchoseProtocolMode,
        opcode: UInt16,
        expected: LightBarState
    ) -> Bool? {
        switch mode {
        case .qhw:
            guard response.count >= 18, response[0] == QHW.reportID,
                  UInt16(response[4]) | (UInt16(response[5]) << 8) == QHW.cmdSetLightEffectParams else { return nil }
            let payloadLength = Int(response[3])
            guard payloadLength >= 10, 8 + payloadLength < response.count,
                  response[8 + payloadLength] == qhwChecksum(response, payloadLength: payloadLength) else { return nil }
            let expectedPayload = setSideEffectPayload(state: expected)
            return Array(response[8..<(8 + expectedPayload.count)]) == expectedPayload
        case .legacy13:
            guard response.count == 20,
                  response[19] == legacyChecksum(response),
                  response[0] == 0x13, response[1] == 0x31 else { return nil }
            return response[2] == 0x02 && Array(response[3...8]) == Array(qhwModeBytes(expected))
        }
    }

    private static func qhwModeBytes(_ state: LightBarState) -> [UInt8] {
        [
            !state.on ? 0x00 : (state.pattern == .slowFlash ? 0x02 : 0x01),
            UInt8(truncatingIfNeeded: state.brightness),
            state.color.red, state.color.green, state.color.blue,
            UInt8(truncatingIfNeeded: state.ledCount),
        ]
    }
}
