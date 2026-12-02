import SwiftUI

/// A vertical ScrollView that hides the system scroller and overlays a thin,
/// liquid-glass, gauge-coloured scroll indicator (matches the website).
struct GlassScroll<Content: View>: View {
    @ViewBuilder var content: Content

    @State private var offset: CGFloat = 0      // distance scrolled from top
    @State private var contentH: CGFloat = 0    // total content height
    @State private var viewportH: CGFloat = 0   // visible height
    @State private var active = false           // shown while scrolling / hovering
    @State private var hovering = false
    @State private var fadeID = 0

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            content
                .background(GeometryReader { inner in
                    Color.clear.preference(
                        key: GlassScrollContentKey.self,
                        value: GlassScrollMetrics(offset: -inner.frame(in: .named("glassScroll")).minY,
                                       height: inner.size.height))
                })
                // Enables click-and-drag scrolling (see DragScrollInstaller).
                .background(DragScrollInstaller().frame(width: 0, height: 0))
        }
        .coordinateSpace(name: "glassScroll")
        .background(GeometryReader { g in
            Color.clear.preference(key: GlassScrollViewportKey.self, value: g.size.height)
        })
        .onPreferenceChange(GlassScrollContentKey.self) { m in
            offset = m.offset; contentH = m.height; ping()
        }
        .onPreferenceChange(GlassScrollViewportKey.self) { viewportH = $0 }
        .overlay(alignment: .topTrailing) { indicator }
        .onAppear { ping() }   // flash the indicator on open, then fade
    }

    @ViewBuilder private var indicator: some View {
        let scrollable = max(0, contentH - viewportH)
        if scrollable > 1, viewportH > 0 {
            let thumbH = max(30, viewportH * (viewportH / contentH))
            let frac = min(1, max(0, offset / scrollable))
            let travel = max(0, viewportH - thumbH - 6)   // 3pt inset top+bottom
            Color.clear
                .frame(width: hovering ? 9 : 7, height: thumbH)
                .glassCapsule(interactive: hovering)        // clear macOS Liquid Glass
                .overlay(                                   // crisp glass rim + top sheen
                    Capsule().strokeBorder(
                        LinearGradient(colors: [.white.opacity(0.75), .white.opacity(0.15)],
                                       startPoint: .top, endPoint: .bottom),
                        lineWidth: 0.6))
                .shadow(color: .black.opacity(active ? 0.18 : 0), radius: 4)
                .padding(.trailing, 3)
                .offset(y: 3 + travel * frac)
                .opacity(active || hovering ? 1 : 0)
                .animation(.easeOut(duration: 0.25), value: active)
                .animation(.spring(response: 0.28, dampingFraction: 0.9), value: hovering)
                .onHover { hovering = $0; if $0 { ping() } }
        }
    }

    /// Show the indicator, then fade it out after a short idle delay.
    private func ping() {
        active = true
        fadeID += 1
        let id = fadeID
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) {
            if id == fadeID && !hovering { active = false }
        }
    }

}

/// Installs a real AppKit pan-gesture recogniser on the NSScrollView that backs
/// the SwiftUI ScrollView, giving click-and-drag scrolling with a mouse.
///
/// SwiftUI's `.gesture(DragGesture)` does not work here: the ScrollView consumes
/// mouse-drag events before SwiftUI gestures see them. Reaching the underlying
/// NSScrollView and adding an NSPanGestureRecognizer is the reliable route, and
/// it leaves wheel/trackpad scrolling and the glass indicator untouched. The pan
/// recogniser only fires on an actual drag, so clicks on buttons still pass
/// through.
private struct DragScrollInstaller: NSViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let probe = NSView(frame: .zero)
        // The scroll view isn't in the hierarchy yet at make-time; resolve it on
        // the next runloop tick once SwiftUI has attached the backing view.
        DispatchQueue.main.async {
            guard let scrollView = probe.enclosingScrollView,
                  context.coordinator.scrollView == nil else { return }
            context.coordinator.scrollView = scrollView
            let pan = NSPanGestureRecognizer(target: context.coordinator,
                                             action: #selector(Coordinator.handlePan(_:)))
            pan.delaysPrimaryMouseButtonEvents = false   // don't swallow clicks
            scrollView.contentView.addGestureRecognizer(pan)
        }
        return probe
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    final class Coordinator: NSObject {
        weak var scrollView: NSScrollView?
        private var startOrigin: NSPoint = .zero

        @objc func handlePan(_ g: NSPanGestureRecognizer) {
            guard let sv = scrollView else { return }
            let clip = sv.contentView
            switch g.state {
            case .began:
                startOrigin = clip.bounds.origin
            case .changed:
                // The scroll view's coordinate space is flipped, so a downward
                // drag yields a positive t.y. Subtracting it makes the grabbed
                // content stick to the cursor 1:1 (like a touchscreen hand-drag).
                let t = g.translation(in: sv)
                var o = startOrigin
                o.y = startOrigin.y - t.y
                let maxY = max(0, (sv.documentView?.frame.height ?? 0) - clip.bounds.height)
                o.y = min(maxY, max(0, o.y))
                clip.scroll(to: o)
                sv.reflectScrolledClipView(clip)
            default:
                break
            }
        }
    }
}

struct GlassScrollMetrics: Equatable { var offset: CGFloat; var height: CGFloat }
struct GlassScrollContentKey: PreferenceKey {
    static var defaultValue = GlassScrollMetrics(offset: 0, height: 0)
    static func reduce(value: inout GlassScrollMetrics, nextValue: () -> GlassScrollMetrics) {
        let n = nextValue(); if n.height > 0 { value = n }
    }
}
struct GlassScrollViewportKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let n = nextValue(); if n > 0 { value = n }
    }
}
