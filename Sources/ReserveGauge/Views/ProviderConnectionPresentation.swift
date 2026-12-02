import Foundation

/// Connection-list wording, separate from credential probes and provider lifecycle.
struct ProviderConnectionPresentation {
    var text: String
    var isSuccess: Bool

    static func resolve(provider: Provider, connection: ProviderConnection?,
                        health: ProviderHealth?, snapshots: [UsageSnapshot],
                        demoMode: Bool, unavailableQuotaReason: String? = nil) -> Self {
        if demoMode { return Self(text: "Sample data", isSuccess: false) }
        guard provider == .codex else {
            if connection?.connected == false {
                return Self(text: connection!.hint, isSuccess: false)
            }
            let hasReading = snapshots.contains { $0.provider == provider && $0.source != "demo" }
            if health?.state == .error || health?.state == .unavailable {
                let detail = health?.lastError ?? health?.detail ?? "Check sign-in"
                return Self(text: hasReading ? "Limits unavailable · last reading retained" : detail,
                            isSuccess: false)
            }
            if let unavailableQuotaReason {
                return Self(text: unavailableQuotaReason, isSuccess: health?.lastUpdate != nil)
            }
            if health?.state == .connected, health?.lastUpdate != nil, hasReading {
                return Self(text: "Quota reading received", isSuccess: true)
            }
            // An installed Claude bridge is a working local connection while it
            // waits for a response. Do not call it a live quota reading yet.
            if provider == .claude, connection?.connected == true {
                return Self(text: "Claude connected · waiting for limits", isSuccess: false)
            }
            return Self(text: connection == nil ? "Checking…" : "Signed in · waiting for limits",
                        isSuccess: false)
        }
        let hasReading = snapshots.contains {
            $0.provider == .codex && $0.source == "codex.app-server"
        }
        if health?.state == .error || health?.state == .unavailable {
            let text = connection?.connected == false ? connection!.hint
                : (hasReading ? "Limits unavailable · last reading retained" : "Limits unavailable · check Codex")
            return Self(text: text, isSuccess: false)
        }
        if hasReading, health?.state == .connected, health?.lastUpdate != nil {
            return Self(text: "Quota reading received", isSuccess: true)
        }
        guard let connection else { return Self(text: "Checking…", isSuccess: false) }
        return Self(text: connection.connected ? "Codex CLI found · waiting for limits" : connection.hint,
                    isSuccess: false)
    }
}
