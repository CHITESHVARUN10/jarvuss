//! Resident English punctuation model using the bundled sherpa-onnx C API.
//! The model is loaded lazily and all calls share a serialized model instance.
use crate::InferenceCancellation;
use libloading::Library;
use std::{
    ffi::{c_char, c_void, CStr, CString},
    os::unix::ffi::OsStrExt,
    path::{Path, PathBuf},
    ptr::NonNull,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

// Layout from SherpaOnnxOnlinePunctuationConfig in the package's pinned header.
#[repr(C)]
struct Config {
    cnn_bilstm: *const c_char,
    bpe_vocab: *const c_char,
    num_threads: i32,
    debug: i32,
    provider: *const c_char,
}

type Create = unsafe extern "C" fn(*const Config) -> *mut c_void;
type Destroy = unsafe extern "C" fn(*mut c_void);
type AddPunctuation = unsafe extern "C" fn(*mut c_void, *const c_char) -> *const c_char;
type FreeText = unsafe extern "C" fn(*const c_char);

struct Engine {
    handle: NonNull<c_void>,
    destroy: Destroy,
    add: AddPunctuation,
    free_text: FreeText,
    _library: Library,
}

// Sherpa's handle is moved between callers only under STATE's mutex.
unsafe impl Send for Engine {}

impl Engine {
    fn load(library: &Path, model: &Path) -> Option<Self> {
        let onnx = model.join("model.int8.onnx");
        let vocab = model.join("bpe.vocab");
        if !onnx.is_file() || !vocab.is_file() { return None; }
        let onnx = CString::new(onnx.as_os_str().as_bytes()).ok()?;
        let vocab = CString::new(vocab.as_os_str().as_bytes()).ok()?;
        let config = Config {
            cnn_bilstm: onnx.as_ptr(),
            bpe_vocab: vocab.as_ptr(),
            num_threads: 2,
            debug: 0,
            provider: c"cpu".as_ptr(),
        };
        // The caller selects the absolute path in the signed app bundle. The
        // loaded library outlives all handles and pointers obtained from it.
        unsafe {
            let library = Library::new(library).ok()?;
            let create: Create = *library.get(b"SherpaOnnxCreateOnlinePunctuation\0").ok()?;
            let destroy: Destroy = *library.get(b"SherpaOnnxDestroyOnlinePunctuation\0").ok()?;
            let add: AddPunctuation = *library.get(b"SherpaOnnxOnlinePunctuationAddPunct\0").ok()?;
            let free_text: FreeText = *library.get(b"SherpaOnnxOnlinePunctuationFreeText\0").ok()?;
            let handle = NonNull::new(create(&config))?;
            Some(Self { handle, destroy, add, free_text, _library: library })
        }
    }

    fn propose(&mut self, text: &CStr) -> Option<String> {
        unsafe {
            let output = (self.add)(self.handle.as_ptr(), text.as_ptr());
            if output.is_null() { return None; }
            let proposal = CStr::from_ptr(output).to_str().ok().map(str::to_owned);
            (self.free_text)(output);
            proposal
        }
    }
}

impl Drop for Engine {
    fn drop(&mut self) { unsafe { (self.destroy)(self.handle.as_ptr()) } }
}

struct Resident {
    library: PathBuf,
    model: PathBuf,
    engine: Engine,
    last_use: Instant,
}

static STATE: Mutex<Option<Resident>> = Mutex::new(None);

#[uniffi::export]
pub fn punctuate_dictation(
    text: String, library: String, model: String, cancellation: Arc<InferenceCancellation>,
) -> Option<String> {
    if text.is_empty() || text.len() > 32_768 || cancellation.is_cancelled() { return None; }
    let input = CString::new(text.as_str()).ok()?;
    let library = PathBuf::from(library);
    let model = PathBuf::from(model);
    if !library.is_absolute() || !model.is_absolute() { return None; }
    let mut slot = STATE.lock().ok()?;
    if cancellation.is_cancelled() { return None; }
    if !slot.as_ref().is_some_and(|entry| entry.library == library && entry.model == model) {
        let engine = Engine::load(&library, &model)?;
        *slot = Some(Resident { library, model, engine, last_use: Instant::now() });
    }
    let resident = slot.as_mut()?;
    if cancellation.is_cancelled() { return None; }
    let proposal = resident.engine.propose(&input);
    resident.last_use = Instant::now();
    if cancellation.is_cancelled() { return None; }
    crate::dictation::apply_punctuation(&proposal?, &text)
}

#[uniffi::export]
pub fn punctuation_unload_if_idle(seconds: u64) -> bool {
    let Ok(mut slot) = STATE.try_lock() else { return false; };
    if slot.as_ref().is_some_and(|entry| entry.last_use.elapsed() >= Duration::from_secs(seconds)) {
        let model = slot.take();
        drop(slot);
        drop(model);
        true
    } else { false }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[ignore = "requires the packaged Sherpa library and model"]
    fn punctuation_fixture() {
        let library = std::env::var("JARVIS_PUNCTUATION_LIBRARY").unwrap();
        let model = std::env::var("JARVIS_PUNCTUATION_MODEL").unwrap();
        let mut intent = if let (Ok(model), Ok(runtime)) = (std::env::var("JARVIS_TEST_INTENT_MODEL"), std::env::var("JARVIS_TEST_INTENT_ORT")) {
            let mut t5 = crate::native_intent::Engine::load(Path::new(&model), Path::new(&runtime)).expect("intent engine");
            assert!(!t5.generate("open Chrome").expect("intent inference").raw.is_empty());
            Some(t5)
        } else { None };
        let text = "the project meeting starts tomorrow please bring the revised floor plan";
        let mut timings = Vec::new();
        for _ in 0..20 {
            let started = Instant::now();
            let output = punctuate_dictation(text.into(), library.clone(), model.clone(),
                InferenceCancellation::new()).expect("punctuation model");
            assert_eq!(output, "The project meeting starts tomorrow, please bring the revised floor plan");
            timings.push(started.elapsed().as_secs_f64() * 1000.0);
        }
        let cold = timings.remove(0);
        timings.sort_by(f64::total_cmp);
        println!("punctuation cold_ms={cold:.3} warm_median_ms={:.3} warm_p95_ms={:.3}", timings[timings.len()/2], timings[18]);
        if let Some(t5) = &mut intent {
            assert!(!t5.generate("open Chrome").expect("intent inference with resident punctuation").raw.is_empty());
        }
        assert!(punctuation_unload_if_idle(0));
        assert!(!punctuation_unload_if_idle(0));
        assert!(punctuate_dictation(text.into(), library, model, InferenceCancellation::new()).is_some());
        assert!(punctuation_unload_if_idle(0));
    }
}
