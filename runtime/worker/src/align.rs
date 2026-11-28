//! Forced word alignment on the pinned GigaAM Multilingual CTC model.
//!
//! The client supplies both the audio and the transcript; the model runs its frame-level CTC
//! logits and a Viterbi search constrained to that text, returning the words with start and end
//! times at the model's 40 ms frame resolution. It never transcribes and never joins a session:
//! like the ASR engines, the model lives on its own thread (`AlignHandle`), spawned on the first
//! request, because a load or an alignment takes seconds and the stdin loop is shared with
//! streaming dictation.

use std::fs::{self, File};
use std::io::Read;
use std::path::Path;
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Instant;

use sha2::{Digest, Sha256};

use crate::engine::{EngineMsg, Meta, Response};

pub const MODEL: &str = "gigaam-multilingual-ctc";
pub const MODEL_BYTES: u64 = 711_746_112;
pub const MODEL_SHA256: &str = "db9dc408b9afaafbecc062d2b00a33038db86e212098ce1b3732c6e453e2d4c9";
/// The pinned export is a v3-family GigaAM with a character vocabulary.
pub const ARCHITECTURE: &str = "gigaam";
/// One encoder frame spans this much audio; word bounds are multiples of it.
pub const RESOLUTION_MS: u32 = 40;
/// Longest audio one alignment pass takes, ms (the model's one-pass window).
pub const MAX_AUDIO_MS: u64 = 25_000;

/// One aligned word: the caller's spelling and its time range in the audio.
#[derive(Debug, Clone)]
pub struct Word {
    pub word: String,
    pub start_ms: u32,
    pub end_ms: u32,
}

/// The aligned words of one request and how long the inference itself took.
#[derive(Debug, Clone)]
pub struct Alignment {
    pub words: Vec<Word>,
    pub inference_ms: f64,
}

/// Streaming SHA-256 of a file (1 MiB buffer): the pinned artifact is 712 MB and
/// is never held in memory.
pub fn sha256_file(path: &Path) -> std::io::Result<String> {
    let mut file = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buffer = vec![0u8; 1024 * 1024];
    loop {
        let read = file.read(&mut buffer)?;
        if read == 0 {
            break;
        }
        hasher.update(&buffer[..read]);
    }
    Ok(format!("{:x}", hasher.finalize()))
}

/// Non-finite samples would poison the audio frontend; rejected before inference.
fn checked_samples(pcm: &[f32]) -> Result<(), String> {
    if pcm.iter().any(|sample| !sample.is_finite()) {
        return Err("audio contains non-finite PCM samples".into());
    }
    Ok(())
}

pub struct Aligner {
    model: wavo::Model,
}

impl Aligner {
    /// Refuses any file that is not the pinned artifact: exact size, then exact SHA-256, then the
    /// architecture. ANE loads reuse the engine's prepare-and-retry remediation.
    pub fn load(path: &Path, backend: wavo::Backend) -> Result<Self, String> {
        let bytes = fs::metadata(path)
            .map_err(|error| format!("read model {}: {error}", path.display()))?
            .len();
        if bytes != MODEL_BYTES {
            return Err(format!("model size mismatch: expected {MODEL_BYTES}, got {bytes}"));
        }
        let digest =
            sha256_file(path).map_err(|error| format!("read model {}: {error}", path.display()))?;
        if digest != MODEL_SHA256 {
            return Err(format!("model SHA-256 mismatch: expected {MODEL_SHA256}, got {digest}"));
        }
        let model = wavo::Model::load_with(path, backend)
            .or_else(|error| crate::engine::prepare_and_retry(path, backend, error))
            .map_err(|error| error.to_string())?;
        if model.architecture() != ARCHITECTURE {
            return Err(format!("expected a gigaam model, got {}", model.architecture()));
        }
        Ok(Self { model })
    }

    pub fn device(&self) -> String {
        self.model.device().to_string()
    }

    /// `pcm` mono 16 kHz, `text` the caller's transcript. Non-finite samples are
    /// rejected before inference.
    pub fn align(&self, pcm: &[f32], text: &str) -> Result<Alignment, String> {
        checked_samples(pcm)?;
        let started = Instant::now();
        let words = self.model.align_words(pcm, text).map_err(|error| error.to_string())?;
        let words = words
            .into_iter()
            .map(|w| Word { word: w.word, start_ms: w.start_ms, end_ms: w.end_ms })
            .collect();
        Ok(Alignment { words, inference_ms: started.elapsed().as_secs_f64() * 1000.0 })
    }
}

