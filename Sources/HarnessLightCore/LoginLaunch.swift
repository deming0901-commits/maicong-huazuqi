import Foundation
import ServiceManagement

/// Launch-at-login through the modern login-item API (macOS 13+), so the
/// switch in Settings maps to the same row System Settings shows.
public enum LoginLaunch {
    public static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    @discardableResult
    public static func setEnabled(_ enabled: Bool) -> Bool {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return true
        } catch {
            return false
        }
    }
}
