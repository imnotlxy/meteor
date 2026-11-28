//! What a crash leaves next to a saved file, and what the next start removes.

use super::*;
use meteor_net::testing::scratch_dir;

fn write(path: &Path, bytes: &[u8]) {
    if let Err(error) = std::fs::create_dir_all(path.parent().unwrap_or(Path::new(".")))
        .and_then(|()| std::fs::write(path, bytes))
    {
        panic!("{path:?}: {error}");
    }
}

fn names_in(folder: &Path) -> Vec<String> {
    let entries = std::fs::read_dir(folder).into_iter().flatten().flatten();
    let mut names: Vec<_> = entries
        .map(|entry| entry.file_name().to_string_lossy().into_owned())
        .collect();
    names.sort();
    names
}

/// A journal entry naming `path`, as one a save wrote before a crash.
fn note(journal: &Path, path: &Path) {
    let noted = create_private_folder(journal).and_then(|()| record_staged(journal, path));
    if let Err(error) = noted {
        panic!("{error}");
    }
}

#[test]
fn what_a_crash_left_next_to_a_saved_file_is_cleared_on_the_next_start() {
    let scratch = scratch_dir("replace-crash");
    let (chosen, journal) = (scratch.join("chosen"), scratch.join("journal"));
    write(&chosen.join("saved.bin"), b"what the user had");
    let places = ReplacePlaces {
        journal: &journal,
        private_folder: &scratch.join("attempt"),
    };
    match StagedFile::create(&chosen.join("saved.bin"), &places) {
        Ok(staged) => std::mem::forget(staged),
        Err(_) => panic!("could not stage the file"),
    }
    assert_eq!(names_in(&chosen).len(), 2);

    remove_staged_leftovers(&journal);

    assert_eq!(names_in(&chosen), ["saved.bin"]);
    assert_eq!(
        std::fs::read(chosen.join("saved.bin")).ok().as_deref(),
        Some(&b"what the user had"[..])
    );
    assert!(names_in(&journal).is_empty());
}

#[test]
fn an_entry_naming_anything_but_a_staged_file_removes_nothing() {
    let scratch = scratch_dir("replace-crash-others");
    let (chosen, journal) = (scratch.join("chosen"), scratch.join("journal"));
    let kept = [
        chosen.join("saved.bin"),
        chosen.join("visible.bin.0123456789abcdef.meteor-saving"),
        chosen.join(".hidden.bin.0123456789abcdef"),
    ];
    for path in &kept {
        write(path, b"the user's");
        note(&journal, path);
    }
    let folder = chosen.join(".folder.0123456789abcdef.meteor-saving");
    if let Err(error) = std::fs::create_dir_all(&folder) {
        panic!("{error}");
    }
    note(&journal, &folder);

    remove_staged_leftovers(&journal);

    assert_eq!(
        names_in(&chosen),
        [
            ".folder.0123456789abcdef.meteor-saving",
            ".hidden.bin.0123456789abcdef",
            "saved.bin",
            "visible.bin.0123456789abcdef.meteor-saving",
        ]
    );
    assert!(names_in(&journal).is_empty());
}

#[cfg(unix)]
#[test]
fn an_entry_naming_a_link_removes_the_link_alone() {
    let scratch = scratch_dir("replace-crash-link");
    let (chosen, journal) = (scratch.join("chosen"), scratch.join("journal"));
    write(&chosen.join("saved.bin"), b"what the user had");
    let link = chosen.join(".saved.bin.0123456789abcdef.meteor-saving");
    if let Err(error) = std::os::unix::fs::symlink(chosen.join("saved.bin"), &link) {
        panic!("{error}");
    }
    note(&journal, &link);

    remove_staged_leftovers(&journal);

    assert!(link.symlink_metadata().is_ok());
    assert_eq!(
        std::fs::read(chosen.join("saved.bin")).ok().as_deref(),
        Some(&b"what the user had"[..])
    );
    assert!(names_in(&journal).is_empty());
}

#[cfg(target_os = "macos")]
#[test]
fn macos_hands_out_a_replacement_folder_on_the_volume_of_the_file() {
    use std::os::unix::fs::MetadataExt;
    let scratch = scratch_dir("replace-macos-folder");
    let existing = scratch.join("saved.bin");
    write(&existing, b"what the user had");
    let volume = |path: &Path| match std::fs::metadata(path) {
        Ok(metadata) => metadata.dev(),
        Err(error) => panic!("{path:?}: {error}"),
    };

    for target in [existing.clone(), scratch.join("new.bin")] {
        let Some(folder) = platform_replacement_folder(&target) else {
            panic!("no replacement folder for {target:?}");
        };
        assert_eq!(volume(&folder), volume(&scratch), "{folder:?}");
        assert!(names_in(&folder).is_empty(), "{folder:?}");
        let _ = std::fs::remove_dir(&folder);
    }
}
