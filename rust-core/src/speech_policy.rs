//! Whole-utterance boundaries shared by the two offline classifiers and planner.
//! A match here can only withhold a shortcut, never authorize a system action.
use regex::Regex;
use std::sync::OnceLock;

macro_rules! re {
    ($p:literal) => {{
        static PATTERN: OnceLock<Regex> = OnceLock::new();
        PATTERN.get_or_init(|| Regex::new($p).unwrap())
    }};
}

pub fn negated(raw: &str) -> bool {
    // Disabling shuffle is a defined positive operation.
    if re!(r"(?i)^(?:(?:please|hey|jarvis)[, ]+)*(?:don['’]?t|do not) shuffle(?: (?:the |my )?(?:songs|music|playlist))?(?: please| now| right now)?[.!?]*$").is_match(raw.trim()) {
        return false;
    }
    re!(r"(?i)\b(?:don['’]?t|do not|didn['’]?t (?:say|ask|mean|want)|did not (?:say|ask|mean|want)|never|no need|shouldn['’]?t|mustn['’]?t|should not|must not|not (?:now|yet|today|to|right now|this time|for now|until|anymore)|avoid (?:doing|opening|setting|changing|making|launching|playing|muting|installing|using|turning|closing|searching|sending|creating|running|raising|lowering|touching|that)|refrain from|hold off|hold on|wait until|wait before|postpone|disregard|leave .{1,70} (?:alone|unchanged|as is|as it is|closed|open|running|off|on|untouched)|keep .{1,40} (?:closed|unchanged|untouched)|keep .{1,60} as (?:is|it is)|skip (?:the )?(?:opening|closing|launching|changing|setting|playing|installing|searching|creating|raising|lowering|turning|that|this for now)|(?:can|could|would|will) you not|scratch that|cancel that|forget (?:that|it)|never ?mind|let['’]?s not|not asking|stop trying to)\b")
        .find_iter(raw).any(|m| crate::planner::outside_quotes(raw,m.start()) && !in_a_title(raw, m.start(), m.end()))
}

/// "Play Don't Stop Me Now" and "type I never got it" name words, and refuse nothing.
fn in_a_title(raw: &str, start: usize, end: usize) -> bool {
    let Some(verb) = re!(r"(?i)^(?:(?:please|hey|jarvis|now|okay|ok|can you|could you|would you|will you)[, ]+)*(?:play|type|write|dictate|search|google|look up|send|reply|tell|ask|text|message|rename|create|remind me|note|add)\b").find(raw.trim_start()) else { return false };
    if start < verb.end() { return false; }
    // "Play some jazz, no, don't" and "play it, but not now" take it back.
    let taken_back = re!(r"(?i)(?:[,.;!?]|\b(?:actually|no|wait|but|oh|sorry|or))\s*$").is_match(&raw[..start]);
    let postponed = re!(r"(?i)^not (?:now|yet|today|right now|this time|for now)").is_match(&raw[start..end]) && re!(r"^\W*$").is_match(&raw[end..]);
    !taken_back && !postponed
}

/// Words to put down as they are said, however many there are.
fn dictated(raw: &str) -> bool {
    re!(r"(?i)^(?:(?:please|hey|jarvis|now|okay|ok|can you|could you)[, ]+)*(?:type|dictate|send|reply|tell|ask|text|message|remind me|note)\b").is_match(raw.trim_start())
}

// A short local instruction should not be extracted from a larger block of
// prose, even if an information keyword appears near the start.
pub fn prose(raw: &str) -> bool {
    let words = raw.split_whitespace().count();
    let long = words > 18;
    let sentences = re!(r"[.!?]\s+\S").is_match(raw) || raw.contains('\n');
    (sentences && words > 7)
        || (long && !re!(r"(?i)\b(?:and|then|after that) (?:set|open|play|close|launch|quit|search|find|pause|mute|raise|lower|turn|create|tell|check|show|what|how)\b").is_match(raw))
        || re!(r"(?i)\b(?:compare|comparison|shortlist|weigh up|rank (?:the|these)|across (?:all |different |multiple )?(?:tabs|pages|sites|websites|stores)|(?:choose|pick|recommend) (?:one|the|a)|which .{1,90} (?:better|cheapest|best|should))\b").is_match(raw)
}

