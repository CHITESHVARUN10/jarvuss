import AppKit
import ApplicationServices

/// What Jarvis changed, so "undo that" can put it back. Each request is one
/// entry. Nothing here is written to disk.
@MainActor
final class UndoJournal {
    static let shared = UndoJournal()
    private struct Step {
        /// Reads after "Undid": "moving Safari".
        let title: String
        /// Moving around, such as scrolling. Only undone when nothing else was changed.
        let isMinor: Bool
        let isTyping: Bool
        let undo: @MainActor () async -> Bool
    }
    private struct Request { var steps: [Step] = [], fixed: [String] = [], at = ProcessInfo.processInfo.systemUptime }
    private var requests: [Request] = []
    /// A request that changes nothing leaves the one before it in place.
    private var isNew = true
    private var isUndoing = false
    private static let lifetime = 600.0

    func begin() { isNew = true }

    /// The last request changed something that can be put back.
    var offersUndo: Bool { !isNew && !isUndoing && requests.last?.steps.contains { !$0.isMinor } == true }

    func record(_ title: String, minor: Bool = false, typing: Bool = false, _ undo: @escaping @MainActor () async -> Bool) {
        change { request in
            // Every line of a drawing asks for the same thing.
            guard typing || minor || !request.steps.contains(where: { $0.title == title }) else { return }
            request.steps.append(Step(title: title, isMinor: minor, isTyping: typing, undo: undo))
        }
    }

    /// Something that cannot be taken back, so Jarvis can say so.
    func cannotUndo(_ title: String) { change { if !$0.fixed.contains(title) { $0.fixed.append(title) } } }

    /// Return was pressed, so the words are no longer waiting in the field.
    func submitted() {
        guard !isNew, !isUndoing, let last = requests.indices.last else { return }
        requests[last].steps.removeAll(where: \.isTyping)
    }

    private func change(_ body: (inout Request) -> Void) {
        guard !isUndoing else { return }
        if isNew || requests.isEmpty { requests = requests.suffix(9) + [Request()]; isNew = false }
        requests[requests.count - 1].at = ProcessInfo.processInfo.systemUptime
        body(&requests[requests.count - 1])
    }

