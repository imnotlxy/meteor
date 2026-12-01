//! The file stays what `matrix-sdk-sqlite` reads and writes: the same changes
//! make the same rows on either side, what one writes the other reads, and
//! files of earlier versions end up the same under either.

#![allow(clippy::unwrap_used, clippy::expect_used)]

use matrix_sdk_crypto::{
    Account, DeviceData, GossipRequest, GossippedSecret, SecretInfo,
    olm::{InboundGroupSession, OlmMessageHash, OutboundGroupSession, SenderData, Session},
    store::{
        CryptoStore,
        types::{
            BackupDecryptionKey, Changes, DehydratedDeviceKey, DeviceChanges, IdentityChanges,
            PendingChanges, RoomKeyWithheldEntry, RoomPendingKeyBundleDetails, RoomSettings,
            StoredRoomKeyBundleData,
        },
    },
    testing::{get_device, get_other_identity, get_own_identity},
    types::{
        EventEncryptionAlgorithm,
        events::{
            olm_v1::{DecryptedSecretSendEvent, OlmV1Keys},
            room_key_bundle::RoomKeyBundleContent,
            room_key_request::MegolmV1AesSha2Content,
            room_key_withheld::{
                CommonWithheldCodeContent, MegolmV1AesSha2WithheldContent, RoomKeyWithheldContent,
            },
            secret_send::SecretSendContent,
        },
    },
    vodozemac::Curve25519PublicKey,
};
use matrix_sdk_sqlite::SqliteCryptoStore;
use meteor_crypto_store::{DATABASE_NAME, OlmStore, StoreError};
use meteor_net::testing::scratch_dir;
use ruma::{
    DeviceId, MilliSecondsSinceUnixEpoch, RoomId, TransactionId, UserId, device_id,
    events::{
        room::{EncryptedFile, V2EncryptedFileInfo},
        secret::request::SecretName,
    },
    owned_room_id, room_id, user_id,
};
use rusqlite::{Connection, types::Value};
use std::{
    collections::BTreeMap,
    fs,
    path::{Path, PathBuf},
};
use tempfile::{TempDir, tempdir};

fn alice() -> &'static UserId {
    user_id!("@alice:example.org")
}

fn alice_device() -> &'static DeviceId {
    device_id!("ALICEDEVICE")
}

fn room() -> &'static RoomId {
    room_id!("!room:example.org")
}

/// Everything a store keeps, made once and given to either store as clones.
struct Content {
    account: Account,
    session: Session,
    inbound: InboundGroupSession,
    backed_up_inbound: InboundGroupSession,
    outbound: OutboundGroupSession,
    device: DeviceData,
    request: GossipRequest,
    backup_key: BackupDecryptionKey,
    dehydrated_key: DehydratedDeviceKey,
}

impl Content {
    async fn new() -> Self {
        let account = Account::with_device_id(alice(), alice_device());
        let mut bob = Account::with_device_id(user_id!("@bob:example.org"), device_id!("BOB"));
        bob.generate_one_time_keys(1);
        let one_time_key = *bob.one_time_keys().values().next().unwrap();
        let session = account
            .create_outbound_session_helper(
                Default::default(),
                bob.identity_keys().curve25519,
                one_time_key,
                false,
                account.device_keys(),
            )
            .unwrap();
        let (outbound, inbound) = account
            .create_group_session_pair_with_defaults(room())
            .await;
        let (_, backed_up_inbound) = account
            .create_group_session_pair_with_defaults(room_id!("!backed:example.org"))
            .await;
        backed_up_inbound.mark_as_backed_up();
        let request = GossipRequest {
            request_recipient: alice().to_owned(),
            request_id: "REQUEST".into(),
            info: SecretInfo::SecretRequest(SecretName::CrossSigningMasterKey),
            sent_out: true,
        };
        Self {
            account,
            session,
            inbound,
            backed_up_inbound,
            outbound,
            device: get_device(),
            request,
            backup_key: BackupDecryptionKey::from_bytes(&[7; 32]),
            dehydrated_key: DehydratedDeviceKey::from_bytes(&[9; 32]),
        }
    }

