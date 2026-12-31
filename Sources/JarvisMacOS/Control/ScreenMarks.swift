import AppKit
import SwiftUI

/// Rings, arrows, notes and drawings over other apps. They never take a click.
/// Everything drawn belongs to the page it was drawn on, and goes when that page
/// scrolls or another app, tab or window comes to the front.
@MainActor
final class ScreenMarks {
    static let shared = ScreenMarks()
    enum Shape: Equatable { case ring, arrow, note, highlight, underline }
    /// A pointer also goes with the next request or after a minute.
    enum Life { case drawing, marking, pointer }
    private struct Group { let id = UUID(); var name: String, layers: [CALayer], life: Life, hold: Hold?, numbers: [ScreenElement] = [], isSmall = false }
    /// The place in an app that marks belong to.
    private struct Hold: @unchecked Sendable {
        let app: NSRunningApplication
        /// Nil for the menu bar, which has no window.
        let window: AXUIElement?
        let frame: CGRect
        var title: String
        var anchors: [ScreenElement]
        /// Where a click means that the marks did their work.
        var areas: [CGRect] = []
        /// The browser tab in front when it was drawn. Two tabs may have the same name and layout.
        var tab: AXUIElement?, knowsTab = false
        let since = ProcessInfo.processInfo.systemUptime
    }
    /// What the lines being drawn right now belong to.
    private var holding: Hold?
    private var windowHold: Hold?
    private var watcher: Task<Void, Never>?
    private var groups: [Group] = []
    private var panels: [NSPanel] = []
    private(set) var request = ""
    private var expiry: Task<Void, Never>?
    /// Where the next lines go: the middle and height, as shares of the screen.
    private var spot = CGPoint(x: 0.5, y: 0.5), size: CGFloat = 0.55
    /// Set while lines use the units of the front window instead of the square.
    private var window: WindowScale?
    private var nextStart = ContinuousClock.now

    /// Labels and the things they point at in this request, so that no label covers another.
    private var taken: [CGRect] = []
    /// What the arrows of this request explain.
    private var callouts: [(item: ScreenElement, frame: CGRect, note: String)] = []
    static let numberColor = Color(red: 0.2, green: 0.36, blue: 0.95)

    var isEmpty: Bool { groups.isEmpty }
    /// A ring or arrow is showing, so "click that" means what it points at.
    var isPointing: Bool { groups.contains { $0.life == .pointer } }
    /// The numbered things on screen, in order, while their numbers show.
    var numbers: [ScreenElement] { groups.last { !$0.numbers.isEmpty }?.numbers ?? [] }
    /// Numbers on controls did their work after one click. Numbered videos stay.
    var numbersAreSmall: Bool { groups.last { !$0.numbers.isEmpty }?.isSmall ?? false }
    /// What was asked for, so the assistant knows what "the cat" is.
    var drawings: [String] { groups.filter { $0.life != .pointer }.map(\.name) }

    /// A new request starts a new drawing and takes away old pointers.
    func begin(_ request: String) {
        self.request = String(request.prefix(80))
        (spot, size, window) = (CGPoint(x: 0.5, y: 0.5), 0.55, nil)
        windowHold = nil
        (taken, callouts) = ([], [])
        if AnswerCard.shared.isLegend { AnswerCard.shared.hide() }
        remove { $0.life == .pointer }
    }

    /// Something is about to move under the marks.
    func pageMoved() { remove { $0.hold != nil } }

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
    func place(on window: WindowScale, in app: NSRunningApplication? = nil, near items: [ScreenElement] = []) {
        self.window = window
        let middle = CGPoint(x: window.frame.midX, y: window.frame.midY)
        func distance(_ item: ScreenElement) -> CGFloat { hypot(item.frame.midX - middle.x, item.frame.midY - middle.y) }
        windowHold = app.flatMap { Self.hold($0, items.filter { $0.role != "AXMenuBarItem" }.sorted { distance($0) < distance($1) }.prefix(3).map { $0 }) }
    }

    func sketch(_ line: String) -> Sketch? {
        guard let window else { return Sketch(line) }
        return Sketch(line, bounds: CGRect(origin: .zero, size: window.size).insetBy(dx: -60, dy: -60))
    }

