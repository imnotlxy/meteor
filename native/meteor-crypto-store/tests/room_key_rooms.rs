//! One Megolm session ID sent for two rooms: each room keeps its own copy, in
//! the file the SDK reads, which has one row per session ID.

use matrix_sdk_crypto::{
    Account,
    olm::{InboundGroupSession, SenderData, SenderDataType},
    store::{CryptoStore, types::Changes},
};
use matrix_sdk_sqlite::SqliteCryptoStore;
use meteor_crypto_store::OlmStore;
use ruma::{RoomId, device_id, room_id, user_id};
use std::error::Error;
use tempfile::tempdir;

type TestResult = Result<(), Box<dyn Error>>;

fn first_room() -> &'static RoomId {
    room_id!("!first:example.org")
}

fn other_room() -> &'static RoomId {
    room_id!("!other:example.org")
}

/// A room key of `first_room`, and the same session sent on for
/// `other_room`.
async fn session_in_two_rooms() -> Result<(InboundGroupSession, InboundGroupSession), Box<dyn Error>>
{
    let account = Account::with_device_id(user_id!("@alice:example.org"), device_id!("DEVICE"));
    let (_, mut first) = account
        .create_group_session_pair_with_defaults(first_room())
        .await;
    first.sender_data = SenderData::unknown();
    let mut exported = first.export().await;
    exported.room_id = other_room().to_owned();
    let mut other = InboundGroupSession::from_export(&exported)?;
    other.sender_data = SenderData::unknown();
    assert_eq!(other.session_id(), first.session_id());
    Ok((first, other))
}

fn room_keys(sessions: Vec<InboundGroupSession>) -> Changes {
    Changes {
        inbound_group_sessions: sessions,
        ..Changes::default()
    }
}

fn sync_save(sessions: Vec<InboundGroupSession>) -> Changes {
    Changes {
        next_batch_token: Some("t1".to_owned()),
        ..room_keys(sessions)
    }
}

fn backup(version: &str) -> Changes {
    Changes {
        backup_version: Some(version.to_owned()),
        ..Changes::default()
    }
}

async fn room_of(
    store: &impl CryptoStore<Error = impl Error + 'static>,
    room_id: &RoomId,
    session_id: &str,
) -> Result<Option<String>, Box<dyn Error>> {
    Ok(store
        .get_inbound_group_session(room_id, session_id)
        .await?
        .map(|session| session.room_id().to_string()))
}

fn rooms(sessions: &[InboundGroupSession]) -> Vec<String> {
    let mut rooms: Vec<String> = sessions
        .iter()
        .map(|session| session.room_id().to_string())
        .collect();
    rooms.sort();
    rooms
}

fn both_rooms() -> Vec<String> {
    vec![first_room().to_string(), other_room().to_string()]
}

#[tokio::test]
async fn a_session_sent_on_for_another_room_is_kept_for_each_room() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open_alone(dir.path()).await?;
    let (first, other) = session_in_two_rooms().await?;
    let session_id = first.session_id().to_owned();

    store.save_changes(room_keys(vec![first])).await?;
    store.save_changes(room_keys(vec![other])).await?;

    assert_eq!(
        room_of(&store, first_room(), &session_id).await?,
        Some(first_room().to_string())
    );
    assert_eq!(
        room_of(&store, other_room(), &session_id).await?,
        Some(other_room().to_string())
    );
    let in_other = store
        .get_inbound_group_sessions_by_room_id(other_room())
        .await?;
    assert_eq!(rooms(&in_other), vec![other_room().to_string()]);
    assert_eq!(
        rooms(&store.get_inbound_group_sessions().await?),
        both_rooms()
    );
    assert_eq!(store.inbound_group_session_counts(None).await?.total, 2);
    Ok(())
}

#[tokio::test]
async fn the_sdk_finds_the_room_that_came_first_and_pages_past_both() -> TestResult {
    let dir = tempdir()?;
    let (first, other) = session_in_two_rooms().await?;
    let session_id = first.session_id().to_owned();
    let sender_key = first.sender_key();
    {
        let store = OlmStore::open_alone(dir.path()).await?;
        store.save_changes(room_keys(vec![first])).await?;
        store.save_changes(room_keys(vec![other])).await?;
    }

    let sdk = SqliteCryptoStore::open(dir.path(), None).await?;
    assert_eq!(
        room_of(&sdk, first_room(), &session_id).await?,
        Some(first_room().to_string())
    );
    assert_eq!(
        rooms(&sdk.get_inbound_group_sessions().await?),
        both_rooms()
    );
    let after_the_session = sdk
        .get_inbound_group_sessions_for_device_batch(
            sender_key,
            SenderDataType::UnknownDevice,
            Some(session_id),
            10,
        )
        .await?;
    assert!(after_the_session.is_empty());
    Ok(())
}

