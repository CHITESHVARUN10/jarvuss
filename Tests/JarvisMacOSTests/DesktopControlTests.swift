import ApplicationServices
import XCTest
@testable import JarvisMacOS

@MainActor
final class DesktopControlTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("jarvis-files-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        ActionConfirmation.shared.override = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private struct FakeSearch: FileSearching {
        let files: [FileSearchResult]
        func search(_ request: LocalSearchRequest, roots: [URL]) async throws -> FileSearchSnapshot {
            FileSearchSnapshot(results: files, limited: false, timedOut: false)
        }
    }

    private func file(_ name: String, age: TimeInterval = 0) throws -> FileSearchResult {
        let url = folder.appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        return FileSearchResult(url: url, name: name, size: 1, modified: Date(timeIntervalSinceNow: -age), isDirectory: false)
    }

    private func finder(_ files: [FileSearchResult]) -> FinderFiles {
        let search = FileSearchController(engine: FakeSearch(files: files), presentsUI: false, openFile: { _ in true })
        return FinderFiles(search: search, openFile: { _ in true }, home: folder)
    }

    // MARK: Files

    func testOneClearFileOpensAndEqualFilesAreListed() async throws {
        let report = try file("report.pdf"), other = try file("report draft.pdf", age: 50)
        let request = LocalSearchRequest(query: "report")
        XCTAssertEqual(FinderFiles.pick([report, other], query: "report", newest: false), .one(report))
        XCTAssertEqual(FinderFiles.pick([other, report], query: "", newest: true), .one(report))
        XCTAssertEqual(FinderFiles.pick([report, other], query: "rep", newest: false), .several([report, other]))
        let opened = await finder([report]).perform(FileTask(operation: .open, request: request))
        XCTAssertTrue(opened.success, opened.message)
        let listed = await finder([report, other]).perform(FileTask(operation: .open, request: LocalSearchRequest(query: "rep")))
        XCTAssertTrue(listed.message.contains("2. report draft.pdf"), listed.message)
    }

    func testTrashAsksFirstAndNeverGuesses() async throws {
        let first = try file("a one.txt"), second = try file("a two.txt")
        var questions = 0
        ActionConfirmation.shared.override = { _ in questions += 1; return false }
        let task = FileTask(operation: .trash, request: LocalSearchRequest(query: "a"))
        let ambiguous = await finder([first, second]).perform(task)
        XCTAssertFalse(ambiguous.success)
        XCTAssertEqual(questions, 0)
        let refused = await finder([first]).perform(task)
        XCTAssertFalse(refused.success)
        XCTAssertEqual(questions, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.url.path))
    }

    func testAppInternalsAreNotPersonalFiles() {
        let home = URL(fileURLWithPath: "/Users/me")
        for path in ["/Users/me/Library/Caches/a.pdf", "/Users/me/code/node_modules/x/readme.md", "/Users/me/Tool.app/Contents/a.png"] {
            XCTAssertFalse(FinderFiles.isPersonal(URL(fileURLWithPath: path), home: home), path)
        }
        for path in ["/Users/me/Documents/a.pdf", "/Users/me/Library/Mobile Documents/com~apple~CloudDocs/a.pdf"] {
            XCTAssertTrue(FinderFiles.isPersonal(URL(fileURLWithPath: path), home: home), path)
        }
    }

    func testRenameKeepsTheExtensionAndRejectsPaths() {
        let url = folder.appendingPathComponent("old.pdf")
        XCTAssertEqual(FinderFiles.newName("Final Draft", for: url), "Final Draft.pdf")
        XCTAssertEqual(FinderFiles.newName("notes.txt", for: url), "notes.txt")
        for bad in ["", "../up", "a/b", ".hidden", "a:b"] { XCTAssertNil(FinderFiles.newName(bad, for: url), bad) }
    }

    func testFinderSearchFileIsValidAndEscaped() throws {
        let request = LocalSearchRequest(query: "tax\" || true", kind: .pdf, date: .today)
        let saved = try FinderFiles.savedSearch(request, roots: [folder], directory: folder)
        let values = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: saved), format: nil) as? [String: Any])
        let query = try XCTUnwrap(values["RawQuery"] as? String)
        XCTAssertTrue(query.contains("com.adobe.pdf") && query.contains("$time.iso("), query)
        XCTAssertFalse(query.replacingOccurrences(of: "\\\"", with: "").contains("tax\""), query)
        XCTAssertNotNil(MDQueryCreate(nil, query as CFString, nil, nil), "Spotlight must accept: \(query)")
    }

    // MARK: Confirmation

    func testOnlyClearAnswersCount() {
        for yes in ["Yes.", "Jarvis, yes", "confirm", "go ahead"] { XCTAssertEqual(ActionConfirmation.reply(yes), true, yes) }
        for no in ["No", "cancel", "don't", "Jarvis, stop"] { XCTAssertEqual(ActionConfirmation.reply(no), false, no) }
        for unclear in ["yes I was saying", "no idea about that", "okay", "send", "yes 2", "confirm 123"] { XCTAssertNil(ActionConfirmation.reply(unclear), unclear) }
    }

    func testEmptyTrashRefusesChangedItemsEvenWithTheSameCount() async throws {
        ActionConfirmation.shared.override = { _ in true }
        let original = "Trash 1\nfile:///a\ncreated\nmodified"
        for changed in ["Trash 2\nfile:///a\nfile:///b\na\nb\na\nb", "Trash 1\nfile:///b\ncreated\nmodified", "Trash 1\nfile:///a\nnew\nmodified"] {
            var calls = 0
            let result = try await DesktopController.shared.emptyTrash { script in
                XCTAssertFalse(script.contains("to empty trash"))
                calls += 1
                return calls == 1 ? original : changed
            }
            XCTAssertEqual(calls, 2)
            XCTAssertFalse(result.success)
        }
    }

    func testCancelledCommandsAreNotApproved() async {
        let task = Task { @MainActor in await ActionConfirmation.shared.ask("Test?", action: "Go") }
        task.cancel()
        let approved = await task.value
        XCTAssertFalse(approved)
        XCTAssertFalse(ActionConfirmation.shared.isWaiting)
    }

    // MARK: Keys and windows

    func testEveryShortcutCanBeTyped() {
        for op in DesktopOp.allCases { if let combo = op.shortcut { XCTAssertNotNil(KeySender.parse(combo), "\(op)") } }
        for combo in ["f12", "cmd+shift+a", "return", "alt+pageup"] { XCTAssertNotNil(KeySender.parse(combo), combo) }
        XCTAssertNil(KeySender.parse("hyper+a"))
    }

    func testWindowLayoutsFillTheRightSpace() {
        let screen = CGRect(x: 0, y: 25, width: 1001, height: 775), other = CGRect(x: 1001, y: 0, width: 500, height: 400)
        let window = CGRect(x: 100, y: 125, width: 600, height: 300)
        func layout(_ op: DesktopOp, to: CGRect? = nil) -> CGRect { WindowController.layout(op, window: window, from: screen, to: to ?? screen) }
        XCTAssertEqual(layout(.left).maxX, layout(.right).minX)
        XCTAssertEqual(layout(.right).maxX, screen.maxX)
        XCTAssertEqual(layout(.bottom).maxY, screen.maxY)
        XCTAssertEqual(layout(.maximize), screen)
        XCTAssertTrue(other.contains(layout(.nextDisplay, to: other)))
    }

    func testRiskyShortcutsAskFirst() {
        for combo in ["cmd+delete", "cmd+q", "cmd+shift+d", "cmd+shift+delete", "cmd+alt+shift+q", "return", "cmd+return", "delete", "space", "cmd+w"] {
            XCTAssertFalse(DesktopController.isHarmless(combo), combo)
        }
        for combo in ["cmd+c", "cmd+s", "tab", "down", "shift+tab", "escape", "f5", "cmd+shift+t"] { XCTAssertTrue(DesktopController.isHarmless(combo), combo) }
    }

    func testConfirmationIsBoundToTheWindowFieldTextAndSelection() {
        let first = AXUIElementCreateApplication(1), second = AXUIElementCreateApplication(2)
        func target(window: AXUIElement? = nil, field: AXUIElement? = nil, title: String = "Draft",
                    text: String = "Hello", start: Int = 0, selection: [AXUIElement]? = nil) -> ScreenReader.Focus {
            .init(window: window ?? first, title: title, element: field ?? first, role: "AXTextField",
                  name: "Message", value: text, range: NSRange(location: start, length: 0), selected: selection)
        }
        XCTAssertEqual(target(), target())
        XCTAssertNotEqual(target(), target(window: second))
        XCTAssertNotEqual(target(), target(field: second))
        XCTAssertNotEqual(target(), target(title: "Another chat"))
        XCTAssertNotEqual(target(), target(text: "Other"))
        XCTAssertNotEqual(target(), target(start: 1))
        XCTAssertNotEqual(target(selection: [first]), target(selection: [second]))
    }

    func testSameLabelWithADifferentLinkIsADifferentControl() {
        func link(_ path: String) -> ScreenReader.Identity {
            .init(role: "AXLink", name: "Order", labels: ["Order"], url: URL(string: "https://example.com/" + path))
        }
        XCTAssertNotEqual(link("one"), link("two"))
        XCTAssertTrue(link("one").isRisky)
    }

    func testProtectedFieldsAndTerminalIdentifiers() {
        XCTAssertTrue(ScreenReader.protected("AXTextField", subrole: "AXSecureTextField", content: nil))
        XCTAssertTrue(ScreenReader.protected("AXSecureTextField", subrole: nil, content: nil))
        XCTAssertTrue(ScreenReader.protected("AXTextArea", subrole: nil, content: true))
        XCTAssertFalse(ScreenReader.protected("AXTextField", subrole: "AXSearchField", content: false))
        for id in ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "org.alacritty", "com.github.wez.wezterm", "NET.KOVIDGOYAL.KITTY"] {
            XCTAssertTrue(DesktopController.isTerminal(bundle: id), id)
        }
        XCTAssertFalse(DesktopController.isTerminal(bundle: "com.apple.TextEdit"))
    }

    func testPasteChecksIncludeModifiedPasteShortcuts() {
        for combo in ["cmd+v", "cmd+shift+v", "alt+shift+cmd+v"] { XCTAssertTrue(DesktopController.pastes(combo), combo) }
        for combo in ["v", "shift+v", "cmd+c"] { XCTAssertFalse(DesktopController.pastes(combo), combo) }
    }

    func testSearchLabelsDoNotOverrideRiskyActions() {
        for label in ["search and delete", "search and submit", "search and pay", "search or send a message"] {
            XCTAssertFalse(DesktopController.searches(label, toolbar: true), label)
            XCTAssertFalse(DesktopController.searches(label, toolbar: false), label)
        }
        XCTAssertFalse(DesktopController.searches("billing address", toolbar: true))
        XCTAssertTrue(DesktopController.searches("address and search bar", toolbar: true))
    }

    func testARefusedStepStopsTheRest() async {
        let executor = ActionExecutor(actionRunner: { ActionResult(action: $0, success: false, message: "no") })
        let plan: [PlannedAction] = [.desktop(DesktopCommand(op: .click, target: "Send")), .desktop(DesktopCommand(op: .pressKey, target: "return")), .openApp("Notes")]
        let results = await executor.execute(plan: plan, onStepStart: { _ in }, onStepComplete: { _ in })
        XCTAssertEqual(results.count, 3)
        XCTAssertTrue(results[1].message.hasPrefix("Skipped") && results[2].message.hasPrefix("Skipped"))
    }

    func testFinderSelectionKeepsUnusualNames() {
        XCTAssertEqual(FinderFiles.parseSelection("/a/Report //\n/a/x\ny.txt//\n/a/folder///\n3")?.map(\.path), ["/a/Report ", "/a/x\ny.txt", "/a/folder"])
        XCTAssertEqual(FinderFiles.parseSelection("0"), [])
        XCTAssertNil(FinderFiles.parseSelection("/a/b//\n2"))
    }

    // MARK: Status

    func testStatusTextIsReadable() {
        XCTAssertEqual(DesktopController.batteryStatus("Now drawing from 'AC Power'"), "This Mac runs on power from the wall. It has no battery.")
        XCTAssertEqual(DesktopController.batteryStatus("-InternalBattery-0 (id=1)\t81%; discharging; 4:12 remaining present: true"), "Battery is at 81%, on battery, 4:12 left.")
        let json = #"{"SPBluetoothDataType":[{"controller_properties":{"controller_state":"attrib_on"},"device_connected":[{"Keys":{}},{"Headphones":{}}]}]}"#
        XCTAssertEqual(DesktopController.bluetoothStatus(Data(json.utf8)), "Connected: Headphones, Keys.")
        XCTAssertNotNil(DesktopController.memory())
    }

    // MARK: Routing

    func testCommandsArriveFromRust() async {
        func first(_ text: String) async -> PlannedAction? { corePrepareCommandPlan(raw: text).actions.flatMap { RustPipeline.map($0).first } }
        for (text, op) in [("scroll down a little", DesktopOp.scrollDown), ("skip 10 seconds", .mediaSeek), ("open Sam's chat in WhatsApp", .openChat), ("scroll more", .scrollAgain)] {
            guard case .desktop(let command)? = await first(text) else { XCTFail(text); continue }
            XCTAssertEqual(command.op, op, text)
        }
        guard case .fileTask(let task)? = await first("open the pdf I downloaded today") else { return XCTFail("file task") }
        XCTAssertTrue(task.request.added)
    }
}
