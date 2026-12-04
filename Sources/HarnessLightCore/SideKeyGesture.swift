import AppKit
import Foundation

/// Turns the side key's raw presses into single- and double-click gestures.
///
/// The key has no notion of click counts: each detent is one press. A single
/// press therefore has to wait out `window` before it is allowed to act, so a
/// second press inside that window can turn it into a double click instead.
///
/// Presses that arrive almost together are the same physical press seen twice
/// (firmware echo, or two HID interfaces reporting one action), so they are
/// coalesced rather than counted as a double click.
public final class SideKeyGesture {
    /// How long a lone press waits for a partner before acting.
    public let window: TimeInterval
    /// Presses closer than this are one physical press, not two.
    public let coalesce: TimeInterval

    private var pending: DispatchWorkItem?
    private var lastPressAt = Date.distantPast
    /// Reports the measured gap between two presses so the recogniser can be
    /// tuned against the user's real double-click speed.
    public var onMeasure: ((TimeInterval) -> Void)?

    /// The window follows the system's own double-click speed (System Settings →
    /// Trackpad/Mouse), which is 0.5 s by default: a fixed 0.32 s window was
    /// shorter than a normal double click.
    public static var systemWindow: TimeInterval {
        let interval = NSEvent.doubleClickInterval
        return min(0.6, max(0.2, interval))
    }

    public init(window: TimeInterval = SideKeyGesture.systemWindow, coalesce: TimeInterval = 0.08) {
        self.window = window
        self.coalesce = coalesce
    }

    /// Feeds one press. Exactly one of the callbacks runs, on the main queue.
    public func press(single: @escaping () -> Void, double: @escaping () -> Void) {
        run {
            let now = Date()
            let gap = now.timeIntervalSince(self.lastPressAt)
            if gap < self.coalesce { return }
            if self.lastPressAt != .distantPast { self.onMeasure?(gap) }
            self.lastPressAt = now

            if self.pending != nil {
                self.pending?.cancel()
                self.pending = nil
                double()
                return
            }
            let work = DispatchWorkItem { [weak self] in
                self?.pending = nil
                single()
            }
            self.pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + self.window, execute: work)
        }
    }

    /// Forgets a press that is still waiting, e.g. on quit.
    public func cancel() {
        run {
            self.pending?.cancel()
            self.pending = nil
        }
    }

    private func run(_ body: @escaping () -> Void) {
        if Thread.isMainThread { body() } else { DispatchQueue.main.async(execute: body) }
    }
}
