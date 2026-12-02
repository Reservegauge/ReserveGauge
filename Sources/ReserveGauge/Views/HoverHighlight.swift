import SwiftUI

/// Subtle hover feedback for custom buttons, matching how native macOS controls
/// brighten under the pointer. A faint fill fades in on hover, clipped to the
/// button's own corner radius so it lines up with the background. Arrow cursor
/// stays (native buttons don't switch to a pointing hand).
private struct HoverHighlight: ViewModifier {
    var cornerRadius: CGFloat
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color.white.opacity(hovering ? 0.12 : 0))
                    .allowsHitTesting(false)
            )
            .animation(.easeOut(duration: 0.12), value: hovering)
            .onHover { hovering = $0 }
    }
}

extension View {
    /// Add native-feeling hover brightening. Pass the button's corner radius so
    /// the highlight matches its shape (use a large value for capsules).
    func hoverHighlight(cornerRadius: CGFloat = 9) -> some View {
        modifier(HoverHighlight(cornerRadius: cornerRadius))
    }
}
