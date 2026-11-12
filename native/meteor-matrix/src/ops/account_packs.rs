//! MSC2545 image packs: custom stickers and emoticons.
//!
//! Packs are read as raw JSON rather than through ruma's unstable types so
//! that unknown fields written by other clients survive our edits.

use super::{
    account_data::{ask, fetched_account_data, save_account_data, stored_account_data},
    account_pack_requests::{Fetched, PackState, Sent, Wanted, WantedPacks},
    support::{session_of, store_failure},
};
use crate::accounts::{Account, AccountEvent};
use crate::rooms::{ApplyOutcome, PackRevisions, ROOM_EMOTES};
use crate::runtime::Session;
use meteor_dto::{HubError, ImagePackData, ImagePackImageData, ImagePackSource};
use meteor_store::{StateRow, Store, StoreError};
use meteor_sync::SyncBatch;
use ruma::{
    EventId, OwnedRoomId, RoomId, UInt,
    api::client::{media::create_content, sync::sync_events::v5 as sliding_sync},
    events::{AnySyncStateEvent, StateEventType, room::MediaSource},
    serde::Raw,
};
use serde_json::{Map, Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::Arc,
    time::Duration,
};

pub(super) const USER_EMOTES: &str = "im.ponies.user_emotes";
pub(super) const EMOTE_ROOMS: &str = "im.ponies.emote_rooms";
const USER_PACK_ID: &str = "user";
/// Servers allow a connection ID of up to 16 characters.
const PACK_CONNECTION_ID: &str = "meteor-packs";
const USAGE_STICKER: &str = "sticker";
const USAGE_EMOTICON: &str = "emoticon";
/// On a pack image that is a readable copy of encrypted media: the address
/// of that media, which is how the same picture is known when it is added
/// again. It gives nothing away, as the key is not with it.
const COPY_OF: &str = "cc.lxy.meteor.copy_of";

pub async fn image_packs(
    account: &Account,
    room_id: Option<&str>,
) -> Result<Vec<ImagePackData>, HubError> {
    let session = session_of(account)?;
    let user_pack = stored_account_data(&session, USER_EMOTES).await;
    let emote_rooms = stored_account_data(&session, EMOTE_ROOMS).await;
    collect_image_packs(account, &session, room_id, &user_pack, &emote_rooms).await
}

/// Sync took in what changed the room packs, so open pickers and completion
/// reload. A gap in the timeline may have skipped such a change, which matters
/// only for a room whose packs were fetched.
pub(super) fn publish_room_pack_changes(
    account: &Account,
    session: &Session,
    batch: &SyncBatch,
    outcome: &ApplyOutcome,
) {
    let connection = &session.account.packs;
    let gaps = batch.rooms.iter().filter_map(|(room_id, update)| {
        let limited = update.room.as_ref().is_some_and(|room| room.limited);
        (limited && connection.has_answered_for(room_id)).then_some(room_id)
    });
    let mut changed: BTreeSet<&OwnedRoomId> = gaps.collect();
    changed.extend(&outcome.changed_packs);
    if changed.is_empty() {
        return;
    }
    connection.note_rooms_changed(outcome.changed_packs.iter());
    for room_id in changed {
        account.emit(AccountEvent::ImagePacksChanged(Some(room_id.to_string())));
    }
}

/// The packs offered in every room may have changed.
pub(super) fn publish_all_packs_changed(account: &Account, session: &Session) {
    session.account.packs.note_change();
    account.emit(AccountEvent::ImagePacksChanged(None));
}

