import AppKit

/// Rings, arrows and notes drawn over other apps. They never take a click, and
/// go away with "clear the marks", the next request, or after a while.
@MainActor
final class ScreenMarks {
    static let shared = ScreenMarks()
    enum Shape: Equatable { case ring, arrow, note }
    private var panels: [NSPanel] = []
    private var expiry: Task<Void, Never>?
    private static let tint = NSColor(srgbRed: 0.58, green: 0.91, blue: 0.88, alpha: 1)

    var isEmpty: Bool { panels.isEmpty }

    /// The frame uses Accessibility coordinates. Nil means the middle of the main screen.
    func draw(_ shape: Shape, around frame: CGRect?, note: String = "") {
        let height = NSScreen.screens.first?.frame.height ?? 0
        let target = frame.map { CGRect(x: $0.minX, y: height - $0.maxY, width: $0.width, height: $0.height) }
        guard let screen = NSScreen.screens.first(where: { s in target.map { s.frame.contains(CGPoint(x: $0.midX, y: $0.midY)) } ?? false })
            ?? NSScreen.main, let root = canvas(for: screen) else { return }
        let area = CGRect(origin: .zero, size: screen.frame.size)
        let local = target?.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
        guard let local, shape != .note || frame != nil else {
            root.addSublayer(Self.bubble(note, near: CGPoint(x: area.midX, y: area.midY), in: area, centered: true))
            return expire()
        }
        switch shape {
        case .ring:
            let box = local.insetBy(dx: -10, dy: -8)
            let corner = min(box.width, box.height) / 2
            root.addSublayer(Self.stroke(CGPath(roundedRect: box, cornerWidth: corner, cornerHeight: corner, transform: nil)))
            if !note.isEmpty { root.addSublayer(Self.bubble(note, near: CGPoint(x: box.midX, y: box.minY - 10), in: area)) }
        case .arrow:
            // Comes from the side with more room.
            let below = local.midY > area.midY, side: CGFloat = local.midX > area.midX ? -1 : 1
            let tip = CGPoint(x: local.midX, y: below ? local.minY - 6 : local.maxY + 6)
            let tail = CGPoint(x: tip.x + 90 * side, y: tip.y + (below ? -90 : 90))
            let path = CGMutablePath()
            path.move(to: tail)
            path.addQuadCurve(to: tip, control: CGPoint(x: tip.x + 8 * side, y: tail.y))
            for dx in [-11.0, 11.0] {
                path.move(to: CGPoint(x: tip.x + dx, y: tip.y + (below ? -15 : 15)))
                path.addLine(to: tip)
            }
            root.addSublayer(Self.stroke(path))
            if !note.isEmpty { root.addSublayer(Self.bubble(note, near: tail, in: area, above: !below)) }
        case .note:
            root.addSublayer(Self.bubble(note, near: CGPoint(x: local.midX, y: local.minY - 10), in: area))
        }
        expire()
    }

    func clear() {
        expiry?.cancel()
        panels.forEach { $0.orderOut(nil) }
        panels = []
    }

    private func expire() {
        expiry?.cancel()
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(45))
            if !Task.isCancelled { self?.clear() }
        }
    }

    private func canvas(for screen: NSScreen) -> CALayer? {
        if let panel = panels.first(where: { $0.frame == screen.frame }) { return panel.contentView?.layer }
        let window = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let view = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        window.contentView = view
        window.setFrame(screen.frame, display: true)
        window.orderFrontRegardless()
        panels.append(window)
        return view.layer
    }

    private static func stroke(_ path: CGPath) -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.path = path
        layer.fillColor = nil
        layer.strokeColor = tint.cgColor
        layer.lineWidth = 4
        layer.lineCap = .round
        layer.lineJoin = .round
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = 0.55
        layer.shadowRadius = 4
        layer.shadowOffset = .zero
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let draw = CABasicAnimation(keyPath: "strokeEnd")
            draw.fromValue = 0
            draw.duration = 0.35
            draw.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(draw, forKey: "draw")
        }
        return layer
    }

    /// The point is the bubble's top edge, or its bottom edge when it goes above.
    private static func bubble(_ note: String, near point: CGPoint, in area: CGRect, above: Bool = false, centered: Bool = false) -> CALayer {
        let text = NSAttributedString(string: String(note.prefix(240)), attributes: [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium), .foregroundColor: NSColor.white])
        let size = text.boundingRect(with: CGSize(width: 300, height: 400), options: [.usesLineFragmentOrigin, .usesFontLeading]).size
        var box = CGRect(x: 0, y: 0, width: ceil(size.width) + 30, height: ceil(size.height) + 20)
        box.origin = CGPoint(x: point.x - box.width / 2, y: centered ? point.y - box.height / 2 : above ? point.y : point.y - box.height)
        let safe = area.insetBy(dx: 12, dy: 12)
        box.origin.x = min(max(box.minX, safe.minX), safe.maxX - box.width)
        box.origin.y = min(max(box.minY, safe.minY), safe.maxY - box.height)
        let layer = CALayer()
        layer.frame = box
        layer.backgroundColor = NSColor(srgbRed: 0.12, green: 0.14, blue: 0.18, alpha: 0.96).cgColor
        layer.cornerRadius = 12
        layer.borderWidth = 1
        layer.borderColor = tint.withAlphaComponent(0.6).cgColor
        layer.shadowOpacity = 0.35
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: -3)
        let label = CATextLayer()
        label.frame = box.offsetBy(dx: -box.minX, dy: -box.minY).insetBy(dx: 15, dy: 10)
        label.string = text
        label.isWrapped = true
        label.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        layer.addSublayer(label)
        return layer
    }
}
