# Runtime ownership

Swift owns SwiftUI/AppKit, Accessibility, Apple Events, permissions, Keychain,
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

## Live speech and dictation

Live listening defaults to Apple `SpeechAnalyzer`/`SpeechTranscriber`, using a
supported configured locale (default en-IN). macOS manages on-device language
assets. Preparation and recognition have separate cancellation generations.
`MicManager` supplies the existing tap: copied buffers go through a bounded
serial format-conversion queue to a bounded analyzer stream. Unsupported audio
layouts fail before entering Apple's trapping initializer. Pre-roll is queued
before tap delivery. Partial results replace overlapping hypotheses. The live
endpoint waits 650 ms by default. A stable, complete transport command with
wake context can end at 250 ms. A trailing connector extends the wait to at
least 850 ms. Finalization drains accepted audio and results before command
handoff. Continuous speech is bounded at 45 seconds; failed or
stuck sessions produce an error rather than partial command execution.

Voice & Speech → Recognition has independent live and shortcut model settings. Restart
live listening to switch between Apple Speech, Whisper Turbo and Moonshine v2
Medium. Moonshine uses the existing mic tap and pre-roll, with a local streaming
helper for partials and finalization. The Whisper option uses its VAD path.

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
the existing `STTRouter` path for formatting or voice verification and command
execution. Setup downloads and verifies model files locally. Installers can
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

When live commands require voice verification, Jarvis can load the speaker
encoder during speech. It verifies audio sealed to the recording generation.
Verification can overlap transcription finalization and planning. Execution
requires the final transcript and an accepted result from the current
enrollment. The native helper accepts mono 16 kHz float PCM through the
authenticated loopback API and also handles older multipart clients.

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
through verification, queued command work, planning and execution. New pipeline
events contain metadata/timing by default and rotate to one predecessor.
Existing command logs and opt-in dictation text diagnostics remain separate.
Settings → General → Advanced & safeguards → Correct a command writes a private reviewed record with the associated
request ID when available. Nothing uploads or starts training from this UI.

`evaluate_pipeline.py` separates WER, exact plans, verified effects and p50/p95
latency. `calibrate_intent.py` reads development predictions, reports confidence
risk/coverage with sample-size bounds and never changes thresholds. Existing
model integrity, audit evidence and rollback checks remain required. Run 6
weights and the serving threshold are unchanged.

Statistics persist a serialized outbox. Rust sends up to 64 batches in one
PostgreSQL statement that deduplicates submission IDs and applies daily totals
atomically. The native helper retains local-token authentication, signed Keychain
brokerage and atomic voice-profile storage. Stable signing and clean bundle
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
