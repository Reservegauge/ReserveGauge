import SwiftUI

extension View {
    /// Keep light text/glyphs legible when the panel is near-clear glass over any
    /// wallpaper. Invisible on dark backdrops, a faint outline on bright ones.
    func legibleOnGlass() -> some View {
        // A tight dark halo that reads as an outline: invisible feel on dark
        // backdrops, but enough contrast to keep white text readable on bright
        // ones. Layered so it works on almost any wallpaper.
        shadow(color: .black.opacity(0.5), radius: 2, x: 0, y: 0)
            .shadow(color: .black.opacity(0.35), radius: 5, x: 0, y: 1)
    }
}

/// macOS 26 Liquid Glass with a whisper of dark tint for legibility.
/// `tintStrength` scales the tint: 0.5 suits large tinted panels (banners),
/// ~0.85 keeps small status elements vividly coloured through the glass.
@available(macOS 26.0, *)
private func liquidGlass(tint: Color?, interactive: Bool, tintStrength: Double = 0.5) -> Glass {
    var g: Glass = .regular
    g = g.tint((tint ?? .black).opacity(tint == nil ? 0.1 : tintStrength))
    if interactive { g = g.interactive() }
    return g
}

extension View {
    /// A pill/card surface — real Liquid Glass on macOS 26 (refracts the backdrop
    /// at its edges), frosted-material fallback otherwise.
    @ViewBuilder
    func glassSurface(cornerRadius: CGFloat = Theme.cardCorner,
                      tint: Color? = nil,
                      interactive: Bool = false,
                      tintStrength: Double = 0.5) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *) {
            self.glassEffect(liquidGlass(tint: tint, interactive: interactive, tintStrength: tintStrength), in: shape)
        } else {
            self.frostedFallback(shape: shape, tint: tint)
        }
    }

    @ViewBuilder
    func glassCapsule(tint: Color? = nil, interactive: Bool = false,
                      tintStrength: Double = 0.5) -> some View {
        let shape = Capsule(style: .continuous)
        if #available(macOS 26.0, *) {
            self.glassEffect(liquidGlass(tint: tint, interactive: interactive, tintStrength: tintStrength), in: shape)
        } else {
            self.frostedFallback(shape: shape, tint: tint)
        }
    }

    @ViewBuilder
    fileprivate func frostedFallback<S: InsettableShape>(shape: S, tint: Color?) -> some View {
        if let tint {
            self.background(tint.opacity(0.18), in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75))
        } else {
            self.background {
                shape.fill(.regularMaterial)
                    .overlay(shape.fill(Color.white.opacity(0.07)))
                    .overlay(shape.fill(LinearGradient(colors: [.white.opacity(0.12), .clear],
                                                       startPoint: .top, endPoint: .center)))
            }
            .overlay(shape.strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75))
        }
    }
}

/// The sliding selection puck shared by the app's segmented controls (basis
/// picker, provider tabs). On macOS 26 it is a REAL pane of accent-tinted,
/// interactive Liquid Glass — it lenses the backdrop and reacts to the pointer
/// — with a specular rim so the top edge catches light. Painted fallback keeps
/// the same silhouette on older systems.
struct GlassSelectionPill: View {
    var cornerRadius: CGFloat = 8
    var tint: Color = Theme.accent

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        Group {
            if #available(macOS 26.0, *) {
                Color.clear
                    .glassSurface(cornerRadius: cornerRadius, tint: tint,
                                  interactive: true, tintStrength: 0.45)
                    // macOS 26 Liquid Glass desaturates a tinted glassEffect to near-grey
                    // (same issue as the status pills), so wash the tint back over it
                    // to match the accent blue used by the daily-usage charts.
                    .overlay(shape.fill(tint.opacity(0.24)))
            } else {
                shape.fill(tint.opacity(0.24))
                    .overlay(shape.fill(LinearGradient(
                        colors: [.white.opacity(0.35), .white.opacity(0)],
                        startPoint: .top, endPoint: .center)))
            }
        }
        // Specular rim: bright where light hits the top edge, fading out below.
        .overlay(shape.strokeBorder(
            LinearGradient(colors: [.white.opacity(0.30), .white.opacity(0.10)],
                           startPoint: .top, endPoint: .bottom),
            lineWidth: 0.75))
        // Soft local glow so the selected segment reads as lit, not painted.
        .shadow(color: tint.opacity(0.12), radius: 3, x: 0, y: 1)
    }
}
