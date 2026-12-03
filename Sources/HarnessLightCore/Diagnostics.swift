import Foundation
import AppKit

public enum PreferencesStore {
    public static func load() -> Preferences {
        guard let data = try? Data(contentsOf: SupportPaths.preferencesFile),
              let preferences = try? JSONDecoder().decode(Preferences.self, from: data)
        else { return Preferences() }
        return preferences
    }

    public static func save(_ preferences: Preferences) {
        try? FileManager.default.createDirectory(
            at: SupportPaths.applicationSupport, withIntermediateDirectories: true
        )
        let data = try? JSONEncoder().encode(preferences)
        try? data?.write(to: SupportPaths.preferencesFile, options: .atomic)
    }
}

/// Everything a support report needs to know about the DeepSeek Harness side.
public struct BridgeDiagnostics: Equatable, Sendable {
    public var health: BridgeHealth
    public var installedInProfile: Bool
    public var stagedPlugin: Bool
    public var profileDirectory: URL
    public var stagedPluginURL: URL
    public var currentModel: String?
    public var harnessRunning: Bool

    public init(
        health: BridgeHealth = .missing,
        installedInProfile: Bool = false,
        stagedPlugin: Bool = false,
        profileDirectory: URL,
        stagedPluginURL: URL,
        currentModel: String? = nil,
        harnessRunning: Bool = false
    ) {
        self.health = health
        self.installedInProfile = installedInProfile
        self.stagedPlugin = stagedPlugin
        self.profileDirectory = profileDirectory
        self.stagedPluginURL = stagedPluginURL
        self.currentModel = currentModel
        self.harnessRunning = harnessRunning
    }

    public var healthText: String {
        switch health {
        case .missing: return "missing (no heartbeat file)"
        case .stale(let age): return "stale (\(Int(age))s since last heartbeat)"
        case .online(let heartbeat):
            return "online (heartbeat \(Int(Date().timeIntervalSince1970 - heartbeat.updated))s ago, pid \(heartbeat.pid.map(String.init) ?? "?"))"
        }
    }
}

public struct DiagnosticsReport {
    public static func text(
        preferences: Preferences,
        device: HIDDeviceDescriptor?,
        discoveredDevices: [HIDDeviceDescriptor] = [],
        bridge: BridgeDiagnostics,
        logs: String,
        summary: SignalSummary
    ) -> String {
        let enumerated = discoveredDevices.isEmpty
            ? "(none)"
            : discoveredDevices.map { "        - \($0.redactedDescription) usage=\(String(format: "%04x", $0.usagePage))/\(String(format: "%04x", $0.usage)) out=\($0.maxOutputReportSize)" }
                .joined(separator: "\n")
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return """
        Harness Light diagnostics
        Generated: \(ISO8601DateFormatter().string(from: Date()))
        App: \(appVersion) (\(build))
        macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)
        Architecture: \(isARM ? "arm64" : "x86_64")

        DeepSeek Harness
          App running: \(bridge.harnessRunning)
          Bridge: \(bridge.healthText)
          Bridge version: \(bridge.health.heartbeat?.version ?? "none")
          Current model: \(bridge.currentModel ?? "unknown")
          Wheel switches model: \(preferences.modelSwitchEnabled)
          Plugin installed in profile: \(bridge.installedInProfile)
          Staged plugin: \(bridge.stagedPlugin)
          Profile: \(bridge.profileDirectory.path)
          Plugin: \(bridge.stagedPluginURL.path)
          Heartbeat: \(SupportPaths.bridgeHeartbeatFile.path)

        Keyboard
          Device: \(device?.redactedDescription ?? "not connected")
          HID interfaces seen: \(discoveredDevices.count)
        \(enumerated)
          Protocol: \(preferences.protocolMode.rawValue)
          Lighting opcode: 0x\(String(format: "%04X", preferences.lightingOpcode))
          Visually verified: \(device.map { preferences.verifiedDeviceIDs.contains($0.id) } ?? false)
          Demo mode: \(preferences.demoMode)

        Signal summary
          Executing: \(summary.execution), waiting: \(summary.attention), just completed: \(summary.completion)

        Recent lighting log (no prompt or transcript content)
        \(logs.isEmpty ? "(empty)" : logs)

        Notes
          The report is local-only and is never uploaded. The bridge plugin reports
          session state and model identity only; prompts, transcript paths and tool
          payloads are excluded by design.
        """
    }

    private static var isARM: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    @discardableResult
    public static func export(_ text: String) -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "harness-light-diagnostics.txt"
        panel.title = "Harness Light Diagnostics"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        try? text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
