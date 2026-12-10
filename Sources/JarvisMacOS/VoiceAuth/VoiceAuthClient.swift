import Foundation

// MARK: - Response types

struct VoiceAuthVerifyResponse: Codable {
    let similarity: Double
    let max_similarity: Double?
    let avg_similarity: Double?
    let confidence: String?       // "strong", "low", "rejected", "none"
    let samples_compared: Int?
}

struct VoiceAuthEnrollResponse: Codable {
    let enrolled_count: Int
}

struct VoiceAuthStatsResponse: Codable {
    let enrolled_count: Int
}

// MARK: - Verification result (app-side)

struct VoiceVerificationResult {
    let similarity: Double          // weighted final score
    let maxSimilarity: Double
    let avgSimilarity: Double
    let confidence: VoiceConfidence
    let samplesCompared: Int
}

enum VoiceConfidence: String {
    case strong   = "strong"
    case low      = "low"
    case rejected = "rejected"
    case none     = "none"

    var displayLabel: String {
        switch self {
        case .strong:   return "Verified (Strong)"
        case .low:      return "Verified (Low Confidence)"
        case .rejected: return "Rejected"
        case .none:     return "No Profile"
        }
    }

    var emoji: String {
        switch self {
        case .strong:   return "✅"
        case .low:      return "⚠️"
        case .rejected: return "❌"
        case .none:     return "❌"
        }
    }
}

// MARK: - Errors

enum VoiceAuthClientError: LocalizedError {
    case invalidResponse
    case backendUnavailable
    case rejected(Int)

    var errorDescription: String? {
        switch self {
        case .rejected(let status):
            return "Voice verification was rejected by the service (HTTP \(status))."
        case .invalidResponse:
            return "Voice auth service returned an invalid response."
        case .backendUnavailable:
            return "Voice auth service is unavailable at localhost:8000."
        }
    }
}

// MARK: - Client

final class VoiceAuthClient {
    private let baseURL: URL

    init(baseURL: URL = URL(string: "http://127.0.0.1:8000")!) {
        self.baseURL = baseURL
    }

    func warmUp() async {
        var request = URLRequest(url: baseURL.appendingPathComponent("voice/warmup"))
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        _ = try? await BackendAccess.data(for: request)
    }

    func enroll(audio: VoiceAudioSample) async throws -> Int {
        let data = try await sendAudio(endpoint: "enroll", audio: audio)
        let decoded = try JSONDecoder().decode(VoiceAuthEnrollResponse.self, from: data)
        return decoded.enrolled_count
    }

    /// Legacy simple verify — returns just the similarity score.
    func verify(audio: VoiceAudioSample) async throws -> Double {
        let result = try await verifyDetailed(audio: audio)
        return result.similarity
    }

    /// Detailed verify — returns weighted score, breakdown, and confidence.
    func verifyDetailed(audio: VoiceAudioSample) async throws -> VoiceVerificationResult {
        let data = try await sendAudio(endpoint: "verify", audio: audio)
        let decoded = try JSONDecoder().decode(VoiceAuthVerifyResponse.self, from: data)

        let confidence: VoiceConfidence
        switch decoded.confidence {
        case "strong":   confidence = .strong
        case "low":      confidence = .low
        case "rejected": confidence = .rejected
        default:         confidence = .none
        }

        return VoiceVerificationResult(
            similarity: decoded.similarity,
            maxSimilarity: decoded.max_similarity ?? decoded.similarity,
            avgSimilarity: decoded.avg_similarity ?? decoded.similarity,
            confidence: confidence,
            samplesCompared: decoded.samples_compared ?? 0
        )
    }

    static func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw VoiceAuthClientError.invalidResponse }
        guard (200...299).contains(http.statusCode) else { throw VoiceAuthClientError.rejected(http.statusCode) }
    }

    static func classify(_ error: Error) -> Error {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return CancellationError() }
        if error is URLError || error is BackendAccessError { return VoiceAuthClientError.backendUnavailable }
        return error
    }

    static func isUnavailable(_ error: Error) -> Bool {
        if case VoiceAuthClientError.backendUnavailable = error { return true }
        if let network = error as? URLError { return network.code != .cancelled }
        return error is BackendAccessError
    }

    func reset() async throws {
        var request = URLRequest(url: baseURL.appendingPathComponent("reset"))
        request.httpMethod = "POST"
        request.timeoutInterval = 30

        do {
            let (_, response) = try await BackendAccess.data(for: request)
            try Self.validate(response)
        } catch {
            throw Self.classify(error)
        }
    }

    func enrolledCount() async throws -> Int {
        var request = URLRequest(url: baseURL.appendingPathComponent("stats"))
        request.httpMethod = "GET"
        request.timeoutInterval = 10

        do {
            let (data, response) = try await BackendAccess.data(for: request)
            try Self.validate(response)
            let decoded = try JSONDecoder().decode(VoiceAuthStatsResponse.self, from: data)
            return decoded.enrolled_count
        } catch {
            throw Self.classify(error)
        }
    }

    private func sendAudio(endpoint: String, audio: VoiceAudioSample) async throws -> Data {
        try await InferenceBudget.shared.run {
            try await self.sendAdmittedAudio(endpoint: endpoint, audio: audio)
        }
    }

    private func sendAdmittedAudio(endpoint: String, audio: VoiceAudioSample) async throws -> Data {
        PipelineTrace.current?.event("voice_\(endpoint)_started")
        defer { PipelineTrace.current?.event("voice_\(endpoint)_finished") }
        var request = URLRequest(url: baseURL.appendingPathComponent(endpoint))
        request.httpMethod = "POST"
        request.timeoutInterval = 60

        do {
            if audio.sampleRate == 16_000, !audio.samples.isEmpty,
               audio.samples.count <= 10 * 1024 * 1024 / MemoryLayout<Float>.size {
                request.setValue("application/vnd.jarvis.pcm-f32le-16000", forHTTPHeaderField: "Content-Type")
                request.httpBody = audio.samples.withUnsafeBytes { Data($0) }
                let (data, response) = try await BackendAccess.data(for: request)
                // Older helpers reject an unknown body format before enrollment
                // or verification runs. Keep their multipart contract usable.
                if (response as? HTTPURLResponse)?.statusCode != 422 {
                    try Self.validate(response)
                    return data
                }
                try Task.checkCancellation()
            }
            return try await sendLegacyAudio(audio, request: request)
        } catch {
            throw Self.classify(error)
        }
    }

    private func sendLegacyAudio(_ audio: VoiceAudioSample, request original: URLRequest) async throws -> Data {
        var request = original
        let boundary = "Boundary-\(UUID().uuidString)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let audioData = try audio.waveData()
        var body = Data(capacity: audioData.count + 256)

        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"sample.wav\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(audioData)
        body.append("\r\n".data(using: .utf8)!)
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)

        request.httpBody = body

        let (data, response) = try await BackendAccess.data(for: request)
        try Self.validate(response)
        return data
    }
}

