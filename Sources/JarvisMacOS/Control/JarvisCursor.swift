import AppKit

/// Jarvis's own pointer. It is only drawn, never clickable, and the user's
/// pointer stays wherever they left it.
@MainActor
final class JarvisCursor {
    static let shared = JarvisCursor()
    private var panel: NSPanel?
    /// Holds the arrow, its glow and its name, so they move as one.
    private let body = CALayer()
    private let arrow = CALayer()
    private let glow = CAGradientLayer()
    private let tag = CALayer()
    private var rings: [CALayer] = []
    private var position: CGPoint?
    private var hideTask: Task<Void, Never>?
    /// Where the person sent it by voice, while it still shows.
    private(set) var placed: CGPoint?
    private var mouse = CGPoint.zero
    /// What "click" and "scroll here" mean: this cursor, until the person moves their own pointer.
    var aim: CGPoint? { hypot(NSEvent.mouseLocation.x - mouse.x, NSEvent.mouseLocation.y - mouse.y) < 40 ? placed : nil }

    /// Stays where it is, ready for "click" or "a little up".
    func stay() {
        (placed, mouse) = (position, NSEvent.mouseLocation)
        fade(after: 60)
    }

    /// The point a spoken place means, in the coordinates of `area`. The arrow hangs
    /// to the right and below its tip, so it needs room on those sides.
    nonisolated static func point(_ place: String, in area: CGRect) -> CGPoint? {
        let words = place.split(separator: " ")
        guard !words.isEmpty, words.allSatisfy({ ["top", "bottom", "left", "right", "center"].contains($0) }) else { return nil }
        let x = words.contains("left") ? area.minX + 14 : words.contains("right") ? area.maxX - 74 : area.midX
        let y = words.contains("top") ? area.minY + 14 : words.contains("bottom") ? area.maxY - 48 : area.midY
        return CGPoint(x: x, y: y)
    }

    /// A step in one direction that ends at the edge.
    nonisolated static func step(_ way: String, _ pixels: Int, from start: CGPoint, in area: CGRect) -> CGPoint {
        let by = CGFloat(pixels)
        let moved = CGPoint(x: start.x + (way == "left" ? -by : way == "right" ? by : 0), y: start.y + (way == "up" ? -by : way == "down" ? by : 0))
        return CGPoint(x: min(max(moved.x, area.minX + 2), area.maxX - 4), y: min(max(moved.y, area.minY + 2), area.maxY - 4))
    }
    private static let mint = NSColor(srgbRed: 0.45, green: 0.93, blue: 0.84, alpha: 1)
    private static let blue = NSColor(srgbRed: 0.36, green: 0.52, blue: 1, alpha: 1)

    /// Glides to a point in Accessibility coordinates. Returns false when the
    /// person took over before it arrived.
    func glide(to target: CGPoint, activity: UserActivity, isBrisk: Bool = false) async -> Bool {
        guard let screen = prepare(for: target) else { return !activity.happened }
        let end = local(target, in: screen), hidden = body.opacity == 0
        // From where it is now, even halfway through another move.
        let start = hidden ? position.map { local($0, in: screen) } ?? CGPoint(x: end.x + 170, y: end.y - 120)
                           : body.presentation()?.position ?? body.position
        position = target
        let distance = hypot(end.x - start.x, end.y - start.y)
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let duration = still ? 0.05 : min(0.52, 0.2 + distance / 3600) * (isBrisk ? 0.45 : 1)
        set { $0.position = end; $0.opacity = 1 }
        if !still, distance > 2 {
            let move = CAKeyframeAnimation(keyPath: "position")
            move.values = Self.path(from: start, to: end).map { NSValue(point: $0) }
            move.calculationMode = .linear
            move.duration = duration
            body.add(move, forKey: "move")
            // It leans into the move and settles upright.
            let lean = CAKeyframeAnimation(keyPath: "transform.rotation.z")
            let angle = max(-0.22, min(0.22, (start.x - end.x) / 2200))
            lean.values = [0, angle, angle * 0.6, 0]
            lean.keyTimes = [0, 0.3, 0.75, 1]
            lean.duration = duration + 0.08
            arrow.add(lean, forKey: "lean")
        }
        if hidden { fadeIn() }
        let deadline = ContinuousClock.now + .seconds(duration)
        while ContinuousClock.now < deadline {
            if activity.happened || Task.isCancelled { stop(); return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return !activity.happened && !Task.isCancelled
    }

    /// A gentle arc, slow at both ends, like a hand moving a mouse.
    static func path(from start: CGPoint, to end: CGPoint, steps: Int = 48) -> [CGPoint] {
        let dx = end.x - start.x, dy = end.y - start.y, bend = min(0.12, 40 / max(hypot(dx, dy), 1))
        let middle = CGPoint(x: (start.x + end.x) / 2 - dy * bend, y: (start.y + end.y) / 2 + dx * bend)
        return (0...steps).map { step in
            let time = CGFloat(step) / CGFloat(steps)
            let t = time * time * time * (time * (time * 6 - 15) + 10), u = 1 - t
            return CGPoint(x: u * u * start.x + 2 * u * t * middle.x + t * t * end.x, y: u * u * start.y + 2 * u * t * middle.y + t * t * end.y)
        }
    }

    /// The hand closes while it holds something.
    func hold(_ holds: Bool) { set { [arrow] _ in arrow.transform = holds ? CATransform3DMakeScale(0.82, 0.82, 1) : CATransform3DIdentity } }

    /// Keeps up with what it holds, without an animation of its own.
    func carry(to target: CGPoint) {
        guard let screen = prepare(for: target) else { return }
        position = target
        body.removeAnimation(forKey: "move")
        let end = local(target, in: screen)
        set { $0.position = end }
    }

    func press() {
        let dip = CASpringAnimation(keyPath: "transform.scale")
        dip.fromValue = 0.72
        dip.toValue = 1
        dip.damping = 9
        dip.stiffness = 320
        dip.mass = 0.7
        dip.duration = min(0.6, dip.settlingDuration)
        arrow.add(dip, forKey: "press")
        guard let root = panel?.contentView?.layer else { return }
        let ring = CAShapeLayer()
        ring.path = CGPath(ellipseIn: CGRect(x: -20, y: -20, width: 40, height: 40), transform: nil)
        ring.position = body.position
        ring.fillColor = Self.mint.withAlphaComponent(0.18).cgColor
        ring.strokeColor = Self.mint.cgColor
        ring.lineWidth = 2.5
        ring.opacity = 0
        root.insertSublayer(ring, below: body)
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.2
        grow.toValue = 1.35
        let vanish = CABasicAnimation(keyPath: "opacity")
        vanish.fromValue = 1
        vanish.toValue = 0
        let both = CAAnimationGroup()
        both.animations = [grow, vanish]
        both.duration = 0.45
        both.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.add(both, forKey: "ripple")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { ring.removeFromSuperlayer() }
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
            ring.cornerCurve = .continuous
            ring.borderWidth = 3
            ring.borderColor = Self.mint.cgColor
            ring.shadowColor = Self.mint.cgColor
            ring.shadowOpacity = 0.8
            ring.shadowRadius = 8
            ring.shadowOffset = .zero
            root.insertSublayer(ring, at: 0)
            let settle = CASpringAnimation(keyPath: "transform.scale")
            settle.fromValue = 1.12
            settle.toValue = 1
            settle.damping = 14
            settle.duration = min(0.5, settle.settlingDuration)
            ring.add(settle, forKey: "settle")
            rings.append(ring)
        }
        fade(after: seconds)
    }

    func fade(after seconds: Double = 1.6) {
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            let from = body.presentation()?.opacity ?? body.opacity
            set { $0.opacity = 0 }
            let out = CABasicAnimation(keyPath: "opacity")
            out.fromValue = from
            out.duration = 0.25
            body.add(out, forKey: "opacity")
            clearRings()
            try? await Task.sleep(for: .milliseconds(260))
            if !Task.isCancelled { stop() }
        }
    }

