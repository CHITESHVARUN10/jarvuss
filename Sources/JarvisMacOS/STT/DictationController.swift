import AppKit
import Combine
import SwiftUI

/// Dictation state + pill panel management (macOS 26+).
///
/// Mirrors the proven AgentTalk HUD behavior:
/// ⌘⇧D toggles Recording → Transcribing → transcript card (Copy/Close),
/// copy auto-dismisses after 0.6 s. The Rust STT core owns the phase
/// machine; this controller mirrors it for UI and forwards user actions.
/// Which push-to-talk pill is active. Dictate (⌘⇧D) is voice-to-text
/// only — it never executes. Action (⌘⇧A) transcribes then runs the result
/// as a command (no wake word; verify per the user setting).
enum PillMode {
    case dictate
    case action
}

/// Injectable capture operations let lifecycle tests run without a mic/model/UI.
struct DictationCapture {
    var phase: () -> AppPhase
    var start: () -> Bool
    var stop: () -> Void
    var cancel: () -> Void
    var fail: (String) -> Void = { _ in }
    var error: () -> String = { "" }
    var ready: () -> Bool = { true }
    var seconds: () -> Double = { 0 }
    var configureLimit: (UInt64) -> Void = { _ in }
    var configureIdleTimeout: (UInt64) -> Void = { _ in }

    static let native = DictationCapture(phase: { get_app_phase() }, start: { start_recording() },
        stop: { stop_recording() }, cancel: { cancel_recording() },
        fail: { fail_recording($0) }, error: { get_error_message().toString() },
        ready: { is_capture_ready() }, seconds: { get_recorded_seconds() },
        configureLimit: { set_recording_limit($0) }, configureIdleTimeout: { set_model_idle_timeout($0) })
}

@MainActor
final class DictationController: ObservableObject {
    static let shared = DictationController()

    @Published var mode: PillMode = .dictate
    @Published var phase: AppPhase = .Idle
    @Published var modelPhase: ModelPhase = .NotInstalled
    @Published var transcript: String = ""
    @Published var partialTranscript: String = "" {
        didSet {
            if phase == .Recording && livePreviewEnabled
                && partialTranscript.isEmpty != oldValue.isEmpty {
                showPanelIfNeeded()
            }
        }
    }
    @Published var errorMessage: String = ""
    @Published var downloadProgress: Float = 0.0
    @Published var downloadSpeed: String = ""
    @Published var downloadRemaining: String = ""
    @Published var audioLevel: Float = 0.0
    @Published var copied = false
    @Published var livePreviewEnabled: Bool = false
    // ⌘⇧D Wispr-Flow additions: the LLM polish may still be running when the
    // card shows, a failed insert carries the notice, and `insertedAtCursor`
    // is what makes the card offer Undo.
    @Published var formattingInProgress: Bool = false
    @Published var aiFormattingEnabled: Bool {
        didSet { settingsDefaults.set(aiFormattingEnabled, forKey: "jarvis.dictation.aiFormatting") }
    }
    @Published var insertedAtCursor: Bool = false
    @Published var insertNotice: String = ""

    @Published private(set) var shortcutPreparing = false
    @Published private(set) var captureStarting = false
    @Published private(set) var recordedSeconds: Double = 0
    @Published private(set) var activeRecordingLimitMinutes = 5
    @Published var recordingLimitMinutes: Int {
        didSet {
            let bounded = min(60, max(1, recordingLimitMinutes))
            if recordingLimitMinutes != bounded { recordingLimitMinutes = bounded }
            settingsDefaults.set(bounded, forKey: Self.recordingLimitDefaultsKey)
        }
    }
    static let recordingLimitDefaultsKey = "jarvis.dictation.recordingLimitMinutes"
    private static let modelIdleDefaultsKey = "jarvis.stt.modelIdleMinutes"
    @Published private(set) var modelIdleMinutes: Int
    private let settingsDefaults: UserDefaults

    func updateModelIdleTimeout(minutes: Int) {
        modelIdleMinutes = min(1440, max(0, minutes))
        settingsDefaults.set(modelIdleMinutes, forKey: Self.modelIdleDefaultsKey)
        capture.configureIdleTimeout(UInt64(modelIdleMinutes * 60))
    }

    /// Raw STT text before any formatting — the "Copy original" source.
    @Published var originalTranscript: String = ""

    /// Paste-at-cursor vs the copy-card behaviour. Default ON (Wispr).
    /// Off returns to the show-and-copy flow. Persisted; toggled from the
    /// System pane alongside `copyOriginalEnabled`.
    @Published var insertAtCursorEnabled: Bool {
        didSet {
            UserDefaults.standard.set(insertAtCursorEnabled, forKey: Self.insertAtCursorDefaultsKey)
        }
    }

    /// Offer "Copy original" on the ⌘⇧D card (and in the System pane's
    /// last-dictation card). Default ON.
    @Published var copyOriginalEnabled: Bool {
        didSet {
            UserDefaults.standard.set(copyOriginalEnabled, forKey: Self.copyOriginalDefaultsKey)
        }
    }

    /// Seconds the ⌘⇧D card stays on screen before closing itself
    /// (1–10, user-selectable in the System pane). Gates both the
    /// post-insert dismissal and the card-appeared hard cap.
    @Published var cardDismissSeconds: Int {
        didSet {
            UserDefaults.standard.set(cardDismissSeconds, forKey: Self.cardDismissDefaultsKey)
        }
    }

    /// The most recent dictation, original + polished. Persisted as a PAIR:
    /// each new dictation overwrites both, so the previous text is gone for
    /// good (no history, no recovery — by request). Survives restarts.
    @Published var lastOriginal: String = ""
    @Published var lastPolished: String = ""

    private static let insertAtCursorDefaultsKey = "jarvis.dictation.insertAtCursor"
    private static let copyOriginalDefaultsKey = "jarvis.dictation.copyOriginal"
    private static let cardDismissDefaultsKey = "jarvis.dictation.cardDismissSeconds"
    private static let lastOriginalDefaultsKey = "jarvis.dictation.lastOriginal"
    private static let lastPolishedDefaultsKey = "jarvis.dictation.lastPolished"

