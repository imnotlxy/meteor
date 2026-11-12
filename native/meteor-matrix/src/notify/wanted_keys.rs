//! Keys a push lacked, kept on disk until the account's owner has asked the
//! backup for them.
//!
//! A push resolved in a process of its own decrypts with a machine that saves
//! nothing, so the request for the key it lacks goes nowhere. The event may
//! never come up again for the app to ask: by the time it runs, its sync may
//! start past the event. So the push leaves the event here, which any process
//! can add to without the stores or the account's lease, as with the
//! [`inbox`](super::inbox) of the notification buttons. The owner hands what
//! it finds to [`Security::request_room_keys`] and removes an entry once the
//! answer stands: the key is here, or the backup lacks it.

use super::inbox::put_for_good;
use crate::accounts::{Account, layout::AccountDir};
use crate::crypto::{KeyRequest, Security};
use crate::runtime::Session;
use matrix_sdk_crypto::types::events::room::encrypted::EncryptedEvent;
use ruma::{OwnedRoomId, RoomId, serde::Raw};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    fmt::Write as _,
    fs, io,
    path::{Path, PathBuf},
    sync::Arc,
};

const WANTED_KEYS_DIR: &str = "wanted-room-keys";
const ENTRY_EXTENSION: &str = "json";

#[derive(Debug, Deserialize, Serialize)]
struct WantedKey {
    room_id: OwnedRoomId,
    event: Raw<EncryptedEvent>,
}

fn directory_of(dir: &AccountDir) -> PathBuf {
    dir.path().join(WANTED_KEYS_DIR)
}

/// The same event pushed again, or looked at again while waiting for its key,
/// is the same entry.
fn file_name(room_id: &RoomId, event: &Raw<EncryptedEvent>) -> String {
    let event_id = event
        .get_field::<String>("event_id")
        .ok()
        .flatten()
        .unwrap_or_default();
    let mut name = String::new();
    for byte in room_id
        .as_bytes()
        .iter()
        .chain(b"\0")
        .chain(event_id.as_bytes())
    {
        let _ = write!(name, "{byte:02x}");
    }
    format!("{name}.{ENTRY_EXTENSION}")
}

/// On disk for good when this returns: the push may end with the process
/// right after.
pub(super) fn save(
    dir: &AccountDir,
    room_id: &RoomId,
    event: Raw<EncryptedEvent>,
) -> io::Result<()> {
    let name = file_name(room_id, &event);
    let entry = WantedKey {
        room_id: room_id.to_owned(),
        event,
    };
    let contents = serde_json::to_vec(&entry).map_err(io::Error::other)?;
    put_for_good(&directory_of(dir), &name, &contents)
}

/// What can't be read goes unread: it can only have come from a build that
/// wrote something else.
fn entries(directory: &Path) -> io::Result<Vec<(PathBuf, WantedKey)>> {
    let listed = match fs::read_dir(directory) {
        Ok(listed) => listed,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error),
    };
    let mut found = Vec::new();
    for entry in listed {
        let path = entry?.path();
        if path.extension().is_none_or(|ext| ext != ENTRY_EXTENSION) {
            continue;
        }
        match serde_json::from_slice(&fs::read(&path)?) {
            Ok(entry) => found.push((path, entry)),
            Err(error) => eprintln!("meteor: a key a push lacked can't be read: {error}"),
        }
    }
    Ok(found)
}

/// Asks for all keys waiting here, and lets go of those whose answer stands.
/// The others stay for the next chance.
async fn ask_for_all(dir: &AccountDir, security: &Security) {
    let found = match entries(&directory_of(dir)) {
        Ok(found) => found,
        Err(error) => {
            eprintln!("meteor: reading the keys pushes lacked failed: {error}");
            return;
        }
    };
    let mut rooms: BTreeMap<&RoomId, Vec<Raw<EncryptedEvent>>> = BTreeMap::new();
    for (_, entry) in &found {
        rooms
            .entry(&entry.room_id)
            .or_default()
            .push(entry.event.clone());
    }
    for (room_id, events) in &rooms {
        security.request_room_keys(room_id, events, KeyRequest::NewEvent);
    }
    for room_id in rooms.keys() {
        security.until_room_keys_settled(room_id).await;
    }
    for (path, entry) in &found {
        if security.has_lasting_answer(&entry.room_id, &entry.event)
            && let Err(error) = fs::remove_file(path)
        {
            eprintln!("meteor: removing a key a push lacked failed: {error}");
        }
    }
}

/// The owner's side: what piled up before it started, and what pushes add
/// while it runs. Another chance comes with any sign of the server, which is
/// also when a push in another process may have added something, and with
/// anything that may have changed what the backup can answer.
pub async fn keep_asking_for_wanted_keys(account: Arc<Account>, session: Arc<Session>) {
    let mut reachable = session.sync.subscribe_to_reachable();
    let mut chances = session.security.decryption_chances();
    loop {
        ask_for_all(account.dir(), &session.security).await;
        tokio::select! {
            changed = reachable.changed() => if changed.is_err() { return },
            changed = chances.changed() => if changed.is_err() { return },
        }
    }
}
