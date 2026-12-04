import Foundation

// MARK: - Signals

public enum SignalKind: String, Codable, CaseIterable, Sendable {
    case execution
    case attention
    case completion

    public var sortOrder: Int {
        switch self { case .attention: return 0; case .execution: return 1; case .completion: return 2 }
    }
}

public enum SignalPattern: String, Codable, CaseIterable, Sendable {
    case steady
    case slowFlash
}

/// How a state is drawn on the bar.
///
/// The bar is **one colour for all 12 LEDs** -- the vendor protocol writes a
/// single RGB + brightness for the whole band, there is no per-LED frame. So a
/// "gradient that runs left to right" is the keyboard's own flowing-light
/// effect (`flow`), which the firmware renders as a bright head with a fading
/// tail moving along the bar. The app-side looks (`progress`, `breathe`) are
/// brightness ramps over that same single colour.
public enum SignalEffect: String, Codable, CaseIterable, Sendable {
    /// Constant colour.
    case solid
    /// LED strip filling left → right, looping (app-driven brightness ramp).
    case progress
    /// Inhale/exhale (app-driven brightness ramp).
    case breathe
    /// Firmware 流光: a bright head travelling left → right with a fading tail.
    case flow
    /// Firmware 七彩循环: the whole band cycles hues.
    case neon

    /// The QHW effect mode when the firmware animates it; nil for app-driven
    /// looks, which ride the still effect and vary brightness only.
    public var firmwareMode: UInt8? {
        switch self {
        case .flow: return QHW.flowingEffectMode
        case .neon: return QHW.neonEffectMode
        case .solid, .progress, .breathe: return nil
        }
    }

    public var isFirmwareDriven: Bool { firmwareMode != nil }
}

public struct SignalColor: Codable, Equatable, Sendable {
    public var red: UInt8
    public var green: UInt8
    public var blue: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public init?(hex: String) {
        var text = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6 else { return nil }
        var value: UInt64 = 0
        guard Scanner(string: text).scanHexInt64(&value) else { return nil }
        self.init(
            red: UInt8((value >> 16) & 0xff),
            green: UInt8((value >> 8) & 0xff),
            blue: UInt8(value & 0xff)
        )
    }

    public var hex: String {
        String(format: "#%02X%02X%02X", red, green, blue)
    }
}

public struct SignalAppearance: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var color: SignalColor
    public var brightness: Int
    public var pattern: SignalPattern
    /// Only used by the completion signal; 1...60 seconds.
    public var displaySeconds: Int
    /// How the state is drawn (solid / progress / breathe / flow / neon).
    public var effect: SignalEffect
    /// 1...9. Firmware effects read it as their own speed; the app-driven
    /// looks map it onto their period.
    public var speed: Int
    /// 0 or 1. Only the flowing effect uses it (0 = right → left).
    public var direction: Int
    /// Firmware effects only: use the keyboard's random palette instead of the
    /// custom colour below.
    public var randomPalette: Bool
    /// Alert looks keep a high brightness floor: a dimmed red LED turns
    /// rose-gold, which is not what "low balance" should look like.
    public var alert: Bool

    public init(
        enabled: Bool = true,
        color: SignalColor,
        brightness: Int = 100,
        pattern: SignalPattern = .steady,
        displaySeconds: Int = 5,
        effect: SignalEffect = .solid,
        speed: Int = 4,
        direction: Int = 1,
        randomPalette: Bool = false,
        alert: Bool = false
    ) {
        self.enabled = enabled
        self.color = color
        self.brightness = min(100, max(1, brightness))
        self.pattern = pattern
        self.displaySeconds = min(60, max(1, displaySeconds))
        self.effect = effect
        self.speed = min(9, max(1, speed))
        self.direction = min(1, max(0, direction))
        self.randomPalette = randomPalette
        self.alert = alert
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, color, brightness, pattern, displaySeconds
        case effect, speed, direction, randomPalette, alert
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        color = try c.decodeIfPresent(SignalColor.self, forKey: .color)
            ?? SignalColor(red: 255, green: 255, blue: 255)
        brightness = min(100, max(1, try c.decodeIfPresent(Int.self, forKey: .brightness) ?? 100))
        pattern = try c.decodeIfPresent(SignalPattern.self, forKey: .pattern) ?? .steady
        displaySeconds = min(60, max(1, try c.decodeIfPresent(Int.self, forKey: .displaySeconds) ?? 5))
        // Profiles written before effects existed showed a steady colour.
        effect = try c.decodeIfPresent(SignalEffect.self, forKey: .effect) ?? .solid
        speed = min(9, max(1, try c.decodeIfPresent(Int.self, forKey: .speed) ?? 4))
        direction = min(1, max(0, try c.decodeIfPresent(Int.self, forKey: .direction) ?? 1))
        randomPalette = try c.decodeIfPresent(Bool.self, forKey: .randomPalette) ?? false
        alert = try c.decodeIfPresent(Bool.self, forKey: .alert) ?? false
    }
}

