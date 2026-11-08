//! The room's tags: its priority, the order of the favourites, and folders.
//!
//! Folders are user-defined `u.*` room tags, so that other clients which group
//! rooms by tag show the same ones. A folder exists only while some room
//! carries its tag; there is nothing else to store. They are named by the part
//! of the tag after `u.`, and names of existing folders are taken as they are,
//! since other clients may have tagged rooms with names this client would not
//! create.
//!
//! Edits say what the user changed, never the whole outcome: a room the user
//! was not offered, such as a space another client filed, stays as it is.

use super::KeyedLocks;
use super::support::{joined_room, own_user, session_of, store_failure, while_running};
use crate::accounts::Account;
use crate::rooms::{FAVOURITE_TAG, LOW_PRIORITY_TAG, TaggedRoom, Tags, USER_TAG_PREFIX};
use crate::runtime::Session;
use futures_util::{StreamExt, future::join_all, stream};
use meteor_dto::{
    ErrorCode, FavouriteOrderData, HubError, InterruptedRoomFolderSaveData, RoomPriorityData,
};
use meteor_net::NetError;
use ruma::{
    OwnedRoomId, RoomId,
    api::{
        IncomingResponse, Metadata, OutgoingBody, OutgoingRequest,
        client::tag::{create_tag, delete_tag, get_tags},
        error::{DeserializationError, IntoHttpError},
        path_builder::PathBuilder,
    },
    events::room::member::MembershipState,
};
use serde::Deserialize;
use serde_json::{Map, Value};
use std::{
    collections::{BTreeSet, HashMap},
    sync::{Mutex, MutexGuard, PoisonError},
};
use tokio::sync::OwnedMutexGuard;

/// The spec limits tag names to 255 bytes.
const MAX_TAG_BYTES: usize = 255;

/// How many rooms one folder edit changes at a time.
const CONCURRENT_ROOM_EDITS: usize = 8;

/// What keeps tag edits apart: those of folders, of a room's priority and of
/// the order of favourites. A write can go on for as long as the server
/// fails, so nothing here is shared by all edits while one is on the network:
/// a room in trouble only holds back the edits that need that room, or that
/// folder, and an edit given up on lets go of both.
#[derive(Default)]
pub struct FolderEdits {
    /// A save holds its names from checking them to its last write, by their
    /// lower case as names told apart only by case look like one folder.
    folders: KeyedLocks<String>,
    /// Held from reading a room's tags to writing what follows from them.
    rooms: KeyedLocks<OwnedRoomId>,
    /// Never held across an `await`.
    interrupted: Mutex<InterruptedSaves>,
}

impl FolderEdits {
    /// In the order of the names, so that two renames between the same
    /// folders can't wait for each other.
    async fn hold_folders(&self, names: &[Option<&str>]) -> Vec<OwnedMutexGuard<()>> {
        let names: BTreeSet<String> = names
            .iter()
            .flatten()
            .map(|name| name.to_lowercase())
            .collect();
        let mut held = Vec::with_capacity(names.len());
        for name in names {
            held.push(self.folders.of(&name).lock_owned().await);
        }
        held
    }

    async fn hold_room(&self, room_id: &RoomId) -> OwnedMutexGuard<()> {
        self.rooms.of(room_id).lock_owned().await
    }

    fn interrupted(&self) -> MutexGuard<'_, InterruptedSaves> {
        self.interrupted
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
    }
}

/// Saves that reached only some of their rooms, by the tag they save. Their
/// tag exists now, which must not read as another folder's.
#[derive(Default)]
struct InterruptedSaves(HashMap<String, InterruptedSave>);

/// What is left of a save that reached only some of its rooms.
#[derive(Clone, Debug, PartialEq)]
struct InterruptedSave {
    previous_tag: Option<String>,
    added: BTreeSet<String>,
    removed: BTreeSet<String>,
}

impl InterruptedSaves {
    fn resumes(&self, tag: &str, previous_tag: Option<&str>) -> bool {
        self.0
            .get(tag)
            .is_some_and(|save| save.previous_tag.as_deref() == previous_tag)
    }

