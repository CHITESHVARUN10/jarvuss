import AppKit
import XCTest
@testable import JarvisMacOS

private struct NeverAsked: IntentRouting {
    func route(_ text: String, requestID: UUID) async -> [PlannedAction]? { XCTFail("The local intent model guessed at ‘\(text)’"); return nil }
}

@MainActor
final class AssistantRoutingTests: XCTestCase {
    /// Phrases from a real session, most of which went to the wrong place.
    func testSpokenRequestsReachTheRightPlace() async {
        let planner = ActionPlanner(intentModelRouter: NeverAsked(), intentLog: IntentRouterLog(enabled: false), assistantReady: { true })
        let direct = [
            "Open chrome": "Open 'Google Chrome'", "Open settings": "Open 'System Settings'", "open Wi-Fi settings": "Settings: wifi",
        ]
        for (phrase, expected) in direct {
            let plan = await planner.plan(from: phrase)
            XCTAssertEqual(plan.map(\.description), [expected], phrase)
        }
        let desktop: [String: (DesktopOp, String, String)] = [
            "type in the search box Gmail": (.typeText, "Gmail", "search"), "scroll a little": (.scrollDown, "", ""),
            "school More": (.scrollAgain, "", ""), "scroll in the Brave Browser": (.scrollDown, "", "Brave Browser"),
        ]
        for (phrase, expected) in desktop {
            guard case .desktop(let command)? = await planner.plan(from: phrase).first else { XCTFail(phrase); continue }
            XCTAssertEqual([command.op.rawValue, command.target, command.place], [expected.0.rawValue, expected.1, expected.2], phrase)
        }
        guard case .app(let tab)? = await planner.plan(from: "could you open the YouTube tab in the brave").first else { return XCTFail("tab") }
        XCTAssertEqual([tab.op, tab.target, tab.detail], ["tabs.find", "YouTube", "brave"])
        for phrase in ["draw something in the screen", "could you show me how many different Wi-Fi are there", "could you list all the Wi-Fi in the settings"] {
            guard case .aiQuery? = await planner.plan(from: phrase).first else { XCTFail(phrase); continue }
        }
        XCTAssertTrue(AppState.isRequest("school More"))
    }

    func testAppsAreFoundByTheirSpokenName() {
        let apps = ["T3 Code (Beta)", "Brave Browser", "Visual Studio Code", "Photo Booth", "Photos", "Google Chrome", "GitHub Desktop"]
        for (spoken, expected) in [("t3 code", 0), ("T3code", 0), ("brave", 1), ("visual studio", 2), ("photos", 4), ("github", 6)] {
            XCTAssertEqual(AppController.closest(to: spoken, in: apps), expected, spoken)
        }
        for spoken in ["photo", "t3", "resume", "x", ""] { XCTAssertNil(AppController.closest(to: spoken, in: apps), spoken) }
        XCTAssertNil(AppController.closest(to: "notes", in: ["Notes (Beta)", "Notes Preview"]), "Two equal matches are not guessed")
        XCTAssertTrue(AppController.matchesApp("t3 code", name: "T3 Code (Beta)", bundleURL: nil, identifier: nil))
        XCTAssertFalse(AppController.matchesApp("browser", name: "Beta", bundleURL: nil, identifier: nil))
    }

    func testOpenNeverPicksALooselyRelatedFile() {
        XCTAssertFalse(FinderFiles.starts("t3-command-code-question-adapter.patch", with: "t3 code"))
        XCTAssertTrue(FinderFiles.starts("Resume 2026.pdf", with: "resume"))
        XCTAssertFalse(FinderFiles.starts("My resume.pdf", with: "resume"))
        for (address, valid) in [("https://brave", false), ("https://brave%20Browser", false), ("https://example.com/a", true), ("http://localhost:3000", true), ("file:///tmp", true)] {
            XCTAssertEqual(ActionExecutor.isAddress(URL(string: address)!), valid, address)
        }
    }

    func testOnlyAMissHandsOverToTheAssistant() {
        XCTAssertTrue(ActionExecutor.foundNothing(.openApp("X"), "I couldn’t find an app or file named ‘X’."))
        XCTAssertFalse(ActionExecutor.foundNothing(.openApp("X"), "X exited during launch."))
        XCTAssertTrue(ActionExecutor.foundNothing(.desktop(DesktopCommand(op: .click, target: "Go")), "I can’t find ‘Go’ in Safari."))
        XCTAssertFalse(ActionExecutor.foundNothing(.desktop(DesktopCommand(op: .click, target: "Send")), "Didn’t click ‘Send’."))
    }