/// Adds the picture of a message, which `image` describes and `source` is.
/// A pack names its images by address alone, so a picture that came
/// encrypted goes in as a readable copy of it, and one that came readable as
/// it is. A picture the pack has already stays there once.
pub async fn add_message_image_to_user_pack(
    account: &Account,
    source: MediaSource,
    mut image: ImagePackImageData,
    room_id: Option<&str>,
) -> Result<Vec<ImagePackData>, HubError> {
    let session = session_of(account)?;
    pack_shortcode(&image)?;
    let file = match source {
        MediaSource::Plain(url) => {
            if !url.is_valid() {
                return Err(HubError::invalid("Invalid image URL"));
            }
            image.url = url.to_string();
            return edit_user_pack(account, room_id, |pack| insert_image(pack, &image, None)).await;
        }
        MediaSource::Encrypted(file) => *file,
    };
    let original = file.url.to_string();
    // One flow from reading the pack to saving it: a picture added twice at
    // once, or again before sync brought the first, is then found in the
    // pack before a second copy goes to the server with nothing pointing at
    // it, and so is one another device added.
    let _edit = session.account.edits.lock().await;
    let mut user_pack = fetched_account_data(account, &session, USER_EMOTES).await?;
    if !is_in_pack(&user_pack, &original) {
        let copy = session.media.pack_copy(file).await?;
        (image.width, image.height) = (Some(copy.dimensions.0), Some(copy.dimensions.1));
        image.mime_type = Some(copy.mime_type);
        image.size = Some(copy.bytes.len() as u64);
        let mut request = create_content::v3::Request::new(copy.bytes);
        request.content_type = image.mime_type.clone();
        let response = ask(account, &session, request, "Failed to upload image").await?;
        image.url = response.content_uri.to_string();
        if insert_image(&mut user_pack, &image, Some(&original))? == PackEdit::Changed {
            save_account_data(account, &session, USER_EMOTES, &user_pack).await?;
        }
    }
    let emote_rooms = stored_account_data(&session, EMOTE_ROOMS).await;
    collect_image_packs(account, &session, room_id, &user_pack, &emote_rooms).await
}

/// Everything that can refuse the image is checked before it is uploaded,
/// so a refused one leaves no orphaned media on the homeserver.
pub async fn upload_image_to_user_pack(
    account: &Account,
    mut image: ImagePackImageData,
    bytes: Vec<u8>,
    room_id: Option<&str>,
) -> Result<Vec<ImagePackData>, HubError> {
    let session = session_of(account)?;
    if bytes.is_empty() {
        return Err(HubError::invalid("Cannot upload an empty image"));
    }
    pack_shortcode(&image)?;
    let mime_type = image
        .mime_type
        .as_deref()
        .and_then(|mime_type| mime_type.parse().ok())
        .unwrap_or(mime::IMAGE_PNG);
    image.mime_type = Some(mime_type.to_string());
    image.size = Some(bytes.len() as u64);
    let mut request = create_content::v3::Request::new(bytes);
    request.content_type = Some(mime_type.to_string());
    let response = ask(account, &session, request, "Failed to upload image").await?;
    image.url = response.content_uri.to_string();
    edit_user_pack(account, room_id, |pack| insert_image(pack, &image, None)).await
}

pub async fn remove_image_from_user_pack(
    account: &Account,
    shortcode: &str,
    room_id: Option<&str>,
) -> Result<Vec<ImagePackData>, HubError> {
    edit_user_pack(account, room_id, |pack| {
        remove_image(pack, shortcode);
        Ok(PackEdit::Changed)
    })
    .await
}

pub async fn set_image_pack_enabled_globally(
    account: &Account,
    pack_room_id: &str,
    state_key: &str,
    enabled: bool,
    room_id: Option<&str>,
) -> Result<Vec<ImagePackData>, HubError> {
    parse_room_id(pack_room_id)?;
    let session = session_of(account)?;
    let _edit = session.account.edits.lock().await;
    let mut emote_rooms = fetched_account_data(account, &session, EMOTE_ROOMS).await?;
    set_room_pack_enabled(&mut emote_rooms, pack_room_id, state_key, enabled);
    save_account_data(account, &session, EMOTE_ROOMS, &emote_rooms).await?;
    let user_pack = stored_account_data(&session, USER_EMOTES).await;
    collect_image_packs(account, &session, room_id, &user_pack, &emote_rooms).await
}

/// Whether an edit left the pack another one, which is then saved.
#[derive(Debug, PartialEq, Eq)]
enum PackEdit {
    Changed,
    Unchanged,
}

