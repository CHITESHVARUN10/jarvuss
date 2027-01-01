import XCTest
@testable import JarvisMacOS

/// What the user says while the assistant works, and prompts recorded beside it.
final class WhileWorkingTests: XCTestCase {
    @MainActor private final class Typist: AgentSession {
        let stream = AsyncStream.makeStream(of: AgentEvent.self)
        var events: AsyncStream<AgentEvent> { stream.stream }
        var asked: [String] = []
        func warm() async {}
        func startTurn(text: String, image: Data?) async { asked.append(text) }
        func cancel() { stream.continuation.yield(.turnFinished) }
        func setModel(_ model: String?, effort: String?) {}
        func models() async -> [AgentModel] { [] }
        func shutdown() {}
        func write(_ text: String) { stream.continuation.yield(.textDelta(text)) }
        func end() { stream.continuation.yield(.turnFinished) }
    }

    @MainActor private func wait(_ why: String, _ done: () -> Bool) async {
        for _ in 0..<300 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(done(), why)
    }

    @MainActor private func working(_ ran: @escaping (String) -> Void) -> (LiveAgent, Typist) {
        let typist = Typist()
        return (LiveAgent(tools: ControlTools(enabled: { true }) { ran($0.description); return ToolReply("ok") }, takeover: { false }, make: { _ in typist }), typist)
    }

    @MainActor func testACorrectionReachesTheRunningRequest() async {
        var ran: [String] = []
        let (agent, typist) = working { ran.append($0) }
        XCTAssertFalse(agent.add("make it 50"), "Nothing runs yet")
        let request = Task { await agent.run("set the volume") }
        await wait("asked") { typist.asked.count == 1 }
        typist.write("@run set volume to 30\n")
        await wait("first step") { ran.count == 1 }
        XCTAssertTrue(agent.add("no make it 50"))
        XCTAssertFalse(agent.add("my password is x"))
        typist.write("@run set volume to 40\n@done Volume is 40.")
        typist.end()
        await wait("asked again") { typist.asked.count == 2 }
        XCTAssertEqual(ran.count, 1, "The steps after the correction do not run")
        XCTAssertTrue(typist.asked[1].contains("The user says now") && typist.asked[1].contains("no make it 50"))
        typist.write("@run set volume to 50\n@done Volume is 50.")
        typist.end()
        let result = await request.value
        XCTAssertEqual(result.message, "Volume is 50.")
        XCTAssertEqual(ran.count, 2)
    }

    @MainActor func testAnAdditionLetsTheWrittenStepsFinish() async {
        var ran: [String] = []
        let (agent, typist) = working { ran.append($0) }
        let request = Task { await agent.run("set the volume") }
        await wait("asked") { typist.asked.count == 1 }
        XCTAssertTrue(agent.add("also pause the music"))
        typist.write("@run set volume to 30\n@done Volume is 30.")
        typist.end()
        await wait("asked again") { typist.asked.count == 2 }
        XCTAssertEqual(ran.count, 1)
        XCTAssertTrue(typist.asked[1].contains("also pause the music"))
        typist.write("@done Both are done.")
        typist.end()
        let result = await request.value
        XCTAssertEqual(result.message, "Both are done.")
    }

    @MainActor func testAnnouncedWorkIsAskedForOnce() async {
        var ran: [String] = []
        let (agent, typist) = working { ran.append($0) }
        let request = Task { await agent.run("set the volume") }
        await wait("asked") { typist.asked.count == 1 }
        typist.write("@done The volume is low. I'll change it next.")
        typist.end()
        await wait("asked again") { typist.asked.count == 2 }
        XCTAssertTrue(typist.asked[1].contains("only announced"))
        typist.write("@run set volume to 30\n@done I'll do more later.")
        typist.end()
        let result = await request.value
        XCTAssertEqual(ran.count, 1)
        XCTAssertEqual(result.message, "I'll do more later.")
        for text in ["The page is blank. I’ll write the template next.", "Next, I will add the table.", "Now let me draw it."] { XCTAssertTrue(LiveAgent.onlyAnnounces(text), text) }
        for text in ["The table is there.", "Shall I send it? I'll do it when you say yes.", "Say yes and I'll send it.", "I'll leave it as it is.", "The note says I'll be late."] { XCTAssertFalse(LiveAgent.onlyAnnounces(text), text) }
    }

