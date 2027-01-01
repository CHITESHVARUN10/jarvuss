import AppKit
import ApplicationServices

/// Opens, starts and steers the threads of T3 Code. Its sidebar names every
/// thread, project and state, so nothing here guesses a place on screen.
@MainActor
enum T3Code {
    struct Row: @unchecked Sendable {
        let element: AXUIElement
        let title: String, project: String, status: String, isCurrent: Bool
        var isWorking: Bool { ["working", "running", "connecting", "starting"].contains(where: status.lowercased().hasPrefix) }
        var core: ThreadRow { ThreadRow(title: title, project: project, status: status) }
    }
    struct Project: @unchecked Sendable {
        let element: AXUIElement, name: String, isOpen: Bool
        var add: AXUIElement?
    }
    struct Sidebar: @unchecked Sendable {
        var rows: [Row] = [], projects: [Project] = []
        var search: AXUIElement?
    }

    /// The bench stands in for the real app with a page of its own.
    static var bench: (pid: pid_t, keys: Data)?

    static func sends(_ command: DesktopCommand) -> Bool { command.op == .threadWrite && command.value == 1 || command.op == .t3Git && !["menu", "fill"].contains(command.target) }
    static func isT3(_ app: NSRunningApplication?) -> Bool { if let bench { return app?.processIdentifier == bench.pid }; return app?.bundleIdentifier?.hasPrefix("com.t3tools.t3code") == true }

    /// "Next chat" or "toggle the sidebar" mean T3 Code while it is in front.
    static func command(_ text: String) -> PlannedAction? {
        guard isT3(FrontApp.shared.target) else { return nil }
        return coreT3Command(raw: text).flatMap { RustPipeline.map($0) }
    }

