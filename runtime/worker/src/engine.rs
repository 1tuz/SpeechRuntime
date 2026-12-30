//! One inference thread per model, with a two-lane priority queue in front of each.
//!
//! wavo serialises calls inside one `Model` (its GPU arena and the Neural Engine program are
//! shared), so a model gets exactly one thread. Interactive jobs jump ahead of queued batch jobs;
//! an inference already running cannot be preempted, since wavo has no cancellation, so a cancel
//! is honoured before a job starts and discards the result if it arrives later.

use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::Instant;

use wavo::{Backend, Model, Options};

use crate::protocol::Priority;
use crate::tinyasr::TinyAsr;

enum LoadedModel {
    Wavo(Model),
    TinyAsr(TinyAsr),
}

pub enum Meta {
    Client(u64),
    /// One slice of a split batch transcription; the router reassembles the
    /// group and answers `request_id` once every part has answered.
    BatchChunk { group: u64, seq: u64, total: u64, request_id: u64 },
    Session {
        session: String,
        utterance: u64,
        /// Client channel tag to echo back in final/cancelled/error events.
        source: Option<String>,
        last_voice_ms: u64,
        start_ms: u64,
        speech_start_ms: u64,
        end_ms: u64,
        detected_ms: u64,
        audio_ms: u64,
        /// Why the utterance ended: `silence`, `max_utterance` or `client_end`.
        end_reason: &'static str,
    },
}
#[derive(Debug, Clone)]
pub enum Response {
    Loaded { model: String, device: String, load_ms: u64 },
    Unloaded { model: String },
    Text {
        text: String,
        asr_ms: u64,
        queue_ms: u64,
        tokens: Vec<TokenOut>,
        /// Mean token probability of the transcript; None when the engine does not report it.
        confidence: Option<f32>,
        /// Probability the segment held no speech (Whisper); None when not available.
        no_speech_prob: Option<f32>,
    },
    Failed { message: String },
    Cancelled,
    SpeakerTurn { speaker: usize, start_ms: u64, end_ms: u64 },
    DiarizationReady,
    DiarizationDone { error: Option<String> },
}

#[derive(Debug, Clone)]
pub struct TokenOut {
    pub text: String,
    pub start_ms: u32,
}

pub struct EngineMsg {
    pub job: u64,
    pub meta: Meta,
    pub response: Response,
}

pub struct Job {
    pub id: u64,
    pub cancelled: Arc<AtomicBool>,
    pub meta: Meta,
    pub kind: Kind,
    /// When submit() enqueued this job; queue_ms is measured from here.
    pub queued_at: Instant,
}

pub enum Kind {
    Transcribe { pcm: Vec<f32>, language: Option<String>, window_ms: Option<u32> },
    Load { path: PathBuf, backend: Option<String> },
    Unload,
}

struct Queues {
    interactive: VecDeque<Job>,
    batch: VecDeque<Job>,
    /// Job the inference thread is running, not yet answered.
    running: Option<(u64, Instant)>,
    stop: bool,
}

pub struct ModelHandle {
    model: String,
    queues: Arc<(Mutex<Queues>, Condvar)>,
    next_id: Arc<AtomicU64>,
    loaded: Arc<AtomicBool>,
    unloading: Arc<AtomicBool>,
    /// Jobs handed to the inference thread but not answered yet.
    inflight: Arc<AtomicU64>,
    device: Arc<Mutex<Option<String>>>,
    done: Arc<AtomicU64>,
    failed: Arc<AtomicU64>,
    started: Instant,
}

