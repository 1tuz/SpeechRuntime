use std::io::Read;
fn main() {
 let model_path = std::env::args().nth(1).unwrap();
 let b = std::fs::read(model_path).unwrap();
 let m = tinyasr::model::Model::from_bytes(&b).unwrap();
 let mut bytes=Vec::new(); std::io::stdin().read_to_end(&mut bytes).unwrap();
 let audio: Vec<f32> = bytes.chunks_exact(4).map(|b| f32::from_le_bytes(b.try_into().unwrap())).collect();
 let lang=m.lang_index("ru").unwrap();
 let (out,t) = m.encode_audio(&audio,lang).unwrap();
 eprintln!("encoder frames={t} samples={} output={}",audio.len(),out.len());
}
