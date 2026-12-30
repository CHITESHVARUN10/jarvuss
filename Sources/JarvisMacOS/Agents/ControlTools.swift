import AppKit
import ApplicationServices

/// Runs one assistant step after checking it.
@MainActor
final class ControlTools {
    /// One guard spans model thinking, tool execution and waits for confirmation.
    @MainActor
    final class Turn {
        /// Using the Mac while the assistant only thinks is not taking over.
        private var activity: UserActivity?
        private var confirming = false
        private let enabled: (@MainActor () -> Bool)?
        private let deadline: ContinuousClock.Instant
        private let takeover: (() -> Bool)?
        private var watch: Task<Void, Never>?
        private var remaining = 25
        private var stop: ((String) -> Void)?

        init(timeout: Duration = .seconds(180), takeover: (() -> Bool)? = nil,
             enabled: (@MainActor () -> Bool)? = nil, stop: @escaping (String) -> Void) {
            deadline = .now + timeout
            self.takeover = takeover
            self.enabled = enabled
            self.stop = stop
            watch = Task { [weak self] in
                while self?.check() == true { try? await Task.sleep(for: .milliseconds(60)) }
            }
        }

        func check() -> Bool {
            guard let stop, !Task.isCancelled else { return false }
            if ContinuousClock.now >= deadline { stop("I stopped after three minutes.") }
            else if enabled?() == false { stop("Live control is off.") }
            else if !confirming && activity != nil && (takeover?() ?? activity?.happened ?? false) { stop("Stopped because you took over.") }
            else { return true }
            end()
            return false
        }

        func beginActing() { if activity == nil { activity = UserActivity() } }

