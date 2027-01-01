//! Which way a request goes: straight to Jarvis, to the assistant, or both. The leading steps that the exact rules
//! know run at once, and what needs reading or thinking goes to the assistant.
use crate::text_policy::{has, rx};
use crate::{route_model, MediaAction, PlannedAction as A};

#[derive(Clone, Debug, PartialEq, serde::Serialize, uniffi::Record)]
pub struct ScoutPlan {
    /// Empty together with an empty `rest` means the words were not for Jarvis.
    pub actions: Vec<A>,
    /// What is left for the assistant, in the user's words.
    pub rest: String,
}

/// What begins a part that needs eyes or thought.
const THINKING: &str = r"(?i)^(?:(?:please|just|also|then|can you|could you) )*(?:tell|explain|summari[sz]e|compare|write|draft|compose|describe|help|teach|check|see|look (?:for|at|through|into|up)|find|work out|figure|decide|choose|pick|recommend|suggest|translate|plan|make (?:a|an|me|some|sure)|create|list|read|point|circle|draw|highlight|mark|underline|answer|reply|fill|solve|calculate|show me|play (?:the one|something|one)|click|select|open (?:the|whichever|one|any)|count|review|fix|add|give|get me|search|type|learn|watch|build|design|prepare|move|reply|continue|sketch|outline|name|identify|sort|rank|estimate|guess)\b";

/// "Play the shortest one", "find the picture with the dog": this takes a look at what is there.
const CHOOSING: &str = r"(?i)^(?:(?:please|just|also|then) )*(?:(?:play|open|click|pick|choose|find|show me|get|read(?: me)?) the (?:\w+ ){0,3}(?:\w+est|best|most|least|one|first|second|third|last)\b|(?:find|look for|show me|open) (?:the|a|an|some) .+ (?:with|that|which|where|who|about) )";

/// Actions that swallowed words which mean something else.
pub(crate) fn misread(raw: &str, actions: &[A]) -> bool {
    let odd = actions.iter().any(|action| match action {
        // "Start by explaining" and "open to suggestions" name no app.
        A::CloseApp { name } => has(r"(?i) of (?:this|that|the|my) ", name),
        // "Find out who wrote this" looks for no file.
        A::SearchFiles { request } => has(r"(?i)^out ", &request.query),
        A::OpenApp { name } => has(r"(?i)^(?:by|with|from|over|again|on|at|to|up) ", name),
        // "Move the circle to the left" names no window.
        A::Desktop { command } if command.op.starts_with("window.") => has(r"(?i)\b(?:circle|arrow|line|box|text|picture|image|heading|title|drawing|mark|label|word)\b", &command.target),
        A::Desktop { command } if command.op == "ui.click" => has(r"(?i)\buntil\b", &command.target),
        _ => false,
    });
    if odd { return true; }
    let first = actions.first().filter(|_| actions.len() > 1);
    let moved = first.is_some_and(|action| matches!(action, A::Desktop { command } if ["scroll.", "nav.", "tab."].iter().any(|kind| command.op.starts_with(kind))));
    let in_app = matches!(first, Some(A::OpenApp { name }) if !is_browser(name));
    let loose = actions.iter().any(|action| match action {
        A::SearchFiles { .. } if moved => true,
        A::SearchWeb { engine, .. } if in_app && engine == "Google" && !has(r"(?i)\b(?:google|web|online|internet)\b", raw) => true,
        _ => false,
    });
    loose || actions.iter().any(|action| matches!(action, A::SearchWeb { .. } | A::FileQuery { .. } | A::FileTask { .. } | A::SearchFiles { .. })
        || matches!(action, A::MediaControl { action: MediaAction::PlaySong { .. } })
        || matches!(action, A::Desktop { command } if command.op.starts_with("thread."))) && holds_a_task(raw)
}

fn is_browser(app: &str) -> bool { has(r"(?i)chrome|safari|brave|firefox|edge|\barc\b|browser|helium", app) }

/// Steps that are quick, show at once and can be taken back. Typing, sending, deleting and files never run ahead.
fn is_quick(action: &A) -> bool {
    match action {
        A::OpenApp { .. } | A::CloseApp { .. } | A::OpenUrl { .. } | A::OpenUrlInBrowser { .. } | A::OpenFolder { .. } | A::OpenSettings { .. }
            | A::SearchWeb { .. } | A::VolumeControl { .. } | A::DisplayControl { .. } => true,
        A::MediaControl { action } => matches!(action, MediaAction::Play | MediaAction::Pause | MediaAction::NextTrack | MediaAction::PreviousTrack),
        A::Desktop { command } => command.op.starts_with("nav.") || command.op == "mark.clear" && command.target.is_empty() || command.op.starts_with("view.") || command.op.starts_with("window.") && command.op != "window.drag"
            || command.op == "key.press" && has(r"^cmd\+[1-9]$", &command.target)
            || command.op.starts_with("scroll.") && command.op != "scroll.start"
            || matches!(command.op.as_str(), "tab.new" | "tab.next" | "tab.previous" | "tab.close" | "tab.reopen" | "app.hide" | "system.show_desktop" | "system.dark_on" | "system.dark_off"
                | "system.mission_control" | "media.play" | "media.pause" | "media.mute" | "media.unmute" | "media.next" | "media.previous"),
        _ => false,
    }
}

