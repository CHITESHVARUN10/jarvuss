//! The model never supplies an opcode, application, query or number. Bind a
//! single complete phrase for the nominated family, otherwise delegate.
use crate::desktop::DesktopCommand;
use crate::local_search::{SearchDate, SearchKind, SearchMode, SearchRequest};
use crate::{
    DisplayAction as D, MediaAction as M, PlannedAction as A, SafetyVerdict, VolumeAction as V,
};
use regex::Regex;
use std::sync::OnceLock;

// Separate from the shared rule cache. Cold compilation on the speculative
// worker must not hold up the exact planner's regexes.
macro_rules! pattern {
    ($s:literal) => {{
        static RE: OnceLock<Regex> = OnceLock::new();
        RE.get_or_init(|| Regex::new($s).expect("constant route pattern"))
    }};
}

/// Explicit speech boundaries precede statistical classification. A policy
/// override still needs independent 0.90 model agreement to bind an action.
pub fn classify<'a>(guess: &'a str, raw: &str) -> (&'a str, Option<&'static str>) {
    use crate::speech_policy as speech;
    let lower = raw.trim().to_lowercase().replace('’', "'");
    if let Some(mode) = speech::prompt_mode(raw) {
        return ("prompt", Some(mode));
    }
    if speech::prose(raw) || pattern!(r"\b(?:how (?:do|would|should|can|could) i|how to|why|teach me|give me advice|explain|and (?:email|summari[sz]e|tell|report|recommend|write|send|check|choose)|then (?:go|open|check|tell|close|read|click)|command prompt|password prompt|prompt engineering|what is a prompt|(?:reset|clear|delete|dismiss|edit|explain|copy|improve|evaluate|read) (?:the|this|that|my) prompt)\b").is_match(&lower) {
        return ("assistant", None);
    }
    if speech::negated(raw) {
        return (
            if guess == "assistant" || lower.contains("instead") {
                "assistant"
            } else {
                "ignore"
            },
            None,
        );
    }
    if guess == "prompt" {
        return if lower.contains("prompt") {
            (
                "prompt",
                Some(if lower.contains("saying") || lower.contains(':') {
                    "inline"
                } else {
                    "record"
                }),
            )
        } else {
            ("assistant", None)
        };
    }
    if pattern!(r"\b(?:search|look up|find|locate|look for)\b").is_match(&lower)
        && !matches!(guess, "ignore")
    {
        if pattern!(r"\b(?:on|in|via|using|search) (?:google|you ?tube|amazon|wiki ?pedia|git ?hub|bing|reddit|duck ?duck ?go)\b").is_match(&lower) {
            return ("search_web",None);
        }
        if pattern!(
            r"\b(?:find my|locate my|my files|this mac|my downloads|in finder|find me my)\b"
        )
        .is_match(&lower)
        {
            return ("search_files", None);
        }
        if pattern!(r"\b(?:find me|look up reviews (?:of|for)|near me|tickets to|for sale)\b")
            .is_match(&lower)
            && !pattern!(r"\b(?:here|spotlight|page|files?|folders?|pdf|my|in this|on this)\b")
                .is_match(&lower)
        {
            return ("search_web", None);
        }
    }
    (guess, None)
}

