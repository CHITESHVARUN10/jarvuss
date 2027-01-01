//! Shared native command contract. Names come from the original utterance,
//! never from generated model arguments. macOS effects remain in Swift.
use crate::{actions::{MediaAction, PlannedAction as A}, local_search, open_target, shuffle, workspace};
use crate::text_policy::{captures, has};

#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct FileQuery { pub op: String, pub folder: String, pub ext: String }

pub fn settings(raw: &str) -> Option<String> {
    let clean = local_search::clean_search_text(raw.to_owned());
    let g = captures(r"(?i)^(?:open|show|go to|take me to) (?:me )?(?:the )?(.+?) (?:settings|preferences|pane)$", &clean)?;
    let name = g[0].to_lowercase().replace("wi-fi", "wifi");
    let name = match name.as_str() {
        "display" | "brightness" => "displays", "audio" | "volume" => "sound",
        "notification" => "notifications", "privacy and security" | "privacy & security" | "security" => "privacy",
        "software update" | "updates" => "software_update", _ => &name,
    };
    ["bluetooth","wifi","network","sound","displays","keyboard","mouse","trackpad","accessibility","privacy","microphone","battery","notifications","storage","software_update","spotlight","general"]
        .contains(&name).then(|| name.to_owned())
}

#[uniffi::export]
pub fn parse_settings(raw: String) -> Option<String> { settings(&raw) }

#[uniffi::export]
pub fn parse_file_query(raw: String) -> Option<A> { file_query(&raw) }

pub fn file_query(raw: &str) -> Option<A> {
    if crate::text_policy::is_long(raw) { return None; }
    let text = raw.trim().to_lowercase();
    let folders = ["downloads","download","documents","docs","desktop","pictures","photos","images","movies","videos","music"];
    // "Title", "dock" and "a file format" hold these words by chance.
    let says = |word: &str| has(&format!(r"\b{word}s?\b"), &text);
    // "A better title for this document" and "what this document says" are about what is open.
    if has(r"\b(?:this|that) (?:file|document|doc|pdf|picture|image|photo|presentation|spreadsheet|video)\b|\b(?:title|name|caption|summary|idea|description) for\b", &text) { return None; }
    let has_folder = folders.iter().any(|f| says(f)) || text.contains("home folder") || text.contains("home directory");
    if !(has_folder || ["file","folder","pdf","ppt","doc","spreadsheet","image","photo"].iter().any(|w| says(w)))
        || text.starts_with("open app ") || text.contains("youtube") || text.contains("google search") { return None; }
    let mut ext = "";
    for extension in ["pdf","pptx","ppt","docx","doc","xlsx","xls","csv","txt","md","json","png","jpg","jpeg","gif","heic","mp4","mov","mp3","zip","swift","py"] {
        if has(&format!(r"\b{}\b", extension), &text) { ext = match extension { "ppt" => "pptx", "doc" => "docx", "xls" => "xlsx", "jpeg" => "jpg", _ => extension }; break; }
    }
    if ext.is_empty() {
        for (pattern, extension) in [(r"\b(image|images|photo|photos|picture|pictures)\b","png"),(r"\b(spreadsheet|spreadsheets)\b","xlsx"),(r"\b(presentation|presentations|deck|decks|slides)\b","pptx"),(r"\b(video|videos|movie|movies)\b","mp4")] {
            if has(pattern, &text) { ext = extension; break; }
        }
    }
    let folder = folders.iter().find(|f| says(f)).copied().unwrap_or(if text.contains("home folder") || text.contains("home directory") { "home" } else { "downloads" });
    let wants_folders = has(r"\b(folders|subfolder|subfolders|directories|directory)\b", &text) || text.contains("how many folder ") || text.contains("number of folder ");
    let open = text.starts_with("open ") || text.starts_with("show me ") || text.contains("open the ");
    let newest = has(r"\b(latest|newest|recent|recently|last)\b", &text);
    let oldest = has(r"\b(oldest|earliest|first)\b", &text);
    let op = if open && newest { "openNewest" }
    else if open && oldest { "openOldest" }
    else if text.contains("how many") || text.contains("number of") || text.starts_with("count ") || text.contains("count the") || text.contains("total number") { if wants_folders { "countFolders" } else { "count" } }
    else if has(r"\b(biggest|largest|heaviest)\b", &text) { "largest" }
    else if ["how much space","total size","size of all","take up","total space"].iter().any(|s| text.contains(s)) { "totalSize" }
    else if has(r"\b(oldest|earliest)\b", &text) { "oldest" }
    else if has(r"\b(latest|newest|recent|recently)\b", &text) { "newest" }
    else if ["list ","show ","tell me ","what ","which ","give me "].iter().any(|s| text.starts_with(s)) || text.contains("name of") { if wants_folders { "listFolders" } else { "list" } }
    else { return None; };
    Some(A::FileQuery { query: FileQuery { op: op.into(), folder: folder.into(), ext: ext.into() } })
}

