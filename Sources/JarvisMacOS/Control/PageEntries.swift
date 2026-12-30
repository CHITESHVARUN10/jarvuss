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
            return entries.compactMap { item in
                let whole = card(item, among: entries, page: page, in: root), seen = whole.intersection(page)
                // A headline peeking out under the edge is not something the user can see.
                guard !seen.isNull, seen.height >= min(44, whole.height * 0.5) else { return nil }
                return (item, seen)
            }
        }.value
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

    static func show(_ entries: [Entry], numbered: Bool, in app: NSRunningApplication) {
        let marks = ScreenMarks.shared
        marks.begin(numbered ? "numbers" : "outlines")
        marks.mark(entries, numbered: numbered, in: app)
        UndoJournal.shared.record("drawing", minor: true) { marks.undo(numbered ? "numbers" : "outlines") }
    }

    /// Minus one is the last.
    static func open(_ place: Int, _ noun: String) async -> ControllerResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = FrontApp.shared.target else { return ControllerResult(message: "Open a page first.", success: false) }
        var items = ScreenMarks.shared.numbers
        if items.isEmpty { items = await visible(noun, in: app).map(\.item) }
        let index = place < 0 ? items.count - 1 : place - 1
        guard items.indices.contains(index) else {
            return ControllerResult(message: items.isEmpty ? "I can’t find a \(noun) on this page." : "I can’t find number \(place). I see \(items.count).", success: false)
        }
        ScreenMemory.shared.begin()
        ScreenMemory.shared.remember(items[index], in: app, request: noun)
        return await LiveControl.shared.press(items[index], in: app)
    }
}
