//! Direct app requests. Times are Unix seconds, with exclusive range ends.
use crate::text_policy::{captures, clean_search, has, replace};
use chrono::{DateTime, Datelike, Days, Duration, Local, NaiveDate, TimeZone};

#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct AppCommand {
    pub op: String,
    pub target: String,
    pub detail: String,
    pub start: i64,
    pub end: i64,
}

fn command(op: &str, target: &str, detail: &str, start: i64, end: i64) -> Option<AppCommand> {
    Some(AppCommand {
        op: op.into(),
        target: target.into(),
        detail: detail.into(),
        start,
        end,
    })
}

pub fn parse(raw: &str) -> Option<AppCommand> {
    parse_at(raw, Local::now())
}

pub fn parse_at<T: TimeZone>(raw: &str, now_local: DateTime<T>) -> Option<AppCommand> {
    if raw.len() > 4096 || raw.trim().contains(char::is_control) {
        return None;
    }
    let literal = replace(
        r"(?i)^(?:(?:(?:hey|ok|okay) )?jarvis[, ]+|please +|(?:can|could|would) you +)+",
        raw.trim(),
        "",
    );
    if let Some(g) = captures(r"^(?:make|create|take) a note (?:saying|that says) (.+)\z", &literal) {
        let body = g[0].trim();
        if !body.chars().any(char::is_alphanumeric) {
            return None;
        }
        return command("notes.create", body, "", 0, 0);
    }
    let cleaned = clean_search(raw);
    let text = replace(r" +", &cleaned, " ");
    let text = text.as_str();
    if let Some(g) = captures(r"^remind me (.+)\z", text) {
        return reminder(&g[0], &now_local);
    }
    if let Some(g) = captures(
        r"^add (.+?) ((?:(?:on )?(?:today|tomorrow|\w+day) )?at .+?) to (?:my |the )?calendar\z",
        text,
    ) {
        let start = clock(&g[1], &now_local)?;
        if conflicting_time(&g[0]) || has(r"(?i)\binvite\b", &g[0]) {
            return None;
        }
        return command("calendar.add", &g[0], "", start, start);
    }
    if let Some(g) = captures(r"^am i free (.+)\z", text) {
        let start = clock(&g[0], &now_local)?;
        return command("calendar.free", "", "", start, start + 1);
    }
    if let Some(g) = captures(
        r"^(?:what(?:['’]s| is) on|show(?: me)?) (?:my |the )?calendar (?:for )?(today|tomorrow|this week)\z",
        text,
    ) {
        return range("calendar.list", &g[0], &now_local);
    }
    if let Some(g) = captures(
        r"^(?:what are|list|show(?: me)?) (?:my )?reminders (?:for )?(today|tomorrow)\z",
        text,
    ) {
        return range("reminders.list", &g[0], &now_local);
    }
    if has(r"(?i)^(?:show(?: me)?|list) (?:my )?overdue reminders\z", text) {
        return command("reminders.overdue", "", "", 0, now_local.timestamp());
    }
    if let Some(g) = captures(
        r"^go to line (\d{1,7}|[a-z -]+?)(?: in (?:vs code|visual studio code))?\z",
        text,
    ) {
        let n = number(&g[0])?;
        if !(1..=9_999_999).contains(&n) {
            return None;
        }
        return command("code.line", &n.to_string(), "", 0, 0);
    }
    if let Some(g) = captures(r"^draft (?:an? )?(?:e-?mail|mail) to (.+?) about (.+)\z", text) {
        if has(r"(?i)[,;<>:]|\band\b", &g[0]) || has(r"(?i)\band (?:then )?send\b", &g[1]) {
            return None;
        }
        return command("mail.draft", &g[0], &g[1], 0, 0);
    }
    for (pattern, op) in [
        (r"^show this week in (?:my )?calendar\z", "calendar.week"),
        (r"^find (?:my|the|a) note (?:about|on) (.+)\z", "notes.find"),
        (r"^open (?:my|the) note (?:called|named) (.+)\z", "notes.open"),
        (r"^(?:open|go to|show(?: me)?|bring up|switch(?: over)? to|change to|jump to|move to|click(?: on)?|select|take me to|to) (?:the |my )?(.+?) tab(?: (?:in|on|of) (?:the |my )?(brave|(?:google )?chrome|safari|browser)(?: browser)?)?\z", "tabs.find"),
        (r"^(?:the |my )?((?:[\w.'’&+-]+ ){0,2}[\w.'’&+-]+) tab(?: (?:in|on|of) (?:the |my )?(brave|(?:google )?chrome|safari|browser))?\z", "tabs.find"),
        (r"^(?:open|go to|show(?: me)?|switch to) (?:the |my )?tab (?:about|for|called|named|with|of) (?:the )?(.+)\z", "tabs.find"),
        (r"^find (?:the |my |a )?tab (?:about|for|called) (.+)\z", "tabs.find"),
        (
            r"^(?:add|save) (?:this|the current) page to (?:my |the )?(?:safari )?reading list\z",
            "safari.reading",
        ),
        (r"^(?:give me |get |show me )?directions to (.+)\z", "maps.directions"),
        (r"^find (.+) near me\z", "maps.nearby"),
        (r"^show (?:me )?(.+) on (?:the |a )?map\z", "maps.search"),
        (r"^(?:show |go to )?(?:the )?next slide\z", "slides.next"),
        (r"^(?:show |go to )?(?:the )?previous slide\z", "slides.previous"),
        (r"^start (?:the |my )?(?:presentation|slide ?show)\z", "slides.start"),
        (
            r"^(?:show(?: me)?|list) (?:the )?running (?:docker )?containers\z",
            "docker.list",
        ),
    ] {
        if let Some(g) = captures(pattern, text) {
            let target = g.first().map_or("", String::as_str);
            // "The second YouTube tab" counts the tabs that match.
            if op == "tabs.find" {
                if let Some(part) = captures(&format!(r"^(?:the |my )?({}) (?!tab\b)(.+)\z", crate::desktop::ORDINAL), target) {
                    let place = crate::desktop::place_number(&part[0]);
                    let browser = g.get(1).map_or("", String::as_str).to_lowercase();
                    let browser = ["brave", "chrome", "safari"].into_iter().find(|name| browser.contains(name)).unwrap_or("");
                    if (1..=20).contains(&place) { return command(op, &part[1], browser, place as i64, 0); }
                }
            }
            if op == "tabs.find"
                && has(
                    r"(?i)^(?:(?:the |my )?(?:next|previous|last|current|other|new|new private|new incognito|private|incognito|same|first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|\d+(?:st|nd|rd|th)?)|the|my|a|this|that|one\b.*|(?:open|close|reopen|restore|duplicate|pin|mute|reload|refresh|press|hit|move|drag|undo|copy|show|hide|start|make|add|create|what|which|how|on|in)\b.*|(?:a |an |another |the |my )?(?:new|next|previous|last|other|current)(?: .*)?|.* (?:in|on|to|the|this|a)|.*\b(?:key|settings?|and|then|every|all|each)\b.*)\z",
                    target,
                )
            {
                return None;
            }
            let browser = g.get(1).map_or("", String::as_str).to_lowercase();
            let browser = ["brave", "chrome", "safari"].into_iter().find(|name| browser.contains(name)).unwrap_or("");
            return command(op, target, browser, 0, 0);
        }
    }
    None
}

