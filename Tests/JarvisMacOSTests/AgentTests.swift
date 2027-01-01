import XCTest
import ApplicationServices
@testable import JarvisMacOS

@MainActor
final class AgentTests: XCTestCase {
    private func fake(_ mode: String = "normal") throws -> CodexAgent {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let program = dir.appendingPathComponent(mode)
        try Self.script.write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
        let agent = CodexAgent(executable: program)
        let timeout = Task {
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { XCTFail("Agent timed out"); agent.shutdown() }
        }
        addTeardownBlock { @MainActor in
            timeout.cancel()
            agent.shutdown()
            try? FileManager.default.removeItem(at: dir)
        }
        return agent
    }

    func testWarmStreamingModelsAndRefusedRequests() async throws {
        let agent = try fake()
        var events = agent.events.makeAsyncIterator()
        await agent.warm()
        let models = await agent.models()
        XCTAssertEqual(models, [AgentModel(id: "small", name: "Small", efforts: ["low", "high"]), AgentModel(id: "large", name: "large")])
        agent.setModel("small", effort: "high")
        await agent.startTurn(text: "stream")
        guard case .textDelta("👋") = await events.next() else { return XCTFail("Missing split delta") }
        guard case .textDelta("there") = await events.next(), case .textDelta("\n") = await events.next(),
              case .turnFinished = await events.next() else { return XCTFail("Requests were not refused") }
        await agent.startTurn(text: "reuse")
        guard case .turnFinished = await events.next() else { return XCTFail("Thread was not reused") }
    }

    func testCancelIgnoresLateText() async throws {
        let agent = try fake()
        var events = agent.events.makeAsyncIterator()
        await agent.startTurn(text: "wait")
        agent.cancel()
        guard case .turnFinished = await events.next() else { return XCTFail("Did not stop") }
        await agent.startTurn(text: "after cancel")
        guard case .turnFinished = await events.next() else { return XCTFail("Stale event escaped") }
    }

    func testCrashRestartsWithoutReplayingTurn() async throws {
        let agent = try fake()
        var events = agent.events.makeAsyncIterator()
        await agent.startTurn(text: "crash")
        guard case .failed = await events.next() else { return XCTFail("Crash was ignored") }
        await agent.startTurn(text: "recovered")
        guard case .turnFinished = await events.next() else { return XCTFail("No recovery") }
    }

    func testQuotaAndSignOut() async throws {
        let agent = try fake()
        var events = agent.events.makeAsyncIterator()
        await agent.startTurn(text: "quota")
        guard case .failed(let reason) = await events.next(), reason.contains("usage limit"), !reason.contains("private")
        else { return XCTFail("Unexpected quota error") }
        await agent.startTurn(text: "unauthorized")
        guard case .needsSignIn = await events.next() else { return XCTFail("Missing sign-in event") }
    }

    func testOnlyConfirmationTemporarilySuspendsTakeover() async {
        var input = false, stopped = false
        let turn = ControlTools.Turn(takeover: { input }) { _ in stopped = true }
        turn.beginActing()
        let previous = ActionConfirmation.shared.override
        defer { turn.end(); ActionConfirmation.shared.override = previous }
        ActionConfirmation.shared.override = { _ in
            input = true
            XCTAssertTrue(turn.check())
            input = false
            return true
        }
        let approved = await turn.confirm("Confirm?", detail: "", action: "Test")
        XCTAssertTrue(approved)
        XCTAssertFalse(stopped)
        input = true
        XCTAssertFalse(turn.check())
        XCTAssertTrue(stopped)
    }

    func testClipboardAndSecretFilters() {
        for combo in ["cmd+x", "cmd+shift+v", "cmd++v", "ctrl+y"] {
            XCTAssertFalse(ControlTools.allowedKey(combo))
        }
        for label in ["Verification Code", "Passcode", "API key", "one-time code", "access_token"] {
            XCTAssertTrue(ControlTools.sensitive(label))
        }
        XCTAssertTrue(ControlTools.allowedKey("return"))
        XCTAssertFalse(ControlTools.sensitive("Open Safari"))
    }

