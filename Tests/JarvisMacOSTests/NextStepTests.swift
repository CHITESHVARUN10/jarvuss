import ApplicationServices
import XCTest
@testable import JarvisMacOS

final class NextStepTests: XCTestCase {
    func testOnlyAgreeingRunsThePreparedStep() {
        for said in ["yes", "Yes, upload it.", "yes these two", "upload", "upload them", "go ahead", "yeah do it", "okay", "click upload", "yes click on upload", "sure", "Jarvis, yes"] {
            XCTAssertTrue(LiveAgent.agrees(said, to: ["Upload"]), said)
        }
        for said in ["no", "yes but the other one", "click that", "open it", "yes delete it", "go to downloads", "do", "the two", "yes I told them about it yesterday", "what is this", "", "send it", "not yet"] {
            XCTAssertFalse(LiveAgent.agrees(said, to: ["Upload"]), said)
        }
    }

    func testOffersAreQuestions() {
        for said in ["Shall I send it?", "Both are selected. Tell me if you want them uploaded.", "Say the word and I'll upload them.", "Let me know when to send."] { XCTAssertTrue(LiveAgent.asks(said), said) }
        for said in ["Selected both images.", "The page says nothing."] { XCTAssertFalse(LiveAgent.asks(said), said) }
    }

    func testNextNeedsAStepThatCanWait() throws {
        let step = try XCTUnwrap(AgentStep("@next click #14"))
        XCTAssertEqual(step.offered, AgentStep("@click #14"))
        for line in ["@next", "@next done", "@next upload", "@next next click #1", "@next draw circle 1 1 1"] { XCTAssertNil(AgentStep(line), line) }
        XCTAssertNil(AgentStep("@click #14")?.offered)
    }

    func testSeveralClicksInOneStep() throws {
        XCTAssertEqual(AgentStep("@click #4 | #7 | #9")?.several?.map(\.target), ["#4", "#7", "#9"])
        XCTAssertNil(AgentStep("@click Save | Close")?.several)
        XCTAssertNil(AgentStep("@click 640,212 | Play")?.several)
        XCTAssertNil(AgentStep("@click #4")?.several)
    }

    func testCorrectionsKeepTheWords() {
        let said = "that it still need to work on many thing for example the fourth and fifth image"
        XCTAssertTrue(LiveAgent.keeps(said, in: "It still needs to work on many things, for example the fourth and fifth image."))
        XCTAssertFalse(LiveAgent.keeps(said, in: "I can't help with that."))
        XCTAssertFalse(LiveAgent.keeps(said, in: "Sure! " + String(repeating: said + " ", count: 3)))
        XCTAssertFalse(LiveAgent.keeps(said, in: "It still needs work.\nFourth and fifth image."))
    }

    func testCorners() {
        for (said, name, corner) in [("button in the top right", "button", "top right"), ("the settings icon that is at the bottom left corner of the page", "settings icon", "bottom left"), ("picture on the top right-hand side", "picture", "top right"), ("upper left", "", "top left")] where !name.isEmpty {
            let found = LiveControl.corner(said)
            XCTAssertEqual(found?.name, name, said); XCTAssertEqual(found?.corner, corner, said)
        }
        XCTAssertNil(LiveControl.corner("save button")); XCTAssertNil(LiveControl.corner("top stories"))
        let window = CGRect(x: 0, y: 0, width: 1000, height: 800), element = AXUIElementCreateSystemWide()
        func control(_ label: String, _ x: CGFloat, _ y: CGFloat) -> ScreenElement { ScreenElement(element: element, label: label, role: "AXButton", frame: CGRect(x: x, y: y, width: 30, height: 30)) }
        let all = [control("Menu", 10, 10), control("Settings", 950, 10), control("Settings", 10, 750), control("Play", 500, 400)]
        XCTAssertEqual(LiveControl.near("top right", of: window, "the button", in: all).map(\.frame.minX), [950])
        XCTAssertEqual(LiveControl.near("bottom left", of: window, "settings", in: all).map(\.frame.minY), [750])
        XCTAssertTrue(LiveControl.near("top right", of: window, "play", in: all).isEmpty)
    }