fn number(s: &str) -> Option<u32> {
    s.parse()
        .ok()
        .or_else(|| crate::system_volume::number(&s.to_ascii_lowercase()).map(|n| n as u32))
}

fn range<T: TimeZone>(op: &str, label: &str, now: &DateTime<T>) -> Option<AppCommand> {
    let label = label.to_ascii_lowercase();
    let today = now.date_naive();
    let (first, days) = match label.as_str() {
        "tomorrow" => (today.succ_opt()?, 1),
        "this week" => (
            today.checked_sub_days(Days::new(today.weekday().num_days_from_monday().into()))?,
            7,
        ),
        _ => (today, 1),
    };
    let midnight = |day: NaiveDate| {
        day.and_hms_opt(0, 0, 0)?
            .and_local_timezone(now.timezone())
            .single()
            .map(|t| t.timestamp())
    };
    command(
        op,
        "",
        &label,
        midnight(first)?,
        midnight(first.checked_add_days(Days::new(days))?)?,
    )
}

fn clock<T: TimeZone>(s: &str, now: &DateTime<T>) -> Option<i64> {
    let s = s.to_ascii_lowercase();
    let g = captures(
        r"^(?:(?:on )?([a-z]+) )?at ([0-9]{1,2}|[a-z]+)(?::([0-9]{2}))? ?(a\.?m\.?|p\.?m\.?)?(?: (?:on )?([a-z]+))?\z",
        &s,
    )?;
    if !g[0].is_empty() && !g[4].is_empty() {
        return None;
    }
    let day = format!("{}{}", g[0], g[4]);
    let hour = number(&g[1])?;
    let minute = if g[2].is_empty() { 0 } else { g[2].parse().ok()? };
    let hours = match (g[3].chars().next(), hour) {
        (Some('a'), 1..=12) => vec![hour % 12],
        (Some('p'), 1..=12) => vec![hour % 12 + 12],
        (None, 1..=6) => vec![hour + 12],
        (None, 7) if minute == 0 => vec![7, 19],
        (None, 7..=12) => vec![hour],
        (None, 0 | 13..=23) if !g[2].is_empty() => vec![hour],
        _ => return None,
    };
    let today = now.date_naive();
    let (offset, repeat) = match day.as_str() {
        "" => (0, 1),
        "today" => (0, 0),
        "tomorrow" => (1, 0),
        name => {
            let weekdays = [
                "monday",
                "tuesday",
                "wednesday",
                "thursday",
                "friday",
                "saturday",
                "sunday",
            ];
            let index = weekdays.iter().position(|&d| d == name)? as u64;
            ((index + 7 - today.weekday().num_days_from_monday() as u64) % 7, 7)
        }
    };
    for delta in [offset, offset + repeat] {
        let date = today.checked_add_days(Days::new(delta))?;
        for &h in &hours {
            let at = date
                .and_hms_opt(h, minute, 0)?
                .and_local_timezone(now.timezone())
                .single()?;
            if at > *now {
                return Some(at.timestamp());
            }
        }
    }
    None
}

