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
        priority: Priority,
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
        #[serde(default)]
        profile: bool,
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
    /// Trusted server-provided streaming diarization configuration.
    pub diarization: Option<DiarizationConfig>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct DiarizationConfig {
    pub model: String,
    pub backend: String,
    #[serde(default)]
    pub lock_path: Option<String>,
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
            diarization: None,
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

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Priority {
    // Keep the original default for direct IPC callers that omit priority.
    #[default]
    Interactive,
    Batch,
}

/// Decode the envelope separately only on error, so malformed payloads can
/// still be correlated without parsing large audio buffers twice on success.
pub fn decode_request(line: &str) -> Result<Request, Reply> {
    #[derive(Deserialize)]
    struct Envelope {
        id: u64,
    }

    serde_json::from_str(line).map_err(|error| Reply::Error {
        id: serde_json::from_str::<Envelope>(line).ok().map(|envelope| envelope.id),
        message: format!("bad request: {error}"),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn invalid_payloads_echo_only_valid_request_ids() {
        for line in [
            r#"{"op":"transcribe","id":9,"model":"m","pcm":"","window_ms":-1}"#,
            r#"{"op":"session_open","session":"s","model":"m","config":{"max_utterance_ms":"10s"},"id":9}"#,
            r#"{"op":"transcribe","id":9,"model":"m","pcm":"","priority":"Batch"}"#,
            r#"{"op":"transcribe","id":9,"model":"m","pcm":"","priority":null}"#,
        ] {
            assert!(matches!(decode_request(line), Err(Reply::Error { id: Some(9), .. })));
        }
        for line in [r#"{"id":"9"}"#, r#"{"id":-1}"#, r#"{"id":9,"id":10}"#, "{"] {
            assert!(matches!(decode_request(line), Err(Reply::Error { id: None, .. })));
        }
        assert!(matches!(decode_request(r#"{"op":"ping","id":10}"#), Ok(Request::Ping { id: Some(10) })));
    }

    #[test]
    fn valid_transcription_priorities_keep_their_lane() {
        for (field, expected) in [
            ("", Priority::Interactive),
            (r#","priority":"interactive""#, Priority::Interactive),
            (r#","priority":"batch""#, Priority::Batch),
        ] {
            let line = format!(r#"{{"op":"transcribe","model":"m","pcm":""{field}}}"#);
            assert!(matches!(decode_request(&line), Ok(Request::Transcribe { priority, .. }) if priority == expected));
        }
    }

    #[test]
    fn system_session_decodes_explicit_streaming_diarization_configuration() {
        let config: SessionConfig = serde_json::from_str(
            r#"{"source":"system","diarization":{"model":"/models/nemotron.gguf","backend":"cpu","lock_path":"/models/nemotron.lock"}}"#,
        ).unwrap();
        let diarization = config.diarization.unwrap();
        assert_eq!(diarization.model, "/models/nemotron.gguf");
        assert_eq!(diarization.backend, "cpu");
        assert_eq!(diarization.lock_path.as_deref(), Some("/models/nemotron.lock"));
    }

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

}
