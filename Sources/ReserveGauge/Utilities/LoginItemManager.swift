import Foundation
import ServiceManagement

/// Wraps SMAppService to register/unregister ReserveGauge as a login item, so it
/// launches into the menu bar at sign-in like a native utility.
enum LoginItemManager {

    /// True when the app is currently registered to launch at login.
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// Apply the desired state. Returns the effective state (false if it failed).
    @discardableResult
    static func setEnabled(_ enabled: Bool) -> Bool {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status == .enabled {
                    try SMAppService.mainApp.unregister()
                }
            }
            return isEnabled
        } catch {
            AppLogger.shared.error("Login item update failed: \(error.localizedDescription)")
            return isEnabled
        }
    }
}
