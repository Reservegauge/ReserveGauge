import Foundation

/// Last successful Copilot allowance observation, separate from usage history.
/// Transport/auth failures never replace it. A later gauge clears a no-quota state.
final class CopilotQuotaStateStore {
    struct Observation: Codable, Equatable {
        var observedAt: Date
        var unavailableReason: String?
    }

    private let url: URL

    init(url: URL = LocalFileStore.baseDirectory.appendingPathComponent("copilot-quota-state.json")) {
        self.url = url
    }

    func load() -> Observation? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Observation.self, from: data)
    }

    func save(_ observation: Observation) {
        do {
            let data = try JSONEncoder().encode(observation)
            try data.write(to: url, options: .atomic)
        } catch {
            AppLogger.shared.error("Could not save Copilot allowance state; usage history preserved.")
        }
    }
}
