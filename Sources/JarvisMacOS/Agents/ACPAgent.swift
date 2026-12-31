import Foundation

@MainActor
final class ACPAgent: AgentProgram {
    enum Program { case antigravity, openCode }

    private var session = ""
    private var option: String?, effortOption: String?
    private var selected: String?, initial: String?
    private var levels = [String](), level: String?
    private var waiting: (text: String, image: Data?)?
    private var seesPictures = false
    private var serial = 0
    private var requests = [Int: String]()

    init(_ program: Program, executable: URL? = nil) {
        super.init(program == .antigravity ? .antigravity : .opencode, executable: executable)
    }

    private static let sandbox = """
    (version 1)
    (allow default)
    (deny process-exec)
    (allow process-exec (literal (param "PROGRAM")))
    (deny file-read* file-write*)
    (allow file-read-metadata)
    (allow file-read* (literal "/") (literal (param "PROGRAM"))
      (subpath "/System") (subpath "/usr/lib") (subpath "/usr/share") (subpath "/Library/Apple")
      (subpath "/private/var/db/timezone") (subpath "/private/etc/ssl") (literal "/private/etc/hosts")
      (literal "/private/etc/resolv.conf") (literal "/dev/random") (literal "/dev/urandom"))
    (allow file-read* file-write* (subpath (param "ROOT")) (literal "/dev/null"))

    """

