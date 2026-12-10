/// whisper-rs context and state management.
///
/// Wraps `WhisperContext` from whisper-rs, providing a higher-level
/// API for model lifecycle and inference.
///
/// Supports both whole-buffer transcription (`transcribe`) and live
/// independent chunk transcription with reusable decoder buffers.
///
/// Optimized for short dictation: English only, greedy sampling,
/// no timestamps, no translation, no language detection.
use std::path::PathBuf;
use super::speech_filter::{speech_window, remove_sound_captions};

pub struct InferenceEngine {
    model_path: PathBuf,
    decoder: Option<whisper_rs::WhisperState>,
    context: Option<whisper_rs::WhisperContext>,
    state: InferenceState,
    n_threads: i32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InferenceState {
    NotLoaded,
    Loading,
    Warming,
    Ready,
    Running,
    Error,
}

impl InferenceEngine {
    pub fn new(model_path: PathBuf, n_threads: i32) -> Self {
        Self { model_path, decoder: None, context: None, state: InferenceState::NotLoaded, n_threads }
    }

    pub fn load(&mut self) -> anyhow::Result<()> {
        if self.context.is_some() {
            tracing::info!("Model already loaded");
            return Ok(());
        }

        self.state = InferenceState::Loading;
        tracing::info!(model = %self.model_path.display(), "Loading whisper model");

        let start = std::time::Instant::now();

        if !self.model_path.exists() {
            anyhow::bail!("Model file not found: {}", self.model_path.display());
        }

        // macOS-only build: Metal is the single GPU path.
        let use_gpu = cfg!(feature = "metal");
        let ctx = whisper_rs::WhisperContext::new_with_params(
            &self.model_path.to_string_lossy(),
            whisper_rs::WhisperContextParameters { use_gpu, flash_attn: use_gpu, ..Default::default() },
        )?;

        let elapsed = start.elapsed();
        tracing::info!(duration_ms = elapsed.as_millis(), "Model loaded");

        self.decoder = Some(ctx.create_state()?);
        self.context = Some(ctx);

        // Warm up
        self.state = InferenceState::Warming;
        self.warmup()?;

        self.state = InferenceState::Ready;
        Ok(())
    }

    fn warmup(&mut self) -> anyhow::Result<()> {
        let silence = vec![0.0f32; 16000];
        if let Ok(text) = self.transcribe_core(&silence) {
            tracing::info!(output = %text.trim(), "Warmup complete");
        }
        Ok(())
    }

    /// Whole-buffer transcription (fallback / warmup / short recordings).
    pub fn transcribe(&mut self, samples: &[f32]) -> anyhow::Result<String> {
        if self.context.is_none() {
            anyhow::bail!("Model not loaded");
        }

        self.state = InferenceState::Running;
        let start = std::time::Instant::now();
        let duration = samples.len() as f32 / 16000.0;

        tracing::info!(samples = samples.len(), duration_secs = %duration, "Starting inference");

        let result = self.transcribe_core(samples);

        let elapsed = start.elapsed();

        match &result {
            Ok(text) => {
                let rtf = elapsed.as_secs_f64() / duration as f64;
                tracing::info!(elapsed_ms = elapsed.as_millis(), rtf = %rtf, chars = text.len(), "Inference complete");
                self.state = InferenceState::Ready;
            }
            Err(e) => {
                self.state = InferenceState::Error;
                tracing::error!(?e, "Inference failed");
            }
        }

        result
    }

    /// Each overlapped chunk decodes without prior text context.
    /// Decoder buffers stay resident until the model is released.
    pub fn transcribe_chunk(&mut self, samples: &[f32]) -> anyhow::Result<Option<String>> {
        let Some(samples) = speech_window(samples) else { return Ok(None); };
        self.state = InferenceState::Running;
        let result = self.transcribe_core(samples);
        self.state = if result.is_ok() { InferenceState::Ready } else { InferenceState::Error };
        result.map(|text| (!text.is_empty()).then_some(text))
    }

    fn transcribe_core(&mut self, samples: &[f32]) -> anyhow::Result<String> {
        let mut params =
            whisper_rs::FullParams::new(whisper_rs::SamplingStrategy::Greedy { best_of: 1 });
        params.set_n_threads(self.n_threads);
        params.set_language(Some("en"));
        configure_decode(&mut params);
        let ctx = self.context.as_ref().ok_or_else(|| anyhow::anyhow!("Context not loaded"))?;
        if self.decoder.is_none() {
            self.decoder = Some(ctx.create_state()?);
        }
        let state = self.decoder.as_mut().expect("decoder just initialized");
        if let Err(error) = state.full(params, samples) {
            // A failed decode must not leave partially initialized buffers
            // around for the next request.
            self.decoder = None;
            return Err(error.into());
        }
        let mut transcript = String::new();
        for i in 0..state.full_n_segments()? {
            if let Ok(text) = state.full_get_segment_text(i) {
                transcript.push_str(&text);
            }
        }
        Ok(remove_sound_captions(&transcript))
    }

    pub fn is_loaded(&self) -> bool {
        self.context.is_some()
    }

    pub fn state(&self) -> InferenceState {
        self.state
    }

    pub fn unload(&mut self) {
        tracing::info!("Unloading model");
        self.decoder = None;
        self.context = None;
        self.state = InferenceState::NotLoaded;
    }
}

/// Keep fallback/warmup and chunk decoding consistent. Acoustic evidence is
/// checked separately; a decoder threshold alone does not prove speech.
fn configure_decode(params: &mut whisper_rs::FullParams<'_, '_>) {
    params.set_no_context(true);
    params.set_suppress_blank(true);
    params.set_suppress_non_speech_tokens(true);
    params.set_no_speech_thold(0.6);
    params.set_temperature(0.0);
    params.set_temperature_inc(0.0);
    params.set_entropy_thold(2.4);
    params.set_logprob_thold(-1.0);
    params.set_no_timestamps(true);
    params.set_single_segment(true);
}
