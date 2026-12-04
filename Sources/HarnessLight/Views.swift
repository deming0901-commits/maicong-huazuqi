import SwiftUI
import AppKit
import HarnessLightCore

// MARK: - Menu bar popover

struct MenuBarContent: View {
    @EnvironmentObject var state: AppState

    private var title: String {
        switch state.aggregate {
        case .off: return state.tr("menu.off")
        case .signal(let kind, _):
            switch kind {
            case .execution: return state.tr("menu.execution")
            case .attention: return state.tr("menu.attention")
            case .completion: return state.tr("menu.completion")
            }
        }
    }

    private var summaryText: String { state.summaryText() }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Circle()
                    .fill(indicatorColor)
                    .frame(width: 10, height: 10)
                Text("迈从滑祖器").font(.headline)
                Spacer()
                Text(title).font(.subheadline).foregroundColor(.secondary)
            }
            Text(summaryText).font(.caption).foregroundColor(.secondary)
            Text("\(state.bridgeText) · \(state.tr("settings.currentModel"))：\(state.currentModelText)")
                .font(.caption2).foregroundColor(.secondary)
            HStack(spacing: 6) {
                Image(systemName: state.device == nil && !state.preferences.demoMode ? "keyboard" : "checkmark.circle")
                Text(state.preferences.demoMode ? state.tr("menu.demo") : state.connectionText)
                    .font(.caption)
            }
            .foregroundColor(state.device == nil && !state.preferences.demoMode ? .orange : .secondary)

            Divider()

            if state.needsPermissions {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                        Text("侧键唤起 DeepSeek Harness 需要「辅助功能」权限").font(.caption)
                    }
                    Button("去授予辅助功能") { state.requestAccessibility() }.font(.caption)
                    Text("滚轮切模型由 DSH 桥接完成，不需要任何权限").font(.caption2).foregroundColor(.secondary)
                }
                Divider()
            }

            Button { state.startPreviewFlow() } label: { Label(state.tr("menu.preview"), systemImage: "lightbulb") }
            Button { state.openHarness() } label: {
                Label(state.tr("settings.openHarness"), systemImage: "macwindow")
            }
            Button { state.stepWheelNow() } label: {
                Label(state.tr(state.preferences.wheelAction == .reasoning ? "menu.stepReasoning" : "menu.stepModel"),
                      systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(!state.bridgeOnline || !state.preferences.modelSwitchEnabled)
            if !state.modelResult.isEmpty {
                Text(state.modelResult).font(.caption2).foregroundColor(.secondary)
            }
            Button { NotificationCenter.default.post(name: .openSettings, object: nil) } label: {
                Label(state.tr("menu.settings"), systemImage: "gearshape")
            }
            Button { NotificationCenter.default.post(name: .openDiagnostics, object: nil) } label: {
                Label(state.tr("menu.diagnostics"), systemImage: "doc.text.magnifyingglass")
            }
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: Binding(
                    get: { state.preferences.officialMode },
                    set: { state.setOfficialMode($0) }
                )) {
                    Label(state.tr("settings.officialMode"), systemImage: "keyboard.badge.ellipsis")
                }
                .toggleStyle(.checkbox)
                Text(state.tr("menu.officialModeHint"))
                    .font(.caption2).foregroundColor(.secondary)
            }
            Button { state.quit() } label: { Label(state.tr("menu.quit"), systemImage: "power") }
        }
        .padding(14)
        .frame(width: 300)
    }

    private var indicatorColor: Color {
        guard let kind = state.aggregate.kind else { return .gray }
        let appearance = state.preferences.appearance(for: kind)
        return Color(red: Double(appearance.color.red) / 255,
                     green: Double(appearance.color.green) / 255,
                     blue: Double(appearance.color.blue) / 255)
    }
}

extension Notification.Name {
    static let openSettings = Notification.Name("harness-light.openSettings")
    static let openDiagnostics = Notification.Name("harness-light.openDiagnostics")
    static let openPreview = Notification.Name("harness-light.openPreview")
}

// MARK: - Light bar illustration

/// A 12-LED mock of the bar above the arrow keys. It animates the same way the
/// keyboard does for firmware effects, and the same way this app drives the
/// brightness ramps, so a look can be judged on screen before/without hardware.
struct LightBarView: View {
    let color: SignalColor
    let on: Bool
    let brightness: Int
    var effect: SignalEffect = .solid
    var speed: Int = 4
    var direction: Int = 1
    /// Firmware effects using the keyboard's random palette paint their own
    /// hues — mirrored here so the preview looks like the real strip.
    var randomPalette: Bool = false

