//! Jarvis core engine — Rust port of the Swift command pipeline.
//!
//! Phase 1 scope: pure logic only (no mic, no Apple frameworks, no network).
//! - [`plan_command`] mirrors `ActionPlanner.plan(from:)` rule path.
//! - [`safety`] mirrors `SafetyGuard`.
//! - [`validator`] mirrors `CommandValidator`.
//! - [`alias`] mirrors `AppAliasResolver`.
//!
//! Hardware execution (volume/display/app/file) stays in Swift; this crate guarantees intent parity via tests.

pub mod actions;
pub mod command_policy;
pub mod alias;
pub mod automation;
pub mod intent_mapper;
pub mod compact_intent;
pub mod intent_router;
pub mod route_model;
mod route_policy;
pub mod route_split;
mod speech_policy;
mod cursor_hint;
mod search_place;
pub mod native_intent;
pub mod intent_store;
pub mod planner;
pub mod queue;
pub mod quick_info;
pub mod rl_log;
pub mod safety;
pub mod validator;
pub mod wake;
mod text_policy;
pub mod system_volume;
pub mod workspace;
pub mod shuffle;
pub mod local_search;
pub mod app_commands;
pub mod desktop;
mod file_panel;
mod form;
mod t3code;
pub mod transcript;
pub mod routine_policy;
pub mod dictation;
mod punctuation;
pub mod text_distance;
pub mod open_target;
pub mod project_policy;

#[uniffi::export]
pub fn parse_system_volume(raw: String) -> Option<PlannedAction> {
    system_volume::parse(&raw)
}

#[uniffi::export]
pub fn parse_volume_number(raw: String) -> Option<i32> {
    system_volume::number(&raw)
}

pub use actions::{DisplayAction, MediaAction, PlannedAction, SystemInfoAction, VolumeAction};
pub use safety::{SafetyVerdict, validate_action, validate_raw};
pub use validator::validate as validate_command;

uniffi::setup_scaffolding!();

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum NativeIntentError {
    #[error("{message}")]
    Unavailable { message: String },
}

#[uniffi::export]
pub fn native_intent_parse(text: String, bundled_directory: String, data_directory: String, runtime_library: String) -> Result<String, NativeIntentError> {
    native_intent::parse(&text, std::path::Path::new(&bundled_directory), std::path::Path::new(&data_directory), std::path::Path::new(&runtime_library))
        .map_err(|message| NativeIntentError::Unavailable { message })
}

#[uniffi::export]
pub fn native_intent_status() -> String { native_intent::status() }

#[uniffi::export]
pub fn native_intent_unload_if_idle(seconds: u64) -> bool { native_intent::unload_if_idle(seconds) }

/// Plan a raw command string into ordered actions.
/// Exported to Swift via UniFFI once bindings are generated.
#[uniffi::export]
pub fn plan_command(raw: String) -> Vec<PlannedAction> {
    planner::plan(&raw)
}

/// Validate a raw command string (cleaned form or rejection).
#[uniffi::export]
pub fn validate_command_string(raw: String) -> Option<String> {
    validator::validate(&raw)
}

/// Resolve a spoken app name to its canonical macOS name.
#[uniffi::export]
pub fn resolve_app(name: String) -> String {
    alias::resolve(&name)
}

/// Exact app-name policy shared by Swift routing and Rust planning.
#[uniffi::export]
pub fn known_app_name(name: String) -> Option<String> {
    alias::known_name(&name)
}

/// Resolve an app name without spoken-input punctuation cleanup.
#[uniffi::export]
pub fn resolve_app_name(name: String) -> String {
    alias::resolve_name(&name)
}

/// Safety verdict for a raw command (cut-over counterpart of
/// `SafetyGuard.validate(rawCommand:)`).
#[uniffi::export]
pub fn check_safety(raw: String) -> SafetyVerdict {
    safety::validate_raw(&raw)
}

/// Instant informational query policy, shared by both Swift routing modes.
#[uniffi::export]
pub fn match_quick_info(lower: String) -> Option<SystemInfoAction> {
    if speech_policy::guard(&lower).is_some() { return None; }
    quick_info::match_query(&lower)
}

/// Local hardware reads ("what is the current brightness level").
/// Runs BEFORE the learned intent model in the Swift pipeline.
#[uniffi::export]
pub fn resolve_local_state(cleaned: String) -> Option<Vec<PlannedAction>> {
    if speech_policy::guard(&cleaned).is_some() { return None; }
    let lower = cleaned.to_lowercase();
    planner::answer_local_state_query(&cleaned, &lower)
}