    func stop() {
        hideTask?.cancel()
        placed = nil
        clearRings()
        body.removeAllAnimations()
        arrow.removeAllAnimations()
        set { $0.opacity = 0 }
        panel?.orderOut(nil)
    }

    private func set(_ change: (CALayer) -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change(body)
        CATransaction.commit()
    }

    private func fadeIn() {
        let show = CABasicAnimation(keyPath: "opacity")
        show.fromValue = 0
        show.duration = 0.14
        body.add(show, forKey: "opacity")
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
            build(scale: screen.backingScaleFactor)
            view.layer?.addSublayer(body)
            panel = window
        }
        panel?.setFrame(screen.frame, display: true)
        panel?.orderFrontRegardless()
        return screen
    }

    /// The tip is at the layer's position.
    private func build(scale: CGFloat) {
        body.opacity = 0
        glow.type = .radial
        glow.frame = CGRect(x: -34, y: -46, width: 80, height: 80)
        glow.colors = [Self.mint.withAlphaComponent(0.42).cgColor, Self.blue.withAlphaComponent(0.16).cgColor, Self.blue.withAlphaComponent(0).cgColor]
        glow.startPoint = CGPoint(x: 0.5, y: 0.5)
        glow.endPoint = CGPoint(x: 1, y: 1)
        body.addSublayer(glow)
        let shape = CGMutablePath()
        shape.addLines(between: [CGPoint(x: 1, y: -1), CGPoint(x: 7.6, y: -22.5), CGPoint(x: 11.6, y: -13), CGPoint(x: 21.4, y: -9.4)])
        shape.closeSubpath()
        // The wide white stroke is the outline; rounded joins soften the corners.
        let outline = CAShapeLayer()
        outline.path = shape
        outline.fillColor = NSColor.white.cgColor
        outline.strokeColor = NSColor.white.cgColor
        outline.lineWidth = 6
        outline.lineJoin = .round
        outline.shadowOpacity = 0.35
        outline.shadowRadius = 5
        outline.shadowOffset = CGSize(width: 0, height: -3)
        arrow.addSublayer(outline)
        let mask = CAShapeLayer()
        mask.path = shape
        mask.strokeColor = NSColor.black.cgColor
        mask.lineWidth = 2.5
        mask.lineJoin = .round
        mask.position = CGPoint(x: 4, y: 28)
        let fill = CAGradientLayer()
        fill.frame = CGRect(x: -4, y: -28, width: 32, height: 32)
        fill.colors = [Self.mint.cgColor, Self.blue.cgColor]
        fill.startPoint = CGPoint(x: 0, y: 1)
        fill.endPoint = CGPoint(x: 0.9, y: 0.1)
        fill.mask = mask
        arrow.addSublayer(fill)
        body.addSublayer(arrow)
        let name = CATextLayer()
        name.string = NSAttributedString(string: "Jarvis", attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.white])
        name.contentsScale = scale
        name.frame = CGRect(x: 8, y: 3, width: 40, height: 14)
        tag.frame = CGRect(x: 17, y: -42, width: 51, height: 20)
        tag.backgroundColor = Self.blue.blended(withFraction: 0.25, of: .black)?.cgColor
        tag.cornerRadius = 10
        tag.shadowOpacity = 0.25
        tag.shadowRadius = 4
        tag.shadowOffset = CGSize(width: 0, height: -2)
        tag.addSublayer(name)
        body.addSublayer(tag)
    }
}
