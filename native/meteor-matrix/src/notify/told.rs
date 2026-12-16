//! The events of an account that something was already done about once, kept
//! as files next to its stores.
//!
//! A message can reach the notifications by several ways at once: the sync of
//! the running app, a push handled in a background isolate of the same process
//! or in the UnifiedPush helper, which is a process of its own, and the same
//! push again, as providers and homeservers deliver more than once. Whichever of
//! them takes an event's mark first tells of it; the others see it taken. A
//! mark is a file made with an exclusive create, which the file system grants
//! to one of any number of processes at the same moment, without the stores
//! or the account's lease.
//!
//! Only the latest marks stay: an event far behind the latest ones is no
//! longer pushed or synced as new.

use super::NotificationScope;
use crate::accounts::layout::{self, AccountDir};
use ruma::{EventId, RoomId};
use std::{
    fmt::Write as _,
    fs::{self, File},
    io,
    path::{Path, PathBuf},
    time::SystemTime,
};

/// The events notifications told of.
pub(crate) const TOLD_DIR: &str = "notified-events";
/// The events a push counted on the account's card.
pub(crate) const COUNTED_DIR: &str = "counted-pushes";

/// How many marks a directory keeps. Far more than there are notifications
/// up at once, or pushes a provider may still be delivering again.
const KEPT: usize = 512;

/// Whether this was the first to mark an event.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mark {
    First,
    Again,
}

/// Marks the event as told of for the scope's account, unless that already
/// happened. `None` if there is no such account, as when it signed out, or no
/// such event.
pub fn mark_told(
    scope: &NotificationScope,
    room_id: &str,
    event_id: &str,
) -> io::Result<Option<Mark>> {
    let (Ok(room_id), Ok(event_id)) =
        (<&RoomId>::try_from(room_id), <&EventId>::try_from(event_id))
    else {
        return Ok(None);
    };
    let _hold = layout::hold_layout(&scope.app_dir)?;
    let Some(dir) = layout::account_for_push(&scope.app_dir, scope.account_id.as_deref()) else {
        return Ok(None);
    };
    mark(&dir.path().join(TOLD_DIR), room_id, event_id).map(Some)
}

/// For a holder of [`layout::hold_layout`], or of the account itself.
pub(super) fn mark_counted(
    dir: &AccountDir,
    room_id: &RoomId,
    event_id: &EventId,
) -> io::Result<Mark> {
    mark(&dir.path().join(COUNTED_DIR), room_id, event_id)
}

fn mark(directory: &Path, room_id: &RoomId, event_id: &EventId) -> io::Result<Mark> {
    fs::create_dir_all(directory)?;
    let name = file_name(room_id, event_id);
    match File::create_new(directory.join(&name)) {
        Ok(_) => {}
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => return Ok(Mark::Again),
        Err(error) => return Err(error),
    }
    if let Err(error) = keep_latest(directory, &name) {
        eprintln!("meteor: removing old notification marks failed: {error}");
    }
    Ok(Mark::First)
}

/// A digest, as ids of servers with long names would make a name longer than
/// file systems take.
fn file_name(room_id: &RoomId, event_id: &EventId) -> String {
    use sha2::{Digest, Sha256};
    let digest = Sha256::new()
        .chain_update(room_id.as_bytes())
        .chain_update(b"\0")
        .chain_update(event_id.as_bytes())
        .finalize();
    let mut name = String::with_capacity(digest.len() * 2);
    for byte in digest {
        let _ = write!(name, "{byte:02x}");
    }
    name
}

