use smart_turn_spike::inference::{Detector, MODEL_SHA256, default_model_path};
use smart_turn_spike::preprocess::SAMPLE_COUNT;
use std::{env, path::PathBuf};

fn model_path() -> PathBuf {
    env::var_os("SMART_TURN_MODEL")
        .map(PathBuf::from)
        .unwrap_or_else(default_model_path)
}

#[test]
fn pinned_model_runs_on_silence_and_tone() {
    let path = model_path();
    if !path.is_file() {
        eprintln!("skip local model inference; set SMART_TURN_MODEL to the pinned ONNX file");
        return;
    }
    let mut detector = Detector::load(&path).expect("load hash-pinned ONNX model");
    assert_eq!(detector.model_sha256(), MODEL_SHA256);

    for (name, audio) in [
        ("silence", vec![0.0_f32; SAMPLE_COUNT]),
        (
            "tone",
            (0..SAMPLE_COUNT)
                .map(|i| {
                    let t = i as f32 / 16_000.0;
                    0.2 * (2.0 * std::f32::consts::PI * 440.0 * t).sin()
                        + 0.07 * (2.0 * std::f32::consts::PI * 997.0 * t).sin()
                })
                .collect(),
        ),
    ] {
        let prediction = detector
            .predict(&audio)
            .unwrap_or_else(|e| panic!("{name}: {e}"));
        assert!(prediction.probability.is_finite(), "{name}: {prediction:?}");
        assert!(
            (0.0..=1.0).contains(&prediction.probability),
            "{name}: {prediction:?}"
        );
    }
}

#[test]
fn rejects_a_different_model_file() {
    let path = model_path();
    if !path.is_file() {
        eprintln!("skip model hash rejection; set SMART_TURN_MODEL to the pinned ONNX file");
        return;
    }
    let error = match Detector::load(&PathBuf::from(env::current_exe().unwrap())) {
        Ok(_) => panic!("an unrelated executable must not be loaded as the model"),
        Err(error) => error,
    };
    assert!(error.to_string().contains("SHA-256"));
}