    fn changes(&self) -> Changes {
        let withheld = RoomKeyWithheldEntry {
            sender: alice().to_owned(),
            content: RoomKeyWithheldContent::MegolmV1AesSha2(
                MegolmV1AesSha2WithheldContent::Unverified(
                    CommonWithheldCodeContent::new(
                        room().to_owned(),
                        "withheld-session".to_owned(),
                        Curve25519PublicKey::from_bytes([1; 32]),
                        "DEVICE".into(),
                    )
                    .into(),
                ),
            ),
        };
        let bundle = StoredRoomKeyBundleData {
            sender_user: alice().to_owned(),
            sender_key: Curve25519PublicKey::from_bytes([2; 32]),
            sender_data: SenderData::unknown(),
            bundle_data: RoomKeyBundleContent {
                room_id: room().to_owned(),
                file: EncryptedFile::new(
                    ruma::OwnedMxcUri::from("mxc://example.org/bundle"),
                    V2EncryptedFileInfo::encode([0; 32], [0; 16]).into(),
                    Default::default(),
                ),
            },
        };
        let pending = RoomPendingKeyBundleDetails {
            room_id: room().to_owned(),
            invite_accepted_at: MilliSecondsSinceUnixEpoch(1_000u32.into()),
            inviter: alice().to_owned(),
        };
        let mut changes = Changes {
            backup_version: Some("7".to_owned()),
            backup_decryption_key: Some(self.backup_key.clone()),
            dehydrated_device_pickle_key: Some(self.dehydrated_key.clone()),
            sessions: vec![self.session.clone()],
            message_hashes: vec![OlmMessageHash {
                sender_key: "sender".to_owned(),
                hash: "hash".to_owned(),
            }],
            inbound_group_sessions: vec![self.inbound.clone(), self.backed_up_inbound.clone()],
            outbound_group_sessions: vec![self.outbound.clone()],
            key_requests: vec![self.request.clone()],
            identities: IdentityChanges {
                new: vec![get_own_identity().into(), get_other_identity().into()],
                ..Default::default()
            },
            devices: DeviceChanges {
                new: vec![self.device.clone()],
                ..Default::default()
            },
            next_batch_token: Some("token".to_owned()),
            received_room_key_bundles: vec![bundle],
            ..Default::default()
        };
        changes.withheld_session_info.insert(
            room().to_owned(),
            BTreeMap::from([("withheld-session".to_owned(), withheld)]),
        );
        changes.room_settings.insert(
            room().to_owned(),
            RoomSettings {
                algorithm: EventEncryptionAlgorithm::MegolmV1AesSha2,
                only_allow_trusted_devices: true,
                session_rotation_period: None,
                session_rotation_period_messages: Some(42),
            },
        );
        changes.secrets.push(
            GossippedSecret {
                secret_name: SecretName::RecoveryKey,
                gossip_request: self.request.clone(),
                event: secret_event(&self.account),
            }
            .into(),
        );
        changes
            .room_key_backups_fully_downloaded
            .insert(owned_room_id!("!downloaded:example.org"));
        changes
            .rooms_pending_key_bundle
            .insert(room().to_owned(), Some(pending));
        changes
    }

    async fn write_to(&self, store: &impl CryptoStore<Error: std::fmt::Debug>) {
        store
            .save_pending_changes(PendingChanges {
                account: Some(self.account.deep_clone()),
            })
            .await
            .unwrap();
        store.save_changes(self.changes()).await.unwrap();
        store
            .save_tracked_users(&[(alice(), true), (user_id!("@bob:example.org"), false)])
            .await
            .unwrap();
        store
            .mark_inbound_group_sessions_as_backed_up("7", &[(room(), self.inbound.session_id())])
            .await
            .unwrap();
        store
            .set_custom_value("custom", vec![1, 2, 3])
            .await
            .unwrap();
    }

