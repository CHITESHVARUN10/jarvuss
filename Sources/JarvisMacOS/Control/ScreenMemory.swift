import AppKit
import ApplicationServices

/// The controls Jarvis pointed at or clicked a moment ago. After "where is the
/// search bar", "click on the search bar" and "click it" need no new search and
/// no model. Kept in memory only.
@MainActor
final class ScreenMemory {
    static let shared = ScreenMemory()
    private struct Entry { let item: ScreenElement, pid: pid_t, request: String, turn: Int, pointed: Bool, at = Date() }
    private var entries: [Entry] = []
    private var turn = 0

    /// Things remembered from here on belong to one new request.
    func begin() { turn += 1 }

    func remember(_ item: ScreenElement, in app: NSRunningApplication, request: String, pointed: Bool = false) {
        entries.removeAll { CFEqual($0.item.element, item.element) && $0.turn == turn }
        entries = entries.suffix(19) + [Entry(item: item, pid: app.processIdentifier, request: request, turn: turn, pointed: pointed)]
    }

    /// Jarvis showed where something is, so "click it" means that.
    var justPointed: Bool { entries.last.map { $0.pointed && Date().timeIntervalSince($0.at) < 45 } ?? false }

    /// The control these words mean, if it is still there under the same name.
    func recall(_ spoken: String, noun: String = "", in app: NSRunningApplication) -> ScreenElement? {
        let known = entries.filter { $0.pid == app.processIdentifier && Date().timeIntervalSince($0.at) < 600 }
        let words = Self.words("\(spoken) \(noun)")
        if Self.isPronoun(spoken) {
            guard let last = known.last, Date().timeIntervalSince(last.at) < 120 else { return nil }
            return only(known.filter { $0.turn == last.turn }, app)
        }
        guard let last = known.last(where: { Self.names(words, in: $0.request, of: $0.item.label) }) else { return nil }
        return only(known.filter { $0.turn == last.turn }, app)
    }

    /// Several marks from one request leave it open which one is meant.
    private func only(_ found: [Entry], _ app: NSRunningApplication) -> ScreenElement? {
        guard found.count == 1, let item = found.first?.item else { return nil }
        AXUIElementSetMessagingTimeout(item.element, 0.3)
        if item.role != "AXMenuBarItem" {
            // Another window of the same app may be in front by now.
            let root = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.3)
            guard let front = AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute),
                  let own = AX.element(item.element, kAXWindowAttribute), CFEqual(front, own),
                  let box = AX.frame(front), let place = AX.frame(item.element), box.contains(CGPoint(x: place.midX, y: place.midY)) else { return nil }
        }
        let names = [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue"].compactMap { AX.string(item.element, $0) }
        guard names.contains(item.label), let frame = AX.frame(item.element), frame.width > 2, frame.height > 2 else { return nil }
        return ScreenElement(element: item.element, label: item.label, role: item.role, frame: frame)
    }

    nonisolated static func isPronoun(_ spoken: String) -> Bool {
        spoken.lowercased().range(of: #"^(on )?(it|that|this|there|here|(the|that|this) one( (that )?(you|i) .+)?|(what|the \w+) (that )?you (just )?(marked|circled|showed( me)?|pointed( at| to)?|highlighted))( again)?$"#, options: .regularExpression) != nil
    }

    nonisolated static func words(_ text: String) -> [String] {
        let filler: Set<String> = ["the", "a", "an", "my", "on", "to", "please", "this", "that"]
        return text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { !filler.contains($0) }
    }

    /// "The profile picture and then YouTube Studio" named two things, and one click was only one of them.
    nonisolated static func names(_ wanted: [String], in request: String, of label: String) -> Bool {
        let several = request.range(of: #"(?i)\b(and|then|after)\b|,"#, options: .regularExpression) != nil
        return names(wanted, in: request) && (!several || Set(wanted).isSubset(of: words(label)))
    }

    /// Whether the earlier request spoke of the same thing in the same words.
    nonisolated static func names(_ wanted: [String], in request: String) -> Bool {
        // "The first thread" may be another one by now.
        let places: Set<String> = ["first", "second", "third", "fourth", "fifth", "last", "next", "previous", "other", "top", "bottom"]
        guard !wanted.isEmpty, places.isDisjoint(with: wanted), wanted != ["button"], wanted.joined().count > 3 else { return false }
        let said = words(request)
        guard said.count >= wanted.count else { return false }
        return (0...(said.count - wanted.count)).contains { Array(said[$0..<($0 + wanted.count)]) == wanted }
    }
}