pub fn shuffle_action(raw: &str) -> Option<A> {
    let s = shuffle::parse(raw)?;
    Some(A::MediaControl { action: match s.target {
        shuffle::ShuffleTarget::Current => MediaAction::SetShuffle { enabled: s.enabled },
        shuffle::ShuffleTarget::Liked => MediaAction::PlayLikedWithShuffle { enabled: s.enabled },
        shuffle::ShuffleTarget::Playlist => MediaAction::PlayPlaylistWithShuffle { name: s.name, enabled: s.enabled },
    } })
}

fn compound(raw: &str) -> bool {
    // Conjunctions in names remain literal; only a new action starts a clause.
    crate::text_policy::rx(r"(?i)\b(?:and|then|also)\s+(?:open|close|play|pause|set|search|find|launch|quit|create|increase|decrease|turn|mute|unmute)\b")
        .find_iter(raw).flatten().any(|m| crate::planner::outside_quotes(raw, m.start()))
}

pub fn negated_action(raw: &str) -> bool {
    let verbs = crate::planner::ACTION_VERBS.join("|");
    // "I don't want you to turn it down", "no need to open Chrome", "avoid raising the volume".
    let more = format!("{verbs}|install|uninstall|delete|remove|change|raise|lower|dim|send|click|type|move|scroll|switch");
    has(&format!(r"(?i)^(?:please\s+)?(?:don't|don’t|do not|never|not to|without)\s+(?:ever\s+)?(?:{verbs}|install|uninstall)\b"), raw.trim())
        || has(&format!(r"(?i)^(?:please\s+)?(?:i (?:don['’]?t|do not|never) (?:want|need)(?: you)? to|(?:there(?:['’]s| is) )?no need to|(?:you )?(?:don['’]?t|do not) (?:need|have) to|you (?:should not|shouldn['’]?t|must not|mustn['’]?t))\s+(?:{more})\b"), raw.trim())
        || has(r"(?i)^(?:please\s+)?avoid \w+ing\b", raw.trim())
}