    func testMalformedOutputIsNotEchoed() async throws {
        let agent = try fake()
        var events = agent.events.makeAsyncIterator()
        await agent.startTurn(text: "malformed")
        guard case .failed(let reason) = await events.next() else { return XCTFail("No error") }
        XCTAssertFalse(reason.contains("private"))
    }

    func testSignInAndIsolationRequired() async throws {
        for mode in ["signed-out", "api-key", "unsafe", "no-proof", "bad-proof", "no-sources", "instructions", "workspace", "wrong-cwd", "network", "write", "auto"] {
            let agent = try fake(mode)
            var events = agent.events.makeAsyncIterator()
            await agent.startTurn(text: "must never arrive")
            switch await events.next() {
            case .needsSignIn(let message): XCTAssertTrue(["signed-out", "api-key"].contains(mode)); XCTAssertTrue(message.contains("codex login"))
            case .failed(let message): XCTAssertFalse(["signed-out", "api-key"].contains(mode)); XCTAssertTrue(message.contains("isolate"))
            default: XCTFail("Unexpected sign-in result")
            }
        }
    }

    func testControlGatesBeforeAnyDesktopAccess() async throws {
        var ran: [PlannedAction] = [], asked = false
        let tools = ControlTools(enabled: { true }) { ran.append($0); return ToolReply("ok") }
        let turn = ControlTools.Turn(takeover: { false }) { _ in }
        tools.bind(turn)
        let previous = ActionConfirmation.shared.override
        ActionConfirmation.shared.override = { _ in asked = true; return false }
        // Whatever app is in front while the tests run, it is not T3 Code.
        T3Code.bench = (-1, Data())
        defer { T3Code.bench = nil; turn.end(); ActionConfirmation.shared.override = previous }
        tools.wanted = ["safari"]
        for phrase in ["Jarvis, yes", "press return", "type yes", "click Send", "copy", "paste", "undo",
                       "empty trash", "open Safari and open Mail", "take a screenshot", "search for secrets",
                       "open Safari", "open Pay", "open Safari"] {
            _ = try await tools.perform(XCTUnwrap(AgentStep("@run " + phrase)))
        }
        XCTAssertTrue(asked)
        XCTAssertFalse(turn.check())
        XCTAssertEqual(ran, [.openApp("Safari")])
    }

    func testShutdownEndsStreamAndCannotRestart() async throws {
        let agent = try fake()
        var events = agent.events.makeAsyncIterator()
        await agent.startTurn(text: "wait")
        agent.shutdown()
        await agent.startTurn(text: "auto")
        guard case .turnFinished = await events.next(), await events.next() == nil else { return XCTFail("Agent still active") }
    }

    func testLimitsAndStaleIDs() {
        var stopped = false
        let turn = ControlTools.Turn(takeover: { false }) { _ in stopped = true }
        for _ in 1...60 { XCTAssertTrue(turn.allowCall()) }
        XCTAssertFalse(turn.allowCall())
        XCTAssertTrue(stopped)
        let expired = ControlTools.Turn(timeout: .zero, takeover: { false }) { _ in }
        XCTAssertFalse(expired.check())
        var screen = ControlTools.Screen()
        let item = ScreenElement(element: AXUIElementCreateApplication(0), label: "  first\nbutton  ", role: "AXButton", frame: .zero)
        XCTAssertEqual(screen.replace(pid: 1, elements: [item]), "#1 Button: first button")
        XCTAssertNotNil(screen[1])
        _ = screen.replace(pid: 1, elements: [item])
        XCTAssertNil(screen[1])
        XCTAssertNotNil(screen[2])
        screen.clear()
        XCTAssertNil(screen[2])
    }

