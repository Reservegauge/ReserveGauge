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
            let item = DispatchWorkItem { [weak self] in self?.writePending() }
            self.delayedWrite = item
            self.writer.asyncAfter(deadline: .now() + 0.5, execute: item)
        }
    }

    /// Drain any in-flight write, then persist the latest edit before Quit returns.
    func flushPending() {
        writer.sync {
            delayedWrite?.cancel()
            writePending()
        }
    }

    private func writePending() {
        delayedWrite = nil
        guard let settings = pending else { return }
        pending = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(settings) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
