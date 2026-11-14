//! Imports what the SDK-based build really left behind: `tests/fixtures/
//! sdk-0.18` is its data directory, written by `tool/upgrade-check/generate.py`,
//! and `manifest.json` next to it says what the workload did.

use super::{
    EVENT_CACHE_STORE, ImportError, MEDIA_STORE, STATE_STORE, check_old_stores, import_account,
    is_pending,
};
use crate::{
    accounts::layout::AccountDir,
    crypto::{CryptoDriver, Holder},
    rooms::{RoomRules, event_log::is_undecrypted},
    send::draft_wording,
    testing::{ScratchDir, copy_tree, scratch_dir},
    uninterrupted::AccountLease,
};
use meteor_store::{DraftKind, MetaKey, SendKind, SendRow, SendStage, Store, StoredEvent};
use ruma::{
    OwnedDeviceId, OwnedEventId, OwnedRoomId, OwnedUserId,
    events::{
        GlobalAccountDataEventType, StateEventType, receipt::ReceiptType,
        room::member::MembershipState,
    },
};
use serde_json::Value;
use std::{
    fs,
    path::{Path, PathBuf},
    sync::Arc,
};
use tokio_util::task::TaskTracker;

pub(super) fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

fn fixture() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/sdk-0.18")
}

/// One account of the fixture, in a place of its own.
pub(super) struct Fixture {
    pub root: PathBuf,
    pub manifest: Value,
    _scratch: Option<ScratchDir>,
}

impl Fixture {
    pub fn copied(name: &str) -> Self {
        let scratch = scratch_dir(name);
        let root = scratch.to_path_buf();
        copy_tree(&fixture(), &root);
        Self {
            _scratch: Some(scratch),
            ..Self::at(root)
        }
    }

    /// One copied before, by another process.
    pub fn at(root: PathBuf) -> Self {
        let manifest = must(fs::read(root.join("manifest.json")));
        Self {
            root,
            manifest: must(serde_json::from_slice(&manifest)),
            _scratch: None,
        }
    }

    pub fn first_account(&self) -> (OwnedUserId, AccountDir) {
        let (user_id, dir, _) = self.first();
        (user_id, dir)
    }

    pub fn accounts(&self) -> Vec<(OwnedUserId, AccountDir)> {
        let accounts = self.manifest["accounts"].as_object();
        accounts
            .into_iter()
            .flatten()
            .map(|(user_id, account)| {
                let id = account["id"].as_str().unwrap_or_default();
                let dir = self.root.join("accounts").join(id);
                (must(user_id.as_str().try_into()), AccountDir::at(dir))
            })
            .collect()
    }

    fn first(&self) -> (OwnedUserId, AccountDir, Value) {
        let accounts = self.accounts();
        let first = accounts
            .iter()
            .find(|(user_id, _)| user_id.as_str().starts_with("@first"));
        let Some((user_id, dir)) = first.cloned() else {
            panic!("the fixture has no first account");
        };
        let manifest = self.manifest["accounts"][user_id.as_str()].clone();
        (user_id, dir, manifest)
    }
}

pub(super) fn rules() -> Arc<RoomRules> {
    Arc::new(RoomRules::new(false, draft_wording))
}

pub(super) fn database(dir: &AccountDir) -> PathBuf {
    dir.native().join("meteor.sqlite3")
}

/// What the holder of the account's `.lock` has.
pub(super) fn lease_of(dir: &AccountDir) -> AccountLease {
    must(fs::create_dir_all(dir.path()));
    AccountLease::of(Arc::new(must(dir.lock())), TaskTracker::new())
}

pub(super) fn pending(dir: &AccountDir) -> bool {
    must(is_pending(dir))
}

pub(super) async fn try_import(
    lease: &AccountLease,
    dir: &AccountDir,
    user_id: &OwnedUserId,
) -> Result<(), ImportError> {
    check_old_stores(lease, dir, user_id).await?;
    import_account(lease, dir, &database(dir), user_id, &rules()).await
}

