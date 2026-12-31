import AppKit

/// "Record a prompt": keeps what is said, phrase by phrase, while the assistant goes on with its work.
/// Nothing is typed or sent. At the end the text is on the clipboard and in a card.
@MainActor
final class PromptRecorder: ObservableObject {
    static let shared = PromptRecorder()
    enum Order: Equatable { case finish, discard, takeBack }
    /// Nil while nothing is recorded.
    @Published private(set) var parts: [String]?
    var isOn: Bool { parts != nil }
    var words: Int { parts?.reduce(0) { $0 + LiveEndpoint.words($1).count } ?? 0 }
    private var quiet: Task<Void, Never>?
    /// The finished text, until it was pasted or replaced.
    private(set) var last = ""

    /// The words that already belong to the prompt, or nil when this does not start one.
    /// "Write a prompt" alone starts one only while the assistant is busy; otherwise the assistant writes it.
    nonisolated static func opening(_ text: String, busy: Bool) -> String? {
        let polite = #"^(?:(?:okay|ok|now|and|so|also|please|jarvis|hey|can you|could you|i want you to|i want to|let me|meanwhile|at the same time)[, ]+)*"#
        let thing = #"(?:a |the |my |this |another |new )*(?:prompt|message|text|dictation|voice note|thing)"#
        let verbs = #"(?:(?:start |begin )?(?:record(?:ing)?|transcrib(?:e|ing)|tak(?:e|ing) down)(?: and transcribe)?)"#
        var patterns = [polite + verbs + " (?:" + thing + "|what i (?:say|am saying)|this)" + #"(?: for me| now| and transcribe it)*(?=$|[ ,.:!?])"#]
        if busy { patterns.append(polite + "(?:write|dictate) " + thing + #"[.!?]?$"#) }
        for pattern in patterns {
            guard let range = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else { continue }
            let rest = text[range.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " ,.:!?"))
            return rest.replacingOccurrences(of: #"(?i)^(?:that says|saying|it says)[, ]+"#, with: "", options: .regularExpression)
        }
        return nil
    }

    nonisolated static func order(_ text: String) -> Order? {
        let words = LiveEndpoint.words(text).joined(separator: " ")
        func fits(_ pattern: String) -> Bool { words.range(of: "^(?:okay |ok |now |and |please |no )*(?:\(pattern))(?: now| please)?$", options: .regularExpression) != nil }
        let thing = "(?: the| this| my)? (?:prompt|recording|message|dictation|text)"
        if fits("done|i'm done|i am done|that's it|that is it|that's all|that is all|stop|(?:stop|end|finish|save|close)\(thing)|(?:stop|finish|end) (?:recording|transcribing|it)|finished|prompt (?:done|finished|over)") { return .finish }
        if fits("cancel|cancel (?:it|that)|discard|(?:discard|cancel|delete|drop|throw away|forget)(?:\(thing)| it| that)|never mind|nevermind") { return .discard }
        if fits("(?:undo|scratch|delete|remove|erase) (?:that|the last (?:part|bit|line|sentence))") { return .takeBack }
        return nil
    }

    func start(_ first: String) {
        parts = first.isEmpty ? [] : [first]
        wait()
    }

    /// Takes a finished phrase. False when it is meant for Jarvis or the running task.
    func take(_ spoken: String, assistantIsBusy: Bool) -> Bool {
        guard parts != nil else { return false }
        // "Jarvis, …" is a command, also in the middle of a prompt.
        if spoken.range(of: #"(?i)^(?:(?:hey|ok|okay) )?jarvis\b"#, options: .regularExpression) != nil { return false }
        let words = LiveEndpoint.words(spoken).joined(separator: " ")
        // A bare "stop" is for whatever moves on the screen.
        if assistantIsBusy, words.range(of: #"^(?:no |okay |ok )?stop(?:$| (?:it|that|there|now|drawing|everything)$| and )"#, options: .regularExpression) != nil { return false }
        wait()
        switch Self.order(spoken) {
        case .finish: finish()
        case .discard: discard()
        case .takeBack: if parts?.isEmpty == false { parts?.removeLast() }
        case nil: parts?.append(spoken)
        }
        return true
    }

    func discard() {
        guard parts != nil else { return }
        (parts, last) = (nil, "")
        quiet?.cancel()
        AgentBadge.shared.say("Prompt discarded.")
    }

    func finish() {
        guard let said = parts else { return }
        parts = nil
        quiet?.cancel()
        let text = said.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !text.isEmpty else { return AgentBadge.shared.say("The prompt was empty.", good: false) }
        Task {
            last = await DictationPunctuation.format(text) ?? text
            AnswerCard.shared.show(title: "Your prompt", rows: Self.rows(last))
            // The assistant may be using the clipboard itself.
            for _ in 0..<1500 where LiveAgent.shared.isBusy { try? await Task.sleep(for: .milliseconds(200)) }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(last, forType: .string)
            AgentBadge.shared.say("Your prompt is copied. Say “paste” where you want it.")
        }
    }

    /// Sentences as rows, so a long prompt stays readable.
    nonisolated static func rows(_ text: String) -> [String] {
        var rows: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { part, _, _, _ in
            if let part = part?.trimmingCharacters(in: .whitespaces), !part.isEmpty { rows.append(part) }
        }
        return rows.isEmpty ? [text] : rows
    }

    /// A long silence ends it, and the text is kept.
    private func wait() {
        quiet?.cancel()
        quiet = Task { [weak self] in
            var left = 120
            while left > 0 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                left = AppState.shared?.livePartial.isEmpty == false ? 120 : left - 1
            }
            self?.finish()
        }
    }
}