    func testFieldsAreChosenByWhatTheUserCalledThem() {
        let page: [(label: String, subrole: String, role: String)] = [
            ("Address and search bar", "AXTextField", "AXTextField"), ("Search", "AXTextField", "AXComboBox"), ("Reply", "AXTextArea", "AXTextArea")]
        XCTAssertEqual(DesktopController.field("search", in: page), 1)
        XCTAssertEqual(DesktopController.field("message", in: page), 2)
        XCTAssertNil(DesktopController.field("search", in: [page[0]]))
        XCTAssertNil(DesktopController.field("reply all", in: page))
        func box(_ label: String, _ x: CGFloat, _ y: CGFloat) -> ScreenElement {
            ScreenElement(element: AXUIElementCreateApplication(0), label: label, role: "AXTextField", frame: CGRect(x: x, y: y, width: 100, height: 20))
        }
        // T3 Code: a search field at the top left and the message box at the bottom.
        let window = CGRect(x: 0, y: 0, width: 1900, height: 1000), fields = [box("Search files", 1500, 60), box("Search threads", 40, 90), box("Message", 700, 950)]
        XCTAssertEqual(DesktopController.field("search", "top left", window: window, in: fields), 1)
        XCTAssertEqual(DesktopController.field("search", "top right", window: window, in: fields), 0)
        XCTAssertNil(DesktopController.field("search", "bottom left", window: window, in: fields))
    }

    func testDrawingsHaveNamesAndPlaces() {
        XCTAssertNotNil(Sketch("red fill circle 50 50 20"))
        XCTAssertEqual(AgentStep("@draw red circle 1 2 3")?.target, "red circle 1 2 3")
        let click = AgentStep("@click 640, 212 | Play")
        XCTAssertEqual(click?.point, CGPoint(x: 640, y: 212))
        XCTAssertEqual(click?.note, "Play")
        XCTAssertNil(AgentStep("@click Save | Exit")?.point)
        XCTAssertEqual(AgentStep("@click Save | Exit")?.target, "Save | Exit")
        XCTAssertEqual(AgentStep("@highlight Second quarter")?.target, "Second quarter")
        XCTAssertNil(AgentStep("@underline"))
        let marks = ScreenMarks()
        marks.begin("draw a cat")
        marks.draw(Sketch("circle 50 50 20")!)
        marks.begin("draw a dog")
        marks.draw(Sketch("circle 50 50 20")!)
        marks.draw(.note, around: nil, note: "Hi")
        guard !NSScreen.screens.isEmpty else { return }
        XCTAssertEqual(marks.drawings, ["draw a cat", "draw a dog"])
        XCTAssertFalse(marks.clear(named: "the bird"))
        XCTAssertTrue(marks.clear(named: "the cat"))
        XCTAssertEqual(marks.drawings, ["draw a dog"], "A new request keeps drawings")
        XCTAssertTrue(marks.place("top left 30"))
        XCTAssertFalse(marks.place("nowhere"))
        // On a window, lines use the positions of the screen list.
        XCTAssertNil(marks.sketch("circle 900 400 30"))
        marks.place(on: WindowScale(frame: CGRect(x: 0, y: 30, width: 1600, height: 900)))
        XCTAssertNotNil(marks.sketch("circle 900 400 30"))
        XCTAssertNil(marks.sketch("circle 900 1400 30"))
        marks.begin("highlight the title")
        XCTAssertNil(marks.sketch("circle 900 400 30"), "A new request starts on the square again")
        marks.draw(.highlight, around: CGRect(x: 200, y: 200, width: 80, height: 20))
        marks.draw(.arrow, around: CGRect(x: 200, y: 200, width: 80, height: 20), note: "Here | it is")
        marks.begin("next")
        XCTAssertTrue(marks.drawings.contains("highlight the title"), "Marks on words stay; arrows leave")
        marks.clear()
        XCTAssertTrue(marks.isEmpty)
    }

    func testAnAmountContinuesASkip() {
        XCTAssertEqual(AppState.joining("20 minutes", to: "Skip.", gap: 4, sent: true, clear: false), .joined("skip 20 minutes", replaces: true))
        XCTAssertEqual(AppState.joining("20 minutes", to: "skip", gap: 2, sent: false, clear: false), .joined("skip 20 minutes", replaces: false))
        XCTAssertEqual(AppState.joining("20 minutes", to: "open Safari", gap: 4, sent: true, clear: false), .none)
    }