/// Stable backend name for replies and comparisons. `wavo::Backend` is
/// `#[non_exhaustive]`, so a backend added upstream falls under the wildcard.
fn backend_name(backend: wavo::Backend) -> &'static str {
    match backend {
        wavo::Backend::Auto => "auto",
        wavo::Backend::Gpu | wavo::Backend::GpuAt(_) => "gpu",
        wavo::Backend::NeuralEngine => "ane",
        wavo::Backend::Cpu => "cpu",
        _ => "unknown",
    }
}

/// One command for the aligner thread.
pub enum Command {
    Align {
        id: Option<u64>,
        pcm: Vec<f32>,
        text: String,
        path: String,
        backend: Option<String>,
        queued_at: Instant,
    },
    Unload {
        id: Option<u64>,
    },
}

/// What the aligner thread holds right now, reported by `stats`.
#[derive(Debug, Clone)]
pub struct AlignSnapshot {
    pub loaded: bool,
    pub loading: bool,
    pub queued: u64,
    pub inflight: u64,
    pub device: Option<String>,
}

/// Counters the aligner thread shares with the snapshots.
#[derive(Default)]
struct AlignState {
    loaded: bool,
    loading: bool,
    queued: u64,
    inflight: u64,
    device: Option<String>,
}

/// Handle to the aligner thread: submits commands and reports its state.
pub struct AlignHandle {
    commands: Sender<Command>,
    state: Arc<Mutex<AlignState>>,
}

impl AlignHandle {
    /// Starts the aligner thread, named `aligner`; called on the first alignment
    /// request, so an idle worker holds no thread and no model.
    pub fn spawn(results: Sender<EngineMsg>) -> Self {
        let (commands, rx) = channel::<Command>();
        let state = Arc::new(Mutex::new(AlignState::default()));
        {
            let state = Arc::clone(&state);
            thread::Builder::new()
                .name("aligner".into())
                .spawn(move || run(rx, results, state))
                .expect("spawn aligner thread");
        }
        Self { commands, state }
    }

    /// Queues one command; fails only when the aligner thread is gone. An Align
    /// command is counted as queued from here until the thread picks it up.
    pub fn submit(&self, command: Command) -> Result<(), String> {
        let counted = matches!(command, Command::Align { .. });
        if counted {
            self.state.lock().unwrap().queued += 1;
        }
        if self.commands.send(command).is_err() {
            if counted {
                self.state.lock().unwrap().queued -= 1;
            }
            return Err("alignment worker stopped".into());
        }
        Ok(())
    }

    pub fn snapshot(&self) -> AlignSnapshot {
        let state = self.state.lock().unwrap();
        AlignSnapshot {
            loaded: state.loaded,
            loading: state.loading,
            queued: state.queued,
            inflight: state.inflight,
            device: state.device.clone(),
        }
    }

    pub fn is_busy(&self) -> bool {
        let state = self.state.lock().unwrap();
        state.loaded || state.loading || state.queued > 0 || state.inflight > 0
    }
}

