//! The window that asks which file to open, upload or save. These words count
//! only while one is in front, where "yes" can only mean its Open button.
use crate::actions::PlannedAction as A;
use crate::desktop::{place_number, DesktopCommand, CARDINAL, ORDINAL};
use crate::text_policy::{captures, clean_search, has, replace};

const KIND: &str = r"(?:images?|pictures?|photos?|screenshots?|files?|documents?|docs?|pdfs?|videos?|folders?|rows?|items?|ones?|jpe?gs?|pngs?)";
const PLACE: &str = r"(?:downloads?|documents|desktop|pictures|movies|music|applications|home|recents|shared|icloud(?: drive)?)";
const NOTHING: &str = r"(?:(?:yes|yeah|yep|yup|no|nope|not those|okay|ok|so|now|then|and|also|please|just|here|sorry|actually|instead|i mean|i meant|(?:in|inside|from) (?:that|this|there|here|it)|(?:can|could|would|will) you|let['’]?s|try to|(?:i|we) (?:want(?:ed)?|need(?:ed)?|would like|have)(?: you)? to|i['’]d like(?: you)? to|i said(?: to)?|i told you to)[, ]+)*";

fn make(op: &str, target: &str, place: &str) -> A {
    A::Desktop { command: DesktopCommand { op: op.into(), target: target.into(), place: place.into(), value: 0 } }
}

/// Every step the words ask for, or nothing when any part is about something else.
#[uniffi::export]
pub fn file_panel_command(raw: String) -> Vec<A> { parse(&raw).unwrap_or_default() }

fn parse(raw: &str) -> Option<Vec<A>> {
    if raw.is_empty() || raw.len() > 300 { return None; }
    let text = replace(r"(?i)[.!?]+$|\s+(?:for me|right now|now|please)[.!?]*$", raw.trim(), "");
    let verb = r"(?:go|open|show|select|choose|pick|click|press|tap|hit|upload|attach|cancel|close|navigate|switch|take|add|use)\b";
    let breaks = crate::text_policy::rx(&format!(r"(?i),?\s+(?:(?:and then|and also|and|then) (?:please |just )?(?={verb}))"));
    let mut clauses = vec![];
    let mut start = 0;
    for m in breaks.find_iter(&text).flatten() {
        clauses.push(&text[start..m.start()]);
        start = m.end();
    }
    clauses.push(&text[start..]);
    let mut steps: Vec<A> = vec![];
    for clause in &clauses {
        for step in one(clause.trim_matches(|c: char| c == ',' || c == ' '), clauses.len() > 1)? {
            // "Upload the fourth one and click open" presses Open once.
            if steps.last() != Some(&step) { steps.push(step); }
        }
    }
    (steps.len() <= 6).then_some(steps)
}

fn one(raw: &str, several: bool) -> Option<Vec<A>> {
    let whole = replace(r"\s+", &replace(r"[,]", raw, " "), " ");
    let accept = || Some(vec![make("panel.accept", "", "")]);
    if has(r"(?i)^(?:yes|yeah|yep|yup|sure|okay|ok|right|correct|exactly|perfect|done|go ahead|do it|do that|confirm|continue|proceed|that['’]?s (?:it|all|right|correct|fine)|those are (?:it|right|correct)|please| )+$", whole.trim()) {
        return if has(r"(?i)^(?:ok|okay|right|please| )+$", whole.trim()) { None } else { accept() };
    }
    let refused = has(r"(?i)^(?:no|nope|not those)\b", &whole);
    let text = replace(&format!("(?i)^{NOTHING}"), whole.trim(), "");
    let them = format!(r"(?:it|them|this|that|these|those|both|all|the|my|selected|chosen|same|one|two|three|four|five|{KIND})");
    if has(r"(?i)^(?:click|press|tap|hit|push)(?: on)?(?: the)? (?:open|upload|choose|attach|save|done|ok|okay|insert|add)(?: button)?(?: there| here)?$", &text)
        || !refused && has(&format!(r"(?i)^(?:open|upload|attach|add|use|submit|insert|save|choose)(?: {them})*(?: (?:here|there|now|in|into|to(?: (?:the|this|that|my))?(?: \w+)?))?$"), &text) && !has(r"(?i)\bfolders?$|^(?:open|use|add|choose) (?:the |my )?(?:documents|pictures|photos|videos|files?|folders?)$", &text)
        || !refused && has(&format!(r"(?i)^(?:these|those|this|that|both)(?: (?:are|is|two|three|the|correct|right|fine|good|{them}))*$"), &text) {
        return accept();
    }
    if has(r"(?i)^(?:(?:click|press|tap|hit)(?: on)?(?: the)? )?(?:cancel|close|dismiss|exit|leave|never ?mind|forget it)(?: button)?(?: (?:it|this|that|the))?(?: (?:file|files|upload|uploading|open|save|finder))?(?: (?:window|dialog|panel|box|picker|popup|pop up))?$", &text) {
        return Some(vec![make("panel.cancel", "", "")]);
    }
    if has(r"(?i)^(?:go|come|take me) back$|^(?:previous|last) folder$", &text) { return Some(vec![make("panel.folder", "back", "")]); }
    if let Some(folder) = folder(&text) { return Some(vec![make("panel.folder", &folder, "")]); }

    // "Upload the fourth and fifth image" also presses the button.
    let picked = captures(r"(?i)^(select|choose|pick|click(?: on)?|tap(?: on)?|take|get|use|mark|tick|highlight|unselect|deselect|upload|attach|add|open|show)(?: only| just)? (.+)$", &text);
    let (verb, rest) = match &picked { Some(g) => (g[0].to_lowercase(), g[1].clone()), None => (String::new(), text.clone()) };
    let opens = has("^(?:upload|attach|open)$", &verb);
    let mut steps = vec![];
    if let Some((places, kind)) = places(&rest, verb.is_empty()) {
        steps.push(make("list.select", &places, &kind));
    } else if !verb.is_empty() && has(r"(?i)\.(?:jpe?g|png|gif|heic|webp|svg|pdf|docx?|xlsx?|pptx?|txt|md|csv|json|zip|mp[34]|mov|m4a|wav)\b", &rest) {
        let Some(A::Desktop { command }) = crate::desktop::parse(&format!("select {rest}")) else { return None };
        if command.op != "list.select" { return None; }
        steps.push(A::Desktop { command });
    } else { return None; }
    if let Some(A::Desktop { command }) = steps.last_mut() {
        if has("^(?:unselect|deselect)$", &verb) { command.value = 2 }
        else if verb == "add" || has(r"(?i)\b(?:also|as well|too)\b", &whole) && !several { command.value = 1 }
    }
    if opens { steps.push(make("panel.accept", "", "")); }
    Some(steps)
}

