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
//!
//! An account without a backup gets no such answer. So an entry also goes
//! once nothing waits for it: when the app's store has the event, which then
//! is among the stored events whose keys are asked for anyway, and when the
//! room is none of the account's any more. The directory goes with the
//! account.
//!
//! [`Security::request_room_keys`]: crate::crypto::Security::request_room_keys

use super::inbox::put_for_good;
use crate::accounts::{Account, layout::AccountDir};
use crate::crypto::KeyRequest;
use crate::runtime::Session;
use matrix_sdk_crypto::types::events::room::encrypted::EncryptedEvent;
use meteor_store::StoreError;
use ruma::{OwnedEventId, OwnedRoomId, RoomId, events::room::member::MembershipState, serde::Raw};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, HashMap},
    fmt::Write as _,
    fs, io,
    path::{Path, PathBuf},
    sync::Arc,
};

pub(crate) const WANTED_KEYS_DIR: &str = "wanted-room-keys";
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

/// Why an entry has nothing left to wait for, whatever the backup says.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Over {
    /// The app's store has the event, so it is one of the stored events
    /// waiting for their keys, which are looked through on their own.
    Stored,
    /// The room was left, or is none of the account's any more.
    RoomGone,
}

/// When the owner first saw each entry, by the count of the sync catching up.
/// A room the store lacks may only be one that sync has yet to bring, which
/// it has no later than when it next covers every room.
#[derive(Default)]
struct Sightings(HashMap<PathBuf, u64>);

impl Sightings {
    fn first_of(&mut self, path: &Path, caught_up: u64) -> u64 {
        *self.0.entry(path.to_owned()).or_insert(caught_up)
    }

    fn keep_only(&mut self, found: &[(PathBuf, WantedKey)]) {
        self.0
            .retain(|seen, _| found.iter().any(|(path, _)| path == seen));
    }
}

async fn over(
    session: &Session,
    entry: &WantedKey,
    caught_up_since: bool,
) -> Result<Option<Over>, StoreError> {
    let room_id = entry.room_id.clone();
    let event_id = entry.event.get_field::<OwnedEventId>("event_id");
    let event_id = event_id.ok().flatten();
    session
        .store
        .read(move |tx| {
            let membership = tx.room(&room_id)?.map(|room| room.membership);
            let is_gone = match membership {
                Some(MembershipState::Leave | MembershipState::Ban) => true,
                Some(_) => false,
                None => caught_up_since,
            };
            if is_gone {
                return Ok(Some(Over::RoomGone));
            }
            let stored = match &event_id {
                Some(event_id) => tx.event(&room_id, event_id)?.is_some(),
                None => false,
            };
            Ok(stored.then_some(Over::Stored))
        })
        .await
}

fn remove(path: &Path) {
    if let Err(error) = fs::remove_file(path) {
        eprintln!("meteor: removing a key a push lacked failed: {error}");
    }
}

/// Lets go of the entries nothing waits for any more, asks for the keys of
/// the others, and lets go of those whose answer stands. The rest stays for
/// the next chance.
async fn ask_for_all(session: &Session, dir: &AccountDir, sightings: &mut Sightings) {
    // Before the look at the store, so that the room list was whole when it
    // is found to be past the first sight of an entry.
    let caught_up = *session.sync.subscribe_to_caught_up().borrow();
    let found = match entries(&directory_of(dir)) {
        Ok(found) => found,
        Err(error) => {
            eprintln!("meteor: reading the keys pushes lacked failed: {error}");
            return;
        }
    };
    sightings.keep_only(&found);
    let mut wanted = Vec::with_capacity(found.len());
    for (path, entry) in found {
        let caught_up_since = caught_up > sightings.first_of(&path, caught_up);
        match over(session, &entry, caught_up_since).await {
            Ok(Some(_)) => remove(&path),
            Ok(None) => wanted.push((path, entry)),
            Err(error) => {
                eprintln!("meteor: looking up the event of a key a push lacked failed: {error}");
                wanted.push((path, entry));
            }
        }
    }
    let security = &session.security;
    let mut rooms: BTreeMap<&RoomId, Vec<Raw<EncryptedEvent>>> = BTreeMap::new();
    for (_, entry) in &wanted {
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
    for (path, entry) in &wanted {
        if security.has_lasting_answer(&entry.room_id, &entry.event) {
            remove(path);
        }
    }
}

/// The owner's side: what piled up before it started, and what pushes add
/// while it runs. Another chance comes with any sign of the server, which is
/// also when a push in another process may have added something and when
/// sync may have stored the event or the room's end, and with anything that
/// may have changed what the backup can answer.
pub async fn keep_asking_for_wanted_keys(account: Arc<Account>, session: Arc<Session>) {
    let mut reachable = session.sync.subscribe_to_reachable();
    let mut caught_up = session.sync.subscribe_to_caught_up();
    let mut chances = session.security.decryption_chances();
    let mut sightings = Sightings::default();
    loop {
        ask_for_all(&session, account.dir(), &mut sightings).await;
        tokio::select! {
            changed = reachable.changed() => if changed.is_err() { return },
            changed = caught_up.changed() => if changed.is_err() { return },
            changed = chances.changed() => if changed.is_err() { return },
        }
    }
}
