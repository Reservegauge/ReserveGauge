import SwiftUI

/// Dark-first design tokens. Premium, compact, minimal chrome.
enum Theme {
    // Surfaces. Translucent so the liquid-glass window shows through (cards are
    // a faint frosted layer over the blur rather than opaque panels).
    static let bg = Color(red: 0.07, green: 0.075, blue: 0.085)
    static let card = Color.white.opacity(0.07)
    static let cardElevated = Color.white.opacity(0.12)
    static let divider = Color.white.opacity(0.10)
    static let stroke = Color.white.opacity(0.09)

    // Text
    static let textPrimary = Color.white.opacity(0.95)
    static let textSecondary = Color.white.opacity(0.62)
    static let textTertiary = Color.white.opacity(0.44)

    // Status colours
    static let safe = Color(red: 0.30, green: 0.80, blue: 0.55)
    static let watch = Color(red: 0.95, green: 0.75, blue: 0.30)
    static let risky = Color(red: 0.96, green: 0.50, blue: 0.30)
    static let limited = Color(red: 0.93, green: 0.35, blue: 0.40)
    static let neutral = Color.white.opacity(0.30)
    static let accent = Color(red: 0.45, green: 0.62, blue: 1.0)

    static func quotaTint(for provider: DisplayProvider) -> Color {
        switch provider {
        case .codex: return Color(red: 97 / 255, green: 191 / 255, blue: 1)
        case .claude: return Color(red: 246 / 255, green: 161 / 255, blue: 125 / 255)
        case .grok: return Color(red: 183 / 255, green: 197 / 255, blue: 215 / 255)
        case .antigravity: return Color(red: 152 / 255, green: 151 / 255, blue: 239 / 255)
        case .copilot: return neutral
        }
    }

    static func color(for status: ForecastStatus) -> Color {
        switch status {
        case .safe: return safe
        case .watch: return watch
        case .risky: return risky
        case .limitLikely: return risky
        case .limited: return limited
        case .noData, .unknown: return neutral
        }
    }

    static func color(for verdict: PaceResult.Verdict) -> Color {
        switch verdict {
        case .underPace: return safe
        case .onPace: return accent
        case .overPace: return watch
        case .noData: return neutral
        }
    }

    // Metrics
    static let cardCorner: CGFloat = 12
    static let popoverWidth: CGFloat = 460
    /// Fixed popover height so the NSHostingController doesn't re-measure the
    /// content's fitting size on every state change (the main source of tap lag).
    /// `--capture-height N` overrides it for full-content marketing screenshots.
    static let popoverHeight: CGFloat = {
        if let i = CommandLine.arguments.firstIndex(of: "--capture-height"),
           CommandLine.arguments.count > i + 1,
           let v = Double(CommandLine.arguments[i + 1]) { return CGFloat(v) }
        return 720
    }()
}

extension Font {
    /// Monospaced numerals for percentages and countdowns.
    static func monoNumber(_ size: CGFloat, weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .rounded).monospacedDigit()
    }
}

/// A rounded card container with subtle stroke.
struct Card<Content: View>: View {
    var padding: CGFloat = 12
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassSurface(cornerRadius: Theme.cardCorner)
    }
}

struct ProviderReadingLabel: View {
    let freshness: String
    let source: String

    var body: some View {
        Text(freshness == source ? freshness : "\(freshness) · \(source)")
            .font(.system(size: 9.5))
            .foregroundStyle(freshness == "live" ? Theme.safe : Theme.textTertiary)
    }
}

/// Compact text status, tinted with the same colour as its forecast or connection.
struct StatusPill: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .foregroundStyle(color)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
    }
}

extension ForecastStatus {
    var pill: StatusPill { StatusPill(text: pillLabel, color: Theme.color(for: self)) }
}
