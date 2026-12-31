import AppKit

/// What is on screen can be what the words mean: "not now" is a button when one says so,
/// and "go to my nudes" is the "Notes" in front.
@MainActor
enum ScreenNames {
    /// Said to other people all the time, whatever the buttons are called.
    nonisolated private static let chatter: Set<String> = ["yes", "yeah", "yep", "no", "nope", "ok", "okay", "so", "and", "the", "a", "i", "you", "like", "now", "thanks", "thank you", "hello", "hi", "hey",
        "bye", "stop", "wait", "right", "good", "well", "what", "please", "jarvis", "undo", "sorry", "hmm", "oh", "really", "sure", "me", "this", "that", "it", "here", "there"]

    nonisolated static func bare(_ text: String) -> String? {
        var words = LiveEndpoint.words(text)
        while words.count > 1, let last = words.last, ["please", "jarvis"].contains(last) { words.removeLast() }
        let phrase = words.joined(separator: " ")
        return (1...6).contains(words.count) && !chatter.contains(phrase) ? phrase : nil
    }

    /// "Press next" and "next" name the same button.
    nonisolated static func unpressed(_ text: String) -> String {
        text.replacingOccurrences(of: #"^\s*(please |now )?(press|click|tap|hit)( on)?( the)? (?=\w)"#, with: "", options: [.regularExpression, .caseInsensitive])
    }

    /// True when a button, link or box in front is called exactly this.
    static func isShown(_ text: String) async -> Bool {
        guard let phrase = bare(text) else { return false }
        if await JustOpened.shared.match(text) != nil { return true }
        return await controls().contains { LiveEndpoint.words($0.label).joined(separator: " ") == phrase }
    }

    /// The click these words mean. `instead` is what they would do without looking.
    static func meant(_ text: String, instead: [PlannedAction]?) async -> PlannedAction? {
        guard LiveControl.shared.isActive, let app = FrontApp.shared.target, !DesktopController.isTerminal(app) else { return nil }
        let open = instead ?? []
        // What a click just opened comes before apps and pages with that name.
        if let item = await JustOpened.shared.match(text) { return .desktop(DesktopCommand(op: .click, target: item.label)) }
        // "Skip" and "next" are for the player only while no such button is in front.
        let transport = open.count == 1 && isTransport(open[0])
        if open.isEmpty || transport || open.allSatisfy(\.isQuestion), let phrase = bare(unpressed(text)), await isShown(phrase) {
            return .desktop(DesktopCommand(op: .click, target: phrase))
        }
        guard let match = text.firstMatch(of: #/(?i)^(?:(?:please|now|then|and|can you|could you) )*(?:go(?: back)? to|open(?: up)?|take me to|show(?: me)?|switch to|move to) ((?:the |my |your )*)(.{2,50}?)(?: (?:page|section|button|link|option|menu))?[.!?]*$/#) else { return nil }
        let name = String(match.2), mine = match.1.lowercased().contains("my"), all = LiveEndpoint.words(name)
        guard (1...5).contains(all.count), !all.contains(where: { ["and", "then"].contains($0) }) else { return nil }
        if case .openApp(let wanted)? = open.first, open.count == 1 {
            let known = FrontApp.running(named: wanted) != nil || AppController.applicationURL(AppAliasResolver.resolveSpoken(wanted)) != nil
            if known {
                // "Go to my notes" on a page that has them is that page's own.
                guard mine, FrontApp.running(named: wanted) != app else { return nil }
                let own = await controls().filter { ["my " + all.joined(separator: " "), all.joined(separator: " ")].contains(LiveEndpoint.words($0.label).joined(separator: " ")) }
                return own.isEmpty ? nil : .desktop(DesktopCommand(op: .click, target: own[0].label))
            }
        } else if !open.isEmpty, !open.allSatisfy(\.isQuestion) { return nil }
        let items = await controls().filter { $0.role != "AXMenuBarItem" && !ScreenReader.isField($0.role) }
        var found = mine ? ScreenReader.match("my " + name, noun: "", in: items) : []
        if found.isEmpty { found = ScreenReader.matchOnPage(name, noun: "", in: items) }
        // One clear match, never a guess between several.
        guard found.count == 1, LiveEndpoint.words(found[0].label).count <= all.count + 3 else { return nil }
        return .desktop(DesktopCommand(op: .click, target: found[0].label))
    }

    nonisolated static func isTransport(_ action: PlannedAction) -> Bool {
        switch action {
        case .mediaControl(let media): [.nextTrack, .previousTrack].contains(media)
        case .desktop(let command): [.mediaNext, .mediaPrevious, .panelCancel, .closePanel].contains(command.op)
        default: false
        }
    }

    private static func controls() async -> [ScreenElement] {
        guard AXIsProcessTrusted(), let app = FrontApp.shared.target, !DesktopController.isTerminal(app) else { return [] }
        if let ahead = await ScreenAhead.shared.take(.controls, app.processIdentifier, keeps: true) { return ahead }
        AX.wake(app.processIdentifier)
        return await ControlTools.controls(app.processIdentifier, limit: 600)
    }
}

extension PlannedAction {
    /// Not a command yet: it would go to an assistant.
    var isQuestion: Bool { if case .aiQuery = self { true } else { false } }
}