    async fn is_in(&self, store: &impl CryptoStore<Error: std::fmt::Debug>) {
        let account = store.load_account().await.unwrap().unwrap();
        assert_eq!(account, self.account);
        let sender_key = self.session.sender_key().to_base64();
        store
            .save_changes(Changes {
                devices: DeviceChanges {
                    new: vec![DeviceData::from_account(&self.account)],
                    ..Default::default()
                },
                ..Default::default()
            })
            .await
            .unwrap();
        let sessions = store.get_sessions(&sender_key).await.unwrap().unwrap();
        assert_eq!(sessions.len(), 1);
        assert_eq!(sessions[0].session_id(), self.session.session_id());

        let inbound = store
            .get_inbound_group_session(room(), self.inbound.session_id())
            .await
            .unwrap()
            .unwrap();
        assert!(inbound.backed_up(), "the column counts, not the pickle");
        assert_eq!(store.get_inbound_group_sessions().await.unwrap().len(), 2);
        let counts = store.inbound_group_session_counts(Some("7")).await.unwrap();
        assert_eq!((counts.total, counts.backed_up), (2, 2));
        let by_device = store
            .get_inbound_group_sessions_for_device_batch(
                self.account.identity_keys().curve25519,
                self.inbound.sender_data_type(),
                None,
                10,
            )
            .await
            .unwrap();
        assert_eq!(by_device.len(), 2);

        let outbound = store
            .get_outbound_group_session(room())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(outbound.session_id(), self.outbound.session_id());

        let device = store
            .get_device(self.device.user_id(), self.device.device_id())
            .await
            .unwrap();
        assert!(device.is_some());
        let identity = get_own_identity();
        assert!(
            store
                .get_user_identity(identity.user_id())
                .await
                .unwrap()
                .is_some()
        );
        assert!(
            store
                .is_message_known(&OlmMessageHash {
                    sender_key: "sender".to_owned(),
                    hash: "hash".to_owned(),
                })
                .await
                .unwrap()
        );
        let request = store
            .get_secret_request_by_info(&self.request.info)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(request, self.request);
        assert!(
            store
                .get_outgoing_secret_requests(&self.request.request_id)
                .await
                .unwrap()
                .is_some()
        );
        assert!(
            store
                .get_withheld_info(room(), "withheld-session")
                .await
                .unwrap()
                .is_some()
        );
        assert_eq!(
            store
                .get_withheld_sessions_by_room_id(room())
                .await
                .unwrap()
                .len(),
            1
        );
        let settings = store.get_room_settings(room()).await.unwrap().unwrap();
        assert_eq!(settings.session_rotation_period_messages, Some(42));
        let secrets = store
            .get_secrets_from_inbox(&SecretName::RecoveryKey)
            .await
            .unwrap();
        assert_eq!(secrets.len(), 1);
        assert_eq!(secrets[0].as_str(), "a secret");
        assert!(
            store
                .get_received_room_key_bundle_data(room(), alice())
                .await
                .unwrap()
                .is_some()
        );
        assert!(
            store
                .has_downloaded_all_room_keys(room_id!("!downloaded:example.org"))
                .await
                .unwrap()
        );
        assert!(
            store
                .get_pending_key_bundle_details_for_room(room())
                .await
                .unwrap()
                .is_some()
        );
        assert_eq!(
            store
                .get_all_rooms_pending_key_bundles()
                .await
                .unwrap()
                .len(),
            1
        );
        let backup = store.load_backup_keys().await.unwrap();
        assert_eq!(backup.backup_version.as_deref(), Some("7"));
        assert!(backup.decryption_key.is_some());
        assert!(
            store
                .load_dehydrated_device_pickle_key()
                .await
                .unwrap()
                .is_some()
        );
        assert_eq!(
            store.next_batch_token().await.unwrap().as_deref(),
            Some("token")
        );
        assert_eq!(store.load_tracked_users().await.unwrap().len(), 2);
        assert_eq!(
            store.get_custom_value("custom").await.unwrap(),
            Some(vec![1, 2, 3])
        );
    }
}

fn secret_event(account: &Account) -> DecryptedSecretSendEvent {
    let keys = OlmV1Keys {
        ed25519: account.identity_keys().ed25519,
    };
    DecryptedSecretSendEvent {
        sender: alice().to_owned(),
        recipient: alice().to_owned(),
        keys: keys.clone(),
        recipient_keys: keys,
        sender_device_keys: None,
        content: SecretSendContent::new(TransactionId::new(), "a secret".to_owned()),
    }
}

