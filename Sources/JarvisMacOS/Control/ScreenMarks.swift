import AppKit

/// Rings, arrows, notes and drawings over other apps. They never take a click.
/// Pointers go away with the next request; drawings stay until they are cleared.
@MainActor
final class ScreenMarks {
    static let shared = ScreenMarks()
    enum Shape: Equatable { case ring, arrow, note, highlight, underline }
    private struct Group { var name: String, layers: [CALayer], isDrawing: Bool }
    private var groups: [Group] = []
    private var panels: [NSPanel] = []
    private(set) var request = ""
    private var expiry: Task<Void, Never>?
    /// Where the next lines go: the middle and height, as shares of the screen.
    private var spot = CGPoint(x: 0.5, y: 0.5), size: CGFloat = 0.55
    /// Set while lines use the units of the front window instead of the square.
    private var window: WindowScale?
    private var nextStart = ContinuousClock.now

    var isEmpty: Bool { groups.isEmpty }
    /// A ring or arrow is showing, so "click that" means what it points at.
    var isPointing: Bool { groups.contains { !$0.isDrawing } }
    /// What was asked for, so the assistant knows what "the cat" is.
    var drawings: [String] { groups.filter(\.isDrawing).map(\.name) }

    /// A new request starts a new drawing and takes away old pointers.
    func begin(_ request: String) {
        self.request = String(request.prefix(80))
        (spot, size, window) = (CGPoint(x: 0.5, y: 0.5), 0.55, nil)
        remove { !$0.isDrawing }
    }

    /// "center 55" or "top left 30". False when the place is unknown.
    func place(_ text: String) -> Bool {
        var words = text.lowercased().split(separator: " ").map(String.init), next = CGPoint(x: 0.5, y: 0.5)
        var share: CGFloat = 55
        if let last = words.last, let number = Double(last) { share = number; words.removeLast() }
        guard (10...100).contains(share), words.allSatisfy({ ["top", "bottom", "left", "right", "center", "middle"].contains($0) }) else { return false }
        if words.contains("left") { next.x = 0.22 }
        if words.contains("right") { next.x = 0.78 }
        if words.contains("top") { next.y = 0.72 }
        if words.contains("bottom") { next.y = 0.28 }
        (spot, size, window) = (next, share / 100, nil)
        return true
    }

    /// The next lines are drawn on top of this window, in the units of the screen list.
    func place(on window: WindowScale) { self.window = window }

    func sketch(_ line: String) -> Sketch? {
        guard let window else { return Sketch(line) }
        return Sketch(line, bounds: CGRect(origin: .zero, size: window.size).insetBy(dx: -60, dy: -60))
    }

    /// Lines follow each other like a pen: the next starts when the last is nearly finished.
    func penReady() async {
        let now = ContinuousClock.now
        if nextStart > now { try? await Task.sleep(until: min(nextStart, now + .seconds(2)), clock: .continuous) }
    }

    func draw(_ sketch: Sketch) {
        if let window {
            draw(sketch, on: Self.screen(at: CGPoint(x: window.frame.midX, y: window.frame.midY)), isDrawing: true) { screen in
                Self.flip(screen).translatedBy(x: window.frame.minX, y: window.frame.minY).scaledBy(x: 1 / window.ratio, y: 1 / window.ratio)
            }
        } else {
            draw(sketch, on: NSScreen.main ?? NSScreen.screens.first, isDrawing: true) { [spot, size] screen in
                let area = screen.frame.size, side = min(area.width, area.height) * size, half = side / 2 + 12
                let left = min(max(area.width * spot.x, half), area.width - half) - side / 2
                let top = min(max(area.height * spot.y, half), area.height - half) + side / 2
                return CGAffineTransform(a: side / 100, b: 0, c: 0, d: -side / 100, tx: left, ty: top)
            }
        }
    }

    private func draw(_ sketch: Sketch, on screen: NSScreen?, isDrawing: Bool, place: (NSScreen) -> CGAffineTransform) {
        guard let screen, let root = canvas(for: screen) else { return }
        let map = place(screen), animated = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        add(sketch.layer(transform: map, visible: CGRect(origin: .zero, size: screen.visibleArea), scale: screen.backingScaleFactor, animated: animated), to: root, isDrawing: isDrawing)
        nextStart = .now + .seconds(animated ? sketch.duration(transform: map) * 0.7 : 0)
    }

