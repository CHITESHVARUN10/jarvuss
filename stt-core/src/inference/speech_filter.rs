//! Audio evidence and conservative caption filtering before text is published.

const FRAME: usize = 320; // 20 ms at 16 kHz
const FLOOR: f32 = 0.004;

fn voiced(frame: &[f32]) -> bool {
    let power: f32 = frame.iter().map(|s| s * s).sum();
    power.is_finite() && power >= FLOOR * FLOOR * frame.len() as f32
}

pub fn has_voiced_frames(samples: &[f32]) -> bool {
    samples.chunks(FRAME).filter(|frame| voiced(frame)).take(6).count() == 6
}

/// The level that separates a pause from speech in this room. Steady noise can sit above
/// `FLOOR`, which hides every pause. A level relative to the speech keeps soft words audible.
fn pause_floor(samples: &[f32], above_noise: f32, below_speech: f32) -> f32 {
    let mut levels: Vec<f32> = samples[samples.len().saturating_sub(500 * FRAME)..].chunks_exact(FRAME)
        .map(|frame| (frame.iter().map(|s| s * s).sum::<f32>() / FRAME as f32).sqrt()).collect();
    if levels.len() < 50 { return FLOOR; }
    levels.sort_by(f32::total_cmp);
    let at = |part: usize| levels[(levels.len() - 1) * part / 10];
    (at(1) * above_noise).min(at(9) * below_speech).max(FLOOR)
}

/// True when nothing was said from `start` on, so words decoded up to there are complete.
/// Stricter than finding a pause: a wrong answer here would drop speech.
pub fn quiet_since(samples: &[f32], start: usize) -> bool {
    let floor = pause_floor(samples, 1.3, 0.1);
    samples[start.min(samples.len())..].chunks(FRAME)
        .filter(|frame| {
            let power: f32 = frame.iter().map(|s| s * s).sum();
            !power.is_finite() || power >= floor * floor * frame.len() as f32
        })
        .take(6).count() < 6
}

/// Finds the moments worth decoding ahead: speech followed by a short pause.
#[derive(Default)]
pub struct PauseDetector {
    cursor: usize,
    scanned: usize,
    voiced: usize,
    quiet: usize,
    decoded: usize,
}

impl PauseDetector {
    /// The end of the audio to decode now, at most once for each stretch of speech after `cursor`.
    pub fn scan(&mut self, samples: &[f32], cursor: usize) -> Option<usize> {
        if self.cursor != cursor { *self = Self { cursor, scanned: cursor, ..Self::default() }; }
        if self.scanned + FRAME > samples.len() { return None; }
        let floor = pause_floor(samples, 2.0, 0.2);
        while self.scanned + FRAME <= samples.len() {
            let frame = &samples[self.scanned..self.scanned + FRAME];
            if frame.iter().map(|s| s * s).sum::<f32>() >= floor * floor * FRAME as f32 {
                self.voiced += 1;
                self.quiet = 0;
            } else {
                self.quiet += 1;
            }
            self.scanned += FRAME;
        }
        if self.quiet < 10 || self.voiced < 6 || self.voiced == self.decoded { return None; }
        self.decoded = self.voiced;
        Some(self.scanned)
    }
}

#[derive(Default)]
pub struct ChunkBoundary {
    scanned: usize,
    voiced: usize,
    quiet: usize,
}

impl ChunkBoundary {
    /// Ends a chunk at a breath once `enough` samples were voiced, or at the ceiling.
    pub fn scan(&mut self, samples: &[f32], cursor: usize, enough: usize, ceiling: usize) -> Option<usize> {
        let end = cursor + ceiling;
        while self.scanned + FRAME <= samples.len().min(end) {
            if voiced(&samples[self.scanned..self.scanned + FRAME]) {
                self.voiced += FRAME;
                self.quiet = 0;
            } else {
                self.quiet += FRAME;
            }
            self.scanned += FRAME;
            if self.voiced >= enough && self.quiet >= 4_000 {
                let boundary = self.scanned;
                *self = Self { scanned: boundary, ..Self::default() };
                return Some(boundary);
            }
        }
        if samples.len() < end { return None; }
        *self = Self { scanned: end, ..Self::default() };
        Some(end)
    }
}

/// Trim trailing/leading quiet frames so Whisper cannot invent an outro
/// from a long silent tail. Keep 160 ms around speech to preserve consonants.
/// Every chunk, including the final overlapped tail, uses the same gate.
pub fn speech_window(samples: &[f32]) -> Option<&[f32]> {
    const PADDING: usize = 2560;
    if samples.len() < 8000 {
        return None;
    }
    let mut first = None;
    let mut last = 0;
    let mut voiced_frames = 0;
    for (index, frame) in samples.chunks(FRAME).enumerate() {
        let power: f32 = frame.iter().map(|s| s * s).sum();
        // A nonfinite sample also contaminates the sum of squares.
        if !power.is_finite() { return None; }
        if (power / frame.len() as f32).sqrt() >= FLOOR {
            first.get_or_insert(index * FRAME);
            last = ((index + 1) * FRAME).min(samples.len());
            voiced_frames += 1;
        }
    }
    // A click or one loud tap is not enough evidence to decode words.
    if voiced_frames < 6 { return None; }
    let start = first?.saturating_sub(PADDING);
    let end = (last + PADDING).min(samples.len());
    Some(&samples[start..end])
}

