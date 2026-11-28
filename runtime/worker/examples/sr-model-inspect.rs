//! Validates a local GigaAM-v4 GGUF with the same native engine as sr-worker.
//! Used only during an explicit local import; no Python and no network.
use std::path::PathBuf;

fn inspect() -> Result<(), String> {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    if args.len() != 1 {
        return Err("usage: sr-model-inspect /absolute/path/to/model.gguf".into());
    }
    let path = PathBuf::from(&args[0]);
    if !path.is_absolute() || !path.is_file() {
        return Err("model must be an existing absolute file path".into());
    }
    let model = wavo::Model::load_with(&path, wavo::Backend::Cpu).map_err(|e| e.to_string())?;
    if model.architecture() != "gigaam_v4" {
        return Err(format!("expected gigaam_v4, got {}", model.architecture()));
    }
    println!("{}", serde_json::json!({
        "architecture": model.architecture(),
        "model_id": "gigaam-v4-rnnt",
        "languages": model.languages(),
        "validated": true
    }));
    Ok(())
}

fn main() {
    if let Err(error) = inspect() {
        eprintln!("model validation failed: {error}");
        std::process::exit(1);
    }
}