public enum AggregateState: Equatable, Sendable {
    case off
    case signal(SignalKind, SignalAppearance)

    public var kind: SignalKind? {
        if case .signal(let kind, _) = self { return kind }
        return nil
    }

    /// The static `LightBarState` for this aggregate, or `.off`. Used by the
    /// non-animated write path.
    public func appearanceOrOff(preferences: Preferences) -> LightBarState {
        appearanceOrOff(preferences: preferences, at: 0)
    }

    public func appearanceOrOff(preferences: Preferences, at elapsed: TimeInterval) -> LightBarState {
        switch self {
        case .off:
            guard preferences.protocolMode == .qhw else { return .off }
            return preferences.idle.barState(at: elapsed)
        case .signal(_, let appearance):
            return appearance.barState(at: elapsed)
        }
    }
}

extension SignalAppearance {
    /// Seconds for one sweep of the moving looks (progress / flow / neon).
    /// Shared by the keyboard frames, the settings preview and the menu-bar
    /// icon so all three animate in lockstep.
    public var sweepPeriod: TimeInterval {
        switch effect {
        case .neon: return max(0.7, 2.0 - Double(speed) * 0.12)
        default: return max(0.7, 2.4 - Double(speed) * 0.15)
        }
    }

    /// 0...1 position of the moving head, already mirrored for `direction`.
    public func sweepPosition(at elapsed: TimeInterval) -> Double {
        let phase = elapsed.truncatingRemainder(dividingBy: sweepPeriod) / sweepPeriod
        return direction == 1 ? phase : 1 - phase
    }

    /// 0...1 inhale/exhale, 0 at the trough.
    public func breatheWave(at elapsed: TimeInterval) -> Double {
        let period = max(1.0, 3.6 - Double(speed) * 0.25)
        return (sin(elapsed / period * 2 * .pi) + 1) / 2
    }

    /// Breathing that never dims into a muddy mid-tone. The bar is one colour
    /// for the whole band, and a dimmed pure red reads as rose gold/brown, so
    /// an alert keeps its floor high and settles at full brightness.
    public func alertBreatheWave(at elapsed: TimeInterval) -> Double {
        // Slow, deep and unmistakable: ~1.6 s up, 1.6 s down. A slow pulse in
        // peripheral vision reads as "breathing"; a fast shallow shimmer does
        // not. The colour stays pure red, so darkening it does not shift the
        // hue towards rose gold.
        let period = max(1.6, 3.2 - Double(speed) * 0.18)
        let t = (sin(elapsed / period * 2 * .pi - .pi / 2) + 1) / 2
        return t
    }

    /// Firmware effects that paint their own palette instead of `color`.
    public var usesRandomPalette: Bool {
        effect.isFirmwareDriven && randomPalette
    }

    /// The frame this appearance shows at `elapsed` seconds into the state.
    ///
    /// Firmware effects (flow / neon) ignore the time: the keyboard animates
    /// them itself, so the frame is constant and the caller writes it once
    /// (plus a keepalive). The app-driven looks recompute brightness every
    /// tick, which is all the protocol allows -- one colour, no per-LED data.
    public func barState(at elapsed: TimeInterval) -> LightBarState {
        guard enabled else { return .off }
        let mode = effect.firmwareMode ?? QHW.stillEffectMode
        let colorIndex: UInt8 = (effect.isFirmwareDriven && randomPalette)
            ? QHW.randomColorIndex
            : QHW.customColorIndex

        switch effect {
        case .solid, .flow, .neon:
            return LightBarState(
                on: true, color: color, brightness: brightness, pattern: pattern,
                effectMode: mode, speed: UInt8(clamping: speed),
                direction: UInt8(clamping: direction), colorIndex: colorIndex
            )

        case .progress:
            // A sawtooth that fills left → right, then restarts. Faster speed
            // = shorter period, so the "fill" is more urgent.
            let phase = elapsed.truncatingRemainder(dividingBy: sweepPeriod) / sweepPeriod
            let level = max(6, Int(phase * Double(brightness)))
            return LightBarState(
                on: true, color: color, brightness: level, pattern: .steady,
                effectMode: QHW.stillEffectMode, speed: 0, direction: 0,
                colorIndex: QHW.customColorIndex
            )

        case .breathe:
            let wave = alert ? alertBreatheWave(at: elapsed) : breatheWave(at: elapsed)
            // Alerts swing much wider than ordinary looks: a shallow pulse is
            // easy to miss when the keyboard is not being looked at.
            let floor = alert ? 0.26 : 0.18
            let level = max(6, Int(Double(brightness) * (floor + (1 - floor) * wave)))
            return LightBarState(
                on: true, color: color, brightness: level, pattern: .steady,
                effectMode: QHW.stillEffectMode, speed: 0, direction: 0,
                colorIndex: QHW.customColorIndex
            )
        }
    }
}