    @MainActor func testAWrongToolIsNoticed() {
        let tools = [(5, "Fill With Color"), (6, "Airbrush"), (7, "Rectangle"), (8, "Rounded Rectangle"), (9, "Ellipse")].map { (number: $0.0, label: $0.1) }
        XCTAssertEqual(ControlTools.otherTool("fill tool", at: "Airbrush", among: tools)?.number, 5)
        for (name, label) in [("fill bucket", "Fill With Color"), ("circle", "Ellipse"), ("rectangle tool", "Ellipse"), ("", "Airbrush")] { XCTAssertNil(ControlTools.otherTool(name, at: label, among: tools), name) }
    }

    @MainActor func testOnlyEmptyDocumentsOpenByAddress() {
        XCTAssertEqual(ControlTools.newPage("open https://docs.new")?.absoluteString, "https://docs.new")
        XCTAssertEqual(ControlTools.newPage("go to sheets.new")?.absoluteString, "https://sheets.new")
        for text in ["open https://docs.new/?q=secret", "open docs.new.example.com", "open example.com", "open docs"] { XCTAssertNil(ControlTools.newPage(text), text) }
    }

    func testStopAndWhatFollows() {
        for text in ["stop", "okay stop", "Stop it.", "stop drawing", "wait", "hold on", "that's enough", "never mind"] { XCTAssertEqual(AppState.stopping(text), "", text) }
        XCTAssertEqual(AppState.stopping("stop and make it red"), "make it red")
        XCTAssertEqual(AppState.stopping("Stop that and then open YouTube"), "open youtube")
        for text in ["stop scrolling when you reach the end", "stop the music", "do not stop", "draw a stop sign"] { XCTAssertNil(AppState.stopping(text), text) }
    }

    func testRecordingAPrompt() {
        typealias Opening = PromptRecorder.Opening
        for text in ["record a prompt", "Can you record a prompt for me?", "start recording my prompt", "transcribe this", "okay now record the prompt and transcribe it", "meanwhile record a message",
                     "write a prompt", "Prompt mode.", "turn on prompt mode", "go to prompt mode", "I want to write a big prompt", "help me write a prompt", "make a detailed prompt for me", "start a new prompt"] { XCTAssertEqual(PromptRecorder.opening(text), Opening(), text) }
        for (text, words, place) in [
            ("record a prompt that says fix the login page", "fix the login page", ""),
            ("Write a prompt in T3 code telling that the model works, but the brightness is wrong.", "the model works, but the brightness is wrong.", "T3 code"),
            ("write a prompt in Notes", "", "Notes"), ("write a prompt in t3 code saying add tests", "add tests", "t3 code"),
            ("write a big prompt telling it to fix the login page and keep the colours", "to fix the login page and keep the colours", ""),
            ("write a prompt that fixes the login", "that fixes the login", ""), ("create a prompt about a garden planner app", "about a garden planner app", ""),
            ("write a prompt to sort the list in the order I said", "to sort the list in the order I said", ""),
        ] { XCTAssertEqual(PromptRecorder.opening(text), Opening(words: words, place: place), text) }
        for text in ["record my screen", "open the prompt", "open the command prompt", "what is a prompt", "clear the prompt", "send the prompt", "write a message to Sam", "don't write a prompt", "make that prompt shorter",
                     "write a prompt for this picture", "write a prompt about the error on my screen", "prompt modes are useful"] { XCTAssertNil(PromptRecorder.opening(text), text) }
        XCTAssertEqual(PromptRecorder.ending("and keep the colours as they are. That's it."), "and keep the colours as they are")
        XCTAssertEqual(PromptRecorder.ending("Keep the colours as they are. Done."), "Keep the colours as they are")
        XCTAssertNil(PromptRecorder.ending("check the page when the build is done"))
        XCTAssertEqual([PromptRecorder.patience(words: 0, atOnce: false, assistantIsBusy: false), PromptRecorder.patience(words: 30, atOnce: true, assistantIsBusy: false), PromptRecorder.patience(words: 30, atOnce: false, assistantIsBusy: false), PromptRecorder.patience(words: 30, atOnce: true, assistantIsBusy: true)], [120, 4, 12, 120])
        for text in ["write a big prompt for the garden app telling", "make a detailed prompt saying that the list"] { XCTAssertNotNil(LiveWriting(LiveEndpoint.words(text)), text) }
        for (text, order) in [("done", PromptRecorder.Order.finish), ("okay that's it", .finish), ("stop recording", .finish), ("tidy it up", .tidy), ("done and tidy it", .tidy), ("clean up the prompt", .tidy), ("discard it", .discard), ("cancel the prompt", .discard), ("never mind", .discard), ("scratch that", .takeBack), ("paste it here", .finish), ("end the prompt", .finish)] { XCTAssertEqual(PromptRecorder.order(text), order, text) }
        for text in ["stop the server when it is done", "delete the login page", "cancel the subscription button"] { XCTAssertNil(PromptRecorder.order(text), text) }
    }