pub(super) async fn import(dir: &AccountDir, user_id: &OwnedUserId) {
    must(try_import(&lease_of(dir), dir, user_id).await);
}

struct Imported {
    user_id: OwnedUserId,
    dir: AccountDir,
    manifest: Value,
    store: Store,
    _fixture: Fixture,
}

async fn imported_first(name: &str) -> Imported {
    let fixture = Fixture::copied(name);
    let (user_id, dir, manifest) = fixture.first();
    import(&dir, &user_id).await;
    let store = must(Store::open(database(&dir)).await);
    Imported {
        user_id,
        dir,
        manifest,
        store,
        _fixture: fixture,
    }
}

fn room(manifest: &Value, name: &str) -> OwnedRoomId {
    must(
        manifest["rooms"][name]
            .as_str()
            .unwrap_or_default()
            .try_into(),
    )
}

/// Oldest first, along the chain.
async fn events_in_order(store: &Store, room_id: &OwnedRoomId) -> Vec<StoredEvent> {
    let room_id = room_id.clone();
    let events = store
        .read(move |tx| {
            let chunks = tx.chunks(&room_id)?;
            let mut next = chunks.iter().find(|chunk| chunk.prev.is_none());
            let mut events = Vec::new();
            while let Some(chunk) = next {
                for event_id in tx.chunk_events(&room_id, chunk.chunk_id)? {
                    events.extend(tx.event(&room_id, &event_id)?);
                }
                next = chunks
                    .iter()
                    .find(|other| Some(other.chunk_id) == chunk.next);
            }
            Ok(events)
        })
        .await;
    must(events)
}

