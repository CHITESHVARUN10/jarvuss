//! Bounded, serialized voice work and compatible saved enrollments. No model
//! loads for stats, reset, or verification when no voice has been enrolled.
use crate::{backend_services::ApiError, native_voice::VoiceEngine, voice_profiles};
use serde_json::{json, Value};
use std::{
    borrow::Cow,
    path::PathBuf,
    sync::{
        atomic::{AtomicUsize, Ordering},
        Mutex,
    },
    time::{Duration, Instant},
};
struct Loaded {
    engine: Option<VoiceEngine>,
    last_activity: Instant,
}
pub struct VoiceService {
    model: PathBuf,
    runtime: PathBuf,
    profile: PathBuf,
    loaded: Mutex<Loaded>,
    admitted: AtomicUsize,
}
struct Admission<'a>(&'a AtomicUsize);
impl Drop for Admission<'_> {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::SeqCst);
    }
}
pub const PCM_CONTENT_TYPE: &str = "application/vnd.jarvis.pcm-f32le-16000";

impl VoiceService {
    pub fn new(model: PathBuf, runtime: PathBuf, profile: PathBuf) -> Self {
        Self {
            model,
            runtime,
            profile,
            loaded: Mutex::new(Loaded {
                engine: None,
                last_activity: Instant::now(),
            }),
            admitted: AtomicUsize::new(0),
        }
    }
    pub fn stats(&self) -> Result<Value, ApiError> {
        let profiles = voice_profiles::load(&self.profile)
            .map_err(|_| ApiError::new(500, "Invalid voice profile"))?;
        Ok(json!({"enrolled_count":profiles.len()}))
    }
    pub fn run(&self, operation: &str, audio: &[u8]) -> Result<Value, ApiError> {
        self.run_with(operation, audio.len(), |engine| engine.embed_uploaded(audio))
    }

    pub fn run_pcm(&self, operation: &str, audio: &[u8]) -> Result<Value, ApiError> {
        if audio.len() % 4 != 0 {
            return Err(ApiError::new(400, "Invalid PCM sample length"));
        }
        self.run_with(operation, audio.len(), |engine| {
            let samples = pcm_samples(audio);
            if samples.iter().any(|s| !s.is_finite() || s.abs() > 8.0) {
                return Err("invalid PCM samples".into());
            }
            engine.embed_pcm(&samples)
        })
    }

    fn run_with(&self, operation: &str, byte_count: usize,
        embed: impl FnOnce(&mut VoiceEngine) -> Result<crate::native_voice::VoiceEmbedding, String>,
    ) -> Result<Value, ApiError> {
        self.admitted
            .fetch_update(Ordering::SeqCst, Ordering::SeqCst, |n| {
                if n < 2 {
                    Some(n + 1)
                } else {
                    None
                }
            })
            .map_err(|_| ApiError::new(503, "Voice service busy; try again shortly"))?;
        let _admission = Admission(&self.admitted);
        let mut loaded = self
            .loaded
            .lock()
            .map_err(|_| ApiError::new(503, "Voice service busy; try again shortly"))?;
        loaded.last_activity = Instant::now();
        if operation == "reset" {
            voice_profiles::save(&self.profile, &[])
                .map_err(|_| ApiError::new(500, "Could not reset voice profile"))?;
            return Ok(json!({"enrolled_count":0}));
        }
        let mut profiles = voice_profiles::load(&self.profile)
            .map_err(|_| ApiError::new(500, "Invalid voice profile"))?;
        if operation == "verify" && profiles.is_empty() {
            return Ok(voice_profiles::score(&[]));
        }
        if byte_count == 0 {
            return Err(ApiError::new(400, "Empty audio file"));
        }
        if byte_count > 10 * 1024 * 1024 {
            return Err(ApiError::new(413, "Audio file exceeds 10 MB"));
        }
        self.load_if_needed(&mut loaded)?;
        let result = embed(loaded.engine.as_mut().unwrap()).map_err(|_| {
            ApiError::new(
                400,
                if operation == "enroll" {
                    "Enrollment failed: unsupported, silent or invalid audio"
                } else {
                    "Verification failed: unsupported, silent or invalid audio"
                },
            )
        })?;
        let candidate = result.embedding;
        if operation == "enroll" {
            profiles.push(candidate);
            voice_profiles::save(&self.profile, &profiles)
                .map_err(|_| ApiError::new(500, "Could not save voice profile"))?;
            Ok(json!({"enrolled_count":profiles.len()}))
        } else if operation == "verify" {
            Ok(voice_profiles::score(
                &profiles
                    .iter()
                    .map(|profile| voice_profiles::cosine(&candidate, profile))
                    .collect::<Vec<_>>(),
            ))
        } else {
            Err(ApiError::new(404, "Unknown voice operation"))
        }
    }
    fn load_if_needed(&self, loaded: &mut Loaded) -> Result<(), ApiError> {
        if loaded.engine.is_none() {
            loaded.engine = Some(VoiceEngine::load(&self.model, &self.runtime)
                .map_err(|_| ApiError::new(503, "Voice model unavailable"))?);
        }
        Ok(())
    }

