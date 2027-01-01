import Foundation

// MARK: - ActionPlanner

// MARK: - Test hooks

/// Exposes the parsing internals to the test suite. These are thin wrappers —
/// no behaviour lives here.
extension ActionPlanner {
    func debugSplitByConjunction(_ text: String) -> [String] {
        splitByConjunctionForTesting(text)
    }

    func debugMediaCommand(_ text: String) -> PlannedAction? {
        mediaCommandForTesting(text)
    }

    func debugFileQuery(_ text: String) -> PlannedAction? {
        fileQueryForTesting(text)
    }
}

/// Turns spoken words into actions: rules first, then the assistant when its mode
/// is on, or the small intent model when it is off.
final class ActionPlanner {

    private let intentModelRouter: IntentRouting
    private let intentLog: IntentRouterLog
    private let assistantReady: @MainActor () -> Bool

    init(intentModelRouter: IntentRouting = IntentModelRouter(),
         intentLog: IntentRouterLog = .shared,
         assistantReady: @escaping @MainActor () -> Bool = { LiveAgent.shared.isReady }) {
        self.assistantReady = assistantReady
        self.intentModelRouter = intentModelRouter
        self.intentLog = intentLog
    }

    // Thin internal wrappers over the private parsers, used only by tests.
    func splitByConjunctionForTesting(_ text: String) -> [String] { splitByConjunction(text) }
    func mediaCommandForTesting(_ text: String) -> PlannedAction? { parseMediaCommand(text) }
    func fileQueryForTesting(_ text: String) -> PlannedAction? { parseFileQuery(text) }
    func rulePlanForTesting(_ text: String) -> [PlannedAction]? {
        ruleBasedPlan(cleaned: text, lower: text.lowercased())
    }

    // ── Public entry point ──────────────────────────────────────────

    func plan(from raw: String, requestID: UUID = UUID()) async -> [PlannedAction] {
        await planForExecution(from: raw, requestID: requestID, live: false) ?? []
    }

