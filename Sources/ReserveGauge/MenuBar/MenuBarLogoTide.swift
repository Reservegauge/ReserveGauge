import AppKit

/// Gives idle and working marks the same geometry. Only the colour inside a working mark moves.
@MainActor
final class MenuBarLogoTide {
    private struct Mark {
        let layer: CALayer
        let tide: CAGradientLayer
    }

    private var marks: [DisplayProvider: Mark] = [:]

    func updateStacked(in button: NSButton, readings: [MenuBarQuotaReading],
                       working: Set<DisplayProvider>, animated: Set<DisplayProvider>) {
        let title = button.cell?.titleRect(forBounds: button.bounds) ?? button.bounds
        let width = MenuBarMarks.stackedColumnWidth
        let leading = title.midX - width * CGFloat(readings.count) / 2
        // The button cell's title rect includes 1.5 points of leading above the attachment.
        let offset = (MenuBarMarks.stackedLogoCenterOffset + MenuBarMarks.stackedAlignmentOffset + 1.5)
            * (button.isFlipped ? -1 : 1)
        let positions = readings.enumerated().map { index, reading in
            (reading.provider, CGPoint(x: leading + (CGFloat(index) + 0.5) * width, y: title.midY + offset))
        }
        update(in: button, positions: positions, working: working, animated: animated, size: MenuBarMarks.stackedLogoSize)
    }

    func update(in view: NSView, positions: [(DisplayProvider, CGPoint)],
                working: Set<DisplayProvider>, animated: Set<DisplayProvider>,
                size: CGFloat = MenuBarMarks.inlineLogoSize) {
        let visible = Set(positions.map { $0.0 })
        for provider in marks.keys.filter({ !visible.contains($0) }) {
            marks.removeValue(forKey: provider)?.layer.removeFromSuperlayer()
        }
        guard !positions.isEmpty else { return }
        view.wantsLayer = true
        guard let root = view.layer else { return }

        let dark = view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let neutral = dark ? NSColor.white : NSColor(white: 0.1, alpha: 1)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (provider, center) in positions {
            if let mark = marks[provider], mark.layer.bounds.width != size {
                mark.layer.removeFromSuperlayer()
                marks[provider] = nil
            }
            guard let mark = marks[provider] ?? makeMark(for: provider, in: root, size: size) else { continue }
            marks[provider] = mark
            mark.layer.position = center
            let ink = MenuBarMarks.activeColour(for: provider, dark: dark)
            if animated.contains(provider) {
                mark.layer.backgroundColor = ink.blended(withFraction: 0.5, of: neutral)?.cgColor ?? ink.cgColor
                mark.tide.colors = [ink.withAlphaComponent(0).cgColor, ink.cgColor, ink.cgColor,
                                    ink.withAlphaComponent(0).cgColor]
                mark.tide.isHidden = false
                if mark.tide.animation(forKey: "inkTide") == nil { startTide(mark.tide, size: size) }
            } else {
                mark.layer.backgroundColor = (working.contains(provider) ? ink : neutral).cgColor
                mark.tide.isHidden = true
                mark.tide.removeAnimation(forKey: "inkTide")
            }
        }
        CATransaction.commit()
    }

    private func makeMark(for provider: DisplayProvider, in root: CALayer, size: CGFloat) -> Mark? {
        guard let pixels = MenuBarMarks.logoMask(for: provider, size: size) else { return nil }
        let layer = CALayer()
        layer.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        let mask = CALayer()
        mask.frame = layer.bounds
        mask.contentsScale = 2
        mask.contents = pixels
        layer.mask = mask

        let tide = CAGradientLayer()
        tide.bounds = CGRect(x: 0, y: 0, width: size, height: size * 1.6)
        tide.anchorPoint = CGPoint(x: 0.5, y: 0)
        tide.position = CGPoint(x: size / 2, y: size * 2.6)
        tide.setAffineTransform(CGAffineTransform(scaleX: 1, y: -1))
        tide.startPoint = CGPoint(x: 0.5, y: 0)
        tide.endPoint = CGPoint(x: 0.5, y: 1)
        tide.locations = [0, 0.31, 0.80, 1]
        layer.addSublayer(tide)
        root.addSublayer(layer)
        return Mark(layer: layer, tide: tide)
    }

    private func startTide(_ tide: CAGradientLayer, size: CGFloat) {
        // The status item's layer tree increases y down the screen.
        let rise = CAKeyframeAnimation(keyPath: "position.y")
        rise.values = [size * 2.6, size * 1.63, size * 1.36, CGFloat.zero]
        rise.keyTimes = [0, 0.44, 0.62, 1]
        rise.timingFunctions = [CAMediaTimingFunction(name: .easeOut),
                                CAMediaTimingFunction(name: .linear),
                                CAMediaTimingFunction(name: .easeIn)]
        rise.duration = 3.2
        rise.repeatCount = .infinity
        tide.add(rise, forKey: "inkTide")
    }
}
