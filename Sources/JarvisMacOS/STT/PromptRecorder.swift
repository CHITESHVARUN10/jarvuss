import AppKit

/// Prompt mode: "write a prompt …", "prompt mode" or "record a prompt". Everything said next belongs to the prompt
/// and is never read as a command. At the end Jarvis cleans the words itself and puts them where the cursor is,
/// at once. "Tidy it" at the end lets the chosen assistant rewrite them first. They go on the clipboard while the assistant is working or no text box is in front.
@MainActor
final class PromptRecorder: ObservableObject {
    static let shared = PromptRecorder()
    enum Order: Equatable { case finish, tidy, discard, takeBack }
    /// How a prompt starts: the words that already belong to it, and the app it is for.
    struct Opening: Equatable { var words = "", place = "" }
    /// Nil while nothing is recorded.
    @Published private(set) var parts: [String]?
    /// The words are said, and are being put in place.
    @Published private(set) var isWriting = false
    var isOn: Bool { parts != nil }
    var words: Int { parts?.reduce(0) { $0 + LiveEndpoint.words($1).count } ?? 0 }
    private var quiet: Task<Void, Never>?, writing: Task<Void, Never>?
    private var place = "", saidAtOnce = false
    /// The finished text, until it was pasted or replaced.
    private(set) var last = ""

