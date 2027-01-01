//! Native, lazy T5 inference. Numerical kernels stay in ONNX Runtime; the
//! tokenizer, greedy decode and KV ownership mirror the Python reference.
use crate::intent_store::{self, Receipt};
use ort::{
    environment::Environment,
    session::{
        builder::{AutoDevicePolicy, GraphOptimizationLevel},
        Session,
    },
    value::{DynValue, Tensor, TensorRef},
};
use sentencepiece::SentencePieceProcessor;
use serde::Serialize;
use serde_json::{json, Value};
use std::{
    collections::{HashMap, VecDeque},
    fs,
    path::{Path, PathBuf},
    sync::{Mutex, OnceLock, TryLockError},
    time::{Duration, Instant},
};

type Result<T> = std::result::Result<T, String>;
fn err(e: impl std::fmt::Display) -> String {
    e.to_string()
}
static ENV: OnceLock<std::result::Result<Environment, String>> = OnceLock::new();
pub(crate) fn environment(library: &Path) -> Result<&'static Environment> {
    if !library.is_file() {
        return Err("native inference runtime is not installed".into());
    }
    ENV.get_or_init(|| {
        ort::init_from(library)
            .map_err(err)?
            .with_telemetry(false)
            .build()
            .map_err(err)
    })
    .as_ref()
    .map_err(Clone::clone)
}

pub struct Engine {
    enc: Session,
    dec: Session,
    sp: SentencePieceProcessor,
    added: HashMap<char, i64>,
    reverse: HashMap<i64, String>,
    cache_slots: Vec<CacheSlot>,
    heads: i64,
    d_kv: i64,
    start: i64,
}
struct CacheSlot {
    input: String,
    output: String,
    encoder: bool,
}