    fn forget(&mut self, tag: &str) {
        self.0.retain(|saved_tag, save| {
            saved_tag != tag && save.previous_tag.as_deref() != Some(tag)
        });
    }

    fn of_previous(&self, previous_tag: &str) -> Option<InterruptedRoomFolderSaveData> {
        self.0.iter().find_map(|(tag, save)| {
            (save.previous_tag.as_deref() == Some(previous_tag)).then(|| {
                InterruptedRoomFolderSaveData {
                    name: folder_name(tag).unwrap_or(tag).to_owned(),
                    added_room_ids: save.added.iter().cloned().collect(),
                    removed_room_ids: save.removed.iter().cloned().collect(),
                }
            })
        })
    }
}

/// Every tag of the room by name as the homeserver holds it right now: another
/// device may have moved on from what sync brought so far.
async fn fetched_tags(session: &Session, room_id: &RoomId) -> Result<Tags, HubError> {
    let request = RawTagsRead(get_tags::v3::Request::new(
        own_user(session)?,
        room_id.to_owned(),
    ));
    let response = session.send_while_wanted(request).await;
    Ok(response
        .map_err(|error| error.to_hub("Failed to read room tags"))?
        .tags)
}

/// Puts tag `name` on the room with exactly the fields of `tag`.
async fn put_tag(
    session: &Session,
    room_id: &RoomId,
    name: &str,
    tag: Map<String, Value>,
) -> Result<(), HubError> {
    let write = session
        .rooms
        .tag_write_leaves(room_id, name.to_owned(), Some(tag.clone()));
    let request = RawTagWrite {
        request: create_tag::v3::Request::new(
            own_user(session)?,
            room_id.to_owned(),
            name.to_owned(),
            Default::default(),
        ),
        tag,
    };
    tag_written(
        session.send_while_wanted(request).await.map(|_| ()),
        "Failed to update room tag",
    )?;
    session.rooms.accept_tag(write).await.map_err(store_failure)
}

async fn remove_tag(session: &Session, room_id: &RoomId, name: &str) -> Result<(), HubError> {
    let write = session
        .rooms
        .tag_write_leaves(room_id, name.to_owned(), None);
    let request =
        delete_tag::v3::Request::new(own_user(session)?, room_id.to_owned(), name.to_owned());
    tag_written(
        session.send_while_wanted(request).await.map(|_| ()),
        "Failed to remove room tag",
    )?;
    session.rooms.accept_tag(write).await.map_err(store_failure)
}

fn tag_written(sent: Result<(), NetError>, failure: &str) -> Result<(), HubError> {
    sent.map_err(|error| error.to_hub(failure))
}

/// Makes the room a favourite, one of low priority or neither, which are
/// its `m.favourite` and `m.lowpriority` tags. A room has at most one of
/// them: the tag it gets goes on before the other comes off, so a write that
/// stops half way leaves both, which reads as a favourite, and writing the
/// priority again settles it. A tag on the room already keeps its fields,
/// such as a favourite's place among them.
///
/// It goes by the tags the server holds rather than by what sync brought so
/// far, since another device may have tagged the room meanwhile, and holds
/// the room until its last write, so that a reorder of favourites can't put
/// back a favourite tag this took off.
pub async fn set_room_priority(
    account: &Account,
    room_id: &str,
    priority: RoomPriorityData,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    while_running(account, async {
        let _room = session.folders.hold_room(&room_id).await;
        write_priority(&session, &room_id, priority).await
    })
    .await?
}

async fn write_priority(
    session: &Session,
    room_id: &RoomId,
    priority: RoomPriorityData,
) -> Result<(), HubError> {
    let tags = fetched_tags(session, room_id).await?;
    let (put, removed): (Option<&str>, &[&str]) = match priority {
        RoomPriorityData::Favourite => (Some(FAVOURITE_TAG), &[LOW_PRIORITY_TAG]),
        RoomPriorityData::LowPriority => (Some(LOW_PRIORITY_TAG), &[FAVOURITE_TAG]),
        RoomPriorityData::Normal => (None, &[FAVOURITE_TAG, LOW_PRIORITY_TAG]),
    };
    if let Some(name) = put {
        let tag = tag_fields(&tags, name).unwrap_or_default();
        put_tag(session, room_id, name, tag).await?;
    }
    for name in removed {
        if tags.contains_key(*name) {
            remove_tag(session, room_id, name).await?;
        }
    }
    Ok(())
}