    private var insertLatencyStart: Date?
    private var insertAutoDismiss: DispatchWorkItem?
    private var hardCapDismiss: DispatchWorkItem?
    private let formattingTask = LatestResultTask<DictationPolisher.PolishResult>()
    private var warmupTask: Task<Void, Never>?

    private func invalidateFormatting() {
        formattingTask.invalidate()
        warmupTask?.cancel()
        warmupTask = nil
        insertAutoDismiss?.cancel()
        hardCapDismiss?.cancel()
    }

    /// Diagnostics timeline (only populated when DictationDevLog is on):
    /// stop stamp for the STT latency, previous final for the segment wall
    /// time, and the captured numbers written by `writeDevLog`.
    private var stopRequestedAt: Date?
    private var lastFinalAt: Date?
    private var devTimeline: DevTimeline?
    private var diagnosticSessionID = UUID().uuidString
    private var pipelineTrace: PipelineTrace?

    /// One dictation's captured diagnostics, as read at transcript-arrival
    /// time; the polish/insert halves are added when the text is final.
    private struct DevTimeline {
        let raw: String
        let rulesText: String
        let directive: String
        let wallMs: Int
        let speechMs: Int
        let sttMs: Int?
        let rulesMs: Int
    }

    /// True once `receiveDictationTranscript` has replaced the raw STT text
    /// with the formatted version — `on_state_changed(TranscriptReady)` must
    /// not re-clobber the card with raw after that (callback race).
    private(set) var transcriptIsFormatted = false

    private var panel: NSPanel?
    private var panelVisible = false
    private var recordingStartedAt: Date?
    private(set) var pendingStartOnReady = false
    var hasModalSession: Bool { pendingStartOnReady || STTRouter.shared.isModalOwner }
    private let capture: DictationCapture
    private let presentsUI: Bool
    private let releaseTransientMic: () -> Void
    private let requestRestart: (PillMode) -> Void
    private var pendingStartMode: PillMode = .dictate
    private var pendingStartDeadline: Date?
    private var pendingStartExpiry: DispatchWorkItem?
    private var pendingStartID = UUID()
    private let now: () -> Date

    /// Sticky anchor for the pill — computed once per run, bottom-center.
    private var recordingAnchor: NSPoint?

    private var levelTimer: Timer?
    var pendingSpeechSecs: Double = 0

    init(defaults: UserDefaults = .standard, capture: DictationCapture = .native,
         presentsUI: Bool = true, releaseTransientMic: (() -> Void)? = nil,
         requestRestart: ((PillMode) -> Void)? = nil, now: @escaping () -> Date = Date.init) {
        self.capture = capture
        self.settingsDefaults = defaults
        aiFormattingEnabled = defaults.bool(forKey: "jarvis.dictation.aiFormatting")
        recordingLimitMinutes = min(60, max(1,
            defaults.object(forKey: Self.recordingLimitDefaultsKey) as? Int ?? 5))
        modelIdleMinutes = min(1440, max(0, defaults.object(forKey: Self.modelIdleDefaultsKey) as? Int ?? 15))
        self.now = now
        self.presentsUI = presentsUI
        self.requestRestart = requestRestart ?? { mode in
            MainActor.assumeIsolated { PillShortcutCoordinator.shared.press(mode) }
        }
        self.releaseTransientMic = releaseTransientMic ?? {
            MainActor.assumeIsolated { AppState.shared?.restoreMicAfterTransientStartIfNeeded() }
        }
        // Init assignments bypass didSet — load persisted settings directly.
        insertAtCursorEnabled = defaults.object(forKey: Self.insertAtCursorDefaultsKey) as? Bool ?? true
        copyOriginalEnabled = defaults.object(forKey: Self.copyOriginalDefaultsKey) as? Bool ?? true
        cardDismissSeconds = min(max(defaults.object(forKey: Self.cardDismissDefaultsKey) as? Int ?? 10, 1), 10)
        lastOriginal = defaults.string(forKey: Self.lastOriginalDefaultsKey) ?? ""
        lastPolished = defaults.string(forKey: Self.lastPolishedDefaultsKey) ?? ""
    }

    func launch() {
        // Setup pane's "Choose model folder" applies here — the Rust core
        // reads this env once at initialize_core.
        if let modelDir = UserDefaults.standard.string(forKey: "jarvis.stt.modelDir"),
           !modelDir.isEmpty {
            setenv("JARVIS_STT_MODEL_DIR", modelDir, 1)
            NSLog("[Jarvis][STT] Model dir override: %@", modelDir)
        }
        let ok = initialize_core()
        if settingsDefaults.object(forKey: Self.modelIdleDefaultsKey) is Int {
            capture.configureIdleTimeout(UInt64(modelIdleMinutes * 60))
        } else {
            modelIdleMinutes = Int((get_model_idle_timeout() + 59) / 60)
        }
        NSLog("[Jarvis][STT] Core initialized: \(ok)")
        // Loud, early, and in the app log: this is THE diagnostic for "paste
        // silently does nothing". Toggle ON in System Settings can still mean
        // untrusted when the grant was issued for an older build's signature
        // (see package_jarvis_app.zsh — sign with a stable identity).
        NSLog("[Jarvis][STT] Accessibility (auto-paste) trusted: \(has_accessibility_permission())")
        phase = capture.phase()
        modelPhase = get_model_phase()
        livePreviewEnabled = get_live_preview_enabled()
        NSLog("[Jarvis][STT] Initial phase: \(phase), model: \(modelPhase)")

        // Timers start/stop around each Recording (see startDictation /
        // stopActivityTimers) — never polling at idle, so App Nap works
        // and SwiftUI isn't re-rendered 30×/s forever.
    }

    func retryModelSetup() {
        if retry_model_setup() {
            errorMessage = ""
            modelPhase = .Verifying
        }
    }

    func showShortcutPreparation(_ mode: PillMode) {
        self.mode = mode
        shortcutPreparing = true
        showPanel()
    }

    func cancelShortcutPreparation() {
        shortcutPreparing = false
        if !STTRouter.shared.isModalOwner && !pendingStartOnReady { hidePanel() }
    }

