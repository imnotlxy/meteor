//! What the buttons of notifications asked for, kept on disk until the
//! account's owner has taken it in.
//!
//! A button can be pressed with the account open in another process, or before
//! an upgrade's import, when nothing of the account's state can be written. So
//! this is a directory of files next to the account's stores, which any process
//! can add to without the stores or the account's `.lock`: an entry is complete
//! once its file has its name, and only whoever owns the account removes it.
//! An entry goes when the send queue or the stored reads have what it says.

use super::actions::{ActionFate, take_in};
use crate::accounts::{Account, layout::AccountDir};
use crate::ops::KeyedLocks;
use crate::runtime::Session;
use ruma::{OwnedEventId, OwnedRoomId, OwnedTransactionId, TransactionId};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    fs::{self, File},
    io::{self, Write},
    path::{Path, PathBuf},
    sync::{Arc, LazyLock},
    time::{SystemTime, UNIX_EPOCH},
};

pub(crate) const INBOX_DIR: &str = "notification-actions";
const ENTRY_EXTENSION: &str = "json";

/// Sessions of one account in this process don't overlap, but the ways into
/// taking in do: the button pressed and the sync that went on.
static TAKING_IN: LazyLock<KeyedLocks<PathBuf>> = LazyLock::new(KeyedLocks::default);

/// One press of a button. The `id` is the reply's transaction id from here on,
/// so that it stays one message however often it is taken in.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub(super) struct ActionEntry {
    pub(super) id: OwnedTransactionId,
    pub(super) room_id: OwnedRoomId,
    pub(super) reply: Option<String>,
    pub(super) read_up_to: Option<OwnedEventId>,
    /// The call notification to decline.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) decline: Option<OwnedEventId>,
}

impl ActionEntry {
    pub(super) fn new(
        room_id: OwnedRoomId,
        reply: Option<String>,
        read_up_to: Option<OwnedEventId>,
    ) -> Self {
        Self {
            id: TransactionId::new(),
            room_id,
            reply,
            read_up_to,
            decline: None,
        }
    }

    /// Declines the call `notification` rang with in the room.
    pub(super) fn declining(room_id: OwnedRoomId, notification: OwnedEventId) -> Self {
        Self {
            decline: Some(notification),
            ..Self::new(room_id, None, None)
        }
    }
}

fn inbox_of(dir: &AccountDir) -> PathBuf {
    dir.path().join(INBOX_DIR)
}

/// Sorts in the order of the presses, which is the order the replies go in.
fn file_name(entry: &ActionEntry) -> String {
    let pressed = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |since| since.as_micros());
    format!("{pressed:020}-{}.{ENTRY_EXTENSION}", entry.id)
}

/// On disk for good when this returns: the button's work may end with the
/// process right after.
pub(super) fn save(dir: &AccountDir, entry: &ActionEntry) -> io::Result<()> {
    let contents = serde_json::to_vec(entry).map_err(io::Error::other)?;
    put_for_good(&inbox_of(dir), &file_name(entry), &contents)
}

/// Writes `contents` as the file `name` of `directory`, which nobody reads
/// before it is complete, and which a crash right after leaves in place.
pub(super) fn put_for_good(directory: &Path, name: &str, contents: &[u8]) -> io::Result<()> {
    fs::create_dir_all(directory)?;
    let aside = directory.join(format!("{name}.tmp"));
    let mut file = File::create(&aside)?;
    file.write_all(contents)?;
    file.sync_all()?;
    fs::rename(&aside, directory.join(name))?;
    sync_directory(directory)
}

#[cfg(unix)]
fn sync_directory(path: &Path) -> io::Result<()> {
    File::open(path)?.sync_all()
}

#[cfg(not(unix))]
fn sync_directory(_path: &Path) -> io::Result<()> {
    Ok(())
}

/// In the order of the presses. What can't be read goes unread: it can only
/// have come from a build that wrote something else, and it would stay in the
/// way of everything behind it.
fn entries(dir: &AccountDir) -> io::Result<Vec<(PathBuf, ActionEntry)>> {
    let listed = match fs::read_dir(inbox_of(dir)) {
        Ok(listed) => listed,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error),
    };
    let mut paths = Vec::new();
    for entry in listed {
        let path = entry?.path();
        if path.extension().is_some_and(|ext| ext == ENTRY_EXTENSION) {
            paths.push(path);
        }
    }
    paths.sort();
    let mut found = Vec::with_capacity(paths.len());
    for path in paths {
        match serde_json::from_slice(&fs::read(&path)?) {
            Ok(entry) => found.push((path, entry)),
            Err(error) => eprintln!("meteor: a notification action can't be read: {error}"),
        }
    }
    Ok(found)
}

/// Takes in all that is waiting, for the account's owner alone. Says what
/// became of each entry looked at; one that stays is there for the next time.
pub(super) async fn take_in_all(
    account: &Account,
    session: &Arc<Session>,
) -> BTreeMap<OwnedTransactionId, ActionFate> {
    let dir = account.dir();
    let turn = TAKING_IN.of(dir.path());
    let _turn = turn.lock().await;
    let found = match entries(dir) {
        Ok(found) => found,
        Err(error) => {
            eprintln!("meteor: reading the notification actions failed: {error}");
            return BTreeMap::new();
        }
    };
    let mut fates = BTreeMap::new();
    for (path, entry) in found {
        let fate = take_in(account, session, &entry).await;
        if fate != ActionFate::Stays
            && let Err(error) = fs::remove_file(&path)
        {
            eprintln!("meteor: removing a notification action failed: {error}");
        }
        fates.insert(entry.id, fate);
    }
    fates
}

/// The owner's side: what piled up before it started, and what other
/// processes add while it runs, which a sync going on is the next chance for.
pub async fn keep_taking_in_actions(account: Arc<Account>, session: Arc<Session>) {
    let mut progress = session.sync.subscribe_to_reachable();
    loop {
        take_in_all(&account, &session).await;
        if progress.changed().await.is_err() {
            return;
        }
    }
}