    /// Lines follow each other like a pen: the next starts when the last is nearly finished.
    func penReady() async {
        let now = ContinuousClock.now
        if nextStart > now { try? await Task.sleep(until: min(nextStart, now + .seconds(2)), clock: .continuous) }
    }

    func draw(_ sketch: Sketch, in app: NSRunningApplication? = nil) {
        if let window {
            holding = windowHold
            defer { holding = nil }
            draw(sketch, on: Self.screen(at: CGPoint(x: window.frame.midX, y: window.frame.midY)), life: windowHold == nil ? .drawing : .marking) { screen in
                Self.flip(screen).translatedBy(x: window.frame.minX, y: window.frame.minY).scaledBy(x: 1 / window.ratio, y: 1 / window.ratio)
            }
        } else {
            holding = app.flatMap { Self.hold($0) }
            defer { holding = nil }
            draw(sketch, on: NSScreen.main ?? NSScreen.screens.first, life: .drawing) { [spot, size] screen in
                let area = screen.frame.size, side = min(area.width, area.height) * size, half = side / 2 + 12
                let left = min(max(area.width * spot.x, half), area.width - half) - side / 2
                let top = min(max(area.height * spot.y, half), area.height - half) + side / 2
                return CGAffineTransform(a: side / 100, b: 0, c: 0, d: -side / 100, tx: left, ty: top)
            }
        }
    }

