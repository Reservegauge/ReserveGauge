import AppKit
import SwiftUI

struct HeaderView: View {
    var onSettings: () -> Void
    var onRefresh: () -> Void

    private static let appMark = Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
        .flatMap(NSImage.init(contentsOf:))

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            HStack(spacing: 9) {
                if let mark = Self.appMark {
                    Image(nsImage: mark)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 26, height: 26)
                        .accessibilityHidden(true)
                }
                Text("ReserveGauge")
                    .font(.system(size: 16, weight: .semibold))
                    .tracking(-0.24)
                    .foregroundStyle(Theme.textPrimary)
                    .accessibilityAddTraits(.isHeader)
            }

            Spacer()
            // No global status pill here — each provider card shows its own.
            // One container so the chips share a liquid sampling space and
            // their glass blends when they sit close together.
            if #available(macOS 26.0, *) {
                GlassEffectContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        GlassIconButton(systemName: "arrow.clockwise", help: "Refresh", action: onRefresh)
                        GlassIconButton(systemName: "slider.horizontal.3", help: "Settings", action: onSettings)
                    }
                }
            } else {
                GlassIconButton(systemName: "arrow.clockwise", help: "Refresh", action: onRefresh)
                GlassIconButton(systemName: "slider.horizontal.3", help: "Settings", action: onSettings)
            }
        }
    }
}

/// A premium glass icon button: a REAL chip of interactive Liquid Glass (it
/// lenses the backdrop and reacts to the pointer), lifting slightly on hover
/// and pressing with a spring. The app's standard interactive control.
struct GlassIconButton: View {
    let systemName: String
    var help: String = ""
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(hover ? Theme.textPrimary : Theme.textSecondary)
                .frame(width: 28, height: 28)
                .glassSurface(cornerRadius: 8, interactive: true)
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        LinearGradient(colors: [.white.opacity(hover ? 0.45 : 0.2), .white.opacity(0.06)],
                                       startPoint: .top, endPoint: .bottom),
                        lineWidth: 0.6))
                .scaleEffect(hover ? 1.02 : 1)
                .shadow(color: .black.opacity(hover ? 0.12 : 0), radius: 5, y: 2)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle(pressedScale: 0.96))
        .onHover { h in withAnimation(.spring(response: 0.25, dampingFraction: 0.75)) { hover = h } }
        .help(help)
    }
}

/// Subtle square icon button (used where a ButtonStyle is needed, e.g. back).
struct IconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        IconButtonBody(configuration: configuration)
    }

    /// Nested view so we can track hover state (a ButtonStyle can't hold @State).
    private struct IconButtonBody: View {
        let configuration: Configuration
        @State private var hovering = false

        var body: some View {
            let s = RoundedRectangle(cornerRadius: 8, style: .continuous)
            return configuration.label
                .foregroundStyle(hovering ? Theme.textPrimary : Theme.textSecondary)
                .frame(width: 28, height: 28)
                .background {
                    s.fill(Color.white.opacity(hovering ? 0.14 : 0.06))
                        .overlay(s.strokeBorder(.white.opacity(0.12), lineWidth: 0.75))
                }
                .scaleEffect(configuration.isPressed ? 0.96 : 1)
                .animation(.spring(response: 0.16, dampingFraction: 0.72), value: configuration.isPressed)
                .animation(.easeOut(duration: 0.12), value: hovering)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}