pub fn native_single(raw: &str) -> Option<A> {
    if negated_action(raw) { return None; }
    if let Some(action) = crate::desktop::parse(raw) { return Some(action); }
    if let Some(pane) = settings(raw) { return Some(A::OpenSettings { pane }); }
    if let Some(selection) = local_search::selection(raw) { return Some(A::FileResult { selection }); }
    if let Some(request) = local_search::search(raw) { return Some(A::SearchFiles { request }); }
    if let Some(volume) = crate::system_volume::parse(raw) { return Some(volume); }
    if let Some(shuffle) = shuffle_action(raw) { return Some(shuffle); }
    if let Some(name) = shuffle::spotify_playlist_name(raw.to_owned()) { return Some(A::MediaControl { action: MediaAction::PlayPlaylist { name } }); }
    if compound(raw) { return None; }
    // Transport directions ("play the next song") must precede the generic
    // play-title rule, which would otherwise treat "next song" as a song name.
    if let Some(transport) = crate::planner::transport_action(raw) { return Some(transport); }
    if let Some(liked) = crate::planner::liked_songs_action(raw) { return Some(liked); }
    for (pattern, engine) in [
        (r"(?i)^search (?:on )?youtube for (.+)$", "YouTube"), (r"(?i)^youtube search for (.+)$", "YouTube"),
        (r"(?i)^search google for (.+)$", "Google"), (r"(?i)^google (.+)$", "Google"),
        (r"(?i)^search (?:on )?(?:the )?(?:web|internet) for (.+)$", "Google"),
        (r"(?i)^search for (.+)$", "Google"), (r"(?i)^search (.+?) (?:on|in) youtube[.!?]*$", "YouTube"),
        (r"(?i)^search (.+?) (?:on|in) (?:google|brave|the web|the internet)[.!?]*$", "Google")
    ] {
        if let Some(g) = captures(pattern, raw.trim()) {
            let query = g[0].trim().trim_end_matches(['.', '?', '!']).trim().to_owned();
            if !query.is_empty() { return Some(A::SearchWeb { engine: engine.into(), query }); }
        }
    }
    if let Some(q) = file_query(raw) { return Some(q); }
    if let Some(target) = open_target::parse_open_in_browser(raw.to_owned()).or_else(|| open_target::parse_local_dev(raw.to_lowercase())) {
        return Some(A::OpenUrlInBrowser { url: target.url, browser: target.browser });
    }
    // Explicit literals take precedence over normalization and model decoding.
    for (pattern, family) in [(r"(?i)^create (?:a |an )?file (?:named |called )?(.+)$", "file"), (r"(?i)^create (?:a |an )?folder (?:named |called )?(.+)$", "folder"), (r"(?i)^open folder (.+)$", "open_folder")] {
        if let Some(g) = captures(pattern, raw.trim()) {
            let name = g[0].trim().trim_matches('"').to_owned();
            if name.is_empty() { return None; }
            return Some(match family { "file" => A::CreateFile { name }, "folder" => A::CreateFolder { name }, _ => A::OpenFolder { path: name } });
        }
    }
    if crate::desktop::voice_message(raw.trim()).is_some() { return None; }
    if let Some(g) = captures(r"(?i)^play\s+(?:the song\s+|song\s+)?(.+?)(?:\s+(?:on|in|from)\s+spotify)?[.!?]*$", raw.trim()) {
        let name = g[0].trim().trim_matches('"');
        if !name.is_empty() && (g[0].trim().starts_with('"') || !crate::planner::media_content_tokens(raw).is_empty()) && !has(r"(?i)\b(playlist|liked|shuffle)\b|^(?:the |a )?(?:role|part) of\b|^(?:devil's advocate|along with)\b", name)
            && !["a song","the song","song","music","some music","something","a track","songs","some songs"].contains(&name.to_lowercase().as_str()) {
            return Some(A::MediaControl { action: MediaAction::PlaySong { name: name.to_owned() } });
        }
    }
    if let Some(g) = captures(r"(?i)^open\s+(https?://\S+)$", raw.trim()) { return Some(A::OpenUrl { url: g[0].clone() }); }
    None
}

#[uniffi::export]
pub fn native_command(raw: String) -> Option<Vec<A>> {
    if !matches!(command_safety(raw.clone()), crate::safety::SafetyVerdict::Allowed) { return None; }
    if let Some(actions) = crate::desktop::plan(&raw) { return Some(actions); }
    let parts = workspace::workspace_parts(raw.clone());
    if parts.iter().any(|p| p.request.is_some()) {
        return workspace_actions(parts);
    }
    native_single(&raw).map(|a| vec![a])
}

fn workspace_command_plan(raw: &str) -> Option<Vec<A>> {
    let parts = workspace::workspace_parts(raw.to_owned());
    if !parts.iter().any(|part| part.request.is_some()) { return None; }
    workspace_actions(parts)
}

fn workspace_actions(parts: Vec<workspace::WorkspacePart>) -> Option<Vec<A>> {
    parts.into_iter().map(|part| {
        if let Some(command) = part.request { Some(vec![A::Workspace { command }]) }
        else { crate::planner::fast_path_route(&part.text)
            .filter(|a| !a.is_empty() && !a.iter().any(|x| matches!(x, A::AiQuery { .. }))) }
    }).collect::<Option<Vec<_>>>().map(|a| a.into_iter().flatten().collect())
}

#[uniffi::export]
pub fn fast_command(raw: String) -> Option<Vec<A>> { crate::planner::fast_path_route(&raw) }

