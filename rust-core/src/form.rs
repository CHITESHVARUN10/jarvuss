//! Words that fill in a form. They are only proposals: Swift uses them when a
//! field, box or option of that name is really on screen.
use crate::actions::PlannedAction as A;
use crate::desktop::{match_screen_controls, place_number, DesktopCommand, ScreenControl, ORDINAL};
use crate::text_policy::{captures, clean_search, has, replace, rx};

const SET: i32 = 0;
const TICK: i32 = 1;
const UNTICK: i32 = 2;
const OPTION: i32 = 3;
const CLEAR: i32 = 4;
const CODE: i32 = 5;

const NOUN: &str = r"(?: (?:text )?(?:field|section|drop ?down|drop ?down (?:menu|list|box)|box|menu|list|column|area|input|selector|picker|part|one|bar))?";
const PUT: &str = r"(?:put|type|enter|write|fill(?: in| out| up)?|add|select|choose|pick|set|give|use|make|change|update|mark|keep|say|insert)";
const MONTH: &str = r"(?:january|february|march|april|may|june|july|august|september|october|november|december|jan|feb|mar|apr|jun|jul|aug|sept?|oct|nov|dec)";

fn step(field: &str, value: &str, kind: i32) -> A {
    A::Desktop { command: DesktopCommand { op: "form.fill".into(), target: value.trim().into(), place: field.trim().into(), value: kind } }
}

/// Every field the words name with what belongs in it, or nothing.
#[uniffi::export]
pub fn form_command(raw: String) -> Vec<A> { parse(&raw).unwrap_or_default() }

fn parse(raw: &str) -> Option<Vec<A>> {
    if raw.is_empty() || raw.len() > 400 { return None; }
    let text = replace(r"(?i)^(?:(?:please|just|now|then|and|also|so|okay|ok|yes|yeah|no|here|kindly|(?:can|could|would|will) you|i (?:want|need|would like)(?: you)? to|i['’]d like(?: you)? to|you (?:have|need) to|in (?:this|the|that) form)[, ]+)+", &clean_search(raw), "");
    let text = replace(r"(?i)\s+(?:for me|right now|(?<!not )now|in (?:this|the|that) form)$", &text, "");
    if has(r"(?i)^(?:do not|don['’]?t|never|what|why|how|who|when|where|if|is|are|did|does)\b", &text) { return None; }
    if let Some(step) = code(&text) { return Some(vec![step]); }
    if let Some(steps) = date(&text) { return Some(steps); }
    // "Set the size to large, quantity to 5 and city to Pune": every part has to name a field.
    let breaks = rx(r"(?i),?\s+(?:and then|and also|and|then)\s+|,\s+");
    let (mut parts, mut start) = (vec![], 0);
    for m in breaks.find_iter(&text).flatten() { parts.push(&text[start..m.start()]); start = m.end(); }
    parts.push(&text[start..]);
    if (2..=8).contains(&parts.len()) {
        let steps: Vec<A> = parts.iter().filter_map(|part| one(part, true)).collect();
        if steps.len() == parts.len() { return Some(steps); }
    }
    one(&text, false).map(|step| vec![step])
}

