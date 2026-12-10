import AppKit
import SwiftUI

// MARK: - swift-bridge callbacks (called from the Rust STT core)
//
// These globals satisfy the `extern "Swift"` block in stt-core/src/lib.rs.
// Rust invokes them on background threads — every handler hops to the main
// queue before touching UI or the router (all STT ownership lives on main).

func on_state_changed(phase: AppPhase, model: ModelPhase, session_id: UInt64) {
    DispatchQueue.main.async {
        guard session_id == get_session_generation() else { return }
        AppState.shared?.discardNativeVoiceEvidence(except: session_id)
        // A queued Recording snapshot must not roll the UI back after Stop.
        guard phase == get_app_phase() else { return }
        let model = get_model_phase()
        let controller = DictationController.shared
        CrashDiagnostics.shared.record("stt_state", fields: ["phase": String(describing: phase),
            "model": String(describing: model), "generation": String(session_id),
            "owner": String(describing: STTRouter.shared.owner)])

        // ALWAYS mirror Rust truth — the toggle state machine, the pill,
        // and the command path all depend on a live phase. (A previous
        // version only mirrored for the pill owner, which wedged the
        // controller at Idle forever when callbacks arrived unowned.)
        if phase == .Processing || phase == .TranscriptReady { controller.captureFinished() }
        controller.phase = phase
        controller.modelPhase = model
        if phase == .Error { controller.errorMessage = get_error_message().toString() }

        // Panel side-effects are pill-only: command utterances must never
        // pop the pill.
        guard STTRouter.shared.isModalOwner else {
            // Core became ready with no owner (app launch): allow a
            // queued pill press to fire.
            if phase == .Ready {
                controller.flushPendingStart()
            }
            return
        }

        // Reloading after an idle-unload surfaces as Loading/Unloading (see
        // lib.rs TranscribeChunk + Unload arms) — show the panel so the user
        // sees "Downloading/Loading…" instead of a hung Transcribing pill.
        // showPanel (create), not showPanelIfNeeded (nil-guard no-op): the
        // panel may have been destroyed mid-flight, and the card must appear
        // regardless. Command utterances never reach here (owner guard above).
        if phase == .Preparing || model == .Loading || model == .Unloading || model == .Downloading {
            controller.showPanel()
        } else if phase == .Processing || phase == .TranscriptReady {
            controller.showPanel()
        } else if phase == .Error {
            controller.showPanel()
        }

        if phase == .TranscriptReady && STTRouter.shared.owner == .pill {
            // `receiveDictationTranscript` may have already replaced the raw
            // text with formatted text (rules pass runs synchronously) — the
            // mirror must not re-clobber it with raw on the state callback.
            if !controller.transcriptIsFormatted {
                controller.transcript = get_transcript().toString()
                NSLog("[Jarvis][STT] state→TranscriptReady route=\(STTRouter.shared.owner) chars=\(controller.transcript.count)")
            }
        }

        // A press during model load is queued; fire it now that Ready arrived.
        if phase == .Ready {
            controller.flushPendingStart()
        }
    }
}

