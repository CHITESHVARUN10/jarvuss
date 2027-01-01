//! T3 Code: its threads, projects and panels. Speech engines hear "thread" as
//! "threat" and "T3" as "D3", so both count.
use crate::actions::PlannedAction as A;
use crate::desktop::DesktopCommand;
use crate::text_policy::{captures, clean_search, has, replace};

const APP: &str = r"(?:the )?(?:(?:t|d|tea|tee|dee) ?-?(?:3|three)(?: ?-?(?:code|codes|cold|coat|chat|court|cord|quote|ko|co))?|(?:degree|tree) code)(?: app)?";
const THREAD: &str = r"(?:thread|threat|tread|thred)";
const PROJECT: &str = r"(?:project|folder|repo|repository|workspace)";

fn make(op: &str, target: &str, place: &str, value: i32) -> Option<A> {
    Some(A::Desktop { command: DesktopCommand { op: op.into(), target: target.trim().into(), place: place.trim().into(), value } })
}

const ELSEWHERE: &str = r"(?i)\b(?:slack|reddit|g[ -]?mail|e-?mail|mail|twitter|discord|whats ?app|messages|imessage|teams|outlook|telegram|website|browser|chrome|safari|brave|chat ?gpt|google chat|finder|xcode|vs ?code|github|instagram|messenger|signal|spotify)\b";

fn lead(text: &str) -> String {
    replace(r"(?i)^(?:(?:in the(?= (?:in the|i |can |could |please ))|so|and|okay|ok|now|then|yeah|um|uh|just|please|kindly|i (?:want|need|would like)(?: you)? to|i['’]d like(?: you)? to|(?:can|could|would|will) you|let['’]?s)[, ]+)+", text, "")
}

/// `front` means T3 Code is in front, so its name can be left out.
pub fn parse(raw: &str, front: bool) -> Option<A> {
    if raw.is_empty() || raw.len() > 4000 { return None; }
    let named = has(&format!(r"(?i)\b{APP}\b(?! ?(?:\d|%))"), raw);
    let app = front || named;
    if !app && !has(&format!(r"(?i)\b(?:{THREAD}s?|new (?:trade|trend|tred|tweed|bread|third|trip|dread))\b"), raw) { return None; }
    let text = lead(&clean_search(raw));
    // Keep "now" and "for me" in dictated messages.
    if has(r"(?i)^(?:ask|tell|send|submit|type|write|put|(?:press|click(?: on)?|hit|tap)(?: the)? (?:send|submit))\b", &text) {
        if let Some(action) = writing(&text, front) { return Some(action); }
    }
    if text.len() > 300 { return None; }
    let text = replace(r"(?i)\s+(?:for me|right now|now)$", &text, "");
    if named && has(&format!(r"(?i)^(?:go|switch|jump|come|get|take me|bring me)(?: back)? (?:in)?to {APP}(?: again)?$"), &text) { return Some(A::OpenApp { name: "T3 Code".into() }); }

    let mut rest = text;
    if named {
        rest = replace(&format!(r"(?i)^(?:(?:open|launch|start|go to|switch to|in|inside)(?: up)? )?{APP}(?:,| and| then|:)+ +"), &rest, "");
        rest = replace(&format!(r"(?i)[, ]*\b(?:(?:that|which)(?:['’]s| is| are) )?(?:(?:in|on|of|from|inside|within|using|with) )?{APP}\b"), &rest, "");
        rest = lead(rest.trim_matches(|c| " ,.".contains(c)));
    }
    if app && has(r"(?i)^(?:open|show|select|view|click) .*\b(?:on|in|from) (?:the )?right\b", &rest) {
        rest = replace(r"(?i)\bsubjects?\b", &rest, "subagent");
    }
    // Speech often repeats "side" in "left hand side sidebar".
    rest = replace(r"(?i)[, ]*\b(?:(?:that|which)(?:['’]s| is| are) |there )?(?:in|on|from|at|to) (?:the |my )?(?:panel on the )?(?:left|right|side)(?:[ -]?hand)?(?:[ -]?side)*(?:[ -]?bar| panel)?\b(?: of\b| in the panel\b)?", &rest, "");
    rest = replace(r"\s+", rest.trim_matches(|c| " ,.".contains(c)), " ");
    rest = replace(r"(?i)^(open|show|create|start|go to)[, ]+\1 ", &rest, "$1 ");
    rest = replace(r"(?i)^mind (?:making|creating|starting) |^i (?:want|need|would like) (?=(?:a )?new )", &rest, "create ");
    let project = has(&format!(r"(?i)\b(?:in|under|for) (?:the |my )?{PROJECT}\b"), &rest);
    let scoped = front && has(r"(?i)\bnew (?:trade|trend|tred|dread) (?:in|under) [\w.-]+$", &rest)
        && !has(r"(?i)\b(?:stocks?|crypto|forex)\b", &rest);
    if (named || project || scoped) && has(r"(?i)^(?:open|show|go|switch|select|create|start|make|begin|add|new)\b", &rest) {
        rest = replace(r"(?i)\bnew (?:trade|trend|tred|tweed|bread|third|trip|dread)\b", &rest, "new thread");
        if named || project { rest = replace(r"(?i)\b(?:trade|trend|tred|bread|dread) (?=called |named |under |in project )", &rest, "thread "); }
    }
    if rest.is_empty() || (!app && !has(&format!(r"(?i)\b{THREAD}s?\b"), &rest)) { return None; }
    if app { if let Some(action) = git(&rest) { return Some(action); } }
    if has(&format!(r"(?i)\b(?:and|then|also) (?:(?:then|also|please) )*(?:{}|go|press|click|type|write|scroll|send|switch|settle|delete|ask)\b", crate::planner::ACTION_VERBS.join("|")), &rest) { return None; }
    if app { if let Some(action) = panels(&rest, named) { return Some(action); } }
    if has(ELSEWHERE, &rest) { return None; }
    if app { if let Some(action) = agents(&rest) { return Some(action); } }
    threads(&rest, app, named)
}

#[uniffi::export]
pub fn t3_command(raw: String) -> Option<A> { parse(&raw, true) }

