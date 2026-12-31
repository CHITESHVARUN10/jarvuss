//! Where a search belongs. Words such as "in Finder" are the place, never part of
//! what is searched for. Without them the place stays empty, and the app in front decides.
use crate::desktop::DesktopCommand;
use crate::text_policy::{captures, has};

const PLACE: &str = r"(?:the |my |this )?(spotlight(?: search)?|finder|file explorer|explorer|files|computer|mac|google|web|internet|browser|online|spotify)";

fn place(word: &str) -> &'static str {
    match word.to_lowercase().as_str() {
        "spotlight" | "spotlight search" => "spotlight",
        "google" | "web" | "internet" | "browser" | "online" => "web",
        "spotify" => "spotify",
        _ => "files",
    }
}

#[uniffi::export]
pub fn search_place(raw: String) -> Option<DesktopCommand> {
    let text = raw.trim().trim_end_matches(['.', '!', '?']).trim_end();
    let search = r"(?:search(?: up)?|look(?: up)?|do a search|find)(?: for)?";
    let (query, spoken) = if let Some(g) = captures(&format!(r"^open (?:up )?(?:the )?(spotlight(?: search)?|finder|spotify)(?: and| then| and then|,) {search} (.+)$"), text) {
        (g[1].clone(), g[0].clone())
    } else if let Some(g) = captures(&format!(r"^(?:search|look)(?: up)?(?: (?:in|on|inside|through|with))? {PLACE} for (.+)$"), text) {
        (g[1].clone(), g[0].clone())
    } else if let Some(g) = captures(&format!(r"^{search} (.+?) (?:(?:in|on|inside|with|using|through) {PLACE}|(online))$"), text) {
        (g[0].clone(), if g[1].is_empty() { g[2].clone() } else { g[1].clone() })
    } else if let Some(g) = captures(r"^search(?: up)?(?: for)? (.+)$", text) {
        // Any other place, such as "on this page" or "in my notes", has rules of its own.
        if has(r"(?i)\b(?:in|on|inside|using|with|here|there|web|online|google|youtube|this|that|it|them|something|anything)\b", &g[0]) {
            return None;
        }
        (g[0].clone(), String::new())
    } else {
        return None;
    };
    let query = query.trim();
    // One search only. A second step belongs to the planner.
    if query.is_empty() || query.chars().count() > 100
        || has(r"(?i)^(?:it|this|that|them|something|anything)$|\bthen\b|\band (?:open|play|click|go|show|tell|send|read|press|select|pick|scroll|download|copy|write|close|give|search|find|summari[sz]e|compare|make|put|type|add|delete)\b", query)
    {
        return None;
    }
    Some(DesktopCommand {
        op: "search.place".into(),
        target: query.into(),
        place: if spoken.is_empty() { String::new() } else { place(&spoken).into() },
        value: 0,
    })
}

#[cfg(test)]
mod tests {
    use super::search_place;

    #[test]
    fn the_place_is_not_part_of_the_words() {
        for (said, query, place) in [
            ("search for invoices", "invoices", ""), ("Search invoices.", "invoices", ""),
            ("search for invoices in finder", "invoices", "files"), ("search finder for invoices", "invoices", "files"),
            ("search for invoices in my file explorer", "invoices", "files"), ("find invoices on my computer", "invoices", "files"),
            ("search spotlight for calculator", "calculator", "spotlight"), ("search for calculator on Spotlight", "calculator", "spotlight"),
            ("search in spotlight for calculator", "calculator", "spotlight"), ("open spotlight and search for calculator", "calculator", "spotlight"),
            ("search for shoes on google", "shoes", "web"), ("search for shoes in the browser", "shoes", "web"),
            ("search the web for shoes", "shoes", "web"), ("search for shoes online", "shoes", "web"), ("search online for shoes", "shoes", "web"),
            ("search for daft punk in spotify", "daft punk", "spotify"), ("search spotify for daft punk", "daft punk", "spotify"),
            ("look up tigers on the internet", "tigers", "web"), ("search for salt and pepper", "salt and pepper", ""),
        ] {
            let found = search_place(said.into()).unwrap_or_else(|| panic!("{said}"));
            assert_eq!((found.target.as_str(), found.place.as_str()), (query, place), "{said}");
        }
    }

    #[test]
    fn other_places_and_further_steps_are_left_alone() {
        for said in ["search for shoes on this page", "search for shoes here", "search for Sam in whatsapp", "search for shoes on amazon", "search youtube for cats",
                     "search for cats on google and open the first link", "search google for cats and open the first result", "search something", "search for it on google",
                     "don't search for shoes on google", "find invoices", "look for a better job", "find the bug in my browser extension", "searching is hard"] {
            assert!(search_place(said.into()).is_none(), "{said}");
        }
    }
}
