import AppKit
import SwiftUI

/// One native title for the status item and its Settings preview.
@MainActor
enum MenuBarMarks {
    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)

    static func title(_ readings: [MenuBarQuotaReading]) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let text = [NSAttributedString.Key.font: font, .foregroundColor: NSColor.labelColor]
        let divider = [NSAttributedString.Key.font: font, .foregroundColor: NSColor.tertiaryLabelColor]
        for reading in readings {
            if result.length > 0 {
                result.append(NSAttributedString(string: "  ·  ", attributes: divider))
            } else {
                result.append(NSAttributedString(string: " ", attributes: text))
            }
            let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
                .applying(.init(paletteColors: [.labelColor]))
            if let icon = NSImage(systemSymbolName: symbol(for: reading.provider), accessibilityDescription: nil)?
                .withSymbolConfiguration(config) {
                let attachment = NSTextAttachment()
                attachment.attachmentCell = NSTextAttachmentCell(imageCell: icon)
                result.append(NSAttributedString(attachment: attachment))
                result.append(NSAttributedString(string: " ", attributes: text))
            } else {
                let token = reading.provider.forecastProvider?.shortToken ?? "Ag"
                result.append(NSAttributedString(string: "\(token) ", attributes: text))
            }
            result.append(NSAttributedString(string: reading.value, attributes: text))
        }
        return result
    }

    static func accessibilityLabel(_ readings: [MenuBarQuotaReading], showRemaining: Bool) -> String {
        let unit = showRemaining ? "left" : "used"
        return readings.map { "\($0.provider.name) \($0.value) \(unit)" }.joined(separator: ", ")
    }

    private static func symbol(for provider: DisplayProvider) -> String {
        switch provider {
        case .codex: return "terminal"
        case .claude: return "sun.max"
        case .grok: return "circle.slash"
        case .copilot: return "chevron.left.forwardslash.chevron.right"
        case .antigravity: return "sparkle"
        }
    }
}

struct MenuBarMarkTitle: NSViewRepresentable {
    let readings: [MenuBarQuotaReading]

    func makeNSView(context: Context) -> NSTextField {
        let label = NSTextField(labelWithAttributedString: MenuBarMarks.title(readings))
        label.maximumNumberOfLines = 1
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        return label
    }

    func updateNSView(_ label: NSTextField, context: Context) {
        label.appearance = NSAppearance(named: context.environment.colorScheme == .dark ? .darkAqua : .aqua)
        label.attributedStringValue = MenuBarMarks.title(readings)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextField, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }
}
