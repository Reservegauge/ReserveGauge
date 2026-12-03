import SwiftUI

/// Segmented basis picker (30m / 1h / 3h / 6h / Start / Smart) with a
/// liquid-glass selection pill that springs between segments, hover highlight
/// and a tactile press. Leans into the glass theme for a premium feel.
struct ForecastControlView: View {
    @EnvironmentObject var state: AppState
    @Namespace private var ns
    @State private var hovered: ForecastBasis?

    var body: some View {
        HStack(spacing: 2) {
            ForEach(ForecastBasis.allCases) { basis in
                segment(basis)
            }
        }
        .padding(3)
        .glassSurface(cornerRadius: 12)
    }

    @ViewBuilder
    private func segment(_ basis: ForecastBasis) -> some View {
        let selected = state.settings.forecastBasis == basis
        let isHover = hovered == basis
        Button {
            withAnimation(.spring(response: 0.22, dampingFraction: 0.8)) {
                state.setBasis(basis)
            }
        } label: {
            Text(basis.shortLabel)
                .font(.system(size: 11, weight: .semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .foregroundStyle(selected || isHover ? Theme.textPrimary : Theme.textSecondary)
                .background {
                    if selected {
                        GlassSelectionPill().matchedGeometryEffect(id: "selection", in: ns)
                    } else if isHover {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.white.opacity(0.07))
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .help(basis.detail)
        .accessibilityHint(basis.detail)
        .onHover { inside in
            withAnimation(.easeOut(duration: 0.1)) {
                if inside { hovered = basis } else if hovered == basis { hovered = nil }
            }
        }
    }

}

/// A tactile button: presses scale down with a quick spring. Reusable across
/// the app's interactive controls for a consistent premium feel.
struct PressableButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.96
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())   // whole button area is tappable, not just the text
            .scaleEffect(configuration.isPressed ? pressedScale : 1)
            .animation(.spring(response: 0.16, dampingFraction: 0.72), value: configuration.isPressed)
    }
}