/// Compact, privacy-preserving counts. Never contains task names or prompt text.
public struct SignalSummary: Equatable, Sendable {
    public var execution: Int = 0
    public var attention: Int = 0
    public var completion: Int = 0
    public var hidden: Set<SignalKind> = []

    public var total: Int { execution + attention + completion }

    public init(execution: Int = 0, attention: Int = 0, completion: Int = 0, hidden: Set<SignalKind> = []) {
        self.execution = execution
        self.attention = attention
        self.completion = completion
        self.hidden = hidden
    }

    public mutating func increment(_ kind: SignalKind) {
        switch kind {
        case .execution: execution += 1
        case .attention: attention += 1
        case .completion: completion += 1
        }
    }
}

// MARK: - Preferences

public enum InterfaceStyle: String, Codable, CaseIterable, Sendable {
    case system, light, dark
}

public enum AppLanguage: String, Codable, CaseIterable, Sendable {
    case system, zhHans, en
}

/// What one wheel notch changes inside DeepSeek Harness.
public enum WheelAction: String, Codable, CaseIterable, Sendable {
    /// Step the current model's reasoning effort (off / low / high / max).
    case reasoning
    /// Step through the provider's model catalog.
    case model
}

public enum MchoseProtocolMode: String, Codable, CaseIterable, Sendable {
    /// M HUB 2.0 vendor framing: report 0x4D with XOR checksum.
    case qhw
    /// Older MCHOSE 20-byte report 0x13 with additive checksum.
    case legacy13
}

public struct Preferences: Codable, Equatable, Sendable {
    public var signals: [String: SignalAppearance]
    /// What the bar shows when nothing is running. The keyboard's own flowing
    /// light by default, so idle looks like the user configured it in M HUB.
    public var idle: SignalAppearance
    public var style: InterfaceStyle
    public var language: AppLanguage
    public var launchAtLogin: Bool
    public var protocolMode: MchoseProtocolMode
    /// QHW lighting effect command override. Reverse-engineered from M HUB
    /// 2.0: setLightEffectParams is command 0x0303 (771).
    public var lightingOpcode: UInt16
    /// Reserved for advanced probing; the driver uses flags=3 for QHW frames.
    public var qhwFlags: Int
    public var demoMode: Bool
    public var verifiedDeviceIDs: [String]
    /// Wheel gesture. The bridge plugin is still installed and reporting
    /// status when this is off; only the gesture is disabled.
    public var modelSwitchEnabled: Bool
    /// What one notch changes: the reasoning effort (default) or the model.
    public var wheelAction: WheelAction
    /// Relaunch DeepSeek Harness hidden after the user quits it, so the side
    /// key always has a warm window to show (instant summon).
    public var keepHarnessWarm: Bool
    /// Hand the keyboard back to the official driver: stop writing the light
    /// bar, stop claiming the device and stop forcing the wheel mode, so M HUB
    /// (and the keyboard's own profile) own the wheel, side key and lights
    /// again. The menu-bar app keeps running and resumes instantly when off.
    public var officialMode: Bool
    /// Keep the "finished" look on the bar until the user operates Harness
    /// again, instead of clearing it after `completion.displaySeconds`.
    public var completionUntilInteraction: Bool
    /// Watch the signed-in account balance and show a red breathing bar while
    /// it is below `balanceThreshold`.
    public var balanceAlertEnabled: Bool
    /// Threshold in the wallet currency (CNY). Defaults to 8.8 for testing.
    public var balanceThreshold: Double
    /// Bumped when the looks change shape. 0 = a profile written before effects
    /// existed, where every state could only be a steady colour.
    public var schemaVersion: Int