#[tokio::test]
async fn a_session_sent_again_for_its_own_room_is_written_over() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open_alone(dir.path()).await?;
    store.save_changes(backup("1")).await?;
    let (first, other) = session_in_two_rooms().await?;
    store
        .save_changes(room_keys(vec![first.clone(), other.clone()]))
        .await?;

    first.mark_as_backed_up();
    other.mark_as_backed_up();
    store
        .save_inbound_group_sessions(vec![first, other], Some("1"))
        .await?;

    assert!(
        store
            .inbound_group_sessions_for_backup("1", 10)
            .await?
            .is_empty()
    );
    assert_eq!(store.inbound_group_session_counts(None).await?.total, 2);
    Ok(())
}

#[tokio::test]
async fn a_session_of_another_room_from_the_backup_leaves_the_first_waiting_for_upload()
-> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open_alone(dir.path()).await?;
    store.save_changes(backup("1")).await?;
    let (first, other) = session_in_two_rooms().await?;
    store.save_changes(room_keys(vec![first])).await?;

    other.mark_as_backed_up();
    store
        .save_inbound_group_sessions(vec![other], Some("1"))
        .await?;

    let waiting = store.inbound_group_sessions_for_backup("1", 10).await?;
    assert_eq!(rooms(&waiting), vec![first_room().to_string()]);
    Ok(())
}

#[tokio::test]
async fn an_upload_marks_the_session_of_its_room_only() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open_alone(dir.path()).await?;
    store.save_changes(backup("1")).await?;
    let (first, other) = session_in_two_rooms().await?;
    let session_id = first.session_id().to_owned();
    store.save_changes(room_keys(vec![first, other])).await?;

    store
        .mark_inbound_group_sessions_as_backed_up("1", &[(other_room(), &session_id)])
        .await?;
    let waiting = store.inbound_group_sessions_for_backup("1", 10).await?;
    assert_eq!(rooms(&waiting), vec![first_room().to_string()]);

    store
        .mark_inbound_group_sessions_as_backed_up("1", &[(first_room(), &session_id)])
        .await?;
    assert!(
        store
            .inbound_group_sessions_for_backup("1", 10)
            .await?
            .is_empty()
    );
    Ok(())
}

#[tokio::test]
async fn a_batch_by_device_holds_every_room_of_its_last_session() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open_alone(dir.path()).await?;
    let (first, other) = session_in_two_rooms().await?;
    let sender_key = first.sender_key();
    let session_id = first.session_id().to_owned();
    store.save_changes(room_keys(vec![first, other])).await?;

    let batch = store
        .get_inbound_group_sessions_for_device_batch(
            sender_key,
            SenderDataType::UnknownDevice,
            None,
            1,
        )
        .await?;
    assert_eq!(rooms(&batch), both_rooms());

    let next = store
        .get_inbound_group_sessions_for_device_batch(
            sender_key,
            SenderDataType::UnknownDevice,
            Some(session_id),
            1,
        )
        .await?;
    assert!(next.is_empty());
    Ok(())
}

#[tokio::test]
async fn a_held_sync_keeps_a_session_for_each_room_it_brought() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open_alone(dir.path()).await?;
    let (first, other) = session_in_two_rooms().await?;
    let session_id = first.session_id().to_owned();

    let held = store.hold_sync_saves().await;
    held.scope(store.save_changes(sync_save(vec![first, other])))
        .await?;
    assert_eq!(
        room_of(&store, first_room(), &session_id).await?,
        Some(first_room().to_string())
    );
    assert_eq!(
        room_of(&store, other_room(), &session_id).await?,
        Some(other_room().to_string())
    );

    held.commit().await?;
    assert_eq!(
        room_of(&store, first_room(), &session_id).await?,
        Some(first_room().to_string())
    );
    assert_eq!(
        room_of(&store, other_room(), &session_id).await?,
        Some(other_room().to_string())
    );
    Ok(())
}

#[tokio::test]
async fn a_held_session_of_another_room_leaves_the_stored_one_be() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open_alone(dir.path()).await?;
    let (first, other) = session_in_two_rooms().await?;
    let session_id = first.session_id().to_owned();
    store.save_changes(room_keys(vec![first])).await?;

    let held = store.hold_sync_saves().await;
    held.scope(store.save_changes(sync_save(vec![other])))
        .await?;
    assert_eq!(
        room_of(&store, first_room(), &session_id).await?,
        Some(first_room().to_string())
    );
    assert_eq!(
        room_of(&store, other_room(), &session_id).await?,
        Some(other_room().to_string())
    );
    held.commit().await?;
    assert_eq!(
        room_of(&store, first_room(), &session_id).await?,
        Some(first_room().to_string())
    );
    Ok(())
}

