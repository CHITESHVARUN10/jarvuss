import AppKit
import ApplicationServices
import EventKit

struct AppCommandRequest: Equatable, Sendable {
    let op: String
    let target: String
    let detail: String
    let start: Int64
    let end: Int64
}

@MainActor
enum AppCommands {
    static func perform(_ command: AppCommandRequest) async -> ControllerResult {
        let c = command
        do {
            try Task.checkCancellation()
            switch c.op {
            case "reminders.add" where c.start <= 0, "calendar.add" where c.start <= 0:
                return failure("Say what time you want.")
            case "reminders.add", "reminders.list", "reminders.overdue", "calendar.add", "calendar.list", "calendar.free":
                return await schedule(c)
            case "maps.directions", "maps.search", "maps.nearby":
                guard let url = mapURL(c), NSWorkspace.shared.open(url) else { return failure("I couldn’t open Maps.") }
                return ControllerResult(message: "Opened Maps.", success: true)
            case "docker.list": return try await containers()
            case "code.line": return try await goToLine(c.target)
            default: return try await automate(c)
            }
        } catch is CancellationError {
            return failure("Command cancelled.")
        } catch SearchError.location(let reason) where reason.contains("Automation") {
            return failure("Allow Jarvis to control the app in System Settings → Privacy & Security → Automation.")
        } catch {
            return failure("I couldn’t confirm that action.")
        }
    }

    nonisolated private static func failure(_ message: String) -> ControllerResult {
        ControllerResult(message: message, success: false)
    }

    nonisolated private static func verified(_ message: String) -> ControllerResult {
        ControllerResult(message: message, success: true, verification: .verified)
    }

    nonisolated static func summary(_ items: [String], empty: String) -> String {
        guard !items.isEmpty else { return empty }
        let first = items.prefix(6).joined(separator: "\n")
        return items.count > 6 ? first + "\nAnd \(items.count - 6) more." : first
    }

    static func mapURL(_ c: AppCommandRequest) -> URL? {
        guard !c.target.isEmpty else { return nil }
        let directions = c.op == "maps.directions"
        let query = c.target + (c.op == "maps.nearby" ? " near me" : "")
        var url = URLComponents()
        url.scheme = "https"
        url.host = "maps.apple.com"
        url.path = directions ? "/directions" : "/search"
        url.queryItems = [URLQueryItem(name: directions ? "destination" : "query", value: query)]
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return url.url
    }

    private static func run(_ executable: URL, _ arguments: [String], input: Data? = nil) async throws -> ProcessOutput {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let output = try await process.runCapturingOutputAsync(timeout: 12, input: input)
        try Task.checkCancellation()
        return output
    }

    private static func containers() async throws -> ControllerResult {
        let paths = ["/Applications/Docker.app/Contents/Resources/bin/docker", "/usr/local/bin/docker", "/opt/homebrew/bin/docker"]
        guard let path = paths.first(where: FileManager.default.isExecutableFile) else {
            return failure("I couldn’t find the Docker command line tool.")
        }
        let output = try await run(URL(fileURLWithPath: path), ["container", "ls", "--format", "{{.Names}} — {{.Status}}"])
        guard output.status == 0 else { return failure("Check that Docker is running and its engine is available.") }
        return verified(summary(output.stdout.components(separatedBy: .newlines).filter { !$0.isEmpty },
                                empty: "No containers are running."))
    }

    static func lineArguments(document: String, line: String) -> [String]? {
        guard let n = Int(line), (1...9_999_999).contains(n), String(n) == line,
              let url = URL(string: document), url.isFileURL, url.host?.isEmpty != false, url.path.hasPrefix("/"),
              !url.path.contains(".app/Contents/"), url.query == nil, url.fragment == nil else { return nil }
        return ["--reuse-window", "--goto", "\(url.path):\(n)"]
    }