/// Result of the post-model planning flow (Swift cut-over API).
#[derive(uniffi::Record)]
pub struct PlanResult {
    pub actions: Vec<PlannedAction>,
    /// Which branch decided this: "fastpath", "rule", "drop", "ai".
    pub branch: String,
}

/// Fast path, then strict rules. The learned intent model runs in Swift BEFORE this call.
#[uniffi::export]
pub fn plan_after_model(cleaned: String) -> PlanResult {
    // A rejected compact prediction must not re-enable the loose word
    // matchers that were deliberately passed over during preparation.
    if let Some(actions) = compact_intent::policy::exact(&cleaned) {
        return PlanResult { branch: "rule".into(), actions };
    }
    if compact_intent::policy::enabled() || speech_policy::guard(&cleaned).is_some() {
        return PlanResult { branch: "ai".into(), actions: vec![PlannedAction::AiQuery { query: cleaned }] };
    }
    let (branch, actions) = planner::plan_after_safety(&cleaned, &cleaned.to_lowercase());
    PlanResult { actions, branch: branch.to_string() }
}

// ── Phase 2: queue priority, wake word, intent router, RL log, automations ──

/// Command queue priority classification (`CommandPriority.classify`).
#[uniffi::export]
pub fn classify_command_priority(text: String) -> queue::CommandPriority {
    queue::classify(&text)
}

/// Wake-word prefix detection (`WakeWordManager.isWakeWordDetected`).
#[uniffi::export]
pub fn is_wake_word_detected(text: String, wake_word: String) -> bool {
    wake::is_wake_word_detected(&text, &wake_word)
}

/// Wake-word stripping (`WakeWordManager.extractCommand`).
#[uniffi::export]
pub fn extract_wake_command(text: String, wake_word: String) -> String {
    wake::extract_command(&text, &wake_word)
}

/// Route an utterance through the learned intent model (HTTP + confidence
/// gate + strict mapping + hit/miss logging into the RL corpus).
#[uniffi::export]
pub fn route_intent(
    text: String,
    request_id: String,
    base_url: Option<String>,
) -> intent_router::IntentRouteOutcome {
    intent_router::route_intent(&text, &request_id, base_url)
}

/// Strict JSON intent → actions mapping (`IntentActionMapper.map`).
#[uniffi::export]
pub fn map_intents_json(json: String) -> Option<Vec<PlannedAction>> {
    intent_mapper::map_intents_json(&json)
}

/// Automation matching (`AppState.matchedAutomation`).
#[uniffi::export]
pub fn match_automation(
    text: String,
    keywords: Vec<automation::AutomationKeywords>,
) -> Option<automation::AutomationMatch> {
    automation::match_automation(&text, &keywords)
}

/// Read the automations JSON (AutomationStore.load).
#[uniffi::export]
pub fn read_automations_json() -> Option<String> {
    automation::read_json()
}

/// Atomically write the automations JSON (AutomationStore.save).
#[uniffi::export]
pub fn write_automations_json(
    json: String,
) -> Result<(), automation::AutomationStoreError> {
    automation::write_json(&json)
}

/// Append one event to the intent-router RL corpus (IntentRouterLog.append).
#[uniffi::export]
pub fn rl_append(event_json: String) -> bool {
    rl_log::append(&event_json)
}

/// Per-request cancellation, checked before and between native decoding steps.
#[derive(uniffi::Object, Default)]
pub struct InferenceCancellation { cancelled: std::sync::atomic::AtomicBool }
#[uniffi::export]
impl InferenceCancellation {
    #[uniffi::constructor]
    pub fn new() -> std::sync::Arc<Self> { std::sync::Arc::new(Self::default()) }
    pub fn cancel(&self) { self.cancelled.store(true, std::sync::atomic::Ordering::Release); }
    pub fn is_cancelled(&self) -> bool { self.cancelled.load(std::sync::atomic::Ordering::Acquire) }
}
#[uniffi::export]
pub fn native_intent_parse_cancellable(text: String, bundled_directory: String, data_directory: String, runtime_library: String, cancellation: std::sync::Arc<InferenceCancellation>) -> Result<String, NativeIntentError> {
    native_intent::parse_cancellable(&text, std::path::Path::new(&bundled_directory), std::path::Path::new(&data_directory), std::path::Path::new(&runtime_library), Some(&cancellation))
        .map_err(|message| NativeIntentError::Unavailable { message })
}