    func testSpeechThatWasCutInTwoIsJoined() {
        func join(_ text: String, _ before: String?, _ gap: TimeInterval, sent: Bool = true) -> AppState.Joining {
            AppState.joining(text, to: before, gap: gap, sent: sent, clear: AppState.isRequest(text))
        }
        XCTAssertEqual(join("can you", nil, .infinity), .wait)
        XCTAssertEqual(join("outline all the videos that you can see", "can you", 3, sent: false), .joined("can you outline all the videos that you can see", replaces: false))
        XCTAssertEqual(join("Wi-Fi is available", "can you see all", 2), .joined("can you see all Wi-Fi is available", replaces: true))
        XCTAssertEqual(join("I meant first thread", "select the first option", 9), .joined("select the first option. Correction: I meant first thread", replaces: true))
        XCTAssertEqual(join("scroll down", "scroll up", 2), .new)
        XCTAssertEqual(join("and then we went home", nil, .infinity), .none)
        XCTAssertEqual(join("No", "open Brave", 200), .none)
        XCTAssertEqual(join("yeah I will call you after lunch", "open Brave", 1), .none, "Room talk must not cancel a request")
        XCTAssertEqual(join("the blue one over there", "open the first video", 6), .new, "The assistant decides in the middle of a conversation")
        for text in ["open Jarvis", "Open Jarvis application", "can you show me the Jarvis window"] { XCTAssertTrue(AppState.opensJarvis(text), text) }
        for text in ["Jarvis open Chrome", "open Jarvis and play music", "open Brave"] { XCTAssertFalse(AppState.opensJarvis(text), text) }
        XCTAssertNotNil(LiveEndpoint.reason(text: "can you see it", inSession: true, quietFor: 0.6, stableFor: 0.6, lasting: 2))
        XCTAssertNil(LiveEndpoint.reason(text: "can you", inSession: true, quietFor: 0.6, stableFor: 0.6, lasting: 2))
    }

    func testPlacesAndMarksGoToTheAssistant() async {
        func click(_ name: String) -> [PlannedAction] { [.desktop(DesktopCommand(op: .click, target: name))] }
        for name in ["first", "first option", "the second result", "Wi-Fi that you have marked", "3rd"] { XCTAssertTrue(ActionPlanner.needsSight(click(name), pointing: false), name) }
        for name in ["Continue", "Firstname", "Search"] { XCTAssertFalse(ActionPlanner.needsSight(click(name), pointing: false), name) }
        let that: [PlannedAction] = [.desktop(DesktopCommand(op: .clickPointer))]
        XCTAssertTrue(ActionPlanner.needsSight(that, pointing: true))
        XCTAssertFalse(ActionPlanner.needsSight(that, pointing: false))
        XCTAssertEqual(AgentStep("@list Networks | Home | Office")?.target, "Networks | Home | Office")
        XCTAssertNil(AgentStep("@list"))
        XCTAssertNotNil(AgentStep("@ignore"))
    }

    func testMotionIsSmoothAndExact() {
        let path = JarvisCursor.path(from: .zero, to: CGPoint(x: 900, y: 400))
        XCTAssertEqual(path.last, CGPoint(x: 900, y: 400))
        let steps = zip(path, path.dropFirst()).map { hypot($1.x - $0.x, $1.y - $0.y) }
        XCTAssertLessThan(steps.first! + steps.last!, 1, "Starts and ends gently")
        XCTAssertLessThan(steps.max()!, 45, "No jumps")
        let scale = WindowScale(frame: CGRect(x: 100, y: 30, width: 1920, height: 1050))
        XCTAssertEqual(scale.size, CGSize(width: 1280, height: 700))
        XCTAssertEqual(scale.screen(scale.units(CGPoint(x: 700, y: 330))), CGPoint(x: 700, y: 330))
        XCTAssertNil(scale.screen(CGPoint(x: 1400, y: 10)))
        XCTAssertGreaterThanOrEqual(AgentBadge.readingTime("What should I draw?"), 12)
    }

