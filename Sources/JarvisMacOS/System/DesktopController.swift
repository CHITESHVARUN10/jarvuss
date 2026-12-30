import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreWLAN

/// Carries out direct Mac actions. Each one reads the result back where macOS allows it.
@MainActor
final class DesktopController {
    static let shared = DesktopController()
    var speaks = false
    private var lastScroll = DesktopOp.scrollDown
    private var timers: [UUID: Task<Void, Never>] = [:]

    func perform(_ command: DesktopCommand, owner: AppState? = nil) async -> ControllerResult {
        let op = command.op
        // Two things must not move the same page.
        if !["watch.", "routine.", "notes.", "info.", "system.", "timer.", "media.", "scroll.start", "scroll.stop"].contains(where: op.rawValue.hasPrefix) { AutoScroller.shared.stop() }
        // Marks belong to a place on the page, which is about to move.
        if ["scroll.", "nav.", "tab.", "window.", "view."].contains(where: op.rawValue.hasPrefix), op != .scrollStop { ScreenMarks.shared.pageMoved() }
        switch op {
        case .watchStart, .watchList, .watchStop: return await ScreenWatcher.shared.perform(command)
        case .routineRecord, .routineStop, .routineSave:
            guard let app = AppState.shared else { return failed("Open Jarvis first.") }
            return await app.routineRecorder.perform(command, in: app)
        case .noteAdd, .noteList, .noteForget:
            return (owner ?? AppState.shared)?.appNotes.perform(command) ?? failed("Open Jarvis first.")
        case .markNumber, .markOutline: return await PageEntries.mark(command.target, numbered: op == .markNumber)
        case .markControls: return await PageEntries.markControls(command.target)
        case .dragWindow: return await Dragger.window(command.target, to: command.place, little: command.value == 1)
        case .dragItem: return await Dragger.item(command.target, to: command.place)
        case .openLink: return await LinkOpener.open(command.target, number: command.value, browser: command.place)
        case .openEntry: return await PageEntries.open(command.value, command.target)
        case .closePanel: return await PanelCloser.close(command.target)
        case .closeNamedTab: return await BrowserTabs.close(command.target.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) })
        case .tabList: return await BrowserTabs.list()
        case .startTyping: return await LiveTyping.shared.start(command.target, mode: .asked)
        case .assistantPause:
            guard let app = AppState.shared, LiveAgent.shared.isEnabled else { return failed("Assistant mode is not on.") }
            app.pauseAssistant()
            return ControllerResult(message: "Paused.", success: true, verification: .verified)
        case .undo:
            if let result = await UndoJournal.shared.undo(spoken: true) { return result }
            return await keys(op.shortcut!, done: op.title)
        case .scrollStart: return await keepScrolling(command)
        case .scrollStop:
            let running = AutoScroller.shared.state != nil
            AutoScroller.shared.stop()
            return ControllerResult(message: running ? "Stopped." : "Nothing is scrolling.", success: true, verification: .verified)
        case .minimize, .maximize, .center, .nextDisplay, .fullscreen, .exitFullscreen, .left, .right, .top, .bottom, .topLeft, .topRight, .bottomLeft, .bottomRight, .closeWindow, .restoreWindow:
            return await WindowController.perform(op, app: command.target)
        case .scrollUp, .scrollDown, .scrollLeft, .scrollRight, .scrollAgain:
            if op != .scrollAgain { lastScroll = op }
            return await scroll(lastScroll, amount: command.value, place: command.place)
        case .back, .forward:
            // In a music app "go back" has always meant the previous song.
            if FrontApp.shared.target?.bundleIdentifier == "com.spotify.client" {
                let result = await NativeSpotifyController().execute(op == .back ? .previousTrack : .nextTrack)
                return ControllerResult(message: result.message, success: result.success, verification: result.verification)
            }
            return await reversible(op)
        case .mediaSeek, .mediaSpeed, .mediaPlay, .mediaPause, .mediaMute, .mediaUnmute, .mediaRestart, .skipAd, .mediaNext, .mediaPrevious, .mediaFullscreen, .captions:
            return await player(command)
        case .openChat, .searchChats:
            let front = FrontApp.shared.target?.localizedName?.filter { $0.isLetter } ?? ""
            let app = !command.place.isEmpty ? command.place : ChatOpener.supports(front) ? front : "WhatsApp"
            guard ChatOpener.supports(app) else { return failed("Jarvis can’t open chats in \(app.capitalized) yet.") }
            return await op == .openChat ? ChatOpener.open(command.target, app: app) : ChatOpener.search(command.target, app: app)
        case .pressKey: return await press(command.target)
        case .typeText: return await type(command.target, into: command.place, submits: command.value == 1)
        case .click: return await LiveControl.shared.click(command.target, noun: command.place)
        case .point: return await LiveControl.shared.point(command.target, noun: command.place)
        case .clickPointer:
            // "Click that" after Jarvis marked something means the mark.
            if let app = FrontApp.shared.target, ScreenMarks.shared.isPointing || ScreenMemory.shared.justPointed, let item = ScreenMemory.shared.recall("that", in: app) {
                return await LiveControl.shared.press(item, in: app)
            }
            return await LiveControl.shared.clickPointer()
        case .controlOn: return LiveControl.shared.setEnabled(true)
        case .controlOff:
            AppState.shared?.endAssistantMode()
            return LiveControl.shared.setEnabled(false)
        case .clearMarks:
            let empty = ScreenMarks.shared.isEmpty
            if !command.target.isEmpty, !ScreenMarks.shared.clear(named: command.target) {
                return failed("I can’t find a drawing of ‘\(command.target)’.")
            }
            let card = AnswerCard.shared.isShown && command.target.isEmpty
            if command.target.isEmpty { ScreenMarks.shared.clear(); AnswerCard.shared.hide() }
            if card, empty { return ControllerResult(message: "Cleared.", success: true, verification: .verified) }
            if !empty { UndoJournal.shared.cannotUndo("clearing drawings") }
            return ControllerResult(message: empty ? "Nothing is drawn on screen." : "Cleared.", success: true, verification: .verified)
        case .assistantOn: return await AppState.shared?.startAssistantMode() ?? failed("Open Jarvis first.")
        case .assistantOff:
            let on = LiveAgent.shared.isEnabled
            AppState.shared?.endAssistantMode()
            return ControllerResult(message: on ? "Assistant mode is off." : "Assistant mode is not on.", success: true, verification: .verified)
        case .newConversation:
            LiveAgent.shared.startOver()
            return ControllerResult(message: "New conversation.", success: true, verification: .verified)
        case .useAgent:
            guard let kind = AgentKind(spoken: command.target) else { return failed("Choose Codex, Claude Code, Antigravity or OpenCode.") }
            return LiveAgent.shared.choose(kind)
        case .hide, .hideOthers, .forceQuit, .quitAll, .runningApps: return await apps(command)
        case .storage, .memory, .ipAddress: return info(op)
        case .calculate: return ControllerResult(message: "\(command.target) = \(command.place)", success: true, verification: .verified)
        case .screenshot, .screenshotWindow, .screenshotSelection: return await screenshot(op, saves: command.value == 1)
        case .setTimer: return setTimer(command.value)
        case .cancelTimer:
            let count = timers.count
            timers.values.forEach { $0.cancel() }
            timers = [:]
            return ControllerResult(message: count == 0 ? "No timer is running." : "Timer cancelled.", success: count > 0, verification: .verified)
        case .rename: return await FinderFiles.rename(to: command.target)
        case .createFile, .createFolder:
            let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(command.place.capitalized)
            let files = JarvisFileManager(creationDirectory: folder)
            let url = folder.appendingPathComponent(command.target), existed = FileManager.default.fileExists(atPath: url.path)
            let result = op == .createFile ? files.createFileResult(named: command.target) : files.createFolderResult(named: command.target)
            if result.success, !existed { UndoJournal.shared.created(url) }
            return ControllerResult(message: result.message, success: result.success, verification: .verified)
        default:
            if op.shortcut != nil { return await reversible(op) }
            return await system(op)
        }
    }

    private func done(_ message: String, verified: Bool = false) -> ControllerResult {
        ControllerResult(message: message, success: true, verification: verified ? .verified : .submitted)
    }
    private func failed(_ message: String) -> ControllerResult { ControllerResult(message: message, success: false) }

    // MARK: - Players

    /// A video in the browser first; Spotify when there is none.
    private func player(_ command: DesktopCommand) async -> ControllerResult {
        let page: PageMediaCommand, song: MediaAction?
        switch command.op {
        case .mediaSeek: (page, song) = (.seek(command.value), nil)
        case .mediaSpeed: (page, song) = (.speed(Double(command.value) / 100), nil)
        case .mediaPlay: (page, song) = (.play, .play)
        case .mediaPause: (page, song) = (.pause, .pause)
        case .mediaMute: (page, song) = (.mute, nil)
        case .mediaUnmute: (page, song) = (.unmute, nil)
        case .mediaRestart: (page, song) = (.restart, nil)
        case .skipAd: (page, song) = (.skipAd, nil)
        case .mediaNext: (page, song) = (.next, .nextTrack)
        case .mediaPrevious: (page, song) = (.previous, .previousTrack)
        case .mediaFullscreen: (page, song) = (.fullscreen, nil)
        default: (page, song) = (.captions, nil)
        }
        let spotify = NSRunningApplication.runningApplications(withBundleIdentifier: "com.spotify.client").first
        if spotify?.isActive != true, let result = await PageMedia.perform(page) { return result }
        guard !Task.isCancelled, spotify != nil else { return failed("I can’t find a video playing.") }
        if command.op == .mediaSeek {
            do {
                // Only a number reaches the script.
                try await MacScript.run("tell application \"Spotify\"\nset target to player position + (\(command.value))\nif target < 0 then set target to 0\nset player position to target\nend tell")
                return done("\(command.description) in Spotify.", verified: true)
            } catch { return failed(error.localizedDescription) }
        }
        guard let song else { return failed("I can’t find a video playing.") }
        let result = await NativeSpotifyController().execute(song)
        return ControllerResult(message: result.message, success: result.success, verification: result.verification)
    }

    // MARK: - Keyboard and scrolling

    /// Sends the app's own shortcut and remembers the one that takes it back.
    private func reversible(_ op: DesktopOp) async -> ControllerResult {
        let app = FrontApp.shared.target, isBrowser = Self.browsers.contains(app?.bundleIdentifier ?? "")
        var tabs: UndoJournal.Tabs?
        if op == .newTab, isBrowser, let app { tabs = await UndoJournal.tabs(app) }
        let caret = [.cut, .paste].contains(op) ? app.flatMap(UndoJournal.caret) : nil
        let result = await keys(op.shortcut!, done: op.title)
        guard result.success, let app else { return result }
        let journal = UndoJournal.shared
        let back: [DesktopOp: (DesktopOp, String)] = [
            .nextTab: (.previousTab, "changing tabs"), .previousTab: (.nextTab, "changing tabs"), .back: (.forward, "going back"),
            .forward: (.back, "going forward"), .zoomIn: (.zoomOut, "zooming in"), .zoomOut: (.zoomIn, "zooming out")]
        switch op {
        case .newTab: await journal.openedTab(in: app, before: tabs)
        case .closeTab where isBrowser: journal.record("closing a tab") { await UndoJournal.press(DesktopOp.reopenTab.shortcut!, in: app) }
        case .cut, .paste: await journal.edited(op == .cut ? "cutting" : "pasting", at: caret)
        case .closeTab: journal.cannotUndo("closing a tab")
        case .newWindow: journal.cannotUndo("opening a window")
        default:
            if let (other, title) = back[op] { journal.record(title, minor: true) { await UndoJournal.press(other.shortcut!, in: app) } }
        }
        return result
    }

    private func keys(_ combo: String, done title: String, in expected: NSRunningApplication? = nil) async -> ControllerResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = await FrontApp.shared.activateTarget() else { return failed("Click the app you want to use first.") }
        guard expected == nil || expected == app else { return failed("A different app came to the front, so I stopped.") }
        if combo == "cmd+v" {
            if Self.passwordFieldFocused(app) { return failed("This is a password field, so I didn’t paste. Enter passwords yourself.") }
            if Self.isTerminal(app), let text = NSPasteboard.general.string(forType: .string) {
                guard case .allowed = SafetyGuard.validate(request: text) else { return failed("Jarvis does not paste that command into a terminal.") }
            }
            if expected == nil, Self.isTerminal(app) {
                guard await ActionConfirmation.shared.ask("Paste into \(app.localizedName ?? "the terminal")?", detail: "Pasted text can run commands.", action: "Paste") else { return failed("Didn’t paste.") }
                return await keys(combo, done: title, in: app)
            }
        }
        let name = app.localizedName ?? "the front app", clipboard = NSPasteboard.general.changeCount
        let check = await EffectCheck(app)
        guard !Task.isCancelled, await KeySender.press(combo) else { return failed("I couldn’t send that key.") }
        if ["cmd+c", "cmd+x"].contains(combo) {
            for _ in 0..<20 where NSPasteboard.general.changeCount == clipboard { try? await Task.sleep(for: .milliseconds(25)) }
            return NSPasteboard.general.changeCount == clipboard ? failed("Nothing was copied. Select something first.") : done("\(title) in \(name).", verified: true)
        }
        return await check.changed() ? done("\(title) in \(name).", verified: true) : .unchecked("Sent “\(title)” to \(name).")
    }

    /// In these apps Return sends what is in the message box.
    private static let messaging: Set<String> = ["net.whatsapp.WhatsApp", "com.apple.MobileSMS", "com.tinyspeck.slackmacgap", "com.hnc.Discord",
        "ru.keepcoder.Telegram", "org.telegram.desktop", "com.microsoft.teams2", "com.apple.mail", "org.whispersystems.signal-desktop"]
    private static let terminals: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm"]
    static func isTerminal(_ app: NSRunningApplication) -> Bool { terminals.contains(app.bundleIdentifier ?? "") }

    /// Shortcuts that only move, select, format or can be undone. Anything else asks.
    static func isHarmless(_ combo: String) -> Bool {
        var parts = combo.split(separator: "+").map(String.init)
        guard let key = parts.popLast() else { return false }
        if ["up", "down", "left", "right", "home", "end", "pageup", "pagedown", "escape", "tab"].contains(key) {
            return key != "escape" || parts.isEmpty
        }
        if Set(parts) == ["cmd"] { return "abcfghijklmnoprstuvxyz0123456789[]=-`".contains(key) && key.count == 1 }
        if Set(parts) == ["cmd", "shift"] { return ["z", "t", "n", "f", "g", "k", "v", "[", "]"].contains(key) }
        if parts == ["shift"] { return key.count == 1 }
        return key.hasPrefix("f") && key.count > 1 && parts.isEmpty
    }

    /// Return is fine in a search or address field. Elsewhere it may send, run or accept something.
    static func returnOnlySearches(_ app: NSRunningApplication) -> Bool {
        guard !isTerminal(app) else { return false }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.4)
        guard let focus = AX.element(element, kAXFocusedUIElementAttribute), let role = AX.string(focus, kAXRoleAttribute),
              ScreenReader.isField(focus) else { return false }
        // A web form can use a search field for anything, so its name decides.
        if role == "AXSearchField" || AX.string(focus, kAXSubroleAttribute) == "AXSearchField", !isInPage(focus) { return true }
        guard !messaging.contains(app.bundleIdentifier ?? "") else { return false }
        let names = [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue"].compactMap { AX.string(focus, $0)?.lowercased() }
        // A page may have a billing address field, where Return pays.
        let toolbar = browsers.contains(app.bundleIdentifier ?? "") && !isInPage(focus)
        return names.contains { searches($0, toolbar: toolbar) }
    }

    static func searches(_ label: String, toolbar: Bool) -> Bool {
        toolbar ? label.contains("search") || label.contains("address")
                : label.range(of: #"^search\b(?!.*\b(send|pay|buy|order|address|message|ask)\b)"#, options: .regularExpression) != nil
    }

    private static func isInPage(_ element: AXUIElement) -> Bool {
        var current: AXUIElement? = element
        for _ in 0..<40 {
            guard let item = current else { return false }
            if AX.string(item, kAXRoleAttribute) == "AXWebArea" { return true }
            current = AX.element(item, kAXParentAttribute)
        }
        return true
    }

    private func press(_ combo: String) async -> ControllerResult {
        let spoken = combo.replacingOccurrences(of: "+", with: " ").capitalized
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = await FrontApp.shared.activateTarget() else { return failed("Click the app you want to use first.") }
        let name = app.localizedName ?? "this app"
        if !(Self.isHarmless(combo) || (combo == "return" && Self.returnOnlySearches(app))) {
            let sends = combo.hasSuffix("return") && Self.messaging.contains(app.bundleIdentifier ?? "")
            guard await ActionConfirmation.shared.ask(sends ? "Send this message?" : "Press \(spoken)?",
                                                      detail: sends ? "Return sends it in \(name)." : "In \(name). This may send, delete or close something.",
                                                      action: sends ? "Send" : "Press") else {
                return failed(sends ? "Didn’t send it." : "Didn’t press \(spoken).")
            }
            UndoJournal.shared.cannotUndo(sends ? "sending" : "pressing \(spoken)")
        }
        return await keys(combo, done: "Pressed \(spoken)", in: combo == "cmd+v" ? nil : app)
    }

    private static let noPasswords = "This is a password field, so I didn’t type. Enter passwords yourself."

    private func type(_ text: String, into place: String, submits: Bool) async -> ControllerResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard let app = await FrontApp.shared.activateTarget() else { return failed("Click where you want the text first.") }
        if !place.isEmpty {
            guard !place.hasPrefix("password") else { return failed(Self.noPasswords) }
            let activity = UserActivity()
            if let problem = await focusField(place, in: app, activity) { return problem }
            guard !activity.happened, !Task.isCancelled, app.isActive else { return failed("Stopped, because you took over.") }
        }
        if Self.passwordFieldFocused(app) {
            return failed(Self.noPasswords)
        }
        if Self.isTerminal(app) {
            guard case .allowed = SafetyGuard.validate(request: text) else { return failed("Jarvis does not type that command into a terminal.") }
        }
        if Self.isTerminal(app) || text.contains(where: \.isNewline) {
            guard await ActionConfirmation.shared.ask("Type this into \(app.localizedName ?? "the app")?", detail: String(text.prefix(200)), action: "Type"),
                  await FrontApp.shared.activateTarget() == app else { return failed("Didn’t type it.") }
        }
        // A long text usually goes on after the speaker takes a breath.
        if place.isEmpty, LiveAgent.shared.isEnabled, !Self.isTerminal(app), !text.contains(where: \.isNewline), LiveEndpoint.words(text).count >= 10, LiveTyping.canType(in: app) {
            // Trying again here could type it twice, or into another app.
            return await LiveTyping.shared.start(text, mode: .following)
        }
        let caret = UndoJournal.caret(in: app)
        let outcome = await DictationInsertion.insert(text)
        if outcome == .confirmed { UndoJournal.shared.typed(text, at: caret) }
        // Only a search field gets Return, because elsewhere it may send or pay.
        if submits, outcome == .confirmed, FrontApp.shared.target == app, Self.returnOnlySearches(app) {
            UndoJournal.shared.submitted()
            return await keys("return", done: "Searched for ‘\(text.prefix(60))’", in: app)
        }
        return outcome == .confirmed ? done("Typed it in \(app.localizedName ?? "the front app").", verified: true) : failed(outcome.notice)
    }

    /// Puts words at the caret of the app in front, for dictation that goes on.
    func insert(_ text: String, in app: NSRunningApplication) async -> ControllerResult {
        guard app.isActive, !Self.isTerminal(app), !Self.passwordFieldFocused(app) else { return failed(Self.noPasswords) }
        let caret = UndoJournal.caret(in: app)
        let outcome = await DictationInsertion.insert(text)
        if outcome == .confirmed { UndoJournal.shared.typed(text, at: caret) }
        return outcome == .confirmed ? done("Typed it in \(app.localizedName ?? "the front app").", verified: true) : failed(outcome.notice)
    }

    static func passwordFieldFocused(_ app: NSRunningApplication) -> Bool {
        if IsSecureEventInputEnabled() { return true }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.5)
        return AX.element(element, kAXFocusedUIElementAttribute).flatMap { AX.string($0, kAXSubroleAttribute) } == "AXSecureTextField"
    }

    private enum Pane { case found(NSRunningApplication, AXUIElement, CGRect, [Double]), missing(ControllerResult) }

    /// The app, window and part of it that a scroll is for.
    private func pane(_ place: String) async -> Pane {
        guard AXIsProcessTrusted() else { return .missing(.needsAccessibility) }
        let side = place.lowercased().replacingOccurrences(of: " ", with: "")
        let places = side.contains("sidebar") || side.contains("left") ? [0.09, 0.18] : side.contains("right") ? [0.91, 0.8] : [0.5, 0.75, 0.25]
        if !place.isEmpty, places.count == 3, let named = FrontApp.running(named: place), named != FrontApp.shared.target {
            named.activate()
            for _ in 0..<30 where FrontApp.shared.target != named { try? await Task.sleep(for: .milliseconds(20)) }
        }
        guard let app = FrontApp.shared.target else { return .missing(failed("Open something to scroll first.")) }
        let element = AXUIElementCreateApplication(app.processIdentifier), name = app.localizedName ?? "This app"
        AXUIElementSetMessagingTimeout(element, 0.5)
        guard let window = AX.element(element, kAXFocusedWindowAttribute) ?? AX.element(element, kAXMainWindowAttribute),
              let frame = AX.frame(window) else { return .missing(failed("\(name) has no window to scroll.")) }
        return .found(app, window, frame, places)
    }

    /// Goes on until "stop", in the last direction unless one was named.
    private func keepScrolling(_ command: DesktopCommand) async -> ControllerResult {
        if !command.target.isEmpty { lastScroll = command.target == "up" ? .scrollUp : .scrollDown }
        else if lastScroll != .scrollUp { lastScroll = .scrollDown }
        switch await pane(command.place) {
        case .missing(let problem): return problem
        case .found(let app, let window, let frame, let places):
            guard !Task.isCancelled else { return failed("Stopped.") }
            return AutoScroller.shared.start(app, window: window, frame: frame, places: places, isDown: lastScroll == .scrollDown, level: command.value)
        }
    }

    private func scroll(_ op: DesktopOp, amount: Int, place: String) async -> ControllerResult {
        let app: NSRunningApplication, frame: CGRect, places: [Double]
        switch await pane(place) {
        case .missing(let problem): return problem
        case .found(let found, _, let box, let shares): (app, frame, places) = (found, box, shares)
        }
        let name = app.localizedName ?? "This app"
        // "A little" is a quarter of the window, a plain "scroll" most of it.
        let share = CGFloat(max(1, amount)) * 0.24
        let down = op == .scrollDown ? share : op == .scrollUp ? -share : 0
        let right = op == .scrollRight ? share : op == .scrollLeft ? -share : 0
        func back() {
            UndoJournal.shared.record("scrolling", minor: true) {
                let outcome = await PageScroller.scroll(app, frame: frame, down: -down * frame.height, right: -right * frame.width, places: places)
                return outcome == .moved || outcome == .unknown
            }
        }
        switch await PageScroller.scroll(app, frame: frame, down: down * frame.height, right: right * frame.width, places: places) {
        case .moved: back(); return done("\(op.title) in \(name).", verified: true)
        case .unknown: back(); return .unchecked("\(op.title) in \(name).")
        case .stopped: return failed("Stopped, because you took over.")
        case .still: return failed("\(name) didn’t scroll. It may already be at the end.")
        }
    }

    static let browsers: Set<String> = ["com.google.Chrome", "com.brave.Browser", "com.apple.Safari", "org.mozilla.firefox",
                                                "com.microsoft.edgemac", "company.thebrowser.Browser"]

    /// Puts the caret in a field such as "search" or "message". Returns what went wrong, if anything.
    private func focusField(_ place: String, in app: NSRunningApplication, _ activity: UserActivity) async -> ControllerResult? {
        let browser = Self.browsers.contains(app.bundleIdentifier ?? "")
        let parts = place.split(separator: " ", maxSplits: 1).map(String.init)
        let place = parts.first ?? "", corner = parts.count > 1 ? parts[1] : ""
        let root = AXUIElementCreateApplication(app.processIdentifier)
        let window = (AX.element(root, kAXFocusedWindowAttribute) ?? AX.element(root, kAXMainWindowAttribute)).flatMap(AX.frame) ?? .zero
        if browser, ["address", "url"].contains(place) { return await focusAddress(app) }
        let fresh = AX.wake(app.processIdentifier)
        var fields: [ScreenElement] = []
        for attempt in 0..<(fresh ? 8 : 2) {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(300)) }
            guard !Task.isCancelled, !activity.happened, app.isActive else { return failed("Stopped, because you took over.") }
            let all = await ScreenReader.elements(pid: app.processIdentifier)
            fields = all.filter { ScreenReader.isField($0.role) }
            // Some apps show a button that opens the search field.
            if attempt > 0, place == "search", fields.allSatisfy({ !$0.label.lowercased().contains("search") }),
               let button = all.first(where: { $0.role == "AXButton" && $0.label.lowercased().hasPrefix("search") && Self.sits($0.frame, corner, in: window) }) {
                guard await JarvisCursor.shared.glide(to: CGPoint(x: button.frame.midX, y: button.frame.midY), activity: activity) else { break }
                let before = AX.element(root, kAXFocusedUIElementAttribute)
                AXUIElementPerformAction(button.element, kAXPressAction as CFString)
                for _ in 0..<30 {
                    if let focus = AX.element(root, kAXFocusedUIElementAttribute), ScreenReader.isField(focus), before.map({ !CFEqual($0, focus) }) ?? true { return nil }
                    try? await Task.sleep(for: .milliseconds(30))
                }
            }
            if let field = Self.field(place, corner, window: window, in: fields).map({ fields[$0] }) {
                guard await JarvisCursor.shared.glide(to: CGPoint(x: field.frame.midX, y: field.frame.midY), activity: activity) else {
                    return failed("Stopped, because you took over.")
                }
                JarvisCursor.shared.press()
                JarvisCursor.shared.fade()
                AXUIElementSetAttributeValue(field.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                let element = AXUIElementCreateApplication(app.processIdentifier)
                for wait in 0..<50 {
                    if let focus = AX.element(element, kAXFocusedUIElementAttribute), ScreenReader.isSame(focus, as: field.element) { ScreenReader.selectSearch(focus); return nil }
                    guard !activity.happened, app.isActive else { return failed("Stopped, because you took over.") }
                    // Some fields only listen to a real click.
                    if wait == 12 { _ = await PageScroller.click(app, at: CGPoint(x: field.frame.midX, y: field.frame.midY), in: window) }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                return failed("The \(place) field didn’t accept the click.")
            }
        }
        guard !activity.happened, app.isActive else { return failed("Stopped, because you took over.") }
        // A new tab has no search box of its own.
        if browser, place == "search", corner.isEmpty { return await focusAddress(app) }
        return failed("I can’t find a \(place) field in \(app.localizedName ?? "this app").")
    }

    private func focusAddress(_ app: NSRunningApplication) async -> ControllerResult? {
        let result = await keys("cmd+l", done: "Opened the address bar", in: app)
        try? await Task.sleep(for: .milliseconds(120))
        return result.success ? nil : result
    }

    /// Whether something lies in the named part of the window.
    static func sits(_ frame: CGRect, _ corner: String, in window: CGRect) -> Bool {
        guard !corner.isEmpty, window.width > 0, window.height > 0 else { return true }
        let x = (frame.midX - window.minX) / window.width, y = (frame.midY - window.minY) / window.height
        return (!corner.contains("left") || x < 0.5) && (!corner.contains("right") || x > 0.5)
            && (!corner.contains("top") || y < 0.5) && (!corner.contains("bottom") || y > 0.5)
            && (corner != "center" || (0.2...0.8).contains(x) && (0.2...0.8).contains(y))
    }

    static func field(_ place: String, _ corner: String, window: CGRect, in fields: [ScreenElement]) -> Int? {
        let near = fields.indices.filter { sits(fields[$0].frame, corner, in: window) }
        return field(place, in: near.map { (fields[$0].label, fields[$0].role, fields[$0].role) }).map { near[$0] }
    }

    static func field(_ place: String, in fields: [(label: String, subrole: String, role: String)]) -> Int? {
        let named = fields.indices.filter { index in
            let label = fields[index].label.lowercased()
            // The address bar calls itself a search bar too.
            if place == "search" { return !label.contains("address") && (fields[index].subrole == "AXSearchField" || label.contains("search") || label.hasPrefix("ask ")) }
            return label.contains(place)
        }
        if let first = named.first { return first }
        guard place != "search" else { return nil }
        let pages = fields.indices.filter { !fields[$0].label.lowercased().contains("address") }
        if ["message", "chat", "comment", "text"].contains(place) { return pages.last { fields[$0].role == "AXTextArea" } ?? (pages.count == 1 && !fields[pages[0]].label.lowercased().contains("search") ? pages[0] : nil) }
        // Any other name has to be on the field itself.
        return place == "input" && pages.count == 1 ? pages[0] : nil
    }

    // MARK: - Apps

    private func apps(_ command: DesktopCommand) async -> ControllerResult {
        let own = ProcessInfo.processInfo.processIdentifier
        let open = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier != own }
        switch command.op {
        case .runningApps:
            let names = open.compactMap(\.localizedName).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            return done(names.isEmpty ? "No other apps are open." : "\(names.count) open: \(names.joined(separator: ", ")).", verified: true)
        case .hideOthers:
            guard let front = FrontApp.shared.target else { return failed("No app is in front.") }
            let hidden = open.filter { $0.processIdentifier != front.processIdentifier && !$0.isHidden }
            hidden.forEach { $0.hide() }
            UndoJournal.shared.record("hiding apps") { hidden.forEach { $0.unhide() }; return await UndoJournal.bringForward(front) }
            return done("Hid everything except \(front.localizedName ?? "the front app").")
        case .hide:
            guard let app = command.target.isEmpty ? FrontApp.shared.target : FrontApp.running(named: command.target) else {
                return failed("\(command.target) isn’t open.")
            }
            let name = app.localizedName ?? command.target
            app.hide()
            UndoJournal.shared.record("hiding \(name)") { app.unhide(); return await UndoJournal.bringForward(app) }
            for _ in 0..<20 {
                if app.isHidden { return done("Hid \(app.localizedName ?? command.target).", verified: true) }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return failed("\(app.localizedName ?? command.target) didn’t hide.")
        case .forceQuit:
            guard let app = FrontApp.running(named: command.target) else { return failed("\(command.target) isn’t open.") }
            let name = app.localizedName ?? command.target
            guard await ActionConfirmation.shared.ask("Force quit \(name)?", detail: "Unsaved changes will be lost.", action: "Force Quit") else {
                return failed("Left \(name) open.")
            }
            app.forceTerminate()
            UndoJournal.shared.cannotUndo("force quitting \(name)")
            for _ in 0..<40 {
                if app.isTerminated { return done("Force quit \(name).", verified: true) }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return failed("\(name) didn’t quit.")
        default:
            let closing = open.filter { $0.bundleIdentifier != "com.apple.finder" }
            guard !closing.isEmpty else { return done("No apps to quit.", verified: true) }
            guard await ActionConfirmation.shared.ask("Quit \(closing.count) apps?", detail: closing.compactMap(\.localizedName).joined(separator: ", "), action: "Quit All") else {
                return failed("Left your apps open.")
            }
            closing.forEach { $0.terminate() }
            UndoJournal.shared.cannotUndo("quitting apps")
            return done("Asked \(closing.count) apps to quit. Any with unsaved work will ask you first.")
        }
    }

    // MARK: - System

    private func system(_ op: DesktopOp) async -> ControllerResult {
        do {
            switch op {
            case .showDesktop: return try await run("/System/Applications/Mission Control.app/Contents/MacOS/Mission Control", ["1"], "Showing the desktop.")
            case .missionControl:
                let count = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0 != .current }.count
                return try await run("/System/Applications/Mission Control.app/Contents/MacOS/Mission Control", [], "\(count) app\(count == 1 ? " is" : "s are") open.")
            case .lock:
                typealias Lock = @convention(c) () -> Int32
                if let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
                   let symbol = dlsym(handle, "SACLockScreenImmediate"), unsafeBitCast(symbol, to: Lock.self)() == 0 { return done("Locked.") }
                return await keys("cmd+ctrl+q", done: "Locked the screen")
            case .sleep: return try await run("/usr/bin/pmset", ["sleepnow"], "Going to sleep.")
            case .displaySleep: return try await run("/usr/bin/pmset", ["displaysleepnow"], "Turned off the display.")
            case .darkOn, .darkOff, .darkToggle:
                let value = op == .darkOn ? "true" : op == .darkOff ? "false" : "not dark mode"
                let answer = try await MacScript.run("tell application \"System Events\" to tell appearance preferences\nset earlier to dark mode\nset dark mode to \(value)\nreturn (earlier as text) & \",\" & (dark mode as text)\nend tell").components(separatedBy: ",")
                let before = answer.first ?? "", dark = answer.last ?? ""
                if before != dark, ["true", "false"].contains(before) {
                    UndoJournal.shared.record("changing dark mode") {
                        (try? await MacScript.run("tell application \"System Events\" to tell appearance preferences to set dark mode to \(before)")) != nil
                    }
                }
                return done(dark == "true" ? "Dark mode is on." : "Dark mode is off.", verified: true)
            case .wifiOn, .wifiOff:
                guard let wifi = CWWiFiClient.shared().interface() else { return failed("This Mac has no Wi-Fi.") }
                let on = op == .wifiOn
                if wifi.powerOn() != on {
                    try wifi.setPower(on)
                    UndoJournal.shared.record("turning \(on ? "on" : "off") Wi-Fi") {
                        try? wifi.setPower(!on)
                        return await UndoJournal.wait(3) { wifi.powerOn() != on }
                    }
                }
                for _ in 0..<20 where wifi.powerOn() != on { try? await Task.sleep(for: .milliseconds(100)) }
                return wifi.powerOn() == on ? done("Wi-Fi is \(on ? "on" : "off").", verified: true) : failed("macOS didn’t change Wi-Fi.")
            case .bluetoothOn, .bluetoothOff:
                let on = op == .bluetoothOn, result = await bluetooth(on)
                if result.success, !result.message.contains("already") {
                    UndoJournal.shared.record("turning \(on ? "on" : "off") Bluetooth") { await self.bluetooth(!on).success }
                }
                return result
            case .focus:
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Focus-Settings.extension")!)
                return failed("macOS doesn’t let apps switch Focus, so I opened its settings.")
            case .emptyTrash:
                let count = Int(try await MacScript.run("tell application \"Finder\" to return count items of trash")) ?? 0
                guard count > 0 else { return done("The Trash is already empty.", verified: true) }
                guard await ActionConfirmation.shared.ask("Empty the Trash?", detail: "\(count) item\(count == 1 ? "" : "s") will be deleted for good.", action: "Empty Trash") else {
                    return failed("Kept everything in the Trash.")
                }
                try await MacScript.run("with timeout of 60 seconds\ntell application \"Finder\" to empty trash without warns before emptying\nend timeout", timeout: 65)
                UndoJournal.shared.cannotUndo("emptying the Trash")
                return done("Emptied the Trash.", verified: true)
            case .restart, .shutdown, .logout:
                guard await ActionConfirmation.shared.ask("\(op.title)?", detail: "Apps with unsaved work will ask you to save.", action: op == .restart ? "Restart" : op == .shutdown ? "Shut Down" : "Log Out") else {
                    return failed("Cancelled.")
                }
                let verb = op == .restart ? "restart" : op == .shutdown ? "shut down" : "log out"
                try await MacScript.run("tell application \"System Events\" to \(verb)")
                return done("\(op.title).")
            case .eject: return eject()
            case .screenRecording:
                guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.screenshot.launcher") else { return failed("The Screenshot app isn’t available.") }
                NSWorkspace.shared.open(url)
                return done("Opened the recording controls. Press Record when you’re ready.")
            default: return failed("Jarvis can’t do that yet.")
            }
        } catch { return failed(error.localizedDescription) }
    }

    private func run(_ path: String, _ arguments: [String], _ message: String) async throws -> ControllerResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let output = try await process.runCapturingOutputAsync(timeout: 10)
        return output.status == 0 ? done(message) : failed(output.stderr.isEmpty ? "macOS didn’t complete that." : output.stderr)
    }

    private func bluetooth(_ on: Bool) async -> ControllerResult {
        typealias Get = @convention(c) () -> Int32
        typealias Set = @convention(c) (Int32) -> Void
        guard let handle = dlopen("/System/Library/Frameworks/IOBluetooth.framework/IOBluetooth", RTLD_LAZY),
              let get = dlsym(handle, "IOBluetoothPreferenceGetControllerPowerState"),
              let set = dlsym(handle, "IOBluetoothPreferenceSetControllerPowerState") else {
            _ = SystemSettingsPane.bluetooth.open()
            return failed("This macOS version doesn’t let apps switch Bluetooth, so I opened its settings.")
        }
        let state = unsafeBitCast(get, to: Get.self)
        if (state() == 1) == on { return done("Bluetooth is already \(on ? "on" : "off").", verified: true) }
        if !on {
            guard await ActionConfirmation.shared.ask("Turn off Bluetooth?", detail: "A wireless keyboard, mouse or headphones will disconnect.", action: "Turn Off") else {
                return failed("Left Bluetooth on.")
            }
        }
        unsafeBitCast(set, to: Set.self)(on ? 1 : 0)
        for _ in 0..<30 where (state() == 1) != on { try? await Task.sleep(for: .milliseconds(100)) }
        return (state() == 1) == on ? done("Bluetooth is \(on ? "on" : "off").", verified: true) : failed("macOS didn’t change Bluetooth.")
    }

    private func eject() -> ControllerResult {
        let keys: [URLResourceKey] = [.volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsInternalKey, .volumeIsLocalKey, .volumeNameKey]
        let drives = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []).filter {
            guard $0.path != "/", let value = try? $0.resourceValues(forKeys: Swift.Set(keys)), value.volumeIsLocal == true else { return false }
            return value.volumeIsInternal != true || value.volumeIsEjectable == true || value.volumeIsRemovable == true
        }
        guard !drives.isEmpty else { return failed("No external drive is connected.") }
        var problems: [String] = []
        for drive in drives {
            // A drive with several volumes leaves with the first one.
            guard FileManager.default.fileExists(atPath: drive.path) else { continue }
            do { try NSWorkspace.shared.unmountAndEjectDevice(at: drive) }
            catch { problems.append("\(drive.lastPathComponent): \(error.localizedDescription)") }
        }
        return problems.isEmpty ? done("Ejected \(drives.map(\.lastPathComponent).joined(separator: ", ")). It’s safe to unplug.", verified: true)
            : failed(problems.joined(separator: "\n"))
    }

    private func screenshot(_ op: DesktopOp, saves: Bool) async -> ControllerResult {
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            return failed("Allow Jarvis in System Settings → Privacy & Security → Screen Recording, then try again.")
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let chosen = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        let folder = chosen.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } ?? home.appendingPathComponent("Desktop")
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let file = folder.appendingPathComponent("Screenshot \(format.string(from: Date())).png")
        var arguments = ["-x"]
        if op == .screenshotSelection { arguments = ["-i"] }
        if op == .screenshotWindow {
            guard let app = FrontApp.shared.target, let id = Self.frontWindow(app.processIdentifier) else { return failed("No window is open to capture.") }
            arguments += ["-o", "-l\(id)"]
            // Marks are windows of their own, so the place on screen is captured instead.
            if !ScreenMarks.shared.isEmpty, let window = AX.element(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute).flatMap(AX.frame) {
                arguments = ["-x", "-R\(Int(window.minX)),\(Int(window.minY)),\(Int(window.width)),\(Int(window.height))"]
            }
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = arguments + (saves ? [file.path] : ["-c"])
        let clipboard = NSPasteboard.general.changeCount
        AgentBadge.shared.isHidden = true
        defer { AgentBadge.shared.isHidden = false }
        try? await Task.sleep(for: .milliseconds(60))
        do {
            _ = try await process.runCapturingOutputAsync(timeout: op == .screenshotSelection ? 60 : 10)
            if !saves {
                guard NSPasteboard.general.changeCount != clipboard, NSPasteboard.general.canReadObject(forClasses: [NSImage.self]) else { return failed("No screenshot was taken.") }
                UndoJournal.shared.cannotUndo("copying a screenshot")
                return done("Copied the screenshot. Paste it anywhere.", verified: true)
            }
            guard FileManager.default.fileExists(atPath: file.path) else { return failed("No screenshot was taken.") }
            UndoJournal.shared.created(file)
            return done("Saved ‘\(file.lastPathComponent)’ to \(folder.lastPathComponent).", verified: true)
        } catch { return failed(error.localizedDescription) }
    }

    private static func frontWindow(_ pid: pid_t) -> Int? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.first { $0[kCGWindowOwnerPID as String] as? pid_t == pid && $0[kCGWindowLayer as String] as? Int == 0 }?[kCGWindowNumber as String] as? Int
    }

    // MARK: - Facts

    private func info(_ op: DesktopOp) -> ControllerResult {
        switch op {
        case .storage:
            let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
            guard let free = values?.volumeAvailableCapacityForImportantUsage, let total = values?.volumeTotalCapacity else { return failed("I couldn’t read the disk.") }
            let format = { (bytes: Int64) in ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
            return done("\(format(free)) free of \(format(Int64(total))).", verified: true)
        case .memory:
            guard let (used, total) = Self.memory() else { return failed("I couldn’t read the memory.") }
            let format = { (bytes: UInt64) in ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory) }
            return done("\(format(total - min(used, total))) of memory free. \(format(used)) of \(format(total)) in use.", verified: true)
        default:
            guard let address = Self.ipAddress() else { return failed("This Mac isn’t connected to a network.") }
            return done("Your local IP address is \(address).", verified: true)
        }
    }

    /// App, wired and compressed memory, the same parts Activity Monitor counts as used.
    nonisolated static func memory() -> (used: UInt64, total: UInt64)? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let status = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        guard status == KERN_SUCCESS else { return nil }
        let app = UInt64(stats.internal_page_count) - min(UInt64(stats.purgeable_count), UInt64(stats.internal_page_count))
        let pages = app + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)
        return (pages * UInt64(getpagesize()), ProcessInfo.processInfo.physicalMemory)
    }

    nonisolated static func ipAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var found: [(name: String, address: String)] = []
        for item in sequence(first: list, next: { $0?.pointee.ifa_next }).compactMap({ $0 }) {
            guard let address = item.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  item.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0, item.pointee.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                found.append((String(cString: item.pointee.ifa_name), String(cString: host)))
            }
        }
        // Prefer a real network port over a VPN or virtual machine.
        return (found.first { $0.name.hasPrefix("en") } ?? found.first)?.address
    }

    /// Name and state of Wi-Fi. macOS hides the network name without Location access.
    nonisolated static func wifiStatus() -> ControllerResult {
        guard let wifi = CWWiFiClient.shared().interface() else { return ControllerResult(message: "This Mac has no Wi-Fi.", success: false) }
        guard wifi.powerOn() else { return ControllerResult(message: "Wi-Fi is off.", success: true, verification: .verified) }
        if let name = wifi.ssid() { return ControllerResult(message: "Connected to \(name).", success: true, verification: .verified) }
        let connected = wifi.wlanChannel() != nil && wifi.transmitRate() > 0
        return ControllerResult(message: connected ? "Wi-Fi is on and connected." : "Wi-Fi is on, but not connected.", success: true, verification: .verified)
    }

    /// Reads `system_profiler SPBluetoothDataType -json`.
    nonisolated static func bluetoothStatus(_ json: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let report = (root["SPBluetoothDataType"] as? [[String: Any]])?.first else { return nil }
        let state = (report["controller_properties"] as? [String: Any])?["controller_state"] as? String
        if state == "attrib_off" { return "Bluetooth is off." }
        let names = (report["device_connected"] as? [[String: Any]] ?? []).flatMap(\.keys).sorted()
        return names.isEmpty ? "Bluetooth is on. Nothing is connected." : "Connected: \(names.joined(separator: ", "))."
    }

    /// Reads `pmset -g batt`.
    nonisolated static func batteryStatus(_ output: String) -> String {
        guard let percent = output.firstMatch(of: #/(\d{1,3})%/#) else { return "This Mac runs on power from the wall. It has no battery." }
        let remaining = output.firstMatch(of: #/(\d+:\d\d) remaining/#).map { $0.1 }
        let state = output.contains("discharging") ? "on battery" : output.contains("charged") ? "fully charged" : output.contains("charging") ? "charging" : "plugged in"
        let time = remaining.map { $0 == "0:00" ? "" : ", \($0) left" } ?? ""
        return "Battery is at \(percent.1)%, \(state)\(time)."
    }

    // MARK: - Timers

    private func setTimer(_ seconds: Int) -> ControllerResult {
        guard (1...86_400).contains(seconds) else { return failed("Choose a time of up to 24 hours.") }
        let id = UUID()
        let length = Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
        timers[id] = Task { [weak self] in
            // A wall-clock deadline also counts time while the Mac sleeps.
            let end = Date().addingTimeInterval(Double(seconds))
            while Date() < end {
                do { try await Task.sleep(for: .seconds(min(1, max(0.01, end.timeIntervalSinceNow)))) } catch { return }
            }
            guard let self else { return }
            self.timers[id] = nil
            FloatPanel.show(text: "Time’s up", icon: "clock", duration: 20, title: "Timer", meta: length)
            if self.speaks { ResponseEngine.shared.respond(to: "Your \(length) timer is done.", speak: true) }
            for _ in 0..<4 {
                NSSound(named: "Glass")?.play()
                try? await Task.sleep(for: .seconds(1.2))
            }
        }
        return done("Timer set for \(length). Keep Jarvis open.", verified: true)
    }
}

extension PageMedia {
    static var browserIsInFront: Bool {
        FrontApp.shared.target?.bundleIdentifier.flatMap(PageMediaBrowser.init(rawValue:)) != nil
    }
}