impl ModelHandle {
    /// Starts the inference thread; it loads the model on the first `Load` job.
    pub fn spawn(model: String, results: Sender<EngineMsg>) -> Self {
        let model_name = model.clone();
        let queues = Arc::new((
            Mutex::new(Queues {
                interactive: VecDeque::new(),
                batch: VecDeque::new(),
                running: None,
                stop: false,
            }),
            Condvar::new(),
        ));
        let next_id = Arc::new(AtomicU64::new(1));
        let loaded = Arc::new(AtomicBool::new(false));
        let unloading = Arc::new(AtomicBool::new(false));
        let inflight = Arc::new(AtomicU64::new(0));
        let device: Arc<Mutex<Option<String>>> = Arc::new(Mutex::new(None));
        let done = Arc::new(AtomicU64::new(0));
        let failed = Arc::new(AtomicU64::new(0));

        {
            let queues = Arc::clone(&queues);
            let loaded = Arc::clone(&loaded);
            let device = Arc::clone(&device);
            let done = Arc::clone(&done);
            let failed = Arc::clone(&failed);
            let unloading = Arc::clone(&unloading);
            let inflight = Arc::clone(&inflight);
            let results = results.clone();
            thread::Builder::new()
                .name(format!("model-{model}"))
                .spawn(move || {
                    let mut held: Option<LoadedModel> = None;
                    loop {
                        // Pull a job under the lock, park its id in `running` and stamp the
                        // queue wait; unload sees the lane as busy until the job is answered.
                        let (job, queue_ms) = {
                            let (lock, cv) = &*queues;
                            let mut q = lock.lock().unwrap();
                            loop {
                                if q.stop {
                                    return;
                                }
                                let job = q
                                    .interactive
                                    .pop_front()
                                    .or_else(|| q.batch.pop_front());
                                if let Some(job) = job {
                                    let queue_ms = job.queued_at.elapsed().as_millis() as u64;
                                    q.running = Some((job.id, job.queued_at));
                                    break (job, queue_ms);
                                }
                                q = cv.wait(q).unwrap();
                            }
                        };
                        inflight.fetch_add(1, Ordering::SeqCst);
                        let response = run_with_cancel_gate(&job.cancelled, || {
                            run(
                                &model_name,
                                &job.kind,
                                &mut held,
                                &done,
                                &failed,
                                &loaded,
                                &device,
                                queue_ms,
                            )
                        });
                        // The reply router may still be waiting for the worker lock while
                        // the producer queues more parts. Stop the group before picking up
                        // its next job, preserving the original failure for the caller.
                        if matches!(job.meta, Meta::BatchChunk { .. }) && !matches!(response, Response::Text { .. }) {
                            job.cancelled.store(true, Ordering::SeqCst);
                        }
                        inflight.fetch_sub(1, Ordering::SeqCst);
                        {
                            let (lock, _) = &*queues;
                            let mut q = lock.lock().unwrap();
                            q.running = None;
                            if matches!(job.kind, Kind::Unload) {
                                unloading.store(false, Ordering::SeqCst);
                            }
                        }
                        let _ = results.send(EngineMsg { job: job.id, meta: job.meta, response });
                    }
                })
                .expect("spawn model thread");
        }
        Self {
            model,
            queues,
            next_id,
            loaded,
            unloading,
            inflight,
            device,
            done,
            failed,
            started: Instant::now(),
        }
    }

    /// Enqueues a job unless the model is draining for an unload.
    /// Returns the job id and its cancel flag.
    pub fn submit(
        &self,
        kind: Kind,
        priority: Priority,
        meta: Meta,
    ) -> Result<(u64, Arc<AtomicBool>), String> {
        let cancelled = Arc::new(AtomicBool::new(false));
        let id = self.next_id.fetch_add(1, Ordering::SeqCst);
        let job = Job { id, cancelled: Arc::clone(&cancelled), meta, kind, queued_at: Instant::now() };
        let (lock, cv) = &*self.queues;
        let mut q = lock.lock().unwrap();
        if self.unloading.load(Ordering::SeqCst) {
            return Err(format!("model {:?} is unloading", self.model));
        }
        match priority {
            Priority::Interactive => q.interactive.push_back(job),
            Priority::Batch => q.batch.push_back(job),
        }
        cv.notify_one();
        Ok((id, cancelled))
    }

    /// Same as `submit`, but the caller supplies the cancel flag so several
    /// jobs (the parts of one split batch request) can share a single flag:
    /// cancelling the request discards every part at once.
    pub fn submit_with_flag(
        &self,
        kind: Kind,
        priority: Priority,
        meta: Meta,
        cancelled: Arc<AtomicBool>,
    ) -> Result<u64, String> {
        let id = self.next_id.fetch_add(1, Ordering::SeqCst);
        let job = Job { id, cancelled, meta, kind, queued_at: Instant::now() };
        let (lock, cv) = &*self.queues;
        let mut q = lock.lock().unwrap();
        if self.unloading.load(Ordering::SeqCst) {
            return Err(format!("model {:?} is unloading", self.model));
        }
        match priority {
            Priority::Interactive => q.interactive.push_back(job),
            Priority::Batch => q.batch.push_back(job),
        }
        cv.notify_one();
        Ok(id)
    }