fn tag_fields(tags: &Tags, name: &str) -> Option<Map<String, Value>> {
    tags.get(name).and_then(Value::as_object).cloned()
}

/// The spec restricts tag orders to numbers between 0 and 1.
fn validate_order(order: f64) -> Result<(), HubError> {
    if (0.0..=1.0).contains(&order) {
        Ok(())
    } else {
        Err(HubError::invalid(format!(
            "Favourite order {order} is outside 0..=1"
        )))
    }
}

/// Writes the new order into the favourite tag of every listed room, all
/// rooms at once. Every write is waited for, so none of them can still reach
/// the server after this returns, and the first failure is returned; sync
/// brings the other rooms to whatever the server kept.
pub async fn set_room_favourite_orders(
    account: &Account,
    orders: &[FavouriteOrderData],
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let mut rooms = Vec::with_capacity(orders.len());
    for entry in orders {
        validate_order(entry.order)?;
        rooms.push((joined_room(&session, &entry.room_id).await?, entry.order));
    }
    let session = &session;
    let writes = rooms
        .into_iter()
        .map(
            |(room_id, order)| async move { write_favourite_order(session, &room_id, order).await },
        )
        .collect::<Vec<_>>();
    while_running(account, join_all(writes))
        .await?
        .into_iter()
        .collect()
}

/// Changes only the `order` of the room's favourite tag: the tag's other
/// fields and the room's other tags stay as they are. A room that is no
/// favourite on the server any more, also by a change sync has not brought
/// yet, is left alone rather than made one again; holding the room keeps a
/// priority change from taking the tag off between the read and the write.
async fn write_favourite_order(
    session: &Session,
    room_id: &RoomId,
    order: f64,
) -> Result<(), HubError> {
    let _room = session.folders.hold_room(room_id).await;
    let tags = fetched_tags(session, room_id).await?;
    let Some(mut tag) = tag_fields(&tags, FAVOURITE_TAG) else {
        return Ok(());
    };
    tag.insert("order".to_owned(), Value::from(order));
    put_tag(session, room_id, FAVOURITE_TAG, tag).await
}

fn folder_tag(name: &str) -> Result<String, HubError> {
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
fn new_folder_tag(name: &str) -> Result<String, HubError> {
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

/// Puts the room in the folders `added` and takes it out of `removed`; the
/// room's other folders stay, whoever put it there.
pub async fn set_room_folders(
    account: &Account,
    room_id: &str,
    added: &[String],
    removed: &[String],
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    while_running(account, async {
        let _room = session.folders.hold_room(&room_id).await;
        edit_room_folders(&session, &room_id, added, removed).await
    })
    .await?
}

async fn edit_room_folders(
    session: &Session,
    room_id: &RoomId,
    added: &[String],
    removed: &[String],
) -> Result<(), HubError> {
    let tags = fetched_tags(session, room_id).await?;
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
        .collect::<Result<BTreeSet<_>, _>>()?;
    let changes = room_folder_changes(&tags, &added_tags, &removed_tags);
    apply_changes(session, room_id, changes).await
}

fn room_folder_changes(
    tags: &Tags,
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

/// A folder as the user saved it: `added` rooms go in, `removed` rooms go out
/// and every other room stays as it is.
#[derive(Clone, Debug)]
pub struct FolderSave<'a> {
    pub previous_name: Option<&'a str>,
    pub name: &'a str,
    pub added_room_ids: &'a [String],
    pub removed_room_ids: &'a [String],
}

/// Creates a folder or, given a previous name, edits that folder. Renaming
/// moves the tag on all the rooms carrying it, with the fields of each room's
/// old tag, such as its place in the folder.
///
/// Fails with [`ErrorCode::FolderExists`] before writing anything when
/// another folder has the new name. When only some rooms could be changed,
/// saving the same folder again carries on, see
/// [`interrupted_room_folder_save`].
pub async fn save_room_folder(account: &Account, save: FolderSave<'_>) -> Result<(), HubError> {
    let session = session_of(account)?;
    while_running(account, async {
        let names = [save.previous_name, Some(save.name)];
        let _folders = session.folders.hold_folders(&names).await;
        save_folder(&session, save).await
    })
    .await?
}

/// What a save has not reached yet. Given up on or failed part way, whichever
/// way it ends, this leaves the record that lets saving again carry on.
struct SaveUnderWay<'a> {
    edits: &'a FolderEdits,
    tag: String,
    previous_tag: Option<String>,
    is_new_name: bool,
    added: BTreeSet<String>,
    removed: BTreeSet<String>,
    reached_some_room: bool,
    is_complete: bool,
}

impl SaveUnderWay<'_> {
    fn reached(&mut self, room_id: &RoomId) {
        self.added.remove(room_id.as_str());
        self.removed.remove(room_id.as_str());
        self.reached_some_room = true;
    }

    fn complete(mut self) {
        self.is_complete = true;
        self.edits.interrupted().0.remove(&self.tag);
    }
}