    /// Nil when this does not start a prompt.
    nonisolated static func opening(_ text: String) -> Opening? {
        let polite = #"^(?:(?:okay|ok|now|and|so|also|please|jarvis|hey|can you|could you|will you|would you|i want you to|i want to|i need you to|i would like to|i'd like to|let me|let's|help me|just|meanwhile|at the same time)[, ]+)*"#
        let kind = #"(?:(?:a|an|the|my|this|another|new|big|long|short|small|quick|detailed|good|better|proper|nice|clear|full|huge|whole)[, ]+)*"#
        let recorded = polite + #"(?:(?:start |begin )?(?:record(?:ing)?|transcrib(?:e|ing)|tak(?:e|ing) down)(?: and transcribe)?) (?:"# + kind + #"(?:prompt|message|text|dictation|voice note|thing)|what i (?:say|am saying)|this)(?: for me| now| and transcribe it)*(?=$|[ ,.:!?])"#
        let mode = polite + #"(?:(?:start|begin|open|enter|turn on|switch on|activate|enable|use|go (?:in)?to|switch to) )?(?:the |a )?prompt(?:ing)? mode(?: on)?(?=$|[ ,.:!?])"#
        let written = polite + #"(?:write|draft|make|create|compose|prepare|dictate|type|generate|build|start|begin|give|take|do)(?: (?:me|us|up|out|down))* "# + kind + #"prompt(?: for me| now| here)*(?=$|[ ,.:!?])"#
        for (index, pattern) in [recorded, mode, written].enumerated() {
            guard let range = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else { continue }
            var rest = text[range.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " ,.:!?")), place = ""
            func strip(_ pattern: String) { rest = rest.replacingOccurrences(of: "(?i)^(?:" + pattern + ")(?=$|[ ,.:!?])[ ,.:!?]*", with: "", options: .regularExpression) }
            // "In T3 Code" is where it goes and no part of it.
            if let match = rest.firstMatch(of: #/(?i)^(?:in|into|inside|on) (?:the |my )?((?:t|d|tea) ?(?:3|three)(?: ?code)?|(?:[\w.]+ ){0,2}?[\w.]+?)(?: app| window)?(?=$|[ ,.:!?]+(?:$|(?:and |by )?(?:tell|say|ask|that|which|where|about|to|for)))/#) {
                place = String(match.1)
                rest = String(rest[match.range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: " ,.:!?"))
            }
            strip(#"(?:(?:that|which|and|by) )?(?:says?|saying|said|tells?|telling|write|writing)(?: (?:it|them|him|her))?(?: that)?|it says"#)
            // A "." from the recognizer belongs to the sentence that stays.
            if let end = text.last, ".?!".contains(end), !rest.isEmpty, rest.last?.isLetter == true || rest.last?.isNumber == true { rest.append(end) }
            // "Write a prompt for this picture" needs eyes. The assistant has them.
            if index == 2, LiveEndpoint.words(rest).count <= 14, rest.range(of: #"(?i)\b(?:(?:this|that|my|the) (?:screen|page|picture|image|photo|error|window|website|site|tab|video|design)|what (?:you|i) see|on (?:my )?screen)\b"#, options: .regularExpression) != nil { return nil }
            return Opening(words: rest, place: place)
        }
        return nil
    }

    nonisolated static func order(_ text: String) -> Order? {
        let words = LiveEndpoint.words(text).joined(separator: " ")
        func fits(_ pattern: String) -> Bool { words.range(of: "^(?:okay |ok |now |and |please |no )*(?:\(pattern))(?: now| please)?$", options: .regularExpression) != nil }
        let thing = "(?: the| this| my)? (?:prompt|recording|message|dictation|text)"
        if fits("(?:(?:done|that's it|finish(?: it)?|stop) )?(?:and )?(?:tidy|clean|polish|rewrite|improve)(?: up)? (?:it|this|that|the prompt|my prompt)(?: up)?") { return .tidy }
        if fits("done|i'm done|i am done|that's it|that is it|that's all|that is all|stop|(?:stop|end|finish|save|close|paste|insert)\(thing)|(?:stop|finish|end) (?:recording|transcribing|dictating|it)|(?:paste|insert|write) (?:it|that)(?: (?:here|there|in))*|paste|finished|prompt (?:done|finished|over)|(?:stop|end|exit|leave|turn off)(?: the)? prompt mode|prompt mode off") { return .finish }
        if fits("cancel|cancel (?:it|that)|discard|(?:discard|cancel|delete|drop|throw away|forget)(?:\(thing)| it| that)|never mind|nevermind") { return .discard }
        if fits("(?:undo|scratch|delete|remove|erase) (?:that|the last (?:part|bit|line|sentence))") { return .takeBack }
        return nil
    }

    /// "… and keep the colours. That's it." The words before the end still count.
    nonisolated static func ending(_ text: String) -> String? {
        guard let range = text.range(of: #"(?i)[ ,.!?]+(?:(?:okay|ok|and|so)[, ]+)?(?:that(?:'|’)s it|that is it|that(?:'|’)s all|that is all|i(?:'|’)m done|stop recording|end of (?:the )?prompt|(?:okay|ok),? done|(?<=[.,!?] )done)[.!]?$"#, options: .regularExpression) else { return nil }
        let words = String(text[..<range.lowerBound])
        return LiveEndpoint.words(words).count >= 3 ? words : nil
    }

    func start(_ opening: Opening) {
        let (first, last) = Self.ending(opening.words).map { ($0, true) } ?? (opening.words, false)
        writing?.cancel()
        parts = first.isEmpty ? [] : [first]
        place = opening.place
        saidAtOnce = LiveEndpoint.words(first).count >= 8
        // Loading the punctuation model takes longer than using it.
        Task { _ = await DictationPunctuation.prompt(["We can start now."]) }
        if last { finish() } else { wait() }
    }

    /// Takes a finished phrase. False when it is meant for Jarvis or the running task.
    func take(_ spoken: String, assistantIsBusy: Bool) -> Bool {
        guard parts != nil else { return false }
        // "Jarvis, …" is a command, also in the middle of a prompt.
        if spoken.range(of: #"(?i)^(?:(?:hey|ok|okay) )?jarvis\b"#, options: .regularExpression) != nil { return false }
        let words = LiveEndpoint.words(spoken).joined(separator: " ")
        // A bare "stop" is for whatever moves on the screen.
        if assistantIsBusy, words.range(of: #"^(?:no |okay |ok )?stop(?:$| (?:it|that|there|now|drawing|everything)$| and )"#, options: .regularExpression) != nil { return false }
        saidAtOnce = false
        wait()
        switch Self.order(spoken) {
        case .finish: finish()
        case .tidy: finish(tidied: true)
        case .discard: discard()
        case .takeBack: if parts?.isEmpty == false { parts?.removeLast() }
        case nil:
            if let last = Self.ending(spoken) { parts?.append(last); finish() } else { parts?.append(spoken) }
        }
        return true
    }

    func discard() {
        guard parts != nil else { return }
        (parts, last) = (nil, "")
        quiet?.cancel()
        AgentBadge.shared.say("Prompt discarded.")
    }

    func finish(tidied: Bool = false) {
        guard let said = parts else { return }
        parts = nil
        quiet?.cancel()
        let place = self.place, wasBusy = LiveAgent.shared.isBusy, front = FrontApp.shared.target
        isWriting = true
        writing = Task {
            defer { if !Task.isCancelled { isWriting = false } }
            let started = ContinuousClock.now
            var text = await DictationPunctuation.prompt(said), note = ""
            guard !Task.isCancelled else { return }
            guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return AgentBadge.shared.say("The prompt was empty.", good: false) }
            AppState.shared?.appendLog("[Recording] The prompt was ready in \(Int((ContinuousClock.now - started) / .milliseconds(1))) ms.")
            if tidied {
                if let written = await PromptWriter().write(text) { text = written } else { note = " \(LiveAgent.shared.kind.name) couldn’t tidy it, so these are your own words." }
                guard !Task.isCancelled else { return }
            }
            last = text
            // The assistant may be using the clipboard and the keyboard itself.
            if !wasBusy, !LiveAgent.shared.isBusy, await put(last, place, front) {
                AppState.shared?.appendLog("[Recording] The prompt is in the text box.")
                return AgentBadge.shared.say("Your prompt is written.\(note)", offersUndo: true)
            }
            AnswerCard.shared.show(title: "Your prompt", rows: Self.rows(last))
            for _ in 0..<1500 where LiveAgent.shared.isBusy { try? await Task.sleep(for: .milliseconds(200)) }
            guard !Task.isCancelled else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(last, forType: .string)
            AgentBadge.shared.say("Your prompt is copied. Say “paste” where you want it.\(note)")
        }
    }

    /// Into the app that was named, or the text box in front. Nothing is sent.
    private func put(_ text: String, _ place: String, _ front: NSRunningApplication?) async -> Bool {
        UndoJournal.shared.begin()
        if !place.isEmpty, let named = T3Code.running(place) ?? FrontApp.running(named: AppAliasResolver.resolveSpoken(place)), named != FrontApp.shared.target {
            named.activate()
            for _ in 0..<30 where FrontApp.shared.target != named { try? await Task.sleep(for: .milliseconds(50)) }
            guard FrontApp.shared.target == named else { return false }
        } else if place.isEmpty, FrontApp.shared.target != front { return false }
        guard let app = await FrontApp.shared.activateTarget() else { return false }
        if T3Code.isT3(app), !LiveTyping.canType(in: app) || !place.isEmpty { return await T3Code.put(text, in: app).success }
        guard LiveTyping.canType(in: app) else { return false }
        return await DesktopController.shared.insert(text, in: app, isDictated: true).success
    }

    /// Sentences as rows, so a long prompt stays readable.
    nonisolated static func rows(_ text: String) -> [String] {
        var rows: [String] = []
        for line in text.split(whereSeparator: \.isNewline).map(String.init) {
            line.enumerateSubstrings(in: line.startIndex..., options: .bySentences) { part, _, _, _ in
                if let part = part?.trimmingCharacters(in: .whitespaces), !part.isEmpty { rows.append(part) }
            }
        }
        return rows.isEmpty ? [text] : rows
    }

    /// How long nothing has to be said until the prompt counts as finished.
    nonisolated static func patience(words: Int, atOnce: Bool, assistantIsBusy: Bool) -> Int {
        // Nobody waits for it while the assistant works.
        if assistantIsBusy || words == 0 { return 120 }
        // "Write a prompt telling …" said in one go is mostly complete.
        return atOnce ? 4 : 12
    }

    private func wait() {
        quiet?.cancel()
        quiet = Task { [weak self] in
            var silent = 0
            while let self, let count = parts.map({ _ in self.words }), silent < Self.patience(words: count, atOnce: saidAtOnce, assistantIsBusy: LiveAgent.shared.isBusy) {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                silent = AppState.shared?.livePartial.isEmpty == false || LiveCommandListener.shared.isSettling ? 0 : silent + 1
            }
            guard !Task.isCancelled else { return }
            self?.finish()
        }
    }
}
