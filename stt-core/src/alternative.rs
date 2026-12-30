use anyhow::{bail, Context, Result};
use std::{
    io::{BufRead, BufReader, Read, Write},
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};

/// With the overlap this fills the 15-second window of the models.
pub(crate) const CHUNK: usize = 14 * 16_000;
pub(crate) const OVERLAP: usize = 16_000;

#[derive(Clone)]
pub(crate) struct Decoder {
    pub(crate) model: String,
    pub(crate) executable: PathBuf,
    pub(crate) directory: PathBuf,
}

pub(crate) struct Session {
    child: Child,
    input: mpsc::SyncSender<Vec<f32>>,
    output: mpsc::Receiver<Result<String>>,
}

impl Decoder {
    pub(crate) fn start(&self) -> Result<Session> {
        let mut child = Command::new(&self.executable)
            .arg(&self.model)
            .arg(&self.directory)
            .arg("chunks")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .context("Could not start speech runtime")?;
        let mut input = child.stdin.take().expect("piped stdin");
        let output = child.stdout.take().expect("piped stdout");
        let (send_audio, audio) = mpsc::sync_channel::<Vec<f32>>(1);
        thread::spawn(move || -> std::io::Result<()> {
            let mut bytes = Vec::with_capacity((CHUNK + OVERLAP) * 4 + 4);
            for samples in audio {
                bytes.clear();
                bytes.extend_from_slice(&(samples.len() as u32).to_le_bytes());
                for sample in samples {
                    bytes.extend_from_slice(&sample.to_le_bytes());
                }
                input.write_all(&bytes)?;
            }
            Ok(())
        });
        let (send_text, text) = mpsc::sync_channel(1);
        thread::spawn(move || {
            let mut output = BufReader::new(output);
            loop {
                let mut line = Vec::new();
                let result = match (&mut output).take(65_537).read_until(b'\n', &mut line) {
                    Ok(0) => break,
                    Ok(_) if line.last() == Some(&b'\n') => String::from_utf8(line)
                        .map(|value| value.trim().to_owned()).map_err(anyhow::Error::from),
                    Ok(_) => Err(anyhow::anyhow!("Invalid speech runtime response")),
                    Err(error) => Err(error.into()),
                };
                let failed = result.is_err();
                if send_text.send(result).is_err() || failed { break; }
            }
        });
        Ok(Session { child, input: send_audio, output: text })
    }
}

impl Session {
    pub(crate) fn transcribe(&mut self, samples: Vec<f32>, current: impl Fn() -> bool) -> Result<String> {
        if !current() { bail!("Speech recognition cancelled"); }
        self.input.try_send(samples).context("Speech runtime input is unavailable")?;
        let start = Instant::now();
        while current() {
            match self.output.recv_timeout(Duration::from_millis(25)) {
                Ok(result) => return result,
                Err(mpsc::RecvTimeoutError::Disconnected) => bail!("Speech runtime closed unexpectedly"),
                Err(_) if start.elapsed() >= Duration::from_secs(60) => bail!("Speech runtime timed out"),
                Err(_) => {}
            }
        }
        bail!("Speech recognition cancelled")
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// A cursor advances by fresh audio. The overlap never counts as new audio.
pub(crate) fn range(cursor: usize, total: usize) -> Option<std::ops::Range<usize>> {
    (cursor < total).then(|| cursor.saturating_sub(OVERLAP)..cursor.saturating_add(CHUNK).min(total))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn five_minute_recording_has_one_second_overlap_and_no_gaps() {
        let total = 5 * 60 * 16_000 + 123;
        let mut cursor = 0;
        let mut chunks = 0;
        while let Some(window) = range(cursor, total) {
            assert_eq!(window.start, cursor.saturating_sub(OVERLAP));
            assert!(window.end > cursor);
            assert!(window.len() <= CHUNK + OVERLAP);
            cursor = window.end;
            chunks += 1;
        }
        assert_eq!(cursor, total);
        assert_eq!(chunks, 22);
    }
}
