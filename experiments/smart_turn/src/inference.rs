use crate::preprocess::{FEATURES, FRAME_COUNT, extract_features};
use ort::{session::Session, value::Tensor};
use sha2::{Digest, Sha256};
use std::{
    fs,
    path::{Path, PathBuf},
    time::Instant,
};

pub const MODEL_SHA256: &str = "2bb026316b14a660486a75b1733cd3fbab8c2fd0314dc9af7be49f8cca967e4f";

#[derive(Debug, Clone, Copy)]
pub struct Prediction {
    pub probability: f32,
    pub is_turn_complete: bool,
    pub inference_ms: f64,
}

pub struct Detector {
    session: Session,
    model_sha256: String,
}

impl Detector {
    pub fn load(path: &Path) -> Result<Self, String> {
        let bytes =
            fs::read(path).map_err(|error| format!("read model {}: {error}", path.display()))?;
        let digest = Sha256::digest(&bytes).iter().map(|b| format!("{b:02x}")).collect::<String>();
        if digest != MODEL_SHA256 {
            return Err(format!(
                "model SHA-256 mismatch: expected {MODEL_SHA256}, got {digest}"
            ));
        }

        let env = ort::init()
            .with_name("smart-turn-spike")
            .build()
            .map_err(|error| format!("initialize ONNX Runtime: {error}"))?;
        let session = Session::builder(&env)
            .map_err(|error| format!("create ONNX session builder: {error}"))?
            .commit_from_file(path)
            .map_err(|error| format!("load ONNX model: {error}"))?;
        Ok(Self {
            session,
            model_sha256: digest,
        })
    }

    pub fn model_sha256(&self) -> &str {
        &self.model_sha256
    }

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
            return Err(format!(
                "unexpected Smart Turn output: shape={shape:?}, values={values:?}"
            ));
        }
        Ok(Prediction {
            probability: values[0],
            is_turn_complete: values[0] > 0.5,
            inference_ms: started.elapsed().as_secs_f64() * 1000.0,
        })
    }
}

pub fn default_model_path() -> PathBuf {
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_default();
    home.join("Library/Application Support/SpeechRuntime/OptionalModels/smart-turn-smart-turn-v3.2-cpu.onnx")
}