    @MainActor func testWhatIsSaidWhileRecording() {
        let recorder = PromptRecorder()
        recorder.start(PromptRecorder.Opening())
        XCTAssertTrue(recorder.take("fix the login page", assistantIsBusy: true))
        XCTAssertTrue(recorder.take("and keep the colours", assistantIsBusy: true))
        XCTAssertFalse(recorder.take("stop", assistantIsBusy: true), "That is for the assistant")
        XCTAssertFalse(recorder.take("Jarvis, make it red", assistantIsBusy: true))
        XCTAssertEqual(recorder.parts, ["fix the login page", "and keep the colours"])
        XCTAssertTrue(recorder.take("scratch that", assistantIsBusy: true))
        XCTAssertEqual(recorder.words, 4)
        recorder.discard()
        XCTAssertFalse(recorder.isOn)
        XCTAssertEqual(LiveWriting.recorded(apple: "fix the log in page now", parakeet: "Fix the login page now."), "Fix the login page now.")
        XCTAssertNil(LiveWriting.recorded(apple: "fix the login page now", parakeet: "Yes."))
    }

    func testAPauseDoesNotCutARecordedSentence() {
        func reason(_ text: String, quiet: Double, recording: Bool = true) -> String? {
            LiveEndpoint.reason(text: text, inSession: true, quietFor: quiet, stableFor: quiet, lasting: 5, isRecording: recording)
        }
        XCTAssertNil(reason("the login page is broken", quiet: 1.3))
        XCTAssertNotNil(reason("the login page is broken", quiet: 1.6))
        XCTAssertNotNil(reason("the login page is broken", quiet: 0.6, recording: false))
        for text in ["done", "okay that's it", "stop", "Jarvis make it red now", "keep the colours as they are. That's it."] { XCTAssertNotNil(reason(text, quiet: 0.6), text) }
    }

    func testARecordedPromptIsCleanWithoutTheAssistant() async {
        let text = await DictationPunctuation.prompt(["Um, the the login page is uh broken.", "Point one.", "Fix it on GitHub.", "Point two.", "I want to, I want to keep the colours."])
        XCTAssertEqual(text, "The login page is broken.\n1. Fix it on GitHub\n2. I want to keep the colours")
    }

    func testTidyingAPromptKeepsItsMeaning() {
        let said = "so um the the login page is broken on small screens fix it and do not change the 3 colours"
        XCTAssertTrue(PromptWriter.keeps(said, in: "The login page is broken on small screens. Fix it.\n- Do not change the 3 colours."))
        XCTAssertFalse(PromptWriter.keeps(said, in: "The login page is broken on small screens. Fix it and change the 3 colours."), "The “not” is gone")
        XCTAssertFalse(PromptWriter.keeps(said, in: "The login page is broken on small screens. Fix it, but do not change the colours."), "The number is gone")
        XCTAssertTrue(PromptWriter.keeps(said, in: "The login page is broken on small screens. Fix it, but do not change the three colours."))
        XCTAssertFalse(PromptWriter.keeps(said, in: "Sure."))
        XCTAssertTrue(PromptWriter.keeps("find a phone for 10,000 rupees please", in: "Find a phone for 10000 rupees."))
        XCTAssertEqual(PromptWriter.text(in: "Here it is <prompt>\nFix it.\n</prompt> done"), "Fix it.")
        XCTAssertNil(PromptWriter.text(in: "I cannot do that."))
    }

