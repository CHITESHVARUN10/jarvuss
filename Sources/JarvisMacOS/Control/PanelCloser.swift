import AppKit
import ApplicationServices

/// "Close the settings page" closes that part of the app in front and never the
/// app itself: a dialog, menu, sheet or page with its own close button.
@MainActor
enum PanelCloser {
    struct Button { let label: String, role: String, frame: CGRect, inDialog: Bool }
    private struct Found: @unchecked Sendable {
        var buttons: [(element: AXUIElement, button: Button, dialog: Int?)] = [], words: Set<String> = [], texts: Set<String> = [], menus = 0
        /// The words in each dialog, the one on top last.
        var inside: [Set<String>] = []
        var dialogs: Int { inside.count }
        /// The buttons as seen from one dialog.
        func choices(_ dialog: Int?) -> [Button] {
            buttons.map { Button(label: $0.button.label, role: $0.button.role, frame: $0.button.frame, inDialog: dialog != nil && $0.dialog == dialog) }
        }
        var bounds = CGRect.zero
    }

    static func close(_ name: String) async -> ControllerResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = await FrontApp.shared.activateTarget() else { return ControllerResult(message: "Open an app first.", success: false) }
        guard !DesktopController.isTerminal(app) else { return ControllerResult(message: "Jarvis does not control terminals.", success: false) }
        let title = app.localizedName ?? "this app", shown = name.isEmpty ? "that" : "the \(name)"
        AX.wake(app.processIdentifier)
        let activity = UserActivity()
        let before = await read(app)
        let wanted = keywords(name)
        // "Close the settings page" with System Settings in front means the app's own window.
        if app.bundleIdentifier == "com.apple.systempreferences", !wanted.isEmpty, before.dialogs == 0, wanted.isSubset(of: keywords(title)), FrontApp.shared.hasKeys(app), !activity.happened {
            return await WindowController.perform(.closeWindow, app: title)
        }
        // "Close it" with only a picture or document in front means its window.
        if wanted.isEmpty, before.dialogs + before.menus == 0, ["com.apple.Preview", "com.apple.QuickTimePlayerX", "com.apple.finder", "com.apple.systempreferences"].contains(app.bundleIdentifier ?? ""), FrontApp.shared.hasKeys(app), !activity.happened {
            return await WindowController.perform(.closeWindow, app: title)
        }
        // A button called Settings does not mean that the settings are open.
        let hasButton = !wanted.isEmpty && choose(before.choices(nil).filter { button in wanted.allSatisfy { word in keywords(button.label).contains { same($0, word) } } }, for: wanted, in: before.bounds, hasDialog: true) != nil
        let isThere = hasButton || (wanted.isEmpty ? before.dialogs + before.menus > 0 : wanted.allSatisfy { word in before.texts.contains { same($0, word) } })
        let missing = ControllerResult(message: "I can’t find \(shown) in \(title).", success: false)
        let wantsMenu = name.range(of: #"(?i)menu|drop|list|options"#, options: .regularExpression) != nil
        guard isThere || wantsMenu && before.menus > 0 else { return missing }
        for attempt in 0..<3 {
            let now = attempt == 0 ? before : await read(app)
            guard !activity.happened, !Task.isCancelled, FrontApp.shared.hasKeys(app), !DesktopController.passwordFieldFocused(app) else { return ControllerResult(message: "Stopped, because you took over.", success: false) }
            // The dialog that was named, or the one on top. Another dialog may ask about unsaved work.
            let dialog = wanted.isEmpty ? now.inside.indices.last : now.inside.lastIndex { words in wanted.allSatisfy { word in words.contains { same($0, word) } } }
            // An open menu lies on top and takes the first Escape.
            if now.menus == 0, let index = choose(now.choices(dialog), for: wanted, in: now.bounds, hasDialog: now.dialogs > 0) {
                let (element, button, _) = now.buttons[index]
                let identity = ScreenReader.identity(element)
                guard !identity.isRisky else { return ControllerResult(message: "‘\(button.label)’ may do more than close it, so please click it yourself.", success: false) }
                guard await JarvisCursor.shared.glide(to: CGPoint(x: button.frame.midX, y: button.frame.midY), activity: activity) else { return ControllerResult(message: "Stopped, because you took over.", success: false) }
                defer { JarvisCursor.shared.fade() }
                guard ScreenReader.identity(element) == identity, AX.frame(element) == button.frame,
                      FrontApp.shared.hasKeys(app), !activity.happened, !Task.isCancelled else { return missing }
                JarvisCursor.shared.press()
                AXUIElementPerformAction(element, kAXPressAction as CFString)
            } else {
                // Escape can also stop something that runs in the app, so without a dialog or menu it is pressed once.
                guard now.dialogs + now.menus > 0 || attempt == 0 else { break }
                // It goes to whatever lies on top, which must be what was named.
                guard now.menus > 0 || dialog == now.inside.indices.last else { return ControllerResult(message: "Another box is open on top of \(shown). Close that one first.", success: false) }
                _ = await KeySender.press("escape")
            }
            for _ in 0..<12 {
                try? await Task.sleep(for: .milliseconds(80))
                guard app.isActive || !app.isTerminated else { break }
                let after = await read(app)
                if after.dialogs < now.dialogs || changed(now.words, after.words) || after.menus < now.menus && wantsMenu {
                    UndoJournal.shared.cannotUndo("closing \(shown)")
                    return ControllerResult(message: "Closed \(shown).", success: true, verification: .verified)
                }
                if after.menus < now.menus { break }
            }
        }
        return ControllerResult(message: "I can’t find a way to close \(shown) in \(title).", success: false)
    }