    private let ledCount = 12

    var body: some View {
        // Just the 12-LED strip, enlarged: the keycap row underneath said
        // nothing the hint text does not, and it competed with the bar for
        // attention.
        TimelineView(.animation(minimumInterval: 1.0 / 20.0)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 8) {
                ForEach(0..<ledCount, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 4)
                        .fill(fill(index: index, time: time))
                        .frame(width: 28, height: 16)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(Color.secondary.opacity(0.35), lineWidth: 0.5)
                        )
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 6)
        }
    }

    private func fill(index: Int, time: TimeInterval) -> Color {
        guard on else { return Color.gray.opacity(0.25) }
        let level = intensity(index: index, time: time)
        guard level > 0.01 else { return Color.gray.opacity(0.18) }
        let base = baseColor(index: index, time: time)
        let ns = NSColor(base).usingColorSpace(.deviceRGB) ?? .white
        let scaled = Double(brightness) / 100 * level
        return Color(red: Double(ns.redComponent) * scaled,
                     green: Double(ns.greenComponent) * scaled,
                     blue: Double(ns.blueComponent) * scaled)
    }

    private func intensity(index: Int, time: TimeInterval) -> Double {
        let period = max(0.7, 2.4 - Double(speed) * 0.15)
        let phase = time.truncatingRemainder(dividingBy: period) / period
        let position = direction == 1 ? phase : 1 - phase

        switch effect {
        case .solid:
            return 1

        case .progress:
            // A fill sweeping from one end to the other, with a soft gradient
            // so it reads as a bar filling rather than a jump.
            let head = position * Double(ledCount)
            let distance = head - Double(index)
            if distance >= 0 { return 0.55 + 0.45 * (Double(index) / Double(ledCount)) }
            if distance > -1.2 { return 0.45 }        // the leading edge
            return 0.08

        case .breathe:
            let breathePeriod = max(1.0, 3.6 - Double(speed) * 0.25)
            let wave = (sin(time / breathePeriod * 2 * .pi) + 1) / 2
            return 0.18 + 0.82 * wave

        case .flow:
            // Bright head with a fading tail, travelling along the bar -- the
            // same shape the firmware's 流光 draws. The tail trails behind the
            // head so the look reads as a gradient bar filling in `direction`.
            let offset = position * Double(ledCount)
            var gap = offset - Double(index)
            if gap < 0 { gap += Double(ledCount) }
            let trail = max(0, 1 - gap / (Double(ledCount) * 0.5))
            return 0.06 + 0.94 * trail

        case .neon:
            return 0.9
        }
    }

    private func baseColor(index: Int, time: TimeInterval) -> Color {
        switch effect {
        case .neon:
            let period = max(0.7, 2.0 - Double(speed) * 0.12)
            let phase = time.truncatingRemainder(dividingBy: period) / period
            let hue = (Double(index) / Double(ledCount) + phase).truncatingRemainder(dividingBy: 1)
            return Color(hue: hue, saturation: 0.9, brightness: 1)

        case .flow where randomPalette:
            // 流光多彩: hue slides along the bar and drifts through time, the
            // same recipe the menu-bar dot uses.
            let unit = Double(index) / Double(ledCount)
            let position = direction == 1 ? unit : 1 - unit
            let hue = (position * 0.9 + time * 0.3).truncatingRemainder(dividingBy: 1)
            return Color(hue: hue, saturation: 0.88, brightness: 1)

        default:
            return Color(red: Double(color.red) / 255,
                         green: Double(color.green) / 255,
                         blue: Double(color.blue) / 255)
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) var dismiss

    /// A plain segmented control instead of `TabView`: on macOS 15 the tab-item
    /// style collapses into the window's toolbar overflow on a plain NSWindow,
    /// which hid every tab name behind a ">>" button.
    @State private var tab = SettingsTab(
        rawValue: ProcessInfo.processInfo.environment["HARNESS_TEST_TAB"] ?? "lights"
    ) ?? .lights

    enum SettingsTab: String, CaseIterable, Identifiable {
        case lights, harness, general, advanced
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                Text(state.tr("settings.lights")).tag(SettingsTab.lights)
                Text(state.tr("settings.harness")).tag(SettingsTab.harness)
                Text(state.tr("settings.general")).tag(SettingsTab.general)
                Text(state.tr("settings.advanced")).tag(SettingsTab.advanced)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.top, 14)

            Group {
                switch tab {
                case .lights: lightsTab
                case .harness: harnessTab
                case .general: generalTab
                case .advanced: advancedTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 520, height: 520)
        .sheet(isPresented: $state.showInstallSheet) { BridgeInstallView().environmentObject(state) }
    }

    private var lightsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(state.tr("settings.hint"))
                    .font(.callout).foregroundColor(.secondary)
                LightBarView(
                    color: previewAppearance.color,
                    on: true,
                    brightness: previewAppearance.brightness,
                    effect: previewAppearance.effect,
                    speed: previewAppearance.speed,
                    direction: previewAppearance.direction,
                    randomPalette: previewAppearance.randomPalette
                )
                .padding()
                .background(Color.primary.opacity(0.04))
                .cornerRadius(8)

                IdleRow().environmentObject(state)
                ForEach(SignalKind.allCases, id: \.self) { kind in
                    SignalRow(kind: kind)
                        .environmentObject(state)
                }

                // The "finished" look can outlive its timer: keep it until the
                // user touches Harness again.
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(state.tr("settings.completionPersist"), isOn: Binding(
                        get: { state.preferences.completionUntilInteraction },
                        set: { state.setCompletionUntilInteraction($0) }
                    ))
                    Text(state.tr("settings.completionPersistHint"))
                        .font(.caption).foregroundColor(.secondary)
                }
                .padding(12)
                .background(Color.primary.opacity(0.04))
                .cornerRadius(8)
                HStack {
                    Button(state.tr("menu.preview")) { state.startPreviewFlow() }
                    if state.previewing != nil {
                        Button(state.tr("preview.stop")) { state.stopPreviewOverride() }
                    }
                    Spacer()
                    if let device = state.device {
                        Button(state.tr("settings.verify")) {
                            state.markVerified()
                        }
                        .disabled(state.preferences.verifiedDeviceIDs.contains(device.id))
                    }
                }
                Text(state.device.map { _ in
                    state.preferences.verifiedDeviceIDs.contains(state.device?.id ?? "")
                        ? state.tr("settings.verified") : state.tr("settings.unverified")
                } ?? state.tr("menu.disconnected"))
                    .font(.caption).foregroundColor(.secondary)
            }
            .padding(20)
        }
    }

    /// The bar at the top of the tab mirrors whichever state is live, so the
    /// on-screen mock and the keyboard stay in step.
    private var previewAppearance: SignalAppearance {
        guard let kind = state.aggregate.kind else { return state.preferences.idle }
        return state.preferences.appearance(for: kind)
    }

    private var harnessTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("DeepSeek Harness").font(.headline)
                Text(state.tr("settings.bridgeHint"))
                    .font(.callout).foregroundColor(.secondary)

                HStack(spacing: 8) {
                    Image(systemName: bridgeIcon)
                        .foregroundColor(bridgeColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(state.bridgeText).font(.body)
                        if let version = state.bridgeHealth.heartbeat?.version {
                            Text(state.tr("settings.bridgeVersion").replacingOccurrences(of: "%@", with: version))
                                .font(.caption).foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                    if state.bridgeOnline {
                        Text(state.currentModelText).font(.caption).foregroundColor(.secondary)
                    }
                }
                .padding(10)
                .background(Color.primary.opacity(0.04))
                .cornerRadius(8)

                Toggle(state.tr("settings.modelSwitch"), isOn: Binding(
                    get: { state.preferences.modelSwitchEnabled },
                    set: { state.setModelSwitch($0) }
                ))
                Picker(state.tr("settings.wheelAction"), selection: Binding(
                    get: { state.preferences.wheelAction },
                    set: { state.setWheelAction($0) }
                )) {
                    Text(state.tr("settings.wheelReasoning")).tag(WheelAction.reasoning)
                    Text(state.tr("settings.wheelModel")).tag(WheelAction.model)
                }
                .pickerStyle(.segmented)
                .disabled(!state.preferences.modelSwitchEnabled)
                Text(state.tr("settings.modelSwitchHint")).font(.caption).foregroundColor(.secondary)
                Text(state.tr("settings.hotkeyHint")).font(.caption2).foregroundColor(.secondary)

                Divider().padding(.vertical, 2)
                Text(state.tr("settings.balanceTitle")).font(.subheadline).fontWeight(.medium)
                Toggle(state.tr("settings.balanceEnable"), isOn: Binding(
                    get: { state.preferences.balanceAlertEnabled },
                    set: { state.setBalanceAlertEnabled($0) }
                ))
                HStack(spacing: 6) {
                    Text(state.tr("settings.balanceThreshold"))
                    TextField("8.8", value: Binding(
                        get: { state.preferences.balanceThreshold },
                        set: { state.setBalanceThreshold($0) }
                    ), format: .number)
                    .frame(width: 72)
                    .textFieldStyle(.roundedBorder)
                    Text(state.tr("settings.balanceUnit"))
                    Spacer()
                    Text(state.balanceText)
                        .font(.system(.body, design: .monospaced))
                        .foregroundColor(state.balanceAlertActive ? .red : .secondary)
                    Button(state.tr("settings.balanceRefresh")) {
                        state.refreshBalance(force: true)
                    }
                    Button("测试") { state.previewBalanceAlert() }
                }
                .disabled(!state.preferences.balanceAlertEnabled)
                if state.balanceAlertActive {
                    Text(state.tr("settings.balanceAlert"))
                        .font(.caption).foregroundColor(.red)
                }
                Text(state.tr("settings.balanceHint")).font(.caption2).foregroundColor(.secondary)

                HStack {
                    Button(state.tr("settings.installBridge")) { state.presentInstallSheet() }
                    Button(state.tr("settings.revealBridge")) { state.revealPlugin() }
                    Spacer()
                    Button(state.tr("settings.openHarness")) { state.openHarness() }
                }
                if state.installingBridge {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(state.tr("settings.bridgeRestart")).font(.caption)
                    }
                }
                if !state.lastMessage.isEmpty {
                    Text(state.lastMessage).font(.caption).foregroundColor(.secondary)
                }
                Text(state.bridgeStatus.pluginURL.path)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
                Spacer()
            }
            .padding(20)
        }
    }

    private var bridgeIcon: String {
        switch state.bridgeHealth {
        case .online: return "checkmark.circle.fill"
        case .stale: return "exclamationmark.circle.fill"
        case .missing: return "circle.dashed"
        }
    }

    private var bridgeColor: Color {
        switch state.bridgeHealth {
        case .online: return .green
        case .stale: return .orange
        case .missing: return .secondary
        }
    }

    private var generalTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(state.tr("settings.officialMode"), isOn: Binding(
                get: { state.preferences.officialMode },
                set: { state.setOfficialMode($0) }
            ))
            Text(state.tr("settings.officialModeHint"))
                .font(.caption).foregroundColor(.secondary)
            Divider().padding(.vertical, 2)
            Picker(state.tr("settings.appearance"), selection: Binding(
                get: { state.preferences.style },
                set: { state.preferences.style = $0; state.savePreferences(); applyStyle() }
            )) {
                Text(state.tr("settings.styleSystem")).tag(InterfaceStyle.system)
                Text(state.tr("settings.styleLight")).tag(InterfaceStyle.light)
                Text(state.tr("settings.styleDark")).tag(InterfaceStyle.dark)
            }
            Picker(state.tr("settings.language"), selection: Binding(
                get: { state.preferences.language },
                set: { state.preferences.language = $0; state.savePreferences() }
            )) {
                Text(state.tr("settings.languageSystem")).tag(AppLanguage.system)
                Text("简体中文").tag(AppLanguage.zhHans)
                Text("English").tag(AppLanguage.en)
            }

            Divider().padding(.vertical, 2)
            Toggle(state.tr("settings.launchAtLogin"), isOn: Binding(
                get: { state.preferences.launchAtLogin },
                set: { state.setLaunchAtLogin($0) }
            ))
            Text(state.tr("settings.launchAtLoginHint"))
                .font(.caption).foregroundColor(.secondary)
            if state.loginItemStatus == .requiresApproval {
                HStack(spacing: 8) {
                    Text(state.tr("settings.launchAtLoginApproval"))
                        .font(.caption).foregroundColor(.orange)
                    Button(state.tr("settings.launchAtLoginOpen")) {
                        LoginLaunch.openLoginItemsSettings()
                    }
                    .controlSize(.small)
                }
            }
            Spacer()
        }
        .padding(20)
    }

    private var advancedTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(state.tr("settings.demo"), isOn: Binding(
                get: { state.preferences.demoMode },
                set: { state.setDemo($0) }
            ))
            Picker(state.tr("settings.protocol"), selection: Binding(
                get: { state.preferences.protocolMode },
                set: { state.preferences.protocolMode = $0; state.savePreferences() }
            )) {
                Text("M HUB 2.0 / QHW").tag(MchoseProtocolMode.qhw)
                Text("Legacy 0x13").tag(MchoseProtocolMode.legacy13)
            }
            HStack {
                Text(state.tr("settings.opcode"))
                TextField("0906", text: Binding(
                    get: { String(format: "%04X", state.preferences.lightingOpcode) },
                    set: {
                        let cleaned = $0.filter { $0.isHexDigit }
                        if let value = UInt16(cleaned, radix: 16) {
                            state.preferences.lightingOpcode = value
                            state.savePreferences()
                        }
                    }
                ))
                .textFieldStyle(.roundedBorder)
                .frame(width: 80)
            }
            Picker(state.tr("settings.flags"), selection: Binding(
                get: { state.preferences.qhwFlags },
                set: { state.preferences.qhwFlags = $0; state.savePreferences() }
            )) {
                Text("1").tag(1)
                Text("3").tag(3)
            }
            .pickerStyle(.segmented)
            Text(state.tr("settings.unverified"))
                .font(.caption).foregroundColor(.orange)
            Divider()
            Text(state.device?.redactedDescription ?? state.tr("menu.disconnected"))
                .font(.caption).foregroundColor(.secondary)
            Spacer()
        }
        .padding(20)
    }

    private func applyStyle() {
        switch state.preferences.style {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

/// The controls shared by the idle state and the three signals: effect, colour,
/// brightness, speed, direction. Every change is applied immediately, so the
/// bar (and the mock above) updates while dragging.
struct AppearanceControls: View {
    @EnvironmentObject var state: AppState
    @Binding var appearance: SignalAppearance
    var showDuration = false

    private var usesPalette: Bool {
        appearance.effect == .flow || appearance.effect == .neon
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(state.tr("settings.effect"), selection: $appearance.effect) {
                ForEach(SignalEffect.allCases, id: \.self) { effect in
                    Text(state.tr("effect." + effect.rawValue)).tag(effect)
                }
            }
            .pickerStyle(.segmented)

            HStack {
                ColorPicker(state.tr("settings.color"), selection: Binding(
                    get: {
                        Color(red: Double(appearance.color.red) / 255,
                              green: Double(appearance.color.green) / 255,
                              blue: Double(appearance.color.blue) / 255)
                    },
                    set: { newColor in
                        let ns = NSColor(newColor).usingColorSpace(.deviceRGB) ?? .white
                        appearance.color = SignalColor(
                            red: UInt8(clamping: Int(ns.redComponent * 255)),
                            green: UInt8(clamping: Int(ns.greenComponent * 255)),
                            blue: UInt8(clamping: Int(ns.blueComponent * 255))
                        )
                    }
                ))
                .disabled(usesPalette && appearance.randomPalette)
                Text(appearance.color.hex).font(.caption).monospacedDigit()
                Spacer()
            }

            HStack {
                Text(state.tr("settings.brightness")).frame(width: 64, alignment: .leading)
                Slider(value: Binding(
                    get: { Double(appearance.brightness) },
                    set: { appearance.brightness = min(100, max(1, Int($0 * 100))) }
                ), in: 0.01...1)
                Text("\(appearance.brightness)%").frame(width: 44, alignment: .trailing).monospacedDigit()
            }

            if appearance.effect != .solid {
                HStack {
                    Text(state.tr("settings.speed")).frame(width: 64, alignment: .leading)
                    Slider(value: Binding(
                        get: { Double(appearance.speed) },
                        set: { appearance.speed = min(9, max(1, Int($0.rounded()))) }
                    ), in: 1...9, step: 1)
                    Text("\(appearance.speed)").frame(width: 24, alignment: .trailing).monospacedDigit()
                }
            }

            if appearance.effect == .flow {
                Picker(state.tr("settings.direction"), selection: $appearance.direction) {
                    Text(state.tr("settings.leftToRight")).tag(1)
                    Text(state.tr("settings.rightToLeft")).tag(0)
                }
                .pickerStyle(.segmented)
            }

            if usesPalette {
                Toggle(state.tr("settings.randomPalette"), isOn: $appearance.randomPalette)
                    .font(.callout)
            }

            if showDuration {
                Stepper(value: $appearance.displaySeconds, in: 1...60) {
                    Text("\(state.tr("settings.duration")): \(appearance.displaySeconds) \(state.tr("settings.seconds"))")
                }
            }
        }
    }
}

struct IdleRow: View {
    @EnvironmentObject var state: AppState

    private var binding: Binding<SignalAppearance> {
        Binding(
            get: { state.preferences.idle },
            set: { state.updateIdle($0) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(state.tr("settings.idle")).font(.headline)
                Spacer()
                previewButton
            }
            AppearanceControls(appearance: binding)
        }
        .padding(12)
        .background(Color.primary.opacity(0.04))
        .cornerRadius(8)
    }

    private var previewButton: some View {
        Button(state.previewing == state.tr("settings.idle")
               ? state.tr("settings.previewing") : state.tr("settings.previewThis")) {
            state.preview(nil)
        }
    }
}

struct SignalRow: View {
    @EnvironmentObject var state: AppState
    let kind: SignalKind

    private var title: String {
        switch kind {
        case .execution: return state.tr("settings.execution")
        case .attention: return state.tr("settings.attention")
        case .completion: return state.tr("settings.completion")
        }
    }

    private var binding: Binding<SignalAppearance> {
        Binding(
            get: { state.preferences.appearance(for: kind) },
            set: { state.updateAppearance($0, for: kind) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle(title, isOn: binding.enabled)
                Spacer()
                Button(state.previewing == title
                       ? state.tr("settings.previewing") : state.tr("settings.previewThis")) {
                    state.preview(kind)
                }
                .disabled(!binding.enabled.wrappedValue)
            }
            if binding.enabled.wrappedValue {
                AppearanceControls(appearance: binding, showDuration: kind == .completion)
            }
        }
        .padding(12)
        .background(Color.primary.opacity(0.04))
        .cornerRadius(8)
    }
}

// MARK: - Sheets

struct BridgeInstallView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(state.tr("settings.consentTitle")).font(.headline)
            Text(state.tr("settings.consentBody")).font(.callout).foregroundColor(.secondary)
            Text(state.tr("settings.bridgeInstallBody")).font(.callout).foregroundColor(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    Text("DSH profile").font(.system(.body, design: .monospaced))
                    Text(state.bridgeStatus.profileDirectory.path).font(.caption).textSelection(.enabled)
                    Text("bundle").font(.system(.body, design: .monospaced))
                    Text(BridgeInstaller.bundleName).font(.caption).textSelection(.enabled)
                    Text("plugin").font(.system(.body, design: .monospaced))
                    Text(state.bridgeStatus.pluginURL.path).font(.caption).textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            }
            if !state.lastMessage.isEmpty {
                Text(state.lastMessage).font(.caption).foregroundColor(.secondary)
            }
            HStack {
                Button(state.tr("settings.cancel")) { dismiss() }
                Button(state.tr("settings.openHarness")) { state.openHarness() }
                Spacer()
                Button(state.tr("settings.revealBridge")) {
                    state.installBridge()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 520, height: 420)
    }
}