/// The schema and every row of a file, values with their storage classes.
fn dump(dir: &Path) -> BTreeMap<String, Vec<Vec<Value>>> {
    let connection = Connection::open(dir.join(DATABASE_NAME)).unwrap();
    let schema = |sql: &str| -> Vec<(String, Option<String>)> {
        let mut statement = connection.prepare(sql).unwrap();
        statement
            .query_map((), |row| Ok((row.get(0)?, row.get(1)?)))
            .unwrap()
            .map(Result::unwrap)
            .collect()
    };
    let objects = schema(
        "SELECT name, sql FROM sqlite_master
         WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name",
    );
    let mut dump = BTreeMap::new();
    dump.insert(
        "schema".to_owned(),
        objects
            .iter()
            .map(|(name, sql)| {
                vec![
                    Value::Text(name.clone()),
                    sql.clone().map_or(Value::Null, Value::Text),
                ]
            })
            .collect(),
    );
    let tables = schema(
        "SELECT name, NULL FROM sqlite_master
         WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
    );
    for (table, _) in tables {
        let mut statement = connection
            .prepare(&format!("SELECT * FROM \"{table}\""))
            .unwrap();
        let columns = statement.column_count();
        let mut rows: Vec<Vec<Value>> = statement
            .query_map((), |row| {
                (0..columns).map(|column| row.get(column)).collect()
            })
            .unwrap()
            .map(Result::unwrap)
            .collect();
        rows.sort_by_key(|row| format!("{row:?}"));
        dump.insert(table, rows);
    }
    dump
}

fn assert_same_files(ours: &Path, theirs: &Path) {
    let (ours, theirs) = (dump(ours), dump(theirs));
    assert_eq!(
        ours.keys().collect::<Vec<_>>(),
        theirs.keys().collect::<Vec<_>>()
    );
    for (table, rows) in &ours {
        assert_eq!(rows, &theirs[table], "table {table}");
    }
}

fn integrity(dir: &Path) -> String {
    let connection = Connection::open(dir.join(DATABASE_NAME)).unwrap();
    connection
        .query_row("PRAGMA integrity_check", (), |row| row.get(0))
        .unwrap()
}

/// The room keys the file has as not backed up, read without any index.
fn not_backed_up_in(dir: &Path) -> usize {
    let connection = Connection::open(dir.join(DATABASE_NAME)).unwrap();
    connection
        .query_row(
            "SELECT count(*) FROM inbound_group_session NOT INDEXED WHERE backed_up = FALSE",
            (),
            |row| row.get(0),
        )
        .unwrap()
}

/// What this crate adds to a file on its own, which the SDK's never has.
const OWN_INDEX: &str = "inbound_group_session_not_backed_up_idx";

fn has_own_index(dir: &Path) -> bool {
    let connection = Connection::open(dir.join(DATABASE_NAME)).unwrap();
    connection
        .query_row(
            "SELECT EXISTS (SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?1)",
            [OWN_INDEX],
            |row| row.get(0),
        )
        .unwrap()
}

async fn sdk_store(dir: &Path) -> SqliteCryptoStore {
    SqliteCryptoStore::open(dir, None).await.unwrap()
}

async fn own_store(dir: &Path) -> OlmStore {
    OlmStore::open_alone(dir).await.unwrap()
}

/// A store the SDK 0.18 left, of an account that had signed in, verified
/// itself and taken in room keys.
fn fixture_0_18() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/sdk-0.18")
}

fn copy_of_store(from: &Path) -> TempDir {
    let dir = tempdir().unwrap();
    copy_store(from, dir.path());
    dir
}

fn copy_store(from: &Path, to: &Path) {
    for entry in fs::read_dir(from).unwrap() {
        let entry = entry.unwrap();
        if entry
            .file_name()
            .to_string_lossy()
            .starts_with(DATABASE_NAME)
        {
            fs::copy(entry.path(), to.join(entry.file_name())).unwrap();
        }
    }
}