    /// Nil when Jarvis has nothing to undo, so the app in front can use its own Undo.
    func undo(spoken: Bool) async -> ControllerResult? {
        guard !isUndoing else { return ControllerResult(message: "Still undoing.", success: false) }
        let now = ProcessInfo.processInfo.systemUptime
        requests.removeAll { now - $0.at > Self.lifetime || $0.steps.isEmpty && $0.fixed.isEmpty }
        guard let last = requests.last else { return nil }
        // "Undo" after the user typed is about their own words, which the app takes back.
        if spoken, !NSApp.isActive, CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown) < now - last.at {
            return nil
        }
        requests.removeLast()
        isUndoing = true
        defer { isUndoing = false; isNew = true }
        let major = last.steps.filter { !$0.isMinor }
        var done: [String] = [], left: [String] = []
        for step in (major.isEmpty ? last.steps : major).reversed() {
            guard !Task.isCancelled else { left.append(step.title); continue }
            if await step.undo() { done.append(step.title) } else { left.append(step.title) }
        }
        let result = Self.summary(done: done, left: left + last.fixed)
        // File and control names stay on this Mac.
        LiveAgent.shared.tell("undo that", result.success ? "Jarvis undid the request before this one." : "That could not be undone.")
        return result
    }

    static func summary(done: [String], left: [String]) -> ControllerResult {
        func list(_ items: [String]) -> String {
            var unique: [String] = []
            for item in items where !unique.contains(item) { unique.append(item) }
            return ListFormatter.localizedString(byJoining: unique)
        }
        let parts = [done.isEmpty ? nil : "Undid \(list(done)).", left.isEmpty ? nil : "I can’t undo \(list(left))."].compactMap { $0 }
        return ControllerResult(message: parts.joined(separator: " "), success: !done.isEmpty, verification: left.isEmpty ? .verified : .submitted)
    }

    // MARK: - Typed text

    /// The field before Jarvis edited it.
    struct Caret {
        let app: NSRunningApplication, field: AXUIElement
        let before: String
        let activity = UserActivity()
    }

    static func caret(in app: NSRunningApplication) -> Caret? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.4)
        guard let field = AX.element(root, kAXFocusedUIElementAttribute) else { return nil }
        AXUIElementSetMessagingTimeout(field, 0.2)
        guard !ScreenReader.protected(field), let before = value(field) else { return nil }
        return Caret(app: app, field: field, before: before)
    }

    func typed(_ text: String, at caret: Caret?) {
        // Browsers can report a stale selection. Only undo a change we could identify.
        guard let caret, let after = Self.value(caret.field),
              let end = Self.range(caret.field)?.location,
              let change = Self.difference(caret.before, after, typed: text, end: end) else { return cannotUndo("typing") }
        record("typing", typing: true) { await Self.remove(text, at: caret, after: after, change: change) }
    }

    /// A cut or paste is taken back only while the same box still holds the same text.
    func edited(_ title: String, at caret: Caret?) async {
        guard let caret else { return cannotUndo(title) }
        let before = caret.before
        var after = before
        for _ in 0..<16 where after == before {
            try? await Task.sleep(for: .milliseconds(25))
            after = Self.value(caret.field) ?? before
        }
        guard after != before, !caret.activity.happened else { return cannotUndo(title) }
        record(title) {
            let root = AXUIElementCreateApplication(caret.app.processIdentifier)
            let activity = UserActivity()
            guard await Self.bringForward(caret.app), Self.value(caret.field) == after,
                  AX.element(root, kAXFocusedUIElementAttribute).map({ CFEqual($0, caret.field) }) == true,
                  !activity.happened, await Self.press("cmd+z", in: caret.app) else { return false }
            return await Self.wait { Self.value(caret.field) == before }
        }
    }

    private static func value(_ field: AXUIElement) -> String? {
        guard let count = AX.value(field, kAXNumberOfCharactersAttribute) as? Int, count < 20_000 else { return nil }
        return AX.string(field, kAXValueAttribute)
    }

    /// Where the typed words begin and which words they replaced.
    static func difference(_ before: String, _ after: String, typed: String, end: Int) -> (start: Int, replaced: String)? {
        guard !typed.isEmpty, before != after, end >= typed.utf16.count else { return nil }
        let old = before as NSString, new = after as NSString, length = typed.utf16.count, start = end - length
        guard start >= 0, end <= new.length, new.substring(with: NSRange(location: start, length: length)) == typed else { return nil }
        let head = new.substring(to: start), tail = new.substring(from: end)
        let gone = old.length - head.utf16.count - tail.utf16.count
        guard gone >= 0, old.substring(to: start) == head, old.substring(from: start + gone) == tail else { return nil }
        return (start, old.substring(with: NSRange(location: start, length: gone)))
    }

    private static func range(_ field: AXUIElement) -> CFRange? {
        var range = CFRange()
        guard let value = AX.value(field, kAXSelectedTextRangeAttribute), CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    /// Selects exactly what was typed and deletes it. Text that changed since is left alone.
    private static func remove(_ text: String, at caret: Caret, after: String, change: (start: Int, replaced: String)) async -> Bool {
        let field = caret.field, root = AXUIElementCreateApplication(caret.app.processIdentifier), activity = UserActivity()
        guard !DesktopController.isTerminal(caret.app), await bringForward(caret.app),
              value(field) == after, !activity.happened, !Task.isCancelled else { return false }
        AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        var focused = false
        for _ in 0..<20 where !focused {
            focused = AX.element(root, kAXFocusedUIElementAttribute).map { CFEqual($0, field) } ?? false
            if !focused { try? await Task.sleep(for: .milliseconds(25)) }
        }
        guard focused, !activity.happened, !Task.isCancelled, !DesktopController.passwordFieldFocused(caret.app) else { return false }
        var place = CFRange(location: change.start, length: text.utf16.count)
        guard let value = AXValueCreate(.cfRange, &place),
              AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, value) == .success else { return false }
        func isHere() -> Bool {
            FrontApp.shared.hasKeys(caret.app) && !activity.happened && !Task.isCancelled && !DesktopController.passwordFieldFocused(caret.app)
                && AX.element(root, kAXFocusedUIElementAttribute).map { CFEqual($0, field) } == true
        }
        var selected = false
        for _ in 0..<16 where !selected {
            // The same words may also stand somewhere else.
            selected = AX.string(field, kAXSelectedTextAttribute) == text && range(field).map { $0.location == place.location && $0.length == place.length } == true
            if !selected { try? await Task.sleep(for: .milliseconds(25)) }
        }
        guard selected, Self.value(field) == after, isHere(), await KeySender.press("delete") else { return false }
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(25))
            guard let now = range(field) else { continue }
            if now.length == 0, now.location == change.start {
                if !change.replaced.isEmpty {
                    guard isHere(), KeySender.write(change.replaced) else { return false }
                }
                return await wait { Self.value(field) == caret.before }
            }
        }
        return false
    }

    // MARK: - Helpers

    static func bringForward(_ app: NSRunningApplication) async -> Bool {
        guard !app.isTerminated else { return false }
        if FrontApp.shared.hasKeys(app) { return true }
        app.activate()
        return await wait { app.isActive }
    }

    static func wait(_ seconds: Double = 1, for check: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !check() {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return true
    }

    /// Presses a shortcut in the app where the change was made.
    static func press(_ combo: String, in app: NSRunningApplication) async -> Bool {
        guard await bringForward(app), !DesktopController.passwordFieldFocused(app), FrontApp.shared.hasKeys(app), !Task.isCancelled else { return false }
        return await KeySender.press(combo)
    }

    /// A box or switch that shows its state can be pressed once more.
    static func switchState(_ element: AXUIElement) -> Int? {
        guard let role = AX.string(element, kAXRoleAttribute), ["AXCheckBox", "AXSwitch"].contains(role) else { return nil }
        return AX.value(element, kAXValueAttribute) as? Int
    }

    func pressed(_ element: AXUIElement, label: String, before: Int?) {
        guard let before else { return }
        record("switching ‘\(label.prefix(40))’") {
            guard let now = Self.switchState(element) else { return false }
            if now == before { return true }
            AXUIElementPerformAction(element, kAXPressAction as CFString)
            return await Self.wait { Self.switchState(element) == before }
        }
    }

    /// A window's tabs. Browsers list them as radio buttons.
    struct Tabs: @unchecked Sendable {
        var all: [AXUIElement] = [], selected: AXUIElement?
        func has(_ tab: AXUIElement) -> Bool { all.contains { CFEqual($0, tab) } }
        func added(to old: Tabs) -> AXUIElement? {
            guard all.count == old.all.count + 1, let selected, !old.has(selected), old.all.allSatisfy(has) else { return nil }
            return selected
        }
    }

    static func tabs(_ app: NSRunningApplication) async -> Tabs {
        let pid = app.processIdentifier
        return await Task.detached {
            let root = AXUIElementCreateApplication(pid), deadline = ContinuousClock.now + .milliseconds(400)
            AXUIElementSetMessagingTimeout(root, 0.2)
            var tabs = Tabs()
            guard let window = AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute) else { return tabs }
            var queue = [window], index = 0
            while index < queue.count, index < 400, ContinuousClock.now < deadline {
                let item = queue[index]
                index += 1
                AXUIElementSetMessagingTimeout(item, 0.1)
                let role = AX.string(item, kAXRoleAttribute)
                if role == "AXRadioButton", AX.string(item, kAXSubroleAttribute) == "AXTabButton" {
                    tabs.all.append(item)
                    if AX.value(item, kAXValueAttribute) as? Int == 1 { tabs.selected = item }
                } else if role != "AXWebArea" { queue += AX.value(item, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
            }
            return tabs
        }.value
    }

    func openedTab(in app: NSRunningApplication, before: Tabs?) async {
        guard let before, !before.all.isEmpty else { return cannotUndo("opening a tab") }
        let activity = UserActivity()
        var opened: AXUIElement?
        for _ in 0..<12 where opened == nil {
            try? await Task.sleep(for: .milliseconds(60))
            let now = await Self.tabs(app)
            guard !activity.happened, !Task.isCancelled else { break }
            opened = now.added(to: before)
        }
        guard let tab = opened else { return cannotUndo("opening a tab") }
        let openedAt = ProcessInfo.processInfo.systemUptime, name = ScreenReader.name(tab)
        record("opening a tab") {
            let activity = UserActivity()
            guard CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown) >= ProcessInfo.processInfo.systemUptime - openedAt,
                  await Self.bringForward(app), AX.string(tab, kAXRoleAttribute) != nil, ScreenReader.name(tab) == name,
                  !activity.happened, !Task.isCancelled else { return false }
            if AX.value(tab, kAXValueAttribute) as? Int != 1 { AXUIElementPerformAction(tab, kAXPressAction as CFString) }
            // Only that tab is closed, whatever was opened since.
            for _ in 0..<12 {
                let open = await Self.tabs(app).selected
                guard app.isActive, !activity.happened, !Task.isCancelled else { return false }
                if open == tab, ScreenReader.name(tab) == name { return await Self.press("cmd+w", in: app) }
                try? await Task.sleep(for: .milliseconds(60))
            }
            return false
        }
    }

    /// Tells a file from another one that took its place.
    private static func identity(_ url: URL) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.systemFileNumber] as? UInt64
    }

    func moved(_ files: [(now: URL, before: URL)], _ title: String) {
        let known = files.map { Self.identity($0.now) }
        record(title) {
            var worked = true
            for (file, id) in zip(files, known) {
                guard id != nil, Self.identity(file.now) == id else { worked = false; continue }
                let sameName = file.now.path.lowercased() == file.before.path.lowercased()
                guard sameName || !FileManager.default.fileExists(atPath: file.before.path),
                      (try? FileManager.default.moveItem(at: file.now, to: file.before)) != nil else { worked = false; continue }
            }
            return worked
        }
    }

    /// Only takes away what is still empty.
    func created(_ url: URL) {
        let id = Self.identity(url)
        record("creating ‘\(url.lastPathComponent)’") {
            var isFolder: ObjCBool = false
            if let now = Self.identity(url), now != id { return false }
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { return true }
            let isEmpty = isFolder.boolValue ? (try? FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty) == true
                : (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize == 0
            return isEmpty && (try? FileManager.default.trashItem(at: url, resultingItemURL: nil)) != nil
        }
    }
}
