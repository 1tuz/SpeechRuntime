//! Smart Turn v3.2 end-of-turn prediction on the last eight seconds of audio.
//!
//! The model is the pinned CPU ONNX artifact; the feature extractor is a port of
//! the upstream Pipecat Whisper analyzer, verified against a golden fixture in
//! `experiments/smart_turn`. This module does not touch the ASR path: the client
//! asks for a turn decision explicitly.

use std::fs;
use std::path::Path;
use std::time::Instant;

use ort::session::Session;
use ort::value::Tensor;
use rustfft::num_complex::Complex;
use rustfft::FftPlanner;
use sha2::{Digest, Sha256};

pub const MODEL_SHA256: &str = "2bb026316b14a660486a75b1733cd3fbab8c2fd0314dc9af7be49f8cca967e4f";

pub const FEATURES: usize = 80;
pub const FRAME_COUNT: usize = 800;
pub const SAMPLE_COUNT: usize = 128_000;
const FFT_SIZE: usize = 400;
const HOP: usize = 160;
const FFT_BINS: usize = FFT_SIZE / 2 + 1;
const WINDOW_COUNT: usize = SAMPLE_COUNT / HOP + 1;
const MEL_FLOOR: f64 = 1e-10;
const NORM_VARIANCE_EPS: f32 = 1e-7;

#[derive(Debug, Clone, Copy)]
pub struct Prediction {
    pub probability: f32,
    pub is_turn_complete: bool,
    pub inference_ms: f64,
}

pub struct Detector {
    session: Session,
    sha256: String,
}

impl Detector {
    /// Loads the model and refuses any file whose content is not the pinned artifact.
    pub fn load(path: &Path) -> Result<Self, String> {
        let bytes = fs::read(path).map_err(|error| format!("read model {}: {error}", path.display()))?;
        let digest = Sha256::digest(&bytes).iter().map(|b| format!("{b:02x}")).collect::<String>();
        if digest != MODEL_SHA256 {
            return Err(format!("model SHA-256 mismatch: expected {MODEL_SHA256}, got {digest}"));
        }
        let env = ort::init()
            .with_name("sr-worker")
            .build()
            .map_err(|error| format!("initialize ONNX Runtime: {error}"))?;
        let session = Session::builder(&env)
            .map_err(|error| format!("create ONNX session builder: {error}"))?
            .commit_from_file(path)
            .map_err(|error| format!("load ONNX model: {error}"))?;
        Ok(Self { session, sha256: digest })
    }

    pub fn sha256(&self) -> &str {
        &self.sha256
    }

    /// `audio` is mono 16 kHz PCM in `[-1, 1]`. Shorter clips are left-padded,
    /// longer ones keep their last eight seconds, as upstream does.
    pub fn predict(&mut self, audio: &[f32]) -> Result<Prediction, String> {
        let features = extract_features(audio)?;
        let input = Tensor::from_array(([1_usize, FEATURES, FRAME_COUNT], features))
            .map_err(|error| format!("create input tensor: {error}"))?;
        let started = Instant::now();
        let outputs = self
            .session
            .run(ort::inputs!["input_features" => input])
            .map_err(|error| format!("run ONNX inference: {error}"))?;
        let (shape, values) = outputs[0]
            .try_extract_tensor::<f32>()
            .map_err(|error| format!("extract ONNX output: {error}"))?;
        if values.len() != 1 || values[0].is_nan() || !(0.0..=1.0).contains(&values[0]) {
            return Err(format!("unexpected Smart Turn output: shape={shape:?}, values={values:?}"));
        }
        Ok(Prediction {
            probability: values[0],
            is_turn_complete: values[0] > 0.5,
            inference_ms: started.elapsed().as_secs_f64() * 1000.0,
        })
    }
}