pub fn bind(label: &str, confidence: f64, raw: &str, kind: &str, app: &str) -> Option<Vec<A>> {
    if !(0.90..=1.0).contains(&confidence)
        || raw.len() > 512
        || raw.contains(['\n', '\r', ';'])
        || crate::speech_policy::prose(raw)
        || crate::speech_policy::prompt_mode(raw).is_some()
        || (label != "ignore" && crate::speech_policy::negated(raw))
        || matches!(
            label,
            "prompt" | "assistant" | "search_unclear" | "search_spotlight"
        )
    {
        return None;
    }
    let lower = raw.to_lowercase().replace('’', "'");
    let words = lower.trim().trim_end_matches(['.', '!', '?']).trim();
    let words = pattern!(r"^(?:(?:jarvis|um+|uh+|hmm+|hey|please|okay|ok|alright|just|now|so|actually|can you|could you|will you|would you mind|would you|go ahead and|i (?:want|need) you to)[ ,]+)+").replace(words, "");
    let text = pattern!(r"(?:[, ]+(?:right now|for me|please|thanks|now|okay|if possible|if you can|if you could))+$").replace(&words, "");
    let text = text.trim();
    if text.is_empty() || pattern!(r"\b(and|then|but|also|after|before|instead|unless|until|if|or|except|while|when|first do|actually|however|because|rather)\b").is_match(text) {
        return None;
    }
    if label == "ignore" {
        // Avoid silently discarding a question, correction or follow-up.
        let directed_elsewhere = pattern!(
            r"^(?:(?:do not|don't|dont|never|avoid|no need to|there is no need to|you (?:don't have to|don't need to|shouldn't|must not|really shouldn't)|i (?:don't want you to|don't need you to|didn't ask you to|did not ask you to|never asked to|wasn't asking you to|already|was going to|usually|might|was talking to)|(?:he|she|they) (?:said|asked|told|wanted)) .+|i (?:can|will) .+ myself|i'll .+ (?:myself|later)|never ?mind|forget (?:it|that)|ignore that|not (?:you|for you)|leave it alone|cancel that|i'm on the phone)$"
        );
        return (directed_elsewhere.is_match(text)
            && !pattern!(r"\b(why|what|how|explain|tell|remind)\b").is_match(text))
        .then(Vec::new);
    }
    if !matches!(crate::validate_raw(raw), SafetyVerdict::Allowed)
        || crate::validate_command(raw).is_none()
    {
        return None;
    }
    let check = match label {
        "search_files" if text.starts_with("find my ") => &text[8..],
        "display" => text
            .strip_prefix("turn down my ")
            .or_else(|| text.strip_prefix("turn up my "))
            .unwrap_or(text),
        _ => text,
    };
    if pattern!(r"\b(not|don'?t|no|never|without|avoid|forget|cancel|send|pay|transfer|purchase|buy|passwords?|passcode|code|pin|otp|sign|secret|token|submit|confirm|delete|remove|trash|erase|post|share|click|type|enter|press|install|run|execute|copy|email|message|private|my|who|which|where|why|how|tell|show|write|explain|compare|summarize|best|read|choose|decide|should)\b").is_match(&check.replace("my files", "files").replace("my mac", "mac").replace("my computer", "computer")) {
        return None;
    }
    let action = match label {
        "apps" => {
            let captures = pattern!(r"^(?:open(?: up)?|launch|start|bring up|pull up|fire up|boot up|switch (?:over )?to|jump (?:into|to)|pop open|focus|go (?:to|into)|take me to|get me|load) (?:the )?([a-z0-9 ]+?)(?: app)?(?: open)?$").captures(text)?;
            A::OpenApp {
                name: crate::alias::known_name(&captures[1])?,
            }
        }
        "volume" => {
            let action = match text {
                "mute my mac" | "mute mac" | "mute the mac" | "mute my computer" | "mute the computer" | "mute the sound" | "sound off" | "silence the speakers" | "mute the speakers" | "cut the sound" | "mute it" | "mute" => V::Mute,
                "bring the sound back" | "sound on" | "unmute my mac" | "unmute the mac" | "unmute the sound" | "un mute" | "unmute" | "turn sound back on" => V::Unmute,
                _ if pattern!(r"^(?:(?:make (?:it|this|the sound|the audio|the speakers) )?(?:a (?:bit|little|tad) )?(?:louder|more volume)|(?:boost|raise|crank up|turn up|bump up) (?:the )?(?:volume|sound|audio)|(?:turn|bump|crank) (?:the )?(?:volume|audio|sound|it) up)(?: a (?:bit|notch|little))?$").is_match(text) => V::Increase { by: 5 },
                _ if pattern!(r"^(?:(?:make (?:it|this|the sound|the audio|the speakers) )?(?:a (?:bit|little|tad) )?(?:quieter|softer|less volume)|(?:drop|lower|turn down|dial down|reduce) (?:the )?(?:volume|sound|audio)|(?:turn|bring|dial) (?:the )?(?:volume|audio|sound|it) down)(?: a (?:bit|notch|little))?$").is_match(text) => V::Decrease { by: 5 },
                _ => return None,
            };
            A::VolumeControl { action }
        }
        "display" => {
            let text = pattern!(r" (?:a little|slightly|a bit|a notch)$").replace(text, "");
            let text = text.as_ref();
            let action = match text {
                "the screen is too dark" | "this is too dark" | "it is too dark"
                | "turn up my display brightness"
                | "turn up the display brightness"
                | "bring the brightness up"
                | "turn the brightness up"
                | "raise the screen brightness"
                | "turn the screen up"
                | "brighten the display"
                | "brighten the monitor"
                | "brighten this display"
                | "raise brightness"
                | "raise the brightness"
                | "increase brightness"
                | "increase the brightness"
                | "make the display brighter"
                | "brighten my screen"
                | "turn up the brightness"
                | "make the screen brighter"
                | "brightness up"
                | "brighten this"
                | "brighten the screen"
                | "make it brighter"
                | "a little brighter"
                | "a bit brighter"
                | "boost brightness" => D::IncreaseBrightness { by: 5 },
                "the screen is too bright" | "the screen is too bright, turn it down" | "the display is too bright" | "it is too bright"
                | "turn down my display brightness"
                | "turn down the display brightness"
                | "bring the brightness down"
                | "turn the brightness down"
                | "turn the screen down"
                | "dim the monitor"
                | "make the display dimmer"
                | "make the screen dimmer"
                | "lower the brightness"
                | "turn down the brightness"
                | "decrease brightness"
                | "brightness down"
                | "make the display darker"
                | "dim this"
                | "dim it"
                | "dim the display"
                | "dim the screen"
                | "make it dimmer"
                | "a bit dimmer"
                | "a little dimmer"
                | "darken the display" => D::DecreaseBrightness { by: 5 },
                _ => return None,
            };
            A::DisplayControl { action }
        }
        "media" => {
            let action = match text {
                "skip this song" | "skip a track" | "another song" | "next track" | "next song"
                | "go forward a song" => M::NextTrack,
                "back a track" | "go back one song" | "back one song" | "go back one track" | "back a song" | "go back a song" | "previous track"
                | "previous song" => M::PreviousTrack,
                "pause playback" | "pause that" | "pause this" | "stop the music" | "pause the music" | "pause it" | "paws the music"
                | "hit pause" | "pause" => M::Pause,
                "unpause" | "carry on playing" | "keep playing" | "play again" | "start playing again" | "hit play" | "resume playback" | "continue playing"
                | "resume the music" | "resume" => M::Play,
                _ => return None,
            };
            A::MediaControl { action }
        }
        "tabs" if kind == "browser" => desktop(
            match text {
                "open a new tab"
                | "open a fresh tab"
                | "another tab"
                | "one more tab"
                | "give me another tab"
                | "give me a new tab"
                | "make a new tab"
                | "create a tab"
                | "pop open a tab"
                | "open a blank tab"
                | "new tab" => "tab.new",
                "next tab"
                | "one tab to the right"
                | "forward one tab"
                | "go one tab over"
                | "move over one tab" => "tab.next",
                "previous tab"
                | "one tab to the left"
                | "back one tab"
                | "take me back a tab"
                | "go back a tab" => "tab.previous",
                _ => return None,
            },
            0,
        ),
        "window" => {
            let op = match text {
                "make the window full size" | "make this window fill the screen" | "make the window fill the screen" | "make this window bigger" | "make this window full size" | "maximize this window" | "maximise this window" => {
                    "window.maximize"
                }
                "minimize this window" | "minimise this window" => "window.minimize",
                "center the window" | "center this window" | "put this window in the middle" => {
                    "window.center"
                }
                _ => {
                    let g = pattern!(r"^(?:put|move|snap|dock|tile|align|stick|shift|pin) (?:the |this )?window (?:(?:on|to) )?(?:the )?(left|right|top|bottom)(?: half| side)?$").captures(text)?;
                    match &g[1] {
                        "left" => "window.left",
                        "right" => "window.right",
                        "top" => "window.top",
                        "bottom" => "window.bottom",
                        _ => return None,
                    }
                }
            };
            desktop(op, 0)
        }
        "scroll" => match text {
            "back to the top" | "scroll to the top" | "return to the top" => {
                desktop("scroll.top", 0)
            }
            "scroll to the end" | "scroll to the bottom" | "go to the bottom of the page" => {
                desktop("scroll.bottom", 0)
            }
            _ => {
                let g = pattern!(r"^(?:scroll|scroll the page|scroll it|slow|skroll|stroll|scrawl|school|move the page|nudge the page|slide the page|roll|move|go)(?: a little)? (up|down)(?:wards)?( a little| a bit| slightly| a notch| the page| on this page)?$").captures(text)?;
                desktop(
                    if &g[1] == "up" {
                        "scroll.up"
                    } else {
                        "scroll.down"
                    },
                    if pattern!(r"little|bit|slightly|notch|nudge").is_match(text) {
                        1
                    } else {
                        3
                    },
                )
            }
        },
        "search_files"
            if pattern!(
                r"^find my [a-z0-9]+(?: [a-z0-9]+){0,5} (?:pdf|file|document|spreadsheet)$"
            )
            .is_match(text) =>
        {
            A::SearchFiles {
                request: crate::local_search::search(text)?,
            }
        }
        "search_web" | "search_files" | "search_here" => search(text, label, kind, app)?,
        _ => return None,
    };
    matches!(crate::validate_action(&action), SafetyVerdict::Allowed).then(|| vec![action])
}

