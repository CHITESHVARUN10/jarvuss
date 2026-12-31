import AppKit
import ApplicationServices

/// What the last click brought up, such as the menu under a profile picture. The next
/// words most likely mean something in there: "account" after "open my profile picture"
/// is that menu's Account, and never an app that sounds like it. Kept in memory only.
@MainActor
final class JustOpened {
    static let shared = JustOpened()
    private var items: [ScreenElement] = [], pid: pid_t = 0, at = Date.distantPast
    private var reading: Task<Void, Never>?

    /// Every control before the click, by identity. A list read while the user spoke is good enough.
    static func before(_ app: NSRunningApplication) async -> Set<CFHashCode> {
        let items = if let ahead = await ScreenAhead.shared.take(.controls, app.processIdentifier, keeps: true) { ahead }
            else { await ControlTools.controls(app.processIdentifier, limit: 600) }
        return Set(items.map { CFHash($0.element) })
    }

    /// Looks for what is new after a click. Runs beside everything else.
    func watch(_ app: NSRunningApplication, before: Set<CFHashCode>) {
        reading?.cancel()
        (items, pid) = ([], app.processIdentifier)
        guard !before.isEmpty else { return reading = nil }
        let title = Self.title(app)
        reading = Task { [weak self] in
            for pause in [200, 300, 500] {
                try? await Task.sleep(for: .milliseconds(pause))
                guard !Task.isCancelled else { return }
                let now = await ControlTools.controls(app.processIdentifier, limit: 600)
                guard !Task.isCancelled, let self else { return }
                // Another page is not a menu: everything on it is new.
                guard Self.title(app) == title else { return }
                let new = now.filter { $0.role != "AXMenuBarItem" && !before.contains(CFHash($0.element)) }
                guard new.count <= 45 else { return }
                if !new.isEmpty { return (items, at) = (new, Date()) }
            }
        }
    }

    func forget() { reading?.cancel(); reading = nil; items = [] }

    /// The new controls that are still there.
    func current(in app: NSRunningApplication?) async -> [ScreenElement] {
        await reading?.value
        guard let app, app.processIdentifier == pid, Date().timeIntervalSince(at) < 120 else { return [] }
        return items.filter { AX.frame($0.element).map { $0.width > 2 && $0.height > 2 } == true }
    }

    /// The one new control these words name.
    func match(_ text: String) async -> ScreenElement? {
        guard let goal = Self.goal(text) else { return nil }
        return Self.pick(goal, from: await current(in: FrontApp.shared.target))
    }

    /// "Open my profile" clicked the profile picture, and the menu under it has Profile. That is the step still missing.
    func next(for request: String, after clicked: String) async -> ScreenElement? {
        guard Self.leadsOn(request), let goal = Self.goal(request), Self.bare(clicked) != goal else { return nil }
        let found = Self.pick(goal, from: await current(in: FrontApp.shared.target))
        return found.flatMap { Self.bare($0.label) == goal ? $0 : nil }
    }

    /// The user wants to get somewhere, not only a menu or picture clicked.
    nonisolated static func leadsOn(_ request: String) -> Bool {
        // "The songs behind my picture" are wanted, and the picture is only the way there.
        let wanted = request.replacingOccurrences(of: #"(?i)\b(?:behind|under|inside|through|via) (?:(?:the|my|that|this) )?(?:\w+ )?(?:menu|picture|photo|icon|avatar|logo|image|drop ?down|panel|button|list)\b"#, with: "", options: .regularExpression)
        return wanted.range(of: #"(?i)^\W*(?:(?:please|now|then|and|ok|okay|can you|could you|i want(?: you)? to|i(?: would|['’]d) like(?: you)? to|jarvis)\W+)*(?:open|go(?: back)? to|take me to|bring me to|show(?: me)?|see|view|switch to|get to)\b"#, options: .regularExpression) != nil
            && wanted.range(of: #"(?i)\b(?:menu|picture|photo|icon|avatar|logo|image|drop ?down|panel|button|list)\b"#, options: .regularExpression) == nil
    }

    /// "Open my account in the panel" is about "account".
    nonisolated static func goal(_ text: String) -> [String]? {
        var words = LiveEndpoint.words(text.components(separatedBy: "\n")[0]).joined(separator: " ")
        for pattern in [#"^(?:(?:please|now|then|and|ok|okay|can you|could you|i want(?: you)? to|jarvis) )+"#,
                        #"^(?:open(?: up)?|click(?: on)?|tap(?: on)?|press(?: on)?|hit|select|choose|pick|go(?: back)? to|go(?: back)? into|take me to|bring me to|show(?: me)?|view|switch to|get to) "#,
                        #"^(?:(?:on|the|my|your|that|this|a|an) )+"#, #" (?:please|jarvis|now)$"#,
                        #" (?:in|on|from|inside|under) (?:the|that|this|my) (?:[a-z]+ )?(?:panel|menu|pop ?up|list|drop ?down|sidebar)$"#,
                        #" (?:button|link|option|page|section|item|entry)$"#] {
            words = words.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        let goal = bare(words)
        guard (1...5).contains(goal.count), ScreenNames.bare(words) != nil, !goal.contains("and"), !goal.contains("then"), goal != ["open"], goal != ["click"] else { return nil }
        return goal
    }

    /// Accounts and account are one word to the ear.
    nonisolated static func bare(_ label: String) -> [String] {
        LiveEndpoint.words(label).map { $0.count > 3 && $0.hasSuffix("s") && !$0.hasSuffix("ss") ? String($0.dropLast()) : $0 }
    }

    /// The exact name first, then one that begins with it: "Account, opens in a new tab".
    nonisolated static func pick(_ goal: [String], from items: [ScreenElement]) -> ScreenElement? {
        func only(_ found: [ScreenElement]) -> ScreenElement? {
            // A link and the picture inside it are one target.
            var distinct: [ScreenElement] = []
            for item in found where !distinct.contains(where: { $0.frame.insetBy(dx: -4, dy: -4).contains(item.frame) || item.frame.insetBy(dx: -4, dy: -4).contains($0.frame) }) { distinct.append(item) }
            return distinct.count == 1 ? distinct[0] : nil
        }
        let pool = items.filter { !ScreenReader.isField($0.role) }, exact = pool.filter { bare($0.label) == goal }
        if !exact.isEmpty { return only(exact) }
        return only(pool.filter { let words = bare($0.label); return words.starts(with: goal) && words.count <= goal.count + 6 })
    }

    private static func title(_ app: NSRunningApplication) -> String {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.2)
        return AX.element(root, kAXFocusedWindowAttribute).flatMap { AX.string($0, kAXTitleAttribute) } ?? ""
    }
}
