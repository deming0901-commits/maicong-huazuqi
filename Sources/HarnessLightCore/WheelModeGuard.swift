import Foundation

/// Timestamp of the last wheel-mode command this app wrote. Firmware may echo a
/// side-key style 1792 event for the host's own 0x030F write; without this
/// guard the periodic re-assert would look like a key press and keep bringing
/// the AI app to the foreground.
public enum WheelModeGuard {
    public static var lastHostWrite = Date.distantPast
    /// Ignore 1792 events this soon after one of our own mode writes.
    public static let echoWindow: TimeInterval = 0.6

    public static var isEcho: Bool {
        Date().timeIntervalSince(lastHostWrite) < echoWindow
    }
}
