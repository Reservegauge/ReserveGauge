import SwiftUI
import AppKit

@main
enum ReserveGaugeApp {
    @MainActor
    static func main() {
        SelfTest.runIfRequested()
        // Settings lives inside the status-item popover. A SwiftUI Settings scene
        // also registers a separate window that macOS can open or restore.
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}

/// Sets up the menu bar item (or a preview window with `--preview`).
final class AppDelegate: NSObject, NSApplicationDelegate {
    private weak var state: AppState?
    private var statusBar: StatusBarController?
    private var previewWindow: NSWindow?
    /// Held for the app's lifetime to opt out of App Nap / automatic termination,
    /// so the global hotkey and timers keep working when the app is in the
    /// background (a hidden menu bar app is otherwise napped after a few minutes).
    private var activityToken: NSObjectProtocol?

    @MainActor
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Single-instance guard: if another copy is already running, defer to it.
        // Duplicate instances would each register the same global hotkey and
        // fight over it, making it work only intermittently.
        if !CommandLine.arguments.contains("--preview"),
           let bundleID = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0 != .current }
            if let existing = others.first {
                // Activation alone cannot reveal a hidden status-item popover.
                // Reopen the exact bundle already running, as Finder would.
                guard let url = existing.bundleURL else { exit(0) }
                NSWorkspace.shared.openApplication(at: url, configuration: .init()) { _, _ in
                    exit(0)
                }
                return
            }
        }

        let state = AppState()
        self.state = state

        if CommandLine.arguments.contains("--preview") {
            NSApp.setActivationPolicy(.regular)
            openPreviewWindow(state: state)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            // Menu bar only, no Dock icon.
            NSApp.setActivationPolicy(.accessory)
            // Prevent App Nap (still allows the Mac to sleep normally).
            activityToken = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "Menu bar updates and global hotkey")
            statusBar = StatusBarController(state: state)
            _ = Updater.shared   // start Sparkle's periodic background update check

            if !state.settings.hasOnboarded {
                DispatchQueue.main.async { [weak self] in self?.statusBar?.showUI() }
            } else if state.activityConsentNeeded {
                DispatchQueue.main.async { Self.promptActivityConsent(state: state) }
            }
        }
    }

    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard state?.flushPendingSettings() == false else { return .terminateNow }

        let alert = NSAlert()
        alert.messageText = "Couldn’t save your settings"
        alert.informativeText = "Keep ReserveGauge open, check that storage is available, then try quitting again."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Keep Open")
        alert.addButton(withTitle: "Quit Without Saving")
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    /// One-time consent for the menu-bar activity orb. We never edit the user's
    /// Claude/Codex configs until they say yes here.
    @MainActor
    private static func promptActivityConsent(state: AppState) {
        let alert = NSAlert()
        alert.messageText = "Show agent activity in the menu bar?"
        alert.informativeText = "ReserveGauge can show when Claude Code or Codex is working. If alerts are on, you’ll also get a notification when a task finishes.\n\nThis adds a small, removable hook to Claude Code and Codex. You can turn it off any time in Settings."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Enable")
        alert.addButton(withTitle: "Not now")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { state.acceptActivityOrb() }
        else { state.declineActivityOrb() }
    }

    /// Relaunching the app (Spotlight / `open -a ReserveGauge`) shows the UI,
    /// so it stays reachable even when the menu bar icon is buried.
    @MainActor
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        statusBar?.showUI()
        return false // The popover handled reopen; do not open a default window.
    }

    /// Historic purchase links never authorise network disclosure or licence changes.
    @MainActor
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme?.lowercased() == "reservegauge" {
            guard url.host?.lowercased() == "activate",
                  let key = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                      .queryItems?.first(where: { $0.name == "key" })?.value,
                  !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let confirm = NSAlert()
            confirm.messageText = "Activate a past ReserveGauge purchase?"
            confirm.informativeText = "ReserveGauge is free to use. Activating an online licence sends its key to Lemon Squeezy for verification. A saved licence will not be replaced."
            confirm.addButton(withTitle: "Cancel")
            confirm.addButton(withTitle: "Activate")
            NSApp.activate(ignoringOtherApps: true)
            guard confirm.runModal() == .alertSecondButtonReturn else { continue }
            Task { @MainActor in
                if let message = await LicenseManager.shared.activate(key, confirmed: true) {
                    let alert = NSAlert()
                    alert.messageText = "Licence not activated"
                    alert.informativeText = message
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                }
                statusBar?.showUI()
            }
        }
    }

    @MainActor
    private func openPreviewWindow(state: AppState) {
        // `--capture-height N` (via Theme.popoverHeight) sizes the window for
        // full-content marketing captures; default stays the 900pt dev preview.
        let height = max(900, Theme.popoverHeight)
        let root = PopoverView()
            .environmentObject(state)
            .frame(width: Theme.popoverWidth, height: height)
        // Capture mode uses a borderless window so the screenshot is exactly the
        // content (no titlebar strip); dev preview keeps a normal titled window.
        let isCapture = CommandLine.arguments.contains("--capture")
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: Theme.popoverWidth, height: height),
            styleMask: isCapture ? [.borderless] : [.titled, .closable],
            backing: .buffered, defer: false
        )
        window.title = "ReserveGauge (preview)"
        window.titlebarAppearsTransparent = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentView = NSHostingView(rootView: root)
        window.center()
        // Marketing captures need the primary (Retina) display for a 2x PNG —
        // center() picks the focused screen, which may be a 1x external.
        if CommandLine.arguments.contains("--capture"), let primary = NSScreen.screens.first {
            // `--capture-desktop`: keep the window transparent so the Liquid Glass
            // refracts the real desktop wallpaper (native look; captured via a
            // screen-region grab). Plain `--capture` composites over an opaque dark
            // backdrop for a clean, full-length scroll shot (no filmy bubbles).
            if !CommandLine.arguments.contains("--capture-desktop") {
                window.isOpaque = true
                window.backgroundColor = NSColor(srgbRed: 0.05, green: 0.06, blue: 0.09, alpha: 1)
            }
            window.setFrameOrigin(NSPoint(x: primary.frame.midX - window.frame.width / 2,
                                          y: primary.frame.midY - window.frame.height / 2))
        }
        window.makeKeyAndOrderFront(nil)
        previewWindow = window
    }
}
