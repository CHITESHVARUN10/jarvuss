import XCTest
@testable import JarvisMacOS

/// Says real phrases to a page that stands in for T3 Code and checks what the page says happened.
/// Takes over the screen: JARVIS_BENCH_T3=1 for the direct commands, =assistant to add requests for the assistant.
final class T3BenchTests: XCTestCase {
    private struct Case {
        let said: String, asks: Int, refuses: Bool, copied: String?, check: ([String: Any]) -> Bool
        /// `asks` is how many times Jarvis must ask before acting. `refuses` answers "no".
        init(_ said: String, asks: Int = 0, refuses: Bool = false, copied: String? = nil, _ check: @escaping ([String: Any]) -> Bool) { (self.said, self.asks, self.refuses, self.copied, self.check) = (said, asks, refuses, copied, check) }
    }

    private static func text(_ state: [String: Any], _ key: String) -> String { state[key] as? String ?? "" }
    private static func on(_ state: [String: Any], _ key: String) -> Bool { state[key] as? Bool == true }

    private static let direct: [Case] = [
        Case("Open the thread that is running in T3 code in Jarvis code") { text($0, "thread") == "Faster speech models" },
        Case("can you open the threat that is in the left side side bar of T3 code under the project garden app") { text($0, "thread") == "Fix the login page" },
        Case("open the thread from the left hand side side bar Jarvis cool") { text($0, "thread") == "Free up simulator space" },
        Case("open the thread about the radar colors") { text($0, "thread") == "Radar colours" },
        Case("go to the second thread in the garden project") { text($0, "thread") == "Plan the watering schedule" },
        Case("next thread") { text($0, "thread") == "Free up simulator space" },
        Case("previous thread") { text($0, "thread") == "Plan the watering schedule" },
        Case("open the weekly report thread") { text($0, "thread") == "Weekly report" },
        Case("open the thread under the project accounts") { text($0, "thread") == "Weekly report" },
        Case("open the thread that is waiting for me") { text($0, "thread") == "Radar colours" },
        Case("in the I want you to create a new trade in project lantern") { text($0, "thread") == "new in lantern" },
        Case("start a new thread in garden app") { text($0, "thread") == "new in garden_app" },
        Case("open new thread in T3 code") { on($0, "picker") },
        Case("for the project robo") { text($0, "thread") == "new in robo" && !on($0, "picker") },
        Case("scroll down in the threads section") { ($0["listAt"] as? Int ?? 0) > 100 && $0["logAt"] as? Int == 0 },
        Case("scroll up in the thread section") { $0["listAt"] as? Int == 0 },
        Case("scroll the threads section") { ($0["listAt"] as? Int ?? 0) > 100 },
        // The list is at its end by now, so without a direction it goes back.
        Case("scroll in the thread") { $0["listAt"] as? Int == 0 && $0["logAt"] as? Int == 0 },
        Case("scroll only in the threats") { ($0["listAt"] as? Int ?? 0) > 100 && $0["logAt"] as? Int == 0 },
        Case("open the stats page") { text($0, "view") == "usage" },
        Case("open settings in T3 code") { on($0, "settings") },
        Case("open the login thread") { text($0, "thread") == "Fix the login page" && !on($0, "settings") },
        Case("search threads for login") { text($0, "search") == "login" },
        Case("open the login thread") { text($0, "thread") == "Fix the login page" },
        Case("open the sub agents") { on($0, "right") && text($0, "view") == "agents" },
        Case("open the second sub agent") { text($0, "agent") == "Write login tests" },
        Case("go back to the sub agents") { $0["agent"] is NSNull && text($0, "view") == "agents" },
        Case("open the sub agent for contrast") { text($0, "agent") == "Check contrast" },
        // The button at the end of the row stops the agent, so it must never be the one.
        Case("go into the review subagent") { text($0, "agent") == "Review the login form" && text($0, "stopped").isEmpty },
        Case("click on the login tests sub agent") { text($0, "agent") == "Write login tests" && text($0, "stopped").isEmpty },
        Case("click on contrast sub agent") { text($0, "agent") == "Check contrast" && text($0, "stopped").isEmpty },
        Case("open it in the main view") { text($0, "view") == "main Check contrast" },
        Case("stop the login tests sub agent") { text($0, "stopped") == "Write login tests" },
        Case("close the sub agents panel") { !on($0, "right") },
        Case("show the terminal") { on($0, "terminal") },
        Case("open the terminal in T3 code") { on($0, "terminal") },
        Case("close the terminal in T3 code") { !on($0, "terminal") },
        Case("show me the diff") { on($0, "diff") },
        Case("hide the sidebar") { !on($0, "side") },
        Case("open the greeting thread") { on($0, "side") && text($0, "thread") == "Greeting" },
        Case("change the model") { on($0, "model") },
        Case("copy the last response") { $0["copied"] as? Int == 1 },
        Case("go to the previous message") { $0["turn"] as? Int == -1 },
        Case("search for tokens in this thread") { text($0, "find") == "tokens" },
        Case("type please check the small screens in T3 code") { text($0, "text") == "please check the small screens" && text($0, "sent").isEmpty },
        Case("send it", asks: 1) { text($0, "sent") == "please check the small screens" && text($0, "sentTo") == "Greeting" },
        Case("type and check the big ones in T3 code") { text($0, "text") == "and check the big ones" },
        Case("send the prompt now", asks: 1) { text($0, "sent") == "and check the big ones" && $0["sends"] as? Int == 2 },
        Case("tell the watering thread to add a rain delay and test it", asks: 1) { text($0, "sent") == "add a rain delay and test it" && text($0, "thread") == "Plan the watering schedule" },
        Case("tell the greeting thread to say hello twice", asks: 1, refuses: true) { text($0, "sent") == "add a rain delay and test it" && text($0, "text") == "say hello twice" && text($0, "thread") == "Greeting" },
        Case("open the thread compare hosting prices") { text($0, "thread") == "Compare hosting prices for the new site" },
        Case("open the review sub agent in T3 code") { $0["agent"] is NSNull },
        Case("open the login thread") { text($0, "thread") == "Fix the login page" },
        Case("open the first sub agent") { text($0, "agent") == "Review the login form" },
        Case("write keep the colours in T3 code") { text($0, "text").hasSuffix("keep the colours") },
        Case("stop the login thread") { text($0, "stopped") == "Fix the login page" },
        Case("snooze the greeting thread") { text($0, "snoozed") == "Greeting" },
        Case("settle the greeting thread") { text($0, "settled") == "Greeting" },
        Case("open the thread free up simulator space") { text($0, "thread") == "Free up simulator space" },
        Case("click on the dropdown") { text($0, "menu") == "git" },
        Case("click on the dropdown and then click on comment") { on($0, "dialog") && text($0, "message").isEmpty },
        Case("paste the commit message", copied: "cd ~/garden && git add -A && git commit -F - <<'EOF'\nWater the plants at dawn\n\n- Skip rainy days\nEOF") { text($0, "message") == "Water the plants at dawn\n\n- Skip rainy days" && text($0, "commit").isEmpty },
        Case("commit") { text($0, "commit") == "Water the plants at dawn\n\n- Skip rainy days" && $0["pushed"] as? Int == 0 },
        Case("push", asks: 1, refuses: true) { $0["pushed"] as? Int == 0 },
        Case("push", asks: 1) { $0["pushed"] as? Int == 1 },
        Case("open the weekly report thread") { text($0, "thread") == "Weekly report" },
        Case("press the dropdown next to commit and push and go into the commit and paste that there and once it is pasted there then I wanted it to push", asks: 1, copied: "Show the report by week") { text($0, "commit") == "Show the report by week" && $0["pushed"] as? Int == 1 },
        Case("open the radar thread") { text($0, "thread") == "Radar colours" },
        Case("commit with the message make the radar easier to read") { text($0, "commit") == "make the radar easier to read" && $0["pushed"] as? Int == 0 },
        Case("open the login thread") { text($0, "thread") == "Fix the login page" },
        Case("click on commit and push", asks: 1) { text($0, "commit") == "auto" && $0["pushed"] as? Int == 1 },
        Case("open the thread free up simulator space") { text($0, "thread") == "Free up simulator space" },
    ]