    /// Requests an unload: under the queue lock refuses when jobs are queued or
    /// a job is running, else marks the model unloading and enqueues Unload in front.
    pub fn request_unload(&self, caller: Option<u64>) -> Result<(), String> {
        let (lock, cv) = &*self.queues;
        let mut q = lock.lock().unwrap();
        if !q.interactive.is_empty() || !q.batch.is_empty() || q.running.is_some() {
            return Err(format!("model {:?} is in use", self.model));
        }
        self.unloading.store(true, Ordering::SeqCst);
        let job_id = self.next_id.fetch_add(1, Ordering::SeqCst);
        let job = Job {
            id: job_id,
            cancelled: Arc::new(AtomicBool::new(false)),
            meta: Meta::Client(caller.unwrap_or(0)),
            kind: Kind::Unload,
            queued_at: Instant::now(),
        };
        q.interactive.push_front(job);
        cv.notify_one();
        Ok(())
    }

    /// Jobs handed to the inference thread but not answered yet.
    pub fn inflight(&self) -> u64 {
        self.inflight.load(Ordering::SeqCst)
    }

    pub fn is_loaded(&self) -> bool {
        self.loaded.load(Ordering::SeqCst)
    }

    pub fn is_unloading(&self) -> bool {
        self.unloading.load(Ordering::SeqCst)
    }

    pub fn has_work(&self) -> bool {
        let q = self.queues.0.lock().unwrap();
        q.running.is_some() || !q.interactive.is_empty() || !q.batch.is_empty()
    }

    pub fn device(&self) -> Option<String> {
        self.device.lock().unwrap().clone()
    }

    pub fn depth(&self) -> (usize, usize) {
        let (lock, _) = &*self.queues;
        let q = lock.lock().unwrap();
        (q.interactive.len(), q.batch.len())
    }

    pub fn counters(&self) -> (u64, u64, u64) {
        (self.done.load(Ordering::SeqCst), self.failed.load(Ordering::SeqCst), self.started.elapsed().as_secs())
    }

    pub fn shutdown(&self) {
        let (lock, cv) = &*self.queues;
        let mut q = lock.lock().unwrap();
        q.stop = true;
        cv.notify_all();
    }
}

/// An explicit hardware choice never falls back because of a typo.
pub fn parse_backend(value: Option<&str>) -> Result<Backend, String> {
    match value {
        None | Some("auto") => Ok(Backend::Auto),
        Some("cpu") => Ok(Backend::Cpu),
        Some("gpu") | Some("metal") => Ok(Backend::Gpu),
        Some("ane") => Ok(Backend::NeuralEngine),
        Some(other) => Err(format!("unknown backend {other:?}; use auto, cpu, gpu or ane")),
    }
}

/// Protect the stable v4 model ID from a renamed v3 GGUF or another family.
fn check_model_identity(model_name: &str, architecture: &str) -> Result<(), String> {
    if model_name == "gigaam" && architecture != "gigaam" {
        return Err(format!("gigaam requires gigaam weights, got {architecture}"));
    }
    if model_name == "gigaam-v4-rnnt" && architecture != "gigaam_v4" {
        return Err(format!("gigaam-v4-rnnt requires gigaam_v4 weights, got {architecture}"));
    }
    Ok(())
}

fn exceeds_model_window(max_audio_ms: Option<u32>, pcm_samples: usize) -> bool {
    max_audio_ms.is_some_and(|limit| pcm_samples > limit as usize * 16)
}

/// Whether a failed load can be fixed by preparing the same file in place: an
/// unprepared-for-ANE error on a backend that would use the Neural Engine.
fn is_unprepared_ane_load(backend: &Backend, error: &wavo::Error) -> bool {
    matches!(backend, Backend::NeuralEngine | Backend::Auto)
        && matches!(
            error,
            wavo::Error::NeuralEngine(message) if message.contains("is not prepared for the Neural Engine")
        )
}

/// First-use ANE remediation: a load that failed only because this program has never prepared
/// the model (fresh cache, rebuilt worker, or an OS update dropped the Core ML cache) is fixed
/// in place by compiling the same installed GGUF once and retrying. No download and no model
/// substitution: `prepare` uses the exact file the load named. Any other load error is returned
/// untouched, and `Ok(false)` (no Neural Engine on this machine) keeps the original error.
pub(crate) fn prepare_and_retry(
    path: &Path,
    backend: Backend,
    error: wavo::Error,
) -> std::result::Result<Model, wavo::Error> {
    if !is_unprepared_ane_load(&backend, &error) {
        return Err(error);
    }
    match wavo::Model::prepare(path, |_| std::ops::ControlFlow::Continue(())) {
        Ok(true) => Model::load_with(path, backend),
        // No Neural Engine on this machine: surface the original load error.
        Ok(false) => Err(error),
        Err(prepare_error) => Err(wavo::Error::NeuralEngine(format!(
            "{error}; preparing the model in place then failed: {prepare_error}"
        ))),
    }
}