/// Exact `[80, 800]` Whisper log-mel input used by Smart Turn.
pub fn extract_features(audio: &[f32]) -> Result<Vec<f32>, String> {
    if audio.iter().any(|sample| !sample.is_finite()) {
        return Err("audio contains non-finite PCM samples".into());
    }
    let window = fixed_window(audio);
    let normalized = normalize(&window);
    let mel_filters = mel_filterbank();
    let hann = hann_window();
    let mut planner = FftPlanner::<f64>::new();
    let fft = planner.plan_fft_forward(FFT_SIZE);
    let mut input = vec![Complex::new(0.0, 0.0); FFT_SIZE];
    let mut spectrum = vec![0.0_f64; FFT_BINS * WINDOW_COUNT];

    for frame in 0..WINDOW_COUNT {
        let start = frame * HOP;
        for index in 0..FFT_SIZE {
            let sample_index = start as isize + index as isize - (FFT_SIZE / 2) as isize;
            input[index] = Complex::new(
                f64::from(normalized[reflect_index(sample_index, SAMPLE_COUNT)]) * hann[index],
                0.0,
            );
        }
        fft.process(&mut input);
        for bin in 0..FFT_BINS {
            spectrum[bin * WINDOW_COUNT + frame] = input[bin].norm_sqr();
        }
    }

    let mut log_mel = vec![0.0_f64; FEATURES * FRAME_COUNT];
    let mut global_max = f64::NEG_INFINITY;
    for mel in 0..FEATURES {
        for frame in 0..FRAME_COUNT {
            let mut power = 0.0_f64;
            for bin in 0..FFT_BINS {
                power += mel_filters[bin * FEATURES + mel] * spectrum[bin * WINDOW_COUNT + frame];
            }
            let log_power = power.max(MEL_FLOOR).log10();
            log_mel[mel * FRAME_COUNT + frame] = log_power;
            global_max = global_max.max(log_power);
        }
    }

    let floor = global_max - 8.0;
    Ok(log_mel
        .into_iter()
        .map(|value| ((value.max(floor) + 4.0) / 4.0) as f32)
        .collect())
}

fn fixed_window(audio: &[f32]) -> Vec<f32> {
    if audio.len() >= SAMPLE_COUNT {
        return audio[audio.len() - SAMPLE_COUNT..].to_vec();
    }
    let mut window = vec![0.0_f32; SAMPLE_COUNT - audio.len()];
    window.extend_from_slice(audio);
    window
}

fn normalize(audio: &[f32]) -> Vec<f32> {
    let mean = audio.iter().copied().sum::<f32>() / audio.len() as f32;
    let variance = audio.iter().map(|x| (*x - mean) * (*x - mean)).sum::<f32>() / audio.len() as f32;
    let divisor = (variance + NORM_VARIANCE_EPS).sqrt();
    audio.iter().map(|x| (*x - mean) / divisor).collect()
}

fn reflect_index(index: isize, length: usize) -> usize {
    let period = 2 * (length as isize - 1);
    let wrapped = index.rem_euclid(period);
    if wrapped >= length as isize {
        (period - wrapped) as usize
    } else {
        wrapped as usize
    }
}

fn hann_window() -> Vec<f64> {
    (0..FFT_SIZE)
        .map(|i| 0.5 * (1.0 - (2.0 * std::f64::consts::PI * i as f64 / FFT_SIZE as f64).cos()))
        .collect()
}

fn hz_to_mel(freq: f64) -> f64 {
    if freq < 1000.0 {
        3.0 * freq / 200.0
    } else {
        15.0 + (freq / 1000.0).ln() * 27.0 / 6.4_f64.ln()
    }
}

fn mel_to_hz(mel: f64) -> f64 {
    if mel < 15.0 {
        200.0 * mel / 3.0
    } else {
        1000.0 * ((mel - 15.0) * 6.4_f64.ln() / 27.0).exp()
    }
}

