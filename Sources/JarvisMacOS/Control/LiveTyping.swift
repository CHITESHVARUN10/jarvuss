import AppKit
import ApplicationServices

/// "Type here" and then a long message: every phrase goes into the text box
/// until "stop typing", so a pause to think does not end it.
@MainActor
final class LiveTyping: ObservableObject {
    static let shared = LiveTyping()
    enum Order: Equatable { case stop, send, newLine, takeBack }
    /// How it was started. A long "type …" listens on for a moment only.
    enum Mode: Equatable { case asked, following }
    @Published private(set) var mode: Mode?
    private var app: NSRunningApplication?, field: AXUIElement?
    private var work: Task<Void, Never>?, watcher: Task<Void, Never>?
    private var heardAt = Date.distantPast
    /// The last words typed, for the punctuation between two phrases.
    private var tail = "", count = 0, owesStop = false
    /// Work that was queued for an earlier dictation must not run in this one.
    private var session = UUID(), startedAt = 0.0
    /// How many phrases "scratch that" may take back.
    private var phrases = 0

    nonisolated static func order(_ text: String) -> Order? {
        let words = LiveEndpoint.words(text).joined(separator: " ")
        func fits(_ pattern: String) -> Bool { words.range(of: "^(?:okay |ok |now |and |please )*(?:\(pattern))(?: now| please)?$", options: .regularExpression) != nil }
        if fits("stop(?: it| there| here)?|(?:stop|done|finish|finished|end|quit)(?: the)? (?:typing|writing|dictating|dictation|message)|i'm done(?: typing)?|i am done(?: typing)?|done|that's it|that is it|that's all|that is all") { return .stop }
        if fits("send(?: (?:it|this|that))?|send (?:the |this |that )?message") { return .send }
        if fits("(?:new|next) (?:line|paragraph)") { return .newLine }
        if fits("(?:undo|scratch|delete|remove|erase)(?: (?:that|it|this|the last (?:part|bit|line|sentence|word|words)))") { return .takeBack }
        return nil
    }

