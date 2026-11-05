//! Custom room folders, kept as user-defined `u.*` room tags so that other
//! clients which group rooms by tag show the same folders. A folder exists
//! only while some room carries its tag; there is nothing else to store.
//!
//! Folders are named by the part of the tag after `u.`. Names of existing
//! folders are taken as they are, since other clients may have tagged rooms
//! with names this client would not create.
//!
//! Edits say what the user changed, never the whole outcome: a room the user
//! was not offered, such as a space another client filed, stays as it is. They
//! run one at a time and start from the tags the homeserver holds, because
//! sync's copy still lacks the write before. [`FolderEdits`] remembers what
//! that takes across edits.

use crate::client::{
    rooms::lookup::joined_room,
    rooms::tags::{fetched_tags, put_tag, remove_tag, stored_tags},
    rooms::upgrades::room_version_links,
    session::{lifecycle::current_client, registry::SessionLocal},
};
use crate::dto::InterruptedRoomFolderSaveData;
use crate::error::{ErrorCode, HubError, HubResult};
use futures_util::{StreamExt, stream};
use matrix_sdk::{
    Client, Room, RoomState,
    ruma::{OwnedRoomId, RoomId, events::tag::TagName},
};
use serde_json::{Map, Value};
use std::collections::{BTreeSet, HashMap, HashSet};
use tokio::sync::Mutex;

const USER_TAG_PREFIX: &str = "u.";

/// The spec limits tag names to 255 bytes.
const MAX_TAG_BYTES: usize = 255;

/// How many rooms one folder edit changes at a time.
const CONCURRENT_ROOM_EDITS: usize = 8;

/// The lock every folder edit of the session holds from reading the tags
/// until its last write, and what those edits leave for the next one.
static FOLDER_EDITS: SessionLocal<Mutex<FolderEdits>> =
    SessionLocal::new(|| Mutex::new(FolderEdits::default()));

#[derive(Default)]
struct FolderEdits {
    /// Rooms whose tags sync may not have brought back yet.
    written_rooms: HashSet<OwnedRoomId>,
    /// Saves that reached only some of their rooms, by the tag they save.
    /// Their tag exists now, which must not read as another folder's.
    interrupted: HashMap<String, InterruptedSave>,
}

/// What is left of a save that reached only some of its rooms.
#[derive(Clone, Debug, PartialEq)]
struct InterruptedSave {
    previous_tag: Option<String>,
    added: BTreeSet<String>,
    removed: BTreeSet<String>,
}

impl FolderEdits {
    /// The room's tags as far as this session knows them, without asking the
    /// homeserver about rooms sync is up to date on.
    async fn known_tags(&mut self, room: &Room) -> HubResult<Map<String, Value>> {
        let stored = stored_tags(room).await?;
        if !self.written_rooms.contains(room.room_id()) {
            return Ok(stored);
        }
        let fetched = fetched_tags(room).await?;
        if fetched == stored {
            self.written_rooms.remove(room.room_id());
        }
        Ok(fetched)
    }

    /// Every joined room with its known tags.
    async fn rooms_with_tags(
        &mut self,
        client: &Client,
    ) -> HubResult<Vec<(Room, Map<String, Value>)>> {
        let mut rooms = Vec::new();
        for room in client.joined_rooms() {
            let tags = self.known_tags(&room).await?;
            rooms.push((room, tags));
        }
        Ok(rooms)
    }

    fn resumes(&self, tag: &str, previous_tag: Option<&str>) -> bool {
        self.interrupted
            .get(tag)
            .is_some_and(|save| save.previous_tag.as_deref() == previous_tag)
    }

    fn forget_interrupted(&mut self, tag: &str) {
        self.interrupted.retain(|saved_tag, save| {
            saved_tag != tag && save.previous_tag.as_deref() != Some(tag)
        });
    }
}