pub fn intent_name(a: &A) -> &str {
    match a {
        A::Workspace { command } => match command.operation { workspace::WorkspaceOperation::OpenProject => "project.open", workspace::WorkspaceOperation::NewWindow => "app.new_window", _ => "app.new_tab" },
        A::OpenApp { .. } => "app.open", A::CloseApp { .. } => "app.close",
        A::SearchWeb { .. } => "web.search", A::FileQuery { .. } => "files.query",
        A::SearchFiles { .. } => "files.search", A::FileResult { .. } => "files.result", A::OpenSettings { .. } => "settings.open",
        A::MediaControl { action: MediaAction::PlaySong { .. } } => "media.play_song",
        A::MediaControl { action: MediaAction::PlayPlaylist { .. } } => "media.play_playlist",
        A::MediaControl { action: MediaAction::PlayLikedSongs } => "media.play_liked",
        A::MediaControl { action: MediaAction::Play } => "media.play",
        A::MediaControl { action: MediaAction::Pause } => "media.pause",
        A::MediaControl { action: MediaAction::NextTrack } => "media.next",
        A::MediaControl { action: MediaAction::PreviousTrack } => "media.previous",
        A::MediaControl { action: MediaAction::SetShuffle { .. } | MediaAction::PlayLikedWithShuffle { .. } | MediaAction::PlayPlaylistWithShuffle { .. } } => "media.shuffle",
        A::CreateFile { .. } => "file.create", A::CreateFolder { .. } => "folder.create", A::OpenFolder { .. } => "folder.open",
        A::Desktop { command } if command.op == "chat.play" => "chat.play_message",
        A::OpenUrl { .. } => "url.open", A::OpenUrlInBrowser { .. } => "url.open_in",
        _ => "",
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn bounded_brightness_paraphrase_keeps_compound_requests_for_the_planner() {
        assert!(matches!(native_command("Could you dim my screen a bit?".into()).as_deref(),
            Some([A::DisplayControl { action: crate::DisplayAction::DecreaseBrightness { by: 5 } }])));
        assert!(native_command("Could you dim my screen a bit and open Notes".into()).is_none());
        assert!(native_command("Do not dim my screen".into()).is_none());
        for text in ["I do not want you to turn down the brightness", "no need to open Google Chrome", "don't install anything with homebrew today", "please avoid raising the volume right now", "you don't have to close Safari", "I don't want to search YouTube right now"] { assert!(negated_action(text), "{text}"); }
        for text in ["I want to open Chrome", "I need you to close Safari", "open the avoid list", "don't stop me now", "never mind"] { assert_eq!(negated_action(text), text == "don't stop me now", "{text}"); }
    }

    #[test] fn preserves_unfamiliar_literals() {
        assert_eq!(native_single("play Zéphyr_42 by AB"), Some(A::MediaControl { action: MediaAction::PlaySong { name: "Zéphyr_42 by AB".into() } }));
        assert_eq!(native_single("create file Report_V2.JSON"), Some(A::CreateFile { name: "Report_V2.JSON".into() }));
        assert_eq!(native_single("open https://example.com/MyCase?q=AB"), Some(A::OpenUrl { url: "https://example.com/MyCase?q=AB".into() }));
    }
    #[test] fn preserves_compound_operations() {
        assert!(native_single("play Memories and open Chrome").is_none());
        assert_eq!(native_command("open a new tab in Chrome and open Spotify".into()).unwrap().len(), 2);
    }
    #[test] fn transport_directions_keep_their_meaning() {
        for raw in [
            "play the next song", "Play next song.", "play next track",
            "play the next one", "play the next song on Spotify",
            "can you play the next track", "skip to the next song",
            "go to the next song", "play the following track", "start the next tune",
        ] {
            assert_eq!(native_single(raw), Some(A::MediaControl { action: MediaAction::NextTrack }), "{raw}");
        }
        for raw in ["play the previous song", "play previous track", "go to the previous song", "play prev"] {
            assert_eq!(native_single(raw), Some(A::MediaControl { action: MediaAction::PreviousTrack }), "{raw}");
        }
        assert_eq!(native_single("skip this song"), Some(A::MediaControl { action: MediaAction::NextTrack }));
        // Titles that merely contain a direction word keep the literal name.
        assert_eq!(native_single("play Next to Me"), Some(A::MediaControl { action: MediaAction::PlaySong { name: "Next to Me".into() } }));
        assert_eq!(native_single("play \"next song\""), Some(A::MediaControl { action: MediaAction::PlaySong { name: "next song".into() } }));
    }
    #[test] fn liked_song_phrasings_route_to_the_collection() {
        for raw in [
            "play my liked songs", "play my like songs", "play songs I like",
            "play songs that I like", "play my liked music",
            "play songs from my liked songs", "play my saved songs",
        ] {
            assert_eq!(native_single(raw), Some(A::MediaControl { action: MediaAction::PlayLikedSongs }), "{raw}");
        }
        assert_eq!(native_single("play Like a Prayer"), Some(A::MediaControl { action: MediaAction::PlaySong { name: "Like a Prayer".into() } }));
    }
}