fn conflicting_time(s: &str) -> bool {
    has(r"(?i)\b(?:next|every|last|or|around|before|after|until)\z", s)
        || has(
            r"(?i)\b(?:today|tomorrow|yesterday|(?:mon|tues|wednes|thurs|fri|satur|sun)day|tonight|morning|afternoon|evening|noon|midnight|later|next week|at (?:\d+|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)|in [\w-]+ (?:minutes?|hours?|days?))\b",
            s,
        )
}

fn reminder<T: TimeZone>(s: &str, now: &DateTime<T>) -> Option<AppCommand> {
    let (title, when) = if let Some(g) = captures(
        r"^to (.+?) ((?:(?:on )?(?:today|tomorrow|\w+day) )?at .+|in [\w -]+ (?:minutes?|hours?)|tomorrow morning)\z",
        s,
    ) {
        (g[0].clone(), g[1].clone())
    } else {
        let g = captures(r"^(.+?) to (.+)\z", s)?;
        (g[1].clone(), g[0].clone())
    };
    if conflicting_time(&title) {
        return None;
    }
    if when.eq_ignore_ascii_case("tomorrow morning") {
        // Nine o'clock; the reply says so.
        return command("reminders.add", &title, "", clock("tomorrow at 9 am", now)?, 0);
    }
    let start = if let Some(g) = captures(r"^in ([\w -]+) (minutes?|hours?)\z", &when) {
        let n = number(&g[0])?;
        if !(1..=9999).contains(&n) {
            return None;
        }
        let minutes = if g[1].starts_with(['h', 'H']) { n * 60 } else { n };
        now.clone()
            .checked_add_signed(Duration::minutes(minutes.into()))?
            .timestamp()
    } else {
        clock(&when, now)?
    };
    command("reminders.add", &title, "", start, 0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::FixedOffset;

    fn local(day: u32, hour: u32, minute: u32) -> DateTime<FixedOffset> {
        FixedOffset::east_opt(19_800)
            .unwrap()
            .with_ymd_and_hms(2026, 12, day, hour, minute, 0)
            .unwrap()
    }

    fn parse_fixed(text: &str) -> Option<AppCommand> {
        parse_at(text, local(23, 11, 50))
    }

    #[test]
    fn dates_and_payloads() {
        for (text, day, hour, minute) in [
            ("remind me to call mum at 5", 23, 17, 0),
            ("remind me in 20 minutes to check the oven", 23, 12, 10),
            ("remind me at 5 am to check the oven", 24, 5, 0),
            ("remind me to eat tomorrow at 12 am", 24, 0, 0),
            ("am I free at 12 pm", 23, 12, 0),
            ("am I free at 7", 23, 19, 0),
            ("am I free at 7:15", 24, 7, 15),
            ("am I free at 11:49", 24, 11, 49),
            ("add dentist on Friday at 4 to my calendar", 25, 16, 0),
            ("add team meeting at 2:45 pm to my calendar", 23, 14, 45),
        ] {
            assert_eq!(
                parse_fixed(text).unwrap().start,
                local(day, hour, minute).timestamp(),
                "{text}"
            );
        }
        let week = parse_fixed("what’s on my calendar this week").unwrap();
        assert_eq!(
            (week.start, week.end),
            (local(21, 0, 0).timestamp(), local(28, 0, 0).timestamp())
        );
        let tomorrow = parse_fixed("show my calendar tomorrow").unwrap();
        assert_eq!(
            (tomorrow.start, tomorrow.end),
            (local(24, 0, 0).timestamp(), local(25, 0, 0).timestamp())
        );
        let morning = parse_fixed("remind me tomorrow morning to pay rent").unwrap();
        assert_eq!(morning.start, local(24, 9, 0).timestamp());
        assert_eq!(morning.target, "pay rent");
        assert_eq!(
            parse_fixed("make a note saying Hi,  thanks!").unwrap().target,
            "Hi,  thanks!"
        );
        let draft = parse_fixed("draft an email to Sales about Q2 & Q3").unwrap();
        assert_eq!((draft.target.as_str(), draft.detail.as_str()), ("Sales", "Q2 & Q3"));
        assert_eq!(parse_fixed("go to line forty").unwrap().target, "40");
        let late = local(31, 23, 59);
        assert_eq!(
            parse_at("am I free at 5", late).unwrap().start,
            late.timestamp() + 17 * 3600 + 60
        );
    }

    #[test]
    fn everyday_phrases() {
        let mut count = 0;
        for (op, phrases) in [
            ("reminders.add", "remind me to call mum at 5|remind me tomorrow morning to pay rent|remind me in 20 minutes to check the oven|remind me in one hour to go|Remind me to walk in twenty minutes|remind me to check dinner at 5:30 pm|remind me tomorrow at 7 to leave|remind me to eat at 18:45|remind me to call on Friday at 5|remind me at five to call|remind me to pay rent tomorrow morning|remind me to stretch in 1 minute|remind me at 6 p.m. to read"),
            ("reminders.list", "what are my reminders for today|show me my reminders tomorrow|list reminders for today|show reminders today|what are my reminders tomorrow?"),
            ("reminders.overdue", "show overdue reminders|list my overdue reminders|show me overdue reminders"),
            ("calendar.list", "what's on my calendar today|what's on my calendar tomorrow|what's on my calendar this week|what is on the calendar for today|show me my calendar for tomorrow|show my calendar this week|what’s on my calendar today?"),
            ("calendar.free", "am I free at 3|am I free tomorrow at 3 pm|am I free at 3 on Friday|am I free at 5:30 tomorrow|am I free today at 6|am I free on Monday at 9 am"),
            ("calendar.week", "show this week in Calendar|show this week in my calendar"),
            ("calendar.add", "add dentist on Friday at 4 to my calendar|add lunch tomorrow at 1 to calendar|add code review at 3 pm to the calendar|add game at 6 on Tuesday to my calendar|add team sync Friday at 2 to calendar"),
            ("notes.create", "make a note saying buy milk|create a note that says Pick up tea|take a note saying how are you?|make a note saying 你好|please make a note saying A & B"),
            ("notes.find", "find my note about X|find the note about plans|find a note on music"),
            ("notes.open", "open the note called X|open my note named work|open my note called books"),
            ("tabs.find", "switch to the YouTube tab|find the tab about X|switch to Slack tab|find my tab for hotels|find a tab called Maps|open the YouTube tab|open the YouTube tab in the brave|go to my Gmail tab in Chrome|switch to my project tab"),
            ("safari.reading", "add this page to my reading list|save this page to the reading list|add the current page to Safari reading list"),
            ("maps.directions", "directions to X|give me directions to the station|get directions to a café|show me directions to work"),
            ("maps.nearby", "find coffee near me|find a library near me|find petrol stations near me"),
            ("maps.search", "show X on the map|show me Paris on a map|show New York on the map"),
            ("mail.draft", "draft an email to X about Y|draft an e-mail to team@example.org about Friday|draft mail to the team about coffee"),
            ("slides.next", "next slide|go to the next slide|show next slide"),
            ("slides.previous", "previous slide|show the previous slide|go to previous slide"),
            ("slides.start", "start the presentation|start my slideshow|start the slide show"),
            ("code.line", "go to line 40|go to line forty|go to line 1002 in VS Code|go to line 8 in Visual Studio Code|go to line twenty-six in VS Code"),
            ("docker.list", "show running containers|list running docker containers|show me the running containers|Jarvis, show running containers please"),
        ] {
            for phrase in phrases.split('|') {
                assert_eq!(parse_fixed(phrase).as_ref().map(|c| c.op.as_str()), Some(op), "{phrase}");
                count += 1;
            }
        }
        assert!(count >= 80);
    }

    #[test]
    fn leave_dictation_and_other_commands_alone() {
        let phrases = [
            "find my PDFs",
            "open notes",
            "open maps",
            "next song",
            "next tab",
            "switch to the next tab",
            "switch to previous tab",
            "switch to the last tab",
            "switch to the tab",
            "open a new tab",
            "go to the next tab",
            "find files about X",
            "find my notes",
            "open the note",
            "find my note about",
            "make a note",
            "make a note saying",
            "take notes",
            "I could make a note saying this",
            "notes saying hi",
            "remind me",
            "remind me to eat",
            "remind me to call at 25",
            "remind me to eat at 8:99",
            "remind me to call at 0",
            "remind me at 14 pm to call",
            "remind me to call tomorrow",
            "remind me in 0 minutes to call",
            "remind me at five or six to call",
            "remind me in a bit to go",
            "remind me to go yesterday at 5",
            "remind me at 3 to go at 4",
            "remind me today at 8 to eat",
            "remind me to leave next Friday at 4",
            "remind me to eat every Monday at 5",
            "do you remember to remind me at 3 to leave",
            "my reminders for today are missing",
            "show reminders",
            "open calendar",
            "show calendar",
            "what's on my calendar today and tomorrow",
            "am I free",
            "am I free at 3 or 4",
            "am I free at 3 tomorrow today",
            "am I free at 19 pm",
            "am I free at noon",
            "add dinner to my calendar",
            "add lunch Friday to my calendar",
            "add lunch at 4 or 5 to calendar",
            "add meeting next Wednesday at 3 to my calendar",
            "send an email to X about Y",
            "draft an email",
            "draft an email to X",
            "draft an email to X about",
            "draft an email to X about tea and send it",
            "open mail",
            "send the draft",
            "delete this note",
            "go to line 0",
            "go to line -1",
            "go to line 40 please and run",
            "I said go to line 40",
            "you should go to line 40 to see it",
            "go to line 40 in this story",
            "why go to line 40",
            "next slide please and close",
            "the next slide shows sales",
            "previous song",
            "start recording",
            "start the presentation when ready",
            "show all containers",
            "stop running containers",
            "docker ps",
            "I used to show running containers",
            "open Safari",
            "read this page",
            "add this page to bookmarks",
            "directions to",
            "I need directions to work",
            "show me the map",
            "find near me",
            "find coffee",
            "find coffee near me later",
            "show my files",
            "what is the next slide",
            "switch to the next window",
            "show overdue reminders\nnext slide",
            "go to line 40. And then wait",
            "please",
            "",
        ];
        assert!(phrases.len() >= 60);
        for text in phrases {
            assert!(parse_fixed(text).is_none(), "{text}");
        }
    }
}