fn writing(text: &str, front: bool) -> Option<A> {
    if let Some(g) = captures(&format!(r"^(?:ask|tell) {APP}(?: thread)? (?:to |that )?(.+)$"), text) { return make("thread.write", &g[0], "", 1); }
    let what = r"(?:it|this|that|(?:(?:the|this|my|that) )?(?:message|prompt|text|draft)|(?:whatever|what|everything|all)(?: that)?(?: i(?:['’]ve| have| had)?(?: just)? (?:written|wrote|write|typed|type|said|dictated|drafted)| is (?:written|typed|there|in (?:the|that) box))?)";
    // "The prompt now" is often heard as "the prompt number".
    if front && has(&format!(r"(?i)^(?:press |click(?: on)? |hit |tap )?(?:the )?(?:send|submit)(?: button)?(?: (?:off )?{what})?(?: (?:in|to) (?:it|here|this (?:thread|chat)))?(?: (?:now|right now|number|for me|please))*$"), text) { return make("thread.write", "", "", 1); }
    if has(r"(?i)^send (?:me|(?:a |the |this |my )?(?:file|screenshot|image|link|photo))\b|^write (?:me )?(?:a|an|the|some|my) ", text) { return None; }
    // Only the destination names an app. The message can mention any app.
    let dest = format!(r"(?:((?:[\w'’.-]+ ){{1,7}}?)thread|(?:the )?thread (?:called|named) ([\w'’.-]+(?: [\w'’.-]+){{0,5}}?))(?: (?:in|on|of) {APP})?");
    let unsafe_name = |name: &str| has(ELSEWHERE, name) || has(r"(?i)\b(?:me|in|into|to|start|create|send|and|with|from|next|previous|main|worker|background|all)\b", name);
    let place = |name: &str| replace(r"(?i)^(?:the|this|that|my|current|same|open)(?: (?:current|same|open))?$|^(?:the|my) ", name.trim(), "");
    if let Some(g) = captures(&format!(r"^(?:ask|tell) {dest} (?:to|that) (.+)$"), text) {
        let name = if g[1].is_empty() { place(&g[0]) } else { g[1].clone() };
        if unsafe_name(&name) { return None; }
        return make("thread.write", &g[2], &name, 1);
    }
    if let Some(g) = captures(r"^type (?:in|into) (?:this|the current) thread (.+)$", text) {
        return make("thread.write", &g[0], "", 0);
    }
    let send = has("(?i)^send ", text);
    let verb = if send { "send" } else { "(?:type|write|put)" };
    let prep = if send { "to" } else { "(?:in|into|to)" };
    let field = r"(?:the (?:(?:message|text|chat|prompt) (?:box|field)|composer) (?:in|of) )?";
    let g = captures(&format!(r"^{verb} (.+?) {prep} (?:{field}{APP}|{dest})$"), text)?;
    let name = if g[2].is_empty() { place(&g[1]) } else { g[2].clone() };
    if unsafe_name(&name) || has(r"(?i)\bopen\b", &name) { return None; }
    let draft = has(r"(?i)^(?:it|this|that|(?:the |my )?(?:message|prompt))$", &g[0]);
    make("thread.write", if draft { "" } else { &g[0] }, &name, i32::from(send))
}

/// "Click the dropdown, go into commit, paste my message there and push": every step must be
/// understood, or the whole sentence goes to the assistant. "Commit" is often heard as "comment".
fn git(text: &str) -> Option<A> {
    if text.len() > 300 || !has(r"(?i)\b(?:commit|comment|push|git|drop[ -]?down)\b", text) { return None; }
    // A message said out loud keeps all of its words, "and" included.
    if let Some(g) = captures(r#"^commit(?: (?:it|this|that|everything|(?:the |my |all )*changes))? with (?:the |a )?(?:commit )?message (?:(?:that )?(?:says|saying|called) )?["“]?(.+?)["”]?(,? (?:and then|and|then) push(?: (?:it|them|that))?)?$"#, text) {
        if !has(r"(?i)^(?:(?:that |which )?(?:i|is|was|in|from|on|we)\b|(?:and|then)\b)", &g[0]) { return make("t3.git", if g[1].is_empty() { "send" } else { "send_push" }, &g[0], 0); }
    }
    let text = &replace(r"(?i)\b(next to|beside|near|by) (?:the )?(?:commit|comment) (?:and|&) push(?: button)?", text, "$1 commit");
    const PRESS: &str = r"(?:(?:(?:click|press|tap|hit|select|open|choose|use|show|go|move)(?: (?:on|to|in|into|inside))*) )";
    const BUTTON: &str = r"(?: (?:button|option|one|item))?";
    const CHANGES: &str = r"(?: (?:it|this|that|them|everything|all|(?:the |my |all |these )*(?:changes|code|files|work)))?";
    const OWN: &str = r"(?:it|this|that|(?:(?:the|my|that|this|your)(?: own)? )?(?:copied )?(?:commit |comment )?message|(?:what|the one|the text))(?: (?:that |which )?(?:i(?:['’]ve| have)?(?: just)? (?:copied|wrote|selected)|i(?:['’]ve| have)? (?:got )?(?:in|on) (?:the|my) clipboard|(?:is )?(?:from|in|on) (?:the |my )?clipboard))?";
    let near = r"(?: (?:next to|beside|near|by|on|of|for|at) (?:the )?(?:commit|comment)(?: button)?)";
    let split = crate::text_policy::rx(r"(?i),?\s+(?:and|but|then|after that|also|next(?! to)|now|just|so)(?:\s+(?:and|then|after that|also|next|now|just|please))*\s+|,\s+|\s+(?=(?:once|when|after) (?:it|that|you)\b)");
    let (mut menu, mut commits, mut pastes, mut push, mut own, mut quiet) = (false, 0, false, false, false, false);
    let mut start = 0;
    let mut parts: Vec<&str> = vec![];
    for m in split.find_iter(text).flatten() { parts.push(&text[start..m.start()]); start = m.end(); }
    parts.push(&text[start..]);
    for part in parts {
        let part = replace(r"(?i)^(?:(?:please|just|only|you|to|i want(?:ed)?(?: you| it)? to|in (?:that|there|it)) )+|(?: (?:please|there|here|in (?:there|it|that)|into (?:it|that)|only|instead))+$", part.trim(), "");
        let whole = |pattern: &str| has(&format!("(?i)^(?:{pattern})$"), &part);
        if part.is_empty() || whole(r"(?:once|when|after) (?:it|that)(?:['’]s| is| has been)? (?:pasted|done|there|committed|finished|over)|once (?:you(?:['’]ve| have)?|that(?:['’]s| is)?) (?:pasted|done)(?: (?:it|that))?") { continue; }
        if whole(&format!(r"{PRESS}(?:the |that )?(?:drop[ -]?down(?: (?:menu|button|arrow|list))?{near}?|(?:small |little |down )*(?:arrow|menu|options?){near}|git (?:action )?(?:options|menu|actions))")) { menu = true; }
        else if whole(r"(?:do not|don['’]?t|not|no|without) push(?:ing)?(?: (?:it|yet))?") { quiet = true; }
        else if whole(&format!(r"commit{CHANGES} (?:with|using) {OWN}")) { own = true; commits += 1; }
        else if whole(&format!(r"commit{CHANGES}|{PRESS}(?:the )?(?:commit|comment){BUTTON}")) { commits += 1; if pastes { own = true; } }
        else if whole("comment") { commits += 1; if pastes { own = true; } }
        else if whole(&format!(r"(?:paste|put|enter|insert|use|add)(?: in)? {OWN}(?: (?:as|in|into|to) (?:the |that )?(?:commit|comment)?(?: ?(?:message|box|field|window|dialog))?)?|paste")) { pastes = true; }
        else if whole(&format!(r"push{CHANGES}(?: (?:to|on) (?:git ?hub|git|origin|remote|the (?:remote|repo|repository)|master|main))?|{PRESS}(?:the )?push{BUTTON}")) { push = true; }
        else if whole(&format!(r"{PRESS}?(?:the )?(?:commit|comment) & push{BUTTON}")) { commits += 1; push = true; }
        else { return None; }
    }
    if quiet && push { return None; }
    let op = match (commits > 0, own || pastes, push) {
        (_, true, true) => "send_push",
        // "Go into commit and paste it there" leaves the last click to the user.
        (_, true, false) => if own { "send" } else if commits > 0 || menu || has(r"(?i)\b(?:commit|comment)\b", text) { "fill" } else { return None },
        (true, false, true) => if menu { return None } else { "commit_push" },
        (true, false, false) => if has(r"(?i)^comment$", text) { return None } else { "commit" },
        (false, false, true) => "push",
        (false, false, false) => if menu { "menu" } else { return None },
    };
    make("t3.git", op, "", 0)
}

