use super::*;
use crate::testing::scratch_dir;
use ruma::owned_room_id;

fn attachment(transaction: &str) -> ImportedAttachment {
    ImportedAttachment {
        room_id: owned_room_id!("!room:localhost"),
        message_transaction: transaction.into(),
        mime_type: "text/plain".to_owned(),
        message: json!({ "body": "note.txt", "info": {} }),
        file: b"Queued file".to_vec(),
        thumbnail: None,
    }
}

#[test]
fn an_attachment_is_stored_in_the_folder_its_transaction_names() {
    let dir = scratch_dir("imported-stored");
    let media = dir.join("media");

    let staged = stage_imported(&media, attachment("txn1"));

    let folder = staged
        .ok()
        .flatten()
        .map(|recipe| recipe.folder().to_owned());
    assert_eq!(folder.as_deref(), Some("txn1"));
    let file = std::fs::read(media.join("outbox/txn1/file"));
    assert_eq!(file.ok().as_deref(), Some(&b"Queued file"[..]));
}

#[test]
fn a_transaction_that_leads_out_of_the_outbox_stores_and_removes_nothing() {
    let dir = scratch_dir("imported-climb");
    let media = dir.join("media");
    let store = media.join("store");
    assert!(std::fs::create_dir_all(&store).is_ok());
    assert!(std::fs::write(store.join("account.db"), b"rows").is_ok());
    let absolute = store.to_string_lossy().into_owned();

    for transaction in ["../store", "..", ".", &absolute] {
        let staged = stage_imported(&media, attachment(transaction));

        assert!(matches!(staged, Ok(None)), "{transaction:?}");
        let kept = std::fs::read(store.join("account.db"));
        assert_eq!(kept.ok().as_deref(), Some(&b"rows"[..]), "{transaction:?}");
        let entries = std::fs::read_dir(&store).map(Iterator::count);
        assert_eq!(entries.ok(), Some(1), "{transaction:?}");
    }
}