    /// nil means the speech was explicitly ignored. Saved routines never speculate.
    func planForExecution(from raw: String, requestID: UUID, live: Bool) async -> [PlannedAction]? {
        guard !Task.isCancelled else { return [] }
        // "Go to the first app" is a tab while a browser is in front.
        let (raw, forecast) = await RouteForecast.start(raw, live: live)
        let preparation = await assistantReady() ? corePrepareCommandPlan(raw: raw) : corePrepareLocalPlan(raw: raw)
        let cleaned = preparation.text
        // The words as spoken come first, because cleaning drops "please" from a message.
        var own = await T3Code.command(raw)
        if own == nil { own = await T3Code.command(cleaned) }
        if let own {
            logPlanEvent(branch: "native", text: cleaned, requestID: requestID, actions: [own])
            return [own]
        }
        var inPanel = await FilePanel.plan(raw)
        if inPanel == nil { inPanel = await FilePanel.plan(cleaned) }
        if let inPanel {
            logPlanEvent(branch: "native", text: cleaned, requestID: requestID, actions: inPanel)
            return inPanel
        }
        let native = preparation.actions.map(RustPipeline.map)
        // "In Finder" and "on Google" say where to search, and are not what to search for.
        let maySearch = !["blocked", "install", "negated", "deferred"].contains(preparation.branch), front = await MainActor.run { FrontApp.shared.target?.bundleIdentifier }
        if maySearch, let search = SearchPlace.plan(cleaned, front: front, isNamed: true) {
            logPlanEvent(branch: "native", text: cleaned, requestID: requestID, actions: search)
            return search
        }
        // Fields, boxes and buttons in front come before what the words mean elsewhere.
        var inFront = await FormFiller.plan(raw, instead: native)
        // Cleaning turns "not now" into "not".
        if inFront == nil { inFront = await ScreenNames.meant(raw, instead: native).map { [$0] } }
        if let inFront {
            logPlanEvent(branch: "native", text: cleaned, requestID: requestID, actions: inFront)
            return inFront
        }
        let assisted = await assistantReady()
        // Prose and prompts are no short commands. Forms and named buttons had their turn.
        if ["negated", "deferred"].contains(preparation.branch) {
            // "Don't use red, make it blue" still asks for something, which only the assistant can tell.
            if live, !assisted, preparation.branch == "negated" { return nil }
            // "Search for lamps and choose one" is long, but its first half needs nobody.
            if assisted, preparation.branch == "deferred", let forecast {
                await forecast.settle()
                if let actions = await forecast.take(), RouteForecast.isCombined(actions) {
                    logPlanEvent(branch: "combined", text: cleaned, requestID: requestID, actions: actions)
                    return actions
                }
            }
            logPlanEvent(branch: "assistant", text: cleaned, requestID: requestID, actions: native ?? [])
            return native ?? []
        }
        // "The third one" after the assistant asked "which account?" is the answer to that.
        if assisted, Self.isChoice(cleaned), await LiveAgent.shared.asksBack, await ScreenMarks.shared.numbers.isEmpty {
            logPlanEvent(branch: "assistant", text: cleaned, requestID: requestID, actions: [.aiQuery(cleaned)])
            return [.aiQuery(cleaned)]
        }
        if assisted, let search = await Self.searchHere(cleaned) {
            logPlanEvent(branch: "native", text: cleaned, requestID: requestID, actions: [search])
            return [search]
        }
        if maySearch, let search = SearchPlace.plan(cleaned, front: front, isNamed: false) {
            logPlanEvent(branch: "native", text: cleaned, requestID: requestID, actions: search)
            return search
        }
        // "Not those" changes what was asked before, which no rule can read.
        if assisted, cleaned.contains(". Correction: ") {
            logPlanEvent(branch: "assistant", text: cleaned, requestID: requestID, actions: [.aiQuery(cleaned)])
            return [.aiQuery(cleaned)]
        }
        if assisted, native == nil { await forecast?.settle() }
        let match = await MainActor.run { () -> (String, [PlannedAction])? in
            if let here = Self.onScreen(cleaned, native ?? []) { return ("native", [here]) }
            guard assisted, native == nil, let actions = forecast?.take() else { return nil }
            return (RouteForecast.isCombined(actions) ? "combined" : "fallback", actions)
        }
        if let (branch, actions) = match {
            if actions.isEmpty { return nil }
            logPlanEvent(branch: branch, text: cleaned, requestID: requestID, actions: actions)
            return actions
        }
        // The word filter stops "remove" anywhere. The assistant's own check looks at what would be lost.
        var stopped = false
        if assisted, ["blocked", "install"].contains(preparation.branch), case .allowed = SafetyGuard.validate(request: raw) { stopped = true }
        if assisted, let native = preparation.actions, await Self.countsScreen(RustPipeline.map(native), cleaned) { stopped = true }
        if assisted, let native = preparation.actions, Self.needsSight(RustPipeline.map(native), pointing: await Self.mustLook) { stopped = true }
        // "Go to the middle" without a video in front is about something else.
        if let native, native.count == 1, case .desktop(let command) = native[0], command.op == .mediaJump, command.place.isEmpty, await !PageMedia.isInFront() {
            stopped = assisted
        }
        if !stopped, let native = preparation.actions {
            let actions = RustPipeline.map(native)
            logPlanEvent(branch: preparation.branch, text: cleaned, requestID: requestID, actions: actions)
            return actions
        }

        // The intent model guesses. In assistant mode the assistant can do better.
        if assisted {
            let actions = [PlannedAction.aiQuery(cleaned)]
            logPlanEvent(branch: "assistant", text: cleaned, requestID: requestID, actions: actions)
            return actions
        }

        // 2a. Learned intent model handles ambiguous and compound requests.
        // It understands phrasing
        // and ordered multi-step plans the regexes cannot. On ANY miss
        // (disabled, backend down, low confidence, unmappable JSON) it logs
        // to intent_router.jsonl for RL and returns nil — the regex pipeline
        // below (FastPathRouter → rules) stays as the safety net.
        if let learned = await intentModelRouter.route(cleaned, requestID: requestID) {
            guard !Task.isCancelled else { return [] }
            // Truncation guard: a compound utterance with N action verbs must
            // come back with (roughly) N actions. The model sometimes stops
            // early on long chains — "open spotify, open whatsapp and also open
            // youtube and in spotify play a song" returned 3 of the 4 clauses,
            // silently dropping "play a song". When that happens the rule
            // splitter is the more reliable path.
            //
            // "open youtube and search for X" legitimately collapses to ONE
            // web.search, so each search in the answer forgives one verb.
            let verbCount = Int(preparation.verbCount)
            if verbCount >= 2 {
                let searches = learned.filter {
                    if case .searchWeb = $0 { return true }
                    return false
                }.count
                let expected = max(1, verbCount - searches)
                if learned.count < expected {
                    logWords("[Plan] model truncated: %d actions for %d action verbs — falling through to rules",
                          learned.count, verbCount)
                    intentLog.append([
                        "event": "model_miss",
                        "request_id": requestID.uuidString,
                        "text": cleaned,
                        "reason": "truncated_chain",
                        "raw": learned.map(\.description).joined(separator: ", "),
                        "confidence": 0,
                        "total_ms": 0,
                    ])
                } else {
                    logWords("[Plan] Intent model: %@", learned.map(\.description).joined(separator: ", "))
                    logPlanEvent(branch: "model", text: cleaned, requestID: requestID, actions: learned)
                    return learned
                }
            } else {
                logWords("[Plan] Intent model: %@", learned.map(\.description).joined(separator: ", "))
                logPlanEvent(branch: "model", text: cleaned, requestID: requestID, actions: learned)
                return learned
            }
        }

        guard !Task.isCancelled else { return [] }

        let decision = corePlanAfterModel(cleaned: cleaned)
        let actions = RustPipeline.map(decision.actions)
        logPlanEvent(branch: decision.branch, text: cleaned, requestID: requestID, actions: actions)
        return actions
    }

