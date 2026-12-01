//! `meteor-dart-gen [--all DIR]`: writes the generated Dart into the checkout
//! it is built in, for `just ffi-gen` to format. With `--all DIR` it writes
//! every type into `DIR` instead, also those Dart still writes by hand.

use meteor_dart_gen::{Externals, Surface};
use std::path::{Path, PathBuf};
use std::process::ExitCode;

fn write(root: &Path, externals: Externals) -> Result<Vec<String>, Box<dyn std::error::Error>> {
    let source = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let surface = Surface::read(&source, externals)?;
    let files = surface.generate()?;
    for (path, text) in &files {
        let path = root.join(path);
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir)?;
        }
        std::fs::write(path, text)?;
    }
    Ok(files.into_keys().collect())
}

fn main() -> ExitCode {
    let mut args = std::env::args().skip(1);
    let (root, externals) = match (args.next().as_deref(), args.next()) {
        (None, _) => (
            Path::new(env!("CARGO_MANIFEST_DIR")).join("../.."),
            Externals::Kept,
        ),
        (Some("--all"), Some(dir)) => (PathBuf::from(dir), Externals::Generated),
        _ => {
            eprintln!("usage: meteor-dart-gen [--all DIR]");
            return ExitCode::FAILURE;
        }
    };
    match write(&root, externals) {
        Ok(files) => {
            for file in files {
                println!("{file}");
            }
            ExitCode::SUCCESS
        }
        Err(error) => {
            eprintln!("meteor-dart-gen: {error}");
            ExitCode::FAILURE
        }
    }
}
