import Foundation

// MARK: - Support paths
//
// Everything the menu-bar app and the DeepSeek Harness bridge plugin exchange
// lives under one user-visible directory. Keeping it outside the app bundle
// means both processes (different sandboxes, different binaries) can reach it
// without any IPC permission.

public enum SupportPaths {
    public static var applicationSupport: URL {
        let paths = NSSearchPathForDirectoriesInDomains(.applicationSupportDirectory, .userDomainMask, true)
        return URL(fileURLWithPath: paths.first ?? NSHomeDirectory() + "/Library/Application Support")
            .appendingPathComponent("HarnessLight", isDirectory: true)
    }

    /// One JSON file per Harness session, written by the bridge plugin and
    /// polled by this app.
    public static var statusDirectory: URL {
        applicationSupport.appendingPathComponent("status", isDirectory: true)
    }

    public static var preferencesFile: URL {
        applicationSupport.appendingPathComponent("preferences.json")
    }

    public static var diagnosticsLog: URL {
        applicationSupport.appendingPathComponent("lighting.log")
    }

    /// Runtime channel used to steer the running Harness: heartbeat, commands
    /// this app writes and responses the plugin writes back.
    public static var bridgeDirectory: URL {
        applicationSupport.appendingPathComponent("bridge", isDirectory: true)
    }

    public static var bridgeHeartbeatFile: URL {
        bridgeDirectory.appendingPathComponent("heartbeat.json")
    }

    public static var bridgeCommandsDirectory: URL {
        bridgeDirectory.appendingPathComponent("commands", isDirectory: true)
    }

    public static var bridgeResponsesDirectory: URL {
        bridgeDirectory.appendingPathComponent("responses", isDirectory: true)
    }

    /// A light-show request written by the CLI and consumed by the running app,
    /// so a demo never opens a second HID writer on the same keyboard.
    public static var demoRequestFile: URL {
        applicationSupport.appendingPathComponent("demo-request.json")
    }
}

// MARK: - Wire model

/// One selectable model as DeepSeek Harness advertises it.
public struct BridgeModel: Codable, Equatable, Sendable {
    public var provider: String
    public var model: String
    public var name: String
    /// Reasoning effort id and its display name, when the model has levels.
    public var effort: String?
    public var effortName: String?

    public init(
        provider: String, model: String, name: String,
        effort: String? = nil, effortName: String? = nil
    ) {
        self.provider = provider
        self.model = model
        self.name = name
        self.effort = effort
        self.effortName = effortName
    }

    /// "DeepSeek-V4.1-Flash · High"
    public var displayName: String {
        guard let effortName, !effortName.isEmpty else { return name }
        return "\(name) · \(effortName)"
    }
}

/// One live session as the plugin sees it. The title is the same string the
/// Web UI puts in the window title, which lets the menu-bar app target the
/// session the user is actually looking at.
public struct BridgeSession: Codable, Equatable, Sendable {
    public var id: String
    public var title: String?
    public var blank: Bool?
    public var createdAt: Double?
    public var model: String?

    public init(
        id: String, title: String? = nil, blank: Bool? = nil,
        createdAt: Double? = nil, model: String? = nil
    ) {
        self.id = id
        self.title = title
        self.blank = blank
        self.createdAt = createdAt
        self.model = model
    }
}

/// Written by the plugin every couple of seconds while it is loaded.
public struct BridgeHeartbeat: Codable, Equatable, Sendable {
    public var version: String
    public var updated: TimeInterval
    public var pid: Int?
    public var profile: String?
    public var current: BridgeModel?
    public var models: [BridgeModel]?
    public var sessions: [BridgeSession]?

    public init(
        version: String, updated: TimeInterval, pid: Int? = nil,
        profile: String? = nil, current: BridgeModel? = nil,
        models: [BridgeModel]? = nil, sessions: [BridgeSession]? = nil
    ) {
        self.version = version
        self.updated = updated
        self.pid = pid
        self.profile = profile
        self.current = current
        self.models = models
        self.sessions = sessions
    }
}

