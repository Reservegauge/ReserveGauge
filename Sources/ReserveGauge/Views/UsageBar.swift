import SwiftUI

/// Usage bar that tells the consumption story in one continuous track. With a
/// `projected` value (in the same meter coordinate as `used`) it splits into
/// three contiguous zones, left → right:
///   • solid vivid  — the level that's *stable* (survives to reset)
///   • frosted glass — the slice that will *change* between now and reset
///   • dark track    — the rest of the window
/// A bright divider marks the forecast level. Without `projected` it's just a
/// solid fill.
struct UsageBar: View {
    var used: Double            // 0...100 (clamped for display)
    var projected: Double?      // projected meter value at reset (same coord as `used`)
    var idealMarker: Double?    // optional pace marker (0...100)
    var color: Color
    var height: CGFloat = 9
    var roundedFill = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: Double = 0   // animates from 0 → used (and on change)

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let cx: (Double) -> CGFloat = { w * CGFloat(min(100, max(0, $0)) / 100) }
            // The stable level (drawn solid) and the change region (drawn glass).
            let stable = projected.map { min(shown, $0) } ?? shown
            let changeHi = projected.map { max(shown, $0) }
            let useRoundedFill = roundedFill && projected == nil
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.08))

                if useRoundedFill {
                    Capsule()
                        .fill(LinearGradient(colors: [color.opacity(0.94), color.opacity(0.68)],
                                             startPoint: .top, endPoint: .bottom))
                        .frame(width: cx(stable))
                } else {
                    // The forecast segments meet at square edges.
                    Rectangle()
                        .fill(LinearGradient(colors: [color.opacity(0.85), color],
                                             startPoint: .leading, endPoint: .trailing))
                        .frame(width: cx(stable))
                        .shadow(color: color.opacity(0.5), radius: 3, y: 0)
                }

                // "Forecast to use" — frosted liquid glass, tinted to the same hue
                // so it reads as the same resource, just provisional. Square edges
                // so it abuts the solid fill as one continuous bar.
                if let changeHi, changeHi - stable > 0.4 {
                    Rectangle()
                        .fill(.ultraThinMaterial)
                        .overlay(Rectangle().fill(color.opacity(0.20)))
                        .overlay(Rectangle().fill(LinearGradient(
                            colors: [.white.opacity(0.30), .white.opacity(0.04)],
                            startPoint: .top, endPoint: .bottom)))
                        .frame(width: max(0, cx(changeHi) - cx(stable)))
                        .offset(x: cx(stable))
                }

                // Forecast-level divider (boundary between stable and to-use).
                if let projected {
                    Rectangle()
                        .fill(.white.opacity(0.9))
                        .frame(width: 1.5)
                        .offset(x: cx(projected) - 0.75)
                }

                if useRoundedFill {
                    Capsule().strokeBorder(.white.opacity(0.10), lineWidth: 1)
                }

                // Ideal pace marker.
                if let idealMarker {
                    Rectangle()
                        .fill(Color.white.opacity(0.45))
                        .frame(width: 1.5)
                        .offset(x: cx(idealMarker))
                }
            }
        }
        .frame(height: height)
        .clipShape(Capsule())
        .onAppear {
            withAnimation(reduceMotion ? nil : .spring(response: 0.7, dampingFraction: 0.82)) { shown = used }
        }
        .onChange(of: used) { new in
            withAnimation(reduceMotion ? nil : .spring(response: 0.55, dampingFraction: 0.82)) { shown = new }
        }
    }
}