    nonisolated static func isChoice(_ text: String) -> Bool {
        text.range(of: #"(?i)^\W*(?:(?:ok|okay|yes|please|open|select|choose|pick|take|use|the|number|option|go with|switch to) )*(?:first|second|third|fourth|fifth|sixth|last|one|two|three|four|five|six|\d)(?: (?:one|option|account|item))?\W*$"#, options: .regularExpression) != nil
    }

    nonisolated static func tabWords(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?i)^((?:(?:can you|please|now) )*(?:go|switch|move|jump) to (?:the )?(?:first|second|third|fourth|fifth|sixth|seventh|eighth|next|previous|last)) (?:app|tap|cap|dab|step)([.!?]?)$"#, with: "$1 tab$2", options: .regularExpression)
    }

    /// "Close the settings" means the page in front when no such app is open, and
    /// "number 3" is what is numbered on screen before it is a file.
    @MainActor private static func onScreen(_ text: String, _ actions: [PlannedAction]) -> PlannedAction? {
        if let place = folder(text, actions) { return place }
        guard actions.count == 1 else { return nil }
        let hasNumbers = !ScreenMarks.shared.numbers.isEmpty, inFinder = FrontApp.shared.target?.bundleIdentifier == "com.apple.finder"
        switch actions[0] {
        // "Close the preview" is the Preview app when it is open, whatever is in front.
        case .desktop(let command) where command.op == .closePanel && !isSettings(command.target) && text.range(of: #"(?i)\b(this|that)\b"#, options: .regularExpression) == nil:
            guard let app = FrontApp.running(named: command.target), app.localizedName?.lowercased() == command.target.lowercased() else { return nil }
            return .closeApp(app.localizedName ?? command.target)
        case .closeApp(let name):
            // "The preview app" is called Preview.
            let bare = name.replacingOccurrences(of: #"(?i)^(the |my )|( app| application)$"#, with: "", options: .regularExpression)
            if bare != name, let app = FrontApp.running(named: bare) { return .closeApp(app.localizedName ?? bare) }
            guard let front = FrontApp.shared.target, FrontApp.running(named: name) == nil || isSettings(name) && front.bundleIdentifier != "com.apple.systempreferences" && !text.lowercased().contains("system") else { return nil }
            // "Close Spotify" when it is not open: it is closed already. Apple's names, such as Preview, are also words for a panel.
            if let url = AppController.applicationURL(AppAliasResolver.resolveSpoken(name)), let id = Bundle(url: url)?.bundleIdentifier, !id.hasPrefix("com.apple."),
               text.range(of: #"(?i)\b(the|this|that|my)\b"#, options: .regularExpression) == nil { return nil }
            let said = text.replacingOccurrences(of: #"(?i)^.*?\b(close|quit)\b (the |this |that |my )*"#, with: "", options: .regularExpression)
            return .desktop(DesktopCommand(op: .closePanel, target: said.isEmpty ? name : said))
        case .desktop(let command) where command.op == .openEntry && inFinder && !command.target.isEmpty:
            return .desktop(DesktopCommand(op: .openItems, target: "#\(command.value)", place: command.target.lowercased().contains("video") ? "video" : ""))
        // Jarvis's own search results come first while they are open, and a bare "2" is too little to open a file.
        case .fileResult(let selection) where inFinder && !hasNumbers && !FileSearchController.shared.hasContext && selection.operation == .open && selection.index > 0
            && text.range(of: #"(?i)^(?!.*\bresult).*\b(open|launch|show)\b"#, options: .regularExpression) != nil:
            return .desktop(DesktopCommand(op: .openItems, target: "#\(selection.index)"))
        case .fileResult(let selection):
            func says(_ pattern: String) -> Bool { text.range(of: "(?i)\\b(\(pattern))s?\\b", options: .regularExpression) != nil }
            // Without numbers on screen, "number 3" is not a guess about the page.
            guard selection.operation == .open, !says("file|folder|document|pdf"),
                  hasNumbers || says("result|link|video|post|article") && DesktopController.browsers.contains(FrontApp.shared.target?.bundleIdentifier ?? "") else { return nil }
            return .desktop(DesktopCommand(op: .openEntry, target: "result", value: Int(selection.index)))
        default:
            // "Open the second one" while numbers show.
            guard hasNumbers, text.range(of: #"(?i)\b(one|option|item)$"#, options: .regularExpression) != nil else { return nil }
            let again = text.replacingOccurrences(of: #"(?i)\b(one|option|item)$"#, with: "video", options: .regularExpression)
            guard let found = corePrepareCommandPlan(raw: again).actions.map(RustPipeline.map), found.count == 1, case .desktop(let command) = found[0], command.op == .openEntry else { return nil }
            return found[0]
        }
    }

    /// "Go to D Drive" means the folder "D-drive", or that row in Finder's sidebar.
    @MainActor private static func folder(_ text: String, _ actions: [PlannedAction]) -> PlannedAction? {
        if case .openApp(let name)? = actions.first, AppController.applicationURL(AppAliasResolver.resolveSpoken(name)) != nil { return nil }
        guard actions.isEmpty || actions.count == 1 && { if case .openApp = actions[0] { true } else { false } }(),
              let start = text.range(of: #"(?i)^(please )?(go to|open|show|switch to|take me to)( me)?( up)? ((the|my) )?"#, options: .regularExpression) else { return nil }
        let name = text[start.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let inFinder = FrontApp.shared.target?.bundleIdentifier == "com.apple.finder"
        guard (2...40).contains(name.count), inFinder || name.range(of: #"(?i) (folder|drive|directory|disk)$"#, options: .regularExpression) != nil else { return nil }
        if let found = FolderFinder.find(name) { return .openFolder(found.path) }
        guard inFinder, actions.isEmpty, LiveControl.shared.isActive, name.split(separator: " ").count < 5, !name.lowercased().contains(" and ") else { return nil }
        return .desktop(DesktopCommand(op: .click, target: name))
    }

    nonisolated private static func isSettings(_ name: String) -> Bool { name.lowercased().hasSuffix("settings") }

    /// "The first option" and "the one you marked" are places, not names on a button.
    static func needsSight(_ actions: [PlannedAction], pointing: Bool) -> Bool {
        guard actions.count == 1 else { return false }
        // "Open the first thread" is something on screen, not an app.
        if case .openApp(let name) = actions[0] {
            return name.range(of: #"(?i)^(the |a |any |that |this )?(first|second|third|fourth|fifth|last|next|other|\d+(st|nd|rd|th))\b.*\b\w+|^(the|a|any|this|that) (thread|chat|mail|email|message|result|link|video|note|conversation|item|option|one)$"#, options: .regularExpression) != nil
        }
        guard case .desktop(let command) = actions[0] else { return false }
        if command.op == .clickPointer { return pointing }
        guard [.click, .point].contains(command.op) else { return false }
        return command.target.range(of: #"(?i)^(the )?(first|second|third|fourth|fifth|last|next|top|bottom|other|\d(st|nd|rd|th))\b|\b(that|which) (you|i|is|are)\b|\b(you|i) (just )?(marked|circled|showed|searched|typed)\b"#, options: .regularExpression) != nil
    }

    /// "How many videos can you see" is about the page, not the Movies folder.
    @MainActor private static func countsScreen(_ actions: [PlannedAction], _ text: String) -> Bool {
        guard actions.count == 1, case .fileQuery = actions[0] else { return false }
        return isAboutScreen(text, inBrowser: DesktopController.browsers.contains(FrontApp.shared.target?.bundleIdentifier ?? ""))
    }

    nonisolated static func isAboutScreen(_ text: String, inBrowser: Bool) -> Bool {
        func has(_ pattern: String) -> Bool { text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }
        if has(#"\b(can|do) (you|i) see\b|\b(this|the|my) (screen|page|website|site|tab|window)\b|\bthumbnails?\b"#) { return true }
        return inBrowser && !has(#"\b(files?|folders?|downloads?|documents?|desktop|movies|pictures|music|mac|computer|disk)\b"#)
    }

    /// A mark is showing and Jarvis does not know which control it belongs to.
    @MainActor private static var mustLook: Bool {
        JarvisCursor.shared.aim == nil && ScreenMarks.shared.isPointing && FrontApp.shared.target.flatMap { ScreenMemory.shared.recall("that", in: $0) } == nil
    }

    /// "Search Sam" means the search field of the app in front. Browsers search the web.
    @MainActor private static func searchHere(_ text: String) -> PlannedAction? {
        let app = FrontApp.shared.target?.localizedName?.filter(\.isLetter) ?? ""
        guard let match = text.firstMatch(of: #/(?i)^(?:search|find|look up)(?: for)? (.{1,60})$/#) else { return nil }
        let name = String(match.1)
        guard name.range(of: #"(?i)\b(in|on|web|google|and|then)\b"#, options: .regularExpression) == nil else { return nil }
        if ChatOpener.supports(app) { return .desktop(DesktopCommand(op: .searchChats, target: name, place: app)) }
        guard let front = FrontApp.shared.target, text.lowercased().hasPrefix("search"), !DesktopController.browsers.contains(front.bundleIdentifier ?? ""),
              !DesktopController.isTerminal(front), !["com.apple.finder", "com.spotify.client"].contains(front.bundleIdentifier ?? "") else { return nil }
        return .desktop(DesktopCommand(op: .typeText, target: name, place: "search", value: 1))
    }

    /// One JSONL line per routing decision — the RL corpus pairs these with
    /// the model_hit/model_miss lines from IntentModelRouter and the
    /// execute_step lines from AppState runCommand (same request_id).
    private func logPlanEvent(branch: String, text: String, requestID: UUID, actions: [PlannedAction]) {
        let why = switch branch {
        case "assistant": "no direct command fits, so the assistant gets it"
        case "model": "guessed by the local intent model"
        case "ai": "nothing on this Mac understands it, and assistant mode is off"
        case "blocked", "install": "stopped by the safety check"
        default: "direct command (\(branch))"
        }
        DispatchQueue.main.async { AppState.shared?.appendLog("[Route] \(why). Front app: \(FrontApp.shared.target?.spokenName ?? "none")") }
        PipelineTrace.current?.event("route_selected", fields: ["branch": branch, "steps": String(actions.count)])
        intentLog.append([
            "event": "plan",
            "branch": branch,
            "request_id": requestID.uuidString,
            "text": text,
            "actions": actions.map(\.description),
        ])
    }
}