/// The names of the folders the room is in, sorted.
pub(in crate::client) async fn room_folders(room: &Room) -> Vec<String> {
    let Ok(Some(tags)) = room.tags().await else {
        return Vec::new();
    };
    tags.keys()
        .filter(|tag| matches!(tag, TagName::User(_)))
        .map(|tag| tag.display_name().to_owned())
        .collect()
}

/// The tag of folder [name].
fn folder_tag(name: &str) -> HubResult<String> {
    let tag = format!("{USER_TAG_PREFIX}{name}");
    if tag.len() > MAX_TAG_BYTES {
        return Err(HubError::invalid(format!(
            "Folder name is longer than {} bytes",
            MAX_TAG_BYTES - USER_TAG_PREFIX.len()
        )));
    }
    Ok(tag)
}

/// The tag of a folder this client puts on a room for the first time, which
/// needs a name to show.
fn new_folder_tag(name: &str) -> HubResult<String> {
    if name.trim().is_empty() {
        return Err(HubError::invalid("Folder name is empty"));
    }
    folder_tag(name)
}

fn folder_name(tag: &str) -> Option<&str> {
    tag.strip_prefix(USER_TAG_PREFIX)
}

/// A change to one tag of a room.
#[derive(Debug, PartialEq)]
enum TagChange {
    Put {
        tag: String,
        info: Map<String, Value>,
    },
    Remove(String),
}

/// Puts the room in the folders [added] and takes it out of [removed]; the
/// room's other folders stay, whoever put it there.
pub async fn set_room_folders(
    room_id: &str,
    added: &[String],
    removed: &[String],
) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    let edits = FOLDER_EDITS.current();
    let mut edits = edits.lock().await;
    edit_room_folders(&room, &mut edits, added, removed).await
}

async fn edit_room_folders(
    room: &Room,
    edits: &mut FolderEdits,
    added: &[String],
    removed: &[String],
) -> HubResult<()> {
    let tags = fetched_tags(room).await?;
    let mut added_tags = BTreeSet::new();
    for name in added {
        let tag = folder_tag(name)?;
        if !tags.contains_key(&tag) {
            new_folder_tag(name)?;
        }
        added_tags.insert(tag);
    }
    let removed_tags = removed
        .iter()
        .map(|name| folder_tag(name))
        .collect::<HubResult<BTreeSet<_>>>()?;
    edits.written_rooms.insert(room.room_id().to_owned());
    apply_changes(room, room_folder_changes(&tags, &added_tags, &removed_tags)).await
}

fn room_folder_changes(
    tags: &Map<String, Value>,
    added: &BTreeSet<String>,
    removed: &BTreeSet<String>,
) -> Vec<TagChange> {
    let additions = added
        .iter()
        .filter(|tag| !tags.contains_key(*tag))
        .map(|tag| TagChange::Put {
            tag: tag.clone(),
            info: Map::new(),
        });
    let removals = removed
        .iter()
        .filter(|tag| tags.contains_key(*tag))
        .map(|tag| TagChange::Remove(tag.clone()));
    additions.chain(removals).collect()
}

/// Creates folder [name] or, given [previous_name], edits that folder:
/// [added_room_ids] go in, [removed_room_ids] go out and every other room
/// stays as it is. Renaming moves the tag on all the rooms carrying it, with
/// the fields of each room's old tag, such as its place in the folder.
///
/// Fails with [`ErrorCode::FolderExists`] before writing anything when
/// another folder has the new name. When only some rooms could be changed,
/// saving the same folder again carries on, see
/// [`interrupted_room_folder_save`].
pub async fn save_room_folder(
    previous_name: Option<&str>,
    name: &str,
    added_room_ids: &[String],
    removed_room_ids: &[String],
) -> HubResult<()> {
    let client = current_client().await?;
    let edits = FOLDER_EDITS.current();
    let mut edits = edits.lock().await;
    save_folder(
        &client,
        &mut edits,
        previous_name,
        name,
        added_room_ids,
        removed_room_ids,
    )
    .await
}

