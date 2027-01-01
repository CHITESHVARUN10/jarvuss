import AppKit
import Foundation
import Combine
import SwiftUI

@MainActor
final class AppState: ObservableObject {
    enum AssistantState: String {
        case idle = "Idle"
        case listening = "Listening for wake word"
        case recording = "Recording command"
        case processing = "Processing"
        case executing = "Executing"
    }

    enum VoiceSessionState: String {
        case idle = "Idle"
        case active = "Session Active"
    }

    static weak var shared: AppState?

    @Published var assistantState: AssistantState = .idle
    @Published var voiceSessionState: VoiceSessionState = .idle
    @Published var sessionExpiresAt: Date? = nil
    /// Follow-up grace after a command, in seconds.
    @Published var sessionTimeoutSeconds: Int =
        min(max(UserDefaults.standard.object(forKey: "jarvis.sessionTimeoutSeconds") as? Int ?? 10, 1), 600) {
        didSet {
            UserDefaults.standard.set(sessionTimeoutSeconds, forKey: "jarvis.sessionTimeoutSeconds")
        }
    }
    /// Assistant mode turns itself off after this many quiet minutes.
    @Published var assistantWindowMinutes: Int =
        min(max(UserDefaults.standard.object(forKey: "jarvis.assistantWindowMinutes") as? Int ?? 5, 1), 30) {
        didSet { UserDefaults.standard.set(assistantWindowMinutes, forKey: "jarvis.assistantWindowMinutes") }
    }
    private var assistantLastUsed = Date()
    /// Live listening goes on afterwards when it was on before.
    private var wasListening = false
    var sessionTimeout: TimeInterval { TimeInterval(sessionTimeoutSeconds) }
    private var sessionTimer: Timer? = nil

    private static let sessionExitPhrases: [String] = [
        "stop listening",
        "go to sleep",
        "that's all",
        "goodbye jarvis"
    ]
    @Published var micActive = false
    /// Assistant mode is on with the microphone off, until the user goes on.
    @Published private(set) var assistantPaused = false
    let audioTelemetry = AudioTelemetryStore()
    @Published var lastRecognizedSpeech = ""
    @Published var currentCommand = ""
    @Published var lastCommandForReview = ""
    @Published var lastCommandTraceID: UUID?
    @Published var logs: [String] = []
    @Published var commandInput = ""
    @Published var voiceModeEnabled = false
    /// Local helper process policy — Automatic (start on demand, idle out),
    /// Always running (launch at boot), or Off (never start).
    @Published var backendMode: BackendMode = BackendServiceManager.mode {
        didSet {
            guard oldValue != backendMode else { return }
            BackendServiceManager.mode = backendMode
            Task { @MainActor in
                await applyBackendMode(backendMode)
            }
        }
    }
    /// First-run setup: false until "Finish setup" (Setup pane). Drives the
    /// initial pane selection and the rail badge.
    @Published var setupCompleted: Bool = UserDefaults.standard.bool(forKey: "jarvis.setup.completed") {
        didSet { UserDefaults.standard.set(setupCompleted, forKey: "jarvis.setup.completed") }
    }
    /// Active section — AppState-owned so pages can deep-link each other
    /// (Setup → Connections). Assistant is the workspace entry point; the
    /// first-run checklist lives under Preferences and keeps its own badge.
    @Published var activeSection: RailSection = .assistant
    @Published var expandedSettingsGroup: GeneralSettingsGroup?
    @Published var voiceSettingsTab: VoiceSettingsTab = .recognition
    /// Swift → Rust migration flag: command understanding routed through the
    /// Rust core (validator, safety, app aliases, fast-path + rules). OFF keeps
    /// the Swift pipeline and logs shadow-parity lines for comparison.
    @Published var useRustPipeline: Bool = JarvisFlags.useRustPipeline {
        didSet { JarvisFlags.useRustPipeline = useRustPipeline }
    }
    /// Self-protection ceiling in GB (0 = off) — the MemoryGuard watchdog
    /// terminates the app past it. UserDefaults-backed so it survives
    /// relaunch; default scales with physical RAM on first run.
    @Published var memoryLimitGB: Int =
        (UserDefaults.standard.object(forKey: MemoryGuard.limitDefaultsKey) as? Int)
        ?? MemoryGuard.defaultLimitGB(physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory) {
        didSet { UserDefaults.standard.set(memoryLimitGB, forKey: MemoryGuard.limitDefaultsKey) }
    }
    /// Dictation diagnostics (Assistant → Behaviour): one JSONL line per
    /// dictation with the raw input, rules/final text, and timing breakdown.
    @Published var dictationDevLogEnabled: Bool =
        UserDefaults.standard.bool(forKey: DictationDevLog.defaultsKey) {
        didSet { UserDefaults.standard.set(dictationDevLogEnabled, forKey: DictationDevLog.defaultsKey) }
    }
    @Published var automations: [VoiceAutomation] = []
    @Published var backendStatus: String = "Not started"
    @Published var backendStartupError: String?
    // MARK: - Connectors (Spotify)
    /// Presence-only state for the installed native Spotify app; never holds secrets.
    @Published var spotifyNativeAvailable: Bool = false
    @Published var spotifyLinked: Bool = false
    @Published var spotifyStatusText: String = "Not connected"
    /// Keeps spoken commands and their results in the local database and logs.
    @Published var eventLoggingEnabled: Bool = RuntimeConfiguration.savesRequests {
        didSet {
            UserDefaults.standard.set(eventLoggingEnabled, forKey: RuntimeConfiguration.savesRequestsKey)
            dbManager.loggingEnabled = eventLoggingEnabled
        }
    }
    /// Recent commands ring (last 5) for the Assistant pane.
    @Published var recentCommands: [String] = []
    let commandResults = PassthroughSubject<DesktopCommandResult, Never>()
    /// When true, Jarvis speaks its responses aloud via AVSpeechSynthesizer.
    @Published var voiceResponseEnabled: Bool = false
    /// Current display brightness level (0-100) for UI display and controls.
    @Published var currentBrightness: Int = 50
    /// Current display contrast level (0-100, external monitors via DDC/CI).
    @Published var currentContrast: Int = 50

    let popupManager = PopupManager()

    var activeCommandRunToken: UUID?
    let micManager: AudioCapturing
    private let logger: Logger
    let dbManager: DBManager
    let actionExecutor: PlanExecuting
    let appNotes: AppNotes
    let routineRecorder = RoutineRecorder()
    private let automationStore: AutomationStore
    let actionPlanner: ActionPlanning
    let statsRecorder: StatsRecorder
    let intentLog: IntentRouterLog
    let presentsUI: Bool
    private let emergencyDisplayRecovery: @MainActor () -> Void
    private let backendServiceManager = BackendServiceManager.shared
    private let displayController = DisplayController()
    let commandQueue = CommandQueueManager()

    private var smoothedAudioLevelDB: Float = -160.0
    /// False until the first real level arrives after a mic (re)start — the
    /// seed replaces the -160 dB cold start that delayed VAD onset ~250 ms.
    private var smoothedAudioLevelSeeded = false
    /// Last text spoken aloud by TTS — used to suppress echo capture.
    private var lastSpokenResponseText: String = ""
    private var lastSpokenResponseAt: Date = .distantPast
    private let ttsEchoSuppressWindow: TimeInterval = 3.0
    /// True while TTS is actively speaking — mic command processing is blocked during this period.
    private var isTTSSpeaking: Bool = false
    /// Tracks whether the current final transcript was already handled by the batch path.
    private var lastBatchHandledTranscript: String = ""
    private static let maxBatchSize = 3
    private var pendingWakeWordDetected = false
    private var pendingWakeWordDetectedAt = Date.distantPast
    private var isStoppingMicrophone = false
    var lastIgnored = ""
    /// The last words in assistant mode, because a pause can cut one request in two.
    private var lastSpoken: (text: String, at: Date, sent: Bool)?
    @Published private(set) var livePartial = ""
    /// The wake word was said alone, so the next phrase is the command.
    private var awaitingCommandAfterWake = false
    /// A verb said without its target, kept for the next phrase.
    private var danglingVerb: String?
    private var lastLiveResult: DesktopCommandResult?
    /// Counts exit phrases, so a command still finishing cannot reopen the window.
    private var sessionExits = 0
    private var spokenApps = SpokenAppMatcher(names: [])
    private let early = EarlyStart()
    /// Speaking a reply would close the microphone in the middle of the sentence.
    var isStartingEarly = false
    private var liveListenerPreparing: UUID?
    private var interruptionResumes: [Date] = []
    private var interruptionToken: UUID?
    private let smoothingFactor: Float = 0.35
    /// How long after hearing "Jarvis" a follow-up without the wake word is
    /// still accepted as its command ("Jarvis" … pause … "open Spotify").
    private static let pendingWakeWordGraceSeconds: TimeInterval = 8.0
    var displayProfileName: String { displayController.profileName }

    var eventLogText: String {
        logs.joined(separator: "\n")
    }

