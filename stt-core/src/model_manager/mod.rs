/// Model lifecycle states reported to Swift. Jarvis no longer downloads a
/// model here; speech models ship inside the app bundle.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ModelState {
    NotInstalled,
    Downloading,
    Verifying,
    Loading,
    Ready,
    Inference,
    Unloading,
    Error,
}