async fn save_folder(
    client: &Client,
    edits: &mut FolderEdits,
    previous_name: Option<&str>,
    name: &str,
    added_room_ids: &[String],
    removed_room_ids: &[String],
) -> HubResult<()> {
    let previous_tag = previous_name.map(folder_tag).transpose()?;
    let is_new_name = previous_name != Some(name);
    let tag = if is_new_name {
        new_folder_tag(name)?
    } else {
        folder_tag(name)?
    };
    let added: BTreeSet<String> = added_room_ids.iter().cloned().collect();
    let removed: BTreeSet<String> = removed_room_ids.iter().cloned().collect();

    let rooms = if is_new_name {
        let rooms = edits.rooms_with_tags(client).await?;
        if !edits.resumes(&tag, previous_tag.as_deref())
            && name_is_taken(name, previous_name, &visible_folder_names(&rooms).await)
        {
            return Err(HubError::new(
                ErrorCode::FolderExists,
                format!("Another folder is named {name}"),
            ));
        }
        rooms_of_save(rooms, previous_tag.as_deref(), &added, &removed)
    } else {
        listed_rooms(client, added.iter().chain(&removed))
    };

    let membership = |room_id: &RoomId| {
        if removed.contains(room_id.as_str()) {
            Membership::Removed
        } else if added.contains(room_id.as_str()) {
            Membership::Added
        } else {
            Membership::Unchanged
        }
    };
    let results = stream::iter(rooms.iter().cloned())
        .map(|room| {
            let previous_tag = previous_tag.as_deref();
            let tag = tag.as_str();
            let membership = membership(room.room_id());
            async move {
                let result = move_room(&room, previous_tag, tag, membership).await;
                (room.room_id().to_owned(), result)
            }
        })
        .buffer_unordered(CONCURRENT_ROOM_EDITS)
        .collect::<Vec<_>>()
        .await;
    edits
        .written_rooms
        .extend(rooms.iter().map(|room| room.room_id().to_owned()));

    let mut failed = BTreeSet::new();
    let mut first_error = None;
    for (room_id, result) in results {
        if let Err(error) = result {
            failed.insert(room_id.to_string());
            first_error.get_or_insert(error);
        }
    }
    let reached_some_room = failed.len() < rooms.len();
    let Some(error) = first_error else {
        edits.interrupted.remove(&tag);
        return Ok(());
    };
    if is_new_name && reached_some_room {
        edits.interrupted.insert(
            tag,
            InterruptedSave {
                previous_tag,
                added: added.intersection(&failed).cloned().collect(),
                removed: removed.intersection(&failed).cloned().collect(),
            },
        );
    }
    Err(error)
}

async fn move_room(
    room: &Room,
    previous_tag: Option<&str>,
    tag: &str,
    membership: Membership,
) -> HubResult<()> {
    let tags = fetched_tags(room).await?;
    apply_changes(room, folder_changes(&tags, previous_tag, tag, membership)).await
}

/// Whether a folder other than [previous_name] goes by [name], ignoring case
/// as the UI does: folders told apart only by case look like one.
fn name_is_taken(name: &str, previous_name: Option<&str>, folders: &BTreeSet<String>) -> bool {
    let name = name.to_lowercase();
    folders
        .iter()
        .any(|folder| Some(folder.as_str()) != previous_name && folder.to_lowercase() == name)
}

/// The folders of rooms the room list shows. A folder held only by a space or
/// an old room version is one the user cannot see, so its name is not taken;
/// a save only adds to it.
async fn visible_folder_names(rooms: &[(Room, Map<String, Value>)]) -> BTreeSet<String> {
    let mut names = BTreeSet::new();
    for (room, tags) in rooms {
        let mut folders = tags.keys().filter_map(|tag| folder_name(tag)).peekable();
        if folders.peek().is_none() || room.is_space() {
            continue;
        }
        if !room_version_links(room).is_outdated_version {
            names.extend(folders.map(str::to_owned));
        }
    }
    names
}

