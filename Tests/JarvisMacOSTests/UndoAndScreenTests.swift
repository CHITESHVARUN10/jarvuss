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
            try await Task.sleep(for: .milliseconds(700))
            var event: EventRef?, key = EventHotKeyID(signature: ActionConfirmation.signature, id: id)
            CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, 0, &event)
            SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &key)
            XCTAssertEqual(SendEventToEventTarget(event, GetEventDispatcherTarget()), noErr)
            let allowed = await answer.value
            XCTAssertEqual(allowed, expected)
        }
    }
}