/// Slaney-normalized triangular filterbank, stored as `[fft_bin, mel]`.
fn mel_filterbank() -> Vec<f64> {
    let min_mel = hz_to_mel(0.0);
    let max_mel = hz_to_mel(8_000.0);
    let mel_points = (0..FEATURES + 2)
        .map(|i| min_mel + (max_mel - min_mel) * i as f64 / (FEATURES + 1) as f64)
        .map(mel_to_hz)
        .collect::<Vec<_>>();
    let widths = mel_points.windows(2).map(|pair| pair[1] - pair[0]).collect::<Vec<_>>();
    let mut filters = vec![0.0_f64; FFT_BINS * FEATURES];

    for bin in 0..FFT_BINS {
        let hz = bin as f64 * 8_000.0 / (FFT_BINS - 1) as f64;
        for mel in 0..FEATURES {
            let down = (hz - mel_points[mel]) / widths[mel];
            let up = (mel_points[mel + 2] - hz) / widths[mel + 1];
            let triangle = 0.0_f64.max(down.min(up));
            let normalization = 2.0 / (mel_points[mel + 2] - mel_points[mel]);
            filters[bin * FEATURES + mel] = triangle * normalization;
        }
    }
    filters
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Values generated by the pinned upstream Python reference
    /// (`experiments/smart_turn/reference/generate_golden.py`).
    #[test]
    fn extractor_matches_the_pinned_pipecat_golden_points() {
        let audio = (0..SAMPLE_COUNT)
            .map(|i| {
                let t = i as f32 / 16_000.0;
                0.2 * (2.0 * std::f32::consts::PI * 440.0 * t).sin()
                    + 0.07 * (2.0 * std::f32::consts::PI * 997.0 * t).sin()
            })
            .collect::<Vec<_>>();
        let features = extract_features(&audio).unwrap();
        assert_eq!(features.len(), FEATURES * FRAME_COUNT);
        for (index, expected) in [
            (0, 1.22700035572052),
            (8_023, 1.5619611740112305),
            (32_400, -0.3485599160194397),
            (63_999, -0.24547210335731506),
        ] {
            assert!((features[index] as f64 - expected).abs() <= 2e-4, "feature[{index}]");
        }
    }

    #[test]
    fn short_audio_is_left_padded_and_long_audio_keeps_its_tail() {
        let short = extract_features(&[0.5, 0.25]).unwrap();
        let mut explicit = vec![0.0_f32; SAMPLE_COUNT - 2];
        explicit.extend_from_slice(&[0.5, 0.25]);
        assert_eq!(short, extract_features(&explicit).unwrap());

        let mut long = vec![0.1_f32; SAMPLE_COUNT];
        long.extend(std::iter::repeat_n(0.2_f32, SAMPLE_COUNT));
        assert_eq!(extract_features(&long).unwrap(), extract_features(&long[SAMPLE_COUNT..]).unwrap());
    }

    #[test]
    fn non_finite_audio_is_rejected() {
        assert!(extract_features(&[0.1, f32::NAN]).is_err());
        assert!(extract_features(&[f32::INFINITY]).is_err());
    }

    /// Runs the pinned model when it is installed; skips otherwise so CI without
    /// optional assets still passes.
    #[test]
    fn pinned_model_returns_a_probability() {
        let path = std::env::var_os("SMART_TURN_MODEL")
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|| {
                std::path::PathBuf::from(std::env::var_os("HOME").unwrap_or_default())
                    .join("Library/Application Support/SpeechRuntime/OptionalModels/smart-turn-smart-turn-v3.2-cpu.onnx")
            });
        if !path.is_file() {
            eprintln!("skip: no pinned model at {}", path.display());
            return;
        }
        let mut detector = Detector::load(&path).expect("load pinned model");
        assert_eq!(detector.sha256(), MODEL_SHA256);
        let prediction = detector.predict(&vec![0.0; SAMPLE_COUNT]).expect("predict");
        assert!((0.0..=1.0).contains(&prediction.probability));
    }
}
