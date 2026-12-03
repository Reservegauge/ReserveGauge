import AppKit
import SwiftUI

/// The expanded dashboard uses the same masked activity mark as the menu bar.
struct ProviderActivityMark: NSViewRepresentable {
    let provider: DisplayProvider
    let working: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> MarkView { MarkView() }

    func updateNSView(_ view: MarkView, context: Context) {
        view.provider = provider
        view.working = working
        view.animated = working && !reduceMotion
        view.refresh()
    }

    final class MarkView: NSView {
        private let tide = MenuBarLogoTide()
        var provider: DisplayProvider?
        var working = false
        var animated = false

        override func layout() {
            super.layout()
            refresh()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            refresh()
        }

        func refresh() {
            guard let provider, bounds.width > 0, bounds.height > 0 else { return }
            tide.update(in: self, positions: [(provider, CGPoint(x: bounds.midX, y: bounds.midY))],
                        working: working ? [provider] : [], animated: animated ? [provider] : [])
        }
    }
}

/// A provider identity mark for static titles. Activity belongs to the separate activity view.
struct ProviderCardMark: View {
    let provider: DisplayProvider

    var body: some View {
        if let logo = MenuBarMarks.logo(for: provider) {
            Image(nsImage: logo)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 14, height: 14)
                .foregroundStyle(Theme.quotaTint(for: provider))
                .accessibilityHidden(true)
        }
    }
}