async fn bodies(store: &Store, room_id: &OwnedRoomId) -> Vec<String> {
    let events = events_in_order(store, room_id).await;
    events
        .iter()
        .filter_map(|event| {
            let raw = crate::rooms::effective_raw(event);
            let content = raw.get_field::<Value>("content").ok()??;
            Some(content["body"].as_str()?.to_owned())
        })
        .collect()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn every_account_loses_its_old_stores_and_keeps_its_keys() {
    let fixture = Fixture::copied("import-all");
    let accounts = fixture.accounts();
    assert_eq!(accounts.len(), 2);
    for (user_id, dir) in &accounts {
        let crypto = dir.store().join("matrix-sdk-crypto.sqlite3");
        let keys_before = must(fs::read(&crypto));
        let index_before = must(fs::read(dir.search_index().join("progress.json")));
        assert!(pending(dir));
        import(dir, user_id).await;
        assert!(!pending(dir));
        for store in [STATE_STORE, EVENT_CACHE_STORE, MEDIA_STORE] {
            assert!(!dir.store().join(store).exists(), "{store}");
            assert!(
                !dir.store().join(format!("{store}-wal")).exists(),
                "{store}"
            );
        }
        assert_eq!(must(fs::read(&crypto)), keys_before);
        assert_eq!(
            must(fs::read(dir.search_index().join("progress.json"))),
            index_before
        );
        assert!(dir.session_file().exists());
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn rooms_come_over_with_membership_state_and_members() {
    let Imported {
        user_id,
        manifest,
        store,
        _fixture,
        ..
    } = imported_first("import-rooms").await;
    let rooms = must(store.read(|tx| tx.rooms()).await);
    let row = |name: &str| {
        let room_id = room(&manifest, name);
        rooms.iter().find(|row| row.room_id == room_id).cloned()
    };
    let membership = |name: &str| row(name).map(|row| row.membership);
    assert_eq!(rooms.len(), 8);
    assert_eq!(membership("encrypted"), Some(MembershipState::Join));
    assert_eq!(membership("left"), Some(MembershipState::Leave));
    assert_eq!(membership("pending"), Some(MembershipState::Invite));

    let encrypted = row("encrypted");
    assert!(encrypted.as_ref().is_some_and(|row| row.is_encrypted()));
    assert_eq!(
        encrypted.and_then(|row| row.name),
        Some("Encrypted".to_owned())
    );
    assert!(row("direct").is_some_and(|row| row.is_direct && row.is_encrypted()));
    assert!(row("plain").is_some_and(|row| !row.is_encrypted()));
    assert!(row("space").is_some_and(|row| row.is_space));
    assert!(row("direct").is_some_and(|row| row.marked_unread));
    assert!(row("pending").is_some_and(|row| row.invite_seen_at.is_some()));

    let encrypted = room(&manifest, "encrypted");
    let own = user_id.clone();
    let member = store.read(move |tx| tx.member(&encrypted, &own)).await;
    assert_eq!(
        must(member).map(|row| row.membership),
        Some(MembershipState::Join)
    );

    let pending = room(&manifest, "pending");
    let stripped = must(store.read(move |tx| tx.stripped_state(&pending)).await);
    assert!(
        stripped
            .iter()
            .any(|row| row.event_type == StateEventType::RoomMember)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn account_data_receipts_and_marks_come_over() {
    let Imported {
        user_id,
        manifest,
        store,
        _fixture,
        ..
    } = imported_first("import-account-data").await;
    let direct = GlobalAccountDataEventType::from("m.direct");
    let stored = store.read(move |tx| tx.account_data(&direct)).await;
    assert!(must(stored).is_some());

    let plain = room(&manifest, "plain");
    let receipts = must(store.read(move |tx| tx.room_receipts(&plain)).await);
    assert!(receipts.iter().any(|receipt| {
        receipt.user_id == user_id && receipt.receipt_type == ReceiptType::Read
    }));

    let seen = must(store.read(|tx| tx.meta(MetaKey::SeenKnocks)).await);
    let seen: Value = must(serde_json::from_slice(&seen.unwrap_or_default()));
    let knocking = manifest["rooms"]["knocking"].as_str().unwrap_or_default();
    assert_eq!(seen[knocking].as_array().map(Vec::len), Some(1));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn encrypted_history_is_readable_without_any_key_request() {
    let Imported {
        manifest,
        store,
        _fixture,
        ..
    } = imported_first("import-history").await;
    let encrypted = room(&manifest, "encrypted");
    let shown = bodies(&store, &encrypted).await;
    for body in ["From first", "Thread root", "A reply"] {
        assert!(
            shown.iter().any(|shown| shown.contains(body)),
            "{body}: {shown:?}"
        );
    }
    let events = events_in_order(&store, &encrypted).await;
    // The peer's last message arrived while this account was not running: the
    // SDK's cache has it undecrypted, and it stays up for the startup's retry.
    let undecrypted: Vec<_> = events
        .iter()
        .filter(|event| is_undecrypted(event))
        .collect();
    assert_eq!(undecrypted.len(), 1, "{undecrypted:?}");
    assert!(undecrypted[0].utd_session_id.is_some());
    let decrypted: Vec<_> = events
        .iter()
        .filter(|event| event.decrypted.is_some())
        .collect();
    assert!(!decrypted.is_empty());
    assert!(
        decrypted
            .iter()
            .all(|event| event.encryption_info.is_some())
    );
    assert!(
        decrypted
            .iter()
            .all(|event| { event.event_type == ruma::events::TimelineEventType::RoomEncrypted })
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_chain_keeps_its_chunks_order_and_gaps() {
    let Imported {
        dir,
        manifest,
        store,
        _fixture,
        ..
    } = imported_first("import-chain").await;
    let long = room(&manifest, "long");
    let shown = bodies(&store, &long).await;
    let numbers: Vec<u32> = shown
        .iter()
        .filter_map(|body| body.strip_prefix("Long ")?.parse().ok())
        .collect();
    assert!(numbers.len() >= 20, "{shown:?}");
    assert!(numbers.is_sorted(), "{numbers:?}");

    let room_id = long.clone();
    let chunks = must(store.read(move |tx| tx.chunks(&room_id)).await);
    assert!(chunks.iter().any(|chunk| chunk.gap_token.is_some()));

    let progress = must(fs::read(dir.search_index().join("progress.json")));
    let progress: Value = must(serde_json::from_slice(&progress));
    assert!(progress.is_object(), "{progress}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn drafts_come_over_in_their_slots() {
    let Imported {
        manifest,
        store,
        _fixture,
        ..
    } = imported_first("import-drafts").await;
    let drafts = manifest["drafts"].as_array().cloned().unwrap_or_default();
    assert_eq!(drafts.len(), 4);
    for draft in drafts {
        let room_id: OwnedRoomId = must(draft["room"].as_str().unwrap_or_default().try_into());
        let thread = draft["thread"]
            .as_str()
            .map(|thread| must(OwnedEventId::try_from(thread)));
        let kind = match draft["slot"].as_str() {
            Some("edit") => DraftKind::Edit,
            _ => DraftKind::Message,
        };
        let stored = store
            .read(move |tx| tx.draft(&room_id, thread.as_deref(), kind))
            .await;
        let stored = must(stored).unwrap_or_default();
        let stored: Value = must(serde_json::from_slice(&stored));
        assert_eq!(stored["plainText"], draft["text"], "{stored}");
        assert_eq!(stored["target"], draft["target"], "{stored}");
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn unsent_messages_keep_their_transactions_and_files() {
    let Imported {
        dir,
        manifest,
        store,
        _fixture,
        ..
    } = imported_first("import-queue").await;
    let rows = must(store.read(|tx| tx.all_sends()).await);
    let queued = manifest["queued"].as_str().unwrap_or_default();
    let text = rows.iter().find(|row| row.txn_id.as_str() == queued);
    assert_eq!(
        text.map(|row| (row.kind, row.stage)),
        Some((SendKind::Message, SendStage::Queued))
    );

    let upload = rows.iter().find(|row| row.kind == SendKind::Upload);
    assert!(upload.is_some(), "{rows:?}");
    let payload = |row: &&SendRow| serde_json::from_slice::<Value>(&row.payload).ok();
    let message = rows
        .iter()
        .find(|row| payload(row).is_some_and(|request| request["attachment"].is_string()));
    let Some(message) = message else {
        panic!("no message with an attachment in {rows:?}");
    };
    let request = payload(&message).unwrap_or_default();
    let folder = request["attachment"].as_str().unwrap_or_default();
    let file = dir.native().join("media/outbox").join(folder).join("file");
    assert_eq!(must(fs::read(file)), b"Queued file");
    let url = request["content"]["url"].as_str().unwrap_or_default();
    assert!(url.ends_with(folder), "{request}");
    let parents = {
        let txn = message.txn_id.clone();
        must(store.read(move |tx| tx.send_parents(&txn)).await)
    };
    assert_eq!(parents.len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_own_name_reaches_the_card() {
    let fixture = Fixture::copied("import-card");
    let (user_id, dir, _) = fixture.first();
    must(dir.update_card(|card| {
        card.display_name = None;
        Ok(())
    }));
    import(&dir, &user_id).await;
    assert_eq!(dir.card().display_name.as_deref(), Some("First Person"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn importing_again_changes_nothing() {
    let Imported {
        user_id,
        dir,
        store,
        _fixture,
        ..
    } = imported_first("import-again").await;
    must(store.close().await);
    let before = must(fs::read(database(&dir)));
    import(&dir, &user_id).await;
    assert_eq!(must(fs::read(database(&dir))), before);
}

/// A start in the background is called off by dropping what it awaits, and
/// the account in front then comes for the same files.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_called_off_import_goes_on_and_the_next_one_waits_for_it() {
    let fixture = Fixture::copied("import-called-off");
    let (user_id, dir) = fixture.first_account();
    let lease = lease_of(&dir);
    let (called_off_lease, called_off_dir) = (lease.clone(), dir.clone());
    let called_off_user = user_id.clone();
    let called_off = tokio::spawn(async move {
        must(try_import(&called_off_lease, &called_off_dir, &called_off_user).await);
    });
    tokio::task::yield_now().await;
    called_off.abort();

    must(try_import(&lease, &dir, &user_id).await);

    assert!(!pending(&dir));
    let store = must(Store::open(database(&dir)).await);
    let rooms = must(store.read(|tx| tx.rooms()).await);
    assert!(!rooms.is_empty());
    must(store.close().await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn two_opening_an_old_crypto_store_at_once_upgrade_it_once() {
    let fixture = Fixture::copied("import-crypto-twice");
    let (user_id, dir) = fixture.first_account();
    let session: Value = must(serde_json::from_slice(&must(fs::read(dir.session_file()))));
    let device_id: OwnedDeviceId = session["session"]["Matrix"]["device_id"]
        .as_str()
        .unwrap_or_default()
        .into();
    let stores = dir.store();
    let open = || CryptoDriver::open(&stores, user_id.clone(), device_id.clone(), Holder::MainApp);

    let (one, other) = tokio::join!(open(), open());

    for driver in [must(one), must(other)] {
        driver.close().await;
    }
}

fn sdk_room_infos(dir: &AccountDir) -> Vec<Value> {
    let path = dir.store().join(STATE_STORE);
    let connection = must(rusqlite::Connection::open(path));
    let mut statement = must(connection.prepare("SELECT data FROM room_info"));
    let rows = statement.query_map([], |row| row.get::<_, Vec<u8>>(0));
    let rows: Vec<Vec<u8>> = must(must(rows).collect());
    rows.iter()
        .map(|data| must(serde_json::from_slice(data)))
        .collect()
}

/// Unread counts are worked out anew, and must come to what the SDK showed.
#[tokio::test(crate = "crate::testing::scoped")]
async fn unread_counts_stay_what_they_were() {
    let fixture = Fixture::copied("import-unread");
    let (user_id, dir, _) = fixture.first();
    let infos = sdk_room_infos(&dir);
    import(&dir, &user_id).await;
    let store = must(Store::open(database(&dir)).await);
    let rooms = must(store.read(|tx| tx.rooms()).await);
    assert_eq!(rooms.len(), infos.len());
    for info in infos {
        let room_id = info["room_id"].as_str().unwrap_or_default();
        let row = rooms.iter().find(|row| row.room_id.as_str() == room_id);
        let Some(row) = row else {
            panic!("{room_id} is gone");
        };
        let receipts = &info["read_receipts"];
        let counts = (
            row.unread_messages,
            row.notification_count,
            row.highlight_count,
        );
        let sdk_counts = (
            receipts["num_unread"].as_u64(),
            receipts["num_notifications"].as_u64(),
            receipts["num_mentions"].as_u64(),
        );
        assert_eq!(
            (Some(counts.0), Some(counts.1), Some(counts.2)),
            sdk_counts,
            "{:?}",
            row.name
        );
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn damaged_old_stores_leave_an_account_that_opens() {
    let fixture = Fixture::copied("import-damaged");
    let (user_id, dir, _) = fixture.first();
    for store in [STATE_STORE, EVENT_CACHE_STORE] {
        for suffix in ["", "-wal", "-shm"] {
            let path = dir.store().join(format!("{store}{suffix}"));
            if suffix.is_empty() {
                must(fs::write(path, vec![0x5a; 8192]));
            } else if path.exists() {
                must(fs::remove_file(path));
            }
        }
    }
    let keys_before = must(fs::read(dir.store().join("matrix-sdk-crypto.sqlite3")));
    import(&dir, &user_id).await;
    let store = must(Store::open(database(&dir)).await);
    assert!(must(store.read(|tx| tx.rooms()).await).is_empty());
    assert_eq!(
        must(fs::read(dir.store().join("matrix-sdk-crypto.sqlite3"))),
        keys_before
    );
    assert!(!pending(&dir));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_account_has_nothing_to_import() {
    let scratch = scratch_dir("import-nothing");
    let dir = AccountDir::at(scratch.join("account"));
    let user_id: OwnedUserId = must("@new:localhost".try_into());
    assert!(!pending(&dir));
    import(&dir, &user_id).await;
    assert!(!database(&dir).exists());
}
