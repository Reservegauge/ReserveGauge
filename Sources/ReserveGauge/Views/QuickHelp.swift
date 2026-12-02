import SwiftUI

/// A fast, native-looking hover tooltip. Unlike SwiftUI's `.help()` (which uses
/// the system tooltip's long, fiddly delay), this shows a small dark bubble
/// after a short hover and hides the moment the pointer leaves.
private struct QuickHelp: ViewModifier {
    let text: String
    /// Horizontal offset from the anchor's leading edge, so the bubble can sit
    /// beside the row content (e.g. just past the name) rather than over it.
    var xOffset: CGFloat = 0
    @State private var show = false
    @State private var pending: DispatchWorkItem?

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .leading) {
                if show {
                    Text(text)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Theme.textPrimary)
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(.ultraThinMaterial)
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(Color.white.opacity(0.18), lineWidth: 0.5))
                                .shadow(color: .black.opacity(0.28), radius: 7, y: 2)
                        )
                        .fixedSize()
                        .offset(x: xOffset)   // beside the name, vertically centred
                        .transition(.opacity)
                        .allowsHitTesting(false)
                        .zIndex(1)
                }
            }
            .onHover { inside in
                pending?.cancel()
                if inside {
                    let work = DispatchWorkItem {
                        withAnimation(.easeOut(duration: 0.12)) { show = true }
                    }
                    pending = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
                } else {
                    withAnimation(.easeOut(duration: 0.1)) { show = false }
                }
            }
    }
}

extension View {
    /// Fast hover tooltip (a clean dark bubble), replacing the sluggish `.help()`.
    func quickHelp(_ text: String, xOffset: CGFloat = 0) -> some View { modifier(QuickHelp(text: text, xOffset: xOffset)) }
}
