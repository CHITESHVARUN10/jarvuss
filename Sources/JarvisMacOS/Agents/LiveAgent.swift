import AppKit

/// The programs whose subscription can answer, each signed in by the user.
enum AgentKind: String, CaseIterable {
    case codex, claude, antigravity, opencode

    var name: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude Code"
        case .antigravity: "Antigravity"
        case .opencode: "OpenCode"
        }
    }

    /// Who receives the request, for the text beside the menu.
    var recipient: String {
        switch self {
        case .codex: "OpenAI"
        case .claude: "Anthropic"
        case .antigravity: "Google"
        case .opencode: "the model provider set up in OpenCode"
        }
    }

    var executable: URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var folders = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.npm-global/bin",
                       "\(home)/.volta/bin", "\(home)/.cargo/bin", "\(home)/.bun/bin", "\(home)/.opencode/bin"]
        if self == .codex { folders += ["/Applications/Codex.app/Contents/Resources", "\(home)/Applications/Codex.app/Contents/Resources"] }
        folders += (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":").filter { $0.hasPrefix("/") }
        return folders.map { URL(fileURLWithPath: $0).appendingPathComponent(self == .antigravity ? "agy" : rawValue) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// The program named in a spoken request.
    init?(spoken: String) {
        let word = spoken.lowercased().filter(\.isLetter)
        guard let kind = Self.allCases.first(where: { word.contains($0.rawValue) }) else { return nil }
        self = kind
    }

    @MainActor func session() -> any AgentSession {
        switch self {
        case .codex: CodexAgent(executable: executable)
        case .claude: ClaudeAgent(executable: executable)
        case .antigravity: ACPAgent(.antigravity, executable: executable)
        case .opencode: ACPAgent(.openCode, executable: executable)
        }
    }
}

/// Sends requests that no direct command covers to the user's own AI
/// subscription, while assistant mode is on. The mode never starts by itself.
/// The assistant streams steps; each runs while the next is being written.
@MainActor
final class LiveAgent: ObservableObject {
    static let shared = LiveAgent()
    private static let catalogKey = "jarvis.liveAgent.models"
    private static let kindKey = "jarvis.liveAgent.kind"
    @Published var isEnabled = false {
        didSet {
            guard isEnabled != oldValue else { return }
            if isEnabled { warm(); RouteForecast.warm(); ScreenPicture.warm(); if !ScreenPicture.isAllowed { CGRequestScreenCaptureAccess() } } else { tools.mayRead = false; close("\(kind.name) is off.") }
        }
    }
    @Published private(set) var kind: AgentKind
    /// What each program offers, remembered so the menus are ready at once.
    @Published private(set) var catalog: [AgentKind: [AgentModel]] = [:]
    /// Why a program cannot answer, if known.
    @Published private(set) var problems: [AgentKind: String] = [:]
    /// A cached model list is not evidence that today's session is signed in.
    @Published private(set) var signInStatus: [AgentKind: Bool] = [:]
    @Published private(set) var loading: Set<AgentKind> = []
    private(set) var problem: String {
        get { problems[kind] ?? "" }
        set { if problem != newValue { problems[kind] = newValue.isEmpty ? nil : newValue } }
    }
    private let defaults: UserDefaults
    private let make: @MainActor (AgentKind) -> any AgentSession
    enum Activity: Equatable { case idle, thinking, acting(String) }
    @Published private(set) var activity = Activity.idle
    private let tools: ControlTools
    private let takeover: (() -> Bool)?
    private var agent: (any AgentSession)?
    private var listener: Task<Void, Never>?
    private var pending: CheckedContinuation<ControllerResult, Never>?
    private var turn: ControlTools.Turn?
    private var work: Task<Void, Never>?
    private var reader = StepReader()
    private var steps: AsyncStream<Result<AgentStep, StepError>>.Continuation?
    /// The assistant has been asked and has not finished writing.
    private var writing = false
    private var wantsText = false, wantsPicture = false
    private var wantsPart: CGRect?
    /// Pictures go along with every request, once the user allowed that.
    private let sees: Bool
    /// Steps ran that only a picture can confirm.
    private var isBlind = false
    private var checks = 0
    /// The assistant was told once to do what it only announced.
    private var wasPushed = false
    /// What a click opened was already looked at for this request.
    private var wentOn = false
    /// What the user said while the assistant was working.
    private var said: [String] = []
    private var isPolishing = false
    /// Finished steps of this request, for the badge.
    @Published private(set) var trail: [String] = []
    @Published private(set) var asking = ""
    private var asked = 0
    private var stale = false
    /// The assistant already checked a step without a visible result.
    private var looked = false
    /// Finished requests, so "now make it bigger" keeps its meaning in a new conversation.
    private var history: [(request: String, outcome: String)] = []
    /// What happened outside the conversation since the last request.
    private var news: [(request: String, outcome: String)] = []
    private var request = ""
    private var acted = false
    private var began = ContinuousClock.now
    private var idle: Task<Void, Never>?