/// "Go to downloads", "click on Downloads", "select the invoices folder".
fn folder(text: &str) -> Option<String> {
    let text = clean_search(text);
    let to = r"(?:(?:go|switch|move|navigate|jump|change|get|come|take me|bring me)(?: back| over)? (?:in)?to|(?:open|show|select|choose|pick|find|click|tap|press|enter)(?: on| in| into| up| me)?|(?:look )?in(?:side)?)";
    if let Some(g) = captures(&format!(r"(?i)^(?:{to} )?(?:(?:the|my|a|good|that) )*({PLACE})(?: (?:folder|directory|section))?(?: (?:folder|there|here|on the left|in the side ?bar))?$"), &text) {
        return Some(replace("(?i)^download$", &g[0], "downloads").to_lowercase());
    }
    let g = captures(&format!(r"(?i)^{to} (?:(?:the|my|that) )*(?:folder (?:called |named )?([\w .&'-]{{2,40}})|([\w .&'-]{{2,40}}?) (?:folder|directory|drive|disk))$"), &text)?;
    let name = format!("{}{}", g[0], g[1]);
    // "Open the first folder" counts rows.
    (!has(&format!(r"(?i)^(?:{ORDINAL}|this|that|new|a new)$"), name.trim())).then(|| name.trim().to_owned())
}

