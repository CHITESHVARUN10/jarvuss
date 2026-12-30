import Foundation

@MainActor
final class ClaudeAgent: AgentProgram {
    private var verified = false, streamed = false

    init(executable: URL? = nil) {
        super.init(.claude, executable: executable)
    }

    override var restartsForModel: Bool { true }

    override func launch(_ process: AgentProcess) throws {
        // Safe mode still loads Claude's bundled plugins.
        let bundled = ["agents-md", "flag", "flag-gate", "plugin-authoring", "privacy", "telemetry", "verbs", "you-should-know"]
        let settings: JSON = ["disableAllHooks": true, "autoMemoryEnabled": false, "alwaysThinkingEnabled": false,
                              "enabledPlugins": Dictionary(uniqueKeysWithValues: bundled.map { ("cc-plugin-\($0)@builtin", false) })]
        try process.run([
            "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--include-partial-messages", "--tools", "", "--restricted", "--safe-mode", "--setting-sources", "",
            "--strict-mcp-config", "--disable-slash-commands", "--no-session-persistence", "--no-chrome",
            "--settings", String(decoding: try JSONSerialization.data(withJSONObject: settings), as: UTF8.self),
            "--permission-mode", "dontAsk", "--permission-prompts", "none", "--effort", effort ?? "low",
            "--system-prompt", AgentSteps.instructions
        ] + (model.map { ["--model", $0] } ?? []), environment: ["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1", "CLAUDE_CODE_DISABLE_AUTO_MEMORY": "1",
                         "CLAUDE_CODE_TMPDIR": process.root.path])
        control("initialize")
    }

    private func control(_ name: String, _ args: JSON = [:]) {
        child?.send(["type": "control_request", "request_id": name, "request": args.merging(["subtype": name]) { _, new in new }])
    }

    override func prompt(_ text: String, image: Data?) {
        streamed = false
        verified = false
        let content: Any = image.map { image -> Any in
            [["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": image.base64EncodedString()]], ["type": "text", "text": text]] as [JSON]
        } ?? text
        child?.send(["type": "user", "message": ["role": "user", "content": content], "parent_tool_use_id": NSNull()])
    }

    override func interrupt() { control("interrupt") }

    override func receive(_ message: JSON) {
        guard let type = message["type"] as? String else { malformed(); return }
        switch type {
        case "control_request":
            guard let id = message["request_id"] as? String else { malformed(); return }
            let denial = ["behavior": "deny", "message": "Tools are disabled."]
            child?.send(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": denial]])
        case "control_response":
            guard let reply = message["response"] as? JSON, reply["subtype"] as? String == "success" else {
                rejected(message["response"] ?? ""); return
            }
            if reply["request_id"] as? String == "initialize" {
                guard let body = reply["response"] as? JSON else { malformed(); return }
                guard let account = body["account"] as? JSON, account["apiProvider"] as? String == "firstParty",
                      account["apiKeySource"] == nil, account["subscriptionType"] is String else { signIn(); return }
                guard body["current_permission_mode"] as? String == "dontAsk",
                      (body["commands"] as? [JSON])?.isEmpty == true else { unsafe(); return }
                choices = (body["models"] as? [JSON] ?? []).compactMap { item in
                    guard let id = item["value"] as? String, id != "default" else { return nil }
                    // The description starts with the full name, such as "Haiku 5.5 · Fastest".
                    let name = item["displayName"] as? String ?? id
                    let full = (item["description"] as? String)?.components(separatedBy: " · ").first ?? ""
                    return AgentModel(id: id, name: full.hasPrefix(name) && full.count < 30 ? full : name,
                                      efforts: item["supportedEffortLevels"] as? [String] ?? [])
                }
                connected()
            }
        case "system" where message["subtype"] as? String == "init":
            guard let names = message["tools"] as? [String], names.allSatisfy({ $0 == "EndConversation" }),
                  ["plugins", "skills", "mcp_servers", "slash_commands"].allSatisfy({ message[$0] == nil || (message[$0] as? [Any])?.isEmpty == true })
            else { unsafe(); return }
            verified = true
        case "stream_event" where active:
            guard verified, let event = message["event"] as? JSON else { unsafe(); return }
            if let block = event["content_block"] as? JSON, isTool(block) { unsafe(); return }
            if let chunk = event["delta"] as? JSON, chunk["type"] as? String == "text_delta",
               let text = chunk["text"] as? String {
                streamed = true
                delta(text)
            }
        case "assistant" where active:
            if let error = message["error"] as? String { rejected(error); return }
            if let body = message["message"] as? JSON, let blocks = body["content"] as? [JSON],
               blocks.contains(where: isTool) { unsafe() }
        case "result" where active:
            guard message["subtype"] as? String == "success", message["is_error"] as? Bool != true else {
                rejected(message["errors"] ?? message["result"] ?? ""); return
            }
            guard verified else { unsafe(); return }
            if !streamed, let text = message["result"] as? String { delta(text) }
            finish()
        default: break
        }
    }

    private func isTool(_ block: JSON) -> Bool {
        (block["type"] as? String)?.hasSuffix("tool_use") == true && block["name"] as? String != "EndConversation"
    }
}
