//! Opt-in benchmark using the production capture worker with prerecorded PCM.
use super::*;
use std::path::PathBuf;
use std::sync::Arc;

struct FixtureCapture(Arc<Mutex<Vec<f32>>>);
impl CaptureSource for FixtureCapture {
    fn stop(self) -> Vec<f32> {
        audio::unregister_buffer();
        std::mem::take(&mut *self.0.lock().unwrap())
    }
    fn failure(&self) -> Option<String> { None }
    fn current_level(&self) -> f32 { 0.1 }
    fn sample_count(&self) -> usize { self.0.lock().unwrap().len() }
    fn at_limit(&self, _: usize) -> bool { false }
}

#[test]
#[ignore = "requires local model weights, helper binaries, and benchmark PCM"]
fn speech_pipeline_fixture() {
    let model = std::env::var("JARVIS_BENCH_MODEL").unwrap();
    let root = PathBuf::from(std::env::var_os("JARVIS_BENCH_APP").unwrap()).join("Contents");
    let mut config = config::AppConfig::default();
    config.audio.sample_rate = 16000;
    let mut app = AppStateMachine::new(config);
    app.model_state = ModelState::Ready;
    app.dismiss();
    *APP.lock().unwrap() = Some(app);
    *MODEL_PATH.lock().unwrap() = Some(PathBuf::from(std::env::var_os("JARVIS_BENCH_WHISPER").unwrap()));
    LIVE_PREVIEW.store(true, Ordering::SeqCst);
    let test_idle = std::env::var_os("JARVIS_BENCH_TEST_IDLE").is_some();
    assert!(!test_idle || model == "whisper");
    let (jobs, rx) = mpsc::channel();
    INFERENCE_TX.set(jobs.clone()).ok().unwrap();
    let worker = thread::spawn(move || inference_worker(rx));
    let (capture, rx) = mpsc::channel();
    let (buffers, opened) = mpsc::channel();
    let capture_worker = thread::spawn(move || capture_worker_with(rx, |_| {
        let buffer = Arc::new(Mutex::new(Vec::new()));
        audio::register_buffer(buffer.clone());
        buffers.send(buffer.clone()).unwrap();
        Ok(FixtureCapture(buffer))
    }));
    if test_idle { set_model_idle_timeout(0); }
    println!("BENCH idle_cold");
    thread::sleep(Duration::from_millis(600));
    for (label, key) in [("short", "JARVIS_BENCH_SHORT"), ("long", "JARVIS_BENCH_LONG")] {
        let path = std::env::var_os(key).unwrap();
        let samples: Vec<f32> = hound::WavReader::open(path).unwrap().samples::<i16>()
            .map(|sample| f32::from(sample.unwrap()) / 32768.0).collect();
        let decoder = if model == "whisper" { None } else {
            let directory = root.join("Resources/speech-models").join(&model);
            let directory = std::fs::read_dir(directory).unwrap().next().unwrap().unwrap().path();
            let executable = root.join("Frameworks/JarvisSpeech").join(
                if model == "moonshine" { "JarvisMoonshine" } else { "JarvisOfflineSpeech" });
            Some(alternative::Decoder { model: model.clone(), executable, directory })
        };
        let id = with_app(|app| {
            app.dismiss();
            app.begin_recording().unwrap();
            let id = SESSION_EPOCH.advance();
            *ALTERNATIVE.lock().unwrap() = decoder.map(|decoder| (id, decoder));
            id
        });
        CHUNKS_SENT.store(0, Ordering::SeqCst);
        LAST_CHUNK_END.store(0, Ordering::SeqCst);
        ALTERNATIVE_DECODED_END.store(0, Ordering::SeqCst);
        CHUNK_FAILED.store(false, Ordering::SeqCst);
        jobs.send(InferenceJob::ResetSession { session_id: id }).unwrap();
        capture.send(CaptureJob::Start { session_id: id, seconds: 60 }).unwrap();
        let buffer = opened.recv_timeout(Duration::from_secs(3)).unwrap();
        let start = Instant::now();
        println!("BENCH {label}_record");
        let mut first_partial = None;
        for (index, frame) in samples.chunks(1600).enumerate() {
            let due = start + Duration::from_millis((index as u64 + 1) * 100);
            thread::sleep(due.saturating_duration_since(Instant::now()));
            buffer.lock().unwrap().extend_from_slice(frame);
            if first_partial.is_none() && !get_transcript().is_empty() {
                first_partial = Some(start.elapsed().as_millis());
            }
        }
        let stop = Instant::now();
        assert!(transition_to_processing(id));
        stop_chunker();
        println!("BENCH {label}_stop");
        capture.send(CaptureJob::Stop { session_id: id }).unwrap();
        let result = loop {
            let (phase, transcript, error) = with_app(|app| (app.phase, app.transcript.clone(), app.error_message.clone()));
            if phase == SessionPhase::TranscriptReady { break transcript.unwrap(); }
            assert_ne!(phase, SessionPhase::Error, "{error:?}");
            assert!(stop.elapsed() < Duration::from_secs(180), "decoder timed out");
            thread::sleep(Duration::from_millis(5));
        };
        println!("BENCH_RESULT {label} {} {} {:?}", stop.elapsed().as_millis(),
                 first_partial.map(|x| x.to_string()).unwrap_or_else(|| "-".into()), result);
        println!("BENCH {label}_idle");
        thread::sleep(Duration::from_millis(750));
        if test_idle {
            // Keep-resident mode stays loaded beyond the short timeout used
            // below. Changing the preference wakes the idle inference worker.
            thread::sleep(Duration::from_millis(450));
            assert!(is_model_loaded());
            let requested = Instant::now();
            set_model_idle_timeout(1);
            while is_model_loaded() && requested.elapsed() < Duration::from_secs(4) {
                thread::sleep(Duration::from_millis(10));
            }
            assert!(!is_model_loaded());
            println!("BENCH_IDLE_UNLOAD {label} {}", requested.elapsed().as_millis());
            wait_until(Duration::from_secs(4), || with_app(|app| app.model_state == ModelState::Ready));
            set_model_idle_timeout(0);
        }
    }
    drop(capture);
    capture_worker.join().unwrap();
    // The production sender is process-scoped. The test process exits after the final measurement.
    drop(worker);
}

fn wait_until(timeout: Duration, ready: impl Fn() -> bool) {
    let deadline = Instant::now() + timeout;
    while !ready() {
        assert!(Instant::now() < deadline);
        thread::sleep(Duration::from_millis(5));
    }
}