public extension BridgeHeartbeat {
    /// Resolve the Web UI's current window title to one session id.
    ///
    /// Electron sets the window title to `<session title> — DeepSeek Harness`.
    /// A new-session page has no session title, so it falls back to the live
    /// blank session. Returning nil means "let the plugin decide".
    func sessionId(forWindowTitle rawTitle: String?) -> String? {
        guard let sessions, !sessions.isEmpty else { return nil }
        var title = rawTitle ?? ""
        for suffix in [" — DeepSeek Harness", " - DeepSeek Harness"] where title.hasSuffix(suffix) {
            title = String(title.dropLast(suffix.count))
        }
        title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let blank = sessions.first { $0.blank == true }
        let lower = title.lowercased()
        if title.isEmpty || title == "DeepSeek Harness" || title.contains("新会话")
            || lower.contains("new session") || lower == "new chat" {
            return blank?.id
        }
        if let exact = sessions.first(where: { $0.title == title }) { return exact.id }
        return sessions.first { session in
            guard let candidate = session.title, !candidate.isEmpty else { return false }
            return title.hasPrefix(candidate) || candidate.hasPrefix(title)
        }?.id
    }
}

public enum BridgeHealth: Equatable, Sendable {
    /// No heartbeat file at all: the plugin has never run.
    case missing
    /// The file exists but has not been refreshed; Harness is probably closed.
    case stale(age: TimeInterval)
    case online(BridgeHeartbeat)

    public var isOnline: Bool {
        if case .online = self { return true }
        return false
    }

    public var heartbeat: BridgeHeartbeat? {
        if case .online(let value) = self { return value }
        return nil
    }
}

public struct BridgeCommand: Codable, Equatable, Sendable {
    public var id: String
    public var cmd: String
    /// For `step`: positive moves towards the highest level (effort) or the
    /// end of the catalog (model).
    public var delta: Int?
    /// "reasoning" (default) or "model".
    public var field: String?
    /// Optional exact session; omitted means "the one the user is using".
    public var sessionId: String?
    public var at: TimeInterval

    public init(
        id: String, cmd: String, delta: Int? = nil, field: String? = nil,
        sessionId: String? = nil, at: TimeInterval
    ) {
        self.id = id
        self.cmd = cmd
        self.delta = delta
        self.field = field
        self.sessionId = sessionId
        self.at = at
    }
}

public struct BridgeResponse: Codable, Equatable, Sendable {
    public var id: String
    public var ok: Bool
    public var provider: String?
    public var model: String?
    public var name: String?
    public var field: String?
    public var effort: String?
    public var effortName: String?
    public var index: Int?
    public var count: Int?
    public var error: String?
    /// Balance replies: total wallet amount and its currency.
    public var balance: Double?
    public var currency: String?
    public var at: TimeInterval

    public init(
        id: String, ok: Bool, provider: String? = nil, model: String? = nil,
        name: String? = nil, field: String? = nil, effort: String? = nil,
        effortName: String? = nil, index: Int? = nil, count: Int? = nil,
        error: String? = nil, balance: Double? = nil, currency: String? = nil,
        at: TimeInterval
    ) {
        self.id = id
        self.ok = ok
        self.provider = provider
        self.model = model
        self.name = name
        self.field = field
        self.effort = effort
        self.effortName = effortName
        self.index = index
        self.count = count
        self.error = error
        self.balance = balance
        self.currency = currency
        self.at = at
    }

    public var modelLabel: String {
        name ?? model ?? provider ?? "?"
    }

    /// "High · 3/4" for a reasoning step, "3/6 · DeepSeek V4-Pro" for a model
    /// step — enough for the menu and the log.
    public var summary: String {
        guard ok else { return error ?? "切换失败" }
        let position: String
        if let index, let count, count > 0 {
            position = "\(index + 1)/\(count)"
        } else {
            position = "?"
        }
        if field == "reasoning" {
            return "\(effortName ?? effort ?? "?") · \(position)"
        }
        return "\(position) · \(modelLabel)"
    }
}

public enum BridgeError: Error, Equatable, Sendable {
    case offline
    case writeFailed(String)
    case timeout
    case rejected(String)

    public var localizedDescription: String {
        switch self {
        case .offline: return "Harness 桥接插件未连接"
        case .writeFailed(let reason): return "写入桥接命令失败：\(reason)"
        case .timeout: return "Harness 没有在超时前响应"
        case .rejected(let reason): return reason
        }
    }
}

// MARK: - Client

