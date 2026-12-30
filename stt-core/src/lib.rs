//! Jarvis offline speech-to-text core (macOS only).
//!
//! Ported from the proven AgentTalk dictation core (Swift + Rust, whisper.cpp
//! via whisper-rs, Metal-accelerated). Adapted for Jarvis:
//! - macOS only — no Windows ABI shims, no WASAPI fallback, no CoreML stubs
//! - static configuration with compiled-in defaults (no TOML layer)
//! - model reused in place from the AgentTalk install
//!   (`~/Library/Application Support/AgentTalk/models/ggml-large-v3-turbo.bin`)
//! - FFI surface via swift-bridge, consumed by the Jarvis Swift app
//!
//! Dictation lifecycle (single source of truth):
//! ```text
//! Idle → Preparing → Ready → Recording → Processing (Transcribing)
//!      → TranscriptReady → Idle
//! ```

mod alternative;
pub mod audio;
pub mod config;
pub mod inference;
pub mod model_manager;
pub mod state;
pub mod system;

use std::cell::RefCell;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

use model_manager::ModelState;
use state::{AppStateMachine, SessionPhase};

static APP: Mutex<Option<AppStateMachine>> = Mutex::new(None);
static SESSION_EPOCH: state::session::SessionEpoch = state::session::SessionEpoch::new();
static INITIALIZED: AtomicBool = AtomicBool::new(false);
static ALTERNATIVE: Mutex<Option<(u64, alternative::Decoder)>> = Mutex::new(None);
static MODEL_RESIDENT: AtomicBool = AtomicBool::new(false);

// ── Inference worker ─────────────────────────────────────────
// A dedicated long-lived thread owns the Whisper engine (WhisperContext is !Send).
// The worker also owns the idle deadline, so an unloaded engine needs no timer.

enum InferenceJob {
    TranscribeChunk { samples: Vec<f32>, window: Option<std::ops::Range<usize>>, session_id: u64 },
    PrepareWhisper { session_id: u64 },
    PrepareAlternative { session_id: u64, decoder: alternative::Decoder },
    TranscribeAlternative { samples: Vec<f32>, session_id: u64, decoder: alternative::Decoder, window: Option<std::ops::Range<usize>> },
    /// Everything not committed yet, decoded during a pause in case the speaker stops there.
    TranscribeAhead { samples: Vec<f32>, session_id: u64, decoder: alternative::Decoder, window: std::ops::Range<usize> },
    ResetSession { session_id: u64 },
    IdlePolicyChanged,
    Unload { memory_pressure: bool },
}

static INFERENCE_TX: OnceLock<mpsc::Sender<InferenceJob>> = OnceLock::new();

/// Shared with the chunker thread: stop signal when recording ends.
static CHUNKER_STOP_TX: Mutex<Option<mpsc::Sender<()>>> = Mutex::new(None);
/// End of the most recently completed decode. At most one window is in flight.
static DECODED_CHUNK_END: AtomicU64 = AtomicU64::new(0);
/// Number of non-final chunks dispatched this session.
static CHUNKS_SENT: AtomicU64 = AtomicU64::new(0);
/// Set when any chunk job failed — triggers whole-buffer re-transcribe at stop.
static CHUNK_FAILED: AtomicBool = AtomicBool::new(false);
/// A decode-ahead is queued or running, so the decoder is not free.
static AHEAD_PENDING: AtomicBool = AtomicBool::new(false);
/// Buffer length (samples) at the last chunk send — the final chunk starts here.
static LAST_CHUNK_END: AtomicU64 = AtomicU64::new(0);
/// Samples-per-second (16 kHz) — used by the chunker to size windows.
static SAMPLE_RATE: AtomicU64 = AtomicU64::new(16000);
/// Silence gate: clips below this RMS with too few voiced 20 ms frames are
/// breath/silence blips, not speech — skipping inference starves Whisper of
/// the silence it hallucinates ("Thank you.") from. Conservative: quiet but
/// real speech (~0.01+ RMS, many frames hot) passes easily; digital silence
/// (~0.0005 RMS) never reaches the decoder. Tuned in Phase 4 from live logs.
#[cfg(test)]
const SILENCE_RMS_FLOOR: f32 = 0.004;
/// Minimum share of 20 ms frames above the floor for a clip to count as speech.
#[cfg(test)]
const SILENCE_VOICED_MIN: f32 = 0.15;
/// Minimum clip length for the whole-buffer (no-chunk) path — 0.5 s. Shorter
/// is a tap/breath even if one frame is loud.
#[cfg(test)]
const MIN_SPEECH_SAMPLES: usize = 8000;
/// Model path + thread count for engine creation (resolved once at init).
static MODEL_PATH: Mutex<Option<std::path::PathBuf>> = Mutex::new(None);
static N_THREADS: AtomicU64 = AtomicU64::new(4);
/// Live preview toggle (default from config `features.live_preview`).
static LIVE_PREVIEW: AtomicBool = AtomicBool::new(false);
/// Command endpointing and dictation formatting can consume partials even
/// when the user's preview is hidden.
static SESSION_PARTIALS: AtomicBool = AtomicBool::new(false);

fn with_app<F, R>(f: F) -> R
where
    F: FnOnce(&mut AppStateMachine) -> R,
{
    // Poisoned-mutex / uninit must never abort the app (panic = abort in
    // this crate): degrade by re-initializing from defaults so the UI shows
    // Preparing/Error instead of the frontend vanishing.
    let mut guard = APP.lock().unwrap_or_else(|poisoned| {
        tracing::error!("APP mutex poisoned — recovering");
        poisoned.into_inner()
    });
    if guard.is_none() {
        tracing::error!("Core not initialized — creating default state");
        *guard = Some(AppStateMachine::new(config::AppConfig::default()));
    }
    let app = guard.as_mut().expect("state just ensured");
    f(app)
}

// A single native thread owns the !Send CoreAudio stream. Hardware startup
// and teardown must never block SwiftUI or run inside a Swift concurrency task.
enum CaptureJob {
    Start { session_id: u64, seconds: u64 },
    Stop { session_id: u64 },
    Cancel,
    Prime { session_id: u64, samples: Vec<f32> },
}
static CAPTURE_TX: OnceLock<mpsc::Sender<CaptureJob>> = OnceLock::new();
static CAPTURE_READY: AtomicBool = AtomicBool::new(false);
static CAPTURE_SAMPLES: AtomicU64 = AtomicU64::new(0);
static CAPTURE_LEVEL: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);

fn capture_sender() -> &'static mpsc::Sender<CaptureJob> {
    CAPTURE_TX.get_or_init(|| {
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || capture_worker(rx));
        tx
    })
}

fn stop_chunker() {
    if let Some(tx) = chunker_stop_tx_take() { let _ = tx.send(()); }
}

fn capture_worker(rx: mpsc::Receiver<CaptureJob>) {
    capture_worker_with(rx, audio::AudioCapture::start);
}

// Injectable device boundary exercises slow hardware/cancellation without
// requesting microphone permission or depending on a particular Mac.
trait CaptureSource {
    fn poll(&mut self) {}
    fn stop(self) -> Vec<f32>;
    fn failure(&self) -> Option<String>;
    fn current_level(&self) -> f32;
    fn sample_count(&self) -> usize;
    fn at_limit(&self, sample_count: usize) -> bool;
}
impl CaptureSource for audio::AudioCapture {
    fn poll(&mut self) { self.poll(); }
    fn stop(self) -> Vec<f32> { self.stop() }
    fn failure(&self) -> Option<String> { self.failure() }
    fn current_level(&self) -> f32 { self.current_level() }
    fn sample_count(&self) -> usize { self.sample_count() }
    fn at_limit(&self, sample_count: usize) -> bool { self.at_limit(sample_count) }
}