    /// From Accessibility coordinates to a layer that covers the screen.
    private static func flip(_ screen: NSScreen) -> CGAffineTransform {
        CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -screen.frame.minX, ty: (NSScreen.screens.first?.frame.height ?? 0) - screen.frame.minY)
    }

    private static func screen(at point: CGPoint) -> NSScreen? {
        let flipped = CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.height ?? 0) - point.y)
        return NSScreen.screens.first { $0.frame.contains(flipped) } ?? NSScreen.main
    }

    /// Clears the drawings whose request mentions the name. False when there is none.
    func clear(named name: String) -> Bool {
        let filler: Set<String> = ["the", "a", "an", "that", "this", "my", "your", "drawing", "drawings", "picture", "sketch", "of"]
        func words(_ text: String) -> Set<String> { Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)).subtracting(filler) }
        let wanted = words(name)
        guard !wanted.isEmpty, groups.contains(where: { !wanted.isDisjoint(with: words($0.name)) }) else { return false }
        // "The red cat" is not the red dog.
        let exact = groups.contains { wanted.isSubset(of: words($0.name)) }
        remove { exact ? wanted.isSubset(of: words($0.name)) : !wanted.isDisjoint(with: words($0.name)) }
        return true
    }

    func clear() { remove { _ in true } }

    /// Takes away only what one request drew.
    func undo(_ request: String) -> Bool {
        guard groups.contains(where: { $0.name == request }) else { return false }
        remove { $0.name == request }
        return true
    }

    private func add(_ layer: CALayer, to root: CALayer, isDrawing: Bool) {
        root.addSublayer(layer)
        if !isDrawing {
            expiry?.cancel()
            expiry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(60))
                if !Task.isCancelled { self?.remove { !$0.isDrawing } }
            }
        }
        if let last = groups.indices.last, groups[last].name == request, groups[last].isDrawing == isDrawing { groups[last].layers.append(layer) }
        else { groups.append(Group(name: request, layers: [layer], isDrawing: isDrawing)) }
    }

    private func remove(_ goes: (Group) -> Bool) {
        let layers = groups.filter(goes).flatMap(\.layers)
        groups.removeAll(where: goes)
        guard !layers.isEmpty else { return }
        for layer in layers {
            let out = CABasicAnimation(keyPath: "opacity")
            out.fromValue = 1
            out.toValue = 0
            out.duration = 0.28
            out.fillMode = .forwards
            out.isRemovedOnCompletion = false
            layer.add(out, forKey: "out")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            layers.forEach { $0.removeFromSuperlayer() }
            guard let self, groups.isEmpty else { return }
            panels.forEach { $0.orderOut(nil) }
            panels = []
        }
    }

    /// The frame uses Accessibility coordinates. Nil means the middle of the main screen.
    func draw(_ shape: Shape, around frame: CGRect?, note: String = "") {
        guard let screen = frame.map({ Self.screen(at: CGPoint(x: $0.midX, y: $0.midY)) }) ?? NSScreen.main else { return }
        let area = CGRect(origin: .zero, size: screen.frame.size).applying(Self.flip(screen).inverted())
        // Marks on words stay like a drawing; pointers leave with the next request.
        func put(_ line: String) {
            guard let sketch = Sketch(line, bounds: area.insetBy(dx: -200, dy: -200)) else { return }
            draw(sketch, on: screen, isDrawing: [.highlight, .underline].contains(shape)) { Self.flip($0) }
        }
        func say(beside target: CGRect, tail: CGPoint?) {
            guard !note.isEmpty else { return }
            let words = String(note.prefix(300)), box = Self.room(for: words)
            // Below when it fits, otherwise above.
            let below = target.maxY + 26 + box.height < area.maxY - 12
            let y = below ? target.maxY + 26 : target.minY - 26 - box.height
            let x = min(max(target.midX - box.width / 2, area.minX + 12), area.maxX - 12 - box.width)
            put("bubble \(Int(x)) \(Int(y)) \(Int(box.width)) \(tail == nil ? "none none" : "\(Int(target.midX)) \(Int(below ? target.maxY + 4 : target.minY - 4))") \(words)")
        }
        guard let frame, shape != .note || !note.isEmpty else {
            let box = Self.room(for: note)
            return put("bubble \(Int(area.midX - box.width / 2)) \(Int(area.midY - box.height / 2)) \(Int(box.width)) none none \(note.prefix(300))")
        }
        let (x, y, w, h) = (Int(frame.minX), Int(frame.minY), Int(frame.width), Int(frame.height))
        switch shape {
        case .ring:
            let box = frame.insetBy(dx: -12, dy: -9)
            put("teal scribble \(Int(box.minX)) \(Int(box.minY)) \(Int(box.width)) \(Int(box.height))")
            say(beside: box, tail: box.origin)
        case .arrow:
            // Comes from the side with more room.
            let up = frame.midY < area.midY, side: CGFloat = frame.midX > area.midX ? -1 : 1
            let tip = CGPoint(x: frame.midX, y: up ? frame.maxY + 7 : frame.minY - 7)
            let start = CGPoint(x: tip.x + 95 * side, y: tip.y + (up ? 95 : -95))
            put("teal arrow \(Int(start.x)) \(Int(start.y)) \(Int(tip.x)) \(Int(tip.y))")
            guard !note.isEmpty else { return }
            let box = Self.room(for: note)
            put("bubble \(Int(min(max(start.x - box.width / 2, area.minX + 12), area.maxX - 12 - box.width))) \(Int(up ? start.y + 8 : start.y - 8 - box.height)) \(Int(box.width)) none none \(note.prefix(300))")
        case .note: say(beside: frame, tail: frame.origin)
        case .highlight: put("highlight \(x - 3) \(y - 1) \(max(w, 4) + 6) \(max(h, 4) + 2)")
        case .underline: put("teal underline \(x) \(y + h + 1) \(max(w, 8))")
        }
    }

    /// A little more than the words need, so a short note stays on one line.
    private static func room(for note: String) -> CGSize {
        let text = NSAttributedString(string: note.prefix(300).replacingOccurrences(of: "|", with: "\n"), attributes: [.font: NSFont.systemFont(ofSize: 17, weight: .medium)])
        let size = text.boundingRect(with: CGSize(width: 290, height: 900), options: [.usesLineFragmentOrigin, .usesFontLeading]).size
        return CGSize(width: ceil(size.width) + 34, height: ceil(size.height) + 30)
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
}

private extension NSScreen {
    /// Everything except the menu bar.
    var visibleArea: CGSize { CGSize(width: frame.width, height: visibleFrame.maxY - frame.minY) }
}