    /// Native auto-stop and manual stop share this cleanup. The duration
    /// reflects received samples, excluding permission and hardware startup.
    func captureFinished() {
        if recordingStartedAt != nil {
            pendingSpeechSecs = capture.seconds()
            NSLog("[Jarvis][STT] Captured %.2f seconds (limit %d minutes)", pendingSpeechSecs, activeRecordingLimitMinutes)
            recordingStartedAt = nil
            if stopRequestedAt == nil { stopRequestedAt = Date() }
            stopActivityTimers()
            releaseTransientMic()
        }
        captureStarting = false
        shortcutPreparing = false
    }

    /// Preparation can fail before an owner or a panel exists. Retain modal
    /// ownership so the visible Retry button can prepare a fresh microphone.
    func presentCaptureFailure(_ message: String, mode: PillMode? = nil) {
        shortcutPreparing = false
        captureStarting = false
        if let mode { self.mode = mode }
        activeSpeechModel = presentsUI ? ShortcutSpeechModel.selected : .whisper
        pendingStartExpiry?.cancel()
        pendingStartOnReady = false
        if !STTRouter.shared.isModalOwner {
            let claimed = self.mode == .action ? STTRouter.shared.claimForAction() : STTRouter.shared.claimForPill()
            guard claimed else { return }
        }
        capture.fail(message)
        receiveCaptureError(message)
    }

    func receiveCaptureError(_ message: String) {
        if presentsUI {
            CommandTestHarness.shared.finishSpeechTrial(mode: mode == .action ? "command" : "dictation",
                                                        model: activeSpeechModel.rawValue, error: message)
        }
        if DictationDevLog.isEnabled {
            DictationDevLog.append(["event": "capture_failed", "session_id": diagnosticSessionID,
                                    "mode": String(describing: mode), "error": message])
        }
        shortcutPreparing = false
        captureStarting = false
        stopActivityTimers()
        invalidateFormatting()
        recordingStartedAt = nil
        phase = .Error
        errorMessage = message
        releaseTransientMic()
        STTRouter.shared.pillSuppressesCommandVAD = false
        showPanel()
    }

