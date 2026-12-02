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

/// Small pill status indicator.
struct StatusPill: View {
    var text: String
    var color: Color
    var filled: Bool = false
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text)
                .font(.system(size: 11, weight: .semibold))
                .contentTransition(.numericText())
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 3)
        // Paint the status colour directly. macOS 26 Liquid Glass desaturates a
        // tinted glassEffect so heavily that "Safe" green read as grey, so a
        // status chip uses a translucent coloured capsule + coloured text/dot
        // where the colour actually shows.
        .background(Capsule().fill(filled ? color.opacity(0.22) : Color.white.opacity(0.08)))
        .overlay(Capsule().strokeBorder(
            filled ? color.opacity(0.5) : Color.white.opacity(0.16), lineWidth: 0.75))
        .foregroundStyle(filled ? color : Theme.textPrimary)
        .scaleEffect(pulse ? 1.02 : 1)
        .shadow(color: color.opacity(pulse ? 0.18 : 0), radius: pulse ? 3 : 0)
        .onChange(of: text) { _ in
            withAnimation(.spring(response: 0.28, dampingFraction: 0.5)) { pulse = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.34) {
                withAnimation(.spring(response: 0.45, dampingFraction: 0.7)) { pulse = false }
            }
        }
    }
}

extension ForecastStatus {
    var pill: StatusPill { StatusPill(text: pillLabel, color: Theme.color(for: self), filled: true) }
}
