//! Direct Mac control: windows, tabs, editing keys, scrolling, system switches
//! and files. Every phrase here has one meaning, so no model is involved.
//! macOS effects and confirmation prompts stay in Swift.
use crate::actions::{DisplayAction, MediaAction, PlannedAction as A};
use crate::local_search::{SearchDate, SearchKind, SearchMode, SearchRequest};
use crate::text_policy::{captures, clean_search, has, replace};
use crate::{alias, open_target};

/// `op` is a fixed identifier that Swift maps to its own enum.
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct DesktopCommand {
    pub op: String,
    pub target: String,
    pub place: String,
    pub value: i32,
}

#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum FileOperation {
    Open,
    Reveal,
    Move,
    Trash,
}

/// One file picked by its description. `newest` takes the latest match
/// instead of asking which one.
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct FileTask {
    pub operation: FileOperation,
    pub request: SearchRequest,
    pub newest: bool,
    pub destination: String,
    /// The files selected in Finder. Never set from a spoken name.
    pub selection: bool,
}

fn command(op: &str) -> Option<A> {
    full(op, "", "", 0)
}
fn on(op: &str, target: &str) -> Option<A> {
    full(op, target, "", 0)
}
fn full(op: &str, target: &str, place: &str, value: i32) -> Option<A> {
    Some(A::Desktop {
        command: DesktopCommand { op: op.into(), target: target.trim().into(), place: place.into(), value },
    })
}

/// Whole-phrase commands. Anchored, so extra words fall through to the planner.
const PHRASES: &[(&str, &str)] = &[
    (r"(?:show|go to|reveal) (?:the |my )?desktop|hide all (?:the )?windows", "system.show_desktop"),
    (r"(?:open |show )?mission control|show (?:me )?all (?:the |my )?(?:open )?windows", "system.mission_control"),
    (r"lock (?:the |my |this )?(?:screen|mac|computer|laptop)|lock it", "system.lock"),
    (r"(?:put|send) (?:the |my |this )?(?:mac|computer|laptop|system) to sleep|sleep (?:the |my )?(?:mac|computer|laptop)|(?:mac |computer )go to sleep", "system.sleep"),
    (r"sleep (?:the |my )?(?:display|screen|monitor)s?|turn off (?:the |my )?(?:display|screen|monitor)s?|turn (?:the |my )?(?:display|screen|monitor)s? off", "system.display_sleep"),
    (r"(?:turn on|enable|switch to|use) (?:the )?dark mode|dark mode(?: on)?|turn dark mode on|(?:turn off|disable) (?:the )?light mode", "system.dark_on"),
    (r"(?:turn off|disable) (?:the )?dark mode|dark mode off|turn dark mode off|(?:turn on|enable|switch to|use) (?:the )?light mode|light mode(?: on)?", "system.dark_off"),
    (r"toggle (?:the )?dark mode", "system.dark_toggle"),
    (r"(?:turn on|enable|switch on) (?:the |my )?wi-?\s?fi|(?:turn |switch )?(?:the )?wi-?\s?fi on", "system.wifi_on"),
    (r"(?:turn off|disable|switch off) (?:the |my )?wi-?\s?fi|(?:turn |switch )?(?:the )?wi-?\s?fi off", "system.wifi_off"),
    (r"(?:turn on|enable|switch on) (?:the |my )?bluetooth|(?:turn |switch )?(?:the )?bluetooth on", "system.bluetooth_on"),
    (r"(?:turn off|disable|switch off) (?:the |my )?bluetooth|(?:turn |switch )?(?:the )?bluetooth off", "system.bluetooth_off"),
    (r"(?:turn on|turn off|enable|disable|toggle) (?:the )?(?:do not disturb|dnd|focus(?: mode)?)", "system.focus"),
    (r"(?:take|capture|grab) (?:a |the )?(?:screenshot|screen shot|screen)(?: of (?:the |my )?(?:whole |entire |full )?(?:screen|desktop))?|screenshot", "screenshot.full"),
    (r"(?:take |capture |grab )?(?:a )?(?:screenshot|screen shot|snapshot) (?:of )?(?:(?:this|the|the current|my|that) (?:window|app|page|tab|website|site|video|chat|thing)|this|it|that|here)", "screenshot.window"),
    (r"(?:take |capture |grab )?(?:a )?(?:screenshot|screen shot) (?:of )?(?:a |the |this )?(?:selection|area|part|region)(?: of (?:the |my )?screen)?", "screenshot.selection"),
    (r"(?:start )?(?:record|recording) (?:the |my )?screen|(?:start )?(?:a )?screen recording", "screenshot.record"),
    (r"empty (?:the |my )?(?:trash|bin|trash can|recycle bin)", "system.empty_trash"),
    (r"(?:restart|reboot) (?:the |my |this )?(?:mac|computer|laptop|system)", "system.restart"),
    (r"(?:shut down|shutdown|turn off|power off) (?:the |my |this )?(?:mac|computer|laptop|system)", "system.shutdown"),
    (r"(?:log out|sign out)(?: of (?:the |my |this )?(?:mac|computer))?", "system.logout"),
    (r"eject (?:the |my |all |all the )?(?:external )?(?:drives?|disks?|usb(?: drive)?)", "system.eject"),
    (r"(?:quit|close) (?:all|every)(?: (?:the |my |open |running )*(?:apps?|applications?))|(?:quit|close) everything", "app.quit_all"),
    (r"hide (?:all )?(?:the )?(?:other apps|others|other windows|everything else)", "app.hide_others"),
    (r"(?:list|name)(?: me)? (?:the |all |all the |my )?(?:(?:open|running) )?(?:apps|applications)(?: (?:that are )?(?:open|running))?(?:(?: in)?(?: the)? background)?", "info.apps"),
    // People want to see their apps, not read their names.
    (r"(?:(?:what|which|how many)(?: all)?(?: the| my)? (?:apps|applications)|(?:show|see|let me see|i want to see)(?: me)? (?:(?:which|what|how many)(?: all)? )?(?:the |all |all the |my |all my )?(?:(?:open|running) )?(?:apps|applications|windows))(?: (?:that|which|do i have|i have|are|is|currently|all|now|right now|there))*(?: (?:open|opened|running))?(?:(?: in| on)?(?: the| my)? background)?(?: on (?:my|the|this) (?:mac|computer|screen))?", "system.mission_control"),
    (r"(?:close|exit|leave|hide) mission control", "mission.close"),
    (r"(?:press|hit|click(?: on)?) (?:the )?play(?: button)?", "media.play"),
    (r"(?:press|hit|click(?: on)?) (?:the )?pause(?: button)?", "media.pause"),
    (r"how many tabs (?:are|do i have|have i got)(?: (?:there|currently))?(?: open(?:ed)?)?(?: (?:here|in (?:brave|chrome|safari|the browser|this window)))?|(?:list|show)(?: me)? (?:all )?(?:the |my )?(?:open )?tabs|(?:what|which) tabs (?:are|do i have) open", "info.tabs"),
    (r"(?:how much|what(?:'s| is)(?: my| the)?) (?:free |available )?(?:disk |storage )?(?:storage|space|disk space)(?: (?:is|do i have|have i got))?(?: (?:left|free|available|remaining))*(?: on (?:my|the|this) (?:mac|computer|disk))?|(?:check|show)(?: me)? (?:the |my )?(?:free )?(?:storage|disk space)", "info.storage"),
    (r"how much (?:free )?(?:ram|memory)(?: (?:is|do i have))?(?: (?:left|free|available|used|in use|being used))*|(?:check|show)(?: me)? (?:the |my )?(?:ram|memory)(?: usage)?", "info.memory"),
    (r"(?:what(?:'s| is) |show (?:me )?|tell me )?my (?:local )?ip(?: address)?", "info.ip"),
    (r"(?:open )?(?:a )?new tab(?: here)?", "tab.new"),
    (r"(?:close|shut|dismiss) (?:this |that |the |the current |current |my )?tab(?: here)?", "tab.close"),
    (r"(?:reopen|restore|bring back|undo close)(?: (?:the |my |that )?(?:last |closed |last closed )?tab)(?: (?:that )?(?:i|you) (?:just )?closed)?", "tab.reopen"),
    (r"(?:go to |switch to )?(?:the )?next tab", "tab.next"),
    (r"(?:go to |switch to )?(?:the )?(?:previous|last) tab", "tab.previous"),
    (r"(?:open )?(?:a )?new window", "window.new"),
    (r"(?:go to |switch to )?(?:the )?(?:next|other) window|switch windows?", "window.next"),
    (r"close (?:this|the|the current|current) window", "window.close"),
    (r"(?:un-?minimi[sz]e|restore|bring back) (?:this |the |my )?(?:last )?window", "window.restore"),
    (r"(?:go |take me )?back(?: (?:a |one )?page)?|(?:(?:go|take me|return)(?: back)? to )?(?:the )?(?:previous page|page before|last page)", "nav.back"),
    (r"(?:go )?forward(?: (?:a |one )?page)?", "nav.forward"),
    (r"(?:refresh|reload)(?: (?:this|it|(?:this |the |my )?(?:page|tab|site|website|window|browser)))?(?: again)?", "nav.reload"),
    (r"scroll (?:all the way )?(?:up )?to (?:the )?(?:very )?(?:top|start|beginning)|scroll all the way up|(?:go|jump|get|take me)(?: all the way)?(?: back)?(?: up)? to (?:the )?(?:very )?top(?: of (?:the |this )?page)?", "scroll.top"),
    (r"scroll (?:all the way )?(?:down )?to (?:the )?(?:very )?(?:bottom|end)|scroll all the way down|(?:go|jump|get|take me)(?: all the way)?(?: down)? to (?:the )?(?:very )?(?:bottom|end)(?: of (?:the |this )?page)?", "scroll.bottom"),
    (r"page down", "scroll.page_down"),
    (r"page up", "scroll.page_up"),
    (r"copy(?: (?:that|this|it|the selection|the selected text))?", "edit.copy"),
    (r"cut(?: (?:that|this|it|the selection))?", "edit.cut"),
    (r"paste(?: (?:that|this|it|(?:the |my |that )?(?:screenshot|screen shot|picture|image|link|clipboard)))?(?: here)?", "edit.paste"),
    (r"undo(?: (?:the |that |your )?(?:last )?(?:pasting|paste|typing|text|scrolling|scroll|move|click|drawing|change)| (?:that|this|it|the last (?:change|thing|step|action)|(?:everything|what|all) you(?: just)? did))?|(?:take|put) (?:that|it) back(?: (?:how|the way) it was)?", "edit.undo"),
    (r"redo(?: (?:that|this|it))?", "edit.redo"),
    (r"select (?:all|everything)(?: (?:the )?text)?", "edit.select_all"),
    (r"(?:open|show|launch|bring up)(?: me)? (?:the )?spotlight(?: search)?", "system.spotlight"),
    (r"save(?: (?:this|it|that|the|my|this file|the file|the document|this document|my work))?", "edit.save"),
    (r"print (?:this|it|the|this page|the page|this document|the document)", "edit.print"),
    (r"zoom in(?: (?:on )?(?:the |this )?(?:page|window))?(?: a (?:bit|little)| (?:some )?more)?|make (?:the |this )?(?:text|page|letters|writing|font) (?:a (?:bit|little) )?(?:bigger|larger)", "view.zoom_in"),
    (r"zoom out(?: (?:of )?(?:the |this )?(?:page|window))?(?: a (?:bit|little)| (?:some )?more)?|make (?:the |this )?(?:text|page|letters|writing|font) (?:a (?:bit|little) )?smaller", "view.zoom_out"),
    (r"(?:reset (?:the )?zoom|actual size|zoom to 100(?: ?%| percent)?)", "view.zoom_reset"),
    (r"(?:cancel|stop|clear) (?:the |my |all )?timers?", "timer.cancel"),
    (r"(?:start |begin )?(?:a )?new conversation|start (?:over|afresh) with (?:the )?assistant|forget (?:this|our|the) conversation", "agent.reset"),
    (r"(?:clear|remove|erase|hide) (?:the |your |all |all the )?(?:marks|markings|drawings|annotations)(?: (?:on|from|off) (?:the |my )?screen)?|(?:clear|clean|wipe)(?: up| off)? (?:the |my |this )?(?:whole |entire )?screen", "mark.clear"),
    (r"(?:(?:turn on|enable|start|switch on|open|enter|go into|switch to) (?:the )?)?(?:assistant|skydive|ai) mode(?: on)?|(?:turn on|start) (?:the )?(?:assistant|skydive)", "agent.on"),
    (r"pause (?:listening|the (?:microphone|mic|assistant)|assistant mode|jarvis|yourself)|mute (?:yourself|the (?:microphone|mic)|my mic(?:rophone)?)", "agent.pause"),
    (r"(?:turn off|disable|stop|end|switch off|exit|leave|close) (?:the )?(?:(?:assistant|skydive|ai) mode|assistant|skydive)|(?:assistant|skydive|ai) mode off", "agent.off"),
    (r"(?:turn on|enable|start|switch on|open) (?:the )?(?:live control|screen control|computer use)(?: mode)?", "control.on"),
    (r"(?:turn off|disable|stop|switch off|exit) (?:the )?(?:live control|screen control|computer use)(?: mode)?", "control.off"),
];

const WINDOW: &str = r"(?:(?:this|the|my|the current|current)(?: (?:window|app))?|it|window)";

/// "use Claude Code": which subscription answers what Jarvis cannot. "Switch
/// to Claude" stays with the app of that name.
fn assistant(text: &str) -> Option<A> {
    let name = r"(codex|claude(?: code)?|anti ?gravity|open ?code)";
    [format!(r"^use {name}(?: (?:instead|from now on|for (?:this|commands|requests|jarvis|live control)))?$"),
     format!(r"^(?:switch|change|set) (?:the |my )?(?:ai|assistant|ai assistant|agent)(?: over)? to {name}$")]
        .iter().find_map(|p| captures(p, text)).and_then(|g| on("agent.use", &g[0]))
}

/// Empty means the window in front; anything else is an app name.
fn window_target(raw: &str) -> String {
    if has(&format!(r"(?i)^{WINDOW}$"), raw.trim()) { return String::new(); }
    let name = replace(r"(?i)^(?:the|my) |(?: window| app)$", raw.trim(), "");
    alias::resolve(&name)
}

/// "Drag this window to the right": held by its title bar and moved, at the same size.
fn dragging(text: &str) -> Option<A> {
    let name = r"([\w .'&+-]{1,60}?)";
    let little = r"(a (?:little|bit|little bit)|slightly)";
    let spot = r"(?:(?:to|towards?|into|in|at|on|onto|over) )*(?:the |my |your )?(?:very )?((?:top|bottom|upper|lower)[ -](?:left|right)|left|right|top|bottom|up|down|cent(?:er|re)|middle|around|here|(?:other|next|second) (?:screen|display|monitor))(?:[- ]hand)?(?: (?:side|edge|corner))?(?: of (?:the |my )?(?:screen|display))?";
    let end = format!(r"(?: {little})? {spot}(?: {little})?$");
    // "Just drag it and try to place it at the bottom left", "drag WhatsApp move it to the right".
    let and = r"(?:,? (?:and |then |and then )?(?:try to |please )?(?:drag|move|pull|slide|place|put|drop|bring|take|keep|snap)(?: (?:it|that|this))?)?";
    // The timeline of a video has a place in time, not on the screen.
    if let Some(action) = position(text) { return Some(action); }
    let g = captures(&format!(r"^(?:(?:just|now|please|and|okay|so|try to|can you|could you) )*(?:drag|slide|pull|shift|nudge)(?: and (?:drag|move))? {name}{and}{end}"), text)
        .or_else(|| captures(&format!(r"^(?:hold|grab|take|pick up) (?:on to |onto )?{name} and (?:drag|move|pull|slide)(?: (?:it|that|this))?{end}"), text))
        .or_else(|| captures(&format!(r"^move {name} {little} {spot}()$"), text))
        .or_else(|| captures(&format!(r"^move {name}() {spot} {little}$"), text))
        .or_else(|| captures(&format!(r"^move {name}() (around)()$"), text))?;
    let whole = replace(r"(?i) window$", &g[0], "");
    let is_window = has(&format!(r"(?i)^{WINDOW}$"), &g[0]) || whole != g[0] || alias::known_name(&whole).is_some();
    if !is_window { return None; }
    let place = g[2].to_lowercase().replace('-', " ").replace("upper", "top").replace("lower", "bottom").replace("centre", "center").replace("middle", "center");
    let place = replace(r"^(?:other|next|second) .*", &replace("^down$", &replace("^up$", &place, "top"), "bottom"), "next");
    full("window.drag", &window_target(&g[0]), &place, i32::from(!g[1].is_empty() || !g[3].is_empty()))
}

/// "Drag the first card to Done": two things in the same window.
fn drag_item(text: &str) -> Option<A> {
    let g = captures(r"^drag (?:and drop )?(?:the |this |that )?(.{1,60}?) (?:to|onto|into|on|over to|next to|and drop it (?:on|onto|in|into)) (?:the )?(.{1,60})$", text)?;
    full("ui.drag", &g[0], &g[1], 0)
}

/// Things people place on a page or drawing, which are no apps.
const NOT_A_WINDOW: &str = r"(?i)\b(?:text|image|picture|photo|logo|button|note|number|title|drawing|circle|arrow|box|file|cursor|pointer|mouse)\b";

fn windows(text: &str) -> Option<A> {
    // Two windows in one request are two steps, never one window with a long name.
    if has(r"(?i) (?:to|on|onto|in|at) (?:the )?(?:left|right|top|bottom)\b.* and .+", text) { return None; }
    let name = r"([\w .'&+-]{1,40}?)";
    if let Some(g) = captures(&format!(r"^minimi[sz]e(?: {name})?$"), text) {
        return on("window.minimize", &window_target(if g[0].is_empty() { "it" } else { &g[0] }));
    }
    for pattern in [
        format!(r"^(?:exit|leave|get out of|turn off|close) (?:the )?full ?screen(?: mode)?$"),
        format!(r"^un-?full ?screen {name}$"),
    ] {
        if captures(&pattern, text).is_some() { return command("window.exit_fullscreen"); }
    }
    if has(r"(?i)^(?:(?:go|enter|turn on) )?full ?screen(?: mode)?$", text) { return command("window.fullscreen"); }
    if let Some(g) = captures(&format!(r"^(?:make|put|turn) {name} (?:go )?(?:in |into |to )?full ?screen(?: mode)?$"), text) {
        return on("window.fullscreen", &window_target(&g[0]));
    }
    if let Some(g) = captures(&format!(r"^(?:maximi[sz]e|fill the screen with|enlarge)(?: {name})?$"), text) {
        return on("window.maximize", &window_target(if g[0].is_empty() { "it" } else { &g[0] }));
    }
    if let Some(g) = captures(&format!(r"^cent(?:er|re) {name}$"), text) {
        return on("window.center", &window_target(&g[0]));
    }
    if let Some(g) = captures(&format!(r"^(?:move|put|bring|place|keep) {name} (?:to|in|into|at|on) (?:the |my )?(?:very |exact )?(?:cent(?:er|re)|middle)(?: of (?:the |my )?(?:screen|display))?$"), text) {
        return on("window.center", &window_target(&g[0]));
    }
    if let Some(g) = captures(&format!(r"^(?:move|put|place|position|keep|take|bring|snap|tile|send|dock) {name} (?:to|on|onto|in|into|at) (?:the |my |your )?(?:very )?(top|bottom|upper|lower)[ -](left|right)(?: (?:corner|quarter|side))?(?: of (?:the |my )?(?:screen|display))?$"), text) {
        if has(NOT_A_WINDOW, &g[0]) { return None; }
        let row = if g[1].eq_ignore_ascii_case("top") || g[1].eq_ignore_ascii_case("upper") { "top" } else { "bottom" };
        return on(&format!("window.{row}_{}", g[2].to_lowercase()), &window_target(&g[0]));
    }
    if let Some(g) = captures(&format!(r"^(?:move|put|place|position|snap|tile|send|dock) {name} (?:to|on|onto|in|at)? ?(?:the |my |your )?(left|right|top|bottom)(?:[- ]hand)?(?: (?:half|side|edge))?(?: of (?:the |my )?(?:screen|display))?$"), text) {
        return on(&format!("window.{}", g[1].to_lowercase()), &window_target(&g[0]));
    }
    if let Some(g) = captures(&format!(r"^(?:move|put|send) {name} (?:to|on|onto) (?:the |my )?(?:other|next|second|external) (?:display|screen|monitor)$"), text) {
        return on("window.next_display", &window_target(&g[0]));
    }
    None
}

fn apps(text: &str) -> Option<A> {
    if let Some(g) = captures(r"^force (?:quit|close|stop) (?:the )?(.{1,40}?)(?: app)?$", text) {
        return on("app.force_quit", &alias::resolve(&g[0]));
    }
    if let Some(g) = captures(r"^hide (?:the )?(.{1,40}?)(?: app| window)?$", text) {
        if g[0].split_whitespace().count() <= 3 { return on("app.hide", &window_target(&g[0])); }
    }
    if let Some(g) = captures(r"^(switch|go|change|jump|move)(?: back| over)? to (?:the )?(.{1,40}?)(?: app)?$", text) {
        let name = g[1].trim();
        // "switch to X" names an app; "go to X" also names sites and places.
        if let Some(folder) = known_folder(name) { return Some(A::OpenFolder { path: folder.into() }); }
        if let Some(app) = alias::known_name(name) { return Some(A::OpenApp { name: app }); }
        if let Some(url) = open_target::site_url(name.to_owned()) { return Some(A::OpenUrl { url }); }
        let vague = has(r"(?i)\b(?:settings|preferences|song|track|tab|window|page|mode|playlist|display|monitor|screen|\d+p?|sleep|full|half)\b|^\d+k$", name);
        if g[0].eq_ignore_ascii_case("switch") && !vague && name.split_whitespace().count() <= 3 {
            return Some(A::OpenApp { name: alias::resolve(name) });
        }
    }
    None
}