async fn edit_user_pack(
    account: &Account,
    room_id: Option<&str>,
    edit: impl FnOnce(&mut Value) -> Result<PackEdit, HubError>,
) -> Result<Vec<ImagePackData>, HubError> {
    let session = session_of(account)?;
    let _edit = session.account.edits.lock().await;
    let mut user_pack = fetched_account_data(account, &session, USER_EMOTES).await?;
    if edit(&mut user_pack)? == PackEdit::Changed {
        save_account_data(account, &session, USER_EMOTES, &user_pack).await?;
    }
    let emote_rooms = stored_account_data(&session, EMOTE_ROOMS).await;
    collect_image_packs(account, &session, room_id, &user_pack, &emote_rooms).await
}

fn parse_room_id(room_id: &str) -> Result<OwnedRoomId, HubError> {
    RoomId::parse(room_id).map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))
}

/// A room the store knows, with the name it goes by.
struct PackRoom {
    room_id: OwnedRoomId,
    name: String,
}

async fn pack_room(session: &Session, room_id: &RoomId) -> Result<Option<PackRoom>, HubError> {
    let room_id = room_id.to_owned();
    let row = session.store.read({
        let room_id = room_id.clone();
        move |tx| tx.room(&room_id)
    });
    Ok(row.await.map_err(store_failure)?.map(|row| PackRoom {
        name: row.name.unwrap_or_else(|| room_id.to_string()),
        room_id,
    }))
}

async fn collect_image_packs(
    account: &Account,
    session: &Session,
    room_id: Option<&str>,
    user_pack: &Value,
    emote_rooms: &Value,
) -> Result<Vec<ImagePackData>, HubError> {
    let enabled_rooms = enabled_room_packs(emote_rooms);
    let mut packs = vec![parse_pack(
        user_pack,
        PackOrigin {
            id: USER_PACK_ID.to_string(),
            source: ImagePackSource::User,
            room_id: None,
            state_key: None,
            fallback_name: "My stickers".to_string(),
            is_enabled_globally: false,
        },
    )];

    let current_room = match room_id {
        Some(room_id) => {
            let parsed = parse_room_id(room_id)?;
            let room = pack_room(session, &parsed).await?;
            Some(room.ok_or_else(|| HubError::not_found(format!("Room {room_id} is not known")))?)
        }
        None => None,
    };
    let mut wanted: BTreeMap<OwnedRoomId, WantedPacks> = BTreeMap::new();
    if let Some(room) = &current_room {
        wanted.insert(room.room_id.clone(), WantedPacks::All);
    }
    let mut global_rooms: Vec<(PackRoom, String)> = Vec::new();
    for (pack_room_id, state_key) in &enabled_rooms {
        let Ok(pack_room_id) = RoomId::parse(pack_room_id) else {
            continue;
        };
        let is_current_room = current_room
            .as_ref()
            .is_some_and(|current| current.room_id == pack_room_id);
        if is_current_room {
            continue;
        }
        if let Some(room) = pack_room(session, &pack_room_id).await? {
            global_rooms.push((room, state_key.clone()));
        }
    }
    for (room, state_key) in &global_rooms {
        if let WantedPacks::Keys(state_keys) = wanted
            .entry(room.room_id.clone())
            .or_insert_with(|| WantedPacks::Keys(BTreeSet::new()))
        {
            state_keys.insert(state_key.clone());
        }
    }
    let mut room_packs = room_pack_contents(account, session, &wanted).await?;

    if let Some(room) = &current_room {
        for (state_key, content) in room_packs.remove(&room.room_id).unwrap_or_default() {
            let is_enabled_globally = enabled_rooms
                .iter()
                .any(|(id, key)| id == room.room_id.as_str() && *key == state_key);
            packs.push(parse_pack(
                &content,
                room_pack_origin(room, state_key, ImagePackSource::Room, is_enabled_globally),
            ));
        }
    }
    for (room, state_key) in global_rooms {
        let Some(content) = room_packs
            .get_mut(&room.room_id)
            .and_then(|contents| contents.remove(&state_key))
        else {
            continue;
        };
        packs.push(parse_pack(
            &content,
            room_pack_origin(&room, state_key, ImagePackSource::Global, true),
        ));
    }

    packs.retain(|pack| pack.source == ImagePackSource::User || !pack.images.is_empty());
    Ok(packs)
}