/// `several` leaves out what is only clear when said alone.
fn one(text: &str, several: bool) -> Option<A> {
    let text = text.trim();
    let name = r"((?!(?:it|this|that|here|there)\b)[^,]{1,60}?)";
    let the = r"(?:(?:the|my|your|a|an|this|that) )*";
    if let Some(g) = captures(&format!(r"^(?:clear|empty|erase|delete (?:everything|the text|what is) (?:in|from))(?: out)? {the}{name}{NOUN}$"), text) { return Some(step(&g[0], "", CLEAR)); }
    let boxes = r"(?: (?:check ?box|tick ?box|box|option|switch|toggle|setting|slider|button))?";
    if let Some(g) = captures(&format!(r"^(?:un-?(?:tick|check|select|mark)|de-?select|turn off|switch off|disable) {the}{name}{boxes}$"), text)
        .or_else(|| captures(&format!(r"^(?:turn|switch) {the}{name}{boxes} off$|^(?:remove|take) (?:the )?(?:tick|check|check ?mark) (?:from|off) {the}{name}{boxes}$"), text)) { return Some(step(&g.concat(), "", UNTICK)); }
    if let Some(g) = captures(&format!(r"^(?:tick|check|turn on|switch on|enable|activate)(?: on)? {the}{name}{boxes}$"), text)
        .or_else(|| captures(&format!(r"^(?:turn|switch) {the}{name}{boxes} on$|^(?:put|add) a (?:tick|check|check ?mark) (?:on|in|for|next to) {the}{name}{boxes}$"), text)) { return Some(step(&g.concat(), "", TICK)); }
    let value = r"(.{1,200}?)";
    let list = r"(?: (?:from|in|out of) (?:the |that |this )?(?:drop ?down(?: (?:menu|list))?|list|menu|options))?";
    if let Some(g) = captures(r"^(?:select|choose|pick|tap(?: on)?|click(?: on)?) (?:the )?(.{1,80}?) (?:from|in|out of) (?:the |that |this )?(?:drop ?down(?: (?:menu|list))?|list|menu|options)$", text).filter(|g| !has(&format!(r"(?i)^(?:{ORDINAL})\b"), &g[0])) { return Some(step("", &g[0], OPTION)); }
    // "In country put India", "for the size choose large".
    if let Some(g) = captures(&format!(r"^(?:in(?:side|to)?|for|under|at|on) {the}{name}{NOUN},? {PUT}(?: it)?(?: (?:to|as|in|with|the option))? {value}{list}$"), text) { return Some(set(&g[0], &g[1])); }
    // "Set the country to India", "enter the country as India".
    if let Some(g) = captures(&format!(r"^(?:{PUT}) {the}{name}{NOUN} (?:to be|to|as|is|with|equals?|equal to) {value}{list}$"), text)
        .filter(|g| !has(r"(?i)\b(?:in|into|inside|for|under)\b", &g[0])) { return Some(set(&g[0], &g[1])); }
    // "Put India in the country field", "choose India for country".
    if let Some(g) = captures(&format!(r"^{PUT} (?:the option )?{value} (?:in(?:to|side)?|for|as|under|on|from) {the}([^,]{{1,60}}?){NOUN}$"), text) { return Some(set(&g[1], &g[0])); }
    // "My first name is Sam", "quantity to 5".
    if let Some(g) = captures(&format!(r"^{the}{name}{NOUN} (?:is|should be|must be|will be|as|to|equals?) {value}$"), text) { return Some(set(&g[0], &g[1])); }
    if several { return None; }
    if let Some(g) = captures(&format!(r"^(?:go )?(?:(?:select|choose|pick|click(?: on)?|tap(?: on)?|take|use|open) |to )(?:the )?({ORDINAL}) (?:option|choice|one|item|entry)?(?: (?:in|from|of) (?:the |this |that )?(?:drop ?down(?: (?:menu|list))?|list|menu|options))?$"), text) {
        return Some(step("", &format!("#{}", place_number(&g[0])), OPTION));
    }
    let g = captures(&format!(r"^(?:select|choose|pick|tap(?: on)?|click(?: on)?|set) {the}{name}(?: (?:option|choice|radio(?: button)?|radio button option|entry))?{list}$"), text)?;
    Some(step("", &g[0], OPTION))
}