/// "scroll.again" repeats the last direction, which Swift remembers.
fn scrolling(text: &str) -> Option<A> {
    // Speech recognition often writes "scroll" as one of these.
    let text = &replace(r"(?i)^(?:school|score|screw|scrolls|scrolled|scrawl|crawl|skull|stroll|scroll it) (?=\S)", text, "scroll ");
    // "Scroll a little down" is also heard as "slow little down".
    let text = &replace(r"(?i)^(?:slow|slower|scroll|scrolling) (?:a )?(?=little (?:bit )?(?:down|up)$)", text, "scroll a ");
    if let Some(action) = scroll_on(text).or_else(|| scroll_here(text)) { return Some(action); }
    // "scroll the right side down", "scroll the sidebar": a part of the window.
    let part = r"(?:(left|right)(?:[- ]?hand)?[- ]?(?:side)?[- ]?(?:side ?bar|side|bar|pane|panel|part|column|list|half)|(side ?bar|(?:threads?|threats?|treads?|chats?|conversations?|projects?)(?: (?:section|list|area|panel|part|side ?bar|side|column|menu|bar))?|list of (?:threads|threats|chats|projects)))";
    // "Scroll in the threads section", "scroll down the left side bar", "scroll the sidebar up".
    let text = &replace(r"(?i)^(?:just |only )+(?=scroll)|(?<=scroll) (?:only|just)\b|\b(?:only|just) (?=in\b|on\b|the\b)| (?:only|alone)$", text, "");
    // "The thread" is the list in T3 Code, where Swift knows it. "This thread" is the conversation.
    if let Some(g) = captures(r"^(scroll(?:ing)?(?: (?:up|down))?(?: a (?:little|bit|little bit|lot))?) (?:in|on|inside|within|through) the (?:thread|threat|tread)$", text) {
        if let Some(A::Desktop { command }) = scroll_here(&g[0]) { return full(&command.op, if has(r"(?i)\b(?:up|down)\b", &g[0]) { "" } else { "either" }, "thread", command.value); }
    }
    let found = captures(&format!(r"^(?:keep |start |continue )?scroll(?:ing)?((?: (?:up|down))?(?: (?:a (?:little|bit|little bit|lot)|more|slowly|fast))?)(?: (?:in|on|inside|within|through|over|at))?(?: (?:the|this|my))? {part}((?: .+)?)$"), text)
        .filter(|g| !(g[2].eq_ignore_ascii_case("chat") || g[2].eq_ignore_ascii_case("conversation") || g[2].eq_ignore_ascii_case("thread") || g[2].eq_ignore_ascii_case("project")));
    if let Some(g) = found {
        let place = if g[1].is_empty() { if g[2].to_lowercase().starts_with("side") { "sidebar" } else { "threads" }.to_owned() } else { g[1].to_lowercase() };
        let tail = replace(r"(?i)^ (?:(?:in|on|of|inside) (?:the )?(?:t ?3|d ?3|tea ?3)(?: ?code)?|there|here|please)$", &g[3], "");
        let said = format!("{}{tail}", g[0]);
        // Without a direction, a list at its end goes the other way.
        let either = !has(r"(?i)\b(?:up|down|left|right|slowly|fast)\b", &said);
        let rest = format!("scroll{said}");
        if let Some(A::Desktop { command }) = scroll_on(&rest).or_else(|| scroll_here(&rest)) { return full(&command.op, if either { "either" } else { &command.target }, &place, command.value); }
    }
    if let Some(g) = captures(r"^(.*?scroll.*?) (?:right |over |down )?(?:here|there|where (?:my|the) (?:mouse|cursor|pointer) is|under (?:my|the) (?:mouse|cursor|pointer))$", text) {
        if let Some(A::Desktop { command }) = scroll_on(&g[0]).or_else(|| scroll_here(&g[0])) { return full(&command.op, &command.target, "pointer", command.value); }
    }
    // "Scroll the Preview app", "scroll Safari down": the app stands where "the page" would.
    if let Some(g) = captures(r"^((?:keep |start |continue )?scroll(?:ing)?(?: (?:up|down))?) (?:the |my )?([\w .-]{2,30}?)( app| window)?((?: (?:up|down))?(?: (?:a (?:little|bit|lot|little bit)|slowly|fast))?)$", text) {
        let known = !g[2].is_empty() || has(r"(?i)^(?:preview|finder|terminal|quicktime(?: player)?)$", &g[1]) || alias::known_name(&g[1]).is_some();
        if known && !has(r"(?i)^(?:this|that|whole|entire|page|to|until|in|on|up|down|left|right|side)\b", &g[1]) {
            let rest = format!("{}{}", g[0], g[3]);
            if let Some(A::Desktop { command }) = scroll_on(&rest).or_else(|| scroll_here(&rest)) { return full(&command.op, &command.target, &if g[1].eq_ignore_ascii_case("preview") { "Preview".to_owned() } else { alias::resolve(&g[1]) }, command.value); }
        }
    }
    // "scroll down in Brave". Swift ignores a place that is not an open app.
    let g = captures(r"^((?:keep (?:on )?|continue |start |slowly |auto[- ]?)?scroll.*?) (?:in|on|inside|within|at) (?:the |my |this )?([\w .-]{2,30}?)(?: app| browser| window| page| tab| screen)?$", text)?;
    match scroll_on(&g[0]).or_else(|| scroll_here(&g[0]))? {
        A::Desktop { command } => full(&command.op, &command.target, &alias::resolve(&g[1]), command.value),
        _ => None,
    }
}

/// Scrolling that goes on until "stop". The value is slow, normal or fast.
fn scroll_on(text: &str) -> Option<A> {
    if has(r"(?i)^(?:stop|end|pause) (?:the )?(?:auto[- ]?)?scroll(?:ing)?$", text) { return full("scroll.stop", "", "", 0); }
    const PACE: &str = r"very slowly|slowly|slow|slower|gently|fast|faster|quickly|quick";
    let until = r"(?: (?:until|till) (?:i|you hear me) (?:say|tell you)(?: to)?(?: stop)?)";
    let g = captures(&format!(r"^((?:please )?(?:keep(?: on)?|continue|start|begin|slowly|auto[- ]?))? ?scroll(?:ing)?(?: (?:the|this) (?:page|window|list))?(?: ({PACE}))?(?: (up|down)(?:wards?)?)?(?: ({PACE}))?( continuously| nonstop| non-stop| automatically)?(?: (?:on )?(?:the|this) (?:page|window|list))?({until})?$"), text)?;
    let pace = format!("{} {} {}", g[0], g[1], g[3]).to_lowercase();
    let slow = pace.contains("slow") || pace.contains("gently");
    // "Scroll fast" is one long scroll; "scroll faster" asks for a pace.
    if g[0].is_empty() && g[4].is_empty() && g[5].is_empty() && !slow && !pace.contains("faster") { return None; }
    let value = if slow { 1 } else if pace.contains("fast") || pace.contains("quick") { 3 } else { 2 };
    full("scroll.start", &g[2].to_lowercase(), "", value)
}

fn scroll_here(text: &str) -> Option<A> {
    const LITTLE: &str = r"just a bit|just a little|(?:just )?a (?:little|tiny|small) bit(?: more)?|a (?:bit|little)(?: more)?|slightly|bit";
    const MUCH: &str = r"a lot(?: more)?|way|far|much more|much further|fast";
    let again = has(r"(?i)^(?:scroll (?:again|more|further|some more|on)|(?:a (?:little|bit)|a little bit) (?:more|further))$", text);
    if again { return full("scroll.again", "", "", if has(r"(?i)^a ", text) { 1 } else { 3 }); }
    if has(&format!(r"(?i)^scroll (?:{LITTLE}) (?:more|further)$|^scroll a (?:little bit|little|bit) more$"), text) { return full("scroll.again", "", "", 1); }
    let extent = format!(r"(?:{LITTLE}|{MUCH}|more|further|again|some more|once|twice|\d{{1,2}} times?)");
    let g = captures(&format!(r"^(?:keep |continue )?scroll(?:ing)?(?: (?:the|this) (?:page|window|list))?(?: ({extent}))?(?: (up|down|left|right)(?:wards?)?)?(?: ({extent}))?(?: (?:on )?(?:the|this) (?:page|window|list))?$"), text)?;
    let direction = if g[1].is_empty() { "down".to_owned() } else { g[1].to_lowercase() };
    let amount = format!("{} {}", g[0], g[2]);
    let value = if has(&format!(r"(?i)\b(?:{LITTLE})\b"), &amount) && !has(&format!(r"(?i)\b(?:{MUCH})\b"), &amount) { 1 }
        else if has(&format!(r"(?i)\b(?:{MUCH})\b"), &amount) { 8 }
        else if has(r"(?i)\btwice\b", &amount) { 6 }
        else { captures(r"(\d{1,2}) times?", &amount).and_then(|n| n[0].parse::<i32>().ok()).map_or(3, |n| n.clamp(1, 20) * 3) };
    full(&format!("scroll.{direction}"), "", "", value)
}

const AMOUNT: &str = r"(\d{1,3}|an?|(?:twenty|thirty|forty|fifty)(?:[ -](?:one|two|three|four|five|six|seven|eight|nine))?|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|sixty|seventy|eighty|ninety)[ -]?(second|sec|minute|min|hour|hr)s?";

fn seconds(amount: &str, unit: &str) -> i32 {
    let n = match amount.to_lowercase().as_str() {
        "a" | "an" => 1,
        spoken => spoken.parse().ok().or_else(|| crate::system_volume::number(spoken)).unwrap_or(0),
    };
    n * match unit.chars().next().map(|c| c.to_ascii_lowercase()) { Some('s') => 1, Some('m') => 60, Some('h') => 3600, _ => 0 }
}

/// "20 minutes", "1 hour and 5 minutes", "12:30" or "minute 20", in seconds.
fn moment(text: &str) -> Option<i32> {
    let text = text.trim();
    if let Some(g) = captures(r"^(?:(\d{1,2}):)?(\d{1,3}):([0-5]\d)$", text) {
        let n = |at: usize| g[at].parse::<i32>().unwrap_or(0);
        return Some(n(0) * 3600 + n(1) * 60 + n(2));
    }
    if let Some(g) = captures(r"^(?:the )?minute (\S+)$", text).or_else(|| captures(r"^(?:the )?(\S+?)(?:st|nd|rd|th)? minute(?: mark| point)?$", text)) { return Some(seconds(&g[0], "minute")).filter(|n| *n > 0); }
    let text = replace(r"(?i)^the | (?:mark|point|in)$", text, "");
    if has(r"(?i)^half (?:an|a) hour$", &text) { return Some(1800); }
    let g = captures(&format!(r"^{AMOUNT}(?:,? (?:and )?{AMOUNT})?(?:,? (?:and )?{AMOUNT})?$"), &text)?;
    let total: i32 = g.chunks(2).filter(|part| part.len() == 2 && !part[0].is_empty()).map(|part| seconds(&part[0], &part[1])).sum();
    (total > 0).then_some(total)
}

/// How far into something: "the middle", "half point", "80 percent". Thousandths.
fn share(text: &str) -> Option<i32> {
    let text = replace(r"(?i)^(?:the |a )?(?:very |exact )?| (?:mark|point|way|part|section)$", text.trim(), "").to_lowercase();
    Some(match text.as_str() {
        "middle" | "mid" | "midpoint" | "center" | "centre" | "half" | "halfway" | "one half" => 500,
        "start" | "beginning" => 0,
        "end" => 1000,
        "quarter" | "one quarter" | "first quarter" | "one fourth" => 250,
        "three quarter" | "three quarters" | "third quarter" | "last quarter" | "three fourths" => 750,
        "third" | "one third" | "first third" => 333,
        "two thirds" | "two third" | "last third" => 667,
        _ => {
            let g = captures(r"^(\S+) ?(?:%|per ?cent)$", &text)?;
            g[0].parse::<i32>().ok().or_else(|| crate::system_volume::number(&g[0])).filter(|n| (0..=100).contains(n))? * 10
        }
    })
}

/// "Go to the middle", "play this video from 20 minutes", "drag the timeline to 80 percent".
/// The place says "video" when one was named. Otherwise Swift checks that a video is in front.
fn position(text: &str) -> Option<A> {
    const IT: &str = r"(?:the |this |that |my )?(?:youtube )?(?:video|movie|clip|episode|film)";
    const BAR: &str = r"(?:the |this )?(?:video(?:'s)? )?(?:time ?line|time ?bar|slider|seek ?bar|progress ?bar|play ?head|scrubber)";
    let named = has(r"(?i)\b(?:video|movie|clip|episode|film|youtube|time ?line|seek ?bar|progress ?bar|play ?head|scrubber)\b", text);
    let text = replace(&format!(r"(?i) (?:in|on|of) (?:{IT}|{BAR}|youtube)$"), text, "");
    let g = captures(&format!(r"^(go|jump|skip|seek|move|drag|take|bring|put|set|get|fast[ -]?forward|forward|rewind|play|start|resume|continue|watch)(?: me)?(?: {IT}| {BAR}| it)?(?: (?:back|ahead|forwards?|over|playing))?(?: (?:to|from|at|in|on|until))? (.{{2,40}}?)(?: please)?$"), &text)?;
    let plays = has(r"(?i)^(?:play|start|resume|continue|watch)$", &g[0]);
    let to = has(r"(?i) (?:to|from|at|in|on|until) ", &text);
    if let Some(at) = moment(&g[1]).filter(|_| to) {
        // "Set it to 5:30" may be an alarm.
        if !named && has(r"(?i)^(?:set|put|get)$", &g[0]) { return None; }
        return full("media.jump", "", if named { "video" } else { "" }, at);
    }
    let part = share(&g[1])?;
    let edge = part == 0 || part == 1000;
    // "Go to the end" is the page's end unless a video was named.
    if !named && (edge && !has(r"(?i)^(?:skip|seek|rewind|fast[ -]?forward|forward)$", &g[0]) || has(r"(?i)^(?:put|set|get|take|bring|move|drag)$", &g[0])) { return None; }
    if !to && !(named && plays) && !has(r"(?i)half ?way|%|per ?cent", &g[1]) { return None; }
    full("media.jump", "share", if named { "video" } else { "" }, part)
}

/// The video or song that is already open. "Next song" and plain "pause" keep
/// their music meaning; Swift decides which player they reach.
fn player(text: &str) -> Option<A> {
    const IT: &str = r"(?:the |this |my )?(?:youtube )?(?:video|movie|clip|episode|film)";
    if let Some(action) = position(text).filter(|_| !has(&format!(r"(?i)^(?:play|start) {IT} from the (?:start|beginning)$"), text)) { return Some(action); }
    let text = &replace(&format!(r"(?i) (?:in|on|of) (?:{IT}|youtube|the song|this song)$"), text, "");
    let whole = |pattern: &str| has(&format!(r"(?i)^(?:{pattern})$"), text);
    if let Some(g) = captures(&format!(r"^(?:(skip|jump|seek|move|go|fast[ -]?forward|forward|rewind)(?: {IT})?)(?: (ahead|forwards?|back|backwards?))?(?: by)? {AMOUNT}(?:,? (?:and )?{AMOUNT})?(?: (ahead|forwards?|back|backwards?))?$"), text) {
        let way = format!("{} {}", g[1], g[6]).to_lowercase();
        if g[0].eq_ignore_ascii_case("go") && way.trim().is_empty() { return None; }
        let back = way.contains("back") || g[0].eq_ignore_ascii_case("rewind");
        let length = (seconds(&g[2], &g[3]) + if g[4].is_empty() { 0 } else { seconds(&g[4], &g[5]) }).min(36_000);
        return (length > 0).then(|| full("media.seek", "", "", if back { -length } else { length })).flatten();
    }
    if whole(&format!(r"fast[ -]?forward(?: {IT})?(?: a (?:bit|little|little bit))?|(?:skip|jump) (?:ahead|forward)(?: a (?:bit|little|little bit))?|skip a (?:bit|little|little bit)")) { return full("media.seek", "", "", 10); }
    if whole(&format!(r"rewind(?: {IT})?(?: a (?:bit|little|little bit))?|(?:skip|jump) back(?: a (?:bit|little|little bit))?")) { return full("media.seek", "", "", -10); }
    if whole(r"skip (?:the |this |these )?(?:ads?|advert|advertisements?)") { return command("media.skip_ad"); }
    if whole(&format!(r"(?:pause|stop) {IT}")) { return command("media.pause"); }
    if whole(&format!(r"(?:play|resume|continue|unpause) (?:the|this|my) (?:youtube )?(?:video|movie|clip|episode|film)")) { return command("media.play"); }
    if whole(&format!(r"(?:restart|replay) {IT}|(?:play|start) {IT} (?:again|over|from the (?:start|beginning))")) { return command("media.restart"); }
    if whole(&format!(r"mute {IT}")) { return command("media.mute"); }
    if whole(&format!(r"unmute {IT}")) { return command("media.unmute"); }
    if whole(r"(?:play |go to |skip to )?(?:the )?next (?:youtube )?(?:video|episode)") { return command("media.next"); }
    if whole(r"(?:play |go to |go back to )?(?:the )?previous (?:youtube )?(?:video|episode)") { return command("media.previous"); }
    if whole(&format!(r"(?:make |put )?{IT} (?:in |into )?full ?screen|full ?screen {IT}")) { return command("media.fullscreen"); }
    if whole(r"(?:turn on |turn off |toggle |show |hide )(?:the )?(?:captions?|subtitles?)") {
        let wanted = if has(r"(?i)^(?:turn on|show)", text) { 1 } else if has(r"(?i)^(?:turn off|hide)", text) { -1 } else { 0 };
        return full("media.captions", "", "", wanted);
    }
    // Percent, so the bridge needs no fractions.
    let rate = if whole(&format!(r"(?:play |set |put )?(?:{IT} )?(?:at |to |back to )?(?:the )?normal (?:playback )?speed")) { Some(100) }
        else if whole(&format!(r"(?:play |set )?(?:{IT} )?(?:at |to )?double speed")) { Some(200) }
        else if whole(&format!(r"(?:play |set )?(?:{IT} )?(?:at |to )?half speed")) { Some(50) }
        else {
            captures(&format!(r"^(?:play|watch|set|change|put)(?: {IT}| it)?(?: (?:the )?(?:playback )?speed)? (?:at|to) (\d(?:\.\d{{1,2}})?) ?(x|times)?(?: (speed))?$"), text)
                .filter(|g| !g[1].is_empty() || !g[2].is_empty() || has(r"(?i)\bspeed\b", text))
                .and_then(|g| g[0].parse::<f64>().ok()).map(|n| (n * 100.0).round() as i32)
        };
    rate.filter(|r| (25..=400).contains(r)).and_then(|r| full("media.speed", "", "", r))
}

/// "Play the message" is a recording somebody sent in a chat, never a song.
/// The value counts from the newest, and 100 upwards counts from the oldest on screen.
pub fn voice_message(text: &str) -> Option<A> {
    const NOUN: &str = r"(?:(?:whats ?app |voice |audio )+(?:messages?|notes?|clips?|recordings?)|messages?|voice ?notes?|audio)";
    const ORDER: &str = r"last|latest|newest|recent|most recent|new|first|oldest|second|third|fourth|(?:second|third)[ -]last|last but one";
    const NOBODY: &str = r"(?i)^(?:(?:that|this|the|my|a|same)(?: (?:particular|same|other))?(?: (?:person|contact|guy|girl|man|woman|friend|one|chat|user))?|him|her|them|he|she|they|it|here|whats ?app|someone|somebody)$";
    let text = &replace(r"(?i)^(?:(?:just|please|can you|could you|now|and|so|okay|jarvis)[, ]+)+|(?: (?:again|please|now|for me|there|here|in (?:this|the|that) chat|(?:in|on|from) whats ?app))+$", text, "");
    let g = captures(&format!(r"^(play|replay|listen to|start|pause|stop|resume|continue|unpause)(?: me)? (?:(?:(the|that|this|his|her|their|my|its|a|an)|([^,]{{1,40}}?)['’]s) )?(?:({ORDER}) )?(?:unread |unplayed |received )?({NOUN})(?: (.{{1,80}}))?$"), text)?;
    let (verb, whose, owner, order, noun, rest) = (g[0].to_lowercase(), g[1].to_lowercase(), &g[2], g[3].to_lowercase(), g[4].to_lowercase(), g[5].trim());
    // "Play Message in a Bottle" is a song, and "play audio" says too little.
    if whose.is_empty() && owner.is_empty() && order.is_empty() && !noun.contains("voice") && !noun.contains("audio ") && !(noun.starts_with("whats")) { return None; }
    let mut who = owner.clone();
    let mut mine = whose == "my" && !noun.contains("audio") || has(r"(?i)^(?:me|i)$", owner);
    if !rest.is_empty() {
        let tail = replace(r"(?i)^(?:(?:that|which|what|who)(?:['’]s| is| was| has been| had been)? )", rest, "");
        let tail = replace(r"(?i)^(?:(?:been|just) )+", &tail, "");
        if has(r"(?i)^(?:i (?:just )?(?:sent|recorded)|(?:sent )?by me|from me)$", &tail) { mine = true; }
        else if let Some(g) = captures(r"^(?:(?:sent |recorded )(?:to me )?(?:by|from) |(?:i )?(?:got|received) from |from )(.{1,50}?)(?: to me)?$|^(.{1,50}?) (?:(?:has|have|had) )?(?:just )?(?:sent|recorded)(?: (?:me|to me|us))?$", &tail) {
            who = g.concat();
        } else if !has(r"(?i)^(?:sent|received|on (?:the |my )?screen|(?:sent )?to me)$", &tail) { return None; }
    }
    let who = replace(r"(?i)['’]s$", who.trim(), "");
    if has(r"(?i)\b(?:and|then|spotify|youtube|song|playlist|album)\b", &who) { return None; }
    let who = if has(NOBODY, &who) { String::new() } else { who };
    if ["pause", "stop"].contains(&verb.as_str()) { return full("chat.pause", "", "", 0); }
    if ["resume", "continue", "unpause"].contains(&verb.as_str()) { return full("chat.pause", "resume", "", 0); }
    let number = match order.replace('-', " ").as_str() { "first" | "oldest" => 100, "second" => 101, "third" => 102, "fourth" => 103, "second last" | "last but one" => 1, "third last" => 2, _ => 0 };
    full("chat.play", if mine { "#me" } else { &who }, "whatsapp", number)
}