/// The rooms a save changes: the ones the user added or removed and, for a
/// rename, every room carrying the old tag.
fn rooms_of_save(
    rooms: Vec<(Room, Map<String, Value>)>,
    previous_tag: Option<&str>,
    added: &BTreeSet<String>,
    removed: &BTreeSet<String>,
) -> Vec<Room> {
    rooms
        .into_iter()
        .filter(|(room, tags)| {
            let room_id = room.room_id().as_str();
            added.contains(room_id)
                || removed.contains(room_id)
                || previous_tag.is_some_and(|previous| tags.contains_key(previous))
        })
        .map(|(room, _)| room)
        .collect()
}

/// The joined rooms among [room_ids]. A room left while the editor was open
/// is skipped rather than failing the rooms the user can still see.
fn listed_rooms<'a>(client: &Client, room_ids: impl Iterator<Item = &'a String>) -> Vec<Room> {
    room_ids
        .filter_map(|room_id| RoomId::parse(room_id).ok())
        .filter_map(|room_id| client.get_room(&room_id))
        .filter(|room| room.state() == RoomState::Joined)
        .collect()
}

/// What a save does to a room's place in the folder.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Membership {
    Added,
    Removed,
    /// In the folder if it was; a rename still moves its tag.
    Unchanged,
}

/// The changes that apply [membership] to a room with [tags] and, when
/// [tag] is a new name for [previous_tag], move the room off the old tag.
fn folder_changes(
    tags: &Map<String, Value>,
    previous_tag: Option<&str>,
    tag: &str,
    membership: Membership,
) -> Vec<TagChange> {
    let renamed_from = previous_tag
        .filter(|previous| *previous != tag)
        .filter(|previous| tags.contains_key(*previous));
    let belongs = match membership {
        Membership::Added => true,
        Membership::Removed => false,
        Membership::Unchanged => renamed_from.is_some() || tags.contains_key(tag),
    };
    let mut changes = Vec::new();
    let has_tag = tags.contains_key(tag);
    if belongs && !has_tag {
        let info = renamed_from
            .and_then(|previous| tags.get(previous))
            .and_then(Value::as_object)
            .cloned()
            .unwrap_or_default();
        changes.push(TagChange::Put {
            tag: tag.to_owned(),
            info,
        });
    }
    if !belongs && has_tag {
        changes.push(TagChange::Remove(tag.to_owned()));
    }
    if let Some(previous) = renamed_from {
        changes.push(TagChange::Remove(previous.to_owned()));
    }
    changes
}

/// What is left of a rename of folder [previous_name] that stopped part way
/// in this session, if any; saving it finishes the rename. Sync shows the
/// rooms it reached under the new name, so the old folder's editor needs
/// this to carry on rather than call that name taken.
pub async fn interrupted_room_folder_save(
    previous_name: &str,
) -> HubResult<Option<InterruptedRoomFolderSaveData>> {
    let previous_tag = folder_tag(previous_name)?;
    let edits = FOLDER_EDITS.current();
    let edits = edits.lock().await;
    Ok(interrupted_save_of(&edits, &previous_tag))
}

fn interrupted_save_of(
    edits: &FolderEdits,
    previous_tag: &str,
) -> Option<InterruptedRoomFolderSaveData> {
    edits.interrupted.iter().find_map(|(tag, save)| {
        (save.previous_tag.as_deref() == Some(previous_tag)).then(|| {
            InterruptedRoomFolderSaveData {
                name: folder_name(tag).unwrap_or(tag).to_owned(),
                added_room_ids: save.added.iter().cloned().collect(),
                removed_room_ids: save.removed.iter().cloned().collect(),
            }
        })
    })
}

/// Takes folder [name] off every room, also the ones the room list does not
/// show: the folder would live on through them otherwise.
pub async fn delete_room_folder(name: &str) -> HubResult<()> {
    let client = current_client().await?;
    let edits = FOLDER_EDITS.current();
    let mut edits = edits.lock().await;
    delete_folder(&client, &mut edits, name).await
}

