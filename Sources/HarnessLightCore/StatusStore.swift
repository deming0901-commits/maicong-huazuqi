import Foundation

/// A single durable signal state, written atomically by the DeepSeek Harness
/// bridge plugin and consumed by the menu bar app. It deliberately stores only
/// allowlisted fields: no prompt text, no transcript, no tool payloads.
public struct SignalRecord: Codable, Equatable, Sendable {
    public var session: String
    public var owner: String
    public var state: SignalKind
    public var updated: TimeInterval

    public init(session: String, owner: String, state: SignalKind, updated: TimeInterval) {
        self.session = session
        self.owner = owner
        self.state = state
        self.updated = updated
    }
}

/// Event-to-signal mapping used by `HarnessLight --hook` and by anything that
/// wants to push a state without loading the Harness plugin.
///
/// DeepSeek Harness itself reports through the plugin, which calls the same
/// `StatusStore.ingest` shape. The mapper exists so shell scripts, editor
/// integrations and the `--hook` CLI can drive the light too, using either the
/// Harness event names or the three plain words.
public enum HarnessEventMapper {
    public static let allowlistedFields = [
        "session_id", "event", "hook_event_name", "generation_id",
        "notification_type", "reason", "source",
    ]

    public static func signal(for event: String) -> SignalKind? {
        switch event.lowercased() {
        case "turn/start", "user/message", "tool/call", "assistant/message",
             "execution", "agent/status:running", "running",
             "sessionstart", "userpromptsubmit", "pretooluse", "posttooluse":
            return .execution
        case "approval/request", "user-questions/request", "attention",
             "notification", "permissionrequest", "attention:approval":
            return .attention
        case "turn/end", "completion", "agent/status:idle", "stop",
             "subagentstop", "sessionend", "taskcompleted":
            return .completion
        default:
            return nil
        }
    }

    public static func allowedPayload(_ input: [String: Any]) -> [String: Any] {
        var result: [String: Any] = [:]
        for key in allowlistedFields {
            if let value = input[key], JSONSerialization.isValidJSONObject(value) {
                result[key] = value
            } else if let value = input[key] as? String {
                result[key] = value
            } else if let value = input[key] as? Bool {
                result[key] = value
            }
        }
        return result
    }
}

public final class StatusStore {
    public let directory: URL
    private let fileManager = FileManager.default

    public init(directory: URL) {
        self.directory = directory
    }

    public func ensureDirectory() throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func fileURL(for session: String) -> URL {
        let safe = session.isEmpty ? "unknown" : session.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
        return directory.appendingPathComponent("\(safe).json")
    }

    /// Called by the bridge plugin and by `--hook`. Returns false if the event
    /// is not mapped to a signal.
    @discardableResult
    public func ingest(stdinData: Data, now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: stdinData) as? [String: Any] else { return false }
        let event = (object["event"] as? String) ?? (object["hook_event_name"] as? String)
        guard let event, let state = HarnessEventMapper.signal(for: event) else { return false }
        let session = object["session_id"] as? String ?? "unknown"
        let owner = object["generation_id"] as? String ?? session
        return write(session: session, owner: owner, state: state, at: now)
    }

    /// Durably writes one record. Shared by the CLI path and the app itself.
    @discardableResult
    public func write(
        session: String, owner: String, state: SignalKind,
        at now: TimeInterval = Date().timeIntervalSince1970
    ) -> Bool {
        let record = SignalRecord(session: session, owner: owner, state: state, updated: now)
        guard let data = try? JSONEncoder().encode(record) else { return false }
        try? ensureDirectory()
        let target = fileURL(for: session)
        let temporary = target.deletingLastPathComponent()
            .appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try data.write(to: temporary, options: .atomic)
            _ = try fileManager.replaceItemAt(target, withItemAt: temporary)
            return true
        } catch {
            try? fileManager.removeItem(at: temporary)
            return false
        }
    }

    public func remove(session: String) {
        try? fileManager.removeItem(at: fileURL(for: session))
    }

    /// All records still within their validity window.
    public func records(now: TimeInterval = Date().timeIntervalSince1970) -> [SignalRecord] {
        guard let files = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        return files.compactMap { url in
            guard let data = try? Data(contentsOf: url),
                  var record = try? JSONDecoder().decode(SignalRecord.self, from: data)
            else { return nil }
            // Attention owners expire after one hour; all other signals are
            // bounded by the completion duration at aggregation time.
            if now - record.updated > 3600 {
                try? fileManager.removeItem(at: url)
                return nil
            }
            if record.session.isEmpty { record.session = url.deletingPathExtension().lastPathComponent }
            return record
        }
    }

    public func aggregate(
        preferences: Preferences,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> (state: AggregateState, summary: SignalSummary) {
        let completionWindow = TimeInterval(preferences.appearance(for: .completion).displaySeconds)
        // "Finished" can be sticky: it stays until the user operates Harness,
        // which clears the record explicitly. Otherwise it is a short flash.
        let completionSticky = preferences.completionUntilInteraction
        var winners: [SignalKind: SignalAppearance] = [:]
        var summary = SignalSummary()

        for record in records(now: now) {
            let appearance = preferences.appearance(for: record.state)
            let isFresh: Bool
            if record.state == .completion {
                isFresh = completionSticky || now - record.updated <= completionWindow
            } else if record.state == .execution {
                // A bridge or hook that never reports again must not pin the
                // bar blue.
                isFresh = now - record.updated <= 300
            } else {
                isFresh = true
            }
            guard isFresh else { continue }
            if !appearance.enabled { summary.hidden.insert(record.state) }
            summary.increment(record.state)
            if appearance.enabled, winners[record.state] == nil {
                winners[record.state] = appearance
            }
        }

        let state: AggregateState
        if let attention = winners[.attention] {
            state = .signal(.attention, attention)
        } else if let execution = winners[.execution] {
            state = .signal(.execution, execution)
        } else if let completion = winners[.completion] {
            state = .signal(.completion, completion)
        } else {
            state = .off
        }
        return (state, summary)
    }

    /// Drops only the "finished" records, which is what a new interaction with
    /// Harness should do: the green goes away, running work keeps its colour.
    @discardableResult
    public func clearCompletion() -> Int {
        guard let files = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return 0 }
        var removed = 0
        for url in files {
            guard let data = try? Data(contentsOf: url),
                  let record = try? JSONDecoder().decode(SignalRecord.self, from: data),
                  record.state == .completion else { continue }
            try? fileManager.removeItem(at: url)
            removed += 1
        }
        return removed
    }

    public func clear() {
        try? fileManager.removeItem(at: directory)
    }
}

public enum StatusCLI {
    /// Entry point for `HarnessLight --hook`. Reads one JSON event from stdin
    /// and stores it. Deliberately silent: a hook must never pollute the
    /// output of the program that called it.
    public static func run(statusDirectory: URL, stdin: Data = FileHandle.standardInput.readDataToEndOfFile()) {
        let store = StatusStore(directory: statusDirectory)
        _ = store.ingest(stdinData: stdin)
    }
}
