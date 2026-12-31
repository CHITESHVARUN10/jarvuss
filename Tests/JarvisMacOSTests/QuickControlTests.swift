import AppKit
import XCTest
@testable import JarvisMacOS

@MainActor
final class QuickControlTests: XCTestCase {
    private func element(_ label: String, _ role: String = "AXButton", _ frame: CGRect = CGRect(x: 0, y: 0, width: 40, height: 20)) -> ScreenElement {
        ScreenElement(element: AXUIElementCreateSystemWide(), label: label, role: role, frame: frame)
    }

    // MARK: - Links

    func testAddressesKeepTheWordsBeforeThem() {
        let found = LinkOpener.addresses(in: "message, Hugging Face ( https://huggingface.co/ggerganov/whisper ) and GitHub: https://github.com/a/b.\nMail me at sam@example.com")
        XCTAssertEqual(found.map(\.url.absoluteString), ["https://huggingface.co/ggerganov/whisper", "https://github.com/a/b"])
        XCTAssertTrue(found[0].name.hasSuffix("Hugging Face"))
        XCTAssertTrue(found[1].name.hasSuffix("GitHub"))
        XCTAssertTrue(LinkOpener.addresses(in: "cut short https://example.com/abc…").isEmpty)
        XCTAssertTrue(LinkOpener.addresses(in: "run file:///etc/passwd or javascript:alert(1)").isEmpty)
    }

    func testLinksMatchByNameHostAndWords() {
        func link(_ url: String, _ name: String) -> LinkOpener.Link { .init(url: URL(string: url)!, name: name, item: element(name, "AXLink")) }
        let links = [link("https://huggingface.co/x/whisper", ""), link("https://github.com/a/jarvis", "the project"), link("https://github.com/a/other", "another one")]
        XCTAssertEqual(LinkOpener.match("Hugging Face", in: links).map(\.url), [links[0].url])
        XCTAssertEqual(LinkOpener.match("the project", in: links).map(\.url), [links[1].url])
        XCTAssertEqual(LinkOpener.match("github", in: links).count, 2)
        XCTAssertEqual(LinkOpener.match("github jarvis", in: links).map(\.url), [links[1].url])
        XCTAssertTrue(LinkOpener.match("linkedin", in: links).isEmpty)
    }

    // MARK: - Numbers

    func testOneNumberPerTarget() {
        let row = element("Inbox row", "AXRow", CGRect(x: 0, y: 0, width: 300, height: 30)), button = element("Star", "AXButton", CGRect(x: 5, y: 5, width: 20, height: 20))
        let link = element("Star", "AXLink", CGRect(x: 4, y: 4, width: 22, height: 22)), lone = element("Notes", "AXRow", CGRect(x: 0, y: 40, width: 300, height: 30))
        XCTAssertEqual(PageEntries.distinct([row, link, button, lone]).map(\.role), ["AXButton", "AXRow"])
        XCTAssertTrue(PageEntries.fits("AXPopUpButton", "button") && PageEntries.fits("AXLink", "") && !PageEntries.fits("AXLink", "button") && !PageEntries.fits("AXImage", ""))
    }

    func testCardsUnderAPageHeaderAreFound() {
        let page = CGRect(x: 200, y: 75, width: 1800, height: 1040)
        let cards = [CGRect(x: 230, y: -210, width: 570, height: 380), CGRect(x: 810, y: -210, width: 570, height: 380), CGRect(x: 230, y: 200, width: 570, height: 385), CGRect(x: 810, y: 200, width: 570, height: 385)]
        let search = CGRect(x: 630, y: 90, width: 640, height: 40), chip = CGRect(x: 758, y: 152, width: 78, height: 34), menu = CGRect(x: 780, y: 540, width: 14, height: 20)
        XCTAssertEqual(PageEntries.header(over: cards, [search, chip, menu], page: page), 186)
        XCTAssertEqual(PageEntries.header(over: cards, [menu], page: page), page.minY)
    }

    // MARK: - Dragging

    func testADraggedWindowStaysOnScreenAtItsSize() {
        let area = CGRect(x: 0, y: 30, width: 1000, height: 700), window = CGRect(x: 300, y: 200, width: 400, height: 300)
        func end(_ place: String, little: Bool = false) -> CGPoint { Dragger.stops(place, window: window, area: area, little: little, pointer: CGPoint(x: 990, y: 100))[0] }
        XCTAssertEqual(end("right"), CGPoint(x: 600, y: 200))
        XCTAssertEqual(end("top left"), CGPoint(x: 0, y: 30))
        XCTAssertEqual(end("bottom"), CGPoint(x: 300, y: 430))
        XCTAssertEqual(end("left", little: true), CGPoint(x: 180, y: 200))
        XCTAssertEqual(end("center"), CGPoint(x: 300, y: 230))
        XCTAssertEqual(end("here"), CGPoint(x: 600, y: 88))
        XCTAssertEqual(Dragger.stops("around", window: window, area: area, little: false).count, 4)
        XCTAssertTrue(Dragger.risky("Trash") && Dragger.risky("Send") && !Dragger.risky("Done"))
    }

