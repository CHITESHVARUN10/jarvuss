import XCTest
@testable import JarvisMacOS

/// Says real phrases to a made-up form and checks what the page itself recorded.
/// Takes over the screen: JARVIS_BENCH_FORM=1 for the direct commands, =assistant to add requests for the assistant.
final class FormBenchTests: XCTestCase {
    private struct Case {
        let said: String, asks: Int, check: ([String: Any]) -> Bool
        init(_ said: String, asks: Int = 0, _ check: @escaping ([String: Any]) -> Bool) { (self.said, self.asks, self.check) = (said, asks, check) }
    }
    private static func text(_ state: [String: Any], _ key: String) -> String { state[key] as? String ?? "" }
    private static func on(_ state: [String: Any], _ key: String) -> Bool { state[key] as? Bool == true }
    private static func clicked(_ state: [String: Any]) -> String { (state["clicked"] as? [String])?.last ?? "" }

    private static let direct: [Case] = [
        Case("in country put India") { text($0, "country") == "India" },
        Case("change the country to United Kingdom") { text($0, "country") == "United Kingdom" },
        Case("select Niger from the country drop down menu") { text($0, "country") == "Niger" },
        Case("enter the country as India") { text($0, "country") == "India" },
        Case("set the country to Atlantis") { text($0, "country") == "India" },
        Case("choose Kerala for state") { text($0, "state") == "Kerala" },
        Case("change the state to Tamil Nadu") { text($0, "state") == "Tamil Nadu" },
        Case("in the school field put Lakeview Engineering College") { text($0, "school") == "Lakeview Engineering College" },
        Case("put the month of September day is 10 and year 2006") { text($0, "month") == "September" && text($0, "day") == "10" && text($0, "year") == "2006" },
        Case("set the date of birth to 21 March 1999") { text($0, "month") == "March" && text($0, "day") == "21" && text($0, "year") == "1999" },
        Case("set the start date to 5 January 2027") { text($0, "start") == "2027-01-05" },
        Case("my first name is Sam") { text($0, "first") == "Sam" },
        Case("enter Rivers in last name") { text($0, "last") == "Rivers" },
        Case("set the first name to Alex and the last name to Stone") { text($0, "first") == "Alex" && text($0, "last") == "Stone" },
        Case("type sam at example dot com in the email field") { text($0, "email") == "sam@example.com" },
        Case("my phone number is nine eight seven six five double four three two one") { text($0, "phone") == "98765443 21".filter { $0 != " " } },
        Case("enter five in quantity") { text($0, "qty") == "5" },
        Case("set the quantity to twenty five") { text($0, "qty") == "25" },
        Case("set the budget to 60") { text($0, "budget") == "60" },
        Case("for the size choose large") { text($0, "size") == "l" },
        Case("select medium") { text($0, "size") == "m" },
        Case("select the courier option") { on($0, "courier") && !on($0, "pick") },
        Case("tick I agree to the terms") { on($0, "terms") },
        Case("check the terms checkbox") { on($0, "terms") },
        Case("untick the newsletter") { !on($0, "news") },
        Case("turn on the notifications") { on($0, "notes") },
        Case("put I like long walks and tea in about you") { text($0, "about") == "I like long walks and tea" },
        Case("search here for running shoes") { text($0, "find") == "running shoes" },
        Case("clear the search field") { text($0, "find").isEmpty },
        Case("enter the OTP 4 8 2 9 1 3", asks: 1) { text($0, "code") == "482913" },
        Case("skip") { clicked($0) == "skip" },
        Case("next") { clicked($0) == "next" && on($0, "dialog") },
        Case("not now") { clicked($0) == "later" && !on($0, "dialog") },
        Case("press next") { clicked($0) == "next" && on($0, "dialog") },
        Case("click on not now") { clicked($0) == "later" && !on($0, "dialog") },
        Case("click on submit", asks: 1) { clicked($0) == "submit" },
    ]