    private static let script = #"""
    #!/usr/bin/python3 -u
    import json, os, sys, time
    mode = os.path.basename(__file__)
    assert sys.argv[1:3] == ["app-server", "--stdio"]
    assert not os.listdir(".") and os.stat(".").st_mode & 0o077 == 0
    assert "OPENAI_API_KEY" not in os.environ
    assert all(opt in sys.argv for opt in ["web_search=\"disabled\"", "features.shell_tool=false", "features.plugins=false",
           "features.apps=false", "features.hooks=false", "mcp_servers={}", "project_doc_max_bytes=0", "notify=[]"])
    def send(**msg):
        print(json.dumps(msg), flush=True)
    def ok(**result):
        send(id=req["id"], result=result)
    def event(method, **fields):
        send(method=method, params=dict(threadId="t", **fields))
    def done():
        event("turn/completed", turn=dict(id=turn, status="completed"))
    def tool():
        send(id="rpc", method="item/tool/call", params=dict(threadId="t", turnId=turn, callId="call",
             tool="run_command", arguments=dict(text="open Safari")))
    n, interrupted = 0, False
    for line in sys.stdin:
        req = json.loads(line)
        m, p = req.get("method"), req.get("params", {})
        if m == "initialize":
            assert p["capabilities"]["experimentalApi"]
            ok()
        elif m == "initialized": pass
        elif m == "account/read":
            assert p == {"refreshToken":False}
            ok(account=None if mode=="signed-out" else dict(type="apiKey" if mode=="api-key" else "chatgpt"))
        elif m == "thread/start":
            assert mode not in ("signed-out", "api-key")
            assert p["isolatedDynamicTools"] and p["ephemeral"] and p["environments"] == []
            assert p["approvalPolicy"]=="never" and p["sandbox"]=="read-only"
            assert p["baseInstructions"] and p["developerInstructions"] and p["dynamicTools"]==[]
            assert os.path.samefile(".",p["cwd"])
            result = dict(thread=dict(id="t",ephemeral=True,cwd=p["cwd"]), cwd=p["cwd"], modelProvider="openai", model="large",
                          instructionSources=[],runtimeWorkspaceRoots=[],sandbox=dict(type="readOnly",networkAccess=False),
                          approvalPolicy="never",approvalsReviewer="user",isolatedDynamicTools=mode!="unsafe")
            if mode=="no-proof": del result["isolatedDynamicTools"]
            if mode=="bad-proof": result["isolatedDynamicTools"]=1
            if mode=="no-sources": del result["instructionSources"]
            if mode=="instructions": result["instructionSources"]=["AGENTS.md"]
            if mode=="workspace": result["runtimeWorkspaceRoots"]=["."]
            if mode=="wrong-cwd": result["thread"]["cwd"]="/"
            if mode=="network": result["sandbox"]["networkAccess"]=True
            if mode=="write": result["sandbox"]["type"]="workspaceWrite"
            if mode=="auto": result["approvalsReviewer"]="auto_review"
            ok(**result)
        elif m == "model/list":
            if "cursor" in p: ok(data=[dict(model="large")])
            else: ok(data=[dict(model="small",displayName="Small",supportedReasoningEfforts=[dict(reasoningEffort="low"),dict(reasoningEffort="high")]),dict(model="secret",hidden=True)], nextCursor="more")
        elif m == "turn/start":
            assert mode=="normal" and p["threadId"]=="t" and p["environments"]==[]
            n += 1
            turn = str(n)
            text = p["input"][0]["text"]
            assert p["effort"]==("high" if text in ("stream","reuse") else "low")
            ok(turn=dict(id=turn))
            if text == "stream":
                assert p["model"]=="small"
                raw = json.dumps(dict(method="item/agentMessage/delta",
                      params=dict(threadId="t",turnId=turn,itemId="a",delta="👋")),ensure_ascii=False).encode()
                split = raw.index("👋".encode())+2
                os.write(1,raw[:split])
                time.sleep(.04)
                os.write(1,raw[split:]+b"\n")
                event("item/agentMessage/delta",turnId=turn,delta="there")
                event("item/completed",turnId=turn,item=dict(type="agentMessage"))
                send(id=500,method="item/commandExecution/requestApproval",params={})
            elif text == "crash": sys.exit(3)
            elif text in ("quota","unauthorized"):
                event("error",turnId=turn,willRetry=False,error=dict(message="private",codexErrorInfo="usageLimitExceeded" if text=="quota" else text))
            elif text == "malformed": print("private broken output")
            elif text == "wait": pass
            elif text == "after cancel":
                assert interrupted
                done()
            elif text == "reuse":
                assert n==2
                done()
            elif text == "recovered":
                assert n==1
                done()
            else: sys.exit(4)
        elif m == "turn/interrupt":
            assert p == dict(threadId="t",turnId=turn)
            interrupted = True
            ok()
            event("item/agentMessage/delta",turnId=turn,delta="late")
            tool()
            done()
        elif req["id"]==500:
            assert req["result"]==dict(decision="decline")
            send(id=501,method="item/fileChange/requestApproval",params={})
        elif req["id"]==501:
            assert req["result"]==dict(decision="decline")
            send(id=502,method="item/permissions/requestApproval",params={})
        elif req["id"]==502:
            assert req["result"]==dict(permissions={},scope="turn")
            send(id=503,method="execCommandApproval",params={})
        elif req["id"]==503:
            assert req["result"]==dict(decision="abort")
            send(id=504,method="applyPatchApproval",params={})
        elif req["id"]==504:
            assert req["result"]==dict(decision="abort")
            send(id=505,method="mcpServer/elicitation/request",params={})
        elif req["id"]==505:
            assert req["result"]==dict(action="decline")
            send(id=506,method="item/tool/requestUserInput",params={})
        elif req["id"]==506:
            assert req["result"]==dict(answers={})
            send(id=507,method="unknown/approval",params={})
        elif req["id"]==507:
            assert req["error"]["code"]==-32601
            tool()
        elif req["id"]=="rpc":
            assert not req["result"]["success"]
            if not interrupted: done()
        else: sys.exit(5)
    """#

    @MainActor private final class ScriptedAgent: AgentSession {
        let stream = AsyncStream.makeStream(of: AgentEvent.self)
        var events: AsyncStream<AgentEvent> { stream.stream }
        let script: [AgentEvent]
        var cancelled = false
        init(_ script: [AgentEvent]) { self.script = script }
        func warm() async {}
        func startTurn(text: String, image: Data?) async { script.forEach { stream.continuation.yield($0) } }
        func cancel() { cancelled = true }
        func setModel(_ model: String?, effort: String?) {}
        func models() async -> [AgentModel] { [] }
        func shutdown() { stream.continuation.finish() }
    }

    private var quiet: ControlTools { ControlTools(enabled: { true }) { _ in ToolReply("ok") } }

    func testLiveAgentReturnsAnswersFailuresAndStops() async {
        let good = LiveAgent(tools: quiet, make: { _ in ScriptedAgent([.textDelta("All "), .textDelta("done."), .turnFinished]) })
        let answer = await good.run("x")
        XCTAssertEqual(answer.message, "All done.")
        XCTAssertTrue(answer.success)
        let bad = await LiveAgent(tools: quiet, make: { _ in ScriptedAgent([.needsSignIn("Sign in.")]) }).run("x")
        XCTAssertFalse(bad.success)
        let silent = ScriptedAgent([])
        let waiting = LiveAgent(tools: quiet, make: { _ in silent })
        let task = Task { await waiting.run("x") }
        try? await Task.sleep(for: .milliseconds(800))
        task.cancel()
        let stopped = await task.value
        XCTAssertFalse(stopped.success)
        XCTAssertTrue(silent.cancelled)
        let secret = await good.run("type my password")
        XCTAssertFalse(secret.success)
    }

    func testAssistantChoiceAndModelAreRememberedPerProgram() async throws {
        let suite = "jarvis.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(LiveAgent(defaults: defaults, tools: quiet, make: { _ in ScriptedAgent([]) }).kind, .codex)
        defaults.set("claude", forKey: "jarvis.liveAgent.kind")
        var made: [AgentKind] = []
        let chosen = LiveAgent(defaults: defaults, tools: quiet, make: { made.append($0); return ScriptedAgent([.needsSignIn("Sign in.")]) })
        chosen.setModel("small", effort: "high", for: .claude)
        _ = await chosen.run("x")
        XCTAssertEqual(made, [.claude])
        XCTAssertEqual(chosen.problem, "Sign in.")
        XCTAssertEqual(defaults.string(forKey: "jarvis.liveAgent.model.claude"), "small")
        XCTAssertNil(defaults.string(forKey: "jarvis.liveAgent.model.codex"))
        XCTAssertEqual([chosen.model(for: .claude), chosen.effort(for: .claude), chosen.model(for: .codex)], ["small", "high", ""])
        let saved = ["claude": [AgentModel(id: "big", name: "Big", efforts: ["low", "max"])]]
        defaults.set(try JSONEncoder().encode(saved), forKey: "jarvis.liveAgent.models")
        let later = LiveAgent(defaults: defaults, tools: quiet, make: { _ in ScriptedAgent([]) })
        XCTAssertEqual([later.model(for: .claude), later.effort(for: .claude)], ["", "low"], "A model that is gone falls back")
        for (words, kind) in [("Claude Code", AgentKind.claude), ("open code", .opencode), ("anti gravity", .antigravity), ("codex", .codex)] {
            XCTAssertEqual(AgentKind(spoken: words), kind)
        }
        XCTAssertNil(AgentKind(spoken: "gemini"))
    }

    func testStepsAreReadAcrossChunks() {
        var breaks = StepReader()
        XCTAssertEqual(breaks.add("<br>\n<br/>@done Sent.<br>\n").compactMap { try? $0.get().target }, ["Sent."])
        XCTAssertEqual(breaks.prose, "")
        var reader = StepReader()
        XCTAssertEqual(reader.add("@ru"), [])
        XCTAssertEqual(reader.add("n open Safari\n@click #3"), [.success(AgentStep("@run open Safari")!)])
        XCTAssertEqual(reader.add("4\r\n```\nSure.\n@fly home\n@arrow Compose | Click | here"),
                       [.success(AgentStep("@click #34")!), .failure(StepError(line: "@fly home"))])
        let last = reader.finish()
        guard case .success(let arrow)? = last.first else { return XCTFail("Last line was lost") }
        XCTAssertEqual([arrow.target, arrow.note], ["Compose", "Click | here"])
        XCTAssertEqual(reader.prose, "Sure.")
        for bad in ["@click", "@arrow | note", "@note Compose", "run open Safari", "@"] { XCTAssertNil(AgentStep(bad), bad) }
        XCTAssertNotNil(AgentStep("@note | Hello"))
    }

    /// Writes only what the test sends, so a test can hold back the second step.
    @MainActor private final class Typist: AgentSession {
        let stream = AsyncStream.makeStream(of: AgentEvent.self)
        var events: AsyncStream<AgentEvent> { stream.stream }
        var asked: [String] = [], cancelled = 0
        func warm() async {}
        func startTurn(text: String, image: Data?) async { asked.append(text) }
        func cancel() { cancelled += 1; stream.continuation.yield(.turnFinished) }
        func setModel(_ model: String?, effort: String?) {}
        func models() async -> [AgentModel] { [] }
        func shutdown() { stream.continuation.finish() }
        func write(_ text: String) { stream.continuation.yield(.textDelta(text)) }
        func end() { stream.continuation.yield(.turnFinished) }
    }

    private func wait(_ what: String, until ready: () -> Bool) async {
        for _ in 0..<200 where !ready() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(ready(), what)
    }

    func testAStepRunsWhileTheNextIsStillBeingWritten() async {
        var ran: [String] = []
        let typist = Typist()
        let tools = ControlTools(enabled: { true }) { ran.append($0.description); return ToolReply("ok") }
        let agent = LiveAgent(tools: tools, takeover: { false }, make: { _ in typist })
        let request = Task { await agent.run("do two things") }
        await wait("asked") { typist.asked.count == 1 }
        typist.write("@run set volume to 30\n@run set vol")
        await wait("first step ran before the turn ended") { ran.count == 1 }
        XCTAssertNotEqual(agent.activity, .idle)
        typist.write("ume to 40\n@done Volume is 40.")
        typist.end()
        let result = await request.value
        XCTAssertEqual(ran.count, 2)
        XCTAssertEqual(result.message, "Volume is 40.")
        XCTAssertEqual(agent.activity, .idle)
    }

    func testAFailedStepSkipsTheRestAndAsksAgain() async {
        var ran = 0
        let typist = Typist()
        let tools = ControlTools(enabled: { true }) { _ in ran += 1; return ran == 1 ? .refused("No sound output.") : ToolReply("ok") }
        let agent = LiveAgent(tools: tools, takeover: { false }, make: { _ in typist })
        let request = Task { await agent.run("volume") }
        await wait("asked") { typist.asked.count == 1 }
        typist.write("@run set volume to 30\n@run set volume to 40\n@done All set.\n")
        typist.end()
        await wait("asked again") { typist.asked.count == 2 }
        XCTAssertEqual(ran, 1)
        XCTAssertTrue(typist.asked[1].contains("No sound output."))
        typist.write("@done I could not change the volume.")
        typist.end()
        let result = await request.value
        XCTAssertEqual(result.message, "I could not change the volume.")
    }

    func testTakingOverStopsStepsAndLateTextIsIgnored() async {
        var ran = 0, moved = false
        let typist = Typist()
        let tools = ControlTools(enabled: { true }) { _ in ran += 1; return ToolReply("ok") }
        let agent = LiveAgent(tools: tools, takeover: { moved }, make: { _ in typist })
        moved = true
        let request = Task { await agent.run("volume") }
        await wait("thinking is not interrupted") { typist.asked.count == 1 }
        moved = false
        typist.write("@run set volume to 30\n")
        await wait("first step") { ran == 1 }
        moved = true
        let result = await request.value
        XCTAssertTrue(result.message.contains("took over"))
        XCTAssertEqual(typist.cancelled, 1)
        typist.write("@run set volume to 90\n")
        moved = false
        let second = Task { await agent.run("again") }
        await wait("next request") { typist.asked.count == 2 }
        typist.write("@done Fine.")
        typist.end()
        let answer = await second.value
        XCTAssertEqual(answer.message, "Fine.")
        XCTAssertEqual(ran, 1)
    }

    func testMarksAreDrawnAndCleared() {
        ScreenMarks.shared.draw(.ring, around: CGRect(x: 200, y: 200, width: 80, height: 30), note: "Here")
        ScreenMarks.shared.draw(.note, around: nil, note: "Middle")
        XCTAssertEqual(ScreenMarks.shared.isEmpty, NSScreen.screens.isEmpty)
        ScreenMarks.shared.clear()
        XCTAssertTrue(ScreenMarks.shared.isEmpty)
    }

    func testANewConversationKeepsAShortSummary() async {
        var made: [Typist] = []
        let agent = LiveAgent(tools: quiet, takeover: { false }, make: { _ in made.append(Typist()); return made.last! })
        func ask(_ text: String, on index: Int, turn: Int, answer: String) async {
            let request = Task { await agent.run(text) }
            await wait("asked \(text)") { made.count > index && made[index].asked.count == turn }
            made[index].write("@done \(answer)")
            made[index].end()
            _ = await request.value
        }
        for turn in 1...10 { await ask("request \(turn)", on: 0, turn: turn, answer: "answer \(turn)") }
        XCTAssertFalse(made[0].asked[1].contains("Earlier"), "The program still remembers these")
        await ask("again", on: 1, turn: 1, answer: "ok")
        let first = made[1].asked[0]
        XCTAssertTrue(first.contains("request 10") && first.contains("answer 10") && first.contains("Request: again"))
        XCTAssertFalse(first.contains("“request 4”"))
        agent.startOver()
        await ask("hello", on: 2, turn: 1, answer: "hi")
        XCTAssertFalse(made[2].asked[0].contains("Earlier"))
    }

    @MainActor func testWritingLeavesSendingToTheUser() {
        for text in ["look at the question it asks at the end and write yes delete those seven as the answer", "type hello in the box", "write a prompt for that"] { XCTAssertTrue(ControlTools.onlyWrites(text), text) }
        for text in ["write yes and send it", "reply yes", "write to Sam that I am late", "type hello and press enter", "open my profile", "tell the agent to write tests", "write yes and answer it"] { XCTAssertFalse(ControlTools.onlyWrites(text), text) }
        for label in ["Send", "Submit message", "Post"] { XCTAssertTrue(ControlTools.isSend(label), label) }
        for label in ["Postpone", "Resend settings", "Sender", "Save"] { XCTAssertFalse(ControlTools.isSend(label), label) }
    }
}
