//! Whisper was removed from Jarvis. Speech is decoded by the bundled
//! external runtimes (Fluid Speech Pro, Moonshine) through `alternative`.
//! This stub keeps the legacy no-decoder path failing fast and loudly
//! instead of loading a 1.5 GB model.
use std::path::PathBuf;

const REMOVED: &str = "Whisper has been removed. Choose Fluid Speech Pro or Moonshine in Voice & Speech";

pub struct InferenceEngine;

impl InferenceEngine {
    pub fn new(_model_path: PathBuf, _n_threads: i32) -> Self { Self }
    pub fn load(&mut self) -> anyhow::Result<()> { anyhow::bail!(REMOVED) }
    pub fn transcribe_chunk(&mut self, _samples: &[f32]) -> anyhow::Result<Option<String>> { anyhow::bail!(REMOVED) }
    pub fn unload(&mut self) {}
}