/// The pack contents of each wanted room, by state key.
///
/// Room list and subscription requests leave packs out: a room's
/// `required_state` only arrives in full in the first response of a
/// connection on some servers, and packs are rarely needed. A sliding sync
/// request on a connection of its own, which never waits and asks for no
/// timeline, returns exactly the pack state, however large the rest of the
/// room's state; a room's whole `/state` would also list every member. While
/// the server cannot be reached, its last answer stands in, and for rooms it
/// did not answer for since the app started, what an earlier answer stored.
async fn room_pack_contents(
    account: &Account,
    session: &Session,
    wanted: &Wanted,
) -> Result<BTreeMap<OwnedRoomId, BTreeMap<String, Value>>, HubError> {
    if wanted.is_empty() {
        return Ok(BTreeMap::new());
    }
    let net = session.net.clone();
    let store = session.store.clone();
    let revisions = session.rooms.pack_revisions().clone();
    let answer = session
        .account
        .packs
        .packs(account.tasks(), wanted.clone(), move |wanted| async move {
            // A retry would hold the connection that newer requests wait
            // for, while the next change or picker asks again anyway.
            let asked_at = revisions_of(&revisions, &wanted);
            let response = net.send(room_packs_request(&wanted)).await?;
            let fetched = fetched_packs(&response);
            let kept = keep_packs(&store, &revisions, &wanted, asked_at, response).await;
            let overtaken = kept.unwrap_or_else(|error| {
                eprintln!("meteor: storing room packs failed: {error}");
                BTreeSet::new()
            });
            Ok(Sent { fetched, overtaken })
        })
        .await;
    for room_id in &answer.overtaken {
        account.emit(AccountEvent::ImagePacksChanged(Some(room_id.to_string())));
    }
    let mut contents = answer.contents;
    let unknown: Wanted = wanted
        .iter()
        .filter(|(room_id, _)| answer.unknown.contains(room_id))
        .map(|(room_id, packs)| (room_id.clone(), packs.clone()))
        .collect();
    contents.extend(stored_room_pack_contents(session, &unknown).await);
    Ok(contents)
}

fn room_packs_request(wanted: &Wanted) -> sliding_sync::Request {
    let mut request = sliding_sync::Request::new();
    request.conn_id = Some(PACK_CONNECTION_ID.to_owned());
    request.timeout = Some(Duration::ZERO);
    request.room_subscriptions = wanted
        .iter()
        .map(|(room_id, packs)| {
            let state_keys = match packs {
                WantedPacks::All => vec!["*".to_owned()],
                WantedPacks::Keys(state_keys) => state_keys.iter().cloned().collect(),
            };
            let mut subscription = sliding_sync::request::RoomSubscription::default();
            subscription.required_state = state_keys
                .into_iter()
                .map(|state_key| (StateEventType::from(ROOM_EMOTES), state_key))
                .collect();
            subscription.timeline_limit = UInt::MIN;
            (room_id.clone(), subscription)
        })
        .collect();
    request
}

fn fetched_packs(response: &sliding_sync::Response) -> Fetched {
    response
        .rooms
        .iter()
        .map(|(room_id, room)| {
            let packs = room
                .required_state
                .iter()
                .filter_map(|state| room_pack_state(state.json().get()))
                .collect();
            (room_id.clone(), packs)
        })
        .collect()
}

fn revisions_of(revisions: &PackRevisions, wanted: &Wanted) -> BTreeMap<OwnedRoomId, u64> {
    let rooms = wanted.keys();
    rooms
        .map(|room_id| (room_id.clone(), revisions.of(room_id)))
        .collect()
}

