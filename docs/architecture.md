# Runtime ownership

Swift owns SwiftUI/AppKit, Accessibility, Apple Events, permissions, SQLite,
audio-device capture, security-scoped bookmarks, Spotlight and hardware adapters.
Rust owns the portable command/action contract, parsing, model mapping,
validation, literal arguments, routine compilation, indexing and native model
inference. Offline training/export/evaluation tools remain Python; Python is not
shipped. `AppState(activateServices: false)` keeps unit tests free of audio,
Apple speech asset installation and service startup.

## Commands and inference

`ActionPlanner` coordinates asynchronous model calls. One Rust call prepares
each plan by applying safety policy, preserving literal arguments and routing
explicit commands. Rust also selects post-model fallbacks and parses Ollama
plans. Swift adapts the generated actions and rejects a plan if any step
cannot be adapted.

Native parsing precedes model admission for explicit commands. The learned
mapper re-parses supported families and obtains names from original clauses.
Unfamiliar song/file names cannot be replaced with invented generated arguments.
Exact URLs retain their path/query case. Quoted literals survive compound
splitting, while explicit negated actions do not become positive actions.
This is targeted deterministic interpretation, not universal natural-language
understanding or a newly trained classifier.

`CommandQueueManager` owns bounded admission, delivery-ID deduplication,
preemption and a watchdog. Native decoding has per-request cancellation checks
between inference steps; an individual running native kernel cannot be
interrupted by that flag. `InferenceBudget` limits concurrent intent, voice and
LLM jobs, prioritizes interactive waiting jobs, and refuses optional formatting
during speech or memory pressure. Ollama retains its cancellable single-flight
gate and request deadline. A refused interactive loopback connection can
launch the installed Ollama desktop app and retry within that deadline.
These bounds do not measure or cap an OS speech service's or Ollama process's
total memory.

`MemoryGuard` observes both app footprint and system memory-pressure signals.
Before its existing hard backstop, it suppresses optional work and requests
unloading idle intent, Whisper and punctuation contexts. Active inference
continues. Voice inference runs in a bounded, separate Rust helper.

### Direct commands and Live control

`rust-core/src/desktop.rs` parses phrases with one meaning into `Desktop` and
`FileTask` actions before any model is considered. Compound requests use it only
when every clause is certain. `cargo run --example route_audit < phrases.txt`
prints the route of each phrase. In Swift, `DesktopController` performs system,
keyboard and window actions, `FinderFiles` handles files, `PageMedia` controls
browser players and `ChatOpener` finds chats.

`ActionConfirmation` is the only approval path. It resumes once and treats
timeout, cancellation and a newer question as a refusal. `LiveControl` finds named
controls through Accessibility, draws `JarvisCursor` in a click-through window,
rechecks that the target has not moved, and performs the control's own press
action. Mouse events are never posted. `UserActivity` reads hardware input only,
so taking over stops an action without Jarvis's own events counting.

## Live speech and dictation

`LiveCommandListener` runs one Apple `SpeechAnalyzer` stream with a
`DictationTranscriber` for as long as live listening is on (locale default
en-IN). The model runs in a macOS service, not in Jarvis. `AnalysisContext`
strings bias it toward the wake word, common commands, routine names, and
running and installed apps.

Audio is never gated, so no speech is lost before or between phrases.
`LiveVoiceMeter` tracks the 200–2000 Hz level against the room only to decide
when a phrase has ended. `LiveEndpoint` ends it after 550 ms of silence, 1.3 s
when the last word is a verb or connector, or 1.2 s of unchanged text when the
room stays loud. Complete transport commands end sooner. `finalize(through:)`
then settles the words without closing the stream.

Shortcut recordings and spoken replies mute the stream. It is replaced every
ten minutes during silence, reconnects after a recognition failure, and stops
with an error after more than three failures in a minute. An audio-device
change restarts live listening.

Only words after "Jarvis" are commands. After a command the follow-up window
accepts phrases that read as commands; "Jarvis" alone accepts the next phrase.
"Jarvis, stop listening" turns the microphone off.

Both shortcuts share one model setting. Rust owns microphone capture, silence
detection and recording generations for all four shortcut models. The decoder
starts loading when capture opens. All four models can decode at a breath
pause after 1.8 seconds of voiced audio. Whisper caps new audio at four seconds
per chunk. Moonshine, SpeedASR and Fluid Speech Pro retain a 20-second ceiling
and a one-second overlap. The alternative-model helper releases its model after
Stop. The Whisper worker schedules idle release with a monotonic deadline.
The idle timeout defaults to 15 minutes and can be changed under Voice & Speech
→ Recognition.
Jarvis merges overlapping text and decodes the remaining audio at Stop.
Their PCM travels over private pipes. Cancellation invalidates the recording
generation and stops the external decoder. The final transcript still enters
the existing `STTRouter` path for formatting or command execution. Setup downloads and verifies model files locally. Installers can
also include the same pinned weights.