    private func draw(_ sketch: Sketch, on screen: NSScreen?, life: Life, place: (NSScreen) -> CGAffineTransform) {
        guard let screen, let root = canvas(for: screen) else { return }
        let map = place(screen), animated = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        add(sketch.layer(transform: map, visible: CGRect(origin: .zero, size: screen.visibleArea), scale: screen.backingScaleFactor, animated: animated), to: root, life: life)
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
        // Whole kinds of marks, so that taking away the numbers leaves the cat.
        if name == "numbers", groups.contains(where: { !$0.numbers.isEmpty }) { remove { !$0.numbers.isEmpty }; return true }
        if name == "pointers" {
            guard groups.contains(where: { $0.life != .drawing }) else { return false }
            remove { $0.life != .drawing }
            return true
        }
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

    private func add(_ layer: CALayer, to root: CALayer, life: Life) {
        root.addSublayer(layer)
        if life == .pointer {
            expiry?.cancel()
            expiry = Task { [weak self] in
                // Explanations of many things take longer to read.
                try? await Task.sleep(for: .seconds(self?.callouts.isEmpty == false ? 240 : 60))
                if !Task.isCancelled { self?.remove { $0.life == .pointer } }
            }
        }
        if let last = groups.indices.last, groups[last].name == request, groups[last].life == life {
            groups[last].layers.append(layer)
            if let more = holding?.anchors { groups[last].hold?.anchors += more }
            if groups[last].hold == nil { groups[last].hold = holding }
        } else { groups.append(Group(name: request, layers: [layer], life: life, hold: holding)) }
        watch()
    }

    // MARK: - Letting go

    /// Without items the marks belong to the window as a whole.
    private static func hold(_ app: NSRunningApplication, _ items: [ScreenElement] = []) -> Hold? {
        if !items.isEmpty, items.allSatisfy({ $0.role == "AXMenuBarItem" }) { return Hold(app: app, window: nil, frame: .zero, title: "", anchors: items) }
        guard let window = front(app.processIdentifier), let frame = AX.frame(window) else { return Hold(app: app, window: nil, frame: .zero, title: "", anchors: items) }
        return Hold(app: app, window: window, frame: frame, title: AX.string(window, kAXTitleAttribute) ?? "", anchors: items)
    }

    nonisolated private static func front(_ pid: pid_t) -> AXUIElement? {
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.3)
        return AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute)
    }

    /// Looks ten times a second whether each mark still sits on what it was drawn for.
    private func watch() {
        guard watcher == nil, groups.contains(where: { $0.hold != nil }) else { return }
        watcher = Task { [weak self] in
            var misses: [UUID: Int] = [:], turn = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self else { return }
                let held = groups.compactMap { group in group.hold.map { (group.id, $0) } }
                guard !held.isEmpty else { watcher = nil; return }
                turn += 1
                for (id, held) in held {
                    var hold = held
                    if FrontApp.shared.target != hold.app || touched(hold) { remove { $0.id == id }; continue }
                    if !hold.knowsTab {
                        if hold.window != nil, DesktopController.browsers.contains(hold.app.bundleIdentifier ?? "") { hold.tab = await UndoJournal.tabs(hold.app).selected }
                        guard let index = groups.firstIndex(where: { $0.id == id }) else { continue }
                        groups[index].hold?.tab = hold.tab
                        groups[index].hold?.knowsTab = true
                    }
                    let state = await Self.look(hold, turn: turn)
                    guard !Task.isCancelled else { return }
                    switch state {
                    case .same: misses[id] = 0
                    case .renamed(let title):
                        misses[id] = 0
                        if let index = groups.firstIndex(where: { $0.id == id }) { groups[index].hold?.title = title }
                    case .moved: remove { $0.id == id }
                    case .silent:
                        // A busy app may miss one question.
                        misses[id, default: 0] += 1
                        if misses[id]! >= 3 { remove { $0.id == id } }
                    }
                }
            }
        }
    }

    /// The user scrolled over the window or clicked the marked thing itself.
    private func touched(_ hold: Hold) -> Bool {
        let age = ProcessInfo.processInfo.systemUptime - hold.since, mouse = NSEvent.mouseLocation
        let point = CGPoint(x: mouse.x, y: (NSScreen.screens.first?.frame.height ?? 0) - mouse.y)
        func recent(_ type: CGEventType) -> Bool { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: type) < min(0.25, age) }
        if hold.window != nil, hold.frame.contains(point), recent(.scrollWheel) { return true }
        return recent(.leftMouseDown) && (hold.anchors.map(\.frame) + hold.areas).contains { $0.insetBy(dx: -8, dy: -8).contains(point) }
    }

    private enum Look: Sendable { case same, moved, silent, renamed(String) }

    nonisolated private static func look(_ hold: Hold, turn: Int) async -> Look {
        await Task.detached(priority: .userInitiated) { () -> Look in
            if let window = hold.window {
                guard let now = front(hold.app.processIdentifier) else { return .silent }
                guard CFEqual(now, window), AX.frame(window) == hold.frame else { return .moved }
            }
            if let tab = hold.tab {
                AXUIElementSetMessagingTimeout(tab, 0.2)
                if AX.value(tab, kAXValueAttribute) as? Int == 0 { return .moved }
            }
            // A few each time, so a long list costs no more than a short one.
            let some = (0..<min(3, hold.anchors.count)).map { hold.anchors[(turn * 3 + $0) % hold.anchors.count] }
            for item in some {
                AXUIElementSetMessagingTimeout(item.element, 0.2)
                guard let frame = AX.frame(item.element) else { return .silent }
                if abs(frame.minX - item.frame.minX) > 3 || abs(frame.minY - item.frame.minY) > 3 { return .moved }
            }
            // A page in another tab keeps its places, so a new title means looking closer.
            guard let window = hold.window, let title = AX.string(window, kAXTitleAttribute), title != hold.title else { return .same }
            // Nothing to look at more closely. Only browsers name the page in the title; other apps count or show progress there.
            if some.isEmpty { return DesktopController.browsers.contains(hold.app.bundleIdentifier ?? "") && pageName(title) != pageName(hold.title) ? .moved : .renamed(title) }
            let root = AXUIElementCreateApplication(hold.app.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.3)
            return some.allSatisfy { !ScreenReader.isOnTop($0, in: root) } ? .moved : .renamed(title)
        }.value
    }

    /// "(3) Inbox" and "(4) Inbox" are the same page.
    nonisolated static func pageName(_ title: String) -> String {
        BrowserTabs.plain(title).replacingOccurrences(of: #"^\(\d+\+?\) "#, with: "", options: .regularExpression)
    }

    private func remove(_ goes: (Group) -> Bool) {
        // A card about numbers means nothing without them.
        if AnswerCard.shared.isLegend, groups.contains(where: { !$0.numbers.isEmpty && goes($0) }) { AnswerCard.shared.hide() }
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

    /// Numbers or outlines several things at once. Each frame is the whole card
    /// of a video or result, or the control itself.
    func mark(_ items: [(item: ScreenElement, frame: CGRect)], numbered: Bool, small: Bool = false, in app: NSRunningApplication) {
        guard let first = items.first, var hold = Self.hold(app, items.map(\.item)) else { return }
        hold.areas = items.map(\.frame)
        holding = hold
        defer { holding = nil }
        let animated = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for (index, entry) in items.enumerated() {
            guard let screen = Self.screen(at: CGPoint(x: entry.frame.midX, y: entry.frame.midY)) ?? Self.screen(at: first.frame.origin), let root = canvas(for: screen) else { continue }
            let box = entry.frame.applying(Self.flip(screen))
            let layer = numbered ? Self.badge(index + 1, on: box, small: small, scale: screen.backingScaleFactor) : Self.outline(box, scale: screen.backingScaleFactor)
            if animated {
                let pop = CABasicAnimation(keyPath: "opacity")
                pop.fromValue = 0
                pop.toValue = 1
                pop.duration = 0.18
                pop.beginTime = CACurrentMediaTime() + Double(min(index, 12)) * 0.03
                pop.fillMode = .backwards
                layer.add(pop, forKey: "in")
            }
            add(layer, to: root, life: .pointer)
        }
        if numbered, let last = groups.indices.last { (groups[last].numbers, groups[last].isSmall) = (items.map(\.item), small) }
    }

    /// An arrow with its words for a few things. Many things get numbers, and a card says what each one is.
    func explain(_ item: ScreenElement, frame: CGRect, note: String, in app: NSRunningApplication) {
        callouts.append((item, frame, note))
        guard Self.wantsAll(request) || callouts.count > 4 else {
            // A label that would cover the new thing moves away, with everything that is pointed at known.
            let covered = taken.contains { $0.insetBy(dx: -6, dy: -6).intersects(frame) }
            if covered { remove { $0.name == request && $0.life == .pointer }; taken = callouts.map { $0.frame.insetBy(dx: -4, dy: -4) } }
            for callout in covered ? callouts : callouts.suffix(1) { draw(.arrow, around: callout.frame, note: callout.note, on: callout.item, in: app) }
            return
        }
        // The first arrows of a longer explanation become numbers too.
        if groups.contains(where: { $0.name == request && $0.life == .pointer && $0.numbers.isEmpty }) { remove { $0.name == request && $0.life == .pointer } }
        for index in numbers.count..<callouts.count { number(callouts[index], index + 1, in: app) }
        AnswerCard.shared.show(title: "On your screen", rows: callouts.map { $0.note.isEmpty ? $0.item.label : $0.note.replacingOccurrences(of: "|", with: " ") }, legend: true, avoiding: callouts.map(\.frame))
        nextStart = .now + .milliseconds(90)
    }

    /// "Explain every element" is about all of them, before the first one is drawn.
    nonisolated static func wantsAll(_ request: String) -> Bool {
        request.range(of: #"\b(every\w*|each|all (the|of|these|those)|elements|walk me through|tour)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private func number(_ callout: (item: ScreenElement, frame: CGRect, note: String), _ number: Int, in app: NSRunningApplication) {
        guard let screen = Self.screen(at: CGPoint(x: callout.frame.midX, y: callout.frame.midY)), let root = canvas(for: screen) else { return }
        holding = Self.hold(app, [callout.item])
        defer { holding = nil }
        let box = callout.frame.applying(Self.flip(screen)), layer = CALayer()
        layer.addSublayer(Self.outline(box, scale: screen.backingScaleFactor, thin: true))
        layer.addSublayer(Self.badge(number, on: box, small: true, scale: screen.backingScaleFactor))
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let pop = CABasicAnimation(keyPath: "opacity")
            (pop.fromValue, pop.toValue, pop.duration) = (0, 1, 0.2)
            layer.add(pop, forKey: "in")
        }
        add(layer, to: root, life: .pointer)
        if let last = groups.indices.last { groups[last].numbers.append(callout.item); groups[last].isSmall = true }
    }

    private static func badge(_ number: Int, on box: CGRect, small: Bool, scale: CGFloat) -> CALayer {
        let text = NSAttributedString(string: "\(number)", attributes: [.font: NSFont.systemFont(ofSize: small ? 11 : 18, weight: .bold), .foregroundColor: NSColor.white])
        let size = text.size(), side: CGFloat = small ? 18 : 32, width = max(side, ceil(size.width) + (small ? 8 : 18))
        let layer = CALayer(), label = CATextLayer()
        // Inside the corner of a large card, and beside the start of a small control.
        let inside = box.width > 90 && box.height > 60
        layer.frame = CGRect(x: inside ? box.minX + 8 : max(4, box.minX - width - 6), y: inside ? box.maxY - side - 8 : box.midY - side / 2, width: width, height: side)
        // Dense toolbars leave no room beside a control, so a small number sits on its corner.
        if small { layer.frame.origin = CGPoint(x: max(2, box.minX - width / 3), y: box.maxY - side * 0.7) }
        layer.cornerRadius = small ? 5 : side / 2
        layer.backgroundColor = NSColor(numberColor).cgColor
        layer.borderColor = .white
        layer.borderWidth = small ? 1 : 2
        layer.shadowColor = .black
        layer.shadowOpacity = 0.45
        layer.shadowRadius = 5
        layer.shadowOffset = .zero
        label.string = text
        label.contentsScale = scale
        label.alignmentMode = .center
        label.frame = CGRect(x: 0, y: (side - size.height) / 2, width: width, height: size.height)
        layer.addSublayer(label)
        return layer
    }

    private static func outline(_ box: CGRect, scale: CGFloat, thin: Bool = false) -> CALayer {
        let layer = CAShapeLayer(), box = box.insetBy(dx: thin ? -2 : -4, dy: thin ? -2 : -4)
        layer.path = CGPath(roundedRect: box, cornerWidth: min(12, box.height / 2), cornerHeight: min(12, box.height / 2), transform: nil)
        layer.fillColor = nil
        layer.strokeColor = CGColor(srgbRed: 0.1, green: 0.78, blue: 0.7, alpha: 1)
        layer.lineWidth = 3.5
        if thin { (layer.lineWidth, layer.strokeColor) = (1.5, NSColor(numberColor).blended(withFraction: 0.3, of: .white)?.cgColor) }
        layer.contentsScale = scale
        layer.shadowColor = .black
        layer.shadowOpacity = 0.5
        layer.shadowRadius = 2
        layer.shadowOffset = .zero
        return layer
    }

    /// The frame uses Accessibility coordinates. Nil means the middle of the main screen.
    /// The item is what the mark belongs to.
    func draw(_ shape: Shape, around frame: CGRect?, note: String = "", on item: ScreenElement? = nil, in app: NSRunningApplication? = nil) {
        holding = app.flatMap { Self.hold($0, item.map { [$0] } ?? []) }
        defer { holding = nil }
        guard let screen = frame.map({ Self.screen(at: CGPoint(x: $0.midX, y: $0.midY)) }) ?? NSScreen.main else { return }
        let area = CGRect(origin: .zero, size: screen.frame.size).applying(Self.flip(screen).inverted())
        // Marks on words stay like a drawing; pointers leave with the next request.
        func put(_ line: String) {
            guard let sketch = Sketch(line, bounds: area.insetBy(dx: -200, dy: -200)) else { return }
            draw(sketch, on: screen, life: [.highlight, .underline].contains(shape) ? .marking : .pointer) { Self.flip($0) }
        }
        func say(beside target: CGRect, tail: CGPoint?) {
            guard !note.isEmpty else { return }
            let words = String(note.prefix(300)), box = Self.room(for: words)
            let place = Self.free(box, beside: target, gap: 26, in: area.insetBy(dx: 12, dy: 12), taken: taken)
            let tip = Self.nearest(CGPoint(x: place.midX, y: place.midY), on: target.insetBy(dx: -4, dy: -4))
            taken += [place, target]
            put("bubble \(Int(place.minX)) \(Int(place.minY)) \(Int(box.width)) \(tail == nil ? "none none" : "\(Int(tip.x)) \(Int(tip.y))") \(words)")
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
            if !note.isEmpty {
                // The words stand on free ground, and the arrow runs from them to the edge of the thing.
                let box = Self.room(for: note), target = frame.insetBy(dx: -4, dy: -4)
                let place = Self.free(box, beside: target, gap: 44, in: area.insetBy(dx: 12, dy: 12), taken: taken)
                let start = Self.nearest(CGPoint(x: target.midX, y: target.midY), on: place.insetBy(dx: -3, dy: -3)), tip = Self.nearest(start, on: target.insetBy(dx: -5, dy: -5))
                if let root = canvas(for: screen) { add(Self.outline(frame.applying(Self.flip(screen)), scale: screen.backingScaleFactor), to: root, life: .pointer) }
                taken += [place, target]
                put("teal arrow \(Int(start.x)) \(Int(start.y)) \(Int(tip.x)) \(Int(tip.y))")
                return put("bubble \(Int(place.minX)) \(Int(place.minY)) \(Int(box.width)) none none \(note.prefix(300))")
            }
            // Comes from the side with more room.
            let up = frame.midY < area.midY, side: CGFloat = frame.midX > area.midX ? -1 : 1
            let tip = CGPoint(x: frame.midX, y: up ? frame.maxY + 7 : frame.minY - 7)
            let start = CGPoint(x: tip.x + 95 * side, y: tip.y + (up ? 95 : -95))
            put("teal arrow \(Int(start.x)) \(Int(start.y)) \(Int(tip.x)) \(Int(tip.y))")
        case .note: say(beside: frame, tail: frame.origin)
        case .highlight: put("highlight \(x - 3) \(y - 1) \(max(w, 4) + 6) \(max(h, 4) + 2)")
        case .underline: put("teal underline \(x) \(y + h + 1) \(max(w, 8))")
        }
    }

    /// The closest point of a frame.
    nonisolated static func nearest(_ point: CGPoint, on frame: CGRect) -> CGPoint {
        CGPoint(x: min(max(point.x, frame.minX), frame.maxX), y: min(max(point.y, frame.minY), frame.maxY))
    }

    /// Room for words near a thing, away from what is already marked. Below comes first, then above and the sides.
    nonisolated static func free(_ size: CGSize, beside target: CGRect, gap: CGFloat, in area: CGRect, taken: [CGRect]) -> CGRect {
        var best = CGRect(origin: target.origin, size: size), lowest = CGFloat.infinity
        for (ring, far) in [gap, gap + 50, gap + 110, gap + 190, gap + 290].enumerated() {
            let below = target.maxY + far, above = target.minY - far - size.height, right = target.maxX + far, left = target.minX - far - size.width
            let middle = CGPoint(x: target.midX - size.width / 2, y: target.midY - size.height / 2)
            let spots = [CGPoint(x: middle.x, y: below), CGPoint(x: middle.x, y: above), CGPoint(x: right, y: middle.y), CGPoint(x: left, y: middle.y),
                         CGPoint(x: right, y: below), CGPoint(x: left, y: below), CGPoint(x: right, y: above), CGPoint(x: left, y: above)]
            for (order, spot) in spots.enumerated() {
                let x = min(max(spot.x, area.minX), max(area.minX, area.maxX - size.width)), y = min(max(spot.y, area.minY), max(area.minY, area.maxY - size.height))
                let frame = CGRect(x: x, y: y, width: size.width, height: size.height)
                func shared(_ other: CGRect) -> CGFloat { let both = frame.insetBy(dx: -8, dy: -8).intersection(other); return both.isNull ? 0 : 1000 + both.width * both.height }
                // An arrow across another thing seems to point at that one.
                let from = nearest(CGPoint(x: target.midX, y: target.midY), on: frame), to = nearest(from, on: target)
                let crossed = taken.contains { other in other != target && (1..<12).contains { step in let t = CGFloat(step) / 12; return other.contains(CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)) } }
                let cost = shared(target.insetBy(dx: -gap / 2, dy: -gap / 2)) * 4 + (crossed ? 900 : 0) + taken.reduce(0) { $0 + shared($1) } + CGFloat(ring * 90 + order * 8)
                if cost < lowest { (best, lowest) = (frame, cost) }
            }
        }
        return best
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