        // A global monitor excludes the Jarvis panel itself. Input in another app
        // still stops the turn while the user is deciding. The deadline stays live.
        func confirm(_ title: String, detail: String, action: String) async -> Bool {
            guard check(), !confirming, !ActionConfirmation.shared.isWaiting else { return false }
            confirming = true
            let monitor = takeover == nil ? NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.stop?("Stopped because you took over.") }
            } : nil
            let approved = await ActionConfirmation.shared.ask(title, detail: detail, action: action)
            if let monitor { NSEvent.removeMonitor(monitor) }
            activity = UserActivity()
            confirming = false
            guard approved else {
                stop?("Action cancelled.")
                end()
                return false
            }
            return check()
        }

        func allowCall() -> Bool {
            guard check() else { return false }
            guard remaining > 0 else { stop?("I stopped after 25 steps."); end(); return false }
            remaining -= 1
            return true
        }

        func end() { stop = nil; watch?.cancel() }
    }

    /// The numbers last sent to the assistant. A click checks its control again.
    struct Screen {
        private var next = 1
        private var entries: [Int: ScreenElement] = [:]
        private(set) var pid: pid_t?

        mutating func clear() { entries.removeAll(); pid = nil }

        mutating func replace(pid: pid_t, elements: [ScreenElement]) -> String {
            clear()
            self.pid = pid
            return elements.prefix(80).map { item in
                let id = next
                next += 1
                entries[id] = item
                let label = item.label.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(80)
                return "#\(id) \(item.role.dropFirst(item.role.hasPrefix("AX") ? 2 : 0).prefix(32)): \(label)"
            }.joined(separator: "\n")
        }

        subscript(id: Int) -> ScreenElement? { entries[id] }
    }

    let enabled: @MainActor () -> Bool
    private let runCommand: @MainActor (PlannedAction) async -> ToolReply
    private var screen = Screen()
    private var turn: Turn?
    private static let stale = ToolReply.refused("That control changed or is gone.")
    private static let stopped = ToolReply.refused("Live control stopped.")
    private static let invalid = ToolReply.refused("Jarvis can’t do that step.")

    init(enabled: @escaping @MainActor () -> Bool = { LiveControl.shared.isEnabled },
         runCommand: @escaping @MainActor (PlannedAction) async -> ToolReply) {
        self.enabled = enabled
        self.runCommand = runCommand
    }

    func bind(_ turn: Turn?) {
        screen.clear()
        self.turn = turn
    }

    private func ready(_ current: Turn) -> Bool {
        turn === current && current.check() && enabled() && !ActionConfirmation.shared.isWaiting
    }

    // No field values, clipboard contents or URLs are needed to identify a control.
    nonisolated static func sensitive(_ text: String) -> Bool {
        text.range(of: #"(?i)password|passcode|passphrase|api[ _-]?key|private[ _-]?key|access[ _-]?token|secret[ _-]?key|one[ -]?time[ -]?(code|password)|verification code|\botp\b|bearer\s+|\b(sk-|gh[pousr]_|github_pat_|xox[baprs]-)\S{8,}|[A-Za-z0-9_+/=-]{32,}"#, options: .regularExpression) != nil
    }

    /// What is on screen, or nil when Jarvis must not read it.
    func readScreen() async -> String? {
        guard let turn, ready(turn), AXIsProcessTrusted(), let app = FrontApp.shared.target, usable(app) else { return nil }
        AX.wake(app.processIdentifier)
        let elements = await Self.controls(app.processIdentifier)
        guard ready(turn), FrontApp.shared.target == app, !DesktopController.passwordFieldFocused(app) else { return nil }
        return "Front app: \(app.localizedName ?? "unknown")\n" + screen.replace(pid: app.processIdentifier, elements: elements)
    }

    private func usable(_ app: NSRunningApplication) -> Bool {
        !DesktopController.passwordFieldFocused(app) && !Self.sensitive(app.localizedName ?? "") && !DesktopController.isTerminal(app)
    }

    func perform(_ step: AgentStep) async -> ToolReply {
        guard let turn, ready(turn), turn.allowCall() else { return Self.stopped }
        guard !Self.sensitive(step.target), !Self.sensitive(step.note) else { return Self.invalid }
        switch step.verb {
        case .run:
            turn.beginActing()
            return await command(step.target, turn)
        case .clear:
            ScreenMarks.shared.clear()
            return ToolReply("Cleared.")
        case .note where step.target.isEmpty:
            ScreenMarks.shared.draw(.note, around: nil, note: step.note)
            return ToolReply("Drawn.")
        case .look, .done: return ToolReply(step.target)
        default: break
        }
        guard AXIsProcessTrusted() else { return .refused(ControllerResult.needsAccessibility.message) }
        guard let app = FrontApp.shared.target else { return .refused("No app is open.") }
        guard usable(app) else { return .refused("Jarvis does not work in this app or field.") }
        // Drawing changes nothing, so it does not need the app's focus.
        if [.circle, .arrow, .note].contains(step.verb) {
            let found = await find(step.target, app, turn, all: true)
            guard found.count == 1, let item = found.first else { return missing(step.target, found.count) }
            ScreenMarks.shared.draw(step.verb == .circle ? .ring : step.verb == .arrow ? .arrow : .note, around: item.frame, note: step.note)
            return ToolReply("Drawn.")
        }
        turn.beginActing()
        guard await FrontApp.shared.activateTarget() == app, ready(turn),
              !DesktopController.passwordFieldFocused(app) else { return .refused("The app is not ready.") }
        switch step.verb {
        case .click:
            let found = await find(step.target, app, turn, all: false)
            guard found.count == 1, let item = found.first else { return missing(step.target, found.count) }
            return await click(item, app, turn)
        case .type:
            guard step.target.utf8.count <= 4096, step.target.rangeOfCharacter(from: .controlCharacters) == nil else { return Self.invalid }
            // Focus often arrives a moment after the click or shortcut before it.
            guard let field = await settled(turn, { Self.focus(app).flatMap { ScreenReader.isField(AX.string($0, kAXRoleAttribute) ?? "") ? $0 : nil } }),
                  Self.safe(field), !DesktopController.passwordFieldFocused(app), app.isActive, ready(turn)
            else { return .refused("No text field is focused. Click one first.") }
            if !Self.hasCaret(field) {
                guard await turn.confirm("Replace selected text?", detail: "In \(app.localizedName ?? "this app")", action: "Type"),
                      let focus = Self.focus(app), CFEqual(field, focus), Self.safe(focus),
                      !DesktopController.passwordFieldFocused(app), app.isActive, ready(turn) else { return Self.stopped }
            }
            // DictationInsertion snapshots the clipboard. Never fall back to paste.
            return await insert(step.target, into: field, app, turn)
        case .key:
            let combo = step.target.lowercased().replacingOccurrences(of: " ", with: "")
            guard Self.allowedKey(combo) else { return Self.invalid }
            guard let field = await settled(turn, { Self.focus(app) }), Self.safe(field) else { return .refused("Nothing is focused.") }
            // Return in a search field only searches. Anywhere else it may send or pay.
            let harmless = Self.navigation.contains(combo) || combo == "return" && AX.string(field, kAXSubroleAttribute) == "AXSearchField"
            if !harmless {
                guard await turn.confirm("Press \(combo)?", detail: "In \(app.localizedName ?? "this app"). This may send, delete or pay.", action: "Press")
                else { return .refused("Key cancelled.") }
            }
            guard let focus = Self.focus(app), CFEqual(field, focus), Self.safe(focus),
                  !DesktopController.passwordFieldFocused(app), app.isActive, ready(turn) else { return Self.stopped }
            return await KeySender.press(combo) ? ToolReply("Key pressed.") : .refused("Key failed.")
        case .scroll:
            let parts = step.target.lowercased().split(separator: " ")
            let directions: [Substring: DesktopOp] = ["up": .scrollUp, "down": .scrollDown, "left": .scrollLeft, "right": .scrollRight]
            guard let op = parts.first.flatMap({ directions[$0] }), let amount = parts.count > 1 ? Int(parts[1]) : 3,
                  (1...10).contains(amount), ready(turn), app.isActive else { return Self.invalid }
            let result = await DesktopController.shared.perform(DesktopCommand(op: op, value: amount))
            return ToolReply(result.message, success: result.success)
        default: return Self.invalid
        }
    }

    private func missing(_ name: String, _ count: Int) -> ToolReply {
        .refused(count == 0 ? "‘\(name.prefix(60))’ is not on screen." : "\(count) things are named ‘\(name.prefix(60))’. Use a number from the screen list.")
    }

    /// Steps are written ahead of the screen, so a control gets time to appear.
    private func settled<T>(_ turn: Turn, _ read: () async -> T?) async -> T? {
        let deadline = ContinuousClock.now + .milliseconds(2500)
        while ready(turn) {
            if let value = await read() { return value }
            guard ContinuousClock.now < deadline else { return nil }
            try? await Task.sleep(for: .milliseconds(120))
        }
        return nil
    }

    private func find(_ name: String, _ app: NSRunningApplication, _ turn: Turn, all: Bool) async -> [ScreenElement] {
        if name.hasPrefix("#") {
            guard let id = Int(name.dropFirst()), screen.pid == app.processIdentifier, let item = screen[id] else { return [] }
            guard all else { return [item] }
            return AX.frame(item.element).map { [ScreenElement(element: item.element, label: item.label, role: item.role, frame: $0)] } ?? []
        }
        AX.wake(app.processIdentifier)
        return await settled(turn) {
            // Anything visible can be pointed at; only controls can be clicked.
            let elements = all ? await ScreenReader.elements(pid: app.processIdentifier) : await Self.controls(app.processIdentifier, limit: 400)
            let exact = elements.filter { $0.label.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
            let found = exact.count == 1 ? exact : ScreenReader.match(name, noun: "", in: elements)
            return found.isEmpty ? nil : found
        } ?? []
    }

    private func command(_ text: String, _ turn: Turn) async -> ToolReply {
        guard !text.isEmpty, text.utf8.count <= 512, text.rangeOfCharacter(from: .controlCharacters) == nil,
              ActionConfirmation.reply(text) == nil, case .allowed = SafetyGuard.validate(rawCommand: text) else { return Self.invalid }
        let plan = corePrepareCommandPlan(raw: text)
        let actions = RustPipeline.map(plan.actions ?? corePlanAfterModel(cleaned: plan.text).actions)
        guard actions.count == 1, let action = actions.first, case .allowed = SafetyGuard.validate(action: action) else { return Self.invalid }
        // Pass exactly the checked action. Re-parsing raw text can trigger routines, model
        // fallback, confirmation answers, file operations or a second set of UI actions.
        switch action {
        case .openApp(let name):
            guard !name.isEmpty, name.rangeOfCharacter(from: CharacterSet(charactersIn: "/:")) == nil else { return Self.invalid }
        case .systemInfo, .volumeControl, .displayControl, .openSettings: break
        // Only steps that never need a confirmation of their own.
        case .desktop(let step) where ["window.", "tab.", "nav.", "media.", "chat.", "info.", "view."].contains(where: step.op.rawValue.hasPrefix): break
        default: return Self.invalid
        }
        if coreIsRiskyControl(label: text) || coreIsRiskyControl(label: action.description) {
            guard await turn.confirm("Run this command?", detail: action.description, action: "Run") else { return .refused("Command cancelled.") }
        }
        if case .openApp(let name) = action,
           AppController.applicationURL(AppAliasResolver.resolveSpoken(name))?.pathExtension != "app" { return Self.invalid }
        guard ready(turn) else { return Self.stopped }
        let reply = await runCommand(action)
        if reply.success, case .openApp(let name) = action {
            // The next step is already waiting and must not land in the previous app.
            let front = await settled(turn) { () -> Bool? in
                guard let app = FrontApp.running(named: name), FrontApp.shared.target == app else { return nil }
                return true
            }
            guard front == true else { return .refused("\(name) did not come to the front.") }
        }
        return Self.sensitive(reply.text) ? .refused("Result withheld.") : reply
    }

    private static let navigation = ["tab", "shift+tab", "left", "right", "up", "down", "escape", "cmd+l", "cmd+f", "pageup", "pagedown"]

    static func allowedKey(_ combo: String) -> Bool {
        navigation.contains(combo) ||
            ["cmd+a", "return", "cmd+return", "shift+return", "space", "delete", "cmd+delete", "cmd+t", "cmd+w", "cmd+s"].contains(combo)
    }

    private static func hasCaret(_ field: AXUIElement) -> Bool { selection(field)?.length == 0 }

    private static func selection(_ field: AXUIElement) -> CFRange? {
        var range = CFRange()
        guard let value = AX.value(field, kAXSelectedTextRangeAttribute), CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    /// Reports success only when the caret moved past the new text.
    private func insert(_ text: String, into field: AXUIElement, _ app: NSRunningApplication, _ turn: Turn) async -> ToolReply {
        let start = Self.selection(field)?.location
        // Web fields say yes to inserted text and then ignore it, so they get keystrokes.
        if AX.names(field).contains("AXDOMIdentifier") {
            var rest = Substring(text)
            while !rest.isEmpty {
                guard ready(turn), app.isActive, let focus = Self.focus(app), CFEqual(field, focus), Self.safe(focus),
                      !DesktopController.passwordFieldFocused(app) else { return Self.stopped }
                guard KeySender.write(String(rest.prefix(12))) else { return .refused("Typing failed.") }
                rest = rest.dropFirst(12)
                try? await Task.sleep(for: .milliseconds(8))
            }
        } else if AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, text as CFString) != .success {
            return .refused("This field did not accept the text.")
        }
        let moved = await settled(turn) { () -> Bool? in
            guard let now = Self.selection(field)?.location, let start, now >= start + text.utf16.count else { return nil }
            return true
        }
        return moved == true ? ToolReply("Text inserted.") : .refused("The text may not have arrived in the field.")
    }

    private static func focus(_ app: NSRunningApplication) -> AXUIElement? {
        AX.element(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedUIElementAttribute)
    }

    private static func safe(_ element: AXUIElement) -> Bool {
        guard AX.string(element, kAXSubroleAttribute) != "AXSecureTextField",
              AX.bool(element, "AXProtectedContent") != true else { return false }
        return ![kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue"].compactMap { AX.string(element, $0) }.contains(where: sensitive)
    }

    // ScreenReader.elements also requests AXValue and child text. Only enumerate metadata
    // here, skipping the entire subtree of any protected or editable control.
    private static func controls(_ pid: pid_t, limit: Int = 80) async -> [ScreenElement] {
        await Task.detached(priority: .userInitiated) {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.4)
            guard let window = AX.element(app, kAXFocusedWindowAttribute) ?? AX.element(app, kAXMainWindowAttribute),
                  let bounds = AX.frame(window) else { return [ScreenElement]() }
            let names = [kAXRoleAttribute, kAXSubroleAttribute, "AXProtectedContent", kAXEnabledAttribute,
                         kAXChildrenAttribute, kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue",
                         kAXPositionAttribute, kAXSizeAttribute]
            var queue = [window], index = 0, found = [ScreenElement]()
            let deadline = ContinuousClock.now + .milliseconds(1800)
            while index < queue.count, index < 6000, found.count < limit, ContinuousClock.now < deadline {
                let item = queue[index]
                index += 1
                AXUIElementSetMessagingTimeout(item, 0.3)
                var raw: CFArray?
                guard AXUIElementCopyMultipleAttributeValues(item, names as CFArray, [], &raw) == .success,
                      let values = raw as? [AnyObject], values.count == names.count,
                      let role = values[0] as? String, values[1] as? String != "AXSecureTextField",
                      values[2] as? Bool != true, values[3] as? Bool != false else { continue }
                if !ScreenReader.isField(role) { queue += values[4] as? [AXUIElement] ?? [] }
                guard ScreenReader.interactive.contains(role), let origin = AX.point(values[8]), let size = AX.size(values[9]),
                      bounds.intersects(CGRect(origin: origin, size: size)) else { continue }
                let labels = values[5...7].compactMap { $0 as? String }.filter { !$0.isEmpty }
                guard !labels.contains(where: ControlTools.sensitive), let label = labels.first, label.count <= 160,
                      !label.contains("://") else { continue }
                found.append(ScreenElement(element: item, label: label, role: role, frame: CGRect(origin: origin, size: size)))
            }
            return found
        }.value
    }

    private func click(_ item: ScreenElement, _ app: NSRunningApplication, _ turn: Turn) async -> ToolReply {
        let field = ScreenReader.isField(item.role)
        let cursor = JarvisCursor.shared
        guard await cursor.glide(to: CGPoint(x: item.frame.midX, y: item.frame.midY), activity: UserActivity()),
              app.isActive, ready(turn) else { return Self.stopped }
        defer { cursor.fade() }
        // The same rule as a spoken click: anything that sends, pays, deletes or can't be identified asks first.
        if !field, item.label.isEmpty || coreIsRiskyControl(label: item.label) || ScreenReader.identity(item.element).isRisky {
            cursor.highlight([item.frame], seconds: ActionConfirmation.seconds)
            guard await turn.confirm("Click this control?", detail: "In \(app.localizedName ?? "this app"): \(item.label.prefix(80))", action: "Click")
            else { return .refused("Click cancelled.") }
        }
        let current = await Self.controls(app.processIdentifier, limit: 400)
        guard current.contains(where: { CFEqual($0.element, item.element) && $0.frame == item.frame && $0.role == item.role && $0.label == item.label }),
              Self.safe(item.element), !DesktopController.passwordFieldFocused(app),
              app.isActive, ready(turn) else { return Self.stale }
        cursor.press()
        let status = field ? AXUIElementSetAttributeValue(item.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                           : AXUIElementPerformAction(item.element, kAXPressAction as CFString)
        return status == .success ? ToolReply("Click submitted.") : .refused("Click unverified. Do not retry.")
    }
}
