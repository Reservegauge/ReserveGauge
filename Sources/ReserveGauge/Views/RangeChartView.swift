import SwiftUI

/// Compact range chart drawn with Canvas (Core Graphics) rather than Swift
/// Charts — it redraws in ~1ms, so changing the basis no longer hitches.
/// Solid actual line + soft area, dotted forecast, 100% rule, reset marker,
/// and (for long windows) an ideal pace line.
struct RangeChartView: View, Equatable {
    var series: [UsageSnapshot]
    var forecast: ForecastResult?
    var pace: PaceResult?
    var showIdealPace: Bool
    var showRemaining: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func == (l: RangeChartView, r: RangeChartView) -> Bool {
        l.series == r.series && l.forecast == r.forecast
            && l.pace == r.pace && l.showIdealPace == r.showIdealPace
            && l.showRemaining == r.showRemaining
    }

    static func meterLabel(used: Double, showRemaining: Bool, allowNegative: Bool = false) -> String {
        let raw = showRemaining ? 100 - used : used
        let value = allowNegative ? raw : max(0, raw)
        return NumberFormatting.percent(value) + (showRemaining ? " left" : " used")
    }

    private var accessibleSummary: String {
        guard let forecast else { return "No readings yet" }
        var summary = "Current " + Self.meterLabel(used: forecast.currentUsedPercent, showRemaining: showRemaining)
        if let out = forecast.runOutAt { summary += ". Estimated run-out " + TimeFormatting.clockWithDay(out) }
        else if let projected = forecast.projectedUsedAtReset, forecast.projectedCurve != nil || forecast.burnRatePercentPerHour != nil {
            summary += ". At reset, approximately " + Self.meterLabel(used: projected, showRemaining: showRemaining, allowNegative: true)
        }
        return summary
    }

    private var actual: [(Date, Double)] { series.map { ($0.timestamp, $0.usedPercent) } }

    private var forecastPts: [(Date, Double)] {
        guard let f = forecast, let curve = f.projectedCurve else { return [] }
        // Draw the model's own anchors. End at the predicted exhaustion point;
        // clipping an off-scale endpoint would change the visible slope.
        guard let out = f.runOutAt else { return curve.map { ($0.date, $0.usedPercent) } }
        return curve.prefix { $0.date < out }.map { ($0.date, $0.usedPercent) } + [(out, 100)]
    }

    private var idealPts: [(Date, Double)] {
        guard showIdealPace, let f = forecast, let resetAt = f.resetAt,
              let last = series.last, let mins = last.windowDurationMins else { return [] }
        return [(resetAt.addingTimeInterval(-mins * 60), 0), (resetAt, 100)]
    }

    private var color: Color { Theme.color(for: forecast?.status ?? .safe) }

    @State private var reveal: CGFloat = 0
    @State private var hoverX: CGFloat?