#[allow(clippy::too_many_arguments)]
fn run(
    model_name: &str,
    kind: &Kind,
    held: &mut Option<LoadedModel>,
    done: &AtomicU64,
    failed: &AtomicU64,
    loaded: &AtomicBool,
    device: &Mutex<Option<String>>,
    queue_ms: u64,
) -> Response {
    if model_name == crate::tinyasr::MODEL_ID {
        return run_tinyasr(kind, held, done, failed, loaded, device, queue_ms);
    }
    match kind {
        Kind::Load { path, backend } => {
            let backend = match parse_backend(backend.as_deref()) {
                Ok(backend) => backend,
                Err(message) => return Response::Failed { message },
            };
            let started = Instant::now();
            let outcome = Model::load_with(path, backend)
                .or_else(|error| prepare_and_retry(path, backend, error));
            match outcome {
                Ok(m) => {
                    if let Err(message) = check_model_identity(model_name, m.architecture()) {
                        failed.fetch_add(1, Ordering::SeqCst);
                        return Response::Failed { message };
                    }
                    let dev = m.device().to_string();
                    *device.lock().unwrap() = Some(dev.clone());
                    *held = Some(LoadedModel::Wavo(m));
                    loaded.store(true, Ordering::SeqCst);
                    Response::Loaded {
                        model: model_name.to_string(),
                        device: dev,
                        load_ms: started.elapsed().as_millis() as u64,
                    }
                }
                Err(e) => {
                    failed.fetch_add(1, Ordering::SeqCst);
                    Response::Failed { message: format!("load: {e}") }
                }
            }
        }
        Kind::Unload => {
            *held = None;
            loaded.store(false, Ordering::SeqCst);
            *device.lock().unwrap() = None;
            Response::Unloaded { model: model_name.to_string() }
        }
        Kind::Transcribe { pcm, language, window_ms } => {
            let Some(LoadedModel::Wavo(m)) = held.as_ref() else {
                return Response::Failed { message: "model not loaded".into() };
            };
            let started = Instant::now();
            let mut options = Options::default();
            options.language = language.clone().filter(|_| m.takes_language());
            let exceeds_model_window = exceeds_model_window(m.max_audio_ms(), pcm.len());
            let outcome = match window_ms {
                Some(window) => {
                    options.window_ms = Some(*window);
                    m.transcribe_long(pcm, &options, |_| std::ops::ControlFlow::Continue(()))
                        .map_err(|e| e.to_string())
                }
                None if exceeds_model_window => m
                    .transcribe_long(pcm, &options, |_| std::ops::ControlFlow::Continue(()))
                    .map_err(|e| e.to_string()),
                None => m.transcribe_with(pcm, &options).map_err(|e| e.to_string()),
            };
            match outcome {
                Ok(t) => {
                    done.fetch_add(1, Ordering::SeqCst);
                    Response::Text {
                        text: t.text,
                        asr_ms: started.elapsed().as_millis() as u64,
                        queue_ms,
                        tokens: t
                            .tokens
                            .iter()
                            .map(|tok| TokenOut { text: tok.piece.clone(), start_ms: tok.start_ms })
                            .collect(),
                        // wavo's Transcript exposes neither per-token logprobs nor the
                        // no-speech probability, so both stay null (see TODO.md).
                        confidence: None,
                        no_speech_prob: None,
                    }
                }
                Err(message) => {
                    failed.fetch_add(1, Ordering::SeqCst);
                    Response::Failed { message: format!("transcribe: {message}") }
                }
            }
        }
    }
}

