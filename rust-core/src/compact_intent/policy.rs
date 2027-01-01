//! The compact planner, used unless `JARVIS_INTENT_MODEL=t5`. Preserve exact desktop commands. Ambiguous lexical
//! hits and chains go to the calibrated parser, never to a partial fallback.
use super::{features, fields};
use crate::text_policy::{captures, has, replace};
use crate::{
    command_policy::{self, PlanPreparation},
    desktop, local_search, speech_policy, system_volume, workspace, MediaAction,
    PlannedAction as A, SafetyVerdict,
};

pub(crate) fn enabled() -> bool {
    // A model folder of one's own holds a T5 model.
    std::env::var_os("JARVIS_INTENT_MODEL_DIR").is_none()
        && !std::env::var("JARVIS_INTENT_MODEL")
            .is_ok_and(|name| matches!(name.to_lowercase().as_str(), "t5" | "off" | "0" | "false"))
}

/// What the exact commands make of one step that the model left open: Jarvis's own
/// controls and plain music requests such as "play". Loose word rules stay out.
pub(crate) fn exact(text: &str) -> Option<Vec<A>> {
    if !enabled() || speech_policy::guard(text).is_some() || features::split(text).len() != 1 {
        return None;
    }
    let plan = command_policy::prepare_command_plan(text.into());
    let actions = plan.actions.filter(|actions| !actions.is_empty())?;
    let fits = match plan.branch.as_str() {
        "native" | "native_search" | "workspace" | "local" => {
            !actions.iter().any(|a| matches!(a, A::AiQuery { .. }))
        }
        "rule" => actions.iter().all(|a| matches!(a, A::MediaControl { .. })),
        _ => false,
    };
    fits.then_some(actions)
}

fn native_workspace(text: &str) -> Option<A> {
    let verb = r"(?i)^(?:give me|bring up|pull up|spin up|pop open|pop out|spawn|launch|start|jump into|load|go to|show me) ";
    let text = replace(verb, text, "open ");
    let text = replace(
        r"(?i)\b(?:a fresh|another|an extra|a second|a separate|a blank|a knew)\b",
        &text,
        "a new",
    );
    let text = replace(r"(?i)\b(?:inside|using)\b", &text, "in");
    let text = replace(r"(?i)\bworkspace\b", &text, "project");
    workspace::parse(&text).map(|command| A::Workspace { command })
}

/// Resolve native-only fields from the original clause. These normalizations
/// never invent a path, a project root, or an installed app.
pub(crate) fn native_slot(text: &str, label: &str) -> Option<A> {
    let text = fields::clean(text);
    match label {
        "settings.open" => {
            let target = captures(
                r"(?i)^(?:open|show|bring up|pull up|go to|go into|jump to|jump over to|pop open|let me see|take me to|take me into|head to|switch to|visit|launch|display) (?:me )?(?:the )?(.+?) (?:settings|preferences|pane)(?: panel| pane| page)?$",
                text,
            )?;
            let pane = command_policy::settings(&format!("open {} settings", target[0]))?;
            Some(A::OpenSettings { pane })
        }
        "files.result" => {
            let t = replace(r"(?i)^(?:pop open|pull up|bring up|launch) ", text, "open ");
            let t = replace(
                r"(?i)^(?:show me|show) (?:the )?(?:file |search )?(?:result|item) (?:number )?([0-9]+) in finder$",
                &t,
                "reveal $1",
            );
            let t = replace(
                r"(?i) (?:from|of|in) (?:the |my )?(?:search |file )?results?$",
                &t,
                "",
            );
            let t = replace(
                r"(?i) (?:the )?(?:item|result|file) (?:number )?#?",
                &t,
                " ",
            );
            local_search::selection(&t).map(|selection| A::FileResult { selection })
        }
        "files.search" => {
            let t = replace(
                r"(?i)^(?:hunt through|dig through|look through|scan through|scan|look inside) (my files|downloads|documents|finder) for ",
                text,
                "search $1 for ",
            );
            local_search::search(&t).map(|request| A::SearchFiles { request })
        }
        "media.shuffle" => {
            if let Some(a) = command_policy::shuffle_action(text) {
                return Some(a);
            }
            let off = has(
                r"(?i)^(?:(?:don['’]?t|do not) shuffle(?: (?:my |the )?(?:playlist|music|songs))?|(?:turn off|disable|stop) shuffle(?: playback| mode)?|switch shuffle mode off)$",
                text,
            );
            let on = has(
                r"(?i)^(?:mix (?:up )?(?:the |my )?(?:playback order|queue|tracks|songs|music)(?: up| with shuffle)?|randomi[sz]e playback|(?:turn on|enable) shuffle(?: mode| playback)?|(?:turn|switch) shuffle (?:playback|mode) on|play in random order)$",
                text,
            );
            (off || on).then_some(A::MediaControl {
                action: MediaAction::SetShuffle { enabled: on },
            })
        }
        "app.new_window" | "app.new_tab" | "project.open" => native_workspace(text),
        "chat.play_message" => desktop::spoken_message(text),
        _ => None,
    }
}