struct PreviewView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) var dismiss

    var body: some View {
        VStack(spacing: 14) {
            Text(state.tr("preview.title")).font(.headline)
            Text(state.tr("preview.body")).font(.callout).foregroundColor(.secondary)
            LightBarView(color: previewColor, on: true, brightness: 100)
                .padding()
            Text(state.previewStep ?? "").font(.title3)
            HStack {
                Button(state.tr("preview.reject")) { state.stopPreview(); dismiss() }
                Button(state.tr("preview.confirm")) {
                    state.stopPreview()
                    state.markVerified()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear { state.runPreview(onStep: { _ in }, onDone: {}) }
        .onDisappear { state.stopPreview() }
    }

    private var previewColor: SignalColor {
        switch state.previewStep {
        case state.tr("settings.execution"): return state.preferences.appearance(for: .execution).color
        case state.tr("settings.attention"): return state.preferences.appearance(for: .attention).color
        case state.tr("settings.completion"): return state.preferences.appearance(for: .completion).color
        default: return SignalColor(red: 120, green: 120, blue: 120)
        }
    }
}

struct DiagnosticsView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(state.tr("diagnostics.title")).font(.headline)
            ScrollView {
                Text(state.diagnosticsText())
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
            }
            HStack {
                Button(state.tr("diagnostics.export")) {
                    _ = DiagnosticsReport.export(state.diagnosticsText())
                }
                Spacer()
                Button("OK") { dismiss() }
            }
        }
        .padding(20)
        .frame(width: 640, height: 480)
    }
}
