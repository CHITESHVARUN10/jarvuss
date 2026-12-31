//! The trainer calls these same token and feature routines through compact-probe.
use regex::Regex;
use std::collections::BTreeMap;
use std::sync::OnceLock;

pub type Features = BTreeMap<String, f64>;

pub fn tokens(s: &str) -> Vec<String> {
    s.split_whitespace()
        .map(|w| {
            let word = w
                .trim_matches(|c: char| !c.is_alphanumeric())
                .to_ascii_lowercase()
                .replace(['\'', '’'], "");
            if word.starts_with("https://") || word.starts_with("http://") {
                return "@url".into();
            }
            if word.parse::<u32>().is_ok()
                || matches!(
                    word.as_str(),
                    "zero"
                        | "two"
                        | "three"
                        | "four"
                        | "five"
                        | "six"
                        | "seven"
                        | "eight"
                        | "nine"
                        | "ten"
                        | "eleven"
                        | "twelve"
                        | "thirteen"
                        | "fourteen"
                        | "fifteen"
                        | "sixteen"
                        | "seventeen"
                        | "eighteen"
                        | "nineteen"
                        | "twenty"
                        | "thirty"
                        | "forty"
                        | "fifty"
                        | "sixty"
                        | "seventy"
                        | "eighty"
                        | "ninety"
                        | "hundred"
                )
            {
                return "@num".into();
            }
            match word.as_str() {
                "opun" | "opn" | "opin" | "oppen" | "openn" | "oepn" | "ohpen" | "opon"
                | "opem" => "open",
                "cloze" | "closs" | "clothes" | "clows" => "close",
                "serch" | "seach" | "surch" => "search",
                "paws" | "puse" | "paus" => "pause",
                "nex" | "neckst" => "next",
                "volum" | "volyume" | "valume" | "volumn" | "vol" => "volume",
                "britnis" | "brighntess" | "briteness" | "brighness" | "brightnes"
                | "brightnesss" => "brightness",
                "contrst" | "kontrast" | "contras" => "contrast",
                "mut" | "moot" => "mute",
                "instal" => "install",
                "batery" => "battery",
                "deskstop" => "desktop",
                _ => &word,
            }
            .to_owned()
        })
        .collect()
}

pub fn clause(words: &[String]) -> Features {
    let mut x = Features::new();
    if let Some(v) = words.first() {
        x.insert(format!("first:{v}"), 1.5);
    }
    if let Some(v) = words.last() {
        x.insert(format!("last:{v}"), 0.6);
    }
    for word in words {
        x.insert(format!("w:{word}"), 1.8);
        if word.is_ascii() && word.len() <= 28 {
            let pad = format!("_{word}_");
            for tri in pad.as_bytes().windows(3) {
                x.insert(format!("c:{}", std::str::from_utf8(tri).unwrap()), 0.5);
            }
        }
    }
    for pair in words.windows(2) {
        x.insert(format!("{} {}", pair[0], pair[1]), 1.3);
    }
    for w in words {
        let group = match w.as_str() {
            "boost" | "raise" | "increase" | "up" | "lift" | "bump" | "louder" | "brighter"
            | "push" | "higher" | "brighten" | "crank" => "up",
            "decrease" | "lower" | "drop" | "reduce" | "down" | "quieter" | "softer" | "dim"
            | "cut" | "dimmer" | "darker" | "darken" => "down",
            "whats" | "what" | "how" | "check" | "current" | "tell" | "status" | "report" => {
                "status"
            }
            "loudness" | "speaker" | "sound" | "audio" | "loud" | "volume" | "speakers" => "volume",
            "illumination" | "backlight" | "brightness" | "bright" | "screen" => "display",
            "contrast" => "contrast",
            "folder" | "directory" => "folder",
            "browser" | "chrome" | "safari" | "brave" | "firefox" | "edge" => "browser",
            "song" | "track" | "tune" | "tunes" | "playback" => "song",
            "github" | "wikipedia" | "amazon" | "duckduckgo" | "look" | "search" | "google"
            | "youtube" | "reddit" | "bing" | "web" => "web",
            "quit" | "exit" | "kill" | "terminate" | "close" | "closed" | "shut" => "quit",
            "dont" | "never" | "avoid" | "not" | "didnt" | "shouldnt" | "without" | "wont" => {
                "negative"
            }
            _ => continue,
        };
        x.insert(format!("g:{group}"), 2.);
    }
    x
}

// Predict membership in one contiguous source span. Word context and the
// chosen intent distinguish literal content from delimiters and filler.
pub fn token(words: &[String], i: usize, label: &str) -> Features {
    let mut x = Features::new();
    for d in -2isize..=2 {
        let word = words
            .get((i as isize + d) as usize)
            .map(String::as_str)
            .unwrap_or("#");
        x.insert(format!("{d}:{word}"), if d == 0 { 2. } else { 1. });
        if d.abs() < 2 {
            x.insert(format!("{label}:{d}:{word}"), 1.);
        }
    }
    x.insert(format!("pos:{}", i.min(5)), 1.);
    x.insert(format!("end:{}", (words.len() - i).min(4)), 1.);
    x
}

/// Conjunctions inside a title or query are literal unless the tail begins
/// another command. Preserve source bytes so that copied fields keep case.
pub fn split(text: &str) -> Vec<&str> {
    static SEP: OnceLock<Regex> = OnceLock::new();
    static START: OnceLock<Regex> = OnceLock::new();
    let separator = SEP.get_or_init(|| Regex::new(r"(?i)(?:\s*[,;]\s*|\s+)(?:and then |and also |and |then |after that |next up |followed by |also |plus )|[,;]\s*").unwrap());
    let start = START.get_or_init(|| Regex::new(concat!(
        r"(?i)^(?:(?:hey |please |jarvis |can you |could you |now |also |just |finally |um |the )*)",
        r"(?:open|close|quit|launch|start|exit|fire up|bring|pull|switch|go|put|set|adjust|lower|nudge|dial|cut|restore|hit|zap|mute|unmute|turn|change|make|raise|increase|decrease|lower|boost|drop|reduce|dim|brighten|mute|unmute|volume|brightness|contrast|bright ness|vol ume|con trast|play|pause|resume|stop|skip|next|previous|shuffle|search|google|find|look|create|new|show|list|count|check|tell|what|what's|how|give|install|load|run|take|enable|disable|shut|kill|silence|unpause|read|do not|don't|never|avoid)\b"
    )).unwrap());
    let mut parts = vec![];
    let mut offset = 0;
    for m in separator.find_iter(text) {
        let before = text[offset..m.start()].trim();
        let after = text[m.end()..].trim();
        if before.is_empty()
            || !start.is_match(after)
            || !crate::planner::outside_quotes(text, m.start())
        {
            continue;
        }
        let head = before.to_ascii_lowercase();
        // A comma after a wake word or filler does not finish a request.
        if head.split_whitespace().all(|word| {
            matches!(
                word.trim_matches(','),
                "jarvis"
                    | "hello"
                    | "hey"
                    | "okay"
                    | "ok"
                    | "please"
                    | "um"
                    | "uh"
                    | "now"
                    | "well"
                    | "first"
                    | "so"
            )
        }) {
            continue;
        }
        if after.to_ascii_lowercase().starts_with("search ")
            && [
                "youtube",
                "you tube",
                "bing",
                "google",
                "reddit",
                "amazon",
                "wikipedia",
                "github",
                "duckduckgo",
            ]
            .iter()
            .any(|site| head.ends_with(site))
        {
            continue;
        }
        parts.push(before);
        offset = m.end();
    }
    parts.push(text[offset..].trim());
    parts
}
