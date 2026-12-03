//! Optional GPL helper transport. The Wavo worker does not link tinyasr.
//! One child per loaded model; the existing model queue, cancellation and idle
//! unload policy own its lifetime. PCM and words cross local pipes only.
use crate::engine::TokenOut;
use std::io::{self, BufReader, BufWriter, Cursor, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{self, Receiver, SyncSender};
use std::thread;
use std::time::Duration;

pub const MODEL_ID: &str = "tinyasr-en-ru-uk";
const MAX_SAMPLES: usize = 16000 * 180;
const MAX_REPLY: usize = 4 * 1024 * 1024;
const MAX_WORDS: usize = 100_000;
type Transcript = (String, Vec<TokenOut>);
type Answer = Result<Transcript, String>;
struct Request { pcm: Vec<f32>, language: String }

pub struct TinyAsr {
    child: Child,
    model_path: PathBuf,
    requests: SyncSender<Request>,
    replies: Receiver<Answer>,
    usable: bool,
}

fn u32_from(r: &mut impl Read) -> io::Result<u32> {
    let mut bytes = [0; 4];
    r.read_exact(&mut bytes)?;
    Ok(u32::from_le_bytes(bytes))
}

fn string_from(r: &mut Cursor<&[u8]>) -> Result<String, String> {
    let n = u32_from(r).map_err(|e| e.to_string())? as usize;
    if n > r.get_ref().len().saturating_sub(r.position() as usize) {
        return Err("truncated tinyasr string".into());
    }
    let mut bytes = vec![0; n];
    r.read_exact(&mut bytes).map_err(|e| e.to_string())?;
    String::from_utf8(bytes).map_err(|_| "non-UTF8 tinyasr response".into())
}

fn decode_reply(data: &[u8]) -> Answer {
    let mut r = Cursor::new(data);
    let mut status = [0];
    r.read_exact(&mut status).map_err(|e| e.to_string())?;
    let text = string_from(&mut r)?;
    let n = u32_from(&mut r).map_err(|e| e.to_string())? as usize;
    if n > MAX_WORDS || n > data.len().saturating_sub(r.position() as usize) / 8 {
        return Err("invalid tinyasr word count".into());
    }
    let mut tokens = Vec::with_capacity(n);
    for _ in 0..n {
        let start_ms = u32_from(&mut r).map_err(|e| e.to_string())?;
        let text = string_from(&mut r)?;
        tokens.push(TokenOut { text, start_ms });
    }
    if r.position() as usize != data.len() { return Err("trailing tinyasr response data".into()); }
    match status[0] {
        0 => Ok((text, tokens)),
        1 => Err(format!("tinyasr: {text}")),
        _ => Err("invalid tinyasr status".into()),
    }
}

fn read_reply(r: &mut impl Read) -> Answer {
    let n = u32_from(r).map_err(|e| format!("tinyasr pipe: {e}"))? as usize;
    if !(9..=MAX_REPLY).contains(&n) { return Err("invalid tinyasr response length".into()); }
    let mut data = vec![0; n];
    r.read_exact(&mut data).map_err(|e| format!("tinyasr pipe: {e}"))?;
    decode_reply(&data)
}

fn write_request(w: &mut impl Write, req: Request) -> io::Result<()> {
    w.write_all(&(req.pcm.len() as u32).to_le_bytes())?;
    w.write_all(&[req.language.len() as u8])?;
    w.write_all(req.language.as_bytes())?;
    // Buffered writes keep the protocol bounded without a second PCM byte copy.
    for sample in req.pcm {
        w.write_all(&sample.clamp(-1.0, 1.0).to_le_bytes())?;
    }
    w.flush()
}

fn normalize_language(language: Option<&str>) -> Result<String, String> {
    let language = language.unwrap_or("").trim().to_ascii_lowercase();
    if language.is_empty() || language == "auto" { return Ok(String::new()); }
    let code = language.split(['-', '_']).next().unwrap_or("");
    match code {
        "en" | "ru" => Ok(code.into()),
        _ => Err(format!("tinyasr does not support language {language:?}; use en, ru or auto")),
    }
}

impl TinyAsr {
    pub fn load(path: &Path) -> Result<Self, String> {
        if !path.is_absolute() || !path.is_file() {
            return Err("tinyasr requires an installed absolute .tzf path".into());
        }
        let folder = path.parent().ok_or("tinyasr model folder missing")?;
        let executable = folder.join("sr-tinyasr");
        let vad = folder.join("silero_vad.onnx");
        if !executable.is_file() || !vad.is_file() {
            return Err("tinyasr helper or Silero VAD is missing; install the complete local pack".into());
        }
        let mut child = Command::new(executable)
            .arg("--serve").arg(path).arg(vad)
            .stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null())
            .spawn().map_err(|e| format!("start tinyasr: {e}"))?;
        let stdin = child.stdin.take().expect("piped stdin");
        let stdout = child.stdout.take().expect("piped stdout");
        let (requests, rx) = mpsc::sync_channel::<Request>(1);
        let (tx, replies) = mpsc::sync_channel::<Answer>(1);
        let io = thread::Builder::new().name("tinyasr-io".into()).spawn(move || {
            let mut reader = BufReader::new(stdout);
            let mut writer = BufWriter::with_capacity(64 * 1024, stdin);
            // Startup handshake proves that both assets were actually parsed.
            let ready = read_reply(&mut reader);
            let ok = ready.is_ok();
            if tx.send(ready).is_err() || !ok { return; }
            while let Ok(req) = rx.recv() {
                let result = write_request(&mut writer, req)
                    .map_err(|e| format!("tinyasr pipe: {e}"))
                    .and_then(|_| read_reply(&mut reader));
                let ok = result.is_ok();
                if tx.send(result).is_err() || !ok { return; }
            }
        });
        if let Err(error) = io {
            let _ = child.kill(); let _ = child.wait();
            return Err(format!("start tinyasr I/O thread: {error}"));
        }
        let mut helper = Self { child, model_path: path.to_path_buf(), requests, replies, usable: true };
        let (ready, tokens) = helper.receive(Duration::from_secs(45))?;
        if ready != "tinyasr-ready-ru-en-v2" || !tokens.is_empty() {
            return Err("incompatible tinyasr helper protocol".into());
        }
        Ok(helper)
    }

    fn receive(&mut self, timeout: Duration) -> Answer {
        match self.replies.recv_timeout(timeout) {
            Ok(Ok(reply)) => Ok(reply),
            Ok(Err(message)) => { self.invalidate(); Err(message) }
            Err(error) => { self.invalidate(); Err(format!("tinyasr did not respond: {error}")) }
        }
    }

    fn invalidate(&mut self) {
        self.usable = false;
        let _ = self.child.kill();
        let _ = self.child.wait();
    }

    pub fn transcribe(&mut self, pcm: &[f32], language: Option<&str>) -> Answer {
        let language = normalize_language(language)?;
        if pcm.is_empty() { return Ok((String::new(), Vec::new())); }
        if pcm.len() > MAX_SAMPLES { return Err("tinyasr input exceeds 180 seconds; use batch splitting".into()); }
        if pcm.iter().any(|x| !x.is_finite()) { return Err("non-finite PCM".into()); }
        if !self.usable {
            let recovered = Self::load(&self.model_path)?;
            *self = recovered;
        }
        if self.requests.try_send(Request { pcm: pcm.to_vec(), language }).is_err() {
            self.invalidate();
            return Err("tinyasr request pipe is unavailable".into());
        }
        // Bounded wait also covers a child stuck reading/writing a pipe. Drop kills it.
        self.receive(Duration::from_secs(180))
    }
}

