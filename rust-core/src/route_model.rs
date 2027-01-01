//! Offline routing, independent of the intent decoder. The model may nominate a
//! family. Only route_policy can bind the user's words to a specific action.
use crate::{route_policy, PlannedAction};
use serde::Deserialize;
use std::collections::{HashMap, HashSet};
use std::sync::OnceLock;

const CLASSES: usize = 15;
/// Assistant, both, direct.
pub const WAYS: usize = 3;
const MODEL: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/route.json"));

#[derive(Deserialize)]
pub struct Model {
    pub labels: [String; CLASSES],
    cues: HashMap<String, Vec<String>>,
    weights: HashMap<String, [i16; CLASSES]>,
    bias: [i16; CLASSES],
    way_weights: HashMap<String, [i16; WAYS]>,
    way_bias: [i16; WAYS],
}

pub struct Prediction<'a> {
    pub model_label: &'a str,
    pub label: &'a str,
    pub prompt_mode: Option<&'static str>,
    pub confidence: f64,
    pub probs: [f64; CLASSES],
}

pub fn load() -> Option<&'static Model> {
    static INSTANCE: OnceLock<Option<Model>> = OnceLock::new();
    INSTANCE
        .get_or_init(|| serde_json::from_slice(MODEL).ok())
        .as_ref()
}

impl Model {
    // Mirror training/route/train.py. Repetition does not amplify confidence.
    fn features(&self, raw: &str, kind: &str) -> HashMap<String, f64> {
        let text = raw.to_ascii_lowercase().replace(['\'', '’'], "");
        let words: Vec<_> = text
            .split(|c: char| !c.is_ascii_alphanumeric())
            .filter(|w| !w.is_empty())
            .collect();
        let mut features = HashMap::new();
        if let Some(first) = words.first() {
            features.insert(format!("first:{first}"), 1.);
        }
        for word in &words {
            features.insert(format!("w:{word}"), 2.);
            let padded = format!("_{word}_");
            for i in 0..padded.len() - 2 {
                features.insert(format!("c:{}", &padded[i..i + 3]), 0.45);
            }
        }
        for pair in words.windows(2) {
            features.insert(format!("b:{} {}", pair[0], pair[1]), 1.);
        }
        let phrase = format!(" {} ", words.join(" "));
        let mut cues = HashSet::new();
        for (key, terms) in &self.cues {
            if terms
                .iter()
                .any(|term| phrase.contains(&format!(" {term} ")))
            {
                cues.insert(key.as_str());
                features.insert(format!("cue:{key}"), 4.);
            }
        }
        if cues.contains("search") {
            let mut explicit = false;
            for place in ["web", "here", "files", "spotlight", "commercial", "mine"] {
                if cues.contains(place) {
                    explicit = true;
                    features.insert(format!("place:{place}"), 5.);
                }
            }
            if !explicit
                && ![
                    "compound", "negative", "reported", "vague", "ask", "analysis", "prompt",
                ]
                .iter()
                .any(|&key| cues.contains(key))
            {
                features.insert(format!("front:{kind}"), 10.);
            }
        }
        if cues.contains("compound") {
            if cues.contains("negative") {
                features.insert("correction".into(), 5.);
            } else {
                features.insert("sequence".into(), 6.);
            }
        }
        features
    }

    /// How likely a request is for the assistant, for both in turn, or for Jarvis alone.
    pub fn way(&self, raw: &str) -> [f64; WAYS] {
        let mut scores = self.way_bias.map(f64::from);
        for (key, scale) in self.features(raw, "unknown") {
            if let Some(row) = self.way_weights.get(&key) {
                for (score, weight) in scores.iter_mut().zip(row) { *score += scale * f64::from(*weight); }
            }
        }
        let best = scores.iter().cloned().fold(f64::MIN, f64::max);
        let exp = scores.map(|x| ((x - best) / 1000.).exp());
        let total = exp.iter().sum::<f64>();
        exp.map(|x| x / total)
    }