    public init() {
        signals = [
            SignalKind.execution.rawValue: SignalAppearance(
                color: SignalColor(red: 0, green: 140, blue: 255),
                effect: .flow, speed: 5, direction: 1
            ),
            SignalKind.attention.rawValue: SignalAppearance(
                color: SignalColor(red: 255, green: 132, blue: 0),
                effect: .breathe, speed: 6
            ),
            SignalKind.completion.rawValue: SignalAppearance(
                color: SignalColor(red: 0, green: 255, blue: 0),
                effect: .breathe, speed: 4
            ),
        ]
        // What the user set in M HUB: flowing light, random palette, speed 4,
        // left → right. Replaying it keeps idle identical to the driver.
        idle = SignalAppearance(
            color: SignalColor(red: 255, green: 255, blue: 255),
            brightness: 100, effect: .flow, speed: 4, direction: 1,
            randomPalette: true
        )
        style = .system
        language = .system
        launchAtLogin = true
        protocolMode = .qhw
        lightingOpcode = 0x0303
        qhwFlags = 3
        demoMode = false
        verifiedDeviceIDs = []
        modelSwitchEnabled = true
        wheelAction = .reasoning
        keepHarnessWarm = true
        officialMode = false
        completionUntilInteraction = true
        balanceAlertEnabled = true
        balanceThreshold = 8.8
        schemaVersion = Preferences.currentSchemaVersion
    }

    public func appearance(for kind: SignalKind) -> SignalAppearance {
        signals[kind.rawValue] ?? SignalAppearance(color: SignalColor(red: 255, green: 255, blue: 255))
    }

    public mutating func setAppearance(_ appearance: SignalAppearance, for kind: SignalKind) {
        signals[kind.rawValue] = appearance
    }

    private enum CodingKeys: String, CodingKey {
        case signals, idle, style, language, launchAtLogin, protocolMode
        case lightingOpcode, qhwFlags, demoMode, verifiedDeviceIDs, modelSwitchEnabled, wheelAction, keepHarnessWarm
        case officialMode, completionUntilInteraction
        case balanceAlertEnabled, balanceThreshold
        case schemaVersion
    }

    public static let currentSchemaVersion = 1

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        signals = try c.decodeIfPresent([String: SignalAppearance].self, forKey: .signals) ?? [:]
        style = try c.decodeIfPresent(InterfaceStyle.self, forKey: .style) ?? .system
        language = try c.decodeIfPresent(AppLanguage.self, forKey: .language) ?? .system
        launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? true
        protocolMode = try c.decodeIfPresent(MchoseProtocolMode.self, forKey: .protocolMode) ?? .qhw
        lightingOpcode = try c.decodeIfPresent(UInt16.self, forKey: .lightingOpcode) ?? 0x0303
        qhwFlags = try c.decodeIfPresent(Int.self, forKey: .qhwFlags) ?? 3
        demoMode = try c.decodeIfPresent(Bool.self, forKey: .demoMode) ?? false
        verifiedDeviceIDs = try c.decodeIfPresent([String].self, forKey: .verifiedDeviceIDs) ?? []
        modelSwitchEnabled = try c.decodeIfPresent(Bool.self, forKey: .modelSwitchEnabled) ?? true
        wheelAction = try c.decodeIfPresent(WheelAction.self, forKey: .wheelAction) ?? .reasoning
        keepHarnessWarm = try c.decodeIfPresent(Bool.self, forKey: .keepHarnessWarm) ?? true
        officialMode = try c.decodeIfPresent(Bool.self, forKey: .officialMode) ?? false
        completionUntilInteraction = try c.decodeIfPresent(Bool.self, forKey: .completionUntilInteraction) ?? true
        balanceAlertEnabled = try c.decodeIfPresent(Bool.self, forKey: .balanceAlertEnabled) ?? true
        balanceThreshold = min(1_000_000, max(0, try c.decodeIfPresent(Double.self, forKey: .balanceThreshold) ?? 8.8))
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0

        // Fill in anything an older profile lacks.
        let defaults = Preferences()
        idle = try c.decodeIfPresent(SignalAppearance.self, forKey: .idle) ?? defaults.idle
        for kind in SignalKind.allCases where signals[kind.rawValue] == nil {
            signals[kind.rawValue] = defaults.appearance(for: kind)
        }

        // Profiles from before effects existed could only be steady colours, so
        // a missing effect is not a user choice. Adopt the new default looks
        // (flowing blue while working, breathing when done) and keep whatever
        // colours and brightness the user had picked.
        if schemaVersion < 1 {
            for kind in SignalKind.allCases {
                let template = defaults.appearance(for: kind)
                guard var appearance = signals[kind.rawValue] else { continue }
                appearance.effect = template.effect
                appearance.speed = template.speed
                appearance.direction = template.direction
                signals[kind.rawValue] = appearance
            }
            idle = defaults.idle
            schemaVersion = Preferences.currentSchemaVersion
        }
    }
}

