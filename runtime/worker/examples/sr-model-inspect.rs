//! Validates a local GigaAM v3 or v4 GGUF with the same native engine as sr-worker.
//! Used only during an explicit local import; no Python and no network.
use std::path::PathBuf;

fn model_id_for_architecture(architecture: &str) -> Result<&'static str, String> {
    match architecture {
        "gigaam" => Ok("gigaam"),
        "gigaam_v4" => Ok("gigaam-v4-rnnt"),
        other => Err(format!("expected gigaam or gigaam_v4, got {other}")),
    }
}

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
    let architecture = model.architecture();
    let model_id = model_id_for_architecture(architecture)?;
    println!(
        "{}",
        serde_json::json!({
            "architecture": architecture,
            "model_id": model_id,
            "languages": model.languages(),
            "validated": true
        })
    );
    Ok(())
}

fn main() {
    if let Err(error) = inspect() {
        eprintln!("model validation failed: {error}");
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::model_id_for_architecture;

    #[test]
    fn maps_v3_and_v4_to_distinct_stable_ids() {
        assert_eq!(model_id_for_architecture("gigaam").unwrap(), "gigaam");
        assert_eq!(
            model_id_for_architecture("gigaam_v4").unwrap(),
            "gigaam-v4-rnnt"
        );
        assert!(model_id_for_architecture("parakeet").is_err());
        assert!(model_id_for_architecture("gigaam_zapformer").is_err());
    }
}