#[derive(Debug, Serialize)]
pub struct Generation {
    pub raw: String,
    pub confidence: f64,
    pub input_ids: Vec<i64>,
    pub generated_ids: Vec<i64>,
}
impl Engine {
    pub fn load(folder: &Path, library: &Path) -> Result<Self> {
        let cfg: Value =
            serde_json::from_slice(&fs::read(folder.join("config.json")).map_err(err)?)
                .map_err(err)?;
        let integer = |k: &str| {
            cfg[k]
                .as_i64()
                .filter(|n| *n > 0 && *n <= 4096)
                .ok_or_else(|| format!("invalid {k}"))
        };
        let added: HashMap<String, i64> =
            serde_json::from_slice(&fs::read(folder.join("added_tokens.json")).map_err(err)?)
                .map_err(err)?;
        let reverse = added.iter().map(|(k, v)| (*v, k.clone())).collect();
        let mut chars = HashMap::new();
        for (k, v) in added {
            let mut it = k.chars();
            let ch = it.next().ok_or("empty added token")?;
            if it.next().is_some() || v < 0 {
                return Err("unsupported added token".into());
            }
            chars.insert(ch, v);
        }
        let mut cache_slots = Vec::new();
        for layer in 0..integer("num_decoder_layers")? {
            for kind in ["decoder", "encoder"] {
                for slot in ["key", "value"] {
                    let name = format!("{layer}.{kind}.{slot}");
                    cache_slots.push(CacheSlot {
                        input: format!("past_key_values.{name}"),
                        output: format!("present.{name}"),
                        encoder: kind == "encoder",
                    });
                }
            }
        }
        let env = environment(library)?;
        let threads = std::env::var("JARVIS_INTENT_THREADS")
            .ok()
            .and_then(|value| value.parse::<usize>().ok())
            .filter(|value| (1..=64).contains(value))
            .unwrap_or_else(|| {
                (std::thread::available_parallelism()
                    .map(usize::from)
                    .unwrap_or(4)
                    / 2)
                .max(1)
            });
        // ORT's CPU arena can grow pathologically (observed >2 GB with two
        // threads). Per-run allocation keeps memory stable with no measured
        // latency cost; opt back in with JARVIS_INTENT_ARENA=1.
        let arena = std::env::var("JARVIS_INTENT_ARENA")
            .map(|value| !matches!(value.as_str(), "0" | "false" | "off"))
            .unwrap_or(false);
        let session = || {
            Session::builder(env)
                .map_err(err)?
                // ort defaults to auto-selecting CoreML on macOS; Python explicitly
                // uses CPU. Pin CPU to preserve quantization and confidence scores.
                .with_auto_device(AutoDevicePolicy::PreferCPU)
                .map_err(err)?
                .with_execution_providers([ort::ep::CPU::default()
                    .with_arena_allocator(arena)
                    .build()])
                .map_err(err)?
                .with_optimization_level(GraphOptimizationLevel::All)
                .map_err(err)?
                .with_intra_threads(threads)
                .map_err(err)?
                .with_config_entry("session.intra_op.spin_duration_us", "100")
                .map_err(err)?
                .with_config_entry("session.intra_op.spin_backoff_max", "8")
                .map_err(err)
        };
        Ok(Self {
            enc: session()?
                .commit_from_file(folder.join("encoder_model_quantized.onnx"))
                .map_err(err)?,
            dec: session()?
                .commit_from_file(folder.join("decoder_model_merged_quantized.onnx"))
                .map_err(err)?,
            sp: SentencePieceProcessor::open(folder.join("spiece.model")).map_err(err)?,
            added: chars,
            reverse,
            cache_slots,
            heads: integer("num_heads")?,
            d_kv: integer("d_kv")?,
            start: cfg["decoder_start_token_id"].as_i64().unwrap_or(0),
        })
    }
    pub fn encode(&self, text: &str) -> Result<Vec<i64>> {
        let mut ids = Vec::new();
        let mut buf = String::new();
        for ch in text.chars() {
            if let Some(id) = self.added.get(&ch) {
                self.flush_encode(&mut buf, &mut ids)?;
                ids.push(*id);
            } else {
                buf.push(ch);
            }
        }
        self.flush_encode(&mut buf, &mut ids)?;
        if ids.len() >= 128 {
            return Err("input_too_long".into());
        }
        ids.push(1);
        Ok(ids)
    }
    fn flush_encode(&self, buf: &mut String, ids: &mut Vec<i64>) -> Result<()> {
        if !buf.is_empty() {
            ids.extend(
                self.sp
                    .encode(buf)
                    .map_err(err)?
                    .into_iter()
                    .map(|p| i64::from(p.id)),
            );
            buf.clear();
        }
        Ok(())
    }
    pub fn decode(&self, ids: &[i64]) -> Result<String> {
        let mut parts = String::new();
        let mut buf = Vec::new();
        let flush = |buf: &mut Vec<u32>, parts: &mut String| -> Result<()> {
            if !buf.is_empty() {
                parts.push_str(&self.sp.decode_piece_ids(buf).map_err(err)?);
                buf.clear();
            }
            Ok(())
        };
        for id in ids {
            if *id == 1 {
                break;
            }
            if let Some(s) = self.reverse.get(id) {
                flush(&mut buf, &mut parts)?;
                parts.push_str(s);
            } else if *id != 0 && *id != 2 {
                buf.push(u32::try_from(*id).map_err(err)?);
            }
        }
        flush(&mut buf, &mut parts)?;
        Ok(parts.trim_matches(python_whitespace).to_owned())
    }
    pub fn generate(&mut self, text: &str) -> Result<Generation> {
        self.generate_until(text, None)
    }
    fn generate_until(&mut self, text: &str, deadline: Option<Instant>) -> Result<Generation> {
        self.generate_cancellable(text, deadline, None)
    }
    fn generate_cancellable(&mut self, text: &str, deadline: Option<Instant>, cancellation: Option<&crate::InferenceCancellation>) -> Result<Generation> {
        if cancellation.is_some_and(|c| c.is_cancelled()) { return Err("intent inference cancelled".into()); }
        let ids = self.encode(&format!("parse: {text}"))?;
        let len = ids.len();
        let mask = Tensor::from_array(([1, len], vec![1i64; len]))
            .map_err(err)?
            .into_dyn();
        let input_ids = TensorRef::from_array_view(([1, len], ids.as_slice())).map_err(err)?;
        let mut outputs = self.enc.run(ort::inputs![
            "input_ids" => input_ids, "attention_mask" => &mask
        ]).map_err(err)?;
        let first = outputs.keys().next().ok_or("missing encoder output")?.to_string();
        let hidden = outputs.remove(&first).ok_or("missing encoder output")?;
        drop(outputs);
        let mut cache: Vec<DynValue> = self.cache_slots.iter().map(|_| {
            Tensor::from_array(([1, self.heads, 0, self.d_kv], Vec::<f32>::new()))
                .map(Tensor::into_dyn).map_err(err)
        }).collect::<Result<_>>()?;
        let mut generated = Vec::new();
        let mut logprobs = Vec::new();
        let mut current = self.start;
        for step in 0..448 {
            if cancellation.is_some_and(|c| c.is_cancelled()) { return Err("intent inference cancelled".into()); }
            if deadline.is_some_and(|t| Instant::now() >= t) {
                return Err("intent inference timed out".into());
            }
            let token = [current];
            let use_cache = [step > 0];
            let input = TensorRef::from_array_view(([1, 1], token.as_slice())).map_err(err)?;
            let branch = TensorRef::from_array_view(([1], use_cache.as_slice())).map_err(err)?;
            let mut inputs = ort::inputs![
                "input_ids" => input, "use_cache_branch" => branch,
                "encoder_attention_mask" => &mask, "encoder_hidden_states" => &hidden
            ];
            inputs.extend(self.cache_slots.iter().zip(&cache)
                .map(|(slot, value)| (slot.input.as_str().into(), value.into())));
            let mut out = self.dec.run(inputs).map_err(err)?;
            let logits = out.get("logits").ok_or("missing decoder logits")?;
            let (shape, values) = logits.try_extract_tensor::<f32>().map_err(err)?;
            let n = *shape.last().ok_or("invalid logits shape")? as usize;
            if n == 0 || values.len() < n {
                return Err("invalid decoder logits".into());
            }
            let scores = &values[values.len() - n..];
            let (next, logp) = argmax_logprob(scores)?;
            if next == 1 {
                drop(out);
                return Ok(Generation {
                    raw: self.decode(&generated)?,
                    confidence: if logprobs.is_empty() {
                        0.0
                    } else {
                        (logprobs.iter().sum::<f64>() / logprobs.len() as f64).exp()
                    },
                    input_ids: ids,
                    generated_ids: generated,
                });
            }
            generated.push(next);
            logprobs.push(logp);
            current = next;
            for (slot, value) in self.cache_slots.iter().zip(&mut cache) {
                if step == 0 || !slot.encoder {
                    *value = out.remove(&slot.output)
                        .ok_or_else(|| format!("missing {}", slot.output))?;
                }
            }
        }
        Ok(Generation {
            raw: String::new(),
            confidence: 0.0,
            input_ids: ids,
            generated_ids: generated,
        })
    }
}
fn argmax_logprob(scores: &[f32]) -> Result<(i64, f64)> {
    let Some((&first, rest)) = scores.split_first() else {
        return Err("invalid decoder scores".into());
    };
    if !first.is_finite() { return Err("invalid decoder scores".into()); }
    // First index wins ties, matching numpy.argmax. Confidence uses float64.
    let mut best = 0;
    for (offset, &score) in rest.iter().enumerate() {
        if !score.is_finite() { return Err("invalid decoder scores".into()); }
        if score > scores[best] { best = offset + 1; }
    }
    let peak = f64::from(scores[best]);
    // Bound the total omitted probability mass independently of vocabulary
    // size. The maximum contributes 1, so this also bounds log-probability error.
    let cutoff = (1e-10 / scores.len() as f64).ln();
    let sum = scores.iter().map(|&v| f64::from(v) - peak)
        .filter(|&delta| delta >= cutoff).map(f64::exp).sum::<f64>();
    Ok((best as i64, peak - (peak + sum.ln())))
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct ModelSelection {
    root: PathBuf,
    configured: PathBuf,
    library: PathBuf,
    configured_override: bool,
    compact: bool,
    desired: Option<Receipt>,
}

impl ModelSelection {
    fn read(bundled: &Path, data: &Path, library: &Path) -> Self {
        let root = data.join("models/intent");
        let compact = crate::compact_intent::policy::enabled();
        let override_dir = std::env::var_os("JARVIS_INTENT_MODEL_DIR");
        let desired = (!compact && override_dir.is_none()).then(|| intent_store::receipt(&root, "current.json")).flatten();
        let configured_override = override_dir.is_some();
        let configured = override_dir.map(PathBuf::from).unwrap_or_else(|| bundled.to_owned());
        Self { root, configured, library: library.to_owned(), configured_override, desired, compact }
    }
}

enum Runtime {
    T5(Box<Engine>),
    Compact(crate::compact_intent::Model),
}

impl Runtime {
    fn generate_cancellable(
        &mut self,
        text: &str,
        deadline: Option<Instant>,
        cancellation: Option<&crate::InferenceCancellation>,
    ) -> Result<Generation> {
        match self {
            Self::T5(engine) => engine.generate_cancellable(text, deadline, cancellation),
            Self::Compact(model) => {
                let check = || {
                    if cancellation.is_some_and(|c| c.is_cancelled()) {
                        return Err("intent inference cancelled".to_owned());
                    }
                    if deadline.is_some_and(|t| Instant::now() >= t) {
                        return Err("intent inference timed out".to_owned());
                    }
                    Ok(())
                };
                check()?;
                let result = model.generate(text)?;
                check()?;
                Ok(result)
            }
        }
    }
}

struct State<E = Runtime> {
    selection: Option<ModelSelection>,
    engine: Option<E>,
    active: Value,
    update_error: Option<String>,
    last_activity: Option<Instant>,
}

impl<E> Default for State<E> {
    fn default() -> Self {
        Self { selection: None, engine: None, active: Value::Null, update_error: None, last_activity: None }
    }
}

/// Opens a model. A downloaded one must also answer a simple command.
fn open_engine(folder: &Path, library: &Path, downloaded: bool) -> Result<Engine> {
    let mut e = Engine::load(folder, library)?;
    if downloaded {
        let warm = e.generate("pause")?;
        let v: Value = serde_json::from_str(&warm.raw).map_err(err)?;
        if !v.as_array().is_some_and(|a| {
            !a.is_empty() && a.iter().all(|i| i.is_object() && i["name"].is_string())
        }) {
            return Err("model warm-up failed".into());
        }
    }
    Ok(e)
}

const CACHE_LIMIT: usize = 64;

#[derive(Default)]
struct IntentCache {
    model: Option<ModelSelection>,
    values: HashMap<String, String>,
    order: VecDeque<String>,
    last_hit: Option<Instant>,
}

impl IntentCache {
    fn get(&mut self, model: &ModelSelection, text: &str) -> Option<String> {
        if self.model.as_ref() != Some(model) { return None; }
        let found = self.values.get(text)?.clone();
        self.last_hit = Some(Instant::now());
        Some(found)
    }

    fn put(&mut self, model: &ModelSelection, text: &str, value: String) {
        if self.model.as_ref() != Some(model) {
            *self = Self { model: Some(model.clone()), ..Self::default() };
        }
        if self.values.contains_key(text) { return; }
        if self.values.len() >= CACHE_LIMIT {
            if let Some(oldest) = self.order.pop_front() { self.values.remove(&oldest); }
        }
        self.values.insert(text.to_owned(), value);
        self.order.push_back(text.to_owned());
    }
}

static CACHE: OnceLock<Mutex<IntentCache>> = OnceLock::new();

fn cache_enabled() -> bool {
    std::env::var("JARVIS_INTENT_CACHE")
        .map(|value| !matches!(value.as_str(), "0" | "false" | "off"))
        .unwrap_or(true)
}
static STATE: OnceLock<Mutex<State>> = OnceLock::new();

impl State<Runtime> {
    fn select(&mut self, selection: &ModelSelection) -> Result<()> {
        if self.selection.as_ref().is_some_and(|old| old.compact != selection.compact) {
            // Never retain a previous engine as a fallback across architectures.
            *self = Self::default();
        }
        if selection.compact {
            if self.engine.is_none() {
                let engine = crate::compact_intent::Model::load()?;
                self.engine = Some(Runtime::Compact(engine));
                self.active = json!({"source":"compact","schema":5});
                self.selection = Some(selection.clone());
            }
            return Ok(());
        }
        self.load(selection, |folder, library, downloaded| {
            open_engine(folder, library, downloaded).map(|e| Runtime::T5(Box::new(e)))
        })
    }
}

impl<E> State<E> {
    fn load(&mut self, selection: &ModelSelection, open: impl Fn(&Path, &Path, bool) -> Result<E>) -> Result<()> {
        if self.selection.as_ref() == Some(selection) {
            return if self.engine.is_some() { Ok(()) } else { Err("intent model unavailable".into()) };
        }
        self.selection = Some(selection.clone());
        if let Ok(mut cache) = CACHE.get_or_init(Default::default).lock() {
            *cache = IntentCache::default();
        }
        let ModelSelection { root, configured, library, configured_override, desired, .. } = selection;
        self.update_error = None;
        let mut choices: Vec<(Option<Receipt>, &str)> = Vec::new();
        if let Some(r) = desired.clone() {
            choices.push((Some(r), "downloaded"));
        }
        if !configured_override {
            if let Some(r) = intent_store::receipt(root, "last-good.json") {
                if Some(&r) != desired.as_ref() {
                    choices.push((Some(r), "previous downloaded"));
                }
            }
        }
        choices.push((
            None,
            if *configured_override {
                "configured"
            } else {
                "bundled"
            },
        ));
        for (selected, source) in choices {
            if selected.is_none() && self.engine.is_some() {
                return Ok(());
            }
            let folder = selected.as_ref().map_or_else(|| Ok(configured.clone()), |r| intent_store::verify(root, r));
            match folder.and_then(|folder| open(&folder, library, selected.is_some())) {
                Ok(e) => {
                    self.engine = Some(e);
                    self.active = json!({"source":source,"version":selected.as_ref().map(|r|&r.version),"commit":selected.as_ref().map(|r|&r.commit)});
                    if let Some(r) = &selected {
                        let _ = intent_store::remember_good(root, r);
                    }
                    return Ok(());
                }
                Err(_) => {
                    if selected.is_some() {
                        self.update_error=Some("The downloaded model failed validation; the previous model remains in use when available.".into());
                    }
                    if self.engine.is_some() {
                        return Ok(());
                    }
                }
            }
        }
        Err("intent model unavailable or incompatible".into())
    }
}
pub fn parse(text: &str, bundled: &Path, data: &Path, library: &Path) -> Result<String> {
    parse_cancellable(text, bundled, data, library, None)
}
pub fn parse_cancellable(text: &str, bundled: &Path, data: &Path, library: &Path, cancellation: Option<&crate::InferenceCancellation>) -> Result<String> {
    if cancellation.is_some_and(|c| c.is_cancelled()) { return Err("intent inference cancelled".into()); }
    if text.chars().count() > 4096 {
        return Err("text exceeds 4096 characters".into());
    }
    let text = text.trim_matches(python_whitespace);
    if text.is_empty() {
        return Err("text is required".into());
    }
    let selection = ModelSelection::read(bundled, data, library);
    let use_cache = cache_enabled();
    let cache = CACHE.get_or_init(Default::default);
    if use_cache {
        if let Some(hit) = cache.lock().ok().and_then(|mut cache| cache.get(&selection, text)) {
            return Ok(hit);
        }
    }
    let mut state = match STATE.get_or_init(Default::default).try_lock() {
        Ok(s) => s,
        Err(TryLockError::WouldBlock) => return Err("Intent model busy".into()),
        Err(_) => return Err("intent model unavailable".into()),
    };
    let start = Instant::now();
    state.last_activity = Some(start);
    state.select(&selection)?;
    // A concurrent inference may have filled the entry between the first
    // lookup and acquiring the engine.
    if use_cache {
        if let Some(hit) = cache.lock().ok().and_then(|mut cache| cache.get(&selection, text)) {
            return Ok(hit);
        }
    }
    let g=match state.engine.as_mut().ok_or("intent model unavailable")?.generate_cancellable(text,Some(start+Duration::from_secs(2)),cancellation){Ok(g)=>g,Err(e)if e=="input_too_long"=>return Ok(json!({"actions":null,"parse_ok":false,"confidence":0,"raw":"","latency_ms":0,"reason":e}).to_string()),Err(e)=>return Err(e)};
    let actions: Option<Value> = serde_json::from_str::<Value>(&g.raw).ok().filter(|v| {
        v.as_array()
            .is_some_and(|a| !a.is_empty() && a.iter().all(Value::is_object))
    });
    let parse_ok = actions.is_some();
    let confidence = (g.confidence * 10000.0).round_ties_even() / 10000.0;
    let mut value = json!({"actions":actions,"parse_ok":parse_ok,"raw":g.raw,"confidence":confidence,"latency_ms":start.elapsed().as_millis()});
    let response = value.to_string();
    if use_cache && parse_ok {
        value["latency_ms"] = json!(0);
        value["cached"] = json!(true);
        if let Ok(mut cache) = cache.lock() {
            cache.put(&selection, text, value.to_string());
        }
    }
    Ok(response)
}
pub fn status() -> String {
    let Ok(state) = STATE.get_or_init(Default::default).try_lock() else {
        return json!({"busy":true}).to_string();
    };
    let mut v = if state.active.is_object() {
        state.active.clone()
    } else {
        json!({"source":"not loaded"})
    };
    v["loaded"] = json!(state.engine.is_some());
    v["update_error"] = json!(state.update_error);
    v.to_string()
}

fn python_whitespace(c: char) -> bool {
    c.is_whitespace() || ('\u{1c}'..='\u{1f}').contains(&c)
}

pub fn unload_if_idle(seconds: u64) -> bool {
    let Ok(mut state) = STATE.get_or_init(Default::default).try_lock() else {
        return false;
    };
    let Ok(mut cache) = CACHE.get_or_init(Default::default).lock() else { return false; };
    let idle = Duration::from_secs(seconds);
    if state.engine.is_none() || state.last_activity.is_some_and(|at| at.elapsed() < idle)
        || cache.last_hit.is_some_and(|at| at.elapsed() < idle) {
        return false;
    }
    *cache = IntentCache::default();
    drop(cache);
    *state = State::default();
    release_free_pages();
    true
}

/// Ask macOS to return free pages after a large model drop. Without this the
/// allocator can keep the session's pages resident long after the model is
/// gone, which makes the footprint look unchanged.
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
mod tests {
    use super::*;
    #[test]
    fn argmax_ties_and_confidence() {
        let (n, p) = argmax_logprob(&[1.0, 1.0, 0.0]).unwrap();
        assert_eq!(n, 0);
        assert!((p.exp() - 1.0 / (2.0 + (-1.0f64).exp())).abs() < 1e-12);
        assert!(argmax_logprob(&[f32::NAN]).is_err());
    }
    #[test]
    fn cache_is_bounded_and_deduplicates() {
        let model = ModelSelection {
            root: PathBuf::from("test"), configured: PathBuf::from("bundled"),
            library: PathBuf::from("lib"), configured_override: false, compact: false, desired: None,
        };
        let mut cache = IntentCache::default();
        for index in 0..100 {
            cache.put(&model, &format!("t{index}"), format!("v{index}"));
        }
        assert_eq!(cache.values.len(), CACHE_LIMIT);
        assert_eq!(cache.get(&model, "t99").as_deref(), Some("v99"));
        cache.put(&model, "t99", "new".into());
        assert_eq!(cache.get(&model, "t99").as_deref(), Some("v99"));
        let other = ModelSelection { configured: PathBuf::from("other"), ..model };
        assert_eq!(cache.get(&other, "t99"), None);
        assert_eq!(cache.get(&other, "missing"), None);
    }

    /// Stands in for a model: remembers its folder and fails without one.
    fn open(folder: &Path, _: &Path, _: bool) -> Result<PathBuf> {
        if folder.is_dir() { Ok(folder.to_owned()) } else { Err("intent model is not installed".into()) }
    }

    #[test]
    fn updates_are_picked_up_and_bad_ones_keep_the_working_model() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("models/intent");
        let bundled = dir.path().join("bundled");
        let select = || ModelSelection {
            root: root.clone(), configured: bundled.clone(), library: PathBuf::new(),
            configured_override: false, compact: false, desired: intent_store::receipt(&root, "current.json"),
        };
        let mut state = State::default();
        assert!(state.load(&select(), open).is_err());

        let (first, first_folder) = intent_store::tests::install(&root, 'a', "1.0.0");
        state.load(&select(), open).unwrap();
        assert_eq!(state.engine.as_ref(), Some(&first_folder));
        assert_eq!(intent_store::receipt(&root, "last-good.json"), Some(first));
        state.load(&select(), |_, _, _| panic!("an unchanged model is not opened again")).unwrap();

        let (_, second_folder) = intent_store::tests::install(&root, 'b', "1.1.0");
        state.load(&select(), open).unwrap();
        assert_eq!(state.engine.as_ref(), Some(&second_folder));
        assert_eq!(state.active["version"], "1.1.0");

        let (_, damaged) = intent_store::tests::install(&root, 'c', "1.2.0");
        std::fs::write(damaged.join("config.json"), "damaged").unwrap();
        state.load(&select(), open).unwrap();
        assert_eq!(state.engine.as_ref(), Some(&second_folder));
        assert_eq!(state.active["version"], "1.1.0");
        assert!(state.update_error.is_some());

        // After a restart the last model that worked is used.
        let mut restarted = State::default();
        restarted.load(&select(), open).unwrap();
        assert_eq!(restarted.engine.as_ref(), Some(&second_folder));
        assert_eq!(restarted.active["source"], "previous downloaded");

        std::fs::create_dir(&bundled).unwrap();
        let mut chosen = State::default();
        chosen.load(&ModelSelection { configured_override: true, desired: None, ..select() }, open).unwrap();
        assert_eq!(chosen.engine.as_ref(), Some(&bundled));
        assert_eq!(chosen.active["source"], "configured");
    }

    #[test]
    #[cfg_attr(not(own_models), ignore = "needs the own models")]
    fn compact_selection_uses_no_t5_files_and_respects_cancellation() {
        let compact = ModelSelection {
            root: PathBuf::new(), configured: PathBuf::new(), library: PathBuf::new(),
            configured_override: true, desired: None, compact: true,
        };
        let mut state: State<Runtime> = State::default();
        state.select(&compact).unwrap();
        assert_eq!(state.active["source"], "compact");
        let engine = state.engine.as_mut().unwrap();
        let g = engine.generate_cancellable("open Safari", None, None).unwrap();
        assert!(crate::intent_mapper::map_intents_json(&g.raw).is_some());
        let cancel = crate::InferenceCancellation::new();
        cancel.cancel();
        assert!(engine.generate_cancellable("pause", None, Some(&cancel)).is_err());
        assert!(engine.generate_cancellable("pause", Some(Instant::now()), None).is_err());
        // A failed switch cannot keep the other engine running.
        assert!(state.select(&ModelSelection { compact: false, ..compact }).is_err());
        assert!(state.engine.is_none());
    }

    #[test]
    fn rejects_input_without_loading() {
        assert!(parse(
            "",
            Path::new("missing"),
            Path::new("missing"),
            Path::new("missing")
        )
        .is_err());
        assert!(parse(
            &"x".repeat(4097),
            Path::new("missing"),
            Path::new("missing"),
            Path::new("missing")
        )
        .is_err());
    }
}