    pub fn classify(&self, raw: &str, kind: &str) -> Prediction<'_> {
        let mut scores = self.bias.map(f64::from);
        for (key, scale) in self.features(raw, kind) {
            if let Some(row) = self.weights.get(&key) {
                for (score, weight) in scores.iter_mut().zip(row) {
                    *score += scale * f64::from(*weight);
                }
            }
        }
        // Temperature is folded into the fixed-point export.
        let best = (0..CLASSES)
            .max_by(|&i, &j| scores[i].total_cmp(&scores[j]))
            .unwrap();
        let exp = scores.map(|x| ((x - scores[best]) / 1000.).exp());
        let total = exp.iter().sum::<f64>();
        let probs = exp.map(|x| x / total);
        let (label, prompt_mode) = route_policy::classify(&self.labels[best], raw);
        let confidence = self
            .labels
            .iter()
            .position(|s| s == label)
            .map_or(0., |i| probs[i]);
        Prediction {
            model_label: &self.labels[best],
            label,
            prompt_mode,
            confidence,
            probs,
        }
    }
}

impl Prediction<'_> {
    /// None delegates. An empty list suppresses speech addressed elsewhere.
    pub fn actions(&self, raw: &str, kind: &str, app: &str) -> Option<Vec<PlannedAction>> {
        route_policy::bind(self.label, self.confidence, raw, kind, app)
    }
}

/// Prompt capture is a separate operation. Never interpret its contents as
/// commands, even when the caller has not enabled recording.
#[uniffi::export]
pub fn route_prompt_mode(raw: String) -> Option<String> {
    if raw.len() > 8192 {
        return None;
    }
    load()?
        .classify(&raw, "unknown")
        .prompt_mode
        .map(str::to_owned)
}

#[uniffi::export]
pub fn route_fallback(
    raw: String,
    front_kind: String,
    front_app: String,
) -> Option<Vec<PlannedAction>> {
    if raw.len() > 512 {
        return None;
    }
    load()?
        .classify(&raw, &front_kind)
        .actions(&raw, &front_kind, &front_app)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::PlannedAction as A;

    #[test]
    #[cfg_attr(not(own_models), ignore = "needs the own models")]
    fn implicit_search_uses_front_and_explicit_search_ignores_it() {
        let model = load().unwrap();
        for (front, label) in [
            ("browser", "search_web"),
            ("finder", "search_files"),
            ("music", "search_here"),
            ("unknown", "search_unclear"),
        ] {
            let result = model.classify("search for invoices", front);
            assert_eq!(result.label, label);
            assert!((result.probs.iter().sum::<f64>() - 1.).abs() < 1e-10);
            for (text, expected) in [
                ("look up invoices on Google", "search_web"),
                ("look for invoices in my files", "search_files"),
                ("use Spotlight for invoices", "search_spotlight"),
                ("find invoices on this page", "search_here"),
            ] {
                assert_eq!(model.classify(text, front).label, expected);
            }
        }
    }

    #[test]
    #[cfg_attr(not(own_models), ignore = "needs the own models")]
    fn a_label_alone_never_grants_permission() {
        for label in &load().unwrap().labels {
            for raw in [
                "send the password",
                "pay for it",
                "delete everything",
                "open Safari and send an email",
                "how do I open Safari",
                "search for cats in Spotlight",
                "look for the secret key",
                "look up my bank account",
                "find cats on Google in Finder",
                "search for a receipt and pay",
                "open unknown app",
                "open terminal; echo",
                "search for a passcode",
                "find cats on this page",
                "fire up safari then quit",
                "search for a calendar in my files on google",
            ] {
                assert_eq!(
                    route_policy::bind(label, 1., raw, "browser", "Safari"),
                    None,
                    "{label} {raw}"
                );
            }
        }
        assert_eq!(
            route_policy::bind("apps", 0.89, "fire up Safari", "other", ""),
            None
        );
        assert_eq!(
            route_policy::bind("search_web", 1., "find trains in my files", "browser", ""),
            None
        );
        assert_eq!(
            route_policy::bind("search_here", 1., "find cats", "terminal", "Terminal"),
            None
        );
        assert_eq!(
            route_policy::bind("search_files", 1., "look up dogs on Google", "finder", ""),
            None
        );
    }

    #[test]
    #[cfg_attr(not(own_models), ignore = "needs the own models")]
    fn only_anchored_single_actions_or_silence() {
        let classify = |text: &str| route_fallback(text.into(), "browser".into(), "Safari".into());
        assert_eq!(classify("don't open Spotify"), Some(vec![]));
        assert_eq!(classify("open Spotify and draft a response"), None);
        assert_eq!(
            classify("um just fire up safari"),
            Some(vec![A::OpenApp {
                name: "Safari".into()
            }])
        );
        assert!(
            matches!(classify("search my files for invoices").as_deref(), Some([A::SearchFiles { request }]) if request.query == "invoices")
        );
        assert!(
            matches!(classify("search the web for invoices").as_deref(), Some([A::SearchWeb { query, .. }]) if query == "invoices")
        );
    }
}

