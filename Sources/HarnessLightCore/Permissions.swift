import Foundation
import AppKit
import IOKit.hid
import ApplicationServices

/// The two system permissions this app genuinely needs, and the honest state of
/// each one.
///
/// Reading HID input reports from an app bundle requires Input Monitoring.
/// Driving another app's UI requires Accessibility. A terminal that has been
/// granted these can run the diagnostic tools, which is exactly why the side key
/// worked from `LightProbe` but not from the packaged app: the permission
/// belonged to Terminal, not to WorkBuddy Light.
public enum PermissionCenter {
    public enum Status: String {
        case granted, denied, unknown

        public var isGranted: Bool { self == .granted }
    }

    public static var inputMonitoring: Status {
        switch IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) {
        case kIOHIDAccessTypeGranted: return .granted
        case kIOHIDAccessTypeDenied: return .denied
        default: return .unknown
        }
    }

    /// Shows the system prompt the first time; afterwards it only returns false
    /// and the user has to flip the switch in System Settings.
    @discardableResult
    public static func requestInputMonitoring() -> Bool {
        IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
    }

    public static var accessibility: Status {
        AXIsProcessTrusted() ? .granted : .denied
    }

    @discardableResult
    public static func requestAccessibility() -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    public static func openInputMonitoringSettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")
    }

    public static func openAccessibilitySettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    private static func open(_ string: String) {
        guard let url = URL(string: string) else { return }
        NSWorkspace.shared.open(url)
    }
}
