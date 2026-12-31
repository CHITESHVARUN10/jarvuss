//! Resolve canonical fields from the source, never by generating new literals.
use crate::{alias, command_policy, open_target, system_volume, PlannedAction};
use regex::Regex;
use serde_json::{json, Value};
use std::sync::OnceLock;

macro_rules! re {
    ($pattern:literal) => {{
        static RX: OnceLock<Regex> = OnceLock::new();
        RX.get_or_init(|| Regex::new($pattern).expect("constant compact intent regex"))
    }};
}

pub(super) fn literal(raw: &str) -> &str {
    raw.trim()
        .trim_end_matches(['.', '!', '?', ','])
        .trim_matches(['"', '“', '”'])
        .trim()
}

pub(crate) fn clean(raw: &str) -> &str {
    let text = literal(raw);
    let prefix = re!(
        r"(?i)^(?:(?:hey jarvis|jarvis|hey|ok|okay|hmm+|alright|actually|just|finally|first|um+|uh+|well|so|please|now|and|then|also|can you|could you|would you|will you|would you mind|i want you to|i need you to|go ahead and)[ ,]+)+"
    );
    let suffix = re!(
        r"(?i)(?:[, ]+(?:please|for me|right now|now|thanks|thank you|buddy|if possible|would you|if you could|uh|um|if you can|okay))+$"
    );
    let text = prefix.find(text).map_or(text, |m| &text[m.end()..]);
    suffix.find(text).map_or(text, |m| &text[..m.start()])
}

pub(super) fn indirect(raw: &str) -> bool {
    let text = clean(raw);
    if re!(r"(?i)^(?:(?:i|we|she|he|they|someone|my (?:friend|brother|boss|sister|team|colleague)) (?:opened|changed|turned|played|already|made|created|closed|downloaded|just|discussed|talked|noticed|told|had|went|saw|use|used|heard|sang|read|checked|forgot|keep)\b|(?:the|that|my|our|his|her) .{1,55} (?:was|were|lasted|used to|is broken|has been)\b|what (?:is|are) the difference|what does .+ mean|why |how come |is there a way|would it be (?:safe|possible)|have you|did you|can you explain|should (?:we|i)|recommend |help me (?:choose|decide))").is_match(text){return true;}
    if re!(r"(?i)^(?:don['’]?t|do not) shuffle(?: (?:(?:the|my) )?(?:songs|music|playlist))?$")
        .is_match(text)
    {
        return false;
    }
    re!(r"(?i)^(?:no\b|never\b|don['’]?t\b|do not\b|avoid\b|please refrain|stop yourself|cancel\b|ignore (?:that|this|the)|forget (?:it|that)|leave .+ alone|not (?:now|you|to|for)|under no circumstances|whatever you do|without\b|hold off|refrain from|let[’']?s not|there(?: is|['’]s) no need|you (?:don['’]?t|do not|shouldn['’]?t|should not|mustn['’]?t|must not|needn['’]?t)|i (?:don['’]?t|do not|didn['’]?t|did not|never|was|will|can |might|already|just|said|told|asked|plan to|wanted to|am going to|am talking)|i['’]m (?:going|talking|using|trying|just)|i['’]ll |we['’]re |they['’]re |(?:she|he|they|we|you|someone|my (?:friend|colleague|brother|sister|boss)) (?:said|asked|told|wanted|should|can|could|will|was|were|mentioned|opened|closed|use|used|have|just)|how (?:can|do|would|should|did) (?:i|we|you)|how to |why |what (?:happens|if|does|would)|explain |tell me (?:why|how|about)|write |summari[sz]e |translate |describe |is it (?:true|possible|safe)|if |when i |suppose |imagine |remember (?:when|to)|remind me |send |pay |delete |remove |erase |type |click |post |share |purchase |transfer |uninstall )").is_match(text)
        || re!(r"(?i)\b(?:don['’]?t|do not|never|avoid|shouldn['’]?t|mustn['’]?t|not to|no need to) (?:ever |actually |please |just )?(?:open|play|close|pause|set|launch|run|start|quit|mute|unmute|change|search|turn|make|create|find|install|show|skip|lower|raise|increase|decrease|switch|touch|adjust|stop)\b").is_match(text)
}