    private static func goToLine(_ line: String) async throws -> ControllerResult {
        guard let app = FrontApp.shared.target, app.bundleIdentifier == "com.microsoft.VSCode",
              let bundle = app.bundleURL else { return failure("Bring a VS Code editor to the front first.") }
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.4)
        guard let window = AX.element(root, kAXFocusedWindowAttribute) else { return failure("Select a VS Code window first.") }
        AXUIElementSetMessagingTimeout(window, 0.4)
        guard let document = AX.string(window, kAXDocumentAttribute),
              let args = lineArguments(document: document, line: line), let file = URL(string: document),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FrontApp.shared.target == app, AX.string(window, kAXDocumentAttribute) == document else {
            return failure("I couldn’t identify a saved file in the front VS Code window.")
        }
        let output = try await run(bundle.appendingPathComponent("Contents/Resources/app/bin/code"), args)
        return ControllerResult(message: output.status == 0 ? "Requested line \(line)." : "VS Code couldn’t open that line.",
                                success: output.status == 0)
    }

    // The caller can stop waiting even if a system permission sheet stays open.
    private static func schedule(_ c: AppCommandRequest) async -> ControllerResult {
        let (results, channel) = AsyncStream<ControllerResult>.makeStream()
        let worker = Task.detached {
            let result = await eventKit(c)
            channel.yield(result)
            channel.finish()
        }
        let deadline = Task {
            try await Task.sleep(for: .seconds(25))
            worker.cancel()
            channel.finish()
        }
        defer { deadline.cancel(); worker.cancel() }
        for await result in results where !Task.isCancelled { return result }
        return failure(Task.isCancelled ? "Command cancelled." : "I couldn’t confirm that in time.")
    }

    nonisolated private static func eventKit(_ c: AppCommandRequest) async -> ControllerResult {
        let reminders = c.op.hasPrefix("reminders.")
        let entity: EKEntityType = reminders ? .reminder : .event
        let setting = reminders ? "Reminders" : "Calendars"
        let denied = failure("Allow Jarvis full access in System Settings → Privacy & Security → \(setting).")
        let store = EKEventStore()
        guard !Task.isCancelled else { return failure("Command cancelled.") }
        if EKEventStore.authorizationStatus(for: entity) == .notDetermined {
            let (access, channel) = AsyncStream<Bool>.makeStream()
            let complete: @Sendable (Bool, Error?) -> Void = { allowed, _ in
                channel.yield(allowed)
                channel.finish()
            }
            if reminders { store.requestFullAccessToReminders(completion: complete) }
            else { store.requestFullAccessToEvents(completion: complete) }
            for await allowed in access where !allowed { return denied }
        }
        guard !Task.isCancelled, EKEventStore.authorizationStatus(for: entity) == .fullAccess else { return denied }
        let start = Date(timeIntervalSince1970: Double(c.start)), end = Date(timeIntervalSince1970: Double(c.end))
        do {
            if c.op == "reminders.add" || c.op == "calendar.add" {
                guard start > Date(), !c.target.isEmpty else { return failure("What future time should I use?") }
                if reminders {
                    guard let list = store.defaultCalendarForNewReminders(), list.allowsContentModifications else {
                        return failure("Choose a writable default list in Reminders.")
                    }
                    let item = EKReminder(eventStore: store)
                    item.calendar = list
                    item.title = c.target
                    item.dueDateComponents = Calendar.current.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute, .second], from: start)
                    item.addAlarm(EKAlarm(absoluteDate: start))
                    try Task.checkCancellation()
                    try store.save(item, commit: true)
                    let id = item.calendarItemIdentifier
                    store.reset()
                    guard let saved = store.calendarItem(withIdentifier: id) as? EKReminder, saved.title == c.target,
                          let due = saved.dueDateComponents.flatMap({ Calendar.current.date(from: $0) }),
                          Calendar.current.isDate(due, equalTo: start, toGranularity: .minute),
                          saved.alarms?.contains(where: { $0.absoluteDate == start }) == true else {
                        return failure("Check Reminders because I couldn’t confirm the new reminder.")
                    }
                    return verified("Reminder set for \(stamp(start)).")
                }
                guard let calendar = store.defaultCalendarForNewEvents, calendar.allowsContentModifications else {
                    return failure("Choose a writable default calendar in Calendar.")
                }
                let event = EKEvent(eventStore: store)
                event.calendar = calendar
                event.title = c.target
                event.startDate = start
                event.endDate = end
                try Task.checkCancellation()
                try store.save(event, span: .thisEvent, commit: true)
                let id = event.calendarItemIdentifier
                store.reset()
                guard let saved = store.calendarItem(withIdentifier: id) as? EKEvent, saved.title == c.target,
                      saved.startDate == start, saved.endDate == end else {
                    return failure("Check Calendar because I couldn’t confirm the new event.")
                }
                return verified("Added the event for \(stamp(start)).")
            }
            guard start < end else { return failure("Which dates should I check?") }
            if reminders { return await listReminders(store, start: c.start == 0 ? nil : start, end: end) }
            let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
            let events = store.events(matching: predicate).filter { event in
                event.status != .canceled && event.startDate < end && (event.endDate > start || event.startDate == start)
                    && !(event.attendees ?? []).contains { $0.isCurrentUser && $0.participantStatus == .declined }
            }.sorted { $0.startDate < $1.startDate }
            if c.op == "calendar.free" {
                let busy = events.contains { $0.availability != .free }
                return verified("You’re \(busy ? "busy" : "free") at \(stamp(start)).")
            }
            return verified(summary(events.map { "\(stamp($0.startDate, allDay: $0.isAllDay)) — \($0.title ?? "Untitled")" },
                                    empty: "No events \(c.detail)."))
        } catch {
            return EKEventStore.authorizationStatus(for: entity) == .fullAccess ? failure("I couldn’t confirm the save.") : denied
        }
    }

    nonisolated static func stamp(_ date: Date, allDay: Bool = false) -> String {
        date.formatted(date: .abbreviated, time: allDay ? .omitted : .shortened) + (allDay ? " · all day" : "")
    }

    nonisolated static func isDue(_ due: Date, allDay: Bool, start: Date?, end: Date, calendar: Calendar = .current) -> Bool {
        if let start { return start <= due && due < end }
        return due < (allDay ? calendar.startOfDay(for: end) : end)
    }

    nonisolated private static func listReminders(_ store: EKEventStore, start: Date?, end: Date) async -> ControllerResult {
        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: start, ending: end, calendars: nil)
        let (results, channel) = AsyncStream<ControllerResult>.makeStream()
        let request = store.fetchReminders(matching: predicate) { reminders in
            defer { channel.finish() }
            guard let reminders else { return }
            let items = reminders.compactMap { item -> (Date, String)? in
                guard let parts = item.dueDateComponents, let due = Calendar.current.date(from: parts),
                      isDue(due, allDay: parts.hour == nil, start: start, end: end) else { return nil }
                return (due, "\(stamp(due, allDay: parts.hour == nil)) — \(item.title ?? "Untitled")")
            }.sorted { $0.0 < $1.0 }
            channel.yield(verified(summary(items.map(\.1), empty: start == nil ? "No overdue reminders." : "No reminders due that day.")))
        }
        for await result in results { return result }
        store.cancelFetchRequest(request)
        return failure("I couldn’t read Reminders.")
    }

    struct Script {
        let source: String
        let arguments: [String]
        let message: String
    }

    private static let browsers: [PageMediaBrowser] = [.safari, .chrome, .brave]

    private static func automate(_ c: AppCommandRequest) async throws -> ControllerResult {
        let running = c.op == "tabs.find" ? browsers.filter { (c.detail.isEmpty || "\($0)" == c.detail) && !NSRunningApplication.runningApplications(withBundleIdentifier: $0.rawValue).isEmpty } : []
        let front = c.op.hasPrefix("slides.") || ["safari.reading", "tabs.find"].contains(c.op) ? FrontApp.shared.target?.bundleIdentifier : nil
        guard let script = script(c, front: front, running: running) else {
            if c.op == "safari.reading" { return failure("Bring the Safari page to the front first.") }
            if c.op == "tabs.find" { return failure("Open Safari, Chrome or Brave first.") }
            if c.op.hasPrefix("slides.") { return failure("Bring the Keynote or PowerPoint presentation to the front first.") }
            return failure("I couldn’t identify the app command.")
        }
        let reply: String
        if script.arguments.isEmpty {
            reply = try await MacScript.run(script.source, timeout: 12)
        } else {
            let output = try await run(URL(fileURLWithPath: "/usr/bin/osascript"), ["-"] + script.arguments,
                                       input: Data(script.source.utf8))
            guard output.status == 0 else {
                if output.stderr.contains("-1743") {
                    return failure("Allow Jarvis to control the app in System Settings → Privacy & Security → Automation.")
                }
                return failure("I couldn’t confirm that action.")
            }
            reply = output.stdout
        }
        try Task.checkCancellation()
        return scriptResult(c, reply: reply, message: script.message)
    }

    static func scriptResult(_ c: AppCommandRequest, reply: String, message: String) -> ControllerResult {
        if c.op == "notes.create" {
            return reply == c.target ? verified(message) : failure("Check Notes because I couldn’t confirm the new note.")
        }
        if reply == "none" { return failure("I couldn’t find a match.") }
        if reply.hasPrefix("many\n") { return failure("Which one?\n" + reply.dropFirst(5)) }
        if c.op == "tabs.find", let count = Int(reply.dropFirst(3)), reply.hasPrefix("ok ") {
            return ControllerResult(message: count > 1 && c.start == 0 ? "Switched tabs. \(count) tabs match, so say it again for the next one." : message, success: true, verification: .verified)
        }
        guard reply == "ok" else { return failure("I couldn’t confirm that action.") }
        return ControllerResult(message: message, success: true)
    }

    static func script(_ c: AppCommandRequest, front: String? = nil, running: [PageMediaBrowser] = []) -> Script? {
        func fixed(_ app: String, _ body: String, _ message: String) -> Script {
            Script(source: """
            tell application "\(app)"
                \(body)
                return "ok"
            end tell
            """, arguments: [], message: message)
        }
        switch c.op {
        case "calendar.week":
            return fixed("Calendar", "switch view to week view\nview calendar at (current date)\nactivate", "Opened this week in Calendar.")
        case "mail.draft":
            guard !c.target.isEmpty, !c.detail.isEmpty else { return nil }
            return Script(source: """
            on run argv
                set recipientText to item 1 of argv
                set subjectText to item 2 of argv
                tell application "Mail"
                    set draftMessage to make new outgoing message with properties {subject:subjectText, visible:true}
                    tell draftMessage to make new to recipient at end of to recipients with properties {address:recipientText}
                    activate
                end tell
                return "ok"
            end run
            """, arguments: [c.target, c.detail], message: "Opened an unsent Mail draft. Check the recipient.")
        case "notes.create":
            let html = c.target.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            return Script(source: """
            on run argv
                set noteHTML to item 1 of argv
                tell application "Notes"
                    set dest to default folder of default account
                    set newNote to make new note at dest with properties {body:noteHTML}
                    return plaintext of newNote
                end tell
            end run
            """, arguments: [html], message: "Created the note.")
        case "notes.find", "notes.open":
            let match = c.op == "notes.open" ? "is" : "contains"
            return Script(source: """
            on run argv
                set queryText to item 1 of argv
                tell application "Notes"
                    set hits to every note whose name \(match) queryText
                    if (count of hits) is 0 then return "none"
                    if (count of hits) is 1 then
                        show (item 1 of hits)
                        activate
                        return "ok"
                    end if
                    set choices to "many"
                    repeat with hit in hits
                        set choices to choices & linefeed & (name of hit) & " — " & (name of container of hit)
                    end repeat
                    return choices
                end tell
            end run
            """, arguments: [c.target], message: "Opened the note.")
        case "safari.reading" where front == PageMediaBrowser.safari.rawValue:
            return fixed("Safari", """
            set pageURL to URL of current tab of front window
            if pageURL does not start with "https://" and pageURL does not start with "http://" then return "none"
            add reading list item pageURL
            """, "Added the page to Reading List.")
        case "tabs.find":
            // The browser in front is looked through first.
            let open = browsers.filter(running.contains).sorted { ($0.rawValue == front ? 0 : 1) < ($1.rawValue == front ? 0 : 1) }
            guard !open.isEmpty, !c.target.isEmpty else { return nil }
            // "You tube" is written as one word in titles and addresses.
            return Script(source: tabScript(open), arguments: [c.target, c.target.filter { $0 != " " }, "\(c.start)"], message: "Switched to the matching tab.")
        case "slides.start", "slides.next", "slides.previous":
            let start = c.op == "slides.start", next = c.op == "slides.next"
            let message = start ? "Started the presentation." : next ? "Next slide." : "Previous slide."
            if front == "com.apple.iWork.Keynote" {
                let action = start ? "start front document" : "if not playing then return \"none\"\nshow \(next ? "next" : "previous")"
                return fixed("Keynote", "activate\n" + action, message)
            }
            if front == "com.microsoft.Powerpoint" {
                let action = start ? "run slide show (slide show settings of active presentation)" :
                    "go to \(next ? "next" : "previous") slide (slideshow view of slide show window of active presentation)"
                return fixed("Microsoft PowerPoint", "activate\n" + action, message)
            }
            return nil
        default: return nil
        }
    }

    // Count all matches first. A tab can move during the scan, so check again before selecting it.
    private static func tabScript(_ open: [PageMediaBrowser]) -> String {
        var scans = "", selections = ""
        for (index, browser) in open.enumerated() {
            let safari = browser == .safari
            let title = safari ? "name" : "title"
            let label = safari ? "Safari" : browser == .chrome ? "Chrome" : "Brave"
            let select = safari ? "set current tab of w to tab tabNumber of w" : "set active tab index of w to tabNumber"
            scans += """

            tell application id "\(browser.rawValue)"
                set windowPlace to 0
                repeat with w in windows
                    set windowPlace to windowPlace + 1
                    set nowAt to \(safari ? "index of current tab of w" : "active tab index of w")
                    set tabTitles to \(title) of every tab of w
                    set tabURLs to URL of every tab of w
                    repeat with i from 1 to count of tabTitles
                        set candidateTitle to item i of tabTitles
                        set candidateURL to item i of tabURLs
                        if candidateTitle contains queryText or candidateTitle contains shortText or candidateURL contains shortText then
                            set hitCount to hitCount + 1
                            -- The next one after the tab in front, then those before it, then other windows.
                            set tabRank to 50
                            if wantedPlace > 0 then
                                if hitCount is wantedPlace then set bestRank to 98
                                if hitCount is not wantedPlace then set tabRank to 99
                            end if
                            if wantedPlace is 0 and windowPlace is 1 and \(index) is 0 then
                                if i > nowAt then set tabRank to 1
                                if i < nowAt then set tabRank to 2
                                if (i as integer) is (nowAt as integer) then set tabRank to 90
                            end if
                            if tabRank < bestRank then
                                set bestRank to tabRank
                                set whichApp to "\(label)"
                                set windowID to id of w
                                set tabNumber to i as integer
                                set savedTitle to candidateTitle
                                set savedURL to candidateURL
                            end if
                        end if
                    end repeat
                end repeat
            end tell

            """
            selections += """

            if whichApp is "\(label)" then
                tell application id "\(browser.rawValue)"
                    set w to window id windowID
                    if URL of tab tabNumber of w is not savedURL then return "none"
                    if \(title) of tab tabNumber of w is not savedTitle then return "none"
                    \(select)
                    set index of w to 1
                    activate
                end tell
                return "ok " & hitCount
            end if

            """
        }
        return """
        on run argv
            set queryText to item 1 of argv
            set shortText to item 2 of argv
            set wantedPlace to (item 3 of argv) as integer
            set hitCount to 0
            set bestRank to 99
            set whichApp to ""
            \(scans)
            if hitCount is 0 then return "none"
            if whichApp is "" then return "none"
            \(selections)
        end run
        """
    }
}