/// The aligner thread: one resident model at most, one command at a time. The
/// stdin loop stays free; a load or an alignment of seconds runs here.
fn run(rx: Receiver<Command>, results: Sender<EngineMsg>, state: Arc<Mutex<AlignState>>) {
    let mut held: Option<(Aligner, String, &'static str)> = None;
    while let Ok(command) = rx.recv() {
        match command {
            Command::Align { id, pcm, text, path, backend, queued_at } => {
                {
                    let mut state = state.lock().unwrap();
                    state.queued -= 1;
                    state.inflight += 1;
                }
                let queue_ms = queued_at.elapsed().as_millis() as u64;
                let audio_ms = pcm.len() as u64 * 1000 / 16_000;
                let response =
                    align_one(&mut held, &pcm, &text, path, backend.as_deref(), queue_ms, audio_ms, &state);
                state.lock().unwrap().inflight -= 1;
                let _ =
                    results.send(EngineMsg { job: 0, meta: Meta::Client(id.unwrap_or(0)), response });
            }
            Command::Unload { id } => {
                // Drop before answering, so the reply is truthful: nothing resident.
                held = None;
                {
                    let mut state = state.lock().unwrap();
                    state.loaded = false;
                    state.device = None;
                }
                let _ = results.send(EngineMsg {
                    job: 0,
                    meta: Meta::Client(id.unwrap_or(0)),
                    response: Response::Unloaded { model: MODEL.to_string() },
                });
            }
        }
    }
}

/// One Align command against the resident model: loads it first when needed,
/// refuses a different path/backend while one is loaded, and answers through the
/// shared results channel.
#[allow(clippy::too_many_arguments)]
fn align_one(
    held: &mut Option<(Aligner, String, &'static str)>,
    pcm: &[f32],
    text: &str,
    path: String,
    backend: Option<&str>,
    queue_ms: u64,
    audio_ms: u64,
    state: &Mutex<AlignState>,
) -> Response {
    let target = match crate::engine::parse_backend(backend) {
        Ok(target) => target,
        Err(message) => return Response::Failed { message },
    };
    let name = backend_name(target);
    if held.as_ref().is_some_and(|(_, kept_path, kept_backend)| kept_path != &path || kept_backend != &name)
    {
        return Response::Failed {
            message: "alignment model is loaded from a different path/backend; unload it first".into(),
        };
    }
    if held.is_none() {
        state.lock().unwrap().loading = true;
        let outcome = Aligner::load(Path::new(&path), target);
        let mut state = state.lock().unwrap();
        state.loading = false;
        match outcome {
            Ok(aligner) => {
                state.device = Some(aligner.device());
                state.loaded = true;
                *held = Some((aligner, path, name));
            }
            Err(error) => return Response::Failed { message: format!("load: {error}") },
        }
    }
    let (aligner, _, _) = held.as_ref().expect("loaded above");
    match aligner.align(pcm, text) {
        Ok(alignment) => Response::Aligned {
            words: alignment.words,
            inference_ms: alignment.inference_ms,
            queue_ms,
            audio_ms,
        },
        Err(error) => Response::Failed { message: format!("align: {error}") },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A temp file path unique to this process, under the system temp dir.
    fn temp_path(name: &str) -> std::path::PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.subsec_nanos())
            .unwrap_or(0);
        std::env::temp_dir().join(format!("sr-worker-align-{name}-{}-{nanos}.tmp", std::process::id()))
    }

    #[test]
    fn sha256_file_hashes_known_bytes() {
        let path = temp_path("sha");
        fs::write(&path, b"abc").expect("write temp file");
        let digest = sha256_file(&path).expect("hash temp file");
        let _ = fs::remove_file(&path);
        assert_eq!(digest, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    }

    #[test]
    fn load_refuses_a_file_that_is_not_the_pinned_artifact() {
        // The size check answers before wavo touches the file: no model is loaded.
        let path = temp_path("junk");
        fs::write(&path, b"not a model").expect("write junk file");
        let Err(error) = Aligner::load(&path, wavo::Backend::Cpu) else {
            panic!("junk must not load");
        };
        let _ = fs::remove_file(&path);
        assert!(error.starts_with("model size mismatch: expected 711746112, got "), "{error}");
    }

    #[test]
    fn align_rejects_non_finite_samples() {
        // Reachable without a loaded model: the check runs before inference.
        assert!(checked_samples(&[0.0, 0.5]).is_ok());
        assert_eq!(
            checked_samples(&[0.0, f32::NAN]).unwrap_err(),
            "audio contains non-finite PCM samples"
        );
        assert_eq!(
            checked_samples(&[f32::INFINITY]).unwrap_err(),
            "audio contains non-finite PCM samples"
        );
    }

    /// Runs the pinned multilingual CTC model when `ALIGN_MODEL` names its file;
    /// skipped otherwise, so CI without the optional asset still passes.
    #[test]
    fn pinned_model_aligns_words() {
        let Some(path) = std::env::var_os("ALIGN_MODEL").map(std::path::PathBuf::from) else {
            eprintln!("skip: ALIGN_MODEL is not set");
            return;
        };
        if !path.is_file() {
            eprintln!("skip: no pinned model at {}", path.display());
            return;
        }
        let aligner = Aligner::load(&path, wavo::Backend::Gpu).expect("load pinned model");
        let pcm = vec![0.0_f32; 16_000 / 2]; // half a second of silence
        let alignment = aligner.align(&pcm, "привет").expect("align");
        assert_eq!(alignment.words.len(), 1, "exactly one word: {:?}", alignment.words);
        assert_eq!(alignment.words[0].word, "привет");
        let word = &alignment.words[0];
        assert!(word.start_ms < word.end_ms, "{word:?}");
        assert!(word.end_ms <= 520, "{word:?}");
    }
}
