import AppKit

// Generates the ReserveGauge app icon at 1024px: a light squircle with a
// forecast area-chart rising toward its allowance line, in the app palette.
// Usage: swift make-appicon.swift <out.png>
let size: CGFloat = 1024
let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: r, green: g, blue: b, alpha: a)
}

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// Squircle background (light).
let margin = size * 0.085
let rect = CGRect(x: margin, y: margin, width: size - 2 * margin, height: size - 2 * margin)
let radius = rect.width * 0.2237
let squircle = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
NSGraphicsContext.current?.saveGraphicsState()
squircle.addClip()
color(0.945, 0.957, 0.984).setFill()
rect.fill()

// Map the 0..120 design space (y-down, matching the SVG mark) into the squircle.
func pt(_ sx: CGFloat, _ sy: CGFloat) -> CGPoint {
    CGPoint(x: rect.minX + (sx / 120) * rect.width,
            y: rect.minY + ((120 - sy) / 120) * rect.height)
}
func sc(_ v: CGFloat) -> CGFloat { v / 120 * rect.width }

let periwinkle = color(0.451, 0.62, 1.0)
let pts: [(CGFloat, CGFloat)] = [(18, 94), (32, 82), (46, 86), (60, 64), (74, 68), (96, 44)]

// Allowance line (horizontal dashed) the forecast rises toward.
let allow = NSBezierPath()
allow.move(to: pt(18, 34)); allow.line(to: pt(102, 34))
allow.lineWidth = sc(3); allow.lineCapStyle = .round
allow.setLineDash([sc(3), sc(5)], count: 2, phase: 0)
periwinkle.withAlphaComponent(0.55).setStroke()
allow.stroke()

// Forecast area fill (mint, vertical fade) under the line.
let area = NSBezierPath()
area.move(to: pt(pts[0].0, pts[0].1))
for p in pts.dropFirst() { area.line(to: pt(p.0, p.1)) }
area.line(to: pt(96, 94)); area.line(to: pt(18, 94)); area.close()
NSGraphicsContext.current?.saveGraphicsState()
area.addClip()
NSGradient(colors: [color(0.427, 0.69, 0.878, 0.5), color(0.302, 0.80, 0.549, 0.04)])!
    .draw(in: area.bounds, angle: -90)
NSGraphicsContext.current?.restoreGraphicsState()

// Forecast line, drawn as segments interpolating periwinkle -> mint.
for i in 0..<(pts.count - 1) {
    let t = CGFloat(i) / CGFloat(pts.count - 2)
    let seg = NSBezierPath()
    seg.move(to: pt(pts[i].0, pts[i].1)); seg.line(to: pt(pts[i + 1].0, pts[i + 1].1))
    seg.lineWidth = sc(7); seg.lineCapStyle = .round; seg.lineJoinStyle = .round
    color(0.451 + (0.302 - 0.451) * t, 0.62 + (0.80 - 0.62) * t, 1.0 + (0.549 - 1.0) * t).setStroke()
    seg.stroke()
}

NSGraphicsContext.current?.restoreGraphicsState()   // drop squircle clip

// Subtle edge.
let edge = NSBezierPath(roundedRect: rect.insetBy(dx: sc(1), dy: sc(1)),
                        xRadius: radius, yRadius: radius)
edge.lineWidth = sc(1.5); color(0, 0, 0, 0.06).setStroke(); edge.stroke()

NSGraphicsContext.restoreGraphicsState()

if let data = rep.representation(using: .png, properties: [:]) {
    try? data.write(to: URL(fileURLWithPath: outPath))
    print("wrote \(outPath)")
}
