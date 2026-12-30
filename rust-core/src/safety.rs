//! Port of Swift `SafetyGuard` — pre-execution validation.
//! Same blocklists, same verdicts, no new behavior.

use regex::Regex;
use std::sync::OnceLock;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum SafetyVerdict {
    Allowed,
    Blocked { reason: String },
    InstallPreview { command: String, source: String },
}

fn destructive_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"\b(delete|remove|rm|trash|format|wipe|erase|overwrite|shred|truncate|mkfs|fdisk)\b")
            .expect("destructive regex")
    })
}

fn install_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"\b(install|brew install|npm install|pip install|gem install|cargo add|yarn add|pod install|apt-get|yum|dnf)\b")
            .expect("install regex")
    })
}

fn sudo_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"\bsudo\b|\bsu\b|runas").expect("elevated privilege regex"))
}

pub const PROTECTED_PATHS: &[&str] = &[
    "/System",
    "/Library",
    "/private",
    "/usr",
    "/bin",
    "/sbin",
    "/etc",
    "/var",
    "/root",
    "/Applications/Utilities",
];

fn extract_package_name(lower: &str) -> Option<String> {
    for pattern in ["brew install ", "npm install ", "pip install ", "install "] {
        if let Some(idx) = lower.find(pattern) {
            let rest = lower[idx + pattern.len()..]
                .split_whitespace()
                .next()
                .unwrap_or("")
                .to_string();
            if !rest.is_empty() {
                return Some(rest);
            }
        }
    }
    None
}

fn run_checks(lower: &str, original: &str) -> SafetyVerdict {
    // 1. sudo — permanent block
    if sudo_re().is_match(lower) {
        return SafetyVerdict::Blocked {
            reason: "Elevated-privilege commands (sudo/su) are permanently disabled for safety.".to_string(),
        };
    }
    // 2. Destructive operations
    if destructive_re().is_match(lower) {
        return SafetyVerdict::Blocked {
            reason: "Destructive operations (delete/remove/format) are disabled.".to_string(),
        };
    }
    // 3. Install commands — preview only
    if install_re().is_match(lower) {
        let pkg = extract_package_name(lower).unwrap_or_else(|| original.to_string());
        return SafetyVerdict::InstallPreview {
            command: format!("install {pkg}"),
            source: "Requires face auth + confirmation (not yet active)".to_string(),
        };
    }
    // 4. Protected system paths
    for protected in PROTECTED_PATHS {
        if lower.contains(&protected.to_lowercase()) {
            return SafetyVerdict::Blocked {
                reason: format!("Access to '{protected}' is restricted."),
            };
        }
    }
    SafetyVerdict::Allowed
}

/// Validate a raw text command before it enters the pipeline.
pub fn validate_raw(command: &str) -> SafetyVerdict {
    run_checks(&command.to_lowercase(), command)
}

/// For requests that go to the assistant. It has no shell and no file access,
/// and Jarvis asks before it deletes, sends or pays. So only requests that name
/// commands, files, disks or apps are stopped, not "remove the last word".
#[uniffi::export]
pub fn request_safety(raw: String) -> SafetyVerdict {
    static SHELL: OnceLock<Regex> = OnceLock::new();
    static LOSS: OnceLock<Regex> = OnceLock::new();
    static STORED: OnceLock<Regex> = OnceLock::new();
    static PACKAGE: OnceLock<Regex> = OnceLock::new();
    let verdict = crate::command_policy::command_safety(raw.clone());
    static PLACE: OnceLock<Regex> = OnceLock::new();
    let lower = raw.to_lowercase();
    // The normal commands do not know these words, so they never ask about them.
    let unknown = ["destroy", "overwrite", "shred"].iter().any(|word| lower.contains(word));
    if matches!(verdict, SafetyVerdict::Allowed) && !unknown { return verdict; }
    // "The last word in this app" is about the word.
    let lower = PLACE.get_or_init(|| Regex::new(r"\b(in|on|from|inside) (this|the|that) (app|application)\b").expect("place regex")).replace_all(&lower, "").into_owned();
    let is = |cell: &'static OnceLock<Regex>, pattern: &str| cell.get_or_init(|| Regex::new(pattern).expect("request regex")).is_match(&lower);
    if sudo_re().is_match(&lower) || is(&SHELL, r"\b(rm|rmdir|mkfs|fdisk|shred|truncate|diskutil|chmod|chown|killall)\b|\bdd if=") {
        return SafetyVerdict::Blocked { reason: "Jarvis does not run Terminal commands that delete or change files.".into() };
    }
    if is(&LOSS, r"\b(delete|remove|trash|format|wipe|erase|overwrite|destroy|clear)\b")
        && is(&STORED, r"\b(files?|folders?|director(y|ies)|disks?|drives?|volumes?|partitions?|ssd|desktop|downloads|documents|library|system|mac|macbook|computer|laptop|apps?|applications?|backups?|repos?|repository|database|terminal)\b|~/|(^|\s)/\w|\w\.(pdf|docx?|xlsx?|pptx?|txt|md|zip|png|jpe?g|mov|mp4|swift|rs|py|js|ts|json|app|dmg)\b") {
        return SafetyVerdict::Blocked { reason: "Jarvis does not delete files, folders or apps this way. Say “move resume.pdf in Downloads to the Trash” for one file.".into() };
    }
    if is(&PACKAGE, r"\b(brew|npm|pip3?|gem|cargo|yarn|pnpm|pod|apt|apt-get|yum|dnf) (install|add)\b") { return verdict; }
    match PROTECTED_PATHS.iter().find(|path| lower.contains(&path.to_lowercase())) {
        Some(path) => SafetyVerdict::Blocked { reason: format!("Access to '{path}' is restricted.") },
        None => SafetyVerdict::Allowed,
    }
}

