//! Line-delimited JSON protocol between the daemon and this worker.

use serde::{Deserialize, Serialize};

#[derive(Debug, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum Request {
    Ping {
        #[serde(default)]
        id: Option<u64>,
    },
    Stats {
        #[serde(default)]
        id: Option<u64>,
    },
    Load {
        #[serde(default)]
        id: Option<u64>,
        model: String,
        path: String,
        #[serde(default)]
        backend: Option<String>,
    },
    Unload {
        #[serde(default)]
        id: Option<u64>,
        model: String,
    },
    Transcribe {
        #[serde(default)]
        id: Option<u64>,
        model: String,
        /// base64 of little-endian f32 samples, 16 kHz mono.
        pcm: String,
        #[serde(default)]
        language: Option<String>,
        #[serde(default)]
        window_ms: Option<u32>,
        /// Batch-only: split audio longer than this into silence-aligned parts.
        #[serde(default)]
        max_chunk_ms: Option<u32>,
        #[serde(default)]
        priority: Option<String>,
    },
    Cancel {
        #[serde(default)]
        id: Option<u64>,
        job: u64,
    },
    /// End-of-turn decision for the supplied audio tail. Explicit operation:
    /// it never participates in transcription or session endpointing.
    Turn {
        #[serde(default)]
        id: Option<u64>,
        model: String,
        path: String,
        /// base64 of little-endian f32 samples, 16 kHz mono.
        pcm: String,
    },
    /// Force-align a caller-supplied transcript to audio with the pinned CTC model. Explicit
    /// operation: it never participates in transcription or session endpointing.
    Align {
        #[serde(default)]
        id: Option<u64>,
        model: String,
        path: String,
        #[serde(default)]
        backend: Option<String>,
        /// base64 of little-endian f32 samples, 16 kHz mono.
        pcm: String,
        text: String,
    },
    SessionOpen {
        #[serde(default)]
        id: Option<u64>,
        session: String,
        model: String,
        #[serde(default)]
        config: Option<SessionConfig>,
    },
    SessionAudio {
        #[serde(default)]
        id: Option<u64>,
        session: String,
        pcm: String,
    },
    SessionEnd {
        #[serde(default)]
        id: Option<u64>,
        session: String,
    },
    SessionCancel {
        #[serde(default)]
        id: Option<u64>,
        session: String,
    },
}

#[derive(Debug, Clone, Deserialize)]
#[serde(default)]
pub struct SessionConfig {
    /// VAD probability to start speech.
    pub enter_threshold: f32,
    /// VAD probability below which silence is counted.
    pub exit_threshold: f32,
    /// Audio kept before the detected speech start, ms.
    pub pre_roll_ms: u32,
    /// Trailing audio kept after the last speech frame, ms.
    pub post_roll_ms: u32,
    /// Silence that ends the utterance, ms.
    pub min_silence_ms: u32,
    /// Hard limit of one utterance, ms.
    pub max_utterance_ms: u32,
    /// Language hint for the model.
    pub language: Option<String>,
    /// Client-defined channel tag echoed back in session events ("system" or "mic").
    pub source: Option<String>,
}

impl Default for SessionConfig {
    fn default() -> Self {
        Self {
            enter_threshold: 0.5,
            exit_threshold: 0.35,
            pre_roll_ms: 300,
            post_roll_ms: 300,
            min_silence_ms: 320,
            max_utterance_ms: 20_000,
            language: None,
            source: None,
        }
    }
}

#[derive(Debug, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Reply {
    Ok { id: Option<u64>, result: serde_json::Value },
    Error { id: Option<u64>, message: String },
    Event { session: String, event: String, #[serde(flatten)] data: serde_json::Value },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Priority {
    Interactive,
    Batch,
}

impl Priority {
    pub fn parse(value: Option<&str>) -> Self {
        match value {
            Some("batch") => Self::Batch,
            _ => Self::Interactive,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn session_config_deserializes_source() {
        let req: Request = serde_json::from_str(
            r#"{"op":"session_open","session":"s","model":"m","config":{"source":"system"}}"#,
        )
        .expect("valid request");
        match req {
            Request::SessionOpen { config, .. } => {
                let cfg = config.unwrap_or_default();
                assert_eq!(cfg.source.as_deref(), Some("system"));
                // A config without `source` still parses and defaults to None.
                let bare: SessionConfig =
                    serde_json::from_str(r#"{"enter_threshold":0.5}"#).expect("bare config");
                assert!(bare.source.is_none());
            }
            other => panic!("expected session_open, got {other:?}"),
        }
    }

    #[test]
    fn session_config_without_source_uses_default() {
        let cfg: SessionConfig = serde_json::from_str(r#"{}"#).expect("empty config object");
        assert!(cfg.source.is_none());
        assert_eq!(cfg.enter_threshold, SessionConfig::default().enter_threshold);
        assert_eq!(cfg.max_utterance_ms, SessionConfig::default().max_utterance_ms);
    }

    #[test]
    fn align_request_deserializes() {
        let req: Request = serde_json::from_str(
            r#"{"op":"align","id":7,"model":"m","path":"/x.gguf","backend":"gpu","pcm":"AAAA","text":"hi"}"#,
        )
        .expect("valid request");
        match req {
            Request::Align { id, model, path, backend, pcm, text } => {
                assert_eq!(id, Some(7));
                assert_eq!(model, "m");
                assert_eq!(path, "/x.gguf");
                assert_eq!(backend.as_deref(), Some("gpu"));
                assert_eq!(pcm, "AAAA");
                assert_eq!(text, "hi");
            }
            other => panic!("expected align, got {other:?}"),
        }
    }
}
