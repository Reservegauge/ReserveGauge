import AppKit

/// The menu-bar activity orb, built from Core Animation layers.
///
/// The spin used to be a repeating timer that redrew an `NSImage` and assigned it
/// to the status item every frame. Assigning the image is a WindowServer round
/// trip and dominated the cost: measured at roughly 0.45% of a core per frame per
/// second, so the original 30 fps burned ~13% of a core continuously for as long
/// as any agent was working, of which only ~0.12% per frame was our own drawing.
///
/// A `CABasicAnimation` is committed once and interpolated by the render server,
/// so the spin costs this process nothing per frame and runs at the display's own
/// refresh rate instead of a rate we picked. State changes still cost a little,
/// but they arrive a few times a minute rather than thirty times a second.
@MainActor
final class ActivityOrb {

    /// Matches the old composite image exactly so the menu-bar item keeps its
    /// width: two 18-wide slots, Claude left, Codex right.
    static let canvasSize = NSSize(width: 36, height: 18)
    private static let slotCentres = [CGPoint(x: 9, y: 9), CGPoint(x: 27, y: 9)]
    private static let spinKey = "orb.spin"

    /// One slot's layers. `ring` is the only one that ever rotates.
    private struct Slot {
        let ring: CAShapeLayer
        let dot: CAShapeLayer
        let badge: CAShapeLayer
        let count: CATextLayer
    }

    let container = CALayer()
    private var slots: [Slot] = []
    private let doneColor: NSColor
    private let idleColor: NSColor

    init(slotColors: [NSColor], doneColor: NSColor, idleColor: NSColor) {
        self.doneColor = doneColor
        self.idleColor = idleColor
        container.bounds = CGRect(origin: .zero, size: Self.canvasSize)
        container.anchorPoint = .zero
        for (i, centre) in Self.slotCentres.enumerated() {
            slots.append(buildSlot(centre: centre, colour: slotColors[i].cgColor))
        }
    }

    private func buildSlot(centre: CGPoint, colour: CGColor) -> Slot {
        // The ring lives in its own 18x18 layer so it can spin about its own
        // centre; the arc is drawn in that layer's local coordinates.
        let ring = CAShapeLayer()
        ring.bounds = CGRect(x: 0, y: 0, width: 18, height: 18)
        ring.position = centre
        ring.path = Self.arcPath(radius: 7, sweepDegrees: 270)
        ring.strokeColor = colour
        ring.fillColor = nil
        ring.lineWidth = 2
        ring.lineCap = .round
        ring.isHidden = true

        // `done` / `idle` indicator: a filled disc or a hollow ring. Never animates.
        let dot = CAShapeLayer()
        dot.bounds = CGRect(x: 0, y: 0, width: 18, height: 18)
        dot.position = centre
        dot.isHidden = true

        // Active-agent count: a filled disc with the digit centred on it, so the
        // white digit stays legible whatever the menu-bar appearance.
        let badge = CAShapeLayer()
        badge.bounds = CGRect(x: 0, y: 0, width: 18, height: 18)
        badge.position = centre
        badge.path = CGPath(ellipseIn: CGRect(x: 4, y: 4, width: 10, height: 10), transform: nil)
        badge.fillColor = colour
        badge.isHidden = true

        let count = CATextLayer()
        count.bounds = CGRect(x: 0, y: 0, width: 18, height: 10)
        count.position = CGPoint(x: centre.x, y: centre.y - 1)
        count.alignmentMode = .center
        count.font = NSFont.systemFont(ofSize: 8, weight: .bold)
        count.fontSize = 8
        count.foregroundColor = NSColor.white.cgColor
        count.contentsScale = 2
        count.isHidden = true

        for l in [ring, dot, badge] { container.addSublayer(l) }
        container.addSublayer(count)
        return Slot(ring: ring, dot: dot, badge: badge, count: count)
    }

    /// A 270-degree arc centred in an 18x18 layer, leaving a gap so the ring reads
    /// as spinning rather than as a plain circle.
    private static func arcPath(radius: CGFloat, sweepDegrees: CGFloat) -> CGPath {
        let p = CGMutablePath()
        p.addArc(center: CGPoint(x: 9, y: 9), radius: radius,
                 startAngle: 0, endAngle: sweepDegrees * .pi / 180, clockwise: false)
        return p
    }

    /// Place the orb inside the status item button's image rect.
    func attach(to button: NSButton) {
        button.wantsLayer = true
        guard container.superlayer == nil else { return }
        button.layer?.addSublayer(container)
    }

    /// The button's title changes width, so re-anchor to wherever the button now
    /// lays its image out. With `.imageLeading` this barely moves, but reading it
    /// from the cell keeps us correct rather than guessing an inset.
    func reposition(in button: NSButton) {
        let rect = (button.cell as? NSButtonCell)?.imageRect(forBounds: button.bounds)
            ?? button.bounds
        let size = Self.canvasSize
        container.position = CGPoint(x: rect.midX - size.width / 2,
                                    y: rect.midY - size.height / 2)
    }

    /// Point the orb at the current activity. Called on state changes only — never
    /// per frame, because the spin runs itself once started.
    func apply(states: [ToolActivity], counts: [Int]) {
        for (i, slot) in slots.enumerated() {
            let state = i < states.count ? states[i] : .idle
            let n = i < counts.count ? counts[i] : 0
            switch state {
            case .working:
                slot.dot.isHidden = true
                slot.ring.isHidden = false
                startSpin(slot.ring)
                let showCount = n > 1
                slot.badge.isHidden = !showCount
                slot.count.isHidden = !showCount
                if showCount, slot.count.string as? String != "\(n)" { slot.count.string = "\(n)" }
            case .done:
                stopSpin(slot.ring)
                slot.ring.isHidden = true
                slot.badge.isHidden = true
                slot.count.isHidden = true
                slot.dot.path = CGPath(ellipseIn: CGRect(x: 4, y: 4, width: 10, height: 10), transform: nil)
                slot.dot.fillColor = doneColor.cgColor
                slot.dot.strokeColor = nil
                slot.dot.lineWidth = 0
                slot.dot.isHidden = false
            case .idle:
                stopSpin(slot.ring)
                slot.ring.isHidden = true
                slot.badge.isHidden = true
                slot.count.isHidden = true
                slot.dot.path = CGPath(ellipseIn: CGRect(x: 3.5, y: 3.5, width: 11, height: 11), transform: nil)
                slot.dot.fillColor = nil
                slot.dot.strokeColor = idleColor.cgColor
                slot.dot.lineWidth = 1.5
                slot.dot.isHidden = false
            }
        }
    }

    /// Tear the animation down so a hidden orb isn't left spinning.
    func stopAll() {
        for slot in slots { stopSpin(slot.ring) }
    }

    private func startSpin(_ layer: CALayer) {
        guard layer.animation(forKey: Self.spinKey) == nil else { return }
        let period = StatusBarController.orbSpinPeriod
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = 2 * Double.pi
        spin.duration = period
        spin.repeatCount = .greatestFiniteMagnitude
        spin.isRemovedOnCompletion = false
        // Phase-lock to the wall clock so this and the in-app SwiftUI arc stay in
        // step, exactly as the old shared-angle timer did.
        let phase = Date().timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period)
        spin.beginTime = CACurrentMediaTime() - phase
        layer.add(spin, forKey: Self.spinKey)
    }

    private func stopSpin(_ layer: CALayer) {
        layer.removeAnimation(forKey: Self.spinKey)
    }
}