    @MainActor func testTheUsersOwnWindowToolComesFirst() {
        func tool(_ running: Set<String>) -> WindowSnapper.Tool? { WindowSnapper.tool(running: running.contains) }
        XCTAssertNil(tool([]))
        XCTAssertEqual(tool(["io.github.chiteshvarun10.Perch"]), .perch)
        XCTAssertEqual(tool(["com.knollsoft.Rectangle"]), .rectangle)
        XCTAssertEqual(tool(["com.knollsoft.Rectangle", "io.github.chiteshvarun10.Perch"]), .rectangle, "Perch steps aside while Rectangle runs")
        for place in WindowSnapper.places.values { XCTAssertNotNil(KeySender.parse("ctrl+alt+\(place.key)"), place.name) }
    }

    func testWhichListIsReadAhead() {
        XCTAssertEqual(ScreenAhead.kind(for: "please click on the"), .everything)
        XCTAssertEqual(ScreenAhead.kind(for: "write a message to"), .controls)
    }

    func testFileWindowNames() async {
        let same = await FilePanel.same("m files", "M-files"), empty = await FilePanel.same("", "")
        XCTAssertTrue(same); XCTAssertFalse(empty)
    }
}

/// Runs a real file window with made-up files. Takes over the screen: JARVIS_BENCH_PANEL=1.
final class FilePanelBenchTests: XCTestCase {
    @MainActor func testPhrasesInAFileWindow() async throws {
        guard ProcessInfo.processInfo.environment["JARVIS_BENCH_PANEL"] != nil else { throw XCTSkip("Takes over the screen") }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), log = home.appendingPathComponent("result.txt")
        let folder = home.appendingPathComponent("fruit"), inner = folder.appendingPathComponent("orchard")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        for name in ["apple.png", "banana.png", "cherry.png", "damson.png", "elder.png", "list.txt"] { try Data("x".utf8).write(to: folder.appendingPathComponent(name)) }
        try Data("x".utf8).write(to: inner.appendingPathComponent("plum.png"))
        let source = home.appendingPathComponent("panel.swift"), helper = home.appendingPathComponent("panel")
        try """
        import AppKit
        let app = NSApplication.shared; app.setActivationPolicy(.regular)
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { exit(1) }
        DispatchQueue.main.async {
            let panel = NSOpenPanel(); panel.allowsMultipleSelection = true; panel.canChooseDirectories = false
            panel.directoryURL = URL(fileURLWithPath: CommandLine.arguments[1])
            app.activate(ignoringOtherApps: true)
            let answer = panel.runModal() == .OK ? "open " + panel.urls.map(\\.lastPathComponent).sorted().joined(separator: ",") : "cancel"
            try? answer.write(toFile: CommandLine.arguments[2], atomically: true, encoding: .utf8)
            exit(0)
        }
        app.run()
        """.write(to: source, atomically: true, encoding: .utf8)
        let build = Process()
        build.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        build.arguments = ["swiftc", "-o", helper.path, source.path]
        try build.run(); build.waitUntilExit()

