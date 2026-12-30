import AppKit
import Carbon.HIToolbox
import XCTest
@testable import JarvisMacOS

@MainActor
final class UndoAndScreenTests: XCTestCase {
    func testUndoTakesBackTheLastRequestInReverse() async throws {
        let journal = UndoJournal()
        var log: [String] = []
        journal.begin()
        XCTAssertFalse(journal.offersUndo)
        journal.record("moving Notes") { log.append("move"); return true }
        journal.record("scrolling", minor: true) { log.append("scroll"); return true }
        journal.record("opening a tab") { log.append("tab"); return true }
        XCTAssertTrue(journal.offersUndo)
        // A question changes nothing, so the change before it can still be undone.
        journal.begin()
        XCTAssertFalse(journal.offersUndo)
        let result = await journal.undo(spoken: false)
        XCTAssertEqual(log, ["tab", "move"], "Newest first, without the scrolling")
        XCTAssertEqual(result?.success, true)
        XCTAssertTrue(result?.message.hasPrefix("Undid opening a tab") ?? false, result?.message ?? "")
        let empty = await journal.undo(spoken: false)
        XCTAssertNil(empty)
    }

    func testUndoIsHonestAboutWhatStays() async {
        let journal = UndoJournal()
        journal.begin()
        journal.record("typing", typing: true) { XCTFail("Already submitted"); return true }
        journal.submitted()
        journal.cannotUndo("sending")
        let sent = await journal.undo(spoken: false)
        XCTAssertEqual(sent?.message, "I can’t undo sending.")
        XCTAssertEqual(sent?.success, false)
        journal.begin()
        journal.record("scrolling", minor: true) { true }
        XCTAssertFalse(journal.offersUndo, "Scrolling needs no button")
        let scrolled = await journal.undo(spoken: false)
        XCTAssertEqual(scrolled?.message, "Undid scrolling.")
    }

    func testUndoingFilesNeverOverwritesAnything() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = dir.appendingPathComponent("old.txt"), new = dir.appendingPathComponent("new.txt")
        try Data("a".utf8).write(to: new)
        let journal = UndoJournal()
        journal.moved([(new, old)], "renaming")
        let first = await journal.undo(spoken: false)
        XCTAssertEqual(first?.success, true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
        try Data("b".utf8).write(to: new)
        journal.moved([(new, old)], "renaming")
        let second = await journal.undo(spoken: false)
        XCTAssertEqual(second?.success, false)
        XCTAssertEqual(try String(contentsOf: old, encoding: .utf8), "a")
        journal.created(new)
        let third = await journal.undo(spoken: false)
        XCTAssertEqual(third?.success, false, "Something was written in it")
        XCTAssertTrue(FileManager.default.fileExists(atPath: new.path))
    }

    func testTypedWordsAreFoundByWhatChanged() {
        func change(_ before: String, _ after: String, _ typed: String, _ end: Int) -> String? {
            UndoJournal.difference(before, after, typed: typed, end: end).map { "\($0.start):\($0.replaced)" }
        }
        XCTAssertEqual(change("Gmail", "designs", "designs", 7), "0:Gmail")
        XCTAssertEqual(change("Dear Sam", "Dear hello Sam", "hello ", 11), "5:")
        XCTAssertEqual(change("one two three", "one 2 three", "2", 5), "4:two")
        XCTAssertNil(change("unchanged", "unchanged", "changed", 9))
        XCTAssertNil(change("one", "something else", "2", 5))
        XCTAssertNil(change("short", "a much longer text x", "x", 20))
    }

    func testWordsWhileScrolling() {
        let cases: [(String, AutoScroller.Order?)] = [
            ("Stop.", .stop), ("Jarvis, stop", .stop), ("stop scrolling", .stop), ("faster", .faster), ("a bit faster", .faster), ("scroll faster", .faster),
            ("slow down", .slower), ("too fast", .slower), ("go a little slower", .slower), ("scroll up", .up), ("go back up", .up), ("down", .down),
            ("stop the music", nil), ("open Safari", nil), ("scroll down a lot", nil), ("what's up", nil)]
        for (text, order) in cases { XCTAssertEqual(AutoScroller.order(text), order, text) }
        XCTAssertFalse(AutoScroller.shared.obey("faster"), "Nothing is scrolling")
    }

