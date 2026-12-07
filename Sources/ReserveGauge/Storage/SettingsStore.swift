import Foundation

/// Loads/saves AppSettings as pretty JSON. Local-only.
final class SettingsStore {
    private let url: URL
    private let writer = DispatchQueue(label: "reservegauge.settings", qos: .utility)
    // Accessed only on writer, including during termination.
    private var delayedWrite: DispatchWorkItem?
    private var pending: AppSettings?

    init(url: URL = LocalFileStore.settingsURL) {
        self.url = url
        LocalFileStore.ensureDirectories()
    }

    func load() -> AppSettings {
        guard let data = try? Data(contentsOf: url) else { return .default }
        let decoder = JSONDecoder()
        guard let settings = try? decoder.decode(AppSettings.self, from: data) else {
            AppLogger.shared.warn("Settings decode failed; using defaults")
            return .default
        }
        return settings
    }

    func scheduleSave(_ settings: AppSettings) {
        writer.async { [self] in
            self.delayedWrite?.cancel()
            self.pending = settings
            self.scheduleWrite(after: 0.5, retryOnFailure: true)
        }
    }

    /// Drain any in-flight write and report whether the latest edit reached disk.
    @discardableResult
    func flushPending() -> Bool {
        writer.sync {
            delayedWrite?.cancel()
            return writePending()
        }
    }

    private func scheduleWrite(after delay: TimeInterval, retryOnFailure: Bool) {
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if !self.writePending() && retryOnFailure {
                self.scheduleWrite(after: 2, retryOnFailure: false)
            }
        }
        delayedWrite = item
        writer.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func writePending() -> Bool {
        delayedWrite = nil
        guard let settings = pending else { return true }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try encoder.encode(settings).write(to: url, options: .atomic)
            pending = nil
            return true
        } catch {
            AppLogger.shared.warn("Could not save ReserveGauge settings. Pending edits were retained.")
            return false
        }
    }
}