/// Only the message, when the whole `git commit` command was copied.
#[uniffi::export]
pub fn commit_message(raw: String) -> String {
    let text = raw.trim().trim_start_matches("```bash").trim_start_matches("```").trim_end_matches("```").trim();
    if !has(r"\bgit\b[^\n]*\bcommit\b", text) { return text.into(); }
    let strip = |found: Vec<String>| found.concat().trim().to_owned();
    if let Some(at) = crate::text_policy::rx(r#"<<-?\s*['"]?(\w+)['"]?"#).captures(text).ok().flatten() {
        let (end, after) = (at.get(1).map_or("EOF", |m| m.as_str()), &text[at.get(0).map_or(0, |m| m.end())..]);
        let lines: Vec<&str> = after.lines().skip(1).take_while(|line| line.trim() != end).collect();
        return lines.join("\n").trim().into();
    }
    crate::text_policy::rx(r#"(?s)\s-[a-z]*m\s*(?:"((?:[^"\\]|\\.)*)"|'([^']*)')"#).captures(text).ok().flatten()
        .map(|c| strip((1..c.len()).filter_map(|i| c.get(i)).map(|m| m.as_str().replace("\\\"", "\"")).collect())).unwrap_or_else(|| text.into())
}

const PANELS: &[(&str, &str)] = &[
    (r"(?:side ?bar|left(?:[ -]hand)? side ?bar|thread list|list of threads)", "sidebar.toggle"),
    (r"(?:diffs?|diff view|diff panel|(?:code )?changes)", "diff.toggle"),
    (r"(?:right(?:[ -]hand)?(?: side)? panel|right side ?bar|side panel)", "rightPanel.toggle"),
    (r"(?:thread panel|thread details)", "threadPanel.toggle"),
    (r"(?:preview|browser preview|preview panel)", "preview.toggle"),
    (r"(?:command palette|command menu|commands)", "commandPalette.toggle"),
    (r"(?:model picker|model selector|models?|model list|model menu)", "modelPicker.toggle"),
    (r"(?:file picker|files|file list)", "filePicker.toggle"),
    (r"(?:project search|search in (?:the )?project)", "projectSearch.toggle"),
    // "Stats page" is often heard as "start speech" or "start page".
    (r"(?:(?:usage|stats?|statistics|start speech|start page|stat speech|stats speech)(?: (?:limits|page|view|section|screen|panel|statistics|stats))?|limits)", "usage.open"),
    (r"(?:(?:reasoning )?effort(?: picker| menu)?)", "composer.effort"),
];

fn panels(text: &str, named: bool) -> Option<A> {
    if let Some(g) = captures(r"^(open|show|hide|close|toggle|bring up|pull up|bring back|collapse|expand|change|switch|pick|choose|select)(?: me)?(?: (?:the|my|a|another|to the))? (.+)$", text) {
        let verb = g[0].to_lowercase();
        if !named && verb == "open" && has("(?i)^(?:preview|files)$", &g[1]) { return None; }
        let wish = match verb.as_str() { "hide" | "close" | "collapse" => -1, "toggle" => 0, _ => 1 };
        let changes = ["change", "switch", "pick", "choose", "select"].contains(&verb.as_str());
        for (name, key) in PANELS {
            if has(&format!("(?i)^{name}$"), &g[1]) && (!changes || matches!(*key, "modelPicker.toggle" | "composer.effort" | "filePicker.toggle")) { return make("t3.key", key, "", wish); }
        }
        // "Open the terminal" is the Terminal app unless T3 Code was named.
        if !changes && has(r"(?i)^(?:integrated )?terminal(?: panel| drawer)?$", &g[1]) && (named || verb != "open" || !g[1].eq_ignore_ascii_case("terminal")) { return make("t3.key", "terminal.toggle", "", wish); }
    }
    let whole = |pattern: &str| has(&format!("(?i)^(?:{pattern})$"), text);
    if whole(r"(?:open|show|go to|bring up)(?: me)?(?: the| my)? (?:app )?settings") && named { return make("t3.press", "Settings", "", 0); }
    if whole(r"(?:increase|raise|turn up|more) (?:the )?(?:reasoning )?effort|turn (?:the )?(?:reasoning )?effort up") { return make("t3.key", "composer.increaseEffort", "", 0); }
    if whole(r"(?:decrease|lower|reduce|turn down|less) (?:the )?(?:reasoning )?effort|turn (?:the )?(?:reasoning )?effort down") { return make("t3.key", "composer.decreaseEffort", "", 0); }
    if whole(r"(?:search|find)(?: something)? in (?:the |my |this )?(?:project|code|files)") { return make("t3.key", "projectSearch.toggle", "", 1); }
    if named && whole("go back") { return make("t3.key", "navigation.back", "", 0); }
    if named && whole("go forward") { return make("t3.key", "navigation.forward", "", 0); }
    None
}

const RUNNING: &str = r"(?:running|working|active|going(?: on)?|in progress|busy)";
const WAITING: &str = r"(?:waiting(?: for (?:me|(?:my |your )?(?:approval|input|response)|an answer))?|stuck|asking(?: for (?:approval|input)| something)?|needs? (?:me|(?:my |your )?(?:approval|input)|an answer))";

fn listing(text: &str, noun: &str, status: &str) -> bool {
    let ask = r"(?:(?:tell me )?(?:what|which)(?: are| is)?|how many|(?:is|are)(?: there)? (?:any|a|some))";
    let list = r"(?:list|show|tell)(?: me)?";
    has(&format!(r"(?i)^(?:{ask}|{list})(?: all)?(?: of)?(?: the| my)?(?: {status})? {noun}(?: (?:are |is )?there| (?:that |which )?(?:(?:is|are) )?(?:(?:currently|still) )?{status})?$"), text)
}

fn agents(text: &str) -> Option<A> {
    let agent = r"(?:(?:sub|side|child|helper|background)[ -]?agent|sub[ -]?asian)";
    let whole = |pattern: &str| has(&format!("(?i)^(?:{pattern})$"), text);
    let open = r"(?:open|show|see|view|go(?:ing)? (?:in ?|on ?)?(?:to|inside)|go in|get (?:in ?)?to|jump (?:in ?)?to|enter|switch to|bring up|pull up|(?:click|tap|press)(?: on)?|select|check|look (?:at|into)|take me (?:in ?)?to)(?: me)?(?: up)?";
    if !has(r"(?i)^show ", text) && listing(text, &format!("(?:{agent}|agent)s?"), RUNNING) {
        return make("t3.agents", if has(&format!(r"(?i)\b{RUNNING}\b"), text) { "#running" } else { "" }, "", 0);
    }
    if whole(&format!(r"(?:go )?back to (?:the |my |all )*(?:{agent}|agent)s?(?: list)?")) { return make("t3.agent", "", "", 0); }
    if whole(&format!(r"(?:close|hide) (?:the |my |all )*(?:{agent}|agent)s?(?: (?:panel|list|tab|view))?")) { return make("t3.key", "rightPanel.toggle", "", -1); }
    if whole(&format!(r"(?:open|show|view)(?: it| this| that| the {agent}| this {agent})? (?:in|on) (?:the )?main (?:view|panel|window|area)")) { return make("t3.press", "Open in main view", "", 0); }
    if let Some(g) = captures(r"^(?:stop|cancel|kill) (?:the |this |that )?(?:([\w.-]+(?: [\w.-]+){0,4}) )?sub[ -]?agent(?: (?:called|named|for|about|on) (.+))?$", text) {
        let name = if g[1].is_empty() { &g[0] } else { &g[1] };
        let name = replace("(?i)^the ", name, "");
        if position(&name).is_some() || has(r"(?i)\b(?:all|and|if|when|in|on|next|previous|the|this)\b", &name) { return None; }
        return make("t3.agent_stop", if whole_name(&name, RUNNING) { "" } else { &name }, "", 0);
    }
    if let Some(g) = captures(&format!(r"^{open} (?:the |my |all )*(?:(?:(.+?) )?{agent}s?|agents?)\b(?: (?:panel|list|tab|view))?(?: (?:that(?:['’]s| is) |which is |called |named |for |about |on |number )*(.+))?$"), text) {
        if has(r"(?i)\b(?:how|what|why|for|of|from|in|thread|chat|conversation)\b", &g[0]) { return None; }
        let words = if g[1].is_empty() { g[0].trim() } else { g[1].trim() }.to_lowercase();
        let words = replace(r"^right panel with$|^(?:the|a|one|each|that|this|which) | one$", &words, "");
        if whole_name(&words, RUNNING) { return make("t3.agent", "#running", "", 0); }
        if let Some(number) = position(&words) { return make("t3.agent", "", "", number); }
        if !words.is_empty() && !has(&format!(r"(?i)\b{agent}s?\b"), text) { return None; }
        return make("t3.agent", &words, "", 0);
    }
    if whole(r"(?:go (?:back )?|scroll |jump )?(?:to )?(?:the |my )?previous (?:message|turn|question|prompt)") { return make("t3.press", "Previous turn", "", 0); }
    if whole(r"(?:go |scroll |jump )?(?:to )?(?:the |my )?next (?:message|turn|question|prompt)") { return make("t3.press", "Next turn", "", 0); }
    if whole(r"copy (?:the |its |his |that )?(?:last |latest |whole |full |entire )*(?:answer|response|reply|message)(?: (?:in|from) (?:this|the current) (?:thread|chat|conversation))?(?: to (?:the )?clipboard)?") { return make("t3.copy", "", "", 0); }
    if has(r"(?i)^find (?:the|a|an) .+ (?:in|of|with) .+ in ", text) { return None; }
    let here = format!(r"(?:this|the current|the) (?:{THREAD}|chat|conversation)");
    if let Some(g) = captures(&format!(r"^(?:search|find|look)(?: for| up)? (?:the word )?(.+?) in {here}$"), text)
        .or_else(|| captures(&format!(r"^(?:search|find|look)(?: in| through)? (?:this|the current) (?:{THREAD}|chat|conversation) for (.+)$|^find in {here} (.+)$"), text)) {
        return make("t3.find", &g.concat(), "", 0);
    }
    None
}

fn whole_name(name: &str, pattern: &str) -> bool { has(&format!("(?i)^{pattern}$"), name) }

fn position(word: &str) -> Option<i32> {
    ORDINALS.iter().find(|(w, _)| w.eq_ignore_ascii_case(word)).map(|&(_, n)| n)
        .or_else(|| NUMBERS.iter().position(|n| n.eq_ignore_ascii_case(word)).map(|n| n as i32 + 1))
        .or_else(|| word.parse().ok().filter(|&n| n > 0))
}

const ORDINALS: &[(&str, i32)] = &[("top", 1), ("first", 1), ("1st", 1), ("second", 2), ("2nd", 2), ("third", 3), ("3rd", 3), ("fourth", 4), ("4th", 4), ("fifth", 5), ("5th", 5),
    ("sixth", 6), ("6th", 6), ("seventh", 7), ("7th", 7), ("eighth", 8), ("8th", 8), ("ninth", 9), ("9th", 9), ("tenth", 10), ("10th", 10), ("last", -1), ("bottom", -1)];
const NUMBERS: &[&str] = &["one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve"];

fn threads(text: &str, app: bool, named: bool) -> Option<A> {
    let t = if app { r"(?:thread|threat|tread|thred|chat|conversation|session)" } else { THREAD };
    let status = format!("(?:{RUNNING}|{WAITING})");
    let noun = if has("(?i)^show ", text) { format!("{t}s") } else { format!("{t}s?") };
    if listing(text, &noun, &status) || app && has(&format!(r"(?i)^(?:what|which|what all)(?:['’]s| is| are) {status}$"), text) {
        return make("thread.list", state(text), "", 0);
    }
    if let Some(g) = captures(&format!(r"^(?:(?:open|go(?: back)?|move|switch|jump|show|take me)(?: me)?(?: to)? )?(?:the )?(?:(next|previous) {t}|{t} (after|before) this(?: one)?)$"), text) {
        return make(if has("(?i)^(?:next|after)$", &g.concat()) { "thread.next" } else { "thread.previous" }, "", "", 0);
    }
    if has(&format!(r"(?i)^go (?:one {t} back|back one {t})$"), text) { return make("thread.previous", "", "", 0); }
    if let Some(g) = captures(&format!(r"^(?:(open|start|create|make|begin|add|give)(?: up)?(?: me)? )?(?:(?:a|an|another|the|one more) )?(?:brand )?(new |fresh )?{t}(?: here| (?:in|under|for|inside|on) (.+))?$"), text) {
        let starts = !g[1].is_empty() || has("(?i)^(?:start|create|make|begin|add)$", &g[0]) || has(r"(?i)^(?:open )?(?:another|one more) ", text);
        if starts { return make("thread.new", "", &project(&g[2]), 0); }
    }
    // The answer to "which project?" after "new thread".
    if app && !has(r"(?i)\b(?:to|with|files|settings)\b", text) {
        if let Some(g) = captures(r"^(?:in|under|for|inside|use|pick|choose) (?:the |my )?(?:project(?: called| named)? ([\w .-]{1,40})|([\w .-]{1,40}?) project)$", text) {
            return make("thread.new", "", &g.concat(), 0);
        }
    }
    let search_noun = if has("(?i)^(?:find|show) ", text) { format!("{t}s") } else { format!("{t}s?") };
    if let Some(g) = captures(&format!(r"^(?:(?:search|look)(?: in| through)?(?: for)?|find|show(?: me)?)(?: all)?(?: the| my)? {search_noun}(?: for| about| named| called| with) (?:the word )?(.+)$|^(?:search|look|find)(?: for)? (.+?) in (?:my|the|all) {t}s$"), text) {
        return make("thread.search", &g.concat(), "", 0);
    }
    // A change must name a thread directly, not an action involving one.
    if let Some(g) = captures(r"^(settle|archive|close|snooze|pin|unpin|stop|cancel|interrupt|abort|pause) (?:generation in )?(.+)$", text) {
        let op = match g[0].to_lowercase().as_str() { "settle" | "archive" | "close" => "thread.settle", "snooze" => "thread.snooze", "pin" | "unpin" => "thread.pin", _ => "thread.stop" };
        let subject = &g[1];
        let parts = captures(r"^(?:(?:the|my|this|that) )?((?:[\w.-]+ ){0,6})thread(?:$| ((?:called|named|about|in|under|from|for|that|which|number) .+|waiting|running|#?[1-9]\d*))$", subject)?;
        if has(r"(?i)\b(?:if|when|unless|after|before|and|all|except|not|main|background|worker|next|previous|zero)\b|^a | (?:in|under|for) (?:this|the|my|the current) project$| for (?:a|one) ", subject)
            || has(r"(?i)\b(?:in|on|of|from|about|for|to|the|this|that|my|a|an)\b", &parts[0]) { return None; }
        let (name, place, value) = which(subject, "thread");
        if name.is_empty() && place.is_empty() && value == 0 && !has(r"(?i)^(?:(?:this|that|the|my) )?(?:current )?thread$", subject) { return None; }
        return make(op, &name, &place, value);
    }
    if let Some(g) = captures(r"^(?:open|go(?: back)? (?:to|into)|show|switch to|take me to|point me to|jump to|bring up|pull up|select|click(?: on)?|tap(?: on)?|find|continue|move to|view|see)(?: up)?(?: me)?(?: to)? (.+)$", text) {
        if has(&format!(r"(?i)\b{t}\b"), &g[0]) {
            let subject = &g[0];
            if has(r"(?i)^(?:(?:the|a|my|an) )?(?:new )?(?:how|files?|word|song|playlist|album|group|terminal|private|better|message|(?:chat|session) history|threat report|thread (?:count|pool|safety))\b", subject)
                || has(r"(?i)\b(?:chat|conversation|thread) with\b|\b(?:chat|conversation) from\b|\bthread['’]s\b", subject)
                || has(r"(?i)\b(?:in|from|for|of) (?:this|the|my|that) (?:(?:current|last|previous|next) )?(?:thread|chat|conversation)$", subject) { return None; }
            let (name, place, value) = which(subject, t);
            return make("thread.open", &name, &place, value);
        }
        // Explicitly naming T3 Code disambiguates a folder from Finder.
        if app && !has(r"(?i)\b(?:current|settings|files|project folder)\b", &g[0]) {
            let kind = if named { PROJECT } else { "project" };
            if let Some(p) = captures(&format!(r"^(?:the |my )?(?:{kind}(?: called| named)? (.+)|(.+) {kind})$"), &g[0]) {
                return make("thread.open", "", &project(&p.concat()), 0);
            }
        }
    }
    None
}

fn state(text: &str) -> &'static str {
    if has(&format!(r"(?i)\b{RUNNING}\b"), text) { "#running" }
    else if has(&format!(r"(?i)\b{WAITING}\b"), text) { "#waiting" }
    else { "" }
}