/// Makes the store say of the wanted packs what the server just said, for
/// when it can't be asked, and returns the rooms where that may be out of date
/// and stays out: sync committed something of their packs after `asked_at`.
async fn keep_packs(
    store: &Store,
    revisions: &Arc<PackRevisions>,
    wanted: &Wanted,
    asked_at: BTreeMap<OwnedRoomId, u64>,
    mut response: sliding_sync::Response,
) -> Result<BTreeSet<OwnedRoomId>, StoreError> {
    let wanted = wanted.clone();
    let revisions = revisions.clone();
    let rows: Vec<StateRow> = wanted
        .keys()
        .filter_map(|room_id| Some((room_id, response.rooms.remove(room_id)?)))
        .flat_map(|(room_id, room)| {
            room.required_state
                .into_iter()
                .filter_map(|raw| pack_row(room_id, raw))
        })
        .collect();
    store
        .write_replayable(move |tx| {
            let overtaken: BTreeSet<OwnedRoomId> = asked_at
                .iter()
                .filter(|(room_id, asked_at)| revisions.of(room_id) != **asked_at)
                .map(|(room_id, _)| room_id.clone())
                .collect();
            for (room_id, packs) in &wanted {
                if overtaken.contains(room_id) {
                    continue;
                }
                let event_type = StateEventType::from(ROOM_EMOTES);
                for row in tx.state_events_of_type(room_id, &event_type)? {
                    if is_wanted(packs, &row.state_key) {
                        tx.remove_state_event(room_id, &event_type, &row.state_key)?;
                    }
                }
            }
            for row in rows.iter().filter(|row| !overtaken.contains(&row.room_id)) {
                tx.put_state_event(row)?;
            }
            Ok(overtaken)
        })
        .await
}

fn pack_row(room_id: &RoomId, raw: Raw<AnySyncStateEvent>) -> Option<StateRow> {
    let (state_key, pack) = room_pack_state(raw.json().get())?;
    Some(StateRow {
        room_id: room_id.to_owned(),
        event_type: StateEventType::from(ROOM_EMOTES),
        state_key,
        event_id: pack.event_id?,
        raw,
    })
}

fn is_wanted(packs: &WantedPacks, state_key: &str) -> bool {
    match packs {
        WantedPacks::All => true,
        WantedPacks::Keys(state_keys) => state_keys.contains(state_key),
    }
}

async fn stored_room_pack_contents(
    session: &Session,
    wanted: &Wanted,
) -> BTreeMap<OwnedRoomId, BTreeMap<String, Value>> {
    let mut contents = BTreeMap::new();
    for (room_id, packs) in wanted {
        let states = session.store.read({
            let room_id = room_id.clone();
            move |tx| tx.state_events_of_type(&room_id, &StateEventType::from(ROOM_EMOTES))
        });
        let Ok(states) = states.await else {
            continue;
        };
        let stored = states
            .iter()
            .filter_map(|state| room_pack_state(state.raw.json().get()))
            .filter(|(state_key, _)| is_wanted(packs, state_key))
            .map(|(state_key, pack)| (state_key, pack.content))
            .collect();
        contents.insert(room_id.clone(), stored);
    }
    contents
}

/// The state key and pack of a room pack state event's JSON.
fn room_pack_state(json: &str) -> Option<(String, PackState)> {
    let mut event: Value = serde_json::from_str(json).ok()?;
    if event.get("type")?.as_str()? != ROOM_EMOTES {
        return None;
    }
    let state_key = event.get("state_key")?.as_str()?.to_string();
    let event_id = event
        .get("event_id")
        .and_then(Value::as_str)
        .and_then(|event_id| EventId::parse(event_id).ok());
    let content = event.get_mut("content")?.take();
    Some((state_key, PackState { event_id, content }))
}

struct PackOrigin {
    id: String,
    source: ImagePackSource,
    room_id: Option<String>,
    state_key: Option<String>,
    fallback_name: String,
    is_enabled_globally: bool,
}

fn room_pack_origin(
    room: &PackRoom,
    state_key: String,
    source: ImagePackSource,
    is_enabled_globally: bool,
) -> PackOrigin {
    let fallback_name = if state_key.is_empty() {
        room.name.clone()
    } else {
        format!("{} · {state_key}", room.name)
    };
    PackOrigin {
        id: format!("{}/{state_key}", room.room_id),
        source,
        room_id: Some(room.room_id.to_string()),
        state_key: Some(state_key),
        fallback_name,
        is_enabled_globally,
    }
}

