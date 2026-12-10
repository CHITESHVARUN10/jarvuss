import Foundation

/// The app's single local LLM. Change here once — every planner, normalizer,
/// answer path, and the ⌘⇧D polish pass follows.
/// NEVER point this at mistral:7b or any 7B+ model: on a 24 GB Mac the
/// 7B weights (~4.4 GB) plus Whisper (~1.6 GB resident) plus the app push
/// unified memory past 10 GB and macOS starts compressing.
///
/// Why INSTRUCT, not a base model: every caller here asks the model to OBEY
/// ("convert this to that JSON", "clean this up, change nothing else").
/// A base model has no instruction-following tuning — it continues text in
/// the style of its corpus, so it happily writes prose around a JSON request
/// or silently drops fields, while an instruct model was post-trained on
/// (instruction, correct answer) pairs and treats the prompt as a command.
/// The trade-off runs the other way for raw creative completion, which
/// nothing in this app needs.
///
/// Memory guards live HERE, not at each call site:
/// - keepAliveSeconds: unload the model after 60 s idle so VRAM returns.
/// - timeout: a stuck Ollama call can never wedge the queue forever.
/// - Single-flight: requests wait their turn and receive their own output.
enum JarvisModel {
    static let name = "qwen2.5:1.5b-instruct"
    /// Alias kept for the ⌘⇧D polish pass (`DictationPolisher`) — the same
    /// model now serves the whole app, one resident model instead of two.
    static let formattingName = name
    static let unloadAfterIdleSeconds = 60
    static let requestTimeoutSeconds: TimeInterval = 60
}

final class OllamaClient {
    private let endpoint: URL
    private let session: URLSession
    private let gate: InferenceGate
    private let model: String
    private let recoverConnection: () async -> Bool

    // MARK: - Failure classification

    /// Stable prefix on every failure string `generate` returns. Callers use
    /// `isFailure` to tell a dead model from real output — without this, a
    /// transport error was shown and spoken as if it were the answer.
    static let failurePrefix = "Ollama error"

    static func isFailure(_ text: String) -> Bool {
        text.hasPrefix(failurePrefix)
    }

    /// One sentence the UI can show and speak; the raw transport detail goes
    /// to the log, never into a response card.
    static let unavailableMessage = "Ollama is unavailable. Check its status in Setup → Ollama."

    static func userMessage(for failure: String) -> String {
        if failure == timeoutMessage { return "Ollama took too long to answer. Try again." }
        if failure == missingModelFailure { return "Ollama is running. Pull \(JarvisModel.name) in Setup → Ollama." }
        if failure == offlineFailure { return "Ollama isn’t running. Start it in Setup → Ollama, then retry." }
        return unavailableMessage
    }

    private static let missingModelFailure = "\(failurePrefix): local model missing"
    private static let offlineFailure = "\(failurePrefix): local server unreachable"

    private static func failure(_ detail: String) -> String {
        "\(failurePrefix): \(detail). Make sure Ollama is running."
    }

    /// Ollama reports failures as {"error": "model … not found"} — surface
    /// that reason instead of a generic HTTP failure.
    private static func httpFailureDetail(_ data: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let message = object["error"] as? String, !message.isEmpty {
            return message
        }
        return "unexpected HTTP response"
    }

    private static let sharedGate = InferenceGate()
    private enum GenerationError: LocalizedError {
        case deadlineExceeded
        case upstream(Int, String)

        var errorDescription: String? {
            switch self {
            case .deadlineExceeded: return "Request deadline exceeded"
            case .upstream(_, let detail): return detail
            }
        }
    }
    static let timeoutMessage = "Ollama error: request deadline exceeded"

    init(model: String = JarvisModel.name,
         endpoint: URL = OllamaSetup.localGenerationURL,
         session: URLSession = .shared,
         gate: InferenceGate? = nil,
         recoverConnection: (() async -> Bool)? = nil) {
        self.endpoint = endpoint
        self.session = session
        self.gate = gate ?? Self.sharedGate
        self.recoverConnection = recoverConnection ?? {
            guard endpoint == OllamaSetup.localGenerationURL else { return false }
            return await OllamaSetup.wakeDesktopApp()
        }
        if model != JarvisModel.name && model != JarvisModel.formattingName {
            NSLog("[Ollama] WARNING: non-canonical model '%@' requested — forcing '%@' (7B+ models OOM this Mac)", model, JarvisModel.name)
            self.model = JarvisModel.name
        } else {
            self.model = model
        }
    }

    func generate(prompt: String) async -> String {
        await generate(prompt: prompt, timeout: JarvisModel.requestTimeoutSeconds)
    }

    func generateConversation(prompt: String) async -> String {
        await generate(prompt: prompt, timeout: JarvisModel.requestTimeoutSeconds, stream: true)
    }