    var body: some View {
        Canvas { ctx, size in
            let rightPad: CGFloat = 58, bottomPad: CGFloat = 16, topPad: CGFloat = 14
            let plot = CGRect(x: 0, y: topPad,
                              width: max(1, size.width - rightPad),
                              height: max(1, size.height - topPad - bottomPad))

            let dates = (actual + forecastPts + idealPts).map { $0.0 } + [forecast?.resetAt].compactMap { $0 }
            guard let minD = dates.min(), let maxD = dates.max(), maxD > minD else { return }
            let span = maxD.timeIntervalSince(minD)
            func x(_ d: Date) -> CGFloat { plot.minX + plot.width * CGFloat(d.timeIntervalSince(minD) / span) }
            func y(_ v: Double) -> CGFloat { plot.maxY - plot.height * CGFloat(min(110, max(0, v)) / 110) }
            func path(_ pts: [(Date, Double)]) -> Path {
                var p = Path()
                for (i, pt) in pts.enumerated() {
                    let c = CGPoint(x: x(pt.0), y: y(pt.1))
                    if i == 0 { p.move(to: c) } else { p.addLine(to: c) }
                }
                return p
            }

            // Horizontal gridlines + y labels (0 / 50 / 100%).
            for gy in [0.0, 50, 100] {
                var g = Path()
                g.move(to: CGPoint(x: plot.minX, y: y(gy)))
                g.addLine(to: CGPoint(x: plot.maxX, y: y(gy)))
                ctx.stroke(g, with: .color(Theme.divider),
                           style: StrokeStyle(lineWidth: gy == 100 ? 1 : 0.5, dash: gy == 100 ? [3, 3] : []))
                ctx.draw(Text(gy == 100 ? "Limit" : Self.meterLabel(used: gy, showRemaining: showRemaining)).font(.system(size: 9)).foregroundColor(Theme.textTertiary),
                         at: CGPoint(x: plot.maxX + 4, y: y(gy)), anchor: .leading)
            }

            // Soft area under the actual line.
            if actual.count >= 2 {
                var area = path(actual)
                area.addLine(to: CGPoint(x: x(actual.last!.0), y: plot.maxY))
                area.addLine(to: CGPoint(x: x(actual.first!.0), y: plot.maxY))
                area.closeSubpath()
                ctx.fill(area, with: .linearGradient(
                    Gradient(colors: [color.opacity(0.22), color.opacity(0.01)]),
                    startPoint: CGPoint(x: plot.midX, y: plot.minY),
                    endPoint: CGPoint(x: plot.midX, y: plot.maxY)))
            }

            // Ideal pace (dotted) + forecast (dashed) + actual (solid).
            if !idealPts.isEmpty {
                ctx.stroke(path(idealPts), with: .color(Theme.accent.opacity(0.5)),
                           style: StrokeStyle(lineWidth: 1, dash: [1, 3]))
            }
            if !forecastPts.isEmpty {
                // Dotted = where usage is *projected* to go (vs the solid line of
                // what's actually been used).
                ctx.stroke(path(forecastPts), with: .color(color.opacity(0.9)),
                           style: StrokeStyle(lineWidth: 2.2, lineCap: .round, dash: [0.5, 4]))
            }
            if actual.count >= 2 {
                ctx.stroke(path(actual), with: .color(color),
                           style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
            }

            // Run-out marker: where the forecast line crosses 100%. A dotted drop
            // to the axis + a short "out HH:MM" set just above the x-axis labels,
            // extending away from the right edge so it never collides with the
            // reset line or the end time label. (The card carries the duration.)
            if let crossDate = forecast?.runOutAt, crossDate >= minD, crossDate <= maxD {
                let cx = x(crossDate), cy = y(100)
                var v = Path(); v.move(to: CGPoint(x: cx, y: cy)); v.addLine(to: CGPoint(x: cx, y: plot.maxY))
                ctx.stroke(v, with: .color(Theme.risky.opacity(0.7)), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                ctx.fill(Path(ellipseIn: CGRect(x: cx - 3, y: cy - 3, width: 6, height: 6)), with: .color(Theme.risky))
                let near = cx > plot.midX
                var outLabel = "out " + TimeFormatting.clockWithDay(crossDate)
                if let reset = forecast?.resetAt, reset > crossDate {
                    outLabel += " · \(TimeFormatting.countdown(reset.timeIntervalSince(crossDate))) early"
                }
                // Dark pill behind the label so it stays legible over the line/area.
                let resolved = ctx.resolve(Text(outLabel)
                    .font(.system(size: 8.5, weight: .semibold)).foregroundColor(Theme.risky))
                let ts = resolved.measure(in: CGSize(width: 240, height: 20))
                // Sit it at the TOP by the run-out dot (clear space), not down in
                // the busy usage line at the bottom.
                let ax = cx + (near ? -5 : 5), ay = plot.minY - 2, pad: CGFloat = 4
                let x0 = near ? ax - ts.width : ax
                ctx.fill(Path(roundedRect: CGRect(x: x0 - pad, y: ay - ts.height - pad / 2,
                                                  width: ts.width + pad * 2, height: ts.height + pad),
                              cornerRadius: 4), with: .color(.black.opacity(0.6)))
                ctx.draw(resolved, at: CGPoint(x: ax, y: ay), anchor: near ? .bottomTrailing : .bottomLeading)
            }

            // Reset deadline marker + label (drawn ABOVE the top line so it never
            // sits under the run-out dot on the 100% line).
            if let resetAt = forecast?.resetAt, resetAt >= minD, resetAt <= maxD {
                var r = Path()
                r.move(to: CGPoint(x: x(resetAt), y: plot.minY))
                r.addLine(to: CGPoint(x: x(resetAt), y: plot.maxY))
                ctx.stroke(r, with: .color(Theme.textTertiary), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                ctx.draw(Text("reset").font(.system(size: 8.5, weight: .medium)).foregroundColor(Theme.textTertiary),
                         at: CGPoint(x: x(resetAt) - 2, y: plot.minY - 3), anchor: .bottomTrailing)
            }

            // X time labels (start / mid / end).
            for frac in [0.0, 0.5, 1.0] {
                let d = minD.addingTimeInterval(span * frac)
                ctx.draw(Text(TimeFormatting.chartTime(d, span: span)).font(.system(size: 8.5)).foregroundColor(Theme.textTertiary),
                         at: CGPoint(x: plot.minX + plot.width * frac, y: plot.maxY + 4),
                         anchor: frac == 0 ? .topLeading : (frac == 1 ? .topTrailing : .top))
            }

            // Hover crosshair + readout: snap to the nearest plotted point (actual
            // or projected) and show its time + % left.
            if let hx = hoverX, hx >= plot.minX - 8, hx <= plot.maxX + 8 {
                let hovered = minD.addingTimeInterval(Double((hx - plot.minX) / plot.width) * span)
                let projected = forecastPts
                let near: (Date, Double, Bool)?
                if let first = projected.first, hovered >= first.0,
                   let upper = projected.firstIndex(where: { $0.0 >= hovered }), upper > 0 {
                    let a = projected[upper - 1], b = projected[upper]
                    let interval = b.0.timeIntervalSince(a.0)
                    let fraction = interval > 0 ? hovered.timeIntervalSince(a.0) / interval : 0
                    near = (hovered, a.1 + (b.1 - a.1) * fraction, true)
                } else {
                    let pts = actual.map { ($0.0, $0.1, false) } + projected.map { ($0.0, $0.1, true) }
                    near = pts.min { abs(x($0.0) - hx) < abs(x($1.0) - hx) }
                }
                if let near {
                    let px = x(near.0), py = y(near.1)
                    var guide = Path()
                    guide.move(to: CGPoint(x: px, y: plot.minY)); guide.addLine(to: CGPoint(x: px, y: plot.maxY))
                    ctx.stroke(guide, with: .color(Theme.textTertiary.opacity(0.55)), style: StrokeStyle(lineWidth: 0.75))
                    let dot = CGRect(x: px - 3.5, y: py - 3.5, width: 7, height: 7)
                    ctx.fill(Path(ellipseIn: dot), with: .color(near.2 ? color.opacity(0.9) : color))
                    ctx.stroke(Path(ellipseIn: dot), with: .color(.white.opacity(0.9)), style: StrokeStyle(lineWidth: 1))
                    let label = "\(TimeFormatting.chartTime(near.0, span: span)) · \(near.2 ? "approx " : "")\(Self.meterLabel(used: near.1, showRemaining: showRemaining))"
                    let resolved = ctx.resolve(Text(label).font(.system(size: 9, weight: .semibold)).foregroundColor(Theme.textPrimary))
                    let ts = resolved.measure(in: CGSize(width: 240, height: 24))
                    let half = ts.width / 2 + 6
                    let lx = min(max(plot.minX + half, px), plot.maxX - half)
                    let bg = CGRect(x: lx - ts.width / 2 - 6, y: plot.minY, width: ts.width + 12, height: ts.height + 5)
                    ctx.fill(Path(roundedRect: bg, cornerRadius: 4), with: .color(.black.opacity(0.62)))
                    ctx.draw(resolved, at: CGPoint(x: lx, y: plot.minY + 2), anchor: .top)
                }
            }
        }
        .frame(height: 130)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Usage and forecast chart. " + accessibleSummary)
        .accessibilityAddTraits(.isImage)
        .onContinuousHover { phase in
            switch phase {
            case .active(let p): hoverX = p.x
            case .ended:         hoverX = nil
            }
        }
        .mask(alignment: .leading) {
            GeometryReader { g in Rectangle().frame(width: g.size.width * reveal) }
        }
        .onAppear {
            reveal = 0
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.7)) { reveal = 1 }
        }
    }
}
