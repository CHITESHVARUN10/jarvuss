import Vision
import XCTest
@testable import JarvisMacOS

/// Search results, tabs, a drawing program and a document, on made-up pages.
/// Takes over the screen: JARVIS_BENCH_PAGES=1 for the direct commands, =assistant for the requests that need the assistant.
final class PagesBenchTests: XCTestCase {
    @MainActor private final class Browser {
        let app: NSRunningApplication, chrome = Process(), server = Process(), dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        init(_ addresses: [String], isLocal: Bool = true, name: String = "Google Chrome") async throws {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var rules: [String] = []
            if isLocal {
                let make = Process(), page = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Bench/serve.py").path
                make.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
                make.arguments = ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=localhost", "-keyout", dir.path + "/key.pem", "-out", dir.path + "/cert.pem"]
                make.standardError = FileHandle.nullDevice
                try make.run()
                make.waitUntilExit()
                let output = Pipe()
                server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                server.arguments = [page, dir.path + "/cert.pem", dir.path + "/key.pem"]
                server.standardOutput = output
                try server.run()
                let port = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                // Every address leads to this Mac, so nothing reaches a real website.
                rules = ["--host-resolver-rules=MAP * 127.0.0.1:\(port)", "--ignore-certificate-errors"]
            }
            chrome.executableURL = URL(fileURLWithPath: "/Applications/\(name).app/Contents/MacOS/\(name)")
            chrome.arguments = ["--user-data-dir=\(dir.path)/profile", "--no-first-run", "--no-default-browser-check", "--window-size=1300,900", "--force-renderer-accessibility", "--disable-search-engine-choice-screen"] + rules + addresses
            chrome.standardError = FileHandle.nullDevice
            try chrome.run()
            try await Task.sleep(for: .seconds(4))
            app = try XCTUnwrap(NSRunningApplication(processIdentifier: chrome.processIdentifier))
            app.activate()
            try await Task.sleep(for: .seconds(1.5))
        }
        func close() {
            chrome.terminate(); chrome.waitUntilExit()
            if server.isRunning { server.terminate() }
            try? FileManager.default.removeItem(at: dir)
        }
        var title: String { AX.element(AXUIElementCreateApplication(app.processIdentifier), kAXMainWindowAttribute).flatMap { AX.string($0, kAXTitleAttribute) } ?? "" }
        var state: [String: Any] {
            guard let from = title.firstIndex(of: "{"), let to = title.lastIndex(of: "}") else { return [:] }
            return (try? JSONSerialization.jsonObject(with: Data(title[from...to].utf8)) as? [String: Any]) ?? [:]
        }
        func number(_ key: String) -> Int { (state[key] as? NSNumber)?.intValue ?? -1 }
        func tabs() async -> Int { await UndoJournal.tabs(app).all.count }
    }

    @MainActor private var questions: [String] { get { Self.asked } set { Self.asked = newValue } }
    @MainActor private static var asked: [String] = []

    @MainActor private func say(_ text: String) async -> String {
        questions = []
        let command = TranscriptSanitizer.cleanVoiceSegment(text) ?? text, plan = await ActionPlanner().planForExecution(from: command, requestID: UUID(), live: true) ?? []
        var said = plan.map(\.description).joined(separator: " + ")
        _ = await ActionExecutor.$spoken.withValue(command) { await ActionExecutor().execute(plan: plan, onStepStart: { _ in }, onStepComplete: { said += " | \($0.message)" }) }
        return said
    }

    @MainActor private func check(_ text: String, in browser: Browser, asks: Int = 0, waits: Int = 15, _ good: () async -> Bool) async throws {
        if let only = ProcessInfo.processInfo.environment["JARVIS_BENCH_SAY"], !text.contains(only) { return }
        guard FrontApp.shared.target == browser.app else { throw XCTSkip("Another app came to the front") }
        let start = ContinuousClock.now, said = await say(text), took = Int((ContinuousClock.now - start) / .milliseconds(1))
        var passed = false
        for _ in 0..<waits where !passed { passed = await good(); if !passed { try await Task.sleep(for: .milliseconds(100)) } }
        let fine = passed && questions.count <= asks
        print("BENCH \(fine ? "ok  " : "FAIL") \(took) ms \(text): \(browser.title.prefix(170)), \(await browser.tabs()) tabs, asked \(questions)\(fine && took < 9000 ? "" : "\n        " + said)")
        XCTAssertTrue(fine, text)
    }