pub(super) fn copy_key(label: &str) -> Option<&'static str> {
    match label {
        "file.create" | "folder.create" | "folder.open" | "media.play_playlist" => Some("name"),
        "media.play_song" => Some("title"),
        "web.search" => Some("query"),
        _ => None,
    }
}

pub(crate) fn app(raw: &str, exact: bool) -> Option<&'static str> {
    let lower = raw.to_ascii_lowercase();
    let s = format!(" {} ", lower.replace(['.', ',', '!', '?', '-'], " "));
    // Prefer longer aliases. If distinct applications were mentioned, refuse
    // to guess which one the user meant.
    static ALIASES: OnceLock<Vec<(&str, Vec<String>)>> = OnceLock::new();
    let aliases = ALIASES.get_or_init(|| [
        ("Google Chrome","chrome|google chrome|goggle chrome|crome|krome|google crome|chorme|chrome browser|googlechrom|google crow m|google crom|google krome|gugel chrome|chrome browzer|crow me|crom"),
        ("Visual Studio Code","vs code|v s code|visual studio code|visual code|vscode|vee ess code|vs cold|vee es code|v s cold|visual studio cold|visual studio coat"),
        ("GitHub Desktop","github desktop|git hub desktop"),
        ("Brave Browser","brave|brave browser|brwoser|breve|breif browser|brave brow sir|brave browzer|brave browse er|brayve"),
        ("Microsoft Edge","edge|ms edge|microsoft edge"),
        ("Spotify","spotify|spotifai|spot if i|spot if eye|spotty fi|spotty fly|spot a fly|spot ify|spot i fy|spot i fi|spotiffy|spot fy|spotty five|spot a fi|spot a five|spoti fy|spotifi|spottify|sportify|spotify app|spotty pie|spotty fire|spot a fie|spot if ai|spot i five|spotty phi|spot if he|spottyfy"),
        ("WhatsApp","whatsapp|whats app|what's app|what’s app|whats up|wats app|whatsap|what sap|whats up app|wats up|whatzapp"),
        ("System Settings","settings|system settings|system preferences"),
        ("Safari","safari|safary|saf ari|saffari|safri|safaree|safarai|sa fari|suh fari|so far ee|safari browser|saff ari|safaree|saf ari|sa far i"),
        ("Firefox","firefox|fire fox|mozilla firefox"),
        ("Finder","finder|fine der|find er|fynder"),("Calculator","calculator|calc"),
        ("Notes","notes|apple notes|notez"),("Calendar","calendar|calender|cal endar"),
        ("Messages","messages|imessage"),("Mail","mail|apple mail|mayl|male app"),("Music","music|apple music"),
        ("Photos","photos|fotos"),("Maps","maps"),("Terminal","terminal|ter minal"),
        ("Slack","slack|slak"),("Notion","notion"),("Zoom","zoom|zoom meetings"),("Discord","discord|dis cord|disk cord"),
        ("TextEdit","textedit|text edit"),("Preview","preview"),("Figma","figma"),("OBS","obs"),
        ("Microsoft Word","word|microsoft word"),("Microsoft Excel","excel"),("Microsoft Teams","teams"),
        ("Microsoft PowerPoint","powerpoint|power point"),("Telegram","telegram|tele gram|tell a gram"),("Arc","arc"),
        ("App Store","app store|appstore"),("Reminders","reminders"),("FaceTime","facetime|face time"),
        ("Keynote","keynote"),("Pages","pages"),("Numbers","numbers"),("Xcode","xcode|x code|ex code|x cold"),
        ("Activity Monitor","activity monitor"),("Clock","clock"),("Weather","weather"),
        ("Signal","signal"),("Obsidian","obsidian|ob sidian|ob sid ian"),
        ("Sublime Text","sublime text|sublime"),("Docker","docker"),("Podcasts","podcasts|apple podcasts"),
        ("Books","books|apple books"),("Contacts","contacts"),("Photo Booth","photo booth"),
        ("Freeform","freeform|free form"),("QuickTime Player","quicktime|quick time|quicktime player"),
        ("VLC","vlc"),("T3 Code","t3 code|t three code"),("Cursor","cursor"),
    ].into_iter().map(|(name, aliases)| (name, aliases.split('|').map(|a|format!(" {a} ")).collect())).collect());
    let mut found = None;
    for (name, terms) in aliases {
        if terms.iter().any(|alias| {
            if exact {
                s == *alias
            } else {
                s.contains(alias)
            }
        }) {
            if found.is_some() {
                return None;
            }
            found = Some(*name);
        }
    }
    found
}

