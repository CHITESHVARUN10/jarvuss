import XCTest
@testable import JarvisMacOS

@MainActor
final class AgentAdapterTests: XCTestCase {
    private static let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent(UUID().uuidString)
    private static let program = folder.appendingPathComponent("fake")

    // Use a native fixture so the ACP sandbox never needs to allow an interpreter.
    override class func setUp() {
        super.setUp()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let source = folder.appendingPathComponent("main.swift")
            try script.write(to: source, atomically: true, encoding: .utf8)
            let compiler = Process()
            compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            compiler.arguments = ["--sdk", "macosx", "swiftc", source.path, "-o", program.path]
            try compiler.run()
            compiler.waitUntilExit()
            XCTAssertEqual(compiler.terminationStatus, 0)
        } catch { XCTFail("Could not build the test program.") }
    }

    override class func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func fake(_ kind: AgentKind, mode: String = "normal") throws -> AgentProgram {
        let executable = Self.folder.appendingPathComponent(mode + "-" + UUID().uuidString)
        try FileManager.default.copyItem(at: Self.program, to: executable)
        let agent: AgentProgram = kind == .claude ? ClaudeAgent(executable: executable)
            : ACPAgent(kind == .opencode ? .openCode : .antigravity, executable: executable)
        let timeout = Task {
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { XCTFail("Agent timed out"); agent.shutdown() }
        }
        addTeardownBlock { @MainActor in timeout.cancel(); agent.shutdown() }
        return agent
    }

    private let kinds: [AgentKind] = [.claude, .antigravity, .opencode]

    func testStreamingModelsPermissionsAndConversation() async throws {
        for kind in kinds {
            let agent = try fake(kind)
            var events = agent.events.makeAsyncIterator()
            await agent.warm()
            let models = await agent.models()
            XCTAssertEqual(models.map(\.id), ["large", "small"])
            XCTAssertEqual(models[0].efforts, kind == .antigravity ? [] : ["low", "high"])
            agent.setModel("small", effort: "high")
            await agent.startTurn(text: "stream")
            guard case .textDelta("👋") = await events.next(), case .textDelta(" there") = await events.next(),
                  case .turnFinished = await events.next() else { return XCTFail("Bad stream from \(kind)") }
            agent.setModel(nil, effort: nil)
            await agent.startTurn(text: "reuse")
            guard case .turnFinished = await events.next() else { return XCTFail("Lost the conversation") }
        }
    }

    func testCancelDropsLateTextAndShutdownIsFinal() async throws {
        for kind in kinds {
            let agent = try fake(kind)
            var events = agent.events.makeAsyncIterator()
            await agent.startTurn(text: "wait")
            guard case .textDelta("waiting") = await events.next() else { return XCTFail("Text was buffered") }
            agent.cancel()
            guard case .turnFinished = await events.next() else { return XCTFail("Missing cancellation") }
            await agent.startTurn(text: "fresh")
            guard case .turnFinished = await events.next() else { return XCTFail("Late output escaped") }
            agent.shutdown()
            await agent.startTurn(text: "fresh")
            let end = await events.next()
            XCTAssertNil(end)
        }
    }

    func testShutdownStopsTheChildAndGrandchild() async throws {
        let agent = try fake(.antigravity)
        var events = agent.events.makeAsyncIterator()
        await agent.startTurn(text: "child")
        guard case .textDelta(let text) = await events.next(), let pid = pid_t(text), pid > 0,
              kill(pid, 0) == 0 else { return XCTFail("Child did not start") }
        agent.shutdown()
        guard case .turnFinished = await events.next() else { return XCTFail("Missing stop") }
        for _ in 0..<50 where kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(kill(pid, 0), -1)
    }

    func testCrashDoesNotRepeatInput() async throws {
        for kind in kinds {
            let agent = try fake(kind)
            var events = agent.events.makeAsyncIterator()
            await agent.startTurn(text: "crash")
            guard case .textDelta("once") = await events.next(), case .failed = await events.next()
            else { return XCTFail("Missing crash") }
            await agent.startTurn(text: "fresh")
            guard case .turnFinished = await events.next() else { return XCTFail("Replayed input") }
        }
    }

    func testSignInQuotaAndMalformedOutput() async throws {
        for kind in kinds {
            let agent = try fake(kind)
            var events = agent.events.makeAsyncIterator()
            await agent.startTurn(text: "quota")
            guard case .failed(let reason) = await events.next(), reason.contains(kind.name),
                  reason.contains("usage limit"), !reason.contains("private") else { return XCTFail("Missing quota") }
            await agent.startTurn(text: "broken")
            guard case .failed(let error) = await events.next(), error.contains("unreadable"),
                  !error.contains("private") else { return XCTFail("Bad output escaped") }
            let signedOut = try fake(kind, mode: "signedout")
            var status = signedOut.events.makeAsyncIterator()
            await signedOut.startTurn(text: "never")
            let command = kind == .claude ? "claude auth login" : kind == .opencode ? "opencode auth login" : "agy login"
            guard case .needsSignIn(let message) = await status.next(), message.contains(command)
            else { return XCTFail("Missing sign-in") }
        }
    }

    func testToolUseAndUnexpectedClaudeInventoryStopTheTurn() async throws {
        for kind in kinds {
            let agent = try fake(kind)
            var events = agent.events.makeAsyncIterator()
            await agent.startTurn(text: "tool")
            guard case .failed(let reason) = await events.next(), reason.contains("isolate")
            else { return XCTFail("Tool use escaped") }
        }
        for mode in ["tools", "plugins", "unverified"] {
            let agent = try fake(.claude, mode: mode)
            var events = agent.events.makeAsyncIterator()
            await agent.startTurn(text: "fresh")
            guard case .failed(let reason) = await events.next(), reason.contains("isolate")
            else { return XCTFail("Unexpected inventory accepted") }
        }
    }

    private static let script = #"""
    import Foundation
    typealias J = [String: Any]
    let args = CommandLine.arguments
    if args.contains("--child") { sleep(5); exit(0) }
    let executable = URL(fileURLWithPath: args[0])
    let mode = executable.lastPathComponent.split(separator: "-")[0]
    let claude = args.contains("-p")
    let env = ProcessInfo.processInfo.environment
    precondition(env["ANTHROPIC_API_KEY"] == nil && env["OPENAI_API_KEY"] == nil && env["GEMINI_API_KEY"] == nil)
    if claude {
        for flag in ["--no-session-persistence", "--disable-slash-commands", "--strict-mcp-config", "--safe-mode", "--restricted"] {
            precondition(args.contains(flag))
        }
        precondition(args[args.firstIndex(of: "--tools")! + 1].isEmpty)
        precondition(args[args.firstIndex(of: "--setting-sources")! + 1].isEmpty)
    } else {
        precondition(args.contains("acp"))
        if let config = env["OPENCODE_CONFIG_CONTENT"] {
            let settings = try JSONSerialization.jsonObject(with: Data(config.utf8)) as! J
            precondition(settings["permission"] as? [String:String] == ["*":"deny"])
        } else {
            precondition(args.contains("--include-default-customizations=false"))
            precondition(args.contains(where: { $0.contains("command(*)") && $0.contains("read_url(*)") }))
        }
        let other = executable.deletingLastPathComponent()
        precondition((try? Data(contentsOf: other.appendingPathComponent("main.swift"))) == nil)
        precondition(!FileManager.default.createFile(atPath: other.appendingPathComponent("outside").path, contents: Data()))
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "pwd"]
        do { try child.run(); exit(8) } catch {}
    }
    func send(_ value: J, split: Bool = false) {
        var bytes = try! JSONSerialization.data(withJSONObject: value)
        bytes.append(10)
        if split {
            let offset = bytes.range(of: Data("👋".utf8))!.lowerBound + 2
            FileHandle.standardOutput.write(bytes.prefix(offset))
            usleep(30000)
            bytes.removeFirst(offset)
        }
        FileHandle.standardOutput.write(bytes)
    }
    func next() -> J {
        guard let line = readLine() else { exit(0) }
        return try! JSONSerialization.jsonObject(with: Data(line.utf8)) as! J
    }
    func update(_ kind: String, _ text: String = "") {
        let body: J = ["sessionUpdate":kind,"content":["type":"text","text":text]]
        send(["jsonrpc":"2.0","method":"session/update","params":["sessionId":"s","update":body]], split: text == "👋")
    }
    func delta(_ text: String) {
        if claude { send(["type":"stream_event","event":["delta":["type":"text_delta","text":text]]], split: text == "👋") }
        else { update("agent_message_chunk", text) }
    }
    let models: [J] = [["value":"large","supportedEffortLevels":["low","high"]],["value":"small","supportedEffortLevels":["low","high"]]]
    var model = "large", count = 0, effort = "high"
    if claude {
        effort = args[args.firstIndex(of: "--effort")! + 1]
        if let index = args.firstIndex(of: "--model") { model = args[index + 1] }
    }
    while true {
        let msg = next()
        let params = (msg["params"] ?? msg["request"] ?? msg["message"]) as? J ?? [:]
        let method = (msg["method"] ?? params["subtype"]) as? String ?? "user"
        func ok(_ value: J = [:]) {
            if claude { send(["type":"control_response","response":["subtype":"success","request_id":msg["request_id"]!,"response":value]]) }
            else { send(["jsonrpc":"2.0","id":msg["id"]!,"result":value]) }
        }
        switch method {
        case "initialize":
            if claude {
                let account = mode == "signedout" ? [:] : ["apiProvider":"firstParty","subscriptionType":"Pro"]
                ok(["account":account,"current_permission_mode":"dontAsk","commands":[],"models":models])
            } else {
                precondition((params["clientCapabilities"] as! J).isEmpty)
                ok(["protocolVersion":1])
            }
        case "session/new":
            precondition((params["mcpServers"] as! [J]).isEmpty)
            if mode == "signedout" { send(["id":msg["id"]!,"error":["code":-32000,"message":"private"]]); continue }
            if env["OPENCODE_CONFIG_CONTENT"] == nil {
                ok(["sessionId":"s","models":["currentModelId":"large","availableModels":models.map { ["modelId":$0["value"]!] }]])
            } else {
                let config: [J] = [["category":"model","id":"model","currentValue":"large","options":models],
                                   ["category":"thought_level","id":"effort","currentValue":"high","options":[["value":"low"],["value":"high"]]]]
                ok(["sessionId":"s","configOptions":config])
            }
        case "session/set_config_option","session/set_model":
            if params["configId"] as? String == "effort" {
                effort = params["value"] as! String
                ok()
                continue
            }
            model = (params["value"] ?? params["modelId"] ?? params["model"]) as! String
            ok()
        case "interrupt","session/cancel":
            delta("late")
        case "user","session/prompt":
            count += 1
            let text = params["content"] as? String ?? (params["prompt"] as! [[String:String]])[0]["text"]!
            if claude && mode != "unverified" {
                send(["type":"system","subtype":"init","tools":mode == "tools" ? ["Bash"] : ["EndConversation"],
                      "plugins":mode == "plugins" ? ["plugin"] : []])
            }
            // Antigravity's fixture offers no levels.
            precondition(effort == (text == "stream" || !claude && env["OPENCODE_CONFIG_CONTENT"] == nil ? "high" : "low"))
            switch text {
            case "stream":
                precondition(model == "small")
                if claude {
                    send(["type":"stream_event","event":["delta":["type":"thinking_delta","thinking":"private"]]])
                    send(["type":"control_request","request_id":"deny","request":["subtype":"can_use_tool","tool_name":"Bash"]])
                    let answer = next()["response"] as! J
                    precondition((answer["response"] as! J)["behavior"] as! String == "deny")
                } else {
                    update("agent_thought_chunk","private")
                    send(["id":101,"method":"session/request_permission","params":["sessionId":"s","options":[
                        ["kind":"allow_once","optionId":"yes"],["kind":"reject_once","optionId":"no"]]]])
                    let result = next()["result"] as! J
                    precondition((result["outcome"] as! J)["optionId"] as! String == "no")
                    for name in ["fs/read_text_file","terminal/create"] {
                        send(["id":102,"method":name,"params":J()])
                        precondition(next()["error"] != nil)
                    }
                }
                delta("👋")
                delta(" there")
            case "reuse": precondition(count == (claude ? 1 : 2) && model == "large")
            case "fresh": precondition(count == 1)
            case "wait": delta("waiting"); continue
            case "child":
                let worker = Process()
                worker.executableURL = executable
                worker.arguments = ["--child"]
                try worker.run()
                delta(String(worker.processIdentifier))
                worker.waitUntilExit()
            case "crash": delta("once"); exit(3)
            case "broken": FileHandle.standardOutput.write(Data("private broken\n".utf8)); continue
            case "quota":
                if claude { send(["type":"result","subtype":"error","errors":["private rate_limit"]]) }
                else { send(["id":msg["id"]!,"error":["code":429,"message":"private"]]) }
                continue
            case "tool":
                if claude { send(["type":"stream_event","event":["content_block":["type":"tool_use","name":"Bash"]]]) }
                else { update("tool_call") }
                delta("late")
            default: exit(5)
            }
            if claude { send(["type":"result","subtype":"success"]) }
            else { ok(["stopReason":"end_turn"]) }
        default: exit(6)
        }
    }
    """#
}