    @MainActor private func prepared() throws -> String {
        guard let mode = ProcessInfo.processInfo.environment["JARVIS_BENCH_PAGES"] else { throw XCTSkip("Takes over the screen") }
        let control = LiveControl.shared.isEnabled, places = TrustedPlaces.all
        LiveControl.shared.isEnabled = true
        TrustedPlaces.forget()
        ActionConfirmation.shared.override = { if !$0.hasSuffix("see the app in front?") { Self.asked.append($0) }; return true }
        addTeardownBlock { @MainActor in
            LiveControl.shared.isEnabled = control
            TrustedPlaces.forget()
            places.forEach(TrustedPlaces.trust)
            ActionConfirmation.shared.override = nil
            LiveAgent.shared.isEnabled = false
            ScreenMarks.shared.clear()
        }
        return mode
    }

    @MainActor func testResultsAndTabs() async throws {
        _ = try prepared()
        let results = "https://www.google.com/search?q=paint+website"
        let browser = try await Browser([results])
        defer { browser.close() }
        func back() async throws { _ = await KeySender.press("cmd+["); for _ in 0..<20 where !browser.title.contains("Search") { try await Task.sleep(for: .milliseconds(100)) }; try await Task.sleep(for: .milliseconds(600)) }
        for (text, site) in [("open the first link", "first.test"), ("click on the first result", "first.test"), ("open the second link", "docsabout.test"), ("click on Google Docs", "docsabout.test"), ("open the third result", "third.test")] {
            try await check(text, in: browser) { browser.title.contains(site) }
            try await back()
        }
        try await check("open the first link", in: browser) { browser.title.contains("first.test") }
        try await check("click on switch accounts", in: browser) { let count = await browser.tabs(); return browser.title.contains("opened.test") && count == 2 }
        try await check("go back", in: browser) { let count = await browser.tabs(); return browser.title.contains("first.test") && count == 1 }
        try await check("go back", in: browser) { let count = await browser.tabs(); return browser.title.contains("Search") && count == 1 }
        for _ in 0..<3 { _ = await KeySender.press("cmd+t"); try await Task.sleep(for: .milliseconds(500)) }
        AXUIElementPerformAction(try await XCTUnwrapAsync(await UndoJournal.tabs(browser.app).all.first), kAXPressAction as CFString)
        try await Task.sleep(for: .milliseconds(500))
        try await check("close all the other tabs", in: browser) { let count = await browser.tabs(); return browser.title.contains("Search") && count == 1 }
    }

    /// "The first link" of a page like Brave's, and what a click just opened.
    @MainActor func testTheFirstLinkAndTheMenuThatJustOpened() async throws {
        let mode = try prepared()
        do {
            let browser = try await Browser(["https://search.brave.com/search?q=keynote+music"])
            defer { browser.close() }
            try await check("open first link", in: browser) { browser.title.contains("first.test") }
            try await check("go back", in: browser) { browser.title.contains("Brave Search") }
            try await check("open the second result", in: browser) { browser.title.contains("second.test") }
            try await check("go back", in: browser) { browser.title.contains("Brave Search") }
            try await check("open the tunes link", in: browser) { browser.title.contains("first.test") }
        }
        let browser = try await Browser(["https://music.test/"])
        defer { browser.close() }
        try await check("open my profile", in: browser) { browser.title.contains("Profile page") }
        try await check("click on my profile picture", in: browser) { await JustOpened.shared.match("account") != nil }
        try await check("open account", in: browser) { browser.title.contains("Account page") }
        try await check("click on my profile picture", in: browser) { await JustOpened.shared.match("settings") != nil }
        try await check("open settings", in: browser) { browser.title.contains("Settings page") }
        try await check("click on my profile picture", in: browser) { await JustOpened.shared.match("accounts") != nil }
        try await check("account", in: browser) { browser.title.contains("Account page") }
        guard mode == "assistant" else { return }
        useAssistant()
        try await check("I would like to see the songs I heard lately, that is behind my picture", in: browser, asks: 1) { browser.title.contains("Recents page") }
        try await check("take me to the page where I can see my own profile", in: browser) { browser.title.contains("Profile page") }
    }

    private func XCTUnwrapAsync<T>(_ value: T?) async throws -> T { try XCTUnwrap(value) }

    @MainActor private func useAssistant() {
        _ = LiveAgent.shared.choose(.claude)
        LiveAgent.shared.setModel(ProcessInfo.processInfo.environment["JARVIS_BENCH_MODEL"] ?? "haiku", effort: "low", for: .claude)
        LiveAgent.shared.isEnabled = true
        if ProcessInfo.processInfo.environment["JARVIS_BENCH_TRACE"] != nil { LiveAgent.shared.trace = { print("BENCH   · \($0.prefix(220))") } }
    }