    /// A page that closes takes most of its words with it.
    nonisolated static func changed(_ before: Set<String>, _ after: Set<String>) -> Bool {
        guard before.count >= 4 else { return before != after }
        return Double(before.subtracting(after).count) >= Double(before.count) * 0.3
    }

    nonisolated static func keywords(_ text: String) -> Set<String> {
        let filler: Set<String> = ["the", "this", "that", "my", "page", "panel", "pane", "dialog", "dialogue", "box", "popup", "pop", "up", "popover", "menu", "drop", "down", "dropdown",
                                   "sheet", "modal", "overlay", "screen", "view", "section", "list", "window", "speech", "system"]
        return Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)).subtracting(filler)
    }

    /// "Setting" and "settings" are one word.
    nonisolated static func same(_ a: String, _ b: String) -> Bool {
        a == b || a.count > 3 && b.count > 3 && (a.hasPrefix(b) || b.hasPrefix(a)) && abs(a.count - b.count) <= 2
    }

    /// The close button that belongs to the panel. Nil when it is not certain.
    nonisolated static func choose(_ buttons: [Button], for wanted: Set<String>, in window: CGRect, hasDialog: Bool) -> Int? {
        func closes(_ button: Button) -> Bool {
            !coreIsRiskyControl(label: button.label) && button.label.range(of: #"(?i)^(close|dismiss|exit|hide|back to|×|✕|✖|x$)"#, options: .regularExpression) != nil
                && button.label.range(of: #"(?i)\b(tabs?|window|app|account|all|thread|chat|issue|pull request|project|file)\b"#, options: .regularExpression) == nil
        }
        let all = buttons.indices.filter { closes(buttons[$0]) }
        let named = all.filter { index in !wanted.isEmpty && wanted.allSatisfy { word in keywords(buttons[index].label).contains { same($0, word) } } }
        if named.count == 1 { return named[0] }
        let inside = all.filter { buttons[$0].inDialog }
        if inside.count == 1 { return inside[0] }
        if hasDialog { return nil }
        // A plain “Close” at the top of the page belongs to the page.
        let top = all.filter { buttons[$0].frame.midY < window.minY + window.height * 0.2 }
        return top.count == 1 ? top[0] : nil
    }

    private static func read(_ app: NSRunningApplication) async -> Found {
        let pid = app.processIdentifier
        return await Task.detached(priority: .userInitiated) { () -> Found in
            let root = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root, 0.4)
            var found = Found()
            guard let window = AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute), let bounds = AX.frame(window) else { return found }
            found.bounds = bounds
            let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXChildrenAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXValueAttribute, "AXDOMClassList"]
            var queue = [(item: window, dialog: nil as Int?, inButton: false)], index = 0
            let deadline = ContinuousClock.now + .milliseconds(1200)
            if ["AXDialog", "AXSystemDialog"].contains(AX.string(window, kAXSubroleAttribute) ?? "") { found.inside.append([]); queue[0].dialog = 0 }
            while index < queue.count, index < 5000, ContinuousClock.now < deadline {
                var (item, dialog, inButton) = queue[index]
                index += 1
                AXUIElementSetMessagingTimeout(item, 0.3)
                var raw: CFArray?
                guard AXUIElementCopyMultipleAttributeValues(item, names as CFArray, [], &raw) == .success, let values = raw as? [AnyObject], values.count == names.count,
                      let role = values[0] as? String else { continue }
                let subrole = values[1] as? String ?? ""
                let frame = AX.point(values[5]).flatMap { at in AX.size(values[6]).map { CGRect(origin: at, size: $0) } } ?? .zero
                let isShown = frame.width > 2 && frame.height > 2 && bounds.intersects(frame)
                let isDialog = isShown && index > 1 && (role == "AXSheet" || role == "AXPopover" || ["AXApplicationDialog", "AXApplicationAlertDialog", "AXDialog", "AXSystemDialog"].contains(subrole))
                if isDialog { found.inside.append([]); dialog = found.inside.count - 1 }
                if isShown, ["AXMenu", "AXListBox"].contains(role) || role == "AXList" && subrole == "AXListBox" { found.menus += 1 }
                let presses = inButton || ["AXButton", "AXLink", "AXMenuItem", "AXRadioButton", "AXPopUpButton", "AXRow", "AXCell"].contains(role)
                if !ScreenReader.isField(role) { queue += (values[2] as? [AXUIElement] ?? []).map { ($0, dialog, presses) } }
                guard isShown else { continue }
                let label = [values[3] as? String, values[4] as? String, role == "AXStaticText" || role == "AXHeading" ? values[7] as? String : nil].compactMap { $0 }.first { !$0.isEmpty } ?? ""
                guard !label.isEmpty, label.count < 80 else { continue }
                let words = label.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
                found.words.formUnion(words)
                // "Settings" in a message is not the settings page, but a short heading is.
                if !presses, words.count <= 5 { found.texts.formUnion(words) }
                if !presses, let dialog { found.inside[dialog].formUnion(words) }
                // The red button of the window closes much more than was asked.
                if ["AXButton", "AXLink"].contains(role), !["AXCloseButton", "AXMinimizeButton", "AXFullScreenButton", "AXTabButton"].contains(subrole) {
                    found.buttons.append((item, Button(label: label, role: role, frame: frame, inDialog: dialog != nil), dialog))
                }
            }
            return found
        }.value
    }
}

