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

    public init(window: TimeInterval = 0.32, coalesce: TimeInterval = 0.12) {
        self.window = window
        self.coalesce = coalesce
    }

    /// Feeds one press. Exactly one of the callbacks runs, on the main queue.
    public func press(single: @escaping () -> Void, double: @escaping () -> Void) {
        run {
            let now = Date()
            if now.timeIntervalSince(self.lastPressAt) < self.coalesce { return }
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