#[tokio::test]
async fn a_new_file_is_the_same_under_either() {
    let (ours, theirs) = (tempdir().unwrap(), tempdir().unwrap());
    drop(own_store(ours.path()).await);
    drop(sdk_store(theirs.path()).await);

    assert_same_files(ours.path(), theirs.path());
}

#[tokio::test]
async fn the_same_changes_make_the_same_rows() {
    let content = Content::new().await;
    let (ours, theirs) = (tempdir().unwrap(), tempdir().unwrap());
    let own = own_store(ours.path()).await;
    let sdk = sdk_store(theirs.path()).await;

    content.write_to(&own).await;
    content.write_to(&sdk).await;

    own.close().await.unwrap();
    sdk.close().await.unwrap();
    assert_same_files(ours.path(), theirs.path());
}

#[tokio::test]
async fn what_the_sdk_wrote_is_read_here() {
    let content = Content::new().await;
    let dir = tempdir().unwrap();
    let sdk = sdk_store(dir.path()).await;
    content.write_to(&sdk).await;
    sdk.close().await.unwrap();

    content.is_in(&own_store(dir.path()).await).await;
}

#[tokio::test]
async fn what_is_written_here_the_sdk_reads() {
    let content = Content::new().await;
    let dir = tempdir().unwrap();
    let own = own_store(dir.path()).await;
    content.write_to(&own).await;
    own.close().await.unwrap();

    content.is_in(&sdk_store(dir.path()).await).await;
}

#[tokio::test]
async fn a_file_of_sdk_0_18_opens_the_same_under_either() {
    let (ours, theirs) = (
        copy_of_store(&fixture_0_18()),
        copy_of_store(&fixture_0_18()),
    );

    let own = own_store(ours.path()).await;
    let sdk = sdk_store(theirs.path()).await;

    let account = own.load_account().await.unwrap().unwrap();
    assert_eq!(account, sdk.load_account().await.unwrap().unwrap());
    let counts = own.inbound_group_session_counts(None).await.unwrap();
    assert!(counts.total > 0);
    assert_eq!(
        own.get_inbound_group_sessions().await.unwrap().len(),
        counts.total
    );
    own.close().await.unwrap();
    sdk.close().await.unwrap();
    assert_same_files(ours.path(), theirs.path());
}

#[tokio::test]
async fn a_file_of_sdk_0_18_goes_back_and_forth() {
    let dir = copy_of_store(&fixture_0_18());
    let own = own_store(dir.path()).await;
    own.load_account().await.unwrap().unwrap();
    own.set_custom_value("from-here", vec![1]).await.unwrap();
    own.close().await.unwrap();

    let sdk = sdk_store(dir.path()).await;
    sdk.load_account().await.unwrap().unwrap();
    assert_eq!(
        sdk.get_custom_value("from-here").await.unwrap(),
        Some(vec![1])
    );
    sdk.set_custom_value("from-the-sdk", vec![2]).await.unwrap();
    sdk.close().await.unwrap();

    let own = own_store(dir.path()).await;
    assert_eq!(
        own.get_custom_value("from-the-sdk").await.unwrap(),
        Some(vec![2])
    );
}

#[tokio::test]
async fn a_file_the_sdk_encrypted_is_refused_and_left_alone() {
    let content = Content::new().await;
    let dir = tempdir().unwrap();
    let sdk = SqliteCryptoStore::open(dir.path(), Some("passphrase"))
        .await
        .unwrap();
    content.write_to(&sdk).await;
    sdk.close().await.unwrap();
    let before = dump(dir.path());

    let refused = OlmStore::open(dir.path(), "test").await;

    assert!(
        matches!(refused, Err(StoreError::UnsupportedEncryptedStore)),
        "{:?}",
        refused.err()
    );
    assert_eq!(dump(dir.path()), before);
    let sdk = SqliteCryptoStore::open(dir.path(), Some("passphrase"))
        .await
        .unwrap();
    content.is_in(&sdk).await;
}