    @MainActor func testTheAssistantUsesTheToolsOfAPaintProgram() async throws {
        guard try prepared() == "assistant" else { throw XCTSkip("Needs the assistant") }
        let browser = try await Browser(["https://paint.test/"])
        defer { browser.close() }
        useAssistant()
        try await check("draw a house using the tools of the canvas", in: browser, asks: 1) { browser.number("n") >= 4 && ScreenMarks.shared.isEmpty }
        let before = browser.number("n")
        try await check("continue to draw, add a sun and a tree", in: browser) { browser.number("n") > before && ScreenMarks.shared.isEmpty }
        let width = browser.number("w")
        try await check("can you resize the canvas so that it is wider", in: browser) { browser.number("w") > width + 20 }
    }

    @MainActor func testTheAssistantWritesADocument() async throws {
        guard try prepared() == "assistant" else { throw XCTSkip("Needs the assistant") }
        let browser = try await Browser(["https://docs.google.com/document/d/made-up/edit"])
        defer { browser.close() }
        useAssistant()
        try await check("create a template document for a sales report, use graphs and tables and numerical values", in: browser, asks: 1) {
            browser.number("tables") >= 1 && browser.number("rows") >= 4 && browser.number("images") >= 1 && browser.number("heads") >= 2 && browser.number("twice") == 0 && browser.number("images") <= 3 && (browser.state["raw"] as? Bool) == false
        }
        let tables = browser.number("tables")
        try await check("now add a table with the top three customers at the end", in: browser, asks: 1) { browser.number("tables") == tables + 1 && browser.number("twice") == 0 }
        try await check("clear the whole document", in: browser) { browser.number("heads") == 0 && browser.number("tables") == 0 }
    }

    /// JARVIS_BENCH_SEARCH=1 opens real search pages, in new profiles, and asks for the first link.
    @MainActor func testTheFirstLinkOfARealSearch() async throws {
        guard ProcessInfo.processInfo.environment["JARVIS_BENCH_SEARCH"] != nil else { throw XCTSkip("Opens real websites") }
        _ = try prepared()
        for (name, address) in [("Brave Browser", "https://search.brave.com/search?q=Spotify&source=desktop"), ("Google Chrome", "https://www.google.com/search?q=Spotify"), ("Google Chrome", "https://duckduckgo.com/?q=Spotify"), ("Google Chrome", "https://www.bing.com/search?q=Spotify")] {
            if let only = ProcessInfo.processInfo.environment["JARVIS_BENCH_ENGINE"], !address.contains(only) { continue }
            let browser = try await Browser([address], isLocal: false, name: name)
            defer { browser.close() }
            print("BENCH   address \(await WebPage.address(browser.app)?.absoluteString ?? "none")")
            // Google may ask new profiles for a consent or a check first. That page has no results.
            guard WebPage.isResults(await WebPage.address(browser.app)) else { print("BENCH   no results page for \(address)"); continue }
            // A search engine may ask whether a new profile is a person. That is not for Jarvis to answer.
            if await LinkOpener.visible(in: browser.app).contains(where: { $0.url.path().contains("captcha") }) { print("BENCH   \(address) asks for a check first, not tested"); continue }
            for entry in await PageEntries.visible("result", in: browser.app).prefix(4) { print("BENCH   result \(entry.item.role) \(entry.item.label.prefix(70)) \(entry.frame)") }
            for note in await LinkOpener.visible(in: browser.app, written: false) where note.item.role != "AXLink" { print("BENCH   note \(note.name) \(note.item.frame)") }
            for link in await LinkOpener.visible(in: browser.app).prefix(20) { print("BENCH   link \(link.name.prefix(50)) \(link.url.absoluteString.prefix(70)) \(link.item.frame)") }
            // Bing may put other pages first, but never its own.
            try await check("open first link", in: browser, waits: 80) { let host = await WebPage.address(browser.app)?.host() ?? ""; return address.contains("bing") ? !host.isEmpty && !host.contains("bing.com") : host.contains("spotify.com") }
            print("BENCH \(await WebPage.address(browser.app)?.query()?.contains("utm_") == true ? "FAIL an advertisement" : "ok no advertisement")")
            for link in await LinkOpener.visible(in: browser.app, written: false).prefix(25) { print("BENCH   after \(link.headline?.prefix(50) ?? "-") | \(link.name.prefix(40)) \(link.url.absoluteString.prefix(60)) \(link.item.frame)") }
        }
    }