    /// 30 Hz FFI meter — runs ONLY while a pill owns a recording.
    /// Started by startDictation, stopped when the recording ends
    /// (stopDictation / dismiss / retry). The in-guard double-checks
    /// phase+owner so a stale fire after stop is a no-op.
    private func startLevelPolling() {
        stopLevelPolling()
        levelTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.phase == .Recording, STTRouter.shared.isModalOwner else { return }
                self.audioLevel = get_audio_level()
                self.captureStarting = !self.capture.ready()
                self.recordedSeconds = self.capture.seconds()
            }
        }
    }

    private func stopLevelPolling() {
        levelTimer?.invalidate()
        levelTimer = nil
    }

    /// Stops activity polling. Called whenever a pill recording ends
    /// (stop sent, transcript dismissed/retried) so nothing polls at idle.
    private func stopActivityTimers() {
        stopLevelPolling()
    }

    // ── SINGLE dictation entry point ─────────────────────────
    // Carbon hotkey and any UI button both call this.
    // Behavior is driven entirely by the current phase.

    func toggleDictation() {
        shortcutPreparing = false
        if STTRouter.shared.isModalOwner {
            // The polish pass is already running. A repeated hotkey press used
            // to dismiss the card, which invalidated the polish task and threw
            // away the text the user was waiting for. Let it finish; the card
            // has its own close control for an explicit cancel. A press during
            // STT .Processing still cancels, as before.
            if phase == .TranscriptReady && formattingInProgress {
                NSLog("[Jarvis][STT] toggle during polish — ignored; result will insert")
                return
            }
            if phase == .Processing || phase == .TranscriptReady || phase == .Error {
                dismissTranscript()
                return
            }
        }
        if pendingStartOnReady {
            if pendingStartMode == .dictate { dismissTranscript() }
            else {
                pendingStartMode = .dictate
                mode = .dictate
                showPanelIfNeeded()
            }
            return
        }
        NSLog("[Jarvis][STT] toggleDictation — phase: \(phase), model: \(modelPhase), owner: \(STTRouter.shared.owner)")

        switch STTRouter.shared.owner {
        case .command:
            // A command utterance is recording — abandon it instantly and
            // start the pill (AgentTalk parity: no waiting on a silent
            // final; the old wait left the pill dead on empty-stop).
            if !STTRouter.shared.preemptCommandForPill() {
                NSLog("[Jarvis][STT] toggleDictation result: ignored (command busy)")
            } else {
                NSLog("[Jarvis][STT] toggleDictation result: preempted command, pill starting")
            }
            return
        case .action:
            // Action pill owns the core — hand over to it: ⌘⇧D abandons
            // the action session and starts dictation fresh.
            NSLog("[Jarvis][STT] toggleDictation result: abandoning action pill, starting dictation")
            STTRouter.shared.abandonModalForOtherPill()
            mode = .dictate
            guard STTRouter.shared.claimForPill() else { return }
            startDictation()
            return
        case .pill:
            break // owned by us — phase switch below
        case .none:
            break // core free — phase switch below
        }

        // Resync only when no pill owns a session. A finished card is a
        // close action even if its UI/native phase mirrors briefly differ.
        if STTRouter.shared.owner == .none { phase = shortcutStartPhase() }

        switch phase {
        case .Ready:
            // Quiet-period BEFORE the claim lands: a VAD tick between this
            // press and start_recording must not steal the core for command
            // mode (auto-expires in 0.5 s; harmless if the claim fails).
            STTRouter.shared.suppressCommandClaimsUntil = Date().addingTimeInterval(0.5)
            guard STTRouter.shared.claimForPill() else {
                NSLog("[Jarvis][STT] toggleDictation result: ignored (core busy, owner: \(STTRouter.shared.owner))")
                return
            }
            mode = .dictate
            NSLog("[Jarvis][STT] toggleDictation result: claimed, starting pill")
            startDictation()
        case .Recording:
            // Only reachable when WE own the recording (command-owned
            // recordings divert to preemption above).
            NSLog("[Jarvis][STT] toggleDictation result: stopping pill recording")
            stopDictation()
        case .TranscriptReady, .Processing, .Error:
            dismissTranscript()
        case .Idle, .Preparing:
            // Model still loading/downloading. Queue a start for when
            // Ready arrives so the press is not lost.
            NSLog("[Jarvis][STT] toggleDictation result: queued on Ready (model: \(modelPhase))")
            queuePendingStart(.dictate)
        }
    }

    // ── SINGLE action entry point (⌘⇧A) ───────────────────────
    // Same lifecycle as toggleDictation, but the final transcript RUNS as
    // a command (no wake word) instead of landing on a Copy/Close card.

    func toggleAction() {
        shortcutPreparing = false
        if STTRouter.shared.isModalOwner,
           phase == .Processing || phase == .TranscriptReady || phase == .Error {
            dismissTranscript()
            return
        }
        if pendingStartOnReady {
            if pendingStartMode == .action { dismissTranscript() }
            else {
                pendingStartMode = .action
                mode = .action
                showPanelIfNeeded()
            }
            return
        }
        NSLog("[Jarvis][STT] toggleAction — phase: \(phase), model: \(modelPhase), owner: \(STTRouter.shared.owner)")

        switch STTRouter.shared.owner {
        case .command:
            if !STTRouter.shared.preemptCommandForAction() {
                NSLog("[Jarvis][STT] toggleAction result: ignored (command busy)")
            } else {
                NSLog("[Jarvis][STT] toggleAction result: preempted command, action starting")
            }
            return
        case .pill:
            // Dictation owns the core — hand over: ⌘⇧A abandons dictation
            // and starts the action session fresh.
            NSLog("[Jarvis][STT] toggleAction result: abandoning dictate pill, starting action")
            STTRouter.shared.abandonModalForOtherPill()
            mode = .action
            guard STTRouter.shared.claimForAction() else { return }
            startDictation()
            return
        case .action:
            break // owned by us — phase switch below
        case .none:
            break // core free — phase switch below
        }

        if STTRouter.shared.owner == .none { phase = shortcutStartPhase() }

        switch phase {
        case .Ready:
            STTRouter.shared.suppressCommandClaimsUntil = Date().addingTimeInterval(0.5)
            guard STTRouter.shared.claimForAction() else {
                NSLog("[Jarvis][STT] toggleAction result: ignored (core busy, owner: \(STTRouter.shared.owner))")
                return
            }
            mode = .action
            NSLog("[Jarvis][STT] toggleAction result: claimed, starting action")
            startDictation()
        case .Recording:
            NSLog("[Jarvis][STT] toggleAction result: stopping action recording")
            stopDictation()
        case .TranscriptReady, .Processing, .Error:
            dismissTranscript()
        case .Idle, .Preparing:
            NSLog("[Jarvis][STT] toggleAction result: queued on Ready (model: \(modelPhase))")
            queuePendingStart(.action)
        }
    }

    /// Starts an action recording session. The caller must hold action
    /// ownership (via claimForAction, or the router's pending-start path).
    func startActionRecording() {
        invalidateFormatting()
        mode = .action
        startDictation()
    }

    /// Starts a pill recording session. The caller must hold pill ownership
    /// (via claimForPill, or the router's pending-start path).
    func startPillRecording() {
        mode = .dictate
        startDictation()
    }

    private func shortcutStartPhase() -> AppPhase {
        let nativePhase = capture.phase()
        guard presentsUI, ShortcutSpeechModel.selected != .whisper else { return nativePhase }
        switch nativePhase {
        case .Idle, .Preparing, .Error: return .Ready
        default: return nativePhase
        }
    }

    private(set) var activeSpeechModel: ShortcutSpeechModel = .whisper

    private func startDictation() {
        activeSpeechModel = presentsUI ? ShortcutSpeechModel.selected : .whisper
        stopRequestedAt = nil
        diagnosticSessionID = UUID().uuidString
        pipelineTrace = presentsUI ? PipelineTrace(id: UUID(uuidString: diagnosticSessionID)!, source: mode == .action ? "action_pill" : "dictation") : nil
        pipelineTrace?.event("capture_requested", fields: ["engine": activeSpeechModel.rawValue])
        CrashDiagnostics.shared.record("capture_requested", fields: ["mode": String(describing: mode), "limit_minutes": String(recordingLimitMinutes)])
        shortcutPreparing = false
        captureStarting = true
        recordedSeconds = 0
        activeRecordingLimitMinutes = recordingLimitMinutes
        capture.configureLimit(UInt64(activeRecordingLimitMinutes * 60))
        invalidateFormatting()
        // Clear the card's state BEFORE the panel exists: showPanel() renders
        // whatever the last phase/transcript was, so a fresh run that skipped
        // this could flash — or, if start_recording then failed, strand — the
        // PREVIOUS dictation's text (the ⌘⇧D residue that showed up during a
        // following ⌘⇧A). Every field the card reads is reset here, including
        // the "Original" source and any half-finished polish flags.
        transcript = ""
        partialTranscript = ""
        transcriptIsFormatted = false
        originalTranscript = ""
        insertNotice = ""
        formattingInProgress = false
        insertedAtCursor = false
        copied = false
        errorMessage = ""

        // Panel FIRST (agentTalk order): the press must always produce
        // something visible, even if the core then refuses to record.
        showPanel()
        let ok: Bool
        do {
            if activeSpeechModel == .whisper {
                ok = capture.start()
            } else {
                let runtime = try SpeechModels.shared.runtime(activeSpeechModel.rawValue)
                ok = start_alternative_recording(activeSpeechModel.rawValue, runtime.executable.path, runtime.directory.path)
            }
        } catch {
            receiveCaptureError(error.localizedDescription)
            return
        }
        NSLog("[Jarvis][STT] start_recording returned: \(ok)")
        if ok {
            recordingStartedAt = Date()
            captureStarting = !capture.ready()
            // Warm the small instruct model for the polish pass so the first
            // messy dictation of a session wins its race. Utility priority;
            // keep-alive unloads it again after 60 s if the dictation ends up
            // short and clean (rules-only).
            if presentsUI && aiFormattingEnabled { warmupTask = DictationPolisher.warmUp() }
            // Optimistic mirror: the second press must see .Recording even
            // before the Rust callback round-trips, or it lands on
            // `ignored (core busy, owner: pill)` instead of the stop arm.
            phase = .Recording
            resizePanelForCurrentState()
            // Activity timers live exactly as long as this recording.
            startLevelPolling()
            // Mute command-mode VAD claims while the pill owns the core —
            // otherwise every voiced tick re-claims for command mode and the
            // next toggle loses the race. Level meter keeps running.
            STTRouter.shared.pillSuppressesCommandVAD = true
        } else {
            // Core refused (race with command mode) — surface the failure as
            // an Error card instead of an invisible panel, then release.
            let detail = capture.error()
            receiveCaptureError(detail.isEmpty
                ? "Could not start microphone capture. Check the input device and Retry."
                : detail)
        }
    }

    private func queuePendingStart(_ mode: PillMode) {
        shortcutPreparing = false
        pendingStartExpiry?.cancel()
        pendingStartID = UUID()
        let token = pendingStartID
        self.mode = mode
        pendingStartMode = mode
        pendingStartOnReady = true
        pendingStartDeadline = now().addingTimeInterval(10)
        let expiry = DispatchWorkItem { [weak self] in
            guard let self, self.pendingStartOnReady, self.pendingStartID == token else { return }
            NSLog("[Jarvis][STT] Pending shortcut expired — a fresh press is required")
            self.dismissTranscript()
        }
        pendingStartExpiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: expiry)
        showPanel()
    }

    /// Called when the model finishes loading and phase becomes Ready.
    /// Starts a queued dictation if the user pressed the shortcut early.
    func flushPendingStart() {
        guard pendingStartOnReady, phase == .Ready else { return }
        guard let deadline = pendingStartDeadline, now() < deadline else {
            dismissTranscript()
            return
        }
        pendingStartExpiry?.cancel()
        pendingStartID = UUID()
        pendingStartDeadline = nil
        pendingStartOnReady = false
        let queuedMode = pendingStartMode
        pendingStartMode = .dictate
        NSLog("[Jarvis][STT] Flushing queued start (model now Ready)")
        if queuedMode == .action {
            mode = .action
            guard STTRouter.shared.claimForAction() else { return }
        } else {
            mode = .dictate
            guard STTRouter.shared.claimForPill() else { return }
        }
        startDictation()
    }

    private func stopDictation() {
        pipelineTrace?.event("capture_stopped")
        CrashDiagnostics.shared.record("capture_stop_requested")
        NSLog("[Jarvis][STT] Recording stopped — starting inference")
        let speechSecs = capture.seconds()
        pendingSpeechSecs = speechSecs
        recordingStartedAt = nil
        stopActivityTimers()
        let rustPhase = capture.phase()
        guard rustPhase == .Recording else {
            // The native sample cap can win the race with this keypress.
            // Keep ownership for the queued final instead of dropping it.
            if rustPhase == .Processing || rustPhase == .TranscriptReady {
                phase = .Processing
                releaseTransientMic()
                showPanel()
                return
            }
            if rustPhase == .Error {
                receiveCaptureError(capture.error())
                return
            }
            // Stale mirror (e.g. a command result just routed and freed
            // the core) — nothing to stop; release so we can't wedge.
            // Also unmute VAD: with owner .none and the mute still set,
            // command mode would go deaf.
            NSLog("[Jarvis][STT] stop ignored — core not recording (mirror: \(phase), rust: \(rustPhase))")
            releaseTransientMic()
            STTRouter.shared.pillSuppressesCommandVAD = false
            if mode == .action {
                STTRouter.shared.releaseFromAction()
            } else {
                STTRouter.shared.releaseFromPill()
            }
            return
        }
        // FFI runs on main thread: captures audio (thread_local),
        // transitions to Processing, then spawns its own inference thread.
        stopRequestedAt = Date()
        capture.stop()
        releaseTransientMic()
        // Silence-gated/empty stops have no final callback to close the pill.
        if capture.phase() == .Ready {
            dismissTranscript()
            return
        }
        if capture.phase() == .Error {
            let detail = capture.error()
            receiveCaptureError(detail.isEmpty ? "No speech was captured. Check the microphone input and Retry." : detail)
            return
        }
        // Optimistic flip: the SAME panel shows Transcribing instantly while
        // inference runs (the user waits on the pill). The Rust
        // Recording → Processing callback confirms and re-syncs.
        phase = .Processing
        showPanelIfNeeded()
    }

    func recordSpeechTrial(_ raw: String, isAction: Bool) {
        CommandTestHarness.shared.finishSpeechTrial(
            mode: isAction ? "command" : "dictation",
            model: activeSpeechModel.rawValue, transcript: raw,
            processingMs: stopRequestedAt.map { Int(max(0, Date().timeIntervalSince($0)) * 1000) }
        )
    }

    // ── Transcript actions ──────────────────────────────────

    /// Hide the recording overlay before command handoff. Keep native audio
    /// alive until the receiver has taken its verification snapshot.
    func receiveActionTranscript(_ text: String, execute: () -> Void) {
        guard STTRouter.shared.owner == .action else { return }
        partialTranscript = ""
        phase = .Ready
        stopActivityTimers()
        hidePanel()
        defer { dismissTranscript() }
        CrashDiagnostics.shared.record("action_transcript_handoff", fields: ["characters": String(text.count)])
        let trace = pipelineTrace ?? PipelineTrace(source: "action_pill")
        trace.event("transcript_final", fields: ["characters": String(text.count)], text: text)
        PipelineTrace.$current.withValue(trace) { execute() }
    }

    /// The ⌘⇧D entry point. Rules format first (sync, ~0 ms); the LLM polish
    /// (`DictationPolisher`) runs only when the rules say the input is messy,
    /// or when the app has decided the input is a list (it then sends the
    /// "List: …" directive itself), and what lands at the cursor is what the
    /// card shows — nothing diverges.
    func receiveDictationTranscript(_ raw: String, speechSeconds: Double) {
        guard STTRouter.shared.owner == .pill else { return }
        invalidateFormatting()
        let now = Date()
        insertLatencyStart = now
        insertNotice = ""
        insertedAtCursor = false
        copied = false
        originalTranscript = raw
        pipelineTrace?.event("transcript_final", fields: ["characters": String(raw.count)], text: raw)

        let rulesStart = Date()
        let rules = TranscriptFormatter.format(raw)
        let rulesMs = Int(Date().timeIntervalSince(rulesStart) * 1000)
        pipelineTrace?.event("rules_formatted", fields: ["duration_ms": String(rulesMs)])
        let listDirective = TranscriptFormatter.listDirective(for: raw)
        transcript = rules.text
        transcriptIsFormatted = true

        // Diagnostics capture (a dictionary write when off — the timing reads
        // are cheap anyway). wall_ms = since the previous final in this
        // session; stt_ms exists only for the segment that ENDED the session
        // (stop → transcript), where the stop stamp is known.
        if DictationDevLog.isEnabled {
            devTimeline = DevTimeline(
                raw: raw,
                rulesText: rules.text,
                directive: listDirective?.rawValue ?? "none",
                wallMs: Int(now.timeIntervalSince(lastFinalAt ?? recordingStartedAt ?? now) * 1000),
                speechMs: Int(speechSeconds * 1000),
                sttMs: stopRequestedAt.map { Int(now.timeIntervalSince($0) * 1000) },
                rulesMs: rulesMs)
            lastFinalAt = now
            stopRequestedAt = nil
        }

        guard !transcript.isEmpty else {
            // Everything spoken was a filler — there is nothing to paste and
            // nothing to show. Free the core and close so a next press is not
            // blocked by a lingering empty card.
            NSLog("[Jarvis][Dictate] nothing usable captured — card skipped")
            writeDevLog(finalText: "", polishMs: 0, outcome: "empty_transcript")
            dismissTranscript()
            return
        }

        // Latest-pair persistence: original known now; the polished half of
        // the pair lands when the final text is known (rules-only path
        // immediately, polish path on completion). Each dictation overwrites
        // both keys — the previous pair is unrecoverable, by request.
        persistLastDictation(original: raw)

        partialTranscript = ""
        phase = .TranscriptReady
        showPanel()

        if aiFormattingEnabled && TranscriptFormatter.shouldUseLLM(rules, directive: listDirective) {
            formattingInProgress = true
            resizePanelForCurrentState()
            positionPanelForCurrentState()
            // Main-actor, deliberately: the finalize path touches Published
            // state, AppKit (pasteboard, panels) and the AX paste — all of it
            // main-thread territory; a background-task polish that jumps
            // straight back to mutating UI crashed (AXIsProcessTrusted*
            // through objc_msgSend on a nil on a bare thread).
            let sessionID = diagnosticSessionID
            formattingTask.start(operation: {
                await DictationPolisher.polish(rulesOutput: rules, directive: listDirective, sessionID: sessionID)
            }, completion: { [weak self] result in
                guard let self, STTRouter.shared.owner == .pill else { return }
                self.formattingInProgress = false
                self.pipelineTrace?.event("polish_finished", fields: ["outcome": result.outcome.rawValue, "duration_ms": String(result.elapsedMs)])
                let finalText = result.text
                // Paste before publishing the polished text. The popup update
                // is UI work; the insertion should not wait behind it.
                self.insertFormattedText(text: finalText)
                self.transcript = finalText
                self.persistLastDictation(polished: finalText)
                self.resizePanelForCurrentState()
                self.positionPanelForCurrentState()
                self.writeDevLog(finalText: finalText,
                                 polishMs: result.elapsedMs,
                                 outcome: result.outcome.rawValue)
            })
        } else {
            insertFormattedText()
            persistLastDictation(polished: rules.text)
            writeDevLog(finalText: rules.text, polishMs: 0, outcome: "rules_not_needed")
        }
        scheduleHardCapDismiss()
    }

    /// Paste the final text at the cursor. Insert failure is never silent:
    /// the formatted text is copied so the user still has it, and the card
    /// carries the permission notice with a one-tap grant.
    private func insertFormattedText(text: String? = nil) {
        let text = text ?? transcript
        defer {
            // Polishing can change the measured height, including in copy-only mode.
            resizePanelForCurrentState()
            positionPanelForCurrentState()
        }
        let elapsed = insertLatencyStart.map { Date().timeIntervalSince($0) } ?? 0

        guard insertAtCursorEnabled else {
            NSLog("[Jarvis][Dictate] insert disabled — card ready (stop→ready %.0f ms)", elapsed * 1000)
            return
        }

        let trusted = has_accessibility_permission()
        let canPost = has_event_posting_permission()
        let insertStart = Date()
        let ok = insert_text(text)
        pipelineTrace?.event("insert_finished", fields: ["verification": ok ? "submitted" : "failed", "characters": String(text.count)])
        let insertMs = Int(Date().timeIntervalSince(insertStart) * 1000)
        NSLog("[Jarvis][Dictate] insert: %d (transcript→insert %.0f ms, insert call %d ms, %d chars, ax=%d cg=%d)",
              ok ? 1 : 0, elapsed * 1000, insertMs, text.count, trusted ? 1 : 0, canPost ? 1 : 0)
        logInsertAttempt(ok: ok, trusted: trusted, canPost: canPost, chars: text.count,
                         transcriptMs: Int(elapsed * 1000), insertMs: insertMs)

        if ok {
            insertedAtCursor = true
            scheduleInsertAutoDismiss()
        } else {
            silentlyCopyTranscript(text)
            if trusted || canPost {
                // Both gates said yes yet the paste did not land — not a
                // permission problem; the JSONL above has the details.
                insertNotice = "Auto-paste did not land — text copied instead (logged)."
            } else {
                insertNotice = "Auto-paste needs Accessibility — approve the prompt, or add Jarvis in Privacy & Security → Accessibility. Text copied instead."
                requestEventPostingAccessIfStale()
            }
        }
    }

    /// One JSONL diagnostics line when the mode is on — the raw input, the
    /// rules text, the final text, and the timing breakdown. This is the
    /// app-side half of the dictation quality test; the HTML harness captures
    /// what got pasted, and the two line up by order and timestamp.
    ///
    /// Reading the timings: `wall_ms` is time since the previous final in the
    /// session; `speech_ms` is the recording duration (set at stop, so only
    /// the final segment of a session has it); `stt_ms` is stop → transcript
    /// (final segment only); `total_ms` is transcript → text ready to paste,
    /// which includes the polish wait.
    private func writeDevLog(finalText: String, polishMs: Int, outcome: String) {
        defer { devTimeline = nil }
        guard DictationDevLog.isEnabled, let timeline = devTimeline else { return }
        let totalMs = insertLatencyStart.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0
        DictationDevLog.append([
            "event": "dictation",
            "session_id": diagnosticSessionID,
            "inserted": insertedAtCursor,
            "insert_enabled": insertAtCursorEnabled,
            "raw": timeline.raw,
            "rules": timeline.rulesText,
            "final": finalText,
            "directive": timeline.directive,
            "chars": finalText.count,
            "words": finalText.split(whereSeparator: \.isWhitespace).count,
            "wall_ms": timeline.wallMs,
            "speech_ms": timeline.speechMs,
            "stt_ms": timeline.sttMs.map { $0 as Any } ?? NSNull(),
            "rules_ms": timeline.rulesMs,
            "polish_ms": polishMs,
            "polish_outcome": outcome,
            "total_ms": totalMs,
        ])
    }

    /// The Apple-supported grant request (CGRequestPostEventAccess) — shows
    /// the system prompt and registers the app in the Accessibility list.
    /// Main thread by construction (this path runs on main). Throttled: the
    /// OS may re-prompt when the stored grant is stale, and a nagging prompt
    /// on every dictation would be worse than the problem.
    private var lastEventAccessRequestAt = Date.distantPast

    private func requestEventPostingAccessIfStale() {
        guard Date().timeIntervalSince(lastEventAccessRequestAt) > 300 else { return }
        lastEventAccessRequestAt = Date()
        _ = request_event_posting_permission()
    }

    /// One JSONL line per insert attempt — the answer to "why didn't it
    /// paste" without needing a console.
    private func logInsertAttempt(ok: Bool, trusted: Bool, canPost: Bool, chars: Int,
                                  transcriptMs: Int, insertMs: Int) {
        let fields: [String: String] = [
            "event": ok ? "inserted" : "failed",
            "session_id": diagnosticSessionID,
            "ax_trusted": trusted ? "1" : "0",
            "cg_can_post": canPost ? "1" : "0",
            "chars": String(chars),
            "transcript_ms": String(transcriptMs),
            "insert_ms": String(insertMs),
        ]
        DictationDevLog.append(fields, fileName: "dictation_insert.jsonl")
    }

    /// Copies without flipping the Copy button — on this path the copy is a
    /// fallback, not an action the user took, and the button must stay live.
    private func silentlyCopyTranscript(_ text: String? = nil) {
        let text = text ?? transcript
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        StatsRecorder.shared.recordCopy(chars: text.count)
    }

    /// After a successful paste the card must not demand a mouse click to go
    /// away; it lingers long enough for Copy/Undo, then leaves on its own.
    private func scheduleInsertAutoDismiss() {
        insertAutoDismiss?.cancel()
        let generation = formattingTask.generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.formattingTask.generation == generation,
                  self.phase == .TranscriptReady else { return }
            self.dismissTranscript()
        }
        insertAutoDismiss = work
        DispatchQueue.main.asyncAfter(deadline: .now() + TimeInterval(cardDismissSeconds), execute: work)
    }

    /// Hard cap: whatever happened (paste failed, insert disabled, nobody
    /// clicked anything), the card closes itself `cardDismissSeconds` after
    /// it appears — the same duration the user picked for the post-insert
    /// dismissal, so the card never lingers forever.
    private func scheduleHardCapDismiss() {
        hardCapDismiss?.cancel()
        let generation = formattingTask.generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.formattingTask.generation == generation,
                  self.phase == .TranscriptReady else { return }
            // The polish pass has its own bounded timeout. Closing the card
            // here would invalidate the pending insertion and silently drop
            // the text, which is exactly the "card stayed, nothing pasted"
            // failure. Give the polish another card interval instead.
            if self.formattingInProgress {
                self.scheduleHardCapDismiss()
                return
            }
            NSLog("[Jarvis][Dictate] card auto-closed (%d s cap)", self.cardDismissSeconds)
            self.dismissTranscript()
        }
        hardCapDismiss = work
        DispatchQueue.main.asyncAfter(deadline: .now() + TimeInterval(cardDismissSeconds), execute: work)
    }

    /// Overwrite-in-place persistence for the latest dictation pair. No
    /// history is kept: the previous values are gone the moment new ones
    /// land, which is exactly the contract the user asked for.
    private func persistLastDictation(original: String? = nil, polished: String? = nil) {
        let defaults = UserDefaults.standard
        if let original {
            lastOriginal = original
            defaults.set(original, forKey: Self.lastOriginalDefaultsKey)
        }
        if let polished {
            lastPolished = polished
            defaults.set(polished, forKey: Self.lastPolishedDefaultsKey)
        }
    }

    /// "Copy original" on the card — copies the raw STT text (before rules
    /// and before the polish pass), leaving the card open so the polished
    /// version can still be copied too.
    @discardableResult
    func copyOriginalTranscript() -> Bool {
        guard !originalTranscript.isEmpty else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        guard pb.setString(originalTranscript, forType: .string) else { return false }
        NSLog("[Jarvis][Dictate] Copied ORIGINAL to clipboard (\(originalTranscript.count) chars)")
        StatsRecorder.shared.recordCopy(chars: originalTranscript.count)
        return true
    }

    /// Runs ⌘Z in the frontmost app — a paste is the target app's editable
    /// prop, so ITS undo stack is the right tool for backing it out.
    func undoInsert() {
        let ok = undo_last_insert()
        NSLog("[Jarvis][Dictate] undo insert: %d", ok ? 1 : 0)
        insertNotice = ""
        if ok {
            // Keep the text available for Copy — the undo only removed it
            // from the document, not from the card.
            insertedAtCursor = false
        }
        showPanelIfNeeded()
    }

    func openAccessibilityPane() {
        open_accessibility_pane()
    }

    func copyTranscript() {
        // Direct NSPasteboard write — one atomic clipboard event.
        // clearContents() then setString(_:forType:) bumps changeCount once,
        // so clipboard managers record the transcript as a single new entry.
        let pb = NSPasteboard.general
        pb.clearContents()
        guard pb.setString(transcript, forType: .string) else { return }
        NSLog("[Jarvis][STT] Copied to clipboard (\(transcript.count) chars)")

        copied = true
        StatsRecorder.shared.recordCopy(chars: transcript.count)
        let generation = formattingTask.generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.formattingTask.generation == generation else { return }
            self.dismissTranscript()
        }
    }

    func closeTranscript() {
        dismissTranscript()
    }

    func dismissTranscript() {
        pipelineTrace?.event("dictation_closed")
        pipelineTrace = nil
        CrashDiagnostics.shared.record("pill_dismissed")
        shortcutPreparing = false
        captureStarting = false
        PillShortcutCoordinator.shared.cancel()
        let ownedCapture = hasModalSession
        pendingStartExpiry?.cancel()
        pendingStartExpiry = nil
        pendingStartID = UUID()
        pendingStartDeadline = nil
        pendingStartOnReady = false
        pendingStartMode = .dictate
        STTRouter.shared.cancelPendingModalStarts()
        invalidateFormatting()
        formattingInProgress = false
        if ownedCapture { capture.cancel() }
        phase = capture.phase()
        transcript = ""
        partialTranscript = ""
        recordingStartedAt = nil
        pendingSpeechSecs = 0
        stopActivityTimers()
        hidePanel()
        STTRouter.shared.releaseModalOwner()
        STTRouter.shared.pillSuppressesCommandVAD = false
        releaseTransientMic()
        // Held flags belong to physical key-up, never popup dismissal:
        // resetting while a key is held lets auto-repeat start another session.
    }

    func retryRecording() {
        guard STTRouter.shared.isModalOwner else { return }
        let retryMode = mode
        dismissTranscript()
        // Recheck permission and open a fresh native capture.
        requestRestart(retryMode)
    }

    // ── Panel management ────────────────────────────────────

    /// Creates (if needed) and fronts the panel. Public so the error path
    /// (`BridgeCallbacks.on_error`) can show the Error card for pill-owned
    /// failures instead of leaving a stale/invisible state.
    func showPanel() {
        guard presentsUI else { return }
        if panel == nil {
            createPanel()
        }
        // setFrame only when the size actually changed: every setFrame on a
        // borderless NSPanel hosting SwiftUI re-runs the constraint solver,
        // and resize-while-content-resizes is what threw NSGenericException
        // ("more Update Constraints passes than views") → SIGABRT on
        // 2026-09-29. Positioning (setFrameOrigin) is always safe.
        if let panel, panel.frame.size != panelSizeForCurrentState() {
            resizePanelForCurrentState()
        }
        positionPanelForCurrentState()
        panel?.orderFrontRegardless()
        panelVisible = true
    }

    private func createPanel() {
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 44),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.level = .statusBar + 1
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .stationary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.ignoresMouseEvents = false
        p.becomesKeyOnlyIfNeeded = true
        p.isMovable = false
        p.isMovableByWindowBackground = false

        let host = NSHostingView(rootView: DictationHUDView(model: self))
        host.sizingOptions = []
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.layer?.masksToBounds = false
        p.contentView = host
        panel = p
    }

    private func panelSizeForCurrentState() -> CGSize {
        if shortcutPreparing || ((phase == .Idle || phase == .Ready) && (modelPhase == .Loading || modelPhase == .Unloading)) {
            return CGSize(width: 300, height: 120)
        }
        switch phase {
        case .Recording:
            return DictationHUDLayout.recordingSize(showingPreview: livePreviewEnabled && !partialTranscript.isEmpty)
        case .Processing: return DictationHUDLayout.processingSize
        case .TranscriptReady:
            if mode == .action { return DictationHUDLayout.processingSize }
            return DictationHUDLayout.transcriptSize(transcript: transcript, original: originalTranscript,
                showsOriginal: copyOriginalEnabled && !originalTranscript.isEmpty, notice: insertNotice)
        case .Error:
            return CGSize(width: DictationErrorView.cardWidth,
                          height: max(120, DictationErrorView.messageHeight(errorMessage) + 80))
        case .Preparing: return CGSize(width: 300, height: 120)
        default: return CGSize(width: 240, height: 44)
        }
    }

    private func resizePanelForCurrentState() {
        guard let panel else { return }
        let size = panelSizeForCurrentState()
        guard panel.frame.size != size else { return }
        let frame = NSRect(origin: panel.frame.origin, size: size)
        panel.setFrame(frame, display: true, animate: false)
        panel.contentView?.frame = NSRect(origin: .zero, size: size)
    }

    private func positionPanelForCurrentState() {
        guard let panel else { return }
        // NSScreen.main is nil during Spaces transitions / display sleep —
        // fall back to the first screen, then the last anchor, then bottom-center.
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let visibleFrame = screen?.visibleFrame else {
            if let anchor = recordingAnchor {
                panel.setFrameOrigin(anchor)
            }
            return
        }
        let visible = visibleFrame

        // Anchor: computed once (bottom-center), sticky for the whole run.
        if recordingAnchor == nil {
            recordingAnchor = NSPoint(
                x: visible.midX,
                y: visible.minY + 24
            )
        }

        guard let anchor = recordingAnchor else { return }
        let resultOffset = mode == .dictate && phase == .TranscriptReady ? DictationHUDLayout.recordingSize.height + 24 : 0
        let x = min(max(anchor.x - panel.frame.width / 2, visible.minX), max(visible.minX, visible.maxX - panel.frame.width))
        let y = min(max(anchor.y + resultOffset, visible.minY), max(visible.minY, visible.maxY - panel.frame.height))
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func hidePanel() {
        panelVisible = false
        panel?.orderOut(nil)
        recordingAnchor = nil
    }

    /// Called from Rust callbacks when phase changes while panel may exist.
    func showPanelIfNeeded() {
        if panelVisible { showPanel() }
    }
}