fn project(words: &str) -> String {
    let words = replace(&format!(r"(?i)^(?:(?:the|my|this|a) )*(?:{PROJECT} )?(?:(?:called|named) )?|(?: {PROJECT})+$"), words.trim(), "");
    if has(r"(?i)^(?:it|this|that|here|same|the same|current|project)$", &words) { String::new() } else { words }
}

/// The name, project and position in "second thread that is running under the project X".
fn which(words: &str, t: &str) -> (String, String, i32) {
    let mut rest = replace("(?i) from the top$", words.trim(), "");
    let mut mode = "";
    if !has(r"(?i)\b(?:called|named|titled|about|says)\b", &rest) {
        let pattern = format!(r"\b(?<!project )(?:(?:that|which)(?:['’]s| is)? )?(?:(?:currently|still|now) )*({RUNNING}|{WAITING})(?: (?:right )?now| currently)?\b(?= {t}\b| (?:in|for|from|under|of) |$)");
        if let Some(g) = crate::text_policy::remove(&pattern, &mut rest) { mode = state(&g[0]); }
    }
    rest = replace(r"\s+", rest.trim(), " ");
    let mut place = String::new();
    let mut value = 0;
    let scope = format!(r"\b(?:(?:that|which)(?:['’]s| is) )?(?:under|in|from|of|inside|for|within) (?:the |my )?(?:{PROJECT}(?: called| named)? (.+)|([\w.'’-]+(?: (?!in |under |from )[\w.'’-]+)*) {PROJECT})$");
    if let Some(g) = crate::text_policy::remove(&scope, &mut rest)
        .or_else(|| crate::text_policy::remove(r"\b(?:(?:that|which)(?:['’]s| is) )?(?:under|inside|within) (.+)$", &mut rest)) { place = project(&g.concat()); }
    rest = rest.trim().to_owned();
    if let Some(g) = captures(&format!(r"^.*?\b{t} (?:called|named|titled) (.+)$"), &rest) {
        return (g[0].clone(), place, 0);
    }
    if place.is_empty() {
        if let Some(g) = captures(&format!(r"^(.*?\b{t}(?: (?:number |#)?\w+)?) (?:in|from|of|for|on) (.+)$"), &rest) {
            rest = g[0].clone();
            place = project(&g[1]);
        }
    }
    if let Some(g) = captures(&format!(r"^(?:the |my )?(?:very )?(\w+)(?: one)? {t}$|^(?:the |my )?{t} (?:number |no\.? |#)?(\w+)$"), &rest) {
        if let Some(n) = position(&g.concat()).filter(|_| !g[0].eq_ignore_ascii_case("one")) { value = n; rest.clear(); }
    }
    rest = replace(&format!(r"(?i)\b{t}\b"), &rest, " ");
    rest = replace(r"\s+", rest.trim_matches(|c| " ,.".contains(c)), " ");
    rest = replace(r"(?i)^(?:(?:the|my|a|an|this|that|current|one|called|named|titled|about|with|where|which|is|says|name)\b ?)+|(?: (?:the|that|which|is))+$", rest.trim(), "");
    if let Some(g) = captures(r"^(?:in|from|of|for|on) (.+)$", &rest) {
        if place.is_empty() { place = project(&g[0]); }
        rest.clear();
    }
    if !mode.is_empty() && place.is_empty() && !rest.is_empty() { place = project(&rest); }
    (if mode.is_empty() { rest } else { mode.to_owned() }, place, value)
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct ThreadRow {
    pub title: String,
    pub project: String,
    pub status: String,
}

/// Split "stepCount" and "v2" as they are spoken.
fn words(text: &str) -> Vec<String> {
    let mut out = String::new();
    let mut last = ' ';
    for c in text.chars() {
        if c.is_uppercase() && last.is_lowercase() || c.is_ascii_digit() != last.is_ascii_digit() { out.push(' '); }
        last = c;
        out.push(if c.is_alphanumeric() { c.to_ascii_lowercase() } else { ' ' });
    }
    out.split_whitespace().map(|w| match w {
        "zero" => "0".into(),
        _ => NUMBERS.iter().position(|&n| n == w).map_or_else(|| w.to_owned(), |i| (i + 1).to_string()),
    }).collect()
}

// Compare whole words, including joined or split spellings. Never guess a number.
fn score(said: &str, name: &str) -> u8 {
    let parts = words(name);
    if said.is_empty() || parts.is_empty() { return 0; }
    let full = parts.concat();
    if full == said { return 100; }
    let said_len = said.chars().count();
    if said_len < 3 || said.len() > 300 { return 0; }
    let digits: String = said.chars().filter(char::is_ascii_digit).collect();
    let mut best = 0;
    for start in 0..parts.len() {
        let mut phrase = String::new();
        for part in &parts[start..] {
            phrase.push_str(part);
            if phrase == said { return 90; }
            if phrase.len() > said.len() + 2 { break; }
            if said.len().abs_diff(phrase.len()) > 2 { continue; }
            let short = phrase.chars().count().min(said_len);
            if short < 4 || !phrase.chars().filter(char::is_ascii_digit).eq(digits.chars()) { continue; }
            let distance = crate::alias::levenshtein(&phrase, said);
            if distance == 1 || distance == 2 && short >= 8 {
                let base = if phrase == full { 85 } else { 80 };
                best = best.max(base - distance as u8);
            }
        }
    }
    best
}

fn best_matches(rows: &[ThreadRow], scope: &[usize], query: &str, project: bool) -> Vec<usize> {
    let name = |i: usize| if project { &rows[i].project } else { &rows[i].title };
    let said = words(query).concat();
    let mut best = 0;
    let mut found = Vec::new();
    for &i in scope {
        let fit = score(&said, name(i));
        if fit > best { best = fit; found.clear(); }
        if fit > 0 && fit == best { found.push(i); }
    }
    // A project picker takes the first match. Don't guess between two names.
    if (project || best < 90) && found.windows(2).any(|pair| name(pair[0]) != name(pair[1])) { return vec![]; }
    found
}

/// Threads that fit, in the order of the list. `spoken` may be "#running" or "#waiting".
#[uniffi::export]
pub fn match_threads(spoken: String, project: String, position: i32, threads: Vec<ThreadRow>) -> Vec<u32> {
    let mut found: Vec<usize> = (0..threads.len()).collect();
    if !project.is_empty() { found = best_matches(&threads, &found, &project, true); }
    match spoken.as_str() {
        "#running" => found.retain(|&i| has(r"(?i)^(?:working|running|connecting|starting)", &threads[i].status)),
        "#waiting" => found.retain(|&i| has(r"(?i)approval|input|waiting|question|answer", &threads[i].status)),
        "" => {}
        _ => {
            let titles = best_matches(&threads, &found, &spoken, false);
            found = if titles.is_empty() && project.is_empty() { best_matches(&threads, &found, &spoken, true) } else { titles };
        }
    }
    if position > 0 { return found.get(position as usize - 1).map(|&i| vec![i as u32]).unwrap_or_default(); }
    if position < 0 { return found.last().map(|&i| vec![i as u32]).unwrap_or_default(); }
    found.into_iter().map(|i| i as u32).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn said(text: &str, front: bool) -> String {
        match parse(text, front) {
            Some(A::Desktop { command: c }) => format!("{} {}|{}|{}", c.op, c.target, c.place, c.value),
            Some(A::OpenApp { name }) => format!("open {name}"),
            _ => "none".into(),
        }
    }

    #[test]
    fn whatever_is_written_is_sent_without_a_model() {
        for text in ["send the prompt now", "send the prompt number", "send whatever I have written", "Send what I've typed.", "press send", "click on the send button", "send it now please", "send this prompt", "submit"] {
            assert_eq!(said(text, true), "thread.write ||1", "{text}");
        }
        for text in ["send me the prompt", "send the file", "send whatever is best to Sam"] { assert_ne!(said(text, true), "thread.write ||1", "{text}"); }
        assert_eq!(said("send the prompt now", false), "none");
        assert_eq!(said("open settings in T3 ko", true), "t3.press Settings||0");
    }

    #[test]
    fn threads_are_opened_by_name_project_state_and_position() {
        for (text, expected) in [
            ("Open the thread that is running in T3 code in Jarvis code", "thread.open #running|Jarvis code|0"),
            ("can you open the threat that is in the left side side bar of T3 code under the project Garden_app", "thread.open |Garden_app|0"),
            ("open the thread from the left hand side side bar Garden cool", "thread.open Garden cool||0"),
            ("open the thread fix login", "thread.open fix login||0"), ("open the fix login page thread", "thread.open fix login page||0"),
            ("open T3 code and open the thread about fix login", "thread.open fix login||0"), ("in D3 code, go to the second thread", "thread.open ||2"),
            ("go to the first thread in the garden project", "thread.open |garden|1"), ("open thread number three", "thread.open ||3"),
            ("open the last thread", "thread.open ||-1"), ("open the thread called salt and pepper", "thread.open salt and pepper||0"),
            ("open the working thread", "thread.open #running||0"), ("open the project garden app in T3 code", "thread.open |garden app|0"),
            ("open the chat about the login page in tea three code", "thread.open login page||0"),
            ("open the thread that is waiting for me", "thread.open #waiting||0"),
            ("next thread", "thread.next ||0"), ("go to the previous thread in T3 code", "thread.previous ||0"),
            ("new thread", "thread.new ||0"), ("start a new thread in garden app", "thread.new |garden app|0"),
            ("create a thread in the project garden", "thread.new |garden|0"), ("open a new thread under the garden project in T3 code", "thread.new |garden|0"),
            ("in the I want you to create a new trade in project lantern", "thread.new |lantern|0"), ("open new thread in T3 code", "thread.new ||0"),
            ("go back to T3 code", "open T3 Code"), ("switch to d3 code", "open T3 Code"), ("search threads for login", "thread.search login||0"), ("what threads are running", "thread.list #running||0"),
            ("show me the threads in T3 code", "thread.list ||0"), ("what is running in T3 code", "thread.list #running||0"),
            ("settle this thread", "thread.settle ||0"), ("snooze the login thread", "thread.snooze login||0"),
            ("stop the thread", "thread.stop ||0"), ("stop the running thread in garden app", "thread.stop #running|garden app|0"), ("stop the login thread", "thread.stop login||0"),
        ] { assert_eq!(said(text, false), expected, "{text}"); }
    }

    #[test]
    fn words_for_a_thread_and_panels() {
        for (text, expected) in [
            ("ask T3 code to fix the login page and add a test", "thread.write fix the login page and add a test||1"),
            ("tell the login thread to open the settings", "thread.write open the settings|login|1"),
            ("tell this thread to continue", "thread.write continue||1"),
            ("type hello there in T3 code", "thread.write hello there||0"), ("write please check the tests in the login thread", "thread.write please check the tests|login|0"),
            ("open the terminal in T3 code", "t3.key terminal.toggle||1"), ("hide the sidebar in T3 code", "t3.key sidebar.toggle||-1"),
            ("change the model in T3 code", "t3.key modelPicker.toggle||1"), ("show the diff in t3 code", "t3.key diff.toggle||1"),
        ] { assert_eq!(said(text, false), expected, "{text}"); }
        for (text, expected) in [("toggle the terminal", "t3.key terminal.toggle||0"), ("send it", "thread.write ||1"), ("next chat", "thread.next ||0"), ("open the sub agents", "t3.agent ||0"), ("show me the subagents in the right side", "t3.agent ||0"), ("open the second sub agent", "t3.agent ||2"),
            ("open the sub agent for the login tests", "t3.agent login tests||0"), ("open the login tests sub agent", "t3.agent login tests||0"), ("open the running sub agent", "t3.agent #running||0"),
            ("go into harbor subagent", "t3.agent harbor||0"), ("going to harbor sub agent", "t3.agent harbor||0"), ("click on the harbor sub agent", "t3.agent harbor||0"), ("go inside the harbor subagent", "t3.agent harbor||0"),
            ("what sub agents are running", "t3.agents #running||0"), ("go back to the sub agents", "t3.agent ||0"), ("close the sub agents panel", "t3.key rightPanel.toggle||-1"),
            ("stop the login tests sub agent", "t3.agent_stop login tests||0"), ("open it in the main view", "t3.press Open in main view||0"), ("go to the previous message", "t3.press Previous turn||0"),
            ("copy the last response", "t3.copy ||0"), ("search for tokens in this thread", "t3.find tokens||0"), ("for the project lantern", "thread.new |lantern|0"), ("increase the effort", "t3.key composer.increaseEffort||0")] {
            assert_eq!(said(text, true), expected, "{text}");
        }
    }

    #[test]
    fn other_requests_are_left_alone() {
        for text in ["open T3 code", "open threads", "open the terminal", "show the sidebar", "open the thread in slack", "open the chat with Sam", "tell Sam I am late", "send it",
                     "open the project garden", "open the thread fix login and scroll down", "what is a thread", "play thread of gold", "search for thread count sheets", "open 3 tabs", "increase volume by 3"] {
            assert_eq!(said(text, false), "none", "{text}");
        }
        for text in ["open the terminal", "open Safari", "scroll down", "go back", "type hello"] { assert_eq!(said(text, true), "none", "{text}"); }
    }

    #[test]
    fn the_spoken_name_finds_the_thread() {
        let rows: Vec<ThreadRow> = [("Fix the login page", "garden_app", "Working"), ("Plan the summer trip", "garden_app", ""), ("Fix login tests", "stepCount", ""), ("Greeting", "stepCount", "Pending Approval")]
            .map(|(title, project, status)| ThreadRow { title: title.into(), project: project.into(), status: status.into() }).to_vec();
        let find = |name: &str, project: &str, position: i32| match_threads(name.into(), project.into(), position, rows.clone());
        assert_eq!(find("fix the login page", "", 0), [0]);
        assert_eq!(find("fixed log in tests", "", 0), [2]);
        assert_eq!(find("login", "", 0), [0, 2]);
        assert_eq!(find("login", "step count", 0), [2]);
        assert_eq!(find("summer trips", "", 0), [1]);
        assert_eq!(find("gardin app", "", 0), [0, 1]);
        assert_eq!(find("", "Garden app", 0), [0, 1]);
        assert_eq!(find("", "garden", 2), [1]);
        assert_eq!(find("#running", "", 0), [0]);
        assert_eq!(find("#waiting", "", 0), [3]);
        assert_eq!(find("", "", -1), [3]);
        assert!(find("rocket engine", "", 0).is_empty());
        assert!(find("", "rocket", 0).is_empty());
        assert!(find("", "", 9).is_empty());
    }

    #[test]
    fn speech_restarts_and_ambiguous_names() {
        for (text, expected) in [
            ("in T3Code can you please open open the thread named waiting room", "thread.open waiting room||0"),
            ("uh um open the the thread under project ruby", "thread.open |ruby|0"),
            ("open the thread called one", "thread.open one||0"),
            ("open the trend in project lighthouse in tea three cold", "thread.open |lighthouse|0"),
            ("open the last running thread in meadow", "thread.open #running|meadow|-1"),
            ("open the thread that's waiting for me in the valley project", "thread.open #waiting|valley|0"),
            ("show me the thread that needs my input", "thread.open #waiting||0"),
            ("show all the threads that are running", "thread.list #running||0"),
            ("are there any active threads", "thread.list #running||0"),
            ("which threads need my input", "thread.list #waiting||0"),
            ("open thread number four in willow", "thread.open |willow|4"),
            ("take me to the next thread", "thread.next ||0"),
            ("go back one thread", "thread.previous ||0"),
            ("find all threads with notifications", "thread.search notifications||0"),
            ("close the thread named old tests", "thread.settle old tests||0"),
            ("stop the last running thread", "thread.stop #running||-1"),
            ("tell the thread called lint to check the logs now", "thread.write check the logs now|lint|1"),
            ("put Hello in the message box in T3 code", "thread.write Hello||0"),
        ] { assert_eq!(said(text, false), expected, "{text}"); }
        for (text, expected) in [
            ("show the sub agent named audio", "t3.agent audio||0"),
            ("open the third subject on the right side", "t3.agent ||3"),
            ("open the sub agent from the right hand side panel called cleanup", "t3.agent cleanup||0"),
            ("list all running sub agents", "t3.agents #running||0"),
            ("stop the running sub agent", "t3.agent_stop ||0"),
            ("open the integrated terminal", "t3.key terminal.toggle||1"),
            ("open the reasoning effort menu", "t3.key composer.effort||1"),
            ("copy the latest response to the clipboard", "t3.copy ||0"),
            ("look through the current thread for API", "t3.find API||0"),
            ("send try again to the thread named login", "thread.write try again|login|1"),
        ] { assert_eq!(said(text, true), expected, "{text}"); }
    }

    #[test]
    fn leave_other_apps_and_unclear_requests_alone() {
        for text in [
            "show point me where android studio is there", "in the in the panel I meant going tea",
            "highlight the last row", "make this shorter", "delete those simulators",
            "write a better prompt that explains how to open a thread", "write a summary of the messages in this thread",
            "open the terminal", "open the downloads folder", "open the garden project in Finder",
            "open the chat with Sam", "new chat in ChatGPT", "open a terminal session", "open the subject",
            "open the thread in Slack", "archive the mail thread", "send a reply to the Slack thread",
            "find a file called thread", "play thread of gold", "search for thread pool examples",
            "what thread is causing this crash", "which agents support this model", "how many threads can a cpu run",
            "stop working on this thread", "stop the threat", "stop the second sub agent", "stop all the subagents",
            "stop the thread named", "stop the thread and delete it", "close the file in the thread",
            "settle the thread if the tests pass", "send me to the thread", "send the file to this thread",
        ] {
            for front in [false, true] { assert_eq!(said(text, front), "none", "{text} (front={front})"); }
        }
    }

    #[test]
    fn names_must_fit_the_number_and_project() {
        let rows = [
            ("Fix login tests 2", "orchid_code"), ("Fix login tests 3", "orchid_code"),
            ("Build bluebird icons", "river_core"), ("Run API v2", "river_code"),
            ("AI", "ai"), ("UI", "ui"), ("Cat", "map"), ("Catalog", "maps"),
        ].map(|(title, project)| ThreadRow { title: title.into(), project: project.into(), status: "Working".into() });
        for (spoken, folder, pos, expected) in [
            ("orchid cool", "", 0, vec![0, 1]), ("fix log in tests two", "", 0, vec![0]),
            ("blue bird", "", 0, vec![2]), ("run api v two", "river code", 0, vec![3]),
            ("a i", "", 0, vec![4]), ("cat", "", 0, vec![6]), ("", "maps", 0, vec![7]),
            ("fix login tests four", "", 0, vec![]), ("run API v3", "", 0, vec![]),
            ("fix database tests", "", 0, vec![]), ("login", "unknown", 0, vec![]),
            ("#running", "unknown", 1, vec![]), ("", "river", 0, vec![]), ("", "river cone", 0, vec![]),
            ("i", "", 0, vec![]), ("cats", "", 0, vec![]), ("", "mat", 0, vec![]),
        ] {
            assert_eq!(match_threads(spoken.into(), folder.into(), pos, rows.to_vec()), expected, "{spoken} in {folder}");
        }
    }

    #[test]
    fn commits_use_the_message_the_user_copied() {
        for (text, expected) in [
            ("click on the dropdown", "menu"), ("open the drop down next to commit and push", "menu"), ("click on the arrow beside the commit button", "menu"),
            ("click on the dropdown and then click on comment", "commit"), ("click on the dropdown and click on the dropdown and then click on the commit", "commit"),
            ("just commit", "commit"), ("commit the changes", "commit"), ("click on commit", "commit"), ("commit but don't push", "commit"), ("commit and don't push", "commit"),
            ("click on comment and push", "commit_push"), ("commit and push", "commit_push"), ("commit and push the changes", "commit_push"), ("push it to GitHub", "push"), ("push", "push"),
            ("go into commit and paste it there", "fill"), ("paste the commit message", "fill"), ("paste the message into the commit box", "fill"),
            ("commit with the message I copied", "send"), ("commit it with my message and push", "send_push"), ("paste my commit message and commit", "send"),
            ("select the dropdown and go into the commit and paste that there and once it is pasted there then I wanted it to push", "send_push"),
            ("click the dropdown, go to commit, paste the message I copied, commit and then push", "send_push"),
            ("comment", "none"), ("paste it", "none"), ("paste it there", "none"), ("don't commit", "none"), ("commit and close the window", "none"), ("write a commit message", "none"),
            ("commit everything with a good message", "none"), ("push the button on the left", "none"), ("open the model dropdown", "none"),
        ] {
            assert_eq!(said(text, true), if expected == "none" { "none".into() } else { format!("t3.git {expected}||0") }, "{text}");
            assert_eq!(said(text, false), "none", "{text}");
        }
        assert_eq!(said("commit with the message Fix the login page and the menu and push", true), "t3.git send_push|Fix the login page and the menu|0");
        assert_eq!(said("commit with the message fix typo", true), "t3.git send|fix typo|0");
        assert_eq!(commit_message("cd ~/x && git add -A && git commit -F - <<'EOF'\nTurn it on\n\nMore words\nEOF\ngit push".into()), "Turn it on\n\nMore words");
        assert_eq!(commit_message("git commit -am \"Fix \\\"it\\\"\"".into()), "Fix \"it\"");
        assert_eq!(commit_message(" Fix git commits\n\nSo they work ".into()), "Fix git commits\n\nSo they work");
    }
}
