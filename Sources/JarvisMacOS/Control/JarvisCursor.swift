import AppKit

/// Jarvis's own pointer. It is only drawn, never clickable, and the user's
/// pointer stays wherever they left it.
@MainActor
final class JarvisCursor {
    static let shared = JarvisCursor()
    private var panel: NSPanel?
    private let pointer = CAShapeLayer()
    private let halo = CAShapeLayer()
    private var rings: [CALayer] = []
    private var position: CGPoint?
    private var hideTask: Task<Void, Never>?
    private static let tint = NSColor(srgbRed: 0.58, green: 0.91, blue: 0.88, alpha: 1)

    /// Glides to a point in Accessibility coordinates. Returns false when the
    /// person took over before it arrived.
    func glide(to target: CGPoint, activity: UserActivity) async -> Bool {
        guard let screen = prepare(for: target) else { return !activity.happened }
        let end = local(target, in: screen)
        let start = position.map { local($0, in: screen) } ?? CGPoint(x: end.x + 140, y: end.y - 90)
        position = target
        let distance = hypot(end.x - start.x, end.y - start.y)
        let duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.05 : min(0.34, 0.14 + distance / 6000)
        let path = CGMutablePath()
        path.move(to: start)
        let bend = CGPoint(x: (start.x + end.x) / 2 - (end.y - start.y) * 0.12, y: (start.y + end.y) / 2 + (end.x - start.x) * 0.12)
        path.addQuadCurve(to: end, control: bend)
        let move = CAKeyframeAnimation(keyPath: "position")
        move.path = path
        move.duration = duration
        move.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        for layer in [halo, pointer] {
            layer.opacity = 1
            layer.position = end
            layer.add(move, forKey: "move")
        }
        let deadline = ContinuousClock.now + .seconds(duration)
        while ContinuousClock.now < deadline {
            if activity.happened || Task.isCancelled { stop(); return false }
            try? await Task.sleep(for: .milliseconds(12))
        }
        return !activity.happened && !Task.isCancelled
    }

    func press() {
        let pulse = CAKeyframeAnimation(keyPath: "transform.scale")
        pulse.values = [1, 0.8, 1]
        pulse.duration = 0.18
        pointer.add(pulse, forKey: "press")
        let ripple = CABasicAnimation(keyPath: "transform.scale")
        ripple.fromValue = 0.6
        ripple.toValue = 1.7
        ripple.duration = 0.3
        halo.add(ripple, forKey: "ripple")
    }

    /// Outlines targets, given in Accessibility coordinates.
    func highlight(_ frames: [CGRect], seconds: Double = 3) {
        guard let first = frames.first, let screen = prepare(for: CGPoint(x: first.midX, y: first.midY)),
              let root = panel?.contentView?.layer else { return }
        for frame in frames {
            let origin = local(CGPoint(x: frame.minX, y: frame.maxY), in: screen)
            let ring = CALayer()
            ring.frame = CGRect(origin: origin, size: frame.size).insetBy(dx: -5, dy: -5)
            ring.cornerRadius = min(12, ring.frame.height / 2)
            ring.borderWidth = 3
            ring.borderColor = Self.tint.cgColor
            ring.shadowColor = Self.tint.cgColor
            ring.shadowOpacity = 0.8
            ring.shadowRadius = 8
            ring.shadowOffset = .zero
            root.insertSublayer(ring, at: 0)
            rings.append(ring)
        }
        fade(after: seconds)
    }

    func fade(after seconds: Double = 1.1) {
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.stop() }
        }
    }

    func stop() {
        hideTask?.cancel()
        clearRings()
        for layer in [halo, pointer] { layer.removeAllAnimations(); layer.opacity = 0 }
        panel?.orderOut(nil)
    }

    private func clearRings() {
        rings.forEach { $0.removeFromSuperlayer() }
        rings = []
    }

    private func local(_ point: CGPoint, in screen: NSScreen) -> CGPoint {
        let height = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: point.x - screen.frame.minX, y: height - point.y - screen.frame.minY)
    }

    private func prepare(for target: CGPoint) -> NSScreen? {
        hideTask?.cancel()
        clearRings()
        let height = NSScreen.screens.first?.frame.height ?? 0
        let flipped = CGPoint(x: target.x, y: height - target.y)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(flipped) }) ?? NSScreen.main else { return nil }
        if panel == nil {
            let window = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.hidesOnDeactivate = false
            window.level = .statusBar + 1
            window.sharingType = .none
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
            view.wantsLayer = true
            window.contentView = view
            let arrow = CGMutablePath()
            arrow.addLines(between: [CGPoint(x: 0, y: 0), CGPoint(x: 0, y: -21), CGPoint(x: 5.2, y: -16.4), CGPoint(x: 8.6, y: -24),
                                     CGPoint(x: 12.2, y: -22.4), CGPoint(x: 8.9, y: -15), CGPoint(x: 15.6, y: -14.6)])
            arrow.closeSubpath()
            pointer.path = arrow
            pointer.fillColor = Self.tint.cgColor
            pointer.strokeColor = NSColor(white: 0.08, alpha: 1).cgColor
            pointer.lineWidth = 1.5
            pointer.lineJoin = .round
            pointer.shadowOpacity = 0.35
            pointer.shadowRadius = 4
            pointer.shadowOffset = CGSize(width: 0, height: -2)
            halo.path = CGPath(ellipseIn: CGRect(x: -15, y: -15, width: 30, height: 30), transform: nil)
            halo.fillColor = Self.tint.withAlphaComponent(0.26).cgColor
            for layer in [halo, pointer] { layer.opacity = 0; view.layer?.addSublayer(layer) }
            panel = window
        }
        panel?.setFrame(screen.frame, display: true)
        panel?.orderFrontRegardless()
        return screen
    }
}