/// Filesystem channel to the DeepSeek Harness bridge plugin.
///
/// The plugin runs inside Harness and owns the live agent; this app can only
/// drop a command file and wait for the matching response. That keeps the
/// client free of Harness internals, of its HTTP API and of any extra
/// permission, and it degrades cleanly when Harness is not running.
public final class BridgeClient {
    public let directory: URL
    private let fileManager = FileManager.default
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(directory: URL = SupportPaths.bridgeDirectory) {
        self.directory = directory
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder
        self.decoder = JSONDecoder()
    }

    public var heartbeatURL: URL { directory.appendingPathComponent("heartbeat.json") }
    public var commandsDirectory: URL { directory.appendingPathComponent("commands", isDirectory: true) }
    public var responsesDirectory: URL { directory.appendingPathComponent("responses", isDirectory: true) }

    public func ensureDirectories() {
        try? fileManager.createDirectory(at: commandsDirectory, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: responsesDirectory, withIntermediateDirectories: true)
    }

    /// A heartbeat older than `staleAfter` means Harness is gone; the app then
    /// ignores all status files so a killed process cannot pin a colour on the
    /// bar forever.
    public func health(
        now: TimeInterval = Date().timeIntervalSince1970,
        staleAfter: TimeInterval = 20
    ) -> BridgeHealth {
        guard let data = try? Data(contentsOf: heartbeatURL),
              let heartbeat = try? decoder.decode(BridgeHeartbeat.self, from: data)
        else { return .missing }
        let age = max(0, now - heartbeat.updated)
        return age <= staleAfter ? .online(heartbeat) : .stale(age: age)
    }

    /// Asks the bridge for the signed-in account's wallet balance.
    public func sendBalance(
        timeout: TimeInterval = 10.0,
        now: Date = Date()
    ) -> Result<BridgeResponse, BridgeError> {
        exchange(
            BridgeCommand(id: UUID().uuidString, cmd: "balance", at: now.timeIntervalSince1970),
            timeout: timeout
        )
    }

    /// Drops a request file and removes the response once it has been read.
    public func sendStep(
        delta: Int,
        field: String = "reasoning",
        sessionId: String? = nil,
        timeout: TimeInterval = 3.0,
        now: Date = Date()
    ) -> Result<BridgeResponse, BridgeError> {
        exchange(
            BridgeCommand(
                id: UUID().uuidString, cmd: "step", delta: delta, field: field,
                sessionId: sessionId, at: now.timeIntervalSince1970
            ),
            timeout: timeout
        )
    }

    /// Writes one command and waits for its response file.
    private func exchange(_ command: BridgeCommand, timeout: TimeInterval) -> Result<BridgeResponse, BridgeError> {
        ensureDirectories()
        let id = command.id
        let target = commandsDirectory.appendingPathComponent("cmd-\(id).json")
        do {
            let data = try encoder.encode(command)
            try data.write(to: target, options: .atomic)
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }
        defer { try? fileManager.removeItem(at: target) }

        let responseURL = responsesDirectory.appendingPathComponent("res-\(id).json")
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let data = try? Data(contentsOf: responseURL),
               let response = try? decoder.decode(BridgeResponse.self, from: data) {
                try? fileManager.removeItem(at: responseURL)
                return response.ok ? .success(response) : .failure(.rejected(response.error ?? "切换失败"))
            }
            Thread.sleep(forTimeInterval: 0.03)
        }
        return .failure(.timeout)
    }

    /// Housekeeping: response files and orphaned commands from a previous run.
    public func cleanup(olderThan age: TimeInterval = 3600, now: Date = Date()) {
        for folder in [commandsDirectory, responsesDirectory] {
            guard let files = try? fileManager.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.contentModificationDateKey]
            ) else { continue }
            for file in files {
                let values = try? file.resourceValues(forKeys: [.contentModificationDateKey])
                let modified = values?.contentModificationDate
                if let modified, now.timeIntervalSince(modified) > age {
                    try? fileManager.removeItem(at: file)
                }
            }
        }
    }

    /// Installed bridge version from the heartbeat, or nil.
    public func installedVersion(now: TimeInterval = Date().timeIntervalSince1970) -> String? {
        switch health(now: now) {
        case .online(let heartbeat): return heartbeat.version
        default: return nil
        }
    }

    /// Whether the last heartbeat proves the plugin is loaded, regardless of
    /// whether Harness happens to be idle.
    public func seenEver() -> Bool {
        fileManager.fileExists(atPath: heartbeatURL.path)
    }
}
