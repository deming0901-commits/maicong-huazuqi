import Foundation

/// Turns one wheel notch into one step of DeepSeek Harness's model catalog.
///
/// The original WorkBuddy build had to drive Chromium's model popover with
/// Accessibility (open list → hover rows → AXPress after a pause) because
/// Electron's picker ignores synthetic arrow keys. DeepSeek Harness exposes a
/// Host plugin API, so the same gesture is now a single durable command:
///
///   wheel notch  →  bridge/commands/cmd-<id>.json
///                →  plugin calls AgentModel.select(next) inside Harness
///                →  bridge/responses/res-<id>.json  →  this class
///
/// That is exact (one notch = one model), survives fast spins (notches are
/// accumulated and applied as one clamped move), and needs no Accessibility
/// permission at all. The plugin picks the agent the user is actually using and
/// clamps at both ends of the catalog.
public final class ModelSwitcher {
    public static let shared = ModelSwitcher()

    public private(set) var lastResult = ""
    public var onResult: ((String) -> Void)?
    public var onLog: ((String) -> Void)?

    /// A whole slide is one level: notches accumulate while the wheel keeps
    /// turning and only the direction is committed when it stops. A pause
    /// starts the next slide.
    private let gestureSettle: TimeInterval = 0.22
    private var pendingDelta = 0
    private var pendingField = "reasoning"
    private var gestureWorkItem: DispatchWorkItem?

    private let queue = DispatchQueue(label: "harness-light.model-switcher", qos: .userInitiated)
    private let bridge: BridgeClient
    private var queuedDelta = 0
    private var queuedField = "reasoning"
    private var flushWorkItem: DispatchWorkItem?
    private var loggedOffline = false

    public init(bridge: BridgeClient = BridgeClient()) {
        self.bridge = bridge
    }

    /// One wheel notch. Positive steps towards a higher level.
    /// - Parameters:
    ///   - delta: notch direction.
    ///   - field: "reasoning" (default) or "model".
    public func step(_ delta: Int, field: String = "reasoning") {
        guard delta != 0 else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingDelta += delta
            self.pendingField = field
            self.gestureWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.commitGesture() }
            self.gestureWorkItem = work
            self.queue.asyncAfter(deadline: .now() + self.gestureSettle, execute: work)
        }
    }

    /// Drops a pending gesture, e.g. on quit.
    public func cancel() {
        queue.async { [weak self] in
            guard let self else { return }
            self.gestureWorkItem?.cancel()
            self.gestureWorkItem = nil
            self.pendingDelta = 0
            self.queuedDelta = 0
        }
    }

    /// Commits a finished slide as exactly one level, in its direction. A
    /// 20-notch flick and a 2-notch nudge both move one rung.
    private func commitGesture() {
        let delta = pendingDelta
        pendingDelta = 0
        guard delta != 0 else { return }
        queuedDelta = delta > 0 ? 1 : -1
        queuedField = pendingField
        flush()
    }

    private func flush() {
        let delta = queuedDelta
        let field = queuedField
        queuedDelta = 0
        guard delta != 0 else { return }

        let heartbeat: BridgeHeartbeat
        switch bridge.health() {
        case .missing:
            reportOfflineOnce("Harness 桥接插件未安装：滚轮切模型不可用（设置 → DeepSeek Harness）")
            return
        case .stale(let age):
            reportOfflineOnce("Harness 桥接已离线 \(Int(age))s：请打开 DeepSeek Harness")
            return
        case .online(let value):
            loggedOffline = false
            heartbeat = value
        }

        // Which session is the user looking at? The window title is the only
        // outside hint, and without it the wheel would step the session that
        // happened to have activity while the new-session page stayed put.
        let sessionId = resolveVisibleSession(heartbeat: heartbeat)
        if let sessionId {
            onLog?("wheel target: \(sessionId)")
        } else {
            onLog?("wheel target: plugin default (no window title match)")
        }

        switch bridge.sendStep(delta: delta, field: field, sessionId: sessionId) {
        case .success(let response):
            lastResult = response.summary
            onLog?("\(field) step \(delta) -> \(response.summary)")
            onResult?(response.summary)
        case .failure(let error):
            onLog?("\(field) step \(delta) failed: \(error.localizedDescription)")
            onResult?(error.localizedDescription)
        }
    }

    /// Reads the Harness window title, then matches it against the live
    /// sessions the plugin advertised in its heartbeat.
    private func resolveVisibleSession(heartbeat: BridgeHeartbeat) -> String? {
        guard heartbeat.sessions?.isEmpty == false else { return nil }
        let pid = HarnessApp.runningApplication()?.processIdentifier
        let title = pid.flatMap { HarnessApp.currentWindowTitle(pid: $0) }
        return heartbeat.sessionId(forWindowTitle: title)
    }

    private func reportOfflineOnce(_ message: String) {
        guard !loggedOffline else { return }
        loggedOffline = true
        lastResult = message
        onLog?(message)
        onResult?(message)
    }
}
