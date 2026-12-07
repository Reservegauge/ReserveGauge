import AppKit
import CoreText
import SwiftUI

/// One native title for the status item and its Settings preview.
@MainActor
enum MenuBarMarks {
    static let stackedColumnWidth: CGFloat = 26
    nonisolated static let stackedAlignmentOffset: CGFloat = -1.5
    static let stackedLogoCenterOffset = (stackedHeight - stackedLogoSize) / 2
    private static let stackedNumberBaselineOffset: CGFloat = -10.25
    private static let stackedHeight: CGFloat = 24
    nonisolated static let inlineLogoSize: CGFloat = 12
    static let stackedLogoSize: CGFloat = 15
    private static let providerAttribute = NSAttributedString.Key("ReserveGaugeProvider")
    private static let inlineLogoSpacer = NSImage(size: NSSize(width: inlineLogoSize, height: inlineLogoSize))
    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    private static let stackedNumberFont = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium)
    private static let brandImages: [DisplayProvider: NSImage] = {
        let resources = Bundle.main.url(forResource: "ReserveGauge_ReserveGauge", withExtension: "bundle")
            .flatMap(Bundle.init(url:))
        return DisplayProvider.allCases.reduce(into: [:]) { images, provider in
            guard provider != .copilot else { return }
            let url = [Bundle.main, resources].compactMap { $0 }.lazy
                .compactMap { $0.url(forResource: provider.rawValue, withExtension: "pdf", subdirectory: "ProviderMarks") }
                .first
                ?? Bundle.module.url(forResource: provider.rawValue, withExtension: "pdf", subdirectory: "ProviderMarks")
            if let url, let image = NSImage(contentsOf: url) {
                images[provider] = NSImage(size: NSSize(width: 11, height: 11), flipped: false) { bounds in
                    image.draw(in: bounds)
                    NSColor.labelColor.setFill()
                    bounds.fill(using: .sourceAtop)
                    return true
                }
            }
        }
    }()

    static func title(_ readings: [MenuBarQuotaReading], stacked: Bool = false,
                      working: Set<DisplayProvider> = [], layered: Set<DisplayProvider> = []) -> NSAttributedString {
        if stacked {
            guard !readings.isEmpty else { return NSAttributedString() }
            let attachment = NSTextAttachment()
            attachment.attachmentCell = StackAttachmentCell(imageCell: stackedImage(readings, working: working, layered: layered))
            return NSAttributedString(attachment: attachment)
        }
        let result = NSMutableAttributedString()
        let text = [NSAttributedString.Key.font: font, .foregroundColor: NSColor.labelColor]
        let divider = [NSAttributedString.Key.font: font, .foregroundColor: NSColor.tertiaryLabelColor]
        for reading in readings {
            if result.length > 0 {
                result.append(NSAttributedString(string: "  ·  ", attributes: divider))
            }
            if let icon = logo(for: reading.provider) {
                let attachment = NSTextAttachment()
                attachment.attachmentCell = NSTextAttachmentCell(imageCell: layered.contains(reading.provider) ? inlineLogoSpacer : icon)
                let mark = NSMutableAttributedString(attachment: attachment)
                if layered.contains(reading.provider) {
                    mark.addAttribute(providerAttribute, value: reading.provider.rawValue, range: NSRange(location: 0, length: mark.length))
                }
                result.append(mark)
                result.append(NSAttributedString(string: " ", attributes: text))
            } else {
                let token = reading.provider.forecastProvider?.shortToken ?? "Ag"
                result.append(NSAttributedString(string: "\(token) ", attributes: text))
            }
            result.append(NSAttributedString(string: reading.value, attributes: text))
        }
        return result
    }

    static func inlineLogoCentres(in title: NSAttributedString) -> [(DisplayProvider, CGFloat)] {
        var centres: [(DisplayProvider, CGFloat)] = []
        title.enumerateAttribute(providerAttribute, in: NSRange(location: 0, length: title.length)) { value, range, _ in
            guard let key = value as? String, let provider = DisplayProvider(rawValue: key) else { return }
            let leading = title.attributedSubstring(from: NSRange(location: 0, length: range.location)).size().width
            centres.append((provider, leading + inlineLogoSize / 2))
        }
        return centres
    }

    private static func stackedImage(_ readings: [MenuBarQuotaReading], working: Set<DisplayProvider>,
                                     layered: Set<DisplayProvider>) -> NSImage {
        let columnWidth = stackedColumnWidth
        let size = NSSize(width: columnWidth * CGFloat(readings.count), height: stackedHeight)
        let columns = readings.map { (icon: logo(for: $0.provider), reading: $0) }
        let image = NSImage(size: size, flipped: false) { _ in
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium),
                .foregroundColor: NSColor.labelColor
            ]
            var numberAttributes = attributes
            numberAttributes[.font] = stackedNumberFont
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            for (index, column) in columns.enumerated() {
                let center = (CGFloat(index) + 0.5) * columnWidth
                let value = String(column.reading.value.dropLast(column.reading.value.hasSuffix("%") ? 1 : 0))
                let figure = NSAttributedString(string: value, attributes: numberAttributes)
                let line = CTLineCreateWithAttributedString(figure)
                let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                context.textMatrix = .identity
                context.textPosition = CGPoint(x: center - ink.midX,
                                               y: size.height / 2 + stackedNumberBaselineOffset)
                CTLineDraw(line, context)

                if let icon = column.icon {
                    guard !layered.contains(column.reading.provider) else { continue }
                    let logoRadius = stackedLogoSize / 2
                    let frame = NSRect(x: center - logoRadius, y: size.height / 2 + stackedLogoCenterOffset - logoRadius,
                                       width: stackedLogoSize, height: stackedLogoSize)
                    drawStackedLogo(icon, provider: column.reading.provider, in: frame,
                                    working: working.contains(column.reading.provider))
                } else {
                    let token = column.reading.provider.forecastProvider?.shortToken ?? "Ag"
                    let label = NSAttributedString(string: token, attributes: attributes)
                    label.draw(at: NSPoint(x: center - label.size().width / 2, y: 10))
                }
            }
            return true
        }
        image.cacheMode = .never
        return image
    }

    static func logo(for provider: DisplayProvider) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            .applying(.init(paletteColors: [.labelColor]))
        return brandImages[provider]
            ?? NSImage(systemSymbolName: symbol(for: provider), accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
    }

    private static func drawStackedLogo(_ icon: NSImage, provider: DisplayProvider,
                                        in frame: NSRect, working: Bool) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let dark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let neutral: NSColor = dark ? .white : NSColor(white: 0.10, alpha: 1)
        let tint = working ? activeColour(for: provider, dark: dark) : neutral

        context.beginTransparencyLayer(auxiliaryInfo: nil)
        icon.draw(in: frame)
        if working && provider == .antigravity {
            let colours = [
                NSColor(srgbRed: 0.26, green: 0.52, blue: 0.96, alpha: 1),
                NSColor(srgbRed: 0.61, green: 0.45, blue: 0.80, alpha: 1),
                NSColor(srgbRed: 0.85, green: 0.40, blue: 0.44, alpha: 1)
            ]
            context.setBlendMode(.sourceAtop)
            NSGradient(colors: colours)?.draw(in: frame, angle: 45)
        } else {
            tint.setFill()
            frame.fill(using: .sourceAtop)
        }
        context.endTransparencyLayer()
    }

    static func logoMask(for provider: DisplayProvider, size: CGFloat) -> CGImage? {
        guard let icon = logo(for: provider) else { return nil }
        let pixels = Int(size * 2)
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: 2, y: 2)
        icon.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
        return bitmap.cgImage
    }

    static func activeColour(for provider: DisplayProvider, dark: Bool) -> NSColor {
        switch provider {
        case .codex:
            return dark ? NSColor(srgbRed: 0.34, green: 0.75, blue: 1, alpha: 1)
                : NSColor(srgbRed: 0.20, green: 0.42, blue: 0.74, alpha: 1)
        case .claude:
            return dark ? NSColor(srgbRed: 1, green: 0.62, blue: 0.47, alpha: 1)
                : NSColor(srgbRed: 0.64, green: 0.25, blue: 0.14, alpha: 1)
        case .antigravity:
            return NSColor(srgbRed: 0.61, green: 0.45, blue: 0.80, alpha: 1)
        case .grok, .copilot:
            return dark ? NSColor(white: 0.79, alpha: 1) : NSColor(white: 0.23, alpha: 1)
        }
    }

    static func accessibilityLabel(_ readings: [MenuBarQuotaReading], showRemaining: Bool,
                                   working: Set<DisplayProvider> = []) -> String {
        let unit = showRemaining ? "left" : "used"
        return readings.map {
            let activity = working.contains($0.provider) ? ", working" : ""
            return "\($0.provider.name) \($0.value) \(unit)\(activity)"
        }.joined(separator: ", ")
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

private final class StackAttachmentCell: NSTextAttachmentCell {
    override func cellBaselineOffset() -> NSPoint { NSPoint(x: 0, y: -5 + MenuBarMarks.stackedAlignmentOffset) }
}

struct MenuBarMarkTitle: NSViewRepresentable {
    let readings: [MenuBarQuotaReading]
    var stacked = false
    var working: Set<DisplayProvider> = []

    func makeNSView(context: Context) -> NSTextField {
        let label = NSTextField(labelWithAttributedString: MenuBarMarks.title(readings, stacked: stacked, working: working))
        label.maximumNumberOfLines = 1
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        return label
    }

    func updateNSView(_ label: NSTextField, context: Context) {
        label.appearance = NSAppearance(named: context.environment.colorScheme == .dark ? .darkAqua : .aqua)
        label.attributedStringValue = MenuBarMarks.title(readings, stacked: stacked, working: working)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextField, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }
}
