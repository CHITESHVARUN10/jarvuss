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
        for text in ["record a prompt", "Can you record a prompt for me?", "start recording my prompt", "transcribe this", "okay now record the prompt and transcribe it", "meanwhile record a message"] { XCTAssertEqual(PromptRecorder.opening(text, busy: false), "", text) }
        XCTAssertEqual(PromptRecorder.opening("record a prompt that says fix the login page", busy: false), "fix the login page")
        for text in ["write a prompt", "record my screen", "write a prompt that fixes the login", "open the prompt"] { XCTAssertNil(PromptRecorder.opening(text, busy: false), text) }
        XCTAssertEqual(PromptRecorder.opening("write a prompt", busy: true), "")
        for (text, order) in [("done", PromptRecorder.Order.finish), ("okay that's it", .finish), ("stop recording", .finish), ("discard it", .discard), ("cancel the prompt", .discard), ("never mind", .discard), ("scratch that", .takeBack)] { XCTAssertEqual(PromptRecorder.order(text), order, text) }
        for text in ["stop the server when it is done", "delete the login page", "cancel the subscription button"] { XCTAssertNil(PromptRecorder.order(text), text) }
    }

    @MainActor func testWhatIsSaidWhileRecording() {
        let recorder = PromptRecorder()
        recorder.start("")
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

    func testLookingCloser() {
        XCTAssertEqual(AgentStep("@click #204 | Edit Colors")?.target, "#204")
        XCTAssertEqual(AgentStep("@click #4 | #7 | #9")?.several?.count, 3)
        XCTAssertEqual(AgentStep("@zoom 0, 640, 320, 60")?.area, CGRect(x: 0, y: 640, width: 320, height: 60))
        for text in ["@zoom", "@zoom 1,2,3", "@zoom palette", "@zoom 1,2,0,5"] { XCTAssertNil(AgentStep(text), text) }
        XCTAssertEqual([ScreenPicture.ruler(60), ScreenPicture.ruler(320), ScreenPicture.ruler(1280)], [5, 20, 100])
        for (text, blind) in [("@click 12,40 | Pencil", true), ("@click #4", false), ("@drag 1,2 | 30,40", true), ("@stroke 1,2 3,4", true), ("@run new tab", false)] { XCTAssertEqual(AgentStep(text)?.isBlind, blind, text) }
    }
}
