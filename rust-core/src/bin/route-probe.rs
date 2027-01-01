//! Pure JSONL probe. Neither runs actions nor looks at the screen.
use jarvis_core::route_model;
use serde::Deserialize;
use serde_json::json;
use std::{
    collections::BTreeMap,
    io::{self, BufRead},
    time::Instant,
};

#[derive(Deserialize)]
struct Input {
    text: String,
    front_kind: String,
    #[serde(default)]
    front_app: String,
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let start = Instant::now();
    let model = route_model::load().ok_or("invalid route model")?;
    let load_ms = start.elapsed().as_secs_f64() * 1e3;
    for line in io::stdin().lock().lines() {
        let row: Input = serde_json::from_str(&line?)?;
        let start = Instant::now();
        let result = model.classify(&row.text, &row.front_kind);
        let classifier_ms = start.elapsed().as_secs_f64() * 1e3;
        let actions = result.actions(&row.text, &row.front_kind, &row.front_app);
        let latency_ms = start.elapsed().as_secs_f64() * 1e3;
        let (route, decision) = match actions.as_deref() {
            None if result.prompt_mode.is_some() => ("prompt", "prompt"),
            None => ("assistant", "assistant"),
            Some([]) => ("ignore", "ignore"),
            Some(_) => ("own", result.label),
        };
        // What the exact rules make of it, which the app asks first.
        let exact = jarvis_core::command_policy::prepare_command_plan(row.text.clone());
        let both = jarvis_core::route_split::plan(&row.text, &row.front_kind, &row.front_app);
        let probs: BTreeMap<_, _> = model.labels.iter().zip(result.probs).collect();
        println!(
            "{}",
            json!({
                "route":route, "decision":decision, "actions":actions, "label":result.label,
                "model_label":result.model_label, "prompt_mode":result.prompt_mode,
                "confidence":result.confidence, "scout":both, "way":model.way(&row.text), "exact":exact.actions, "branch":exact.branch, "probs":probs, "latency_ms":latency_ms,
                "classifier_ms":classifier_ms, "load_ms":load_ms
            })
        );
    }
    Ok(())
}