    func testRemovingThingsOnScreenIsNotBlocked() async {
        let planner = ActionPlanner(intentModelRouter: NeverAsked(), intentLog: IntentRouterLog(enabled: false), assistantReady: { true })
        for phrase in ["remove the cat from the screen", "remove what you draw"] {
            guard case .desktop(let command)? = await planner.plan(from: phrase).first else { XCTFail(phrase); continue }
            XCTAssertEqual(command.op, .clearMarks)
        }
        for phrase in ["remove everything", "delete the last word"] {
            let plan = await planner.plan(from: phrase)
            XCTAssertEqual(plan, [.aiQuery(phrase)], phrase)
        }
        guard case .aiQuery(let stopped)? = await planner.plan(from: "delete all my files").first else { return XCTFail("files") }
        XCTAssertTrue(stopped.hasPrefix("blocked:"))
        for heard in ["list all the Wi-Fi that are there in the screen itself", "at the top right corner can you click on my profile picture", "score more", "remove the cat"] {
            XCTAssertTrue(AppState.isRequest(heard), heard)
        }
        XCTAssertTrue(AppState.isRequest("I think you can see a commit message there only copy the commit message"))
        for heard in ["No", "and then we went home", "the match was good"] { XCTAssertFalse(AppState.isRequest(heard), heard) }
    }

    func testScreenTextIsInReadingOrderWithoutSecrets() {
        func item(_ label: String, _ x: CGFloat, _ y: CGFloat) -> ScreenElement {
            ScreenElement(element: AXUIElementCreateApplication(0), label: label, role: "AXStaticText", frame: CGRect(x: x, y: y, width: 9, height: 9))
        }
        let text = ControlTools.lines([item("Office", 0, 50), item("Home  Wi-Fi", 0, 20), item("On", 80, 22), item("Office", 0, 90), item("482 913", 0, 95),
                                       item("Verification code", 0, 400), item("X7-QP", 80, 400), item("hunter", 0, 430)], app: "Settings")
        XCTAssertEqual(text, "Text in Settings, top to bottom:\nHome Wi-Fi\nOn\nOffice")
    }

    func testPrivateScreensAreRecognised() {
        func item(_ text: String, _ x: CGFloat, _ y: CGFloat) -> ScreenElement {
            ScreenElement(element: AXUIElementCreateSystemWide(), label: text, role: "AXStaticText", frame: CGRect(x: x, y: y, width: 120, height: 20))
        }
        for text in ["Password: hunter42", "Your sign-in code is 482913", "482 913 is your verification code", "Your password is hunter42"] {
            XCTAssertTrue(ControlTools.showsSecret(text), text)
        }
        for text in ["Forgot password?", "Password is required", "Order 482913 has shipped", "Barcode scanner", "Meeting at 10:30", "Search"] {
            XCTAssertFalse(ControlTools.showsSecret(text), text)
        }
        XCTAssertTrue(ControlTools.showsSecret([item("Password", 10, 10), item("hunter42x", 200, 10)]))
        XCTAssertTrue(ControlTools.showsSecret([item("Verification code", 10, 10), item("482 913", 10, 50)]))
        XCTAssertFalse(ControlTools.showsSecret([item("Forgot password?", 10, 10), item("Sign in", 10, 50), item("2026", 900, 700)]))
        XCTAssertNil(DesktopController.field("name", in: [("Message", "", "AXTextArea")]))
        XCTAssertNil(DesktopController.field("message", in: [("Search", "", "AXTextField")]))
    }