/// Cue recognised a voice message in words that the rule above does not know.
/// It still has to be about something somebody said, and never about making one.
pub fn spoken_message(text: &str) -> Option<A> {
    if let Some(action) = voice_message(text) { return matches!(&action, A::Desktop { command } if command.op == "chat.play").then_some(action); }
    if !has(r"(?i)\b(?:messages?|voice|audio|recording|clip|memo)\b|\bwhat .{1,40} (?:said|sent)\b", text)
        || has(r"(?i)\b(?:send|sending|record|reply|forward|delete|write|type|read|transcribe|save|share|song|music|spotify|youtube|playlist|album|pause|stop)\b", text)
        || text.split_whitespace().count() > 14 { return None; }
    let person = r"((?:(?:my|the|dr|uncle|aunt) )?[\w.-]+(?: [A-Z][\w-]+)?)";
    let who = captures(&format!(r"\b(?:from|by) {person}(?: (?:in|on) whats ?app| please| again)?$"), text)
        .or_else(|| captures(&format!(r"\b{person}['’]s (?:(?:last|latest|new|whatsapp|voice|audio) )*(?:messages?|voice|audio|note|clip|recording|memo)\b"), text))
        .map(|g| g[0].clone()).unwrap_or_default();
    let vague = has(r"(?i)^(?:(?:the|that|this|my) (?:person|chat|start|beginning|message|last|same)|the|that|this|here|it|him|her|them|whats ?app|let|there|who|what)$", &who);
    full("chat.play", if vague { "" } else { &who }, "whatsapp", 0)
}

/// Opening a chat never sends anything. An empty place means the chat app in front.
fn chats(text: &str) -> Option<A> {
    const APP: &str = r"(whatsapp|whats app|telegram|slack|discord|messages|imessage|signal)";
    let name = r"([^,]{1,60}?)";
    let open = r"(?:open|show|go to|find|pull up|bring up)(?: up)?(?: me)?";
    let owned = r"(?:'s|’s|s')?";
    let app = |raw: &str| match raw.to_lowercase().as_str() { "whats app" => "whatsapp".into(), "imessage" => "messages".to_owned(), other => other.to_owned() };
    let make = |op: &str, who: &str, place: &str| {
        let who = replace(r"(?i)^(?:the|my) |['’]s$", who.trim(), "");
        let vague = has(r"(?i)^(?:|an?|new|this|that|last|latest|first|next|previous|it|chat|recent|settings|group|archived|an? .*|new .*)$|\b(?:and|then)\b", &who);
        if vague { None } else { full(op, &who, &app(place), 0) }
    };
    let entry = format!(r"(?:open|launch|start|go to|switch to) {APP}(?: app)?(?:,| and| then| and then|, and) ");
    for pattern in [
        format!(r"^{entry}{open} (?:the |my )?(?:particular )?(?:chats?|conversation|messages) (?:with|of|for|from) {name}$"),
        format!(r"^{entry}{open} {name}{owned} (?:chat|conversation|messages)$"),
    ] {
        if let Some(g) = captures(&pattern, text) { return make("chat.open", &g[1], &g[0]); }
    }
    for pattern in [
        format!(r"^{open} (?:the |my )?(?:{APP} )?(?:chat|conversation) (?:with|of|for) {name}(?: (?:in|on) {APP})?$"),
    ] {
        if let Some(g) = captures(&pattern, text) {
            return make("chat.open", &g[1], if g[2].is_empty() { &g[0] } else { &g[2] });
        }
    }
    if let Some(g) = captures(&format!(r"^{open} {name}{owned} (?:chat|conversation|messages) (?:in|on) {APP}$"), text) {
        return make("chat.open", &g[0], &g[1]);
    }
    if let Some(g) = captures(&format!(r"^{open} (?:the |my )?{name}(?:'s|’s) (?:chat|conversation)$"), text) { return make("chat.open", &g[0], ""); }
    if let Some(g) = captures(&format!(r"^{entry}(?:search|look)(?: up)?(?: for)? {name}$"), text) { return make("chat.search", &g[1], &g[0]); }
    if let Some(g) = captures(&format!(r"^(?:search|look|find)(?: up)?(?: for)? {name} (?:in|on) {APP}$"), text) { return make("chat.search", &g[0], &g[1]); }
    if let Some(g) = captures(&format!(r"^search {APP} for {name}$"), text) { return make("chat.search", &g[1], &g[0]); }
    None
}

const KEYS: &[(&str, &str)] = &[
    ("enter", "return"), ("return", "return"), ("escape", "escape"), ("esc", "escape"), ("tab", "tab"),
    ("space", "space"), ("spacebar", "space"), ("space bar", "space"), ("backspace", "delete"), ("delete", "delete"),
    ("up", "up"), ("down", "down"), ("left", "left"), ("right", "right"),
    ("up arrow", "up"), ("down arrow", "down"), ("left arrow", "left"), ("right arrow", "right"),
    ("arrow up", "up"), ("arrow down", "down"), ("home", "home"), ("end", "end"), ("page up", "pageup"), ("page down", "pagedown"),
];
const MODIFIERS: &[(&str, &str)] = &[
    ("command", "cmd"), ("cmd", "cmd"), ("shift", "shift"), ("option", "alt"), ("alt", "alt"), ("control", "ctrl"), ("ctrl", "ctrl"),
];

/// "command shift t" → "cmd+shift+t". Only named keys, letters, digits and F-keys.
pub fn key_combo(raw: &str) -> Option<String> {
    let text = replace(r"\s*(?:\+|-|\bplus\b|\band\b)\s*|\s+", &raw.trim().to_lowercase(), " ");
    let mut words: Vec<&str> = text.split_whitespace().collect();
    let mut keys: Vec<&str> = vec![];
    while words.len() > 1 {
        let Some((_, name)) = MODIFIERS.iter().find(|(spoken, _)| *spoken == words[0]) else { break };
        if !keys.contains(name) { keys.push(name); }
        words.remove(0);
    }
    let key = words.join(" ");
    let named = KEYS.iter().find(|(spoken, _)| *spoken == key).map(|(_, name)| (*name).to_owned());
    let single = !keys.is_empty() && key.len() == 1 && key.chars().all(|c| c.is_ascii_alphanumeric());
    let function = has(r"^f(?:[1-9]|1[0-9])$", &key);
    let key = named.or_else(|| (single || function).then_some(key))?;
    Some(keys.into_iter().map(str::to_owned).chain([key]).collect::<Vec<_>>().join("+"))
}

const CONTROLS: &str = r"button|link|tab|checkbox|check box|menu|icon|field|option|switch|toggle|box|item|row";

