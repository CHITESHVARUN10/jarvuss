import AppKit
import ApplicationServices

/// The videos, results and posts on a page: numbered, outlined or opened
/// without asking a model.
@MainActor
enum PageEntries {
    typealias Entry = (item: ScreenElement, frame: CGRect)

    /// What can be seen now, in reading order, each with its whole card.
    static func visible(_ noun: String, in app: NSRunningApplication) async -> [Entry] {
        AX.wake(app.processIdentifier)
        let pid = app.processIdentifier
        if ["", "result", "link"].contains(noun.lowercased()), let page = await WebPage.address(app), WebPage.isResults(page) {
            let results = await SearchResults.visible(in: app, page: page)
            if !results.isEmpty { return results.map { (SearchResults.item($0), $0.item.frame) } }
        }
        let controls = await ControlTools.controls(pid, limit: 400)
        let wantsVideos = noun.lowercased().contains("video") || noun.lowercased().contains("thumbnail")
        return await Task.detached(priority: .userInitiated) { () -> [Entry] in
            let root = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root, 0.3)
            guard let window = AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute), let bounds = AX.frame(window) else { return [] }
            var entries = ControlTools.Screen.sorted(controls.filter(\.isEntry), in: bounds)
            if wantsVideos {
                // A shelf, channel or playlist also has a headline.
                let videos = entries.filter { isVideo(address($0.element)) }
                if !videos.isEmpty { entries = videos }
            }
            let page = entries.first.flatMap { area($0.element) }.map { $0.intersection(bounds) } ?? bounds
            let cards = entries.map { ($0, card($0, among: entries, page: page, in: root)) }
            let top = header(over: cards.map(\.1), controls.filter { !$0.isEntry }.map(\.frame), page: page)
            let open = CGRect(x: page.minX, y: top, width: page.width, height: max(0, page.maxY - top))
            return cards.compactMap { item, whole in
                guard item.frame.midY > top else { return nil }
                let seen = whole.intersection(open)
                // A headline peeking out under the edge is not something the user can see.
                guard !seen.isNull, seen.height >= min(44, whole.height * 0.5) else { return nil }
                return (item, seen)
            }
        }.value
    }

    /// Where a bar that stays at the top of the page ends. Its buttons lie across
    /// the edges of the cards that scroll under it, which no part of a card does.
    nonisolated static func header(over cards: [CGRect], _ controls: [CGRect], page: CGRect) -> CGFloat {
        let across = controls.filter { control in
            control.midY > page.minY && control.midY < page.minY + page.height * 0.3 && control.width < page.width * 0.9
                && cards.contains { $0.intersects(control) && !$0.insetBy(dx: -6, dy: -6).contains(control) && !control.contains($0) }
        }
        return across.count > 1 ? across.map(\.maxY).max()! : page.minY
    }

    nonisolated static func isVideo(_ address: String) -> Bool {
        address.range(of: #"(?i)/watch\?|/shorts/|/videos?/|youtu\.be/|vimeo\.com/\d|/clip/"#, options: .regularExpression) != nil
    }

    nonisolated private static func address(_ element: AXUIElement) -> String {
        (AX.value(element, kAXURLAttribute) as? URL)?.absoluteString ?? ""
    }

    /// The part of the window that shows the page.
    nonisolated private static func area(_ element: AXUIElement) -> CGRect? {
        var current: AXUIElement? = element, found: CGRect?
        for _ in 0..<60 {
            guard let item = current else { break }
            if AX.string(item, kAXRoleAttribute) == "AXWebArea" { found = AX.frame(item) }
            current = AX.element(item, kAXParentAttribute)
        }
        return found
    }

    /// The largest box around the headline that holds no other headline.
    nonisolated private static func card(_ item: ScreenElement, among all: [ScreenElement], page: CGRect, in app: AXUIElement) -> CGRect {
        let others = all.filter { !CFEqual($0.element, item.element) }.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) }
        var best = item.frame, current = AX.element(item.element, kAXParentAttribute)
        for _ in 0..<9 {
            guard let element = current, let frame = AX.frame(element), AX.string(element, kAXRoleAttribute) != "AXWebArea",
                  !others.contains(where: frame.contains), frame.width <= page.width * 0.96, frame.height <= page.height * 0.75 else { break }
            if frame.contains(CGPoint(x: item.frame.midX, y: item.frame.midY)), frame.width * frame.height > best.width * best.height { best = frame }
            current = AX.element(element, kAXParentAttribute)
        }
        guard best.height < item.frame.height + 30 else { return best }
        // Browsers leave plain boxes out, so the picture above or beside the headline is looked up on screen.
        let title = item.frame
        for spot in [CGPoint(x: title.minX + min(title.width, 300) / 2, y: title.minY - 36), CGPoint(x: title.minX - 48, y: title.midY + 20)] where page.contains(spot) {
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(app, Float(spot.x), Float(spot.y), &hit) == .success, var part = hit else { continue }
            for _ in 0..<5 {
                if let frame = AX.frame(part), frame.height >= 60, frame.width >= 80, frame.width < page.width * 0.7, frame.height < page.height * 0.8,
                   !others.contains(where: frame.contains), !frame.intersects(title.insetBy(dx: 8, dy: 8)) { return best.union(frame) }
                guard let up = AX.element(part, kAXParentAttribute) else { break }
                part = up
            }
        }
        return best
    }

    static func mark(_ noun: String, numbered: Bool) async -> ControllerResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = FrontApp.shared.target else { return ControllerResult(message: "Open a page first.", success: false) }
        // "Number them" keeps to what was marked a moment ago.
        let things = noun.isEmpty ? "things" : noun
        let found = await visible(noun, in: app)
        guard !found.isEmpty, !Task.isCancelled, FrontApp.shared.target == app else { return ControllerResult(message: "I can’t find \(things) in \(app.localizedName ?? "this app").", success: false) }
        show(found, numbered: numbered, in: app)
        let count = found.count == 1 ? "one" : "\(found.count)"
        return ControllerResult(message: numbered ? "Numbered \(count). Say “open number 1”." : "Outlined \(count).", success: true, verification: .verified)
    }

    /// Every button, link and field in view, for when a name is not enough.
    static func markControls(_ kind: String) async -> ControllerResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = FrontApp.shared.target, !DesktopController.isTerminal(app) else { return ControllerResult(message: "Open an app with buttons first.", success: false) }
        if AX.wake(app.processIdentifier) { try? await Task.sleep(for: .milliseconds(800)) }
        let found = await controls(kind, in: app)
        guard !found.isEmpty, !Task.isCancelled, FrontApp.shared.target == app else {
            return ControllerResult(message: "I can’t find \(kind.isEmpty ? "controls" : kind + "s") in \(app.localizedName ?? "this app").", success: false)
        }
        show(found, numbered: true, small: true, in: app)
        return ControllerResult(message: "Numbered \(found.count). Say “click 1” or another number.", success: true, verification: .verified)
    }

    private static func controls(_ kind: String, in app: NSRunningApplication) async -> [Entry] {
        let pid = app.processIdentifier, all = await ControlTools.controls(pid, limit: 400, nameless: true)
        return await Task.detached(priority: .userInitiated) { () -> [Entry] in
            let root = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root, 0.3)
            guard let window = AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute), let bounds = AX.frame(window) else { return [] }
            let wanted = distinct(all.filter { fits($0.role, kind) && bounds.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) })
            return ControlTools.Screen.sorted(wanted, in: bounds).prefix(99).filter { ScreenReader.isOnTop($0, in: root) }.map { ($0, $0.frame) }
        }.value
    }

    nonisolated static func fits(_ role: String, _ kind: String) -> Bool {
        switch kind {
        case "link": role == "AXLink"
        case "field": ScreenReader.isField(role)
        case "button": ["AXButton", "AXToolbarButton", "AXMenuButton", "AXPopUpButton"].contains(role)
        // A row or picture is usually the box around a control that has its own number.
        default: ScreenReader.interactive.contains(role) && !["AXImage", "AXCell", "AXMenuBarItem", "AXIncrementor"].contains(role)
        }
    }

    /// A button inside a link of the same size is one target.
    nonisolated static func distinct(_ items: [ScreenElement]) -> [ScreenElement] {
        var kept: [ScreenElement] = []
        for item in items.sorted(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) {
            let isBox = item.role == "AXRow" && kept.contains { item.frame.contains($0.frame) }
            if !isBox, !kept.contains(where: { abs($0.frame.midX - item.frame.midX) < 10 && abs($0.frame.midY - item.frame.midY) < 10 }) { kept.append(item) }
        }
        return kept
    }

    static func show(_ entries: [Entry], numbered: Bool, small: Bool = false, in app: NSRunningApplication) {
        LinkOpener.forgetChoices()
        let marks = ScreenMarks.shared
        marks.begin(numbered ? "numbers" : "outlines")
        marks.mark(entries, numbered: numbered, small: small, in: app)
        UndoJournal.shared.record("drawing", minor: true) { marks.undo(numbered ? "numbers" : "outlines") }
    }

    /// Minus one is the last.
    static func open(_ place: Int, _ noun: String) async -> ControllerResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = FrontApp.shared.target else { return ControllerResult(message: "Open a page first.", success: false) }
        var items = ScreenMarks.shared.numbers
        // Without numbers on screen, "click 2" is the key or page with that name.
        if items.isEmpty, noun.isEmpty { return await LiveControl.shared.click("\(place)", noun: "") }
        if items.isEmpty { items = await visible(noun, in: app).map(\.item) }
        let index = place < 0 ? items.count - 1 : place - 1
        guard items.indices.contains(index) else {
            return ControllerResult(message: items.isEmpty ? "I can’t find a \(noun) on this page." : "I can’t find number \(place). I see \(items.count).", success: false)
        }
        ScreenMemory.shared.begin()
        ScreenMemory.shared.remember(items[index], in: app, request: noun)
        if ScreenMarks.shared.numbersAreSmall { _ = ScreenMarks.shared.clear(named: "numbers") }
        if let result = await LinkOpener.choose(items[index], in: app) { return result }
        return await LiveControl.shared.press(items[index], in: app)
    }
}