/// "The fourth and fifth image", "images 4 and 5", "the last two", "all the pictures".
fn places(raw: &str, bare: bool) -> Option<(String, String)> {
    let text = replace(r"(?i)^(?:(?:the|these|those|only|just|both|my|of) )+|(?: (?:as well|too|also|together|both|there|here|instead|from (?:here|there)|(?:in|from) (?:the |this |that )?(?:list|window|dialog|folder)))+$", &raw.to_lowercase(), "");
    let text = replace(r"\bforth\b", &replace(r"\bfor(?= and (?:the )?fifth\b)", &text, "fourth"), "fourth");
    let kind = captures(&format!(r"\b({KIND})\b"), &text).map(|g| g[0].clone()).unwrap_or_default();
    let named = match kind.trim_end_matches('s') { "picture" | "photo" => "image", "doc" => "document", "one" | "item" | "row" | "file" => "", "jpeg" => "jpg", other => other }.to_owned();
    if has(&format!(r"^(?:all|every|everything)(?: (?:of|the|these|those))*(?: {KIND})?$"), &text) { return Some(("all".into(), named)); }
    if let Some(g) = captures(&format!(r"^(first|last) ({CARDINAL})(?: {KIND})?$"), &text) {
        let count = place_number(&g[1]).clamp(1, 50);
        return Some(((1..=count).map(|n| format!("#{}", if g[0] == "first" { n } else { -n })).collect::<Vec<_>>().join("|"), named));
    }
    // A number counts places only after "number" or "images": "two images" names no place.
    let counted = has(&format!(r"^(?:{KIND} )?(?:numbers? |no\.? )|^{KIND} (?:{CARDINAL})\b"), &text);
    let bare_words = replace(&format!(r"\b(?:{KIND}|numbers?|no\.?|the)\b"), &text, " ");
    let mut places = vec![];
    for part in crate::text_policy::rx(r"\s*,\s*(?:and\s+)?|\s+(?:and|&|plus)\s+").split(bare_words.trim()).flatten() {
        let part = part.trim();
        if let Some(g) = captures(&format!(r"^({ORDINAL}|{CARDINAL}) (?:to|through|till|until) ({ORDINAL}|{CARDINAL})$"), part) {
            let (from, to) = (place_number(&g[0]), place_number(&g[1]));
            if from < 1 || to < from || to - from > 50 { return None; }
            places.extend(from..=to);
        } else if has(&format!("^(?:{ORDINAL})$"), part) || counted && has(&format!("^(?:{CARDINAL})$"), part) {
            places.push(place_number(part));
        } else { return None; }
    }
    if places.contains(&0) || bare && places.len() < 2 && kind.is_empty() { return None; }
    Some((places.iter().map(|n| format!("#{n}")).collect::<Vec<_>>().join("|"), named))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn said(raw: &str) -> String {
        file_panel_command(raw.into()).into_iter().map(|step| match step {
            A::Desktop { command: c } => format!("{} {}{}{}", c.op, c.target, if c.place.is_empty() { String::new() } else { format!("@{}", c.place) }, if c.value == 0 { String::new() } else { format!(" {}", c.value) }).trim().to_owned(),
            _ => "?".into(),
        }).collect::<Vec<_>>().join(", ")
    }

    #[test]
    fn yes_means_the_button() {
        for raw in ["yes", "Yes.", "yes these two", "yes these are the one", "these two images", "upload", "upload them", "yes upload it", "yes click on open", "press the open button",
                    "open", "open them", "attach these", "go ahead", "yes do it", "that's it", "upload these two files", "okay upload", "upload the files", "save it", "done", "upload them to the chat"] {
            assert_eq!(said(raw), "panel.accept", "{raw}");
        }
        for raw in ["cancel", "no cancel", "close this window", "click cancel", "cancel the upload", "never mind", "close the file picker"] { assert_eq!(said(raw), "panel.cancel", "{raw}"); }
    }

    #[test]
    fn places_in_the_list() {
        for (raw, wanted) in [
            ("select the fourth and fifth images", "list.select #4|#5@image"), ("now in that I wanted to select fourth and fifth image", "list.select #4|#5@image"),
            ("no the fourth and the fifth one", "list.select #4|#5"), ("select the forth and fifth images", "list.select #4|#5@image"), ("select images 4 and 5", "list.select #4|#5@image"),
            ("select image number four and five", "list.select #4|#5@image"), ("fourth and fifth image", "list.select #4|#5@image"), ("the first two pictures", "list.select #1|#2@image"),
            ("select the last two", "list.select #-1|#-2"), ("select all the images", "list.select all@image"), ("select the second to fourth photos", "list.select #2|#3|#4@image"),
            ("also select the third image", "list.select #3@image 1"), ("unselect the first image", "list.select #1@image 2"), ("select notes.pdf", "list.select notes.pdf"),
            ("upload the fourth and fifth image", "list.select #4|#5@image, panel.accept"), ("select the fourth and fifth images and upload them", "list.select #4|#5@image, panel.accept"),
            ("open the third pdf", "list.select #3@pdf, panel.accept"), ("click on the second image", "list.select #2@image"),
        ] { assert_eq!(said(raw), wanted, "{raw}"); }
    }

    #[test]
    fn folders() {
        for (raw, wanted) in [
            ("go to downloads folder", "panel.folder downloads"), ("click on Downloads", "panel.folder downloads"), ("select a good downloads folder", "panel.folder downloads"), ("go to downloads", "panel.folder downloads"),
            ("open the invoices folder", "panel.folder invoices"), ("switch to my desktop", "panel.folder desktop"), ("go back", "panel.folder back"), ("open pictures", "panel.folder pictures"), ("downloads", "panel.folder downloads"),
            ("go to downloads and select the first image and then upload it", "panel.folder downloads, list.select #1@image, panel.accept"),
        ] { assert_eq!(said(raw), wanted, "{raw}"); }
    }

    #[test]
    fn everything_else_goes_elsewhere() {
        for raw in ["set volume to 30", "open Safari", "okay", "what is this", "go to youtube", "select two images", "click on profile", "yes I told them yesterday", "no", "this is what I said to him", "scroll down",
                    "save this page as a pdf and open Safari", "these people are loud", "write a message", "open the second folder on github and open Safari", "that is what I meant"] { assert_eq!(said(raw), "", "{raw}"); }
    }
}