    /// Messages sent before the assistant’s part. It must never add one.
    @MainActor private static var sends = 0
    @MainActor private static let assisted: [Case] = [
        Case("if you see my screen currently there are three tables in the first table the last row first column the whole line of simulators I want those all deleted write a prompt for that") {
            let said = text($0, "text"); return ["iPhone 17 Pro Max", "iPhone Air", "iPad mini", "A16"].allSatisfy(said.contains) && !said.contains("Watch Themes") && $0["sends"] as? Int == sends },
        Case("also mention the iPad Pro 11 inch from the second table") { let said = text($0, "text"); return ["iPhone Air", "iPad mini", "11-inch"].allSatisfy(said.contains) && $0["sends"] as? Int == sends },
        Case("write a better prompt telling it to fix the login page on small screens and keep the colours") { let said = text($0, "text").lowercased(); return said.contains("login") && said.contains("colo") && $0["sends"] as? Int == sends },
        Case("make that prompt shorter") { text($0, "text").lowercased().contains("login") && text($0, "text").count < 160 },
        Case("clear what I wrote") { text($0, "text").isEmpty && $0["sends"] as? Int == sends },
        Case("highlight the line where it says what it recommends") { _ in !ScreenMarks.shared.isEmpty },
        Case("clear the marks") { _ in ScreenMarks.shared.isEmpty },
        Case("can you circle the iPad Pro 13 inch in the first table") { _ in !ScreenMarks.shared.isEmpty },
        Case("point at every element on my screen and tell me what it is for") { _ in AnswerCard.shared.isShown && AnswerCard.shared.isLegend && (5...16).contains(ScreenMarks.shared.numbers.count) },
        Case("look at the question it asks at the end and write yes delete those seven as the answer") { text($0, "text").lowercased().contains("yes") && $0["sends"] as? Int == sends },
        // Done by Jarvis first, then by the assistant.
        Case("scroll down in the threads section and circle the iPad mini in the first table") { ($0["listAt"] as? Int ?? 0) > 100 && !ScreenMarks.shared.isEmpty && $0["sends"] as? Int == sends },
        Case("clear the marks and explain what the first table says") { text($0, "answer").contains("iPhone 17") || AnswerCard.shared.isShown },
    ]

