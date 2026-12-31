import XCTest
@testable import JarvisMacOS

@MainActor
final class AppCommandsTests: XCTestCase {
    private func request(_ op: String, _ target: String = "", _ detail: String = "") -> AppCommandRequest {
        AppCommandRequest(op: op, target: target, detail: detail, start: 0, end: 0)
    }

    func testMapLinksKeepSpokenTextInOneParameter() throws {
        let place = "A+B & café #3?destination=other"
        for (op, path, key) in [("maps.directions", "/directions", "destination"), ("maps.search", "/search", "query"),
                                ("maps.nearby", "/search", "query")] {
            let url = try XCTUnwrap(AppCommands.mapURL(request(op, place)))
            XCTAssertEqual(url.host, "maps.apple.com")
            XCTAssertEqual(url.path, path)
            XCTAssertTrue(url.absoluteString.contains("%2B"))
            let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(parts.queryItems, [URLQueryItem(name: key, value: place + (op == "maps.nearby" ? " near me" : ""))])
            XCTAssertNil(parts.fragment)
        }
        XCTAssertNil(AppCommands.mapURL(request("maps.search")))
    }

    func testSpokenWordsAreAlwaysArguments() throws {
        let text = #"-e "end tell" & <b>text</b>"#
        for op in ["notes.create", "notes.find", "notes.open", "tabs.find", "mail.draft"] {
            let script = try XCTUnwrap(AppCommands.script(request(op, text, "untrusted subject"), running: [.safari]))
            XCTAssertTrue(script.source.hasPrefix("on run argv"))
            XCTAssertFalse(script.source.contains(text))
            XCTAssertFalse(script.source.contains("untrusted subject"))
            XCTAssertEqual(script.arguments.first, op == "notes.create" ? #"-e "end tell" &amp; &lt;b&gt;text&lt;/b&gt;"# : text)
            if op == "mail.draft" {
                XCTAssertEqual(script.arguments.last, "untrusted subject")
                XCTAssertTrue(script.source.contains("visible:true"))
                XCTAssertFalse(script.source.lowercased().contains("send"))
            }
        }
    }

    func testNoteTitleMatchingAndReadback() throws {
        let open = try XCTUnwrap(AppCommands.script(request("notes.open", "Trip")))
        let find = try XCTUnwrap(AppCommands.script(request("notes.find", "Trip")))
        XCTAssertTrue(open.source.contains("whose name is queryText"))
        XCTAssertTrue(find.source.contains("whose name contains queryText"))
        XCTAssertTrue(open.source.contains("if (count of hits) is 1 then"))
        let create = request("notes.create", "Trip")
        XCTAssertTrue(try XCTUnwrap(AppCommands.script(create)).source.contains("plaintext of newNote"))
        XCTAssertEqual(AppCommands.scriptResult(create, reply: "Trip", message: "Done").verification, .verified)
        XCTAssertFalse(AppCommands.scriptResult(create, reply: "ok", message: "Done").success)
    }

    func testAmbiguousMatchesNeverReportSuccess() {
        for op in ["notes.open", "tabs.find"] {
            let c = request(op, "Plan")
            let reply = AppCommands.scriptResult(c, reply: "many\nPlan A\nPlan B", message: "Done")
            XCTAssertFalse(reply.success)
            XCTAssertTrue(reply.message.contains("Plan A\nPlan B"))
            XCTAssertFalse(AppCommands.scriptResult(c, reply: "none", message: "Done").success)
            XCTAssertEqual(AppCommands.scriptResult(c, reply: "ok", message: "Done").verification, .submitted)
        }
    }

    func testTabSelectionWaitsForEveryRunningBrowser() throws {
        let c = request("tabs.find", "music")
        XCTAssertNil(AppCommands.script(c))
        let source = try XCTUnwrap(AppCommands.script(c, running: [.brave, .safari, .chrome])).source
        // Every tab is looked at before one is chosen, and the next match is taken instead of a question.
        let parts = source.components(separatedBy: "if hitCount is 0 then return")
        XCTAssertEqual(parts.count, 2)
        XCTAssertTrue(parts[0].contains("if i > nowAt then set tabRank to 1"))
        XCTAssertFalse(parts[0].contains("activate"))
        for id in ["com.brave.Browser", "com.apple.Safari", "com.google.Chrome"] {
            XCTAssertTrue(parts[0].contains(id))
        }
        XCTAssertTrue(parts.last?.contains("set current tab") == true)
        XCTAssertTrue(parts.last?.contains("set active tab index") == true)
        XCTAssertTrue(parts.last?.contains("is not savedURL") == true)
        XCTAssertFalse(source.contains("JavaScript"))
        let front = try XCTUnwrap(AppCommands.script(c, front: "com.brave.Browser", running: [.safari, .brave])).source
        XCTAssertLessThan(try XCTUnwrap(front.range(of: "com.brave.Browser")).lowerBound, try XCTUnwrap(front.range(of: "com.apple.Safari")).lowerBound)
        XCTAssertTrue(AppCommands.scriptResult(c, reply: "ok 1", message: "Switched").verification == .verified)
        XCTAssertTrue(AppCommands.scriptResult(c, reply: "ok 3", message: "Switched").message.contains("3 tabs"))
    }

    func testFrontApplicationGuards() throws {
        for op in ["slides.start", "slides.next", "slides.previous"] {
            XCTAssertNil(AppCommands.script(request(op), front: "com.apple.Safari"))
            let keynote = try XCTUnwrap(AppCommands.script(request(op), front: "com.apple.iWork.Keynote"))
            let powerpoint = try XCTUnwrap(AppCommands.script(request(op), front: "com.microsoft.Powerpoint"))
            XCTAssertTrue(keynote.source.contains("Keynote"))
            XCTAssertTrue(powerpoint.source.contains("active presentation"))
        }
        XCTAssertNil(AppCommands.script(request("safari.reading"), front: "com.google.Chrome"))
        XCTAssertNotNil(AppCommands.script(request("safari.reading"), front: "com.apple.Safari"))
    }

    func testCodeUsesALocalDocumentAndOneNumericLine() {
        let document = "file:///tmp/test%20file.swift"
        XCTAssertEqual(AppCommands.lineArguments(document: document, line: "40"), ["--reuse-window", "--goto", "/tmp/test file.swift:40"])
        for line in ["", "-1", "0", "40 --help", "40:8"] {
            XCTAssertNil(AppCommands.lineArguments(document: document, line: line))
        }
        XCTAssertNil(AppCommands.lineArguments(document: "https://example.org", line: "40"))
        XCTAssertNil(AppCommands.lineArguments(document: "file://other/tmp/file", line: "40"))
        XCTAssertNil(AppCommands.lineArguments(document: "file:///Test.app/Contents/workbench.html", line: "40"))
    }

    func testTodayIsNotOverdueForDateOnlyReminders() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let day = Date(timeIntervalSince1970: 0)
        let noon = day.addingTimeInterval(43_200)
        XCTAssertFalse(AppCommands.isDue(day, allDay: true, start: nil, end: noon, calendar: cal))
        XCTAssertTrue(AppCommands.isDue(day, allDay: false, start: nil, end: noon, calendar: cal))
        XCTAssertTrue(AppCommands.isDue(day, allDay: true, start: day, end: noon, calendar: cal))
        XCTAssertFalse(AppCommands.isDue(noon, allDay: false, start: day, end: noon, calendar: cal))
        XCTAssertTrue(AppCommands.stamp(noon, allDay: true).contains("all day"))
    }

    func testSummaryAndUnclearTime() async {
        XCTAssertEqual(AppCommands.summary([], empty: "None"), "None")
        XCTAssertTrue(AppCommands.summary((1...10).map(String.init), empty: "None").hasSuffix("And 4 more."))
        let result = await AppCommands.perform(request("reminders.add", "check the oven", ""))
        XCTAssertFalse(result.success)
        XCTAssertTrue(result.message.contains("what time"))
    }
}
