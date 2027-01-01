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
        private var deadline: ContinuousClock.Instant
        private let takeover: (() -> Bool)?
        private var watch: Task<Void, Never>?
        private var remaining = 60
        /// Lines of a drawing change nothing, so they have their own limit.
        private var lines = 100
        private var stop: ((String) -> Void)?

        init(timeout: Duration = .seconds(300), takeover: (() -> Bool)? = nil,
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
            if ContinuousClock.now >= deadline { stop("I stopped after five minutes.") }
            else if enabled?() == false { stop("Live control is off.") }
            else if !confirming && activity != nil && (takeover?() ?? activity?.happened ?? false) { stop("Stopped because you took over.") }
            else { return true }
            end()
            return false
        }

        /// A direct command asks its own questions, and answering one is not taking over.
        func trusting<T>(_ work: () async -> T) async -> T {
            confirming = true
            let result = await work()
            if activity != nil { activity = UserActivity() }
            confirming = false
            return result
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
            // Before the first action, moving the mouse is not taking over.
            if activity != nil { activity = UserActivity() }
            confirming = false
            guard approved else {
                stop?("Action cancelled.")
                end()
                return false
            }
            return check()
        }

        func allowCall(drawing: Bool = false) -> Bool {
            guard check() else { return false }
            if drawing {
                lines -= 1
                return lines >= 0
            }
            guard remaining > 0 else { stop?("I stopped after 60 steps."); end(); return false }
            remaining -= 1
            return true
        }

        func end() { stop = nil; watch?.cancel() }

        /// More words from the user are more work.
        func extend() { deadline = max(deadline, .now + .seconds(300)); remaining = max(remaining, 40) }
    }

    /// The numbers last sent to the assistant. A click checks its control again.
    struct Screen {
        private var next = 1
        private var entries: [Int: ScreenElement] = [:]
        private(set) var pid: pid_t?
        private(set) var scale: WindowScale?

        mutating func clear() { entries.removeAll(); pid = nil; scale = nil }

        mutating func replace(pid: pid_t, elements: [ScreenElement], scale: WindowScale? = nil, focus: ScreenElement? = nil, focusHasText: Bool = false) -> String {
            clear()
            self.pid = pid
            self.scale = scale
            var side = "", entry = 0
            return elements.map { item in
                let id = next
                let here = scale.map { Self.side(item, in: $0.frame) } ?? ""
                let heading = here == side ? "" : "\(here):\n"
                side = here
                next += 1
                entries[id] = item
                let label = item.label.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(80)
                if item.isEntry { entry += 1 }
                let ticked = ["AXCheckBox", "AXRadioButton", "AXSwitch"].contains(item.role) && AX.value(item.element, kAXValueAttribute) as? Int == 1
                return heading + "#\(id) \(item.isFile ? "File" : item.role.dropFirst(item.role.hasPrefix("AX") ? 2 : 0).prefix(32)): \(label)"
                    + (scale.map { let at = $0.units(CGPoint(x: item.frame.midX, y: item.frame.midY)); return " (\(Int(at.x)),\(Int(at.y)))" } ?? "")
                    + (focus.map { CFEqual($0.element, item.element) } == true ? focusHasText ? " (focused, has text)" : " (focused)" : "")
                    + (ticked ? " (on)" : "")
                    + (item.isEntry ? " [entry \(entry)]" : item.place.isEmpty ? "" : " [\(item.place)]")
            }.joined(separator: "\n")
        }

        subscript(id: Int) -> ScreenElement? { entries[id] }

        /// Gives a control found earlier a number again.
        mutating func keep(_ item: ScreenElement, pid: pid_t) -> Int {
            if self.pid != pid { clear(); self.pid = pid }
            defer { next += 1 }
            entries[next] = item
            return next
        }
        var all: [ScreenElement] { Array(entries.values) }
        var names: [(number: Int, label: String)] { entries.map { ($0.key, $0.value.label) } }

        /// Which part of the window something is in, as a person would say it.
        static func side(_ item: ScreenElement, in window: CGRect) -> String {
            if item.role == "AXMenuBarItem" { return "MENU BAR" }
            // A grid of videos can reach both edges and is still counted as one.
            if item.isEntry { return "MIDDLE" }
            guard window.width > 700 else { return "WINDOW" }
            let left = (item.frame.minX - window.minX) / window.width, right = (item.frame.maxX - window.minX) / window.width
            return right < 0.3 ? "LEFT SIDE" : left > 0.7 ? "RIGHT SIDE" : "MIDDLE"
        }

        /// Side by side, and from top to bottom within each, so "the third one" can be counted.
        static func sorted(_ items: [ScreenElement], in window: CGRect) -> [ScreenElement] {
            let order = ["LEFT SIDE": 0, "MIDDLE": 1, "WINDOW": 1, "RIGHT SIDE": 2, "MENU BAR": 3]
            return Dictionary(grouping: items) { order[side($0, in: window)] ?? 1 }.sorted { $0.key < $1.key }.flatMap { _, part in
                // Titles of one and two lines start at the same height.
                var rows: [[ScreenElement]] = []
                for item in part.sorted(by: { $0.frame.minY < $1.frame.minY }) {
                    if let first = rows.last?.first, item.frame.minY - first.frame.minY < max(8, first.frame.height * 0.45) { rows[rows.count - 1].append(item) }
                    else { rows.append([item]) }
                }
                return rows.flatMap { $0.sorted { $0.frame.minX < $1.frame.minX } }
            }
        }

        func number(of element: AXUIElement) -> Int? { entries.first { CFEqual($0.value.element, element) }?.key }
    }

    let enabled: @MainActor () -> Bool
    private let runCommand: @MainActor (PlannedAction) async -> ToolReply
    private var screen = Screen()
    /// The user's own words asked for the clipboard. A page can also ask, and must not get it.
    var asksToPaste = false
    /// A screenshot replaces the clipboard, so only the user can ask for one.
    var asksForScreenshot = false
    /// "Write yes as the answer" leaves sending to the user.
    var onlyWrites = false
    static func onlyWrites(_ text: String) -> Bool {
        text.range(of: #"(?i)\b(?:write|type|draft|put|fill)\b"#, options: .regularExpression) != nil && !asksToSend(text)
    }
    static func asksToSend(_ text: String) -> Bool {
        text.range(of: #"(?i)\b(?:send|sent|submit|post|publish|reply|respond|tell|ask|message|e-?mail|text|enter|return)\b|\bwrite (?:to|back|him|her|them|me)\b|(?:^|\b(?:and|then|please|to) )answer\b|\b(?:click|press|hit|tap)\b"#, options: .regularExpression) != nil
    }
    static func isSend(_ label: String) -> Bool { label.range(of: #"(?i)^\W*(?:send|submit|post|reply|publish)\b"#, options: .regularExpression) != nil }
    private static let unsent = ToolReply.refused("Not sent: the user only asked you to write it. Leave it there and write @done, saying it is not sent yet.")
    static func asksToPaste(_ text: String) -> Bool { text.range(of: #"(?i)\b(paste|pasted|clipboard)\b|\bcopied\b"#, options: .regularExpression) != nil }
    /// The user wants the drawing in the app, made with its own tools.
    var drawsInApp = false
    /// Drawing programs, where a picture belongs on their own canvas.
    static func isPaintProgram(_ app: NSRunningApplication?) async -> Bool {
        guard let app else { return false }
        if app.localizedName?.range(of: #"(?i)^(freeform|figma|sketch|pixelmator.*|krita|gimp.*|adobe (photoshop|illustrator).*|paint.*|affinity.*|procreate.*)$"#, options: .regularExpression) != nil { return true }
        guard let host = await WebPage.address(app)?.host()?.lowercased() else { return false }
        return host.range(of: #"(^|\.)(jspaint\.app|excalidraw\.com|tldraw\.com|figma\.com|photopea\.com|kleki\.com|sketch\.io|sketchpad\.app|pixlr\.com|miro\.com|canva\.com|autodraw\.com|paint\.test)$"#, options: .regularExpression) != nil
    }
    static func drawsInApp(_ request: String, before: Bool) -> Bool {
        if request.range(of: #"(?i)\b(tools?|brush|pencil|canvas|toolbar)\b|\b(in|on|with|using) (the |this |my )?(js ?)?(paint|figma|excalidraw|app|program|website)\b"#, options: .regularExpression) != nil { return true }
        return before && request.range(of: #"(?i)\b(continue|carry on|keep (going|drawing)|go on|finish|complete|rest of|also|now|add|again|resume)\b"#, options: .regularExpression) != nil
    }
    /// What this assistant put on the clipboard itself may be pasted without asking.
    private var ownCopy = -1
    /// The words of the request, without those that every request has.
    var wanted: Set<String> = []
    static func wanted(_ request: String) -> Set<String> {
        let common: Set<String> = ["click", "and", "then", "after", "in", "of", "at", "it", "open", "go", "me", "for", "is", "button", "point", "show", "where", "with", "i", "you", "can", "tap", "press"]
        return Set(ScreenMemory.words(request.components(separatedBy: "\n")[0])).subtracting(common)
    }
    /// Every control of the app when it was last read, to tell what is new.
    private var lastSeen: (pid: pid_t, items: Set<CFHashCode>)?
    /// What the last step clicked, when it was a click.
    private(set) var clicked: String?
    /// Where the caret was in the last list, until a step of the assistant moves it.
    private var listedFocus: AXUIElement?
    private var turn: Turn?
    /// Cleared when assistant mode ends.
    var mayRead = false { didSet { if !mayRead { (declined, lastLook) = (false, nil) } } }
    /// The user said no to pictures, so they are not asked again before assistant mode starts anew.
    private var declined = false
    /// The window as it was in the last picture.
    private var lastLook: (pid: pid_t, frame: CGRect, pixels: [UInt8])?
    func forgetPicture() { lastLook = nil }
    private static let stale = ToolReply.refused("That control changed or is gone.")
    private static let stopped = ToolReply.refused("Live control stopped.")
    private static let invalid = ToolReply.refused("Jarvis can’t do that step.")

    init(enabled: @escaping @MainActor () -> Bool = { LiveControl.shared.isActive },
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

    /// A long page fills the list before its open menu is reached. Whatever just appeared,
    /// or what the user named, comes first. The rest keeps the order of the page.
    nonisolated static func chosen(_ all: [ScreenElement], wanted: Set<String>, before: Set<CFHashCode>?, limit: Int = 160) -> [ScreenElement] {
        let bar = all.filter { $0.role == "AXMenuBarItem" }, page = all.filter { $0.role != "AXMenuBarItem" }
        guard page.count > limit else { return all }
        let ranks = page.enumerated().map { index, item -> (rank: Int, index: Int) in
            let named = !wanted.isDisjoint(with: ScreenMemory.words(item.label))
            return (before?.contains(CFHash(item.element)) == false ? 0 : named ? 1 : 2, index)
        }
        let kept = ranks.sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }.prefix(limit).map(\.index).sorted()
        return kept.map { page[$0] } + bar
    }

    /// What is on screen, or nil when Jarvis must not read it.
    func readScreen() async -> String? {
        guard let turn, ready(turn), AXIsProcessTrusted(), let app = FrontApp.shared.target, usable(app) else { return nil }
        AX.wake(app.processIdentifier)
        let ahead = await ScreenAhead.shared.take(.controls, app.processIdentifier)
        let all = if let ahead { ahead } else { await Self.controls(app.processIdentifier, limit: 600) }
        var elements = Self.chosen(all, wanted: wanted, before: lastSeen?.pid == app.processIdentifier ? lastSeen?.items : nil)
        lastSeen = (app.processIdentifier, Set(all.map { CFHash($0.element) }))
        guard ready(turn), FrontApp.shared.target == app, !DesktopController.passwordFieldFocused(app) else { return nil }
        let scale = Self.window(app).map { WindowScale(frame: $0) }
        // The box being typed in matters most, even when the app gives it no name.
        if let field = Self.focus(app), ScreenReader.isField(field), Self.safe(field), let frame = AX.frame(field), !elements.contains(where: { CFEqual($0.element, field) }) {
            elements.insert(ScreenElement(element: field, label: Self.unnamed, role: "AXTextArea", frame: frame), at: 0)
        }
        if let scale { elements = Screen.sorted(elements, in: scale.frame) }
        listedFocus = Self.focus(app).flatMap { ScreenReader.isField($0) ? $0 : nil }
        let focus = Self.focus(app).map { ScreenElement(element: $0, label: "", role: "", frame: .zero) }
        let filled = focus.map { ScreenReader.isField($0.element) && !(AX.string($0.element, kAXValueAttribute) ?? "").isEmpty } ?? false
        shown = elements.count
        let list = screen.replace(pid: app.processIdentifier, elements: elements, scale: scale, focus: focus, focusHasText: filled)
        let new = await JustOpened.shared.current(in: app).filter { item in all.contains { CFEqual($0.element, item.element) } }.map { "‘\($0.label.prefix(40))’" }
        let opened = new.isEmpty ? "" : "The last click opened this, and the user most likely means something in it: \(new.prefix(25).joined(separator: ", "))\n"
        guard ready(turn) else { return nil }
        return "Front app: \(app.spokenName ?? "unknown")\(scale.map { ", window \(Int($0.size.width)) by \(Int($0.size.height))" } ?? "")\n" + context(app, scale) + "\n" + opened + list
    }

    /// False when the user went to another text box while the assistant was thinking.
    private func isListed(_ field: AXUIElement) -> Bool {
        listedFocus.map { CFEqual($0, field) || ScreenReader.isSame(field, as: $0) || ScreenReader.isSame($0, as: field) } ?? true
    }
    private static let movedOn = ToolReply.refused("The user moved to another text box. Look at the list again.")

    nonisolated private static let unnamed = "unnamed text box"

    /// Where the caret and the pointer are, and what could be pasted. Contents stay out.
    private func context(_ app: NSRunningApplication, _ scale: WindowScale?) -> String {
        var lines: [String] = []
        if let field = Self.focus(app), ScreenReader.isField(field), Self.safe(field) {
            let count = AX.value(field, kAXNumberOfCharactersAttribute) as? Int ?? (AX.string(field, kAXValueAttribute) ?? "").utf16.count
            let selected = Self.selection(field)?.length ?? 0
            lines.append("Caret: in \(screen.number(of: field).map { "#\($0)" } ?? "a text box"), \(count == 0 ? "empty" : "\(count) characters")\(selected > 0 ? ", \(selected) selected" : "")")
        } else { lines.append("Caret: not in a text box") }
        let mouse = NSEvent.mouseLocation, point = CGPoint(x: mouse.x, y: (NSScreen.screens.first?.frame.height ?? 0) - mouse.y)
        if let scale, scale.frame.contains(point) {
            let root = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.3)
            var hit: AXUIElement?
            AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &hit)
            let at = scale.units(point), number = hit.flatMap(ScreenReader.pressable).flatMap { screen.number(of: $0) }
            lines.append("Pointer of the user: \(number.map { "on #\($0)" } ?? "at") (\(Int(at.x)),\(Int(at.y)))")
        }
        lines.append("Clipboard: \(Self.clipboard(.general))")
        if let panel = FilePanel.summary() { lines.append(panel) }
        return lines.joined(separator: "\n")
    }

    static func isPrivate(_ board: NSPasteboard) -> Bool {
        if (board.types ?? []).contains(where: { $0.rawValue == "org.nspasteboard.ConcealedType" }) { return true }
        return board.string(forType: .string).map { sensitive($0) || showsSecret($0) } ?? false
    }

    /// The kind and size of what was copied, never the words.
    static func clipboard(_ board: NSPasteboard) -> String {
        let types = Set((board.types ?? []).map(\.rawValue))
        if isPrivate(board) { return "something private" }
        if types.contains(NSPasteboard.PasteboardType.fileURL.rawValue) { return "files" }
        if let text = board.string(forType: .string), !text.isEmpty {
            let lines = text.split(whereSeparator: \.isNewline).count
            return "text, \(text.count) characters, \(lines) line\(lines == 1 ? "" : "s")"
        }
        return types.isEmpty ? "empty" : types.contains("public.png") || types.contains("public.tiff") ? "a picture" : "something else"
    }

    private static func window(_ app: NSRunningApplication) -> CGRect? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        return (AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute)).flatMap(AX.frame)
    }

    /// Asks once while assistant mode is on, unless the user always allows it.
    private func maySee(_ turn: Turn, _ app: NSRunningApplication, _ name: String, _ recipient: String) async -> Bool {
        if mayRead || Self.alwaysSees(name) { return true }
        guard !declined else { return false }
        // A no only means no picture. The request goes on without one.
        let allowed = await turn.trusting { await ActionConfirmation.shared.ask("Always let \(name) see the app in front?", detail: "With each request, a picture of the front window goes to \(recipient). Passwords and codes are left out. Change it in Settings, Assistant behavior.", action: "Always allow") }
        if allowed { Self.alwaysSee(name, true); mayRead = true } else { declined = true }
        return allowed && turn.check() && FrontApp.shared.target == app
    }

    private static let sightNames = "jarvis.liveAgent.sees"
    /// Allowed for one provider at a time, or for all of them in Settings.
    static func alwaysSees(_ name: String) -> Bool {
        UserDefaults.standard.bool(forKey: sightKey) || (UserDefaults.standard.stringArray(forKey: sightNames) ?? []).contains(name)
    }
    static func alwaysSee(_ name: String, _ on: Bool) {
        let others = (UserDefaults.standard.stringArray(forKey: sightNames) ?? []).filter { $0 != name }
        UserDefaults.standard.set(on ? others + [name] : others, forKey: sightNames)
    }

    /// Whether the window looks different from the last picture. True when that cannot be told.
    func looksNew() async -> Bool {
        guard let app = FrontApp.shared.target, let lastLook, lastLook.pid == app.processIdentifier, Self.window(app) == lastLook.frame, let now = await Self.glance(app) else { return true }
        return ScreenPicture.differs(lastLook.pixels, now)
    }

    /// One part of the front window, enlarged.
    func zoom(_ area: CGRect, for name: String, sentTo recipient: String) async -> (image: Data?, problem: String) {
        guard let turn, ready(turn), let app = FrontApp.shared.target, usable(app), let scale = screen.scale, screen.pid == app.processIdentifier, ScreenPicture.isAllowed else { return (nil, "Jarvis cannot show this app.") }
        guard await maySee(turn, app, name, recipient) else { return (nil, "The user did not allow a picture.") }
        let words = await ScreenReader.elements(pid: app.processIdentifier, limit: 2500, budget: .milliseconds(700))
        guard !Self.showsSecret(words), ready(turn), FrontApp.shared.target == app, !DesktopController.passwordFieldFocused(app),
              Self.window(app) == scale.frame, let picture = await ScreenPicture.zoom(app, scale: scale, area: area), !Self.showsSecret(picture.words) else { return (nil, "That part cannot be shown.") }
        return (picture.jpeg, "")
    }

    /// A picture of the front window, in the same units as the screen list.
    func picture(for name: String, sentTo recipient: String) async -> (image: Data?, problem: String) {
        guard let turn, ready(turn), let app = FrontApp.shared.target, usable(app), let scale = screen.scale, screen.pid == app.processIdentifier else { return (nil, "Jarvis cannot show this app.") }
        guard ScreenPicture.isAllowed else {
            CGRequestScreenCaptureAccess()
            return (nil, "Pictures need Screen Recording permission. Tell the user to allow Jarvis in System Settings, Privacy & Security, Screen Recording. Try @read.")
        }
        guard await maySee(turn, app, name, recipient) else { return (nil, "The user did not allow a picture.") }
        // A page showing a password or code is never photographed.
        let words = await ScreenReader.elements(pid: app.processIdentifier, limit: 2500, budget: .milliseconds(700))
        guard !Self.showsSecret(words) else { return (nil, "This screen shows private codes or passwords, so there is no picture. Use the list.") }
        guard ready(turn), FrontApp.shared.target == app, !DesktopController.passwordFieldFocused(app),
              Self.window(app) == scale.frame, let picture = await ScreenPicture.take(app, scale: scale),
              ready(turn), Self.window(app) == scale.frame else { return (nil, "The picture failed or the window changed. Use the list.") }
        // Apps can draw text without telling macOS, so the picture itself is read too.
        guard !Self.showsSecret(picture.words) else { return (nil, "This screen shows private codes or passwords, so there is no picture. Use the list.") }
        lastLook = await Self.glance(app).map { (app.processIdentifier, scale.frame, $0) }
        return (picture.jpeg, "")
    }

    /// Few names in the list mean the app draws its own controls.
    private(set) var shown = 0
    static let sightKey = "jarvis.liveAgent.alwaysSee"

    /// A code or password can sit beside or below its label as separate text.
    nonisolated static func showsSecret(_ elements: [ScreenElement]) -> Bool {
        if elements.contains(where: { showsSecret($0.label) }) { return true }
        let labels = elements.filter { $0.label.count < 60 && $0.label.range(of: #"(?i)\b(password|passcode|passphrase|recovery|secret|api key|access key|token|otp|pin|(security|verification|sign-?in|login|backup|one[ -]?time) code)\b"#, options: .regularExpression) != nil }
        guard !labels.isEmpty else { return false }
        let values = elements.filter { $0.label.range(of: #"^\s*((\d[ -]?){4,8}|(?=\S*\d)(?=\S*[A-Za-z])[^\s/@]{8,}|[A-Za-z0-9]+[!$%^&#][^\s/@]*)\s*$"#, options: .regularExpression) != nil }
        return labels.contains { label in
            let near = CGRect(x: label.frame.minX - 60, y: label.frame.minY - 20, width: label.frame.width + 420, height: label.frame.height + 110)
            return values.contains { near.intersects($0.frame) }
        }
    }

    nonisolated static func showsSecret(_ label: String) -> Bool {
        label.range(of: #"(?i)\b(password|passcode|passphrase|pass|pin)\s*(:|=|\bis\b)\s*(?!required|wrong|incorrect|too|not|weak|strong)\S{4,}|\b(code|otp|pin|passcode)\b[^\n]{0,40}?\b\d{3}[ -]?\d{1,5}\b|\b\d{3}[ -]?\d{1,5}\b[^\n]{0,30}\b(code|otp|passcode)\b"#, options: .regularExpression) != nil || label.range(of: #"(?i)\b(api|private|secret|access|recovery) ?key\b.*\S{12,}|verification code|one[ -]?time[ -]?(code|password)|\botp\b|\b(sk-|gh[pousr]_|github_pat_|xox[baprs]-)\S{8,}|recovery phrase"#, options: .regularExpression) != nil
    }

    /// The words on screen, for the assistant to answer from. Asks once while assistant mode is on.
    func readText(for name: String, sentTo recipient: String) async -> String? {
        guard let turn, ready(turn), AXIsProcessTrusted(), let app = FrontApp.shared.target, usable(app) else { return nil }
        guard await maySee(turn, app, name, recipient) else { return nil }
        AX.wake(app.processIdentifier)
        let elements = await ScreenReader.elements(pid: app.processIdentifier, skipsFields: true, longText: true)
        guard ready(turn), FrontApp.shared.target == app, !DesktopController.passwordFieldFocused(app) else { return nil }
        return Self.lines(elements, app: app.localizedName ?? "unknown", scale: Self.window(app).map { WindowScale(frame: $0) })
    }

    nonisolated static func lines(_ elements: [ScreenElement], app: String, scale: WindowScale? = nil) -> String {
        var seen = Set<String>(), text = "Text in \(app), top to bottom:", rows = elements.filter { !$0.role.hasPrefix("AXMenu") }
        rows.sort { abs($0.frame.minY - $1.frame.minY) > 6 ? $0.frame.minY < $1.frame.minY : $0.frame.minX < $1.frame.minX }
        // A code or key usually sits beside or below its label, as a separate piece of text.
        let secrets = rows.filter { sensitive($0.label) || showsSecret($0.label) }.map(\.frame)
        func hidden(_ row: ScreenElement) -> Bool {
            row.label.range(of: #"^\W*(\d[ -]?){6,8}\W*$"#, options: .regularExpression) != nil
                || secrets.contains { row.frame.maxY > $0.minY - 40 && row.frame.minY < $0.maxY + 120 }
        }
        for row in rows where !hidden(row) && seen.insert(row.label).inserted {
            guard text.count < 8000 else { break }
            text += "\n" + row.label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if let scale { let at = scale.units(CGPoint(x: row.frame.midX, y: row.frame.midY)); text += " (\(Int(at.x)),\(Int(at.y)))" }
        }
        return text
    }

    private func usable(_ app: NSRunningApplication) -> Bool {
        !DesktopController.passwordFieldFocused(app) && !Self.sensitive(app.localizedName ?? "") && !DesktopController.isTerminal(app)
    }

    /// A step found in advance, for the moment the user says yes.
    private var approved = false
    struct Ready { let step: AgentStep, item: ScreenElement? }

    /// Finds the control now, while its number still means something.
    func prepare(_ step: AgentStep) -> Ready? {
        guard step.target.hasPrefix("#") else { return Ready(step: step, item: nil) }
        guard [.click, .doubleclick, .rightclick, .open, .select].contains(step.verb), !step.target.contains("|"), let id = Int(step.target.dropFirst()), let item = screen[id] else { return nil }
        return Ready(step: step, item: item)
    }

    /// A control that needs a clear yes, by the name Jarvis showed for it.
    static func question(_ ready: [Ready]) -> String? {
        let names = ready.filter { $0.step.verb == .click }.compactMap(\.item).filter { risky($0) && !$0.label.isEmpty }.map { "‘\($0.label.prefix(50))’" }
        return names.isEmpty ? nil : "Say “Jarvis, yes” to click \(names.joined(separator: " and "))."
    }

    /// `approved` only when the user answered that question.
    func perform(_ ready: Ready, approved: Bool) async -> ToolReply {
        self.approved = approved && ready.item?.label.isEmpty == false
        defer { self.approved = false }
        guard let item = ready.item else { return await perform(ready.step) }
        guard let app = FrontApp.shared.target else { return Self.stale }
        let frame = AX.frame(item.element) ?? item.frame
        let id = screen.keep(ScreenElement(element: item.element, label: item.label, role: item.role, frame: frame, isEntry: item.isEntry, isFile: item.isFile, place: item.place), pid: app.processIdentifier)
        guard let step = AgentStep("@\(ready.step.verb.rawValue) #\(id)") else { return Self.invalid }
        return await perform(step)
    }

    func perform(_ step: AgentStep) async -> ToolReply {
        ScreenAhead.shared.forget()
        clicked = nil
        guard let turn, ready(turn), turn.allowCall(drawing: [.draw, .canvas, .circle, .arrow, .note, .highlight, .underline, .number, .outline].contains(step.verb)) else { return Self.stopped }
        // The line under a table's heading is no key.
        let words = step.verb == .document ? step.target.replacingOccurrences(of: "-{3,}", with: "-", options: .regularExpression) : step.verb == .stroke ? "" : step.target
        guard !Self.sensitive(words), !Self.sensitive(step.note) else { return Self.invalid }
        if drawsInApp, [.draw, .canvas].contains(step.verb) { return .refused("The user wants this drawn in the app with its own tools, not on a layer over it. @click a tool, then use @stroke or @drag.") }
        switch step.verb {
        case .run:
            turn.beginActing()
            listedFocus = nil
            return await command(step.target, turn)
        case .clear:
            if ScreenMarks.shared.isEmpty, !AnswerCard.shared.isShown { return .refused("You have no drawings of your own on the screen, so what the user means is in the app itself. Remove it there: its eraser, its menu for clearing, or @key cmd+a and @key delete.") }
            if AnswerCard.shared.isShown, step.target.lowercased().contains("list") { AnswerCard.shared.hide(); return ToolReply("Cleared.") }
            if !step.target.isEmpty, !ScreenMarks.shared.clear(named: step.target) { return .refused("No drawing is called ‘\(step.target)’. Drawings: \(ScreenMarks.shared.drawings.joined(separator: ", ")).") }
            if step.target.isEmpty { ScreenMarks.shared.clear(); AnswerCard.shared.hide() }
            UndoJournal.shared.cannotUndo("clearing drawings")
            return ToolReply("Cleared.")
        case .note where step.target.isEmpty:
            ScreenMarks.shared.draw(.note, around: nil, note: step.note, in: FrontApp.shared.target)
            Self.drew()
            return ToolReply("Drawn.")
        case .draw:
            guard let sketch = ScreenMarks.shared.sketch(step.target) else { return .refused("Jarvis cannot draw that shape. Check its format.") }
            await ScreenMarks.shared.penReady()
            guard ready(turn) else { return Self.stopped }
            ScreenMarks.shared.draw(sketch, in: FrontApp.shared.target)
            Self.drew()
            return ToolReply("Drawn.")
        case .canvas where step.target.lowercased() == "window":
            guard let scale = screen.scale else { return .refused("There is no window to draw on.") }
            ScreenMarks.shared.place(on: scale, in: FrontApp.shared.target, near: screen.all)
            return ToolReply("Ready.")
        case .canvas: return ScreenMarks.shared.place(step.target) ? ToolReply("Ready.") : .refused("Use a place and a size, such as: top left 30")
        case .list:
            let parts = step.target.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard parts.count > 1 else { return .refused("Write a title and at least one row: @list Title | row | row") }
            AnswerCard.shared.show(title: parts[0], rows: Array(parts.dropFirst()))
            UndoJournal.shared.record("showing the list", minor: true) { AnswerCard.shared.hide(); return true }
            return ToolReply("Shown.")
        case .copy:
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(step.target.replacingOccurrences(of: "\\n", with: "\n"), forType: .string) else { return .refused("Copying failed.") }
            ownCopy = NSPasteboard.general.changeCount
            return ToolReply("Copied.")
        case .look, .read, .see, .zoom, .next, .ignore, .done: return ToolReply(step.target)
        default: break
        }
        guard AXIsProcessTrusted() else { return .refused(ControllerResult.needsAccessibility.message) }
        guard let app = FrontApp.shared.target else { return .refused("No app is open.") }
        guard usable(app) else { return .refused("Jarvis does not work in this app or field.") }
        // Drawing changes nothing, so it does not need the app's focus.
        let marks: [AgentStep.Verb: ScreenMarks.Shape] = [.circle: .ring, .arrow: .arrow, .note: .note, .highlight: .highlight, .underline: .underline]
        if step.verb == .number || step.verb == .outline {
            let ids = step.target.split { !$0.isNumber }.compactMap { Int($0) }
            var entries: [PageEntries.Entry] = []
            if step.target.contains("#") {
                guard screen.pid == app.processIdentifier else { return .refused("The app changed. Use @look.") }
                entries = ids.compactMap { id in screen[id].flatMap { item in AX.frame(item.element).map { (ScreenElement(element: item.element, label: item.label, role: item.role, frame: $0), $0) } } }
                guard entries.count == ids.count else { return Self.stale }
            } else { entries = await PageEntries.visible(step.target, in: app) }
            guard ready(turn) else { return Self.stopped }
            guard !entries.isEmpty else { return .refused("There are no headlines here. Name the controls: @\(step.verb.rawValue) #12 #15") }
            ScreenMarks.shared.mark(entries, numbered: step.verb == .number, in: app)
            Self.drew(pointer: true)
            return ToolReply("Marked \(entries.count).")
        }
        if let shape = marks[step.verb] {
            var frame: CGRect?, owner: ScreenElement?
            // A few words inside a longer text get their own place.
            if [.highlight, .underline].contains(shape), !step.target.hasPrefix("#") { if let place = await ScreenReader.place(of: step.target, pid: app.processIdentifier) { (frame, owner) = (place.frame, place.item) } }
            // A place seen in the picture, with the thing that lies there if the app tells.
            if let units = step.point {
                guard screen.pid == app.processIdentifier, let scale = screen.scale, Self.window(app) == scale.frame, let point = scale.screen(units) else { return Self.stale }
                let hit = await ScreenReader.hit(AXUIElementCreateApplication(app.processIdentifier), at: point)
                let box = hit.flatMap(AX.frame).flatMap { $0.width > 8 && $0.height > 8 && $0.width * $0.height < scale.frame.width * scale.frame.height * 0.06 ? $0 : nil }
                frame = box ?? CGRect(x: point.x - 30, y: point.y - 30, width: 60, height: 60)
                if let hit, let box { owner = ScreenElement(element: hit, label: "", role: AX.string(hit, kAXRoleAttribute) ?? "", frame: box) }
            }
            if frame == nil {
                let found = await find(step.target, app, turn, all: true)
                guard found.count == 1, let item = found.first else { return missing(step.target, found.count) }
                (frame, owner) = (item.frame, item)
                ScreenMemory.shared.remember(item, in: app, request: ScreenMarks.shared.request)
            }
            await ScreenMarks.shared.penReady()
            guard ready(turn) else { return Self.stopped }
            if shape == .arrow, let owner, let frame, !step.note.isEmpty { ScreenMarks.shared.explain(owner, frame: frame, note: step.note, in: app) } else { ScreenMarks.shared.draw(shape, around: frame, note: step.note, on: owner, in: app) }
            Self.drew(pointer: true)
            return ToolReply("Drawn.")
        }
        turn.beginActing()
        AutoScroller.shared.stop()
        guard await FrontApp.shared.activateTarget() == app, ready(turn),
              !DesktopController.passwordFieldFocused(app) else { return .refused("The app is not ready.") }
        switch step.verb {
        case .click where step.point != nil:
            listedFocus = nil
            let before = lastSeen?.pid == app.processIdentifier ? lastSeen?.items ?? [] : []
            let reply = await click(at: step.point!, named: step.note, app, turn)
            if reply.success, !drawsInApp { clicked = step.note; JustOpened.shared.watch(app, before: before) }
            return reply
        case .click where step.several != nil:
            listedFocus = nil
            let items = step.several!.compactMap { Int($0.target.dropFirst()).flatMap { screen[$0] } }
            guard screen.pid == app.processIdentifier, items.count == step.several!.count else { return Self.stale }
            let risky = items.filter { Self.risky($0) }
            if !risky.isEmpty {
                JarvisCursor.shared.highlight(items.map(\.frame), seconds: ActionConfirmation.seconds)
                let names = risky.map { $0.label.isEmpty ? "a control without a name" : "‘\($0.label.prefix(50))’" }.joined(separator: ", ")
                guard await turn.confirm("Click these \(items.count) controls?", detail: "In \(app.localizedName ?? "this app"): \(names)", action: "Click all") else { return .refused("Click cancelled.") }
            }
            var checked = true
            for (index, item) in items.enumerated() {
                let nextTarget = (index + 1 < items.count) ? CGPoint(x: items[index + 1].frame.midX, y: items[index + 1].frame.midY) : nil
                let reply = await click(item, app, turn, approved: true, nextPreAim: nextTarget)
                guard reply.success else { return .refused("Clicked \(index) of \(items.count). \(reply.text)") }
                checked = checked && reply.isChecked
            }
            return ToolReply("Clicked \(items.count).", isChecked: checked)
        case .doubleclick, .rightclick:
            listedFocus = nil
            let button: CursorButton = step.verb == .rightclick ? .right : .left, clicks = step.verb == .doubleclick ? 2 : 1
            let before = lastSeen?.pid == app.processIdentifier ? lastSeen?.items ?? [] : [], reply: ToolReply
            if let units = step.point { reply = await click(at: units, named: step.note, app, turn, button: button, clicks: clicks) }
            else {
                let found = await find(step.target, app, turn, all: true)
                guard found.count == 1, let item = found.first else { return missing(step.target, found.count) }
                guard let frame = Self.window(app) else { return Self.stale }
                reply = await click(on: CGPoint(x: item.frame.midX, y: item.frame.midY), in: frame, named: item.label, app, turn, button: button, clicks: clicks)
            }
            if reply.success, button == .right { JustOpened.shared.watch(app, before: before) }
            return reply
        case .click:
            listedFocus = nil
            let found = await find(step.target, app, turn, all: false)
            guard found.count == 1, let item = found.first else { return missing(step.target, found.count) }
            ScreenMemory.shared.remember(item, in: app, request: ScreenMarks.shared.request)
            let before = lastSeen?.pid == app.processIdentifier ? lastSeen?.items ?? [] : []
            let reply = await click(item, app, turn, approved: approved)
            if reply.success { clicked = item.label; JustOpened.shared.watch(app, before: before) }
            return reply
        case .select, .open:
            listedFocus = nil
            let parts = step.target.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard (1...50).contains(parts.count) else { return Self.invalid }
            let result: ControllerResult, numbers = parts.filter { $0.range(of: #"^#\d+$"#, options: .regularExpression) != nil }
            // A number means the list of controls here, and a place in the folder everywhere else.
            guard numbers.isEmpty || numbers.count == parts.count, !parts.contains(where: { $0.contains("@") && $0.hasPrefix("#") }) else { return .refused("Use only numbers or only names.") }
            if !numbers.isEmpty {
                let items = parts.compactMap { Int($0.dropFirst()).flatMap { screen[$0] } }
                guard screen.pid == app.processIdentifier, items.count == parts.count else { return Self.stale }
                let rows = items.compactMap { ListPicker.row($0.element) }
                guard rows.count == items.count else { return .refused("That is not a row in a list. Use @click.") }
                // The same row can hold another file after the folder changed.
                guard zip(rows, items).allSatisfy({ row, item in
                    AX.frame(item.element).map { $0.distance(to: item.frame) < 6 } == true
                        && (!row.isFile || !item.isFile || Self.listed(row.name) == item.label)
                }) else { return Self.stale }
                result = step.verb == .open ? await ListPicker.open(rows, in: app) : await ListPicker.set(rows, .replace, in: app)
            } else { result = step.verb == .open ? await ListPicker.open(parts, kind: "") : await ListPicker.select(parts, kind: "", .replace) }
            // The names of files stay on this Mac unless the list already gave them.
            let message = result.success ? step.verb == .open ? "Opened." : "Selected." : result.message.replacingOccurrences(of: "‘.*’", with: "that file", options: .regularExpression)
            return ToolReply(message, success: result.success, isChecked: result.verification == .verified)
        case .type where app.bundleIdentifier == "com.apple.calculator" && step.target.range(of: #"^[\d+\-*/x×÷.,()%= ]{1,80}$"#, options: .regularExpression) != nil:
            let check = await EffectCheck(app)
            for sign in step.target.replacingOccurrences(of: "x", with: "*").replacingOccurrences(of: "×", with: "*").replacingOccurrences(of: "÷", with: "/") where sign != " " {
                guard ready(turn), FrontApp.shared.hasKeys(app) else { return Self.stopped }
                guard KeySender.write(String(sign)) else { return .refused("Typing failed.") }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return Self.clicked(await check.changed()).success ? ToolReply("Typed.") : .refused("Calculator did not take the keys.")
        case .type:
            guard step.target.utf8.count <= 4096, step.target.rangeOfCharacter(from: .controlCharacters) == nil else { return Self.invalid }
            if ready(turn), !DesktopController.isTerminal(app), !Self.sensitive(step.target), !Self.showsSecret(step.target), let typed = await ScreenReader.typeInPicker(step.target, app) {
                return typed ? ToolReply("Typed.") : .refused("The search field did not take the text.")
            }
            // Focus often arrives a moment after the click or shortcut before it.
            guard let field = await settled(turn, { Self.focus(app).flatMap { ScreenReader.isField($0) ? $0 : nil } }),
                  Self.safe(field), !DesktopController.passwordFieldFocused(app), FrontApp.shared.hasKeys(app), ready(turn)
            else { return .refused("No text field is focused. Click one first.") }
            guard isListed(field) else { return Self.movedOn }
            // DictationInsertion snapshots the clipboard. Never fall back to paste.
            return await insert(step.target, into: field, app, turn)
        case .fill:
            listedFocus = nil
            var element: AXUIElement?
            if step.target.hasPrefix("#") {
                guard screen.pid == app.processIdentifier, let item = Int(step.target.dropFirst()).flatMap({ screen[$0] }) else { return Self.stale }
                element = item.element
                if ["AXCheckBox", "AXSwitch"].contains(item.role), coreIsRiskyControl(label: item.label) {
                    guard await turn.confirm("Change ‘\(item.label.prefix(60))’?", detail: "In \(app.localizedName ?? "this app").", action: "Change") else { return .refused("Cancelled.") }
                }
            }
            let result = await turn.trusting { await FormFiller.fill(step.target, element, with: step.note) }
            return ToolReply(result.message, success: result.success, isChecked: result.verification == .verified)
        case .key:
            let combo = step.target.lowercased().replacingOccurrences(of: " ", with: "")
            guard Self.allowedKey(combo) else { return Self.invalid }
            guard let field = await settled(turn, { Self.focus(app) }), Self.safe(field) else { return .refused("Nothing is focused.") }
            guard isListed(field) else { return Self.movedOn }
            if combo == "escape", T3Code.isT3(app), !ScreenReader.isInMenu(field) { return .refused("Escape would stop the running thread, because no menu is open.") }
            if combo == "cmd+v", !ScreenReader.isField(field) { return .refused("No text box is focused. Click one first.") }
            let copied = NSPasteboard.general.changeCount
            if combo == "cmd+v", Self.isPrivate(.general) || !asksToPaste && copied != ownCopy {
                guard await turn.confirm(asksToPaste ? "Paste what looks like a password or key?" : "Paste your clipboard?", detail: "Into \(app.localizedName ?? "this app").", action: "Paste")
                else { return .refused("Paste cancelled.") }
            }
            // Return in a search field only searches. Anywhere else it may send or pay.
            let editing = ScreenReader.isField(field) && ["delete", "space", "cmd+delete", "cmd+v"].contains(combo)
            let harmless = Self.navigation.contains(combo) || editing || combo == "return" && DesktopController.returnOnlySearches(app)
            // On a canvas, delete removes part of a drawing, which cmd+z brings back.
            let onCanvas = !harmless && ["delete", "cmd+delete"].contains(combo) ? await Self.isPaintProgram(app) : false
            // In a document Return only starts a line.
            let inDocument = combo == "return" && !harmless ? await Self.isDocument(app) : false
            if onlyWrites, !harmless, !inDocument, combo.hasSuffix("return") || combo.hasSuffix("enter") { return Self.unsent }
            if !harmless, !inDocument, !onCanvas {
                guard await turn.confirm("Press \(combo)?", detail: "In \(app.localizedName ?? "this app"). This may send, delete or pay.", action: "Press")
                else { return .refused("Key cancelled.") }
            }
            guard let focus = Self.focus(app), CFEqual(field, focus), Self.safe(focus),
                  !DesktopController.passwordFieldFocused(app), FrontApp.shared.hasKeys(app), ready(turn) else { return Self.stopped }
            if combo == "cmd+v", NSPasteboard.general.changeCount != copied { return .refused("The clipboard changed, so nothing was pasted.") }
            if !harmless, !inDocument, !onCanvas { UndoJournal.shared.cannotUndo("pressing \(combo)") }
            if combo == "return", !inDocument { UndoJournal.shared.submitted() }
            let tabs = combo == "cmd+t" ? await UndoJournal.tabs(app) : nil, caret = combo == "cmd+v" ? UndoJournal.caret(in: app) : nil
            guard await KeySender.press(combo) else { return .refused("Key failed.") }
            listedFocus = nil
            if combo == "cmd+v" { await UndoJournal.shared.edited("pasting", at: caret) }
            if combo == "cmd+t" { await UndoJournal.shared.openedTab(in: app, before: tabs) }
            return ToolReply("Key pressed.")
        case .drag:
            listedFocus = nil
            let ends = [step.target, step.note]
            if ends[0].lowercased() == "window" {
                let place = ends[1].lowercased().replacingOccurrences(of: "up", with: "top").replacingOccurrences(of: "down", with: "bottom")
                let result = await Dragger.window("", to: place, little: false)
                return ToolReply(result.message, success: result.success, isChecked: result.verification == .verified)
            }
            var points: [CGPoint] = [], goal = ""
            for end in ends {
                if let units = AgentStep.point(end) {
                    guard screen.pid == app.processIdentifier, let scale = screen.scale, Self.window(app) == scale.frame, let point = scale.screen(units) else { return Self.stale }
                    points.append(point)
                    goal = await ScreenReader.hit(AXUIElementCreateApplication(app.processIdentifier), at: point).map(ScreenReader.name) ?? ""
                } else {
                    let found = await find(end, app, turn, all: true)
                    guard found.count == 1, let item = found.first else { return missing(end, found.count) }
                    points.append(CGPoint(x: item.frame.midX, y: item.frame.midY))
                    goal = item.label
                }
            }
            // A place without a name may be anything, so the user first allows this app or site.
            if goal.isEmpty { guard await trusts(app, turn) else { return .refused("Drag cancelled.") } }
            if Dragger.risky(goal) {
                guard await turn.confirm("Drop it here?", detail: "In \(app.localizedName ?? "this app"): \(goal.prefix(60))", action: "Drop") else { return .refused("Drag cancelled.") }
            }
            guard ready(turn), FrontApp.shared.hasKeys(app) else { return Self.stopped }
            let before = goal.isEmpty ? await Self.glance(app) : nil
            // Shapes need no slow hand, unlike a card that a list has to make room for.
            let draws = drawsInApp && goal.isEmpty && ends.allSatisfy { AgentStep.point($0) != nil }
            let result = draws ? await Dragger.stroke(app, [points], activity: UserActivity()) : await Dragger.drag(app, from: points[0], to: points[1], activity: UserActivity())
            guard result.success, before != nil else { return ToolReply(result.message, success: result.success, isChecked: result.verification == .verified) }
            return await Self.looksDifferent(app, before, around: points) ? ToolReply("Dragged it.")
                : .refused("Nothing changed there, so the drag missed. Look with @see, read the exact place of the handle or edge, and aim at it, or use the app's menu for this.")
        case .stroke, .shape:
            listedFocus = nil
            guard let lines = step.strokes ?? step.cursorShape?.strokes(), screen.pid == app.processIdentifier, let scale = screen.scale, Self.window(app) == scale.frame else { return Self.stale }
            let paths = lines.map { $0.compactMap(scale.screen) }
            guard zip(paths, lines).allSatisfy({ $0.count == $1.count }) else { return .refused("A point lies outside the window.") }
            guard await trusts(app, turn), ready(turn), FrontApp.shared.hasKeys(app) else { return Self.stopped }
            let before = await Self.glance(app), result = await Dragger.stroke(app, paths, activity: UserActivity())
            guard result.success else { return .refused(result.message) }
            return await Self.looksDifferent(app, before, around: paths.flatMap { $0 }) ? ToolReply("Drew it.")
                : .refused("Nothing was drawn there. Look with @see whether the right tool is chosen and where the canvas is.")
        case .document, .chart:
            guard step.target.utf8.count <= 16_000 else { return Self.invalid }
            guard let field = await settled(turn, { Self.focus(app).flatMap { ScreenReader.isField($0) ? $0 : nil } }),
                  Self.safe(field), !DesktopController.passwordFieldFocused(app), FrontApp.shared.hasKeys(app), ready(turn) else { return .refused("The caret is not in a document. Click into the page first.") }
            guard isListed(field) else { return Self.movedOn }
            let caret = UndoJournal.caret(in: app), check = await EffectCheck(app), before = await Self.glance(app)
            let pasted: Bool
            if step.verb == .chart {
                guard let data = RichPaste.chart(step.target), let picture = RichPaste.picture(data) else { return .refused("Write it like this: @chart bar | Sales by month | Jan=120 | Feb=150") }
                pasted = await RichPaste.image(picture, in: app)
            } else { pasted = await RichPaste.text(step.target, in: app) }
            guard pasted else { return .refused("The app did not take it.") }
            await UndoJournal.shared.edited(step.verb == .chart ? "the chart" : "the text", at: caret)
            let seen = await check.changed(within: .milliseconds(300))
            return ToolReply(step.verb == .chart ? "Added the chart." : "Wrote it.", isChecked: seen ? true : await Self.looksDifferent(app, before))
        case .scroll:
            let parts = step.target.lowercased().split(separator: " ")
            let directions: [Substring: DesktopOp] = ["up": .scrollUp, "down": .scrollDown, "left": .scrollLeft, "right": .scrollRight]
            guard let op = parts.first.flatMap({ directions[$0] }), let amount = parts.count > 1 ? Int(parts[1]) : 3,
                  (1...10).contains(amount), ready(turn), FrontApp.shared.hasKeys(app) else { return Self.invalid }
            let result = await DesktopController.shared.perform(DesktopCommand(op: op, place: parts.contains("sidebar") ? "sidebar" : parts.count > 2 && parts[2] == "right" ? "right" : "", value: amount))
            return ToolReply(result.message, success: result.success)
        default: return Self.invalid
        }
    }

    private static func drew(pointer: Bool = false) {
        let request = ScreenMarks.shared.request
        UndoJournal.shared.record("drawing", minor: pointer) { ScreenMarks.shared.undo(request) }
    }

    private func missing(_ name: String, _ count: Int) -> ToolReply {
        .refused(count == 0 ? "‘\(name.prefix(60))’ is not on screen." : "\(count) things are named ‘\(name.prefix(60))’. Use a number from the screen list.")
    }

    /// Steps are written ahead of the screen, so a control gets time to appear.
    /// Checks immediately at t=0 with adaptive backoff instead of sleeping 120 ms upfront.
    private func settled<T>(_ turn: Turn, _ read: () async -> T?) async -> T? {
        let deadline = ContinuousClock.now + .milliseconds(2500)
        var poll = Duration.milliseconds(15)
        while ready(turn) {
            if let value = await read() { return value }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return nil }
            try? await Task.sleep(for: remaining < poll ? remaining : poll)
            poll = min(.milliseconds(80), poll * 2)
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
            let elements = all ? await ScreenReader.elements(pid: app.processIdentifier) + Self.menuBar() : await Self.controls(app.processIdentifier, limit: 400)
            let exact = elements.filter { $0.label.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
            let found = exact.count == 1 ? exact : ScreenReader.match(name, noun: "", in: elements)
            return found.isEmpty ? nil : found
        } ?? []
    }

    private func command(_ text: String, _ turn: Turn) async -> ToolReply {
        guard !text.isEmpty, text.utf8.count <= 512, text.rangeOfCharacter(from: .controlCharacters) == nil,
              ActionConfirmation.reply(text) == nil, case .allowed = SafetyGuard.validate(rawCommand: text) else { return Self.invalid }
        if let page = Self.newPage(text) { return await open(page, turn) }
        let plan = corePrepareCommandPlan(raw: text)
        // In T3 Code its own words come first, as they do when the user says them.
        let actions = T3Code.command(text).map { [$0] } ?? RustPipeline.map(plan.actions ?? corePlanAfterModel(cleaned: plan.text).actions)
        guard actions.count == 1, let action = actions.first.map({ Self.usualBrowser($0, asked: wanted, usual: Self.browserInUse) }), case .allowed = SafetyGuard.validate(action: action) else { return Self.invalid }
        if onlyWrites, case .desktop(let command) = action, T3Code.sends(command) { return Self.unsent }
        // Pass exactly the checked action. Re-parsing raw text can trigger routines, model
        // fallback, confirmation answers, file operations or a second set of UI actions.
        switch action {
        case .openApp(let name):
            guard !name.isEmpty, name.rangeOfCharacter(from: CharacterSet(charactersIn: "/:")) == nil else { return Self.invalid }
        case .systemInfo, .volumeControl, .displayControl, .openSettings: break
        // The same as typing the words into the address bar, in one step.
        case .searchWeb(_, let query):
            // Words the user never said may come from the screen and stay on this Mac.
            guard query.count <= 160, !wanted.isDisjoint(with: ScreenMemory.words(query)), !Self.sensitive(query), !Self.showsSecret(query) else { return Self.invalid }
        // The front page of a site carries nothing along.
        case .openURL(let address):
            guard Self.isFrontPage(address) else { return Self.invalid }
        // Only steps that never need a confirmation of their own.
        case .app(let step) where step.op == "tabs.find": break
        case .desktop(let step) where [.scrollStart, .scrollStop, .openLink, .selectItems, .openItems, .spotlight, .moveCursor, .threadOpen, .threadNew, .threadNext, .threadPrevious, .threadSearch, .threadList, .t3Key, .agentOpen, .agentList, .t3Press, .t3Copy, .t3Find].contains(step.op): break
        case .desktop(let step) where step.op.rawValue.hasPrefix("scroll.") || step.op.rawValue.hasPrefix("panel.") || step.op == .openEntry: break
        // Sending shows the message and asks. Nothing else that is written to a thread comes this way.
        case .desktop(let step) where step.op == .threadWrite && step.target.isEmpty && step.place.isEmpty: break
        // Pushing asks by itself, and only words that the user copied or said become the message.
        case .desktop(let step) where step.op == .t3Git && step.place.isEmpty: break
        case .desktop(let step) where ["tab.", "nav.", "view."].contains(where: step.op.rawValue.hasPrefix) && FrontApp.shared.target.map(DesktopController.isTerminal) == true:
            return .refused("Jarvis does not work in terminal apps.")
        case .desktop(let step) where ["window.", "tab.", "nav.", "media.", "chat.", "info.", "view."].contains(where: step.op.rawValue.hasPrefix) || step.op == .closePanel || [.screenshot, .screenshotWindow].contains(step.op) && asksForScreenshot: break
        default: return Self.invalid
        }
        let asksItself = { if case .desktop(let step) = action { step.op == .threadWrite || step.op == .t3Git } else { false } }()
        if !asksItself, coreIsRiskyControl(label: text) || coreIsRiskyControl(label: action.description) {
            guard await turn.confirm("Run this command?", detail: action.description, action: "Run") else { return .refused("Command cancelled.") }
        }
        if case .openApp(let name) = action,
           AppController.applicationURL(AppAliasResolver.resolveSpoken(name))?.pathExtension != "app" { return Self.invalid }
        guard ready(turn) else { return Self.stopped }
        let reply = await turn.trusting { await runCommand(action) }
        if reply.success, case .openApp(let name) = action {
            // The next step is already waiting and must not land in the previous app.
            let front = await settled(turn) { () -> Bool? in
                guard let app = FrontApp.running(named: name), FrontApp.shared.target == app else { return nil }
                return true
            }
            guard front == true else { return .refused("\(name) did not come to the front.") }
        }
        // The message can list the titles of other tabs, which nobody allowed the assistant to see.
        if case .app = action, !reply.success { return .refused("No single open tab matches that name.") }
        return Self.sensitive(reply.text) || Self.showsSecret(reply.text) ? .refused("Result withheld.") : reply
    }

    /// The addresses that open an empty document. No other address comes from an assistant:
    /// one could carry what is on the screen to a website.
    static func newPage(_ text: String) -> URL? {
        guard let match = text.wholeMatch(of: #/(?i)(?:open|go to)\s+(?:https://)?(docs|sheets|slides)\.new/?/#) else { return nil }
        return URL(string: "https://\(match.1.lowercased()).new")
    }

    /// The browser in front, or else the default one.
    static var browserInUse: String? {
        if let front = FrontApp.shared.target, DesktopController.browsers.contains(front.bundleIdentifier ?? "") { return front.localizedName }
        return defaultBrowser
    }

    static var defaultBrowser: String? {
        NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!).map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
    }

    /// Assistants like to open Safari. Unless the user named a browser, their own one opens.
    static func usualBrowser(_ action: PlannedAction, asked: Set<String>, usual: String?) -> PlannedAction {
        let names = ["safari", "chrome", "google chrome", "brave", "brave browser", "firefox", "microsoft edge", "edge", "arc", "opera", "vivaldi", "browser", "web browser"]
        guard case .openApp(let name) = action, let usual, names.contains(name.lowercased().replacingOccurrences(of: #"^(?:the|my) "#, with: "", options: .regularExpression)), Set(ScreenMemory.words(name)).subtracting(["browser", "web"]).isDisjoint(with: asked) else { return action }
        return .openApp(usual)
    }

    static func isFrontPage(_ address: String) -> Bool {
        guard let parts = URLComponents(string: address), ["https", "http"].contains(parts.scheme?.lowercased()), let host = parts.host, host.count <= 40,
              host.split(separator: ".").count <= 3, host.contains("."), parts.user == nil, parts.port == nil, parts.query == nil, parts.fragment == nil else { return false }
        return parts.path.isEmpty || parts.path == "/"
    }

    /// In the browser in front, or else in the default one.
    private func open(_ page: URL, _ turn: Turn) async -> ToolReply {
        guard ready(turn) else { return Self.stopped }
        let front = FrontApp.shared.target?.bundleURL
        let browsers = NSWorkspace.shared.urlsForApplications(toOpen: page)
        guard let browser = browsers.first(where: { $0.standardizedFileURL == front?.standardizedFileURL }) ?? NSWorkspace.shared.urlForApplication(toOpen: page),
              (try? await NSWorkspace.shared.open([page], withApplicationAt: browser, configuration: .init())) != nil else { return .refused("The browser did not open it.") }
        UndoJournal.shared.cannotUndo("opening a new document")
        return ToolReply("Opened. Wait for the page with @look.")
    }

    private static let navigation = ["tab", "shift+tab", "left", "right", "up", "down", "escape", "cmd+l", "cmd+f", "cmd+a", "cmd+c", "cmd+z", "cmd+t", "pageup", "pagedown", "alt+/", "cmd+b", "cmd+i", "cmd+u", "cmd+down", "cmd+up", "cmd+shift+z"]

    static func allowedKey(_ combo: String) -> Bool {
        navigation.contains(combo) ||
            ["return", "cmd+return", "shift+return", "space", "delete", "cmd+delete", "cmd+v", "cmd+w", "cmd+s"].contains(combo)
    }

    private static func selection(_ field: AXUIElement) -> CFRange? {
        var range = CFRange()
        guard let value = AX.value(field, kAXSelectedTextRangeAttribute), CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    /// Reports success only when the caret moved past the new text.
    private func insert(_ text: String, into field: AXUIElement, _ app: NSRunningApplication, _ turn: Turn) async -> ToolReply {
        let start = Self.selection(field)?.location, caret = UndoJournal.caret(in: app)
        // Web fields say yes to inserted text and then ignore it, so they get keystrokes.
        let isWeb = AX.names(field).contains("AXDOMIdentifier"), standard = ScreenReader.isField(AX.string(field, kAXRoleAttribute) ?? "")
        let before = AX.string(field, kAXValueAttribute)
        let picture = isWeb ? (await Self.isDocument(app) ? await Self.glance(app) : nil) : nil
        func arrived() -> Bool {
            if let now = Self.selection(field)?.location, let start, now >= start + text.utf16.count { return true }
            guard let value = AX.string(field, kAXValueAttribute) else { return false }
            return value != before && value.contains(text)
        }
        var typesKeys = isWeb || !standard || AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, text as CFString) != .success
        if !typesKeys {
            // WhatsApp says yes and then ignores it. Nothing changed, so the keyboard is safe to use.
            for _ in 0..<20 where !arrived() { try? await Task.sleep(for: .milliseconds(30)) }
            typesKeys = !arrived() && (before != nil || app.bundleIdentifier == "net.whatsapp.WhatsApp") && AX.string(field, kAXValueAttribute) == before && Self.selection(field)?.location == start
        }
        if typesKeys {
            var rest = Substring(text)
            while !rest.isEmpty {
                guard ready(turn), FrontApp.shared.hasKeys(app), let focus = Self.focus(app), CFEqual(field, focus), Self.safe(focus),
                      !DesktopController.passwordFieldFocused(app) else { return Self.stopped }
                guard KeySender.write(String(rest.prefix(12))) else { return .refused("Typing failed.") }
                rest = rest.dropFirst(12)
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
        // Google Docs shows its text only to the eye, so a picture has to tell.
        if typesKeys, isWeb, await Self.isDocument(app) {
            return ToolReply("Typed.", isChecked: await Self.looksDifferent(app, picture))
        }
        let moved = await settled(turn) { () -> Bool? in arrived() ? true : nil }
        if moved == true { UndoJournal.shared.typed(text, at: caret) }
        return moved == true ? ToolReply("Text inserted.") : .refused("The text may not have arrived in the field.")
    }

    private static let editors: Set<String> = ["com.apple.TextEdit", "com.apple.Notes", "com.apple.iWork.Pages", "com.microsoft.Word", "com.apple.iWork.Numbers", "com.microsoft.Excel", "com.apple.iWork.Keynote", "com.microsoft.Powerpoint"]
    private static func isDocument(_ app: NSRunningApplication) async -> Bool {
        if editors.contains(app.bundleIdentifier ?? "") { return focus(app).map { ScreenReader.isField($0) } ?? false }
        return WebPage.isDocument(await WebPage.address(app))
    }

    private static func glance(_ app: NSRunningApplication) async -> [UInt8]? {
        guard let frame = window(app) else { return nil }
        return await ScreenPicture.glance(app, frame)
    }

    /// With points, only what lies around them counts. Checks immediately before sleeping.
    private static func looksDifferent(_ app: NSRunningApplication, _ before: [UInt8]?, around points: [CGPoint] = []) async -> Bool {
        guard before != nil, let frame = window(app) else { return false }
        let box = points.isEmpty ? nil : points.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }.insetBy(dx: -24, dy: -24).offsetBy(dx: -frame.minX, dy: -frame.minY)
        let deadline = ContinuousClock.now + .milliseconds(480)
        var poll = Duration.milliseconds(20)
        while !Task.isCancelled {
            if ScreenPicture.differs(before, await glance(app), width: frame.width, area: box) { return true }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return false }
            try? await Task.sleep(for: remaining < poll ? remaining : poll)
            poll = min(.milliseconds(100), poll * 2)
        }
        return false
    }

    /// Asks once for each app or site, and never again there. What sends, deletes or pays is not covered.
    private func trusts(_ app: NSRunningApplication, _ turn: Turn) async -> Bool {
        let place = await TrustedPlaces.place(app)
        if let place, TrustedPlaces.all.contains(place.id) { return true }
        let name = place?.name ?? app.localizedName ?? "this app"
        guard await turn.confirm(place == nil ? "Let Jarvis click here?" : "Always let Jarvis click and draw in \(name)?",
                                 detail: "Some places have no name Jarvis can check. Sending, deleting and paying still ask every time.", action: place == nil ? "Allow" : "Always allow") else { return false }
        if let place { TrustedPlaces.trust(place.id) }
        return true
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
    nonisolated static func controls(_ pid: pid_t, limit: Int = 80, nameless: Bool = false) async -> [ScreenElement] {
        await Task.detached(priority: .userInitiated) {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.4)
            guard let window = AX.element(app, kAXFocusedWindowAttribute) ?? AX.element(app, kAXMainWindowAttribute),
                  let bounds = AX.frame(window) else { return [ScreenElement]() }
            let names = [kAXRoleAttribute, kAXSubroleAttribute, "AXProtectedContent", kAXEnabledAttribute,
                         kAXChildrenAttribute, kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue",
                         kAXPositionAttribute, kAXSizeAttribute]
            func plain(_ text: String) -> String { text.filter { !$0.unicodeScalars.allSatisfy(\.properties.isDefaultIgnorableCodePoint) } }
            var queue = [(item: window, inHeading: false, section: "")], counts: [String: Int] = [:], index = 0, found = [ScreenElement](), page: CGRect?
            let deadline = ContinuousClock.now + .milliseconds(1800)
            while index < queue.count, index < 6000, found.count < limit, ContinuousClock.now < deadline {
                let (item, inHeading, group) = queue[index]
                index += 1
                AXUIElementSetMessagingTimeout(item, 0.3)
                var raw: CFArray?
                guard AXUIElementCopyMultipleAttributeValues(item, names as CFArray, [], &raw) == .success,
                      let values = raw as? [AnyObject], values.count == names.count,
                      let named = values[0] as? String, values[1] as? String != "AXSecureTextField",
                      values[2] as? Bool != true, values[3] as? Bool != false else { continue }
                let role = values[1] as? String == "AXSearchField" ? "AXSearchField" : named
                let children = values[4] as? [AXUIElement] ?? []
                if !ScreenReader.isField(role) {
                    let section = values[1] as? String == "AXSectionList" ? values[5...6].compactMap { $0 as? String }.first { !$0.isEmpty } ?? "" : group
                    queue += children.map { ($0, role == "AXHeading", section) }
                 }
                if role == "AXWebArea", page == nil { page = AX.point(values[8]).flatMap { at in AX.size(values[9]).map { CGRect(origin: at, size: $0) } } }
                let file = role == "AXImage" ? AX.string(item, kAXFilenameAttribute).flatMap { $0.isEmpty ? nil : $0 } : nil
                guard ScreenReader.interactive.contains(role), let origin = AX.point(values[8]), let size = AX.size(values[9]),
                      // Browsers squash what is scrolled away into a thin line at the edge.
                      size.width > 2, size.height > 2, bounds.insetBy(dx: 1, dy: 1).intersects(CGRect(origin: origin, size: size)) else { continue }
                if let file {
                    if !group.isEmpty { counts[group, default: 0] += 1 }
                    found.append(ScreenElement(element: item, label: ControlTools.listed(file), role: role,
                                               frame: CGRect(origin: origin, size: size), isFile: true, place: group.isEmpty ? "" : "\(counts[group]!) under \(group)"))
                    continue
                }
                let labels = values[5...7].compactMap { ($0 as? String).map(plain) }.filter { !$0.isEmpty }
                // A result carries its whole address in its name; its headline is enough.
                let own = role == "AXLink" ? ScreenReader.headline(children) ?? labels.first.flatMap(ScreenReader.resultTitle) : nil
                guard !(own.map { [$0] } ?? labels).contains(where: { ControlTools.sensitive($0) || ControlTools.showsSecret($0) }), let label = own ?? labels.first ?? (role == "AXSearchField" ? "Search" : ScreenReader.isField(role) ? unnamed : nil) ?? (nameless || role == "AXRow" ? inner(children) : nil), nameless || !label.isEmpty, label.count <= 160,
                      !label.contains("://") else { continue }
                let isEntry = role == "AXLink" && (inHeading || labels.first.flatMap(ScreenReader.resultTitle) != nil || children.prefix(3).contains { AX.string($0, kAXRoleAttribute) == "AXHeading" })
                found.append(ScreenElement(element: item, label: label, role: role, frame: CGRect(origin: origin, size: size), isEntry: isEntry))
            }
            if let page { found.removeAll { $0.isEntry && isCovered($0, app, page) } }
            return found + menuBar()
        }.value
    }

    /// A file's name as the assistant sees it. One that looks like a code or key is only counted.
    nonisolated static func listed(_ file: String) -> String {
        guard sensitive(file) || showsSecret(file) else { return String(file.prefix(160)) }
        let ending = (file as NSString).pathExtension
        return ending.range(of: "^[A-Za-z0-9]{1,5}$", options: .regularExpression) == nil ? "a file with a private name" : "a \(ending) file with a private name"
    }

    /// An icon without a name can still get a number. Clicking it asks first.
    nonisolated private static func inner(_ children: [AXUIElement]) -> String? {
        let name = ScreenReader.childText(children)
        return sensitive(name) || showsSecret(name) ? nil : String(name.prefix(160))
    }

    /// A header that stays in place hides what scrolls under it.
    nonisolated private static func isCovered(_ item: ScreenElement, _ app: AXUIElement, _ page: CGRect) -> Bool {
        guard item.frame.midY < page.minY + page.height * 0.3 else { return false }
        return !ScreenReader.isOnTop(item, in: app)
    }

    /// Wi-Fi, clock and the other icons at the top right belong to a system app.
    nonisolated private static func menuBar() -> [ScreenElement] {
        guard let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent").first
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.controlcenter").first else { return [] }
        let app = AXUIElementCreateApplication(agent.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.2)
        guard let bar = AX.element(app, "AXExtrasMenuBar") else { return [] }
        let items = (AX.value(bar, kAXChildrenAttribute) as? [AXUIElement] ?? []).flatMap { item -> [AXUIElement] in
            AX.string(item, kAXRoleAttribute) == "AXMenuBarItem" ? [item] : AX.value(item, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        return items.compactMap { item in
            guard let frame = AX.frame(item), frame.width > 1, let name = AX.string(item, kAXDescriptionAttribute) ?? AX.string(item, kAXTitleAttribute), !name.isEmpty, !sensitive(name) else { return nil }
            return ScreenElement(element: item, label: "Menu bar: " + name.replacingOccurrences(of: "\u{2011}", with: "-"), role: "AXMenuBarItem", frame: frame)
        }
    }

    /// Puts the caret in a field and checks that it is there, so typing cannot land in another one.
    private func enter(_ field: AXUIElement, _ app: NSRunningApplication, _ turn: Turn) async -> ToolReply {
        AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        for wait in 0..<50 {
            guard ready(turn), FrontApp.shared.hasKeys(app) else { return Self.stopped }
            if let focus = Self.focus(app), ScreenReader.isSame(focus, as: field) { ScreenReader.selectSearch(focus); return ToolReply("Clicked.") }
            // Some fields only listen to a real click.
            if wait == 12, let box = AX.frame(field), let window = Self.window(app) { _ = await PageScroller.click(app, at: CGPoint(x: box.midX, y: box.midY), in: window) }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return .refused("The field did not accept the click.")
    }

    private static func clearsCanvas(_ label: String) -> Bool {
        label.range(of: #"(?i)^(clear|erase)( (image|canvas|the canvas|drawing|selection))?\b[^a-z]*(ctrl|cmd|shift|del|⇧|⌘|\+|[a-z]\b|\W)*$"#, options: .regularExpression) != nil
    }

    /// The assistant meant another tool than the one at this place: icons are easy to mix up in a picture.
    static func otherTool(_ name: String, at label: String, among labels: [(number: Int, label: String)]) -> (number: Int, label: String)? {
        let plain: Set<String> = ["tool", "button", "icon", "color", "colour", "with", "and", "of", "for", "select", "in"]
        func words(_ text: String) -> Set<String> { Set(ScreenMemory.words(text)).subtracting(plain) }
        let wanted = words(name), here = words(label)
        guard !wanted.isEmpty, !here.isEmpty, wanted.isDisjoint(with: here), !label.lowercased().contains(name.lowercased()) else { return nil }
        let shared = labels.map { ($0, words($0.label).intersection(wanted).count) }.filter { $0.1 > 0 }
        guard let most = shared.map(\.1).max() else { return nil }
        let best = shared.filter { $0.1 == most }
        return best.count == 1 ? best[0].0 : nil
    }

    /// Clicks a place the assistant saw in the picture.
    private func click(at units: CGPoint, named name: String, _ app: NSRunningApplication, _ turn: Turn, button: CursorButton = .left, clicks: Int = 1) async -> ToolReply {
        guard screen.pid == app.processIdentifier, let scale = screen.scale, Self.window(app) == scale.frame, let point = scale.screen(units) else {
            return .refused("That place is outside the window, or the window moved. Use @look.")
        }
        return await click(on: point, in: scale.frame, named: name, app, turn, button: button, clicks: clicks)
    }

    private func click(on point: CGPoint, in frame: CGRect, named name: String, _ app: NSRunningApplication, _ turn: Turn, button: CursorButton, clicks: Int) async -> ToolReply {
        let isPlain = button == .left && clicks == 1
        let pid = app.processIdentifier
        func under() async -> (target: AXUIElement?, label: String, risky: Bool, known: Bool) {
            let root = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root, 0.5)
            // Web apps can still answer with what lies behind a menu that has just opened.
            var found = Self.menuItem(root, at: point)
            if found == nil { found = await ScreenReader.hit(root, at: point) }
            guard let hit = found else { return (nil, "", false, false) }
            // Something as large as the page is only the background.
            guard let target = ScreenReader.pressable(hit), let box = AX.frame(target), box.width * box.height < frame.width * frame.height * 0.4 else {
                // The name of a whole page or drawing area says nothing about this spot.
                let area = AX.frame(hit).map { $0.width * $0.height } ?? .infinity
                return (nil, ScreenReader.name(hit), false, area < frame.width * frame.height * 0.04)
            }
            let identity = ScreenReader.identity(target)
            return (target, identity.name.isEmpty ? ScreenReader.name(hit) : identity.name, identity.isRisky, true)
        }
        let first = await under(), cursor = JarvisCursor.shared
        if onlyWrites, first.target.map(ScreenReader.isField) != true, Self.isSend(first.known && !first.label.isEmpty ? first.label : name) { return Self.unsent }
        var asked = false
        if let target = first.target, !Self.safe(target) { return Self.invalid }
        let preCheck = Task { await EffectCheck(app, first.target) }
        defer { preCheck.cancel() }
        guard await cursor.glide(to: point, activity: UserActivity(), isBrisk: drawsInApp), FrontApp.shared.hasKeys(app), ready(turn) else { return Self.stopped }
        defer { cursor.fade() }
        // Where the app gives no name, the assistant says what it is, and the user allows the app or site once.
        let unknown = first.label.isEmpty || !first.known
        if unknown {
            guard !name.isEmpty else { return .refused("Say what is there after the place: | name") }
            guard await trusts(app, turn) else { return .refused("Click cancelled.") }
            asked = true
        }
        if drawsInApp, !unknown, let other = Self.otherTool(name, at: first.label, among: screen.names) {
            return .refused("Not clicked: at that place is ‘\(first.label.prefix(40))’. ‘\(other.label.prefix(40))’ is @click #\(other.number).")
        }
        let onCanvas = !unknown && Self.clearsCanvas(first.label) ? await Self.isPaintProgram(app) : false
        if !onCanvas, first.risky || coreIsRiskyControl(label: first.label) || (unknown ? TrustedPlaces.soundsRisky(name) : coreIsRiskyControl(label: name)) {
            cursor.highlight([CGRect(x: point.x - 22, y: point.y - 22, width: 44, height: 44)], seconds: ActionConfirmation.seconds)
            guard await turn.confirm("Click here?", detail: "In \(app.localizedName ?? "this app"): \((first.label.isEmpty ? name : first.label).prefix(80))", action: "Click")
            else { return .refused("Click cancelled.") }
            asked = true
        }
        let check = asked ? await EffectCheck(app, first.target) : await preCheck.value
        let now = await under()
        guard now.label == first.label, now.risky == first.risky, now.known == first.known,
              now.target.map({ target in first.target.map { CFEqual($0, target) } ?? false }) ?? (first.target == nil),
              now.target.map(Self.safe) ?? true, Self.window(app) == frame, !DesktopController.passwordFieldFocused(app), FrontApp.shared.hasKeys(app), ready(turn) else { return Self.stale }
        cursor.press()
        guard FrontApp.shared.hasKeys(app), ready(turn) else { return Self.stopped }
        if isPlain, let target = now.target {
            if ScreenReader.isField(target) { return await enter(target, app, turn) }
            let state = UndoJournal.switchState(target)
            // Pages can react to the button going down, which an accessibility press never tells them. Colours in a palette do.
            let isPage = DesktopController.browsers.contains(app.bundleIdentifier ?? "") && Self.isOnPage(target)
            let clicked = isPage ? await PageScroller.click(app, at: point, in: frame) : false
            if clicked || AXUIElementPerformAction(target, kAXPressAction as CFString) == .success {
                UndoJournal.shared.pressed(target, label: now.label, before: state)
                if asked, state == nil { UndoJournal.shared.cannotUndo("that click") }
                // While drawing, the next picture shows more than this check could.
                return drawsInApp ? ToolReply(unknown || Self.sensitive(now.label) || Self.showsSecret(now.label) ? "Clicked." : "Clicked ‘\(now.label.prefix(40))’.") : Self.clicked(await check.changed())
            }
            return .refused("Click unverified. Do not retry.")
        }
        if asked { UndoJournal.shared.cannotUndo("that click") }
        guard await PageScroller.mouseClick(app, at: point, in: frame, button: button, clicks: clicks) else { return .refused("Click failed.") }
        return drawsInApp ? ToolReply("Clicked.") : Self.clicked(await check.changed())
    }

    /// The item at this place in the menu that has the keyboard focus.
    private static func menuItem(_ root: AXUIElement, at point: CGPoint) -> AXUIElement? {
        var next = AX.element(root, kAXFocusedUIElementAttribute)
        for _ in 0..<4 {
            guard let item = next else { return nil }
            if AX.string(item, kAXRoleAttribute) == "AXMenu" {
                var stack = AX.value(item, kAXChildrenAttribute) as? [AXUIElement] ?? [], seen = 0
                while let entry = stack.popLast(), seen < 200 {
                    seen += 1
                    if AX.string(entry, kAXRoleAttribute) == "AXMenuItem" { if AX.frame(entry)?.contains(point) == true { return entry } }
                    else { stack += AX.value(entry, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
                }
                return nil
            }
            next = AX.element(item, kAXParentAttribute)
        }
        return nil
    }

    /// Part of a website, not of the browser around it.
    private static func isOnPage(_ element: AXUIElement) -> Bool {
        var next: AXUIElement? = element
        for _ in 0..<60 {
            guard let item = next else { return false }
            if AX.string(item, kAXRoleAttribute) == "AXWebArea" { return true }
            next = AX.element(item, kAXParentAttribute)
        }
        return false
    }

    private static func risky(_ item: ScreenElement) -> Bool {
        !ScreenReader.isField(item.role) && (item.label.isEmpty || coreIsRiskyControl(label: item.label) || ScreenReader.identity(item.element).isRisky)
    }

    /// The same control as it is now, without reading the whole window again.
    private static func same(_ item: ScreenElement) -> ScreenElement? {
        guard let frame = AX.frame(item.element), frame.width > 2, frame.height > 2, AX.bool(item.element, kAXEnabledAttribute) != false,
              AX.string(item.element, kAXRoleAttribute) == item.role || item.role == "AXSearchField" else { return nil }
        let names = [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue"].compactMap { AX.string(item.element, $0) }
            .map { $0.filter { !$0.unicodeScalars.allSatisfy(\.properties.isDefaultIgnorableCodePoint) } }.filter { !$0.isEmpty }
        guard !item.label.isEmpty, names.first == item.label else { return nil }
        return ScreenElement(element: item.element, label: item.label, role: item.role, frame: frame, isEntry: item.isEntry, isFile: item.isFile, place: item.place)
    }

    /// A page may draw a control anew while the question is open. Only one with exactly
    /// the approved name and kind counts as the same.
    private static func current(_ item: ScreenElement, _ app: NSRunningApplication) async -> ScreenElement? {
        if let same = same(item) { return same }
        let now = await controls(app.processIdentifier, limit: 400)
        if let same = now.first(where: { CFEqual($0.element, item.element) && $0.role == item.role && $0.label == item.label }) { return same }
        let like = item.label.isEmpty || item.label == unnamed ? [] : now.filter { $0.role == item.role && $0.label == item.label }
        return like.count == 1 ? like[0] : nil
    }

    private func click(_ found: ScreenElement, _ app: NSRunningApplication, _ turn: Turn, approved: Bool = false, nextPreAim: CGPoint? = nil) async -> ToolReply {
        var item = found
        let field = ScreenReader.isField(item.role)
        if onlyWrites, !field, Self.isSend(item.label) { return Self.unsent }
        let cursor = JarvisCursor.shared
        var asked = false
        let preCheck = Task<EffectCheck?, Never> { field ? nil : await EffectCheck(app, found.element) }
        defer { preCheck.cancel() }
        guard await cursor.glide(to: CGPoint(x: item.frame.midX, y: item.frame.midY), activity: UserActivity()),
              FrontApp.shared.hasKeys(app), ready(turn) else { return Self.stopped }
        defer { cursor.fade() }
        // The same rule as a spoken click: anything that sends, pays, deletes or can't be identified asks first.
        let identity = field ? nil : ScreenReader.identity(item.element)
        // Clearing a canvas only removes a drawing, and the program can undo it.
        let clears = Self.clearsCanvas(item.label)
        let onCanvas = clears ? await Self.isPaintProgram(app) : false
        if approved { asked = true }
        else if !onCanvas, Self.risky(item) {
            cursor.highlight([item.frame], seconds: ActionConfirmation.seconds)
            guard await turn.confirm("Click this control?", detail: "In \(app.localizedName ?? "this app"): \(item.label.prefix(80))", action: "Click")
            else { return .refused("Click cancelled.") }
            asked = true
        }
        let prepared = asked || field ? nil : await preCheck.value
        guard let now = await Self.current(item, app) else { return Self.stale }
        // What it does must still be what it was, such as where a link goes.
        if let identity, CFEqual(now.element, item.element) {
            let after = ScreenReader.identity(now.element)
            guard after.name == identity.name, after.url == identity.url, after.isRisky == identity.isRisky else { return Self.stale }
        }
        if now.frame.distance(to: item.frame) > 6 { guard await cursor.glide(to: CGPoint(x: now.frame.midX, y: now.frame.midY), activity: UserActivity()) else { return Self.stopped } }
        item = now
        if !asked, !onCanvas, Self.risky(item) { return Self.stale }
        guard Self.safe(item.element), !DesktopController.passwordFieldFocused(app),
              FrontApp.shared.hasKeys(app), ready(turn) else { return Self.stale }
        cursor.press()
        if field { return await enter(item.element, app, turn) }
        let reusedCheck = CFEqual(item.element, found.element) ? prepared : nil
        let check = if let reusedCheck { reusedCheck } else { await EffectCheck(app, item.element) }
        guard FrontApp.shared.hasKeys(app), ready(turn) else { return Self.stopped }
        let state = UndoJournal.switchState(item.element)
        let row = ScreenReader.pressable(item.element) == nil ? ScreenReader.row(item.element) : nil
        let status = row.map { AXUIElementSetAttributeValue($0, kAXSelectedAttribute as CFString, kCFBooleanTrue) } ?? AXUIElementPerformAction(item.element, kAXPressAction as CFString)
        if status == .success, state != nil { UndoJournal.shared.pressed(item.element, label: item.label, before: state) }
        else if asked { UndoJournal.shared.cannotUndo("clicking ‘\(item.label.prefix(40))’") }
        if status == .success, let nextPreAim {
            // Point ahead at the next queued target while this click settles (never presses).
            cursor.preAim(to: nextPreAim, activity: UserActivity())
        }
        return status == .success ? Self.clicked(await check.changed()) : .refused("Click unverified. Do not retry.")
    }

    private static func clicked(_ seen: Bool) -> ToolReply { ToolReply(seen ? "Clicked." : "Clicked, but nothing visibly changed.", isChecked: seen) }
}