pub(crate) fn number(text: &str) -> Option<i32> {
    let lower = text.to_ascii_lowercase();
    if lower.contains("three quarters") {
        return Some(75);
    }
    if lower.contains("one notch") || lower.contains("a notch") {
        return Some(10);
    }
    let words: Vec<_> = lower.split_whitespace().collect();
    for pair in words.windows(2) {
        if let Some(n) = system_volume::number(&pair.join(" ")) {
            return Some(n);
        }
    }
    if let Some(m) = re!(r"\b[0-9]{1,3}\b").find(text) {
        return m.as_str().parse().ok();
    }
    for word in words {
        if let Some(n) = system_volume::number(word) {
            return Some(n);
        }
    }
    if re!(r"(?i)\b(?:max|maximum|full)\b").is_match(text) {
        return Some(100);
    }
    if re!(r"(?i)\b(?:half|halfway)\b").is_match(text) {
        return Some(50);
    }
    None
}

fn location(raw: &str) -> String {
    let text = raw.to_ascii_lowercase();
    let mut text = text;
    for (heard, correct) in [
        ("down loads", "downloads"),
        ("down load s", "downloads"),
        ("dock you ments", "documents"),
        ("doc you ments", "documents"),
        ("doc u ments", "documents"),
        ("docu ments", "documents"),
        ("desk top", "desktop"),
        ("pick churs", "pictures"),
        ("pic tures", "pictures"),
        ("move ease", "movies"),
        ("moo vies", "movies"),
        ("pee dee eff", "pdf"),
        ("p d f", "pdf"),
        ("pee df", "pdf"),
    ] {
        if text.contains(heard) {
            text = text.replace(heard, correct);
        }
    }
    text
}

fn url_args(text: &str, browser: bool) -> Option<Value> {
    let target = re!(
        r"(?i)^(?:open(?: up)?|launch|fire up|pop open|go to|head to|take me to|navigate over to|navigate to|visit|load|show me|bring up|browse to|pull up) (?:the )?"
    );
    let rest = target.replace(text, "");
    let rest = rest.strip_prefix("site ").unwrap_or(&rest);
    if browser {
        if let Some(t) = open_target::parse_local_dev(text.to_ascii_lowercase()).or_else(|| {
            open_target::parse_open_in_browser(format!(
                "open {}",
                rest.replace(" inside ", " in ").replace(" using ", " in ")
            ))
        }) {
            return Some(json!({"url":t.url,"browser":t.browser}));
        }
        return None;
    }
    let rest = rest.trim_end_matches(" website").trim_end_matches(" site");
    let url = open_target::site_url(rest.to_owned())?;
    Some(json!({"url":url}))
}