fn parse_pack(content: &Value, origin: PackOrigin) -> ImagePackData {
    let pack = content.get("pack");
    let pack_usage = pack.and_then(|pack| pack.get("usage"));
    let display_name = pack
        .and_then(|pack| pack.get("display_name"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|name| !name.is_empty())
        .map_or(origin.fallback_name, str::to_owned);
    let avatar_url = pack
        .and_then(|pack| pack.get("avatar_url"))
        .and_then(Value::as_str)
        .filter(|url| url.starts_with("mxc://"))
        .map(str::to_owned);
    let images = content
        .get("images")
        .and_then(Value::as_object)
        .map(|images| {
            images
                .iter()
                .filter_map(|(shortcode, image)| parse_image(shortcode, image, pack_usage))
                .collect()
        })
        .unwrap_or_default();

    ImagePackData {
        id: origin.id,
        source: origin.source,
        display_name,
        avatar_url,
        room_id: origin.room_id,
        state_key: origin.state_key,
        is_enabled_globally: origin.is_enabled_globally,
        images,
    }
}

fn parse_image(
    shortcode: &str,
    image: &Value,
    pack_usage: Option<&Value>,
) -> Option<ImagePackImageData> {
    let url = image.get("url")?.as_str()?;
    if !url.starts_with("mxc://") {
        return None;
    }
    let info = image.get("info");
    let info_u64 = |key: &str| info.and_then(|info| info.get(key)).and_then(Value::as_u64);
    let (is_sticker, is_emoticon) = resolve_usage(image.get("usage"), pack_usage);

    Some(ImagePackImageData {
        shortcode: shortcode.to_owned(),
        url: url.to_owned(),
        body: image.get("body").and_then(Value::as_str).map(str::to_owned),
        width: info_u64("w").and_then(|width| u32::try_from(width).ok()),
        height: info_u64("h").and_then(|height| u32::try_from(height).ok()),
        mime_type: info
            .and_then(|info| info.get("mimetype"))
            .and_then(Value::as_str)
            .map(str::to_owned),
        size: info_u64("size"),
        is_sticker,
        is_emoticon,
    })
}

/// An image's own usage overrides its pack's; a missing or empty usage on
/// both means the image may be used either way.
fn resolve_usage(image_usage: Option<&Value>, pack_usage: Option<&Value>) -> (bool, bool) {
    let usages = |usage: Option<&Value>| -> Option<Vec<String>> {
        let usages: Vec<String> = usage?
            .as_array()?
            .iter()
            .filter_map(Value::as_str)
            .map(str::to_owned)
            .collect();
        (!usages.is_empty()).then_some(usages)
    };
    match usages(image_usage).or_else(|| usages(pack_usage)) {
        Some(usages) => (
            usages.iter().any(|usage| usage == USAGE_STICKER),
            usages.iter().any(|usage| usage == USAGE_EMOTICON),
        ),
        None => (true, true),
    }
}

fn enabled_room_packs(emote_rooms: &Value) -> Vec<(String, String)> {
    let Some(rooms) = emote_rooms.get("rooms").and_then(Value::as_object) else {
        return Vec::new();
    };
    rooms
        .iter()
        .filter_map(|(room_id, state_keys)| Some((room_id, state_keys.as_object()?)))
        .flat_map(|(room_id, state_keys)| {
            state_keys
                .keys()
                .map(move |state_key| (room_id.clone(), state_key.clone()))
        })
        .collect()
}

fn set_room_pack_enabled(emote_rooms: &mut Value, room_id: &str, state_key: &str, enabled: bool) {
    let root = object_entry(emote_rooms);
    let rooms = object_entry(root.entry("rooms").or_insert_with(|| json!({})));
    if enabled {
        object_entry(rooms.entry(room_id).or_insert_with(|| json!({})))
            .entry(state_key)
            .or_insert_with(|| json!({}));
        return;
    }
    let Some(state_keys) = rooms.get_mut(room_id).and_then(Value::as_object_mut) else {
        return;
    };
    state_keys.remove(state_key);
    if state_keys.is_empty() {
        rooms.remove(room_id);
    }
}

fn pack_shortcode(image: &ImagePackImageData) -> Result<String, HubError> {
    sanitize_shortcode(&image.shortcode)
        .or_else(|| image.body.as_deref().and_then(sanitize_shortcode))
        .ok_or_else(|| HubError::invalid("Shortcode cannot be empty"))
}

/// Whether the pack has the media at `url`, or a copy made of it.
fn is_in_pack(pack: &Value, url: &str) -> bool {
    let images = pack.get("images").and_then(Value::as_object);
    images.into_iter().flat_map(Map::values).any(|image| {
        [image.get("url"), image.get(COPY_OF)]
            .into_iter()
            .flatten()
            .any(|known| known.as_str() == Some(url))
    })
}

/// `copy_of` is the address of the encrypted media `image` is a copy of.
fn insert_image(
    pack: &mut Value,
    image: &ImagePackImageData,
    copy_of: Option<&str>,
) -> Result<PackEdit, HubError> {
    let shortcode = pack_shortcode(image)?;
    if is_in_pack(pack, &image.url) || copy_of.is_some_and(|original| is_in_pack(pack, original)) {
        return Ok(PackEdit::Unchanged);
    }
    let images = object_entry(
        object_entry(pack)
            .entry("images")
            .or_insert_with(|| json!({})),
    );
    let shortcode = unique_shortcode(images, &shortcode);

    let mut info = Map::new();
    if let Some(width) = image.width {
        info.insert("w".to_owned(), json!(width));
    }
    if let Some(height) = image.height {
        info.insert("h".to_owned(), json!(height));
    }
    if let Some(mime_type) = image.mime_type.as_deref() {
        info.insert("mimetype".to_owned(), json!(mime_type));
    }
    if let Some(size) = image.size {
        info.insert("size".to_owned(), json!(size));
    }
    let mut usage = Vec::new();
    if image.is_sticker {
        usage.push(USAGE_STICKER);
    }
    if image.is_emoticon {
        usage.push(USAGE_EMOTICON);
    }

    let mut entry = Map::new();
    entry.insert("url".to_owned(), json!(image.url));
    let body = image
        .body
        .as_deref()
        .map(str::trim)
        .filter(|body| !body.is_empty())
        .unwrap_or(shortcode.as_str());
    entry.insert("body".to_owned(), json!(body));
    if !info.is_empty() {
        entry.insert("info".to_owned(), Value::Object(info));
    }
    if !usage.is_empty() {
        entry.insert("usage".to_owned(), json!(usage));
    }
    if let Some(original) = copy_of {
        entry.insert(COPY_OF.to_owned(), json!(original));
    }
    images.insert(shortcode, Value::Object(entry));
    Ok(PackEdit::Changed)
}

fn remove_image(pack: &mut Value, shortcode: &str) {
    if let Some(images) = pack.get_mut("images").and_then(Value::as_object_mut) {
        images.remove(shortcode);
    }
}

/// Shortcodes are typed between colons, so colons and whitespace would make
/// them impossible to write.
fn sanitize_shortcode(shortcode: &str) -> Option<String> {
    let sanitized = shortcode
        .trim()
        .trim_matches(':')
        .chars()
        .filter(|character| *character != ':')
        .map(|character| {
            if character.is_whitespace() {
                '_'
            } else {
                character
            }
        })
        .collect::<String>();
    (!sanitized.is_empty()).then_some(sanitized)
}

fn unique_shortcode(images: &Map<String, Value>, shortcode: &str) -> String {
    if !images.contains_key(shortcode) {
        return shortcode.to_owned();
    }
    (2..)
        .map(|suffix| format!("{shortcode}_{suffix}"))
        .find(|candidate| !images.contains_key(candidate))
        .unwrap_or_else(|| shortcode.to_owned())
}

/// Replaces a non-object value so edits can always proceed; MSC2545 content is
/// always an object, so this only discards content that was already invalid.
fn object_entry(value: &mut Value) -> &mut Map<String, Value> {
    if !value.is_object() {
        *value = json!({});
    }
    match value {
        Value::Object(map) => map,
        _ => unreachable!("value was just replaced by an object"),
    }
}

#[cfg(test)]
#[path = "account_packs_tests.rs"]
mod tests;