impl Drop for SaveUnderWay<'_> {
    fn drop(&mut self) {
        if !self.is_complete && self.is_new_name && self.reached_some_room {
            let save = InterruptedSave {
                previous_tag: self.previous_tag.take(),
                added: std::mem::take(&mut self.added),
                removed: std::mem::take(&mut self.removed),
            };
            let tag = std::mem::take(&mut self.tag);
            self.edits.interrupted().0.insert(tag, save);
        }
    }
}

async fn save_folder(session: &Session, save: FolderSave<'_>) -> Result<(), HubError> {
    let previous_tag = save.previous_name.map(folder_tag).transpose()?;
    let is_new_name = save.previous_name != Some(save.name);
    let tag = if is_new_name {
        new_folder_tag(save.name)?
    } else {
        folder_tag(save.name)?
    };
    let added: BTreeSet<String> = save.added_room_ids.iter().cloned().collect();
    let removed: BTreeSet<String> = save.removed_room_ids.iter().cloned().collect();

    let rooms = if is_new_name {
        let rooms = session
            .rooms
            .joined_rooms_with_tags()
            .await
            .map_err(store_failure)?;
        let resumes = session
            .folders
            .interrupted()
            .resumes(&tag, previous_tag.as_deref());
        if !resumes && name_is_taken(save.name, save.previous_name, &visible_folder_names(&rooms)) {
            return Err(HubError::new(
                ErrorCode::FolderExists,
                format!("Another folder is named {}", save.name),
            ));
        }
        rooms_of_save(rooms, previous_tag.as_deref(), &added, &removed)
    } else {
        listed_rooms(session, added.iter().chain(&removed)).await?
    };

    let mut under_way = SaveUnderWay {
        edits: &session.folders,
        tag: tag.clone(),
        previous_tag: previous_tag.clone(),
        is_new_name,
        added: added.clone(),
        removed: removed.clone(),
        reached_some_room: false,
        is_complete: false,
    };
    let mut moves = stream::iter(rooms)
        .map(|room_id| {
            let previous_tag = previous_tag.as_deref();
            let tag = tag.as_str();
            let membership = membership_in_save(&room_id, &added, &removed);
            async move {
                let moved = move_room(session, &room_id, previous_tag, tag, membership).await;
                (room_id, moved)
            }
        })
        .buffer_unordered(CONCURRENT_ROOM_EDITS);

    let mut first_error = None;
    while let Some((room_id, moved)) = moves.next().await {
        match moved {
            Ok(()) => under_way.reached(&room_id),
            Err(error) => {
                first_error.get_or_insert(error);
            }
        }
    }
    match first_error {
        Some(error) => Err(error),
        None => {
            under_way.complete();
            Ok(())
        }
    }
}

fn membership_in_save(
    room_id: &RoomId,
    added: &BTreeSet<String>,
    removed: &BTreeSet<String>,
) -> Membership {
    if removed.contains(room_id.as_str()) {
        Membership::Removed
    } else if added.contains(room_id.as_str()) {
        Membership::Added
    } else {
        Membership::Unchanged
    }
}