pub(super) fn resolve(
    name: &str,
    raw: &str,
    words: &[String],
    span: impl FnOnce() -> Option<String>,
) -> Option<Value> {
    let text = clean(raw);
    let lower = if matches!(name, "files.query" | "folder.open" | "file.open_latest") {
        location(text)
    } else {
        text.to_ascii_lowercase()
    };
    let args = match name {
        "app.open" | "app.close" => {
            let name = app(text, false)
                .map(String::from)
                .or_else(|| alias::known_name(text))?;
            json!({"name":name})
        }
        "url.open" | "url.open_in" => return url_args(text, name == "url.open_in"),
        "display.brightness_set" | "display.contrast_set" | "volume.set" => {
            let level = number(text).filter(|n| (0..=100).contains(n))?;
            json!({"level":level})
        }
        "display.brightness_up"
        | "display.brightness_down"
        | "display.contrast_up"
        | "display.contrast_down"
        | "volume.up"
        | "volume.down" => {
            let by = number(text).unwrap_or(10);
            if by > 100 {
                return None;
            }
            json!({"by":by})
        }
        "files.query" => {
            let mut request = lower
                .replace("folder count", "count folders")
                .replace("subdirectories", "subfolders")
                .replace("tally up", "count")
                .replace("tally", "count")
                .replace("freshest", "newest")
                .replace("most recently", "newest")
                .replace("the longest", "oldest")
                .replace("there longest", "oldest")
                .replace("most space", "largest")
                .replace("saved last", "newest")
                .replace("how much room", "total size")
                .replace("how much disk room", "total size")
                .replace("disk usage", "total size")
                .replace("combined size", "total size")
                .replace("folder names", "folders")
                .replace("enumerate subdirectories", "list folders")
                .replace("how big are", "total size of")
                .replace("combined storage used by", "total size of")
                .replace("how many bytes are used by", "total size of");
            if request.contains("last saved file") {
                request = request.replace("last saved file", "newest file");
            }
            let PlannedAction::FileQuery { query: mut q } = command_policy::file_query(&request)?
            else {
                return None;
            };
            // Folder names such as Pictures and Movies are locations,
            // not implicit extension filters on all files in the folder.
            if matches!(q.folder.as_str(), "pictures" | "movies") {
                if let Some(PlannedAction::FileQuery { query: other }) =
                    command_policy::file_query(&request.replace(&q.folder, "downloads"))
                {
                    q.ext = other.ext;
                }
            }
            json!({"op":q.op,"folder":q.folder,"ext":q.ext})
        }
        "file.open_latest" => {
            let folder = re!(r"\b(?:documents|downloads|pictures|movies|music|desktop)\b")
                .find(&lower)?
                .as_str();
            json!({"folder":folder})
        }
        "install.preview" => {
            let package = re!(r"^(?:brew (?:install|add)|install|instal|fetch|grab|add|download|pull down|get|preview (?:install|installing|installation of)) (?:the package )?([a-z0-9_-]+)(?: installed)?(?: (?:via|with|using|through|from) (?:homebrew|brew))?$").captures(&lower)?;
            json!({"package":&package[1],"source":"homebrew"})
        }
        "web.search" => {
            if let Some((engine, query)) = crate::speech_policy::web(text) {
                return Some(json!({"engine":engine,"query":query}));
            }
            let engine = if re!(r"\b(?:youtube|you tube|u tube)\b").is_match(&lower) {
                "YouTube"
            } else if re!(r"\bwiki ?pedia\b").is_match(&lower) {
                "Wikipedia"
            } else if re!(r"\bgit ?hub\b").is_match(&lower) {
                "GitHub"
            } else if re!(r"\bduck ?duck ?go\b").is_match(&lower) {
                "DuckDuckGo"
            } else if words.iter().any(|s| s == "amazon") {
                "Amazon"
            } else if words.iter().any(|s| s == "bing") {
                "Bing"
            } else if words.iter().any(|s| s == "reddit") {
                "Reddit"
            } else {
                "Google"
            };
            let query = span().filter(|s| !s.is_empty())?;
            json!({"engine":engine,"query":query})
        }
        _ if copy_key(name).is_some() => {
            let key = copy_key(name)?;
            let mut value = if name == "folder.open" {
                re!(r"(?i)^(?:open|go to|show|bring up|take me to|pull up) (?:(?:my|the) )?(?:folder )?(documents|downloads|pictures|music|desktop|movies)(?: folder| directory)?$").captures(&lower).map(|c|c[1].to_string()).or_else(span)?
            } else {
                span().filter(|s| !s.is_empty())?
            };
            if name == "folder.open"
                && matches!(
                    value.to_ascii_lowercase().as_str(),
                    "documents" | "downloads" | "pictures" | "music" | "desktop" | "movies"
                )
            {
                value.make_ascii_lowercase();
            }
            json!({(key):value})
        }
        _ => json!({}),
    };
    Some(args)
}

