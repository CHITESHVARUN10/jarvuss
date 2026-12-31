//! Offline inference and feature extraction for training and evaluation.
use jarvis_core::compact_intent::{training_rows, Model};
use serde_json::{json, Value};
use std::{
    io::{self, BufRead, BufWriter, Write},
    time::Instant,
};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let start = Instant::now();
    let model = match args.as_slice() {
        [] => Some(Model::load()?),
        [flag] if flag == "--features" => None,
        [flag, path] if flag == "--model" => Some(Model::from_bytes(&std::fs::read(path)?)?),
        _ => return Err("usage: compact-probe [--features | --model weights.json]".into()),
    };
    if model.is_some() {
        eprintln!("{}", json!({"load_ms":start.elapsed().as_secs_f64()*1000.}));
    }
    let mut out = BufWriter::new(io::stdout().lock());
    for line in io::stdin().lock().lines() {
        let line = line?;
        if let Some(model) = &model {
            let text: String = serde_json::from_str(&line)?;
            let start = Instant::now();
            let value = match model.predict(&text) {
                Ok((g, signal)) => {
                    json!({"text":text,"generation":g,"signal":signal,"elapsed_ms":start.elapsed().as_secs_f64()*1000.})
                }
                Err(e) => json!({"text":text,"error":e}),
            };
            writeln!(out, "{value}")?;
            out.flush()?;
        } else {
            let input: Value = serde_json::from_str(&line)?;
            for row in training_rows(
                input["text"].as_str().ok_or("missing text")?,
                input["intents"].as_array().ok_or("missing intents")?,
            ) {
                writeln!(out, "{row}")?;
            }
        }
    }
    Ok(())
}
