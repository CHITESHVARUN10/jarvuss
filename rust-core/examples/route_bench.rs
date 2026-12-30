//! Times the direct route, which uses no model. JSONL on stdin with "text" and
//! optional "intents"; one JSON result per line. Nothing is ever performed.
//! `cargo run --release --example route_bench < training/eval_novel.jsonl`
use jarvis_core::{command_policy::prepare_command_plan, intent_mapper::map_intents_with_source, plan_after_model};
use serde_json::{json, Value};
use std::{io::BufRead, time::Instant};

fn main() {
    prepare_command_plan("open safari".into()); // compiles the shared patterns
    for line in std::io::stdin().lock().lines().map_while(Result::ok) {
        let Ok(row) = serde_json::from_str::<Value>(&line) else { continue };
        let Some(text) = row["text"].as_str() else { continue };
        let start = Instant::now();
        let plan = prepare_command_plan(text.into());
        let first = start.elapsed().as_nanos() as u64;
        // The fastest of three leaves out interruptions by other programs.
        let best = (0..2).map(|_| {
            let start = Instant::now();
            std::hint::black_box(prepare_command_plan(text.into()));
            start.elapsed().as_nanos() as u64
        }).fold(first, u64::min);
        let expected = row.get("intents").and_then(|i| map_intents_with_source(i.to_string(), Some(text.into())));
        let direct = plan.actions.is_some();
        let exact = expected.as_ref().map(|e| plan.actions.as_ref() == Some(e));
        // Without the assistant, unrecognised words fall through to these rules.
        let actions = plan.actions.unwrap_or_else(|| plan_after_model(plan.text).actions);
        let show = |a: &[jarvis_core::PlannedAction]| a.iter().map(|a| a.description()).collect::<Vec<_>>();
        println!("{}", json!({"text": text, "ns": best, "direct": direct, "branch": plan.branch, "exact": exact,
            "actions": show(&actions), "expected": expected.as_deref().map(show)}));
    }
}
