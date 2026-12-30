import AppKit

private typealias Object = [String: Any]
private enum ClientError: Error {
    case missing, signIn, unsafe, disconnected, malformed, rejected, timeout

    var event: AgentEvent {
        switch self {
        case .missing: .failed("Install Codex to use live control.")
        case .signIn: .needsSignIn("Run codex login to sign in.")
        case .unsafe: .failed("Codex couldn’t isolate this session. Update Codex and try again.")
        case .disconnected: .failed("Codex disconnected. I stopped without retrying your actions.")
        case .malformed: .failed("Codex returned an unreadable response.")
        case .timeout: .failed("Codex didn’t respond in time.")
        case .rejected: .failed("Codex couldn’t complete that request.")
        }
    }
}

@MainActor
final class CodexAgent: AgentSession {
    private let stream = AsyncStream.makeStream(of: AgentEvent.self)
    var events: AsyncStream<AgentEvent> { stream.stream }
    private let executable: URL?
    private var server: Server?
    private var startup: Task<Void, Error>?
    private var threadID: String?
    private var defaultModel: String?
    private var model: String?, effort: String?
    private var active = false
    private var generation = 0
    private var turnID: String?
    private var retry = true
    private var closed = false
    private var termination: NSObjectProtocol?

    init(executable: URL? = nil) {
        self.executable = executable ?? AgentKind.codex.executable
        termination = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
            object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.shutdown() } }
    }

    deinit {
        if let termination { NotificationCenter.default.removeObserver(termination) }
        stream.continuation.finish()
    }

    private func prepare() async throws {
        guard !closed else { throw CancellationError() }
        if threadID != nil { return }
        if let startup { return try await startup.value }
        let task = Task { [self] in
            guard let executable else { throw ClientError.missing }
            for attempt in 0...1 {
                do {
                    try Task.checkCancellation()
                    let connection = try Server(executable)
                    server = connection
                    connection.message = { [weak self] in self?.receive($0) }
                    connection.lost = { [weak self] error in self?.lost(error) }
                    try await connect(connection)
                    return
                } catch {
                    reset()
                    guard attempt == 0, error as? ClientError == .disconnected else { throw error }
                    try await Task.sleep(for: .milliseconds(200))
                }
            }
        }
        startup = task
        defer { startup = nil }
        try await task.value
    }

    private func connect(_ server: Server) async throws {
        _ = try await server.call("initialize", ["clientInfo": ["name": "jarvis", "version": "1"],
                                                  "capabilities": ["experimentalApi": true]])
        server.send(["method": "initialized", "params": Object()])
        let account = try await server.call("account/read", ["refreshToken": false])
        guard (account["account"] as? Object)?["type"] as? String == "chatgpt" else { throw ClientError.signIn }
        let result = try await server.call("thread/start", [
            "cwd": server.cwd.path, "ephemeral": true, "isolatedDynamicTools": true, "dynamicTools": [Object](),
            "modelProvider": "openai", "sandbox": "read-only", "environments": [], "approvalPolicy": "never",
            "approvalsReviewer": "user", "baseInstructions": AgentSteps.instructions,
            "developerInstructions": "Only write steps. You have no tools."
        ])
        guard self.server === server else { throw ClientError.disconnected }
        // "never" only disables approval prompts. It doesn't prohibit built-in tools.
        // Require the host to attest that only the tools given here, none, are available.
        func flag(_ value: Any?, _ expected: Bool) -> Bool {
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
            return number.boolValue == expected
        }
        guard flag(result["isolatedDynamicTools"], true), result["modelProvider"] as? String == "openai",
              result["approvalPolicy"] as? String == "never", result["approvalsReviewer"] as? String == "user",
              let sandbox = result["sandbox"] as? Object, sandbox["type"] as? String == "readOnly",
              flag(sandbox["networkAccess"], false),
              (result["instructionSources"] as? [String])?.isEmpty == true,
              (result["runtimeWorkspaceRoots"] as? [String])?.isEmpty == true,
              result["cwd"] as? String == server.cwd.path,
              let thread = result["thread"] as? Object, flag(thread["ephemeral"], true),
              thread["cwd"] as? String == server.cwd.path,
              let id = thread["id"] as? String, !id.isEmpty else { throw ClientError.unsafe }
        threadID = id
        defaultModel = result["model"] as? String
    }

    func warm() async {
        do { try await prepare() }
        catch { if !active { report(error) } }
    }

    func setModel(_ model: String?, effort: String?) {
        self.model = model
        self.effort = effort
    }

    func models() async -> [AgentModel] {
        do {
            try await prepare()
            guard let server else { return [] }
            var params: Object = ["modelProvider": "openai"], names: [AgentModel] = []
            repeat {
                let page = try await server.call("model/list", params)
                names += (page["data"] as? [Object] ?? []).compactMap { item in
                    guard let id = item["model"] as? String, item["hidden"] as? Bool != true else { return nil }
                    let efforts = (item["supportedReasoningEfforts"] as? [Object] ?? []).compactMap { $0["reasoningEffort"] as? String }
                    return AgentModel(id: id, name: item["displayName"] as? String ?? id, efforts: efforts)
                }
                params["cursor"] = page["nextCursor"] as? String
            } while params["cursor"] != nil
            return names
        } catch { if !active { report(error) }; return [] }
    }

    func startTurn(text: String, image: Data?) async {
        guard !closed, !active else { return }
        retry = true
        active = true
        generation += 1
        let current = generation
        do {
            try await prepare()
            guard active, generation == current, let server, let threadID else { return }
            let picture: [Object] = image.map { [["type": "image", "url": "data:image/jpeg;base64," + $0.base64EncodedString()]] } ?? []
            var params: Object = ["threadId": threadID, "environments": [], "effort": effort ?? "low", "input": [["type": "text", "text": text]] + picture]
            params["model"] = model ?? defaultModel
            _ = try await server.call("turn/start", params) { [weak self] response in
                if self?.generation == current { self?.turnID = (response["turn"] as? Object)?["id"] as? String }
            }
            if active, generation == current, turnID == nil { throw ClientError.malformed }
        } catch {
            if active, generation == current { finish(Self.failure(error)) }
        }
    }

    func cancel() {
        guard active else { return }
        if let server, let threadID, let turnID { server.interrupt(threadID, turnID) }
        else if threadID != nil { reset() }
        finish(.turnFinished)
    }

    private func finish(_ event: AgentEvent) {
        active = false
        turnID = nil
        stream.continuation.yield(event)
    }

    func shutdown() {
        closed = true
        startup?.cancel()
        cancel()
        reset()
        stream.continuation.finish()
    }

    private func reset() {
        server?.close()
        server = nil
        threadID = nil
    }

    private func lost(_ error: ClientError) {
        let wasReady = threadID != nil
        reset()
        guard wasReady else { return }
        if active { finish(error.event) }
        guard !closed, retry, error == .disconnected else { return }
        retry = false
        Task { [weak self] in try? await self?.prepare() }
    }

    private static func failure(_ error: Error) -> AgentEvent { (error as? ClientError ?? .rejected).event }
    private func report(_ error: Error) { if !closed { stream.continuation.yield(Self.failure(error)) } }

    private func receive(_ message: Object) {
        guard let method = message["method"] as? String else { return }
        let params = message["params"] as? Object ?? [:]
        if let id = message["id"] {
            refuse(method, id)
            return
        }
        if method == "account/updated", threadID != nil, params["authMode"] as? String != "chatgpt" {
            reset()
            finish(ClientError.signIn.event)
            return
        }
        guard let threadID, params["threadId"] as? String == threadID, let turnID, active else { return }
        if method == "turn/completed", let info = params["turn"] as? Object, info["id"] as? String == turnID {
            switch info["status"] as? String {
            case "completed", "interrupted": finish(.turnFinished)
            default: finish(Self.turnFailure(info))
            }
        } else if params["turnId"] as? String == turnID {
            if method == "item/agentMessage/delta", let delta = params["delta"] as? String {
                stream.continuation.yield(.textDelta(delta))
            } else if method == "item/completed", (params["item"] as? Object)?["type"] as? String == "agentMessage" {
                stream.continuation.yield(.textDelta("\n"))
            } else if method == "error", params["willRetry"] as? Bool == false {
                finish(Self.turnFailure(params))
            }
        }
    }

    private static func turnFailure(_ info: Object) -> AgentEvent {
        let code = (info["error"] as? Object)?["codexErrorInfo"] as? String
        switch code {
        case "unauthorized": return ClientError.signIn.event
        case "usageLimitExceeded": return .failed("Codex usage limit reached. Try again after it resets.")
        default: return ClientError.rejected.event
        }
    }

    private func refuse(_ method: String, _ id: Any) {
        let result: Object
        switch method {
        case "item/tool/call":
            result = ["success": false, "contentItems": [["type": "inputText", "text": "Tool unavailable."]]]
        case "item/commandExecution/requestApproval", "item/fileChange/requestApproval": result = ["decision": "decline"]
        case "execCommandApproval", "applyPatchApproval": result = ["decision": "abort"]
        case "item/permissions/requestApproval": result = ["permissions": Object(), "scope": "turn"]
        case "mcpServer/elicitation/request": result = ["action": "decline"]
        case "item/tool/requestUserInput": result = ["answers": Object()]
        default:
            server?.send(["id": id, "error": ["code": -32601, "message": "Unavailable"]])
            return
        }
        server?.send(["id": id, "result": result])
    }
}

