// SPDX-License-Identifier: GPL-3.0-or-later
// Optional local adapter for tinyasr. No audio or recognized text is written to disk.
use std::io::{self, BufReader, BufWriter, Read, Write};
use std::path::Path;
use tinyasr::{Files, Models, Transcription, Word, DEFAULT_BEAM};

const MAX_SAMPLES: usize = 16000 * 180;
const MAX_REPLY: usize = 4 * 1024 * 1024;
const MAX_WORDS: usize = 100_000;

fn put_string(out: &mut Vec<u8>, value: &str) {
    out.extend_from_slice(&(value.len() as u32).to_le_bytes());
    out.extend_from_slice(value.as_bytes());
}

fn reply(out: &mut impl Write, status: u8, text: &str, words: &[Word]) -> io::Result<()> {
    let mut frame = vec![status];
    put_string(&mut frame, text);
    frame.extend_from_slice(&(words.len() as u32).to_le_bytes());
    for word in words {
        let start = (word.start.max(0.0) * 1000.0).round() as u32;
        frame.extend_from_slice(&start.to_le_bytes());
        put_string(&mut frame, &word.text);
    }
    if frame.len() > MAX_REPLY || words.len() > MAX_WORDS {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "response too large"));
    }
    out.write_all(&(frame.len() as u32).to_le_bytes())?;
    out.write_all(&frame)?;
    out.flush()
}

fn load(asr: &Path, vad: &Path) -> Result<Models, String> {
    let a = std::fs::read(asr).map_err(|e| format!("read recognizer: {e}"))?;
    let v = std::fs::read(vad).map_err(|e| format!("read VAD: {e}"))?;
    let mut models = Models::load(Files { asr: &a, vad: &v }).map_err(str::to_string)?;
    let langs = models.langs();
    if langs.len() != 3 || !["en", "ru", "uk"].iter().all(|l| langs.contains(l)) {
        return Err("expected the en-ru-uk model".into());
    }
    let threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1).min(4);
    models.set_threads(threads);
    Ok(models)
}

fn transcript(models: &Models, pcm: &[f32], language: &str) -> (String, Vec<Word>) {
    let allowed: Vec<&str> = if language.is_empty() { vec!["ru", "en"] } else { vec![language] };
    let mut transcription = Transcription::new(models, &allowed, DEFAULT_BEAM);
    transcription.push(pcm);
    transcription.finish();
    let words: Vec<Word> = transcription.flatten().collect();
    let mut text = String::new();
    for word in &words {
        if !text.is_empty() && !word.join { text.push(' '); }
        text.push_str(&word.text);
    }
    (text, words)
}

fn serve(models: &Models, input: &mut impl Read, output: &mut impl Write) -> io::Result<()> {
    reply(output, 0, "tinyasr-ready-ru-en-v2", &[])?;
    loop {
        let mut count = [0_u8; 4];
        // Clean EOF means the parent unloaded the model or exited.
        match input.read(&mut count[..1])? { 0 => return Ok(()), _ => {} }
        input.read_exact(&mut count[1..])?;
        let count = u32::from_le_bytes(count) as usize;
        let mut n = [0]; input.read_exact(&mut n)?;
        if count == 0 || count > MAX_SAMPLES || n[0] > 2 {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "invalid request length"));
        }
        let mut language = vec![0; n[0] as usize];
        input.read_exact(&mut language)?;
        let language = std::str::from_utf8(&language).map_err(io::Error::other)?;
        if !matches!(language, "" | "en" | "ru") {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "unsupported language"));
        }
        let mut pcm = Vec::with_capacity(count);
        let mut sample = [0; 4];
        for _ in 0..count {
            input.read_exact(&mut sample)?;
            let value = f32::from_le_bytes(sample);
            if !value.is_finite() { return Err(io::Error::new(io::ErrorKind::InvalidData, "non-finite PCM")); }
            pcm.push(value.clamp(-1.0, 1.0));
        }
        let (text, words) = transcript(models, &pcm, language);
        reply(output, 0, &text, &words)?;
    }
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    if args.len() != 3 || !(args[0] == "--check" || args[0] == "--serve") {
        return Err("usage: sr-tinyasr --check|--serve model.tzf silero_vad.onnx".into());
    }
    let models = load(Path::new(&args[1]), Path::new(&args[2]));
    if args[0] == "--check" { models?; return Ok(()); }
    let mut output = BufWriter::new(io::stdout().lock());
    let models = match models {
        Ok(m) => m,
        Err(error) => { reply(&mut output, 1, &error, &[])?; return Err(error.into()); }
    };
    serve(&models, &mut BufReader::new(io::stdin().lock()), &mut output)?;
    Ok(())
}
