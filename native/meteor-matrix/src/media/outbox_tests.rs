use super::*;
use crate::testing::scratch_dir;
use ruma::{TransactionId, owned_room_id};
use serde_json::json;

fn recipe(id: &str) -> Recipe {
    Recipe {
        id: id.to_owned(),
        room_id: owned_room_id!("!room:localhost"),
        message_transaction: id.into(),
        file_name: "report.bin".to_owned(),
        size: 5,
        mime_type: "application/octet-stream".to_owned(),
        source: None,
        thumbnail: None,
        blanks: Vec::new(),
        message: json!({ "url": local_file_uri(id) }),
    }
}

fn stored(outbox: &Outbox, id: &str) -> Recipe {
    let recipe = recipe(id);
    let written = outbox
        .create(id)
        .and_then(|()| outbox.store_file(id, b"bytes"))
        .and_then(|()| outbox.write_recipe(&recipe));
    assert!(written.is_ok(), "{written:?}");
    recipe
}

#[test]
fn a_recipe_survives_being_read_back() {
    let dir = scratch_dir("outbox-recipe");
    let outbox = Outbox::new(dir.join("outbox"));
    let recipe = stored(&outbox, "one");

    assert_eq!(outbox.recipe("one").ok(), Some(recipe));
}

#[test]
fn a_changed_recipe_replaces_the_one_before() {
    let dir = scratch_dir("outbox-rewrite");
    let outbox = Outbox::new(dir.join("outbox"));
    let mut recipe = stored(&outbox, "one");
    recipe.message_transaction = TransactionId::new();

    assert!(outbox.write_recipe(&recipe).is_ok());

    assert_eq!(outbox.recipe("one").ok(), Some(recipe));
}

#[test]
fn only_folders_the_queue_still_names_survive_a_sweep() {
    let dir = scratch_dir("outbox-sweep");
    let outbox = Outbox::new(dir.join("outbox"));
    stored(&outbox, "kept");
    stored(&outbox, "orphan");

    outbox.keep_only(&HashSet::from(["kept".to_owned()]));

    assert!(outbox.recipe("kept").is_ok());
    assert!(outbox.recipe("orphan").is_err());
}

#[test]
fn a_local_address_names_the_file_or_its_thumbnail_and_no_other_is_local() {
    let dir = scratch_dir("outbox-local");
    let outbox = Outbox::new(dir.join("outbox"));
    let recipe = stored(&outbox, "one");
    assert!(outbox.store_thumbnail("one", b"small").is_ok());

    let file = outbox.local_file(&local_file_uri("one"));
    let thumbnail = outbox.local_file(&local_thumbnail_uri("one"));

    assert_eq!(file.and_then(Result::ok), outbox.file_path(&recipe).ok());
    assert_eq!(
        thumbnail.and_then(Result::ok),
        outbox.thumbnail_path("one").ok()
    );
    let foreign = OwnedMxcUri::from("mxc://localhost/one");
    assert!(outbox.local_file(&foreign).is_none());
}

#[test]
fn a_local_address_of_a_file_kept_elsewhere_leads_there() {
    let dir = scratch_dir("outbox-elsewhere");
    let outbox = Outbox::new(dir.join("outbox"));
    let picked = dir.join("picked");
    assert!(std::fs::write(&picked, b"bytes").is_ok());
    let mut recipe = recipe("one");
    recipe.source = SourceFile::inspect(&picked).ok();
    assert!(outbox.create("one").is_ok());
    assert!(outbox.write_recipe(&recipe).is_ok());

    let file = outbox.local_file(&local_file_uri("one"));

    assert_eq!(file.and_then(Result::ok), Some(picked));
}

#[test]
fn an_address_cannot_climb_out_of_the_outbox() {
    let dir = scratch_dir("outbox-climb");
    let outbox = Outbox::new(dir.join("outbox"));
    let uri = OwnedMxcUri::from(format!("mxc://{LOCAL_SERVER}/..%2F..%2Fsecret"));

    let answer = outbox.local_file(&uri);

    assert!(answer.is_none_or(|path| path.is_err()), "{uri}");
}

#[test]
fn an_id_that_is_no_plain_name_has_no_folder_and_removes_none() {
    let dir = scratch_dir("outbox-names");
    let outbox = Outbox::new(dir.join("outbox"));
    stored(&outbox, "one");
    let outside = dir.join("outside");
    assert!(std::fs::create_dir(&outside).is_ok());
    let absolute = outside.to_string_lossy().into_owned();

    for id in ["", ".", "..", "../outside", "one/../../outside", &absolute] {
        outbox.remove(id);
        let made = outbox.create(id).map_err(|error| error.kind());
        assert_eq!(made, Err(io::ErrorKind::InvalidInput), "{id:?}");
        let written = outbox.store_file(id, b"bytes");
        assert!(written.is_err(), "{id:?}");
        assert!(outbox.recipe(id).is_err(), "{id:?}");
        assert!(outbox.thumbnail_path(id).is_err(), "{id:?}");
        assert!(outbox.file_path(&recipe(id)).is_err(), "{id:?}");
    }

    assert!(outside.is_dir());
    assert_eq!(
        std::fs::read_dir(&outside).map(Iterator::count).ok(),
        Some(0)
    );
    assert!(outbox.recipe("one").is_ok());
}

#[test]
fn the_ids_this_app_and_the_sdk_made_keep_their_folders() {
    let dir = scratch_dir("outbox-made");
    let outbox = Outbox::new(dir.join("outbox"));
    let made = TransactionId::new();

    assert!(outbox.has_room_for("8f14e45f-ceea-467f-a8b1-3c0d5e1f2a3b"));
    assert!(outbox.has_room_for("m_1700000000000"));
    stored(&outbox, made.as_str());
    assert!(outbox.recipe(made.as_str()).is_ok());
}

#[test]
fn a_copy_shorter_than_expected_says_so() {
    let dir = scratch_dir("outbox-short");
    let outbox = Outbox::new(dir.join("outbox"));
    assert!(outbox.create("one").is_ok());
    let picked = dir.join("picked");
    assert!(std::fs::write(&picked, b"bytes").is_ok());
    let Ok(file) = File::open(&picked) else {
        panic!("the file is gone");
    };

    assert_eq!(outbox.copy_file("one", &file, 6).ok(), Some(false));
    assert!(outbox.create("two").is_ok());
    let Ok(file) = File::open(&picked) else {
        panic!("the file is gone");
    };
    assert_eq!(outbox.copy_file("two", &file, 5).ok(), Some(true));
    assert!(outbox.create("three").is_ok());
    let Ok(file) = File::open(&picked) else {
        panic!("the file is gone");
    };
    assert_eq!(outbox.copy_file("three", &file, 4).ok(), Some(false));
}

#[test]
fn a_file_is_unchanged_until_it_is_touched_or_resized() {
    let dir = scratch_dir("outbox-unchanged");
    let picked = dir.join("picked");
    assert!(std::fs::write(&picked, b"bytes").is_ok());
    let Ok(source) = SourceFile::inspect(&picked) else {
        panic!("the file is gone");
    };
    let Ok(file) = File::options().write(true).open(&picked) else {
        panic!("the file is gone");
    };

    assert_eq!(source.is_unchanged(&file, 5).ok(), Some(true));
    assert_eq!(source.is_unchanged(&file, 6).ok(), Some(false));

    let later = SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(1);
    assert!(file.set_modified(later).is_ok());
    assert_eq!(source.is_unchanged(&file, 5).ok(), Some(false));
}
