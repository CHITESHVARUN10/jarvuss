import Foundation

/// Learned routing for ambiguous/compound input after local fast paths.
///
/// Sends the cleaned utterance to the learned intent model: the small one built
/// into the Rust core, or T5 with `JARVIS_INTENT_MODEL=t5`. On success it returns the mapped plan and logs a
/// `model_hit`. On ANY failure — disabled, backend down, timeout, invalid
/// JSON, unknown intent, or low confidence — it logs a `model_miss` with the
/// reason and returns nil so the caller falls through to the existing
/// FastPathRouter → rules pipeline.
final class IntentModelRouter {

    /// Minimum mean token-probability for a model answer to be trusted.
    static let confidenceThreshold = 0.75

    private let client = IntentModelClient()
    private let isEnabled: Bool

    init() {
        let env = ProcessInfo.processInfo.environment["JARVIS_INTENT_MODEL"]?.lowercased()
        isEnabled = env != "off" && env != "0" && env != "false"
    }

    func route(_ text: String, requestID: UUID) async -> [PlannedAction]? {
        guard !Task.isCancelled else { return nil }
        guard isEnabled, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        // URLSession owns cancellable transport in both pipeline modes.
        let start = Date()
        do {
            let response = try await client.parse(text: text)
            try Task.checkCancellation()
            let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)

            guard response.parseOK, !response.actions.isEmpty else {
                logMiss(text: text, requestID: requestID, reason: "parse_fail",
                        raw: response.raw, confidence: response.confidence, elapsedMs: elapsedMs)
                return nil
            }
            guard response.confidence >= Self.confidenceThreshold else {
                logMiss(text: text, requestID: requestID, reason: "low_confidence",
                        raw: response.raw, confidence: response.confidence, elapsedMs: elapsedMs)
                return nil
            }
            PipelineTrace.current?.event("intent_decoded", fields: ["score": String(response.confidence), "decoder_ms": String(response.latencyMs)])
            guard let actions = IntentActionMapper.map(response.actions, sourceText: text) else {
                logMiss(text: text, requestID: requestID, reason: "unmappable",
                        raw: response.raw, confidence: response.confidence, elapsedMs: elapsedMs)
                return nil
            }

            IntentRouterLog.shared.append([
                "event": "model_hit",
                "request_id": requestID.uuidString,
                "text": text,
                "raw": response.raw,
                "actions": response.actions,
                "confidence": response.confidence,
                "latency_ms": response.latencyMs,
                "total_ms": elapsedMs,
            ])
            logWords("[IntentModel] hit (%.2f, %dms): %@",
                  response.confidence, elapsedMs, actions.map(\.description).joined(separator: ", "))
            return actions
        } catch {
            guard !Task.isCancelled else { return nil }
            let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
            logMiss(text: text, requestID: requestID, reason: "unavailable",
                    raw: String(describing: error), confidence: 0, elapsedMs: elapsedMs)
            return nil
        }
    }

    private func logMiss(text: String, requestID: UUID, reason: String,
                         raw: String, confidence: Double, elapsedMs: Int) {
        PipelineTrace.current?.event("intent_rejected", fields: ["reason": reason, "score": String(confidence), "duration_ms": String(elapsedMs)])
        IntentRouterLog.shared.append([
            "event": "model_miss",
            "request_id": requestID.uuidString,
            "text": text,
            "reason": reason,
            "raw": raw,
            "confidence": confidence,
            "total_ms": elapsedMs,
        ])
        logWords("[IntentModel] miss (%@): '%@'", reason, text)
    }
}