// MARK: - Device

public enum HIDBus: String, Codable, Sendable {
    case usb, bluetooth, other
}

public struct HIDDeviceDescriptor: Codable, Equatable, Sendable {
    public var id: String
    public var vendorID: UInt16
    public var productID: UInt16
    public var product: String
    public var bus: HIDBus
    public var usagePage: UInt16
    public var usage: UInt16
    public var maxOutputReportSize: Int

    public init(
        id: String, vendorID: UInt16, productID: UInt16, product: String,
        bus: HIDBus, usagePage: UInt16, usage: UInt16, maxOutputReportSize: Int
    ) {
        self.id = id
        self.vendorID = vendorID
        self.productID = productID
        self.product = product
        self.bus = bus
        self.usagePage = usagePage
        self.usage = usage
        self.maxOutputReportSize = maxOutputReportSize
    }

    public var redactedDescription: String {
        String(format: "%04x:%04x · %@ · %@", vendorID, productID, bus.rawValue, product)
    }
}

public enum DeviceSelectionError: Error, Equatable, Sendable {
    case notFound
    case ambiguous([String])
    case unsupportedInterface([String])
}

public enum HarnessLightError: Error, Equatable, Sendable {
    case deviceNotConnected
    case writeFailed(String)
    case readbackMismatch
    case unsupportedPattern
    case invalidReport
    case bridgeUnavailable(String)
    case demoOnly
}

// MARK: - Localization (embedded, no external resource bundle required)