/// Common Mac apps besides the ones with spoken nicknames.
fn app_called(name: &str) -> Option<String> {
    const MORE: &[&str] = &["Calculator", "Calendar", "Clock", "Contacts", "Dictionary", "Discord", "Excel", "Facetime", "Figma", "Keynote", "Mail", "Maps", "Messages", "Music",
        "Notes", "Notion", "Numbers", "Pages", "Photos", "Podcasts", "Powerpoint", "Preview", "Reminders", "Slack", "Stocks", "Telegram", "Textedit", "Weather", "Word", "Xcode", "Zoom"];
    crate::alias::known_name(&name.to_lowercase()).or_else(|| MORE.iter().find(|app| app.eq_ignore_ascii_case(name)).map(|app| app.to_string()))
}

fn one(clause: &str, kind: &str, app: &str) -> Option<Vec<A>> {
    // "Bring up Slack" and "could you launch the calculator" are "open …" in other words.
    let opens = rx(r"(?i)^(?:(?:please|now|okay|can you|could you|would you|hey) )*(?:bring up|pull up|fire up|boot up|pop open|start up|start|launch|load|switch over to|jump (?:in)?to) (?:the |my )?([\w .+-]{2,30}?)(?: app)?(?: please| now| for me)?$");
    if let Some(name) = opens.captures(clause).ok().flatten().and_then(|found| app_called(found.get(1)?.as_str())) { return Some(vec![A::OpenApp { name }]); }
    let exact = crate::command_policy::prepare_command_plan(clause.to_string()).actions.filter(|list| !list.is_empty() && list.iter().all(is_quick));
    exact.or_else(|| route_model::load()?.classify(clause, kind).actions(clause, kind, app)// A bare "find the refund policy" may mean this page, and only Google when that was said.
        .filter(|list| !list.is_empty() && list.iter().all(|action| is_quick(action) && !matches!(action, A::SearchWeb { .. }))))
}

/// Where one part ends and the next begins.
fn cuts(raw: &str) -> Vec<(usize, usize)> {
    rx(r"(?i)[,;.]?\s+(?:and then also|and after that|and then|and also|after that|then|and)\s+|[,;.]\s+(?:please\s+)?")
        .find_iter(raw).flatten().filter(|cut| crate::planner::outside_quotes(raw, cut.start())).map(|cut| (cut.start(), cut.end())).collect()
}

/// "Google the best shoes and make a list": the second half is a task of its own and no part of the search.
pub(crate) fn has_task_behind(raw: &str) -> bool {
    cuts(raw).iter().any(|(start, end)| has(r"(?i)\b(?:and|then)\b", &raw[*start..*end]) && has(
        r"(?i)^(?:then )?(?:tell me|explain|summari[sz]e|compare|write|draft|help me|make (?:a|an|me) |pick|choose|play the one|click|read (?:me|it)|check (?:if|whether|what)|see (?:if|whether|what)|show me (?:which|what|how|where|the)|find out|work out|give me|list the|point (?:at|to)|open the (?:first|best|one)|quiz)\b", &raw[*end..]))
}

/// The same, also when only Scout sees it: "open Spotify and find me something calm" is no web search.
pub(crate) fn holds_a_task(raw: &str) -> bool {
    has_task_behind(raw) || std::env::var("JARVIS_ROUTE_MODEL").as_deref() != Ok("0")
        && split(raw, "unknown", "").is_some_and(|plan| (has(CHOOSING, &plan.rest) || has(THINKING, &plan.rest)) && is_task(raw, &plan.rest) >= 0.5)
}

pub fn plan(raw: &str, kind: &str, app: &str) -> Option<ScoutPlan> {
    let raw = raw.trim();
    if raw.len() > 512 || raw.contains('\n') || crate::speech_policy::prompt_mode(raw).is_some() { return None; }
    let model = route_model::load()?;
    if let Some(actions) = model.classify(raw, kind).actions(raw, kind, app).or_else(|| if cuts(raw).is_empty() { one(raw, kind, app) } else { None }) { return Some(ScoutPlan { actions, rest: String::new() }); }
    split(raw, kind, app)
}

