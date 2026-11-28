pub const FEATURES: usize = 80;
pub const FRAME_COUNT: usize = 800;
pub const SAMPLE_COUNT: usize = 128_000;
const FFT_SIZE: usize = 400;
const HOP: usize = 160;
const FFT_BINS: usize = FFT_SIZE / 2 + 1;
const WINDOW_COUNT: usize = SAMPLE_COUNT / HOP + 1;
const MEL_FLOOR: f64 = 1e-10;
const NORM_VARIANCE_EPS: f32 = 1e-7;

use rustfft::{FftPlanner, num_complex::Complex};

/// Compute the exact `[80, 800]` Whisper log-mel input used by Smart Turn.
/// The input is resampled mono PCM at 16 kHz in `[-1, 1]`; callers may pass
/// fewer or more samples. Short audio is left-padded and long audio keeps its
/// last eight seconds, matching the upstream analyzer contract.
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
    let variance =
        audio.iter().map(|x| (*x - mean) * (*x - mean)).sum::<f32>() / audio.len() as f32;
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
    let widths = mel_points
        .windows(2)
        .map(|pair| pair[1] - pair[0])
        .collect::<Vec<_>>();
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
