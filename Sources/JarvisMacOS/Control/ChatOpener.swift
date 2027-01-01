import AppKit
import ApplicationServices

@MainActor
enum ChatOpener {
    private struct Route {
        let name, bundle, tab, search, list: String
        let headers, results, names, incomplete, ignored: Set<String>
    }

    // Identifiers from the Catalyst bundle. Their exposure through macOS AX is untested.
    private static let routes = [
        Route(name: "WhatsApp", bundle: "net.whatsapp.WhatsApp", tab: "TabBarButton_Chats",
              search: "ChatListView_SearchBar_TextField", list: "ChatListView_TableView",
              headers: ["NavigationBar_ConversationHeader", "NavigationBar_HeaderViewButton"],
              results: ["ChatListSearchView_ChatResult", "ChatListSearchView_ContactResult",
                        "ChatListSearchView_ChatResult_ContentView", "ChatListSearchView_ContactResult_ContentView"],
              names: ["ChatSessionCell_Name", "PickerView_ContactCell_Name"],
              incomplete: ["ChatListSearchView_LoadingRow", "ChatListSearchView_SeeAllButton", "ChatListSearchView_SeeAllHeaderButton"],
              ignored: ["ChatListSearchView_MessageResult", "ChatListSearchView_MessageResult_ContentView", "WAChatSessionCell_Message"])
    ]

    private static func route(_ app: String) -> Route? {
        let key = app.filter { !$0.isWhitespace }
        return routes.first { $0.name.caseInsensitiveCompare(key) == .orderedSame || $0.bundle == key }
    }

    static func supports(_ app: String) -> Bool { route(app) != nil }

    static func open(_ name: String, app: String) async -> ControllerResult {
        if let route = route(app), let opened = await openFromList(name, route) { return opened }
        return await run(name, app: app, open: true)
    }

    /// Whether this element holds the name of the chat that is open.
    nonisolated static func isHeader(_ id: String) -> Bool { ["NavigationBar_ConversationHeader", "NavigationBar_HeaderViewButton"].contains(id) }