async fn delete_folder(client: &Client, edits: &mut FolderEdits, name: &str) -> HubResult<()> {
    let tag = folder_tag(name)?;
    let rooms: Vec<Room> = edits
        .rooms_with_tags(client)
        .await?
        .into_iter()
        .filter(|(_, tags)| tags.contains_key(&tag))
        .map(|(room, _)| room)
        .collect();
    let results = stream::iter(rooms.iter().cloned())
        .map(|room| {
            let tag = tag.as_str();
            async move { remove_tag(&room, tag).await }
        })
        .buffer_unordered(CONCURRENT_ROOM_EDITS)
        .collect::<Vec<_>>()
        .await;
    edits
        .written_rooms
        .extend(rooms.iter().map(|room| room.room_id().to_owned()));
    edits.forget_interrupted(&tag);
    results.into_iter().collect()
}

/// Applies the changes to one room in order, so that a new tag is in place
/// before the one it replaces goes and a failure never leaves the room in
/// neither folder.
async fn apply_changes(room: &Room, changes: Vec<TagChange>) -> HubResult<()> {
    for change in changes {
        match change {
            TagChange::Put { tag, info } => put_tag(room, &tag, info).await?,
            TagChange::Remove(tag) => remove_tag(room, &tag).await?,
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::testing::homeserver::{ROOM_ID, Route, routed_client_with_room};
    use serde_json::json;
    use std::{
        sync::{Arc, Mutex as StdMutex},
        time::Duration,
    };

    fn tags(value: Value) -> Map<String, Value> {
        match value {
            Value::Object(tags) => tags,
            _ => unreachable!("the tags are an object"),
        }
    }

    fn info(value: Value) -> Map<String, Value> {
        tags(value)
    }

    fn wanted(names: &[&str]) -> BTreeSet<String> {
        names.iter().map(|name| (*name).to_owned()).collect()
    }

    #[test]
    fn folder_names_become_user_tags() {
        assert_eq!(folder_tag("Work").ok(), Some("u.Work".to_owned()));
        assert_eq!(folder_tag(" spaced ").ok(), Some("u. spaced ".to_owned()));
    }

    #[test]
    fn folder_tags_longer_than_the_spec_allows_are_refused() {
        assert!(folder_tag(&"a".repeat(253)).is_ok());
        assert!(folder_tag(&"a".repeat(254)).is_err());
        assert!(folder_tag(&"é".repeat(127)).is_err());
    }

    #[test]
    fn a_new_folder_needs_a_name() {
        assert!(new_folder_tag("").is_err());
        assert!(new_folder_tag("  ").is_err());
        assert!(new_folder_tag("Work").is_ok());
    }

    #[test]
    fn setting_folders_changes_only_the_folders_named() {
        let current = tags(json!({
            "m.favourite": {"order": 0.5},
            "m.lowpriority": {},
            "u.Work": {"order": 0.2},
            "u.Old": {},
            "u.Elsewhere": {},
        }));

        let changes = room_folder_changes(
            &current,
            &wanted(&["u.Work", "u.Family"]),
            &wanted(&["u.Old", "u.Missing"]),
        );

        assert_eq!(
            changes,
            vec![
                TagChange::Put {
                    tag: "u.Family".to_owned(),
                    info: Map::new(),
                },
                TagChange::Remove("u.Old".to_owned()),
            ],
        );
    }

    #[test]
    fn a_new_folder_is_put_on_the_added_rooms_only() {
        let current = tags(json!({"m.favourite": {}}));

        assert_eq!(
            folder_changes(&current, None, "u.Work", Membership::Added),
            vec![TagChange::Put {
                tag: "u.Work".to_owned(),
                info: Map::new(),
            }],
        );
        assert!(folder_changes(&current, None, "u.Work", Membership::Unchanged).is_empty());
    }

    #[test]
    fn a_room_taken_out_of_a_folder_loses_its_tag() {
        let current = tags(json!({"u.Work": {"order": 0.3}}));

        assert_eq!(
            folder_changes(&current, Some("u.Work"), "u.Work", Membership::Removed),
            vec![TagChange::Remove("u.Work".to_owned())],
        );
    }

    #[test]
    fn a_member_nobody_touched_keeps_its_tag() {
        let current = tags(json!({"u.Work": {"order": 0.3}}));

        assert!(
            folder_changes(&current, Some("u.Work"), "u.Work", Membership::Unchanged).is_empty()
        );
    }

    #[test]
    fn renaming_moves_the_tag_with_its_fields() {
        let current = tags(json!({"u.Work": {"order": 0.3, "x.colour": "teal"}}));

        assert_eq!(
            folder_changes(&current, Some("u.Work"), "u.Job", Membership::Unchanged),
            vec![
                TagChange::Put {
                    tag: "u.Job".to_owned(),
                    info: info(json!({"order": 0.3, "x.colour": "teal"})),
                },
                TagChange::Remove("u.Work".to_owned()),
            ],
        );
    }

    #[test]
    fn renaming_drops_the_old_tag_of_a_room_taken_out() {
        let current = tags(json!({"u.Work": {"order": 0.3}}));

        assert_eq!(
            folder_changes(&current, Some("u.Work"), "u.Job", Membership::Removed),
            vec![TagChange::Remove("u.Work".to_owned())],
        );
    }

    #[test]
    fn renaming_again_after_an_interruption_finishes_the_room_half_way() {
        let current = tags(json!({"u.Work": {"order": 0.3}, "u.Job": {"order": 0.3}}));

        assert_eq!(
            folder_changes(&current, Some("u.Work"), "u.Job", Membership::Unchanged),
            vec![TagChange::Remove("u.Work".to_owned())],
        );
    }

    #[test]
    fn renaming_leaves_rooms_outside_the_folder_alone() {
        let current = tags(json!({"u.Family": {}}));

        assert!(
            folder_changes(&current, Some("u.Work"), "u.Job", Membership::Unchanged).is_empty()
        );
    }

    #[test]
    fn a_name_is_taken_by_another_folder_whatever_its_case() {
        let folders = wanted(&["Work", "Job"]);

        assert!(name_is_taken("job", Some("Work"), &folders));
        assert!(name_is_taken("Job", None, &folders));
        assert!(!name_is_taken("work", Some("Work"), &folders));
        assert!(!name_is_taken("Games", Some("Work"), &folders));
    }

    #[test]
    fn deleting_a_folder_forgets_the_saves_it_took_part_in() {
        let save = |previous_tag: Option<&str>| InterruptedSave {
            previous_tag: previous_tag.map(str::to_owned),
            added: BTreeSet::new(),
            removed: BTreeSet::new(),
        };
        let mut edits = FolderEdits::default();
        edits
            .interrupted
            .insert("u.Job".to_owned(), save(Some("u.Work")));
        edits.interrupted.insert("u.Games".to_owned(), save(None));
        edits
            .interrupted
            .insert("u.Fun".to_owned(), save(Some("u.Old")));

        edits.forget_interrupted("u.Work");
        edits.forget_interrupted("u.Games");

        assert_eq!(edits.interrupted.keys().collect::<Vec<_>>(), vec!["u.Fun"],);
    }

    /// A homeserver holding the tags of [`ROOM_ID`], which it changes on
    /// every write without ever telling sync, as when the echo has not
    /// arrived yet. Tags in [`FakeTags::failing`] refuse writes.
    #[derive(Clone, Default)]
    struct FakeTags {
        tags: Arc<StdMutex<Map<String, Value>>>,
        failing: Arc<StdMutex<BTreeSet<String>>>,
    }

    impl FakeTags {
        fn holding(value: Value) -> Self {
            let fake = Self::default();
            *lock(&fake.tags) = tags(value);
            fake
        }

        fn names(&self) -> Vec<String> {
            lock(&self.tags).keys().cloned().collect()
        }

        fn answer(&self, line: &str) -> Option<Route> {
            let (method, rest) = line.split_once(' ')?;
            let path = rest.split(' ').next()?;
            if !path.contains("/tags") {
                return None;
            }
            let Some((_, tag)) = path.split_once("/tags/") else {
                return Some(Route::ok(
                    json!({ "tags": Value::Object(lock(&self.tags).clone()) }),
                ));
            };
            if lock(&self.failing).contains(tag) {
                return Some(Route {
                    status: "403 Forbidden",
                    body: json!({"errcode": "M_FORBIDDEN", "error": "refused"}).to_string(),
                    delay: Duration::ZERO,
                });
            }
            match method {
                "PUT" => lock(&self.tags).insert(tag.to_owned(), json!({})),
                _ => lock(&self.tags).remove(tag),
            };
            Some(Route::ok(json!({})))
        }
    }

    fn lock<T>(mutex: &StdMutex<T>) -> std::sync::MutexGuard<'_, T> {
        mutex
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// A client whose sync stored [`synced_tags`] and whose homeserver is
    /// [`FakeTags`].
    async fn client_on(fake: &FakeTags, synced_tags: Value) -> (Client, Room) {
        let answering = fake.clone();
        let (client, _) = routed_client_with_room(
            Vec::new(),
            Vec::new(),
            vec![json!({"type": "m.tag", "content": {"tags": synced_tags}})],
            move |line| answering.answer(line),
        )
        .await;
        let room = match joined_room(&client, ROOM_ID) {
            Ok(room) => room,
            Err(error) => panic!("the room is missing: {error}"),
        };
        (client, room)
    }

    fn names(names: &[&str]) -> Vec<String> {
        names.iter().map(|name| (*name).to_owned()).collect()
    }

    #[tokio::test]
    async fn taking_a_room_out_right_after_adding_it_reaches_the_server() {
        let fake = FakeTags::default();
        let (_client, room) = client_on(&fake, json!({})).await;
        let mut edits = FolderEdits::default();

        let added = edit_room_folders(&room, &mut edits, &names(&["Work"]), &[]).await;
        assert_eq!(fake.names(), ["u.Work"]);
        let removed = edit_room_folders(&room, &mut edits, &[], &names(&["Work"])).await;

        assert_eq!(added, Ok(()));
        assert_eq!(removed, Ok(()));
        assert!(fake.names().is_empty());
    }

    #[tokio::test]
    async fn renaming_twice_before_sync_echoes_moves_the_tag_both_times() {
        let fake = FakeTags::holding(json!({"u.Work": {}}));
        let (client, _room) = client_on(&fake, json!({"u.Work": {}})).await;
        let mut edits = FolderEdits::default();

        let first = save_folder(&client, &mut edits, Some("Work"), "Job", &[], &[]).await;
        let second = save_folder(&client, &mut edits, Some("Job"), "Gig", &[], &[]).await;

        assert_eq!(first, Ok(()));
        assert_eq!(second, Ok(()));
        assert_eq!(fake.names(), ["u.Gig"]);
    }

    #[tokio::test]
    async fn a_member_edit_leaves_the_rooms_it_does_not_name_alone() {
        let fake = FakeTags::holding(json!({"u.Work": {}}));
        let (client, _room) = client_on(&fake, json!({"u.Work": {}})).await;
        let mut edits = FolderEdits::default();

        let saved = save_folder(&client, &mut edits, Some("Work"), "Work", &[], &[]).await;

        assert_eq!(saved, Ok(()));
        assert_eq!(fake.names(), ["u.Work"]);
    }

    #[tokio::test]
    async fn saving_under_the_name_of_another_folder_writes_nothing() {
        let tags = json!({"u.Work": {}, "u.Job": {}});
        let fake = FakeTags::holding(tags.clone());
        let (client, _room) = client_on(&fake, tags).await;
        let mut edits = FolderEdits::default();

        let saved = save_folder(&client, &mut edits, Some("Work"), "job", &[], &[]).await;

        assert_eq!(
            saved.map_err(|error| error.code),
            Err(ErrorCode::FolderExists)
        );
        assert_eq!(fake.names(), ["u.Job", "u.Work"]);
    }

    #[tokio::test]
    async fn a_folder_this_session_just_named_is_taken_before_sync_echoes_it() {
        let fake = FakeTags::default();
        let (client, _room) = client_on(&fake, json!({})).await;
        let mut edits = FolderEdits::default();
        let room_ids = names(&[ROOM_ID]);

        let first = save_folder(&client, &mut edits, None, "Work", &room_ids, &[]).await;
        let second = save_folder(&client, &mut edits, None, "work", &room_ids, &[]).await;

        assert_eq!(first, Ok(()));
        assert_eq!(
            second.map_err(|error| error.code),
            Err(ErrorCode::FolderExists)
        );
    }

    #[tokio::test]
    async fn a_room_left_meanwhile_does_not_fail_the_save() {
        let fake = FakeTags::default();
        let (client, _room) = client_on(&fake, json!({})).await;
        let mut edits = FolderEdits::default();
        let room_ids = names(&[ROOM_ID, "!left:localhost"]);

        let saved = save_folder(&client, &mut edits, None, "Work", &room_ids, &[]).await;

        assert_eq!(saved, Ok(()));
        assert_eq!(fake.names(), ["u.Work"]);
    }

    #[tokio::test]
    async fn a_rename_that_failed_everywhere_leaves_nothing_to_carry_on() {
        let fake = FakeTags::holding(json!({"u.Work": {}}));
        let (client, _room) = client_on(&fake, json!({"u.Work": {}})).await;
        lock(&fake.failing).insert("u.Job".to_owned());
        let mut edits = FolderEdits::default();

        let saved = save_folder(&client, &mut edits, Some("Work"), "Job", &[], &[]).await;

        assert!(saved.is_err());
        assert_eq!(interrupted_save_of(&edits, "u.Work"), None);
        assert_eq!(fake.names(), ["u.Work"]);
    }

    #[tokio::test]
    async fn saving_again_carries_on_with_an_interrupted_rename() {
        let tags = json!({"u.Work": {}, "u.Job": {}});
        let fake = FakeTags::holding(tags.clone());
        let (client, _room) = client_on(&fake, tags).await;
        let mut edits = FolderEdits::default();
        edits.interrupted.insert(
            "u.Job".to_owned(),
            InterruptedSave {
                previous_tag: Some("u.Work".to_owned()),
                added: wanted(&["!added:localhost"]),
                removed: BTreeSet::new(),
            },
        );

        assert_eq!(
            interrupted_save_of(&edits, "u.Work"),
            Some(InterruptedRoomFolderSaveData {
                name: "Job".to_owned(),
                added_room_ids: names(&["!added:localhost"]),
                removed_room_ids: Vec::new(),
            }),
        );

        let saved = save_folder(&client, &mut edits, Some("Work"), "Job", &[], &[]).await;

        assert_eq!(saved, Ok(()));
        assert_eq!(fake.names(), ["u.Job"]);
        assert_eq!(interrupted_save_of(&edits, "u.Work"), None);
    }

    #[tokio::test]
    async fn deleting_a_folder_right_after_saving_it_reaches_the_server() {
        let fake = FakeTags::default();
        let (client, _room) = client_on(&fake, json!({})).await;
        let mut edits = FolderEdits::default();

        let saved = save_folder(&client, &mut edits, None, "Work", &names(&[ROOM_ID]), &[]).await;
        let deleted = delete_folder(&client, &mut edits, "Work").await;

        assert_eq!(saved, Ok(()));
        assert_eq!(deleted, Ok(()));
        assert!(fake.names().is_empty());
    }
}
