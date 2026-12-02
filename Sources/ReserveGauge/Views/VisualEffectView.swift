import SwiftUI
import AppKit

/// Bridges NSVisualEffectView so SwiftUI views can sit on a translucent,
/// blurred "liquid glass" backing that samples the desktop behind the window.
struct VisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blending: NSVisualEffectView.BlendingMode = .behindWindow
    /// < 1 weakens the frosting so the raw backdrop (desktop / window behind)
    /// shows through more, i.e. you can actually read what is behind the panel.
    var alpha: CGFloat = 1

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blending
        view.state = .active
        view.alphaValue = alpha
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blending
        view.alphaValue = alpha
    }
}

/// The ReserveGauge window backing: clear HUD glass that samples the desktop
/// behind the window, so the panel reads as a single sheet of transparent glass
/// with (almost) no background of its own. A whisper of dark scrim keeps white
/// text legible over bright wallpapers without making it feel solid.
struct GlassBackground: View {
    var body: some View {
        if CommandLine.arguments.contains("--capture"),
           !CommandLine.arguments.contains("--capture-desktop") {
            // Marketing captures: a uniform dark backdrop so the cards' glass
            // refracts one flat colour, not a busy wallpaper (which made some
            // cards read as a filmy bubble in screenshots). `--capture-desktop`
            // opts out so the real glass samples the live wallpaper.
            LinearGradient(colors: [Color(red: 0.10, green: 0.12, blue: 0.16),
                                    Color(red: 0.05, green: 0.06, blue: 0.09)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
        } else {
            // Control-Centre-style glass: the HUD material blurs the desktop behind
            // the (now non-opaque) window with no tint or specular orb of its own,
            // so the panel reads as clear glass with content sitting on top.
            VisualEffectView(material: .hudWindow, blending: .behindWindow, alpha: 0.18)
                .ignoresSafeArea()
        }
    }
}
