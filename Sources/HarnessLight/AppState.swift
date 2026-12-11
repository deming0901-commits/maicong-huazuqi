import Foundation
import SwiftUI
import HarnessLightCore

final class AppState: ObservableObject {
    @Published var preferences: Preferences
    @Published var aggregate: AggregateState = .off
    @Published var summary = SignalSummary()
    @Published var connectionText: String = ""
    @Published var device: HIDDeviceDescriptor?
    @Published var lastMessage: String = ""
    @Published var flashLit = true
    @Published var previewStep: String?
    @Published var previewing: String?
    /// The state a preview is showing on the bar, if any. The menu-bar dot
    /// follows it too, so a preview can be checked without watching the keyboard.
    @Published var previewState: AggregateState?
    @Published var inputMonitoring: PermissionCenter.Status = .unknown
    @Published var accessibility: PermissionCenter.Status = .unknown
    @Published var modelResult: String = ""
    @Published var bridgeHealth: BridgeHealth = .missing
    @Published var bridgeStatus: BridgeInstallStatus
    @Published var installingBridge = false
    @Published var showInstallSheet = false
    @Published var loginItemStatus: LoginLaunch.Status = .unknown
    @Published var balance: Double?
    @Published var balanceCurrency = "CNY"
    @Published var balanceError: String?
    @Published var balanceAlertActive = false
    @Published var balanceUpdatedAt: Date?

    let statusStore = StatusStore(directory: SupportPaths.statusDirectory)
    let lighting = LightingController()
    let bridge = BridgeClient()
    let installer = BridgeInstaller()
    lazy var modelSwitcher = ModelSwitcher(bridge: bridge)

    private var tickTimer: Timer?
    private var flashTimer: Timer?
    private var connectionCounter = 0
    private var previewTimer: Timer?
    private var lastPersist = Date.distantPast
    private var lastBridgeRefresh = Date.distantPast
    private var lastReassert = Date.distantPast
    private let userActivity = UserActivityMonitor(bundleID: HarnessApp.bundleID)
    private var lastBalanceCheck = Date.distantPast

    /// Pure red, kept near full brightness: a dim red LED looks rose-gold.
    static var balanceAlertAppearance: SignalAppearance { BalanceAlertLook.appearance }
    private var balanceCheckInFlight = false
    private var loggedBalanceError = false

    init() {
        preferences = PreferencesStore.load()
        bridgeStatus = BridgeInstallStatus(
            staged: false, inProfile: false, online: false, heartbeatVersion: nil,
            profileDirectory: installer.profileDirectory,
            pluginURL: installer.stagedPluginURL
        )
        lighting.update(preferences: preferences)
    }

    var language: AppLanguage { preferences.language }

    func tr(_ key: String) -> String {
        L.tr(key, language: language, systemIsChinese: Locale.current.identifier.hasPrefix("zh"))
    }

    /// Short line for the menu: online / offline / missing.
    var bridgeText: String {
        switch bridgeHealth {
        case .online: return tr("menu.bridgeOnline")
        case .stale: return tr("menu.bridgeOffline")
        case .missing: return tr("menu.bridgeMissing")
        }
    }

    var bridgeOnline: Bool { bridgeHealth.isOnline }

    var currentModelText: String {
        guard let model = bridgeHealth.heartbeat?.current else { return tr("settings.modelUnknown") }
        return model.displayName
    }

    func summaryText() -> String {
        String(format: tr("menu.summary"), summary.total, summary.execution,
               summary.attention, summary.completion)
    }