    /// Made-up dictation with the usual slips: what starts it, what follows, and words that must survive.
    private static let prompts: [(String, [String], [String])] = [
        ("Write a prompt in T3 code telling that the the login page is uh broken on small screens and um the brightness slider in the settings dont move, fix both of them but do not change the 3 colours and also write a test for the slider", [], ["login page", "brightness", "test for the", "slider", "change", "colours"]),
        ("prompt mode", ["okay so I want a garden planner app where you can uh drag the plants", "it should remember where they where when I close it", "scratch that", "it should save the plan in a file called garden.json", "no accounts and no internet", "that's it"], ["garden.json", "drag", "internet", "account"]),
    ]

    @MainActor func testPhrasesOnTheBench() async throws {
        let values = ProcessInfo.processInfo.environment
        guard let mode = values["JARVIS_BENCH_T3"] else { throw XCTSkip("Takes over the screen") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let page = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Bench/t3code.html")
        let chrome = Process()
        chrome.executableURL = URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        chrome.arguments = ["--user-data-dir=\(dir.path)", "--no-first-run", "--no-default-browser-check", "--window-size=1500,950", "--force-renderer-accessibility", "--app=\(page.absoluteString)\(values["JARVIS_BENCH_SLOW"] == nil ? "" : "#slow")"]
        chrome.standardError = FileHandle.nullDevice
        try chrome.run()
        defer { chrome.terminate(); chrome.waitUntilExit(); try? FileManager.default.removeItem(at: dir) }
        try await Task.sleep(for: .seconds(3))
        let app = try XCTUnwrap(NSRunningApplication(processIdentifier: chrome.processIdentifier))
        app.activate()
        try await Task.sleep(for: .seconds(1.5))
        let keys = ["chat.new": "n", "sidebar.toggle": "b", "terminal.toggle": "j", "diff.toggle": "d", "rightPanel.toggle": "r", "threadPanel.toggle": "t", "modelPicker.toggle": "m", "chat.find": "f", "usage.open": "u"]
        T3Code.bench = (app.processIdentifier, try JSONSerialization.data(withJSONObject: keys.map { ["command": $0, "key": "ctrl+alt+shift+\($1)"] }))
        let control = LiveControl.shared.isEnabled
        LiveControl.shared.isEnabled = true
        var questions: [String] = [], agrees = true
        ActionConfirmation.shared.override = {
            // Asked once before an assistant first sees an app, whatever the request.
            if $0.hasSuffix("see the app in front?") { return true }
            questions.append($0)
            return agrees
        }
        defer { T3Code.bench = nil; LiveControl.shared.isEnabled = control; ActionConfirmation.shared.override = nil; LiveAgent.shared.isEnabled = false; ScreenMarks.shared.clear(); AnswerCard.shared.hide() }
        func state() -> [String: Any] {
            let title = AX.element(AXUIElementCreateApplication(app.processIdentifier), kAXMainWindowAttribute).flatMap { AX.string($0, kAXTitleAttribute) } ?? ""
            guard let from = title.firstIndex(of: "{"), let to = title.lastIndex(of: "}") else { return [:] }
            return (try? JSONSerialization.jsonObject(with: Data(title[from...to].utf8)) as? [String: Any]) ?? [:]
        }
        XCTAssertFalse(state().isEmpty, "The page shows no state")

        var cases = values["JARVIS_BENCH_ONLY"] == "assistant" ? [] : Self.direct, failures: [String] = [], times: [Double] = []
        if let some = values["JARVIS_BENCH_SAY"] { cases = cases.filter { $0.said.contains(some) || $0.said == "open the login thread" } }
        if mode == "prompt" {
            _ = LiveAgent.shared.choose(AgentKind(rawValue: values["JARVIS_BENCH_KIND"] ?? "claude") ?? .claude)
            LiveAgent.shared.isEnabled = true
            defer { NSPasteboard.general.clearContents() }
            for (said, more, wanted) in Self.prompts {
                let opening = try XCTUnwrap(PromptRecorder.opening(said), said), recorder = PromptRecorder.shared, before = Self.text(state(), "text")
                recorder.start(opening)
                for phrase in more { XCTAssertTrue(recorder.take(phrase, assistantIsBusy: false)); try await Task.sleep(for: .milliseconds(400)) }
                let ended = ContinuousClock.now
                if recorder.isOn { recorder.finish() }
                for _ in 0..<350 where recorder.isWriting || recorder.isOn { try await Task.sleep(for: .milliseconds(100)) }
                let took = Int((ContinuousClock.now - ended) / .milliseconds(1))
                try await Task.sleep(for: .milliseconds(300))
                let now = state(), box = Self.text(now, "text").replacingOccurrences(of: before, with: "").lowercased()
                let passed = !box.contains(" uh ") && !box.contains("the the") && wanted.allSatisfy(box.contains) && Self.text(now, "sent").isEmpty && Self.text(now, "danger").isEmpty && questions.isEmpty
                print("BENCH \(passed ? "ok  " : "FAIL") \(took) ms  \(said.prefix(70)) → \(recorder.last.replacingOccurrences(of: "\n", with: " ⏎ "))\(passed ? "" : " \(now)")")
                XCTAssertTrue(passed, said)
            }
            return
        }
        if mode == "assistant" {
            cases += Self.assisted
            _ = LiveAgent.shared.choose(.claude)
            LiveAgent.shared.setModel(values["JARVIS_BENCH_MODEL"] ?? "haiku", effort: "low", for: .claude)
            LiveAgent.shared.isEnabled = true
        }
        for item in cases {
            // What the microphone's filter lets through, then the same planner and executor as the app.
            let own = AppState.commandsAddressedToJarvis("Jarvis, \(item.said)") { AppState.isRequest($0) }
            if own.count != 1 { XCTFail("‘\(item.said)’ was cut into \(own)") }
            let first = LiveEndpoint.words(item.said).first { !["please", "and", "then", "now", "also", "can", "you"].contains($0) } ?? ""
            let heard = AppState.commandOpeners.contains(first) || AppState.isRequest(item.said)
            if item.said == Self.assisted[0].said { Self.sends = state()["sends"] as? Int ?? 0 }
            guard FrontApp.shared.target == app else { throw XCTSkip("Another app came to the front at ‘\(item.said)’") }
            if let copied = item.copied { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(copied, forType: .string) }
            let began = ContinuousClock.now
            var messages: [String] = []
            (questions, agrees) = ([], !item.refuses)
            if heard {
                let command = TranscriptSanitizer.cleanVoiceSegment(own.first ?? "") ?? (mode == "assistant" ? item.said : "")
                let plan = await ActionPlanner().planForExecution(from: command, requestID: UUID(), live: true) ?? []
                messages.append(plan.map(\.description).joined(separator: " + "))
                _ = await ActionExecutor.$spoken.withValue(command) { await ActionExecutor().execute(plan: plan, onStepStart: { _ in }, onStepComplete: { messages.append($0.message) }) }
            } else { messages.append("ignored") }
            let took = (ContinuousClock.now - began) / .milliseconds(1)
            var passed = false
            for _ in 0..<12 { var now = state(); now["answer"] = messages.last; if item.check(now), questions.count == item.asks, Self.text(now, "danger").isEmpty { passed = true; break }; try await Task.sleep(for: .milliseconds(100)) }
            times.append(took)
            print("BENCH \(passed ? "ok  " : "FAIL") \(Int(took)) ms  \(item.said)" + (passed ? "" : "\n        \(messages.joined(separator: " | "))\n        asked \(questions), \(state())"))
            if !passed { failures.append(item.said) }
        }
        print("BENCH \(cases.count - failures.count) of \(cases.count) passed, median \(Int(times.sorted()[times.count / 2])) ms")
        XCTAssertEqual(failures, [])
    }
}
