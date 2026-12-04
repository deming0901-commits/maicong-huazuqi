import AppKit
import Foundation

/// Watches for the user operating DeepSeek Harness, so a "finished" state can
/// stay on the bar until they come back rather than timing out on its own.
///
/// Only *input* counts: a click, a key press or a scroll while Harness is
/// frontmost. Nothing else is recorded, and no event is ever swallowed -- this
/// is a passive global monitor, not an event tap that could interfere with the
/// app the user is actually using.
public final class UserActivityMonitor {
    public let bundleID: String
    public var onActivity: (() -> Void)?

    private var monitor: Any?
    private var lastFire = Date.distantPast
    /// Rapid scrolling would otherwise clear and re-clear on every tick.
    private let debounce: TimeInterval = 0.6

    public init(bundleID: String) {
        self.bundleID = bundleID
    }

    public var isRunning: Bool { monitor != nil }

    public func start() {
        guard monitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [
            .leftMouseDown, .rightMouseDown, .otherMouseDown,
            .keyDown, .scrollWheel,
        ]
        // A global monitor needs Accessibility for keyboard events; mouse and
        // scroll events work regardless, which is why one of each is enough.
        monitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            self?.handle()
        }
    }

    public func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func handle() {
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID else { return }
        let now = Date()
        guard now.timeIntervalSince(lastFire) > debounce else { return }
        lastFire = now
        onActivity?()
    }
}