fn capture_worker_with<C: CaptureSource>(rx: mpsc::Receiver<CaptureJob>,
    open: impl Fn(u64) -> anyhow::Result<C>) {
    let mut active: Option<(u64, C)> = None;
    loop {
        // The hardware watchdog and meter need a tick only while capturing.
        let job = if active.is_some() {
            rx.recv_timeout(Duration::from_millis(25))
        } else {
            rx.recv().map_err(|_| mpsc::RecvTimeoutError::Disconnected)
        };
        match job {
            Ok(CaptureJob::Start { session_id, seconds }) => {
                if !SESSION_EPOCH.is_current(session_id) { continue; }
                if let Some((_, capture)) = active.take() { drop(capture.stop()); }
                match open(seconds) {
                    Ok(capture) => {
                        if !SESSION_EPOCH.is_current(session_id) {
                            drop(capture.stop());
                            continue;
                        }
                        CAPTURE_READY.store(true, Ordering::SeqCst);
                        active = Some((session_id, capture));
                        ffi::on_capture_started(session_id);
                        let (stop_tx, stop_rx) = mpsc::channel();
                        *CHUNKER_STOP_TX.lock().unwrap_or_else(|p| p.into_inner()) = Some(stop_tx);
                        let (chunk, overlap) = with_app(|app| (app.config.audio.chunk_seconds as u64,
                            app.config.audio.chunk_overlap_seconds as u64));
                        let decoder = alternative_for(session_id);
                        if let Some(inference) = INFERENCE_TX.get().filter(|_|
                            decoder.is_some() || !is_model_loaded() && with_app(|app| app.phase == SessionPhase::Recording)) {
                            let job = match decoder.as_ref() {
                                Some(decoder) => InferenceJob::PrepareAlternative { session_id, decoder: decoder.clone() },
                                None => InferenceJob::PrepareWhisper { session_id },
                            };
                            let _ = inference.send(job);
                        }
                        thread::spawn(move || chunker_thread(stop_rx, chunk, overlap, session_id, decoder));
                    }
                    Err(error) => capture_failed(session_id, format!("Microphone could not start: {error}. Check the input device and Retry.")),
                }
            }
            Ok(CaptureJob::Stop { session_id }) => {
                if active.as_ref().map(|(id, _)| *id) == Some(session_id) {
                    stop_chunker();
                    let (_, capture) = active.take().unwrap();
                    let failure = capture.failure();
                    let samples = capture.stop();
                    CAPTURE_READY.store(false, Ordering::SeqCst);
                    if let Some(message) = failure { capture_failed(session_id, message); }
                    else if SESSION_EPOCH.is_current(session_id) { finish_captured_audio(samples, session_id); }
                }
            }
            Ok(CaptureJob::Cancel) => {
                stop_chunker();
                if let Some((_, capture)) = active.take() { drop(capture.stop()); }
                CAPTURE_READY.store(false, Ordering::SeqCst);
                CAPTURE_LEVEL.store(0, Ordering::Relaxed);
            }
            Ok(CaptureJob::Prime { session_id, samples }) => {
                if active.as_ref().map(|(id, _)| *id) == Some(session_id)
                    && SESSION_EPOCH.is_current(session_id) { audio::prepend_active(&samples); }
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
            Err(mpsc::RecvTimeoutError::Timeout) => {}
        }
        if let Some((session_id, capture)) = active.as_mut() {
            let session_id = *session_id;
            if !SESSION_EPOCH.is_current(session_id) {
                stop_chunker();
                let (_, capture) = active.take().unwrap();
                drop(capture.stop());
                CAPTURE_READY.store(false, Ordering::SeqCst);
                continue;
            }
            capture.poll();
            CAPTURE_LEVEL.store(capture.current_level().to_bits(), Ordering::Relaxed);
            let sample_count = capture.sample_count();
            CAPTURE_SAMPLES.store(sample_count as u64, Ordering::Relaxed);
            let failure = capture.failure();
            let auto_stop = capture.at_limit(sample_count) && with_app(|app|
                SESSION_EPOCH.is_current(session_id) && app.phase == SessionPhase::Recording);
            if failure.is_some() || auto_stop {
                let (_, capture) = active.take().unwrap();
                stop_chunker();
                let samples = capture.stop();
                CAPTURE_READY.store(false, Ordering::SeqCst);
                if let Some(message) = failure { capture_failed(session_id, message); }
                else {
                    tracing::info!(session_id, samples = samples.len(), "Recording reached user duration limit");
                    // A user Stop can enter Processing while CoreAudio is
                    // being torn down here. Still publish this exact audio;
                    // the queued Stop will see no active capture and do nothing.
                    let processing = transition_to_processing(session_id) || with_app(|app|
                        SESSION_EPOCH.is_current(session_id) && app.phase == SessionPhase::Processing);
                    if processing { finish_captured_audio(samples, session_id); }
                }
            }
        }
    }
}

fn capture_failed(session_id: u64, message: String) {
    let current = with_app(|app| {
        if !SESSION_EPOCH.is_current(session_id) { return false; }
        app.set_error(message.clone());
        true
    });
    if current {
        stop_chunker();
        CAPTURE_READY.store(false, Ordering::SeqCst);
        if let Some(tx) = INFERENCE_TX.get() {
            let job = if alternative_for(session_id).is_some() {
                InferenceJob::ResetSession { session_id }
            } else {
                InferenceJob::IdlePolicyChanged
            };
            let _ = tx.send(job);
        }
        ffi::on_error(message, session_id);
        notify_state();
    }
}

fn transition_to_processing(session_id: u64) -> bool {
    let changed = with_app(|app| {
        if !SESSION_EPOCH.is_current(session_id) || app.phase != SessionPhase::Recording { return false; }
        if app.finish_recording().is_err() { return false; }
        if alternative_for(session_id).is_none() { app.model_state = ModelState::Inference; }
        true
    });
    if changed { notify_state(); }
    changed
}

#[swift_bridge::bridge]
mod ffi {
    enum AppPhase {
        Idle,
        Preparing,
        Ready,
        Recording,
        Processing,
        TranscriptReady,
        Error,
    }

    enum ModelPhase {
        NotInstalled,
        Downloading,
        Verifying,
        Loading,
        Ready,
        Inference,
        Unloading,
        Error,
    }

    extern "Swift" {
        fn on_capture_started(session_id: u64);
        fn on_state_changed(phase: AppPhase, model: ModelPhase, session_id: u64);
        fn on_transcript_ready(text: String, session_id: u64);
        fn on_partial_transcript(text: String, session_id: u64);
        fn on_error(message: String, session_id: u64);
        fn on_download_progress(progress: f32, speed: String, remaining: String);
    }

    extern "Rust" {
        fn verify_bridge() -> String;
        fn initialize_core() -> bool;
        fn retry_model_setup() -> bool;
        fn get_model_path() -> String;
        fn fail_recording(message: String);
        fn is_initialized() -> bool;
        fn get_session_generation() -> u64;
        fn start_recording() -> bool;
        fn start_alternative_recording(model: String, executable: String, directory: String) -> bool;
        fn set_recording_limit(seconds: u64);
        fn get_model_idle_timeout() -> u64;
        fn set_model_idle_timeout(seconds: u64);
        fn is_capture_ready() -> bool;
        fn get_recorded_seconds() -> f64;
        fn stop_recording();
        fn cancel_recording();
        // True when the Whisper context is resident in RAM right now.
        // Swift uses this to show "Reloading model…" instead of a fake
        // Recording when the first use after an idle-unload pays the
        // load + warmup cost.
        fn is_model_loaded() -> bool;
        fn release_idle_model() -> bool;
        fn get_transcript() -> String;
        fn copy_to_clipboard();
        fn paste_into_frontmost_app();
        fn dismiss_transcript();
        fn retry_recording();
        fn get_audio_level() -> f32;
        fn get_app_phase() -> AppPhase;
        fn get_model_phase() -> ModelPhase;
        fn get_download_progress() -> f32;
        fn get_download_speed() -> String;
        fn get_download_remaining() -> String;
        fn get_error_message() -> String;
        fn get_live_preview_enabled() -> bool;
        fn set_live_preview_enabled(enabled: bool);
        fn enable_session_partials();
        // Dictation insert-at-cursor (⌘⇧D — Wispr Flow behaviour).
        fn has_accessibility_permission() -> bool;
        fn has_event_posting_permission() -> bool;
        fn request_event_posting_permission() -> bool;
        fn open_accessibility_pane();
        fn insert_text(text: String) -> bool;
        fn undo_last_insert() -> bool;
        // Wake-path pre-roll: prepend the audio from BEFORE the VAD fired
        // (captured in Swift's mic ring) to the active Rust recording.
        // Raw pointer + len: one FFI call for ~11k samples instead of a
        // per-element push loop through the bridge.
        fn prime_recording(samples: *const f32, len: usize) -> u32;
    }
}

#[cfg(test)]
mod test_shims;

fn phase_to_ffi(phase: SessionPhase) -> ffi::AppPhase {    match phase {
        SessionPhase::Idle => ffi::AppPhase::Idle,
        SessionPhase::Preparing => ffi::AppPhase::Preparing,
        SessionPhase::Ready => ffi::AppPhase::Ready,
        SessionPhase::Recording => ffi::AppPhase::Recording,
        SessionPhase::Processing => ffi::AppPhase::Processing,
        SessionPhase::TranscriptReady => ffi::AppPhase::TranscriptReady,
        SessionPhase::Error => ffi::AppPhase::Error,
    }
}

fn model_to_ffi(state: ModelState) -> ffi::ModelPhase {
    match state {
        ModelState::NotInstalled => ffi::ModelPhase::NotInstalled,
        ModelState::Downloading => ffi::ModelPhase::Downloading,
        ModelState::Verifying => ffi::ModelPhase::Verifying,
        ModelState::Loading => ffi::ModelPhase::Loading,
        ModelState::Ready => ffi::ModelPhase::Ready,
        ModelState::Inference => ffi::ModelPhase::Inference,
        ModelState::Unloading => ffi::ModelPhase::Unloading,
        ModelState::Error => ffi::ModelPhase::Error,
    }
}

fn notify_state() { notify_state_for(SESSION_EPOCH.current()); }

fn notify_state_for(session_id: u64) {
    let snapshot = with_app(|app| {
        if SESSION_EPOCH.is_current(session_id) {
            Some((phase_to_ffi(app.phase), model_to_ffi(app.model_state)))
        } else { None }
    });
    if let Some((phase, model)) = snapshot {
        ffi::on_state_changed(phase, model, session_id);
    }
}

fn get_session_generation() -> u64 { SESSION_EPOCH.current() }

fn notify_error(msg: &str) {
    ffi::on_error(msg.to_string(), SESSION_EPOCH.current());
}

fn verify_bridge() -> String {
    "bridge ok".to_string()
}

fn initialize_core() -> bool {
    if INITIALIZED.swap(true, Ordering::SeqCst) {
        tracing::warn!("Core already initialized");
        return true;
    }

    // Init logging — without this, all tracing! macros are no-ops
    let _ = tracing_subscriber::fmt()
        .with_max_level(tracing::level_filters::LevelFilter::DEBUG)
        .with_writer(std::io::stderr)
        .try_init();

    tracing::info!("Jarvis STT core initializing");

    let config = config::AppConfig::load();

    let state = AppStateMachine::new(config);
    *APP.lock().unwrap_or_else(|p| p.into_inner()) = Some(state);

    tracing::info!("Jarvis STT core initialized");

    // Resolve model path + engine params once for the inference worker.
    {
        let model_dir = with_app(|app| app.config.model.directory.clone());
        let dir = resolve_model_dir(&model_dir);
        let filename = with_app(|app| app.config.model.filename.clone());
        let path = std::path::PathBuf::from(&dir).join(&filename);
        *MODEL_PATH.lock().unwrap_or_else(|p| p.into_inner()) = Some(path);

        let threads = with_app(|app| app.config.inference.n_threads);
        N_THREADS.store(threads.max(1) as u64, Ordering::SeqCst);

        let rate = with_app(|app| app.config.audio.sample_rate);
        SAMPLE_RATE.store(rate as u64, Ordering::SeqCst);

        let preview = with_app(|app| app.config.features.live_preview);
        LIVE_PREVIEW.store(preview, Ordering::SeqCst);
    }

    // Dedicated inference thread — owns the Whisper engine for its lifetime.
    let (tx, rx) = mpsc::channel::<InferenceJob>();
    INFERENCE_TX.set(tx).ok();
    thread::spawn(move || inference_worker(rx));
    retry_model_setup();
    true
}

fn get_model_path() -> String {
    MODEL_PATH.lock().unwrap_or_else(|p| p.into_inner())
        .as_ref().map(|p| p.to_string_lossy().into_owned()).unwrap_or_default()
}

/// Speech models ship inside the app and are decoded by external runtimes,
/// so there is nothing to download or verify. Report the core as ready.
fn retry_model_setup() -> bool {
    if !with_app(|app| matches!(app.phase, SessionPhase::Idle | SessionPhase::Preparing
        | SessionPhase::Ready | SessionPhase::Error)) { return false; }
    with_app(|app| {
        app.model_state = ModelState::Ready;
        app.error_message = None;
        if matches!(app.phase, SessionPhase::Idle | SessionPhase::Preparing | SessionPhase::Error) {
            app.phase = SessionPhase::Ready;
        }
    });
    notify_state();
    true
}

fn is_initialized() -> bool {
    INITIALIZED.load(Ordering::SeqCst)
}

/// Long-lived inference thread. Owns the engine (thread-local) so the model
/// stays resident between transcriptions, and unloads on request.
fn inference_worker(rx: mpsc::Receiver<InferenceJob>) {
    thread_local! {
        static ENGINE: RefCell<Option<inference::engine::InferenceEngine>> = const { RefCell::new(None) };
    }

    tracing::info!("Inference worker started");

    // Session-scoped state: stitched transcript + last text for dedupe.
    let mut session_text = String::new();
    let mut last_tail: Option<String> = None;
    let mut alternative_session = None;
    let mut ahead: Option<(std::ops::Range<usize>, String)> = None;

    while let Some(job) = next_inference_job(&rx) {
        match job {
            InferenceJob::ResetSession { session_id } => {
                if !SESSION_EPOCH.is_current(session_id) { continue; }
                tracing::info!("Reset session");
                session_text.clear();
                last_tail = None;
                alternative_session = None;
                ahead = None;
            }
            InferenceJob::PrepareWhisper { session_id } => {
                if is_model_loaded() || !with_app(|app| {
                    SESSION_EPOCH.is_current(session_id) && app.phase == SessionPhase::Recording
                        && app.model_state == ModelState::Ready
                }) { continue; }
                // The recording stays active while the model loads. A failed
                // speculative load is retried normally when there is audio to decode.
                let result = ENGINE.with(|cell| load_whisper(&mut cell.borrow_mut()));
                if let Err(error) = result { tracing::warn!(%error, "Whisper preload failed"); }
            }
            InferenceJob::PrepareAlternative { session_id, decoder } => {
                if !SESSION_EPOCH.is_current(session_id) { continue; }
                match decoder.start() {
                    Ok(session) => alternative_session = Some(session),
                    Err(error) => tracing::warn!(%error, "Could not preload speech model"),
                }
            }
            InferenceJob::TranscribeAhead { samples, session_id, decoder, window } => {
                if !SESSION_EPOCH.is_current(session_id) { continue; }
                ahead = match decode_alternative(&decoder, &mut alternative_session, samples, session_id) {
                    Ok(text) => {
                        let mut preview = session_text.clone();
                        let mut tail = last_tail.clone().filter(|_| window.start < DECODED_CHUNK_END.load(Ordering::SeqCst) as usize);
                        append_alternative(&mut preview, &mut tail, &text);
                        publish_alternative_partial(&preview, session_id);
                        Some((window, text))
                    }
                    Err(error) => {
                        // Nothing depends on this result. The recording is decoded normally.
                        tracing::warn!(%error, "Decoding ahead failed");
                        alternative_session = None;
                        None
                    }
                };
                with_app(|_| if SESSION_EPOCH.is_current(session_id) { AHEAD_PENDING.store(false, Ordering::SeqCst); });
            }
            InferenceJob::TranscribeAlternative { samples, session_id, decoder, window } => {
                if !SESSION_EPOCH.is_current(session_id) { continue; }
                if let Some(window) = window {
                    if window.start >= DECODED_CHUNK_END.load(Ordering::SeqCst) as usize { last_tail = None; }
                    if !CHUNK_FAILED.load(Ordering::SeqCst) {
                        let result = match take_ahead(&mut ahead, &window, &samples, window.start) {
                            Some(text) => Ok(text),
                            None => decode_alternative(&decoder, &mut alternative_session, samples, session_id),
                        };
                        match result {
                            Ok(text) => {
                                append_alternative(&mut session_text, &mut last_tail, &text);
                                publish_alternative_partial(&session_text, session_id);
                            }
                            Err(error) => {
                                tracing::warn!(%error, "Alternative speech chunk failed");
                                alternative_session = None;
                                if SESSION_EPOCH.is_current(session_id) { CHUNK_FAILED.store(true, Ordering::SeqCst); }
                            }
                        }
                    }
                    with_app(|_| {
                        if SESSION_EPOCH.is_current(session_id) {
                            DECODED_CHUNK_END.store(window.end as u64, Ordering::SeqCst);
                        }
                    });
                    continue;
                }

                let mut cursor = LAST_CHUNK_END.load(Ordering::SeqCst) as usize;
                if CHUNK_FAILED.load(Ordering::SeqCst) {
                    session_text.clear();
                    last_tail = None;
                    cursor = 0;
                }
                let result = (|| {
                    while let Some(range) = alternative::range(cursor, samples.len()) {
                        let fresh_start = std::mem::replace(&mut cursor, range.end);
                        if let Some(text) = take_ahead(&mut ahead, &range, &samples[..range.end], 0) {
                            append_alternative(&mut session_text, &mut last_tail, &text);
                            continue;
                        }
                        // If a completed partial already covers this overlap,
                        // the final quiet tail must not re-decode old words.
                        if range.start > 0 && inference::speech_filter::quiet_since(&samples[..range.end], fresh_start) {
                            last_tail = None;
                            continue;
                        }
                        if inference::speech_filter::speech_window(&samples[range.clone()]).is_none() {
                            last_tail = None;
                            continue;
                        }
                        let text = decode_alternative(&decoder, &mut alternative_session, samples[range].to_vec(), session_id)?;
                        append_alternative(&mut session_text, &mut last_tail, &text);
                    }
                    Ok::<_, anyhow::Error>(std::mem::take(&mut session_text))
                })();
                alternative_session = None;
                last_tail = None;
                ahead = None;
                if !SESSION_EPOCH.is_current(session_id) { continue; }
                match result {
                    Ok(text) if !text.is_empty() => {
                        let publish = with_app(|app| {
                            if !SESSION_EPOCH.is_current(session_id) { return false; }
                            app.note_activity();
                            app.set_transcript(text.clone());
                            true
                        });
                        if publish {
                            ffi::on_transcript_ready(text, session_id);
                            notify_state_for(session_id);
                        }
                    }
                    Ok(_) => capture_failed(session_id, "No speech detected".into()),
                    Err(error) => capture_failed(session_id, format!("{error}. Check the selected speech model in Setup.")),
                }
            }
            InferenceJob::TranscribeChunk { samples, window, session_id } => {
                if !SESSION_EPOCH.is_current(session_id) { continue; }
                let is_final = window.is_none();
                if let Some(range) = &window {
                    if range.start >= DECODED_CHUNK_END.load(Ordering::SeqCst) as usize { last_tail = None; }
                }
                let samples = if is_final {
                    let failed = CHUNK_FAILED.load(Ordering::SeqCst);
                    let chunks = CHUNKS_SENT.load(Ordering::SeqCst);
                    let overlap = with_app(|app| app.config.audio.chunk_overlap_seconds as usize * 16000);
                    let start_at = final_chunk_start(samples.len(), failed, chunks,
                        LAST_CHUNK_END.load(Ordering::SeqCst) as usize, overlap);
                    if failed || chunks == 0 {
                        session_text.clear();
                        last_tail = None;
                    }
                    let covered = LAST_CHUNK_END.load(Ordering::SeqCst) as usize;
                    if start_at == 0 { samples }
                    else if !inference::speech_filter::has_voiced_frames(&samples[covered.min(samples.len())..]) {
                        Vec::new()
                    } else { samples[start_at..].to_vec() }
                } else { samples };
                let start = Instant::now();
                tracing::info!(samples = samples.len(), is_final, "Chunk job received");

                let result = ENGINE.with(|cell| {
                    let mut cell = cell.borrow_mut();
                    let needs_load = !is_model_loaded();
                    if needs_load {
                        with_app(|app| app.model_state = ModelState::Loading);
                        notify_state();
                    }
                    load_whisper(&mut cell)?;
                    if needs_load {
                        with_app(|app| app.model_state = ModelState::Ready);
                        notify_state();
                    }
                    let engine = cell.as_mut().expect("loaded Whisper engine");
                    engine.transcribe_chunk(&samples)
                });

                tracing::info!(elapsed_ms = start.elapsed().as_millis(), "Chunk job done");

                if !SESSION_EPOCH.is_current(session_id) { continue; }
                let failure = result.as_ref().err().map(|e| format!("{e:#}"));
                match result {
                    Ok(Some(new_text)) => {
                        // Stitch with dedupe: strip any duplicated tail/head.
                        let merged = dedupe_merge(last_tail.as_deref(), &new_text);
                        tracing::debug!(tail = ?last_tail, next = %new_text, merged = %merged, "dedupe");
                        stitch(&mut session_text, &merged);
                        // Keep a longer tail (≈12 words ≈ 4s) so the 2s overlap
                        // (≈6-9 words) is always fully covered by the dedupe.
                        last_tail = Some(last_words(&new_text, 12));

                        // Live preview: push the growing transcript to UI
                        // (only for non-final chunks; final goes via on_transcript_ready).
                        // Command mode shows these as live finals candidates;
                        // pill mode shows them as the preview bubble.
                        if !is_final && wants_partials() {
                            let preview = session_text.trim().to_string();
                            let publish = with_app(|app| {
                                if SESSION_EPOCH.is_current(session_id) && app.phase == SessionPhase::Recording {
                                    app.transcript = Some(preview.clone());
                                    true
                                } else { false }
                            });
                            if publish { ffi::on_partial_transcript(preview, session_id); }
                        }
                    }
                    Ok(None) => {
                        // No new text this chunk (silence) — fine.
                    }
                    Err(e) => {
                        tracing::error!(?e, "Chunk transcription failed");
                        CHUNK_FAILED.store(true, Ordering::SeqCst);
                    }
                }

                if let Some(window) = window {
                    with_app(|_| {
                        if SESSION_EPOCH.is_current(session_id) {
                            DECODED_CHUNK_END.store(window.end as u64, Ordering::SeqCst);
                        }
                    });
                }

                if is_final {
                    let final_text = session_text.trim().to_string();
                    tracing::info!(chars = final_text.len(), "Finalizing transcript");

                    with_app(|app| {
                        if !SESSION_EPOCH.is_current(session_id) { return; }
                        app.note_activity();
                        CHUNKS_SENT.store(0, Ordering::SeqCst);
                        CHUNK_FAILED.store(false, Ordering::SeqCst);
                        app.model_state = ModelState::Ready;
                        if let Some(detail) = failure {
                            let message = format!("Speech processing failed: {detail}. Retry, or check the model in Setup.");
                            if !is_model_loaded() { app.model_state = ModelState::Error; }
                            app.set_error(message.clone());
                            ffi::on_error(message, session_id);
                        } else if final_text.is_empty() {
                            app.set_error("No speech detected".into());
                            ffi::on_error("No speech detected".into(), session_id);
                        } else {
                            app.set_transcript(final_text.clone());
                            ffi::on_transcript_ready(final_text, session_id);
                        }
                    });
                    notify_state_for(session_id);

                    // Reset session state for the next dictation.
                    session_text.clear();
                    last_tail = None;
                }
            }
            InferenceJob::IdlePolicyChanged => {}
            InferenceJob::Unload { memory_pressure } => {
                // Recheck when the queued job actually runs: a download or
                // recording may have started after the watchdog scheduled it.
                if !with_app(|app| {
                    let due = if memory_pressure {
                        app.can_idle_unload() && app.last_activity.elapsed() >= Duration::from_secs(15)
                    } else {
                        app.model_idle_wait() == Some(Duration::ZERO)
                    };
                    if !is_model_loaded() || !due { return false; }
                    app.model_state = ModelState::Unloading;
                    true
                }) { continue; }
                tracing::info!("Unload job received — freeing model RAM");
                // Honest state first so Swift can show "Reloading…" instead
                // of a stale Ready while RAM is actually free.
                notify_state();
                ENGINE.with(|cell| {
                    if let Some(engine) = cell.borrow_mut().as_mut() {
                        engine.unload();
                    }
                });
                release_free_pages();
                MODEL_RESIDENT.store(false, Ordering::SeqCst);
                // Honest post-unload state: the model FILE is usually still
                // on disk (is_installed) — only the RAM context is gone, and
                // the next TranscribeChunk reloads transparently. Reporting
                // NotInstalled here lied to Swift (looked like "no model,
                // must download") and wedged start_recording. Report
                // Ready-with-session-Idle when the file exists; NotInstalled
                // only when it is truly gone.
                let still_installed = std::path::Path::new(&get_model_path()).is_file();
                with_app(|app| {
                    if still_installed {
                        app.model_state = ModelState::Ready;
                    } else {
                        app.model_state = ModelState::NotInstalled;
                    }
                });
                notify_state();
            }
        }
    }

    tracing::info!("Inference worker exiting");
}

fn decode_alternative(decoder: &alternative::Decoder, session: &mut Option<alternative::Session>,
                      samples: Vec<f32>, session_id: u64) -> anyhow::Result<String> {
    if !SESSION_EPOCH.is_current(session_id) { anyhow::bail!("Speech recognition cancelled"); }
    if session.is_none() { *session = Some(decoder.start()?); }
    session.as_mut().unwrap().transcribe(samples, || SESSION_EPOCH.is_current(session_id))
}

/// The text decoded ahead for `window`, if the rest of the window stayed quiet.
/// `samples` starts at `offset` in the recording and ends where the window does.
fn take_ahead(ahead: &mut Option<(std::ops::Range<usize>, String)>, window: &std::ops::Range<usize>,
              samples: &[f32], offset: usize) -> Option<String> {
    let (decoded, text) = ahead.take()?;
    (decoded.start == window.start && decoded.end <= window.end && !text.is_empty()
        && inference::speech_filter::quiet_since(samples, decoded.end - offset)).then_some(text)
}

fn append_alternative(transcript: &mut String, tail: &mut Option<String>, text: &str) {
    if text.is_empty() {
        *tail = None;
        return;
    }
    let merged = dedupe_merge(tail.as_deref(), text);
    // Exact two-word overlap can include function words at this fixed audio seam.
    // Allow it only at the very start of the new window.
    let overlap = if merged == text {
        let previous = tail.as_deref().map(|tail| last_words(tail, 2));
        let mut head = text.split_whitespace();
        let matched = head.by_ref().take(2).collect::<Vec<_>>();
        previous.filter(|previous| matched.len() == 2 && previous.split_whitespace().count() == 2
            && previous.split_whitespace().zip(matched).all(|(a, b)| {
                let a = norm_word(a);
                !a.is_empty() && a == norm_word(b)
            })).map(|_| head.collect::<Vec<_>>().join(" "))
    } else { None };
    stitch(transcript, overlap.as_deref().unwrap_or(&merged));
    *tail = Some(last_words(transcript, 12));
}

fn publish_alternative_partial(text: &str, session_id: u64) {
    if text.is_empty() || !wants_partials() { return; }
    let publish = with_app(|app| {
        if !SESSION_EPOCH.is_current(session_id) || app.phase != SessionPhase::Recording { return false; }
        app.transcript = Some(text.to_owned());
        true
    });
    if publish { ffi::on_partial_transcript(text.to_owned(), session_id); }
}

fn final_chunk_start(length: usize, failed: bool, chunks: u64, last_end: usize, overlap: usize) -> usize {
    if failed || chunks == 0 { 0 } else { last_end.saturating_sub(overlap).min(length) }
}

fn stitch(session: &mut String, addition: &str) {
    if addition.is_empty() {
        return;
    }
    let addition = addition.trim();
    if addition.is_empty() {
        return;
    }
    if !session.is_empty() && !session.ends_with(' ') && !session.ends_with('\n') {
        session.push(' ');
    }
    session.push_str(addition);
}

fn norm_word(word: &str) -> String {
    let lower = word.to_ascii_lowercase();
    let trimmed = lower.trim_matches(|c: char| !c.is_alphanumeric());
    trimmed.to_string()
}

fn is_stopword(norm: &str) -> bool {
    matches!(
        norm,
        "the"
            | "a"
            | "an"
            | "and"
            | "or"
            | "so"
            | "but"
            | "of"
            | "to"
            | "in"
            | "on"
            | "is"
            | "it"
            | "we"
            | "you"
            | "for"
            | "as"
            | "at"
            | "be"
            | "are"
            | "was"
            | "by"
            | "with"
            | "that"
            | "this"
            | "from"
            | "have"
            | "has"
            | "had"
            | "will"
            | "would"
            | "can"
            | "do"
            | "does"
            | "did"
            | "not"
            | "no"
            | "if"
            | "then"
            | "okay"
            | "ok"
    )
}

/// Strips any duplicated tail of `prev` from the head of `next` (overlap dedupe).
///
/// The overlap window is ~2s of audio (~6-9 words), but whisper may
/// transcribe slightly more or fewer words of that overlap, and may insert
/// a leading filler word. So we search for the previous tail ANYWHERE in the
/// first few words of `next`, not just as an exact `starts_with` prefix.
fn dedupe_merge(prev_tail: Option<&str>, next: &str) -> String {
    let Some(tail) = prev_tail else {
        return next.trim().to_string();
    };
    let tail = tail.trim();
    let next = next.trim();
    if tail.is_empty() || next.is_empty() {
        return next.to_string();
    }

    let tail_words: Vec<&str> = tail.split_whitespace().collect();
    let next_words: Vec<&str> = next.split_whitespace().collect();
    if tail_words.is_empty() || next_words.is_empty() {
        return next.to_string();
    }

    let tail_norm: Vec<String> = tail_words.iter().map(|w| norm_word(w)).collect();
    let next_norm: Vec<String> = next_words.iter().map(|w| norm_word(w)).collect();

    // Exact prefix (normalized) — the common case with punctuation/case tolerance.
    // Check word-boundary: normalized tail words must equal the first N normalized next words.
    let tail_norm_filtered: Vec<&str> =
        tail_norm.iter().map(|s| s.as_str()).filter(|s| !s.is_empty()).collect();
    // Standalone punctuation may occur on only one side of the overlap.
    let mut head = next_norm.iter().enumerate().filter(|(_, word)| !word.is_empty());
    for (matched, word) in tail_norm_filtered.iter().enumerate() {
        let Some((index, next_word)) = head.next() else { break; };
        if next_word.as_str() != *word { break; }
        if matched + 1 == tail_norm_filtered.len() {
            return next_words[index + 1..].join(" ");
        }
    }

    let head_limit = next_words.len().min(12);

    // Search longest suffix of tail matching head of next at any small offset.
    // Normalized comparison; output slicing uses original words.
    for take in (1..=tail_words.len().min(12)).rev() {
        // Policy: require meaningful overlap length
        if take >= 3 {
            // ok
        } else if take == 2 {
            let a = tail_norm[tail_norm.len() - 2].as_str();
            let b = tail_norm[tail_norm.len() - 1].as_str();
            if a.is_empty() || b.is_empty() || is_stopword(a) || is_stopword(b) {
                continue;
            }
            if a.len() < 3 || b.len() < 3 {
                continue;
            }
        } else {
            // take == 1
            let w = tail_norm[tail_norm.len() - 1].as_str();
            if w.len() < 3 || is_stopword(w) {
                continue;
            }
            // Only at the start of the new text; a long word may follow one filler.
        }

        let suffix_norm = &tail_norm[tail_norm.len() - take..];

        for start in 0..head_limit {
            if start + take > next_words.len() {
                break;
            }
            if take == 1 && start > usize::from(suffix_norm[0].len() >= 6) {
                break;
            }
            // Never discard a new verb or negation before a repeated word.
            if start > 3 || start > 0 && !matches!(next_norm[start - 1].as_str(),
                "" | "um" | "uh" | "er" | "erm" | "ah" | "so" | "ok" | "okay") {
                break;
            }
            let window_norm = &next_norm[start..start + take];
            let matches = window_norm.iter().zip(suffix_norm.iter()).all(|(a, b)| {
                if a.is_empty() || b.is_empty() {
                    return false;
                }
                a == b
            });
            if matches {
                return next_words[start + take..].join(" ");
            }
        }
    }

    // The overlap may start inside a word: "everyone before the weekend" comes back as "one before the weekend".
    for take in (3..=tail_words.len().min(next_words.len()).min(12)).rev() {
        let suffix = &tail_norm[tail_norm.len() - take..];
        let (cut, whole) = (&next_norm[0], &suffix[0]);
        if cut.len() >= 2 && whole.len() > cut.len() && whole.ends_with(cut.as_str()) && next_norm[1..take] == suffix[1..] {
            return next_words[take..].join(" ");
        }
    }

    // No overlap detected — keep both (duplication is safer than data loss).
    next.to_string()
}

/// Returns the last `n` words of `text`.
fn last_words(text: &str, n: usize) -> String {
    let words: Vec<&str> = text.split_whitespace().collect();
    let start = words.len().saturating_sub(n);
    words[start..].join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::audio::AudioCapture;

    fn speech_like(len: usize) -> Vec<f32> {
        // Alternating voiced-strength frames: RMS ~0.02, all frames hot.
        (0..len).map(|i| if i % 2 == 0 { 0.03 } else { -0.03 }).collect()
    }

    #[test]
    fn delayed_chunk_failure_retries_the_complete_audio_including_beginning() {
        let length = 16000 * 900;
        assert_eq!(final_chunk_start(length, false, 149, 16000 * 894, 16000), 16000 * 893);
        assert_eq!(final_chunk_start(length, true, 149, 16000 * 894, 16000), 0);
        assert_eq!(final_chunk_start(length, false, 0, 0, 16000), 0);
    }

    #[test]
    fn silence_gate_helpers_silence_is_zero() {
        let silence = vec![0.0f32; 16000];
        assert!(AudioCapture::rms(&silence) < SILENCE_RMS_FLOOR);
        assert!(AudioCapture::voiced_fraction(&silence, SILENCE_RMS_FLOOR) < SILENCE_VOICED_MIN);
    }

    #[test]
    fn silence_gate_helpers_speech_passes() {
        let speech = speech_like(16000);
        assert!(AudioCapture::rms(&speech) >= SILENCE_RMS_FLOOR);
        assert!(AudioCapture::voiced_fraction(&speech, SILENCE_RMS_FLOOR) >= SILENCE_VOICED_MIN);
    }

    #[test]
    fn silence_gate_helpers_short_blip_fails_length() {
        // Loud but only 0.25 s — below MIN_SPEECH_SAMPLES.
        let blip = speech_like(4000);
        assert!(blip.len() < MIN_SPEECH_SAMPLES);
    }

    #[test]
    fn silence_gate_helpers_single_loud_tick_not_voiced() {
        // One loud frame in a second of silence: RMS may pass, voiced must not.
        let mut v = vec![0.0f32; 16000];
        for i in 0..320 {
            v[i] = 0.5;
        }
        assert!(AudioCapture::voiced_fraction(&v, SILENCE_RMS_FLOOR) < SILENCE_VOICED_MIN);
    }

    #[test]
    fn dedupe_exact_prefix() {
        let tail = "timeline and key";
        let next = "timeline and key milestones we need to hit";
        assert_eq!(dedupe_merge(Some(tail), next), "milestones we need to hit");
    }

    #[test]
    fn overlap_counts_words_in_the_new_chunk_when_punctuation_changes() {
        assert_eq!(dedupe_merge(Some("open — settings"), "Open settings now"), "now");
        assert_eq!(dedupe_merge(Some("open settings"), "Open — settings now"), "now");
    }

    #[test]
    fn overlap_does_not_treat_a_new_verb_or_negation_as_filler() {
        assert_eq!(dedupe_merge(Some("open Spotify"), "close Spotify"), "close Spotify");
        assert_eq!(dedupe_merge(Some("send the message"), "do not send the message"), "do not send the message");
    }

    #[test]
    fn a_short_word_at_the_cut_is_written_once() {
        assert_eq!(dedupe_merge(Some("We need milk."), "Milk and bread."), "and bread.");
        assert_eq!(dedupe_merge(Some("We need milk."), "So milk and bread."), "So milk and bread.");
        assert_eq!(dedupe_merge(Some("the one on the"), "The left side"), "The left side");
    }

    #[test]
    fn an_overlap_that_starts_inside_a_word_is_written_once() {
        assert_eq!(dedupe_merge(Some("the build with everyone before the weekend."), "one before the weekend. Thanks."), "Thanks.");
        assert_eq!(dedupe_merge(Some("we asked everyone before"), "one before lunch"), "one before lunch");
        assert_eq!(dedupe_merge(Some("we met before the weekend"), "one before the weekend"), "one before the weekend");
    }

    #[test]
    fn dedupe_long_overlap_more_than_3_words() {
        // Overlap is ~2s ≈ 6-9 words; the tail now keeps 12 words so the
        // full overlap must be stripped, not just the last 3.
        let tail = "the new project timeline and key milestones";
        let next = "timeline and key milestones we need to hit by the end of the week";
        assert_eq!(dedupe_merge(Some(tail), next), "we need to hit by the end of the week");
    }

    #[test]
    fn dedupe_with_leading_filler() {
        // whisper may re-segment and start the overlap with a filler word.
        let tail = "we have six weeks to deliver";
        let next = "so we have six weeks to deliver something tangible";
        assert_eq!(dedupe_merge(Some(tail), next), "something tangible");
    }

    #[test]
    fn dedupe_no_overlap_keeps_both() {
        let tail = "completely different sentence";
        let next = "something entirely new";
        assert_eq!(dedupe_merge(Some(tail), next), "something entirely new");
    }

    #[test]
    fn dedupe_filler_then_overlap_at_head() {
        // Filler word, then the overlap appears at the very start.
        let tail = "now we will discuss the action items";
        let next = "okay now we will discuss the action items each member needs";
        assert_eq!(dedupe_merge(Some(tail), next), "each member needs");
    }

    #[test]
    fn dedupe_common_word_inside_head_not_false_positive() {
        // "and" appears mid-head but NOT as a 3+ word overlap — must not cut.
        let tail = "we need to deliver the prototype";
        let next = "the design and engineering teams are aligned";
        assert_eq!(dedupe_merge(Some(tail), next), "the design and engineering teams are aligned");
    }

    #[test]
    fn alternative_overlap_deduplicates_function_words_only_at_a_shared_boundary() {
        let mut text = "We checked again because the".to_string();
        let mut tail = Some(text.clone());
        append_alternative(&mut text, &mut tail, "Because the measurements changed.");
        assert_eq!(text, "We checked again because the measurements changed.");
        append_alternative(&mut text, &mut tail, "");
        append_alternative(&mut text, &mut tail, "Measurements changed in the afternoon.");
        assert!(text.ends_with("measurements changed. Measurements changed in the afternoon."));
    }

    #[test]
    fn text_decoded_ahead_is_used_only_when_nothing_was_said_after_it() {
        let speech = |len| speech_like(len).iter().map(|s| s * 3.0).collect::<Vec<_>>();
        let quiet = |len| speech_like(len).iter().map(|s| s * 0.2).collect::<Vec<_>>();
        let stopped = [speech(32_000), quiet(16_000)].concat();
        let ready = |window| Some((window, "open Safari".to_string()));
        assert_eq!(take_ahead(&mut ready(0..34_000), &(0..48_000), &stopped, 0).as_deref(), Some("open Safari"));
        // The same audio as a later window of a longer recording.
        assert_eq!(take_ahead(&mut ready(50_000..84_000), &(50_000..98_000), &stopped, 50_000).as_deref(), Some("open Safari"));
        let resumed = [stopped.clone(), speech(8000)].concat();
        assert_eq!(take_ahead(&mut ready(0..34_000), &(0..56_000), &resumed, 0), None);
        assert_eq!(take_ahead(&mut ready(0..34_000), &(16_000..48_000), &stopped, 0), None, "another window");
        assert_eq!(take_ahead(&mut Some((0..34_000, String::new())), &(0..48_000), &stopped, 0), None);
        let mut once = ready(0..34_000);
        take_ahead(&mut once, &(0..48_000), &stopped, 0);
        assert!(once.is_none());
    }

    #[test]
    fn last_words_keeps_n() {
        assert_eq!(last_words("a b c d e", 3), "c d e");
        assert_eq!(last_words("a b", 3), "a b");
    }

    #[test]
    fn stitch_inserts_space() {
        let mut s = String::from("currently");
        stitch(&mut s, "we have being like the UI should look");
        assert_eq!(s, "currently we have being like the UI should look");
        assert!(!s.contains("currentlywe"));
    }

    #[test]
    fn stitch_paragraph_spacing_regression() {
        let mut s = String::new();
        stitch(&mut s, "the rust core remains the");
        stitch(&mut s, "the rust code remain the same");
        assert_eq!(s, "the rust core remains the the rust code remain the same");
        assert!(!s.contains("corethe"));
        let mut s2 = String::new();
        stitch(&mut s2, "currently");
        stitch(&mut s2, "we have being like the UI should look");
        assert_eq!(s2, "currently we have being like the UI should look");
        assert!(!s2.contains("currentlywe"));
        let mut s3 = String::new();
        stitch(&mut s3, "rushed core");
        stitch(&mut s3, "the rust code remain");
        assert_eq!(s3, "rushed core the rust code remain");
        assert!(!s3.contains("corethe"));
    }

    #[test]
    fn stitch_trim_and_empty() {
        let mut s = String::from("hello");
        stitch(&mut s, "   ");
        assert_eq!(s, "hello");
        stitch(&mut s, " world ");
        assert_eq!(s, "hello world");
    }

    /// Hardware smoke test (ignored by default — needs mic + model):
    /// `cargo test -- --ignored mic_capture_smoke`
    /// Proves cpal capture + phase machine on the real machine.
    #[test]
    #[ignore]
    fn mic_capture_smoke() {
        assert!(initialize_core());
        // Wait for the background model check (file exists → Ready fast).
        for _ in 0..50 {
            if matches!(get_app_phase(), ffi::AppPhase::Ready) {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(200));
        }
        assert!(matches!(get_app_phase(), ffi::AppPhase::Ready));
        assert!(start_recording());
        assert!(matches!(get_app_phase(), ffi::AppPhase::Recording));
        std::thread::sleep(std::time::Duration::from_secs(2));
        // Level is ambient; just assert the plumbing answers.
        let _ = get_audio_level();
        stop_recording();
        assert!(matches!(get_app_phase(), ffi::AppPhase::Processing));
    }
}

/// One ordered decode in flight. The cursor advances by fresh audio and never
/// depends on timer drift, so overlap and final-tail ownership are exact.
fn chunker_thread(stop: mpsc::Receiver<()>, whisper_chunk: u64, whisper_overlap: u64,
    session_id: u64, decoder: Option<alternative::Decoder>) {
    let rate = SAMPLE_RATE.load(Ordering::SeqCst) as usize;
    let (ceiling, overlap) = if decoder.is_some() {
        (alternative::CHUNK, alternative::OVERLAP)
    } else {
        (whisper_chunk.min(4) as usize * rate, whisper_overlap as usize * rate)
    };
    #[cfg(test)]
    let ceiling = if decoder.is_some() && std::env::var_os("JARVIS_BENCH_FOUR_SECOND_CAP").is_some() {
        ceiling.min(4 * rate)
    } else { ceiling };
    if ceiling == 0 { return; }

    // Parakeet decodes fast enough to keep whole sentences together. Cutting at every breath cost it words.
    let enough = if decoder.is_some() { 10 * rate } else { 28_800 };
    let mut cursor = 0;
    let mut detector = inference::speech_filter::ChunkBoundary::default();
    let mut pause = inference::speech_filter::PauseDetector::default();
    while let Err(mpsc::RecvTimeoutError::Timeout) = stop.recv_timeout(Duration::from_millis(50)) {
        if !SESSION_EPOCH.is_current(session_id) || CHUNK_FAILED.load(Ordering::SeqCst) { return; }
        if DECODED_CHUNK_END.load(Ordering::SeqCst) < LAST_CHUNK_END.load(Ordering::SeqCst)
            || AHEAD_PENDING.load(Ordering::SeqCst) { continue; }
        let Some(end) = audio::read_active(|samples| detector.scan(samples, cursor, enough, ceiling)).flatten()
        else {
            if let Some(decoder) = decoder.as_ref() { decode_ahead(&mut pause, cursor, session_id, decoder); }
            continue;
        };
        let fresh_count = end - cursor;
        let window = cursor.saturating_sub(overlap)..end;
        let Some(samples) = audio::window_active(window.clone()) else { return; };
        cursor = end;
        if !inference::speech_filter::has_voiced_frames(&samples[window.len() - fresh_count..]) {
            continue;
        }
        with_app(|app| {
            if !SESSION_EPOCH.is_current(session_id) || app.phase != SessionPhase::Recording { return; }
            if let Some(tx) = INFERENCE_TX.get() {
                let job = match decoder.as_ref() {
                    Some(decoder) => InferenceJob::TranscribeAlternative { samples, session_id,
                        decoder: decoder.clone(), window: Some(window) },
                    None => InferenceJob::TranscribeChunk { samples, session_id, window: Some(window) },
                };
                if tx.send(job).is_ok() {
                    LAST_CHUNK_END.store(end as u64, Ordering::SeqCst);
                    CHUNKS_SENT.fetch_add(1, Ordering::SeqCst);
                }
            }
        });
    }
}

/// Decodes the uncommitted audio when the speaker pauses. If they stop there, the text is ready.
fn decode_ahead(pause: &mut inference::speech_filter::PauseDetector, cursor: usize, session_id: u64,
                decoder: &alternative::Decoder) {
    let Some(end) = audio::read_active(|samples| pause.scan(samples, cursor)).flatten() else { return; };
    let window = cursor.saturating_sub(alternative::OVERLAP)..end;
    let Some(samples) = audio::window_active(window.clone()) else { return; };
    if inference::speech_filter::speech_window(&samples).is_none() { return; }
    with_app(|app| {
        if !SESSION_EPOCH.is_current(session_id) || app.phase != SessionPhase::Recording { return; }
        let job = InferenceJob::TranscribeAhead { samples, session_id, decoder: decoder.clone(), window };
        if INFERENCE_TX.get().is_some_and(|tx| tx.send(job).is_ok()) { AHEAD_PENDING.store(true, Ordering::SeqCst); }
    });
}

fn next_inference_job(rx: &mpsc::Receiver<InferenceJob>) -> Option<InferenceJob> {
    let wait = if is_model_loaded() { with_app(|app| app.model_idle_wait()) } else { None };
    match wait {
        Some(wait) => match rx.recv_timeout(wait) {
            Ok(job) => Some(job),
            Err(mpsc::RecvTimeoutError::Timeout) => Some(InferenceJob::Unload { memory_pressure: false }),
            Err(mpsc::RecvTimeoutError::Disconnected) => None,
        },
        None => rx.recv().ok(),
    }
}

fn load_whisper(slot: &mut Option<inference::engine::InferenceEngine>) -> anyhow::Result<()> {
    let engine = slot.get_or_insert_with(|| {
        let path = MODEL_PATH.lock().unwrap_or_else(|p| p.into_inner()).clone();
        inference::engine::InferenceEngine::new(path.unwrap_or_default(), N_THREADS.load(Ordering::SeqCst) as i32)
    });
    engine.load()?;
    MODEL_RESIDENT.store(true, Ordering::SeqCst);
    Ok(())
}

fn wake_idle_policy() {
    if let Some(tx) = INFERENCE_TX.get() {
        let _ = tx.send(InferenceJob::IdlePolicyChanged);
    }
}

fn get_model_idle_timeout() -> u64 {
    with_app(|app| app.config.model.idle_unload_seconds)
}

fn set_model_idle_timeout(seconds: u64) {
    with_app(|app| app.config.model.idle_unload_seconds = config::clamp_idle_seconds(seconds));
    wake_idle_policy();
}

fn start_recording() -> bool { begin_capture(None) }

fn start_alternative_recording(model: String, executable: String, directory: String) -> bool {
    begin_capture(Some(alternative::Decoder { model, executable: executable.into(), directory: directory.into() }))
}

fn alternative_for(session_id: u64) -> Option<alternative::Decoder> {
    ALTERNATIVE.lock().unwrap_or_else(|p| p.into_inner()).as_ref()
        .filter(|(generation, _)| *generation == session_id)
        .map(|(_, decoder)| decoder.clone())
}

fn begin_capture(decoder: Option<alternative::Decoder>) -> bool {
    let Some(session_id) = with_app(|app| {
        if decoder.is_some() && matches!(app.phase, SessionPhase::Idle | SessionPhase::Preparing | SessionPhase::Error) {
            app.phase = SessionPhase::Ready;
        }
        if let Err(e) = app.begin_recording() {
            let msg = format!("Failed to start recording: {}", e);
            app.set_error(msg.clone());
            notify_error(&msg);
            return None;
        }
        app.note_activity();
        let session_id = SESSION_EPOCH.advance();
        *ALTERNATIVE.lock().unwrap_or_else(|p| p.into_inner()) =
            decoder.map(|decoder| (session_id, decoder));
        ffi::on_state_changed(phase_to_ffi(app.phase), model_to_ffi(app.model_state), session_id);
        Some(session_id)
    }) else { return false; };
    let max_seconds = with_app(|app| app.config.audio.max_duration_seconds);

    SESSION_PARTIALS.store(false, Ordering::Relaxed);
    CAPTURE_READY.store(false, Ordering::SeqCst);
    CAPTURE_SAMPLES.store(0, Ordering::SeqCst);
    CAPTURE_LEVEL.store(0, Ordering::Relaxed);
    if let Some(tx) = INFERENCE_TX.get() {
        let _ = tx.send(InferenceJob::ResetSession { session_id });
    }
    CHUNKS_SENT.store(0, Ordering::SeqCst);
    CHUNK_FAILED.store(false, Ordering::SeqCst);
    LAST_CHUNK_END.store(0, Ordering::SeqCst);
    DECODED_CHUNK_END.store(0, Ordering::SeqCst);
    AHEAD_PENDING.store(false, Ordering::SeqCst);
    if capture_sender().send(CaptureJob::Start { session_id, seconds: max_seconds }).is_err() {
        capture_failed(session_id, "Audio capture worker is unavailable. Restart Jarvis.".into());
        return false;
    }
    true
}

fn set_recording_limit(seconds: u64) {
    with_app(|app| app.config.audio.max_duration_seconds = config::clamp_recording_seconds(seconds));
}
fn is_capture_ready() -> bool { CAPTURE_READY.load(Ordering::SeqCst) }
fn get_recorded_seconds() -> f64 { CAPTURE_SAMPLES.load(Ordering::Relaxed) as f64 / 16000.0 }

fn stop_recording() {
    let session_id = SESSION_EPOCH.current();
    if !transition_to_processing(session_id) { return; }
    stop_chunker();
    if capture_sender().send(CaptureJob::Stop { session_id }).is_err() {
        capture_failed(session_id, "Audio capture worker is unavailable. Restart Jarvis.".into());
    }
}

fn finish_captured_audio(samples: Vec<f32>, session_id: u64) {
    if !with_app(|app| {
        if !SESSION_EPOCH.is_current(session_id) { return false; }
        app.note_activity();
        CAPTURE_SAMPLES.store(samples.len() as u64, Ordering::Relaxed);
        app.recording_duration_ms = samples.len() as u64 * 1000 / 16000;
        true
    }) { return; }
    if samples.is_empty() {
        capture_failed(session_id, "No microphone audio was received. Check your input device and Retry.".into());
        return;
    }
    // Use the same acoustic evidence for short recordings and every chunk.
    // A long quiet tail must neither generate an outro nor reject real
    // speech solely because it occupies a small fraction of the recording.
    if CHUNKS_SENT.load(Ordering::SeqCst) == 0
        && inference::speech_filter::speech_window(&samples).is_none()
    {
        tracing::info!(samples = samples.len(), "Silence-gated stop — skipped inference");
        capture_failed(session_id, "No speech detected. Try again and check your microphone input level.".into());
        return;
    }

    notify_state();

    // Keep the full recording until the inference worker reaches this final
    // job. Earlier queued chunks can still fail AFTER the user presses Stop.
    // Only that worker can safely choose a tail or a full-buffer retry.
    if let Some(tx) = INFERENCE_TX.get() {
        let publish = with_app(|_| {
            if !SESSION_EPOCH.is_current(session_id) { return false; }
            let job = match alternative_for(session_id) {
                Some(decoder) => InferenceJob::TranscribeAlternative { samples, session_id, decoder, window: None },
                None => InferenceJob::TranscribeChunk { samples, window: None, session_id },
            };
            let _ = tx.send(job);
            true
        });
        if !publish { tracing::debug!(session_id, "Dropped cancelled final audio"); }
    } else {
        tracing::error!("Inference worker not initialized");
        with_app(|app| {
            app.set_error("Inference worker not initialized".into());
        });
        notify_state();
    }
}

/// Cancel an in-flight recording WITHOUT inference — drops the audio and
/// returns the core to Ready. Used when Swift abandons an utterance
/// (mic stop, mode toggle) and no transcript must ever arrive for it.
fn cancel_recording() {
    let session_id = with_app(|_| {
        *ALTERNATIVE.lock().unwrap_or_else(|p| p.into_inner()) = None;
        SESSION_EPOCH.advance()
    });
    // 1. Stop the chunker — no more mid-recording jobs after this point.
    if let Some(stop_tx) = chunker_stop_tx_take() {
        let _ = stop_tx.send(());
    }

    let _ = capture_sender().send(CaptureJob::Cancel);
    CAPTURE_READY.store(false, Ordering::SeqCst);
    CAPTURE_LEVEL.store(0, Ordering::Relaxed);

    // 3. Fresh session for the inference worker so already-queued chunks
    //    from the abandoned utterance can't stitch into the next one.
    CHUNKS_SENT.store(0, Ordering::SeqCst);
    CHUNK_FAILED.store(false, Ordering::SeqCst);
    LAST_CHUNK_END.store(0, Ordering::SeqCst);
    DECODED_CHUNK_END.store(0, Ordering::SeqCst);
    AHEAD_PENDING.store(false, Ordering::SeqCst);

    // 4. Back to Ready (works from Recording AND Processing/Error —
    //    dismiss() unconditionally transitions to Ready).
    //    Abandoning adds no activity and must recheck the previous deadline.
    with_app(|app| {
        app.dismiss();
        if matches!(app.model_state, ModelState::NotInstalled | ModelState::Downloading | ModelState::Verifying) {
            app.phase = SessionPhase::Preparing;
        }
    });
    if let Some(tx) = INFERENCE_TX.get() {
        let _ = tx.send(InferenceJob::ResetSession { session_id });
    }
    notify_state();
}

fn get_transcript() -> String {
    with_app(|app| app.transcript.clone().unwrap_or_default())
}

/// Takes the chunker stop-signal sender, recovering from a poisoned mutex
/// instead of aborting the app (panic = abort in this crate).
fn chunker_stop_tx_take() -> Option<mpsc::Sender<()>> {
    match CHUNKER_STOP_TX.lock() {
        Ok(mut guard) => guard.take(),
        Err(poisoned) => {
            tracing::error!("CHUNKER_STOP_TX mutex poisoned — recovering");
            poisoned.into_inner().take()
        }
    }
}

fn is_model_loaded() -> bool {
    MODEL_RESIDENT.load(Ordering::SeqCst)
}

/// Memory-pressure relief only. Never cancels a recording or inference; the
/// worker rechecks can_idle_unload before releasing its resident context.
fn release_idle_model() -> bool {
    if !INITIALIZED.load(Ordering::SeqCst) || !is_model_loaded() { return false; }
    if !with_app(|app| app.can_idle_unload() && app.last_activity.elapsed() >= Duration::from_secs(15)) {
        return false;
    }
    INFERENCE_TX.get().is_some_and(|tx| tx.send(InferenceJob::Unload { memory_pressure: true }).is_ok())
}

fn copy_to_clipboard() {
    let text = with_app(|app| app.transcript.clone());

    let text = match text {
        Some(t) => t,
        None => {
            notify_error("No transcript to copy");
            return;
        }
    };

    // Plain copy — no previous-clipboard save.
    // Restoring old content later would overwrite the transcript in
    // clipboard managers (pushing it to second position).
    match system::copy_to_clipboard(&text) {
        Ok(()) => {}
        Err(e) => {
            notify_error(&format!("Clipboard copy failed: {}", e));
        }
    }
}

fn paste_into_frontmost_app() {
    match system::paste_into_frontmost() {
        Ok(()) => {}
        Err(e) => {
            tracing::error!("Paste failed: {}", e);
            notify_error("Paste failed - check Accessibility permission");
        }
    }
}

/// Permission surface for ⌘⇧D insert-at-cursor.
fn has_accessibility_permission() -> bool {
    system::is_accessibility_trusted()
}

/// CoreGraphics event-posting preflight alone (second opinion, logged).
fn has_event_posting_permission() -> bool {
    system::can_post_events()
}

/// Safe prompting path (main thread): CGRequestPostEventAccess shows the
/// system prompt and registers the app in the Accessibility list. The old
/// AXIsProcessTrustedWithOptions variant is gone — it crashed.
fn request_event_posting_permission() -> bool {
    system::request_event_posting_access()
}

fn open_accessibility_pane() {
    if let Err(e) = system::open_accessibility_settings() {
        tracing::error!("Failed to open Accessibility settings: {}", e);
    }
}

/// Format → paste at the cursor, silently (no error card — the caller owns
/// UX via the returned bool and shows the Copy fallback when false).
fn insert_text(text: String) -> bool {
    match system::insert_text(&text) {
        Ok(()) => true,
        Err(e) => {
            tracing::warn!("insert_text failed: {}", e);
            false
        }
    }
}

fn undo_last_insert() -> bool {
    match system::undo_last_insert() {
        Ok(()) => true,
        Err(e) => {
            tracing::warn!("undo_last_insert failed: {}", e);
            false
        }
    }
}

/// Prepend the caller's pre-roll slice to the active recording. Returns the
/// number of samples accepted (0 = no active recording or fully clipped).
/// SAFETY: the caller must guarantee `samples` is valid for `len` reads for
/// the duration of the call (Swift `withUnsafeBufferPointer` does exactly
/// that); a null pointer or zero length is a safe no-op.
fn prime_recording(samples: *const f32, len: usize) -> u32 {
    if samples.is_null() || len == 0 || len > 16_000 * 8
        || (samples as usize) % std::mem::align_of::<f32>() != 0 {
        return 0;
    }
    let slice = unsafe { std::slice::from_raw_parts(samples, len) };
    if !with_app(|app| app.phase == SessionPhase::Recording) { return 0; }
    let _ = capture_sender().send(CaptureJob::Prime {
        session_id: SESSION_EPOCH.current(), samples: slice.to_vec(),
    });
    slice.len() as u32
}

fn dismiss_transcript() {
    // Dismiss is also cancellation: stop the cpal stream/chunker and
    // invalidate queued callbacks, even when the popup closes mid-recording.
    cancel_recording();
}

fn retry_recording() {
    cancel_recording();
    start_recording();
}

fn get_audio_level() -> f32 {
    f32::from_bits(CAPTURE_LEVEL.load(Ordering::Relaxed))
}

fn fail_recording(message: String) {
    cancel_recording();
    with_app(|app| app.set_error(message.clone()));
    notify_error(&message);
    notify_state();
}

fn get_app_phase() -> ffi::AppPhase {
    with_app(|app| phase_to_ffi(app.phase))
}

fn get_model_phase() -> ffi::ModelPhase {
    with_app(|app| model_to_ffi(app.model_state))
}

fn resolve_model_dir(raw: &str) -> String {
    let raw = raw.trim();
    if raw.starts_with("~/") {
        if let Some(data_dir) = dirs::data_dir() {
            let suffix = &raw[2..];
            // If the suffix is Library/Application Support/..., strip it and use data_dir directly
            if suffix.starts_with("Library/Application Support/") {
                let rest = &suffix["Library/Application Support/".len()..];
                return data_dir.join(rest).to_string_lossy().to_string();
            }
            if let Some(home) = dirs::home_dir() {
                return raw.replacen("~/", &format!("{}/", home.display()), 1);
            }
        }
    }
    raw.to_string()
}

fn get_download_progress() -> f32 {
    with_app(|app| app.download_progress)
}

fn get_download_speed() -> String {
    with_app(|app| app.download_speed.clone())
}

fn get_download_remaining() -> String {
    with_app(|app| app.download_remaining.clone())
}

fn get_error_message() -> String {
    with_app(|app| app.error_message.clone().unwrap_or_default())
}

fn enable_session_partials() {
    SESSION_PARTIALS.store(true, Ordering::Relaxed);
}

fn wants_partials() -> bool {
    LIVE_PREVIEW.load(Ordering::Relaxed) || SESSION_PARTIALS.load(Ordering::Relaxed)
}

fn get_live_preview_enabled() -> bool {
    LIVE_PREVIEW.load(Ordering::SeqCst)
}

fn set_live_preview_enabled(enabled: bool) {
    LIVE_PREVIEW.store(enabled, Ordering::SeqCst);
    tracing::info!(enabled, "Live preview toggled");
}

#[cfg(test)]
mod capture_lifecycle_tests {
    use super::*;
    use std::sync::mpsc::{channel, Sender};

    struct FakeInput {
        samples: Vec<f32>,
        limit: bool,
        stopped: Sender<()>,
    }
    impl CaptureSource for FakeInput {
        fn stop(self) -> Vec<f32> { self.stopped.send(()).unwrap(); self.samples }
        fn failure(&self) -> Option<String> { None }
        fn current_level(&self) -> f32 { 0.2 }
        fn sample_count(&self) -> usize { self.samples.len() }
        fn at_limit(&self, _: usize) -> bool { self.limit }
    }
    fn begin() -> u64 {
        with_app(|app| {
            app.dismiss();
            app.begin_recording().unwrap();
            SESSION_EPOCH.advance()
        })
    }
    fn expect_final(rx: &mpsc::Receiver<InferenceJob>, id: u64) {
        let mut job = rx.recv_timeout(Duration::from_secs(2)).unwrap();
        if let InferenceJob::PrepareWhisper { session_id } = job {
            assert_eq!(session_id, id);
            job = rx.recv_timeout(Duration::from_secs(2)).unwrap();
        }
        match job {
            InferenceJob::TranscribeChunk { samples, window, session_id } => {
                assert_eq!(session_id, id);
                assert!(window.is_none());
                assert_eq!(samples.len(), 16000 * 60);
                assert_eq!(samples[0], 0.03);
                assert_eq!(samples.last(), Some(&-0.03));
            }
            _ => panic!("expected a final transcription job"),
        }
    }

    #[test]
    fn slow_device_start_cancel_rapid_stop_and_auto_limit_are_ordered() {
        // One test owns the process-wide FFI state; all other non-ignored
        // tests exercise local state machines, audio transforms, and files.
        let mut cfg = config::AppConfig::default();
        cfg.audio.chunk_seconds = 0;
        *APP.lock().unwrap() = Some(AppStateMachine::new(cfg));
        let (inference_tx, inference_rx) = channel();
        assert!(INFERENCE_TX.set(inference_tx).is_ok());
        let (jobs_tx, jobs_rx) = channel();
        let (opened_tx, opened_rx) = channel();
        let (responses_tx, responses_rx) = channel::<anyhow::Result<FakeInput>>();
        let (stopped_tx, stopped_rx) = channel();
        let worker = thread::spawn(move || capture_worker_with(jobs_rx, |seconds| {
            opened_tx.send(seconds).unwrap();
            responses_rx.recv().unwrap()
        }));
        let input = || FakeInput {
            samples: (0..16000 * 60).map(|i| if i % 2 == 0 { 0.03 } else { -0.03 }).collect(),
            limit: true,
            stopped: stopped_tx.clone(),
        };

        // A request is asynchronous even if hardware never finishes opening.
        let first = begin();
        jobs_tx.send(CaptureJob::Start { session_id: first, seconds: 60 }).unwrap();
        assert_eq!(opened_rx.recv_timeout(Duration::from_secs(2)).unwrap(), 60);
        SESSION_EPOCH.advance();
        with_app(|app| app.dismiss());
        jobs_tx.send(CaptureJob::Cancel).unwrap();
        responses_tx.send(Ok(input())).unwrap();
        stopped_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        assert_eq!(with_app(|app| app.phase), SessionPhase::Ready);
        assert!(!CAPTURE_READY.load(Ordering::SeqCst));
        assert!(inference_rx.try_recv().is_err(), "cancelled startup cannot transcribe");

        // Finish pressed during startup: the sample cap must not swallow a
        // queued manual Stop after Swift already entered Processing.
        let second = begin();
        jobs_tx.send(CaptureJob::Start { session_id: second, seconds: 900 }).unwrap();
        assert_eq!(opened_rx.recv_timeout(Duration::from_secs(2)).unwrap(), 900);
        assert!(transition_to_processing(second));
        jobs_tx.send(CaptureJob::Stop { session_id: second }).unwrap();
        responses_tx.send(Ok(input())).unwrap();
        expect_final(&inference_rx, second);
        assert_eq!(get_recorded_seconds(), 60.0);

        // No Swift timer or meter poll is needed to finish at the sample cap.
        let third = begin();
        jobs_tx.send(CaptureJob::Start { session_id: third, seconds: 60 }).unwrap();
        opened_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        responses_tx.send(Ok(input())).unwrap();
        expect_final(&inference_rx, third);
        assert_eq!(with_app(|app| app.phase), SessionPhase::Processing);
        assert!(!CAPTURE_READY.load(Ordering::SeqCst));

        // A device error returned AFTER cancellation cannot clobber Ready.
        let fourth = begin();
        jobs_tx.send(CaptureJob::Start { session_id: fourth, seconds: 60 }).unwrap();
        opened_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        SESSION_EPOCH.advance();
        with_app(|app| app.dismiss());
        responses_tx.send(Err(anyhow::anyhow!("device disconnected"))).unwrap();
        drop(jobs_tx);
        worker.join().unwrap();
        assert_eq!(with_app(|app| app.phase), SessionPhase::Ready);
    }
}

/// Return freed model pages to the OS immediately. The process allocator can
/// otherwise keep the Whisper session's pages resident after unload.
#[cfg(target_os = "macos")]
fn release_free_pages() {
    unsafe extern "C" {
        fn malloc_zone_pressure_relief(zone: *mut std::ffi::c_void, goal: usize) -> usize;
    }
    unsafe {
        malloc_zone_pressure_relief(std::ptr::null_mut(), 0);
    }
}

#[cfg(not(target_os = "macos"))]
fn release_free_pages() {}

#[cfg(test)]
mod speech_benchmark;