public enum L {
    public static let table: [String: [String: String]] = [
        "zh-Hans": [
            "app.name": "迈从滑祖器",
            "menu.execution": "执行中", "menu.attention": "需要回应", "menu.completion": "已完成",
            "menu.off": "无活动任务", "menu.settings": "设置…", "menu.preview": "灯光测试",
            "menu.diagnostics": "诊断报告…", "menu.quit": "退出 迈从滑祖器",
            "menu.connected": "已连接 迈从 G87 V3", "menu.disconnected": "键盘未连接",
            "menu.demo": "演示模式", "menu.summary": "%d 个会话 · 执行 %d · 待回应 %d · 刚完成 %d",
            "menu.model": "模型：%@",
            "menu.bridgeOnline": "DSH 桥接在线", "menu.bridgeOffline": "DSH 桥接离线",
            "menu.bridgeMissing": "DSH 桥接未安装",
            "settings.title": "迈从滑祖器", "settings.lights": "灯条",
            "settings.launchAtLogin": "开机自启",
            "settings.officialMode": "让出键盘控制权（官方模式）",
            "settings.completionPersist": "完成后保持绿色，直到再次操作 DeepSeek Harness",
            "settings.completionPersistHint": "开启后，任务完成的绿色不会自动消失；你在 DeepSeek Harness 里点击、打字或滚动时才会回到空闲灯效。",

            "settings.officialModeHint": "开启后不再改灯条、不再占用设备、不再拦截滚轮和侧键，滚轮/侧键/灯条全部回到 M HUB 与键盘自身的设置。双击侧键也可随时切换。",
            "menu.officialMode": "官方模式（双击侧键可切换）",
            "menu.officialModeHint": "也可以双击侧键快速切换",

            "settings.launchAtLoginHint": "登录 macOS 后自动运行，侧键、灯效和余额提醒随开随用。",
            "settings.launchAtLoginApproval": "已加入登录项，但需要你在「系统设置 → 通用 → 登录项」中允许。",
            "settings.launchAtLoginOpen": "打开登录项设置",
            "settings.appearance": "外观",
            "settings.language": "语言",
            "settings.styleSystem": "跟随系统",
            "settings.styleLight": "浅色",
            "settings.styleDark": "深色",
            "settings.languageSystem": "跟随系统",

            "settings.harness": "DeepSeek Harness", "settings.general": "通用", "settings.advanced": "高级",
            "settings.hint": "灯光显示在方向键上方的 RGB 灯条（12 颗灯珠），主键区背光保持不变。",
            "settings.execution": "执行中", "settings.attention": "需要回应", "settings.completion": "已完成",
            "settings.enabled": "显示该信号", "settings.color": "颜色", "settings.brightness": "亮度",
            "settings.pattern": "样式", "settings.steady": "常亮", "settings.slowFlash": "慢闪",
            "settings.duration": "完成后保持", "settings.seconds": "秒",
            "settings.bridge": "桥接插件", "settings.bridgeOnline": "在线", "settings.bridgeOffline": "离线",
            "settings.bridgeMissing": "未安装", "settings.bridgeVersion": "版本 %@",
            "settings.bridgeHint": "DeepSeek Harness 内的桥接插件把会话状态写到本地文件，并接收滚轮发送的推理等级 / 模型切换命令。只上报状态与模型标识，不读取对话内容。",
            "settings.installBridge": "安装桥接插件…", "settings.revealBridge": "在 Finder 中显示插件",
            "settings.installNow": "自动安装到 DSH", "settings.reinstallBridge": "重新安装 / 更新",
            "settings.bridgeInstallBody": "安装分三步：1) 点下方按钮，把插件复制到固定目录并在 Finder 中显示；2) 在 DeepSeek Harness 的「插件 → 添加插件」中选择该文件夹；3) 重启 DeepSeek Harness，回到这里确认状态变为「在线」。",
            "settings.openHarness": "打开 DeepSeek Harness",
            "settings.bridgeInstalled": "桥接插件已安装，等待 DSH 心跳…",
            "settings.bridgeRestart": "请重启 DeepSeek Harness 以加载插件",
            "settings.bridgeInstructions": "插件已复制到 Application Support。请在 DSH 的「插件 → 添加插件」中选择该文件夹，然后重启 DSH。",
            "settings.currentModel": "当前模型", "settings.modelUnknown": "未知（等待桥接心跳）",
            "settings.modelSwitch": "启用滚轮手势", "settings.wheelAction": "滚轮调节",
            "settings.wheelReasoning": "推理等级", "settings.wheelModel": "模型",
            "settings.modelSwitchHint": "仅在 DeepSeek Harness 位于前台时生效；一格一级（推理等级含智能体团队协作，或按设置切模型）。",
            "settings.hotkeyHint": "无线模式下可用 ⌃⌥⇧D 唤起 DeepSeek Harness；双击侧键在官方模式与迈从滑祖器之间切换。",
            "settings.balanceTitle": "余额不足提醒",
            "settings.balanceEnable": "余额低于阈值时，灯条亮红色呼吸灯",
            "settings.balanceThreshold": "阈值",
            "settings.balanceUnit": "元",
            "settings.balanceHint": "通过 DSH 桥接读取账号钱包余额（充值 + 赠送），每分钟检查一次。",
            "settings.balanceRefresh": "查询余额",
            "settings.balanceUnknown": "尚未查询",
            "settings.balanceBridgeOffline": "DSH 桥接离线，无法查询余额",
            "settings.balanceAlert": "余额不足，灯条红色呼吸中",

            "settings.keepWarm": "退出后在后台保持 DSH（侧键秒开）",
            "settings.keepWarmHint": "DSH 退出后会自动以隐藏窗口重新启动，占一点内存，但侧键/快捷键可瞬间打开。关闭则完全交给系统冷启动。",
            "menu.stepReasoning": "切换推理等级（测试）", "menu.stepModel": "切换模型（测试）",
            "settings.consentTitle": "安装桥接插件", "settings.consentBody":
                "桥接插件名为 harness-light-bridge。它只上报会话状态与模型标识，不读取对话内容；安装完成后需要重启 DeepSeek Harness。",
            "settings.confirm": "安装", "settings.cancel": "取消",
            "settings.demo": "演示模式（不连接键盘）", "settings.protocol": "协议模式",
            "settings.opcode": "灯光命令码（十六进制）", "settings.flags": "QHW flags（1 或 3）",
            "settings.verify": "写入并目视确认",
            "settings.idle": "空闲", "settings.effect": "效果", "settings.speed": "速度",
            "settings.direction": "方向", "settings.leftToRight": "左 → 右",
            "settings.rightToLeft": "右 → 左", "settings.randomPalette": "用键盘自带随机配色",
            "settings.previewThis": "预览", "settings.previewing": "预览中…",
            "effect.solid": "常亮", "effect.progress": "进度", "effect.breathe": "呼吸",
            "effect.flow": "流光", "effect.neon": "七彩",
            "preview.stop": "停止预览",
            "settings.verified": "该键盘已通过目视确认", "settings.unverified": "尚未目视确认，灯光写入标记为实验性",
            "preview.title": "灯光测试", "preview.body": "依次显示三种信号，请在键盘上确认灯条颜色。",
            "preview.confirm": "确认灯光正确", "preview.reject": "看起来不对",
            "diagnostics.title": "诊断报告", "diagnostics.export": "导出到文件…",
            "error.ambiguous": "检测到多把键盘，请只连接一把 G87 V3。",
            "error.notFound": "未找到迈从 G87 V3 的 HID 控制接口。",
            "error.unsupported": "找到了键盘，但没有可用的灯光控制接口。",
            "error.write": "灯光写入失败：%@", "error.mismatch": "协议回读与期望状态不一致。",
            "error.bridge": "桥接插件安装失败：%@",
            "error.permission": "需要「辅助功能」权限才能把 DeepSeek Harness 调到前台。",
        ],
        "en": [
            "app.name": "迈从滑祖器",
            "menu.execution": "Executing", "menu.attention": "Needs you", "menu.completion": "Completed",
            "menu.off": "No active tasks", "menu.settings": "Settings…", "menu.preview": "Light test",
            "menu.diagnostics": "Diagnostics…", "menu.quit": "Quit 迈从滑祖器",
            "menu.connected": "MCHOSE G87 V3 connected", "menu.disconnected": "Keyboard disconnected",
            "menu.demo": "Demo mode", "menu.summary": "%d sessions · %d executing · %d waiting · %d just done",
            "menu.model": "Model: %@",
            "menu.bridgeOnline": "DSH bridge online", "menu.bridgeOffline": "DSH bridge offline",
            "menu.bridgeMissing": "DSH bridge not installed",
            "settings.title": "迈从滑祖器", "settings.lights": "Light bar",
            "settings.launchAtLogin": "Launch at login",
            "settings.officialMode": "Hand the keyboard back (official mode)",
            "settings.completionPersist": "Keep the finished look until DeepSeek Harness is used again",
            "settings.completionPersistHint": "The completion colour stays on the bar instead of timing out; it clears when you click, type or scroll in DeepSeek Harness.",

            "settings.officialModeHint": "Stops writing the light bar, stops claiming the device and stops reacting to the wheel and side key, so M HUB and the keyboard's own profile control all three again. Double-click the side key to switch anytime.",
            "menu.officialMode": "Official mode (double-click the side key)",
            "menu.officialModeHint": "Or double-click the side key",

            "settings.launchAtLoginHint": "Starts with macOS so the side key, light bar and balance alert are ready immediately.",
            "settings.launchAtLoginApproval": "Added to Login Items, but macOS still needs you to allow it in System Settings → General → Login Items.",
            "settings.launchAtLoginOpen": "Open Login Items",
            "settings.appearance": "Appearance",
            "settings.language": "Language",
            "settings.styleSystem": "System",
            "settings.styleLight": "Light",
            "settings.styleDark": "Dark",
            "settings.languageSystem": "Follow system",

            "settings.harness": "DeepSeek Harness", "settings.general": "General", "settings.advanced": "Advanced",
            "settings.hint": "Signals appear on the RGB light bar above the arrow keys (12 LEDs); main key backlight is untouched.",
            "settings.execution": "Executing", "settings.attention": "Needs you", "settings.completion": "Completed",
            "settings.enabled": "Show this signal", "settings.color": "Color", "settings.brightness": "Brightness",
            "settings.pattern": "Pattern", "settings.steady": "Steady", "settings.slowFlash": "Slow flash",
            "settings.duration": "Keep completion for", "settings.seconds": "seconds",
            "settings.bridge": "Bridge plugin", "settings.bridgeOnline": "Online", "settings.bridgeOffline": "Offline",
            "settings.bridgeMissing": "Not installed", "settings.bridgeVersion": "version %@",
            "settings.bridgeHint": "The plugin inside DeepSeek Harness writes session state to local files and accepts the wheel's reasoning-effort / model-step commands. It reports state and model identity only; it never reads conversation content.",
            "settings.installBridge": "Install bridge plugin…", "settings.revealBridge": "Reveal plugin in Finder",
            "settings.installNow": "Install into DSH", "settings.reinstallBridge": "Reinstall / update",
            "settings.bridgeInstallBody": "Three steps: 1) press the button below to stage the plugin and reveal it in Finder; 2) in DeepSeek Harness use Plugins → Add plugin and choose that folder; 3) restart DeepSeek Harness and confirm this page shows Online.",
            "settings.openHarness": "Open DeepSeek Harness",
            "settings.bridgeInstalled": "Bridge installed; waiting for a DSH heartbeat…",
            "settings.bridgeRestart": "Restart DeepSeek Harness to load the plugin",
            "settings.bridgeInstructions": "The plugin is staged in Application Support. In DSH choose Plugins → Add plugin and pick that folder, then restart DSH.",
            "settings.currentModel": "Current model", "settings.modelUnknown": "Unknown (waiting for a heartbeat)",
            "settings.modelSwitch": "Wheel gestures", "settings.wheelAction": "Wheel adjusts",
            "settings.wheelReasoning": "Reasoning effort", "settings.wheelModel": "Model",
            "settings.modelSwitchHint": "Only while DeepSeek Harness is frontmost; one notch = one level (reasoning levels + Agent Teams, or models when selected).",
            "settings.hotkeyHint": "On 2.4G, press ⌃⌥⇧D to summon DeepSeek Harness; double-click the side key to switch between official mode and the app.",
            "settings.balanceTitle": "Low balance alert",
            "settings.balanceEnable": "Show a red breathing bar when the balance is below the threshold",
            "settings.balanceThreshold": "Threshold",
            "settings.balanceUnit": "CNY",
            "settings.balanceHint": "Reads the wallet balance (recharge + bonus) through the DSH bridge once a minute.",
            "settings.balanceRefresh": "Check balance",
            "settings.balanceUnknown": "Not checked yet",
            "settings.balanceBridgeOffline": "DSH bridge is offline; cannot check the balance",
            "settings.balanceAlert": "Balance is low; the bar is breathing red",

            "settings.keepWarm": "Keep DSH in the background after quit (instant side key)",
            "settings.keepWarmHint": "After DSH quits it is relaunched with a hidden window, using a little memory so the side key opens it instantly. Turn off to let the system cold-start it.",
            "menu.stepReasoning": "Step reasoning effort (test)", "menu.stepModel": "Step model (test)",
            "settings.consentTitle": "Install the bridge plugin", "settings.consentBody":
                "The plugin is named harness-light-bridge. It reports session state and model identity only, never conversation content; DeepSeek Harness must be restarted afterwards.",
            "settings.confirm": "Install", "settings.cancel": "Cancel",
            "settings.demo": "Demo mode (no keyboard)", "settings.protocol": "Protocol mode",
            "settings.opcode": "Lighting opcode (hex)", "settings.flags": "QHW flags (1 or 3)",
            "settings.verify": "Write and confirm visually",
            "settings.idle": "Idle", "settings.effect": "Effect", "settings.speed": "Speed",
            "settings.direction": "Direction", "settings.leftToRight": "Left → right",
            "settings.rightToLeft": "Right → left", "settings.randomPalette": "Use the keyboard's random palette",
            "settings.previewThis": "Preview", "settings.previewing": "Previewing…",
            "effect.solid": "Solid", "effect.progress": "Progress", "effect.breathe": "Breathe",
            "effect.flow": "Flow", "effect.neon": "Rainbow",
            "preview.stop": "Stop preview",
            "settings.verified": "This keyboard passed visual confirmation", "settings.unverified": "Not visually confirmed; writes are experimental",
            "preview.title": "Light test", "preview.body": "Shows each signal in turn; confirm the bar colors on the keyboard.",
            "preview.confirm": "Lights look right", "preview.reject": "Looks wrong",
            "diagnostics.title": "Diagnostics", "diagnostics.export": "Export to file…",
            "error.ambiguous": "Multiple keyboards detected; connect only one G87 V3.",
            "error.notFound": "No MCHOSE G87 V3 HID control interface found.",
            "error.unsupported": "Keyboard found, but no usable lighting interface.",
            "error.write": "Lighting write failed: %@", "error.mismatch": "Protocol readback differs from the expected state.",
            "error.bridge": "Bridge plugin installation failed: %@",
            "error.permission": "Accessibility permission is needed to bring DeepSeek Harness to the front.",
        ],
    ]

    public static func tr(_ key: String, language: AppLanguage, systemIsChinese: Bool = true) -> String {
        let resolved: String
        switch language {
        case .zhHans: resolved = "zh-Hans"
        case .en: resolved = "en"
        case .system: resolved = systemIsChinese ? "zh-Hans" : "en"
        }
        return table[resolved]?[key] ?? table["en"]?[key] ?? key
    }
}

#if DEBUG || true
/// Pure computation helper used by SelfTest and ad-hoc checks to assert the
/// balance alert stays red instead of dimming into rose gold.
public enum BalanceAlertLook {
    public static let appearance = SignalAppearance(
        color: SignalColor(red: 255, green: 0, blue: 0),
        brightness: 100, pattern: .steady, effect: .breathe, speed: 5,
        alert: true
    )

    /// Brightness range the alert breathes through over one full period.
    public static func brightnessRange(over seconds: Double = 3.2, samples: Int = 400) -> (min: Int, max: Int) {
        var low = 100
        var high = 0
        for index in 0...samples {
            let level = appearance.barState(at: seconds * Double(index) / Double(samples)).brightness
            low = min(low, level)
            high = max(high, level)
        }
        return (low, high)
    }
}
#endif