Rules formatting is the dictation default. Optional AI formatting uses the
bundled English punctuation model for prose, and Qwen for lists and
self-corrections. Rust loads the punctuation model on demand and makes it
eligible for release after 60 seconds idle or under memory pressure. Rust
applies the model's edits to the original words. Qwen warm-up and formatting
share a stable Ollama chat system message. Jarvis can reuse a completed
sentence if the final transcript agrees with
the earlier text. The insertion adapter checks editable focus, posts Paste
to the target process, and checks the updated field text before dismissing the
pill. A copy card stays available when Jarvis cannot confirm the paste.
Dismissing a session invalidates pending formatting and insertion.

Jarvis does not check who is speaking. Anyone near the microphone can give a
command while live listening is on; `SafetyGuard` limits what any command can do.

## Effects and routines

`ActionResult`/`ControllerResult` distinguish `verified`, `submitted`,
`unavailable` and `failed`. Success still means the controller accepted/completed
its supported operation; verification describes the available evidence.
Browser creation, Finder/Terminal project checks and hardware volume use their
existing readback. VS Code project submission and playlist identity are not
represented as fully verified. Spotify remains entirely native, without OAuth.

Routine steps compile to the same Rust action contract as ordinary commands.
`requiresPreviousSuccess` skips a step after a failed/skipped predecessor;
independent steps still run. Old routines default to independent steps. There
are no automatic retries or rollback of already completed external effects.
New unverified execution events are excluded from automatic positive training
pairs; historical logs retain their earlier interpretation. Reviewed corrections
are separate and never automatically trained.

## Projects

Swift resolves bookmarks and retains scoped access during lookup. Rust owns a
bounded four-entry directory index with a 30-second fallback TTL. Filesystem
(FSEvents), saved-location and volume events invalidate it. Root/selected-path
availability is checked; direct-child and alias precedence are retained. First
index construction is still a bounded traversal, and blocked filesystem calls
cannot be interrupted by a user-space deadline.

## Diagnostics, evaluation and updates

`PipelineTrace` carries a request ID from Apple live speech or shortcut capture
through queued command work, planning and execution. New pipeline
events contain metadata/timing by default and rotate to one predecessor.
Existing command logs and opt-in dictation text diagnostics remain separate.
Settings → General → Advanced & safeguards → Correct a command writes a private reviewed record with the associated
request ID when available. Nothing uploads or starts training from this UI.

`evaluate_pipeline.py` separates WER, exact plans, verified effects and p50/p95
latency. `calibrate_intent.py` reads development predictions, reports confidence
risk/coverage with sample-size bounds and never changes thresholds. Existing
model integrity, audit evidence and rollback checks remain required. Run 6
weights and the serving threshold are unchanged.

Statistics persist a serialized outbox. Swift writes up to 64 batches in one
SQLite transaction that skips known batch IDs and adds to the daily totals, and
clears them from the outbox only after the commit. Transcripts and results go to the
same file (`jarvis.sqlite`) unless the user turns history off. The native helper
retains local-token authentication. Stable signing and clean bundle
verification remain packaging requirements.

## Experimental acceleration

`voice-probe MODEL_DIRECTORY ORT_LIBRARY [cpu|coreml]` can explicitly test Core
ML. Compiled caches are keyed by encoder weight hash and ORT version; unavailable
provider registration is an error. Production always selects the verified CPU
path. The prototype was slower on the tested synthetic clips, so it is not
promoted. See `system-improvements-20261109.md` for evidence and limitations.

## Desktop interface

The Obsidian UI uses a native SwiftUI/AppKit shell with a compact navigation rail,
a command session, and an adaptive inspector. Appearance has its own destination;
Settings groups General, Setup, and About. Core service configuration lives in
General. Pages use the window width and native scroll indicators.

The assistant orb alone uses the approved offline Three.js renderer in a
transparent WKWebView. Its local assets and MIT license are packaged explicitly.
The renderer receives validated appearance settings, never command text or
credentials, and its content security policy blocks networking. It pauses when
hidden and is destroyed when leaving the page. All other UI remains native.
See [Obsidian UI](obsidian-ui-20261109.md) for validation and implementation details.
