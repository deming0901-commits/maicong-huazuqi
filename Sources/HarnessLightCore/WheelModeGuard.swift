import Foundation

/// Timestamp of the last wheel-mode command this app wrote. Firmware may echo a
/// side-key style 1792 event for the host's own 0x030F write; without this
/// guard the periodic re-assert would look like a key press and keep bringing
/// the AI app to the foreground.
public enum WheelModeGuard {
    public static var lastHostWrite = Date.distantPast
    /// Ignore 1792 events this soon after one of our own mode writes.
    ///
    /// The echo comes back within tens of milliseconds. The window used to be
    /// 0.6 s, which also swallowed a real second press: a double click at
    /// 250-600 ms was indistinguishable from the echo, so the gesture could
    /// never complete. 0.25 s still covers the echo with plenty of margin.
    public static let echoWindow: TimeInterval = 0.25

    public static var isEcho: Bool {
        Date().timeIntervalSince(lastHostWrite) < echoWindow
    }

    /// How long ago the last write happened, for diagnostics.
    public static var sinceLastWrite: TimeInterval {
        Date().timeIntervalSince(lastHostWrite)
    }
}