/// Require an explicit cue before changing an otherwise ambiguous class.
pub(super) fn disambiguate<'a>(name: &'a str, raw: &str) -> &'a str {
    let text = clean(raw);
    if crate::speech_policy::negated(raw)
        || crate::speech_policy::prompt_mode(raw).is_some()
        || indirect(raw)
    {
        return "ai.query";
    }
    if re!(r"(?i)^(?:don['’]?t|do not) shuffle(?: (?:(?:the|my) )?(?:songs|music|playlist))?$")
        .is_match(text)
    {
        return "media.shuffle";
    }
    if re!(r"(?i)^(?:search|look in|scan|hunt through|dig through) (?:my |the )?(?:local |mac )?(?:folders|files|finder|downloads|documents) for ").is_match(text) {
        return "files.search";
    }
    if re!(r"(?i)^(?:open|launch) (?:my |the )?(?:very )?(?:newest|latest|last saved|most recent|freshest) (?:saved )?file (?:in|inside|under|from|on) ").is_match(text){return "file.open_latest";}
    if re!(r"(?i)^(?:un ?pause|un paws|resume|unfreeze) (?:the |my )?(?:music|song|playback|track|audio|tunes)$").is_match(text){return "media.play";}
    if re!(r"(?i)^(?:fetch|grab|download|add|get|pull down|install|brew install) [a-z0-9_-]+(?: installed)? (?:via|with|through|from|using) (?:homebrew|brew)$").is_match(text){return "install.preview";}
    if re!(r"(?i)^(?:open|go to|show|bring up|take me to|pull up) (?:(?:my|the) )?(?:folder )?(?:documents|downloads|pictures|music|desktop|movies)(?: folder| directory)$").is_match(&location(text)){return "folder.open";}
    if crate::speech_policy::web(text).is_some() {
        return "web.search";
    }
    if re!(r"(?i)^(?:open|show|visit|load|fire up|launch|head to|pull up|navigate over to|go to|browse to|bring up|navigate to|take me to) (?:https?://|www\.|localhost[:.]|[a-z0-9-]+\.[a-z]{2,})").is_match(text) {
        return if re!(r"(?i) (?:in|inside|using|on|with) ").is_match(text) {"url.open_in"} else {"url.open"};
    }
    if let Some(c) = re!(r"(?i)^(open(?: up)?|launch|start|run|switch to|fire up|pull up|bring up|go to|jump into|let me see|show me|pop open|start up|boot up|load|focus|close|quit|exit|terminate|shut down|shut|close down|close out of|kill) (?:the )?(.+?)(?: app| application)?$").captures(text) {
        let close = matches!(c[1].to_ascii_lowercase().as_str(),"close"|"quit"|"exit"|"terminate"|"shut down"|"shut"|"close down"|"close out of"|"kill");
        let target = &c[2];
        if app(target,true).is_some() {
            return if close {"app.close"} else {"app.open"};
        }
        if !close {
            if re!(r"(?i) (?:settings|preferences|pane)$").is_match(target) && command_policy::settings(text).is_some() {
                return "settings.open";
            }
            if re!(r"(?i)^folder (?:named |called )?\S").is_match(target) {
                return "folder.open";
            }
            if open_target::site_url(target.to_owned()).is_some() && !target.contains("://") {
                return "url.open";
            }
        }
    }
    name
}