#[tokio::test]
async fn a_held_sync_keeps_the_last_copy_of_a_session_for_its_room() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open_alone(dir.path()).await?;
    let (first, _) = session_in_two_rooms().await?;
    let later = InboundGroupSession::from_export(&first.export_at_index(1).await)?;
    let session_id = first.session_id().to_owned();

    let held = store.hold_sync_saves().await;
    held.scope(store.save_changes(sync_save(vec![first, later])))
        .await?;
    let read = store
        .get_inbound_group_session(first_room(), &session_id)
        .await?;
    assert_eq!(read.map(|session| session.first_known_index()), Some(1));
    held.commit().await?;
    Ok(())
}

/// The SDK's store keeps the room of the first write and the session of the
/// last, so the row answers for neither until a room's key comes again.
#[tokio::test]
async fn a_row_the_sdk_left_with_the_session_of_another_room_is_read_for_none() -> TestResult {
    let dir = tempdir()?;
    let (first, other) = session_in_two_rooms().await?;
    let session_id = first.session_id().to_owned();
    {
        let sdk = SqliteCryptoStore::open(dir.path(), None).await?;
        sdk.save_changes(room_keys(vec![first.clone()])).await?;
        sdk.save_changes(room_keys(vec![other.clone()])).await?;
    }

    let store = OlmStore::open_alone(dir.path()).await?;
    assert_eq!(room_of(&store, first_room(), &session_id).await?, None);
    assert_eq!(room_of(&store, other_room(), &session_id).await?, None);
    assert!(
        store
            .get_inbound_group_sessions_by_room_id(first_room())
            .await?
            .is_empty()
    );

    store.save_changes(room_keys(vec![other])).await?;
    assert_eq!(
        room_of(&store, other_room(), &session_id).await?,
        Some(other_room().to_string())
    );
    store.save_changes(room_keys(vec![first])).await?;
    assert_eq!(
        room_of(&store, first_room(), &session_id).await?,
        Some(first_room().to_string())
    );
    Ok(())
}

async fn new_room_key() -> InboundGroupSession {
    let account = Account::with_device_id(user_id!("@bob:example.org"), device_id!("BOB"));
    let (_, room_key) = account
        .create_group_session_pair_with_defaults(first_room())
        .await;
    room_key
}

/// A file the SDK left with a row of the first room that holds the key of the
/// other, opened here with a backup in use.
async fn store_with_the_sdk_row_of_another_room()
-> Result<(tempfile::TempDir, OlmStore, InboundGroupSession), Box<dyn Error>> {
    let dir = tempdir()?;
    let (first, other) = session_in_two_rooms().await?;
    {
        let sdk = SqliteCryptoStore::open(dir.path(), None).await?;
        sdk.save_changes(room_keys(vec![first])).await?;
        sdk.save_changes(room_keys(vec![other.clone()])).await?;
    }
    let store = OlmStore::open_alone(dir.path()).await?;
    store.save_changes(backup("1")).await?;
    Ok((dir, store, other))
}

async fn uploaded_until_done(store: &OlmStore) -> Result<Vec<String>, Box<dyn Error>> {
    let mut uploaded = Vec::new();
    loop {
        let batch = store.inbound_group_sessions_for_backup("1", 1).await?;
        let Some(session) = batch.first() else {
            return Ok(uploaded);
        };
        assert!(uploaded.len() < 10, "the backup does not end");
        store
            .mark_inbound_group_sessions_as_backed_up(
                "1",
                &[(session.room_id(), session.session_id())],
            )
            .await?;
        uploaded.push(session.room_id().to_string());
    }
}

#[tokio::test]
async fn a_row_the_sdk_left_with_the_session_of_another_room_is_not_backed_up() -> TestResult {
    let (_dir, store, _) = store_with_the_sdk_row_of_another_room().await?;
    store
        .save_changes(room_keys(vec![new_room_key().await]))
        .await?;

    assert_eq!(
        uploaded_until_done(&store).await?,
        vec![first_room().to_string()]
    );
    let counts = store.inbound_group_session_counts(Some("1")).await?;
    assert_eq!((counts.total, counts.backed_up), (1, 1));

    store
        .save_changes(room_keys(vec![new_room_key().await]))
        .await?;
    assert_eq!(
        uploaded_until_done(&store).await?,
        vec![first_room().to_string()]
    );
    Ok(())
}

#[tokio::test]
async fn a_row_the_sdk_left_does_not_hold_up_the_key_of_its_room_that_came_again() -> TestResult {
    let (_dir, store, other) = store_with_the_sdk_row_of_another_room().await?;
    store.save_changes(room_keys(vec![other])).await?;

    assert_eq!(
        uploaded_until_done(&store).await?,
        vec![other_room().to_string()]
    );
    let counts = store.inbound_group_session_counts(Some("1")).await?;
    assert_eq!((counts.total, counts.backed_up), (1, 1));

    store
        .save_changes(room_keys(vec![new_room_key().await]))
        .await?;
    assert_eq!(
        uploaded_until_done(&store).await?,
        vec![first_room().to_string()]
    );
    Ok(())
}