pub fn prompt_mode(raw: &str) -> Option<&'static str> {
    let lower = raw.trim().to_lowercase();
    if !re!(r"\bprompt\b").is_match(&lower)
        || re!(r"\b(?:command|login|shell|password|terminal|system|confirmation|security) prompt\b|\bprompt engineering\b|^(?:what|how|why|which|when|explain|clear|read|open the command|close|edit|improve|delete|dismiss)\b").is_match(&lower) {
        return None;
    }
    let head = re!(r"^(?:(?:hey|jarvis|ok(?:ay)?|please|just|now|can you|could you|would you|will you|i want to|i need to|i['’]d like to|i want you to|i need you to|i need|i have|let me|let['’]?s|go ahead and)[ ,]+)*(?:(?:go into|switch to|turn on|enable|enter|start|prepare|take down|take|begin|record|capture|dictate|speak|create|compose|make|write down|write|type|draft|build|note down|listen for|use|here['’]s|here is|save|send|give me|do|put this into) )?(?:(?:a|an|my|the|new|this|another|next|following|recording|taking|down|fresh|voice|custom|short|long|newly dictated) )*prompt\b").find(&lower)?;
    let rest =
        lower[head.end()..].trim_matches(|c: char| c.is_whitespace() || ".,:!?-".contains(c));
    let record = re!(r"^(?:(?:mode|recording|dictation|down|on|now|please|for me|thanks|right now|if you can|instead|again|from me|for (?:the )?(?:agent|assistant|editor|bot|model|chatgpt|claude|codex|gemini|cursor|developer|jarvis|copilot)|to (?:the )?(?:agent|assistant|editor|bot|model))\s*)*$").is_match(rest);
    Some(if record { "record" } else { "inline" })
}

/// Only named, supported destinations, or an explicit request for public
/// results. An arbitrary place name never becomes a URL.
pub fn local_or_sensitive(raw: &str) -> bool {
    re!(r"(?i)\b(?:passwords?|passcodes?|account numbers?|pin code|private key|recovery phrase|access token|secret key|social security|credit card|my emails?|my contacts?|my (?:local )?(?:files?|documents?|folders?|pdfs?|messages?|inbox|notes?|photos?|chats?)|in (?:my )?(?:finder|downloads|documents|spotlight)|(?:local|saved) (?:files?|folders?|documents?))\b").is_match(raw)
}

pub fn web(raw: &str) -> Option<(&'static str, String)> {
    let raw = raw.trim().trim_end_matches(['.', '!', '?']);
    if local_or_sensitive(raw) {
        return None;
    }
    let head = re!(
        r"(?i)^(?:(?:search|look up|find|look|check|go|open)(?: on| in| through)? )?(google maps|wiki ?pedia|git ?hub|amazon|you ?tube|u tube|reddit|read it|bing|duck ?duck ?go|google|twitter|the web|the internet)(?: search)?(?: for| and search for) (.+)$"
    );
    let tail = re!(
        r"(?i)^(?:search(?: up)?(?: for)?|look up|look for|find(?: me)?|show me|search the web for|run a search for|do a search for) (.+?) (?:on|in|using|via|with) (google maps|wiki ?pedia|git ?hub|amazon|you ?tube|u tube|reddit|read it|bing|duck ?duck ?go|google|twitter|the web|the internet)$"
    );
    let (place, query) = if let Some(g) = head.captures(raw) {
        (g.get(1)?.as_str(), g.get(2)?.as_str())
    } else if let Some(g) = tail.captures(raw) {
        (g.get(2)?.as_str(), g.get(1)?.as_str())
    } else {
        let g = re!(r"(?i)^(?:find me|look up|google) (.+)$").captures(raw)?;
        let q = g.get(1)?.as_str();
        if re!(r"(?i)\b(?:my|finder|files?|documents?|folder|pdf|download[s]?|desktop|spotlight|this page|here|on|in|using|via|inside|across|compare)\b").is_match(q) {return None;}
        ("google", q)
    };
    let engine = match place.to_ascii_lowercase().replace(' ', "").as_str() {
        "wikipedia" => "Wikipedia",
        "github" => "GitHub",
        "amazon" => "Amazon",
        "youtube" | "utube" => "YouTube",
        "reddit" | "readit" => "Reddit",
        "bing" => "Bing",
        "duckduckgo" => "DuckDuckGo",
        "twitter" => "Twitter",
        "googlemaps" => "Google Maps",
        _ => "Google",
    };
    let query = query.trim().trim_matches(['"', '“', '”']);
    (!query.is_empty() && !re!(r"(?i)\b(?:my files|finder|spotlight|my documents|my downloads|this page|in my|then|and (?:open|search|click|tell|write|find|choose|show|send|compare))\b").is_match(query))
        .then(||(engine,query.to_owned()))
}