async fn move_room(
    session: &Session,
    room_id: &RoomId,
    previous_tag: Option<&str>,
    tag: &str,
    membership: Membership,
) -> Result<(), HubError> {
    let _room = session.folders.hold_room(room_id).await;
    let tags = fetched_tags(session, room_id).await?;
    let changes = folder_changes(&tags, previous_tag, tag, membership);
    apply_changes(session, room_id, changes).await
}

/// Whether a folder other than `previous_name` goes by `name`, ignoring case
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
fn visible_folder_names(rooms: &[TaggedRoom]) -> BTreeSet<String> {
    rooms
        .iter()
        .filter(|room| room.is_listed)
        .flat_map(|room| room.tags.keys().filter_map(|tag| folder_name(tag)))
        .map(str::to_owned)
        .collect()
}

/// The rooms a save changes: the ones the user added or removed and, for a
/// rename, every room carrying the old tag.
fn rooms_of_save(
    rooms: Vec<TaggedRoom>,
    previous_tag: Option<&str>,
    added: &BTreeSet<String>,
    removed: &BTreeSet<String>,
) -> Vec<OwnedRoomId> {
    rooms
        .into_iter()
        .filter(|room| {
            let room_id = room.room_id.as_str();
            added.contains(room_id)
                || removed.contains(room_id)
                || previous_tag.is_some_and(|previous| room.tags.contains_key(previous))
        })
        .map(|room| room.room_id)
        .collect()
}

/// The joined rooms among `room_ids`. A room left while the editor was open
/// is skipped rather than failing the rooms the user can still see.
async fn listed_rooms<'a>(
    session: &Session,
    room_ids: impl Iterator<Item = &'a String>,
) -> Result<Vec<OwnedRoomId>, HubError> {
    let room_ids = room_ids
        .filter_map(|room_id| RoomId::parse(room_id).ok())
        .collect();
    let memberships = session
        .rooms
        .memberships(room_ids)
        .await
        .map_err(store_failure)?;
    Ok(memberships
        .into_iter()
        .filter(|(_, membership)| *membership == MembershipState::Join)
        .map(|(room_id, _)| room_id)
        .collect())
}

/// What a save does to a room's place in the folder.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Membership {
    Added,
    Removed,
    /// In the folder if it was; a rename still moves its tag.
    Unchanged,
}