/// Counts and closes browser tabs by name.
@MainActor
enum BrowserTabs {
    private static func browser() -> NSRunningApplication? {
        if let front = FrontApp.shared.target, DesktopController.browsers.contains(front.bundleIdentifier ?? "") { return front }
        let open = NSWorkspace.shared.runningApplications.filter { DesktopController.browsers.contains($0.bundleIdentifier ?? "") }
        return open.count == 1 ? open[0] : nil
    }

    /// Browsers add memory use and sound to the name.
    nonisolated static func plain(_ title: String) -> String {
        title.replacingOccurrences(of: #" [-–] (Memory usage|High memory usage|Audio|Playing|Part of group|Pinned|Camera|Microphone).*$"#, with: "", options: .regularExpression)
    }

    private static func title(_ tab: AXUIElement) -> String {
        AXUIElementSetMessagingTimeout(tab, 0.2)
        return plain([kAXTitleAttribute, kAXDescriptionAttribute].lazy.compactMap { AX.string(tab, $0) }.first { !$0.isEmpty } ?? "Untitled")
    }

    static func list() async -> ControllerResult {
        guard let app = browser() else { return ControllerResult(message: "Bring a browser to the front first.", success: false) }
        let titles = await UndoJournal.tabs(app).all.map(title)
        guard !titles.isEmpty else { return ControllerResult(message: "I can’t find tabs in \(app.localizedName ?? "the browser").", success: false) }
        AnswerCard.shared.show(title: "\(titles.count) tab\(titles.count == 1 ? "" : "s") in \(app.localizedName ?? "the browser")", rows: titles)
        return ControllerResult(message: "\(titles.count) tab\(titles.count == 1 ? " is" : "s are") open.", success: true, verification: .verified)
    }

    /// Which tab each name means. Nil for a name that fits none or several.
    nonisolated static func match(_ names: [String], in titles: [String]) -> [Int?] {
        func words(_ text: String) -> [String] { text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init) }
        return names.map { name in
            var wanted = words(name)
            if wanted.count > 1, wanted.last == "tab" , wanted != ["new", "tab"] { wanted.removeLast() }
            guard !wanted.isEmpty else { return nil }
            let exact = titles.indices.filter { words(titles[$0]) == wanted }
            if let first = exact.first, exact.count == 1 || wanted == ["new", "tab"] { return first }
            let found = titles.indices.filter { index in let have = words(titles[index]); return wanted.allSatisfy { word in have.contains { $0 == word || word.count > 3 && $0.hasPrefix(word) } } }
            return found.count == 1 ? found[0] : nil
        }
    }

