//! Brings a file up to the version of `matrix-sdk-sqlite` 0.19, the last one
//! that wrote it. The steps and their SQL are that crate's (Apache-2.0,
//! The Matrix.org Foundation C.I.C.), since files of every earlier version are
//! out there.
//!
//! The version in the file is the SDK's to count, and a step of this crate's
//! own under the next number would be skipped by the SDK's step of that
//! number, and the other way around. So what this crate adds to a file goes
//! by whether it is there, see [`OlmStore::index_room_keys_to_back_up`], and
//! leaves the version alone.
//!
//! [`OlmStore::index_room_keys_to_back_up`]: crate::OlmStore::index_room_keys_to_back_up

use crate::{
    connections::{Commit, Connections},
    error::{Result, StoreError},
    store::{decode, decode_json, encode_json, gossip_request, set_kv},
};
use matrix_sdk_crypto::{GossippedSecret, olm::PickledAccount};
use rusqlite::{Connection, OptionalExtension, Transaction, params};

const VERSION_KEY: &str = "version";

const SQL_STEPS: [(u8, &str); 16] = [
    (1, include_str!("../migrations/001_init.sql")),
    (2, include_str!("../migrations/002_reset_olm_hash.sql")),
    (3, include_str!("../migrations/003_room_settings.sql")),
    (
        4,
        include_str!("../migrations/004_drop_outbound_group_sessions.sql"),
    ),
    (5, include_str!("../migrations/005_withheld_code.sql")),
    (
        6,
        include_str!("../migrations/006_drop_outbound_group_sessions.sql"),
    ),
    (7, include_str!("../migrations/007_lock_leases.sql")),
    (8, include_str!("../migrations/008_secret_inbox.sql")),
    (
        9,
        include_str!("../migrations/009_inbound_group_session_sender_key_sender_data_type.sql"),
    ),
    (
        10,
        include_str!("../migrations/010_received_room_key_bundles.sql"),
    ),
    (
        11,
        include_str!("../migrations/011_received_room_key_bundles_with_curve_key.sql"),
    ),
    (
        12,
        include_str!("../migrations/012_withheld_code_by_room.sql"),
    ),
    (
        13,
        include_str!("../migrations/013_lease_locks_with_generation.sql"),
    ),
    (
        14,
        include_str!("../migrations/014_room_key_backups_fully_downloaded.sql"),
    ),
    (
        15,
        include_str!("../migrations/015_rooms_pending_key_bundle.sql"),
    ),
    (
        16,
        include_str!("../migrations/016_remove_old_generation_counter.sql"),
    ),
];

