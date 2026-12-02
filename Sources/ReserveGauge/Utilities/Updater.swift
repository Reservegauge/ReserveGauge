import Foundation
import Sparkle
import Security

/// Thin wrapper over Sparkle's updater, using our own `PopoverUpdateDriver`
/// instead of Sparkle's standard window-based UI so update status shows
/// inline in the popover (no separate window, app stays `.accessory`).
///
/// The updater reads `SUFeedURL` (the appcast) and `SUPublicEDKey` (the EdDSA
/// public key that verifies signed updates) from Info.plist — both stamped by
/// build-app.sh. With no feed configured it simply never finds an update, so
/// this is safe to ship even before the appcast is hosted.
@MainActor
final class Updater: NSObject, ObservableObject {
    static let shared = Updater()

    private var updater: SPUUpdater?

    private override init() {
        super.init()
        // Sparkle's installer/downloader XPC services only launch under a real
        // Developer ID signature. Ad-hoc or unsigned dev builds can't start the
        // updater and Sparkle surfaces a "failed to start" alert, so don't even
        // start it there. The notarized release is Developer ID signed and runs
        // the periodic check normally.
        guard Updater.isDeveloperIDSigned else { return }
        let u = SPUUpdater(hostBundle: .main, applicationBundle: .main,
                            userDriver: PopoverUpdateDriver.shared, delegate: nil)
        try? u.start()
        updater = u
    }

    /// True only for a properly Developer-ID-signed build with a configured feed,
    /// so dev/ad-hoc builds hide the control and never attempt (and fail) a check.
    var isConfigured: Bool {
        guard updater != nil else { return false }
        return (Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String)?.isEmpty == false
    }

    var canCheckForUpdates: Bool { updater?.canCheckForUpdates ?? false }

    func checkForUpdates() { updater?.checkForUpdates() }

    var automaticallyChecksForUpdates: Bool {
        get { updater?.automaticallyChecksForUpdates ?? false }
        set { updater?.automaticallyChecksForUpdates = newValue }
    }

    /// Whether the running code carries a real (non-adhoc) signature with a Team
    /// identifier, i.e. a Developer ID build where Sparkle's XPC can launch.
    nonisolated static var isDeveloperIDSigned: Bool {
        var code: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &code) == errSecSuccess, let code else { return false }
        // SecCode (dynamic) and SecStaticCode are NOT interchangeable; convert
        // properly or the signing-info lookup fails and disables updates on the
        // real signed release.
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let staticCode else { return false }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode,
                SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any] else { return false }
        // 0x2 == kSecCodeSignatureAdhoc
        if let flags = info[kSecCodeInfoFlags as String] as? UInt32, flags & 0x2 != 0 { return false }
        return info[kSecCodeInfoTeamIdentifier as String] != nil
    }
}
