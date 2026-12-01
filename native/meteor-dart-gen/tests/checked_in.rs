//! Holds the committed Dart to what Rust says now: a command, an event or a
//! field changed in Rust without `just ffi-gen` fails here, and so does a
//! generated file changed by hand.

use meteor_dart_gen::{Externals, GENERATED_DIRS, Surface, same_code};
use std::collections::BTreeSet;
use std::error::Error;
use std::fs;
use std::path::{Path, PathBuf};

fn checkout() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../..")
}

fn committed_below(dir: &Path, found: &mut BTreeSet<String>) -> std::io::Result<()> {
    for entry in fs::read_dir(dir)? {
        let path = entry?.path();
        if path.is_dir() {
            committed_below(&path, found)?;
        } else if let Ok(relative) = path.strip_prefix(checkout()) {
            found.insert(relative.to_string_lossy().replace('\\', "/"));
        }
    }
    Ok(())
}

#[test]
fn the_committed_dart_is_what_the_generator_writes() -> Result<(), Box<dyn Error>> {
    let surface = Surface::read(&checkout(), Externals::Kept)?;
    let generated = surface.generate()?;
    let mut stale = Vec::new();
    for (path, text) in &generated {
        let committed = fs::read_to_string(checkout().join(path)).unwrap_or_default();
        if !same_code(text, &committed) {
            stale.push(path.as_str());
        }
    }
    assert_eq!(
        stale,
        Vec::<&str>::new(),
        "run `just ffi-gen` and commit what it writes"
    );

    let mut committed = BTreeSet::new();
    for dir in GENERATED_DIRS {
        committed_below(&checkout().join(dir), &mut committed)?;
    }
    let written: BTreeSet<String> = generated.into_keys().collect();
    let left_over: Vec<_> = committed.difference(&written).collect();
    assert_eq!(
        left_over,
        Vec::<&String>::new(),
        "nothing generates these any more: delete them"
    );
    Ok(())
}

/// What someone might change by hand in a committed file, each a token that
/// means something: the key of an argument, a type, a default, a name.
const EDITS_BY_HAND: [(&str, &str); 8] = [
    ("'roomId': roomId", "'room Id': roomId"),
    ("'roomId': roomId", "'roomID': roomId"),
    ("Future<void> ", "Future<int> "),
    (" = false,", " = true,"),
    (" as String,", " as String?,"),
    ("({required ", "({"),
    ("  /// ", "  ///  "),
    ("Stream<void> get ", "Stream<void> get x"),
];

#[test]
fn a_committed_file_changed_by_hand_is_no_longer_what_the_generator_writes()
-> Result<(), Box<dyn Error>> {
    let surface = Surface::read(&checkout(), Externals::Kept)?;
    let mut tried = [0; EDITS_BY_HAND.len()];
    for (path, text) in &surface.generate()? {
        let committed = fs::read_to_string(checkout().join(path))?;
        assert!(same_code(text, &committed), "{path}");
        let laid_out_anew = committed.replace('\n', "\n\n\t ");
        assert!(same_code(text, &laid_out_anew), "{path}");
        for (at, (from, to)) in EDITS_BY_HAND.iter().enumerate() {
            if committed.contains(from) {
                let edited = committed.replacen(from, to, 1);
                assert!(!same_code(text, &edited), "{path}: {from} -> {to}");
                tried[at] += 1;
            }
        }
    }
    assert!(tried.iter().all(|files| *files > 0), "{tried:?}");
    Ok(())
}