#[uniffi::export]
pub fn command_parts(raw: String) -> Vec<String> { crate::planner::split_by_conjunction(&raw) }
#[uniffi::export]
pub fn command_verb_count(raw: String) -> u32 { crate::planner::action_verb_count(&raw) }
#[uniffi::export]
pub fn media_content_words(raw: String) -> Vec<String> { crate::planner::media_content_tokens(&raw) }
#[uniffi::export]
pub fn parse_media_command(raw: String) -> Option<A> {
    shuffle_action(&raw).or_else(|| crate::planner::parse_media_command(&raw.to_lowercase()))
}
#[uniffi::export]
pub fn rule_command(raw: String) -> Option<Vec<A>> { crate::planner::rule_based_plan(&raw, &raw.to_lowercase()) }
#[uniffi::export]
pub fn clean_command(raw: String) -> String { crate::planner::strip_wake_word(&crate::planner::strip_trailing_noise(&raw)) }

#[cfg(test)]
mod shared_policy_tests {
    use super::*;
    #[test]
    fn real_command_chain_and_quoted_names_survive() {
        let parts = command_parts("open spotify, open whatsapp and also open youtube and in spotify play a song".into());
        assert_eq!(parts, ["open spotify","open whatsapp","open youtube","play a song"]);
        let actions = rule_command("play \"Rock and Roll\" and open Chrome".into()).unwrap();
        assert_eq!(actions[0], A::MediaControl { action: MediaAction::PlaySong { name: "Rock and Roll".into() } });
        assert_eq!(actions.len(), 2);
    }
    #[test]
    fn cancelled_request_does_not_initialize_the_model() {
        let cancellation = crate::InferenceCancellation::new();
        cancellation.cancel();
        let missing = std::path::Path::new("/nonexistent-test-model");
        assert_eq!(crate::native_intent::parse_cancellable("pause", missing, missing, missing, Some(&cancellation)).unwrap_err(), "intent inference cancelled");
    }
}

#[uniffi::export]
pub fn local_search_action(raw: String) -> Option<A> {
    let cleaned = local_search::clean_search_text(raw);
    settings(&cleaned).map(|pane| A::OpenSettings { pane })
        .or_else(|| local_search::selection(&cleaned).map(|selection| A::FileResult { selection }))
        .or_else(|| local_search::search(&cleaned).map(|request| A::SearchFiles { request }))
}

/// An entire local-search request treats its text as data. Filesystem scopes
/// still receive the ordinary safety check.
#[uniffi::export]
pub fn command_safety(raw: String) -> crate::SafetyVerdict {
    use crate::SafetyVerdict;
    // These describe one file or the Trash and always ask on screen.
    // Reminders, notes and drafts keep their words as data; none of them delete or send.
    if crate::desktop::asks_first(&raw) || crate::app_commands::parse(&raw).is_some() { return SafetyVerdict::Allowed; }
    if let Some(A::SearchFiles { request }) = local_search_action(raw.clone()) {
        for scope in request.scopes.iter().filter(|scope| scope.starts_with('/') || scope.starts_with("~/")) {
            let verdict = crate::safety::validate_raw(scope);
            if !matches!(verdict, SafetyVerdict::Allowed) { return verdict; }
        }
        return SafetyVerdict::Allowed;
    }
    crate::safety::validate_raw(&raw)
}

#[derive(uniffi::Record)]
pub struct PlanPreparation {
    pub text: String,
    pub actions: Option<Vec<A>>,
    pub branch: String,
    pub verb_count: u32,
}

/// Without an assistant the embedded model reads what no exact command covers, so
/// loose word rules stay out of its way.
#[uniffi::export]
pub fn prepare_local_plan(raw: String) -> PlanPreparation {
    let wish = crate::desktop::wish(&raw);
    // What is on the screen, such as "click on the first result", is not for a model.
    let exact = prepare_command_plan(raw.clone());
    if exact.actions.as_ref().is_some_and(|actions| {
        !actions.is_empty() && actions.iter().all(|action| matches!(action, A::Desktop { .. }))
    }) {
        return exact;
    }
    if crate::compact_intent::policy::enabled()
        && crate::speech_policy::guard(&raw).is_none()
        && matches!(command_safety(wish.clone()), crate::SafetyVerdict::Allowed)
    {
        return crate::compact_intent::policy::prepare(&wish);
    }
    exact
}

#[uniffi::export]
pub fn prepare_command_plan(raw: String) -> PlanPreparation {
    let mut plan = exact_plan(raw.clone());
    // Loose rules take whatever follows as a name or a search. Nothing at all is better than that.
    if plan.actions.as_ref().is_some_and(|actions| crate::route_split::misread(&raw, actions)) {
        plan.actions = None;
        plan.branch = "learned".into();
        plan.verb_count = crate::planner::action_verb_count(&plan.text);
    }
    plan
}