    func testDropMustStillHitTheSameControl() {
        let first = AXUIElementCreateApplication(1), second = AXUIElementCreateApplication(2)
        let hit = Dragger.Hit(element: first, name: "Folder")
        XCTAssertEqual(hit, Dragger.Hit(element: first, name: "Folder"))
        XCTAssertNotEqual(hit, Dragger.Hit(element: first, name: "Trash"))
        XCTAssertNotEqual(hit, Dragger.Hit(element: second, name: "Folder"))
    }

    func testAssistantDragSteps() {
        XCTAssertEqual(AgentStep("@drag #12 | #15")?.note, "#15")
        XCTAssertEqual(AgentStep("@drag 300,200 | 640,200").flatMap { AgentStep.point($0.note) }, CGPoint(x: 640, y: 200))
        XCTAssertNil(AgentStep("@drag #12"))
    }

    // MARK: - Folders

    func testFoldersAreFoundBySpokenName() throws {
        let place = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: place) }
        for name in ["D-drive", "Client Work", "client-work"] { try FileManager.default.createDirectory(at: place.appendingPathComponent(name), withIntermediateDirectories: true) }
        try Data().write(to: place.appendingPathComponent("E-drive"))
        XCTAssertEqual(FolderFinder.find("D Drive", in: [place])?.lastPathComponent, "D-drive")
        XCTAssertNil(FolderFinder.find("client work", in: [place]), "Two folders fit")
        XCTAssertNil(FolderFinder.find("E drive", in: [place]), "A file is not a folder")
    }

    // MARK: - Starting early

    private let apps = SpokenAppMatcher(names: ["Safari", "Notes", "Visual Studio Code", "Microsoft Word", "Preview"])

    func testOnlySafeCompleteCommandsStartEarly() {
        for text in ["open Safari", "stop scrolling"] { XCTAssertNotNil(EarlyStart.command(in: text, apps: apps), text) }
        for text in ["scroll down", "scroll in the threads", "open", "open Visual", "open the", "close Safari", "delete this", "press return", "click send", "type hello", "empty the trash", "paste", "open Safari and close Notes", "take a screenshot"] {
            XCTAssertNil(EarlyStart.command(in: text, apps: apps), text)
        }
    }

    func testAnEarlyCommandRunsOnce() async throws {
        let early = EarlyStart()
        var ran: [String] = []
        early.hear("open Safari", apps: apps) { ran.append($0); return true }
        XCTAssertTrue(ran.isEmpty, "Words may still change")
        early.hear("open Safari and", apps: apps) { ran.append($0); return true }
        early.hear("open Safari and scroll", apps: apps) { ran.append($0); return true }
        early.hear("open Safari and scroll down", apps: apps) { ran.append($0); return true }
        XCTAssertEqual(ran, ["open Safari"])
        XCTAssertEqual(early.finish("open Safari and scroll down"), "scroll down")
        XCTAssertEqual(early.finish("open Safari"), "open Safari", "The next phrase starts fresh")

        early.hear("stop scrolling", apps: apps) { ran.append($0); return true }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(ran, ["open Safari", "stop scrolling"])
        XCTAssertNil(early.finish("Stop scrolling."))
    }

    func testAChangedSentenceRunsWhole() async throws {
        let early = EarlyStart()
        early.hear("open Notes", apps: apps) { _ in true }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(early.finish("open Notes from yesterday"), "open Notes from yesterday")
        early.hear("open Notes", apps: apps) { _ in false }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(early.finish("open Notes"), "open Notes", "A refused start changes nothing")
    }

    func testOnlyAddressedWordsStartEarly() {
        XCTAssertEqual(AppState.addressed("Hey Jarvis, open Safari", inSession: false), "open Safari")
        XCTAssertNil(AppState.addressed("open Safari", inSession: false))
        XCTAssertEqual(AppState.addressed("open Safari", inSession: true), "open Safari")
        XCTAssertNil(AppState.addressed("Jarvis", inSession: true))
    }

    // MARK: - Honest results

    func testOnlyASeenChangeCounts() {
        XCTAssertTrue(EffectCheck.differs(["1", "Inbox"], ["1", "Sent"]))
        XCTAssertFalse(EffectCheck.differs(["1"], ["1"]))
        XCTAssertFalse(EffectCheck.differs([], ["1"]), "An app that did not answer proves nothing")
        let sent = ControllerResult.unchecked("Sent it.")
        XCTAssertTrue(sent.success)
        XCTAssertEqual(sent.verification, .unavailable)
        XCTAssertTrue(sent.message.hasSuffix("I couldn’t check the result."))
        let result = DesktopCommandResult(id: UUID(), command: "reload", outcome: "success", message: "", steps: [.init(title: "Reload", state: .sent)], milliseconds: 1)
        XCTAssertFalse(result.isChecked)
    }

    func testPassingTestsAreNotReportedAsFailed() {
        XCTAssertEqual(WatchSnapshot(text: "12 passed, 0 failed").result, "passed")
        XCTAssertEqual(WatchSnapshot(text: "2 passed, 10 failed").result, "failed")
        XCTAssertEqual(WatchSnapshot(text: "Build succeeded with no failures").result, "succeeded")
    }

    func testASentenceThatStartedEarlyIsSavedWhole() async {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let app = AppState(activateServices: false, automationStore: AutomationStore(fileURL: file)), recorder = app.routineRecorder
        func ran(_ words: String, _ action: PlannedAction) { recorder.remember(words, results: [ActionResult(action: action, success: true, message: "")]) }
        ran("open Safari", .openApp("Safari"))
        recorder.expect(rest: "scroll down")
        ran("scroll down", .desktop(DesktopCommand(op: .scrollDown)))
        let saved = await recorder.perform(DesktopCommand(op: .routineSave, target: "reading time"), in: app)
        XCTAssertTrue(saved.success, saved.message)
        XCTAssertEqual(app.automations.first { $0.keyword == "reading time" }?.actions.map(\.value), ["open Safari and scroll down"])
    }

    // MARK: - In a real browser

    func testDragsNumbersAndLinksInAThrowawayBrowser() async throws {
        guard ProcessInfo.processInfo.environment["JARVIS_TEST_DRAG"] == "1" else { throw XCTSkip("Takes over the screen") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let page = dir.appendingPathComponent("page.html")
        try """
        <title>Start</title><style>body{font:18px sans-serif;margin:30px}button{margin:12px}</style>
        <button onclick="document.title='first'">Save</button><button onclick="document.title='second'">Save</button>
        <p>Read <a href="#guide" onclick="document.title='guide'">the guide</a> or <a href="#other">something else</a></p>
        <div id=c role=button aria-label="Blue card" style="position:absolute;left:60px;top:260px;width:120px;height:80px;background:#48f"></div>
        <script>let d=0;c.onmousedown=e=>{d=1;e.preventDefault()};onmousemove=e=>{if(d){c.style.left=e.pageX-60+'px';c.style.top=e.pageY-40+'px'}};onmouseup=()=>{if(d)document.title='dropped';d=0}</script>
        """.write(to: page, atomically: true, encoding: .utf8)
        let chrome = Process()
        chrome.executableURL = URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        chrome.arguments = ["--user-data-dir=\(dir.path)/profile", "--no-first-run", "--no-default-browser-check", "--window-size=900,650", "--window-position=100,100", page.absoluteString]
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
        try await Task.sleep(for: .seconds(2))
        func window() -> AXUIElement? { AX.element(AXUIElementCreateApplication(app.processIdentifier), kAXMainWindowAttribute) }
        func title() -> String { window().flatMap { AX.string($0, kAXTitleAttribute) } ?? "" }
        func run(_ command: DesktopCommand) async throws -> ControllerResult {
            guard NSWorkspace.shared.frontmostApplication == app else { throw XCTSkip("Another app came to the front") }
            let result = await DesktopController.shared.perform(command)
            try await Task.sleep(for: .milliseconds(300))
            print("LIVE \(command.op.rawValue) \(command.target): \(result.message) \(result.success) \(result.verification) → \(title())")
            return result
        }
        let pointer = NSEvent.mouseLocation, start = try XCTUnwrap(window().flatMap(AX.frame))
        let moved = try await run(DesktopCommand(op: .dragWindow, place: "right"))
        XCTAssertTrue(moved.success && moved.verification == .verified)
        let end = try XCTUnwrap(window().flatMap(AX.frame))
        XCTAssertGreaterThan(end.minX, start.minX + 50)
        XCTAssertEqual(end.size, start.size)
        // Two buttons share a name, so each gets a number.
        let unclear = try await run(DesktopCommand(op: .click, target: "Save"))
        XCTAssertFalse(ScreenMarks.shared.numbers.isEmpty, unclear.message)
        do { let done = try await run(DesktopCommand(op: .openEntry, value: 2)); XCTAssertTrue(done.success, done.message) }
        XCTAssertTrue(title().hasPrefix("second"), title())
        do { let done = try await run(DesktopCommand(op: .markControls)); XCTAssertTrue(done.success, done.message) }
        XCTAssertGreaterThan(ScreenMarks.shared.numbers.count, 4)
        ScreenMarks.shared.clear()
        do { let done = try await run(DesktopCommand(op: .openLink, target: "the guide")); XCTAssertTrue(done.success, done.message) }
        XCTAssertTrue(title().hasPrefix("guide"), title())
        let dragged = try await run(DesktopCommand(op: .dragItem, target: "Blue card", place: "right"))
        XCTAssertTrue(dragged.success, dragged.message)
        XCTAssertTrue(title().hasPrefix("dropped"), title())
        // Snapping a window must not hide its page either.
        let snapped = try await run(DesktopCommand(op: .left))
        XCTAssertEqual(snapped.verification, .verified, snapped.message)
        print("LIVE snapped to", window().flatMap(AX.frame) ?? .zero, "on", WindowController.flipped(NSScreen.main?.visibleFrame ?? .zero))
        let after = try await run(DesktopCommand(op: .openLink, target: "something else"))
        XCTAssertTrue(after.success, after.message)
        XCTAssertEqual(NSEvent.mouseLocation, pointer, "The user’s pointer stays put")
    }

    /// Times real actions, from the command to the checked result. Writes milliseconds as JSON.
    func testActionTimes() async throws {
        guard let output = ProcessInfo.processInfo.environment["JARVIS_BENCH_ACTIONS"] else { throw XCTSkip("Takes over the screen") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let page = dir.appendingPathComponent("page.html")
        try """
        <title>Bench</title><style>body{font:18px sans-serif;margin:30px;height:9000px}nav{position:fixed;top:20px;background:#fff}</style>
        <nav><button onclick="document.title='Bench '+(++n)">Continue</button> <button>Later</button> <a href="#a" onclick="document.title='Bench '+(++n)">the guide</a> <input placeholder="Message"></nav><script>n=0</script>
        """.write(to: page, atomically: true, encoding: .utf8)
        let chrome = Process()
        chrome.executableURL = URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        chrome.arguments = ["--user-data-dir=\(dir.path)/profile", "--no-first-run", "--no-default-browser-check", "--window-size=900,650", "--window-position=300,150", page.absoluteString]
        chrome.standardError = FileHandle.nullDevice
        try chrome.run()
        let control = LiveControl.shared.isEnabled
        _ = LiveControl.shared.setEnabled(true)
        defer { ScreenMarks.shared.clear(); _ = LiveControl.shared.setEnabled(control); chrome.terminate(); chrome.waitUntilExit(); try? FileManager.default.removeItem(at: dir) }
        try await Task.sleep(for: .seconds(3))
        let app = try XCTUnwrap(NSRunningApplication(processIdentifier: chrome.processIdentifier))
        app.activate()
        try await Task.sleep(for: .seconds(1))
        AX.wake(app.processIdentifier)
        try await Task.sleep(for: .seconds(2))
        let actions: [(String, DesktopCommand)] = [
            ("Click a button by name", .init(op: .click, target: "Continue")), ("Open a link", .init(op: .openLink, target: "the guide")),
            ("Number every control", .init(op: .markControls)), ("Click a number", .init(op: .openEntry, value: 1)), ("Point at a button", .init(op: .point, target: "Later")),
            ("Scroll down", .init(op: .scrollDown)), ("Scroll up", .init(op: .scrollUp)), ("Move a window to the left half", .init(op: .left)),
            ("Drag a window to the right", .init(op: .dragWindow, place: "right"))]
        var times: [String: [Int]] = [:], checked: [String: Int] = [:]
        for _ in 0..<6 {
            for (name, planned) in actions {
                // Number 1 may be a browser button that asks before it is clicked.
                let command = planned.op == .openEntry ? DesktopCommand(op: .openEntry, value: (ScreenMarks.shared.numbers.firstIndex { $0.label == "Continue" } ?? 0) + 1) : planned
                guard NSWorkspace.shared.frontmostApplication == app else { throw XCTSkip("Another app came to the front") }
                let start = ContinuousClock.now, result = await DesktopController.shared.perform(command)
                let took = Int((ContinuousClock.now - start) / .milliseconds(1))
                if result.success { times[name, default: []].append(took) } else { print("BENCH failed \(name): \(result.message)") }
                if result.verification == .verified { checked[name, default: 0] += 1 }
                try await Task.sleep(for: .milliseconds(250))
            }
        }
        try JSONSerialization.data(withJSONObject: ["ms": times, "checked": checked, "rounds": 6], options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: output))
    }
}