/// "type Gmail in the search box in the top left": the box is where, not what.
fn typing_into(raw: &str) -> Option<A> {
    let start = r"^(?:(?:(?:hey|ok|okay) )?jarvis[, ]+|please |(?:can|could|would|will) you )*(type|write|enter|put|search(?: for)?)";
    let corner = r"((?:top|bottom|upper|lower|left|right|middle|cent(?:er|re))(?:[ -](?:left|right|middle|cent(?:er|re)))?)";
    let kind = r"(search|address|url|text|message|chat|input|comment|subject|title|name|password)[ -]?(?:box|bar|field|area)";
    let field = format!(r"(?:the |this |that |my )?(?:{corner} )?{kind}(?: (?:in|at|on|to|of|from) (?:the |my )?{corner}(?: (?:corner|side|part|half|hand side))?(?: of (?:the |my )?(?:screen|window|page|app))?)?");
    let (verb, text, spot) = if let Some(g) = captures(&format!(r"{start}(?: in| out)?(?: in| into| inside| on)? {field}[,:]? (.+)$"), raw) {
        (g[0].clone(), g[4].clone(), [g[1].clone(), g[2].clone(), g[3].clone()])
    } else {
        let g = captures(&format!(r"{start}(?: in| out)?:? (.+) (?:in|into|inside|on) {field}[.!]?$"), raw)?;
        (g[0].clone(), g[1].clone(), [g[2].clone(), g[3].clone(), g[4].clone()])
    };
    let words = replace(r#"^["“]|["”]$"#, text.trim(), "");
    let compound = has(r"(?i)(?:^|\s)(?:and|then)\s+(?:then\s+)?(?:press|hit|click|tap|save|scroll|open|close|search|enter)\b", &words);
    // "Type into the search box in the top left" says where but not what.
    let only_place = has(r"(?i)^(?:(?:in|at|on) (?:the )?)?(?:top|bottom|upper|lower|left|right|middle|cent(?:er|re))(?:[ -](?:left|right|corner|side))*$", &words) && has(r"(?i)\b(?:in|at|on) the (?:top|bottom|upper|lower|left|right|middle|cent)", raw);
    if words.is_empty() || compound || only_place { return None; }
    let corner = format!("{} {}", spot[0], spot[2]).to_lowercase().replace('-', " ").replace("upper", "top").replace("lower", "bottom")
        .replace("centre", "center").replace("middle", "center");
    let place = format!("{} {}", spot[1].to_lowercase(), corner.trim());
    // One means press Return afterwards.
    full("type.text", &words, place.trim(), i32::from(verb.to_lowercase().starts_with("search")))
}

/// "remove the cat from the screen", "clear what you drew".
fn clearing(text: &str) -> Option<A> {
    let verb = r"(?:clear|remove|erase|hide|delete|wipe|get rid of|take away|take off)";
    let screen = r"(?: (?:on|from|off|in|of) (?:the |my |this )?screen(?: itself)?)";
    let marks = r"(?:marks?|markings?|drawings?|annotations?|sketch(?:es)?|doodles?|arrows?|circles?|highlights?|outlines?|numbers?|numbering|labels?|rings?|boxes|borders?|lines)";
    if has(&format!(r"(?i)^{verb} (?:off )?(?:the |your |that |this |those |these |all |all the |all your )?{marks}{screen}?$"), text)
        || has(&format!(r"(?i)^{verb} (?:everything|all|whatever|what|the things?|it|that|anything)?(?: of it)?(?: that| what| which)? ?(?:you|jarvis)(?:['’]ve| have| has)? (?:just )?(?:draw|draws|drew|drawn|drawed|made|put|added|marked){screen}?$"), text) {
        if has(r"(?i)\bnumber(?:s|ing)?\b", text) { return on("mark.clear", "numbers"); }
        if has(r"(?i)\b(?:outline|ring|circle|arrow|highlight|label|box|boxe|border)s?\b", text) { return on("mark.clear", "pointers"); }
        return command("mark.clear");
    }
    let g = captures(&format!(r"^{verb} (.{{1,40}}?){screen}$"), text)?;
    let target = replace(r"(?i)^(?:the|that|this|your|my) ", &g[0], "");
    on("mark.clear", if has(r"(?i)^(?:everything|all|it|that|this|all of it|them)$", &target) { "" } else { &target })
}

const ENTRY: &str = r"videos|(?:search )?results|posts|articles|stories|thumbnails";
/// "that are currently visible on my screen" adds nothing to "the videos".
const SEEN: &str = r"(?: (?:that|which|what|is|are|i|you|we|can|could|see|have|visible|currently|right|now|here|there|shown|showing|displayed|on|in|at|the|my|this|your|screen|page|window|with|as|from|numbers?|one|two|three|1|2|3|123|only|just))*";
pub(crate) const ORDINAL: &str = r"first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|last|\d{1,2}(?:st|nd|rd|th)";
pub(crate) const CARDINAL: &str = r"one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|\d{1,2}";

/// One means the first; minus one is the last.
pub(crate) fn place_number(word: &str) -> i32 {
    let word = word.to_lowercase();
    let names = [("first", "one"), ("second", "two"), ("third", "three"), ("fourth", "four"), ("fifth", "five"), ("sixth", "six"),
        ("seventh", "seven"), ("eighth", "eight"), ("ninth", "nine"), ("tenth", "ten")];
    let teens = ["eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty"];
    if word == "last" { return -1; }
    if let Some(index) = teens.iter().position(|n| *n == word) { return index as i32 + 11; }
    names.iter().position(|n| n.0 == word || n.1 == word).map(|i| i as i32 + 1)
        .unwrap_or_else(|| word.trim_end_matches(char::is_alphabetic).parse().unwrap_or(0))
}

/// The videos, results or posts on a page: number them, outline them, open one.
fn entries(text: &str) -> Option<A> {
    let start = r"^(?:(?:can|you|know|just|only|now|then|also|please) )*";
    let which = r"(?:(?:on|out|only|just|all|of|the|these|those|my|me|up|every|each) )*";
    let nouns = format!(r"({ENTRY}|(?<=every |each )(?:video|result|post|article|story))");
    let numbering = r"(?:number|enumerate|(?:put|show|add|write|draw|give)(?: me)? (?:the )?numbers (?:on|for|to|beside|next to|over))";
    if let Some(g) = captures(&format!(r"{start}{numbering} {which}{nouns}{SEEN}$"), text) { return on("mark.number", &g[0].to_lowercase()); }
    // Speech often writes "them" as "than".
    if has(&format!(r"(?i){start}{numbering} (?:all of |each of )?(?:them|than|then|these|those)(?: all)?{SEEN}$"), text) { return command("mark.number"); }
    if let Some(g) = captures(&format!(r"{start}(?:outline|mark|circle|highlight) {which}{nouns}{SEEN}$"), text) { return on("mark.outline", &g[0].to_lowercase()); }
    let verb = r"(?:open|play|click(?: on)?|tap(?: on)?|select|choose|watch|go to|start)";
    // "Open the first result" may mean Jarvis's own file list; a click is always on the page.
    if let Some(g) = captures(&format!(r"^(?:click|tap|press)(?: on)? (?:the |that |this )?({ORDINAL}) (?:one |search )?result{SEEN}$"), text) {
        return full("entry.open", "result", "", place_number(&g[0]));
    }
    if let Some(g) = captures(&format!(r"^{verb}(?: up)? (?:the |that |this )?({ORDINAL}) (?:visible )?(video|search result|post|article|story){SEEN}$"), text) {
        return full("entry.open", &g[1].to_lowercase(), "", place_number(&g[0]));
    }
    if let Some(g) = captures(&format!(r"^(?:{verb} )?(?:the )?(video|post|article) (?:number|no\.?) ({CARDINAL})$"), text) {
        return full("entry.open", &g[0].to_lowercase(), "", place_number(&g[1]));
    }
    None
}

/// "Select the fourth and fifth image", "select logo.png and notes.pdf": files or
/// rows in the list on screen, such as one that asks what to upload.
fn picking(raw: &str, text: &str) -> Option<A> {
    let start = r"^(?:(?:yeah|yes|here|now|then|also|and|please|just|okay|ok|so|(?:can|could|would) you|i want (?:you )?to|i would like (?:you )?to|i'd like to) )*";
    let ends = r"(?: (?:as well|too|also|together|both|there|here|please|(?:in|from) (?:the |this |that )?(?:list|finder|picker|window|dialog|folder|upload window|file picker)))*";
    let kinds = r"(images?|pictures?|photos?|screenshots?|files?|documents?|pdfs?|videos?|folders?|rows?|items?|ones?)";
    // Names keep their full stop: "notes.pdf".
    let whole = replace(r"[.!?]+$", raw.trim(), "");
    let g = captures(&format!(r"{start}(select|choose|pick|tick|unselect|deselect|add) (.+?){ends}$"), &whole).or_else(|| captures(&format!(r"{start}(select|choose|pick|tick|unselect|deselect) (.+?){ends}$"), text))?;
    let (verb, mut rest) = (g[0].to_lowercase(), g[1].clone());
    let adds = verb == "add" || has(r"(?i)\balso\b|\b(?:as well|too)$", &whole);
    if verb == "add" { rest = captures(r"^(.+?) to (?:the |my )?selection$", &rest)?[0].clone(); }
    let value = if verb == "unselect" || verb == "deselect" { 2 } else { i32::from(adds) };
    let which = |kind: &str| replace(r"(?i)s$", &kind.to_lowercase(), "").replace("picture", "image").replace("photo", "image").replace("one", "").replace("item", "");
    if let Some(g) = captures(&format!(r"^(?:all|every|both|all of)(?: (?:the|these|those|of|my))* {kinds}$"), &rest) { return full("list.select", "all", &which(&g[0]), value); }
    if let Some(g) = captures(&format!(r"^(?:the )?(first|last) ({CARDINAL}) {kinds}$"), &rest) {
        let count = place_number(&g[1]).clamp(1, 50);
        let first = g[0].eq_ignore_ascii_case("first");
        return full("list.select", &(1..=count).map(|n| format!("#{}", if first { n } else { -n })).collect::<Vec<_>>().join("|"), &which(&g[2]), value);
    }
    let split = |text: &str| replace(r"(?i)\s*(?:,\s*(?:and\s+)?|\s(?:and|&|plus)\s)\s*", text, "|").split('|').map(|part| replace(r"(?i)^(?:(?:the|also|then) )+", part.trim(), "")).collect::<Vec<_>>();
    // "The fourth and the fifth image": the kind is said once, at the end.
    if let Some(g) = captures(&format!(r"^(.+?) {kinds}$"), &rest) {
        let parts = split(&replace(&format!(r"(?i) {kinds}(?= and |, )"), &g[0], ""));
        if parts.iter().all(|part| has(&format!(r"(?i)^(?:{ORDINAL})$"), part)) {
            // One video or option on a page is opened by its own rule.
            let places = parts.iter().map(|part| format!("#{}", place_number(part))).collect::<Vec<_>>().join("|");
            if parts.len() == 1 && has(r"(?i)^(?:videos?|items?|ones?)$", &g[1]) { return None; }
            return full("list.select", &places, &which(&g[1]), value);
        }
    }
    let file = r"(?i)^[^/:]{1,80}\.(?:jpe?g|png|gif|heic|webp|svg|pdf|docx?|xlsx?|pptx?|txt|md|csv|json|zip|mp[34]|mov|m4a|wav|pages|numbers|key)$";
    let name = |part: &str| replace(&format!(r"(?i)^(?:{kinds} )?(?:named|called|with the name) "), &replace(r"(?i)\s*(?:\.| dot | point )\s*(?=(?:jpe?g|png|gif|heic|webp|svg|pdf|docx?|xlsx?|pptx?|txt|md|csv|json|zip|mp[34]|mov|m4a|wav)$)", part, "."), "");
    let parts = split(&rest);
    let called = parts.iter().any(|part| has(&format!(r"(?i)^{kinds} (?:named|called|with the name) \S"), part));
    let names = parts.iter().map(|part| name(part)).collect::<Vec<_>>();
    if names.iter().any(|part| part.is_empty() || part.starts_with('#')) || !(called || names.iter().any(|part| has(file, part))) { return None; }
    full("list.select", &names.join("|"), "", value)
}

const FILE_KIND: &str = r"images?|pictures?|photos?|screenshots?|videos?|movies?|pdfs?|documents?|folders?|files?|items?|jpe?gs?|pngs?|csvs?|spreadsheets?|presentations?";

/// "Open the first image that I can see", "highlight the only file under the
/// movies tag": files the list in front already shows, by place and heading.
fn shown_files(text: &str) -> Option<A> {
    let start = r"^(?:(?:yeah|yes|here|now|then|also|and|please|just|okay|ok|so|(?:can|could|would) you|i want (?:you )?to|i would like (?:you )?to|i'd like to) )*";
    let opens = r"open|launch|play|view|preview|double[- ]?click|show";
    let selects = r"select|choose|pick|highlight|mark|find|locate|circle|point (?:to|at)|where is|where's";
    let g = captures(&format!(r"{start}({opens}|{selects})(?: up| out| on| me)? (.+)$"), text)?;
    let op = if has(&format!(r"(?i)^(?:{opens})$"), &g[0]) { "list.open" } else { "list.select" };
    let headings = r"images?|pictures?|photos?|movies?|videos?|music|audio|pdf(?: document)?s?|folders?|spreadsheets?|presentations?|others?|developer|screenshots?|documents?";
    let of = format!(r"((?: files?)?)(?: (?:from|of|among|out of) (?:all )?(?:the|these|those|my) (?:{FILE_KIND})(?= |$))?");
    // Without the word "section", only a heading Finder uses can follow "under".
    let tail = format!(r"(?: (?:that|which)(?: is|'s| are)?| is)?(?: (?:right |just )?(?:(?:under|below|beneath|of|in|inside|from|within) (?:the |my |this |that )?([\w &-]{{2,30}}?) (?:section|stack|tag|group|category|heading|headline|header|title|part|area)|(?:under|below|beneath) (?:the |my )?({headings}))(?: here| there)?)?");
    let rest = &g[1];
    let (which, kind, extra, heading, seen) = if let Some(g) = captures(&format!(r"^(?:the )?({FILE_KIND}) (?:number |no\.? ?)({CARDINAL}){tail}({SEEN})$"), rest) {
        (g[1].clone(), g[0].clone(), String::new(), format!("{}{}", g[2], g[3]), g[4].clone())
    } else {
        let g = captures(&format!(r"^(?:(?:the|that|this|my) )?(?:very )?(?:({ORDINAL}|only|single|one) )?(?:visible )?({FILE_KIND}){of}{tail}({SEEN})$"), rest)?;
        (g[0].clone(), g[1].clone(), g[2].clone(), format!("{}{}", g[3], g[4]), g[5].clone())
    };
    let numbered = has(&format!(r"(?i)^(?:{ORDINAL}|{CARDINAL})$"), &which) && !which.eq_ignore_ascii_case("one");
    let kind = kind.to_lowercase();
    let kind = match kind.trim_end_matches('s') { "picture" | "photo" => "image", "movie" => "video", "jpeg" => "jpg", "file" | "item" => "", other => other }.to_owned();
    let sees = has(r"(?i)\b(?:see|visible|shown|showing|displayed|screen|here)\b", &seen);
    if heading.is_empty() {
        let plural = has(r"(?i)s$", &which) || rest.to_lowercase().starts_with("the files");
        // "The latest" and "the last" file are about time, and a page has videos too.
        if plural || kind == "video" && !extra.contains("file") && op == "list.select" { return None; }
        if numbered {
            if kind.is_empty() && !sees || kind == "video" && extra.is_empty() || which.eq_ignore_ascii_case("last") && !sees { return None; }
            if op == "list.select" && !sees { return None; }
        } else if has(r"(?i)^(?:only|single|one)$", &which) {
            if kind.is_empty() && !sees && op == "list.select" { return None; }
        } else if op != "list.open" || !has(r"(?i)^open\b", &g[0]) || !has(r"(?i)^(?:the|that) ", rest) || !(sees && !kind.is_empty() || has(r"(?i)^(?:jpg|png|csv|image|pdf)$|^video$", &kind) && !has(r"(?i) (?:videos?|\w+s)(?: |$)", rest)) { return None; }
    }
    let heading = heading.to_lowercase();
    let target = if numbered { format!("#{}", place_number(&which)) } else { "only".into() };
    full(op, &if heading.is_empty() { target } else { format!("{target}@{heading}") }, &kind, 0)
}

/// Jarvis's own cursor goes to a place on screen, or a little further.
fn cursor(text: &str) -> Option<A> {
    let start = r"^(?:(?:now|then|also|and|please|just|okay|ok|so|(?:can|could|would) you|i want (?:you )?to) )*";
    let subject = r"(?:the |your |my |jarvis(?:'s)? )?(?:mouse )?(?:cursor|curser|courser|pointer|mouse)";
    let little = r"(?:just )?(?:a )?(?:very )?(?:tiny |small |little )?(?:little|bit|tiny bit|tad)|slightly";
    let much = r"a lot|much|far|way";
    let amount = format!(r"(?:({little}|{much})(?: more| further)?|more|further|again|by (\d{{1,4}})(?: pixels?| points?)?)");
    let way = r"(?:(?:to|towards?) (?:the )?)?(up|down|left|right)(?:wards?)?";
    let nudge = |g: &[String], own: &str| {
        let said = format!("{}{}", g[0], g[3]);
        let pixels = format!("{}{}", g[1], g[4]).parse::<i32>().ok();
        let value = pixels.unwrap_or(if said.is_empty() { 160 } else if has(&format!(r"(?i)^(?:{little})$"), &said) { 50 } else { 420 });
        full("cursor.move", &g[2].to_lowercase(), own, value.clamp(1, 4000))
    };
    if let Some(g) = captures(&format!(r"{start}(?:(?:move|bring|take|put|push|nudge|shift|slide) )?{subject}(?: {amount})?(?: go)? {way}(?: {amount})?$"), text) { return nudge(&g, ""); }
    // "A little up" goes on moving the cursor when it has just moved.
    if let Some(g) = captures(&format!(r"{start}(?:(?:move|go|shift|nudge) )?(?:it )?{amount} {way}()()$"), text)
        .or_else(|| captures(&format!(r"{start}(?:move|go|shift|nudge)(?: it)?()() {way} {amount}$"), text)) { return nudge(&g, "again"); }
    let g = captures(&format!(r"{start}(?:(?:move|bring|take|put|send|place|point|get|set) )?{subject}(?: (?:go|over|all the way|back|right|straight))* (?:to|at|on|in|into|onto)(?: to)? (.{{2,60}})$"), text)?;
    let words = replace(r"[-,]", &g[0].to_lowercase(), " ");
    let window = has(r"\b(?:window|app|page)\b", &words);
    let known = r"the|my|this|of|on|in|at|to|a|and|very|exact|extreme|far|dead|side|corner|edge|hand|part|half|screen|display|window|app|page|desktop|top|upper|bottom|lower|left|right|center|centre|central|middle|mid";
    if !words.split_whitespace().all(|word| has(&format!("^(?:{known})$"), word)) { return None; }
    let down = if has(r"\b(?:top|upper)\b", &words) { "top" } else if has(r"\b(?:bottom|lower)\b", &words) { "bottom" } else { "" };
    let across = if has(r"\bleft\b", &words) { "left" } else if has(r"\bright\b", &words) { "right" } else { "" };
    let target = match (down.is_empty(), across.is_empty()) {
        (false, false) => format!("{down} {across}"),
        (false, true) => down.into(),
        (true, false) => across.into(),
        (true, true) if has(r"\b(?:center|centre|central|middle|mid)\b", &words) => "center".into(),
        _ => return None,
    };
    // "To the right" is a direction; "to the right side" is a place.
    if down.is_empty() && !across.is_empty() && !has(r"\b(?:side|edge|corner|center|centre|middle|screen|display|window|hand|page|app|part|half)\b", &words) { return full("cursor.move", &target, "", 160); }
    full("cursor.move", &target, if window { "window" } else { "" }, 0)
}

/// "Open that link in Brave", "click on the Hugging Face link".
fn links(text: &str) -> Option<A> {
    // "Click on the link called pricing": the name comes last.
    if let Some(g) = captures(r"^(?:open|visit|follow|go to|click(?: on)?|tap(?: on)?)(?: up)? (?:the |that |this )?(?:web )?link (?:(?:called|named|titled|with the name|that says|which says|for|about|to) )?(?:the )?([\w .&'’+/-]{2,60}?)(?: (?:one|link|page))?$", text) {
        if !has(&format!(r"(?i)^(?:(?:number|no\.?) ?)?(?:{CARDINAL})$|^(?:in|on|from|with|inside|at|there|here|over|using|below|above|under|next|button|settings?)\b|\b(?:and|then)\b"), &g[0]) { return on("link.open", &g[0]); }
    }
    let within = r"(?: (?:in|from|inside|on) (?:the|this|that|his|her|their|my) (?:last |latest )?(?:message|chat|e-?mail|mail|page|note|text|conversation))?";
    let g = captures(&format!(r"^(?:open|visit|follow|launch|go to|click(?: on)?|tap(?: on)?)(?: up)? ((?:the |that |this |my )*)(.{{0,60}}?) ?(?:web )?(?:link|url)(?: (?:(?:number|no\.?) )?({CARDINAL}))?(?: (?:over )?(?:there|here))?{within}(?: (?:in|with|using|on) (?:the |my |a )?([\w .]{{2,30}}?))?$"), text)?;
    if g[1].trim().is_empty() && g[2].is_empty() && has(r"(?i)\blink (?:called|named|that says|which says|for|to|about) \S", text) { return None; }
    let (name, place) = (g[1].trim(), g[3].trim());
    // A tab, window or list is not a browser, and settings or folders only mention links.
    if has(r"(?i)\b(?:tab|window|message|chat|page|sidebar|menu|corner|top|bottom|left|right)\b", place) || has(r"(?i)\b(?:and|settings?|folder|file|about|with)\b|^(?:a|an|any|new)\b", name) { return None; }
    let number = if has(&format!(r"(?i)^(?:{ORDINAL})$"), name) { place_number(name) } else { place_number(&g[2]) };
    let name = if number != 0 { "" } else if name.is_empty() && has(r"(?i)\bthis\b", &g[0]) { "this" } else { name };
    full("link.open", name, place, number)
}

/// "Show numbers" puts one on every control, and "click 2" then uses it.
fn numbers(text: &str) -> Option<A> {
    let things = r"(button|link|control|field|icon|option|thing|item|element)s?";
    let some = r"(?:(?:all|every|each|of|the|these|those) )*";
    if has(&format!(r"(?i)^(?:show|display|put|add|turn on|give)(?: me)? (?:the |all )?numbers(?: (?:on|for|over|to) (?:everything|(?:the |my |this )?(?:screen|page|app)))?{SEEN}$"), text)
        || has(&format!(r"(?i)^number (?:everything|all){SEEN}$"), text) { return command("mark.controls"); }
    if let Some(g) = captures(&format!(r"^(?:number|(?:show|display|put|add)(?: me)? (?:the )?numbers (?:on|for|over|next to|beside)) {some}{things}{SEEN}$"), text) {
        let kind = g[0].to_lowercase();
        return on("mark.controls", if ["button", "link", "field"].contains(&kind.as_str()) { &kind } else { "" });
    }
    let verb = r"(?:click|tap|choose|select|pick)(?: on)?";
    if let Some(g) = captures(&format!(r"^(?:{verb} (?:the )?(?:number |no\.? )?|(?:press |hit |play )?(?:the )?number )({CARDINAL})$"), text) {
        return full("entry.open", "", "", place_number(&g[0]));
    }
    // Speech writes the short numbers as words that sound the same.
    let g = captures(r"^(?:click|tap)(?: on)?(?: number)? (won|to|too|for|ate)$", text)?;
    full("entry.open", "", "", match g[0].to_lowercase().as_str() { "won" => 1, "for" => 4, "ate" => 8, _ => 2 })
}

/// "Type here" starts typing whatever is said until "stop typing".
fn dictating(raw: &str) -> Option<A> {
    let start = r"^(?:(?:(?:hey|ok|okay) )?jarvis[, ]+|please |now |(?:can|could|would|will) you )*";
    let place = r"(?: (?:(?:in |over |down |right )?here|this|the following|what(?:ever)? i(?: am|'m)? say(?:ing)?|for me|something|(?:a|this|my) (?:long |longer |big |new )?(?:message|text|note|paragraph|sentence)|(?:in|into|inside) (?:this|the|that) (?:text |message |chat )?(?:box|field|area|chat)))";
    if has(&format!(r"(?i){start}(?:(?:start|begin|keep|continue|resume) (?:typing|writing|dictating|dictation|to type)|(?:type|dictate)(?={place})|typing mode){place}*[.,:!]?$"), raw) { return command("type.start"); }
    let g = captures(&format!(r"{start}(?:(?:(?:start|keep|continue|resume) (?:typing|writing|dictating)|type)(?: (?:in |over |down |right )?here| the following)(?: this| that)?|(?:keep|continue|resume) typing)[,:]? (.+)$"), raw)?;
    // "Type here is the plan" is the text itself, and a second action needs a plan.
    if has(r"(?i)^(?:is|are|we|it is|comes|goes)\b|\s(?:and|then)\s+(?:then\s+)?(?:press|hit|click|tap|save|scroll|open|close|send)\b", &g[0])
        || has(r"(?i)\b(?:in|into|inside|on)\b.*\b(?:search|address|url|text|message|chat|input)[ -]?(?:box|bar|field|area)\b", &g[0]) { return None; }
    on("type.start", &g[0])
}

/// "Close the Gmail tab", "close the tabs Gmail and New Tab".
fn closing_tabs(text: &str) -> Option<A> {
    // The tab in front stays: "close all the other tabs", "close every tab except this one".
    let all = r"(?:all|every|everything|all of)?(?: ?(?:the|my|of the|open))*";
    if has(&format!(r"(?i)^close (?:down )?(?:{all} ?(?:other|remaining)(?: open)? tabs?|{all} ?rest(?: of (?:the|my) (?:other |open )?tabs?)?|{all} ?other(?: rest)?(?: of the)? tabs?)(?: (?:in|on) (?:the|this|my) (?:browser|window))?$"), text) { return command("tab.close_others"); }
    if let Some(g) = captures(r"^close (?:down )?(?:all|every|everything)(?: (?:the|my|of the|of my|open|other))*(?: tabs?)? (?:except|but|apart from|other than|besides)(?: for)? (?:the |my )?(.{2,80})$", text) {
        if has(r"(?i)^(?:(?:this|that|current|one|it|new|open|i am on|i'm on|in front)(?: |$))+(?:tabs?|one|page)?$", &g[0]) { return command("tab.close_others"); }
        let names = replace(r"(?i)(?:,| and| &)+ (?:the )?", &replace(r"(?i) (?:tabs?|one)$", &g[0], ""), "|");
        return on("tab.close_others", &names);
    }
    let g = captures(r"^close (?:the |my |both )*(tabs?) (?:called |named |with |about |of |for )?(.{2,80})$", text).map(|g| [g[1].clone(), g[0].clone()])
        .or_else(|| captures(r"^close (?:the |my |both )*(.{2,80}?) (tabs?)$", text).map(|g| [g[0].clone(), g[1].clone()]))?;
    let names = replace(r"(?i)(?:,| and| &)+ (?:the )?", &g[0], "|");
    let vague = r"(?i)^(?:the|my|this|that|these|those|it|here|current|other|others|all|every|everything|two|three|first|second|third|last|next|previous|new|open|and .*|\d+)\b(?! tab)|\b(?:except|other|others|all|first|second|third|last|to the (?:left|right))\b";
    if names.split('|').any(|n| n.trim().len() < 2 || has(vague, n.trim())) { return None; }
    // "The Research and Development tab" may be one title, which only the open tabs can tell.
    on("tab.close_named", if g[1].to_lowercase() == "tabs" { &names } else { &g[0] })
}

/// "Close this settings page" is a part of the app in front, never the app.
fn closing_panel(text: &str) -> Option<A> {
    let part = r"(?:settings? |preferences? |pop[- ]?up |drop[- ]?down |context |side )?(?:page|panel|pane|dialogue|dialog|dialog(?:ue)? box|box|pop[- ]?up|popover|menu|drop[- ]?down|sheet|modal|overlay|screen|view|section|sidebar|list|options|preview|card|message|notification|banner|alert|image|picture|photo)";
    let verb = r"(?:close|dismiss|exit|exit from|get out of|leave|get rid of|cancel)";
    if has(r"(?i)^(?:close|dismiss|exit) (?:this|that|it)(?: (?:one|thing))?$", text) { return command("ui.close"); }
    let g = captures(&format!(r"^{verb} (?:out of )?((?:the |this |that |my )*(?:[\w&' -]{{1,40}} )??{part})(?: (?:only|here|and not .*|not the .*))?$"), text)?;
    let name = replace(r"(?i)^(?:(?:the|this|that|my) )+", &g[0], "");
    // Whole screens, full screen and the assistant's own things have other meanings.
    if has(r"(?i)\b(?:full ?screen|assistant|conversation|window|tab|app|application)\b|^(?:screen|home screen)$", &name) { return None; }
    on("ui.close", &name)
}

/// "Go to the second tab", "the first tab", "tab three": a shortcut in every browser.
fn numbered_tab(text: &str) -> Option<A> {
    let g = captures(&format!(r"^(?:(?:go|switch|move|jump|change|come)(?: back| over)? to |open |select |show(?: me)? |click(?: on)? |to )?(?:the |my )?(?:({ORDINAL}) (?:browser )?tab|tab (?:number |no\.? ?)?({CARDINAL}))(?: (?:here|there|please))?$"), text)?;
    let number = place_number(&g.concat());
    // The last tab has the shortcut 9. "The last tab" alone is the one before.
    if number == -1 || !(1..=8).contains(&number) { return None; }
    on("key.press", &format!("cmd+{number}"))
}

/// Words that start another step, unlike the plain "and" inside a name.
const NEXT_STEP: &str = r",?\s+(?:and then|and after that|then after that|after that|and also|then)\s+(?:also\s+)?|,?\s+and\s+(?=(?:click|tap|press|hit|type|scroll|choose|select)\s)";

fn screen(raw: &str, text: &str) -> Option<A> {
    // "Search here for shoes": the field of this page, not the web.
    let here = r"(?:here|in here|over here|(?:on|in) (?:this|the) (?:page|site|website|app|window))";
    if let Some(g) = captures(&format!(r"^search {here}(?: for)? (.{{1,120}})$"), text).or_else(|| captures(&format!(r"^search(?: for)? (.{{1,120}}?) {here}$"), text)) {
        if !has(r"(?i)\b(?:and|then) (?:open|click|press|play)\b", &g[0]) { return full("type.text", &g[0], "search", 1); }
    }
    if let Some(action) = numbered_tab(text).or_else(|| entries(text)).or_else(|| links(text)).or_else(|| numbers(text)).or_else(|| closing_tabs(text)).or_else(|| closing_panel(text)).or_else(|| dictating(raw.trim())) { return Some(action); }
    if let Some(action) = typing_into(raw.trim()).or_else(|| clearing(text)) { return Some(action); }
    // Typed text is literal: keep its capitals and closing punctuation.
    if let Some(g) = captures(r"^(?:(?:(?:hey|ok|okay) )?jarvis[, ]+|please )*type(?: in| out)?:? (.+)$", raw.trim()) {
        // "Type that I am late" asks for "I am late".
        let words = replace(r"(?i)^that (?=\S+ \S+ \S+ \S+)", &replace(r#"^["“]|["”]$"#, g[0].trim(), ""), "");
        let compound = has(r"(?i)\s(?:and|then)\s+(?:then\s+)?(?:press|hit|click|tap|save|scroll|open|close)\b", &words);
        // "Type 2 diabetes" and "type A personality" are not commands.
        if has(r"(?i)^(?:\d|one|two|a|b|o|i{1,3}) [a-z]+(?: [a-z]+)?$", &words) { return None; }
        // A box was named in a way Jarvis could not place, so typing it all would be wrong.
        let elsewhere = has(r"(?i)\b(?:in|into|inside)\b.*\b(?:search|address|url|text|message|chat|input)[ -]?(?:box|bar|field|area)\b", &words);
        return if words.is_empty() || compound || elsewhere { None } else { on("type.text", &words) };
    }
    if let Some(g) = captures(r"^(?:press|hit|push)(?: the)? (.+?)(?: (?:key|keys))?$", text) {
        if let Some(keys) = key_combo(&g[0]) { return on("key.press", &keys); }
    }
    if let Some(g) = captures(r"^(?:move|bring|take|put|point) (?:the |your |jarvis(?:'s)? )?(?:cursor|pointer) (?:to|over|onto|on|at)(?: to)? (?:the |my )?(.{2,60})$", text) { return full("ui.point", &g[0], "", 0); }
    // Every chat app has a button with this name.
    if let Some(g) = captures(r"^(?:open|create|make)(?: up)? (?:a |the |another )?new (chat|thread)$", text) { return full("ui.click", &format!("new {}", g[0]), "", 0); }
    if let Some(g) = captures(r"^(?:go|going|get) (?:into|inside)(?: to)? (?:the |my )?(.{2,60}?)(?: (?:page|section|menu))?$", text) {
        return known_folder(&g[0]).map(|folder| A::OpenFolder { path: folder.into() }).or_else(|| full("ui.click", &g[0], "", 0));
    }
    if let Some(g) = captures(r"^going to (?:the |my )?(about|settings|general|profile|account|history|insights|.{2,40}? (?:page|section|menu|settings))$", text) { return full("ui.click", &g[0], "", 0); }
    // "that" is whatever the user's own pointer is resting on.
    if has(&format!(r"(?i)^(?:click|tap|press)(?: on)? (?:that|this|it|here|there)(?: (?:{CONTROLS}))?(?: (?:over )?(?:there|here))?$|^click$"), text) {
        return command("ui.click_pointer");
    }
    // A second step is never part of a button's name. "Save and Close" is one.
    if has(&format!(r"(?i){NEXT_STEP}"), text) { return None; }
    let noun = format!(r"(?: ({CONTROLS}))");
    if let Some(g) = captures(&format!(r"^(?:click|tap)(?: on)? (?:the )?(.{{1,80}}?){noun}?$"), text)
        .or_else(|| captures(&format!(r"^(?:press|hit|push|select|choose|check|uncheck)(?: on)? (?:the )?(.{{1,80}}?){noun}$"), text)) {
        return full("ui.click", &g[0], &g[1].to_lowercase(), 0);
    }
    // "Press not now": keys and players were tried before this.
    if let Some(g) = captures(r"^(?:press|hit)(?: on)? (?:the )?((?:[\w'’&-]+ ){0,4}[\w'’&-]+)$", text) {
        if !has(r"(?i)^(?:play|pause|stop|next|previous|send|it|that|this|on|with|back|forward|ahead|for|your|me|down|up)\b|\b(?:and|times?|key|keys)\b", &g[0]) { return full("ui.click", &g[0], "", 0); }
    }
    if let Some(g) = captures(&format!(r"^(?:point (?:to|at|out)|point me (?:to|at)|highlight|circle|show me where) (?:the )?(.{{1,80}}?){noun}?(?: is)?(?: (?:to|for) me)?$"), text)
        .or_else(|| captures(&format!(r"^point (?:the )?(?!to |at |out |me )(.{{1,80}}?){noun}?(?: (?:out|out (?:to|for) me|to me|for me))$"), text))
        .or_else(|| captures(&format!(r"^(?:where is|where's) (?:the )?(.{{1,80}}?){noun}$"), text)) {
        return full("ui.point", &g[0], &g[1].to_lowercase(), 0);
    }
    None
}

fn timer(text: &str) -> Option<A> {
    let unit = AMOUNT;
    let ask = r"^(?:(?:set|start|create|make)(?: me)?(?: an?| the)? )?timer (?:for |of )?";
    // "A minute and a half" and "two and a half minutes".
    let halves = captures(&format!(r"{ask}{unit} and a half$"), text).map(|g| (g[0].clone(), g[1].clone()))
        .or_else(|| captures(&format!(r"{ask}([a-z]+|\d{{1,3}}) and a half (minute|hour)s?$"), text).map(|g| (g[0].clone(), g[1].clone())))
        .or_else(|| captures(&format!(r"{ask}half an? (minute|hour)$"), text).map(|g| ("0".into(), g[0].clone())));
    if let Some((amount, unit)) = halves {
        let one = seconds("1", &unit);
        let whole = seconds(&amount, &unit);
        return (one > 1 && (whole > 0 || amount == "0")).then(|| full("timer.set", "", "", (whole + one / 2).min(86_400))).flatten();
    }
    let g = captures(&format!(r"^(?:set|start|create|make)(?: me)?(?: an?| the)? timer (?:for|of) {unit}(?: and {unit})?$"), text)
        .or_else(|| captures(&format!(r"^(?:set|start|create|make)(?: me)?(?: an?)? {unit}(?: and {unit})? timer$"), text))
        .or_else(|| captures(&format!(r"^timer (?:for )?{unit}(?: and {unit})?$"), text))
        .or_else(|| captures(&format!(r"^(?:put |set )?{unit}(?: and {unit})? on (?:the|a) timer$"), text))?;
    let total = seconds(&g[0], &g[1]) + seconds(&g[2], &g[3]);
    (1..=86_400).contains(&total).then(|| full("timer.set", "", "", total)).flatten()
}

// ── Arithmetic ──────────────────────────────────────────────────────

/// Evaluates spoken or written arithmetic. Anything that is not purely
/// numbers and operators returns `None`.
pub fn calculate(raw: &str) -> Option<String> {
    let mut text = format!(" {} ", raw.to_lowercase());
    text = replace(r"(?<=\d),(?=\d{3}\b)", &text, "");
    for (pattern, symbol) in [
        (r"\s*(?:%|\bpercent) of\b", " / 100 * "), (r"\b(?:multiplied by|times|into|x)\b|×", " * "),
        (r"\b(?:divided by|over|by)\b|÷", " / "), (r"\b(?:plus|add|added to)\b", " + "), (r"\b(?:minus|subtract|less)\b|−", " - "),
        (r"\bsquared\b", " ^ 2 "), (r"\bcubed\b", " ^ 3 "), (r"\b(?:to the power of|power)\b", " ^ "),
    ] { text = replace(pattern, &text, symbol); }
    if !has(r"\d\s*[-+*/^]", &text) || !has(r"^[\d\s.+\-*/^()]+$", &text) { return None; }
    let tokens: Vec<char> = text.chars().filter(|c| !c.is_whitespace()).collect();
    // Two numbers with only a space between them are not arithmetic.
    if has(r"\d\s+\d", &text) { return None; }
    let mut at = 0;
    let value = sum(&tokens, &mut at, 0)?;
    if at != tokens.len() || !value.is_finite() { return None; }
    let rounded = (value * 1e6).round() / 1e6;
    Some(if rounded == 0.0 { "0".into() } else { format!("{rounded}") })
}
fn sum(t: &[char], at: &mut usize, depth: usize) -> Option<f64> {
    let mut left = product(t, at, depth)?;
    while let Some(op @ ('+' | '-')) = t.get(*at).copied() {
        *at += 1;
        let right = product(t, at, depth)?;
        left = if op == '+' { left + right } else { left - right };
    }
    Some(left)
}
fn product(t: &[char], at: &mut usize, depth: usize) -> Option<f64> {
    let mut left = power(t, at, depth)?;
    while let Some(op @ ('*' | '/')) = t.get(*at).copied() {
        *at += 1;
        let right = power(t, at, depth)?;
        left = if op == '*' { left * right } else { left / right };
    }
    Some(left)
}
fn power(t: &[char], at: &mut usize, depth: usize) -> Option<f64> {
    if depth > 32 { return None; }
    if t.get(*at) == Some(&'-') { *at += 1; return Some(-power(t, at, depth + 1)?); }
    let base = if t.get(*at) == Some(&'(') {
        *at += 1;
        let inner = sum(t, at, depth + 1)?;
        if t.get(*at) != Some(&')') { return None; }
        *at += 1;
        inner
    } else {
        let start = *at;
        while t.get(*at).is_some_and(|c| c.is_ascii_digit() || *c == '.') { *at += 1; }
        t[start..*at].iter().collect::<String>().parse().ok()?
    };
    if t.get(*at) == Some(&'^') { *at += 1; return Some(base.powf(power(t, at, depth + 1)?)); }
    Some(base)
}

// ── Files ───────────────────────────────────────────────────────────

fn known_folder(raw: &str) -> Option<&'static str> {
    let text = replace(r"^(?:(?:my|the|up) )+", &raw.trim().to_lowercase(), "");
    let folder = has(r"^folder | (?:folder|directory)$", &text);
    let name = replace(r"^folder | (?:folder|directory)$", &text, "");
    if folder {
        // "the dwnloads folder" can only be one place.
        for known in ["downloads", "documents", "desktop", "pictures"] {
            if name.len() >= 6 && alias::levenshtein(&name, known) <= 2 { return Some(known); }
        }
    }
    Some(match name.as_str() {
        "downloads" | "download" => "downloads", "documents" => "documents", "desktop" => "desktop",
        "pictures" => "pictures", "movies" if folder => "movies", "music" if folder => "music",
        "home" if folder => "home", "applications" => "applications", "trash" | "bin" => "trash",
        _ => return None,
    })
}

const FILE_NOUN: &str = r"files?|documents?|pdfs?|ppts?|pptx|presentations?|powerpoints?|slides?|spreadsheets?|excel(?: files?| sheets?)?|word (?:files?|documents?)|images?|photos?|pictures?|screenshots?|videos?|recordings?|audio files?|zip(?: files?)?|csvs?|text files?|folders?";
const FILE_NAME: &str = r"\S\.(?:pdf|docx?|pptx?|xlsx?|csv|txt|md|json|png|jpe?g|gif|heic|webp|mp4|mov|mp3|wav|m4a|zip|dmg|key|pages|numbers|html?|swift|py|rs|js|ts|rtf|epub)\b";
const WHEN: &str = r"today|yesterday|(?:this|last|past) (?:week|month)|(?:last|past) (?:\d{1,3}|two|three|four|five|six|seven|ten) days|(?:on |last |from )(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday)|(?:in|from|last) (?:january|february|march|april|may|june|july|august|september|october|november|december)";
const PLACE: &str = r"(?:in|inside|on|from) (?:my |the )?(?:downloads?|documents|desktop|pictures|movies)\b|(?:in|inside|from) (?:my |the )?.{1,40} folder$";

/// Contains a control character, which `clean_search` text never does.
const SELECTION: &str = "\u{1}selection";

fn describes_file(body: &str) -> bool {
    has(&format!(r"(?i)\b(?:{FILE_NOUN})\b|{FILE_NAME}|\b(?:{WHEN})\b|{PLACE}"), body)
}

/// Turns a spoken description into a filename search. `newest` is reported
/// separately because "latest" asks for one file, not a list.
fn describe(body: &str) -> Option<(SearchRequest, bool)> {
    let mut text = body.trim().to_owned();
    // A quoted or "named" file is literal: "last" and "today" are part of it.
    let literal = has(r#"["“”]|\b(?:named|called|titled)\b"#, &text);
    let newest = !literal && has(r"(?i)\b(?:latest|newest|most recent|recent|last)\b(?! (?:week|month|\d|two|three|four|five|six|seven|ten|monday|tuesday|wednesday|thursday|friday|saturday|sunday|january|february|march|april|may|june|july|august|september|october|november|december))", &text);
    if newest { text = replace(r"(?i)\b(?:most recent|latest|newest|recent|last)\b(?! (?:week|month|\d|two|three|four|five|six|seven|ten|monday|tuesday|wednesday|thursday|friday|saturday|sunday|january|february|march|april|may|june|july|august|september|october|november|december))", &text, " "); }
    let screenshot = has(r"(?i)\bscreen ?shots?\b", &text);
    let recording = has(r"(?i)\bscreen recordings?\b", &text);
    if !literal { text = replace(r"(?i)\b(today|yesterday)(?:'s|’s|s)\b", &text, "$1"); }
    text = replace(r"(?i)^(?:the |my |a |an |all |any |that |this )+", text.trim(), "");
    // A dotted name is a filename, so keep it whole.
    let dotted = has(&format!("(?i){FILE_NAME}"), &text);
    if dotted && !text.contains('"') {
        let named = replace(r"(?i)^(?:file|document) (?:named |called )?", &text, "");
        text = replace(&format!("(?i)^(.*?{FILE_NAME})"), &named, "\"$1\"");
    }
    let mut request = crate::local_search::search(&format!("find {}", text.trim()))?;
    if request.mode != SearchMode::Name { return None; }
    if screenshot {
        request.kind = SearchKind::Image;
        request.query = replace(r"(?i)\bscreen ?shots?\b", &request.query, "Screenshot");
    }
    if recording { request.kind = SearchKind::Video; request.query = "Screen Recording".into(); }
    request.query = replace(r"(?i)\b(?:that|which) (?:is|are|was|were)\b|^(?:is|are|was|the|my|of|from|for)\b|\b(?:from|in|on|of|the|with|that|which|is)$", request.query.trim(), "").trim().to_owned();
    request.query = replace(r"\s+", &request.query, " ");
    Some((request, newest))
}

fn has_filter(request: &SearchRequest) -> bool {
    !request.query.is_empty() || request.kind != SearchKind::Any || request.date != SearchDate::Any || !request.scopes.is_empty()
}

fn files(raw: &str, text: &str) -> Option<A> {
    if text.contains('\u{1}') { return None; }
    // Paths go through the protected-folder check instead.
    if has(r#"(?:^|[\s"'])[~/]|\.\.|\$|\\"#, text) { return None; }
    if has(r"(?i)\bopen\b.*\bopen\b|\b(?:apps?|applications?|apple photos|selected (?:file|result|one))\b|\brecently (?:saved|added|modified)\b", text) { return None; }
    if has(r"(?i)\b(?:how many|count|oldest|earliest|first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|biggest|largest|settings|playlist|song)\b", text) { return None; }
    // Projects open in their own way unless the words also say "file".
    if has(r"(?i)\bprojects?\b", text) && !has(&format!(r"(?i)\b(?:{FILE_NOUN})\b|{FILE_NAME}"), text) { return None; }
    if has(r"(?i)\bin (?:a )?(?:vs ?code|visual studio code|terminal|chrome|safari|brave|firefox|edge|arc)$", text) { return None; }
    let task = |operation, request: SearchRequest, newest, destination: &str| {
        Some(A::FileTask { task: FileTask { selection: request.query == SELECTION, operation, request, newest, destination: destination.into() } })
    };
    let selected = || SearchRequest { query: SELECTION.into(), mode: SearchMode::Name, kind: SearchKind::Any, scopes: vec![],
        date: SearchDate::Any, added: false, minimum_bytes: 0, maximum_bytes: 0 };
    let selection = r"(?:this|that|the selected|the|these|selected) (?:file|folder|files|folders|item|items)|it|this|that";

    if let Some(g) = captures(r"^rename (?:this|that|the selected|the|it)(?: (?:file|folder|item))? (?:to|as) (.{1,200})$", raw) {
        return on("file.rename", g[0].trim_matches('"'));
    }
    if let Some(g) = captures(r"^(?:move|put) (.+?) (?:to|in|into|on|onto) (?:my |the )?(downloads|documents|desktop|pictures|movies|music)(?: folder)?$", text) {
        if has(&format!(r"(?i)^(?:{selection})$"), &g[0]) { return task(FileOperation::Move, selected(), false, &g[1].to_lowercase()); }
        let (request, newest) = describe(&g[0])?;
        return if has_filter(&request) { task(FileOperation::Move, request, newest, &g[1].to_lowercase()) } else { None };
    }
    if let Some(g) = captures(r"^(?:delete|trash|remove) (.+)$|^(?:move|put|throw) (.+?) (?:to|in|into) (?:the )?(?:trash|bin)$", text) {
        let body = if g[0].is_empty() { &g[1] } else { &g[0] };
        if has(&format!(r"(?i)^(?:{selection})$"), body) && !["it", "this", "that"].contains(&body.to_lowercase().as_str()) {
            return task(FileOperation::Trash, selected(), false, "");
        }
        // One described file only: never "delete all" or a bare kind or place.
        if has(r"(?i)^(?:all|every|everything)\b|\b(?:files|folders|documents|pdfs|images|photos|videos)\b", body) || !describes_file(body) { return None; }
        let (request, newest) = describe(body)?;
        return if request.query.is_empty() && !newest { None } else { task(FileOperation::Trash, request, newest, "") };
    }
    if let Some(g) = captures(r"^(show|reveal|find|open|locate)(?: me)? (.+?) in (?:the )?finder$", text) {
        if let Some(folder) = known_folder(&g[1]) { return Some(A::OpenFolder { path: folder.into() }); }
        // "open portfolio in Finder" names a saved project.
        if has(r"(?i)^(?:it|this|that)$", &g[1]) || (g[0].eq_ignore_ascii_case("open") && !describes_file(&g[1])) { return None; }
        let (request, newest) = describe(&g[1])?;
        return if has_filter(&request) { task(FileOperation::Reveal, request, newest, "") } else { None };
    }
    if let Some(g) = captures(r"^(?:open|show|go to|take me to|bring up)(?: me)?(?: up)? (.+)$", text) {
        if let Some(folder) = known_folder(&g[0]) { return Some(A::OpenFolder { path: folder.into() }); }
    }
    let g = captures(r"^open(?: up)? (.+)$", text)?;
    let body = &g[0];
    if !describes_file(body) || has(r"(?i)^(?:a |an )?new\b|^https?:|^(?:all|every)\b", body) { return None; }
    // "Photos" and "Files" alone name apps; they need a description to be files.
    if has(r"(?i)^(?:the |my )?(?:photos?|files?|documents?|word|excel|powerpoint|folders?|images?|videos?|pictures?)$", body) { return None; }
    // Folder questions such as "open the latest pdf in downloads" already work.
    if has(r"(?i)\b(?:latest|newest|most recent|recent|last)\b", body) && !has(&format!(r"(?i)screen ?shot|screen recording|\b(?:{WHEN})\b"), body)
        && crate::command_policy::file_query(raw).is_some() { return None; }
    let (request, newest) = describe(body)?;
    if !has_filter(&request) { return None; }
    // "Open PDFs in Downloads" asks for a list, not for one of them.
    if request.query.is_empty() && !newest && has(r"(?i)\b(?:files|folders|documents|docs|pdfs|images|photos|pictures|videos|presentations|spreadsheets|screenshots|notes)\b", body) {
        return Some(A::SearchFiles { request });
    }
    task(FileOperation::Open, request, newest, "")
}

fn create(raw: &str) -> Option<A> {
    let g = captures(r"^(?:create|make|add) (?:me )?(?:a |an )?(?:new )?(file|folder)(?: (?:named|called|with the name))? (.+?) (?:on|in|inside) (?:my |the )?(desktop|downloads|documents)(?: folder)?[.!?]*$", raw.trim())?;
    let name = g[1].trim().trim_matches('"').to_owned();
    if name.is_empty() { return None; }
    full(&format!("{}.create", g[0].to_lowercase()), &name, &g[2].to_lowercase(), 0)
}

fn everyday(text: &str) -> Option<A> {
    if has(r"(?i)^stop (?:the |this |my )?(?:music|song|playback|playing|spotify)$|^pause (?:the |this |my )?(?:music|song|playback|spotify)$", text) {
        return Some(A::MediaControl { action: MediaAction::Pause });
    }
    if let Some(g) = captures(r"^(?:set |turn |change |put )?(?:the |my )?(?:screen |display )?brightness(?: level)?(?: (?:to|at))? (\d{1,3})(?: ?%| percent)?$", text) {
        let percent: i32 = g[0].parse().ok()?;
        return (percent <= 100).then_some(A::DisplayControl { action: DisplayAction::SetBrightness { percent } });
    }
    if let Some(action) = display_level(text) { return Some(A::DisplayControl { action }); }
    if let Some(g) = captures(r"^search (?:on )?(amazon|wikipedia|github|reddit|twitter|bing|duckduckgo|google maps|maps)(?: for)? (.+)$", text) {
        return Some(A::SearchWeb { engine: g[0].to_lowercase(), query: g[1].clone() });
    }
    if let Some(g) = captures(r"^(?:(?:search|look)(?: up)?(?: for)?|(?:find|show|get)(?: me)?(?= (?!(?:the|my|this|that|these|those|it|them|where|how|what|if|out|all)\b))) (.+?) (?:on|in) (youtube|amazon|wikipedia|github|reddit|twitter|google maps|maps)$", text) {
        let engine = if g[1].eq_ignore_ascii_case("youtube") { "YouTube".into() } else { g[1].to_lowercase() };
        return Some(A::SearchWeb { engine, query: g[0].clone() });
    }
    None
}

/// "Increase the brightness", "make the screen a bit dimmer", "turn the contrast up by ten".
/// The whole sentence has to say it, so a longer text about brightness changes nothing.
pub(crate) fn display_level(text: &str) -> Option<DisplayAction> {
    use DisplayAction as D;
    const SCREEN: &str = r"(?:the |my |this )?(?:screen|display|monitor)(?:['’]s)?";
    const SOME: &str = r"(?: (a (?:little(?: bit)?|bit|tad|touch)|slightly|a lot|much|way))?";
    const NUMBER: &str = r"([a-z0-9-]+(?: [a-z]+)?)(?: ?%| percent)?";
    let what = format!(r"(?:{SCREEN} |the |my )?(brightness|contrast)(?: level)?(?: (?:of|on|for) {SCREEN})?");
    let up = r"increase|raise|boost|turn up|bring up|bump up|crank up|push up|pump up|put up|higher|up";
    let down = r"decrease|reduce|lower|turn down|bring down|cut down|cut|drop|dial down|put down|down";
    let step = |some: &str| match some.to_lowercase().as_str() { "" => 10, "a lot" | "much" | "way" => 25, _ => 5 };
    let change = |contrast: bool, rises: bool, by: i32| match (contrast, rises) {
        (false, true) => D::IncreaseBrightness { by }, (false, false) => D::DecreaseBrightness { by },
        (true, true) => D::IncreaseContrast { by }, (true, false) => D::DecreaseContrast { by },
    };
    let set = |contrast: bool, percent: i32| if contrast { D::SetContrast { percent } } else { D::SetBrightness { percent } };
    let is_contrast = |word: &str| word.eq_ignore_ascii_case("contrast");
    let amount = |tail: &str| -> Option<(bool, i32)> {
        let g = captures(&format!(r"^ (by|to) (?:about |around )?{NUMBER}$"), tail)?;
        Some((g[0].eq_ignore_ascii_case("to"), crate::system_volume::number(g[1].to_lowercase().trim_end_matches(" percent"))?))
    };
    let finish = |contrast: bool, rises: bool, some: &str, tail: &str| -> Option<D> {
        if tail.is_empty() { return Some(change(contrast, rises, step(some))); }
        amount(tail).map(|(level, n)| if level { set(contrast, n) } else { change(contrast, rises, n) })
    };
    for (verbs, rises) in [(up, true), (down, false)] {
        if let Some(g) = captures(&format!(r"^(?:{verbs}) {what}{SOME}(| (?:by|to) .+)$"), text) { return finish(is_contrast(&g[0]), rises, &g[1], &g[2]); }
    }
    if let Some(g) = captures(&format!(r"^(?:(?:turn|bring|bump|crank|push|put|make|move|get) )?{what}{SOME} (up|down|higher|lower|brighter|darker){SOME}(| (?:by|to) .+)$"), text) {
        let some = if g[1].is_empty() { &g[3] } else { &g[1] };
        return finish(is_contrast(&g[0]), matches!(g[2].to_lowercase().as_str(), "up" | "higher" | "brighter"), some, &g[4]);
    }
    if let Some(g) = captures(&format!(r"^(?:make |turn )?{SCREEN}{SOME} (brighter|lighter|dimmer|darker)(| (?:by|to) .+)$"), text) {
        return finish(false, matches!(g[1].to_lowercase().as_str(), "brighter" | "lighter"), &g[0], &g[2]);
    }
    if let Some(g) = captures(&format!(r"^(brighten|dim|darken)(?: up| down)? {SCREEN}{SOME}(| (?:by|to) .+)$"), text) {
        return finish(false, g[0].eq_ignore_ascii_case("brighten"), &g[1], &g[2]);
    }
    if let Some(g) = captures(&format!(r"^(?:set |turn |put |make |change |bring )?{what}(?: up| down)?(?: (?:to|at|on))?(?: the| its)? (full|max|maximum|highest|minimum|min|lowest|half)(?: level)?$"), text) {
        // Ten is the lowest level that can still be read.
        return Some(set(is_contrast(&g[0]), match g[1].to_lowercase().as_str() { "half" => 50, "minimum" | "min" | "lowest" => 10, _ => 100 }));
    }
    if let Some(g) = captures(r"^(full|max|maximum|minimum|lowest) (brightness|contrast)$", text) {
        return Some(set(is_contrast(&g[1]), if matches!(g[0].to_lowercase().as_str(), "minimum" | "lowest") { 10 } else { 100 }));
    }
    None
}

// Targets are literal. In particular, "thanks" can be part of a signature.
#[uniffi::export]
pub fn personal_command(raw: String) -> Option<A> {
    personal_commands(&raw)
}

fn personal_commands(raw: &str) -> Option<A> {
    if raw.len() > 4096 { return None; }
    let text = replace(r"(?i)^(?:(?:(?:hey|ok|okay) )?jarvis[, ]+|please |(?:can|could|would) you )+", raw.trim(), "");
    let text = text.trim_end_matches(['.', '!', '?']);
    if !has(r"(?i)^(?:stop|what|watch|start|tell|let|notify|save|remember|in|forget) ", text) { return None; }
    match text.to_lowercase().as_str() {
        "stop watching" => return command("watch.stop"),
        "what are you watching" => return command("watch.list"),
        "watch what i do" | "start recording" => return command("routine.record"),
        "stop recording" => return command("routine.stop"),
        _ => {}
    }
    if let Some(g) = captures(r"^(?:tell me|let me know|notify me) when (.+)$", text) {
        let condition = &g[0];
        for (pattern, kind) in [
            (r"^the download (?:is done|finishes)$", "download"),
            (r"^(?:this|the) build (?:is done|finishes)$", "build"),
            (r"^(?:this|the) build fails$", "failure"),
            (r"^this page changes$", "page"),
            (r"^(?:this is done|it(?: is|['’]s) finished)$", "done"),
            (r"^(?:i see|it says) (.+)$", "appears"),
            (r"^(.+) appears$", "appears"),
            (r"^(.+) (?:disappears|is gone)$", "gone"),
        ] {
            if let Some(parts) = captures(pattern, condition) {
                let target = parts.first().map_or("", |s| s.trim_matches(['"', '“', '”']));
                if !parts.is_empty() && target.trim().is_empty() { return None; }
                return full("watch.start", target, kind, 0);
            }
        }
        return None;
    }
    if let Some(g) = captures(&format!(r"^(?:(?:save|remember) that|save the last ({CARDINAL}|100) (?:steps?|commands?)) as (?:a routine called )?(.+)$"), text) {
        if has(r"(?i)^(?:(?:a|an) )?(?:pdf|document|file|image|picture|png|jpe?g|text file|word document|csv|docx|mp[34])\b|\.\w{2,5}$", &g[1]) { return None; }
        let count = place_number(&g[0]);
        if count == 0 && !g[0].is_empty() { return None; }
        return full("routine.save", &g[1], "", count);
    }
    let app = r"([\w][\w .&'+-]{0,63}?)";
    for pattern in [
        format!(r"^in {app},? always (.+)$"),
        format!(r"^remember for {app}[:,] *(.+)$"),
    ] {
        if let Some(g) = captures(&pattern, text) { return full("notes.add", &g[1], &g[0], 0); }
    }
    // Speech recognizers often leave out the colon. Require an exact known app in that case.
    if let Some(g) = captures(r"^remember for (.+)$", text) {
        for (end, _) in g[0].match_indices(' ').take(4).collect::<Vec<_>>().into_iter().rev() {
            let name = &g[0][..end];
            if alias::known_name(name).is_some() { return full("notes.add", &g[0][end+1..], name, 0); }
        }
    }
    if let Some(g) = captures(&format!(r"^(what are|forget) my notes for {app}$"), text) {
        return on(if g[0].eq_ignore_ascii_case("forget") { "notes.forget" } else { "notes.list" }, &g[1]);
    }
    None
}

/// "I want to go to YouTube Studio" asks for "go to YouTube Studio".
pub(crate) fn wish(raw: &str) -> String {
    replace(r"(?i)^(?:(?:please|so|and|now|okay|ok|just)[, ]+)*(?:i (?:just )?(?:want|need|would like|have)(?: you)? to|i['’]d like(?: you)? to|you (?:need|have) to) (?=(?:go|open|click|tap|press|scroll|switch|close|select|search|type|play|pause|show)\b)", raw.trim(), "")
}

/// One spoken clause → one direct action.
pub fn parse(raw: &str) -> Option<A> {
    if let Some(action) = personal_commands(raw) { return Some(action); }
    // "Can you click can you click on Save" was started twice.
    let raw = &replace(r"(?i)^((?:can|could|would) you )?(\w+) (?:can|could|would) you (?:please )?\2\b", raw.trim(), "$2");
    let raw = &wish(raw);
    // "Not now" is the name of a button.
    let text = replace(r"(?i)(?<!\bnot)\s+(?:for me|right now|now)$", &clean_search(raw), "");
    if text.is_empty() || text.len() > 600 { return None; }
    if let Some(action) = crate::t3code::parse(raw, false) { return Some(action); }
    if let Some(command) = crate::app_commands::parse(raw) { return Some(A::App { command }); }
    if let Some(action) = voice_message(&text).or_else(|| chats(&text)) { return Some(action); }
    if let Some(action) = dragging(&text) { return Some(action); }
    if let Some(command) = shot(&text) { return Some(command); }
    // Names may contain "and"; a new action after it starts another step.
    if !has(r"(?i)^type\b", &text) && has(&format!(r"(?i)\b(?:and|then|also)\s+(?:(?:then|also|please)\s+)*(?:{}|volume|brightness|switch|go|press|click|type|scroll|copy|paste|cut|save|minimi[sz]e|maximi[sz]e|hide|lock|take|move|put|delete|rename|empty|undo|refresh|reload)\b",
        crate::planner::ACTION_VERBS.join("|")), &text) { return None; }
    if let Some(action) = cursor(&text).or_else(|| shown_files(&text)).or_else(|| picking(raw, &text)).or_else(|| screen(raw, &text)) { return Some(action); }
    for (pattern, op) in PHRASES {
        if has(&format!(r"(?i)^(?:{pattern})$"), &text) { return if *op == "mission.close" { on("key.press", "escape") } else { command(op) }; }
    }
    if let Some(action) = drag_item(&text) { return Some(action); }
    if let Some(action) = timer(&text).or_else(|| player(&text)).or_else(|| everyday(&text)).or_else(|| scrolling(&text)) { return Some(action); }
    if let Some(g) = captures(r"^(?:(?:calculate|compute|what is|what's|whats|how much is) )?(.+)$", &text) {
        if let Some(result) = calculate(&g[0]) { return full("info.calculate", &g[0], &result, 0); }
    }
    create(raw).or_else(|| files(&text, &text)).or_else(|| assistant(&text)).or_else(|| windows(&text)).or_else(|| apps(&text))
}

/// A screenshot goes to the clipboard unless a file was asked for.
fn shot(text: &str) -> Option<A> {
    let kinds = |part: &str| PHRASES.iter().find(|(pattern, op)| op.starts_with("screenshot.") && *op != "screenshot.record" && has(&format!(r"(?i)^(?:{pattern})$"), part)).map(|found| found.1);
    let file = r"(?: (?:to|on|in|as) (?:the |my |a )?(?:desktop|file|downloads|documents|disk|pictures))?";
    if let Some(g) = captures(r"^(.+?) (?:and |then )+(?:copy|put)(?: (?:it|that|this))?(?: (?:to|on|in|into|onto) (?:the |my )?clipboard)?$", text) { return command(kinds(&g[0])?); }
    if let Some(g) = captures(r"^(?:copy) (?:a |the )?(screenshot(?: of .+)?)$", text) { return command(kinds(&g[0])?); }
    if let Some(g) = captures(r"^(.+?) (?:to|on|in|into) (?:the |my )?clipboard$", text) { return command(kinds(&g[0])?); }
    if let Some(g) = captures(&format!(r"^(.+?) (?:and |then )+(?:save|keep|store)(?: (?:it|that|this))?{file}$"), text) { return full(kinds(&g[0])?, "", "", 1); }
    if let Some(g) = captures(&format!(r"^save (?:a |the |this )?(screenshot(?: of (?:this|the) (?:window|app|page|tab|screen))?){file}$"), text) { return full(kinds(&g[0])?, "", "", 1); }
    if let Some(g) = captures(r"^(.+?) (?:to|on|in|as) (?:the |my |a )?(?:desktop|file)$", text) { return full(kinds(&g[0])?, "", "", 1); }
    None
}

fn is_direct(action: &A) -> bool { matches!(action, A::Desktop { .. } | A::FileTask { .. } | A::App { .. }) }

/// Handles "copy that and switch to Notes" when every clause is certain.
/// Returns `None` if any clause is unclear, so nothing is silently dropped.
pub fn plan(raw: &str) -> Option<Vec<A>> {
    if crate::command_policy::negated_action(raw) { return None; }
    if let Some(action) = parse(raw) { return Some(vec![action]); }
    let mut text = clean_search(raw);
    // "Put Safari on the left and Notes on the right": the verb counts for both.
    if let Some(g) = captures(r"^(move|put|snap|tile|dock) (.+? (?:to|on) the (?:left|right|top|bottom)) and ([\w .'&+-]{1,40}? (?:to|on) the (?:left|right|top|bottom))$", &text) {
        if !has(r"(?i)^(?:move|put|snap|tile|dock) ", &g[2]) { text = format!("{0} {1} and {0} {2}", g[0], g[1], g[2]); }
    }
    // "Click Save and Close, then Quit": a plain "and" may belong to a button's name.
    let clicks = has(r"(?i)^(?:please )?(?:click|tap)\b", &text) && has(&format!("(?i){NEXT_STEP}"), &text);
    let separator = if clicks { crate::text_policy::rx(&format!("(?i){NEXT_STEP}")) }
        else { crate::text_policy::rx(r"(?i),?\s+(?:and then|and also|and|then)\s+|,\s+") };
    let mut clauses: Vec<String> = vec![];
    let mut start = 0;
    for m in separator.find_iter(&text).flatten() {
        if !crate::planner::outside_quotes(&text, m.start()) { continue; }
        clauses.push(text[start..m.start()].to_owned());
        start = m.end();
    }
    clauses.push(text[start..].to_owned());
    if !(2..=8).contains(&clauses.len()) { return None; }
    // "Search for copy and paste" and "type cut and paste" name one thing.
    if clauses.windows(2).any(|pair| has(r"(?i)^(?:search|google|find|look|type|write|open files?|what|play|create|make)\b", &pair[0])
        && matches!(parse(&pair[1]), Some(A::Desktop { command }) if command.op.starts_with("edit.") && !pair[1].trim().contains(' '))) { return None; }
    let mut actions: Vec<A> = vec![];
    for (index, clause) in clauses.iter().enumerate() {
        // "Click the profile picture and then YouTube Studio" clicks both.
        let bare = clicks && index > 0 && clause.split_whitespace().count() <= 6
            && !crate::planner::ACTION_VERBS.contains(&clause.split(' ').next().unwrap_or("").to_lowercase().as_str())
            && matches!(actions.last(), Some(A::Desktop { command }) if command.op == "ui.click");
        let known = parse(clause)
            .or_else(|| bare.then(|| parse(&format!("click on {clause}"))).flatten())
            .or_else(|| crate::command_policy::native_single(clause))
            .or_else(|| crate::workspace::parse(clause).map(|command| A::Workspace { command }))
            .map(|action| vec![action])
            .or_else(|| crate::planner::fast_path_route(clause)
                .filter(|found| !found.is_empty() && !found.iter().any(|a| matches!(a, A::AiQuery { .. }))));
        match known {
            Some(found) => actions.extend(found),
            // "type salt and pepper and press enter": the words stay together.
            None => match actions.last_mut() {
                Some(A::Desktop { command }) if command.op == "type.text" && index + 1 < clauses.len() => {
                    command.target = format!("{} and {clause}", command.target);
                }
                _ => return None,
            },
        }
    }
    actions.iter().any(is_direct).then_some(actions)
}

// ── Finding a control on screen ─────────────────────────────────────

#[derive(Clone, Debug, uniffi::Record)]
pub struct ScreenControl {
    pub label: String,
    pub role: String,
}

fn words(text: &str) -> Vec<String> {
    text.to_lowercase().split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()).map(str::to_owned).collect()
}

/// "Nudes" and "Notes" differ only in letters that speech engines mix up.
fn sounds_like(a: &str, b: &str) -> bool {
    fn key(word: &str) -> String {
        let word = word.replace("ph", "f").replace("ck", "k").replace("th", "t").replace("sh", "s").replace("ch", "s");
        let mut out = String::new();
        for (i, c) in word.chars().enumerate() {
            let c = match c { 'd' => 't', 'b' => 'p', 'g' | 'c' | 'q' => 'k', 'v' => 'f', 'z' | 'x' | 'j' => 's', other => other };
            if "aeiouywh".contains(c) { if i == 0 { out.push(if "wh".contains(c) { c } else { 'a' }); } continue; }
            if !out.ends_with(c) { out.push(c); }
        }
        out
    }
    let (left, right): (Vec<&str>, Vec<&str>) = (a.split(' ').collect(), b.split(' ').collect());
    left.len() == right.len() && a.chars().count() >= 4 && a.len().abs_diff(b.len()) <= 2
        && left.iter().zip(&right).all(|(x, y)| x == y || key(x).len() >= 2 && key(x) == key(y))
}

/// The first word of a button that ends or removes what it names.
const ENDS: &[&str] = &["stop", "cancel", "abort", "kill", "end", "terminate", "quit", "close", "dismiss", "delete", "remove", "erase", "trash", "discard", "clear",
    "archive", "settle", "snooze", "unpin", "hide", "mute", "leave", "block", "disconnect", "revoke", "disable", "uninstall", "reject", "decline", "unsubscribe"];

/// "Neon subagent" is the row with that name, never the "Stop subagent Neon" button at its end.
fn ends_something_else(label: &[String], wanted: &[String]) -> bool {
    label.len() > 1 && ENDS.contains(&label[0].as_str()) && !wanted.iter().any(|w| ENDS.contains(&w.as_str()))
}

/// Indexes of the controls that best fit the spoken name. One index means a
/// certain match; several mean the caller must not guess.
#[uniffi::export]
pub fn match_screen_controls(spoken: String, noun: String, controls: Vec<ScreenControl>) -> Vec<u32> {
    let wanted = words(&spoken);
    if wanted.is_empty() { return vec![]; }
    let joined = wanted.join(" ");
    let is_field = |role: &str| role.contains("Text") && role != "AXStaticText" || role == "AXComboBox" || role == "AXSearchField";
    // "The search bar" is whatever people type a search in, however the app names it.
    if joined == "search bar" || joined == "search field" || joined == "search box" || joined == "search" && matches!(noun.as_str(), "field" | "box" | "bar") {
        let fields: Vec<(u32, bool)> = controls.iter().enumerate().filter(|(_, c)| is_field(&c.role))
            .filter(|(_, c)| c.role == "AXSearchField" || c.label.to_lowercase().contains("search"))
            .map(|(i, c)| (i as u32, c.label.to_lowercase().contains("address"))).collect();
        let own: Vec<u32> = fields.iter().filter(|f| !f.1).map(|f| f.0).collect();
        if !own.is_empty() { return own; }
        if !fields.is_empty() { return fields.iter().map(|f| f.0).collect(); }
    }
    // The round picture at the top of a site has another name on each one.
    if has(r"^(?:my |your )?(?:(?:profile|account|user) (?:picture|photo|pic|image|icon|menu|avatar)|profile|avatar)$", &joined)
        && !controls.iter().any(|c| words(&c.label).join(" ") == joined) {
        for name in [r"(?i)^(?:account|profile|user|avatar)(?: (?:menu|picture|photo|image|icon|button))?$", r"(?i)^(?:open |view |your |my )+(?:user |account |profile |navigation )+(?:menu|picture)?$",
                     r"(?i)^google account\b", r"(?i)^(?:avatar image|your profile|my profile|my account)$"] {
            let own: Vec<u32> = controls.iter().enumerate().filter(|(_, c)| c.role != "AXStaticText" && has(name, c.label.trim())).map(|(i, _)| i as u32).collect();
            if !own.is_empty() { return own; }
        }
    }
    let role_fits = |role: &str| match noun.as_str() {
        "button" | "icon" => role.contains("Button"),
        "link" => role == "AXLink",
        "tab" => role == "AXRadioButton" || role.contains("Tab"),
        "checkbox" | "check box" | "switch" | "toggle" => role == "AXCheckBox" || role == "AXSwitch",
        "menu" | "option" | "item" => role.contains("Menu") || role.contains("PopUp") || role == "AXRadioButton",
        "field" | "box" => role.contains("Text") || role == "AXComboBox" || role == "AXSearchField",
        _ => false,
    };
    let mut best = 0;
    let mut found: Vec<u32> = vec![];
    for (index, control) in controls.iter().enumerate() {
        let label = words(&control.label);
        if label.is_empty() { continue; }
        if ends_something_else(&label, &wanted) { continue; }
        let text = label.join(" ");
        let mut score = if text == joined { 100 }
            else if text.replace(' ', "") == joined.replace(' ', "") { 95 }
            else if text.starts_with(&format!("{joined} ")) { 70 }
            else if wanted.iter().all(|w| label.contains(w)) { 60 }
            else if joined.len() >= 5 && label.len() == wanted.len() && crate::alias::levenshtein(&text, &joined) <= 1 { 50 }
            else if sounds_like(&text, &joined) { 40 }
            else { 0 };
        if score == 0 { continue; }
        // A long paragraph that happens to contain the word is not a control name.
        if score < 95 { score -= (label.len().saturating_sub(wanted.len()) as i32).min(20); }
        if role_fits(&control.role) { score += 8; }
        if score > best { best = score; found.clear(); }
        if score == best { found.push(index as u32); }
    }
    // "Click on update now" also means a button named "Update".
    if found.is_empty() && wanted.len() > 1 && wanted.last().is_some_and(|w| w == "now" || w == "please") && wanted[wanted.len() - 2] != "not" {
        return match_screen_controls(wanted[..wanted.len() - 1].join(" "), noun, controls);
    }
    found
}

/// Labels that send, pay, delete or sign in. These always ask first.
#[uniffi::export]
pub fn is_risky_control(label: String) -> bool {
    const RISKY: &[&str] = &[
        "send", "submit", "post", "publish", "tweet", "reply", "share", "forward", "invite", "pay", "buy", "purchase", "order",
        "checkout", "subscribe", "unsubscribe", "donate", "transfer", "withdraw", "delete", "remove", "erase", "trash", "discard", "clear",
        "reset", "format", "empty", "uninstall", "deactivate", "revoke", "block", "report", "sign", "login", "log", "authorize", "authorise",
        "allow", "grant", "approve", "confirm", "accept", "agree", "install", "merge", "deploy", "archive", "leave", "call", "logout",
        "overwrite", "replace", "book", "reserve", "place", "quit", "restart", "shut", "shutdown", "reboot", "terminate", "kill", "stop", "disable",
        "disconnect", "eject", "unfriend", "unfollow", "rent", "upgrade", "renew", "apply", "proceed", "move", "wipe", "destroy", "drop", "push", "run",
        // Common labels in other languages, so a translated app is not a loophole.
        "enviar", "eliminar", "borrar", "pagar", "comprar", "senden", "löschen", "kaufen", "bezahlen", "envoyer", "supprimer", "payer",
        "acheter", "invia", "elimina", "paga", "отправить", "удалить", "भेजें", "हटाएं", "அனுப்பு", "நீக்கு",
    ];
    const RISKY_CJK: &[&str] = &["发送", "傳送", "删除", "刪除", "支付", "付款", "购买", "回复", "格式化", "送信", "削除", "購入", "返信", "보내기", "삭제", "구매"];
    // The small x in a search field only empties the field.
    if has(r"(?i)^clear(?: (?:the|your))?(?: \w+)? (?:search|text|query|input|field)(?: (?:text|field|query))?$|^clear$", &label) && !has(r"(?i)history", &label) { return false; }
    // Ending sound or scrolling loses nothing.
    if has(r"(?i)^stop (?:reading(?: aloud)?|scrolling|playing|speaking|talking|audio|music|video|listening|generating|response|responding|streaming)$", label.trim()) { return false; }
    let spoken = words(&label);
    // Words such as "Don’t Save" lose work even without a listed verb.
    if has(r"(?i)\bdon['’]?t save\b", &label) { return true; }
    // Indic vowel signs are not alphanumeric, so those labels are compared whole.
    let whole = label.to_lowercase();
    spoken.iter().any(|w| RISKY.contains(&w.as_str()))
        || RISKY.iter().any(|w| !w.is_ascii() && whole.contains(w))
        || RISKY_CJK.iter().any(|w| label.contains(w))
}

/// Safety verdict for clauses the user must confirm on screen. The general
/// word filter would otherwise reject "delete" before Jarvis could ask.
pub fn asks_first(raw: &str) -> bool {
    // Personal commands treat their targets as data, never as instructions to execute.
    match parse(raw) {
        Some(A::FileTask { .. }) => true,
        Some(A::Desktop { command }) => matches!(command.op.as_str(), "system.empty_trash" | "mark.clear" | "notes.add" | "watch.start"),
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn op(raw: &str) -> String {
        match parse(raw) {
            Some(A::Desktop { command }) => if command.target.is_empty() { command.op } else { format!("{}:{}", command.op, command.target) },
            Some(other) => other.description(),
            None => "none".into(),
        }
    }
    fn file(raw: &str) -> FileTask {
        match parse(raw) { Some(A::FileTask { task }) => task, other => panic!("{raw}: {other:?}") }
    }

    #[test]
    fn chained_clicks_are_separate_steps() {
        let steps = |text: &str| plan(text).unwrap_or_default().iter().map(|a| match a {
            A::Desktop { command } => format!("{}:{}", command.op, command.target), other => format!("{other:?}"),
        }).collect::<Vec<_>>();
        for text in ["click on the profile picture and then YouTube studio", "click on the profile picture after that click on YouTube studio", "click the profile picture and click YouTube studio"] {
            assert_eq!(steps(text), ["ui.click:profile picture", "ui.click:YouTube studio"], "{text}");
        }
        assert_eq!(steps("click on File and Edit"), ["ui.click:File and Edit"]);
        assert_eq!(steps("click on the search bar and then type hello world"), ["ui.click:search bar", "type.text:hello world"]);
    }

    #[test]
    fn the_profile_picture_has_other_names() {
        let find = |spoken: &str, labels: &[&str]| match_screen_controls(spoken.into(), String::new(),
            labels.iter().map(|l| ScreenControl { label: l.to_string(), role: "AXButton".into() }).collect());
        assert_eq!(find("profile picture", &["Create", "Account menu", "Home"]), [1]);
        assert_eq!(find("profile picture", &["Account menu", "Profile picture"]), [1]);
        assert_eq!(find("profile", &["Google Account: Sam", "Apps"]), [0]);
        assert!(find("profile picture", &["Accounting", "Home"]).is_empty());
    }

    #[test]
    fn watches_only_known_conditions() {
        for (words, kind, target) in [
            ("the download is done", "download", ""), ("the download finishes", "download", ""),
            ("this build is done", "build", ""), ("the build finishes", "build", ""), ("this build fails", "failure", ""),
            ("this page changes", "page", ""), ("this is done", "done", ""), ("it's finished", "done", ""),
            ("I see Ready", "appears", "Ready"), ("it says All clear", "appears", "All clear"),
            ("Next appears", "appears", "Next"), ("Loading disappears", "gone", "Loading"), ("Loading is gone", "gone", "Loading"),
        ] {
            for prefix in ["tell me", "let me know", "notify me"] {
                let raw = format!("{prefix} when {words}");
                assert_eq!(parse(&raw), full("watch.start", target, kind, 0), "{raw}");
            }
        }
        assert_eq!(op("stop watching"), "watch.stop");
        assert_eq!(op("what are you watching?"), "watch.list");
        assert_eq!(op("tell me when the meeting is"), "none");
    }

    #[test]
    fn saves_spoken_requests() {
        for phrase in ["save that as", "remember that as", "save that as a routine called"] {
            assert_eq!(op(&format!("{phrase} morning setup")), "routine.save:morning setup");
        }
        for words in ["3 steps", "three commands"] {
            assert_eq!(parse(&format!("save the last {words} as focus")), full("routine.save", "focus", "", 3));
        }
        assert_eq!(op("watch what I do"), "routine.record");
        assert_eq!(op("start recording"), "routine.record");
        assert_eq!(op("stop recording"), "routine.stop");
        assert_eq!(op("start recording the screen"), "screenshot.record");
        for phrase in ["save that as a PDF", "save that as report.txt", "save the last 0 steps as focus"] {
            assert_eq!(op(phrase), "none");
        }
    }

    #[test]
    fn notes_need_an_explicit_instruction() {
        assert_eq!(parse("in Mail, always sign with Best, thanks"), full("notes.add", "sign with Best, thanks", "Mail", 0));
        assert_eq!(parse("remember for WhatsApp: keep replies short"), full("notes.add", "keep replies short", "WhatsApp", 0));
        assert_eq!(parse("remember for WhatsApp keep replies short"), full("notes.add", "keep replies short", "WhatsApp", 0));
        assert!(!op("remember for tomorrow to buy milk").starts_with("notes."));
        assert_eq!(op("what are my notes for Mail"), "notes.list:Mail");
        assert_eq!(op("forget my notes for Mail"), "notes.forget:Mail");
        assert!(!op("in Spotify play a song").starts_with("notes."));
        assert!(!op("in Mail, send this").starts_with("notes."));
    }

    #[test]
    fn everyday_phrases_have_one_meaning() {
        for (raw, expected) in [
            ("Scroll down.", "scroll.down"), ("scroll to the top", "scroll.top"), ("copy that", "edit.copy"), ("hey jarvis paste", "edit.paste"),
            ("minimise the window", "window.minimize"), ("minimize Slack", "window.minimize:Slack"), ("make this full screen", "window.fullscreen"),
            ("put chrome on the left half", "window.left:Google Chrome"), ("move this window to the right", "window.right"),
            ("move this window to the other screen", "window.next_display"), ("close this window", "window.close"), ("close this tab", "tab.close"),
            ("open a new tab", "tab.new"), ("reopen the closed tab", "tab.reopen"), ("go back", "nav.back"), ("refresh the page", "nav.reload"),
            ("show desktop", "system.show_desktop"), ("lock my screen", "system.lock"), ("turn off wifi", "system.wifi_off"), ("turn off Wi-Fi", "system.wifi_off"),
            ("turn on bluetooth", "system.bluetooth_on"), ("turn on dark mode", "system.dark_on"), ("take a screenshot", "screenshot.full"),
            ("take a screenshot of this window", "screenshot.window"), ("empty the trash", "system.empty_trash"), ("restart the mac", "system.restart"),
            ("force quit chrome", "app.force_quit:Google Chrome"), ("quit all apps", "app.quit_all"), ("hide slack", "app.hide:slack"),
            ("what apps are open", "system.mission_control"), ("list the open apps", "info.apps"), ("how much storage is left", "info.storage"), ("how much ram is free", "info.memory"),
            ("what is my ip address", "info.ip"), ("press enter", "key.press:return"), ("press command shift t", "key.press:cmd+shift+t"),
            ("type hello world", "type.text:hello world"), ("Type Hello, World!", "type.text:Hello, World!"), ("click the send button", "ui.click:send"),
            ("click that button over there", "ui.click_pointer"), ("press the save button", "ui.click:save"), ("point to the search field", "ui.point:search"),
            ("point Android Studio to me", "ui.point:Android Studio"), ("point out Android Studio for me", "ui.point:Android Studio"), ("click on save as", "ui.click:save as"),
            ("rename this file to Final Draft", "file.rename:Final Draft"), ("turn on skydive mode", "agent.on"), ("assistant mode", "agent.on"), ("exit assistant mode", "agent.off"), ("turn on live control", "control.on"),
            ("start a new conversation", "agent.reset"), ("clear the marks", "mark.clear"), ("remove your drawings from the screen", "mark.clear"),
            ("use Claude Code", "agent.use:Claude Code"), ("switch the assistant to open code", "agent.use:open code"), ("use antigravity instead", "agent.use:antigravity"),
            ("switch to chrome", "Open 'Google Chrome'"), ("switch to figma", "Open 'figma'"), ("go to whatsapp", "Open 'WhatsApp'"),
            ("open my downloads folder", "Open folder 'downloads'"), ("open downloads", "Open folder 'downloads'"),
            ("open the dwnloads folder", "Open folder 'downloads'"), ("open folder music", "Open folder 'music'"), ("open the pictures folder for me", "Open folder 'pictures'"),
            ("open up the documents directory for me", "Open folder 'documents'"), ("stop the music", "Media: pause"),
            ("search for cats on youtube", "Search YouTube for 'cats'"), ("search amazon for headphones", "Search amazon for 'headphones'"),
        ] { assert_eq!(op(raw), expected, "{raw}"); }
    }

    #[test]
    fn pages_tabs_and_typing_need_no_model() {
        let command = |raw: &str| match parse(raw) {
            Some(A::Desktop { command }) => format!("{} {}{}", command.op, command.value, command.target),
            None => "none".into(),
            other => format!("{other:?}"),
        };
        for (raw, expected) in [
            ("can you outline all the videos that you can see", "mark.outline 0videos"), ("can you outline only the videos that are currently in my screen", "mark.outline 0videos"),
            ("just number the videos which I can see", "mark.number 0videos"), ("number the search results", "mark.number 0search results"), ("number every video", "mark.number 0video"),
            ("can just number than 123 that", "mark.number 0"), ("number them", "mark.number 0"), ("put numbers on the videos", "mark.number 0videos"),
            ("open the fifth video", "entry.open 5video"), ("play the 2nd video that I can see", "entry.open 2video"), ("open the last search result", "entry.open -1search result"),
            ("play video number 4", "entry.open 4video"), ("click on the first result", "entry.open 1result"), ("tap the third result", "entry.open 3result"),
            ("type here", "type.start 0"), ("can you type here this", "type.start 0"), ("start typing", "type.start 0"), ("type a long message", "type.start 0"), ("continue typing here", "type.start 0"),
            ("type whatever I say", "type.start 0"), ("Type here: Dear Sam, thanks", "type.start 0Dear Sam, thanks"), ("continue typing here whatever the plan is", "type.start 0whatever the plan is"),
            ("type here is the plan", "type.text 0here is the plan"), ("type that currently this application has edges", "type.text 0currently this application has edges"),
            ("type that is fine", "type.text 0that is fine"), ("type this is great", "type.text 0this is great"), ("type hello world", "type.text 0hello world"),
            ("close the Gmail tab", "tab.close_named 0Gmail"), ("close the new tab and the HTTPS tabs", "tab.close_named 0new tab|HTTPS"),
            ("close all the other tabs", "tab.close_others 0"), ("close other tabs", "tab.close_others 0"), ("close the rest of the tabs", "tab.close_others 0"), ("close every other tab", "tab.close_others 0"),
            ("close all tabs except this one", "tab.close_others 0"), ("close everything except the current tab", "tab.close_others 0"), ("close all the tabs except Gmail and the GitHub tab", "tab.close_others 0Gmail|GitHub"), ("close the tabs Gmail and GitHub", "tab.close_named 0Gmail|GitHub"), ("close this tab", "tab.close 0"),
            ("how many tabs are open", "info.tabs 0"), ("list my tabs", "info.tabs 0"), ("show me which all applications are running background", "system.mission_control 0"), ("which apps are open", "system.mission_control 0"),
            ("can you move the window to the centre of my screen", "window.center 0"), ("put this window in the middle", "window.center 0"), ("move the window to the top right corner", "window.top_right 0"),
            ("move this window to the top", "window.top 0"), ("take a screenshot of this", "screenshot.window 0"), ("take a screenshot", "screenshot.full 0"), ("take a screenshot of my screen", "screenshot.full 0"),
            ("undo the pasting", "edit.undo 0"), ("can you clear the screen", "mark.clear 0"), ("remove the numbers", "mark.clear 0numbers"), ("clear the outlines from the screen", "mark.clear 0pointers"), ("remove the drawings", "mark.clear 0"),
            ("close the Research and Development tab", "tab.close_named 0Research and Development"),
            ("close this setting page", "ui.close 0setting page"), ("close the settings page", "ui.close 0settings page"), ("close the dropdown", "ui.close 0dropdown"), ("close this", "ui.close 0"), ("dismiss the dialog box", "ui.close 0dialog box"),
            ("close this window", "window.close 0"), ("close Safari", "none"), ("pause listening", "agent.pause 0"),
            ("go into insights", "ui.click 0insights"), ("going to about", "ui.click 0about"), ("going to lunch", "none"), ("can you click can you click on the take note", "ui.click 0take note"),
        ] { assert_eq!(command(raw), expected, "{raw}"); }
        for raw in ["close all other tabs", "close all tabs", "close the first tab", "close the other tab", "outline the plan for the essay", "number the pages in the document", "mark the first video", "write here"] {
            assert!(!matches!(parse(raw), Some(A::Desktop { command }) if ["tab.close_named", "mark.outline", "mark.number", "type.start"].contains(&command.op.as_str())), "{raw}");
        }
    }

    #[test]
    fn drags_screenshots_and_running_apps_need_no_model() {
        let command = |raw: &str| match parse(raw) {
            Some(A::Desktop { command }) => format!("{} {}{}@{}", command.op, command.value, command.target, command.place),
            other => format!("{other:?}"),
        };
        for (raw, expected) in [
            ("drag this window to the right", "window.drag 0@right"), ("Drag the window to the top left corner.", "window.drag 0@top left"), ("drag chrome a little to the left", "window.drag 1Google Chrome@left"),
            ("hold this window and move it to the bottom right", "window.drag 0@bottom right"), ("grab the window and drag it down a bit", "window.drag 1@bottom"), ("move this window a little to the right", "window.drag 1@right"),
            ("just drag It and try to place it at the bottom left", "window.drag 0@bottom left"), ("drag WhatsApp and move it to your right", "window.drag 0WhatsApp@right"), ("drag WhatsApp Move It to right", "window.drag 0WhatsApp@right"),
            ("place WhatsApp in the bottom left", "window.bottom_left 0WhatsApp@"), ("place this window on the right hand side", "window.right 0@"),
            ("move this window around", "window.drag 0@around"), ("drag this window here", "window.drag 0@here"), ("drag it to the other screen", "window.drag 0@next"), ("move this window to the right", "window.right 0@"),
            ("drag the first card to the Done column", "ui.drag 0first card@Done column"), ("drag the slider to the right", "ui.drag 0slider@right"),
            ("take a screenshot", "screenshot.full 0@"), ("take a screenshot and copy it", "screenshot.full 0@"), ("take a screenshot to my clipboard", "screenshot.full 0@"), ("copy a screenshot of this window", "screenshot.window 0@"),
            ("take a screenshot and save it to the desktop", "screenshot.full 1@"), ("save a screenshot", "screenshot.full 1@"), ("take a screenshot of this window and save it", "screenshot.window 1@"), ("paste the screenshot", "edit.paste 0@"),
            ("show me all the apps running in the background", "system.mission_control 0@"), ("how many apps are open", "system.mission_control 0@"), ("which applications are running", "system.mission_control 0@"), ("show the running apps", "system.mission_control 0@"),
            ("let me see all the applications which are running", "system.mission_control 0@"), ("open mission control", "system.mission_control 0@"), ("close mission control", "key.press 0escape@"), ("list the running apps", "info.apps 0@"),
        ] { assert_eq!(command(raw), expected, "{raw}"); }
        for raw in ["move the meeting around", "take a note and save it", "drag race"] {
            assert!(!matches!(parse(raw), Some(A::Desktop { command }) if ["window.drag", "ui.drag"].contains(&command.op.as_str()) || command.op.starts_with("screenshot")), "{raw}");
        }
    }

    #[test]
    fn links_and_numbers_need_no_model() {
        let command = |raw: &str| match parse(raw) {
            Some(A::Desktop { command }) => format!("{} {}{}@{}", command.op, command.value, command.target, command.place),
            other => format!("{other:?}"),
        };
        for (raw, expected) in [
            ("click on the Hugging Face link", "link.open 0Hugging Face@"), ("open that link in my Brave Browser", "link.open 0@Brave Browser"), ("open the link", "link.open 0@"),
            ("open this link", "link.open 0this@"), ("Open the GitHub link in Chrome.", "link.open 0GitHub@Chrome"), ("open the link in that message", "link.open 0@"),
            ("open the link in the message in Safari", "link.open 0@Safari"), ("click the second link", "link.open 2@"), ("open link number 3", "link.open 3@"), ("open the last link", "link.open -1@"),
            ("show numbers", "mark.controls 0@"), ("show me the numbers", "mark.controls 0@"), ("number everything on the screen", "mark.controls 0@"), ("put numbers on all the buttons", "mark.controls 0button@"),
            ("number the links", "mark.controls 0link@"), ("number the videos", "mark.number 0videos@"), ("hide the numbers", "mark.clear 0numbers@"),
            ("click 2", "entry.open 2@"), ("click number twelve", "entry.open 12@"), ("number 7", "entry.open 7@"), ("click to", "entry.open 2@"), ("choose 14", "entry.open 14@"),
        ] { assert_eq!(command(raw), expected, "{raw}"); }
        for raw in ["open a link in a new tab", "open the link settings", "open the folder with the link", "number the pages in the document", "press 2", "click to continue", "show the phone numbers", "linkedin", "open linkedin"] {
            assert!(!matches!(parse(raw), Some(A::Desktop { command }) if ["link.open", "mark.controls", "entry.open"].contains(&command.op.as_str())), "{raw}: {:?}", parse(raw));
        }
    }

    #[test]
    fn places_in_a_video_are_not_songs() {
        for (raw, wanted) in [
            ("go to the middle", "share@ 500"), ("go to the middle of the video", "share@video 500"), ("play the video from half point", "share@video 500"),
            ("play this video from the middle", "share@video 500"), ("I want you to play this video from the middle", "share@video 500"), ("skip to the middle", "share@ 500"),
            ("jump to 80 percent", "share@ 800"), ("move the timeline to the middle", "share@video 500"), ("drag the timeline to 20 minutes", "@video 1200"),
            ("go to 20 minutes", "@ 1200"), ("jump to 1 hour 5 minutes", "@ 3900"), ("go to 12:30 in the video", "@video 750"), ("play from 5 minutes", "@ 300"),
            ("go to minute 20", "@ 1200"), ("go to the 20 minute mark", "@ 1200"), ("start the video at 2 minutes and 30 seconds", "@video 150"), ("skip to the end of the video", "share@video 1000"),
        ] {
            let Some(A::Desktop { command }) = parse(raw) else { panic!("{raw}") };
            assert_eq!((command.op.as_str(), format!("{}@{} {}", command.target, command.place, command.value).as_str()), ("media.jump", wanted), "{raw}");
        }
        for (raw, wanted) in [("skip 20 minutes", 1200), ("skip 1 hour and 20 minutes", 4800), ("go back 2 minutes", -120), ("skip ahead 90 seconds", 90)] {
            let Some(A::Desktop { command }) = parse(raw) else { panic!("{raw}") };
            assert_eq!((command.op.as_str(), command.value), ("media.seek", wanted), "{raw}");
        }
        for raw in ["go to the end", "go to the start", "play the middle", "set it to 5:30", "go to the second tab", "move this window to the center", "play halfway to heaven by the band", "go to school", "put this window in the middle", "start at the beginning"] {
            assert!(!matches!(parse(raw), Some(A::Desktop { command }) if command.op == "media.jump"), "{raw}");
        }
        for (raw, wanted) in [("scroll in the thread", "scroll.down either@thread"), ("scroll only in the threats", "scroll.down either@threads"), ("scroll down only in the threads", "scroll.down @threads"), ("just scroll in the threads", "scroll.down either@threads")] {
            let Some(A::Desktop { command }) = parse(raw) else { panic!("{raw}") };
            assert_eq!(format!("{} {}@{}", command.op, command.target, command.place), wanted, "{raw}");
        }
    }

    #[test]
    fn everyday_browser_words_need_no_model() {
        let said = |text: &str| match parse(text) {
            Some(A::Desktop { command: c }) => format!("{} {}@{}", c.op, c.target, c.place),
            Some(A::App { command: c }) => format!("{} {}", c.op, c.target),
            Some(A::OpenUrl { url }) => url,
            _ => "none".into(),
        };
        for (text, wanted) in [
            ("click on not now", "ui.click not now@"), ("press not now", "ui.click not now@"), ("click on save now", "ui.click save@"), ("go to the first tab", "key.press cmd+1@"),
            ("third tab", "key.press cmd+3@"), ("go to tab three", "key.press cmd+3@"), ("go to YouTube tab", "tabs.find YouTube"), ("YouTube tab", "tabs.find YouTube"),
            ("go to the tab called pricing", "tabs.find pricing"), ("new tab", "tab.new @"), ("open a new tab", "tab.new @"), ("next tab", "tab.next @"), ("close the tab", "tab.close @"),
            ("click on the link Google one", "link.open Google@"), ("open the link called pricing", "link.open pricing@"), ("open link four", "link.open @"),
            ("scroll in the threads section", "scroll.down either@threads"), ("scroll up in the threats section of T3 code", "scroll.up @threads"), ("scroll in the left side bar", "scroll.down either@left"),
            ("search here for running shoes", "type.text running shoes@search"), ("I want to go to YouTube studio", "https://studio.youtube.com"), ("I want you to click on Save", "ui.click Save@"), ("press play", "media.play @"),
        ] { assert_eq!(said(text), wanted, "{text}"); }
        let named = |spoken: &str, labels: &[&str]| match_screen_controls(spoken.into(), String::new(), labels.iter().map(|l| ScreenControl { label: l.to_string(), role: "AXButton".into() }).collect());
        assert_eq!(named("nudes", &["Home", "Notes", "Settings"]), [1]);
        assert_eq!(named("not now", &["Now playing", "Not now", "Turn on"]), [1]);
        assert_eq!(named("update now", &["Update", "Later"]), [0]);
        assert!(named("nudes", &["Home", "News"]).is_empty());
    }

    #[test]
    fn files_in_a_list_are_selected() {
        let said = |text: &str| match parse(text) { Some(A::Desktop { command }) => format!("{} {} {}@{}", command.op, command.target, command.value, command.place), other => format!("{other:?}") };
        for (text, wanted) in [
            ("select the fourth and the fifth image", "list.select #4|#5 0@image"), ("Select the first, second and third pictures.", "list.select #1|#2|#3 0@image"),
            ("select pati.jpg and logo-b.png", "list.select pati.jpg|logo-b.png 0@"), ("I want you to select party.JPG", "list.select party.JPG 0@"),
            ("yeah here I want to select the party.JPG", "list.select party.JPG 0@"), ("select the first three files", "list.select #1|#2|#3 0@file"),
            ("select the last two photos", "list.select #-1|#-2 0@image"), ("select all the images", "list.select all 0@image"), ("also select notes.pdf", "list.select notes.pdf 1@"),
            ("deselect the second file", "list.select #2 2@file"), ("select the file named budget and the file named plan", "list.select budget|plan 0@"),
            ("select the fourth image from the list", "list.select #4 0@image"), ("select logo dot png", "list.select logo.png 0@"),
            ("scroll down in the right hand side", "scroll.down  3@right"), ("scroll the right side", "scroll.down either 3@right"), ("scroll the sidebar up a little", "scroll.up  1@sidebar"),
            ("scroll down here", "scroll.down  3@pointer"), ("scroll inside the Spotlight", "scroll.down  3@Spotlight"), ("open spotlight", "system.spotlight  0@"),
            ("move the cursor to the dock", "ui.point dock 0@"), ("open a new chat", "ui.click new chat 0@"), ("drag the window to the right hand side", "window.drag  0@right"),
        ] { assert_eq!(said(text), wanted, "{text}"); }
        for text in ["select all", "select Continue", "select the second video", "choose the blue one", "select number 3", "select a good name for my dog", "pick up the kids", "scroll right"] {
            assert!(!said(text).starts_with("list.select"), "{text}: {}", said(text));
        }
    }

    #[test]
    fn scrolling_players_and_chats_need_no_model() {
        let command = |raw: &str| match parse(raw) {
            Some(A::Desktop { command }) => format!("{} {}{}{}", command.op, command.value, command.target, if command.place.is_empty() { String::new() } else { format!("@{}", command.place) }),
            other => format!("{other:?}"),
        };
        for (raw, expected) in [
            ("scroll", "scroll.down 3"), ("scroll a little bit", "scroll.down 1"), ("scroll down a bit", "scroll.down 1"), ("scroll a bit down", "scroll.down 1"),
            ("scroll up a little bit", "scroll.up 1"), ("scroll down a lot", "scroll.down 8"), ("scroll down more", "scroll.down 3"), ("scroll more", "scroll.again 3"),
            ("keep scrolling", "scroll.start 2"), ("keep scrolling up", "scroll.start 2up"), ("start scrolling", "scroll.start 2"), ("scroll slowly", "scroll.start 1"),
            ("scroll down slowly", "scroll.start 1down"), ("slowly scroll up", "scroll.start 1up"), ("keep scrolling down fast", "scroll.start 3down"), ("scroll faster", "scroll.start 3"),
            ("scroll until I say stop", "scroll.start 2"), ("scroll down until I tell you to stop", "scroll.start 2down"), ("autoscroll", "scroll.start 2"), ("auto scroll the page", "scroll.start 2"),
            ("keep scrolling slowly in Brave", "scroll.start 1@Brave Browser"), ("stop scrolling", "scroll.stop 0"), ("scroll fast", "scroll.down 8"),
            ("undo that", "edit.undo 0"), ("undo what you just did", "edit.undo 0"), ("put it back the way it was", "edit.undo 0"), ("scroll a little more", "scroll.again 1"), ("scroll down 3 times", "scroll.down 9"),
            ("skip 10 seconds", "media.seek 10"), ("skip ten seconds", "media.seek 10"), ("go back 10 seconds", "media.seek -10"), ("rewind 30 seconds", "media.seek -30"),
            ("skip ahead 1 minute in the video", "media.seek 60"), ("skip forward 10 seconds on youtube", "media.seek 10"), ("rewind", "media.seek -10"),
            ("pause the video", "media.pause 0"), ("play the video", "media.play 0"), ("skip the ad", "media.skip_ad 0"), ("next video", "media.next 0"),
            ("play at 1.5x speed", "media.speed 150"), ("play the video at 2x", "media.speed 200"), ("normal speed", "media.speed 100"),
            ("set the speed to 1.25", "media.speed 125"), ("full screen the video", "media.fullscreen 0"), ("turn off captions", "media.captions -1"),
            ("open Sam's chat in WhatsApp", "chat.open 0Sam@whatsapp"), ("open the chat with Sam on whatsapp", "chat.open 0Sam@whatsapp"),
            ("open whatsapp and open Sam Lee's chat", "chat.open 0Sam Lee@whatsapp"), ("open whatsapp and open the chat of Sam", "chat.open 0Sam@whatsapp"),
            ("open whatsapp and search for Sam", "chat.search 0Sam@whatsapp"), ("search for Sam in whatsapp", "chat.search 0Sam@whatsapp"),
            ("open the chat with Sam", "chat.open 0Sam"),
            ("play the message", "chat.play 0@whatsapp"), ("play the message that was sent by that particular person", "chat.play 0@whatsapp"),
            ("play the message from Sam", "chat.play 0Sam@whatsapp"), ("play Sam's voice message", "chat.play 0Sam@whatsapp"), ("play the voice note Sam sent me", "chat.play 0Sam@whatsapp"),
            ("can you play the last audio message please", "chat.play 0@whatsapp"), ("listen to the voice message in WhatsApp", "chat.play 0@whatsapp"), ("play the audio", "chat.play 0@whatsapp"),
            ("play the message he sent", "chat.play 0@whatsapp"), ("play the first voice message", "chat.play 100@whatsapp"), ("play the second last voice note", "chat.play 1@whatsapp"),
            ("play the voice message I sent", "chat.play 0#me@whatsapp"), ("play my last voice message", "chat.play 0#me@whatsapp"), ("play voice message", "chat.play 0@whatsapp"),
            ("pause the voice message", "chat.pause 0"), ("resume the voice note", "chat.pause 0resume"),
        ] { assert_eq!(command(raw), expected, "{raw}"); }
        for (raw, who) in [("put on the thing Asha said in the voice message", ""), ("could we hear the voice clip from Asha", "Asha"), ("start Uncle Joe's voice memo", "Uncle Joe"), ("let me hear what they said in that recording", "")] {
            let Some(A::Desktop { command }) = spoken_message(raw) else { panic!("{raw}") };
            assert_eq!((command.op.as_str(), command.target.as_str()), ("chat.play", who), "{raw}");
        }
        for raw in ["send a voice message", "record an audio message to Asha", "play some jazz", "stop the voice message", "play the song Voices"] { assert!(spoken_message(raw).is_none(), "{raw}"); }
        for raw in ["play Message in a Bottle", "play message in a bottle by the police", "play the message by Grandmaster Flash", "play the song the message", "play the message on spotify", "play audio", "stop the music",
            "open whatsapp", "open a new chat in whatsapp", "play the next song", "next", "skip", "skip this song", "play 10 seconds to midnight",
            "play video games", "go 10 minutes", "open whatsapp and spotify", "open chat gpt", "search for messages in downloads"] {
            assert!(!matches!(parse(raw), Some(A::Desktop { command }) if command.op.starts_with("media.") || command.op.starts_with("chat.")), "{raw}");
        }
    }

    #[test]
    fn files_on_screen_and_the_cursor_need_no_model() {
        let command = |raw: &str| match parse(raw) {
            Some(A::Desktop { command }) => format!("{} {}@{} {}", command.op, command.target, command.place, command.value),
            other => format!("{other:?}"),
        };
        for (raw, expected) in [
            ("open the first image that you can see", "list.open #1@image 0"), ("open the first image from the images that I can currently see", "list.open #1@image 0"),
            ("open the first image in the images section", "list.open #1@images@image 0"), ("open the only file under movies", "list.open only@movies@ 0"),
            ("can you highlight the only file that is under the movie stack", "list.select only@movie@ 0"), ("open the video under the movies tag", "list.open only@movies@video 0"),
            ("find the file under the movies tag", "list.select only@movies@ 0"), ("double click the first image", "list.open #1@image 0"),
            ("open image number 3", "list.open #3@image 0"), ("open the second image", "list.open #2@image 0"), ("open the third pdf", "list.open #3@pdf 0"),
            ("select the first image under images", "list.select #1@images@image 0"), ("open the jpg", "list.open only@jpg 0"), ("open the first jpg", "list.open #1@jpg 0"),
            ("open the last file in the movies section", "list.open #-1@movies@ 0"), ("open the first file on my screen", "list.open #1@ 0"),
            ("move the cursor to the top right", "cursor.move top right@ 0"), ("move the cursor to the bottom left corner", "cursor.move bottom left@ 0"),
            ("move the cursor to the center of the screen", "cursor.move center@ 0"), ("move the cursor to the center of the right side", "cursor.move right@ 0"),
            ("move the cursor to the center of the top", "cursor.move top@ 0"), ("take the mouse to the bottom middle", "cursor.move bottom@ 0"),
            ("cursor to the top left of the window", "cursor.move top left@window 0"), ("move the cursor up", "cursor.move up@ 160"),
            ("move the cursor a little bit down", "cursor.move down@ 50"), ("cursor up a little", "cursor.move up@ 50"), ("move the mouse to the left", "cursor.move left@ 160"),
            ("move the cursor a lot to the right", "cursor.move right@ 420"), ("move the cursor down by 200 pixels", "cursor.move down@ 200"),
            ("a little up", "cursor.move up@again 50"), ("move a little bit to the left", "cursor.move left@again 50"),
            ("move the cursor to the save button", "ui.point save button@ 0"), ("move the cursor to the dock", "ui.point dock@ 0"),
            ("scroll the preview app", "scroll.down @Preview 3"), ("scroll the preview", "scroll.down @Preview 3"), ("scroll safari up a little", "scroll.up @Safari 1"),
        ] { assert_eq!(command(raw), expected, "{raw}"); }
        for raw in ["open the first image in downloads", "open the first one", "open the first file", "open the file", "find the file", "open the pdfs", "show the photos",
            "find photos from yesterday", "open the latest pdf in downloads", "show me the images in downloads", "open the images folder", "play the first video",
            "select the second video", "scroll the chat", "images and"] {
            assert!(!matches!(parse(raw), Some(A::Desktop { command }) if command.op.starts_with("list.") || command.op.starts_with("cursor.") || command.place == "chat"), "{raw}");
        }
        assert!(crate::local_search::search("images and").is_none());
    }

    #[test]
    fn a_named_place_is_not_part_of_the_words() {
        let command = |raw: &str| match parse(raw) {
            Some(A::Desktop { command }) => format!("{} {}{}@{}", command.op, command.value, command.target, command.place),
            other => format!("{other:?}"),
        };
        for (raw, expected) in [
            ("type in the search box Gmail", "type.text 0Gmail@search"), ("Type Gmail in the search box", "type.text 0Gmail@search"),
            ("type into the address bar example.com", "type.text 0example.com@address"), ("could you type hello there in the message box", "type.text 0hello there@message"),
            ("enter cat videos into the search bar", "type.text 0cat videos@search"), ("type hello in German", "type.text 0hello in German@"),
            ("type designs in the search box in the top left", "type.text 0designs@search top left"), ("type designs in the top-left search box", "type.text 0designs@search top left"),
            ("search for designs in the search bar at the upper right corner of the window", "type.text 1designs@search top right"),
            ("type in the search box in the top left designs", "type.text 0designs@search top left"),
            ("remove the cat from the screen", "mark.clear 0cat@"), ("remove what you draw", "mark.clear 0@"), ("erase everything you have drawn on the screen", "mark.clear 0@"),
            ("delete the drawing", "mark.clear 0@"), ("clear the screen drawings", "None"), ("clear everything from the screen", "mark.clear 0@"),
            ("scroll in the Brave Browser", "scroll.down 3@Brave Browser"), ("scroll down a little in Safari", "scroll.down 1@Safari"),
            ("scroll up on this page", "scroll.up 3@"), ("school More", "scroll.again 3@"), ("school down a bit", "scroll.down 1@"), ("scroll a little", "scroll.down 1@"),
        ] { assert_eq!(command(raw), expected, "{raw}"); }
        for raw in ["school", "school of music", "crawl the website", "put the kettle on", "remove everything", "remove the cat", "type hello in the big search box over there"] { assert!(parse(raw).is_none(), "{raw}"); }
    }

    #[test]
    fn existing_meanings_are_left_alone() {
        for raw in [
            "open settings", "open bluetooth settings", "play the next song", "go to the next song", "open the second one", "open photos", "open notes",
            "switch to 1080p", "open a new tab in Chrome", "open portfolio project in VS Code", "how many files are in downloads",
            "do not scroll down", "what is love", "press on with the plan", "delete everything", "delete all files", "delete my files in downloads",
            "open the latest pdf in downloads", "open the oldest pdf", "find files from today in downloads", "open youtube in safari", "wifi status",
            "open the photos app", "open apple photos", "open maps open the photos app", "open the sixth file", "open the selected file",
            "open the earliest file in music", "open the most recently saved pdf in downloads", "open portfolio in Finder", "open photos and volume up",
            "open the downloads folder and mute", "create folder archive and open documents folder", "open vscode and create a file called notes",
            "type", "copy the resume to desktop", "save the whales", "hide and seek world champion",
        ] { assert_eq!(op(raw), "none", "{raw}"); }
    }

    #[test]
    fn files_are_found_by_name_place_and_date() {
        let t = file("open the resume file in downloads");
        assert_eq!((t.request.query.as_str(), t.request.scopes.clone(), t.operation), ("resume", vec!["downloads".to_string()], FileOperation::Open));
        let t = file("open today's file in downloads");
        assert_eq!((t.request.query.as_str(), t.request.date.clone(), t.request.scopes.len()), ("", SearchDate::Today, 1));
        let t = file("open the pdf i downloaded today");
        assert_eq!((t.request.kind.clone(), t.request.date.clone(), t.request.added, t.request.query.as_str()), (SearchKind::Pdf, SearchDate::Today, true, ""));
        let t = file("open the report from last week");
        assert_eq!((t.request.query.as_str(), t.request.date.clone()), ("report", SearchDate::LastWeek));
        assert_eq!(file("open report.pdf").request.query, "report.pdf");
        let t = file("open file named project plan in the college folder");
        assert_eq!((t.request.query.as_str(), t.request.scopes.clone()), ("project plan", vec!["college".to_string()]));
        let t = file("open the most recent screenshot");
        assert!(t.newest && t.request.query == "Screenshot" && t.request.kind == SearchKind::Image);
        assert_eq!(file("open the folder jarvis code").request.kind, SearchKind::Folder);
        assert_eq!(file("open the invoice from monday").request.date, SearchDate::Weekday { day: 2 });
        assert_eq!(file("show the resume in finder").operation, FileOperation::Reveal);
        let t = file("move the resume to desktop");
        assert_eq!((t.operation, t.destination.as_str(), t.request.query.as_str()), (FileOperation::Move, "desktop", "resume"));
        let t = file("delete the resume file");
        assert_eq!((t.operation, t.request.query.as_str()), (FileOperation::Trash, "resume"));
        assert!(file("delete this file").selection);
        assert!(!file("move the file named '@selection' to downloads").selection);
        let t = file("move file named \"last.pdf\" to desktop");
        assert_eq!((t.request.query.as_str(), t.newest), ("last.pdf", false));
        assert!(matches!(parse("open pdfs in downloads"), Some(A::SearchFiles { .. })));
        for raw in ["open /System/Library/file", "open ~/.ssh/config file", "delete the file /etc/passwd", "move ../notes.txt to desktop"] {
            assert!(parse(raw).is_none() && !asks_first(raw), "{raw}");
        }
    }

    #[test]
    fn arithmetic_is_exact_and_bounded() {
        for (raw, expected) in [("25 times 4", "100"), ("15 percent of 200", "30"), ("1,200 plus 300", "1500"), ("10 divided by 4", "2.5"),
            ("(2 + 3) * 4", "20"), ("5 squared", "25"), ("0.1 + 0.2", "0.3"), ("7 minus 10", "-3")] {
            assert_eq!(calculate(raw).as_deref(), Some(expected), "{raw}");
        }
        for raw in ["10 divided by 0", "hello", "2026", "iphone 15 plus", "12 13", "5 +"] { assert_eq!(calculate(raw), None, "{raw}"); }
        assert_eq!(calculate(&"(".repeat(500)), None);
    }

    #[test]
    fn timers_read_common_lengths() {
        for (raw, seconds) in [("set a timer for 10 minutes", 600), ("set a 5 minute timer", 300), ("start a timer for 1 hour and 30 minutes", 5400), ("set a timer for thirty seconds", 30), ("set a timer for twenty five minutes", 1500), ("set a six minute timer", 360),
            ("start a timer for a minute and a half", 90), ("set a timer for two and a half minutes", 150), ("set a timer for half an hour", 1800), ("thirty seconds on the timer", 30)] {
            assert!(matches!(parse(raw), Some(A::Desktop { command }) if command.op == "timer.set" && command.value == seconds), "{raw}");
        }
        assert_eq!(parse("set a timer for 0 minutes"), None);
        let pair = plan("put safari on the left and notes on the right").unwrap();
        assert!(matches!(&pair[..], [A::Desktop { command: a }, A::Desktop { command: b }] if a.op == "window.left" && a.target == "Safari" && b.op == "window.right" && b.target == "Notes"), "{pair:?}");
    }

    #[test]
    fn chains_run_only_when_every_step_is_certain() {
        let steps = plan("copy that and switch to notes and paste").unwrap();
        assert_eq!(steps.iter().map(|a| a.description()).collect::<Vec<_>>(), ["Mac: edit.copy", "Open 'Notes'", "Mac: edit.paste"]);
        let typed = plan("type salt and pepper and press enter").unwrap();
        assert_eq!(typed[0].description(), "Mac: type.text 'salt and pepper'");
        assert_eq!(typed.len(), 2);
        assert!(plan("copy that and tell me about whales").is_none());
        assert!(plan("open spotify and open safari").is_none(), "older plans keep their route");
        assert!(plan("don't close this window").is_none());
        for raw in ["search for copy and paste", "find files named copy and paste", "type 2 diabetes", "can you go to sleep"] {
            assert!(!plan(raw).unwrap_or_default().iter().any(|a| matches!(a, A::Desktop { .. })), "{raw}");
        }
    }

    #[test]
    fn screen_controls_never_guess_between_equals() {
        let c = |label: &str, role: &str| ScreenControl { label: label.into(), role: role.into() };
        let controls = vec![c("Send later", "AXButton"), c("Send", "AXButton"), c("Send", "AXStaticText"), c("Cancel", "AXButton"), c("Cancel", "AXButton")];
        assert_eq!(match_screen_controls("send".into(), "button".into(), controls.clone()), [1]);
        assert_eq!(match_screen_controls("cancel".into(), "".into(), controls.clone()), [3, 4]);
        assert!(match_screen_controls("archive".into(), "button".into(), controls).is_empty());
    }

    #[test]
    fn risky_labels_ask_first() {
        for label in ["Send", "Clear search history", "Clear all data", "Delete Account", "Pay now", "Don’t Save", "删除", "Sign in", "हटाएं", "Löschen", "Quit", "Shut Down", "Restart"] { assert!(is_risky_control(label.into()), "{label}"); }
        for label in ["Cancel", "Search", "Next", "Settings", "Close", "Resend later?", "Clear thread search", "Clear text", "Clear"] { assert!(!is_risky_control(label.into()), "{label}"); }
    }

    #[test]
    fn a_name_alone_never_picks_the_button_that_stops_it() {
        let controls = |list: &[&str]| list.iter().map(|label| ScreenControl { label: label.to_string(), role: "AXButton".into() }).collect::<Vec<_>>();
        let row = controls(&["Stop subagent Harbor: tidy the tests", "Harbor: tidy the tests 4m", "Stop subagent Harbor: tidy the tests"]);
        assert_eq!(match_screen_controls("harbor".into(), "".into(), row.clone()), vec![1]);
        assert_eq!(match_screen_controls("stop subagent harbor".into(), "".into(), row), vec![0, 2]);
        assert!(match_screen_controls("harbor subagent".into(), "".into(), controls(&["Stop subagent Harbor"])).is_empty());
        assert!(match_screen_controls("my subscription".into(), "button".into(), controls(&["Cancel my subscription"])).is_empty());
        assert_eq!(match_screen_controls("cancel".into(), "".into(), controls(&["Cancel subscription"])), vec![0]);
        assert_eq!(match_screen_controls("close".into(), "".into(), controls(&["Close"])), vec![0]);
    }

    #[test]
    fn the_search_bar_is_found_by_what_it_does() {
        let controls = |list: &[(&str, &str)]| list.iter().map(|(label, role)| ScreenControl { label: label.to_string(), role: role.to_string() }).collect::<Vec<_>>();
        let threads = controls(&[("Clear thread search", "AXButton"), ("Search threads", "AXComboBox"), ("Ask anything", "AXTextArea")]);
        assert_eq!(match_screen_controls("search bar".into(), "".into(), threads.clone()), vec![1]);
        assert_eq!(match_screen_controls("search".into(), "box".into(), threads), vec![1]);
        let mail = controls(&[("Address and search bar", "AXTextField"), ("Search mail", "AXTextField")]);
        assert_eq!(match_screen_controls("search bar".into(), "".into(), mail), vec![1]);
        let page = controls(&[("Address and search bar", "AXTextField"), ("Search", "AXButton")]);
        assert_eq!(match_screen_controls("search bar".into(), "".into(), page), vec![0]);
    }
}

#[cfg(test)]
mod display_level_tests {
    use super::*;
    use crate::command_policy::prepare_command_plan;

    fn plan(raw: &str) -> Option<Vec<A>> { prepare_command_plan(raw.into()).actions }

    #[test]
    fn brightness_and_contrast_need_no_assistant() {
        use DisplayAction as D;
        for (raw, expected) in [
            ("increase the brightness", D::IncreaseBrightness { by: 10 }), ("Can you increase the brightness?", D::IncreaseBrightness { by: 10 }),
            ("raise the screen brightness a little", D::IncreaseBrightness { by: 5 }), ("turn the brightness up", D::IncreaseBrightness { by: 10 }),
            ("turn up the brightness by twenty percent", D::IncreaseBrightness { by: 20 }), ("make the screen a bit brighter", D::IncreaseBrightness { by: 5 }),
            ("brighten my display", D::IncreaseBrightness { by: 10 }), ("brightness up", D::IncreaseBrightness { by: 10 }),
            ("increase the brightness of the screen", D::IncreaseBrightness { by: 10 }), ("bring the brightness down a lot", D::DecreaseBrightness { by: 25 }),
            ("lower the brightness to 30", D::SetBrightness { percent: 30 }), ("reduce brightness", D::DecreaseBrightness { by: 10 }),
            ("dim the screen", D::DecreaseBrightness { by: 10 }), ("make my monitor darker", D::DecreaseBrightness { by: 10 }),
            ("set the brightness to maximum", D::SetBrightness { percent: 100 }), ("full brightness", D::SetBrightness { percent: 100 }),
            ("brightness to the minimum", D::SetBrightness { percent: 10 }), ("increase the contrast by 5", D::IncreaseContrast { by: 5 }),
            ("turn the contrast down", D::DecreaseContrast { by: 10 }),
        ] { assert_eq!(plan(raw), Some(vec![A::DisplayControl { action: expected }]), "{raw}"); }
        for raw in ["don't increase the brightness", "increase the brightness of the photo", "make the logo brighter in the picture I have open"] {
            assert!(!matches!(crate::desktop::parse(raw), Some(A::DisplayControl { .. })), "{raw}");
        }
    }

    #[test]
    fn a_long_text_is_not_a_question_about_the_screen() {
        for raw in ["what is the brightness", "show me the current brightness level", "what's the screen brightness right now?", "how bright is my screen"] {
            assert!(matches!(plan(raw).as_deref(), Some([A::SystemInfo { info: crate::SystemInfoAction::DisplayBrightness }])), "{raw}");
        }
        for word in ["brightness", "contrast", "volume", "current time", "download folder", "screenshot", "next song"] {
            let raw = format!("Write a text for the team telling them what we have now and that the settings page should show the current {word} because people tell us that they never find it when they look at the list of options in there");
            assert!(plan(&raw).is_none_or(|actions| matches!(&actions[..], [A::AiQuery { .. }])), "{word}");
        }
    }

    #[test]
    fn shopping_and_travel_are_not_files() {
        for raw in ["could you find me a laptop under 50,000", "find me a train from Pune to Goa", "find cheap headphones", "find a phone below 20000"] {
            assert!(!matches!(plan(raw).as_deref(), Some([A::SearchFiles { .. }])), "{raw}");
        }
        for raw in ["find invoices", "find my tax pdf", "find files under 10 mb"] {
            assert!(matches!(plan(raw).as_deref(), Some([A::SearchFiles { .. }])), "{raw}");
        }
        for (raw, engine, query) in [("find me funny cat videos in YouTube", "YouTube", "funny cat videos"), ("show me running shoes on amazon", "Amazon", "running shoes")] {
            assert_eq!(plan(raw), Some(vec![A::SearchWeb { engine: engine.into(), query: query.into() }]), "{raw}");
        }
        assert_eq!(plan("slow little down"), plan("scroll down a little"));
    }
}