fn is_caption(text: &str) -> bool {
    let lower = text.to_ascii_lowercase();
    let words: Vec<_> = lower.split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()).collect();
    words.len() <= 12 && words.iter().any(|word| matches!(*word,
        "music" | "sound" | "sounds" | "noise" | "silence" | "applause" |
        "laughing" | "laughter" | "footsteps" | "inaudible" | "doorbell"))
}

/// Remove marked non-speech captions, preserving ordinary prose and actual
/// spoken gratitude. Never blacklist bare phrases such as "thank you".
pub fn remove_sound_captions(text: &str) -> String {
    let mut result = String::new();
    let mut rest = text;
    while let Some((start, opening)) = rest.char_indices().find(|(_, c)| matches!(c, '[' | '(' | '*')) {
        result.push_str(&rest[..start]);
        let marker = match opening {
            '[' => "[", '(' => "(",
            _ if rest[start..].starts_with("**") => "**",
            _ => "*",
        };
        let after = &rest[start + marker.len()..];
        let closing = match opening { '[' => "]", '(' => ")", _ => marker };
        if let Some(end) = after.find(closing) {
            let content = &after[..end];
            if !is_caption(content) {
                result.push_str(marker);
                result.push_str(content);
                result.push_str(closing);
            } else if !result.ends_with(char::is_whitespace) {
                result.push(' ');
            }
            rest = &after[end + closing.len()..];
        } else {
            result.push_str(&rest[start..]);
            rest = "";
            break;
        }
    }
    result.push_str(rest);
    result.split_whitespace().collect::<Vec<_>>().join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn room(len: usize, level: f32) -> Vec<f32> {
        (0..len).map(|i| if i % 2 == 0 { level } else { -level }).collect()
    }

    #[test]
    fn pauses_are_found_above_steady_room_noise() {
        let mut samples = room(16_000, 0.1);
        samples.extend(room(1600, 0.008));
        let mut pause = PauseDetector::default();
        assert_eq!(pause.scan(&samples, 0), None, "too short to be a pause");
        samples.extend(room(1600, 0.008));
        assert_eq!(pause.scan(&samples, 0), Some(19_200));
        assert!(quiet_since(&samples, 16_000));
        samples.extend(room(16_000, 0.008));
        assert_eq!(pause.scan(&samples, 0), None, "the same words are decoded once");
        samples.extend(room(8000, 0.1));
        samples.extend(room(4000, 0.008));
        assert!(pause.scan(&samples, 0).is_some());
        assert_eq!(pause.scan(&samples, 45_200), None, "nothing was said in the new window");
    }

    #[test]
    fn soft_words_after_a_pause_are_never_called_quiet() {
        let mut samples = room(32_000, 0.1);
        samples.extend(room(8000, 0.003));
        let pause = samples.len();
        assert!(quiet_since(&samples, pause));
        samples.extend(room(3200, 0.012));
        assert!(!quiet_since(&samples, pause), "speech 18 dB softer still counts");
        let mut noisy = room(32_000, 0.1);
        noisy.extend(room(8000, 0.005));
        noisy.extend(room(3200, 0.007));
        assert!(!quiet_since(&noisy, 40_000), "a soft ending just above the room noise still counts");
        assert!(!quiet_since(&[room(32_000, 0.1), vec![f32::NAN; 3200]].concat(), 32_000));
        assert!(!quiet_since(&room(64_000, 0.05), 48_000), "constant sound is never a pause");
    }

    #[test]
    fn micro_chunks_wait_for_a_breath_or_reach_the_ceiling() {
        let mut samples = vec![0.03; 32_000];
        samples.extend([0.0; 4160]);
        samples.extend([0.03; 64_000]);
        let mut boundary = ChunkBoundary::default();
        assert_eq!(boundary.scan(&samples[..35_999], 0, 28_800, 64_000), None);
        assert_eq!(boundary.scan(&samples, 0, 28_800, 64_000), Some(36_160));
        assert_eq!(boundary.scan(&samples, 36_160, 28_800, 64_000), Some(100_160));
        assert_eq!(ChunkBoundary::default().scan(&samples, 0, 48_000, 64_000), Some(64_000), "a short phrase is not cut off");
    }

    #[test]
    fn silence_and_a_click_are_not_speech() {
        assert!(speech_window(&vec![0.0; 160_000]).is_none());
        let mut click = vec![0.0; 16000];
        click[..320].fill(0.4);
        assert!(speech_window(&click).is_none());
        assert!(speech_window(&vec![f32::NAN; 16000]).is_none());
    }

    #[test]
    fn trims_silent_tail_but_retains_speech_and_padding() {
        let mut clip = vec![0.0; 160_000];
        clip[16000..32000].fill(0.02);
        let window = speech_window(&clip).unwrap();
        assert_eq!(window.len(), 16000 + 2 * 2560);
        assert_eq!(&window[2560..2560 + 16000], &clip[16000..32000]);
        assert!(speech_window(&clip[48000..]).is_none(), "silent final chunks must also be gated");
    }

    #[test]
    fn removes_sound_descriptions_without_removing_spoken_thanks() {
        assert_eq!(remove_sound_captions("*sad music*"), "");
        assert_eq!(remove_sound_captions("**sad music**"), "");
        assert_eq!(remove_sound_captions("[pulling a knife sound]"), "");
        assert_eq!(remove_sound_captions("Hello. (soft music) Thank you."), "Hello. Thank you.");
        assert_eq!(remove_sound_captions("Play sad music. Thank you."), "Play sad music. Thank you.");
        assert_eq!(remove_sound_captions("The value (three plus two) is *important*."), "The value (three plus two) is *important*.");
    }
}
