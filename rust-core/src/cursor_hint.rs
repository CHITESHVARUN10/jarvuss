//! A partial may suggest a destination for the drawn pointer. Only the final
//! command planner is allowed to produce a click, drag or keyboard action.
use crate::desktop::DesktopCommand;
use crate::text_policy::{captures, has, replace};

#[uniffi::export]
pub fn cursor_hint(raw: String) -> Option<DesktopCommand> {
    if raw.len() > 256 {
        return None;
    }
    let clean = replace(
        r"(?i)^(?:(?:hey )?jarvis[, ]+)?(?:(?:please|now|can you|could you|okay|ok)[, ]+)?",
        raw.trim(),
        "",
    );
    let text = clean.trim().trim_end_matches(['.', '!', '?']);
    if has(
        r"(?i)\b(?:don['’]?t|do not|never|cancel|stop|wait|not|avoid|and|then|or|but|instead)\b",
        text,
    ) {
        return None;
    }
    if let Some(g) = captures(
        r"^(?:move|put|send)(?: (?:the|my|your))? (?:cursor|pointer) to(?: the)? (top left|top right|bottom left|bottom right|top|bottom|left|right|center)(?: (?:corner|side|edge))?(?: of (?:the|this) (window|screen|display))?$",
        text,
    ) {
        return Some(DesktopCommand {
            op: "cursor.move".into(),
            target: g[0].to_lowercase(),
            place: g[1].to_lowercase(),
            value: 0,
        });
    }
    let g = captures(
        r"^(?:click|tap|press|point(?: at| to)?)(?: on)?(?: the)? (.{1,50}?)(?: (button|link|tab|field|icon|checkbox|toggle|menu))?$",
        text,
    )?;
    let target = g[0].trim();
    if target.chars().count() < 2
        || has(
            r"(?i)^(?:it|that|this|there|here|one|button|link|icon|field|first|second|third|fourth|fifth|last|next|\d+)$",
            target,
        )
    {
        return None;
    }
    Some(DesktopCommand {
        op: "ui.point".into(),
        target: target.into(),
        place: g[1].to_lowercase(),
        value: 0,
    })
}
