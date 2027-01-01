//! Scout and Cue are not part of the public code. With their files in `models/` they are built in;
//! without them Jarvis uses its fixed rules and the assistant.
use std::{env, fs, path::Path};

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=models");
    println!("cargo:rustc-check-cfg=cfg(own_models)");
    let out = env::var("OUT_DIR").unwrap();
    let mut all = true;
    for name in ["route.json", "compact.json"] {
        let bytes = fs::read(Path::new("models").join(name)).unwrap_or_default();
        all &= !bytes.is_empty();
        fs::write(Path::new(&out).join(name), bytes).unwrap();
    }
    if all { println!("cargo:rustc-cfg=own_models"); }
}