    /// Warming has no scoring or profile mutation authority. Skip if a
    /// verification is already using the engine or no profile is enrolled.
    pub fn warm_up(&self) -> Result<Value, ApiError> {
        let Ok(mut loaded) = self.loaded.try_lock() else { return Ok(json!({"ready":false})); };
        if loaded.engine.is_none() && voice_profiles::load(&self.profile)
            .map_err(|_| ApiError::new(500, "Invalid voice profile"))?.is_empty() {
            return Ok(json!({"ready":false}));
        }
        self.load_if_needed(&mut loaded)?;
        loaded.last_activity = Instant::now();
        Ok(json!({"ready":true}))
    }

    pub fn unload_if_idle(&self) {
        if let Ok(mut loaded) = self.loaded.try_lock() {
            if loaded.last_activity.elapsed() >= Duration::from_secs(300) {
                loaded.engine = None;
            }
        }
    }
}
fn pcm_samples(audio: &[u8]) -> Cow<'_, [f32]> {
    #[cfg(target_endian = "little")]
    {
        // Every bit pattern is a valid f32. Borrow only an entirely aligned
        // slice. Nonfinite or excessive values are rejected by the caller.
        let (prefix, samples, suffix) = unsafe { audio.align_to::<f32>() };
        if prefix.is_empty() && suffix.is_empty() { return Cow::Borrowed(samples); }
    }
    Cow::Owned(audio.chunks_exact(4)
        .map(|bytes| f32::from_le_bytes(bytes.try_into().expect("four bytes"))).collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn pcm_can_borrow_aligned_bytes_and_decode_unaligned_bytes() {
        let words = [0.5_f32, -0.25_f32];
        let bytes: Vec<_> = words.iter().flat_map(|word| word.to_le_bytes()).collect();
        assert_eq!(pcm_samples(&bytes).as_ref(), words);
        let mut unaligned = [0_u8; 12];
        unaligned[1..9].copy_from_slice(&bytes);
        assert_eq!(pcm_samples(&unaligned[1..9]).as_ref(), words);
    }

    #[test]
    fn admits_only_one_running_and_one_waiting_job() {
        let dir = tempfile::tempdir().unwrap();
        let service = VoiceService::new(
            "missing".into(),
            "missing".into(),
            dir.path().join("voice.npy"),
        );
        let lock = service.loaded.lock().unwrap();
        std::thread::scope(|scope| {
            let first = scope.spawn(|| service.run("reset", &[]));
            let second = scope.spawn(|| service.run("reset", &[]));
            let deadline = Instant::now() + Duration::from_secs(2);
            while service.admitted.load(Ordering::SeqCst) < 2 && Instant::now() < deadline {
                std::thread::yield_now();
            }
            assert_eq!(service.admitted.load(Ordering::SeqCst), 2);
            assert_eq!(service.run("reset", &[]).unwrap_err().status, 503);
            drop(lock);
            assert!(first.join().unwrap().is_ok());
            assert!(second.join().unwrap().is_ok());
        });
        assert_eq!(service.admitted.load(Ordering::SeqCst), 0);
    }
    #[test]
    fn no_profile_verification_stats_and_reset_do_not_load_models() {
        let dir = tempfile::tempdir().unwrap();
        let service = VoiceService::new(
            "missing".into(),
            "missing".into(),
            dir.path().join("voice.npy"),
        );
        assert_eq!(service.stats().unwrap()["enrolled_count"], 0);
        assert_eq!(
            service.run("verify", b"unneeded").unwrap()["confidence"],
            "none"
        );
        assert_eq!(service.run("reset", &[]).unwrap()["enrolled_count"], 0);
        assert!(service.loaded.lock().unwrap().engine.is_none());
    }
}
