//! Deterministic dictation formatting: the `TranscriptFormatter` rules, spoken
//! lists, and applying the punctuation model's marks to the original words.

use crate::text_policy::*;
use crate::transcript::{collapse_repeated_phrases};
use regex::escape;
use unicode_normalization::UnicodeNormalization;

/// Apply only casing and punctuation changes to the original dictated words.
#[uniffi::export]
pub fn apply_dictation_punctuation(proposal: String, original: String) -> Option<String> {
    apply_punctuation(&proposal, &original)
}

pub(crate) fn apply_punctuation(proposal: &str, original: &str) -> Option<String> {
    fn split_mark(word: &str) -> (&str, &str) {
        let base = word.trim_end_matches(['.', ',', '?', '!', ':', ';']);
        (base, &word[base.len()..])
    }

    let mut expected = original.split_whitespace();
    let mut offered = proposal.split_whitespace();
    let mut output = String::with_capacity(original.len());
    for word in &mut expected {
        let (base, original_suffix) = split_mark(word);
        let (candidate, suggested_suffix) = split_mark(offered.next()?);
        if base.is_empty() || !base.to_lowercase().nfc().eq(candidate.to_lowercase().nfc()) { return None; }
        if !output.is_empty() { output.push(' '); }
        let plain = base.chars().all(char::is_alphabetic);
        if plain && !base.chars().any(char::is_uppercase) && candidate.starts_with(char::is_uppercase) {
            let mut chars = base.chars();
            output.extend(chars.next()?.to_uppercase());
            output.push_str(chars.as_str());
        } else {
            output.push_str(base);
        }
        if !original_suffix.is_empty() {
            output.push_str(original_suffix);
        } else if plain && suggested_suffix.len() == 1 {
            output.push_str(suggested_suffix);
        }
    }
    (!output.is_empty() && offered.next().is_none()).then_some(output)
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct FormattedTranscript {
    pub text: String,
    pub filler_removals: i32,
    pub correction_resolves: i32,
    pub unbounded_corrections: i32,
    pub output_words: i32,
}

fn trimmed(text: &str) -> &str {
    text.trim_matches(is_space)
}

fn words(text: &str) -> Vec<String> {
    text.split(' ')
        .filter(|value| !value.is_empty())
        .map(str::to_string)
        .collect()
}

fn word_count(text: &str) -> i32 {
    words(text).len() as i32
}

fn cleaned_word(token: &str) -> String {
    token
        .to_lowercase()
        .trim_matches(|c: char| !c.is_alphanumeric())
        .to_string()
}

fn ends_sentence_break(token: &str) -> bool {
    matches!(token.chars().last(), Some('.' | '!' | '?'))
}

fn normalize_whitespace(text: &str) -> String {
    let text = replace(r"[\t\n\r]+", text, " ");
    let text = replace(r"\s+([,.!?;:])", &text, "$1");
    let text = replace(r"\s{2,}", &text, " ");
    trimmed(&text).to_string()
}

fn collapse_duplicate_runs(text: &str) -> (String, i32) {
    let tokens = words(text);
    let mut kept: Vec<String> = Vec::with_capacity(tokens.len());
    let mut removed = 0;
    for token in tokens {
        if let Some(previous) = kept.last() {
            if previous.to_lowercase() == token.to_lowercase() && !ends_sentence_break(previous) {
                removed += 1;
                continue;
            }
        }
        kept.push(token);
    }
    if removed == 0 {
        (text.to_string(), 0)
    } else {
        (kept.join(" "), removed)
    }
}

/// Words a speaker often starts over with. "That that" and "very very" can be meant.
const RESTARTS: &[&str] = &[
    "i", "i'm", "i'll", "we", "you", "it", "it's", "he", "she", "they", "the", "a", "an", "to", "and", "so", "but", "or", "can", "could", "should",
    "would", "will", "if", "in", "on", "this", "there", "is", "are", "was", "for", "when", "what", "how", "where", "of", "my", "your", "with", "from",
    "please", "make", "let", "let's", "do", "don't", "also", "then", "because", "like", "just",
];

/// "I want to, I want to fix" and "the, the page": a start said twice stays once.
fn collapse_restarts(text: &str) -> (String, i32) {
    let mut tokens = words(text);
    let (mut index, mut removed) = (0, 0);
    while index < tokens.len() {
        let first = cleaned_word(&tokens[index]);
        let length = if !RESTARTS.contains(&first.as_str()) { None } else {
            (1..=6).rev().find(|n| index + 2 * n <= tokens.len()
                && !tokens[index..index + n].iter().any(|token| ends_sentence_break(token))
                && (0..*n).all(|at| cleaned_word(&tokens[index + at]) == cleaned_word(&tokens[index + n + at])))
        };
        let Some(length) = length else { index += 1; continue; };
        // The first copy carries the capital letter.
        let capital = tokens[index].starts_with(char::is_uppercase);
        tokens.drain(index..index + length);
        if capital { tokens[index] = upper_first(&tokens[index]); }
        removed += length as i32;
    }
    if removed == 0 { (text.to_string(), 0) } else { (tokens.join(" "), removed) }
}

fn upper_first(word: &str) -> String {
    let mut chars = word.chars();
    chars.next().map(|first| first.to_uppercase().collect::<String>() + chars.as_str()).unwrap_or_default()
}

enum CorrectionPass {
    Resolved(String),
    Left,
}

const RETRACTIONS: &[&[&str]] = &[
    &["no", "wait"],
    &["wait", "no"],
    &["scratch", "that"],
    &["or", "rather"],
    &["actually", "make", "that"],
];

fn retraction_match_at(tokens: &[String], index: usize) -> Option<usize> {
    for marker in RETRACTIONS {
        if index + marker.len() > tokens.len() {
            continue;
        }
        let matched = marker
            .iter()
            .enumerate()
            .all(|(offset, word)| cleaned_word(&tokens[index + offset]) == *word);
        if matched {
            return Some(marker.len());
        }
    }
    None
}

/// Days and months only: other words cannot be swapped without guessing.
fn calendar_kind(token: &str) -> Option<u8> {
    match cleaned_word(token).as_str() {
        "monday" | "tuesday" | "wednesday" | "thursday" | "friday" | "saturday" | "sunday" | "today" | "tomorrow" | "tonight" => Some(0),
        "january" | "february" | "march" | "april" | "may" | "june" | "july" | "august" | "september" | "october" | "november" | "december" => Some(1),
        _ => None,
    }
}

fn apply_one_self_correction(text: &str) -> Option<CorrectionPass> {
    let tokens = words(text);
    for index in 0..tokens.len() {
        let Some(marker_length) = retraction_match_at(&tokens, index) else {
            continue;
        };
        // "Meet Thursday no wait Friday" replaces only the day.
        let after = index + marker_length;
        let kind = index.checked_sub(1).and_then(|before| calendar_kind(&tokens[before]));
        // "Can we meet Friday? No, wait. Monday is a holiday." says two things.
        let one_sentence = !tokens[index.saturating_sub(1)..after].iter().any(|token| ends_sentence_break(token));
        if one_sentence && kind.is_some() && tokens.get(after).and_then(|token| calendar_kind(token)) == kind {
            return Some(CorrectionPass::Resolved([&tokens[..index - 1], &tokens[after..]].concat().join(" ")));
        }
        let mut comma_index = None;
        for j in (0..index).rev() {
            if tokens[j].ends_with(',') {
                comma_index = Some(j);
                break;
            }
            if ends_sentence_break(&tokens[j]) {
                break;
            }
        }
        let Some(comma_index) = comma_index else {
            return Some(CorrectionPass::Left);
        };
        if comma_index >= index {
            return Some(CorrectionPass::Left);
        }
        let correction: Vec<String> = tokens[index + marker_length..].to_vec();
        if !correction.iter().any(|token| !cleaned_word(token).is_empty()) {
            return Some(CorrectionPass::Left);
        }
        let mut rebuilt: Vec<String> = tokens[..comma_index].to_vec();
        rebuilt.extend(correction);
        return Some(CorrectionPass::Resolved(normalize_whitespace(
            &rebuilt.join(" "),
        )));
    }
    None
}

fn resolve_self_corrections(text: &str) -> (String, i32, i32) {
    let mut working = text.to_string();
    let mut resolved = 0;
    let mut pending = 0;
    while resolved < 5 {
        match apply_one_self_correction(&working) {
            Some(CorrectionPass::Resolved(rebuilt)) => {
                working = rebuilt;
                resolved += 1;
            }
            Some(CorrectionPass::Left) => {
                pending = 1;
                break;
            }
            None => break,
        }
    }
    (working, resolved, pending)
}

const HARD_FILLERS: &[&str] = &[
    "um", "uh", "uhm", "erm", "er", "ah", "eh", "hm", "mm", "mhm", "huh",
];
/// "Ummm", "uhh" and "aah" are the same sounds, held longer. "5 mm" is a length, and "ER" a place.
fn is_filler_sound(raw: &str, cleaned: &str, before: Option<&String>) -> bool {
    let mut short: Vec<char> = cleaned.chars().collect();
    short.dedup();
    let short: String = short.into_iter().collect();
    if matches!(cleaned, "mm" | "m") && before.is_some_and(|word| word.ends_with(|c: char| c.is_ascii_digit())) { return false; }
    if cleaned.len() == 2 && raw.starts_with(cleaned.to_uppercase().as_str()) { return false; }
    HARD_FILLERS.contains(&cleaned) || cleaned.len() > 2 && matches!(short.as_str(), "um" | "uh" | "uhm" | "erm" | "er" | "ah" | "eh" | "hm" | "m") && cleaned != "err"
}
const SOFT_FILLERS: &[&str] = &[
    "basically", "actually", "literally", "kinda", "sorta", "like",
];
const SOFT_PHRASES: &[&[&str]] = &[
    &["you", "know"],
    &["i", "mean"],
    &["sort", "of"],
    &["kind", "of"],
];

fn remove_comma_delimited(
    kept: &mut [String],
    tokens: &mut [String],
    index: usize,
    span: usize,
    own_trailing_comma: bool,
) -> (i32, bool) {
    let mut stripped_prior_comma = false;
    if own_trailing_comma {
        if let Some(last) = kept.last_mut() {
            if last.ends_with(',') {
                last.pop();
                stripped_prior_comma = true;
            }
        }
    }
    if index + span < tokens.len() && tokens[index + span].starts_with(',') {
        tokens[index + span].remove(0);
    }
    (span as i32, stripped_prior_comma)
}

fn remove_fillers(text: &str) -> (String, i32) {
    let mut tokens = words(text);
    let mut kept: Vec<String> = Vec::with_capacity(tokens.len());
    let mut removed = 0;
    let mut after_sentence_break = true;
    let mut comma_before = false;
    let mut index = 0;
    while index < tokens.len() {
        let raw = tokens[index].clone();
        let cleaned = cleaned_word(&raw);
        if cleaned.is_empty() {
            kept.push(raw);
            index += 1;
            continue;
        }
        if index + 1 < tokens.len() {
            let second = cleaned_word(&tokens[index + 1]);
            let phrase = SOFT_PHRASES
                .iter()
                .any(|candidate| candidate[0] == cleaned && candidate[1] == second);
            if phrase && (after_sentence_break || comma_before || raw.starts_with(',')) {
                let own_trailing_comma = tokens[index + 1].ends_with(',');
                let outcome = remove_comma_delimited(
                    &mut kept,
                    &mut tokens,
                    index,
                    2,
                    own_trailing_comma,
                );
                removed += outcome.0;
                if outcome.1 {
                    comma_before = false;
                }
                index += 2;
                continue;
            }
        }
        let remove = is_filler_sound(&raw, &cleaned, kept.last())
            || (SOFT_FILLERS.contains(&cleaned.as_str())
                && (after_sentence_break || comma_before || raw.starts_with(',')));
        if remove {
            let outcome =
                remove_comma_delimited(&mut kept, &mut tokens, index, 1, raw.ends_with(','));
            removed += outcome.0;
            if outcome.1 {
                comma_before = false;
            }
            // "Fix it um. Then go" still ends after "it".
            if let (Some(stop), Some(last)) = (raw.chars().last().filter(|c| ".!?".contains(*c)), kept.last_mut()) {
                if !ends_sentence_break(last) { *last = format!("{}{stop}", last.trim_end_matches([',', ';', ':'])); after_sentence_break = true; }
            }
            index += 1;
            continue;
        }
        kept.push(raw.clone());
        if ends_sentence_break(&raw) {
            after_sentence_break = true;
            comma_before = false;
        } else {
            after_sentence_break = false;
            comma_before = raw.ends_with(',');
        }
        index += 1;
    }
    if removed == 0 {
        (text.to_string(), 0)
    } else {
        (normalize_whitespace(&kept.join(" ")), removed)
    }
}

fn simple_number(word: &str) -> Option<i32> {
    Some(match word {
        "zero" => 0,
        "one" => 1,
        "two" => 2,
        "three" => 3,
        "four" => 4,
        "five" => 5,
        "six" => 6,
        "seven" => 7,
        "eight" => 8,
        "nine" => 9,
        "ten" => 10,
        "eleven" => 11,
        "twelve" => 12,
        "thirteen" => 13,
        "fourteen" => 14,
        "fifteen" => 15,
        "sixteen" => 16,
        "seventeen" => 17,
        "eighteen" => 18,
        "nineteen" => 19,
        _ => return None,
    })
}

fn tens_number(word: &str) -> Option<i32> {
    Some(match word {
        "twenty" => 20,
        "thirty" => 30,
        "forty" => 40,
        "fifty" => 50,
        "sixty" => 60,
        "seventy" => 70,
        "eighty" => 80,
        "ninety" => 90,
        _ => return None,
    })
}

fn match_phone_number(tokens: &[String], index: usize) -> Option<(i32, usize)> {
    let first = cleaned_word(&tokens[index]);
    if let Some(tens) = tens_number(&first) {
        if index + 1 < tokens.len() {
            if let Some(ones) = simple_number(&cleaned_word(&tokens[index + 1])) {
                return Some((tens + ones, 2));
            }
        }
    }
    simple_number(&first)
        .or_else(|| tens_number(&first))
        .map(|value| (value, 1))
}

fn is_number_unit(token: &str, value: i32) -> bool {
    let unit = cleaned_word(token);
    unit == "percent" || ((unit == "am" || unit == "pm") && (1..=12).contains(&value))
}

fn normalize_numbers(text: &str) -> String {
    let tokens = words(text);
    let mut rebuilt: Vec<String> = Vec::with_capacity(tokens.len());
    let mut index = 0;
    while index < tokens.len() {
        if let Some((value, consumed)) = match_phone_number(&tokens, index) {
            let after = index + consumed;
            if after < tokens.len() && is_number_unit(&tokens[after], value) {
                let unit = cleaned_word(&tokens[after]);
                if unit == "percent" {
                    rebuilt.push(format!("{value}%"));
                } else {
                    rebuilt.push(format!("{value}{unit}"));
                }
                index = after + 1;
                continue;
            }
        }
        rebuilt.push(tokens[index].clone());
        index += 1;
    }
    rebuilt.join(" ")
}

const PROPER_NOUNS: &[(&str, &str)] = &[
    ("chrome", "Chrome"), ("safari", "Safari"), ("firefox", "Firefox"), ("spotify", "Spotify"), ("whatsapp", "WhatsApp"), ("telegram", "Telegram"),
    ("xcode", "Xcode"), ("photoshop", "Photoshop"), ("figma", "Figma"), ("google", "Google"), ("iphone", "iPhone"), ("ipad", "iPad"),
    ("macbook", "MacBook"), ("bluetooth", "Bluetooth"), ("python", "Python"), ("linux", "Linux"), ("openai", "OpenAI"), ("anthropic", "Anthropic"),
    ("claude code", "Claude Code"), ("claude", "Claude"), ("chatgpt", "ChatGPT"), ("chat gpt", "ChatGPT"), ("gmail", "Gmail"), ("linkedin", "LinkedIn"),
    ("instagram", "Instagram"), ("facebook", "Facebook"), ("github", "GitHub"), ("git hub", "GitHub"), ("gitlab", "GitLab"), ("youtube", "YouTube"),
    ("macos", "macOS"), ("mac os", "macOS"), ("ios", "iOS"), ("wifi", "Wi-Fi"), ("wi-fi", "Wi-Fi"), ("javascript", "JavaScript"), ("java script", "JavaScript"),
    ("typescript", "TypeScript"), ("type script", "TypeScript"), ("postgres", "Postgres"), ("sqlite", "SQLite"), ("vs code", "VS Code"), ("t3 code", "T3 Code"), ("t3", "T3"),
    ("swiftui", "SwiftUI"), ("html", "HTML"), ("css", "CSS"), ("json", "JSON"), ("api", "API"), ("apis", "APIs"), ("url", "URL"), ("urls", "URLs"), ("sql", "SQL"),
    ("ui", "UI"), ("ux", "UX"), ("pdf", "PDF"), ("pdfs", "PDFs"), ("usb", "USB"), ("cpu", "CPU"), ("gpu", "GPU"), ("ai", "AI"), ("llm", "LLM"), ("llms", "LLMs"),
    ("readme", "README"), ("jarvis", "Jarvis"),
    ("monday", "Monday"), ("tuesday", "Tuesday"), ("wednesday", "Wednesday"), ("thursday", "Thursday"), ("friday", "Friday"), ("saturday", "Saturday"), ("sunday", "Sunday"),
    ("january", "January"), ("february", "February"), ("april", "April"), ("june", "June"), ("july", "July"), ("august", "August"),
    ("september", "September"), ("october", "October"), ("november", "November"), ("december", "December"),
    ("i", "I"), ("i'm", "I'm"), ("i've", "I've"), ("i'll", "I'll"), ("i'd", "I'd"),
];

/// Ordinary words that are also names. Only the words around them tell which is meant.
fn capitalize_by_context(text: &str) -> String {
    let named = |pattern: &str, text: &str| -> String {
        rx(pattern).replace_all(text, |found: &fancy_regex::Captures<str>| {
            let whole = found.get(0).map_or("", |m| m.as_str());
            let name = found.get(1).map_or("", |m| m.as_str());
            whole.replacen(name, &upper_first(name), 1)
        }).to_string()
    };
    let text = named(r"(?i)\b(?:in|by|since|until|till|last|next|of|early|late|mid) (may|march)\b(?! (?:be|not|have|to|for|on|in)\b)", text);
    let text = named(r"(?i)\b(may|march)(?= (?:\d{1,4}(?:st|nd|rd|th)?)\b)", &text);
    let text = named(r"(?i)\b\d{1,2}(?:st|nd|rd|th)? (?:of )?(may|march)\b", &text);
    let text = named(r"(?i)\b(?:open|launch|quit|in|on|via|using|from|into|to) (slack|notion|zoom|finder|terminal|docker|notes)\b(?! (?:the|a|an|in|out|into|about|for|of|from|window|command|velocity)\b)", &text);
    let text = named(r"(?i)\b(?:in|using|with|to|from) (rust|swift)\b(?=$|[,.?!]| (?:and|or|code|instead|for|with)\b)", &text);
    named(r"(?i)\b(rust|swift)(?= (?:code|core|app|package|compiler|crate|library|tests?|side|backend|file|files)\b)", &text)
}

fn capitalize(text: &str) -> String {
    let mut out = text.to_string();
    for (spoken, canonical) in PROPER_NOUNS {
        if spoken.len() <= 1 && *spoken != "i" {
            continue;
        }
        // "garden.json" and "api.example.com" stay as they are.
        let pattern = format!(r"(?i)(?<!\w[./])\b{}\b(?![./]\w)", escape(spoken));
        out = replace(&pattern, &out, canonical);
    }
    out = capitalize_by_context(&out);
    let mut rebuilt = String::with_capacity(out.len());
    let mut capitalize_next = true;
    let mut characters = out.chars().peekable();
    while let Some(character) = characters.next() {
        if capitalize_next && character.is_alphabetic() {
            rebuilt.extend(character.to_uppercase());
            capitalize_next = false;
            continue;
        }
        rebuilt.push(character);
        if character.is_alphanumeric() {
            capitalize_next = false;
        } else if ".!?".contains(character) && characters.peek().is_none_or(|next| !next.is_alphanumeric()) || character == '\n' {
            // The dots in "node.js" and "example.com" end nothing.
            capitalize_next = true;
        }
    }
    rebuilt
}

fn ensure_terminal_punctuation(text: &str) -> String {
    let Some(last) = text.chars().last() else {
        return text.to_string();
    };
    if let Some(final_line) = text.split('\n').last() {
        let line = final_line.trim_matches(is_space);
        let numbered = line
            .split_once(". ")
            .is_some_and(|(head, _)| !head.is_empty() && head.chars().all(|c| c.is_ascii_digit()));
        if line.starts_with("- ") || numbered {
            return text.to_string();
        }
    }
    match last {
        '.' | '?' | '!' | '…' => text.to_string(),
        ',' | ';' | ':' => {
            let mut out = text.to_string();
            out.pop();
            out.push('.');
            out
        }
        _ if is_question(text.rsplit(['.', '!', '?', '\n']).next().unwrap_or(text)) => format!("{text}?"),
        _ => format!("{text}."),
    }
}

/// "What am I doing here", "can you check the page", but not "when you are done, close it".
fn is_question(sentence: &str) -> bool {
    has(r"(?i)^\W*(?:(?:and|so|but|okay|ok|hey|also|now|then)[, ]+)*(?:(?:(?:what|why|how|where|when|who|which|whose)|(?:what|which|whose) \w+|how (?:many|much) \w+|how (?:long|often|far|much|many)) (?:is|are|am|was|were|do|does|did|can|could|should|would|will|has|have)\b|(?:what|who|where|how)'s\b|(?:is|are|am|was|were|does|did|can|could|should|would|will|has) (?:i|you|we|they|he|she|it|this|that|there|these|those|the|my|your|our)\b|(?:do|have) (?:i|you|we|they)\b)", sentence)
}

#[uniffi::export]
pub fn format_transcript(raw: String) -> FormattedTranscript {
    let mut text = normalize_whitespace(&raw);
    text = collapse_repeated_phrases(text, 10, 3);
    let (next, duplicates) = collapse_duplicate_runs(&text);
    text = next;
    // First the sounds: they hide "the um the page" and "no uh wait".
    let (next, fillers) = remove_fillers(&text);
    text = next;
    let (next, restarts) = collapse_restarts(&text);
    text = next;
    let (next, resolved, pending) = resolve_self_corrections(&text);
    text = next;
    text = normalize_numbers(&text);
    text = capitalize(&text);
    text = ensure_terminal_punctuation(&text);
    let output_words = word_count(&text);
    FormattedTranscript {
        text,
        filler_removals: fillers + duplicates + restarts,
        correction_resolves: resolved,
        unbounded_corrections: pending,
        output_words,
    }
}

/// Typesets a list whose items were numbered aloud: "first milk second eggs third
/// bread", "point one … point two" or a repeated "bullet". Only the spoken markers
/// and joining words go. Returns None when the speech is not clearly a list.
fn spoken_list(text: &str) -> Option<String> {
    const ORDER: [&str; 10] = ["first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth"];
    const COUNT: [&str; 10] = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"];
    if has(r"(?i)\bparagraph", text) { return None; }
    let count = |word: &str| COUNT.iter().position(|n| *n == word).or_else(|| word.parse::<usize>().ok()?.checked_sub(1));
    // "The first time", "one second" and "zero point one" are not markers.
    let not_after = r"(?i)\b(?:the|an?|my|your|our|his|her|their|its|this|that|some|any|every|each|one|at|for|from|in|on|to|of|very|bullet)\s+$";
    let after_number = r"(?i)\b(?:\d+|zero|oh|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|\w+teen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred|thousand)\s+$";
    let markers = |pattern: &str, minimum: usize, number: &dyn Fn(&str, usize) -> Option<usize>| -> Option<Vec<(usize, usize)>> {
        let mut found = Vec::new();
        for captures in rx(pattern).captures_iter(text).flatten() {
            let whole = captures.get(0)?;
            let before = &text[..whole.start()];
            let whole_is_article = has(r"(?i)^(?:(?:and|so|then) )?(?:the|my) ", whole.as_str());
            if !whole_is_article && has(not_after, before) || whole.as_str().to_lowercase().starts_with("point") && has(after_number, before) { continue; }
            if number(&captures.get(1)?.as_str().to_lowercase(), found.len())? != found.len() { return None; }
            found.push((whole.start(), whole.end()));
        }
        (found.len() >= minimum).then_some(found)
    };
    let last_word = |word: &str, at: usize| matches!(word, "finally" | "lastly").then_some(at);
    let numbered = markers(r"(?i)\b(?:(?:point|bullet point|step|number|item) (?:number )?)(one|two|three|four|five|six|seven|eight|nine|ten|\d+)\b(?! (?:of|in|on|priority|choice|hit|fan|reason)\b)(?:\s+is\b(?:\s+that\b)?)?[,:.]?", 2,
        &|word, _| count(word))
        // "The first point is … the second point is …" says clearly that a list is meant.
        .or_else(|| markers(r"(?i)\b(?:(?:and|so|then) )?(?:the |my )?(first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|last|final) (?:point|item|task|step|thing|bullet)\b(?: (?:is|would be)\b(?: that\b)?)?[,:.]?", 2,
            &|word, at| ORDER.iter().position(|n| *n == word).or_else(|| (at > 0 && matches!(word, "last" | "final")).then_some(at))))
        .or_else(|| markers(r"(?i)\b(first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|finally|lastly)(?:ly)?\b(?! (?:of|time|half|class|person|name|floor|place)\b)(?:\s+(?:point|item)\b)?(?:\s+is\b)?[,:.]?", 3,
            &|word, at| ORDER.iter().position(|n| *n == word).or_else(|| last_word(word, at))));
    // "One, fix the page. Two, add tests. Three, …" as the speech model writes a pause after each number.
    let numbered = numbered.or_else(|| markers(r"(?i)(?:^|(?<=[.,!?:;] ))(one|two|three|four|five|six|seven|eight|nine|ten|\d)[,:.](?= )", 3, &|word, _| count(word)));
    let bullets = numbered.is_none();
    let found = numbered.or_else(|| markers(r"(?i)\b(?:next |new |another )?(bullet)(?: point)?\b[,:.]?", 2, &|_, at| Some(at)))?;

    let joined = |part: &str| {
        let part = part.trim_matches(|c: char| is_space(c) || ",;:".contains(c));
        // A dash on its own is punctuation, but "-5" is a number.
        let part = replace(r"^(?:[-–—,;:]+(?:\s+|$))+|(?:\s*[-–—,;:]+)+$", part, "");
        replace(r"(?i)[,;]?\s+(?:and|then|and then)$", &part, "").trim_end_matches(|c: char| is_space(c) || ",;".contains(c)).to_string()
    };
    let sentence = |part: &str| rx(r"[.!?]\s").find(part).ok().flatten().map(|m| m.start() + 1);
    let mut items: Vec<String> = found.iter().enumerate()
        .map(|(at, (_, end))| joined(&text[*end..found.get(at + 1).map_or(text.len(), |next| next.0)])).collect();
    // One sentence for each item means that what follows the last one is not part of it.
    let last = items.len() - 1;
    let after = if items[..last].iter().all(|item| sentence(item).is_none()) { sentence(&items[last]) } else { None };
    let rest = after.map(|at| items[last].split_off(at).trim().to_string());

    let mut lines = Vec::new();
    let intro = joined(&text[..found[0].0]);
    if !intro.is_empty() {
        lines.push(if intro.ends_with(['.', '!', '?']) { intro } else { intro + ":" });
    }
    for (at, item) in items.iter().enumerate() {
        let item = if sentence(item).is_none() { item.trim_end_matches('.') } else { item };
        if !item.chars().any(char::is_alphanumeric) { return None; }
        let word = item.split_whitespace().next()?;
        let mut item = item.to_string();
        if word.trim_end_matches(',').chars().all(char::is_alphabetic) && !word.chars().any(char::is_uppercase) {
            let first = item.remove(0);
            item.insert_str(0, &first.to_uppercase().to_string());
        }
        lines.push(if bullets { format!("- {item}") } else { format!("{}. {item}", at + 1) });
    }
    lines.extend(rest);
    Some(lines.join("\n"))
}

/// Words that open a phrase only because the speaker paused there. Names keep their capital.
const JOINS: &[&str] = &[
    "a", "an", "the", "and", "or", "but", "so", "to", "of", "in", "on", "at", "for", "from", "with", "by", "as", "if", "that", "which", "who", "when", "where",
    "while", "because", "then", "than", "like", "is", "are", "was", "be", "not", "it", "its", "this", "these", "those", "there", "we", "you", "they", "he", "she",
    "my", "your", "our", "their", "also", "just", "make", "add", "use", "should", "would", "could", "can", "will", "do", "does", "what", "how", "why", "into", "about",
    "after", "before", "until", "without", "all", "some", "any", "each", "only", "even", "instead", "please",
];

/// The phrases of one dictation as a single text. Each phrase ends where the speaker paused, and the speech model
/// puts a stop there. Those stops are only kept where `mark` finds one too; without `mark` they stay.
pub(crate) fn join_phrases(parts: &[String], mark: impl FnOnce(&str) -> Option<String>) -> String {
    let parts: Vec<String> = parts.iter().map(|part| collapse_restarts(&remove_fillers(&normalize_whitespace(part)).0).0).filter(|part| part.chars().any(char::is_alphanumeric)).collect();
    // (word, whether the phrase ends after it and its stop came from the pause)
    let mut all: Vec<(String, bool)> = Vec::new();
    for (at, part) in parts.iter().enumerate() {
        let list = words(part);
        for (index, word) in list.iter().enumerate() {
            let pause = index + 1 == list.len() && at + 1 < parts.len() && !word.ends_with(['?', '!', ':']);
            all.push((word.clone(), pause));
        }
    }
    let plain = all.iter().map(|(word, _)| cleaned_end(word).to_lowercase()).collect::<Vec<_>>().join(" ");
    let marks = all.iter().filter(|(word, _)| word.ends_with(['.', ',', '?', '!', ';', ':'])).count();
    // Hardly any marks: the speech model heard no pauses, so the whole text needs them.
    let sparse = all.len() > 25 && marks * 25 < all.len();
    let proposed: Option<Vec<String>> = mark(&plain).map(|text| words(&text)).filter(|list| list.len() == all.len());
    let mut out: Vec<String> = Vec::with_capacity(all.len());
    for index in 0..all.len() {
        let (word, pause) = &all[index];
        let base = cleaned_end(word);
        let own = &word[base.len()..];
        let offered = proposed.as_ref().map(|list| &list[index][cleaned_end(&list[index]).len()..]);
        let end = match offered {
            Some(offered) if *pause => offered,
            Some(offered) if sparse && own.is_empty() => offered,
            _ if *pause && own.is_empty() => if index > 0 { "." } else { "" },
            _ => own,
        };
        let mut word = base.to_string();
        // The pause is no longer a sentence end, so its next word needs no capital.
        if index > 0 && all[index - 1].1 && !out[index - 1].ends_with(['.', '?', '!']) && (JOINS.contains(&cleaned_word(base).as_str())
            || base.chars().skip(1).all(char::is_lowercase) && proposed.as_ref().is_some_and(|list| !list[index].starts_with(char::is_uppercase))) { word = word.to_lowercase(); }
        if sparse && proposed.as_ref().is_some_and(|list| list[index].starts_with(char::is_uppercase)) && base.chars().all(char::is_lowercase) { word = upper_first(&word); }
        out.push(word + end);
    }
    let text = format_transcript(out.join(" ")).text;
    format_spoken_list(text.clone()).unwrap_or(text)
}

fn cleaned_end(word: &str) -> &str { word.trim_end_matches(['.', ',', '?', '!', ':', ';']) }

/// Lays out what was said aloud: numbered points, bullets, "new line" and "new paragraph".
/// Returns None when the speech asks for no layout.
#[uniffi::export]
pub fn format_spoken_list(text: String) -> Option<String> {
    // "Add a new line here" talks about one.
    let breaks = rx(r"(?i)(?<!\ba )(?<!\bthe )(?<!\bthis )(?<!\beach )(?<!\bevery )(?<!\bone )(?<!\badd )(?<!\bon )(?<!\bin )(?<!\bto )(?<!\bper )(?<!\bno )\b(new paragraph|next paragraph|new line|next line)\b(?! (?:character|characters|of|is|in|at|after|before|should|should|between|and)\b)[,:.]?\s*");
    let (mut out, mut from, mut found) = (String::new(), 0, false);
    let mut add = |part: &str, out: &mut String| {
        let part = part.trim_matches(|c: char| is_space(c) || ",;".contains(c));
        let listed = spoken_list(part);
        found |= listed.is_some();
        out.push_str(&listed.unwrap_or_else(|| ensure_terminal_punctuation(&upper_first(part))));
    };
    let mut broken = false;
    for mark in breaks.captures_iter(&text).flatten() {
        let (whole, kind) = (mark.get(0)?, mark.get(1)?);
        if !text[from..whole.start()].chars().any(char::is_alphanumeric) || !text[whole.end()..].chars().any(char::is_alphanumeric) { continue; }
        add(&text[from..whole.start()], &mut out);
        out.push_str(if kind.as_str().to_lowercase().ends_with("paragraph") { "\n\n" } else { "\n" });
        (from, broken) = (whole.end(), true);
    }
    if broken { add(&text[from..], &mut out); } else { out = spoken_list(&text)?; found = true; }
    (found || broken).then_some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn formatted(raw: &str) -> String {
        format_transcript(raw.to_string()).text
    }

    #[test]
    fn duplicate_words_and_sentence_boundaries() {
        assert_eq!(formatted("the the dog barks"), "The dog barks.");
        assert_eq!(formatted("do it. do it again"), "Do it. Do it again.");
    }

    #[test]
    fn decoder_repetition_keeps_one_copy_and_preserves_surrounding_text() {
        let run = "API. API, API ".repeat(7) + "API API.";
        assert_eq!(
            formatted(&format!("check the {run} then send the results")),
            "Check the API. Then send the results."
        );
        assert_eq!(
            formatted(&format!("check the {} today", "API key ".repeat(23))),
            "Check the API key today."
        );
        assert_eq!(formatted("Yes. Yes. We should check the API today."), "Yes. Yes. We should check the API today.");
        assert_eq!(formatted("The API talks to a separate API."), "The API talks to a separate API.");
    }

    #[test]
    fn fillers_keep_verbs() {
        assert_eq!(formatted("I like it"), "I like it.");
        assert_eq!(formatted("um so we should uh go then"), "So we should go then.");
        assert_eq!(formatted("so, like, go now"), "So go now.");
        assert_eq!(
            formatted("the plan was, you know, ambitious, basically unworkable"),
            "The plan was ambitious, unworkable."
        );
        assert_eq!(formatted("wait, it is like this"), "Wait, it is like this.");
    }

    #[test]
    fn self_corrections_match_swift() {
        let out = format_transcript("push the release tuesday, no wait wednesday".into());
        assert_eq!(out.text, "Push the release Wednesday.");
        assert_eq!(out.correction_resolves, 1);
        assert_eq!(formatted("after lunch, meet tuesday no wait wednesday at noon"), "After lunch, meet Wednesday at noon.");
        let out = format_transcript("ask maya no wait rohan".into());
        assert_eq!(out.text, "Ask maya no wait rohan.");
        assert_eq!(out.unbounded_corrections, 1);
        assert_eq!(
            formatted("lovely weather. buy apples, or rather pears"),
            "Lovely weather. Buy pears."
        );
        assert_eq!(
            formatted("meet tuesday, scratch that"),
            "Meet Tuesday, scratch that."
        );
        assert_eq!(
            formatted("use the blue one, i mean, the dark one"),
            "Use the blue one the dark one."
        );
    }

    #[test]
    fn numbers_only_with_units() {
        assert_eq!(formatted("raise the limit twenty five percent"), "Raise the limit 25%.");
        assert_eq!(formatted("call me three pm"), "Call me 3pm.");
        assert_eq!(
            formatted("we printed five thousand pages"),
            "We printed five thousand pages."
        );
    }

    #[test]
    fn capitalization_and_punctuation() {
        assert_eq!(formatted("what am i doing here"), "What am I doing here?");
        assert_eq!(
            formatted("please open chrome and spotify"),
            "Please open Chrome and Spotify."
        );
        assert_eq!(formatted("open the window,"), "Open the window.");
        assert_eq!(
            formatted("um so, basically, we should, you know, move the the standup to ten am"),
            "So we should move the standup to 10am."
        );
    }

    #[test]
    fn readme_cases() {
        assert_eq!(
            formatted("i, actually, like the slower version and the new theme is twenty five percent faster"),
            "I like the slower version and the new theme is 25% faster."
        );
        assert_eq!(
            formatted("also meet thursday no wait friday to review it"),
            "Also meet Friday to review it."
        );
        assert_eq!(
            formatted("Can we meet Friday? No, wait. Monday is a holiday."),
            "Can we meet Friday? No, wait. Monday is a holiday."
        );
        assert_eq!(formatted("um open chrome please"), "Open Chrome please.");
        assert_eq!(formatted("the the dog"), "The dog.");
    }

    #[test]
    fn held_sounds_and_restarts_go() {
        assert_eq!(formatted("Umm, so the uhh page is, ah, broken."), "So the page is broken.");
        assert_eq!(formatted("I want to, I want to fix the, the login page"), "I want to fix the login page.");
        assert_eq!(formatted("fix it um. then we go"), "Fix it. Then we go.");
        assert_eq!(formatted("the um the page and the uh no wait the button"), "The page and the no wait the button.");
        for same in ["The gap is 5 mm wide.", "He went to the ER today.", "Yes. Yes. We go."] { assert_eq!(formatted(same), same); }
    }

    #[test]
    fn names_and_ordinary_words() {
        assert_eq!(formatted("you may want to take notes and march on"), "You may want to take notes and march on.");
        assert_eq!(formatted("we ship in may or on march 3"), "We ship in May or on March 3.");
        assert_eq!(formatted("put it in notes and zoom in on the rust code"), "Put it in Notes and zoom in on the Rust code.");
        assert_eq!(formatted("push the java script to git hub with claude code in vs code"), "Push the JavaScript to GitHub with Claude Code in VS Code.");
        assert_eq!(formatted("the node.js server and v2.5 of the api"), "The node.js server and v2.5 of the API.");
        assert_eq!(formatted("save the json in garden.json"), "Save the JSON in garden.json.");
        assert_eq!(formatted("can you check the page"), "Can you check the page?");
        assert_eq!(formatted("when you are done close the page"), "When you are done close the page.");
    }

    #[test]
    fn phrases_cut_at_pauses_become_sentences_again() {
        let said = |parts: &[&str], marks: Option<&str>| join_phrases(&parts.iter().map(|p| p.to_string()).collect::<Vec<_>>(), |_| marks.map(str::to_string));
        let parts = ["I want um you to fix.", "The login page.", "It is uh broken on.", "Small screens."];
        assert_eq!(said(&parts, Some("I want you to fix the login page. It is broken on small screens.")), "I want you to fix the login page. It is broken on small screens.");
        assert_eq!(said(&parts, None), "I want you to fix. The login page. It is broken on. Small screens.");
        assert_eq!(said(&["Is it ready?", "Sam said", "yes"], Some("is it ready Sam said yes")), "Is it ready? Sam said yes.");
        assert_eq!(said(&["Things to do.", "Point one.", "Fix the page.", "Point two.", "Um.", "Add tests."], Some("things to do. point one fix the page. point two add tests.")),
            "Things to do.\n1. Fix the page\n2. Add tests");
        assert_eq!(said(&[], None), "");
    }

    #[test]
    fn spoken_layout() {
        assert_eq!(listed("The first point is that the page is slow. The second point is the colours.").as_deref(), Some("1. The page is slow\n2. The colours"));
        assert_eq!(listed("do these things step one open the page step two click save").as_deref(), Some("Do these things:\n1. Open the page\n2. Click save"));
        assert_eq!(listed("One, fix the page. Two, add tests. Three, ship it.").as_deref(), Some("1. Fix the page\n2. Add tests\n3. Ship it"));
        assert_eq!(listed("bullet point fix the page next bullet point add tests").as_deref(), Some("- Fix the page\n- Add tests"));
        assert_eq!(listed("Dear Sam, new line, thanks for the help. New paragraph. See you soon.").as_deref(), Some("Dear Sam.\nThanks for the help.\n\nSee you soon."));
        for text in ["add a new line after the title", "he is number one and she is number two in the race", "remove the new line character", "turn the page to step one"] { assert_eq!(listed(text), None, "{text}"); }
    }

    fn listed(raw: &str) -> Option<String> { format_spoken_list(formatted(raw)) }

    #[test]
    fn numbered_speech_becomes_a_list() {
        let buy = "Things to buy:\n1. Milk\n2. Eggs\n3. Bread";
        assert_eq!(listed("things to buy first milk second eggs third bread").as_deref(), Some(buy));
        assert_eq!(listed("Things to buy. First, milk. Second, eggs. And third, bread.").as_deref(), Some("Things to buy.\n1. Milk\n2. Eggs\n3. Bread"));
        assert_eq!(listed("things to buy firstly milk secondly eggs and finally bread").as_deref(), Some(buy));
        assert_eq!(listed("three updates point one the build is green point two staging is down point three we ship friday").as_deref(),
                   Some("Three updates:\n1. The build is green\n2. Staging is down\n3. We ship Friday"));
        assert_eq!(listed("for the trip bullet sunscreen bullet a charger bullet point a hat").as_deref(), Some("For the trip:\n- Sunscreen\n- A charger\n- A hat"));
        assert_eq!(listed("First, milk. Second, eggs. Third, bread. Call me when you are done.").as_deref(),
                   Some("1. Milk\n2. Eggs\n3. Bread\nCall me when you are done."));
        assert_eq!(listed("First, build it. It takes a while. Second, test it. Third, ship it. Then rest.").as_deref(),
                   Some("1. Build it. It takes a while.\n2. Test it\n3. Ship it. Then rest."));
    }

    #[test]
    fn list_items_keep_their_own_words() {
        assert_eq!(format_spoken_list("first -5 second -12 third -3".into()).as_deref(), Some("1. -5\n2. -12\n3. -3"));
        assert_eq!(format_spoken_list("First - milk, second - eggs, third - bread -".into()).as_deref(), Some("1. Milk\n2. Eggs\n3. Bread"));
        assert_eq!(listed("first itemized bills second pointillism third point the way").as_deref(),
                   Some("1. Itemized bills\n2. Pointillism\n3. The way"));
        assert_eq!(listed("We need two things. Point one, milk. Point two, eggs.").as_deref(), Some("We need two things.\n1. Milk\n2. Eggs"));
    }

    #[test]
    fn ordinary_speech_is_never_a_list() {
        for text in [
            "i need milk eggs and bread", "first snow of the year today", "first milk second eggs",
            "the first time i saw it and the second time i loved it and the third time i cried",
            "wait a second i was first and he was third", "third we ship second we test first we build",
            "first paragraph one second paragraph two third paragraph three",
            "give this to me as bullet points milk eggs", "at that point one of us left and at this point two came back",
            "zero point one is low and zero point two is high", "version 2 point one then 2 point two", "twenty five point one and twenty five point two",
            "first of all thank you second of all sorry third of all bye", "first second third",
        ] {
            assert_eq!(listed(text), None, "{text}");
        }
    }
}