fn set(field: &str, value: &str) -> A {
    let value = replace(r#"^["“]|["”]$"#, value.trim(), "");
    let field = replace(r"(?i)^(?:(?:option|value|field|text) (?:of|for) )(?:the |my )?", field.trim(), "");
    // "Set notifications to off" is a switch.
    match value.to_lowercase().as_str() {
        "on" | "ticked" | "checked" | "enabled" | "selected" => step(&field, "", TICK),
        "off" | "unticked" | "unchecked" | "disabled" | "unselected" => step(&field, "", UNTICK),
        _ => step(&field, &value, SET),
    }
}

/// A code from a message. It never goes to an assistant, so it has a kind of its own.
fn code(text: &str) -> Option<A> {
    let name = r"(?:o ?t ?p|one[ -]?time (?:password|code|pass ?code)|(?:verification|confirmation|login|sign[ -]?in|security|six[ -]digit|four[ -]digit|sms) code|code)";
    let g = captures(&format!(r"^(?:(?:enter|type|put|fill(?: in)?|write|use|add)(?: in)? )?(?:the |my |this )*{name}(?: (?:is|as|to|of|number))?[ ,:]+([\w ,-]+)$"), text)
        .or_else(|| captures(&format!(r"^(?:enter|type|put|fill(?: in)?|write|use|add) ([\w ,-]+?) (?:in|into|as|for) (?:the |my |this )*{name}(?: (?:field|box|boxes|section))?$"), text))?;
    let digits = spoken_digits(g[0].clone());
    (4..=8).contains(&digits.len()).then(|| step("verification code", &digits, CODE))
}

/// "The month September, day is 10 and year 2006" names three fields at once.
fn date(text: &str) -> Option<Vec<A>> {
    let link = r"(?:[ ,]+(?:of|is|as|to|be|should|will|number|put|select|choose|the|a|and))*[ ,]+";
    let month = captures(&format!(r"\bmonth{link}({MONTH}|\d{{1,2}})\b"), text).or_else(|| captures(&format!(r"\b({MONTH})(?: as| in| for)(?: the)? month\b"), text));
    let day = captures(&format!(r"\b(?:day|date)(?! of){link}(\d{{1,2}}(?:st|nd|rd|th)?|[a-z]+(?:[ -](?:first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|one|two|three|four|five|six|seven|eight|nine))?)\b"), text)
        .and_then(|g| day_number(&g[0]));
    let year = captures(&format!(r"\byear{link}(\d{{4}})\b"), text);
    let mut steps = vec![];
    if let Some(m) = &month { steps.push(step("month", &m[0], SET)); }
    if let Some(d) = day { steps.push(step("day", &d.to_string(), SET)); }
    if let Some(y) = &year { steps.push(step("year", &y[0], SET)); }
    (steps.len() >= 2).then_some(steps)
}

fn day_number(word: &str) -> Option<i32> {
    let word = word.to_lowercase().replace('-', " ");
    let parts: Vec<&str> = word.split(' ').collect();
    let tens = |w: &str| match w { "twenty" | "twentieth" => 20, "thirty" | "thirtieth" => 30, _ => 0 };
    let teens = ["eleventh", "twelfth", "thirteenth", "fourteenth", "fifteenth", "sixteenth", "seventeenth", "eighteenth", "nineteenth"];
    let small = |w: &str| teens.iter().position(|t| *t == w).map_or_else(|| place_number(w), |i| i as i32 + 11);
    let n = match parts[..] { [a, b] if tens(a) > 0 => tens(a) + small(b), [a] if tens(a) > 0 => tens(a), [a, ..] => small(a), _ => 0 };
    (1..=31).contains(&n).then_some(n)
}

/// "Four eight two nine", "double five" and "98 76" as digits. Empty when any word is not a number.
#[uniffi::export]
pub fn spoken_digits(text: String) -> String {
    let (mut out, mut times, mut tens) = (String::new(), 1, false);
    for word in text.to_lowercase().split(|c: char| c == ' ' || c == ',' || c == '-' || c == '.').filter(|w| !w.is_empty() && *w != "and") {
        let digits = match word {
            "zero" | "oh" | "o" => "0".to_owned(),
            "double" => { times = 2; continue }
            "triple" => { times = 3; continue }
            "to" | "too" => "2".to_owned(),
            "for" => "4".to_owned(),
            _ if word.chars().all(|c| c.is_ascii_digit()) => word.to_owned(),
            _ => match crate::system_volume::number(word) {
                // "Twenty five" is one number.
                Some(n) if tens && (1..=9).contains(&n) => { out.pop(); tens = false; out.push_str(&n.to_string()); continue }
                Some(n) if n >= 0 => { tens = n >= 20 && n % 10 == 0; out.push_str(&n.to_string().repeat(times)); times = 1; continue }
                _ => return String::new(),
            },
        };
        tens = false;
        out.push_str(&digits.repeat(times));
        times = 1;
    }
    out
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct SpokenDate { pub day: i32, pub month: i32, pub year: i32 }

/// "10 September 2006", "September 10th, 2006", "10/9/2006" with the day first.
#[uniffi::export]
pub fn spoken_date(text: String) -> Option<SpokenDate> {
    let text = replace(r"(?i)\b(?:the|of)\b|,", text.trim(), " ");
    let text = replace(r"\s+", text.trim(), " ");
    let make = |day: &str, month: &str, year: &str| {
        let month = month_number(month)?;
        let year: i32 = year.parse().ok()?;
        chrono::NaiveDate::from_ymd_opt(year, month as u32, day_number(day)? as u32)?;
        Some(SpokenDate { day: day_number(day)?, month, year })
    };
    if let Some(g) = captures(r"^(\d{4})[-/. ](\d{1,2})[-/. ](\d{1,2})$", &text) { return make(&g[2], &g[1], &g[0]); }
    if let Some(g) = captures(r"^(\d{1,2})[-/. ](\d{1,2})[-/. ](\d{4})$", &text) { return make(&g[0], &g[1], &g[2]); }
    if let Some(g) = captures(&format!(r"^(.{{1,14}}?) ({MONTH}) (\d{{4}})$"), &text) { return make(&g[0], &g[1], &g[2]); }
    captures(&format!(r"^({MONTH}) (.{{1,14}}?) (\d{{4}})$"), &text).and_then(|g| make(&g[1], &g[0], &g[2]))
}

const MONTHS: [&str; 12] = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"];

fn month_number(word: &str) -> Option<i32> {
    let word = word.to_lowercase();
    if let Ok(n) = word.parse::<i32>() { return (1..=12).contains(&n).then_some(n); }
    (word.len() >= 3).then(|| MONTHS.iter().position(|m| m.starts_with(&word) || word == "sept" && *m == "september")).flatten().map(|i| i as i32 + 1)
}

fn best(names: &[String], labels: &[String]) -> Vec<u32> {
    let controls: Vec<ScreenControl> = labels.iter().map(|label| ScreenControl { label: label.clone(), role: String::new() }).collect();
    names.iter().map(|name| match_screen_controls(name.clone(), String::new(), controls.clone())).find(|found| !found.is_empty()).unwrap_or_default()
}

/// The choice in a list that was meant. "India" is never "British Indian Ocean Territory".
#[uniffi::export]
pub fn match_option(spoken: String, options: Vec<String>) -> Vec<u32> {
    let mut names = vec![spoken.clone()];
    let lower = spoken.trim().to_lowercase();
    match lower.replace('.', "").as_str() {
        "us" | "usa" | "america" | "the us" | "the states" | "united states of america" => names.push("United States".into()),
        "uk" | "britain" | "great britain" | "england" => names.push("United Kingdom".into()),
        "uae" | "emirates" => names.push("United Arab Emirates".into()),
        _ => {}
    }
    if let Some(month) = month_number(&lower) {
        // A bare number is a month only in a list that has names of months.
        if lower.parse::<i32>().is_err() || options.iter().any(|o| o.to_lowercase().starts_with("jan")) {
            let full = MONTHS[month as usize - 1];
            names.extend([full.to_owned(), full[..3].to_owned(), format!("{month:02}"), month.to_string()]);
        }
    }
    let digits = spoken_digits(spoken);
    if !digits.is_empty() { names.extend([digits.clone(), format!("{digits:0>2}")]); }
    // An exact choice always wins over a similar one.
    for name in &names {
        let exact: Vec<u32> = options.iter().enumerate().filter(|(_, o)| o.trim().eq_ignore_ascii_case(name.trim())).map(|(i, _)| i as u32).collect();
        if !exact.is_empty() { return exact[..1].to_vec(); }
    }
    best(&names, &options)
}

const SAME: &[&[&str]] = &[
    &["month", "mm", "birth month"], &["day", "dd", "date", "birth day"], &["year", "yyyy", "yy", "birth year"],
    &["date of birth", "birthday", "birth date", "birthdate", "dob", "d o b"],
    &["phone number", "phone", "mobile number", "mobile", "contact number", "cell phone", "telephone"],
    &["email", "e mail", "mail", "email address", "mail id", "email id"],
    &["first name", "given name", "forename"], &["last name", "surname", "family name", "second name"], &["full name", "name", "your name"],
    &["zip code", "zip", "postal code", "post code", "postcode", "pin code", "pincode"],
    &["country", "country region", "country or region", "nation"], &["state", "province", "region", "state province"], &["city", "town"],
    &["verification code", "otp", "one time password", "one time code", "code", "security code", "enter code"],
    &["quantity", "qty", "amount", "number of items"], &["school", "college", "university", "institution", "school or college"],
    &["about", "bio", "description", "about you"], &["search", "search bar", "find"], &["gender", "sex"], &["company", "organisation", "organization", "employer"],
];

/// The fields that carry this name, or another common word for the same thing.
#[uniffi::export]
pub fn match_fields(spoken: String, labels: Vec<String>) -> Vec<u32> {
    let spoken = replace(r"(?i)[^\p{L}\p{N} ]+", spoken.trim(), " ").trim().to_lowercase();
    let mut names = vec![spoken.clone()];
    for group in SAME.iter().filter(|group| group.contains(&spoken.as_str())) { names.extend(group.iter().map(|n| (*n).to_owned())); }
    // "Country *" and "Country (required)" are the country.
    let labels: Vec<String> = labels.iter().map(|l| replace(r"(?i)\s*[(\[]?\b(?:required|optional)\b[)\]]?|\s*[*:]+\s*$", l, "")).collect();
    let found = best(&names, &labels);
    if !found.is_empty() || spoken.split(' ').count() < 2 { return found; }
    // "College name" is the field "College".
    let short = replace(r"(?i) (?:name|number|address|code)$|^(?:name|number) of (?:the )?", &spoken, "");
    if short == spoken { vec![] } else { best(&[short], &labels) }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn said(text: &str) -> String {
        form_command(text.into()).iter().map(|a| match a {
            A::Desktop { command: c } => format!("{}={}{}", c.place, c.target, ["", " tick", " untick", " option", " clear", " code"][c.value as usize]),
            _ => "?".into(),
        }).collect::<Vec<_>>().join("; ")
    }

    #[test]
    fn fields_and_values_are_found_in_every_order() {
        for (text, expected) in [
            ("In country put India", "country=India"), ("put India in country", "country=India"), ("enter the country as India", "country=India"),
            ("select India in the country section", "country=India"), ("choose India for country", "country=India"), ("set the country to India", "country=India"),
            ("can you change the country dropdown to India please", "country=India"), ("select India from the country drop down menu", "country=India"), ("select India from the drop down menu", "=India option"),
            ("my first name is Sam", "first name=Sam"), ("enter five in quantity", "quantity=five"), ("for the size choose large", "size=large"),
            ("set the size to large, quantity to 5 and city to Pune", "size=large; quantity=5; city=Pune"), ("first name is Sam and last name is Lee", "first name=Sam; last name=Lee"),
            ("put salt and pepper in about you", "about you=salt and pepper"), ("put the month of September day is 10 and year 2006", "month=September; day=10; year=2006"),
            ("select month May, day twenty first, year 1999", "month=May; day=21; year=1999"), ("tick I agree to the terms", "I agree to the terms= tick"),
            ("check the newsletter box", "newsletter= tick"), ("uncheck the newsletter checkbox", "newsletter= untick"), ("turn the notifications off", "notifications= untick"),
            ("set notifications to on", "notifications= tick"), ("select the courier option", "=courier option"), ("to the third option", "=#3 option"), ("choose the last one", "=#-1 option"),
            ("clear the search field", "search= clear"), ("enter the OTP 4 8 2 9 1 3", "verification code=482913 code"), ("the verification code is four eight two nine one three", "verification code=482913 code"),
            ("type double four 21 in the otp field", "verification code=4421 code"),
        ] { assert_eq!(said(text), expected, "{text}"); }
        for text in ["don't tick the terms", "what is the country", "is India in the list", "open Safari"] { assert_eq!(said(text), "", "{text}"); }
    }

    #[test]
    fn choices_dates_and_numbers() {
        let options = |list: &[&str]| list.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let countries = options(&["British Indian Ocean Territory", "India", "Indonesia", "Niger", "Nigeria", "United Arab Emirates", "United Kingdom", "United States Minor Outlying Islands", "United States"]);
        for (word, index) in [("India", 1), ("india", 1), ("Niger", 3), ("USA", 8), ("UK", 6), ("the UAE", 5)] { assert_eq!(match_option(word.into(), countries.clone()), if word == "the UAE" { vec![] } else { vec![index] }, "{word}"); }
        assert_eq!(match_option("September".into(), options(&["Aug", "Sep", "Oct"])), [1]);
        assert_eq!(match_option("September".into(), options(&["08", "09", "10"])), [1]);
        assert_eq!(match_option("five".into(), options(&["4", "5", "15"])), [1]);
        assert_eq!(match_fields("country".into(), options(&["Name", "Country *", "Country code"])), [1]);
        assert_eq!(match_fields("mobile number".into(), options(&["Email", "Phone"])), [1]);
        assert_eq!(match_fields("college name".into(), options(&["Email", "College"])), [1]);
        assert_eq!(spoken_date("the 10th of September 2006".into()), Some(SpokenDate { day: 10, month: 9, year: 2006 }));
        assert_eq!(spoken_date("September twenty first, 1999".into()), Some(SpokenDate { day: 21, month: 9, year: 1999 }));
        assert_eq!(spoken_date("31/2/2006".into()), None);
        assert_eq!(spoken_digits("nine eight double seven 6 oh".into()), "987760");
        assert_eq!(spoken_digits("twenty five".into()), "25");
        assert_eq!(spoken_digits("nine apples".into()), "");
    }
}