fn exact_plan(raw: String) -> PlanPreparation {
    use crate::{planner, SafetyVerdict};
    fn ready(text: String, branch: &str, actions: Vec<A>) -> PlanPreparation {
        PlanPreparation { text, branch: branch.into(), actions: Some(actions), verb_count: 0 }
    }

    // Boundary decisions run before any loose native or fallback matcher.
    if let Some(branch) = crate::speech_policy::guard(&raw) {
        let query = match crate::safety::request_safety(raw.clone()) {
            SafetyVerdict::Blocked { reason } => format!("blocked: {reason}"),
            _ => raw.clone(),
        };
        return ready(raw, branch, vec![A::AiQuery { query }]);
    }
    let raw = crate::desktop::wish(&raw);
    let raw_verdict = command_safety(raw.clone());
    // With route forecasting enabled an explicit public lookup must not be
    // claimed by a generic "find" file rule while the worker is in flight.
    if std::env::var("JARVIS_ROUTE_MODEL").as_deref() != Ok("0")
        && matches!(&raw_verdict, SafetyVerdict::Allowed)
        && crate::compact_intent::features::split(&raw).len() == 1
    {
        let text = crate::compact_intent::fields::clean(&raw);
        if let Some((engine, query)) = crate::speech_policy::web(text) {
            if engine != "Google" || has(r"(?i)^(?:find me |look up reviews |google |search google )", text) {
                return ready(raw, "native", vec![A::SearchWeb { engine: engine.into(), query }]);
            }
        }
    }
    if matches!(&raw_verdict, SafetyVerdict::Allowed) {
        if let Some(actions) = native_command(raw.clone()).filter(|actions| !actions.is_empty()) {
            return ready(raw, "native", actions);
        }
        if let Some(action) = local_search_action(raw.clone()) {
            return ready(raw, "native_search", vec![action]);
        }
    }
    let text = crate::transcript::normalize_misheard_targets(clean_command(raw.clone()));
    let lower = text.to_lowercase();
    if text != raw {
        if matches!(&raw_verdict, SafetyVerdict::Allowed) {
            if let Some(actions) = workspace_command_plan(&text) {
                return ready(text, "workspace", actions);
            }
        }
        if let Some(action) = local_search_action(text.clone()) {
            if matches!(command_safety(text.clone()), SafetyVerdict::Allowed) {
                return ready(text, "native_search", vec![action]);
            }
        }
    }

    if let Some(actions) = planner::answer_local_state_query(&text, &lower) {
        return ready(text, "local", actions);
    }
    match if text == raw { raw_verdict } else { command_safety(text.clone()) } {
        SafetyVerdict::Blocked { reason } => {
            return ready(text, "blocked", vec![A::AiQuery { query: format!("blocked: {reason}") }]);
        }
        SafetyVerdict::InstallPreview { command, source } if !negated_action(&text) => {
            return ready(text, "install", vec![A::InstallPreview { package: command, source }]);
        }
        SafetyVerdict::InstallPreview { .. } => return ready(text.clone(), "ai", vec![A::AiQuery { query: text }]),
        SafetyVerdict::Allowed => {}
    }
    // The rules below look for words anywhere, which a dictated text always contains.
    if crate::text_policy::is_long(&text) { return PlanPreparation { verb_count: planner::action_verb_count(&text), text, actions: None, branch: "learned".into() }; }
    let explicit = crate::system_volume::parse(&text)
        .or_else(|| shuffle_action(&text))
        .or_else(|| shuffle::spotify_playlist_name(text.clone())
            .map(|name| A::MediaControl { action: MediaAction::PlayPlaylist { name } }))
        .or_else(|| file_query(&lower));
    if let Some(action) = explicit { return ready(text, "rule", vec![action]); }

    let verb_count = planner::action_verb_count(&text);
    if verb_count <= 1 && !lower.contains(" and ") && !lower.contains(" then ")
        && planner::split_by_conjunction(&text).len() <= 1 {
        if planner::media_content_tokens(&lower).is_empty() {
            if let Some(action @ A::MediaControl { action: MediaAction::Play }) = parse_media_command(lower) {
                return ready(text, "rule", vec![action]);
            }
        }
        if let Some(actions) = planner::fast_path_route(&text)
            .filter(|actions| !actions.is_empty() && !actions.iter().any(|action| matches!(action, A::AiQuery { .. }))) {
            return ready(text, "rule", actions);
        }
    }
    PlanPreparation { text, actions: None, branch: "learned".into(), verb_count }
}