    /// One wall-clock budget includes admission, model load and generation.
    /// Both branches cooperate with cancellation; no unstructured inference
    /// task can keep the task-group scope alive after its deadline.
    func generate(prompt: String, timeout: TimeInterval, kind: InferenceBudget.Kind = .interactive,
                  stream: Bool = false, maxTokens: Int? = nil, system: String? = nil) async -> String {
        guard timeout > 0 else { return Self.timeoutMessage }
        do {
            return try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask { [self] in
                    try await gate.acquire()
                    do {
                        try Task.checkCancellation()
                        let text = try await InferenceBudget.shared.run(kind) {
                            try await self.runGenerate(prompt: prompt, timeout: timeout, stream: stream, maxTokens: maxTokens,
                                                       canRecover: kind == .interactive, system: system)
                        }
                        await gate.release()
                        return text
                    } catch {
                        await gate.release()
                        throw error
                    }
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(timeout))
                    throw GenerationError.deadlineExceeded
                }
                defer { group.cancelAll() }
                guard let first = try await group.next() else { throw CancellationError() }
                return first
            }
        } catch GenerationError.deadlineExceeded {
            return Self.timeoutMessage
        } catch let error as URLError where error.code == .timedOut {
            return Self.timeoutMessage
        } catch let error as URLError where error.code == .cannotConnectToHost {
            return Self.offlineFailure
        } catch GenerationError.upstream(404, let detail) where detail.localizedCaseInsensitiveContains("model") {
            return Self.missingModelFailure
        } catch {
            return Self.failure(error.localizedDescription)
        }
    }

    private func runGenerate(prompt: String, timeout: TimeInterval, stream: Bool, maxTokens: Int?,
                             canRecover: Bool, system: String?) async throws -> String {
        let url = system == nil ? endpoint : endpoint.deletingLastPathComponent().appendingPathComponent("chat")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = timeout

        // keep_alive unloads the model 60 s after last use so VRAM returns
        // to the system instead of sitting resident between commands.
        let payload = OllamaGenerateRequest(
            model: model,
            prompt: system == nil ? prompt : nil,
            messages: system.map { [.init(role: "system", content: $0), .init(role: "user", content: prompt)] },
            stream: stream && system == nil,
            keepAliveSeconds: JarvisModel.unloadAfterIdleSeconds,
            options: maxTokens.map { ["num_predict": $0] }
        )
        request.httpBody = try JSONEncoder().encode(payload)
        let raw: String
        do {
            raw = try await readResponse(request, stream: payload.stream, chat: system != nil)
        } catch let error as URLError where error.code == .cannotConnectToHost && canRecover {
            guard await recoverConnection() else { throw error }
            try Task.checkCancellation()
            raw = try await readResponse(request, stream: payload.stream, chat: system != nil)
        }
        try Task.checkCancellation()
        let response = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if maxTokens == nil { StatsRecorder.shared.recordLLM(promptChars: prompt.count, responseChars: response.count) }
        return response
    }

    private func readResponse(_ request: URLRequest, stream: Bool, chat: Bool) async throws -> String {
        if stream { return try await readConversation(request) }
        let (data, response) = try await session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else { throw GenerationError.upstream(code, Self.httpFailureDetail(data)) }
        let decoded = try JSONDecoder().decode(OllamaGenerateResponse.self, from: data)
        guard let output = chat ? decoded.message?.content : decoded.response else {
            throw GenerationError.upstream(code, "Response is missing the generated text")
        }
        return output
    }

    private func readConversation(_ request: URLRequest) async throws -> String {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                if body.count == 8192 { break }
            }
            throw GenerationError.upstream((response as? HTTPURLResponse)?.statusCode ?? 0, Self.httpFailureDetail(body))
        }
        let decoder = JSONDecoder()
        var text = ""
        for try await line in bytes.lines {
            try Task.checkCancellation()
            let frame = try decoder.decode(OllamaStreamFrame.self, from: Data(line.utf8))
            if let error = frame.error { throw GenerationError.upstream(http.statusCode, error) }
            if let chunk = frame.response, !chunk.isEmpty {
                if text.isEmpty { PipelineTrace.current?.event("ollama_first_token") }
                text.append(chunk)
            }
            if frame.done == true { return text }
        }
        throw GenerationError.upstream(http.statusCode, "Response ended before completion")
    }

}

private struct OllamaGenerateRequest: Codable {
    let model: String
    let prompt: String?
    let messages: [OllamaMessage]?
    let stream: Bool
    let keepAliveSeconds: Int
    let options: [String: Int]?

    enum CodingKeys: String, CodingKey {
        case model, prompt, messages, stream, options
        case keepAliveSeconds = "keep_alive"
    }
}

private struct OllamaMessage: Codable {
    let role: String
    let content: String
}

private struct OllamaGenerateResponse: Decodable {
    let response: String?
    let message: OllamaMessage?
}


private struct OllamaStreamFrame: Decodable {
    let response: String?
    let done: Bool?
    let error: String?
}