/// The changes that apply `membership` to a room with `tags` and, when `tag`
/// is a new name for `previous_tag`, move the room off the old tag.
fn folder_changes(
    tags: &Tags,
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
            .and_then(|previous| tag_fields(tags, previous))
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

/// What is left of a rename of folder `previous_name` that stopped part way
/// in this session, if any; saving it finishes the rename. The rooms it
/// reached show under the new name, so the old folder's editor needs this to
/// carry on rather than call that name taken.
pub async fn interrupted_room_folder_save(
    account: &Account,
    previous_name: &str,
) -> Result<Option<InterruptedRoomFolderSaveData>, HubError> {
    let previous_tag = folder_tag(previous_name)?;
    let session = session_of(account)?;
    Ok(session.folders.interrupted().of_previous(&previous_tag))
}

/// Takes folder `name` off every room, also the ones the room list does not
/// show: the folder would live on through them otherwise.
pub async fn delete_room_folder(account: &Account, name: &str) -> Result<(), HubError> {
    let tag = folder_tag(name)?;
    let session = session_of(account)?;
    while_running(account, async {
        let _folder = session.folders.hold_folders(&[Some(name)]).await;
        let rooms = session
            .rooms
            .joined_rooms_with_tags()
            .await
            .map_err(store_failure)?;
        let carrying = rooms
            .into_iter()
            .filter(|room| room.tags.contains_key(&tag))
            .map(|room| room.room_id);
        let (session, tag) = (&session, tag.as_str());
        let results = stream::iter(carrying)
            .map(|room_id| async move {
                let _room = session.folders.hold_room(&room_id).await;
                remove_tag(session, &room_id, tag).await
            })
            .buffer_unordered(CONCURRENT_ROOM_EDITS)
            .collect::<Vec<_>>()
            .await;
        session.folders.interrupted().forget(tag);
        results.into_iter().collect()
    })
    .await?
}

/// Applies the changes to one room in order, so that a new tag is in place
/// before the one it replaces goes and a failure never leaves the room in
/// neither folder.
async fn apply_changes(
    session: &Session,
    room_id: &RoomId,
    changes: Vec<TagChange>,
) -> Result<(), HubError> {
    for change in changes {
        match change {
            TagChange::Put { tag, info } => put_tag(session, room_id, &tag, info).await?,
            TagChange::Remove(tag) => remove_tag(session, room_id, &tag).await?,
        }
    }
    Ok(())
}

/// Puts a tag with exactly the given fields, which the typed tag info cannot
/// carry.
#[derive(Clone, Debug)]
struct RawTagWrite {
    request: create_tag::v3::Request,
    tag: Map<String, Value>,
}

struct TagBody(Map<String, Value>);

impl OutgoingBody for TagBody {
    type Error = serde_json::Error;

    fn content_type(&self) -> Option<http::HeaderValue> {
        Some(http::HeaderValue::from_static("application/json"))
    }

    fn try_into_buf<T: Default + bytes::BufMut + AsRef<[u8]>>(self) -> Result<T, Self::Error> {
        Ok(ruma::serde::slice_to_buf(&serde_json::to_vec(&self.0)?))
    }
}

impl Metadata for RawTagWrite {
    const METHOD: http::Method = create_tag::v3::Request::METHOD;
    const RATE_LIMITED: bool = create_tag::v3::Request::RATE_LIMITED;
    type Authentication = <create_tag::v3::Request as Metadata>::Authentication;
    type PathBuilder = <create_tag::v3::Request as Metadata>::PathBuilder;
    const PATH_BUILDER: Self::PathBuilder = create_tag::v3::Request::PATH_BUILDER;
}

impl OutgoingRequest for RawTagWrite {
    type Body = TagBody;
    type EndpointError = <create_tag::v3::Request as OutgoingRequest>::EndpointError;
    type IncomingResponse = create_tag::v3::Response;

    fn try_into_http_request_inner(
        self,
        base_url: &str,
        path_builder_input: <Self::PathBuilder as PathBuilder>::Input<'_>,
    ) -> Result<http::Request<TagBody>, IntoHttpError> {
        let (parts, _) = self
            .request
            .try_into_http_request_inner(base_url, path_builder_input)?
            .into_parts();
        Ok(http::Request::from_parts(parts, TagBody(self.tag)))
    }
}

/// Reads the tags with all their fields, which the typed response drops.
#[derive(Clone, Debug)]
struct RawTagsRead(get_tags::v3::Request);

impl Metadata for RawTagsRead {
    const METHOD: http::Method = get_tags::v3::Request::METHOD;
    const RATE_LIMITED: bool = get_tags::v3::Request::RATE_LIMITED;
    type Authentication = <get_tags::v3::Request as Metadata>::Authentication;
    type PathBuilder = <get_tags::v3::Request as Metadata>::PathBuilder;
    const PATH_BUILDER: Self::PathBuilder = get_tags::v3::Request::PATH_BUILDER;
}

impl OutgoingRequest for RawTagsRead {
    type Body = <get_tags::v3::Request as OutgoingRequest>::Body;
    type EndpointError = <get_tags::v3::Request as OutgoingRequest>::EndpointError;
    type IncomingResponse = RawTagsResponse;

    fn try_into_http_request_inner(
        self,
        base_url: &str,
        path_builder_input: <Self::PathBuilder as PathBuilder>::Input<'_>,
    ) -> Result<http::Request<Self::Body>, IntoHttpError> {
        self.0
            .try_into_http_request_inner(base_url, path_builder_input)
    }
}

#[derive(Deserialize)]
struct RawTagsResponse {
    #[serde(default)]
    tags: Tags,
}

impl IncomingResponse for RawTagsResponse {
    type EndpointError = <get_tags::v3::Request as OutgoingRequest>::EndpointError;

    fn try_from_http_response_inner(
        response: http::Response<&[u8]>,
    ) -> Result<Self, DeserializationError> {
        Ok(serde_json::from_slice(response.body())?)
    }
}

#[cfg(test)]
#[path = "rooms_tags_tests.rs"]
mod tests;