    /// The chat is often already in the list, so nothing has to be searched. Nothing when it is not, or when two fit.
    private static func openFromList(_ name: String, _ route: Route) async -> ControllerResult? {
        guard AXIsProcessTrusted(), let app = FrontApp.running(named: route.name), app.bundleIdentifier == route.bundle, FrontApp.shared.hasKeys(app) else { return nil }
        let activity = UserActivity(), root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.5)
        guard let window = AX.element(root, kAXFocusedWindowAttribute) else { return nil }
        func find(_ fits: (String) -> Bool) -> AXUIElement? {
            var stack = [window], seen = 0
            while let next = stack.popLast(), seen < 600 {
                seen += 1
                let id = AX.string(next, kAXIdentifierAttribute) ?? ""
                if fits(id) { return next }
                // Messages hold nothing to look for here.
                if id == route.list || id == "WAMessageBubbleTableViewCell" { continue }
                stack += (AX.value(next, kAXChildrenAttribute) as? [AXUIElement] ?? []).reversed()
            }
            return nil
        }
        guard let list = find({ $0 == route.list }) else { return nil }
        let rows = (AX.value(list, kAXChildrenAttribute) as? [AXUIElement] ?? []).filter { AX.actions($0).contains(kAXPressAction) }
        let names = rows.map { plain(AX.string($0, kAXDescriptionAttribute) ?? "") }
        let known = names.indices.filter { !names[$0].isEmpty }
        guard case .one(let index) = choose(name, from: known.map { names[$0] }), !activity.happened, !Task.isCancelled,
              AXUIElementPerformAction(rows[known[index]], kAXPressAction as CFString) == .success else { return nil }
        let wanted = normalized(names[known[index]])
        for _ in 0..<40 where !Task.isCancelled {
            if let header = find({ route.headers.contains($0) }), normalized(plain(AX.string(header, kAXDescriptionAttribute) ?? "")).hasPrefix(wanted) {
                return ControllerResult(message: "Opened the chat.", success: true, verification: .verified)
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return failure("I couldn’t verify the chat header.")
    }

    /// WhatsApp puts invisible marks around names.
    nonisolated static func plain(_ text: String) -> String { text.filter { !$0.unicodeScalars.allSatisfy(\.properties.isDefaultIgnorableCodePoint) } }

    static func search(_ query: String, app: String) async -> ControllerResult {
        await run(query, app: app, open: false)
    }

    enum Choice: Equatable { case none, one(Int), several(Int), incomplete }

    nonisolated static func normalized(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // A missing name is an unreadable result, never permission to assume uniqueness.
    nonisolated static func choose(_ query: String, from names: [String?]) -> Choice {
        let key = normalized(query)
        guard !key.isEmpty else { return .none }
        var exact = [Int](), partial = [Int]()
        for (i, name) in names.enumerated() {
            guard let title = name.map(normalized), !title.isEmpty else { return .incomplete }
            if title == key { exact.append(i) }
            else if " \(title) ".contains(" \(key) ") { partial.append(i) }
        }
        let matches = exact.isEmpty ? partial : exact
        guard let index = matches.first else { return .none }
        return matches.count == 1 ? .one(index) : .several(matches.count)
    }

    private static func run(_ text: String, app: String, open: Bool) async -> ControllerResult {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let route = route(app) else { return failure("Chat search isn’t supported in that app.") }
        guard !query.isEmpty, query.rangeOfCharacter(from: .controlCharacters) == nil else {
            return failure("Give me a single search phrase.")
        }
        guard AXIsProcessTrusted() else { return failure("Allow Accessibility access for Jarvis first.") }
        do { return try await Session(route: route).run(query, open: open) }
        catch is CancellationError { return failure("Stopped chat search.") }
        catch { return failure("I couldn’t confirm the chat search.") }
    }

    private static func failure(_ message: String) -> ControllerResult {
        ControllerResult(message: message, success: false)
    }

    private struct Snapshot {
        var field, tab: AXUIElement?
        var rows: [AXUIElement] = []
        var names: [String?] = []
        var incomplete = false
        var header: String?
    }

    @MainActor private struct Session {
        let route: Route
        let activity = UserActivity()
        let deadline = ContinuousClock.now + .seconds(4.8)

        func check(_ app: NSRunningApplication? = nil) throws {
            guard !Task.isCancelled, !activity.happened, app?.isActive != false else { throw CancellationError() }
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
        }

        func wait<T>(_ app: NSRunningApplication? = nil, for read: () async throws -> T?) async throws -> T {
            while true {
                try check(app)
                if let value = try await read() {
                    try check(app)
                    return value
                }
                try await Task.sleep(for: .milliseconds(35))
            }
        }

        func run(_ query: String, open: Bool) async throws -> ControllerResult {
            try check()
            guard AppController.applicationURL(route.name) != nil else { return failure("Chat app not found.") }
            let launch = Task {
                try check()
                _ = await AppController().openAndWaitForLaunch(appName: route.name)
            }
            defer { launch.cancel() }
            let app: NSRunningApplication = try await wait {
                guard let app = FrontApp.running(named: route.name), app.bundleIdentifier == route.bundle, app.isActive else { return nil }
                return app
            }
            let root = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.12)
            let window: AXUIElement = try await wait(app) { AX.element(root, kAXFocusedWindowAttribute) }
            var switched = false
            let field: AXUIElement = try await wait(app) {
                let view = try await scan(window, app, .field)
                if view.field == nil, !switched, let tab = view.tab, AX.actions(tab).contains(kAXPressAction) {
                    try check(app)
                    switched = true
                    AXUIElementPerformAction(tab, kAXPressAction as CFString)
                }
                return view.field
            }
            func focused() -> Bool {
                guard let front = AX.element(root, kAXFocusedWindowAttribute), CFEqual(front, window),
                      let current = AX.element(root, kAXFocusedUIElementAttribute), CFEqual(current, field),
                      AX.string(field, kAXIdentifierAttribute) == route.search else { return false }
                return ScreenReader.isField(AX.string(field, kAXRoleAttribute) ?? "")
            }
            try check(app)
            if !focused() {
                try check(app)
                AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                _ = try await wait(app) { focused() ? true : nil }
            }
            // Direct AX writes cannot spill into a composer if focus changes.
            func setSearch(_ value: String) async throws {
                guard focused() else { throw CancellationError() }
                try check(app)
                guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, value as CFString) == .success else {
                    throw URLError(.cannotWriteToFile)
                }
                _ = try await wait(app) { focused() && AX.string(field, kAXValueAttribute) == value ? true : nil }
            }
            // Don't reuse rows belonging to the previous search.
            if open, AX.string(field, kAXValueAttribute) != "" {
                try await setSearch("")
                _ = try await wait(app) {
                    let cleared = try await scan(window, app, .results)
                    return !cleared.incomplete && cleared.rows.isEmpty ? true : nil
                }
            }
            try await setSearch(query)
            guard open else {
                // Readback confirms the field value, not that Catalyst refreshed its results.
                return ControllerResult(message: "Entered the search in \(route.name).", success: true, verification: .submitted)
            }

            var previous: [String?] = []
            var incomplete = false
            var changed = ContinuousClock.now
            let results: Snapshot = try await wait(app) {
                let current = try await scan(window, app, .results)
                if current.names != previous || current.incomplete != incomplete {
                    incomplete = current.incomplete
                    previous = current.names
                    changed = .now
                }
                guard !current.rows.isEmpty, ContinuousClock.now - changed >= .milliseconds(250) else { return nil }
                if current.incomplete, case .several = choose(query, from: current.names) { return current }
                return current.incomplete ? nil : current
            }
            switch choose(query, from: results.names) {
            case .none: return failure("No matching chat. I left the search open.")
            case .incomplete: return failure("I couldn’t identify every chat. I left the search open.")
            case .several(let count):
                let amount = results.incomplete ? "at least \(count)" : String(count)
                return failure("I found \(amount) matching chats. Give me a fuller name.")
            case .one(let index):
                let row = results.rows[index]
                let fresh = try await scan(row, app, .results)
                guard !results.incomplete, let name = results.names[index], !fresh.incomplete, fresh.names == [name],
                      AX.actions(row).contains(kAXPressAction),
                      route.results.contains(AX.string(row, kAXIdentifierAttribute) ?? ""),
                      AX.string(field, kAXValueAttribute) == query, focused() else {
                    return failure("I couldn’t safely open that result.")
                }
                try check(app)
                guard AXUIElementPerformAction(row, kAXPressAction as CFString) == .success else {
                    return failure("I couldn’t open the chat.")
                }
                do {
                    let _: Bool = try await wait(app) {
                        guard let front = AX.element(root, kAXFocusedWindowAttribute), CFEqual(front, window),
                              let title = try await scan(window, app, .header).header else { return nil }
                        return normalized(title) == normalized(name) ? true : nil
                    }
                } catch is CancellationError { throw CancellationError() }
                catch { return failure("I couldn’t verify the chat header.") }
                return ControllerResult(message: "Opened the chat.", success: true, verification: .verified)
            }
        }

        enum Part { case field, results, header }

        // Never use a row’s combined description, which may include a message preview.
        func scan(_ window: AXUIElement, _ app: NSRunningApplication, _ part: Part) async throws -> Snapshot {
            var snapshot = Snapshot()
            var stack: [(AXUIElement, Int?)] = [(window, nil)]
            let keys = [kAXIdentifierAttribute, kAXRoleAttribute, kAXChildrenAttribute] as CFArray
            var count = 0
            while let (element, parentRow) = stack.popLast() {
                count += 1
                if count.isMultiple(of: 32) { await Task.yield() }
                try check(app)
                AXUIElementSetMessagingTimeout(element, 0.10)
                var raw: CFArray?
                guard AXUIElementCopyMultipleAttributeValues(element, keys, [], &raw) == .success,
                      let values = raw as? [AnyObject], values.count == 3 else {
                    snapshot.incomplete = true
                    continue
                }
                let id = values[0] as? String ?? ""
                let role = values[1] as? String ?? ""
                if part == .field, id == route.tab { snapshot.tab = element }
                if part == .field, id == route.search, ScreenReader.isField(role) {
                    snapshot.field = element
                    return snapshot
                }
                var row = parentRow
                if part == .results {
                    if route.incomplete.contains(id) { snapshot.incomplete = true }
                    if route.results.contains(id), row == nil {
                        row = snapshot.rows.count
                        snapshot.rows.append(element)
                        snapshot.names.append(nil)
                    }
                }
                if (part == .header && route.headers.contains(id)) || (row != nil && route.names.contains(id)) {
                    let label = [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].lazy
                        .compactMap { AX.string(element, $0) }.first { !$0.isEmpty }
                    if let row {
                        if snapshot.names[row] != nil { snapshot.incomplete = true }
                        snapshot.names[row] = label
                    } else if let label {
                        snapshot.header = label
                        return snapshot
                    }
                }
                if route.ignored.contains(id) { continue }
                for child in (values[2] as? [AXUIElement] ?? []).reversed() { stack.append((child, row)) }
            }
            try check(app)
            return snapshot
        }
    }
}