    override func launch(_ process: AgentProcess) throws {
        session = ""
        requests.removeAll()
        waiting = nil
        if kind == .opencode {
            // OpenCode 2's ACP entry point starts a private server and rejects --standalone.
            let profile = Self.sandbox + #"""
            (allow file-read* file-write* (subpath (string-append (param "HOME") "/.local/share/opencode")))
            """#
            let settings: JSON = ["permission": ["*": "deny"], "snapshot": false, "share": "disabled",
                                  "instructions": [], "plugin": [], "agent": ["build": ["prompt": AgentSteps.instructions]]]
            let config = String(decoding: try JSONSerialization.data(withJSONObject: settings), as: UTF8.self)
            try process.run(["acp", "--log-level", "none"], environment: [
                "OPENCODE_CONFIG_CONTENT": config, "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_FREE_MODELS": "1",
                "OPENCODE_DISABLE_PROJECT_CONFIG": "1", "OPENCODE_DISABLE_CLAUDE_CODE": "1",
                "OPENCODE_DISABLE_MODELS_FETCH": "1", "OPENCODE_DISABLE_FILEWATCHER": "1",
                "XDG_CONFIG_HOME": process.root.path + "/config", "XDG_STATE_HOME": process.root.path + "/state",
                "XDG_CACHE_HOME": process.root.path + "/cache"
            ], profile: profile)
        } else {
            let profile = Self.sandbox + #"""
            (define state (string-append (param "HOME") "/.gemini/antigravity-cli"))
            (allow file-read* file-write* (subpath state))
            (deny file-read* file-write* (literal (string-append state "/settings.json")))
            """#
            let agent = process.cwd.appendingPathComponent(".agents/agents/jarvis")
            try FileManager.default.createDirectory(at: agent, withIntermediateDirectories: true)
            try """
            ---
            name: jarvis
            description: Mac voice assistant
            excludeDefaultComponents: true
            tools: []
            ---
            \(AgentSteps.instructions)
            """.write(to: agent.appendingPathComponent("agent.md"), atomically: true, encoding: .utf8)
            let settings = #"{"allowNonWorkspaceAccess":false,"permissions":{"deny":["read_file(*)","write_file(*)","command(*)","read_url(*)","execute_url(*)","download_url(*)","mcp(*)"]}}"#
            try process.run(["--settings", settings, "acp", "--include-default-customizations=false", "--agent", "jarvis",
                             "--disable-telemetry", "--log-file=/dev/null"], profile: profile)
        }
        call("initialize", ["protocolVersion": 1, "clientCapabilities": JSON(), "clientInfo": ["name": "jarvis", "version": "1"]])
    }

    private func call(_ method: String, _ params: JSON) {
        serial += 1
        requests[serial] = method
        child?.send(["jsonrpc": "2.0", "id": serial, "method": method, "params": params])
    }

    override func interrupt() {
        child?.send(["jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": session]])
    }

    override func prompt(_ text: String, image: Data?) {
        waiting = (text, image)
        settle()
    }

    /// Changes the model, then the reasoning, then sends what is waiting.
    private func settle() {
        let wanted = model ?? initial
        if let wanted, wanted != selected {
            guard choices.contains(where: { $0.id == wanted }) else { fail(); return }
            selected = wanted
            if let option { call("session/set_config_option", ["sessionId": session, "configId": option, "value": wanted]) }
            else { call("session/set_model", ["sessionId": session, "modelId": wanted]) }
        } else if let effortOption, let wanted = [effort, "none", "low"].compactMap({ $0 }).first(where: levels.contains), wanted != level {
            level = wanted
            call("session/set_config_option", ["sessionId": session, "configId": effortOption, "value": wanted])
        } else if let next = waiting {
            waiting = nil
            submit(next.text, next.image)
        } else { connected() }
    }

    private func readEffort(_ options: [JSON]) {
        guard let effort = options.first(where: { $0["category"] as? String == "thought_level" }) else { return }
        effortOption = effort["id"] as? String
        levels = (effort["options"] as? [JSON] ?? []).compactMap { $0["value"] as? String }
        level = effort["currentValue"] as? String
    }

    private func submit(_ text: String, _ image: Data?) {
        var parts: [JSON] = [["type": "text", "text": text]]
        if let image {
            parts.append(seesPictures ? ["type": "image", "mimeType": "image/jpeg", "data": image.base64EncodedString()]
                                      : ["type": "text", "text": "This program cannot open the picture. Use the list and @read."])
        }
        call("session/prompt", ["sessionId": session, "prompt": parts])
    }

    override func receive(_ message: JSON) {
        if let method = message["method"] as? String {
            let params = message["params"] as? JSON ?? [:]
            if let id = message["id"] { request(method, id, params) }
            else if method == "session/update", params["sessionId"] as? String == session, active,
                    let update = params["update"] as? JSON {
                if let type = update["sessionUpdate"] as? String, type == "tool_call" || type == "tool_call_update" {
                    unsafe()
                } else if update["sessionUpdate"] as? String == "agent_message_chunk",
                   let content = update["content"] as? JSON, content["type"] as? String == "text",
                   let text = content["text"] as? String { delta(text) }
            }
            return
        }
        guard let id = message["id"] as? Int, let method = requests.removeValue(forKey: id) else { malformed(); return }
        if let error = message["error"] { rejected(error); return }
        guard let result = message["result"] as? JSON else { malformed(); return }
        switch method {
        case "initialize":
            guard result["protocolVersion"] as? Int == 1, let child else { unsafe(); return }
            seesPictures = ((result["agentCapabilities"] as? JSON)?["promptCapabilities"] as? JSON)?["image"] as? Bool == true
            call("session/new", ["cwd": child.cwd.path, "mcpServers": []])
        case "session/new":
            guard let id = result["sessionId"] as? String, !id.isEmpty else { malformed(); return }
            session = id
            let options = result["configOptions"] as? [JSON] ?? []
            effortOption = nil
            levels = []
            readEffort(options)
            if let config = options.first(where: { $0["category"] as? String == "model" }) {
                option = config["id"] as? String
                selected = config["currentValue"] as? String
                let entries = (config["options"] as? [JSON] ?? []).flatMap { $0["options"] as? [JSON] ?? [$0] }
                choices = entries.compactMap { item in
                    (item["value"] as? String).map { AgentModel(id: $0, name: item["name"] as? String ?? $0, efforts: levels) }
                }
            } else {
                option = nil
                let models = result["models"] as? JSON
                selected = models?["currentModelId"] as? String
                choices = (models?["availableModels"] as? [JSON] ?? []).compactMap { item in
                    (item["modelId"] as? String).map { AgentModel(id: $0, name: item["name"] as? String ?? $0) }
                }
            }
            if kind == .opencode {
                // Local and anonymous models are available even before signing in.
                choices.removeAll { $0.id.hasPrefix("ollama/") || $0.id.hasSuffix("-free") }
                guard !choices.isEmpty else { signIn(); return }
            } else if choices.isEmpty && result["modes"] != nil { signIn(); return }
            initial = selected.flatMap { id in choices.contains { $0.id == id } ? id : nil } ?? choices.first?.id
            settle()
        case "session/set_config_option", "session/set_model":
            // Another model may offer other levels.
            readEffort(result["configOptions"] as? [JSON] ?? [])
            // What the program itself says it uses now, as proof for the log.
            let now = (result["configOptions"] as? [JSON] ?? []).compactMap { $0["category"] as? String == "model" || $0["category"] as? String == "thought_level" ? $0["currentValue"] as? String : nil }
            if !now.isEmpty { let line = "[Assistant] \(kind.name) confirms: \(now.joined(separator: ", "))"; DispatchQueue.main.async { AppState.shared?.appendLog(line) } }
            settle()
        case "session/prompt":
            guard active else { return }
            if result["stopReason"] as? String == "end_turn" { finish() }
            else { rejected(result["stopReason"] ?? "") }
        default: malformed()
        }
    }

    private func request(_ method: String, _ id: Any, _ params: JSON) {
        guard method == "session/request_permission" else {
            child?.send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Unavailable."]])
            return
        }
        let options = params["options"] as? [JSON] ?? []
        var outcome = ["outcome": "cancelled"]
        if let id = options.first(where: { $0["kind"] as? String == "reject_once" })?["optionId"] as? String {
            outcome = ["outcome": "selected", "optionId": id]
        }
        child?.send(["jsonrpc": "2.0", "id": id, "result": ["outcome": outcome]])
    }
}
