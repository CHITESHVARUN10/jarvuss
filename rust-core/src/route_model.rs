//! Offline routing, independent of the intent decoder. The model may nominate a
//! family. Only route_policy can bind the user's words to a specific action.
use crate::{route_policy, PlannedAction};
use serde::Deserialize;
use std::collections::{HashMap, HashSet};
use std::sync::OnceLock;

const CLASSES: usize = 14;
const MODEL: &[u8] = include_bytes!("../models/route.json");

#[derive(Deserialize)]
pub struct Model {
    pub labels: [String; CLASSES],
    cues: HashMap<String, Vec<String>>,
    weights: HashMap<String, [i16; CLASSES]>,
    bias: [i16; CLASSES],
}

pub struct Prediction<'a> {
    pub label: &'a str,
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
            for place in ["web", "here", "files", "spotlight"] {
                if cues.contains(place) {
                    explicit = true;
                    features.insert(format!("place:{place}"), 5.);
                }
            }
            if !explicit
                && !["compound", "negative", "reported", "vague"]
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
        Prediction {
            label: &self.labels[best],
            confidence: probs[best],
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