    func testOneClickOfALongerRequestIsNotTheOther() {
        func names(_ spoken: String, _ request: String, _ label: String) -> Bool { ScreenMemory.names(ScreenMemory.words(spoken), in: request, of: label) }
        let request = "click on the profile picture and then YouTube studio"
        XCTAssertFalse(names("YouTube studio", request, "Account menu"))
        XCTAssertTrue(names("YouTube studio", request, "YouTube Studio"))
        XCTAssertTrue(names("profile picture", "click the profile picture", "Account menu"))
    }

    func testAnOpenMenuIsListedOnALongPage() {
        func item(_ label: String, _ pid: pid_t) -> ScreenElement { ScreenElement(element: AXUIElementCreateApplication(pid), label: label, role: "AXLink", frame: CGRect(x: 0, y: 0, width: 9, height: 9)) }
        let page = (1...300).map { item("Video \($0)", pid_t($0)) }, menu = [item("Settings", 501), item("YouTube Studio", 502)]
        let before = Set(page.map { CFHash($0.element) })
        let opened = ControlTools.chosen(page + menu, wanted: [], before: before).map(\.label)
        XCTAssertEqual(opened.count, 160)
        XCTAssertEqual(opened.first, "Video 1")
        XCTAssertEqual(Array(opened.suffix(2)), ["Settings", "YouTube Studio"])
        let named = ControlTools.chosen(page + menu, wanted: ControlTools.wanted("click on YouTube studio"), before: nil).map(\.label)
        XCTAssertEqual(named.last, "YouTube Studio")
        XCTAssertEqual(ControlTools.chosen(menu, wanted: [], before: nil).count, 2)
    }