    /// Words before a closing "stop typing" still belong to the message.
    nonisolated static func ending(_ text: String) -> String? {
        guard let range = text.range(of: #"(?i)[,.]? *\b(?:and )?(?:now )?stop typing[.!]?$"#, options: .regularExpression), range.lowerBound > text.startIndex else { return nil }
        return String(text[..<range.lowerBound])
    }

    /// Text that joins on to what is already there. The model may add marks and
    /// capitals but never changes a word.
    nonisolated static func joining(_ text: String, after tail: String, formatted: String?) -> (lead: String, text: String, owesStop: Bool) {
        let old = tail.split(separator: " ").count, new = text.split(separator: " ")
        var body = new.joined(separator: " "), lead = tail.isEmpty ? "" : " "
        if let parts = formatted?.split(whereSeparator: \.isWhitespace), parts.count == old + new.count {
            body = parts.suffix(new.count).joined(separator: " ")
            if old > 0, let mark = parts[old - 1].last, ".,;:!?".contains(mark), tail.last.map({ $0.isLetter || $0.isNumber }) == true { lead = "\(mark) " }
        }
        // Whether the sentence ends here is only known when the next phrase starts.
        var owes = false
        if body.hasSuffix("."), !body.hasSuffix("..") { body.removeLast(); owes = true }
        return (lead, body, owes)
    }

    /// Some editors do not say where their caret is.
    static func canType(in app: NSRunningApplication) -> Bool { !DesktopController.isTerminal(app) && !DesktopController.passwordFieldFocused(app) && focus(app) != nil }

    func start(_ text: String, mode: Mode) async -> ControllerResult {
        func failed(_ text: String) -> ControllerResult { ControllerResult(message: text, success: false) }
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = await FrontApp.shared.activateTarget() else { return failed("Click where you want the text first.") }
        guard !DesktopController.isTerminal(app) else { return failed("Jarvis does not take dictation in a terminal.") }
        guard !DesktopController.passwordFieldFocused(app) else { return failed("This is a password field, so I didn’t type. Enter passwords yourself.") }
        guard let field = Self.focus(app) else { return failed("Click the text box first, then say “type here”.") }
        stop(quietly: true)
        (self.app, self.field, self.mode) = (app, field, mode)
        (tail, count, owesStop, heardAt) = ("", 0, false, Date())
        (session, phrases, startedAt) = (UUID(), 0, ProcessInfo.processInfo.systemUptime)
        let id = session
        watcher = Task { [weak self] in await self?.watch() }
        guard !text.isEmpty else { return ControllerResult(message: Self.started, success: true, verification: .verified) }
        let result = await add(text)
        if !result.success, session == id { stop(quietly: true) }
        return result
    }

    static let started = "Typing what you say. Say “stop typing” when you’re done."

    /// Takes a finished phrase. False when it is meant for something else.
    func take(_ spoken: String) -> Bool {
        guard let mode else { return false }
        heardAt = Date()
        // "Jarvis, …" is always a command.
        if spoken.range(of: #"(?i)^(?:(?:hey|ok|okay) )?jarvis\b"#, options: .regularExpression) != nil { stop(quietly: true); return false }
        if let order = Self.order(spoken) {
            switch order {
            case .stop: finish { }
            case .send:
                guard let app, let field else { return true }
                finish {
                    let result = await Self.send(field, in: app)
                    AgentBadge.shared.say(result.message, good: result.success)
                }
            case .newLine: queue { [weak self] in
                guard let self, isHere, let app, !DesktopController.passwordFieldFocused(app) else { return }
                // In a chat, Return alone would send the message.
                _ = await KeySender.press("shift+return")
                (tail, owesStop) = ("", false)
            }
            case .takeBack: queue { [weak self] in
                // Only what was typed here; the request before it stays.
                guard let self, phrases > 0, isHere else { return }
                phrases -= 1
                let result = await UndoJournal.shared.undo(spoken: false)
                (tail, owesStop) = ("", false)
                if let result, !result.success { AgentBadge.shared.say(result.message, good: false) }
            }
            }
            return true
        }
        // After a long "type …", a short clear command is a command again.
        if mode == .following, LiveEndpoint.words(spoken).count <= 6, corePrepareCommandPlan(raw: spoken).actions?.isEmpty == false { stop(quietly: true); return false }
        if let last = Self.ending(spoken) {
            queue { [weak self] in _ = await self?.add(last) }
            finish { }
            return true
        }
        queue { [weak self] in
            guard let self else { return }
            let id = session, result = await add(spoken)
            if !result.success, session == id { stop(quietly: true); AgentBadge.shared.say(result.message, good: false) }
        }
        return true
    }

    /// One phrase after the other, in the order they were spoken.
    private func queue(_ step: @escaping @MainActor () async -> Void) {
        let before = work, id = session
        work = Task { [weak self] in
            await before?.value
            guard let self, mode != nil, session == id else { return }
            await step()
        }
    }

    private func finish(_ then: @escaping @MainActor () async -> Void) {
        queue { [weak self] in
            guard let self else { return }
            let id = session
            if owesStop, count >= 8 { _ = await insert(".") }
            guard mode != nil, session == id else { return }
            guard isHere else { return stop() }
            stop(quietly: true)
            await then()
        }
    }

    func stop(quietly: Bool = false) {
        guard mode != nil else { return }
        mode = nil
        session = UUID()
        watcher?.cancel()
        watcher = nil
        (app, field) = (nil, nil)
        if !quietly { AgentBadge.shared.say("Stopped typing.") }
    }

    private func add(_ text: String) async -> ControllerResult {
        let words = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !words.isEmpty else { return ControllerResult(message: "", success: true) }
        let id = session
        let formatted = await DictationPunctuation.format(tail.isEmpty ? words : tail + " " + words)
        guard mode != nil, session == id else { return Self.moved }
        var (lead, body, owes) = Self.joining(words, after: tail, formatted: formatted)
        if tail.isEmpty, let before = field.flatMap(Self.before) {
            if !before.isWhitespace { lead = " " }
        }
        if tail.isEmpty, lead.isEmpty, let first = body.first { body = first.uppercased() + body.dropFirst() }
        UndoJournal.shared.begin()
        let result = await insert(lead + body)
        if result.success, session == id {
            phrases += 1
            // A few words are enough to judge the next join.
            tail = body.split(separator: " ").suffix(24).joined(separator: " ")
            count += words.split(separator: " ").count
            owesStop = owes
        }
        return result
    }

    private func insert(_ text: String) async -> ControllerResult {
        guard let app, isHere else { return Self.moved }
        return await DesktopController.shared.insert(text, in: app)
    }

    private static let moved = ControllerResult(message: "You took over, so I stopped typing.", success: false)

    /// The same text box is still active, and nobody clicked or typed since the start.
    private var isHere: Bool {
        guard mode != nil, let app, let field, FrontApp.shared.hasKeys(app), !tookOver else { return false }
        return Self.focus(app).map { ScreenReader.isSame($0, as: field) } ?? false
    }

    /// Reading along by scrolling is fine.
    private var tookOver: Bool {
        let age = ProcessInfo.processInfo.systemUptime - startedAt
        return [CGEventType.leftMouseDown, .rightMouseDown, .keyDown].contains { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < age }
    }

    /// Always asks, and only presses Return where the message was typed.
    private static func send(_ field: AXUIElement, in app: NSRunningApplication) async -> ControllerResult {
        guard FrontApp.shared.hasKeys(app), !DesktopController.isTerminal(app), !DesktopController.passwordFieldFocused(app),
              let before = ScreenReader.focus(app.processIdentifier), ScreenReader.isSame(before.element, as: field), before.value != nil else { return moved }
        guard await ActionConfirmation.shared.ask("Send this message?", detail: "Return sends it in \(app.localizedName ?? "this app").", action: "Send") else {
            return ControllerResult(message: "Didn’t send it.", success: false)
        }
        _ = await FrontApp.shared.activateTarget()
        guard FrontApp.shared.target == app, !DesktopController.passwordFieldFocused(app),
              ScreenReader.focus(app.processIdentifier) == before, FrontApp.shared.hasKeys(app), !Task.isCancelled else {
            return ControllerResult(message: "The message changed or you moved, so I didn’t send it.", success: false)
        }
        guard await KeySender.press("return") else { return ControllerResult(message: "I couldn’t send that key.", success: false) }
        UndoJournal.shared.begin()
        UndoJournal.shared.cannotUndo("sending")
        return ControllerResult(message: "Pressed Return to send it. I couldn’t check that it was sent.", success: true, verification: .submitted)
    }

    /// The focused text box, or nil.
    private static func focus(_ app: NSRunningApplication) -> AXUIElement? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.4)
        guard let field = AX.element(root, kAXFocusedUIElementAttribute), ScreenReader.isField(field) || AX.bool(field, "AXEditable") == true else { return nil }
        return field
    }

    /// The character left of the caret.
    private static func before(_ field: AXUIElement) -> Character? {
        var range = CFRange()
        guard let raw = AX.value(field, kAXSelectedTextRangeAttribute), CFGetTypeID(raw) == AXValueGetTypeID(), AXValueGetValue(raw as! AXValue, .cfRange, &range),
              range.location > 0, let text = AX.string(field, kAXValueAttribute) as NSString?, range.location <= text.length else { return nil }
        return text.substring(with: NSRange(location: range.location - 1, length: 1)).first
    }

    /// Another app or text box, or a long silence, ends it.
    private func watch() async {
        var away = 0
        while !Task.isCancelled, let mode, let app, let field {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            if AppState.shared?.livePartial.isEmpty == false { heardAt = Date() }
            guard FrontApp.shared.target == app, !app.isTerminated, !tookOver else { return stop() }
            let here = Self.focus(app).map { CFEqual($0, field) } ?? false
            away = here ? 0 : away + 1
            if away >= 4 { return stop() }
            if Date().timeIntervalSince(heardAt) > (mode == .asked ? 60 : 7) { return finish { } }
        }
    }
}