fn run_tinyasr(
    kind: &Kind, held: &mut Option<LoadedModel>, done: &AtomicU64, failed: &AtomicU64,
    loaded: &AtomicBool, device: &Mutex<Option<String>>, queue_ms: u64,
) -> Response {
    let started = Instant::now();
    let result = match kind {
        Kind::Load { path, backend } => {
            if !matches!(backend.as_deref(), None | Some("auto") | Some("cpu")) {
                return Response::Failed { message: "tinyasr supports CPU only".into() };
            }
            // Never replace a live helper until the new one has validated its model.
            TinyAsr::load(path).map(|m| {
                *held = Some(LoadedModel::TinyAsr(m));
                let dev = "cpu".to_string();
                *device.lock().unwrap() = Some(dev.clone());
                loaded.store(true, Ordering::SeqCst);
                Response::Loaded { model: crate::tinyasr::MODEL_ID.into(), device: dev,
                    load_ms: started.elapsed().as_millis() as u64 }
            })
        }
        Kind::Unload => {
            *held = None;
            loaded.store(false, Ordering::SeqCst);
            *device.lock().unwrap() = None;
            return Response::Unloaded { model: crate::tinyasr::MODEL_ID.into() };
        }
        Kind::Transcribe { pcm, language, window_ms: _ } => {
            let Some(LoadedModel::TinyAsr(m)) = held.as_mut() else {
                return Response::Failed { message: "tinyasr model not loaded".into() };
            };
            match m.transcribe(pcm, language.as_deref()) {
                Ok((text, tokens)) => {
                    done.fetch_add(1, Ordering::SeqCst);
                    Ok(Response::Text { text, tokens, asr_ms: started.elapsed().as_millis() as u64,
                        queue_ms, confidence: None, no_speech_prob: None })
                }
                Err(error) => Err(error),
            }
        }
    };
    result.unwrap_or_else(|message| {
        failed.fetch_add(1, Ordering::SeqCst);
        Response::Failed { message }
    })
}

/// Both cancel gates around one inference call, in the order the worker applies them.
///
/// The pre-run gate avoids starting work for an already-cancelled job; the post-run gate
/// catches a cancel that landed while `run` was in flight, since wavo cannot abort
/// inference (RESEARCH 2.5). Keeping the pair in one function is what makes the wiring
/// testable: a fake `run` can flip the flag between the two checks.
fn run_with_cancel_gate<F>(cancelled: &AtomicBool, run: F) -> Response
where
    F: FnOnce() -> Response,
{
    if cancelled.load(Ordering::SeqCst) {
        return Response::Cancelled;
    }
    let response = run();
    finalize_response(cancelled.load(Ordering::SeqCst), response)
}