    /// Controls the screen: a page with more links than the list holds, and a menu that comes last.
    func testClicksInsideAMenuItJustOpened() async throws {
        guard ProcessInfo.processInfo.environment["JARVIS_TEST_MENU"] == "1" else { throw XCTSkip("Takes over the screen") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let page = dir.appendingPathComponent("menu.html")
        try """
        <title>start</title><body><button aria-label="Account menu" onclick="setTimeout(()=>{m.hidden=!m.hidden},250)">o</button>
        <div id=d style="display:flex;flex-wrap:wrap;gap:3px;font-size:9px"></div>
        <div id=m hidden style="position:fixed;top:40px;right:10px;background:#ddd"><a href="#a">Google Account</a><br><a href="#s" onclick="document.title='studio'">YouTube Studio</a></div>
        <script>d.innerHTML=Array.from({length:300},(_,i)=>'<a href="#'+i+'">Link '+i+'</a>').join('')</script>
        """.write(to: page, atomically: true, encoding: .utf8)
        let chrome = Process()
        chrome.executableURL = URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        chrome.arguments = ["--user-data-dir=\(dir.path)/profile", "--no-first-run", "--no-default-browser-check", "--window-size=1000,800", "--app=\(page.absoluteString)"]
        chrome.standardError = FileHandle.nullDevice
        try chrome.run()
        defer { chrome.terminate(); chrome.waitUntilExit(); try? FileManager.default.removeItem(at: dir) }
        try await Task.sleep(for: .seconds(3))
        let app = try XCTUnwrap(NSRunningApplication(processIdentifier: chrome.processIdentifier))
        app.activate()
        try await Task.sleep(for: .seconds(1))
        guard FrontApp.shared.target == app else { throw XCTSkip("Chrome did not come to the front") }
        AX.wake(app.processIdentifier)
        try await Task.sleep(for: .seconds(2.5))
        func title() -> String { AX.element(AXUIElementCreateApplication(app.processIdentifier), kAXMainWindowAttribute).flatMap { AX.string($0, kAXTitleAttribute) } ?? "" }
        let was = LiveControl.shared.isEnabled
        LiveControl.shared.isEnabled = true
        defer { LiveControl.shared.isEnabled = was }

        let tools = ControlTools(enabled: { true }) { _ in ToolReply("ok") }, turn = ControlTools.Turn(takeover: { false }) { _ in }
        tools.bind(turn)
        let first = await tools.readScreen() ?? ""
        XCTAssertFalse(first.contains("YouTube Studio"))
        // The assistant opens the menu and gets a list that shows it.
        let reply = await tools.perform(try XCTUnwrap(AgentStep("@click Account menu")))
        try await Task.sleep(for: .milliseconds(500))
        let start = ContinuousClock.now, second = await tools.readScreen() ?? ""
        print("LIVE list: \(reply.text), \(second.split(separator: "\n").count) lines in \((ContinuousClock.now - start) / .milliseconds(1)) ms")
        XCTAssertTrue(second.contains("YouTube Studio"))
        turn.end()
        _ = await LiveControl.shared.click("account menu", noun: "")
        try await Task.sleep(for: .milliseconds(900))

        // The direct way, exactly as it was spoken.
        if FrontApp.shared.target != app { app.activate(); try await Task.sleep(for: .milliseconds(600)) }
        guard FrontApp.shared.target == app else { throw XCTSkip("Another app came to the front") }
        let plan = RustPipeline.map(corePrepareCommandPlan(raw: "click on the profile picture and then YouTube studio").actions ?? [])
        XCTAssertEqual(plan.count, 2)
        let began = ContinuousClock.now, results = await ActionExecutor().execute(plan: plan, onStepStart: { _ in }, onStepComplete: { print("LIVE step: \($0.message)") })
        print("LIVE both steps: \((ContinuousClock.now - began) / .milliseconds(1)) ms → \(title())")
        XCTAssertTrue(results.allSatisfy(\.success))
        XCTAssertTrue(title().contains("studio"), title())
    }

    /// Controls the screen: a program in Finder's Applications folder.
    func testPointsAtAnAppInFinder() async throws {
        guard let name = ProcessInfo.processInfo.environment["JARVIS_TEST_POINT"] else { throw XCTSkip("Takes over the screen") }
        NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications"))
        try await Task.sleep(for: .seconds(2))
        guard FrontApp.shared.target?.bundleIdentifier == "com.apple.finder" else { throw XCTSkip("Finder did not come to the front") }
        let was = LiveControl.shared.isEnabled
        LiveControl.shared.isEnabled = true
        defer { LiveControl.shared.isEnabled = was }
        let plan = RustPipeline.map(corePrepareCommandPlan(raw: "point \(name) to me").actions ?? []), start = ContinuousClock.now
        let results = await ActionExecutor().execute(plan: plan, onStepStart: { _ in }, onStepComplete: { _ in })
        print("LIVE point: \(results.map(\.message)) \((ContinuousClock.now - start) / .milliseconds(1)) ms")
        XCTAssertEqual(results.first?.success, true)
        try await Task.sleep(for: .seconds(1))
    }

    func testMemoryKnowsWhatWasPointedAt() {
        func names(_ spoken: String, _ request: String) -> Bool { ScreenMemory.names(ScreenMemory.words(spoken), in: request) }
        XCTAssertTrue(names("the search bar", "can you point where the search bar is"))
        XCTAssertTrue(names("settings button", "where is the settings button"))
        XCTAssertFalse(names("send button", "where is the settings button"))
        XCTAssertFalse(names("first thread", "open the first thread"), "Another one may be first now")
        XCTAssertFalse(names("button", "where is the settings button"))
        for text in ["it", "that", "that one", "the one you marked", "it again", "what you circled"] { XCTAssertTrue(ScreenMemory.isPronoun(text), text) }
        for text in ["italic", "the search bar", "this message", "item"] { XCTAssertFalse(ScreenMemory.isPronoun(text), text) }
    }

    func testEntriesAreCountedAsAPersonSeesThem() {
        func link(_ label: String, _ x: CGFloat, _ y: CGFloat, _ height: CGFloat = 22, entry: Bool = true) -> ScreenElement {
            ScreenElement(element: AXUIElementCreateSystemWide(), label: label, role: "AXLink", frame: CGRect(x: x, y: y, width: 300, height: height), isEntry: entry)
        }
        let window = CGRect(x: 0, y: 0, width: 1900, height: 1000)
        let items = [link("Five", 850, 920), link("Channel", 300, 545, entry: false), link("Two", 850, 512, 44), link("Three", 1400, 514),
                     link("One", 310, 514), link("Four", 310, 921), link("Home", 20, 90, entry: false)]
        let sorted = ControlTools.Screen.sorted(items, in: window)
        XCTAssertEqual(sorted.map(\.label), ["Home", "One", "Two", "Three", "Channel", "Four", "Five"])
        var screen = ControlTools.Screen()
        let list = screen.replace(pid: 1, elements: sorted, scale: WindowScale(frame: window))
        XCTAssertTrue(list.contains("LEFT SIDE:\n#1 Link: Home"), list)
        XCTAssertTrue(list.split(separator: "\n").contains { $0.contains("Five") && $0.hasSuffix("[entry 5]") }, list)
        XCTAssertFalse(list.split(separator: "\n").contains { $0.contains("Channel") && $0.contains("entry") }, list)
    }

    func testQuestionsAboutThePageAreNotAboutFiles() {
        XCTAssertTrue(ActionPlanner.isAboutScreen("how many videos can you see in this website", inBrowser: false))
        XCTAssertTrue(ActionPlanner.isAboutScreen("how many videos are there", inBrowser: true))
        XCTAssertFalse(ActionPlanner.isAboutScreen("how many videos are there", inBrowser: false))
        XCTAssertFalse(ActionPlanner.isAboutScreen("how many files are in downloads", inBrowser: true))
        XCTAssertTrue(ActionPlanner.needsSight([.openApp("the first thread")], pointing: false))
        XCTAssertFalse(ActionPlanner.needsSight([.openApp("Notes")], pointing: false))
    }

    func testClipboardIsDescribedWithoutItsWords() {
        let board = NSPasteboard(name: NSPasteboard.Name(UUID().uuidString))
        defer { board.releaseGlobally() }
        board.clearContents()
        XCTAssertEqual(ControlTools.clipboard(board), "empty")
        board.setString("one\ntwo", forType: .string)
        XCTAssertEqual(ControlTools.clipboard(board), "text, 7 characters, 2 lines")
        board.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        XCTAssertEqual(ControlTools.clipboard(board), "something private")
    }

    /// The dictation shortcuts once swallowed Tab before the question saw it.
    func testTabAnswersAQuestionBesideTheDictationShortcuts() async throws {
        guard ProcessInfo.processInfo.environment["JARVIS_TEST_KEYS"] == "1" else { throw XCTSkip("Shows a question on screen") }
        registerDictationHotkey()
        defer { unregisterDictationHotkey() }
        for (id, expected) in [(UInt32(1), true), (2, false)] {
            let answer = Task { await ActionConfirmation.shared.ask("Test question?", action: "Allow") }
            // The first question also loads its page.
            try await Task.sleep(for: .milliseconds(1500))
            var event: EventRef?, key = EventHotKeyID(signature: ActionConfirmation.signature, id: id)
            CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, 0, &event)
            SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &key)
            XCTAssertEqual(SendEventToEventTarget(event, GetEventDispatcherTarget()), noErr)
            let allowed = await answer.value
            XCTAssertEqual(allowed, expected)
        }
    }

    // MARK: - Pages, panels and typing

    func testTypingOrdersAreNotPartOfTheMessage() {
        for (words, order) in [("Stop typing.", LiveTyping.Order.stop), ("done", .stop), ("that's it", .stop), ("okay send it", .send), ("send the message", .send),
                               ("new line", .newLine), ("scratch that", .takeBack)] { XCTAssertEqual(LiveTyping.order(words), order, words) }
        for words in ["we should stop the project", "send it to Sam tomorrow", "the work is done", "open Safari", "delete that file from the list"] { XCTAssertNil(LiveTyping.order(words), words) }
        XCTAssertEqual(LiveTyping.ending("see you tomorrow stop typing"), "see you tomorrow")
        XCTAssertNil(LiveTyping.ending("stop typing"))
    }

    func testPhrasesJoinIntoOneMessage() {
        let first = LiveTyping.joining("hello sam", after: "", formatted: "Hello Sam.")
        XCTAssertEqual(first.lead + first.text, "Hello Sam")
        XCTAssertTrue(first.owesStop)
        let next = LiveTyping.joining("how are you", after: "Hello Sam", formatted: "Hello Sam. How are you?")
        XCTAssertEqual(next.lead + next.text, ". How are you?")
        // Without the model, or when it changes the words, they are only appended.
        let plain = LiveTyping.joining("and then we left", after: "Hello Sam", formatted: "Hello Sam and we left.")
        XCTAssertEqual(plain.lead + plain.text, " and then we left")
    }

    func testCloseFindsThePanelAndNeverTheApp() {
        let window = CGRect(x: 0, y: 0, width: 1000, height: 800)
        func button(_ label: String, y: CGFloat = 20, inDialog: Bool = false) -> PanelCloser.Button { .init(label: label, role: "AXButton", frame: CGRect(x: 900, y: y, width: 20, height: 20), inDialog: inDialog) }
        func choose(_ buttons: [PanelCloser.Button], _ name: String, dialog: Bool = false) -> Int? { PanelCloser.choose(buttons, for: PanelCloser.keywords(name), in: window, hasDialog: dialog) }
        XCTAssertEqual(choose([button("Search"), button("Close settings")], "setting page"), 1)
        XCTAssertEqual(choose([button("Close"), button("Close", y: 300, inDialog: true)], "", dialog: true), 1)
        XCTAssertEqual(choose([button("Close")], "settings"), 0)
        XCTAssertNil(choose([button("Close tab"), button("Close window"), button("Close thread")], "settings"))
        XCTAssertNil(choose([button("Close", y: 700)], "settings"), "Something lower down has its own close button")
        XCTAssertNil(choose([button("Close")], "settings", dialog: true))
        XCTAssertNil(choose([button("Close and discard changes", inDialog: true)], "settings page", dialog: true), "It loses work")
        XCTAssertEqual(PanelCloser.keywords("the setting speech"), ["setting"])
        XCTAssertTrue(PanelCloser.same("setting", "settings"))
        XCTAssertFalse(PanelCloser.changed(["a", "b", "c", "d", "e", "f", "g", "h", "i", "j"], ["a", "b", "c", "d", "e", "f", "g", "h", "i"]))
    }

    func testUndoNeverMistakesADifferentWindowsTabsForANewTab() {
        let first = AXUIElementCreateApplication(1), second = AXUIElementCreateApplication(2), third = AXUIElementCreateApplication(3)
        let old = UndoJournal.Tabs(all: [first], selected: first)
        XCTAssertEqual(UndoJournal.Tabs(all: [first, second], selected: second).added(to: old), second)
        XCTAssertNil(UndoJournal.Tabs(all: [first, second], selected: first).added(to: old))
        XCTAssertNil(UndoJournal.Tabs(all: [second, third], selected: third).added(to: old))
    }

    func testTabsAreMatchedByName() {
        let titles = ["YouTube Studio", "YouTube", "https – Network error", "New tab", "Inbox - Gmail", "New tab"]
        XCTAssertEqual(BrowserTabs.match(["new tab", "HTTPS", "gmail tab"], in: titles), [3, 2, 4])
        XCTAssertEqual(BrowserTabs.match(["YouTube"], in: titles), [1])
        XCTAssertEqual(BrowserTabs.match(["Maps", "you"], in: titles), [nil, nil])
        XCTAssertEqual(BrowserTabs.plain("New tab - Memory usage - 74.6 MB"), "New tab")
    }

    func testFreeDrawingsStayAndTheOldPointersGo() {
        let marks = ScreenMarks()
        marks.begin("draw a cat")
        marks.draw(Sketch("circle 50 50 20")!)
        marks.draw(.arrow, around: CGRect(x: 100, y: 100, width: 40, height: 20))
        marks.pageMoved()
        XCTAssertEqual(marks.drawings, NSScreen.screens.isEmpty ? [] : ["draw a cat"])
        marks.begin("something else")
        XCTAssertFalse(marks.isPointing)
        XCTAssertEqual(marks.drawings.count, NSScreen.screens.isEmpty ? 0 : 1)
        XCTAssertFalse(marks.clear(named: "pointers"))
        XCTAssertEqual(marks.drawings, NSScreen.screens.isEmpty ? [] : ["draw a cat"])
        marks.clear()
        XCTAssertTrue(marks.isEmpty)
    }

    /// Set JARVIS_TEST_PAGE=1 to try it in a throwaway Chrome window.
    func testMarksTabsAndPanelsInAThrowawayBrowser() async throws {
        guard ProcessInfo.processInfo.environment["JARVIS_TEST_PAGE"] == "1" else { throw XCTSkip("Takes over the screen") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let page = dir.appendingPathComponent("videos.html"), other = dir.appendingPathComponent("other.html"), third = dir.appendingPathComponent("third.html")
        try """
        <title>Videos</title><style>body{margin:0;font:16px sans-serif}header{position:fixed;top:0;left:0;right:0;height:60px;background:#ddd;z-index:9}
        #g{margin:80px 20px;display:grid;grid-template-columns:repeat(3,1fr);gap:16px}.t{height:190px;background:#89a}h3{margin:8px 0 2px;height:44px}
        #s{display:none;position:fixed;inset:60px;background:#fff;border:3px solid #333;z-index:20;padding:20px}</style>
        <header><input id=q placeholder="Message"> <button onclick="s.style.display='block'">Settings</button></header><div id=g></div>
        <div id=s role=dialog aria-label="Settings"><h2>Settings</h2><p>Version and updates</p><p>General appearance</p>
        <button aria-haspopup=listbox onclick="l.style.display='block'">Update track</button><ul id=l role=listbox style="display:none"><li role=option>Stable<li role=option>Nightly</ul></div>
        <script>g.innerHTML=Array.from({length:30},(_,i)=>`<div><a href="#w"><div class=t></div></a><h3><a href="https://www.youtube.com/watch?v=${i+1}" onclick="document.title='opened ${i+1}';return false">Video title number ${i+1}</a></h3><a href="#c">Channel ${i+1}</a></div>`).join('');
        onkeydown=e=>{if(e.key=='Escape'){if(l.style.display=='block')l.style.display='none';else s.style.display='none'}}</script>
        """.write(to: page, atomically: true, encoding: .utf8)
        try "<title>Another page</title><h1>Other</h1>".write(to: other, atomically: true, encoding: .utf8)
        try "<title>Third page</title><h1>Third</h1>".write(to: third, atomically: true, encoding: .utf8)
        let chrome = Process()
        chrome.executableURL = URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        chrome.arguments = ["--user-data-dir=\(dir.path)/profile", "--no-first-run", "--no-default-browser-check", "--window-size=1100,850", page.absoluteString, other.absoluteString, third.absoluteString]
        chrome.standardError = FileHandle.nullDevice
        try chrome.run()
        let control = LiveControl.shared.isEnabled
        _ = LiveControl.shared.setEnabled(true)
        defer { ScreenMarks.shared.clear(); _ = LiveControl.shared.setEnabled(control); chrome.terminate(); chrome.waitUntilExit(); try? FileManager.default.removeItem(at: dir) }
        try await Task.sleep(for: .seconds(3))
        let app = try XCTUnwrap(NSRunningApplication(processIdentifier: chrome.processIdentifier))
        app.activate()
        try await Task.sleep(for: .seconds(1))
        guard FrontApp.shared.target == app else { throw XCTSkip("Chrome did not come to the front") }
        AX.wake(app.processIdentifier)
        try await Task.sleep(for: .seconds(2.5))
        func title() -> String { AX.element(AXUIElementCreateApplication(app.processIdentifier), kAXMainWindowAttribute).flatMap { AX.string($0, kAXTitleAttribute) } ?? "" }
        /// Someone uses the Mac: nothing may land in their app.
        func alone() throws { guard NSWorkspace.shared.frontmostApplication == app else { throw XCTSkip("Another app came to the front") } }
        func press(_ key: String) async throws -> Bool { try alone(); return await KeySender.press(key) }
        func run(_ command: DesktopCommand) async throws -> ControllerResult {
            try alone()
            let start = ContinuousClock.now, result = await DesktopController.shared.perform(command)
            print("LIVE \(command.op.rawValue) \(command.target): \(result.message) \(result.success) \(Int((ContinuousClock.now - start) / .milliseconds(1))) ms → \(title())")
            return result
        }
        func gone(_ why: String) async {
            let start = ContinuousClock.now
            for _ in 0..<30 where !ScreenMarks.shared.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
            print("LIVE marks gone after \(why): \(ScreenMarks.shared.isEmpty) \(Int((ContinuousClock.now - start) / .milliseconds(1))) ms")
            XCTAssertTrue(ScreenMarks.shared.isEmpty, why)
        }
        let entries = await PageEntries.visible("videos", in: app)
        print("LIVE entries:", entries.map { "\($0.item.label) \($0.frame)" })
        XCTAssertGreaterThanOrEqual(entries.count, 6)
        XCTAssertEqual(entries.map(\.item.label), (1...max(1, entries.count)).map { "Video title number \($0)" })
        XCTAssertTrue(entries.allSatisfy { $0.frame.height > 60 }, "The whole card, not only the headline")
        // Numbers stay while nothing moves, and go with the page.
        let numbered = try await run(DesktopCommand(op: .markNumber, target: "videos"))
        XCTAssertTrue(numbered.success)
        try await Task.sleep(for: .seconds(1.2))
        XCTAssertFalse(ScreenMarks.shared.isEmpty, "Nothing moved")
        if let shot = ProcessInfo.processInfo.environment["JARVIS_TEST_SHOT"], let box = AX.element(AXUIElementCreateApplication(app.processIdentifier), kAXMainWindowAttribute).flatMap(AX.frame) {
            let capture = try Process.run(URL(fileURLWithPath: "/usr/sbin/screencapture"), arguments: ["-x", "-R\(Int(box.minX)),\(Int(box.minY)),\(Int(box.width)),\(Int(box.height))", shot])
            capture.waitUntilExit()
        }
        // Someone else moves the page.
        _ = try await press("pagedown")
        await gone("page down")
        try await Task.sleep(for: .milliseconds(500))
        let below = await PageEntries.visible("videos", in: app)
        print("LIVE after scrolling:", below.map(\.item.label))
        _ = try await run(DesktopCommand(op: .markOutline, target: "videos"))
        _ = try await run(DesktopCommand(op: .previousTab))
        await gone("changing tabs")
        _ = try await run(DesktopCommand(op: .nextTab))
        // The page's own shortcut, not Jarvis, changes the tab.
        app.activate()
        try await Task.sleep(for: .milliseconds(500))
        if !title().hasPrefix("Videos") { _ = try await press("cmd+1"); try await Task.sleep(for: .milliseconds(500)) }
        _ = try await run(DesktopCommand(op: .markOutline, target: "videos"))
        XCTAssertFalse(ScreenMarks.shared.isEmpty)
        _ = try await press("cmd+2")
        await gone("cmd+2")
        _ = try await press("cmd+1")
        try await Task.sleep(for: .milliseconds(600))
        _ = try await run(DesktopCommand(op: .scrollUp, value: 20))
        _ = try await run(DesktopCommand(op: .markNumber, target: "videos"))
        let opened = try await run(DesktopCommand(op: .openEntry, target: "video", value: 5))
        XCTAssertTrue(opened.success)
        XCTAssertTrue(title().hasPrefix("opened 5"), title())
        ScreenMarks.shared.clear()
        // The settings dialog closes, with its open menu, and the window stays.
        _ = try await run(DesktopCommand(op: .click, target: "Settings"))
        try await Task.sleep(for: .milliseconds(400))
        _ = try await run(DesktopCommand(op: .click, target: "Update track"))
        try await Task.sleep(for: .milliseconds(400))
        let closed = try await run(DesktopCommand(op: .closePanel, target: "setting page"))
        XCTAssertTrue(closed.success)
        XCTAssertFalse(app.isTerminated)
        let again = try await run(DesktopCommand(op: .closePanel, target: "settings page"))
        XCTAssertFalse(again.success && title().isEmpty)
        // Typing goes on over pauses and ends by itself in another box.
        let list = try await run(DesktopCommand(op: .tabList))
        XCTAssertTrue(list.message.hasPrefix("3 "), list.message)
        AnswerCard.shared.hide()
        let tabs = try await run(DesktopCommand(op: .closeNamedTab, target: "Another|third page"))
        XCTAssertTrue(tabs.success)
        try await Task.sleep(for: .milliseconds(300))
        let left = await UndoJournal.tabs(app).all.count
        XCTAssertEqual(left, 1)
        _ = try await run(DesktopCommand(op: .click, target: "Message"))
        try await Task.sleep(for: .milliseconds(300))
        _ = try await run(DesktopCommand(op: .startTyping, target: "hello Sam"))
        XCTAssertTrue(LiveTyping.shared.take("this is a test message"))
        XCTAssertTrue(LiveTyping.shared.take("open Safari"), "Words are typed, not run")
        XCTAssertTrue(LiveTyping.shared.take("stop typing"))
        for _ in 0..<60 where LiveTyping.shared.mode != nil { try await Task.sleep(for: .milliseconds(100)) }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        let text = AX.element(root, kAXFocusedUIElementAttribute).flatMap { AX.string($0, kAXValueAttribute) } ?? ""
        print("LIVE typed:", text)
        XCTAssertTrue(text.lowercased().contains("hello sam") && text.lowercased().contains("test message") && text.lowercased().contains("open safari"), text)
        _ = try await run(DesktopCommand(op: .center))
    }
}