    func start() {
        try? statusStore.ensureDirectory()
        bridge.ensureDirectories()
        bridge.cleanup()
        // A sticky "finished" look is cleared by the user operating Harness,
        // not by a timer, so watch their input while Harness is frontmost.
        userActivity.onActivity = { [weak self] in
            self?.handleHarnessInteraction()
        }
        if preferences.completionUntilInteraction {
            userActivity.start()
            lighting.note("completion stickiness on: watching input while Harness is frontmost")
        }

        // Make the system match the stored preference, then show what it says.
        loginItemStatus = LoginLaunch.reconcile(preference: preferences.launchAtLogin)
        if (loginItemStatus == .enabled || loginItemStatus == .requiresApproval),
           !preferences.launchAtLogin {
            // Enabled in System Settings: adopt it so the switch shows the truth.
            preferences.launchAtLogin = true
            PreferencesStore.save(preferences)
        } else if loginItemStatus != .enabled, loginItemStatus != .requiresApproval,
                  preferences.launchAtLogin {
            // Registration did not take: keep the UI honest instead of showing
            // a switch that claims something the system does not.
            lighting.note("launch at login not active: \(loginItemStatus)")
        }
        refreshPermissions()
        refreshBridge()
        refreshConnection()
        refreshBalance(force: true)
        tick()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.tick()
        }
        flashTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.aggregate.kind != nil {
                self.flashLit.toggle()
                _ = self.lighting.apply(self.aggregate, preferences: self.preferences, flashLit: self.flashLit)
            }
        }
    }

    private func tick() {
        connectionCounter += 1
        if connectionCounter % 4 == 1 { refreshConnection() }
        if Date().timeIntervalSince(lastBridgeRefresh) > 2 {
            lastBridgeRefresh = Date()
            refreshBridge()
        }

        // Records written by the bridge are only trusted while Harness is
        // actually alive. Without that guard a killed Harness could pin an
        // attention (amber) light for an hour. When the bridge was never
        // installed, records from `--hook` are still honoured.
        let trusted = bridgeHealth.isOnline || !bridge.seenEver()
        let result = trusted
            ? statusStore.aggregate(preferences: preferences)
            : (state: AggregateState.off, summary: SignalSummary())
        if result.state != aggregate || result.summary != summary {
            aggregate = result.state
            summary = result.summary
            _ = lighting.apply(aggregate, preferences: preferences, flashLit: flashLit)
            lighting.persistLogs()
        }
        // The bar can go dark on its own: the keyboard drops custom lighting
        // after a firmware event (the side key rewrites the wheel mode), and a
        // 2.4G link that sleeps and wakes comes back with its own effect. The
        // aggregate state does not change in those cases, so a change-driven
        // write never happens and the light simply stays off. Re-assert it --
        // including while idle, which is exactly when nothing else writes.
        consumeDemoRequest()
        if Date().timeIntervalSince(lastReassert) > 10 {
            lastReassert = Date()
            reassertLight()
        }
        // Balance is remote and slowly changing; once a minute is plenty and
        // keeps the plugin's account call off the hot path.
        if preferences.balanceAlertEnabled,
           bridgeHealth.isOnline,
           Date().timeIntervalSince(lastBalanceCheck) > 60 {
            lastBalanceCheck = Date()
            refreshBalance()
        }
        // Keep a durable trail even when nothing changes, so "the bar did
        // nothing" can be checked after the fact without opening Diagnostics.
        if Date().timeIntervalSince(lastPersist) > 30 {
            lastPersist = Date()
            lighting.persistLogs()
        }
    }

    // MARK: - Balance alert

    /// Reads the signed-in account balance through the bridge plugin.
    func refreshBalance(force: Bool = false) {
        guard preferences.balanceAlertEnabled else {
            clearBalanceAlert()
            return
        }
        guard bridgeHealth.isOnline else {
            if force { balanceError = tr("settings.balanceBridgeOffline") }
            return
        }
        guard !balanceCheckInFlight else { return }
        balanceCheckInFlight = true
        let client = bridge
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = client.sendBalance()
            DispatchQueue.main.async {
                guard let self else { return }
                self.balanceCheckInFlight = false
                self.lastBalanceCheck = Date()
                self.applyBalance(result)
            }
        }
    }

    private func applyBalance(_ result: Result<BridgeResponse, BridgeError>) {
        switch result {
        case .success(let response):
            if let amount = response.balance {
                balance = amount
                balanceCurrency = response.currency ?? "CNY"
                balanceError = nil
                balanceUpdatedAt = Date()
                loggedBalanceError = false
                evaluateBalanceAlert()
            } else {
                balanceError = response.error ?? tr("settings.balanceUnknown")
                handleBalanceError()
            }
        case .failure(let error):
            balanceError = error.localizedDescription
            handleBalanceError()
        }
    }

    private func handleBalanceError() {
        // Signed out or unavailable: no balance to judge, drop the alert.
        // A transient network error keeps the last known state.
        if let error = balanceError, error.contains("登录") {
            balance = nil
            clearBalanceAlert()
        }
        if !loggedBalanceError {
            loggedBalanceError = true
            lighting.note("balance check failed: \(balanceError ?? "?")")
        }
    }

    private func evaluateBalanceAlert() {
        // In official mode the bar belongs to M HUB; the alert still updates its
        // own state so it appears the moment control is taken back.
        guard !preferences.officialMode else {
            balanceAlertActive = (balance ?? .greatestFiniteMagnitude) < preferences.balanceThreshold
            return
        }
        guard preferences.balanceAlertEnabled, let balance else {
            clearBalanceAlert()
            return
        }
        let shouldAlert = balance < preferences.balanceThreshold
        guard shouldAlert != balanceAlertActive else { return }
        balanceAlertActive = shouldAlert
        if shouldAlert {
            lighting.setAlert(.signal(.attention, Self.balanceAlertAppearance))
            lighting.note(String(format: "balance ¥%.2f < ¥%.2f -> red breathing", balance, preferences.balanceThreshold))
        } else {
            lighting.setAlert(nil)
            lighting.note(String(format: "balance ¥%.2f >= ¥%.2f -> alert cleared", balance, preferences.balanceThreshold))
        }
        lighting.persistLogs()
    }

    /// Shows the red breathing bar for a few seconds so the look can be
    /// checked without waiting for a real low balance.
    func previewBalanceAlert() {
        lighting.setAlert(.signal(.attention, Self.balanceAlertAppearance))
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, !self.balanceAlertActive else { return }
            self.lighting.setAlert(nil)
        }
    }

    private func clearBalanceAlert() {
        guard balanceAlertActive else { return }
        balanceAlertActive = false
        lighting.setAlert(nil)
        lighting.persistLogs()
    }

    func setBalanceAlertEnabled(_ enabled: Bool) {
        preferences.balanceAlertEnabled = enabled
        savePreferences()
        if enabled {
            refreshBalance(force: true)
        } else {
            clearBalanceAlert()
        }
    }

    func setBalanceThreshold(_ threshold: Double) {
        preferences.balanceThreshold = min(1_000_000, max(0, threshold))
        savePreferences()
        evaluateBalanceAlert()
    }

    /// "¥12.34" / "查询中…" / the last error.
    var balanceText: String {
        if let balance {
            return String(format: "¥%.2f", balance)
        }
        return balanceError ?? tr("settings.balanceUnknown")
    }

    /// Plays a short light show on request (see `--demo`), then hands the bar
    /// back to the live state. The running app owns the HID handle, so the CLI
    /// only drops a request file instead of opening the keyboard itself.
    private var demoDeadline: Date?
    private var demoKind: SignalKind?

    private struct DemoRequest: Decodable {
        var kind: String
        var until: TimeInterval
    }

    func consumeDemoRequest() {
        let file = SupportPaths.demoRequestFile
        if let data = try? Data(contentsOf: file),
           let request = try? JSONDecoder().decode(DemoRequest.self, from: data) {
            let now = Date().timeIntervalSince1970
            if request.until > now {
                let kind: SignalKind?
                switch request.kind {
                case "execution": kind = .execution
                case "attention": kind = .attention
                case "completion": kind = .completion
                default: kind = nil
                }
                if kind != demoKind {
                    demoKind = kind
                    demoDeadline = Date(timeIntervalSince1970: request.until)
                    let state: AggregateState = kind.map { .signal($0, preferences.appearance(for: $0)) } ?? .off
                    lighting.preview(state)
                    previewState = state
                    lighting.note("demo: \(request.kind) for \(Int(request.until - now))s")
                }
                return
            }
            try? FileManager.default.removeItem(at: file)
        }
        if demoKind != nil {
            demoKind = nil
            demoDeadline = nil
            lighting.clearPreview()
            previewState = nil
            lighting.note("demo: finished, back to the live state")
        }
    }

    /// Forces one more write of whatever the bar should be showing, even
    /// though the state itself has not changed.
    func reassertLight() {
        lighting.forceRewrite()
        _ = lighting.apply(aggregate, preferences: preferences, flashLit: flashLit)
    }

    /// Reading HID input and raising Harness both need explicit consent.
    /// Surfacing the state here is the difference between "the key does
    /// nothing" and "grant this and it will work".
    func refreshPermissions() {
        let previous = accessibility
        inputMonitoring = PermissionCenter.inputMonitoring
        accessibility = PermissionCenter.accessibility
        if previous != accessibility {
            lighting.note("accessibility = \(accessibility.rawValue)")
            lighting.persistLogs()
        }
    }

    var needsPermissions: Bool {
        !accessibility.isGranted
    }

    func requestInputMonitoring() {
        PermissionCenter.requestInputMonitoring()
        PermissionCenter.openInputMonitoringSettings()
        refreshPermissions()
    }

    func requestAccessibility() {
        PermissionCenter.requestAccessibility()
        PermissionCenter.openAccessibilitySettings()
        refreshPermissions()
    }

    // MARK: - DeepSeek Harness bridge

    func refreshBridge() {
        bridgeHealth = bridge.health()
        let install = installer.status(bridge: bridge)
        if install != bridgeStatus { bridgeStatus = install }
    }

    func refreshConnection() {
        let result = lighting.refreshConnection()
        switch result {
        case .success(let descriptor):
            device = descriptor
            connectionText = tr("menu.connected")
        case .failure(let error):
            device = nil
            switch error {
            case .ambiguous: connectionText = tr("error.ambiguous")
            case .unsupportedInterface: connectionText = tr("error.unsupported")
            case .notFound: connectionText = tr("menu.disconnected")
            }
        }
        lighting.update(preferences: preferences)
        _ = lighting.apply(aggregate, preferences: preferences, flashLit: flashLit)
    }

    func savePreferences() {
        PreferencesStore.save(preferences)
        lighting.update(preferences: preferences)
        lighting.forceRewrite()
        _ = lighting.apply(aggregate, preferences: preferences, flashLit: flashLit)
    }

    func updateAppearance(_ appearance: SignalAppearance, for kind: SignalKind) {
        preferences.setAppearance(appearance, for: kind)
        savePreferences()
    }

    func updateIdle(_ appearance: SignalAppearance) {
        preferences.idle = appearance
        savePreferences()
    }

    func setModelSwitch(_ enabled: Bool) {
        preferences.modelSwitchEnabled = enabled
        savePreferences()
    }

    func setWheelAction(_ action: WheelAction) {
        preferences.wheelAction = action
        savePreferences()
    }

    /// One notch of the configured gesture, used by the menu test item.
    func stepWheelNow() {
        modelSwitcher.step(1, field: preferences.wheelAction.rawValue)
    }

    func presentInstallSheet() {
        showInstallSheet = true
    }

    func revealPlugin() {
        installer.stageAndReveal()
    }

    func openHarness() {
        HarnessApp.activate { [weak self] message in
            self?.lighting.note(message)
        }
    }

    /// Stages the plugin into a stable folder and reveals it, then raises
    /// DeepSeek Harness. The remaining step — Plugins → Add plugin — has to
    /// happen inside Harness; its CLI refuses to manage the desktop profile
    /// while the Electron app owns it.
    func installBridge() {
        guard !installingBridge else { return }
        installingBridge = true
        lastMessage = ""
        if let url = installer.stageAndReveal() {
            lighting.note("bridge staged: \(url.path)")
            lighting.persistLogs()
            lastMessage = tr("settings.bridgeInstructions")
        } else {
            lastMessage = tr("error.bridge").replacingOccurrences(of: "%@", with: "HarnessLightBridge")
        }
        installingBridge = false
        openHarness()
        refreshBridge()
    }

    // MARK: - Preview

    /// Shows one state on the bar for a few seconds so a look can be checked
    /// without waiting for it to happen. `nil` previews idle.
    func preview(_ kind: SignalKind?) {
        previewTimer?.invalidate()
        let state: AggregateState = kind.map { .signal($0, preferences.appearance(for: $0)) } ?? .off
        lighting.preview(state)
        previewState = state
        previewing = kind.map(title(for:)) ?? tr("settings.idle")
        previewTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { [weak self] _ in
            self?.stopPreviewOverride()
        }
    }

    func stopPreviewOverride() {
        previewTimer?.invalidate()
        previewTimer = nil
        previewing = nil
        previewState = nil
        lighting.clearPreview()
    }

    private func title(for kind: SignalKind) -> String {
        switch kind {
        case .execution: return tr("settings.execution")
        case .attention: return tr("settings.attention")
        case .completion: return tr("settings.completion")
        }
    }

    /// Hands the wheel, side key and light bar back to M HUB / the keyboard's
    /// own profile, or takes them over again.
    /// The user clicked, typed or scrolled in DeepSeek Harness: retire the
    /// "finished" state so the bar returns to idle.
    private func handleHarnessInteraction() {
        guard preferences.completionUntilInteraction else { return }
        let removed = statusStore.clearCompletion()
        guard removed > 0 else { return }
        lighting.note("completion cleared by user interaction (\(removed) record(s))")
        refreshAggregateNow()
    }

    /// Re-reads the records immediately instead of waiting for the next tick.
    private func refreshAggregateNow() {
        let trusted = bridgeHealth.isOnline || !bridge.seenEver()
        let result = trusted
            ? statusStore.aggregate(preferences: preferences)
            : (state: AggregateState.off, summary: SignalSummary())
        aggregate = result.state
        summary = result.summary
        _ = lighting.apply(aggregate, preferences: preferences, flashLit: flashLit)
        lighting.persistLogs()
    }

    func setCompletionUntilInteraction(_ enabled: Bool) {
        preferences.completionUntilInteraction = enabled
        savePreferences()
        if enabled {
            userActivity.start()
        } else {
            userActivity.stop()
            refreshAggregateNow()
        }
    }

    func setOfficialMode(_ enabled: Bool) {
        preferences.officialMode = enabled
        PreferencesStore.save(preferences)
        lighting.setOfficialMode(enabled, preferences: preferences)
        if !enabled {
            lighting.forceRewrite()
            _ = lighting.apply(aggregate, preferences: preferences, flashLit: flashLit)
        }
        lighting.persistLogs()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        preferences.launchAtLogin = enabled
        savePreferences()
        loginItemStatus = LoginLaunch.setEnabled(enabled)
        if loginItemStatus != .enabled && preferences.launchAtLogin {
            // The system refused; do not leave a switch showing "on".
            loginItemStatus = LoginLaunch.status
        }
        lighting.note("launch at login -> \(loginItemStatus)")
        lighting.persistLogs()
    }

    func refreshLoginItemStatus() {
        loginItemStatus = LoginLaunch.status
    }

    func setDemo(_ enabled: Bool) {
        preferences.demoMode = enabled
        savePreferences()
    }

    func markVerified() {
        guard let device else { return }
        lighting.markVisuallyVerified(device.id, in: &preferences)
        savePreferences()
        lastMessage = tr("settings.verified")
    }

    /// Cycles the three configured signals on the physical bar, then restores
    /// the live aggregate state. Returns a callback used by the UI sheet.
    func startPreviewFlow() {
        NotificationCenter.default.post(name: .openPreview, object: nil)
    }

    func runPreview(onStep: @escaping (String) -> Void, onDone: @escaping () -> Void) {
        let steps: [(SignalKind, String)] = [
            (.execution, tr("settings.execution")),
            (.attention, tr("settings.attention")),
            (.completion, tr("settings.completion")),
        ]
        var index = 0
        previewTimer?.invalidate()
        func advance() {
            guard index < steps.count else {
                previewStep = nil
                previewTimer?.invalidate()
                previewTimer = nil
                lighting.clearPreview()
                onDone()
                return
            }
            let (kind, label) = steps[index]
            previewStep = label
            onStep(label)
            lighting.preview(.signal(kind, preferences.appearance(for: kind)))
            index += 1
        }
        advance()
        previewTimer = Timer.scheduledTimer(withTimeInterval: 2.4, repeats: true) { _ in
            advance()
        }
    }

    func stopPreview() {
        previewTimer?.invalidate()
        previewTimer = nil
        previewStep = nil
        previewing = nil
        lighting.clearPreview()
    }

    func diagnosticsText() -> String {
        DiagnosticsReport.text(
            preferences: preferences,
            device: device,
            discoveredDevices: lighting.discoveredDevices,
            bridge: BridgeDiagnostics(
                health: bridgeHealth,
                installedInProfile: bridgeStatus.inProfile,
                stagedPlugin: bridgeStatus.staged,
                profileDirectory: bridgeStatus.profileDirectory,
                stagedPluginURL: bridgeStatus.pluginURL,
                currentModel: bridgeHealth.heartbeat?.current.map { "\($0.name) (\($0.provider)/\($0.model))" },
                harnessRunning: HarnessApp.isRunning
            ),
            logs: lighting.logs(),
            summary: summary
        )
    }

    func quit() {
        stopPreview()
        modelSwitcher.cancel()
        tickTimer?.invalidate()
        tickTimer = nil
        flashTimer?.invalidate()
        flashTimer = nil
        // shutdown() writes the off frame synchronously but never performs a
        // device read, so termination cannot be blocked by a silent keyboard.
        lighting.shutdown()
        PreferencesStore.save(preferences)
        NSApp.terminate(nil)
    }
}