    init(
        micManager: AudioCapturing = MicManager.shared,
        logger: Logger = Logger(),
        dbManager: DBManager = DBManager(),
        actionPlanner: ActionPlanning = ActionPlanner(),
        actionExecutor: PlanExecuting = ActionExecutor(),
        statsRecorder: StatsRecorder = .shared,
        intentLog: IntentRouterLog = .shared,
        activateServices: Bool = true,
        appNotes: AppNotes? = nil,
        automationStore: AutomationStore = AutomationStore(),
        emergencyDisplayRecovery: (@MainActor () -> Void)? = nil
    ) {
        self.micManager = micManager
        self.logger = logger
        self.dbManager = dbManager
        self.actionPlanner = actionPlanner
        self.actionExecutor = actionExecutor
        self.statsRecorder = statsRecorder
        self.intentLog = intentLog
        self.appNotes = appNotes ?? AppNotes(file: activateServices ? RuntimeConfiguration.dataDirectory.appendingPathComponent("app-notes.json") : nil)
        self.automationStore = automationStore
        self.presentsUI = activateServices
        self.emergencyDisplayRecovery = emergencyDisplayRecovery ?? { DisplayRecovery.shared.restore() }
        micManager.setInterruptionHandler { [weak self] message in
            MainActor.assumeIsolated {
                guard let self else { return }
                let pillActive = self.presentsUI && DictationController.shared.hasModalSession
                let wasLive = self.isLiveListening
                self.stopMicrophone(cancelPill: false)
                self.microphoneError = message
                self.appendLog(message)
                if pillActive { DictationController.shared.presentCaptureFailure(message) }
                else if self.presentsUI, wasLive { self.resumeListeningAfterInterruption() }
                else if self.presentsUI {
                    self.popupManager.show(message: message, icon: "mic.slash", duration: 6)
                }
            }
        }
        guard activateServices else { return }
        AppState.shared = self
        commandQueue.onCancel = { [weak self] in self?.invalidateActiveCommand() }
        commandQueue.onLog = { [weak self] msg in
            Task { @MainActor in self?.appendLog(msg) }
        }
        actionExecutor.onLog = { [weak self] msg in
            Task { @MainActor in self?.appendLog(msg) }
        }
        displayController.onLog = { [weak self] msg in
            Task { @MainActor in self?.appendLog(msg) }
        }
        // Action pill (⌘⇧A): the press is the intent — no wake word, no
        // voice-mode gate. Runs through the same path as typed commands.
        STTRouter.shared.onActionTranscript = { [weak self] text in
            MainActor.assumeIsolated {
                self?.handleActionPillCommand(text)
            }
        }
        // Live partials (per-chunk stitch, ~6 s cadence) drive the main
        // window "LIVE TRANSCRIPT" card while the user is still talking.
        STTRouter.shared.onCommandPartial = { [weak self] text in
            MainActor.assumeIsolated {
                guard let self, self.isLiveListening, !self.isStoppingMicrophone else { return }
                self.handleTranscript(text, isFinal: false)
            }
        }
        STTRouter.shared.onLog = { [weak self] msg in
            Task { @MainActor in self?.appendLog(msg) }
        }
        let listener = LiveCommandListener.shared
        listener.vocabulary = { [weak self] in
            guard let self else { return ["Jarvis"] }
            return self.spokenApps.vocabulary(routines: self.automations.filter { $0.isDisabled != true }.map(\.keyword))
        }
        listener.inSession = { [weak self] in self?.acceptsFollowUp ?? false }
        listener.onLog = { [weak self] in self?.appendLog($0) }
        listener.onPartial = { [weak self] text in
            guard let self, self.isLiveListening, !self.isStoppingMicrophone else { return }
            self.handleTranscript(text, isFinal: false)
        }
        listener.onFinal = { [weak self] text, trace in
            guard let self, self.isLiveListening, !self.isStoppingMicrophone else { return }
            self.appendLog("[Speech][live] FINAL: '\(text)'")
            CommandTestHarness.shared.finishSpeechTrial(mode: "live", model: "apple", transcript: text)
            PipelineTrace.$current.withValue(trace) {
                self.handleTranscript(text, isFinal: true)
            }
        }
        listener.onError = { [weak self] message in
            guard let self else { return }
            CommandTestHarness.shared.finishSpeechTrial(mode: "live", model: "apple", error: message)
            self.stopMicrophone(cancelPill: false)
            self.appendLog("[Speech][live] \(message)")
            self.microphoneError = message
            self.popupManager.show(message: "Live listening stopped. \(message)", icon: "mic.slash", duration: 6)
        }
        // Wire TTS echo suppression: track every text we speak so the mic
        // ignores transcripts that mirror our own output.
        // Also set isTTSSpeaking flag to block all command processing during speech.
        ResponseEngine.shared.onSpeak = { [weak self] spokenText in
            Task { @MainActor in
                self?.lastSpokenResponseText = spokenText
                self?.lastSpokenResponseAt   = Date()
                self?.isTTSSpeaking = true
                LiveCommandListener.shared.setMuted(true, for: .speaking)
            }
        }
        ResponseEngine.shared.onSpeakEnd = { [weak self] in
            Task { @MainActor in
                self?.isTTSSpeaking = false
                LiveCommandListener.shared.setMuted(false, for: .speaking)
            }
        }

        self.automations = automationStore.load()
        dbManager.loggingEnabled = eventLoggingEnabled
        refreshBrightness()
        refreshContrast()
        // The recorder buffers usage in a file and moves it to the database.
        statsRecorder.onFlush = { [dbManager] batch in
            await dbManager.upsertDailyStats(batch)
        }

        sessionTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkSessionExpiration()
            }
        }
    }

    // MARK: - Display Brightness UI Controls

    func refreshBrightness() {
        if let val = displayController.getCurrentBrightness() {
            currentBrightness = val
        }
    }

    func increaseBrightnessUI() {
        let msg = displayController.execute(.increaseBrightness(by: 10))
        appendLog("[UI] \(msg)")
        refreshBrightness()
    }

    func decreaseBrightnessUI() {
        let msg = displayController.execute(.decreaseBrightness(by: 10))
        appendLog("[UI] \(msg)")
        refreshBrightness()
    }

    func setBrightnessUI(_ percent: Int) {
        let msg = displayController.execute(.setBrightness(percent))
        appendLog("[UI] \(msg)")
        refreshBrightness()
    }

    // MARK: - Display Contrast UI Controls

    func refreshContrast() {
        if let val = displayController.getCurrentContrast() {
            currentContrast = val
        }
    }

    func increaseContrastUI() {
        let msg = displayController.execute(.increaseContrast(by: 10))
        appendLog("[UI] \(msg)")
        refreshContrast()
    }

    func decreaseContrastUI() {
        let msg = displayController.execute(.decreaseContrast(by: 10))
        appendLog("[UI] \(msg)")
        refreshContrast()
    }

    func setContrastUI(_ percent: Int) {
        let msg = displayController.execute(.setContrast(percent))
        appendLog("[UI] \(msg)")
        refreshContrast()
    }

    // MARK: - Voice Session State Management (Requirement 1 - 6, 8)

    func checkSessionExpiration() {
        checkAssistantMode()
        guard voiceSessionState == .active, let expiresAt = sessionExpiresAt else { return }
        if Date() > expiresAt {
            transitionToSessionState(.idle, reason: "session expired after timeout (\(Int(sessionTimeout))s)")
        }
    }

    func transitionToSessionState(_ newState: VoiceSessionState, reason: String) {
        let oldState = voiceSessionState
        guard oldState != newState else { return }
        voiceSessionState = newState
        if newState == .idle {
            sessionExpiresAt = nil
            awaitingCommandAfterWake = false
            danglingVerb = nil
        }
        appendLog("[VoiceSession] State transition: \(oldState.rawValue) → \(newState.rawValue) (\(reason))")
    }

    func extendSessionTimeout(forCommand command: String) {
        let newExpiry = Date().addingTimeInterval(sessionTimeout)
        // A command never shortens the longer window "Jarvis" alone opened.
        sessionExpiresAt = max(newExpiry, sessionExpiresAt ?? .distantPast)
        let timeStr = newExpiry.formatted(date: .omitted, time: .standard)
        if voiceSessionState != .active {
            transitionToSessionState(.active, reason: "command: '\(command)'")
        } else {
            appendLog("[VoiceSession] Session extended (+\(Int(sessionTimeout))s) by command: '\(command)'. Expires at \(timeStr)")
        }
    }

    // MARK: - Fix #1: Hard Reset Voice Pipeline
    /// Wipes ALL cross-transcript state so no stale command can bleed into
    /// a new voice recognition session. Called before every session restart.
    private func resetVoicePipelineState() {
        lastBatchHandledTranscript   = ""
        pendingWakeWordDetected      = false
        pendingWakeWordDetectedAt    = .distantPast
        smoothedAudioLevelSeeded     = false
        appendLog("[Voice] Pipeline state hard-reset.")
    }

    private var bootstrapTask: Task<Void, Never>?
    func bootstrap() async {
        if let bootstrapTask { await bootstrapTask.value; return }
        AgentBadge.shared.start(self)
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.bootstrapServices()
        }
        bootstrapTask = task
        await task.value
    }

    private func bootstrapServices() async {
        if presentsUI, CommandLine.arguments.contains("--test-mode") {
            await CommandTestHarness.shared.start(app: self, openBrowser: false)
            return // Isolated tests never configure databases or auto-update models.
        }
        if presentsUI, !IntentModelSetup.isBuiltIn { IntentModelSetup.shared.startAutomaticSetup() }
        BackendServiceManager.statusChangeHandler = { [weak self] status in
            self?.backendStatus = status
        }
        BackendServiceManager.idleStopHandler = { [weak self] message in
            Task { @MainActor in
                self?.backendStatus = "Not started"
                self?.appendLog(message)
            }
        }
        // Move usage left over from the last session at once.
        statsRecorder.requestFlush()

        await applyBackendModeAtLaunch(BackendServiceManager.mode)

        // Listening is MANUAL by design: the mic stays cold until the user
        // taps the orb or presses a hotkey. Wake word, VAD and dictation all
        // come up from the same startMicrophone() — nothing to arm here.
        appendLog("Ready. Tap the orb (or press ⌘⇧D / ⌘⇧A) to start listening.")
    }

    /// Backend lifecycle at launch. `.always` starts the process; the other
    /// modes probe and report only — no helper is spawned until a
    /// feature needs it (database connections).
    private func applyBackendModeAtLaunch(_ mode: BackendMode) async {
        guard mode != .off else {
            backendStatus = "Backend off"
            appendLog("[Backend] Mode is Off — the local helper stays stopped.")
            return
        }

        if await BackendServiceManager.shared.isHealthy() {
            BackendServiceManager.noteActivity()
            BackendServiceManager.armIdleWatchdog()
            backendStatus = "Backend running"
            appendLog("[Backend] Found an already-running backend on port 8000 — reusing it.")
            await refreshSpotifyStatus()
            return
        }

        if mode == .automatic {
            backendStatus = "Not started"
            appendLog("[Backend] Automatic mode — the local helper starts on demand.")
        } else {
            await startBundledBackendIfNeeded()
        }
    }

    /// Reacts to a mode change made in Settings while running.
    private func applyBackendMode(_ mode: BackendMode) async {
        switch mode {
        case .off:
            backendServiceManager.stopIfNeeded { [weak self] message in
                Task { @MainActor in self?.appendLog(message) }
            }
            backendStatus = "Backend off"
            appendLog("[Backend] Mode set to Off — the local helper stays stopped.")
        case .always:
            await startBundledBackendIfNeeded()
        case .automatic:
            BackendServiceManager.noteActivity()
            BackendServiceManager.armIdleWatchdog()
            if await BackendServiceManager.shared.isHealthy() {
                backendStatus = "Backend running"
            } else {
                backendStatus = "Not started"
                appendLog("[Backend] Mode set to Automatic — backend will start on demand.")
            }
        }
    }

    func shutdown() {
        ScreenWatcher.shared.stop()
        bootstrapTask?.cancel()
        CommandTestHarness.shared.stop()
        statsRecorder.flush()
        stopMicrophone()
        backendServiceManager.stopIfNeeded { [weak self] message in
            Task { @MainActor in
                self?.appendLog(message)
            }
        }
    }

    private func startBundledBackendIfNeeded() async {
        backendStatus = "Starting backend..."

        let result = await backendServiceManager.startIfNeeded { [weak self] message in
            Task { @MainActor in
                self?.appendLog(message)
            }
        }

        if result.success {
            backendStartupError = nil
            backendStatus = "Backend running"
            appendLog("[Backend] \(result.message)")
            BackendServiceManager.noteActivity()
            BackendServiceManager.armIdleWatchdog()
            await refreshSpotifyStatus()
        } else {
            backendStartupError = result.message
            backendStatus = "Backend failed"
            appendLog("[Backend][ERROR] \(result.message)")
            popupManager.show(message: "Backend start failed. Some features may be unavailable.", icon: "exclamationmark.triangle.fill", duration: 4)
        }
    }

    private var microphoneSessionID: UUID?
    private var microphoneStartPending = false
    @Published private(set) var microphoneError: String?

    func startMicrophone(announcesFailure: Bool = true) async {
        if micActive, isLiveListening, !LiveCommandListener.shared.isRunning {
            // A shortcut borrowed the microphone first; the user now wants it live.
            await startLiveListener()
            return
        }
        guard !micActive, !microphoneStartPending else { return }
        let sessionID = UUID()
        microphoneSessionID = sessionID
        microphoneStartPending = true
        microphoneError = nil
        defer {
            if microphoneSessionID == sessionID { microphoneStartPending = false }
        }
        do {
            isStoppingMicrophone = false

            // Hard reset mic session state before reinitializing.
            // Speech recognition is fully offline (bundled speech models) —
            // no Speech permission needed, mic permission only.
            resetVoicePipelineState()
            LiveCommandListener.shared.stop()
            micManager.stopListening()
            guard microphoneSessionID == sessionID, !Task.isCancelled else { return }

            try await micManager.startListeningWithPermission(
                onLevelUpdate: { [weak self] level in
                    Task { @MainActor in
                        guard let self, self.microphoneSessionID == sessionID,
                              self.micActive, !self.isStoppingMicrophone else { return }
                        self.handleAudioLevel(level)
                    }
                },
                onAudioBuffer: { buffer in
                    LiveSpeechAudioBridge.shared.ingest(buffer)
                }
            )

            guard microphoneSessionID == sessionID, !Task.isCancelled else {
                // A stop during the permission dialog must win. A newer
                // session owns its own capture and must not be stopped here.
                if microphoneSessionID == sessionID || microphoneSessionID == nil {
                    micManager.stopListening()
                    micActive = false
                }
                return
            }

            micActive = true
            interruptionToken = nil
            assistantState = .listening
            appendLog(micTransientAutoStart ? "Microphone started for a shortcut." : "Microphone started. Live listening is on.")
            // Surface the auto-paste grant in the app's own log: a stale
            // grant (toggle ON, binary replaced by a rebuild) reads as
            // "paste does nothing" with no other clue.
            appendLog(has_accessibility_permission()
                ? "[AX] Auto-paste permission: granted."
                : "[AX] Auto-paste permission: MISSING — dictation will copy instead. Remove + re-add Jarvis in Privacy & Security → Accessibility.")
            if isLiveListening { await startLiveListener() }
        } catch {
            guard microphoneSessionID == sessionID else { return }
            LiveCommandListener.shared.stop()
            micManager.stopListening()
            micActive = false
            micTransientAutoStart = false
            assistantState = .idle
            appendLog("Microphone start failed: \(error.localizedDescription)")
            microphoneError = error.localizedDescription
            if presentsUI, announcesFailure, !Task.isCancelled {
                popupManager.show(message: error.localizedDescription, icon: "mic.slash", duration: 6)
            }
        }
    }

    private func startLiveListener() async {
        // A new microphone session does not wait for the one it replaced.
        guard presentsUI, let session = microphoneSessionID, liveListenerPreparing != session else { return }
        liveListenerPreparing = session
        defer { if liveListenerPreparing == session { liveListenerPreparing = nil } }
        spokenApps = await Task.detached { SpokenAppMatcher.installed() }.value
        guard isLiveListening, microphoneSessionID == session else { return }
        do {
            try await LiveCommandListener.shared.start()
            if !isLiveListening, liveListenerPreparing == session { LiveCommandListener.shared.stop() }
        } catch is CancellationError {
        } catch {
            guard isLiveListening, microphoneSessionID == session else { return }
            stopMicrophone(cancelPill: false)
            appendLog("[Speech][live] \(error.localizedDescription)")
            microphoneError = error.localizedDescription
            popupManager.show(message: error.localizedDescription, icon: "mic.slash", duration: 6)
        }
    }

    /// Plugging in headphones or switching the output changes the audio device
    /// and interrupts the input. The user asked for live listening, so bring it
    /// back. A new device can refuse input for a few seconds while it settles.
    func resumeListeningAfterInterruption(retryDelays: [Double] = [1, 1, 2, 4, 8]) {
        let now = Date()
        interruptionResumes = interruptionResumes.filter { now.timeIntervalSince($0) < 60 } + [now]
        guard interruptionResumes.count <= 4 else {
            popupManager.show(message: microphoneError ?? "Microphone stopped.", icon: "mic.slash", duration: 6)
            return
        }
        let token = UUID(); interruptionToken = token
        appendLog("Audio input changed. Resuming live listening…")
        Task { [weak self] in
            for delay in retryDelays {
                try? await Task.sleep(for: .seconds(delay))
                // Stopping or starting by hand, or a shortcut, takes over.
                guard let self, self.interruptionToken == token, !self.micActive, !self.microphoneStartPending else { return }
                self.noteManualMicStart()
                await self.startMicrophone(announcesFailure: false)
                if self.micActive { return }
            }
            guard let self, self.interruptionToken == token else { return }
            self.interruptionToken = nil
            self.popupManager.show(message: "Live listening stopped. \(self.microphoneError ?? "The microphone is unavailable.")",
                                   icon: "mic.slash", duration: 8)
        }
    }

    func stopMicrophone(cancelPill: Bool = true) {
        interruptionToken = nil
        microphoneSessionID = nil
        microphoneStartPending = false
        isStoppingMicrophone = true
        if cancelPill, presentsUI {
            PillShortcutCoordinator.shared.cancel()
            if DictationController.shared.hasModalSession { DictationController.shared.dismissTranscript() }
        }
        micTransientAutoStart = false
        pendingWakeWordDetected = false
        livePartial = ""
        LiveCommandListener.shared.stop()
        micManager.stopListening()
        micActive = false
        assistantState = .idle
        appendLog("Microphone stopped.")
    }

    // MARK: - Transient mic (one-shot hotkey pills)

    /// True when the mic was brought up ONLY so a ⌘⇧D/⌘⇧A press could record
    /// — no manual listening was on. When that pill finishes, the pipeline
    /// goes back down, so a hotkey never leaves the app live-listening.
    var micTransientAutoStart = false

    /// True when the USER has listening on — not when a one-shot hotkey pill
    /// (⌘⇧D / ⌘⇧A) borrowed the mic for its recording. The main-window orb
    /// and stage text key off this, so a pill never lights up the live UI.
    var isLiveListening: Bool { micActive && !micTransientAutoStart }

    /// Called by the hotkey path right before it starts the mic for a pill.
    func markTransientMicStart() {
        micTransientAutoStart = true
    }

    /// The user started listening on purpose (orb tap / panel button): the
    /// transient rule no longer applies — the mic stays up.
    func noteManualMicStart() {
        micTransientAutoStart = false
    }

    /// Called when a pill session ends. Stops the mic only when THIS session
    /// was its reason to exist (see `markTransientMicStart`).
    func restoreMicAfterTransientStartIfNeeded() {
        guard micTransientAutoStart else { return }
        micTransientAutoStart = false
        appendLog("One-shot use finished — mic back to idle (listening stays manual).")
        stopMicrophone(cancelPill: false)
    }

    /// Action-pill (⌘⇧A) command entry. Same shape as executeTypedCommand:
    /// validate → classify → enqueue. No wake word (the keypress is the
    /// intent).
    @discardableResult
    func recoverDisplayIfRequested(_ text: String) -> Bool {
        // A question on screen takes "yes" or "no" before anything else.
        if ActionConfirmation.shared.answer(text) { return true }
        guard DisplaySafety.isRecoveryRequest(text) else { return false }
        commandQueue.cancelAll()
        appendLog("[Display recovery] Exact recovery phrase accepted; no AI required.")
        emergencyDisplayRecovery()
        return true
    }

    func handleActionPillCommand(_ raw: String) {
        if recoverDisplayIfRequested(raw) { return }
        let spokenWords = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !spokenWords.isEmpty else {
            appendLog("[Action] dropped: empty transcript.")
            return
        }
        let cleaned = TranscriptSanitizer.collapseRepeatedPhrases(spokenWords)
        if presentsUI, spokenApps.names.isEmpty { spokenApps = .installed() }
        guard let command = CommandValidator.validate(cleaned).map(repairSpokenCommand) else {
            appendLog("[Action] Invalid command skipped: '\(cleaned)'")
            return
        }
        appendLog("[Action] Received: '\(command)'")
        let priority = CommandPriority.classify(command)
        commandQueue.enqueue(text: command, priority: priority) { [weak self] in
            await self?.runCommand(command)
        }
    }

    func executeTypedCommand() {
        let raw = commandInput.trimmingCharacters(in: .whitespacesAndNewlines)
        commandInput = ""
        if recoverDisplayIfRequested(raw) { return }
        guard !raw.isEmpty else { return }

        guard let command = CommandValidator.validate(raw) else {
            appendLog("[Validator] Invalid command skipped: '\(raw)'")
            return
        }

        appendLog("[Typed] Received: '\(command)'")

        enqueueTypedCommand(command)
    }

    @discardableResult
    func enqueueTypedCommand(_ command: String, routine: VoiceAutomation? = nil, deliveryID: UUID = UUID()) -> Bool {
        let priority = CommandPriority.classify(command)
        return commandQueue.enqueue(text: command, priority: priority, deliveryID: deliveryID) { [weak self] in
            guard let self else { return }
            if let routine, !self.automations.contains(where: { $0.id == routine.id && $0.isDisabled != true }) { return }
            await self.runCommand(command, routine: routine)
        }
    }

    func resetDesktopSession() {
        recentCommands = []
        transitionToSessionState(.idle, reason: "New session")
        sessionExpiresAt = nil
        FileSearchController.shared.close()
    }

    func replaceAutomations(_ updated: [VoiceAutomation]) throws {
        try automationStore.save(updated)
        automations = updated
    }

    func clearEventLog() {
        logs.removeAll()
    }

    // MARK: - Connectors (Spotify status)

    /// Presence-only refresh: linked = keys saved + a usable token.
    /// Keeps the last 5 executed commands for the Assistant pane's Recent card.
    func trackRecentCommand(_ command: String) {
        recentCommands.removeAll { $0 == command }
        recentCommands.insert(command, at: 0)
        if recentCommands.count > 5 {
            recentCommands = Array(recentCommands.prefix(5))
        }
    }

    func saveAutomation(
        keyword: String,
        offKeyword: String?,
        actions: [AutomationAction],
        editingID: UUID? = nil
    ) {
        let trimmedKeyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKeyword.isEmpty else { return }

        let normalizedOffKeyword = offKeyword?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard actions.allSatisfy({ $0.validationMessage == nil }) else {
            appendLog("[Automation][ERROR] Fix incomplete or unsupported routine actions before saving.")
            return
        }
        let normalizedActions = actions
        guard !normalizedActions.isEmpty else { return }

        if let editingID,
           let index = automations.firstIndex(where: { $0.id == editingID }) {
            automations[index].keyword = trimmedKeyword
            automations[index].offKeyword = normalizedOffKeyword
            automations[index].actions = normalizedActions
        } else {
            automations.append(
                VoiceAutomation(
                    keyword: trimmedKeyword,
                    offKeyword: normalizedOffKeyword,
                    actions: normalizedActions
                )
            )
        }

        persistAutomations()
    }

    func deleteAutomation(id: UUID) {
        automations.removeAll { $0.id == id }
        persistAutomations()
    }

    private func persistAutomations() {
        do {
            try automationStore.save(automations)
        } catch {
            appendLog("[Automation][ERROR] Failed to save automations: \(error.localizedDescription)")
        }
    }

    func handleTranscript(_ rawTranscript: String, isFinal: Bool) {
        // Live listening only: dictation and the action pill never come here.
        let transcript = TranscriptSanitizer.canonicalizeWakeWord(rawTranscript)
        if isFinal, transcript != rawTranscript {
            appendLog("[Voice] wake word heard as '\(rawTranscript)' → '\(transcript)'")
        }
        lastRecognizedSpeech = transcript

        // Live partials update the on-screen card immediately (the user
        // asked for visible speech→text while talking). Command execution
        // still waits for the final below.
        guard isFinal else {
            if livePartial.isEmpty, assistantState == .listening { assistantState = .recording }
            livePartial = transcript
            AutoScroller.shared.hear(transcript)
            if acceptsFollowUp, LiveControl.shared.isActive, !isTTSSpeaking, LiveTyping.shared.mode == nil, !PromptRecorder.shared.isOn {
                ScreenAhead.shared.hear(transcript)
                if !commandQueue.isExecuting, !LiveAgent.shared.isBusy, !ActionConfirmation.shared.isWaiting {
                    CursorPreAim.shared.hear(transcript)
                }
            }
            startEarly(transcript)
            return
        }
        // Whatever ends this phrase early, the next one starts fresh.
        CursorPreAim.shared.finish()
        defer { early.reset() }
        livePartial = ""
        if assistantState == .recording { assistantState = .listening }
        PipelineTrace.current?.event("transcript_received", fields: ["characters": String(transcript.count)], text: transcript)
        if ActionConfirmation.shared.isWaiting {
            if ActionConfirmation.shared.answer(transcript, named: rawTranscript.range(of: #"\bjarvis\b"#, options: [.regularExpression, .caseInsensitive]) != nil && !ResponseEngine.shared.isSpeaking) { return }
            // Room speech must not approve anything or start another command.
            if ActionConfirmation.reply(transcript) != nil { return }
        }
        if recoverDisplayIfRequested(transcript) { return }
        // The name of the app is also the wake word, so it needs its own rule.
        if Self.opensJarvis(rawTranscript) {
            appendLog("[Voice] Opening the Jarvis window.")
            return showMainWindow()
        }

        if voiceModeEnabled && TranscriptSanitizer.containsWakeWord(transcript) {
            pendingWakeWordDetected = true
            pendingWakeWordDetectedAt = Date()
        }

        // ── TTS echo suppression ─────────────────────────────────────
        if !lastSpokenResponseText.isEmpty {
            let compactTranscript = TranscriptSanitizer.normalizeCompact(transcript)
            let compactSpoken    = TranscriptSanitizer.normalizeCompact(lastSpokenResponseText)
            let windowElapsed    = Date().timeIntervalSince(lastSpokenResponseAt)
            if windowElapsed < ttsEchoSuppressWindow
                && (compactTranscript.contains(compactSpoken)
                    || compactSpoken.contains(compactTranscript)) {
                appendLog("[Echo] Suppressed TTS echo: '\(transcript)'")
                return
            }
        }

        // ── Single entry point ───────────────────────────────────
        // LiveCommandListener delivers one final per spoken phrase.
        // (isFinal is guaranteed here by the early return above.)

        dbManager.saveEvent(
            eventType: "speech_final",
            transcript: AppNotes.command(transcript)?.op.title ?? transcript
        )

        // Voice-mode app shortcut mishear guard: Whisper often returns a bare
        // app name ("Spotify") when the user said "open Spotify". The typed
        // box works because CommandValidator never sees the truncation, but
        // voice drops single nouns as non-commands. Repair the obvious case:
        // a bare known-app noun in voice mode becomes "open <app>".
        let repairedTranscript: String = {
            let t = transcript.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let app = AppAliasResolver.knownAppName(t) { return "open \(app)" }
            return transcript
        }()
        let transcriptForCommand = repairedTranscript

        // While Jarvis types along, a message may contain any of the words below.
        if !isTTSSpeaking, LiveTyping.shared.mode != nil, LiveTyping.shared.take(transcript) {
            assistantLastUsed = Date()
            appendLog("[Typing] \(LiveEndpoint.words(transcript).count) words.")
            return
        }

        if !isTTSSpeaking, PromptRecorder.shared.take(transcript, assistantIsBusy: LiveAgent.shared.isBusy) {
            assistantLastUsed = Date()
            appendLog("[Recording] \(LiveEndpoint.words(transcript).count) words.")
            return
        }

        // ── Explicit exit phrases check (Requirement 6) ───────────────
        let lowerTranscript = transcript.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.sessionExitPhrases.contains(where: { lowerTranscript.contains($0) }) {
            appendLog("[VoiceSession] Explicit exit phrase detected: '\(transcript)'")
            sessionExits += 1
            transitionToSessionState(.idle, reason: "exit phrase detected")
            if LiveAgent.shared.isEnabled { return endAssistantMode("Assistant mode is off.") }
            if voiceModeEnabled, TranscriptSanitizer.containsWakeWord(transcript) {
                stopMicrophone(cancelPill: false)
                showLiveFeedback("Live listening is off.", icon: "mic.slash")
            }
            return
        }

        // ── TTS feedback loop guard ──────────────────────────────────
        if isTTSSpeaking {
            appendLog("[Echo] Dropped transcript: TTS is speaking (feedback loop prevention)")
            return
        }

        // While a page scrolls, "faster" and "stop" need no "Jarvis".
        if AutoScroller.shared.obey(transcript) {
            assistantLastUsed = Date()
            appendLog("[Scroll] '\(transcript)'")
            return
        }

        if LiveAgent.shared.isEnabled { return handleAssistantSpeech(transcriptForCommand) }

        guard voiceModeEnabled else {
            appendLog("[Voice] dropped: voice mode off — transcript '\(transcript)' ignored.")
            return
        }

        let now = Date()
        // Each native capture has its own generation; do not drop a second
        // intentional utterance merely because it arrives quickly.

        // Check session expiration before evaluating transcript
        checkSessionExpiration()

        let isSessionValid = (voiceSessionState == .active && sessionExpiresAt != nil && now <= sessionExpiresAt!)

        // ── [Voice] NEW SESSION START ─────────────────────────────────
        // Log every new voice session so the pipeline is fully traceable.
        appendLog("[Voice] NEW SESSION START — transcript: '\(transcript)' (session active: \(isSessionValid))")

        // ── Deterministic wake-word split / Session follow-up ──────────
        // NOTE: everything below uses transcriptForCommand (the repaired
        // text), not the raw transcript: a bare "Spotify" mishear was
        // already repaired to "open spotify" above.
        let hasWakeWord = TranscriptSanitizer.containsWakeWord(transcriptForCommand)
        var rawSegments: [String] = []

        // ── Whisper hallucination filter ──────────────────────────
        // "Thank you." on silence is the classic whisper hallucination —
        // never a command. Drop singleton fillers without a wake word before
        // they can reach the queue.
        if !hasWakeWord, TranscriptSanitizer.isHallucinatedSingleton(transcriptForCommand) {
            appendLog("[Voice] dropped: hallucination filter ('\(transcriptForCommand)' without wake word).")
            return
        }

        if hasWakeWord {
            rawSegments = Self.commandsAddressedToJarvis(transcriptForCommand, isActionable: isActionable)
            appendLog("[Voice] segments count: \(rawSegments.count) (from wake-word split)")
            NSLog("[Voice] split into %d raw segments", rawSegments.count)

            if rawSegments.isEmpty {
                // "Jarvis." alone: the user is addressing us and paused before
                // the command. Hold the wake state and ARM the session so the
                // follow-up utterance is accepted WITHOUT a second "Jarvis".
                // The old code cleared the flag at the end of this same call
                // and dropped the transcript — exactly why wake + pause failed.
                armFollowUp()
                appendLog("[Voice] wake word alone — session armed, listening for the follow-up command.")
                return
            }
            // Consumed by this transcript's command segments.
            pendingWakeWordDetected = false
        } else if isSessionValid, !awaitingCommandAfterWake, !isActionable(transcriptForCommand) {
            // The window after a command also hears ordinary conversation.
            appendLog("[VoiceSession] Ignored: '\(transcriptForCommand)' is not a command.")
            return
        } else if isSessionValid {
            rawSegments = [transcriptForCommand]
            pendingWakeWordDetected = false
            appendLog("[VoiceSession] Processing in-session follow-up command: '\(transcriptForCommand)'")
        } else if pendingWakeWordDetected,
                  now.timeIntervalSince(pendingWakeWordDetectedAt) <= Self.pendingWakeWordGraceSeconds {
            // Wake word was heard within the grace window but the session
            // arming did not land (session reset races). Accept this as the
            // follow-up command rather than dropping it.
            rawSegments = [transcriptForCommand]
            pendingWakeWordDetected = false
            appendLog("[Voice] segments count: 1 (pending wake-word fallback)")
        } else {
            pendingWakeWordDetected = false
        }

        guard !rawSegments.isEmpty else {
            appendLog("[Voice] no segments — wake word not found, dropping transcript.")
            return
        }

        awaitingCommandAfterWake = false
        if let verb = danglingVerb {
            danglingVerb = nil
            // "Jarvis, open …" then "Chrome": one command with a pause in it.
            if !hasWakeWord, !isActionable(rawSegments[0]) { rawSegments[0] = "\(verb) \(rawSegments[0])" }
        }
        if let last = rawSegments.last, let verb = LiveEndpoint.danglingVerb(last) {
            rawSegments.removeLast()
            danglingVerb = verb
            armFollowUp()
            appendLog("[Voice] '\(verb)' has no target yet — listening for the rest.")
            if rawSegments.isEmpty { return }
        }

        // ── Clean each segment ────────────────────────────────────────
        var cleanedCommands: [String] = []
        for segment in rawSegments {
            guard let cmd = TranscriptSanitizer.cleanVoiceSegment(segment, onLog: { [weak self] in self?.appendLog($0) }) else { continue }
            cleanedCommands.append(corePersonalCommand(raw: cmd) == nil ? repairSpokenCommand(cmd) : cmd)
        }

        if cleanedCommands.isEmpty, hasWakeWord {
            // "Hey Jarvis." / "Jarvis, um…": addressed, but no command yet.
            // Arm the session so the follow-up needs no second "Jarvis".
            pendingWakeWordDetected = true
            pendingWakeWordDetectedAt = now
            armFollowUp()
            appendLog("[Voice] wake word without a command — session armed, listening for the follow-up command.")
            return
        }
        guard !cleanedCommands.isEmpty else {
            appendLog("[Voice] dropped: no valid command after cleaning \(rawSegments.count) segment(s) — transcript '\(transcriptForCommand)' ignored.")
            return
        }

        // ── Sanitize batch: dedup + conflict resolution + cap ─────────
        let sanitized = TranscriptSanitizer.sanitizeBatch(cleanedCommands, maxBatchSize: Self.maxBatchSize, onLog: { [weak self] in self?.appendLog($0) })
        appendLog("[Voice] final commands: \(sanitized.map { "'\($0)'" }.joined(separator: ", "))")

        for cmd in sanitized {
            appendLog("[Voice] cleaned: '\(cmd)'")
        }

        lastBatchHandledTranscript = TranscriptSanitizer.normalizeCompact(transcriptForCommand)

        let exits = sessionExits
        for (index, spoken) in sanitized.enumerated() {
            guard let validated = index == 0 ? early.finish(spoken) : spoken else {
                appendLog("[Voice] '\(spoken)' already ran.")
                extendSessionTimeout(forCommand: spoken)
                continue
            }
            if validated != spoken { routineRecorder.expect(rest: validated) }
            // A high-priority command replaces the one running. Commands spoken
            // together must all run, so only the first may do that.
            let priority = index == 0 ? CommandPriority.classify(validated) : .normal
            let accepted = commandQueue.enqueue(text: validated, priority: priority) { [weak self] in
                await self?.runLiveCommand(validated, sessionExits: exits)
            }
            if accepted {
                extendSessionTimeout(forCommand: validated)
            } else {
                appendLog("[Voice] dropped: queue rejected '\(validated)' (see [Queue] line above).")
            }
        }
    }

    func toggleVoiceMode() {
        voiceModeEnabled.toggle()
        pendingWakeWordDetected = false
        appendLog("Voice mode \(voiceModeEnabled ? "enabled" : "disabled").")
    }

    // MARK: - Assistant mode

    /// Its own mode beside live listening: microphone, cursor and assistant
    /// start together, and nothing needs "Jarvis".
    func startAssistantMode() async -> ControllerResult {
        let agent = LiveAgent.shared
        guard !agent.isEnabled else { return ControllerResult(message: "Assistant mode is already on.", success: true, verification: .verified) }
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard agent.kind.executable != nil else { return agent.choose(agent.kind) }
        wasListening = isLiveListening
        assistantLastUsed = Date()
        transitionToSessionState(.idle, reason: "assistant mode")
        agent.isEnabled = true
        assistantPaused = false
        appendLog("[Assistant] Mode on (\(agent.kind.name)).")
        noteManualMicStart()
        await startMicrophone()
        guard isLiveListening else {
            agent.isEnabled = false
            return ControllerResult(message: microphoneError ?? "Jarvis can’t use the microphone.", success: false)
        }
        return ControllerResult(message: "Assistant mode is on. Just talk.", success: true, verification: .verified)
    }

    /// The button at the top only stops the microphone. The conversation, the
    /// marks and the mode itself stay, and one click goes on.
    func pauseAssistant() {
        guard LiveAgent.shared.isEnabled, !assistantPaused else { return }
        assistantPaused = true
        LiveTyping.shared.stop(quietly: true)
        AutoScroller.shared.stop()
        stopMicrophone(cancelPill: false)
        appendLog("[Assistant] Paused.")
    }

    func resumeAssistant() async {
        guard LiveAgent.shared.isEnabled, assistantPaused else { return }
        assistantLastUsed = Date()
        noteManualMicStart()
        await startMicrophone()
        guard LiveAgent.shared.isEnabled else { return }
        if isLiveListening, LiveCommandListener.shared.isRunning { assistantPaused = false; appendLog("[Assistant] Listening again.") }
        else if microphoneStartPending || liveListenerPreparing != nil { return }
        else { AgentBadge.shared.say(microphoneError ?? "Jarvis can’t use the microphone.", good: false) }
    }

    func endAssistantMode(_ message: String? = nil) {
        guard LiveAgent.shared.isEnabled else { return }
        assistantPaused = false
        LiveTyping.shared.stop(quietly: true)
        if PromptRecorder.shared.isOn { PromptRecorder.shared.finish() }
        LiveAgent.shared.isEnabled = false
        AutoScroller.shared.stop()
        ScreenMarks.shared.clear()
        appendLog("[Assistant] Mode off.")
        if !wasListening { stopMicrophone(cancelPill: false) }
        if let message { showLiveFeedback(message, icon: "mic.slash") }
    }

    private func checkAssistantMode() {
        guard LiveAgent.shared.isEnabled else { return }
        if assistantPaused {
            if isLiveListening, LiveCommandListener.shared.isRunning { assistantPaused = false; assistantLastUsed = Date() }
            return
        }
        if commandQueue.isExecuting || !livePartial.isEmpty { assistantLastUsed = Date() }
        if Date().timeIntervalSince(assistantLastUsed) > Double(assistantWindowMinutes * 60) {
            endAssistantMode("Assistant mode turned off after \(assistantWindowMinutes) quiet minute\(assistantWindowMinutes == 1 ? "" : "s").")
        } else if !micActive, !microphoneStartPending, interruptionToken == nil {
            // The microphone was stopped or could not come back.
            endAssistantMode("Assistant mode is off, because the microphone stopped.")
        }
    }

    private func handleAssistantSpeech(_ transcript: String, looked: Bool = false) {
        guard !TranscriptSanitizer.isHallucinatedSingleton(transcript) else { return }
        var named = TranscriptSanitizer.containsWakeWord(transcript)
        var spoken = named ? Self.commandsAddressedToJarvis(transcript, isActionable: isActionable).joined(separator: " ") : transcript
        // "… and I am testing Jarvis" only mentions the name.
        if named, spoken.isEmpty, LiveEndpoint.words(transcript).count > 3 { (named, spoken) = (false, transcript) }
        let words = LiveEndpoint.words(spoken)
        if LiveAgent.shared.activity != .idle, let rest = Self.stopping(spoken) {
            commandQueue.dropWaiting()
            LiveAgent.shared.stop()
            // "Stop and open YouTube": the second half is a request of its own.
            if !rest.isEmpty { LiveAgent.shared.isNamed = named; sendToAssistant(rest) }
            return
        }
        if let first = PromptRecorder.opening(spoken) {
            appendLog("[Recording] Started.")
            assistantLastUsed = Date()
            return PromptRecorder.shared.start(first)
        }
        // "Yes these two", "no, the fourth and fifth" and "go to Downloads" are about the file window.
        if FilePanel.plan(spoken) != nil { return sendToAssistant(spoken) }
        // The answer to "Which one? Say click 1".
        if !ScreenMarks.shared.numbers.isEmpty, words.count <= 2, let number = Int(coreSpokenDigits(text: words.filter { $0 != "number" }.joined(separator: " "))), ScreenMarks.shared.numbers.indices.contains(number - 1) { return sendToAssistant("click \(number)") }
        // "Not now" and "skip" are buttons while one with that name is in front. Looking takes a moment.
        if !looked, ScreenNames.bare(spoken) != nil, !LiveAgent.shared.isBusy, !isActionable(spoken) || corePrepareCommandPlan(raw: spoken).actions.map(RustPipeline.map)?.contains(where: ScreenNames.isTransport) == true {
            Task { [weak self] in
                let shown = await ScreenNames.isShown(spoken)
                guard let self, isLiveListening else { return }
                if shown { sendToAssistant(spoken) } else { handleAssistantSpeech(transcript, looked: true) }
            }
            return
        }
        // "Skip" … "20 minutes": over a video, the amount often follows after a breath.
        let phrase = words.joined(separator: " ")
        if Self.skips.contains(phrase), !LiveAgent.shared.isBusy, PageMedia.browserIsInFront {
            let at = Date()
            lastSpoken = (spoken, at, false)
            Task { [weak self] in
                let video = await PageMedia.isInFront()
                if video { try? await Task.sleep(until: .now + .seconds(2.5), clock: .continuous) }
                guard let self, isLiveListening, let last = lastSpoken, last.at == at, !last.sent else { return }
                sendToAssistant(spoken)
            }
            return
        }
        // "Scroll" said alone is often heard as one of these.
        if words.count == 1, ["school", "screw", "scroll", "skull", "scrawl", "stroll"].contains(words[0]) { return sendToAssistant("scroll") }
        // Undo takes back what the running request did so far.
        if LiveAgent.shared.isBusy, corePrepareCommandPlan(raw: spoken).actions.map(RustPipeline.map) == [.desktop(DesktopCommand(op: .undo))] { LiveAgent.shared.stop() }
        // People nearby are heard too, so only what sounds meant for Jarvis is sent.
        let before = lastSpoken, gap = before.map { Date().timeIntervalSince($0.at) } ?? .infinity
        let clear = named || LiveAgent.shared.asksBack || isActionable(spoken) || Self.isRequest(spoken)
        var request = spoken
        switch Self.joining(spoken, to: before?.text, gap: gap, sent: before?.sent ?? false, clear: clear) {
        case .wait:
            lastSpoken = (spoken, Date(), false)
            appendLog("[Assistant] '\(spoken)' is the start of something — listening for the rest.")
            return
        case .new: break
        case .joined(let whole, let replaces):
            // What was sent was only half of it, or wrong.
            if replaces, addToRunning(spoken) { return }
            if replaces {
                if ActionConfirmation.shared.isWaiting { _ = ActionConfirmation.shared.answer("cancel") }
                LiveAgent.shared.stop()
            }
            appendLog("[Assistant] Together with the words before: '\(whole)'")
            request = whole
        case .none:
            // A noisy room can repeat one word for minutes.
            if spoken != lastIgnored {
                appendLog("[Assistant] Ignored: '\(spoken)' does not sound like a request.")
                if words.count > 1, presentsUI { AgentBadge.shared.ignored(spoken) }
            }
            lastIgnored = spoken
            return
        }
        if addToRunning(request) { return }
        LiveAgent.shared.isNamed = named
        sendToAssistant(request)
    }

    /// "Stop" and what follows it, such as "stop and make it red". Nil when it does not stop anything.
    nonisolated static func stopping(_ text: String) -> String? {
        let words = LiveEndpoint.words(text).joined(separator: " ")
        let stop = #"^(?:(?:okay|ok|no|please|just|hey|and) )*(?:stop|cancel|wait|hold on|never ?mind|that's enough)(?: (?:it|that|this|there|now|everything|drawing|please|all of (?:it|that)))*"#
        if words.range(of: stop + "$", options: .regularExpression) != nil { return "" }
        guard let range = words.range(of: stop + " (?:and then|and|then|instead) ", options: .regularExpression) else { return nil }
        return String(words[range.upperBound...])
    }

    /// While the assistant works, new words join its task. What needs no screen runs beside it.
    private func addToRunning(_ request: String) -> Bool {
        guard LiveAgent.shared.isBusy else { return false }
        lastSpoken = (request, Date(), true)
        assistantLastUsed = Date()
        if let plan = corePrepareCommandPlan(raw: request).actions.map(RustPipeline.map), !plan.isEmpty, plan.allSatisfy(Self.runsBeside) {
            appendLog("[Assistant] Beside the running task: '\(request)'")
            Task { _ = await ActionExecutor().execute(plan: plan, onStepStart: { _ in }, onStepComplete: { [weak self] in self?.appendLog("  ✓ \($0.message)") }) }
            return true
        }
        return LiveAgent.shared.add(request)
    }

    /// Sound, music and brightness never touch the window the assistant works in.
    nonisolated static func runsBeside(_ action: PlannedAction) -> Bool {
        switch action {
        case .mediaControl, .volumeControl, .displayControl: true
        default: false
        }
    }

    /// "Open Safari and …" opens it while the rest is still being said.
    private func startEarly(_ transcript: String) {
        guard !isTTSSpeaking, !ActionConfirmation.shared.isWaiting, LiveTyping.shared.mode == nil, !PromptRecorder.shared.isOn, !commandQueue.isExecuting, !LiveAgent.shared.isBusy,
              AutoScroller.shared.state == nil, let words = Self.addressed(transcript, inSession: acceptsFollowUp) else { return }
        early.hear(words, apps: spokenApps) { [weak self] command in
            guard let self, isLiveListening, !isStoppingMicrophone, !commandQueue.isExecuting else { return false }
            // "Open Safari" may be the start of a routine's name.
            guard !automations.contains(where: { $0.isDisabled != true && $0.keyword.lowercased().hasPrefix(command.lowercased()) }) else { return false }
            // "Open Spotify" on a page about Spotify may go on: "… link".
            if let front = FrontApp.shared.target, PageMedia.browserIsInFront, let name = JustOpened.goal(command),
               let title = AX.element(AXUIElementCreateApplication(front.processIdentifier), kAXFocusedWindowAttribute).flatMap({ AX.string($0, kAXTitleAttribute) }),
               Set(name).isSubset(of: JustOpened.bare(title)) { return false }
            let exits = sessionExits
            let accepted = commandQueue.enqueue(text: command, priority: .normal) { [weak self] in
                guard let self else { return }
                isStartingEarly = true
                defer { isStartingEarly = false }
                await runLiveCommand(command, sessionExits: exits)
            }
            if accepted { appendLog("[Voice] '\(command)' started early.") }
            return accepted
        }
    }

    /// The words after "Jarvis", or all of them while no name is needed.
    nonisolated static func addressed(_ text: String, inSession: Bool) -> String? {
        let after = text.range(of: #"(?i)\bjarvis\b[,.!]?\s*"#, options: [.regularExpression, .backwards])
        guard after != nil || inSession else { return nil }
        let words = after.map { String(text[$0.upperBound...]) } ?? text
        return words.isEmpty ? nil : words
    }

    private func sendToAssistant(_ request: String) {
        lastSpoken = (request, Date(), true)
        // The checks for short voice commands refuse longer sentences, which the assistant understands.
        // Words to type are kept exactly, "like" and "you know" included.
        let literal = request.range(of: #"(?i)^(?:(?:please|can you|could you|now) )*(?:type|dictate|(?:start|keep|continue|resume) (?:typing|writing|dictating))\b"#, options: .regularExpression) != nil
        let whole = literal || corePersonalCommand(raw: request) != nil ? request : TranscriptSanitizer.cleanVoiceSegment(request).map(repairSpokenCommand) ?? request
        assistantLastUsed = Date()
        // A name that was only guessed by its sound gives way to something on screen that is called what was heard.
        let heard = literal || corePersonalCommand(raw: request) != nil ? whole : TranscriptSanitizer.cleanVoiceSegment(request) ?? whole
        guard let command = early.finish(whole) else { return appendLog("[Assistant] '\(whole)' already ran.") }
        if command != whole { routineRecorder.expect(rest: command) }
        let exits = sessionExits
        _ = commandQueue.enqueue(text: command, priority: .normal) { [weak self] in
            guard let self else { return }
            var command = command
            if command == whole, heard.lowercased() != whole.lowercased(), JustOpened.goal(heard) != nil, let front = FrontApp.shared.target, spokenApps.names.contains(where: { whole.lowercased().hasSuffix($0.lowercased()) }) {
                let goal = JustOpened.goal(heard)!, shown = await ScreenNames.isShown(goal.joined(separator: " "))
                if shown, FrontApp.shared.target == front { command = heard; appendLog("[Voice] '\(heard)' is on screen, so it stays as heard.") }
            }
            await runLiveCommand(command, sessionExits: exits)
        }
    }

    nonisolated static let skips: Set<String> = ["skip", "skip ahead", "skip forward", "forward", "go forward", "fast forward", "rewind", "skip back", "seek"]

    enum Joining: Equatable { case none, wait, new, joined(String, replaces: Bool) }

    /// Decides whether words stand alone, continue the ones before, or correct them.
    nonisolated static func joining(_ text: String, to before: String?, gap: TimeInterval, sent: Bool, clear: Bool) -> Joining {
        let words = LiveEndpoint.words(text), phrase = words.joined(separator: " ")
        let openings: Set<String> = ["can", "could", "would", "will", "you", "please", "i", "want", "to", "need", "okay", "ok", "so", "and", "now", "also", "the"]
        if words.allSatisfy(openings.contains) { return .wait }
        // People in the room talk about each other, and start with "yeah" or "I will".
        let chatter = phrase.range(of: "^(yeah|yes|yep|hello|hi|hmm|oh|haha|thanks|thank) |\\b(he|she|they|we|him|her|them|us|we're|he's|she's|i'll|i will|i was|i am|i'm)\\b", options: .regularExpression) != nil
        guard let before else { return clear ? .new : .none }
        // "Skip." … "20 minutes."
        let lead = LiveEndpoint.words(before).joined(separator: " ")
        if gap < 8, skips.contains(lead), phrase.range(of: #"^(?:by |for )?[\w -]{1,30}\b(?:seconds?|minutes?|hours?)$"#, options: .regularExpression) != nil { return .joined("\(lead) \(phrase)", replaces: sent) }
        if !sent, gap < 8 { return .joined("\(before) \(text)", replaces: false) }
        if gap < 20, phrase.range(of: "^(no |not (?!now)|i meant|i mean|i said|actually|instead)", options: .regularExpression) != nil, words.count > 1 {
            return .joined("\(before). Correction: \(text)", replaces: true)
        }
        // "Can you see all" … "Wi-Fi is available"
        if !clear, !chatter, gap < 3.5, LiveEndpoint.isUnfinished(before) { return .joined("\(before) \(text)", replaces: true) }
        if clear { return .new }
        // In the middle of a conversation the assistant decides whether it was meant.
        return words.count >= 3 && gap < 30 && !chatter ? .new : .none
    }

    nonisolated static func opensJarvis(_ text: String) -> Bool {
        LiveEndpoint.words(TranscriptSanitizer.canonicalizeWakeWord(text)).joined(separator: " ")
            .range(of: "^(?:(?:hey|ok|okay|please|can you|could you) )*(?:open|show|show me|launch|bring up|go to|switch to|take me to) (?:the |up )?jarvis(?: (?:app|application|window|screen|settings|itself))?(?: please)?$", options: .regularExpression) != nil
    }

    func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.windows.first(where: \.canBecomeMain) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else if let url = URL(string: "jarvis://main") { NSWorkspace.shared.open(url) }
    }

    // MARK: - Live commands

    /// Follow-ups need no wake word until the session window closes.
    var acceptsFollowUp: Bool {
        LiveAgent.shared.isEnabled || voiceModeEnabled && voiceSessionState == .active && (sessionExpiresAt ?? .distantPast) >= Date()
    }

    /// "Jarvis" was said alone: whatever comes next is the command.
    private func armFollowUp() {
        extendSessionTimeout(forCommand: "wake word only")
        sessionExpiresAt = max(sessionExpiresAt ?? .distantPast, Date().addingTimeInterval(Self.pendingWakeWordGraceSeconds))
        awaitingCommandAfterWake = true
        guard presentsUI else { return }
        NSSound(named: "Tink")?.play()
        showLiveFeedback("Listening…", icon: "waveform")
    }

    /// The parts of a phrase meant for Jarvis. Talk before the wake word is
    /// ignored unless the wake word closes the phrase ("open Chrome, Jarvis").
    nonisolated static func commandsAddressedToJarvis(_ text: String, isActionable: (String) -> Bool) -> [String] {
        var parts: [String] = []
        for part in text.replacingOccurrences(of: "(?i)\\bjarvis\\b", with: "|", options: .regularExpression)
            .split(separator: "|", omittingEmptySubsequences: false).map({ $0.trimmingCharacters(in: .whitespaces) }).enumerated().map({ $0.offset == 0 ? $0.element : String($0.element.drop { ",.!:; ".contains($0) }) }) {
            // "Open the thread in Jarvis code" names a project. Only new words for Jarvis start again.
            if let before = parts.last, mentionsJarvis(before, part, isActionable: isActionable) {
                parts[parts.count - 1] = "\(before) Jarvis\(part.first.map { $0.isPunctuation } == true ? "" : " ")\(part)".trimmingCharacters(in: .whitespaces)
            } else { parts.append(part) }
        }
        // "Jarvis." splits into "." — punctuation is not a command.
        let spoken = parts.dropFirst().filter { $0.contains { $0.isLetter || $0.isNumber } }
        if !spoken.isEmpty { return Array(spoken) }
        // One word is more likely a misheard greeting: "Hey Jarvis" as "Play Jarvis".
        guard let before = parts.first, before.contains(" "), isActionable(before) else { return [] }
        return [before]
    }

    /// Whether "Jarvis" between these words is only a name inside one request.
    nonisolated private static func mentionsJarvis(_ before: String, _ after: String, isActionable: (String) -> Bool) -> Bool {
        func asks(_ text: String) -> Bool { isActionable(text) || LiveEndpoint.words(text).first.map { commandOpeners.contains($0) || requestOpeners.contains($0) || questionOpeners.contains($0) } == true }
        let earlier = LiveEndpoint.words(before), later = LiveEndpoint.words(after)
        guard let last = earlier.last, earlier.count > 1, before.last?.isPunctuation != true else { return false }
        if later.isEmpty { return ["project", "folder", "thread", "repo", "called", "named", "under"].contains(last) }
        guard !["please", "now", "thanks", "okay", "ok"].contains(later[0]), !asks(after) else { return false }
        return asks(before)
    }

    nonisolated static let commandOpeners: Set<String> = [
        "open", "close", "launch", "start", "quit", "play", "pause", "resume", "stop", "cancel", "skip", "next", "previous",
        "mute", "unmute", "set", "increase", "decrease", "raise", "lower", "turn", "volume", "brightness", "search", "find",
        "show", "create", "make", "take", "go", "run", "switch", "shuffle",
    ]

    /// True when a phrase without the wake word reads as a command.
    func isActionable(_ text: String) -> Bool {
        let words = LiveEndpoint.words(text)
        guard let first = words.first(where: { !["please", "and", "then", "now", "also", "can", "you", "okay", "ok"].contains($0) })
        else { return false }
        return Self.commandOpeners.contains(first)
            || QuickInfoMatcher.match(words.joined(separator: " ")) != nil
            || corePersonalCommand(raw: text) != nil
            || matchedAutomation(for: text) != nil
    }

    nonisolated private static let requestOpeners: Set<String> = [
        "click", "tap", "press", "type", "write", "scroll", "select", "point", "circle", "draw", "highlight", "clear", "copy", "paste", "undo",
        "send", "reply", "draft", "email", "message", "call", "remind", "add", "book", "delete", "remove", "move", "rename", "save", "download",
        "minimize", "minimise", "maximize", "maximise", "put", "bring", "use", "read", "summarize", "summarise", "explain", "tell", "give",
        "mention", "include", "insert", "replace", "keep", "let", "ask", "repeat", "rewrite", "correct", "add", "toggle", "settle", "snooze", "pin",
        "upload", "attach", "accept", "approve", "submit", "discard", "place", "position", "snap", "rotate", "crop", "share", "reopen",
        "help", "check", "look", "list", "name", "count", "describe", "watch", "erase", "wipe", "rub", "sketch", "paint", "zoom", "drag", "tick", "enter", "hide",
        "arrange", "sort", "filter", "order", "pick", "choose", "subscribe", "join", "answer", "outline", "mark", "underline", "locate", "expand", "collapse", "drop", "speak", "say", "test", "try", "translate", "compare", "change", "fix", "fill", "log", "refresh", "reload", "rewind", "continue", "again",
    ]
    nonisolated private static let questionOpeners: Set<String> = ["what", "what's", "whats", "where", "where's", "how", "who", "when", "why", "which",
                                                       "is", "are", "does", "do", "did", "i", "let's", "lets", "could", "would", "will"]

    /// In assistant mode, requests go beyond fixed commands. Still a filter,
    /// because the microphone also hears people talking to each other.
    static func isRequest(_ text: String) -> Bool {
        let all = LiveEndpoint.words(text), fillers = ["please", "and", "then", "now", "also", "can", "you", "okay", "ok", "so", "yeah", "yes", "here"]
        let words = all.first.map(fillers.contains) == true ? Array(all.drop(while: fillers.contains)) : all
        guard let first = words.first else { return false }
        if requestOpeners.contains(first) { return true }
        if T3Code.command(text) != nil { return true }
        // "I think you can see a commit message, only copy the message."
        if words.count >= 6, words.joined(separator: " ").range(of: #"\bonly (?:copy|select|click|paste|highlight|commit|type|write|play) (?:on )?(?:the|that|this|those|my)\b"#, options: .regularExpression) != nil { return true }
        if first == "i" { return ["want", "need", "would", "like"].contains { words.dropFirst().prefix(2).contains($0) } }
        // "If you see my screen, there are three tables … I want the whole last line." Nobody in the room says that to someone else.
        if words.count >= 6, words.joined(separator: " ").range(of: #"\b(?:(?:my|the|this) screen|if you (?:see|look|check) (?:at |in |on )?(?:my|the|it|this|that|here)|as you (?:can )?see|i (?:just |also |really )?(?:want|wanted|need|would like)(?: you)? (?:to|you|all|the|those|them|that|this|it))\b"#, options: .regularExpression) != nil { return true }
        // "At the top right, can you click on my picture."
        let asks = zip(words, words.dropFirst()).contains { ["can", "could", "would", "will"].contains($0) && $1 == "you" }
        if asks, words.count >= 4 { return true }
        if ["in", "at", "on", "from", "under", "inside"].contains(first), words.contains(where: { requestOpeners.contains($0) || commandOpeners.contains($0) }) { return true }
        if questionOpeners.contains(first) { return words.count >= 3 }
        return corePrepareCommandPlan(raw: text).actions?.isEmpty == false
    }

    /// Repairs a misheard app name; a bare app name means "open it".
    func repairSpokenCommand(_ command: String) -> String {
        let bare = command.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let app = AppAliasResolver.knownAppName(bare.lowercased())
            ?? spokenApps.names.first { $0.caseInsensitiveCompare(bare) == .orderedSame }
        let repaired = app.map { "open \($0)" } ?? spokenApps.repair(command)
        if repaired != command { appendLog("[Voice] heard '\(command)' → '\(repaired)'") }
        return repaired
    }

    /// Runs a live command and reports the outcome where the user is looking,
    /// since Jarvis itself is usually behind other windows.
    private func runLiveCommand(_ command: String, sessionExits exits: Int) async {
        lastLiveResult = nil
        let runs = LiveAgent.shared.runs
        let results = commandResults.sink { [weak self] in self?.lastLiveResult = $0 }
        await runCommand(command, live: !isStartingEarly)
        results.cancel()
        // The list read while the user spoke is from before this.
        ScreenAhead.shared.forget()
        if !Task.isCancelled, exits == sessionExits, !LiveAgent.shared.isEnabled { extendSessionTimeout(forCommand: command) }
        // The assistant hears what was done without it, so "now the next one" makes sense. Results stay here, because they can name files.
        if runs == LiveAgent.shared.runs, let result = lastLiveResult { LiveAgent.shared.tell(command, result.outcome == CommandOutcome.success.rawValue ? "Jarvis did this directly." : "Jarvis tried this directly, and it failed.") }
        guard let result = lastLiveResult, result.outcome != CommandOutcome.cancelled.rawValue,
              QuickInfoMatcher.match(command.lowercased()) == nil else { return }
        showLiveFeedback(result.message, icon: result.outcome != CommandOutcome.success.rawValue ? "exclamationmark.triangle" : result.isChecked ? "checkmark" : Self.sentIcon)
    }

    /// Shown instead of a check mark when nobody could tell that it worked.
    private static let sentIcon = "paperplane"

    private func showLiveFeedback(_ text: String, icon: String) {
        guard presentsUI else { return }
        if LiveAgent.shared.isEnabled {
            // The scrolling display already says this.
            if text == AutoScroller.started || text == LiveTyping.started || LiveTyping.shared.mode != nil && icon == "checkmark" { return }
            return AgentBadge.shared.say(text, good: icon == "checkmark" || icon == Self.sentIcon, offersUndo: UndoJournal.shared.offersUndo)
        }
        FloatPanel.show(text: text, icon: icon, duration: 2, title: "Jarvis", meta: "Live listening")
    }

    private func handleAudioLevel(_ level: Float) {
        guard micActive, !micTransientAutoStart, !isStoppingMicrophone else { return }
        // A pill owns this audio (⌘⇧D / ⌘⇧A recording): its own HUD and its
        // own meter are the UI for it. Driving the main window from the same
        // audio lit up the orb as "Recording"/"Processing" during every
        // action command — the main stage must stay untouched until the
        // pipeline is genuinely idle again.
        if STTRouter.shared.pillSuppressesCommandVAD { return }

        if smoothedAudioLevelSeeded {
            smoothedAudioLevelDB = Self.smooth(
                previous: smoothedAudioLevelDB,
                current: level,
                alpha: smoothingFactor
            )
        } else {
            // Seed with the first level so the meter does not ramp up from -160 dB.
            smoothedAudioLevelDB = level
            smoothedAudioLevelSeeded = true
        }

        // Publish dedupe: at ~60 Hz the raw values keep changing in
        // sub-perceptual steps (the smoother converges asymptotically during
        // silence), and every @Published write re-evaluates every view that
        // observes AppState — a whole-UI redraw per audio tick. 0.5% / 0.5 dB
        // steps are visually identical and let quiet audio stop the churn.
        let normalized = Self.normalizeDB(smoothedAudioLevelDB)
        let quantizedNormalized = (normalized * 200).rounded() / 200
        if quantizedNormalized != audioTelemetry.normalized {
            audioTelemetry.normalized = quantizedNormalized
        }
        let quantizedDB = (smoothedAudioLevelDB * 2).rounded() / 2
        if quantizedDB != audioTelemetry.decibels {
            audioTelemetry.decibels = quantizedDB
        }
    }

    func appendLog(_ event: String) {
        let line = logger.log(event: event)
        logs.append(line)
        if logs.count > 500 {
            logs.removeFirst(logs.count - 500)
        }
    }

    private static func normalizeDB(_ db: Float) -> Double {
        let clamped = max(-80.0, min(0.0, db))
        return Double((clamped + 80.0) / 80.0)
    }

    private static func smooth(previous: Float, current: Float, alpha: Float) -> Float {
        (alpha * current) + ((1 - alpha) * previous)
    }


}