/// How sure Scout is that the remaining words are a task for the assistant. The first part is known exactly, so
/// either the whole request or the rest on its own may show it: a long first part hides the second.
fn is_task(raw: &str, rest: &str) -> f64 {
    route_model::load().map_or(0., |model| model.way(raw)[1].max(model.way(rest)[0]))
}

/// Every part handed to the rules is shorter than `raw`, so the rules may ask here in turn.
fn split(raw: &str, kind: &str, app: &str) -> Option<ScoutPlan> {
    let (mut done, mut from, mut kind) = (Vec::new(), 0, kind.to_string());
    let cuts = cuts(raw);
    if cuts.len() > 8 { return None; }
    // A part may itself hold an "and", so the longest one that is exactly known wins.
    while from < raw.len() {
        let ends: Vec<(usize, usize)> = cuts.iter().copied().filter(|cut| cut.0 > from).chain([(raw.len(), raw.len())]).collect();
        let found = ends.iter().rev().find_map(|(end, next)| {
            let clause = &raw[from..*end];
            // "When it is done, open …" and "don't …" change what comes after them.
            if has(r"(?i)\b(?:if|unless|instead|before|until|except|when|whenever|while|once|but|not|don['’]?t|never|without|or)\b", clause) || (*end < raw.len() && has_task_behind(clause)) { return None; }
            if done.is_empty() && *end == raw.len() { return None; }
            one(clause, &kind, app).map(|actions| (actions, *next))
        });
        let Some((actions, next)) = found else { break };
        // In an app that was just opened, "find me something" means there.
        if !done.is_empty() && kind != "browser" && actions.iter().any(|action| matches!(action, A::SearchWeb { engine, .. } if engine == "Google"))
            && !has(r"(?i)\b(?:google|web|online|internet)\b", &raw[from..]) { break; }
        if actions.iter().any(|action| matches!(action, A::OpenUrl { .. } | A::OpenUrlInBrowser { .. } | A::SearchWeb { .. })
            || matches!(action, A::OpenApp { name } if is_browser(name))) { kind = "browser".into(); }
        done.extend(actions);
        from = next;
    }
    if done.is_empty() || done.len() > 4 { return None; }
    let rest = raw[from..].trim().trim_end_matches(['.', '!']).trim();
    if rest.is_empty() { return Some(ScoutPlan { actions: done, rest: String::new() }); }
    if crate::text_policy::rx(r"\S+").find_iter(rest).count() < 2 || crate::speech_policy::negated(rest) || has(r"(?i)\b(?:instead|no wait|scratch that|actually)\b", raw) { return None; }
    (is_task(raw, rest) >= if has(CHOOSING, rest) { 0. } else if has(THINKING, rest) { 0.05 } else { 0.9 }).then(|| ScoutPlan { actions: done, rest: rest.to_string() })
}

#[uniffi::export]
pub fn scout_plan(raw: String, front_kind: String, front_app: String) -> Option<ScoutPlan> { plan(&raw, &front_kind, &front_app) }

#[cfg(test)]
mod tests {
    use super::*;

    fn way(raw: &str) -> (Vec<String>, String) {
        plan(raw, "browser", "Safari").map_or((vec![], "assistant".into()), |plan| (plan.actions.iter().map(A::description).collect(), plan.rest))
    }

    #[test]
    #[cfg_attr(not(own_models), ignore = "needs the own models")]
    fn known_steps_run_first_and_the_rest_is_left() {
        for (raw, steps, rest) in [
            ("open YouTube and find a good tutorial about sewing", 1, "find a good tutorial about sewing"),
            ("open a new tab, go to Reddit and tell me what people say about lamps", 2, "tell me what people say about lamps"),
            ("scroll down and explain the next part.", 1, "explain the next part"),
            ("open Spotify and turn the volume down", 2, ""),
            ("clear the marks and explain what the first table says", 1, "explain what the first table says"),
        ] {
            let (actions, left) = way(raw);
            assert_eq!((actions.len(), left.as_str()), (steps, rest), "{raw} {actions:?}");
        }
    }

    #[test]
    fn what_hangs_together_stays_together() {
        for raw in ["when the download is finished, open Safari and check it", "if there is a discount, open a new tab and tell me", "don't open Safari, look for the report",
            "open Safari, no wait, explain this", "explain this and open Safari", "open the file about tax and tell me the total", "which is better, Safari or Chrome"] {
            let (actions, rest) = way(raw);
            assert!(actions.is_empty(), "{raw} {actions:?} {rest}");
        }
    }

    #[test]
    fn a_search_ends_where_the_next_task_starts() {
        assert!(has_task_behind("google the best shoes and make a list of them"));
        for raw in ["google salt and pepper", "search for how to make bread and butter", "google research and development"] { assert!(!has_task_behind(raw), "{raw}"); }
    }
}