    func testPicturesAreReadBeforeTheyAreSent() async throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 700, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: 700, height: 200))
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        NSAttributedString(string: "Password: hunter42", attributes: [.font: NSFont.systemFont(ofSize: 28)]).draw(at: CGPoint(x: 40, y: 90))
        NSGraphicsContext.current = nil
        let words = await ScreenPicture.read(try XCTUnwrap(context.makeImage()))
        XCTAssertTrue(ControlTools.showsSecret(try XCTUnwrap(words)))
    }

    func testReturnAndPasswordsStayGuarded() {
        XCTAssertTrue(DesktopController.searches("address and search bar", toolbar: true))
        XCTAssertTrue(DesktopController.searches("search", toolbar: false))
        for label in ["billing address", "address", "search or send a message", "research notes"] { XCTAssertFalse(DesktopController.searches(label, toolbar: false), label) }
        for text in ["[Speech][live] FINAL: 'type hunter42 in the password field'", "enter my passcode 1234"] { XCTAssertTrue(Logger.entersSecret(text), text) }
        for text in ["type hunter42 in the password field", "enter my passcode 1234"] { XCTAssertTrue(Logger.givesSecret(text), text) }
        for text in ["type Gmail in the search box", "write a note about password managers", "open password settings"] { XCTAssertFalse(Logger.givesSecret(text), text) }
    }

    /// Opens its own Chrome window with a local page. Run with JARVIS_TEST_SCROLL=1.
    func testScrollingAndTypingInAThrowawayBrowser() async throws {
        guard ProcessInfo.processInfo.environment["JARVIS_TEST_SCROLL"] == "1" else { throw XCTSkip("Takes over the screen") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let page = dir.appendingPathComponent("page.html")
        try """
        <title>y=0 q=</title><body style="margin:0;height:100vh;display:flex;overflow:hidden"><nav style="width:220px">Side</nav>
        <main id=m style="flex:1;overflow:auto"><input id=q type=search placeholder="Search"><div id=d></div></main>
        <script>d.innerHTML=Array.from({length:300},(_,i)=>'<p>Line '+i).join('');
        m.onscroll=q.oninput=()=>document.title='y='+Math.round(m.scrollTop)+' q='+q.value</script>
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
        func title() -> String {
            AX.element(AXUIElementCreateApplication(app.processIdentifier), kAXMainWindowAttribute).flatMap { AX.string($0, kAXTitleAttribute) } ?? ""
        }
        func run(_ command: DesktopCommand) async throws -> ControllerResult {
            // Someone uses the Mac: nothing may land in their app.
            guard NSWorkspace.shared.frontmostApplication == app else { throw XCTSkip("Another app came to the front") }
            let start = ContinuousClock.now, result = await DesktopController.shared.perform(command)
            print("LIVE \(command.op.rawValue): \(result.message) [\(result.verification)] \((ContinuousClock.now - start) / .milliseconds(1)) ms → \(title())")
            try? await Task.sleep(for: .milliseconds(300))
            return result
        }
        let up = try await run(DesktopCommand(op: .scrollUp, value: 3))
        XCTAssertFalse(up.success, "Already at the top")
        let mouse = NSEvent.mouseLocation
        let typed = try await run(DesktopCommand(op: .typeText, target: "Gmail", place: "search"))
        XCTAssertTrue(typed.success, typed.message)
        XCTAssertTrue(title().hasSuffix("q=Gmail"), title())
        let down = try await run(DesktopCommand(op: .scrollDown, value: 3))
        XCTAssertTrue(down.success, down.message)
        XCTAssertFalse(title().hasPrefix("y=0 "), title())
        _ = try await run(DesktopCommand(op: .scrollAgain, value: 1))
        let back = try await run(DesktopCommand(op: .scrollUp, value: 8))
        XCTAssertTrue(back.success, back.message)
        func offset() -> Int { Int(title().dropFirst(2).prefix { $0.isNumber }) ?? -1 }
        // Undo takes back the scrolling, then only the typed word.
        func again() async throws { UndoJournal.shared.begin(); _ = try await run(DesktopCommand(op: .scrollUp, value: 20)); UndoJournal.shared.begin() }
        try await again()
        _ = try await run(DesktopCommand(op: .typeText, target: "designs", place: "search"))
        XCTAssertTrue(title().hasSuffix("q=designs"), title())
        let undone = await UndoJournal.shared.undo(spoken: false)
        try await Task.sleep(for: .milliseconds(300))
        print("LIVE undo: \(undone?.message ?? "none") → \(title())")
        XCTAssertEqual(undone?.success, true, undone?.message ?? "")
        XCTAssertTrue(title().hasSuffix("q=Gmail"), "The word it replaced is back: \(title())")
        // Scrolling that goes on until it is told to stop.
        _ = try await run(DesktopCommand(op: .scrollStart, target: "down", value: 2))
        try await Task.sleep(for: .seconds(1))
        let early = offset()
        XCTAssertTrue(AutoScroller.shared.obey("faster"))
        XCTAssertTrue(AutoScroller.shared.obey("faster"))
        try await Task.sleep(for: .seconds(1))
        let later = offset()
        print("LIVE auto scroll: \(early) then \(later)")
        XCTAssertGreaterThan(early, 40)
        XCTAssertGreaterThan(later - early, early)
        AutoScroller.shared.hear("stop")
        XCTAssertNil(AutoScroller.shared.state)
        try await Task.sleep(for: .milliseconds(400))
        let stopped = offset()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(offset(), stopped)
        XCTAssertTrue(AutoScroller.shared.obey("stop"), "The finished word is not a second request")
        // It ends by itself at the end of the page.
        _ = try await run(DesktopCommand(op: .scrollStart, target: "down", value: 3))
        for _ in 0..<4 { _ = AutoScroller.shared.obey("faster") }
        for _ in 0..<60 where AutoScroller.shared.state != nil { try await Task.sleep(for: .milliseconds(250)) }
        XCTAssertNil(AutoScroller.shared.state, "At the end: \(title())")
        print("LIVE end: \(title())")
        XCTAssertEqual(NSEvent.mouseLocation, mouse, "The pointer stays put")
    }
}