    @MainActor func testAPromptIsWrittenApartFromTheRunningTask() async {
        final class Writer: AgentSession {
            let stream = AsyncStream.makeStream(of: AgentEvent.self)
            var events: AsyncStream<AgentEvent> { stream.stream }
            var asked = "", answer: [AgentEvent] = []
            func warm() async {}
            func startTurn(text: String, image: Data?) async { asked = text; XCTAssertNil(image); answer.forEach { stream.continuation.yield($0) } }
            func cancel() {}
            func setModel(_ model: String?, effort: String?) {}
            func models() async -> [AgentModel] { [] }
            func shutdown() { stream.continuation.finish() }
        }
        let good = Writer(), words = "fix the login page and keep the colours the same"
        good.answer = [.textDelta("<prompt>Fix the login page"), .textDelta(" and keep the colours the same.</prompt>"), .turnFinished]
        let written = await PromptWriter(agent: good).write(words)
        XCTAssertEqual(written, "Fix the login page and keep the colours the same.")
        XCTAssertTrue(good.asked.contains(words))
        let broken = Writer()
        broken.answer = [.failed("no limit left")]
        let nothing = await PromptWriter(agent: broken).write(words)
        XCTAssertNil(nothing)
        let silent = await PromptWriter(agent: Writer()).write(words, timeout: 0.2)
        XCTAssertNil(silent)
    }

    @MainActor func testTheWebOpensInTheUsersOwnBrowser() {
        XCTAssertEqual(ControlTools.usualBrowser(.openApp("Safari"), asked: ["compare", "phones"], usual: "Brave Browser"), .openApp("Brave Browser"))
        XCTAssertEqual(ControlTools.usualBrowser(.openApp("Safari"), asked: ["safari"], usual: "Brave Browser"), .openApp("Safari"))
        XCTAssertEqual(ControlTools.usualBrowser(.openApp("Notes"), asked: [], usual: "Brave Browser"), .openApp("Notes"))
        let open = RustPipeline.map(corePrepareCommandPlan(raw: "open the browser").actions ?? [])
        XCTAssertEqual(open.map { ControlTools.usualBrowser($0, asked: [], usual: "Brave Browser") }, [.openApp("Brave Browser")])
        for (text, engine) in [("search google for flights from Pune to Goa", "Google"), ("search youtube for cat videos", "YouTube"), ("search amazon for headphones", "Amazon")] {
            guard case .searchWeb(let found, _)? = RustPipeline.map(corePrepareCommandPlan(raw: text).actions ?? []).first else { XCTFail(text); continue }
            XCTAssertEqual(found, engine, text)
        }
        XCTAssertEqual([ActionExecutor.amazon("IN"), ActionExecutor.amazon("US"), ActionExecutor.amazon(nil)], ["amazon.in", "amazon.com", "amazon.com"])
        for address in ["https://amazon.com", "https://www.amazon.in/"] { XCTAssertTrue(ControlTools.isFrontPage(address), address) }
        for address in ["https://example.com/?q=secret", "https://example.com/a", "https://me:pw@example.com", "file:///etc"] { XCTAssertFalse(ControlTools.isFrontPage(address), address) }
    }

    func testLookingCloser() {
        XCTAssertEqual(AgentStep("@click #204 | Edit Colors")?.target, "#204")
        XCTAssertEqual(AgentStep("@click #4 | #7 | #9")?.several?.count, 3)
        XCTAssertEqual(AgentStep("@zoom 0, 640, 320, 60")?.area, CGRect(x: 0, y: 640, width: 320, height: 60))
        for text in ["@zoom", "@zoom 1,2,3", "@zoom palette", "@zoom 1,2,0,5"] { XCTAssertNil(AgentStep(text), text) }
        XCTAssertEqual([ScreenPicture.ruler(60), ScreenPicture.ruler(320), ScreenPicture.ruler(1280)], [5, 20, 100])
        for (text, blind) in [("@click 12,40 | Pencil", true), ("@click #4", false), ("@drag 1,2 | 30,40", true), ("@stroke 1,2 3,4", true), ("@run new tab", false)] { XCTAssertEqual(AgentStep(text)?.isBlind, blind, text) }
    }
}