func on_transcript_ready(text: RustString, session_id: UInt64) {
    let t = text.toString()
    DispatchQueue.main.async {
        guard session_id == get_session_generation() else { return }
        // Router decides: pill transcript, command sink, or dropped.
        // Dictate path is pure STT (voice-to-text into the panel) — it
        // never touches onCommandTranscript, so no AI/command execution
        // can fire from a ⌘⇧D dictation. That separation is load-bearing;
        // keep it. The ACTION pill (⌘⇧A) forwards to onActionTranscript.
        if let pillText = STTRouter.shared.routeTranscript(t) {
            let controller = DictationController.shared
            // Owner is ground truth for routing (not controller.mode, which
            // can go stale if a previous run ended without a reset — that
            // staleness was the ⌘⇧D-executes-commands bug).
            let actionMode = STTRouter.shared.owner == .action
            controller.recordSpeechTrial(t, isAction: actionMode)
            NSLog("[Jarvis][STT] transcript route=\(actionMode ? "action" : "pill") chars=\(pillText.count)")
            let speechSecs = get_recorded_seconds()
            StatsRecorder.shared.recordDictation(speechSecs: speechSecs, chars: pillText.count)
            controller.pendingSpeechSecs = 0
            if actionMode {
                // Action pill: hand the text to AppState (verifies per the
                // user setting, then runs) and close the pill. The command
                // result surfaces in the main window; the pill is done.
                controller.receiveActionTranscript(pillText) {
                    STTRouter.shared.onActionTranscript?(pillText)
                }
            } else {
                // ⌘⇧D dictate: format (rules, plus the LLM pass when messy)
                // then insert at the cursor. The card always shows what was
                // inserted so text and card can never diverge. Ownership copy
                // of the transcript is intact here (`dismiss_transcript()`
                // must NOT run yet — per the agentTalk parity note below).
                controller.receiveDictationTranscript(pillText, speechSeconds: speechSecs)
            }
        } else {
            // Command-mode (or dropped): ready the core for the next
            // utterance — set_transcript() left Rust at TranscriptReady,
            // which would reject the next begin (can_record allows Ready).
            // (The VAD listener also self-heals a stale TranscriptReady, so
            // this is just the fast path.)
            NSLog("[Jarvis][STT] transcript route=command/dropped owner=\(STTRouter.shared.owner) chars=\(t.count)")
            dismiss_transcript()
        }
    }
}

func on_partial_transcript(text: RustString, session_id: UInt64) {
    let t = text.toString()
    DispatchQueue.main.async {
        guard session_id == get_session_generation() else { return }
        // Live partials route by owner: pill → preview bubble,
        // command → main-window LIVE TRANSCRIPT card (new).
        if let pillText = STTRouter.shared.routePartial(t) {
            DictationController.shared.partialTranscript = pillText
        }
    }
}

func on_error(message: RustString, session_id: UInt64) {
    let msg = message.toString()
    CrashDiagnostics.shared.record("stt_error", fields: ["generation": String(session_id)])
    NSLog("[Jarvis][STT] Error: \(msg)")
    DispatchQueue.main.async {
        guard session_id == get_session_generation() else { return }
        AppState.shared?.discardNativeVoiceEvidence()
        // Router decides: pill error card or command-mode log.
        if let pillMsg = STTRouter.shared.routeError(msg) {
            let controller = DictationController.shared
            controller.receiveCaptureError(pillMsg)
            // showPanel (create), not showPanelIfNeeded (nil-guard no-op):
            // audio-start failures (permission, no device) must surface the
            // Error card instead of leaving no visible pill at all.
            controller.showPanel()
        }
    }
}

func on_download_progress(progress: Float, speed: RustString, remaining: RustString) {
    DispatchQueue.main.async {
        let controller = DictationController.shared
        controller.downloadProgress = progress
        controller.downloadSpeed = speed.toString()
        controller.downloadRemaining = remaining.toString()
    }
}

func on_capture_started(session_id: UInt64) {
    CrashDiagnostics.shared.record("capture_started", fields: ["generation": String(session_id)])
    DispatchQueue.main.async {
        guard session_id == get_session_generation() else { return }
        WhisperCommandListener.shared.captureDidStart()
    }
}

func on_verification_audio_ready(session_id: UInt64) {
    DispatchQueue.main.async {
        guard session_id == get_session_generation() else { return }
        switch STTRouter.shared.owner {
        case .action:
            AppState.shared?.prepareNativeVoiceEvidence(generation: session_id, isAction: true,
                trace: DictationController.shared.pipelineTrace)
        case .command:
            AppState.shared?.prepareNativeVoiceEvidence(generation: session_id, isAction: false,
                trace: WhisperCommandListener.shared.captureTrace)
        default: break
        }
    }
}