    /// Spotlight keeps its words to itself, so this reads them from a picture of where it opens.
    @MainActor func testASearchInSpotlight() async throws {
        _ = try prepared()
        for (word, isOpen) in [("calculator", false), ("weather", true)] {
            let said = await say("search for \(word) in spotlight")
            var seen = ""
            // It can take a moment to appear.
            for _ in 0..<4 where !seen.contains(word.dropLast()) {
                try await Task.sleep(for: .milliseconds(500))
                if FrontApp.shared.overlay != nil, let screen = NSScreen.screens.first?.frame {
                    let file = FileManager.default.temporaryDirectory.appending(path: "spotlight-bench.png")
                    defer { try? FileManager.default.removeItem(at: file) }
                    let shot = try Process.run(URL(fileURLWithPath: "/usr/sbin/screencapture"), arguments: ["-x", "-R", "\(Int(screen.width / 2) - 240),\(Int(screen.height * 0.22)),480,110", file.path()])
                    shot.waitUntilExit()
                    let request = VNRecognizeTextRequest()
                    try VNImageRequestHandler(url: file).perform([request])
                    seen = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ").lowercased()
                }
            }
            // The caret can change how the last letter reads.
            let fine = seen.components(separatedBy: word.dropLast()).count == 2 && !(isOpen && seen.contains("calculator"))
            print("BENCH \(fine ? "ok  " : "FAIL") spotlight shows ‘\(seen.prefix(60))’\n        \(said)")
            XCTAssertTrue(fine)
        }
        _ = await DesktopController.shared.perform(DesktopCommand(op: .closePanel, target: "spotlight"))
    }

    /// JARVIS_BENCH_PAINT holds the address of a public paint program.
    @MainActor func testARealPaintProgram() async throws {
        guard let address = ProcessInfo.processInfo.environment["JARVIS_BENCH_PAINT"] else { throw XCTSkip("Opens a website") }
        _ = try prepared()
        let browser = try await Browser([address], isLocal: false)
        defer { browser.close() }
        useAssistant()
        for text in ["draw a house using the tools of the canvas", "can you make the canvas larger by dragging its corner", "now draw a scenery in this canvas with its tools, with a yellow sun, a green hill and a red house", "clear the drawings from this canvas"] where ProcessInfo.processInfo.environment["JARVIS_BENCH_SAY"].map(text.contains) ?? true {
            let start = ContinuousClock.now, said = await say(text)
            print("BENCH site \(Int((ContinuousClock.now - start) / .seconds(1))) s \(text), asked \(questions)\n        \(said)")
            try await Task.sleep(for: .seconds(1))
            if let folder = ProcessInfo.processInfo.environment["JARVIS_BENCH_SHOTS"] {
                try Process.run(URL(fileURLWithPath: "/usr/sbin/screencapture"), arguments: ["-x", "\(folder)/paint-\(text.count).png"]).waitUntilExit()
            }
        }
    }

    @MainActor func testTheUserSpeaksWhileItDraws() async throws {
        guard try prepared() == "assistant" else { throw XCTSkip("Needs the assistant") }
        let browser = try await Browser(["https://paint.test/"])
        defer { browser.close() }
        useAssistant()
        let task = Task { await say("draw a house using the tools of the canvas") }
        for _ in 0..<300 where browser.number("n") < 2 { try await Task.sleep(for: .milliseconds(100)) }
        let taken = LiveAgent.shared.add("also make the canvas wider")
        let start = ContinuousClock.now, width = browser.number("w"), said = await task.value
        try await Task.sleep(for: .milliseconds(300))
        let fine = taken && browser.number("w") > width + 20 && browser.number("n") >= 4
        print("BENCH \(fine ? "ok  " : "FAIL") \(Int((ContinuousClock.now - start) / .milliseconds(1))) ms spoken to while drawing: \(browser.title.prefix(170))\n        \(said)")
        XCTAssertTrue(fine)
    }

    // MARK: - Without a screen

    func testAPartOfADocumentBecomesRealHeadingsListsAndTables() {
        let text = #"# Sales \n Up **12%** on *last* year \n - North \n - South \n | Month | Sales | \n |---|---| \n | Jan | 120 | \n | Feb | <150> | \n 1. One"#
        XCTAssertEqual(RichPaste.blocks(text), [.heading(1, "Sales"), .paragraph("Up **12%** on *last* year"), .bullets(["North", "South"]), .table([["Month", "Sales"], ["Jan", "120"], ["Feb", "<150>"]]), .numbers(["One"])])
        let html = RichPaste.html(text)
        for part in ["<h1>Sales</h1>", "<b>12%</b>", "<i>last</i>", "<li>South</li>", "<b>Month</b>", "&lt;150&gt;", "<ol><li>One</li></ol>"] { XCTAssertTrue(html.contains(part), part) }
        XCTAssertFalse(html.contains("---"))
        XCTAssertTrue(RichPaste.plain(text).contains("Jan\t120"))
    }