/// A learned volume intent is a nomination. Require a source noun, the
/// direction (or explicit absolute level), and independently resolved amount.
pub(crate) fn volume(text: &str, name: &str) -> Option<A> {
    use crate::VolumeAction as V;
    let raw = fields::clean(text);
    if let Some(v) = system_volume::parse(raw) {
        return Some(v);
    }
    let t = raw.to_ascii_lowercase();
    if has(
        r"\b(?:spotify|microphone|mic|input|video|headphones|app|song|track|call|alarm|ringer|voice|why|explain|if|and|then)\b|[-+]\d|\d[.,]\d",
        &t,
    ) || !has(
        r"\b(?:mac|laptop|computer|volume|vol ume|volum|vol you me|audio|sound|loudness|speakers?|louder|quieter|mute|unmute|silent)\b",
        &t,
    ) {
        return None;
    }
    let n = fields::number(raw);
    if n.is_none() && has(r"\d", &t) || n.is_some_and(|n| !(0..=100).contains(&n)) {
        return None;
    }
    let by = n.unwrap_or(10);
    let action = match name {
        "volume.mute"
            if has(r"\b(?:mute|silence|silent|shush|off|cut|kill|quiet)\b", &t)
                && !has(r"\b(?:off mute|un mute|back|restore|again)\b", &t) =>
        {
            V::Mute
        }
        "volume.unmute"
            if has(
                r"\b(?:unmute|un mute|unsilence|undo mute|off mute|back|restore|again|on|enable|stop muting)\b",
                &t,
            ) =>
        {
            V::Unmute
        }
        "volume.set"
            if has(
                r"\b(?:at|to|on|set|level|volume|sound|audio|full|half|maximum)\b",
                &t,
            ) =>
        {
            V::SetLevel { level: n? }
        }
        "volume.up"
            if has(
                r"\b(?:raise|boost|louder|higher|lift|increase|more|bump|up|crank|push)\b",
                &t,
            ) =>
        {
            V::Increase { by }
        }
        "volume.down"
            if has(
                r"\b(?:lower|reduce|drop|softer|quieter|less|down|back|cut|decrease|soften|off)\b",
                &t,
            ) =>
        {
            V::Decrease { by }
        }
        _ => return None,
    };
    Some(A::VolumeControl { action })
}

pub(crate) fn prepare(raw: &str) -> PlanPreparation {
    let text = fields::clean(raw);
    let parts = features::split(raw);
    let ready = |actions: Vec<A>| PlanPreparation {
        text: raw.into(),
        actions: Some(actions),
        branch: "native".into(),
        verb_count: 0,
    };
    let learned = || PlanPreparation {
        text: raw.into(),
        actions: None,
        branch: "learned".into(),
        verb_count: parts.len() as u32,
    };
    // Keep exact controls out of statistical inference. Never let a single
    // keyword in one clause consume a later action.
    if parts.len() == 1 {
        if let Some((engine, query)) = speech_policy::web(text) {
            return ready(vec![A::SearchWeb {
                engine: engine.into(),
                query,
            }]);
        }
        if fields::indirect(raw) {
            return learned();
        }
        if let Some(a) = system_volume::parse(text) {
            return ready(vec![a]);
        }
        if let Some(action) = desktop::display_level(text) {
            return ready(vec![A::DisplayControl { action }]);
        }
        if let Some(a) =
            native_slot(text, "settings.open").or_else(|| native_slot(text, "files.result"))
        {
            return ready(vec![a]);
        }
        if has(r"(?i)\b(?:project|workspace|window|tab)\b", text) {
            if let Some(a) = native_workspace(text) {
                return ready(vec![a]);
            }
        }
        if has(
            r"(?i)\b(?:newest|oldest|latest|earliest|largest|biggest|how many|list|count|recent|heaviest|folders|subfolders|total size|take up)\b",
            text,
        ) && has(
            r"(?i)\b(?:downloads|desktop|documents|pictures|movies|music|home folder)\b",
            text,
        ) {
            return learned();
        }
        if has(
            r"(?i)^(?:open|launch|close|quit|show|bring up|pull up|go to|start|exit|play|search|find me|look up) ",
            text,
        ) && (fields::disambiguate("", text) != ""
            || has(
                r"(?i)\b(?:folder|directory|playlist|song|track|tune|search|play|album|find me|look up)\b",
                text,
            ))
        {
            return learned();
        }
    }
    if let Some(actions) = desktop::plan(raw) {
        if actions.len() >= parts.len()
            && actions.iter().all(|a| {
                matches!(a, A::Desktop { .. } | A::FileTask { .. } | A::App { .. })
                    && matches!(crate::validate_action(a), SafetyVerdict::Allowed)
            })
        {
            return ready(actions);
        }
    }
    if parts.len() == 1 {
        if let Some(action) = native_slot(text, "files.search") {
            return ready(vec![action]);
        }
    }
    learned()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::VolumeAction as V;

    #[test]
    fn bind_native_slots_using_source_words() {
        assert!(
            matches!(native_slot("bring up the Bluetooth preferences", "settings.open"),Some(A::OpenSettings {pane}) if pane=="bluetooth")
        );
        assert!(matches!(
            native_slot("spin up another window in Terminal", "app.new_window"),
            Some(A::Workspace { .. })
        ));
        assert!(
            matches!(native_slot("show me result number 6 in Finder", "files.result"),Some(A::FileResult {selection}) if selection.index==6)
        );
        assert_eq!(
            volume("nudge the audio up by 17", "volume.up"),
            Some(A::VolumeControl {
                action: V::Increase { by: 17 }
            })
        );
        for text in [
            "increase microphone volume",
            "drop volume by -15",
            "lower volume by 101",
            "volume up in Spotify",
            "turn up the brightness",
        ] {
            assert_eq!(volume(text, "volume.up"), None, "{text}");
        }
    }

    #[test]
    fn preserve_chains_before_loose_rules() {
        for text in [
            "open Finder and count folders in downloads",
            "set brightness to 25 then mute the speakers",
            "play some music then search Wikipedia for tulips",
        ] {
            let prep = prepare(text);
            assert!(prep.actions.is_none(), "{text}");
            assert_eq!(prep.verb_count, 2);
        }
    }
}