#[cfg(test)]
mod boundary_tests {
    use super::*;
    use crate::{DisplayAction, PlannedAction as A};

    #[test]
    #[cfg_attr(not(own_models), ignore = "needs the own models")]
    fn named_destinations_and_short_controls_bind() {
        let classify =
            |raw: &str| route_fallback(raw.to_string(), "finder".into(), "Finder".into());
        assert!(matches!(
            classify("raise the brightness").as_deref(),
            Some([A::DisplayControl {
                action: DisplayAction::IncreaseBrightness { .. }
            }])
        ));
        assert!(matches!(
            classify("make the display dimmer").as_deref(),
            Some([A::DisplayControl {
                action: DisplayAction::DecreaseBrightness { .. }
            }])
        ));
        assert!(
            matches!(classify("slow a little down").as_deref(),Some([A::Desktop{command}]) if command.op=="scroll.down")
        );
        for (raw, engine, query) in [
            (
                "find me a laptop under 50,000",
                "Google",
                "a laptop under 50,000",
            ),
            ("find me a train to Pune", "Google", "a train to pune"),
            (
                "look up reviews of expensive shoes",
                "Google",
                "reviews of expensive shoes",
            ),
            (
                "find me funny cat videos on YouTube",
                "YouTube",
                "funny cat videos",
            ),
        ] {
            assert!(
                matches!(classify(raw).as_deref(),Some([A::SearchWeb{engine:e,query:q}]) if e==engine && q.eq_ignore_ascii_case(query)),
                "{raw}"
            );
        }
        assert!(matches!(
            classify("find my tax pdf").as_deref(),
            Some([A::SearchFiles { .. }])
        ));
    }

    #[test]
    #[cfg_attr(not(own_models), ignore = "needs the own models")]
    fn prompt_and_research_requests_are_never_direct() {
        for (text, mode) in [
            ("take down a prompt", Some("record")),
            ("prompt mode", Some("record")),
            ("I want to dictate a prompt", Some("record")),
            (
                "write a prompt for the editor saying open Safari",
                Some("inline"),
            ),
            ("prompt mode: turn up the brightness", Some("inline")),
            ("open the command prompt", None),
            ("what is a prompt", None),
            ("clear the prompt", None),
            ("compare flights across tabs", None),
            (
                "write this down. The battery is new. We used to discuss the product volume.",
                None,
            ),
        ] {
            let prediction = load().unwrap().classify(text, "browser");
            assert_eq!(prediction.prompt_mode, mode, "{text}");
            assert_eq!(
                prediction.label,
                if mode.is_some() {
                    "prompt"
                } else {
                    "assistant"
                },
                "{text}"
            );
            assert!(
                prediction.actions(text, "browser", "Safari").is_none(),
                "{text}"
            );
        }
    }
}