/// Removes all but the [`KEPT`] latest marks, by when they were made, never
/// the one `made` just now. Another process may be removing the same ones.
fn keep_latest(directory: &Path, made: &str) -> io::Result<()> {
    let mut marks: Vec<(SystemTime, PathBuf)> = Vec::new();
    for entry in fs::read_dir(directory)? {
        let entry = entry?;
        if entry.file_name() == made {
            continue;
        }
        let modified = match entry.metadata().and_then(|metadata| metadata.modified()) {
            Ok(modified) => modified,
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error),
        };
        marks.push((modified, entry.path()));
    }
    let Some(excess) = (marks.len() + 1).checked_sub(KEPT).filter(|&n| n > 0) else {
        return Ok(());
    };
    marks.sort();
    for (_, path) in marks.into_iter().take(excess) {
        match fs::remove_file(&path) {
            Ok(()) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::{KEPT, Mark, mark};
    use crate::testing::scratch_dir;
    use ruma::{OwnedEventId, OwnedRoomId, owned_event_id, owned_room_id};
    use std::sync::{Arc, Barrier};

    fn event(n: usize) -> OwnedEventId {
        match OwnedEventId::try_from(format!("$event{n}")) {
            Ok(id) => id,
            Err(error) => panic!("{error}"),
        }
    }

    #[test]
    fn the_same_push_again_finds_the_event_marked() {
        let dir = scratch_dir("told-again").join("marks");
        let room = owned_room_id!("!room:localhost");
        let pushed = owned_event_id!("$pushed");

        let first = mark(&dir, &room, &pushed);
        let again = mark(&dir, &room, &pushed);
        let other = mark(&dir, &room, &owned_event_id!("$other"));

        assert_eq!(first.ok(), Some(Mark::First));
        assert_eq!(again.ok(), Some(Mark::Again));
        assert_eq!(other.ok(), Some(Mark::First));
    }

    #[test]
    fn of_ways_that_mark_an_event_at_once_one_is_first() {
        const WAYS: usize = 16;
        let dir = scratch_dir("told-at-once").join("marks");
        let start = Arc::new(Barrier::new(WAYS));
        let ways: Vec<_> = (0..WAYS)
            .map(|_| {
                let (dir, start) = (dir.clone(), Arc::clone(&start));
                std::thread::spawn(move || {
                    start.wait();
                    mark(
                        &dir,
                        &owned_room_id!("!room:localhost"),
                        &owned_event_id!("$event"),
                    )
                    .ok()
                })
            })
            .collect();

        let marks: Vec<_> = ways
            .into_iter()
            .map(|way| way.join().ok().flatten())
            .collect();

        let first = marks.iter().filter(|&&m| m == Some(Mark::First)).count();
        let again = marks.iter().filter(|&&m| m == Some(Mark::Again)).count();
        assert_eq!((first, again), (1, WAYS - 1), "{marks:?}");
    }

    #[test]
    fn the_same_event_id_in_another_room_is_another_event() {
        let dir = scratch_dir("told-rooms").join("marks");
        let pushed = owned_event_id!("$pushed");

        let here = mark(&dir, &owned_room_id!("!here:localhost"), &pushed);
        let there = mark(&dir, &owned_room_id!("!there:localhost"), &pushed);

        assert_eq!(
            (here.ok(), there.ok()),
            (Some(Mark::First), Some(Mark::First))
        );
    }

    #[test]
    fn events_of_rooms_on_servers_with_long_names_are_marked() {
        let dir = scratch_dir("told-long").join("marks");
        let server = "a".repeat(200);
        let (Ok(room), Ok(event)) = (
            OwnedRoomId::try_from(format!("!room:{server}")),
            OwnedEventId::try_from(format!("$event:{server}")),
        ) else {
            panic!("invalid ids");
        };

        let first = mark(&dir, &room, &event);
        let again = mark(&dir, &room, &event);

        assert!(matches!(first, Ok(Mark::First)), "{first:?}");
        assert_eq!(again.ok(), Some(Mark::Again));
    }

    #[test]
    fn only_the_latest_marks_stay() {
        let dir = scratch_dir("told-kept").join("marks");
        let room = owned_room_id!("!room:localhost");
        for n in 0..KEPT + 10 {
            assert_eq!(mark(&dir, &room, &event(n)).ok(), Some(Mark::First));
        }

        let kept = std::fs::read_dir(&dir).map(Iterator::count).ok();

        assert_eq!(kept, Some(KEPT));
        let latest = event(KEPT + 9);
        assert_eq!(mark(&dir, &room, &latest).ok(), Some(Mark::Again));
    }
}
