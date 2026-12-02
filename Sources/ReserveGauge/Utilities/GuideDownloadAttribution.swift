import Foundation

/// Public distribution metadata, shared by everyone downloading a guide build.
/// Contains no download token, device identifier or provider information.
struct GuideDownloadAttribution: Equatable {
    let guide: String
    let cohort: String

    static let guides: Set<String> = [
        "codex-usage-limits", "claude-code-usage-limits", "how-to-check-claude-code-usage",
        "claude-code-weekly-limit", "claude-code-5-hour-limit", "claude-code-vs-codex-usage-limits",
        "ai-coding-usage-limit-tracker", "reservegauge-vs-custats"
    ]

    init?(guide: String, cohort: String) {
        guard Self.guides.contains(guide),
              cohort.range(of: #"^\d{1,3}\.\d{1,3}\.\d{1,3}$"#, options: .regularExpression) != nil else { return nil }
        self.guide = guide
        self.cohort = cohort
    }

    init?(metadata: [String: Any]) {
        guard let guide = metadata["RGDownloadGuide"] as? String,
              let cohort = metadata["RGDownloadCohort"] as? String else { return nil }
        self.init(guide: guide, cohort: cohort)
    }

    var metadata: [String: String] { ["RGDownloadGuide": guide, "RGDownloadCohort": cohort] }
    var firstReadPath: String { "first-local-read?guide=\(guide)&cohort=\(cohort)" }
}