/// Decides what the router sees when a job answers: a cancel that landed while
/// inference was running drops the result (wavo has no abort), except an
/// unload ack, which its caller still needs.
pub fn finalize_response(cancelled: bool, response: Response) -> Response {
    if cancelled && !matches!(response, Response::Unloaded { .. }) {
        Response::Cancelled
    } else {
        response
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn failed_batch_part_skips_queued_inference_before_router_runs() {
        let (tx, rx) = std::sync::mpsc::channel();
        let handle = ModelHandle::spawn("unloaded".into(), tx);
        let flag = Arc::new(AtomicBool::new(false));
        for seq in 0..3 {
            handle.submit_with_flag(
                Kind::Transcribe { pcm: vec![0.0], language: None, window_ms: None },
                Priority::Batch,
                Meta::BatchChunk { group: 1, seq, total: 3, request_id: 7 },
                Arc::clone(&flag),
            ).unwrap();
        }
        let receive = || rx.recv_timeout(std::time::Duration::from_secs(2)).unwrap().response;
        assert!(matches!(receive(), Response::Failed { .. }));
        assert!(flag.load(Ordering::SeqCst));
        assert!(matches!(receive(), Response::Cancelled));
        assert!(matches!(receive(), Response::Cancelled));
        handle.shutdown();
    }

    #[test]
    fn backend_selection_is_explicit() {
        assert_eq!(parse_backend(Some("cpu")).unwrap(), Backend::Cpu);
        assert_eq!(parse_backend(Some("gpu")).unwrap(), Backend::Gpu);
        assert_eq!(parse_backend(Some("metal")).unwrap(), Backend::Gpu);
        assert_eq!(parse_backend(Some("ane")).unwrap(), Backend::NeuralEngine);
        assert_eq!(parse_backend(None).unwrap(), Backend::Auto);
        assert!(parse_backend(Some("cpo")).is_err());
    }

    #[test]
    fn gigaam_model_ids_require_their_matching_architectures() {
        assert!(check_model_identity("gigaam-v4-rnnt", "gigaam_v4").is_ok());
        assert!(check_model_identity("gigaam-v4-rnnt", "gigaam").is_err());
        assert!(check_model_identity("gigaam-v4-rnnt", "parakeet").is_err());
        assert!(check_model_identity("parakeet-ultra", "parakeet").is_ok());
        assert!(check_model_identity("gigaam", "gigaam").is_ok());
        assert!(check_model_identity("gigaam", "gigaam_v4").is_err());
        assert!(check_model_identity("gigaam", "gigaam_zapformer").is_err());
        assert!(check_model_identity("gigaam-v4-rnnt", "gigaam_zapformer").is_err());
    }

    #[test]
    fn audio_over_a_models_window_uses_long_transcription() {
        let above_v3_window = 25_001usize * 16;
        assert!(exceeds_model_window(Some(25_000), above_v3_window));
        assert!(!exceeds_model_window(Some(25_000), 25_000usize * 16));
        assert!(!exceeds_model_window(None, 60_000usize * 16));
    }

    fn text() -> Response {
        Response::Text { text: "hi".into(), asr_ms: 1, queue_ms: 0, tokens: Vec::new(), confidence: None, no_speech_prob: None }
    }

    #[test]
    fn text_becomes_cancelled_when_the_flag_landed_after_run() {
        assert!(matches!(finalize_response(true, text()), Response::Cancelled));
    }

    /// The defect RESEARCH 2.5 names: a cancel must not leave a final behind. This drives the
    /// gate pair, not the helper alone, so deleting the post-run re-check turns it red.
    #[test]
    fn cancel_landing_during_run_suppresses_the_final() {
        let cancelled = AtomicBool::new(false);
        let response = run_with_cancel_gate(&cancelled, || {
            cancelled.store(true, Ordering::SeqCst); // arrives mid-inference
            text()
        });
        assert!(matches!(response, Response::Cancelled), "late cancel let a final through");
    }

    #[test]
    fn already_cancelled_job_never_runs() {
        let cancelled = AtomicBool::new(true);
        let response = run_with_cancel_gate(&cancelled, || panic!("run must not start"));
        assert!(matches!(response, Response::Cancelled));
    }

    #[test]
    fn unload_ack_survives_a_late_cancel() {
        let cancelled = AtomicBool::new(false);
        let response = run_with_cancel_gate(&cancelled, || {
            cancelled.store(true, Ordering::SeqCst);
            Response::Unloaded { model: "m".into() }
        });
        assert!(matches!(response, Response::Unloaded { .. }), "unload caller must still see its ack");
    }

    #[test]
    fn text_is_preserved_when_not_cancelled() {
        let response = Response::Text {
            text: "hi".into(),
            asr_ms: 1,
            queue_ms: 0,
            tokens: Vec::new(),
            confidence: None,
            no_speech_prob: None,
        };
        match finalize_response(false, response) {
            Response::Text { text, .. } => assert_eq!(text, "hi"),
            other => panic!("expected text, got {other:?}"),
        }
    }

    #[test]
    fn unload_ack_is_preserved_even_when_cancelled() {
        let response = Response::Unloaded { model: "m".into() };
        match finalize_response(true, response) {
            Response::Unloaded { model } => assert_eq!(model, "m"),
            other => panic!("expected unloaded, got {other:?}"),
        }
    }

    #[test]
    fn only_the_unprepared_ane_load_error_is_remediable() {
        let unprepared = wavo::Error::NeuralEngine(
            "the model is not prepared for the Neural Engine: run `wavo pull` or wavo::Model::prepare".into(),
        );
        assert!(is_unprepared_ane_load(&Backend::NeuralEngine, &unprepared));
        assert!(is_unprepared_ane_load(&Backend::Auto, &unprepared));
        // A GPU-forced load never goes through the Neural Engine path.
        assert!(!is_unprepared_ane_load(&Backend::Gpu, &unprepared));
        // Any other load failure (corrupt file, permissions, Core ML crash) must not
        // trigger a pointless prepare-and-retry loop.
        assert!(!is_unprepared_ane_load(&Backend::NeuralEngine, &wavo::Error::Model("bad".into())));
        assert!(!is_unprepared_ane_load(&Backend::Auto, &wavo::Error::NeuralEngine("compile failed".into())));
    }

    #[test]
    fn a_missing_file_is_not_an_unprepared_model() {
        // The live failure mode this guards: a removed or unreadable GGUF must surface its
        // own error, not be mistaken for a preparation gap.
        let io: wavo::Error = std::fs::read("/nonexistent/model.gguf").unwrap_err().into();
        assert!(!is_unprepared_ane_load(&Backend::Auto, &io));
    }
}
