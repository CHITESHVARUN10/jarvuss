//! Port of Swift `AppAliasResolver` — canonical app names + fuzzy match.

use regex::Regex;
use std::sync::OnceLock;

fn normalize_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"[^a-z0-9\s]").expect("normalize regex"))
}

fn squash_ws_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"\s+").expect("ws regex"))
}

fn normalize(value: &str) -> String {
    let lower = value.to_lowercase();
    let cleaned = normalize_re().replace_all(&lower, "");
    squash_ws_re()
        .replace_all(&cleaned, " ")
        .trim()
        .to_string()
}

fn alias_map() -> Vec<(&'static str, Vec<&'static str>)> {
    vec![
        ("Google Chrome", vec!["chrome", "google chrome", "googlechrom"]),
        ("Spotify", vec!["spotify"]),
        ("WhatsApp", vec!["whatsapp"]),
        ("T3 Code", vec!["t3 code", "t3", "t3code", "t 3 code", "d3 code", "tea three code", "tee three code", "t three code", "t3 cold", "t3 chat", "t3 four", "t3 4", "t3 for", "t3 fore", "t3 ford"]),
        ("Safari", vec!["safari", "apple safari"]),
        ("Photos", vec!["photos", "apple photos", "photo", "fotos"]),
        (
            "Brave Browser",
            vec!["brave", "brave browser", "browser", "web browser"],
        ),
        ("Firefox", vec!["firefox", "mozilla firefox", "fox"]),
        ("Microsoft Edge", vec!["edge", "microsoft edge", "ms edge"]),
        ("Arc", vec!["arc", "arc browser"]),
        ("Mail", vec!["mail", "apple mail", "email"]),
        ("Messages", vec!["messages", "imessage", "message"]),
        ("Calendar", vec!["calendar", "apple calendar"]),
        ("Notes", vec!["notes", "apple notes", "note"]),
        ("Music", vec!["music", "apple music"]),
        ("Maps", vec!["maps", "apple maps", "map"]),
        ("Apps", vec!["applications", "all applications", "all my applications", "all my apps", "all apps", "launchpad", "app launcher"]),
        ("App Store", vec!["app store", "appstore"]),
        ("City", vec!["city"]),
        (
            "GitHub Desktop",
            vec![
                "github",
                "github desktop",
                "git hub",
                "git hub desktop",
                "githab desktop",
                "get her desktop",
                "getha desktop",
                "get desktop",
                "gate desktop",
                "get up desktop",
                "gita desktop",
            ],
        ),
        (
            "System Settings",
            vec!["system settings", "settings", "system setting"],
        ),
        (
            "Visual Studio Code",
            vec!["vscode", "vs code", "visual studio code", "visual code"],
        ),
        ("Finder", vec!["finder"]),
        ("Terminal", vec!["terminal"]),
    ]
}

pub fn levenshtein(a: &str, b: &str) -> usize {
    let a: Vec<char> = a.chars().collect();
    let b: Vec<char> = b.chars().collect();
    let mut m = vec![vec![0usize; b.len() + 1]; a.len() + 1];
    for i in 0..=a.len() {
        m[i][0] = i;
    }
    for j in 0..=b.len() {
        m[0][j] = j;
    }
    for i in 1..=a.len() {
        for j in 1..=b.len() {
            let cost = if a[i - 1] == b[j - 1] { 0 } else { 1 };
            m[i][j] = (m[i - 1][j] + 1).min((m[i][j - 1] + 1).min(m[i - 1][j - 1] + cost));
        }
    }
    m[a.len()][b.len()]
}

/// Resolve a spoken app name to its canonical macOS application name.
/// Mirrors Swift `AppAliasResolver.resolveSpoken` — Whisper sentence
/// punctuation ("Open photos.", "Open city!") is stripped before lookup and
/// before falling through to the unresolved name.
pub fn resolve(name: &str) -> String {
    let cleaned = name
        .trim()
        .trim_matches(|c: char| matches!(c, '?' | '.' | '!' | ',' | ';' | ':'))
        .trim();
    resolve_name(cleaned)
}

/// Exact lookup used when deciding whether text names a known application.
/// Unlike resolve_name, this must never guess using fuzzy matching.
pub fn known_name(name: &str) -> Option<String> {
    let value = normalize(name);
    alias_map().into_iter().find_map(|(canonical, aliases)| {
        aliases.contains(&value.as_str()).then(|| canonical.to_string())
    })
}

/// Match the Swift resolve contract: preserve the original unknown/empty input.
pub fn resolve_name(name: &str) -> String {
    let value = normalize(name);
    if value.is_empty() {
        return name.to_string();
    }
    for (canonical, aliases) in alias_map() {
        if aliases.iter().any(|a| *a == value) {
            return canonical.to_string();
        }
    }
    if let Some(fuzzy) = fuzzy_resolve(&value) {
        return fuzzy;
    }
    name.to_string()
}

fn fuzzy_resolve(value: &str) -> Option<String> {
    let mut best: Option<String> = None;
    let mut best_dist = usize::MAX;
    for (canonical, aliases) in alias_map() {
        for alias in aliases {
            let d = levenshtein(value, alias);
            if d < best_dist {
                best_dist = d;
                best = Some(canonical.to_string());
            }
        }
    }
    let best = best?;
    let max_allowed = (value.chars().count() / 4).max(1);
    if best_dist <= max_allowed {
        Some(best)
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolves_aliases() {
        assert_eq!(resolve("chrome"), "Google Chrome");
        assert_eq!(resolve("VS Code"), "Visual Studio Code");
        assert_eq!(resolve("get her desktop"), "GitHub Desktop");
    }

    #[test]
    fn fuzzy_matches_typos() {
        assert_eq!(resolve("chrom"), "Google Chrome");
    }

    #[test]
    fn unknown_passthrough() {
        assert_eq!(resolve("SomeRandomApp"), "SomeRandomApp");
    }

    #[test]
    fn browser_aliases_and_exact_lookup_preserve_swift_contract() {
        for name in ["edge", "microsoft edge", "ms edge"] {
            assert_eq!(known_name(name).as_deref(), Some("Microsoft Edge"));
        }
        for name in ["arc", "arc browser"] {
            assert_eq!(known_name(name).as_deref(), Some("Arc"));
        }
        assert_eq!(known_name("c.h.r.o.m.e").as_deref(), Some("Google Chrome"));
        assert_eq!(resolve_name("spotfy"), "Spotify");
        assert_eq!(known_name("spotfy"), None);
        assert_eq!(resolve_name("  "), "  ");
        assert_eq!(resolve("  "), "");
        assert_eq!(resolve_name(" UnknownApplicationXYZ! "), " UnknownApplicationXYZ! ");
        assert_eq!(resolve(" UnknownApplicationXYZ! "), "UnknownApplicationXYZ");
    }
}