#[tokio::test]
async fn a_version_16_file_the_sdk_encrypted_is_refused_before_any_step() {
    let dir = tempdir().unwrap();
    let sdk = SqliteCryptoStore::open(dir.path(), Some("passphrase"))
        .await
        .unwrap();
    sdk.close().await.unwrap();
    let connection = Connection::open(dir.path().join(DATABASE_NAME)).unwrap();
    connection
        .execute(
            "UPDATE kv SET value = ?1 WHERE key = 'version'",
            [vec![16u8]],
        )
        .unwrap();
    connection
        .execute_batch(
            "CREATE TABLE secrets (secret_name BLOB NOT NULL, data BLOB NOT NULL);
             INSERT INTO secrets VALUES (x'00', x'00');",
        )
        .unwrap();
    drop(connection);
    let before = dump(dir.path());

    let refused = OlmStore::open(dir.path(), "test").await;

    assert!(matches!(
        refused,
        Err(StoreError::UnsupportedEncryptedStore)
    ));
    assert_eq!(dump(dir.path()), before);
}

/// A file stopped at version 16, with what versions 17 and 18 move: secrets in
/// their old table and requests that don't know what they are for yet.
fn file_of_version_16(dir: &Path, secret: &GossippedSecret, request: &GossipRequest) {
    const MIGRATIONS: [&str; 16] = [
        include_str!("../migrations/001_init.sql"),
        include_str!("../migrations/002_reset_olm_hash.sql"),
        include_str!("../migrations/003_room_settings.sql"),
        include_str!("../migrations/004_drop_outbound_group_sessions.sql"),
        include_str!("../migrations/005_withheld_code.sql"),
        include_str!("../migrations/006_drop_outbound_group_sessions.sql"),
        include_str!("../migrations/007_lock_leases.sql"),
        include_str!("../migrations/008_secret_inbox.sql"),
        include_str!("../migrations/009_inbound_group_session_sender_key_sender_data_type.sql"),
        include_str!("../migrations/010_received_room_key_bundles.sql"),
        include_str!("../migrations/011_received_room_key_bundles_with_curve_key.sql"),
        include_str!("../migrations/012_withheld_code_by_room.sql"),
        include_str!("../migrations/013_lease_locks_with_generation.sql"),
        include_str!("../migrations/014_room_key_backups_fully_downloaded.sql"),
        include_str!("../migrations/015_rooms_pending_key_bundle.sql"),
        include_str!("../migrations/016_remove_old_generation_counter.sql"),
    ];
    let connection = Connection::open(dir.join(DATABASE_NAME)).unwrap();
    connection
        .execute_batch("PRAGMA journal_mode = wal;")
        .unwrap();
    for migration in MIGRATIONS {
        connection.execute_batch(migration).unwrap();
    }
    connection
        .execute("INSERT INTO kv VALUES ('version', ?1)", [vec![16u8]])
        .unwrap();
    connection
        .execute(
            "INSERT INTO secrets (secret_name, data) VALUES (?1, ?2)",
            (
                SecretName::RecoveryKey.to_string().into_bytes(),
                serde_json::to_vec(secret).unwrap(),
            ),
        )
        .unwrap();
    connection
        .execute(
            "INSERT INTO key_requests (request_id, sent_out, data) VALUES (?1, ?2, ?3)",
            (
                request.request_id.as_bytes(),
                request.sent_out,
                rmp_serde::to_vec_named(request).unwrap(),
            ),
        )
        .unwrap();
}

#[tokio::test]
async fn the_steps_with_code_end_the_same_under_either() {
    let content = Content::new().await;
    let request = GossipRequest {
        info: MegolmV1AesSha2Content {
            room_id: room().to_owned(),
            sender_key: None,
            session_id: "wanted".to_owned(),
        }
        .into(),
        ..content.request.clone()
    };
    let secret = GossippedSecret {
        secret_name: SecretName::RecoveryKey,
        gossip_request: request.clone(),
        event: secret_event(&content.account),
    };
    let (ours, theirs) = (tempdir().unwrap(), tempdir().unwrap());
    file_of_version_16(ours.path(), &secret, &request);
    file_of_version_16(theirs.path(), &secret, &request);

    let own = own_store(ours.path()).await;
    let sdk = sdk_store(theirs.path()).await;

    let secrets = own
        .get_secrets_from_inbox(&SecretName::RecoveryKey)
        .await
        .unwrap();
    assert_eq!(secrets[0].as_str(), "a secret");
    assert!(
        own.get_secret_request_by_info(&request.info)
            .await
            .unwrap()
            .is_some()
    );
    own.close().await.unwrap();
    sdk.close().await.unwrap();
    assert_same_files(ours.path(), theirs.path());
}

