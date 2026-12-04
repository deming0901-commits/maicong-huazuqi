import AppKit
import Foundation
import ServiceManagement

/// Launch-at-login through the modern login-item API (macOS 13+), so the
/// switch in Settings maps to the same row System Settings shows.
///
/// The system is the source of truth: a stored preference alone cannot prove
/// the item is registered, and the user can remove it from Login Items without
/// telling us. `reconcile` therefore pushes the preference to the system at
/// startup and then reports what the system actually says.
public enum LoginLaunch {
    public enum Status: Equatable, Sendable {
        /// Registered and switched on.
        case enabled
        /// Registered but waiting for the user to allow it in Login Items.
        case requiresApproval
        /// Not registered.
        case disabled
        /// The system has no record of this app as a login item.
        case notFound
        case unknown
    }

    public static var status: Status {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .disabled
        case .notFound: return .notFound
        @unknown default: return .unknown
        }
    }

    public static var isEnabled: Bool {
        status == .enabled
    }

    /// Registers or removes the login item. Returns the status afterwards so
    /// the caller can show "needs approval" instead of pretending it worked.
    @discardableResult
    public static func setEnabled(_ enabled: Bool) -> Status {
        do {
            if enabled {
                if status != .enabled { try SMAppService.mainApp.register() }
            } else if status != .disabled && status != .notFound {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            return status
        }
        return status
    }

    /// Called once at launch. The rule is one-directional on purpose:
    ///
    /// * already switched on in the system -> keep it, whatever the stored
    ///   preference says (the user may have enabled it in System Settings);
    /// * off in the system but the preference wants it -> register it now;
    /// * off in the system and the preference does not want it -> leave it.
    ///
    /// Launch must never *remove* the login item: that would silently undo a
    /// choice the user made in System Settings.
    @discardableResult
    public static func reconcile(preference: Bool) -> Status {
        let current = status
        if current == .enabled || current == .requiresApproval { return current }
        if preference { return setEnabled(true) }
        return current
    }

    /// Opens the Login Items pane so "requires approval" has somewhere to go.
    public static func openLoginItemsSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }
}