impl Drop for TinyAsr {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn reply(status: u8, text: &str, count: u32) -> Vec<u8> {
        let mut out = vec![status];
        out.extend_from_slice(&(text.len() as u32).to_le_bytes());
        out.extend_from_slice(text.as_bytes());
        out.extend_from_slice(&count.to_le_bytes());
        out
    }
    #[test]
    fn valid_reply_preserves_unicode() {
        let mut out = reply(0, "hello мир", 1);
        out.extend_from_slice(&42_u32.to_le_bytes());
        out.extend_from_slice(&3_u32.to_le_bytes());
        out.extend_from_slice(b"hey");
        let (text, words) = decode_reply(&out).unwrap();
        assert_eq!(text, "hello мир");
        assert_eq!(words[0].start_ms, 42);
        assert_eq!(words[0].text, "hey");
    }
    #[test]
    fn invalid_frames_are_errors_not_empty_text() {
        assert!(decode_reply(&[]).is_err());
        assert!(decode_reply(&reply(0, "bad", 500_000)).is_err());
        assert!(decode_reply(&reply(1, "bad model", 0)).is_err());
        let mut bad = reply(0, "ok", 0); bad.push(0);
        assert!(decode_reply(&bad).is_err());
    }
    #[test]
    fn explicit_language_is_validated() {
        assert_eq!(normalize_language(Some("ru-RU")).unwrap(), "ru");
        assert_eq!(normalize_language(None).unwrap(), "");
        assert!(normalize_language(Some("de")).is_err());
        assert!(normalize_language(Some("uk")).is_err());
    }
}