/// Validate a single planned action before it executes.
pub fn validate_action(action: &crate::PlannedAction) -> SafetyVerdict {
    use crate::PlannedAction as A;
    match action {
        A::Workspace { command } => run_checks(&command.project.to_lowercase(), &command.project),
        A::OpenUrlInBrowser { url, .. } => validate_action(&A::OpenUrl { url: url.clone() }),
        A::FileQuery { query } => check_path(&query.folder),
        A::SearchFiles { .. } | A::FileResult { .. } | A::OpenSettings { .. } => SafetyVerdict::Allowed,
        A::OpenApp { name } | A::CloseApp { name } => run_checks(&name.to_lowercase(), name),
        A::SystemInfo { .. } | A::MediaControl { .. } | A::VolumeControl { .. } => {
            SafetyVerdict::Allowed
        }
        A::DisplayControl { .. } => SafetyVerdict::Allowed,
        // Destructive ones ask on screen before they run.
        A::Desktop { .. } | A::FileTask { .. } | A::App { .. } => SafetyVerdict::Allowed,
        A::OpenUrl { url } => {
            if url.to_lowercase().starts_with("file://") {
                let path = &url["file://".len()..];
                check_path(path)
            } else {
                SafetyVerdict::Allowed
            }
        }
        A::SearchWeb { query, .. } => run_checks(&query.to_lowercase(), query),
        A::OpenFolder { path } | A::OpenLatestFile { folder: path } => check_path(path),
        A::CreateFile { name } | A::CreateFolder { name } => check_path(name),
        A::AiQuery { query } => run_checks(&query.to_lowercase(), query),
        A::InstallPreview { package, source } => SafetyVerdict::InstallPreview {
            command: format!("install {package}"),
            source: source.clone(),
        },
    }
}

fn check_path(path: &str) -> SafetyVerdict {
    let lower = path.to_lowercase();
    for protected in PROTECTED_PATHS {
        if lower.starts_with(&protected.to_lowercase()) {
            return SafetyVerdict::Blocked {
                reason: format!("Access to '{protected}' is not allowed."),
            };
        }
    }
    run_checks(&lower, path)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sudo_always_blocked() {
        assert!(matches!(
            validate_raw("sudo rm -rf /"),
            SafetyVerdict::Blocked { .. }
        ));
    }

    #[test]
    fn destructive_blocked() {
        assert!(matches!(
            validate_raw("delete my file"),
            SafetyVerdict::Blocked { .. }
        ));
        assert!(matches!(
            validate_raw("open Chrome"),
            SafetyVerdict::Allowed
        ));
    }

    #[test]
    fn requests_are_judged_by_what_would_be_lost() {
        for raw in ["remove everything", "remove the cat", "delete the last word", "remove the text in the search bar", "delete this email", "remove the last word in this app", "format this as a list", "install the update", "open Chrome"] {
            assert_eq!(request_safety(raw.into()), SafetyVerdict::Allowed, "{raw}");
        }
        for raw in ["sudo reboot", "rm -rf ~", "delete all my files", "destroy all files", "delete the files in this app", "remove the old folders", "erase the disk", "wipe my mac", "uninstall and remove the app", "delete everything in /Users"] {
            assert!(matches!(request_safety(raw.into()), SafetyVerdict::Blocked { .. }), "{raw}");
        }
        assert!(matches!(request_safety("brew install wget".into()), SafetyVerdict::InstallPreview { .. }));
    }

    #[test]
    fn install_is_preview() {
        match validate_raw("brew install wget") {
            SafetyVerdict::InstallPreview { command, .. } => {
                assert!(command.contains("wget"))
            }
            other => panic!("expected preview, got {other:?}"),
        }
    }

    #[test]
    fn protected_path_blocked() {
        assert!(matches!(
            validate_raw("open /System/Library/file"),
            SafetyVerdict::Blocked { .. }
        ));
    }

    #[test]
    fn media_and_volume_allowed() {
        use crate::{MediaAction, PlannedAction, VolumeAction};
        assert_eq!(
            validate_action(&PlannedAction::MediaControl {
                action: MediaAction::Pause
            }),
            SafetyVerdict::Allowed
        );
        assert_eq!(
            validate_action(&PlannedAction::VolumeControl {
                action: VolumeAction::Mute
            }),
            SafetyVerdict::Allowed
        );
    }
}