        func run(_ phrases: [String], expect: String) async throws {
            try? FileManager.default.removeItem(at: log)
            let process = Process()
            process.executableURL = helper; process.arguments = [folder.path, log.path]
            try process.run()
            defer { process.terminate() }
            for _ in 0..<60 where FilePanel.current()?.app.processIdentifier != process.processIdentifier { try await Task.sleep(for: .milliseconds(100)) }
            try await Task.sleep(for: .milliseconds(600))
            for said in phrases {
                XCTAssertTrue(FilePanel.plan(said) != nil, "‘\(said)’ was not for the file window")
                let began = ContinuousClock.now, plan = await ActionPlanner(assistantReady: { false }).plan(from: said)
                let results = await ActionExecutor().execute(plan: plan, onStepStart: { _ in }, onStepComplete: { _ in })
                print("BENCH", results.allSatisfy(\.success) ? "✓" : "✗", Int((ContinuousClock.now - began) / .milliseconds(1)), "ms", said, "→", results.map(\.message))
                XCTAssertTrue(results.allSatisfy(\.success), said)
            }
            for _ in 0..<20 where !FileManager.default.fileExists(atPath: log.path) { try await Task.sleep(for: .milliseconds(100)) }
            XCTAssertEqual(try? String(contentsOf: log, encoding: .utf8), expect, phrases.joined(separator: " / "))
        }
        // The list order is the user's own, so what counts is that two pictures next to each other are opened.
        try await run(["now in that I wanted to select fourth and fifth image", "no, select apple.png and cherry.png", "yes these two"], expect: "open apple.png,cherry.png")
        try await run(["open the orchard folder", "go back", "open the orchard folder", "upload the first image"], expect: "open plum.png")
        try await run(["go to downloads folder", "click on Documents", "go to pictures", "cancel"], expect: "cancel")
    }

    /// Moves a window made for this test, with the window tool that is running.
    @MainActor func testWindowPlaces() async throws {
        guard ProcessInfo.processInfo.environment["JARVIS_BENCH_PANEL"] != nil else { throw XCTSkip("Takes over the screen") }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let source = home.appendingPathComponent("window.swift"), helper = home.appendingPathComponent("window")
        try """
        import AppKit
        let app = NSApplication.shared; app.setActivationPolicy(.regular)
        let window = NSWindow(contentRect: NSRect(x: 300, y: 300, width: 700, height: 500), styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
        window.title = "Bench"; window.contentMinSize = NSSize(width: 300, height: Double(CommandLine.arguments[1])!)
        window.makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 40) { exit(0) }
        app.run()
        """.write(to: source, atomically: true, encoding: .utf8)
        let build = Process()
        build.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        build.arguments = ["swiftc", "-o", helper.path, source.path]
        try build.run(); build.waitUntilExit()
        print("BENCH tool:", WindowSnapper.tool().map { "\($0)" } ?? "none")
        for height in ["200", "800"] {
            let process = Process()
            process.executableURL = helper; process.arguments = [height]
            try process.run()
            defer { process.terminate() }
            for _ in 0..<60 where FrontApp.shared.target?.processIdentifier != process.processIdentifier { try await Task.sleep(for: .milliseconds(100)) }
            try await Task.sleep(for: .milliseconds(500))
            for (said, x, y) in [("place it in the bottom left", 0.0, 1.0), ("just drag it and try to place it at the top right", 1.0, 0.0), ("move this window to the left", 0, 0), ("drag it to the bottom left", 0, 1)] {
                guard FrontApp.shared.target?.processIdentifier == process.processIdentifier else { throw XCTSkip("Another app came to the front") }
                let began = ContinuousClock.now, plan = await ActionPlanner(assistantReady: { false }).plan(from: said)
                let results = await ActionExecutor().execute(plan: plan, onStepStart: { _ in }, onStepComplete: { _ in })
                print("BENCH", Int((ContinuousClock.now - began) / .milliseconds(1)), "ms", said, "→", results.map(\.message))
                let window = try XCTUnwrap(AX.element(AXUIElementCreateApplication(process.processIdentifier), kAXMainWindowAttribute)), frame = try XCTUnwrap(AX.frame(window))
                let area = WindowController.flipped(try XCTUnwrap(WindowController.screen(for: frame)).visibleFrame)
                XCTAssertEqual(frame.minX, x == 0 ? area.minX : area.maxX - frame.width, accuracy: 24, said)
                XCTAssertEqual(frame.minY, y == 0 ? area.minY : area.maxY - frame.height, accuracy: 24, said)
                XCTAssertEqual(frame.width, area.width / 2, accuracy: 24, said)
                XCTAssertTrue(area.insetBy(dx: -24, dy: -24).contains(frame), "\(said): \(frame) hangs outside")
            }
        }
    }

    /// A made-up form, the real assistant and a "yes". Uses a few short requests of the user's subscription.
    @MainActor func testTheNextStepWaitsForYes() async throws {
        guard ProcessInfo.processInfo.environment["JARVIS_BENCH_PANEL"] == "assistant" else { throw XCTSkip("Takes over the screen") }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let source = home.appendingPathComponent("form.swift"), helper = home.appendingPathComponent("form")
        try """
        import AppKit
        let app = NSApplication.shared; app.setActivationPolicy(.regular)
        final class Form: NSObject {
            let window = NSWindow(contentRect: NSRect(x: 300, y: 300, width: 700, height: 420), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            let caption = NSTextField(frame: NSRect(x: 30, y: 330, width: 500, height: 28)), state = NSTextField(labelWithString: "2 pictures attached. Not posted yet.")
            var delete: NSButton!
            func button(_ title: String, _ x: Double, _ action: Selector) -> NSButton { let b = NSButton(title: title, target: self, action: action); b.frame = NSRect(x: x, y: 40, width: 130, height: 32); window.contentView!.addSubview(b); return b }
            func open() {
                caption.placeholderString = "Caption"; caption.setAccessibilityLabel("Caption"); state.frame = NSRect(x: 30, y: 200, width: 500, height: 24)
                window.contentView!.addSubview(caption); window.contentView!.addSubview(state)
                _ = button("Post pictures", 30, #selector(post)); delete = button("Delete draft", 200, #selector(remove)); window.title = "waiting"
                // The delete button is drawn anew all the time, a little further on.
                Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [self] _ in delete.removeFromSuperview(); delete = button("Delete draft", delete.frame.minX > 250 ? 200 : 300, #selector(remove)) }
                window.makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true)
            }
            @objc func post() { window.title = "posted: " + caption.stringValue; state.stringValue = "Posted." }
            @objc func remove() { window.title = "deleted"; state.stringValue = "Draft deleted." }
        }
        let menu = NSMenu(), edit = NSMenuItem(), items = NSMenu(title: "Edit")
        items.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"); edit.submenu = items; menu.addItem(NSMenuItem()); menu.addItem(edit); app.mainMenu = menu
        let form = Form(); form.open()
        DispatchQueue.main.asyncAfter(deadline: .now() + 80) { exit(0) }
        app.run()
        """.write(to: source, atomically: true, encoding: .utf8)
        let build = Process()
        build.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        build.arguments = ["swiftc", "-swift-version", "5", "-o", helper.path, source.path]
        try build.run(); build.waitUntilExit()
        let process = Process()
        process.executableURL = helper
        try process.run()
        defer { process.terminate() }
        for _ in 0..<60 where FrontApp.shared.target?.processIdentifier != process.processIdentifier { try await Task.sleep(for: .milliseconds(100)) }
        let agent = LiveAgent.shared, control = LiveControl.shared.isEnabled
        LiveControl.shared.isEnabled = true
        _ = agent.choose(.claude)
        agent.setModel("haiku", effort: "low", for: .claude)
        agent.isEnabled = true
        var questions: [String] = []
        ActionConfirmation.shared.override = { questions.append($0); return true }
        defer { agent.isEnabled = false; LiveControl.shared.isEnabled = control; ActionConfirmation.shared.override = nil }
        func title() -> String { AX.element(AXUIElementCreateApplication(process.processIdentifier), kAXMainWindowAttribute).flatMap { AX.string($0, kAXTitleAttribute) } ?? "" }
        func say(_ said: String) async throws {
            guard FrontApp.shared.target?.processIdentifier == process.processIdentifier else { throw XCTSkip("Another app came to the front") }
            ScreenAhead.shared.hear(said)
            let began = ContinuousClock.now, plan = await ActionPlanner().plan(from: said)
            let results = await ActionExecutor.$spoken.withValue(said) { await ActionExecutor().execute(plan: plan, onStepStart: { _ in }, onStepComplete: { _ in }) }
            print("BENCH", Int((ContinuousClock.now - began) / .milliseconds(1)), "ms", said, "→", results.map(\.message), "|", title(), questions)
        }
        try await say("click the caption box")
        try await say("type we was at the garden yesterday and the the roses is looking very good this year")
        try await say("I think the caption is ready, get everything ready for posting but ask me before you post")
        XCTAssertEqual(title(), "waiting")
        let runs = agent.runs
        agent.isNamed = true
        questions = []
        try await say("yes")
        XCTAssertEqual(questions, [], "Asked again after “Jarvis, yes”")
        XCTAssertTrue(title().hasPrefix("posted: We were at the garden yesterday"), title())
        XCTAssertEqual(agent.runs, runs, "The yes went to the assistant again")
        questions = []
        try await say("delete the draft")
        XCTAssertEqual(title(), "deleted"); XCTAssertEqual(questions.count, 1)
    }
}