    private static let assisted: [Case] = [
        Case("I live in Japan and I was born on the fourth of July 1990, fill that in the form") { text($0, "country") == "Japan" && text($0, "month") == "July" && text($0, "day") == "4" && text($0, "year") == "1990" },
        Case("I would rather come and get the parcel myself, and give me the biggest size") { on($0, "pick") && text($0, "size") == "l" },
        Case("the school is the one by the riverbank for engineers") { text($0, "school") == "Riverbank Engineering College" },
    ]

    @MainActor func testPhrasesOnTheForm() async throws {
        let values = ProcessInfo.processInfo.environment
        guard let mode = values["JARVIS_BENCH_FORM"] else { throw XCTSkip("Takes over the screen") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let page = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Bench/form.html")
        let chrome = Process()
        chrome.executableURL = URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        chrome.arguments = ["--user-data-dir=\(dir.path)", "--no-first-run", "--no-default-browser-check", "--window-size=1400,950", "--force-renderer-accessibility", "--app=\(page.absoluteString)"]
        chrome.standardError = FileHandle.nullDevice
        try chrome.run()
        defer { chrome.terminate(); chrome.waitUntilExit(); try? FileManager.default.removeItem(at: dir) }
        try await Task.sleep(for: .seconds(3))
        let app = try XCTUnwrap(NSRunningApplication(processIdentifier: chrome.processIdentifier))
        app.activate()
        try await Task.sleep(for: .seconds(1.5))
        let control = LiveControl.shared.isEnabled
        LiveControl.shared.isEnabled = true
        var questions: [String] = []
        ActionConfirmation.shared.override = {
            if $0.hasSuffix("see the app in front?") { return true }
            questions.append($0)
            return true
        }
        defer { LiveControl.shared.isEnabled = control; ActionConfirmation.shared.override = nil; LiveAgent.shared.isEnabled = false }
        func state() -> [String: Any] {
            let title = AX.element(AXUIElementCreateApplication(app.processIdentifier), kAXMainWindowAttribute).flatMap { AX.string($0, kAXTitleAttribute) } ?? ""
            guard let from = title.firstIndex(of: "{"), let to = title.lastIndex(of: "}") else { return [:] }
            return (try? JSONSerialization.jsonObject(with: Data(title[from...to].utf8)) as? [String: Any]) ?? [:]
        }
        XCTAssertFalse(state().isEmpty, "The page shows no state")
        var cases = values["JARVIS_BENCH_ONLY"] == "assistant" ? [] : Self.direct, failures: [String] = [], times: [Double] = []
        if mode == "assistant" {
            cases += Self.assisted
            _ = LiveAgent.shared.choose(values["JARVIS_BENCH_AGENT"] == "antigravity" ? .antigravity : .claude)
            if values["JARVIS_BENCH_AGENT"] == nil { LiveAgent.shared.setModel(values["JARVIS_BENCH_MODEL"] ?? "haiku", effort: "low", for: .claude) }
            LiveAgent.shared.isEnabled = true
            if values["JARVIS_BENCH_TRACE"] != nil { LiveAgent.shared.trace = { print("BENCH   · \($0.prefix(300))") } }
        }
        for item in cases {
            guard FrontApp.shared.target == app else { throw XCTSkip("Another app came to the front at ‘\(item.said)’") }
            questions = []
            var messages: [String] = []
            let began = ContinuousClock.now
            if let code = FormFiller.code(item.said) { messages.append(await DesktopController.shared.perform(code).message) } else {
                let command = TranscriptSanitizer.cleanVoiceSegment(item.said) ?? item.said
                let plan = await ActionPlanner().planForExecution(from: command, requestID: UUID(), live: true) ?? []
                messages.append(plan.map(\.description).joined(separator: " + "))
                _ = await ActionExecutor.$spoken.withValue(command) { await ActionExecutor().execute(plan: plan, onStepStart: { _ in }, onStepComplete: { messages.append($0.message) }) }
            }
            let took = (ContinuousClock.now - began) / .milliseconds(1)
            var passed = false
            for _ in 0..<12 { if item.check(state()), questions.count == item.asks { passed = true; break }; try await Task.sleep(for: .milliseconds(100)) }
            times.append(took)
            print("BENCH \(passed ? "ok  " : "FAIL") \(Int(took)) ms  \(item.said)" + (passed ? "" : "\n        \(messages.joined(separator: " | "))\n        asked \(questions), \(state())"))
            if !passed { failures.append(item.said) }
        }
        print("BENCH \(cases.count - failures.count) of \(cases.count) passed, median \(Int(times.sorted()[times.count / 2])) ms")
        XCTAssertEqual(failures, [])
    }

    func testSearchFieldsAreAskedForSingleWords() {
        XCTAssertEqual(FormFiller.searchWords("the Riverbank engineers school"), ["Riverbank", "engineers"])
        XCTAssertEqual(FormFiller.searchWords("Riverbank"), [])
    }

    @MainActor func testWordsAreWrittenTheWayAFieldWantsThem() {
        let nothing = AXUIElementCreateSystemWide()
        func field(_ label: String) -> FormFiller.Field { .init(element: nothing, kind: .text, label: label, group: "", frame: .zero) }
        for (label, said, wanted) in [("Email address", "sam at example dot com", "sam@example.com"), ("Phone number", "nine eight 76 double five", "987655"), ("Quantity", "twenty five", "25"),
                                      ("Price", "2.5", "2.5"), ("PIN code", "560 001", "560001"), ("About you", "I have two cats", "I have two cats"), ("First name", "Sam", "Sam")] {
            XCTAssertEqual(FormFiller.tidy(said, for: field(label)), wanted, label)
        }
        for label in ["Password", "Card number", "CVV", "Enter PIN", "Account number"] { XCTAssertTrue(FormFiller.isSecret(label), label) }
        for label in ["PIN code", "Phone number", "Verification code"] { XCTAssertFalse(FormFiller.isSecret(label), label) }
        XCTAssertTrue(FormFiller.same("State Kerala", "Kerala"))
        XCTAssertFalse(FormFiller.same("Indonesia", "India"))
    }

    func testAFieldWithoutANameTakesTheWordsBesideIt() {
        let texts = [("Last name", CGRect(x: 10, y: 10, width: 70, height: 16)), ("City", CGRect(x: 10, y: 80, width: 40, height: 16)), ("I agree", CGRect(x: 34, y: 130, width: 60, height: 16))]
        XCTAssertEqual(FormFiller.beside(CGRect(x: 10, y: 30, width: 200, height: 26), .text, texts), "Last name")
        XCTAssertEqual(FormFiller.beside(CGRect(x: 60, y: 76, width: 200, height: 26), .text, texts), "City")
        XCTAssertEqual(FormFiller.beside(CGRect(x: 10, y: 130, width: 16, height: 16), .toggle, texts), "I agree")
        XCTAssertEqual(FormFiller.beside(CGRect(x: 600, y: 400, width: 200, height: 26), .text, texts), "")
    }

    func testCodesStayOutOfTheLogs() {
        for text in ["enter the OTP 4 8 2 9 1 3", "FINAL: 'my code is four eight two nine'", "type 482913 in the verification code"] { XCTAssertTrue(Logger.entersSecret(text), text) }
        for text in ["open the code folder", "VS code", "go to line 4829", "send the code to Sam"] { XCTAssertFalse(Logger.entersSecret(text), text) }
        XCTAssertFalse(Logger.givesSecret("enter the verification code 482913"))
        XCTAssertTrue(Logger.givesSecret("type hunter42 in the password field"))
    }

    func testOrdinaryCommandsAreNeverTakenForAForm() {
        XCTAssertFalse(FormFiller.canReplace([.desktop(DesktopCommand(op: .wifiOn))]))
        XCTAssertFalse(FormFiller.canReplace([.volumeControl(.setLevel(30))]))
        XCTAssertTrue(FormFiller.canReplace(nil))
        XCTAssertNil(ScreenNames.bare("okay"))
        XCTAssertEqual(ScreenNames.bare("Not now."), "not now")
        XCTAssertEqual(AppState.joining("not now", to: "open the settings", gap: 3, sent: true, clear: false), .none)
        XCTAssertEqual(AppState.joining("not that one", to: "open the settings", gap: 3, sent: true, clear: false), .joined("open the settings. Correction: not that one", replaces: true))
    }
}