#[tokio::test]
async fn the_sliding_sync_position_goes_at_version_19() {
    let content = Content::new().await;
    let key = format!("sliding_sync_store::room-list::{}::instance", alice());
    let (ours, theirs) = (tempdir().unwrap(), tempdir().unwrap());
    for dir in [ours.path(), theirs.path()] {
        let own = own_store(dir).await;
        own.save_pending_changes(PendingChanges {
            account: Some(content.account.deep_clone()),
        })
        .await
        .unwrap();
        own.set_custom_value(&key, vec![1]).await.unwrap();
        own.close().await.unwrap();
        let connection = Connection::open(dir.join(DATABASE_NAME)).unwrap();
        connection
            .execute(
                "UPDATE kv SET value = ?1 WHERE key = 'version'",
                [vec![18u8]],
            )
            .unwrap();
    }

    let own = own_store(ours.path()).await;
    let sdk = sdk_store(theirs.path()).await;

    assert_eq!(own.get_custom_value(&key).await.unwrap(), None);
    own.close().await.unwrap();
    sdk.close().await.unwrap();
    assert_same_files(ours.path(), theirs.path());
}

/// The SDK knows nothing of this crate's index, and SQLite keeps it up for
/// whoever writes the table. The version of the file stays the SDK's own, so
/// the SDK goes on from it as from a file it wrote.
#[tokio::test]
async fn the_sdk_writes_a_file_with_this_crates_index() {
    let content = Content::new().await;
    let (dir, theirs) = (scratch_dir("sdk-writes-own-index"), tempdir().unwrap());
    let own = own_store(&dir).await;
    own.index_room_keys_to_back_up().await.unwrap();
    own.close().await.unwrap();
    assert!(has_own_index(&dir));

    for dir in [&*dir, theirs.path()] {
        let sdk = sdk_store(dir).await;
        content.write_to(&sdk).await;
        sdk.reset_backup_state().await.unwrap();
        sdk.mark_inbound_group_sessions_as_backed_up(
            "7",
            &[(room(), content.inbound.session_id())],
        )
        .await
        .unwrap();
        sdk.close().await.unwrap();
    }

    assert_eq!(integrity(&dir), "ok");
    assert_eq!(not_backed_up_in(&dir), 1);
    let (mut ours, theirs) = (dump(&dir), dump(theirs.path()));
    let schema = ours.get_mut("schema").unwrap();
    schema.retain(|object| object[0] != Value::Text(OWN_INDEX.to_owned()));
    assert_eq!(ours, theirs);
    let own = own_store(&dir).await;
    let to_back_up = own
        .inbound_group_sessions_for_backup("7", 10)
        .await
        .unwrap();
    assert_eq!(to_back_up.len(), 1);
    assert_eq!(
        to_back_up[0].session_id(),
        content.backed_up_inbound.session_id()
    );
}

/// The index of a file that had room keys before it got one holds them all.
#[tokio::test]
async fn a_file_of_sdk_0_18_gets_its_room_keys_indexed() {
    let dir = scratch_dir("sdk-0-18-room-keys-indexed");
    copy_store(&fixture_0_18(), &dir);
    let own = own_store(&dir).await;
    own.load_account().await.unwrap().unwrap();
    assert!(!has_own_index(&dir));

    own.index_room_keys_to_back_up().await.unwrap();
    own.reset_backup_state().await.unwrap();
    let counts = own.inbound_group_session_counts(None).await.unwrap();
    let to_back_up = own
        .inbound_group_sessions_for_backup("1", usize::MAX)
        .await
        .unwrap();
    own.close().await.unwrap();

    assert!(has_own_index(&dir));
    assert!(counts.total > 0);
    assert_eq!(to_back_up.len(), counts.total);
    assert_eq!(not_backed_up_in(&dir), counts.total);
    assert_eq!(integrity(&dir), "ok");
}