    @MainActor func testChartsNeedNumbers() throws {
        let chart = try XCTUnwrap(RichPaste.chart("bar | Sales | Jan=1,200 | Feb=$150.5"))
        XCTAssertEqual(chart.points.map(\.value), [1200, 150.5])
        XCTAssertNotNil(RichPaste.picture(chart))
        for text in ["bar | Sales | Jan=12", "bar | Sales | Jan | Feb=2", "area | Sales | Jan=1 | Feb=2", "pie | Sales | Jan=-1 | Feb=2"] { XCTAssertNil(RichPaste.chart(text), text) }
    }

    func testAChangeElsewhereInTheWindowDoesNotCount() {
        var now = [UInt8](repeating: 0, count: 100 * 100)
        let before = now
        for index in 9_000..<9_100 { now[index] = 200 } // Row 90 of 100, at half size.
        XCTAssertTrue(ScreenPicture.differs(before, now))
        XCTAssertTrue(ScreenPicture.differs(before, now, width: 200, area: CGRect(x: 0, y: 150, width: 200, height: 50)))
        XCTAssertFalse(ScreenPicture.differs(before, now, width: 200, area: CGRect(x: 0, y: 0, width: 200, height: 150)))
        var pale = before.map { _ in UInt8(255) }
        let white = pale
        for index in 5_010..<5_040 { pale[index] = 238 } // A thin yellow line.
        XCTAssertTrue(ScreenPicture.differs(white, pale, width: 200, area: CGRect(x: 0, y: 80, width: 200, height: 60)))
    }

    func testWhichPageThisIs() {
        for text in ["https://www.google.com/search?q=a", "https://google.co.in/search?q=a", "https://duckduckgo.com/?q=a", "https://www.bing.com/search?q=a"] { XCTAssertTrue(WebPage.isResults(URL(string: text)), text) }
        for text in ["https://search.brave.com/search?q=a&source=desktop"] { XCTAssertTrue(WebPage.isResults(URL(string: text)), text) }
        for text in ["https://www.google.com/", "https://docs.google.com/search", "https://google.com.evil.example/search?q=a", "https://example.com/search?q=a"] { XCTAssertFalse(WebPage.isResults(URL(string: text)), text) }
        XCTAssertTrue(WebPage.isDocument(URL(string: "https://docs.google.com/document/d/x/edit")))
        for text in ["https://docs.google.com/forms/d/x", "https://mail.google.com/document/"] { XCTAssertFalse(WebPage.isDocument(URL(string: text)), text) }
    }

    func testBigStepsStillAskWhereTheUserAllowedClicks() {
        for word in ["Send button", "Delete", "Pay now", "Place order", "Post", "Log out", "Publish"] { XCTAssertTrue(TrustedPlaces.soundsRisky(word), word) }
        for word in ["Pencil", "Rectangle tool", "red colour", "canvas corner", "Insert menu", "Bold"] { XCTAssertFalse(TrustedPlaces.soundsRisky(word), word) }
    }

    @MainActor func testDrawingInTheAppAndNotOverIt() {
        for text in ["draw a house using the tools of the canvas", "draw a tree in paint", "use the brush and draw a cat"] { XCTAssertTrue(ControlTools.drawsInApp(text, before: false), text) }
        for text in ["draw a house", "circle the save button"] { XCTAssertFalse(ControlTools.drawsInApp(text, before: false), text) }
        XCTAssertTrue(ControlTools.drawsInApp("continue to draw", before: true))
        XCTAssertFalse(ControlTools.drawsInApp("draw a house", before: true))
    }

    func testTheNewStepsAreRead() {
        XCTAssertEqual(AgentStep("@stroke 10,20 30,40 ; 5,5 6,6 7,7")?.strokes?.map(\.count), [2, 3])
        for text in ["@stroke 10,20", "@stroke house", "@document", "@chart"] { XCTAssertNil(AgentStep(text), text) }
        XCTAssertEqual(AgentStep(#"@document # Title\n| a | b |"#)?.target, #"# Title\n| a | b |"#)
        XCTAssertEqual(AgentStep("@chart bar | T | a=1 | b=2")?.target, "bar | T | a=1 | b=2")
    }
}