pub fn guard(raw: &str) -> Option<&'static str> {
    // Explicitly clicking the button named "Not Now" remains possible.
    if re!(r"(?i)^(?:please )?(?:click|press|tap)(?: on)? (?:the )?not now(?: button)?[.!?]*$")
        .is_match(raw.trim())
    {
        return None;
    }
    if raw.len() > 8192 || prompt_mode(raw).is_some() {
        return Some("deferred");
    }
    if negated(raw) {
        return Some("negated");
    }
    if prose(raw) && !dictated(raw) {
        return Some("deferred");
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn titles_and_dictated_words_refuse_nothing() {
        for raw in ["play Don't Stop Me Now", "play never gonna give you up", "type I never got the file", "search for songs you should not miss", "type I will be ten minutes late. See you at the station at eight",
                    "tell the login thread to fix the page and then test it on a small screen and on a big one and write down what changed", "create a folder called do not touch"] {
            assert_eq!(guard(raw), None, "{raw}");
        }
        for raw in ["don't play music", "play some jazz, no don't", "play the next song but not now", "open Notes, not now", "never open Mail", "type my name, actually scratch that", "search for shoes not now"] {
            assert_eq!(guard(raw), Some("negated"), "{raw}");
        }
    }

    use crate::{command_policy::prepare_command_plan, plan_after_model, PlannedAction as A};

    #[test]
    fn negative_and_deferred_speech_never_turn_into_shortcuts() {
        for text in [
            "skip opening Keynote for now",
            "leave the music alone",
            "not now",
            "please hold off on dimming the display",
            "no need to open my newest invoice",
            "turn the sound down, actually don't",
            "please do not install jq",
            "open Notes then never close Safari",
            "do not change the speaker volume",
            "this is my report. The volume of traffic is rising. The new battery will take longer.",
            "take down a prompt saying raise the display brightness",
            "compare prices on the first three pages",
        ] {
            let prep = prepare_command_plan(text.into());
            assert!(
                matches!(prep.actions.as_deref(), Some([A::AiQuery { .. }])),
                "{text}"
            );
            assert!(
                matches!(
                    plan_after_model(text.into()).actions.as_slice(),
                    [A::AiQuery { .. }]
                ),
                "{text}"
            );
        }
        for text in [
            "don't shuffle",
            "press Not Now",
            "play \"Never Say Never\"",
            "skip a track",
        ] {
            assert!(guard(text).is_none(), "{text}");
        }
    }

    #[test]
    fn explicit_site_and_query_are_bound_together() {
        for engine in [
            "Wikipedia",
            "GitHub",
            "YouTube",
            "Amazon",
            "Reddit",
            "Bing",
            "DuckDuckGo",
            "Google Maps",
        ] {
            for query in [
                format!("find me Night Sky on {engine}"),
                format!("search {engine} for Night Sky"),
            ] {
                assert_eq!(web(&query), Some((engine, "Night Sky".to_owned())));
            }
        }
        for text in [
            "find my tax pdf",
            "find me my recent files",
            "look up books in Finder",
            "search YouTube for cats then click download",
        ] {
            assert_eq!(web(text), None);
        }
    }
}