fn desktop(op: &str, value: i32) -> A {
    A::Desktop {
        command: DesktopCommand {
            op: op.into(),
            target: String::new(),
            place: String::new(),
            value,
        },
    }
}

// Only a literal query, never free typing. Require independent agreement on
// destination. No generic address-bar fallback for a page or app search.
fn search(text: &str, label: &str, kind: &str, app: &str) -> Option<A> {
    if label == "search_web" && !pattern!(r"\b(?:account|bank|login|contacts?|address|history|payment|card|credentials?|private|email|chats?|notes?|password|secret|passphrase|phone|messages?|token|finder|spotlight|documents?|photos?|my|me on)\b").is_match(text) {
        if let Some((engine, query)) = crate::speech_policy::web(text) {
            if query.len() <= 120 && !query.contains(['/', '@', ':', '?', '='])
                && !(engine == "Google" && text.starts_with("look up ") && !text.contains("reviews") && !text.ends_with("on google") && kind != "browser") {
                return Some(A::SearchWeb {engine:engine.into(), query});
            }
        }
    }
    let captures = pattern!(r"^(?:search (?:in )?(finder|my files|google|the web|the internet|here) for|do a search for|(?:look up|look for|find|search up|search|try searching|try to find|query|locate)(?: for)?|google) (.+?)(?: (?:in|on|using|via|with) (finder|my files|google|the web|the internet)| (online|here))?$").captures(text)?;
    if (captures.get(1).is_some() || text.starts_with("google "))
        && (captures.get(3).is_some() || captures.get(4).is_some())
    {
        return None;
    }
    let destination = captures
        .get(1)
        .or_else(|| captures.get(3))
        .or_else(|| captures.get(4))
        .map(|m| m.as_str());
    let expected = match destination {
        Some("finder" | "my files") => "search_files",
        Some("google" | "the web" | "the internet" | "online") => "search_web",
        Some("here") => "search_here",
        _ if text.starts_with("google ") => "search_web",
        _ => match kind {
            "finder" => "search_files",
            "browser" => "search_web",
            "chat" | "music" | "other" => "search_here",
            _ => return None,
        },
    };
    let query = &captures[2];
    if label != expected || !pattern!(r"^[a-z][a-z0-9]*(?: [a-z0-9]+){0,4}$").is_match(query)
        || pattern!(r"\b(bank|payment|account|card|passphrase|credential|email|contacts?|chats?|messages?|texts?|history|notes?|desktop|dropbox|icloud|bing|duckduckgo|brave|firefox|in|on|via|with|using|from|within|for|about|at|through|across|inside|over|under|around|it|this|that|something|somewhere|anything|anywhere|here|there|wherever|app|page|spot|spotlight|finder|browser|chrome|safari|google|youtube|web|online|internet|files?|folders?|documents?|downloads|pdf|computer|mac|disk|drive|local|spotify|mail|slack|open|play|close|check|go|search|find|me)\b").is_match(query) {
        return None;
    }
    match label {
        "search_files" => Some(A::SearchFiles {
            request: SearchRequest {
                query: query.into(),
                mode: SearchMode::Name,
                kind: SearchKind::Any,
                scopes: vec![],
                date: SearchDate::Any,
                added: false,
                minimum_bytes: 0,
                maximum_bytes: 0,
            },
        }),
        "search_web" => Some(A::SearchWeb {
            engine: "Google".into(),
            query: query.into(),
        }),
        "search_here" if kind == "chat" && app.eq_ignore_ascii_case("WhatsApp") => {
            Some(A::Desktop {
                command: DesktopCommand {
                    op: "chat.search".into(),
                    target: query.into(),
                    place: "WhatsApp".into(),
                    value: 0,
                },
            })
        }
        _ => None,
    }
}
