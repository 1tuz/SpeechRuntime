use smart_turn_spike::{
    inference::{Detector, default_model_path},
    preprocess::SAMPLE_COUNT,
};
use std::{env, error::Error, f32::consts::PI, path::PathBuf};

fn main() {
    if let Err(error) = run() {
        eprintln!("smart-turn: {error}");
        std::process::exit(1);
    }
}

fn run() -> Result<(), Box<dyn Error>> {
    let mut model = default_model_path();
    let mut kind = "silence".to_string();
    let mut args = env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--model" => model = PathBuf::from(args.next().ok_or("--model requires a path")?),
            "--input" => kind = args.next().ok_or("--input requires silence or tone")?,
            "--help" | "-h" => {
                println!("smart-turn [--model PATH] [--input silence|tone]");
                return Ok(());
            }
            other => return Err(format!("unknown argument {other:?}").into()),
        }
    }
    let audio = match kind.as_str() {
        "silence" => vec![0.0_f32; SAMPLE_COUNT],
        "tone" => (0..SAMPLE_COUNT)
            .map(|i| {
                let t = i as f32 / 16_000.0;
                0.2 * (2.0 * PI * 440.0 * t).sin() + 0.07 * (2.0 * PI * 997.0 * t).sin()
            })
            .collect(),
        _ => return Err(format!("unsupported input {kind:?}; use silence or tone").into()),
    };

    let mut detector = Detector::load(&model)?;
    let prediction = detector.predict(&audio)?;
    println!(
        "{}",
        serde_json::json!({
            "model": "pipecat-ai/smart-turn-v3.2-cpu.onnx",
            "model_sha256": detector.model_sha256(),
            "input": kind,
            "sample_rate_hz": 16000,
            "channels": 1,
            "audio_samples": audio.len(),
            "feature_shape": [1, 80, 800],
            "turn_complete_probability": prediction.probability,
            "threshold": 0.5,
            "prediction": if prediction.is_turn_complete { "complete" } else { "incomplete" },
            "inference_ms": prediction.inference_ms,
        })
    );
    Ok(())
}
