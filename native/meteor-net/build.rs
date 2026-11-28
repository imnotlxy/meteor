//! Hands the app's version from `pubspec.yaml` to the User-Agent, so that
//! servers see the release rather than this crate's internal version.

use std::{env, fs, path::PathBuf};

fn main() {
    let pubspec = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").unwrap_or_default())
        .join("../../pubspec.yaml");
    println!("cargo::rerun-if-changed={}", pubspec.display());
    let text = match fs::read_to_string(&pubspec) {
        Ok(text) => text,
        Err(error) => panic!("reading {}: {error}", pubspec.display()),
    };
    let version = text
        .lines()
        .find_map(|line| line.strip_prefix("version:"))
        .map(|value| value.trim().split('+').next().unwrap_or_default())
        .filter(|version| !version.is_empty());
    match version {
        Some(version) => println!("cargo::rustc-env=METEOR_APP_VERSION={version}"),
        None => panic!("{} has no version", pubspec.display()),
    }
}
