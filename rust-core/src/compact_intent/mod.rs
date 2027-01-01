//! Ordered v5 intent prediction. The embedded model and tokenizer have no
//! network, operating-system or model-store dependencies.
pub(crate) mod features;
pub(crate) mod fields;
pub(crate) mod policy;
use crate::native_intent::Generation;
use features::{clause, split, token, tokens, Features};
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::HashMap;

#[derive(Deserialize)]
struct Layer {
    weights: HashMap<String, Vec<i16>>,
    bias: Vec<f64>,
}

impl Layer {
    fn scores(&self, features: Features) -> Vec<f64> {
        let mut out = self.bias.clone();
        for (key, value) in features {
            if let Some(row) = self.weights.get(&key) {
                for (o, w) in out.iter_mut().zip(row) {
                    *o += value * f64::from(*w) / 1024.;
                }
            }
        }
        out
    }
}

#[derive(Deserialize)]
pub struct Model {
    labels: Vec<String>,
    encoder: Layer,
    output: Option<(Vec<Vec<f64>>, Vec<f64>)>,
    copy: Layer,
    calibration: [f64; 5],
}

impl Model {
    pub fn load() -> Result<Self, String> {
        Self::from_bytes(include_bytes!(concat!(env!("OUT_DIR"), "/compact.json")))
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self, String> {
        let m: Self = serde_json::from_slice(bytes).map_err(|e| e.to_string())?;
        let classes = m.labels.len();
        let hidden = m.encoder.bias.len();
        let valid = match &m.output {
            None => hidden == classes,
            Some((rows, bias)) => {
                rows.len() == hidden
                    && rows.iter().all(|r| r.len() == classes)
                    && bias.len() == classes
            }
        };
        if !valid || classes < 2 || m.copy.bias.len() != 1 {
            return Err("invalid intent model".into());
        }
        Ok(m)
    }

    fn classify(&self, words: &[String]) -> (&str, f64) {
        let mut scores = self.encoder.scores(clause(words));
        if let Some((weights, bias)) = &self.output {
            let mut logits = bias.clone();
            for (activation, row) in scores.iter().zip(weights) {
                if *activation > 0. {
                    for (y, w) in logits.iter_mut().zip(row) {
                        *y += activation * w;
                    }
                }
            }
            scores = logits;
        }
        let (winner, peak) = scores
            .iter()
            .enumerate()
            .max_by(|a, b| a.1.total_cmp(b.1))
            .unwrap();
        let rest = scores
            .iter()
            .enumerate()
            .filter(|(i, _)| *i != winner)
            .map(|(_, s)| (s - peak).exp())
            .sum::<f64>();
        (&self.labels[winner], -rest.max(1e-12).ln())
    }

    /// Maximum-likelihood nonempty contiguous span under binary token scores.
    fn span(&self, text: &str, words: &[String], label: &str) -> Option<String> {
        let raw: Vec<_> = text.split_whitespace().collect();
        let (mut start, mut sum, mut best, mut range) = (0, 0., f64::NEG_INFINITY, 0..0);
        for i in 0..words.len() {
            sum += self.copy.scores(token(words, i, label))[0];
            if sum > best {
                best = sum;
                range = start..i + 1;
            }
            if sum <= 0. {
                start = i + 1;
                sum = 0.;
            }
        }
        (best > 0.).then(|| fields::literal(&raw[range].join(" ")).to_owned())
    }

    pub fn generate(&self, text: &str) -> Result<Generation, String> {
        self.predict(text).map(|(g, _)| g)
    }

    /// Whole-answer confidence is fitted on development predictions after
    /// argument binding, so a longer chain can abstain as a unit.
    pub fn predict(&self, text: &str) -> Result<(Generation, [f64; 4]), String> {
        if text.len() > 4096 || text.split_whitespace().count() > 128 {
            return Err("input_too_long".into());
        }
        if text.trim().is_empty() {
            return Err("empty command".into());
        }
        let mut intents = vec![];
        let mut margin: f64 = 12.;
        let mut copied = false;
        let mut unresolved = false;
        let mut total_margin = 0.;
        let parts = split(text);
        for part in &parts {
            let words = tokens(part);
            let (label, score) = self.classify(&words);
            let name = fields::disambiguate(label, part);
            // Exact aliases can correct an uncertain classifier. Carry that
            // evidence through calibration, even in a long command.
            let explicit = matches!(name, "app.open" | "app.close")
                && fields::disambiguate("", part) == name
                || name == "web.search" && crate::speech_policy::web(fields::clean(part)).is_some();
            let evidence = if explicit {
                score.max(7.)
            } else if name != label && name != "ai.query" {
                score.min(3.)
            } else {
                score
            };
            margin = margin.min(evidence);
            total_margin += evidence.clamp(-4., 10.);
            if name == "ai.query" {
                intents = vec![json!({"name":name,"args":{"text":text}})];
                if parts.len() > 1 {
                    unresolved = true;
                }
                break;
            }
            let args = fields::resolve(name, part, &words, || self.span(part, &words, name));
            let Some(args) = args else {
                unresolved = true;
                intents.clear();
                break;
            };
            copied |= fields::copy_key(name).is_some();
            intents.push(json!({"name":name,"args":args}));
        }
        let signal = [
            margin,
            (parts.len() as f64).ln(),
            f64::from(u8::from(copied)),
            if unresolved {
                -10.
            } else {
                total_margin / parts.len() as f64
            },
        ];
        let z = self.calibration[0]
            + signal
                .iter()
                .zip(&self.calibration[1..])
                .map(|(x, w)| x * w)
                .sum::<f64>();
        let confidence = if unresolved || intents.is_empty() {
            0.
        } else {
            1. / (1. + (-z).exp())
        };
        let g = Generation {
            raw: Value::Array(intents).to_string(),
            confidence,
            input_ids: vec![],
            generated_ids: vec![],
        };
        Ok((g, signal))
    }
}

// Use serving tokenization for training. Only aligned clauses are eligible.
pub fn training_rows(text: &str, intents: &[Value]) -> Vec<Value> {
    let parts = if intents.len() == 1 {
        vec![text]
    } else {
        split(text)
    };
    if parts.len() != intents.len() {
        return vec![];
    }
    parts
        .into_iter()
        .zip(intents)
        .map(|(part, y)| {
            let words = tokens(part);
            let name = y["name"].as_str().unwrap_or("");
            let mut spans = vec![];
            if let Some(key) = fields::copy_key(name) {
                if let Some(target) = y["args"][key].as_str() {
                    let content = tokens(target);
                    if !content.is_empty() {
                        if let Some(i) = words.windows(content.len()).position(|w| w == content) {
                            for j in 0..words.len() {
                                spans.push((
                                    token(&words, j, name),
                                    (i..i + content.len()).contains(&j),
                                ));
                            }
                        }
                    }
                }
            }
            json!({"text":part,"x":clause(&words),"name":name,"spans":spans})
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn predict(text: &str) -> Value {
        let g = Model::load().unwrap().generate(text).unwrap();
        assert!((0.0..=1.0).contains(&g.confidence));
        serde_json::from_str(&g.raw).unwrap()
    }

    #[test]
    #[cfg_attr(not(own_models), ignore = "needs the own models")]
    fn ordered_arguments_and_source_mapping() {
        let text = "open Safari then set volume to 37 and pause the music";
        let y = predict(text);
        assert_eq!(
            y,
            json!([
                {"name":"app.open","args":{"name":"Safari"}},
                {"name":"volume.set","args":{"level":37}},
                {"name":"media.pause","args":{}}
            ])
        );
        assert_eq!(
            crate::intent_mapper::map_intents_with_source(y.to_string(), Some(text.to_owned()))
                .unwrap()
                .len(),
            3
        );
    }

    #[test]
    #[cfg_attr(not(own_models), ignore = "needs the own models")]
    fn conjunctions_in_literals_are_preserved() {
        assert_eq!(
            split("play \"Blue and Open Water\" and then mute"),
            vec!["play \"Blue and Open Water\"", "mute"]
        );
        assert_eq!(
            split("search for pears and apples"),
            vec!["search for pears and apples"]
        );
        assert_eq!(
            split("open YouTube and search for birds"),
            vec!["open YouTube and search for birds"]
        );
        assert_eq!(
            predict("create a file called Orion_42.txt"),
            json!([{"name":"file.create","args":{"name":"Orion_42.txt"}}])
        );
        assert_eq!(
            predict("search YouTube for Indigo Hills"),
            json!([{"name":"web.search","args":{"engine":"YouTube","query":"Indigo Hills"}}])
        );
    }

    #[test]
    #[cfg_attr(not(own_models), ignore = "needs the own models")]
    fn negation_does_not_execute_a_partial_plan() {
        for raw in [
            "don't open Spotify",
            "do not play music",
            "she said close Safari",
            "open Mail then never play music",
        ] {
            assert_eq!(
                predict(raw),
                json!([{"name":"ai.query","args":{"text":raw}}])
            );
        }
    }

    #[test]
    #[cfg_attr(not(own_models), ignore = "needs the own models")]
    fn rejects_unbound_inputs() {
        let model = Model::load().unwrap();
        assert!(model.generate("  ").is_err());
        assert!(model.generate(&"open ".repeat(150)).is_err());
        assert!(Model::from_bytes(b"{}").is_err());
        assert_eq!(model.generate("open UnknownApp987").unwrap().confidence, 0.);
    }
}