@MainActor
private final class Server {
    let cwd: URL
    private let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    private let process = Process()
    private let input = Pipe()
    private let writer = DispatchQueue(label: "Jarvis.Codex.stdin")
    private var pending: [Int: (Result<Object, ClientError>) -> Void] = [:]
    private var serial = 0
    private var closed = false
    var message: ((Object) -> Void)?
    var lost: ((ClientError) -> Void)?

    init(_ program: URL) throws {
        cwd = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let options = ["features.apps=false", "features.plugins=false", "features.hooks=false", "features.shell_tool=false",
                       "features.shell_snapshot=false", "features.memories=false", "features.skip_host_skill_discovery=true",
                       "web_search=\"disabled\"", "mcp_servers={}", "project_doc_max_bytes=0", "model_provider=\"openai\"",
                       "features.view_image=false", "features.image_generation=false", "features.computer_use=false",
                       "features.browser_use=false", "features.unified_exec=false", "features.code_mode=false",
                       "features.multi_agent=false", "features.multi_agent_v2=false", "notify=[]",
                       "history.persistence=\"none\"", "analytics.enabled=false", "otel.log_user_prompt=false"]
        process.executableURL = program
        process.arguments = ["app-server", "--stdio", "--forced-login-method", "chatgpt", "--log-dir", root.path] +
            options.flatMap { ["-c", $0] }
        process.currentDirectoryURL = cwd
        let path = program.deletingLastPathComponent().path + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        process.environment = ["HOME": NSHomeDirectory(), "USER": NSUserName(), "PATH": path, "TMPDIR": root.path, "RUST_LOG": "off"]
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [root] _ in try? FileManager.default.removeItem(at: root) }
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do { try process.run() }
        catch { try? FileManager.default.removeItem(at: root); throw ClientError.missing }
        let reader = output.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var buffer = Data()
            while true {
                let bytes = reader.availableData
                if bytes.isEmpty {
                    let error: ClientError = buffer.isEmpty ? .disconnected : .malformed
                    DispatchQueue.main.async { [weak self] in self?.fail(error) }
                    return
                }
                buffer.append(bytes)
                while let end = buffer.firstIndex(of: 10) {
                    let line = buffer[..<end]
                    buffer.removeSubrange(...end)
                    guard !line.isEmpty else { continue }
                    guard let object = try? JSONSerialization.jsonObject(with: line) as? Object else {
                        DispatchQueue.main.async { [weak self] in self?.fail(.malformed) }
                        return
                    }
                    DispatchQueue.main.async { [weak self] in self?.receive(object) }
                }
                if buffer.count > 4_194_304 {
                    DispatchQueue.main.async { [weak self] in self?.fail(.malformed) }
                    return
                }
            }
        }
    }

    deinit { if process.isRunning { process.terminate() } }

    func close() {
        guard !closed else { return }
        closed = true
        if process.isRunning { process.terminate() }
        let handle = input.fileHandleForWriting
        writer.async { try? handle.close() }
        for callback in pending.values { callback(.failure(.disconnected)) }
        pending.removeAll()
    }

    private func fail(_ error: ClientError) {
        guard !closed else { return }
        for callback in pending.values { callback(.failure(error)) }
        pending.removeAll()
        lost?(error)
        close()
    }

    func send(_ message: Object) {
        guard !closed, var bytes = try? JSONSerialization.data(withJSONObject: message) else { return }
        bytes.append(10)
        let handle = input.fileHandleForWriting
        writer.async { [weak self, bytes] in
            do { try handle.write(contentsOf: bytes) }
            catch { DispatchQueue.main.async { [weak self] in self?.fail(.disconnected) } }
        }
    }

    func interrupt(_ thread: String, _ turn: String) {
        serial += 1
        send(["id": serial, "method": "turn/interrupt", "params": ["threadId": thread, "turnId": turn]])
    }

    func call(_ method: String, _ params: Object, beforeResume: ((Object) -> Void)? = nil) async throws -> Object {
        guard !closed else { throw ClientError.disconnected }
        serial += 1
        let id = serial
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = { result in
                if case .success(let value) = result { beforeResume?(value) }
                continuation.resume(with: result.mapError { $0 as Error })
            }
            send(["id": id, "method": method, "params": params])
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                if self?.pending[id] != nil { self?.fail(.timeout) }
            }
        }
    }

    private func receive(_ object: Object) {
        guard !closed else { return }
        if object["method"] is String { message?(object); return }
        guard let id = object["id"] as? Int else { fail(.malformed); return }
        guard let callback = pending.removeValue(forKey: id) else { return }
        if let result = object["result"] as? Object { callback(.success(result)) }
        else { callback(.failure(object["error"] == nil ? .malformed : .rejected)) }
    }
}