    static func close(_ names: [String]) async -> ControllerResult {
        func failed(_ text: String) -> ControllerResult { ControllerResult(message: text, success: false) }
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = browser() else { return failed("I can’t find a browser in front.") }
        let start = await UndoJournal.tabs(app), titles = start.all.map(title)
        // "The Research and Development tab" is one tab when there is one, and otherwise two.
        let names = names.flatMap { name in match([name], in: titles)[0] != nil ? [name] : name.replacingOccurrences(of: #"(?i)(,| and| &)+ (the )?"#, with: "|", options: .regularExpression).components(separatedBy: "|") }
        let found = match(names, in: titles)
        for (name, index) in zip(names, found) where index == nil { return failed("I can’t find a single tab for ‘\(name)’.") }
        let targets = Array(Set(found.compactMap { $0 })).sorted()
        guard targets.count < titles.count else { return failed("Those are all the tabs, so I left them open.") }
        return await close(targets, of: start, titles, in: app)
    }

    /// Everything but the tab in front, or but the ones that were named.
    static func closeOthers(_ keep: [String]) async -> ControllerResult {
        func failed(_ text: String) -> ControllerResult { ControllerResult(message: text, success: false) }
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = browser() else { return failed("I can’t find a browser in front.") }
        let start = await UndoJournal.tabs(app), titles = start.all.map(title)
        var stays: Set<Int> = []
        if keep.isEmpty {
            guard let front = start.selected, let index = start.all.firstIndex(where: { CFEqual($0, front) }) else { return failed("I can’t tell which tab is in front, so I closed nothing.") }
            stays = [index]
        } else {
            for (name, index) in zip(keep, match(keep, in: titles)) {
                guard let index else { return failed("I can’t find a single tab for ‘\(name)’, so I closed nothing.") }
                stays.insert(index)
            }
        }
        let targets = titles.indices.filter { !stays.contains($0) }
        guard !targets.isEmpty else { return ControllerResult(message: "No other tabs are open.", success: true, verification: .verified) }
        let result = await close(targets, of: start, titles, in: app)
        guard result.success else { return result }
        if let kept = stays.first, stays.count == 1 { AXUIElementPerformAction(start.all[kept], kAXPressAction as CFString) }
        return ControllerResult(message: "Closed the other \(targets.count == 1 ? "tab" : "\(targets.count) tabs").", success: true, verification: .verified)
    }

    /// "Go back" in a tab that a page opened means the tab it came from. Nil when this tab can go back by itself.
    static func leaveOpenedTab(_ app: NSRunningApplication) async -> ControllerResult? {
        guard DesktopController.browsers.contains(app.bundleIdentifier ?? ""), await WebPage.cannotGoBack(app) else { return nil }
        let start = await UndoJournal.tabs(app)
        guard start.all.count > 1, let front = start.selected, let index = start.all.firstIndex(where: { CFEqual($0, front) }) else { return nil }
        // The browser itself returns to the tab that opened this one.
        let result = await close([index], of: start, start.all.map(title), in: app)
        guard result.success else { return result }
        try? await Task.sleep(for: .milliseconds(80))
        let now = await UndoJournal.tabs(app).selected.map(title) ?? "the tab before"
        return ControllerResult(message: "Closed this tab and went back to ‘\(now.prefix(50))’.", success: true, verification: .verified)
    }

    private static func close(_ targets: [Int], of start: UndoJournal.Tabs, _ titles: [String], in app: NSRunningApplication) async -> ControllerResult {
        func failed(_ text: String) -> ControllerResult { ControllerResult(message: text, success: false) }
        app.activate()
        let activity = UserActivity()
        var closed: [String] = []
        for index in targets {
            let tab = start.all[index], count = await UndoJournal.tabs(app).all.count
            guard !activity.happened, !Task.isCancelled else { return failed("Stopped, because you took over.") }
            AXUIElementPerformAction(tab, kAXPressAction as CFString)
            var ready = false
            for _ in 0..<15 where !ready {
                try? await Task.sleep(for: .milliseconds(50))
                if let open = await UndoJournal.tabs(app).selected { ready = CFEqual(open, tab) }
            }
            // Only the tab that was asked for may close.
            guard ready, FrontApp.shared.hasKeys(app), title(tab) == titles[index], !activity.happened, await KeySender.press("cmd+w") else { return failed("I couldn’t switch to ‘\(titles[index].prefix(60))’, so I didn’t close it.") }
            var gone = false
            for _ in 0..<15 where !gone {
                try? await Task.sleep(for: .milliseconds(60))
                gone = await UndoJournal.tabs(app).all.count == count - 1
            }
            guard gone else { return failed("‘\(titles[index].prefix(60))’ did not close. It may be asking you something.") }
            closed.append(titles[index])
            UndoJournal.shared.record("closing ‘\(titles[index].prefix(40))’") { await UndoJournal.press(DesktopOp.reopenTab.shortcut!, in: app) }
        }
        if let old = start.selected, !targets.contains(where: { CFEqual(start.all[$0], old) }) { AXUIElementPerformAction(old, kAXPressAction as CFString) }
        return ControllerResult(message: "Closed \(ListFormatter.localizedString(byJoining: closed.map { "‘\($0.prefix(50))’" })).", success: true, verification: .verified)
    }
}