    static func perform(_ command: DesktopCommand) async -> ControllerResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        let activity = UserActivity()
        guard let app = await front() else { return failed("I can’t find T3 Code on this Mac.") }
        guard !activity.happened, !Task.isCancelled else { return stopped }
        let place = command.place, name = command.target
        switch command.op {
        case .t3Key: return await key(name, wish: command.value, app, activity)
        case .threadNew: return await start(in: place, app, activity)
        case .threadSearch: return await search(name, app, activity)
        case .threadList:
            guard let bar = await sidebar(app, activity) else { return noSidebar }
            return list(bar.rows, only: name)
        case .threadNext, .threadPrevious:
            guard let bar = await sidebar(app, activity) else { return noSidebar }
            guard let now = bar.rows.firstIndex(where: \.isCurrent) else {
                return await key(command.op == .threadNext ? "thread.next" : "thread.previous", wish: 0, app, activity)
            }
            let next = now + (command.op == .threadNext ? 1 : -1)
            guard bar.rows.indices.contains(next) else { return failed(next < 0 ? "This is the first thread." : "This is the last thread.") }
            return await open(bar.rows[next], app, activity)
        case .threadOpen:
            switch await find(command, app, activity) {
            case .failure(let problem): return problem.result
            case .success(let rows):
                // Asked for the running one while looking at a running one: the other one is meant.
                let row = name == "#running" ? rows.first { !$0.isCurrent } ?? rows[0] : rows[0]
                return await open(row, app, activity)
            }
        case .threadWrite:
            if !place.isEmpty {
                switch await find(DesktopCommand(op: .threadOpen, target: place), app, activity) {
                case .failure(let problem): return problem.result
                case .success(let rows):
                    guard rows.count == 1 || command.value == 0 else { return several(rows) }
                    let opened = rows[0].isCurrent ? nil : await open(rows[0], app, activity)
                    if let opened, opened.verification != .verified { return opened }
                }
            }
            return await write(await LiveAgent.shared.polish(name), sends: sends(command), app, activity)
        case .agentOpen: return await openAgent(command, app, activity)
        case .agentList:
            await showDetails(app, activity)
            let agents = await agents(app), wanted = name == "#running" ? agents.filter(\.isWorking) : agents
            guard !wanted.isEmpty else { return done(name == "#running" ? "No sub-agent is running." : "This thread has no sub-agents.", verified: true) }
            return done("\(wanted.count) sub-agent\(wanted.count == 1 ? "" : "s"): \(wanted.prefix(5).map(\.title).joined(separator: ", ")).", verified: true)
        case .agentStop:
            await showDetails(app, activity)
            let running = await agents(app).filter { $0.stop != nil }
            let fits = name.isEmpty ? running : coreMatchThreads(spoken: name, project: "", position: 0, threads: running.map(\.core)).map { running[Int($0)] }
            guard fits.count == 1, let stop = fits[0].stop else { return failed(fits.isEmpty ? "I can’t find that sub-agent running." : "Several sub-agents run. Say which one.") }
            return await press(stop, app, activity) ?? done("Stopped ‘\(fits[0].title.prefix(60))’.")
        case .t3Press:
            guard let window = window(app), let button = await element(in: window, where: { $0.name == name }) else { return failed("I can’t find ‘\(name)’ in T3 Code.") }
            return await press(button, app, activity) ?? done("\(name).")
        case .t3Copy: return await copyAnswer(app, activity)
        case .t3Git: return await git(name, message: place, app, activity)
        case .t3Find:
            let found = await key("chat.find", wish: 0, app, activity)
            guard found.success else { return found }
            // The message box and the terminal are text areas, so words never land there.
            var ready = false
            for _ in 0..<25 where !ready {
                try? await Task.sleep(for: .milliseconds(40))
                ready = AX.element(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedUIElementAttribute).flatMap { AX.string($0, kAXRoleAttribute) } == "AXTextField"
            }
            guard ready, !activity.happened else { return ready ? stopped : failed("The search of this thread didn’t open.") }
            guard await KeySender.press("cmd+a") else { return stopped }
            let typed = await DesktopController.shared.insert(name, in: app)
            return typed.success ? done("Searching this thread for ‘\(name.prefix(60))’.") : typed
        case .threadStop, .threadSettle, .threadSnooze, .threadPin: return await change(command, app, activity)
        default: return failed("Jarvis can’t do that in T3 Code yet.")
        }
    }

    // MARK: - Threads

    private struct Problem: Error { let result: ControllerResult }

    private static func find(_ command: DesktopCommand, _ app: NSRunningApplication, _ activity: UserActivity, retries: Bool = true) async -> Result<[Row], Problem> {
        guard var bar = await sidebar(app, activity) else { return .failure(Problem(result: noSidebar)) }
        func matches() -> [Row] {
            coreMatchThreads(spoken: command.target, project: command.place, position: Int32(command.value), threads: bar.rows.map(\.core)).map { bar.rows[Int($0)] }
        }
        var found = matches()
        // A folded project does not list its threads.
        if found.isEmpty, !command.place.isEmpty, let folder = project(command.place, bar), !folder.isOpen,
           !activity.happened, await fold(folder.name, false, app, activity) {
            for _ in 0..<15 where found.isEmpty {
                try? await Task.sleep(for: .milliseconds(80))
                if let now = await read(app) { bar = now; found = matches() }
            }
        }
        // Words left in the search field hide the other threads.
        if found.isEmpty, let field = bar.search, AX.string(field, kAXValueAttribute)?.isEmpty == false, await clear(field, app, activity) {
            for _ in 0..<12 where found.isEmpty {
                try? await Task.sleep(for: .milliseconds(80))
                if let now = await read(app) { bar = now; found = matches() }
            }
        }
        // The thread may be in a folded project that nobody named.
        if found.isEmpty, command.place.isEmpty, !command.target.isEmpty {
            for name in bar.projects.filter({ !$0.isOpen }).prefix(8).map(\.name) where found.isEmpty {
                guard !activity.happened, !Task.isCancelled else { return .failure(Problem(result: stopped)) }
                guard await fold(name, false, app, activity) else { continue }
                for _ in 0..<8 where found.isEmpty {
                    try? await Task.sleep(for: .milliseconds(50))
                    if let now = await read(app) { bar = now; found = matches() }
                }
                if found.isEmpty { _ = await fold(name, true, app, activity) }
            }
        }
        if command.target.isEmpty, command.place.isEmpty, command.value == 0 {
            // "Open the thread" alone: the one that runs, if that is clear.
            let working = bar.rows.filter(\.isWorking)
            found = working.count == 1 ? working : []
            if found.isEmpty { return .failure(Problem(result: failed("Which thread? Say its name, its project or its number."))) }
        }
        guard found.isEmpty else { return .success(found) }
        // The sidebar was just closing, or was redrawn while it was read or unfolded, so one look is not enough.
        if retries, !activity.happened, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
            return await find(command, app, activity, retries: false)
        }
        let what = command.target == "#running" ? "a running thread" : command.target == "#waiting" ? "a thread that waits for you"
            : command.target.isEmpty ? "that thread" : "a thread named ‘\(command.target)’"
        return .failure(Problem(result: failed("I can’t find \(what)\(command.place.isEmpty ? "" : " in ‘\(command.place)’") in T3 Code.")))
    }

    /// Folds or unfolds a project. The list may be redrawn between reading and pressing, so it looks again each time.
    private static func fold(_ name: String, _ folds: Bool, _ app: NSRunningApplication, _ activity: UserActivity) async -> Bool {
        for _ in 0..<5 {
            guard !activity.happened, !Task.isCancelled else { return false }
            if let folder = await read(app)?.projects.first(where: { $0.name == name }) {
                if folder.isOpen != folds { return true }
                if AXUIElementPerformAction(folder.element, kAXPressAction as CFString) == .success { return true }
            }
            try? await Task.sleep(for: .milliseconds(60))
        }
        return false
    }

    private static func project(_ name: String, _ bar: Sidebar) -> Project? {
        let rows = bar.projects.map { ThreadRow(title: "", project: $0.name, status: "") }
        return coreMatchThreads(spoken: "", project: name, position: 0, threads: rows).first.map { bar.projects[Int($0)] }
    }

    private static func open(_ row: Row, _ app: NSRunningApplication, _ activity: UserActivity) async -> ControllerResult {
        let shown = "‘\(row.title.prefix(60))’\(row.project.isEmpty ? "" : " in \(row.project)")"
        if row.isCurrent { return done("\(shown) is already open.", verified: true) }
        // The list is redrawn while threads run, so the row may be a new one by the time the cursor arrives.
        let again = { await read(app)?.rows.first { $0.title == row.title && $0.project == row.project }?.element }
        if let problem = await press(row.element, app, activity, again: again) { return problem }
        for turn in 0..<25 {
            try? await Task.sleep(for: .milliseconds(80))
            if Task.isCancelled { return stopped }
            // A press on a row that was just redrawn is lost. Opening a thread twice changes nothing.
            if turn == 8, !activity.happened, let element = await again() { _ = AXUIElementPerformAction(element, kAXPressAction as CFString) }
            if await read(app)?.rows.contains(where: { $0.isCurrent && $0.title == row.title && $0.project == row.project }) == true {
                return done("Opened \(shown).", verified: true)
            }
        }
        return done("Asked T3 Code to open \(shown).")
    }

    private static func start(in place: String, _ app: NSRunningApplication, _ activity: UserActivity) async -> ControllerResult {
        let open = await picker(app)
        guard !place.isEmpty else { return open == nil ? await key("chat.new", wish: 0, app, activity, done: "New thread. Say which project.") : done("Say which project.") }
        if open == nil, let bar = await sidebar(app, activity), let folder = project(place, bar), let add = folder.add {
            if let problem = await press(add, app, activity, again: { await read(app)?.projects.first { $0.name == folder.name }?.add }) { return problem }
            return done("New thread in \(folder.name).")
        }
        // The sidebar only lists projects with threads. The picker has all of them.
        if open == nil { _ = await key("chat.new", wish: 0, app, activity) }
        var names = open
        for _ in 0..<20 where names?.isEmpty ?? true { try? await Task.sleep(for: .milliseconds(80)); names = await picker(app) }
        guard let names, !activity.happened, !Task.isCancelled else { return failed("The list of projects didn’t open in T3 Code.") }
        let rows = names.map { ThreadRow(title: "", project: $0, status: "") }
        guard let index = coreMatchThreads(spoken: "", project: place, position: 0, threads: rows).first else { return failed("I can’t find a project named ‘\(place)’ in T3 Code.") }
        let name = names[Int(index)]
        guard await ScreenReader.typeInPicker(name, app) == true else { return failed("The project search didn’t take ‘\(name)’.") }
        for _ in 0..<20 {
            // Return opens the highlighted row, so it must be the right one.
            if await chosen(app) == name {
                guard !activity.happened, !Task.isCancelled, FrontApp.shared.hasKeys(app), await KeySender.press("return") else { return stopped }
                for _ in 0..<15 { if await picker(app) == nil { return done("New thread in \(name).", verified: true) }; try? await Task.sleep(for: .milliseconds(80)) }
                return done("New thread in \(name).")
            }
            try? await Task.sleep(for: .milliseconds(60))
        }
        return failed("I couldn’t pick ‘\(name)’ in the list.")
    }

    /// The projects in the open "New thread" picker, or nil when it is closed.
    private static func picker(_ app: NSRunningApplication) async -> [String]? {
        guard let window = window(app), let dialog = await element(in: window, where: { $0.role == "AXGroup" && $0.name == "Command palette" }) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            var names: [String] = [], stack = [dialog], seen = 0
            while let next = stack.popLast(), seen < 1500 {
                seen += 1
                guard let node = node(next) else { continue }
                // A row's own text joins everything in it; its first part is the name.
                if node.role == "AXStaticText", let first = node.children.first.flatMap({ self.node($0) }) { names.append(first.words); continue }
                stack += node.children.reversed()
            }
            return names.filter { !$0.isEmpty }
        }.value
    }

    /// The highlighted row of the picker.
    private static func chosen(_ app: NSRunningApplication) async -> String? {
        guard let focus = AX.element(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedUIElementAttribute), AX.bool(focus, kAXSelectedAttribute) == true else { return nil }
        return node(focus)?.children.first.flatMap { node($0) }?.words
    }

    private static func search(_ words: String, _ app: NSRunningApplication, _ activity: UserActivity) async -> ControllerResult {
        guard let field = await sidebar(app, activity)?.search else { return noSidebar }
        guard await focus(field, app, activity) else { return failed("I couldn’t reach the search field.") }
        guard await KeySender.press("cmd+a"), await focus(field, app, activity) else { return stopped }
        let typed = await DesktopController.shared.insert(words, in: app)
        return typed.success ? done("Searching threads for ‘\(words.prefix(60))’.") : typed
    }

    private static func clear(_ field: AXUIElement, _ app: NSRunningApplication, _ activity: UserActivity) async -> Bool {
        guard await focus(field, app, activity), await KeySender.press("cmd+a"), await focus(field, app, activity) else { return false }
        return await KeySender.press("delete")
    }

    private static func list(_ rows: [Row], only: String) -> ControllerResult {
        let wanted = only.isEmpty ? rows : coreMatchThreads(spoken: only, project: "", position: 0, threads: rows.map(\.core)).map { rows[Int($0)] }
        let kind = only == "#running" ? "running" : only == "#waiting" ? "waiting for you" : "open"
        guard !wanted.isEmpty else { return done("No thread is \(kind).", verified: true) }
        let names = wanted.prefix(5).map { "\($0.title) in \($0.project)" }.joined(separator: ", ")
        return done("\(wanted.count) thread\(wanted.count == 1 ? " is" : "s are") \(kind): \(names)\(wanted.count > 5 ? " and \(wanted.count - 5) more" : "").", verified: true)
    }

    private static func change(_ command: DesktopCommand, _ app: NSRunningApplication, _ activity: UserActivity) async -> ControllerResult {
        guard let bar = await sidebar(app, activity) else { return noSidebar }
        let stops = command.op == .threadStop, row: Row
        // "Stop the running thread" may mean another one. "Stop this thread" never does.
        let any = stops && command.target == "#running"
        if command.target.isEmpty || any, command.place.isEmpty, command.value == 0 {
            let working = bar.rows.filter(\.isWorking), now = bar.rows.first(where: \.isCurrent)
            if let now, !stops || now.isWorking { row = now }
            else if any || now == nil, stops, working.count == 1 { row = working[0] }
            else { return failed(any && working.count > 1 ? "Several threads are running. Say which one." : stops ? "This thread is not running." : "Open a thread first.") }
        } else {
            switch await find(command, app, activity) {
            case .failure(let problem): return problem.result
            case .success(let found):
                let fits = stops && found.count > 1 ? found.filter(\.isWorking) : found
                // Opening the wrong thread is harmless. Stopping or settling it is not.
                guard fits.count == 1 else { return fits.isEmpty ? failed("That thread is not running.") : several(fits) }
                row = fits[0]
            }
        }
        let shown = "‘\(row.title.prefix(60))’"
        switch command.op {
        case .threadSettle, .threadSnooze:
            let settles = command.op == .threadSettle
            guard let button = await element(in: row.element, where: { $0.name == (settles ? "Settle thread" : "Snooze thread") }) else { return failed("I can’t find that button for \(shown).") }
            let again = { () async -> AXUIElement? in
                guard let now = await read(app)?.rows.first(where: { $0.title == row.title && $0.project == row.project }) else { return nil }
                return await element(in: now.element, where: { $0.name == (settles ? "Settle thread" : "Snooze thread") })
            }
            if let problem = await press(button, app, activity, again: again) { return problem }
            guard settles else { return done("Pick how long to snooze \(shown).") }
            // The list may be drawn anew at that moment, and a press on the old button does nothing.
            for attempt in 0..<2 {
                for _ in 0..<10 {
                    if let rows = await read(app)?.rows, !rows.isEmpty, await again() == nil { return done("Settled \(shown).", verified: true) }
                    try? await Task.sleep(for: .milliseconds(80))
                }
                guard attempt == 0, let fresh = await again() else { continue }
                // Chrome can accept a press and lose it. A click goes another way, if nothing lies over the button.
                if let box = AX.frame(fresh), let frame = window(app).flatMap(AX.frame),
                   let hit = await ScreenReader.hit(AXUIElementCreateApplication(app.processIdentifier), at: CGPoint(x: box.midX, y: box.midY)),
                   CFEqual(hit, fresh) || AX.element(hit, kAXParentAttribute).map({ CFEqual($0, fresh) }) == true {
                    guard !activity.happened, !Task.isCancelled, FrontApp.shared.hasKeys(app) else { return stopped }
                    _ = await PageScroller.click(app, at: CGPoint(x: box.midX, y: box.midY), in: frame)
                } else if let problem = await press(fresh, app, activity, again: again) { return problem }
            }
            return failed("I pressed Settle, but \(shown) is still open.")
        case .threadPin:
            if !row.isCurrent { let opened = await open(row, app, activity); if opened.verification != .verified { return opened } }
            return await key("thread.pin", wish: 0, app, activity, done: "Pinned or unpinned \(shown).")
        default:
            guard row.isWorking else { return failed("\(shown) is not running.") }
            if !row.isCurrent { let opened = await open(row, app, activity); if opened.verification != .verified { return opened } }
            guard let window = window(app), let button = await element(in: window, where: { $0.name == "Stop generation" }) else { return failed("I can’t find the stop button.") }
            if let problem = await press(button, app, activity) { return problem }
            return done("Stopped \(shown).")
        }
    }

    // MARK: - Sub-agents

    struct Agent: @unchecked Sendable {
        let element: AXUIElement, title: String, isWorking: Bool
        var stop: AXUIElement?
        var core: ThreadRow { ThreadRow(title: title, project: "", status: isWorking ? "Working" : "") }
    }

    /// The details list the agents, so a hidden panel would look like a thread without any.
    private static func showDetails(_ app: NSRunningApplication, _ activity: UserActivity) async {
        guard await isOpen("threadPanel.toggle", app) == false, await key("threadPanel.toggle", wish: 1, app, activity).success else { return }
        for _ in 0..<15 where await isOpen("threadPanel.toggle", app) != true { try? await Task.sleep(for: .milliseconds(80)) }
    }

    /// The agents of this thread, from the details on the right. A finished one shows how long ago.
    static func agents(_ app: NSRunningApplication) async -> [Agent] {
        guard let window = window(app), let details = await element(in: window, where: { $0.role == "AXGroup" && $0.name == "Thread details" }) else { return [] }
        return await Task.detached(priority: .userInitiated) {
            var found: [Agent] = [], stack = [details], seen = 0
            while let next = stack.popLast(), seen < 1500 {
                seen += 1
                guard let node = node(next) else { continue }
                guard node.role == "AXButton" else { stack += node.children.reversed(); continue }
                if node.name.hasPrefix("Stop subagent "), let last = found.indices.last, node.name.hasSuffix(found[last].title) {
                    found[last] = Agent(element: found[last].element, title: found[last].title, isWorking: true, stop: next)
                } else if let title = agentTitle(node.title) { found.append(Agent(element: next, title: title, isWorking: false)) }
            }
            return found
        }.value
    }

    /// "Fix the tests 4m" is an agent. "Previous agents 3 failed 36" and "Commit & push" are not.
    nonisolated static func agentTitle(_ label: String) -> String? {
        guard !label.hasPrefix("Previous agents"), let time = label.range(of: #" (?:now|\d+[smhdw])$"#, options: .regularExpression), time.lowerBound > label.startIndex else { return nil }
        return String(label[..<time.lowerBound])
    }

    private static func openAgent(_ command: DesktopCommand, _ app: NSRunningApplication, _ activity: UserActivity) async -> ControllerResult {
        guard let window = window(app) else { return failed("T3 Code has no window open.") }
        if command.target.isEmpty, command.value == 0 {
            // From one agent back to all of them.
            if let back = await element(in: window, where: { $0.name == "Back to subagents" }) { return await press(back, app, activity) ?? done("Here are the sub-agents.") }
        }
        var list = await element(in: window, where: { $0.name == "Open subagents in panel" })
        // The same button says "Close right panel" while they are shown.
        let shown = list == nil ? await element(in: window, where: { $0.name == "Close right panel" }) : nil
        if shown != nil, command.target.isEmpty, command.value == 0 { return done("The sub-agents are open.", verified: true) }
        if list == nil, shown == nil, await isOpen("threadPanel.toggle", app) == false {
            _ = await key("threadPanel.toggle", wish: 1, app, activity)
            for _ in 0..<15 where list == nil { try? await Task.sleep(for: .milliseconds(80)); list = await element(in: window, where: { $0.name == "Open subagents in panel" }) }
        }
        guard list != nil || shown != nil else { return failed("This thread has no sub-agents.") }
        if command.target.isEmpty, command.value == 0, let list { return await press(list, app, activity) ?? done("Here are the sub-agents.") }
        let agents = await agents(app)
        let found = coreMatchThreads(spoken: command.target, project: "", position: Int32(command.value), threads: agents.map(\.core))
        guard let first = found.first.map({ agents[Int($0)] }) else { return failed("I can’t find that sub-agent in this thread.") }
        // One that was sent a second task is listed again. The one at work is meant.
        let agent = found.map { agents[Int($0)] }.first { $0.title == first.title && $0.isWorking } ?? first
        if let problem = await press(agent.element, app, activity) { return problem }
        for _ in 0..<15 {
            if await element(in: window, where: { $0.name == "Message \(agent.title)" || $0.name == "Back to subagents" }) != nil { return done("Opened ‘\(agent.title.prefix(60))’.", verified: true) }
            try? await Task.sleep(for: .milliseconds(80))
        }
        return done("Opened ‘\(agent.title.prefix(60))’.")
    }

    /// Only answers can be forked, so the copy button beside the last "Fork" belongs to the last answer.
    private static func copyAnswer(_ app: NSRunningApplication, _ activity: UserActivity) async -> ControllerResult {
        guard let window = window(app) else { return failed("T3 Code has no window open.") }
        let button: AXUIElement? = await Task.detached(priority: .userInitiated) {
            var stack = [window], copy: AXUIElement?, last: AXUIElement?, seen = 0
            while let next = stack.popLast(), seen < 6000 {
                seen += 1
                guard let node = node(next) else { continue }
                if node.name == "Copy message" { copy = next } else if node.name == "Fork from this response" { last = copy }
                // The panel on the right shows another conversation.
                if node.role == "AXTextArea", node.name.hasPrefix("Message") { break }
                stack += node.children.reversed()
            }
            return last
        }.value
        guard let button else { return failed("I can’t find an answer to copy.") }
        let before = NSPasteboard.general.changeCount
        if let problem = await press(button, app, activity) { return problem }
        for _ in 0..<15 where NSPasteboard.general.changeCount == before { try? await Task.sleep(for: .milliseconds(60)) }
        return NSPasteboard.general.changeCount != before ? done("Copied the last answer.", verified: true) : failed("T3 Code didn’t copy the answer.")
    }

    // MARK: - Commit and push

    private static func git(_ step: String, message own: String, _ app: NSRunningApplication, _ first: UserActivity) async -> ControllerResult {
        var step = step
        // Words already in the open window are the user's message, whatever the step is called.
        let started = await commitField(app)
        if started.map({ !words(in: $0).isEmpty }) == true, step == "commit_push" { step = "finish_push" }
        let isPasting = ["fill", "send", "send_push"].contains(step)
        let copied = isPasting ? coreCommitMessage(raw: own.isEmpty ? NSPasteboard.general.string(forType: .string) ?? "" : own) : ""
        guard !isPasting || !copied.isEmpty else { return failed("Nothing is copied. Copy your commit message first, or say “commit with the message …”.") }
        guard copied.count <= 5000 else { return failed("What you copied is too long for a commit message.") }
        let pushes = ["push", "commit_push", "send_push", "finish_push"].contains(step), project = await gitGroup(app)?.name
        if pushes {
            let words = step == "finish_push" ? started.map(words(in:)) ?? "" : copied
            let detail = step == "push" ? "This sends your commits to the remote." : words.isEmpty
                ? "T3 Code writes the message itself. For your own, copy it and say “commit with the message I copied and push”." : String(words.prefix(300))
            guard await ActionConfirmation.shared.ask(step == "push" ? "Push?" : "Commit and push?", detail: detail, action: step == "push" ? "Push" : "Commit and push") else { return failed("Didn’t push it.") }
        }
        let activity = pushes ? UserActivity() : first
        func item(_ name: String) async -> Result<AXUIElement, Problem> {
            guard let options = await gitOptions(app, activity) else { return .failure(Problem(result: failed("I can’t find the Git actions in T3 Code."))) }
            if await menuItem("Commit", app) == nil, let problem = await press(options, app, activity) { return .failure(Problem(result: problem)) }
            guard let found = await appears({ await menuItem(name, app) }) else { return .failure(Problem(result: failed("The menu beside the commit button didn’t open."))) }
            guard AX.bool(found, kAXEnabledAttribute) != false else {
                await KeySender.press("escape")
                return .failure(Problem(result: failed(name == "Push" ? "There is nothing to push." : "There is nothing to commit.")))
            }
            return .success(found)
        }
        func push() async -> ControllerResult {
            // After a commit T3 Code first reads the project again, and until then Push may be grey.
            guard await gitGroup(app)?.name == project else { return failed("Another project is open now, so I didn’t push.") }
            var last = failed("There is nothing to push.")
            for _ in 0..<4 {
                switch await item("Push") {
                case .failure(let problem): last = problem.result; try? await Task.sleep(for: .milliseconds(700))
                case .success(let button):
                    if let problem = await press(button, app, activity) { return problem }
                    return await finishPush()
                }
                if activity.happened || Task.isCancelled { return stopped }
            }
            return last
        }
        /// On the main branch T3 Code asks once more. The user has already said yes to that.
        func finishPush() async -> ControllerResult {
            if let button = await appears(tries: 12, { await button({ $0.hasPrefix("Push to ") || $0.hasPrefix("Commit & push to ") }, app) }) {
                if let problem = await press(button, app, UserActivity()) { return problem }
            }
            UndoJournal.shared.cannotUndo("pushing")
            guard await settles(app) else { return done("T3 Code is still pushing.") }
            let next = await offered(app)
            // With other changes waiting, the button says nothing about the push.
            if next.hasPrefix("Commit") { return done("Pushed. There are newer changes that aren’t committed.") }
            return next.hasPrefix("Push") ? failed("T3 Code didn’t finish the push. Look at its message.") : done("Pushed.", verified: true)
        }

        switch step {
        case "menu":
            guard case .failure(let problem) = await item("Commit") else { return done("Opened the menu.", verified: true) }
            // A grey "Commit" is still an open menu.
            return problem.result
        case "push": return await push()
        case "commit_push":
            guard started == nil else { return failed("The commit window is open. Say “paste my message” first, or “commit”.") }
            guard await gitOptions(app, activity) != nil, await offered(app).hasPrefix("Commit") else { return await push() }
            if let main = await button({ $0 == "Commit & push" }, app) {
                if let problem = await press(main, app, activity) { return problem }
                return await finishPush()
            }
            // On another branch the button would also open a pull request, so commit and push one after the other.
        default: break
        }

        var field = started
        if field == nil {
            switch await item("Commit") {
            case .failure(let problem): return problem.result
            case .success(let found):
                if let problem = await press(found, app, activity) { return problem }
                field = await appears { await commitField(app) }
            }
            guard field != nil else { return failed("T3 Code didn’t open the commit window.") }
            if step == "commit" { return done("The commit window is open. Copy your message and say “paste the commit message”, or say “commit” again.", verified: true) }
        }
        guard let field else { return failed("T3 Code didn’t open the commit window.") }
        if isPasting {
            guard await focus(field, app, activity) else { return failed("I couldn’t reach the commit message.") }
            if !words(in: field).isEmpty { guard await KeySender.press("cmd+a") else { return stopped } }
            let typed = await DesktopController.shared.insert(copied, in: app, isDictated: true)
            guard typed.success else { return typed }
            func plain(_ text: String) -> String { text.filter { !$0.isWhitespace } }
            guard await appears({ plain(words(in: field)) == plain(copied) ? field : nil }) != nil else { return failed("The commit message didn’t arrive whole, so I didn’t commit.") }
            if step == "fill" { return done("Your message is in the commit window. Say “commit” or “commit and push”.", verified: true) }
        }
        guard let commit = await button({ $0 == "Commit" }, app), AX.bool(commit, kAXEnabledAttribute) != false else { return failed("I can’t find the Commit button.") }
        if let problem = await press(commit, app, UserActivity()) { return problem }
        for _ in 0..<20 { if await commitField(app) == nil { break }; try? await Task.sleep(for: .milliseconds(80)) }
        UndoJournal.shared.cannotUndo("committing")
        guard await settles(app) else { return done("T3 Code is still committing\(pushes ? ", so I haven’t pushed yet" : "").") }
        guard await commitField(app) == nil else { return failed("T3 Code didn’t commit. Look at its message.") }
        // An agent may have changed more files meanwhile. "Push" is only offered when there is a commit.
        if pushes { return await push() }
        return await offered(app).hasPrefix("Commit") ? done("Sent the commit, but there are still changes. Look at T3 Code.") : done("Committed.", verified: true)
    }

    private static func words(in field: AXUIElement) -> String { AX.string(field, kAXValueAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }

    private static func appears(tries: Int = 25, _ look: () async -> AXUIElement?) async -> AXUIElement? {
        for _ in 0..<tries where !Task.isCancelled {
            if let found = await look() { return found }
            try? await Task.sleep(for: .milliseconds(60))
        }
        return nil
    }

    private static func commitField(_ app: NSRunningApplication) async -> AXUIElement? {
        guard let window = window(app), await element(in: window, where: { $0.role == "AXButton" && $0.name == "Commit on new branch" }) != nil else { return nil }
        // The window holds one text box, and what is behind it is hidden from view.
        return await element(in: window, where: { $0.role == "AXTextArea" && !$0.name.hasPrefix("Message") && $0.name != "Terminal input" })
    }
    private static func button(_ fits: @escaping @Sendable (String) -> Bool, _ app: NSRunningApplication) async -> AXUIElement? {
        guard let window = window(app) else { return nil }
        return await element(in: window, where: { $0.role == "AXButton" && fits($0.name) })
    }
    private static func menuItem(_ name: String, _ app: NSRunningApplication) async -> AXUIElement? {
        guard let window = window(app) else { return nil }
        return await element(in: window, where: { $0.role == "AXMenuItem" && $0.name == name })
    }
    private static func gitGroup(_ app: NSRunningApplication) async -> (element: AXUIElement, name: String)? {
        guard let window = window(app), let group = await element(in: window, where: { $0.role == "AXGroup" && $0.name.hasPrefix("Git actions") }) else { return nil }
        return (group, ScreenReader.name(group))
    }
    /// The arrow beside the commit button. The panel that holds it may be closed.
    private static func gitOptions(_ app: NSRunningApplication, _ activity: UserActivity) async -> AXUIElement? {
        func look() async -> AXUIElement? {
            guard let window = window(app) else { return nil }
            return await element(in: window, where: { ["AXPopUpButton", "AXMenuButton", "AXButton"].contains($0.role) && $0.name == "Git action options" })
        }
        if let found = await look() { return found }
        await showDetails(app, activity)
        return await appears(look)
    }
    /// What the main button offers next, such as "Commit & push" or "Push". Nothing when it is grey.
    private static func offered(_ app: NSRunningApplication) async -> String {
        guard let group = await gitGroup(app)?.element, let first = await element(in: group, where: { $0.role == "AXButton" }), AX.bool(first, kAXEnabledAttribute) != false else { return "" }
        return ScreenReader.name(first)
    }
    /// The arrow is gone while T3 Code works, and comes back when it is done.
    private static func settles(_ app: NSRunningApplication) async -> Bool {
        let clock = ContinuousClock.now
        var calm = 0
        while ContinuousClock.now - clock < .seconds(45), !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
            guard let window = window(app) else { continue }
            let back = await element(in: window, where: { ["AXPopUpButton", "AXMenuButton", "AXButton"].contains($0.role) && $0.name == "Git action options" })
            calm = back.map { AX.bool($0, kAXEnabledAttribute) != false } == true ? calm + 1 : 0
            if calm >= 5 { return true }
        }
        return false
    }

    // MARK: - The message box

    private static func messageBox(_ app: NSRunningApplication) async -> AXUIElement? {
        guard let window = window(app) else { return nil }
        return await element(in: window, where: { $0.role == "AXTextArea" && $0.name.hasPrefix("Message") })
    }

    /// A dictated prompt goes into the message box and is not sent.
    static func put(_ text: String, in app: NSRunningApplication) async -> ControllerResult { await write(text, sends: false, app, UserActivity(), isDictated: true) }

    /// T3 Code when it was named, however the name was heard.
    static func running(_ spoken: String) -> NSRunningApplication? {
        guard spoken.range(of: #"(?i)^(?:t|d|tea) ?(?:3|three)(?: ?code)?$"#, options: .regularExpression) != nil else { return nil }
        return isT3(FrontApp.shared.target) ? FrontApp.shared.target : NSWorkspace.shared.runningApplications.first { isT3($0) }
    }

    private static func write(_ text: String, sends: Bool, _ app: NSRunningApplication, _ first: UserActivity, isDictated: Bool = false) async -> ControllerResult {
        var activity = first, box: AXUIElement?
        for _ in 0..<12 where box == nil {
            box = await messageBox(app)
            if box == nil { try? await Task.sleep(for: .milliseconds(100)) }
        }
        guard let box else { return failed("I can’t find the message box in T3 Code.") }
        guard await focus(box, app, activity) else { return failed("I couldn’t reach the message box.") }
        func message() -> String? { AX.string(box, kAXValueAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines) }
        if !text.isEmpty {
            let typed = await DesktopController.shared.insert(text, in: app, isDictated: isDictated)
            guard typed.success, sends else { return typed }
            activity = UserActivity()
        }
        guard sends else { return done("The message box is ready.", verified: true) }
        guard let words = message() else { return failed("I can’t read the message, so I didn’t send it.") }
        guard !words.isEmpty else { return failed("There is no message to send.") }
        let name = ScreenReader.name(box), title = String(name.dropFirst("Message ".count).prefix(60)), thread = await read(app)?.rows.first(where: \.isCurrent)?.title
        guard !activity.happened else { return stopped }
        guard await ActionConfirmation.shared.ask("Send this in T3 Code?", detail: (title.isEmpty ? "" : "To ‘\(title)’: ") + String(words.prefix(300)), action: "Send") else {
            return failed("Didn’t send it. The message is still in the box.")
        }
        activity = UserActivity()
        // The answer was for this message in this thread, and both may have changed since.
        guard let now = await messageBox(app), CFEqual(now, box), await focus(box, app, activity), ScreenReader.name(box) == name,
              await read(app)?.rows.first(where: \.isCurrent)?.title == thread, message() == words, !activity.happened,
              FrontApp.shared.hasKeys(app), !Task.isCancelled else { return failed("The thread or the message changed, so I didn’t send it.") }
        guard await KeySender.press("return") else { return stopped }
        UndoJournal.shared.cannotUndo("sending")
        for _ in 0..<15 {
            try? await Task.sleep(for: .milliseconds(80))
            if message() != words { return done("Sent.", verified: true) }
        }
        return done("Pressed Return to send it.")
    }

    private static func focus(_ field: AXUIElement, _ app: NSRunningApplication, _ activity: UserActivity) async -> Bool {
        guard !activity.happened, !Task.isCancelled else { return false }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        for _ in 0..<15 {
            if let now = AX.element(root, kAXFocusedUIElementAttribute), ScreenReader.isSame(now, as: field) { return FrontApp.shared.hasKeys(app) && !activity.happened }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return false
    }

    // MARK: - Shortcuts

    /// What T3 Code uses unless the user changed it.
    nonisolated private static let defaults = [
        "sidebar.toggle": "mod+b", "terminal.toggle": "mod+j", "rightPanel.toggle": "mod+alt+b", "threadPanel.toggle": "mod+shift+b", "diff.toggle": "mod+d",
        "preview.toggle": "mod+shift+j", "commandPalette.toggle": "mod+k", "modelPicker.toggle": "mod+shift+m", "filePicker.toggle": "mod+p",
        "projectSearch.toggle": "mod+shift+f", "usage.open": "mod+u", "composer.effort": "mod+shift+e", "composer.increaseEffort": "ctrl+shift+.",
        "composer.decreaseEffort": "ctrl+shift+,", "navigation.back": "mod+[", "navigation.forward": "mod+]", "chat.new": "mod+n",
        "thread.next": "ctrl+tab", "thread.previous": "ctrl+shift+tab", "thread.pin": "mod+shift+p", "chat.find": "mod+f",
    ]
    private static let names = [
        "sidebar.toggle": "the sidebar", "terminal.toggle": "the terminal", "rightPanel.toggle": "the right panel", "threadPanel.toggle": "the thread panel", "diff.toggle": "the changes",
        "preview.toggle": "the preview", "commandPalette.toggle": "the command menu", "modelPicker.toggle": "the model picker", "filePicker.toggle": "the file picker",
        "projectSearch.toggle": "project search", "usage.open": "usage", "composer.effort": "the effort menu",
    ]

    /// The user's own shortcut for a T3 Code command, written the way Jarvis presses keys.
    nonisolated static func shortcut(_ command: String, in file: Data?) -> String? {
        let own = file.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] } ?? []
        let keys = own.filter { $0["command"] as? String == command }.compactMap { $0["key"] as? String } + [defaults[command]].compactMap { $0 }
        return keys.lazy.map {
            $0.lowercased().replacingOccurrences(of: "mod+", with: "cmd+").replacingOccurrences(of: "option+", with: "alt+")
                .replacingOccurrences(of: "arrow", with: "").replacingOccurrences(of: "enter", with: "return")
        }.first {
            // A plain Return sends the message and Escape stops the thread, so neither is ever used as a shortcut.
            guard let key = KeySender.parse($0), let last = $0.split(separator: "+").last, !["return", "escape", "delete"].contains(last) else { return false }
            return !key.flags.isDisjoint(with: [.maskCommand, .maskControl, .maskAlternate]) || last.range(of: "^f[0-9]+$", options: .regularExpression) != nil
        }
    }

    private static func key(_ command: String, wish: Int, _ app: NSRunningApplication, _ activity: UserActivity, done message: String? = nil) async -> ControllerResult {
        // The same key opens and closes a panel, so look before pressing it.
        if wish != 0, let open = await isOpen(command, app), open == (wish > 0), let name = names[command] {
            return done("\(name.prefix(1).uppercased() + name.dropFirst()) \(open ? "is open" : "is closed").", verified: true)
        }
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3/userdata/keybindings.json")
        guard let combo = shortcut(command, in: bench?.keys ?? (try? Data(contentsOf: file))) else { return failed("T3 Code has no shortcut for that.") }
        guard FrontApp.shared.hasKeys(app), !activity.happened, !Task.isCancelled, await KeySender.press(combo) else { return stopped }
        let verb = wish < 0 ? "Closed" : wish > 0 ? "Opened" : "Switched"
        return done(message ?? names[command].map { "\(verb) \($0)." } ?? "Done.")
    }

    private static let switches = ["terminal.toggle": "Toggle terminal drawer", "rightPanel.toggle": "Toggle right panel", "threadPanel.toggle": "Toggle thread details panel"]

    private static func isOpen(_ command: String, _ app: NSRunningApplication) async -> Bool? {
        if command == "sidebar.toggle" { return await read(app) != nil }
        guard let label = switches[command], let window = window(app), let button = await element(in: window, where: { $0.name == label }) else { return nil }
        return (AX.value(button, kAXValueAttribute) as? Int).map { $0 != 0 }
    }

    // MARK: - Reading the window

    private static func front() async -> NSRunningApplication? {
        func running() -> NSRunningApplication? { NSWorkspace.shared.runningApplications.first { isT3($0) && $0.activationPolicy == .regular } }
        if let app = running(), FrontApp.shared.hasKeys(app) { return app }
        guard await AppController().openAndWaitForLaunch(appName: running()?.localizedName ?? "T3 Code").success else { return nil }
        for _ in 0..<60 {
            if let app = running(), app.isActive { return app }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    private static func window(_ app: NSRunningApplication) -> AXUIElement? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.5)
        return AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute)
    }

    /// The sidebar, opened first when it is hidden.
    private static func sidebar(_ app: NSRunningApplication, _ activity: UserActivity) async -> Sidebar? {
        let fresh = AX.wake(app.processIdentifier), clock = ContinuousClock.now
        var asked = false
        while ContinuousClock.now - clock < .seconds(fresh ? 6 : 3), !Task.isCancelled {
            if let bar = await read(app), !bar.rows.isEmpty || !bar.projects.isEmpty { return bar }
            if !asked, ContinuousClock.now - clock > .milliseconds(fresh ? 3000 : 700) {
                asked = true
                // The settings take the place of the thread list and have a way back at the top.
                if let window = window(app), let back = await element(in: window, where: { ["AXButton", "AXLink"].contains($0.role) && $0.name.range(of: #"^(Back|Go back|Close settings|Back to .{1,20})$"#, options: [.regularExpression, .caseInsensitive]) != nil && $0.name != "Back to subagents" }) {
                    guard await press(back, app, activity) == nil else { return nil }
                    for _ in 0..<12 { if let bar = await read(app), !bar.rows.isEmpty || !bar.projects.isEmpty { return bar }; try? await Task.sleep(for: .milliseconds(100)) }
                }
                if await read(app) == nil { _ = await key("sidebar.toggle", wish: 0, app, activity) }
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    private struct Node { let element: AXUIElement, role: String, name: String, title: String, words: String, children: [AXUIElement] }

    nonisolated private static func node(_ element: AXUIElement) -> Node? {
        AXUIElementSetMessagingTimeout(element, 0.4)
        var raw: CFArray?
        let keys = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXChildrenAttribute] as CFArray
        guard AXUIElementCopyMultipleAttributeValues(element, keys, AXCopyMultipleAttributeOptions(), &raw) == .success, let all = raw as? [AnyObject], all.count == 5 else { return nil }
        let title = all[1] as? String ?? "", about = all[2] as? String ?? ""
        return Node(element: element, role: all[0] as? String ?? "", name: about.isEmpty ? title : about, title: title, words: all[3] as? String ?? "", children: all[4] as? [AXUIElement] ?? [])
    }

    /// The first element that fits, in reading order.
    private static func element(in root: AXUIElement, where fits: @escaping @Sendable ((role: String, name: String)) -> Bool) async -> AXUIElement? {
        await Task.detached(priority: .userInitiated) {
            var stack = [root], seen = 0
            let clock = ContinuousClock.now
            while let next = stack.popLast(), seen < 6000, ContinuousClock.now - clock < .seconds(2) {
                seen += 1
                guard let node = node(next) else { continue }
                if fits((node.role, node.name)) { return next }
                stack += node.children.reversed()
            }
            return nil
        }.value
    }

    /// Where the threads are, so that a scroll never lands in the conversation beside them.
    static func listFrame(_ app: NSRunningApplication) async -> CGRect? {
        guard let window = window(app), let bar = await element(in: window, where: { $0.role == "AXGroup" && $0.name == "Threads" }), let frame = AX.frame(bar) else { return nil }
        return frame.width > 60 && frame.height > 120 ? frame : nil
    }

    static func read(_ app: NSRunningApplication) async -> Sidebar? {
        guard let window = window(app), let bar = await element(in: window, where: { $0.role == "AXGroup" && $0.name == "Threads" }) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            var found = Sidebar(), stack = [bar], seen = 0
            let clock = ContinuousClock.now
            while let next = stack.popLast(), seen < 3000, ContinuousClock.now - clock < .seconds(2) {
                seen += 1
                guard let node = node(next) else { continue }
                if node.role == "AXComboBox", node.name == "Search threads" { found.search = next; continue }
                guard node.role == "AXButton" else { stack += node.children.reversed(); continue }
                if node.name.hasPrefix("New thread in ") {
                    if found.projects.last.map({ "New thread in \($0.name)" == node.name }) == true { found.projects[found.projects.count - 1].add = next }
                    continue
                }
                let texts = node.children.compactMap { self.node($0) }
                if let title = texts.first(where: { $0.role == "AXStaticText" })?.words, texts.contains(where: { $0.name == "Settle thread" }) || node.name.hasPrefix(title + ", ") {
                    let parts = parse(node.name, title: title, project: found.projects.last?.name)
                    found.rows.append(Row(element: next, title: title, project: parts.project, status: parts.status, isCurrent: AX.string(next, "AXARIACurrent").map { $0 != "false" } ?? false))
                } else if !node.title.isEmpty, AX.value(next, kAXExpandedAttribute) != nil {
                    found.projects.append(Project(element: next, name: node.title, isOpen: AX.bool(next, kAXExpandedAttribute) ?? true))
                }
            }
            // Only a project has its own "New thread" button. Without this, Settings and Usage look like folded projects.
            found.projects.removeAll { $0.add == nil }
            return found
        }.value
    }

    /// "Fix login, Working, garden_app" → its state and project.
    nonisolated static func parse(_ label: String, title: String, project: String?) -> (project: String, status: String) {
        var rest = label.hasPrefix(title) ? String(label.dropFirst(title.count)) : ""
        let owner = project.flatMap { rest.hasSuffix(", \($0)") ? $0 : nil } ?? rest.components(separatedBy: ", ").last ?? ""
        if !owner.isEmpty, rest.hasSuffix(owner) { rest.removeLast(owner.count) }
        return (owner, rest.trimmingCharacters(in: CharacterSet(charactersIn: ", ")))
    }

    // MARK: - Pressing

    private static func press(_ element: AXUIElement, _ app: NSRunningApplication, _ activity: UserActivity, again: (() async -> AXUIElement?)? = nil) async -> ControllerResult? {
        guard !activity.happened, !Task.isCancelled else { return stopped }
        // A thread further down the list has no height until it is scrolled into view.
        if AX.frame(element).map({ $0.height < 4 }) ?? true { AXUIElementPerformAction(element, "AXScrollToVisible" as CFString); try? await Task.sleep(for: .milliseconds(80)) }
        if let frame = AX.frame(element), frame.height >= 4 {
            guard await JarvisCursor.shared.glide(to: CGPoint(x: frame.midX, y: frame.midY), activity: activity) else { return stopped }
            JarvisCursor.shared.press()
        }
        defer { JarvisCursor.shared.fade() }
        guard !activity.happened, !Task.isCancelled, !app.isTerminated else { return stopped }
        var error = AXUIElementPerformAction(element, kAXPressAction as CFString)
        for _ in 0..<3 where error == .invalidUIElement || error == .actionUnsupported {
            guard let element = await again?(), !activity.happened, !Task.isCancelled else { break }
            error = AXUIElementPerformAction(element, kAXPressAction as CFString)
        }
        return error == .success || error == .cannotComplete ? nil : failed("T3 Code didn’t take the click.")
    }

    private static func several(_ rows: [Row]) -> ControllerResult {
        failed("Several threads fit: \(rows.prefix(3).map { "‘\($0.title.prefix(40))’" }.joined(separator: ", ")). Say more of the name.")
    }
    private static var stopped: ControllerResult { failed("Stopped, because you took over.") }
    private static var noSidebar: ControllerResult { failed("I can’t find the list of threads in T3 Code.") }
    private static func failed(_ message: String) -> ControllerResult { ControllerResult(message: message, success: false) }
    private static func done(_ message: String, verified: Bool = false) -> ControllerResult {
        ControllerResult(message: message, success: true, verification: verified ? .verified : .submitted)
    }
}