type CodeStep = fn(&Transaction<'_>) -> Result<()>;

const CODE_STEPS: [(u8, CodeStep); 3] = [
    (17, move_secrets_to_inbox),
    (18, index_key_requests_by_info),
    (19, forget_sliding_sync_position),
];

fn version(connection: &Connection) -> Result<u8> {
    let has_kv: bool = connection.query_row(
        "SELECT EXISTS (SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'kv')",
        (),
        |row| row.get(0),
    )?;
    if !has_kv {
        return Ok(0);
    }
    let stored = connection
        .query_row(
            "SELECT value FROM kv WHERE key = ?1",
            [VERSION_KEY],
            |row| row.get::<_, Vec<u8>>(0),
        )
        .optional()?;
    match stored.as_deref() {
        Some([version]) => Ok(*version),
        Some(_) => Err(StoreError::InvalidVersion),
        None => Err(StoreError::MissingVersion),
    }
}

/// Each step commits by itself and looks at the version under the write lock,
/// so a process that opens the file at the same moment finds it done.
async fn step(
    connections: &Connections,
    version_after: u8,
    work: impl FnOnce(&Transaction<'_>) -> Result<()> + Send + 'static,
) -> Result<()> {
    connections
        .write(Commit::Synced, move |transaction| {
            if version(transaction)? < version_after {
                work(transaction)?;
                set_kv(transaction, VERSION_KEY, &[version_after])?;
            }
            Ok(())
        })
        .await
}

/// What the SDK keeps its store cipher under. Every value of such a file is
/// encrypted, so the steps below would take it for damage and drop what they
/// can't read.
const CIPHER_KEY: &str = "cipher";

fn refuse_encrypted(connection: &Connection) -> Result<()> {
    let has_kv: bool = connection.query_row(
        "SELECT EXISTS (SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'kv')",
        (),
        |row| row.get(0),
    )?;
    if !has_kv {
        return Ok(());
    }
    let encrypted: bool = connection.query_row(
        "SELECT EXISTS (SELECT 1 FROM kv WHERE key = ?1)",
        [CIPHER_KEY],
        |row| row.get(0),
    )?;
    match encrypted {
        true => Err(StoreError::UnsupportedEncryptedStore),
        false => Ok(()),
    }
}

pub(crate) async fn run(connections: &Connections) -> Result<()> {
    let found = connections
        .on_writer(|connection| {
            refuse_encrypted(connection)?;
            version(connection)
        })
        .await?;
    for (version_after, sql) in SQL_STEPS {
        if found < version_after {
            step(connections, version_after, move |transaction| {
                Ok(transaction.execute_batch(sql)?)
            })
            .await?;
        }
    }
    for (version_after, work) in CODE_STEPS {
        if found < version_after {
            step(connections, version_after, work).await?;
        }
    }
    Ok(())
}

fn move_secrets_to_inbox(transaction: &Transaction<'_>) -> Result<()> {
    transaction.execute_batch(include_str!("../migrations/017_add_new_secrets_inbox.sql"))?;
    let mut secrets = transaction.prepare("SELECT data FROM secrets")?;
    let mut rows = secrets.query(())?;
    let mut insert = transaction
        .prepare("INSERT OR IGNORE INTO secrets_inbox (secret_name, secret) VALUES (?1, ?2)")?;
    while let Some(row) = rows.next()? {
        let data: Vec<u8> = row.get(0)?;
        let Ok(secret) = decode_json::<GossippedSecret>(&data) else {
            continue;
        };
        let Ok(encoded) = encode_json(&secret.event.content.secret) else {
            continue;
        };
        insert.execute(params![
            secret.secret_name.to_string().into_bytes(),
            encoded
        ])?;
    }
    drop(rows);
    drop(secrets);
    transaction.execute_batch(include_str!("../migrations/017_drop_old_secrets_inbox.sql"))?;
    Ok(())
}

fn index_key_requests_by_info(transaction: &Transaction<'_>) -> Result<()> {
    transaction.execute_batch(include_str!(
        "../migrations/018_add_gossip_request_info.sql"
    ))?;
    let mut requests =
        transaction.prepare("SELECT request_id, sent_out, data FROM key_requests")?;
    let mut rows = requests.query(())?;
    let mut update = transaction
        .prepare("UPDATE OR REPLACE key_requests SET info = ?1 WHERE request_id = ?2")?;
    while let Some(row) = rows.next()? {
        let data: Vec<u8> = row.get(2)?;
        let Ok(request) = gossip_request(&data, row.get(1)?) else {
            continue;
        };
        let request_id: Vec<u8> = row.get(0)?;
        update.execute(params![request.info.as_key().into_bytes(), request_id])?;
    }
    Ok(())
}

/// An event cache migration of the SDK emptied the cache but left the position
/// of the sliding sync connection, which this clears.
fn forget_sliding_sync_position(transaction: &Transaction<'_>) -> Result<()> {
    let account = transaction
        .query_row("SELECT value FROM kv WHERE key = 'account'", (), |row| {
            row.get::<_, Vec<u8>>(0)
        })
        .optional()?;
    if let Some(account) = account {
        let account: PickledAccount = decode(&account)?;
        let key = format!(
            "sliding_sync_store::room-list::{}::instance",
            account.user_id
        );
        transaction.execute("DELETE FROM kv WHERE key = ?1", [key])?;
    }
    Ok(())
}
