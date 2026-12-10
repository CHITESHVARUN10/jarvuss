import AVFoundation
import Foundation

// MARK: - Service seams
//
// Protocols for AppState's collaborators so units are constructible with
// fakes (no mic / network / database in tests). Conformances sit next to
// each protocol; stored properties stay concrete only where views observe
// the concrete type (DBManager → StatsView), everything else injects the
// protocol with a concrete default — zero call-site churn.

// MARK: - LLMGenerating

/// Single local LLM. Production: OllamaClient.
protocol LLMGenerating {
    func generate(prompt: String) async -> String
}

extension OllamaClient: LLMGenerating {}

protocol IntentRouting {
    func route(_ text: String, requestID: UUID) async -> [PlannedAction]?
}

extension IntentModelRouter: IntentRouting {}

protocol ActionPlanning {
    func plan(from raw: String, requestID: UUID) async -> [PlannedAction]
    func planLocally(from raw: String, requestID: UUID) async -> [PlannedAction]
}

extension ActionPlanning {
    func planLocally(from raw: String, requestID: UUID) async -> [PlannedAction] { [] }
}

extension ActionPlanner: ActionPlanning {}

// MARK: - SpeakerVerifying

/// Voiceprint enroll / verify / reset / stats. Production: VoiceAuthClient.
protocol SpeakerVerifying {
    func warmUp() async
    func enroll(audio: VoiceAudioSample) async throws -> Int
    func verify(audio: VoiceAudioSample) async throws -> Double
    func verifyDetailed(audio: VoiceAudioSample) async throws -> VoiceVerificationResult
    func reset() async throws
    func enrolledCount() async throws -> Int
}

extension SpeakerVerifying {
    func warmUp() async {}
}

extension VoiceAuthClient: SpeakerVerifying {}

// MARK: - PlanExecuting

/// Runs a PlannedAction plan step-by-step. Production: ActionExecutor.
protocol PlanExecuting: AnyObject {
    var onLog: ((String) -> Void)? { get set }
    @discardableResult func execute(
        plan: [PlannedAction],
        onStepStart: @escaping @MainActor (PlannedAction) -> Void,
        onStepComplete: @escaping @MainActor (ActionResult) -> Void
    ) async -> [ActionResult]
}

extension ActionExecutor: PlanExecuting {}

// MARK: - AudioCapturing

/// Microphone lifecycle + recent-audio export. Production: MicManager.
protocol AudioCapturing {
    @MainActor func startListeningWithPermission(
        onLevelUpdate: @escaping (Float) -> Void,
        onAudioBuffer: ((AVAudioPCMBuffer) -> Void)?
    ) async throws
    @MainActor func stopListening()
    @MainActor func setInterruptionHandler(_ handler: @escaping (String) -> Void)
    func exportRecentAudioSample(durationSeconds: Double, targetSampleRate: Double?) throws -> VoiceAudioSample
}

extension AudioCapturing {
    @MainActor func setInterruptionHandler(_ handler: @escaping (String) -> Void) {}
}

extension MicManager: AudioCapturing {}

// MARK: - EventLogging

/// PostgreSQL event/stats logging. Production: DBManager.
///
/// AppState.dbManager stays concrete for now because StatsView observes
/// `DBManager` directly — migrating that view is a separate change. New
/// code should depend on this protocol instead.
protocol EventLogging: AnyObject {
    var loggingEnabled: Bool { get set }
    var isConfigured: Bool { get }

    func setup()
    func reloadConfiguration()
    func saveEvent(
        eventType: String,
        transcript: String?,
        targetPhrase: String?,
        score: Double?,
        matched: Bool?,
        phraseIndex: Int?,
        normalizedCommand: String?,
        executionResult: String?,
        metadata: [String: String]?
    )
    func upsertDailyStats(_ batches: [StatsBatch]) async -> Bool
    func fetchDailyStats(sinceDays: Int) async -> [DayBucket]
    func hasEnrollmentCompletionEvent() async -> Bool
}

extension DBManager: EventLogging {}