    init(defaults: UserDefaults = .standard, tools: ControlTools? = nil, takeover: (() -> Bool)? = nil,
         make: (@MainActor (AgentKind) -> any AgentSession)? = nil) {
        self.defaults = defaults
        self.takeover = takeover
        sees = make == nil
        kind = AgentKind(rawValue: defaults.string(forKey: Self.kindKey) ?? "") ?? .codex
        self.make = make ?? { $0.session() }
        self.tools = tools ?? ControlTools { action in
            let results = await ActionExecutor().execute(plan: [action], onStepStart: { _ in }, onStepComplete: { _ in })
            guard let result = results.first else { return .refused("Command stopped.") }
            return ToolReply(result.message, success: result.success, isChecked: result.verification != .unavailable)
        }
        if let data = defaults.data(forKey: Self.catalogKey), let saved = try? JSONDecoder().decode([String: [AgentModel]].self, from: data) {
            for (name, models) in saved { if let kind = AgentKind(rawValue: name) { catalog[kind] = models } }
        }
    }

    var isReady: Bool { isEnabled }
    /// The last reply asked something, so the next words are the answer.
    var asksBack: Bool { askedBack.map { Date().timeIntervalSince($0) < 60 } ?? false }
    private var askedBack: Date?
    /// "Tell me if you want them uploaded" is a question too.
    nonisolated static func asks(_ message: String) -> Bool {
        message.range(of: #"(?i)\?|\b(?:tell me|let me know|say (?:yes|the word|so|“|")|just say|want me to|if you(?:’d|'d| would)? (?:like|want))"#, options: .regularExpression) != nil
    }

    /// The answer promises work that has not been done.
    nonisolated static func onlyAnnounces(_ message: String) -> Bool {
        !asks(message) && message.range(of: #"(?i)(?:^|[.!;,:]\s+|\b(?:and|so|then|now|next)\s+)(?:(?:next|now|then),?\s+)?(?:I(?:’|')ll|I will|I(?:’|')m going to|I am going to|let me)\s+(?!not\b|be\b|stop\b|wait\b|leave\b|keep\b|remember\b)"#, options: .regularExpression) != nil
    }

    /// The next step the assistant got ready, for a "yes" without another thought.
    private struct Offer { let steps: [ControlTools.Ready], pid: pid_t, at = Date() }
    private var offer: Offer?
    private var offered: [ControlTools.Ready] = []
    /// The words began with "Jarvis". Room speech alone never approves sending or deleting.
    var isNamed = false

    /// Whether the words only agree to the step that is ready: "yes", "yes these two", "upload them".
    nonisolated static func agrees(_ text: String, to steps: [String]) -> Bool {
        let own = Set(steps.flatMap(LiveEndpoint.words)), words = LiveEndpoint.words(text).filter { !["jarvis", "hey"].contains($0) }
        let yes: Set<String> = ["yes", "yeah", "yep", "yup", "sure", "okay", "ok", "confirm", "go", "do", "please", "correct"]
        let small: Set<String> = ["ahead", "it", "that", "this", "these", "those", "them", "two", "three", "both", "all", "of", "the", "one", "ones", "are", "is", "right", "now", "fine", "click", "press", "on", "button", "images", "image", "files", "file", "pictures"]
        guard let first = words.first, words.count <= 8, yes.contains(first) || own.contains(first) || ["click", "press"].contains(first) else { return false }
        guard words.allSatisfy({ yes.contains($0) || small.contains($0) || own.contains($0) }) else { return false }
        // "Click that" says nothing about agreeing.
        return yes.contains(first) && words != ["go"] && words != ["do"] && words != ["please"] || words.contains { own.contains($0) && !small.contains($0) }
    }

    var isBusy: Bool { pending != nil }

    /// A direct command found nothing, so the assistant gets the same words.
    func run(_ spoken: String, afterFailed action: String, because reason: String, done: [String] = []) async -> ControllerResult {
        log("The direct command failed, so \(kind.name) tries: \(reason)")
        let hint = reason.hasPrefix("I couldn’t find an app") ? "No app or file has that name, so it is probably something on screen." : "Jarvis already tried “\(action)”: \(reason)"
        let before = done.isEmpty ? "" : "Jarvis already did this part: \(done.joined(separator: ", ")). Do only the rest. "
        return await run("\(spoken)\n(\(before)\(hint))")
    }

    /// The second half of a request whose first half Jarvis did itself.
    func run(_ rest: String, of spoken: String, done: [String], failed: [String]) async -> ControllerResult {
        var notes: [String] = []
        if !done.isEmpty { notes.append("Jarvis already did this part: \(done.joined(separator: ", ")).") }
        if !failed.isEmpty { notes.append("This part did not work: \(failed.joined(separator: ", ")).") }
        notes.append("What is left for you: “\(rest)”.")
        return await run("\(spoken.isEmpty ? rest : spoken)\n(\(notes.joined(separator: " ")))")
    }

    /// "Also add a tree" changes nothing about the steps already written.
    nonisolated static func isExtra(_ words: String) -> Bool {
        words.range(of: #"(?i)^(?:okay |ok )?(?:and |also |then |after (?:that|this) |when you(?:'|’)?(?:re| are) (?:done|finished) |next )"#, options: .regularExpression) != nil
    }

    /// Words for the request that is running. It goes on from where it is. False when nothing runs that could take them.
    @discardableResult
    func add(_ words: String) -> Bool {
        guard pending != nil, !isPolishing, let turn, turn.check(), !ControlTools.sensitive(words) else { return false }
        said.append(words)
        turn.extend()
        tools.wanted.formUnion(ControlTools.wanted(words))
        tools.asksToPaste = tools.asksToPaste || ControlTools.asksToPaste(words)
        if ControlTools.asksToSend(words) { tools.onlyWrites = false }
        tools.drawsInApp = tools.drawsInApp || ControlTools.drawsInApp(words, before: tools.drawsInApp)
        request = String((request + ". Then: " + words).suffix(300))
        asking = words
        checks = 0
        log("The user adds: '\(words)'")
        return true
    }

    /// Lets the live tests print the steps.
    var trace: ((String) -> Void)?

    private func log(_ text: String) {
        trace?(text)
        AppState.shared?.appendLog("[Assistant] " + (ControlTools.sensitive(text) ? "(private text left out)" : String(text.prefix(500))))
    }

    private func milliseconds(_ start: ContinuousClock.Instant) -> Int { Int((ContinuousClock.now - start) / .milliseconds(1)) }

    func warm() {
        guard isReady else { return }
        let agent = session()
        Task {
            await agent.warm()
            guard self.agent === agent, problem.isEmpty else { return }
            remember(await agent.models(), kind)
        }
    }

    private func remember(_ models: [AgentModel], _ kind: AgentKind) {
        guard !models.isEmpty, catalog[kind] != models else { return }
        catalog[kind] = models
        let saved = Dictionary(uniqueKeysWithValues: catalog.map { ($0.key.rawValue, $0.value) })
        defaults.set(try? JSONEncoder().encode(saved), forKey: Self.catalogKey)
    }

    /// Asks every installed program for its models. Nothing is sent to a model.
    func refreshCatalog() {
        for kind in AgentKind.allCases where kind.executable != nil && !loading.contains(kind) {
            let running = kind == self.kind ? agent : nil
            loading.insert(kind)
            signInStatus[kind] = nil
            Task {
                defer { loading.remove(kind) }
                let agent = running ?? make(kind)
                let models = await agent.models()
                remember(models, kind)
                if !models.isEmpty { signInStatus[kind] = true }
                if running == nil {
                    agent.shutdown()
                    problems[kind] = nil
                    for await event in agent.events where models.isEmpty {
                        if case .failed(let reason) = event { problems[kind] = reason }
                        if case .needsSignIn(let reason) = event {
                            signInStatus[kind] = false
                            problems[kind] = reason
                        }
                    }
                }
            }
        }
    }

    /// Empty means the program's own default.
    func model(for kind: AgentKind) -> String {
        let saved = defaults.string(forKey: "jarvis.liveAgent.model.\(kind.rawValue)") ?? ""
        guard let known = catalog[kind], !known.isEmpty else { return saved }
        return known.contains { $0.id == saved } ? saved : ""
    }

    /// The levels the chosen model accepts.
    func efforts(for kind: AgentKind) -> [String] {
        let id = model(for: kind), models = catalog[kind] ?? []
        return (models.first { $0.id == id } ?? models.first)?.efforts ?? []
    }

    /// The lowest level unless the user picked another, because it answers soonest.
    func effort(for kind: AgentKind) -> String {
        let saved = defaults.string(forKey: "jarvis.liveAgent.effort.\(kind.rawValue)") ?? "", known = efforts(for: kind)
        if known.isEmpty || known.contains(saved) { return saved }
        return ["none", "low"].first(where: known.contains) ?? known[0]
    }

    func setModel(_ model: String, effort: String? = nil, for kind: AgentKind) {
        objectWillChange.send()
        defaults.set(model, forKey: "jarvis.liveAgent.model.\(kind.rawValue)")
        if let effort { defaults.set(effort, forKey: "jarvis.liveAgent.effort.\(kind.rawValue)") }
        guard kind == self.kind, let agent else { return }
        // A request that is running keeps the model it started with.
        guard pending == nil else { stale = true; return }
        configure(agent)
        warm()
    }

    private func configure(_ agent: any AgentSession) {
        let model = model(for: kind), effort = effort(for: kind)
        agent.setModel(model.isEmpty ? nil : model, effort: effort.isEmpty ? nil : effort)
    }

    /// An undo changes what "it" or "the last one" means.
    func tell(_ request: String, _ outcome: String) {
        guard isEnabled else { return }
        history = history.suffix(5) + [(request, outcome)]
        news = news.suffix(3) + [(request, outcome)]
    }

    /// The user turned pictures off in Settings.
    func stopSharing() { tools.mayRead = false }

    /// Forgets earlier requests.
    func startOver() {
        (history, news) = ([], [])
        if pending == nil, agent != nil { drop(); warm() }
    }

    func choose(_ kind: AgentKind) -> ControllerResult {
        guard kind.executable != nil else {
            return ControllerResult(message: "\(kind.name) isn’t installed on this Mac.", success: false)
        }
        if kind != self.kind {
            // Permission to read was given for one company only.
            tools.mayRead = false
            close("Switched to \(kind.name).")
            // What one company was told is not passed on to another.
            (history, news) = ([], [])
            ScreenMarks.shared.clear()
            self.kind = kind
            defaults.set(kind.rawValue, forKey: Self.kindKey)
            warm()
        }
        let note = isReady ? "" : " Turn on assistant mode to use it."
        return ControllerResult(message: "Using \(kind.name).\(note)", success: true, verification: .verified)
    }

    func run(_ request: String) async -> ControllerResult {
        guard pending == nil else { return ControllerResult(message: "\(kind.name) is still working on the last request.", success: false) }
        guard !Task.isCancelled else { return Self.stopped }
        let named = isNamed
        isNamed = false
        if let offer {
            self.offer = nil
            let fresh = Date().timeIntervalSince(offer.at) < 120 && FrontApp.shared.target?.processIdentifier == offer.pid
            if fresh, Self.agrees(request, to: offer.steps.map { $0.item?.label ?? $0.step.target }), let result = await take(offer, approved: named) { return result }
            if fresh, ActionConfirmation.reply(request) == false {
                askedBack = nil
                JarvisCursor.shared.fade(after: 0.2)
                return ControllerResult(message: "Okay, I left it.", success: true, verification: .verified)
            }
        }
        guard !ControlTools.sensitive(request) else { return ControllerResult(message: "Please enter passwords and codes yourself.", success: false) }
        let turn = ControlTools.Turn(takeover: takeover, enabled: tools.enabled) { [weak self] in
            self?.finish(ControllerResult(message: $0, success: false))
        }
        self.turn = turn
        self.request = request
        acted = false
        began = .now
        let model = model(for: kind), effort = effort(for: kind)
        log("→ \(kind.name) (\(model.isEmpty ? "default model" : model)\(effort.isEmpty ? "" : ", " + effort)), front app \(FrontApp.shared.target?.spokenName ?? "none"): '\(request)'")
        idle?.cancel()
        tools.bind(turn)
        tools.asksForScreenshot = request.range(of: #"(?i)\bscreen ?shot\b"#, options: .regularExpression) != nil
        tools.asksToPaste = ControlTools.asksToPaste(request)
        tools.onlyWrites = ControlTools.onlyWrites(request)
        tools.wanted = ControlTools.wanted(request)
        tools.drawsInApp = ControlTools.drawsInApp(request, before: tools.drawsInApp)
        (said, isBlind, checks, wantsPart, wasPushed, wentOn) = ([], false, 0, nil, false, false)
        ScreenMarks.shared.begin(request)
        runs += 1
        offered = []
        trail = []
        looked = false
        asking = request.components(separatedBy: "\n").first ?? request
        activity = .thinking
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                pending = continuation
                work = Task { await self.converse(request, turn) }
            }
        } onCancel: {
            Task { @MainActor in if self.turn === turn { self.finish(Self.stopped) } }
        }
    }

    /// Requests that reached the assistant.
    private(set) var runs = 0

    /// Runs the prepared step. Nil when the screen changed, so the assistant has to look.
    private func take(_ offer: Offer, approved: Bool) async -> ControllerResult? {
        var problem: String?
        let turn = ControlTools.Turn(takeover: takeover, enabled: tools.enabled) { problem = $0 }
        tools.bind(turn)
        defer { turn.end(); tools.bind(nil); activity = .idle }
        began = .now
        askedBack = nil
        for ready in offer.steps {
            activity = .acting(ready.step.title)
            let reply = await tools.perform(ready, approved: approved)
            if let problem { return ControllerResult(message: problem, success: false) }
            guard !Task.isCancelled else { return Self.stopped }
            log("\(reply.success ? "✓" : "✗") Ready step @\(ready.step.verb.rawValue) (\(milliseconds(began)) ms)\(reply.success ? reply.text.hasPrefix("Clicked ‘") ? ": " + reply.text : "" : ": " + reply.text)")
            guard reply.success else { return nil }
        }
        let names = offer.steps.compactMap(\.item?.label).map { "‘\($0.prefix(40))’" }
        tell("yes", "Jarvis did the step you had ready.")
        return ControllerResult(message: names.isEmpty ? "Done." : "Clicked \(names.joined(separator: ", ")).", success: true, verification: .verified)
    }

    /// Cleans up dictated words before they are typed. The words come back unchanged when that fails.
    func polish(_ text: String) async -> String {
        guard isReady, !isBusy, LiveEndpoint.words(text).count >= 8, !ControlTools.sensitive(text), !ControlTools.showsSecret(text) else { return text }
        isPolishing = true
        defer { isPolishing = false }
        let result = await run("Correct this dictated text and do nothing else. Jarvis types it.\nDictated: “\(text)”\nAnswer with one line: @done and the corrected text, without quotes. Use no other step.")
        // This was no request of the user.
        if history.last?.request.hasPrefix("Correct this dictated text") == true { history.removeLast() }
        askedBack = nil
        return Self.keeps(text, in: result.message) && result.success && trail.isEmpty ? result.message : text
    }

    /// A correction has about the same words. An answer or a refusal does not.
    nonisolated static func keeps(_ text: String, in fixed: String) -> Bool {
        let old = LiveEndpoint.words(text), new = Set(LiveEndpoint.words(fixed)), count = LiveEndpoint.words(fixed).count
        guard !fixed.contains(where: \.isNewline), count * 2 >= old.count, count * 2 <= old.count * 3 + 6 else { return false }
        return old.count { new.contains($0) } * 2 >= old.count
    }

    func stop() { finish(Self.stopped) }

    static let notMeant = "That didn’t sound like it was for me."
    private static let stopped = ControllerResult(message: "Stopped.", success: false)

    private func converse(_ request: String, _ turn: ControlTools.Turn) async {
        // A turn stopped a moment ago may still be closing.
        for _ in 0..<20 where writing { try? await Task.sleep(for: .milliseconds(50)) }
        if writing { drop() }
        guard self.turn === turn else { return }
        let agent = session()
        func preferences() -> [String] {
            AppState.shared?.appNotes.preferences(front: FrontApp.shared.target?.localizedName, request: request) ?? []
        }
        let screen = await tools.readScreen()
        var image: Data?, note = ""
        if sees, !isPolishing, screen != nil {
            if !tools.drawsInApp, await ControlTools.isPaintProgram(FrontApp.shared.target) { tools.drawsInApp = true }
            (image, note) = await look()
            guard self.turn === turn else { return }
        }
        var message = AgentSteps.message(request, screen: screen.map { $0 + note }, drawings: ScreenMarks.shared.drawings, earlier: asked == 0 ? history : news, preferences: preferences())
        news = []
        for _ in 0..<30 {
            guard self.turn === turn else { return }
            let outcome = await exchange(message, image, agent, turn)
            guard self.turn === turn, var report = outcome else { return }
            activity = .thinking
            image = nil
            var screen = await tools.readScreen() ?? "Jarvis cannot read this app."
            if wantsText {
                wantsText = false
                let text = await tools.readText(for: kind.name, sentTo: kind.recipient)
                guard self.turn === turn else { return }
                log("Read the screen: \(text.map { "\($0.count) characters" } ?? "not possible here")")
                screen += "\n\n" + (text ?? "Jarvis cannot read the text here.")
            }
            if let part = wantsPart {
                wantsPart = nil
                let picture = await tools.zoom(part, for: kind.name, sentTo: kind.recipient)
                guard self.turn === turn else { return }
                image = picture.image
                log(image.map { "Enlarged a part of the app: \($0.count / 1024) KB" } ?? "No enlarged picture: \(picture.problem)")
                screen += "\n\n" + (image == nil ? picture.problem : "The attached picture is the part you asked for, enlarged. The numbers on its ruler are the real positions, so use those for @click, @drag and @stroke.")
            } else if sees, !wantsPicture {
                let (picture, note) = await look()
                guard self.turn === turn else { return }
                image = picture
                screen += note
            }
            if wantsPicture {
                wantsPicture = false
                let picture = await tools.picture(for: kind.name, sentTo: kind.recipient)
                guard self.turn === turn else { return }
                image = picture.image
                if image != nil { isBlind = false }
                log(image.map { "Took a picture of the app: \($0.count / 1024) KB" } ?? "No picture: \(picture.problem)")
                screen += "\n\n" + (image == nil ? picture.problem : "The attached picture shows the same window. Positions in it match the list.")
            }
            if !said.isEmpty {
                report += "\nThe user says now, while you work: " + said.map { "“\($0)”" }.joined(separator: " and then ") + "\nDo that together with whatever is still open of the request."
                said = []
            }
            message = AgentSteps.message(report, screen: screen, drawings: ScreenMarks.shared.drawings, preferences: preferences())
        }
        if self.turn === turn { finish(ControllerResult(message: "I couldn’t finish that. Try asking for one part of it.", success: false)) }
    }

    /// A picture of the window when it looks different from the last one.
    private func look() async -> (image: Data?, note: String) {
        guard await tools.looksNew() else {
            isBlind = false
            return (nil, "\n\nThe window still looks like the last picture you got.")
        }
        let picture = await tools.picture(for: kind.name, sentTo: kind.recipient)
        guard let image = picture.image else { return (nil, "\n\nNo picture this time: \(picture.problem)") }
        isBlind = false
        log("Took a picture of the app: \(image.count / 1024) KB")
        return (image, "\n\nThe attached picture shows the window as it is now. Positions in it match the list.")
    }

    /// Runs steps while the assistant writes. Returns what to tell it next, or nil when the request is over.
    private func exchange(_ message: String, _ image: Data?, _ agent: any AgentSession, _ turn: ControlTools.Turn) async -> String? {
        let (stream, continuation) = AsyncStream.makeStream(of: Result<AgentStep, StepError>.self)
        reader = StepReader()
        steps = continuation
        writing = true
        asked += 1
        let sent = ContinuousClock.now
        var first = true
        Task { await agent.startTurn(text: message, image: image) }
        var results: [String] = [], next: String?, summary: String?, unseen = false
        for await item in stream {
            guard self.turn === turn, !Task.isCancelled else { return nil }
            // What the user just said may change the steps that are still to come.
            if said.contains(where: { !Self.isExtra($0) }), next == nil, summary == nil { next = "The user spoke, so the steps after these were not run." }
            // Whatever follows was written before the assistant knew the outcome.
            guard next == nil, summary == nil else { continue }
            if first { first = false; log("First step after \(milliseconds(sent)) ms.") }
            guard case .success(let step) = item else {
                if case .failure(let error) = item {
                    log("✗ Unknown step: \(error.line)")
                    next = "Jarvis does not know this step: \(error.line)"
                }
                continue
            }
            if step.verb == .done { summary = step.target; continue }
            if step.verb == .ignore { summary = Self.notMeant; continue }
            if step.verb == .look { next = "Here is the screen now. Continue."; continue }
            if step.verb == .see { wantsPicture = true; next = "Here is the screen with a picture. Continue."; continue }
            if let part = step.area { wantsPart = part; next = "Continue."; continue }
            if step.verb == .read { wantsText = true; next = "Here is the screen with its text. Continue."; continue }
            if let ahead = step.offered {
                if let ready = tools.prepare(ahead), offered.count < 3 { offered.append(ready) }
                continue
            }
            activity = .acting(step.title)
            let started = ContinuousClock.now
            let reply = await tools.perform(step)
            guard self.turn === turn, !Task.isCancelled else { return nil }
            if reply.success, step.verb != .list { acted = true }
            if reply.success, step.isBlind { isBlind = true }
            if reply.success, trail.last != step.title { trail.append(step.title) }
            activity = .thinking
            log("\(reply.success ? "✓" : "✗") @\(step.verb.rawValue) \(step.target.prefix(120)) (\(milliseconds(started)) ms)\(reply.success ? reply.text.hasPrefix("Clicked ‘") ? ": " + reply.text : "" : ": " + reply.text)")
            results.append("@\(step.verb.rawValue) \(step.target.prefix(80)): \(!reply.success ? "failed. " + reply.text : reply.isChecked ? (reply.text.hasPrefix("Clicked ‘") ? reply.text : "done") : "sent, but nothing visibly changed")")
            // A later step that worked shows that this one did too.
            unseen = reply.success && !reply.isChecked
            if !reply.success { next = "The last step failed and later steps were skipped. Continue another way." }
        }
        guard self.turn === turn, !Task.isCancelled else { return nil }
        if let next { return (results + [next]).joined(separator: "\n") }
        if !said.isEmpty { return (results + ["Your steps ran."]).joined(separator: "\n") }
        // Some models now and then try a tool of their own instead of a step.
        if !wasPushed, results.isEmpty, offered.isEmpty, summary == nil, reader.prose.contains("<invoke") {
            wasPushed = true
            log("\(kind.name) tried a tool it does not have, so it is asked for steps.")
            return "You have no tools here, so nothing happened. Write the steps as lines that begin with @."
        }
        // An empty answer did nothing. Asking once more usually helps.
        if !isPolishing, !wasPushed, results.isEmpty, offered.isEmpty, (summary ?? "").isEmpty, reader.prose.isEmpty {
            wasPushed = true
            log("\(kind.name) answered with nothing, so it is asked once more.")
            return "Your answer was empty, so nothing happened. Write the steps for what the user asked, and @done when it is finished."
        }
        // "I'll write it next" is no result: after the answer nothing runs any more.
        if !isPolishing, !wasPushed, offered.isEmpty, let summary, Self.onlyAnnounces(summary) {
            wasPushed = true
            log("\(kind.name) only announced the next step, so it is asked to do it.")
            return (results + ["You wrote @done but only announced work. Nothing happens after @done. Write the steps for that work now, and @done when it is finished. If it cannot be done, say why in @done."]).joined(separator: "\n")
        }
        // "Open my profile" is not done when only the menu with Profile in it is open.
        if !isPolishing, !wentOn, !unseen, let clicked = tools.clicked, JustOpened.leadsOn(request) {
            wentOn = true
            if let item = await JustOpened.shared.next(for: request, after: clicked), let step = AgentStep("@click \(item.label)") {
                guard self.turn === turn, !Task.isCancelled else { return nil }
                activity = .acting(step.title)
                let reply = await tools.perform(ControlTools.Ready(step: step, item: item), approved: false)
                guard self.turn === turn, !Task.isCancelled else { return nil }
                log("\(reply.success ? "✓" : "✗") The click opened a menu with ‘\(item.label.prefix(40))’, so Jarvis clicked it.")
                if reply.success {
                    finish(ControllerResult(message: "Opened ‘\(item.label.prefix(60))’.", success: true, verification: reply.isChecked ? .verified : .unavailable))
                    return nil
                }
            }
            let new = await JustOpened.shared.current(in: FrontApp.shared.target)
            guard self.turn === turn, !Task.isCancelled else { return nil }
            if !new.isEmpty {
                log("The last click opened something, so \(kind.name) checks whether that was all.")
                return (results + ["Your last click opened a menu or panel. That is often only the first step. If what the user asked for is in there, click it now. If the request is really finished, write only @done."]).joined(separator: "\n")
            }
        }
        // Clicks and strokes by place say nothing about whether they were right. The next picture does.
        if sees, isBlind, checks < 3 {
            checks += 1
            isBlind = false
            log("\(kind.name) checks the result in a picture.")
            return (results + ["Your steps ran. This is the window now. Compare it with everything the user asked for: is each part there, in the right place, shape and colour? Fix what is wrong or missing, with @zoom where you need the exact place. If it is right, write only @done and say what the picture shows."]).joined(separator: "\n")
        }
        // The summary was written before the last step ran, so it gets one look at the outcome.
        if unseen, !looked {
            looked = true
            log("Nothing visibly changed, so \(kind.name) checks the screen.")
            return (results + ["Jarvis saw no change after the last step. Here is the screen now. If it worked, write only @done. If not, try one other way, or say in @done that it did not work or that you could not tell. Do not repeat the click."]).joined(separator: "\n")
        }
        if !reader.prose.isEmpty { log("Said outside a step: \(reader.prose)") }
        let prose = reader.prose
        var answer = summary ?? (prose.isEmpty && !results.isEmpty ? "Done." : prose)
        // "Done." alone does not say what was done.
        if ["done", "done."].contains(answer.lowercased()), let last = trail.last { answer = "Done: \(last.prefix(1).lowercased() + last.dropFirst())." }
        finish(answer.isEmpty ? ControllerResult(message: "\(kind.name) stopped without an answer.", success: false)
                              : ControllerResult(message: String(answer.prefix(2000)), success: true, verification: unseen ? .unavailable : looked && results.isEmpty ? .submitted : .verified))
        return nil
    }

    /// A conversation beside the running one, with the same program, model and effort.
    func separateSession() -> any AgentSession {
        let agent = make(kind)
        configure(agent)
        return agent
    }

    private func session() -> any AgentSession {
        if let agent { return agent }
        let agent = make(kind)
        problem = ""
        configure(agent)
        self.agent = agent
        let events = agent.events
        listener = Task { [weak self] in
            for await event in events { if Task.isCancelled { return }; self?.receive(event) }
        }
        return agent
    }

    private func receive(_ event: AgentEvent) {
        switch event {
        case .textDelta(let text):
            guard writing, let steps else { return }
            if !problem.isEmpty { problem = "" }
            reader.add(text).forEach { steps.yield($0) }
        case .turnFinished:
            guard writing else { return }
            writing = false
            if let steps { reader.finish().forEach { steps.yield($0) } }
            steps?.finish()
        case .failed(let message), .needsSignIn(let message):
            if case .needsSignIn = event { signInStatus[kind] = false }
            problem = message
            guard writing else { return }
            writing = false
            finish(ControllerResult(message: message, success: false))
        }
    }

    private func finish(_ result: ControllerResult) {
        guard let waiting = pending else { return }
        pending = nil
        wantsText = false
        wantsPicture = false
        (wantsPart, said) = (nil, [])
        log("\(result.success ? "Finished" : "Stopped") after \(milliseconds(began)) ms: \(result.message)")
        turn?.end()
        turn = nil
        tools.bind(nil)
        steps?.finish()
        steps = nil
        work?.cancel()
        work = nil
        if writing { agent?.cancel() }
        activity = .idle
        askedBack = result.success && (Self.asks(result.message) || !offered.isEmpty) ? Date() : nil
        offer = nil
        if result.success, !offered.isEmpty, let app = FrontApp.shared.target {
            offer = Offer(steps: offered, pid: app.processIdentifier)
            // The cursor waits on the button, so a "yes" only has to press it.
            if let frame = offered[0].item.flatMap({ AX.frame($0.element) }) {
                Task { if await JarvisCursor.shared.glide(to: CGPoint(x: frame.midX, y: frame.midY), activity: UserActivity()) { JarvisCursor.shared.stay() } }
            }
        }
        if !ControlTools.sensitive(result.message) {
            let far = result.success || trail.isEmpty ? "" : " Done before that: " + trail.suffix(8).joined(separator: ", ") + "."
            history = history.suffix(5) + [(String(request.prefix(300)), String((result.message + far).prefix(400)))]
        }
        var reply = result
        if offer != nil, let question = ControlTools.question(offered) { reply = ControllerResult(message: "\(result.message) \(question)", success: true, verification: result.verification) }
        reply.assistantActed = acted
        waiting.resume(returning: reply)
        tidy()
    }

    /// Old screen lists fill a conversation, slow it down and use up the
    /// subscription. A new one starts between requests, with a short summary.
    private func tidy() {
        if !writing, asked >= 10 || stale { drop(); warm() }
        idle = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1800))
            if !Task.isCancelled { self?.startOver() }
        }
    }

    private func drop() {
        agent?.shutdown()
        agent = nil
        tools.forgetPicture()
        listener?.cancel()
        writing = false
        asked = 0
        stale = false
    }

    private func close(_ reason: String) {
        finish(ControllerResult(message: reason, success: false))
        drop()
        problem = ""
        idle?.cancel()
    }
}
