//! MSC2545 image packs: custom stickers and emoticons.
//!
//! Packs are read as raw JSON rather than through ruma's unstable types so
//! that unknown fields written by other clients survive our edits.

use super::room_requests::{Fetched, PackState, Wanted, WantedPacks, pack_connection};
use crate::client::account::data::{
    ACCOUNT_DATA_EDIT, fetched_account_data, save_account_data, stored_account_data,
};
use crate::client::rooms::lookup::{known_room, parse_room_id};
use crate::client::session::registry;
use crate::client::{
    session::lifecycle::{check_issuing_session, current_client},
    session::tasks::SessionTasks,
    timeline::{TimelineTarget, ensure_timeline},
};
use crate::dto::{ImagePackData, ImagePackImageData, ImagePackSource};
use crate::error::{HubError, HubResult};
use crate::ffi::events;
use matrix_sdk::{
    Client, Room,
    config::RequestConfig,
    deserialized_responses::RawAnySyncOrStrippedState,
    media::{MediaFormat, MediaRequestParameters},
    ruma::{
        EventId, OwnedEventId, OwnedMxcUri, OwnedRoomId, RoomId, UInt,
        api::client::sync::sync_events::v5 as sliding_sync,
        events::{
            AnyGlobalAccountDataEvent, AnyMessageLikeEventContent, AnySyncTimelineEvent,
            StateEventType,
            relation::{InReplyTo, Reply, Thread},
            room::{ImageInfo, MediaSource, message::Relation},
            sticker::{StickerEventContent, StickerEventContentWithoutRelation},
        },
        serde::Raw,
    },
    sync::RoomUpdates,
};
use serde_json::{Map, Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    time::Duration,
};

const USER_EMOTES: &str = "im.ponies.user_emotes";
const ROOM_EMOTES: &str = "im.ponies.room_emotes";
const EMOTE_ROOMS: &str = "im.ponies.emote_rooms";
const USER_PACK_ID: &str = "user";
/// Ruma and the SDK allow a connection ID of up to 16 characters.
const PACK_CONNECTION_ID: &str = "meteor-packs";
const USAGE_STICKER: &str = "sticker";
const USAGE_EMOTICON: &str = "emoticon";

pub async fn image_packs(room_id: Option<&str>) -> HubResult<Vec<ImagePackData>> {
    let client = current_client().await?;
    image_packs_of(&client, room_id).await
}

async fn image_packs_of(client: &Client, room_id: Option<&str>) -> HubResult<Vec<ImagePackData>> {
    let user_pack = stored_account_data(client, USER_EMOTES).await;
    let emote_rooms = stored_account_data(client, EMOTE_ROOMS).await;
    collect_image_packs(client, room_id, &user_pack, &emote_rooms).await
}

/// Room packs arrive as state events in a room's timeline, and the user's
/// own pack and enabled rooms in account data; open pickers and completion
/// reload when either changes.
pub(in crate::client) fn emit_image_pack_changes(updates: &RoomUpdates) {
    let connection = pack_connection();
    let changed: Vec<&OwnedRoomId> =
        rooms_with_pack_changes(updates, |room_id, event| match event {
            PackEvidence::Gap => connection.has_answered_for(room_id),
            PackEvidence::Redaction(event_id) => connection.holds_pack_event(room_id, event_id),
        })
        .collect();
    if !changed.is_empty() {
        connection.note_change();
    }
    for room_id in changed {
        events::image_packs_changed(&registry::running(), Some(room_id.as_str()));
    }
}

/// The packs offered in every room may have changed.
pub(in crate::client) fn emit_all_image_packs_changed() {
    pack_connection().note_change();
    events::image_packs_changed(&registry::running(), None);
}

/// Something in a sync that changes a room's packs only if they were
/// fetched before.
enum PackEvidence<'a> {
    /// A limited timeline may have skipped a pack state event.
    Gap,
    Redaction(&'a EventId),
}

fn rooms_with_pack_changes<'a>(
    updates: &'a RoomUpdates,
    is_stale: impl Fn(&RoomId, PackEvidence<'_>) -> bool + 'a,
) -> impl Iterator<Item = &'a OwnedRoomId> {
    updates
        .joined
        .iter()
        .filter(move |(room_id, update)| {
            let events = &update.timeline.events;
            events.iter().any(|event| is_room_pack_event(event.raw()))
                || (update.timeline.limited && is_stale(room_id, PackEvidence::Gap))
                || events.iter().any(|event| {
                    redacted_event_id(event.raw()).is_some_and(|event_id| {
                        is_stale(room_id, PackEvidence::Redaction(&event_id))
                    })
                })
        })
        .map(|(room_id, _)| room_id)
}

/// Room versions up to 10 name the redacted event at the top level, later
/// ones in the content.
fn redacted_event_id(event: &Raw<AnySyncTimelineEvent>) -> Option<OwnedEventId> {
    let event_type = event.get_field::<String>("type").ok().flatten()?;
    if event_type != "m.room.redaction" {
        return None;
    }
    event
        .get_field::<OwnedEventId>("redacts")
        .ok()
        .flatten()
        .or_else(|| {
            event
                .get_field::<Value>("content")
                .ok()
                .flatten()?
                .get("redacts")?
                .as_str()
                .and_then(|event_id| EventId::parse(event_id).ok())
        })
}

fn is_room_pack_event(event: &Raw<AnySyncTimelineEvent>) -> bool {
    let field = |name: &str| event.get_field::<String>(name).ok().flatten();
    field("state_key").is_some()
        && field("type").is_some_and(|event_type| event_type == ROOM_EMOTES)
}

pub(in crate::client) fn spawn_image_pack_listener(client: &Client, tasks: &SessionTasks) {
    let session = registry::running();
    let handle = client.add_event_handler(move |event: Raw<AnyGlobalAccountDataEvent>| {
        registry::run_in(session.clone(), async move {
            let event_type = event.get_field::<String>("type").ok().flatten();
            if matches!(event_type.as_deref(), Some(USER_EMOTES | EMOTE_ROOMS)) {
                emit_all_image_packs_changed();
            }
        })
    });
    let handler_guard = client.event_handler_drop_guard(handle);
    tasks.spawn(async move {
        let _handler_guard = handler_guard;
        std::future::pending::<()>().await;
    });
}

pub async fn send_sticker(
    target: TimelineTarget<'_>,
    image: ImagePackImageData,
    reply_to_event_id: Option<String>,
) -> HubResult<()> {
    let url = OwnedMxcUri::from(image.url.clone());
    if !url.is_valid() {
        return Err(HubError::invalid("Invalid sticker URL"));
    }
    let parse_event_id = |event_id: &str| {
        EventId::parse(event_id)
            .map_err(|error| HubError::invalid(format!("Invalid event id: {error}")))
    };
    let thread_root_event_id = target
        .thread_root_event_id
        .map(parse_event_id)
        .transpose()?;
    let reply_to_event_id = reply_to_event_id
        .as_deref()
        .map(parse_event_id)
        .transpose()?;
    let room_timeline = ensure_timeline(target).await?;

    let info = sticker_info(&room_timeline.timeline.room().client(), &image, &url).await;
    let mut content = StickerEventContent::new(image_body(&image), info, url);
    content.relates_to = sticker_relation(thread_root_event_id, reply_to_event_id);

    room_timeline
        .timeline
        .send(AnyMessageLikeEventContent::Sticker(content))
        .await
        .map(|_| ())
        .map_err(|error| HubError::sdk("Failed to send sticker", &error))
}

/// A reply in a thread must stay in the thread, so it is a thread relation
/// rather than a plain reply. Without a reply, a thread timeline adds the
/// thread relation itself.
fn sticker_relation(
    thread_root_event_id: Option<OwnedEventId>,
    reply_to_event_id: Option<OwnedEventId>,
) -> Option<Relation<StickerEventContentWithoutRelation>> {
    let reply_to_event_id = reply_to_event_id?;
    Some(match thread_root_event_id {
        Some(thread_root_event_id) => {
            Relation::Thread(Thread::reply(thread_root_event_id, reply_to_event_id))
        }
        None => Relation::Reply(Reply::new(InReplyTo::new(reply_to_event_id))),
    })
}

pub async fn add_image_to_user_pack(
    image: ImagePackImageData,
    room_id: Option<&str>,
) -> HubResult<Vec<ImagePackData>> {
    let client = current_client().await?;
    if !OwnedMxcUri::from(image.url.clone()).is_valid() {
        return Err(HubError::invalid("Invalid image URL"));
    }
    edit_user_pack(&client, room_id, |pack| insert_image(pack, &image)).await
}

pub async fn upload_image_to_user_pack(
    image: ImagePackImageData,
    bytes: Vec<u8>,
    room_id: Option<&str>,
) -> HubResult<Vec<ImagePackData>> {
    let client = current_client().await?;
    upload_image_to_user_pack_with(&client, image, bytes, room_id).await
}

/// Everything that can refuse the image is checked before it is uploaded,
/// so a refused one leaves no orphaned media on the homeserver.
async fn upload_image_to_user_pack_with(
    client: &Client,
    mut image: ImagePackImageData,
    bytes: Vec<u8>,
    room_id: Option<&str>,
) -> HubResult<Vec<ImagePackData>> {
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
    let response = client
        .media()
        .upload(&mime_type, bytes, None)
        .await
        .map_err(|error| HubError::sdk("Failed to upload image", &error))?;
    image.url = response.content_uri.to_string();
    edit_user_pack(client, room_id, |pack| insert_image(pack, &image)).await
}

pub async fn remove_image_from_user_pack(
    shortcode: &str,
    room_id: Option<&str>,
) -> HubResult<Vec<ImagePackData>> {
    let client = current_client().await?;
    edit_user_pack(&client, room_id, |pack| {
        remove_image(pack, shortcode);
        Ok(())
    })
    .await
}

pub async fn set_image_pack_enabled_globally(
    pack_room_id: &str,
    state_key: &str,
    enabled: bool,
    room_id: Option<&str>,
) -> HubResult<Vec<ImagePackData>> {
    parse_room_id(pack_room_id)?;
    let client = current_client().await?;
    let _edit = ACCOUNT_DATA_EDIT.current().lock_owned().await;
    let mut emote_rooms = fetched_account_data(&client, EMOTE_ROOMS).await?;
    set_room_pack_enabled(&mut emote_rooms, pack_room_id, state_key, enabled);
    save_account_data(&client, EMOTE_ROOMS, &emote_rooms).await?;
    let user_pack = stored_account_data(&client, USER_EMOTES).await;
    collect_image_packs(&client, room_id, &user_pack, &emote_rooms).await
}

async fn edit_user_pack(
    client: &Client,
    room_id: Option<&str>,
    edit: impl FnOnce(&mut Value) -> HubResult<()>,
) -> HubResult<Vec<ImagePackData>> {
    let _edit = ACCOUNT_DATA_EDIT.current().lock_owned().await;
    let mut user_pack = fetched_account_data(client, USER_EMOTES).await?;
    edit(&mut user_pack)?;
    save_account_data(client, USER_EMOTES, &user_pack).await?;
    let emote_rooms = stored_account_data(client, EMOTE_ROOMS).await;
    collect_image_packs(client, room_id, &user_pack, &emote_rooms).await
}

async fn collect_image_packs(
    client: &Client,
    room_id: Option<&str>,
    user_pack: &Value,
    emote_rooms: &Value,
) -> HubResult<Vec<ImagePackData>> {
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

    let current_room = room_id
        .map(|room_id| known_room(client, room_id))
        .transpose()?;
    let mut wanted: BTreeMap<OwnedRoomId, WantedPacks> = BTreeMap::new();
    if let Some(room) = &current_room {
        wanted.insert(room.room_id().to_owned(), WantedPacks::All);
    }
    let global_rooms: Vec<(Room, String)> = enabled_rooms
        .iter()
        .filter_map(|(pack_room_id, state_key)| {
            let room = RoomId::parse(pack_room_id)
                .ok()
                .and_then(|room_id| client.get_room(&room_id))?;
            let is_current_room = current_room
                .as_ref()
                .is_some_and(|current| current.room_id() == room.room_id());
            (!is_current_room).then(|| (room, state_key.clone()))
        })
        .collect();
    for (room, state_key) in &global_rooms {
        if let WantedPacks::Keys(state_keys) = wanted
            .entry(room.room_id().to_owned())
            .or_insert_with(|| WantedPacks::Keys(BTreeSet::new()))
        {
            state_keys.insert(state_key.clone());
        }
    }
    let mut room_packs = room_pack_contents(client, &wanted).await?;

    if let Some(room) = &current_room {
        let room_name = room_display_name(room).await;
        for (state_key, content) in room_packs.remove(room.room_id()).unwrap_or_default() {
            let is_enabled_globally = enabled_rooms
                .iter()
                .any(|(id, key)| id == room.room_id().as_str() && *key == state_key);
            packs.push(parse_pack(
                &content,
                room_pack_origin(
                    room,
                    &room_name,
                    state_key,
                    ImagePackSource::Room,
                    is_enabled_globally,
                ),
            ));
        }
    }
    for (room, state_key) in global_rooms {
        let Some(content) = room_packs
            .get_mut(room.room_id())
            .and_then(|contents| contents.remove(&state_key))
        else {
            continue;
        };
        let room_name = room_display_name(&room).await;
        packs.push(parse_pack(
            &content,
            room_pack_origin(&room, &room_name, state_key, ImagePackSource::Global, true),
        ));
    }

    packs.retain(|pack| pack.source == ImagePackSource::User || !pack.images.is_empty());
    Ok(packs)
}

/// The pack contents of each wanted room, by state key.
///
/// matrix-sdk-ui fixes the `required_state` of the room list and of room
/// subscriptions, so sync never stores room packs. A sliding sync request on
/// a connection of its own, which never waits and asks for no timeline,
/// returns exactly the pack state, however large the rest of the room's
/// state; a room's whole `/state` would also list every member. While the
/// server cannot be reached, its last answer stands in, and for rooms it
/// never answered for, whatever an earlier sync stored.
async fn room_pack_contents(
    client: &Client,
    wanted: &Wanted,
) -> HubResult<BTreeMap<OwnedRoomId, BTreeMap<String, Value>>> {
    if wanted.is_empty() {
        return Ok(BTreeMap::new());
    }
    let connection = pack_connection();
    check_issuing_session()?;
    let sender = client.clone();
    let answer = connection
        .packs(wanted.clone(), move |wanted| async move {
            // A retry would hold the connection that newer requests wait
            // for, while the next change or picker asks again anyway.
            let response = sender
                .send(room_packs_request(&wanted))
                .with_request_config(RequestConfig::new().disable_retry())
                .await?;
            Ok(fetched_packs(response))
        })
        .await;
    let mut contents = answer.contents;
    let unknown: Wanted = wanted
        .iter()
        .filter(|(room_id, _)| answer.unknown.contains(room_id))
        .map(|(room_id, packs)| (room_id.clone(), packs.clone()))
        .collect();
    contents.extend(stored_room_pack_contents(client, &unknown).await);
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

fn fetched_packs(response: sliding_sync::Response) -> Fetched {
    response
        .rooms
        .into_iter()
        .map(|(room_id, room)| {
            let packs = room
                .required_state
                .iter()
                .filter_map(|state| room_pack_state(state.json().get()))
                .collect();
            (room_id, packs)
        })
        .collect()
}

async fn stored_room_pack_contents(
    client: &Client,
    wanted: &Wanted,
) -> BTreeMap<OwnedRoomId, BTreeMap<String, Value>> {
    let mut contents = BTreeMap::new();
    for room_id in wanted.keys() {
        let Some(room) = client.get_room(room_id) else {
            continue;
        };
        let Ok(states) = room
            .get_state_events(StateEventType::from(ROOM_EMOTES))
            .await
        else {
            continue;
        };
        let packs = states
            .iter()
            .filter_map(|state| match state {
                RawAnySyncOrStrippedState::Sync(raw) => room_pack_state(raw.json().get()),
                RawAnySyncOrStrippedState::Stripped(raw) => room_pack_state(raw.json().get()),
            })
            .filter(|(state_key, _)| match &wanted[room_id] {
                WantedPacks::All => true,
                WantedPacks::Keys(state_keys) => state_keys.contains(state_key),
            })
            .map(|(state_key, pack)| (state_key, pack.content))
            .collect();
        contents.insert(room_id.clone(), packs);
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
    room: &Room,
    room_name: &str,
    state_key: String,
    source: ImagePackSource,
    is_enabled_globally: bool,
) -> PackOrigin {
    let fallback_name = if state_key.is_empty() {
        room_name.to_string()
    } else {
        format!("{room_name} · {state_key}")
    };
    PackOrigin {
        id: format!("{}/{state_key}", room.room_id()),
        source,
        room_id: Some(room.room_id().to_string()),
        state_key: Some(state_key),
        fallback_name,
        is_enabled_globally,
    }
}

async fn room_display_name(room: &Room) -> String {
    match room.display_name().await {
        Ok(name) => name.to_string(),
        Err(_) => room.room_id().to_string(),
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

fn image_body(image: &ImagePackImageData) -> String {
    image
        .body
        .as_deref()
        .map(str::trim)
        .filter(|body| !body.is_empty())
        .unwrap_or(&image.shortcode)
        .to_owned()
}

fn image_info(image: &ImagePackImageData) -> ImageInfo {
    let mut info = ImageInfo::new();
    info.width = image.width.map(UInt::from);
    info.height = image.height.map(UInt::from);
    info.mimetype = image.mime_type.clone();
    info.size = image.size.and_then(UInt::new);
    info
}

/// Packs need not describe their images, but clients may rely on a sticker's
/// `mimetype`. Sending never waits for the network to find it out: only an
/// original that is already here can tell, and a sticker whose type stays
/// unknown is still worth sending.
async fn sticker_info(client: &Client, image: &ImagePackImageData, url: &OwnedMxcUri) -> ImageInfo {
    let mut info = image_info(image);
    if info.mimetype.is_none() {
        info.mimetype = cached_image_mime_type(client, url).await;
    }
    info
}

async fn cached_image_mime_type(client: &Client, url: &OwnedMxcUri) -> Option<String> {
    let request = MediaRequestParameters {
        source: MediaSource::Plain(url.clone()),
        format: MediaFormat::File,
    };
    let bytes = client
        .media_store()
        .lock()
        .await
        .ok()?
        .get_media_content(&request)
        .await
        .ok()??;
    let format = image::guess_format(&bytes).ok()?;
    Some(format.to_mime_type().to_owned())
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

fn pack_shortcode(image: &ImagePackImageData) -> HubResult<String> {
    sanitize_shortcode(&image.shortcode)
        .or_else(|| image.body.as_deref().and_then(sanitize_shortcode))
        .ok_or_else(|| HubError::invalid("Shortcode cannot be empty"))
}

fn insert_image(pack: &mut Value, image: &ImagePackImageData) -> HubResult<()> {
    let shortcode = pack_shortcode(image)?;
    let images = object_entry(
        object_entry(pack)
            .entry("images")
            .or_insert_with(|| json!({})),
    );
    if images
        .values()
        .any(|existing| existing.get("url").and_then(Value::as_str) == Some(image.url.as_str()))
    {
        return Err(HubError::invalid("This image is already in your pack"));
    }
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
    images.insert(shortcode, Value::Object(entry));
    Ok(())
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
#[path = "packs_live_tests.rs"]
mod live_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::testing::homeserver::{ROOM_ID, Requests, Route, routed_client};
    use matrix_sdk_base::media::store::IgnoreMediaRetentionPolicy;

    fn origin() -> PackOrigin {
        PackOrigin {
            id: USER_PACK_ID.to_string(),
            source: ImagePackSource::User,
            room_id: None,
            state_key: None,
            fallback_name: "Fallback".to_string(),
            is_enabled_globally: false,
        }
    }

    fn image(shortcode: &str, url: &str) -> ImagePackImageData {
        ImagePackImageData {
            shortcode: shortcode.to_owned(),
            url: url.to_owned(),
            body: None,
            width: Some(128),
            height: Some(96),
            mime_type: Some("image/png".to_owned()),
            size: Some(2048),
            is_sticker: true,
            is_emoticon: false,
        }
    }

    #[test]
    fn parses_pack_metadata_and_images() {
        let content = json!({
            "pack": {"display_name": "Cats", "avatar_url": "mxc://example.org/avatar"},
            "images": {
                "wave": {
                    "url": "mxc://example.org/wave",
                    "body": "A waving cat",
                    "info": {"w": 256, "h": 200, "mimetype": "image/webp", "size": 1234}
                },
                "broken": {"url": "https://example.org/not-mxc"},
                "missing": {"body": "no url"}
            }
        });
        let pack = parse_pack(&content, origin());

        assert_eq!(pack.display_name, "Cats");
        assert_eq!(pack.avatar_url.as_deref(), Some("mxc://example.org/avatar"));
        assert_eq!(pack.images.len(), 1);
        let wave = &pack.images[0];
        assert_eq!(wave.shortcode, "wave");
        assert_eq!(wave.body.as_deref(), Some("A waving cat"));
        assert_eq!((wave.width, wave.height), (Some(256), Some(200)));
        assert_eq!(wave.mime_type.as_deref(), Some("image/webp"));
        assert_eq!(wave.size, Some(1234));
        assert!(wave.is_sticker && wave.is_emoticon);
    }

    #[test]
    fn missing_display_name_uses_fallback() {
        let pack = parse_pack(&json!({"pack": {"display_name": "  "}}), origin());
        assert_eq!(pack.display_name, "Fallback");
        assert!(pack.images.is_empty());
    }

    #[test]
    fn image_usage_overrides_pack_usage() {
        let content = json!({
            "pack": {"usage": ["emoticon"]},
            "images": {
                "a": {"url": "mxc://example.org/a"},
                "b": {"url": "mxc://example.org/b", "usage": ["sticker"]},
                "c": {"url": "mxc://example.org/c", "usage": []}
            }
        });
        let pack = parse_pack(&content, origin());
        let usage_of = |shortcode: &str| {
            let image = pack
                .images
                .iter()
                .find(|image| image.shortcode == shortcode)
                .map(|image| (image.is_sticker, image.is_emoticon));
            image.unwrap_or_default()
        };

        assert_eq!(usage_of("a"), (false, true));
        assert_eq!(usage_of("b"), (true, false));
        assert_eq!(usage_of("c"), (false, true));
    }

    #[test]
    fn empty_usage_everywhere_allows_both() {
        assert_eq!(resolve_usage(None, None), (true, true));
        assert_eq!(
            resolve_usage(Some(&json!([])), Some(&json!([]))),
            (true, true)
        );
        assert_eq!(
            resolve_usage(Some(&json!(["unknown"])), None),
            (false, false)
        );
    }

    #[test]
    fn enabling_and_disabling_room_packs_keeps_other_entries() {
        let mut emote_rooms = json!({
            "rooms": {"!other:example.org": {"": {}}},
            "custom": true
        });

        set_room_pack_enabled(&mut emote_rooms, "!room:example.org", "cats", true);
        set_room_pack_enabled(&mut emote_rooms, "!room:example.org", "", true);
        let mut enabled = enabled_room_packs(&emote_rooms);
        enabled.sort();
        assert_eq!(
            enabled,
            vec![
                ("!other:example.org".to_owned(), String::new()),
                ("!room:example.org".to_owned(), String::new()),
                ("!room:example.org".to_owned(), "cats".to_owned()),
            ]
        );

        set_room_pack_enabled(&mut emote_rooms, "!room:example.org", "cats", false);
        set_room_pack_enabled(&mut emote_rooms, "!room:example.org", "", false);
        assert_eq!(
            emote_rooms,
            json!({"rooms": {"!other:example.org": {"": {}}}, "custom": true})
        );
    }

    #[test]
    fn enabling_on_empty_account_data_creates_structure() {
        let mut emote_rooms = Value::Null;
        set_room_pack_enabled(&mut emote_rooms, "!room:example.org", "", true);
        assert_eq!(
            emote_rooms,
            json!({"rooms": {"!room:example.org": {"": {}}}})
        );
    }

    #[test]
    fn inserting_images_preserves_unknown_fields_and_dedups_shortcodes() {
        let mut pack = json!({
            "pack": {"display_name": "Mine", "x.custom": 1},
            "images": {"cat": {"url": "mxc://example.org/old", "x.extra": "keep"}}
        });

        insert_image(&mut pack, &image(" :cat face: ", "mxc://example.org/new")).ok();
        assert_eq!(pack["pack"]["x.custom"], json!(1));
        assert_eq!(pack["images"]["cat"]["x.extra"], json!("keep"));
        assert_eq!(
            pack["images"]["cat_face"],
            json!({
                "url": "mxc://example.org/new",
                "body": "cat_face",
                "info": {"w": 128, "h": 96, "mimetype": "image/png", "size": 2048},
                "usage": ["sticker"]
            })
        );

        insert_image(&mut pack, &image("cat", "mxc://example.org/third")).ok();
        assert_eq!(
            pack["images"]["cat_2"]["url"],
            json!("mxc://example.org/third")
        );

        assert!(insert_image(&mut pack, &image("again", "mxc://example.org/new")).is_err());
        assert!(insert_image(&mut pack, &image(" : ", "mxc://example.org/x")).is_err());
    }

    #[test]
    fn removing_an_image_keeps_the_rest() {
        let mut pack = json!({"images": {
            "a": {"url": "mxc://example.org/a"},
            "b": {"url": "mxc://example.org/b"}
        }});
        remove_image(&mut pack, "a");
        remove_image(&mut pack, "missing");
        assert_eq!(
            pack,
            json!({"images": {"b": {"url": "mxc://example.org/b"}}})
        );
    }

    #[test]
    fn a_sticker_replying_in_a_thread_stays_in_the_thread() {
        let root = matrix_sdk::ruma::owned_event_id!("$root:example.org");
        let reply = matrix_sdk::ruma::owned_event_id!("$reply:example.org");

        match sticker_relation(Some(root.clone()), Some(reply.clone())) {
            Some(Relation::Thread(thread)) => {
                assert_eq!(thread.event_id, root);
                assert_eq!(
                    thread.in_reply_to.map(|in_reply_to| in_reply_to.event_id),
                    Some(reply)
                );
                assert!(!thread.is_falling_back);
            }
            other => panic!("expected a thread relation, got {other:?}"),
        }
    }

    #[test]
    fn a_sticker_reply_outside_threads_is_a_plain_reply() {
        let reply = matrix_sdk::ruma::owned_event_id!("$reply:example.org");

        match sticker_relation(None, Some(reply.clone())) {
            Some(Relation::Reply(Reply { in_reply_to, .. })) => {
                assert_eq!(in_reply_to.event_id, reply)
            }
            other => panic!("expected a reply relation, got {other:?}"),
        }
        assert!(sticker_relation(None, None).is_none());
    }

    #[tokio::test]
    async fn sending_a_sticker_rejects_an_invalid_thread_root() {
        let image = ImagePackImageData {
            shortcode: "wave".to_owned(),
            url: "mxc://example.org/wave".to_owned(),
            body: None,
            width: None,
            height: None,
            mime_type: None,
            size: None,
            is_sticker: true,
            is_emoticon: false,
        };
        let target = TimelineTarget {
            room_id: "!room:example.org",
            thread_root_event_id: Some("not an event id"),
            focused_event_id: None,
        };

        let result = send_sticker(target, image, None).await;
        assert_eq!(
            result.err().map(|error| error.code),
            Some(crate::error::ErrorCode::Invalid)
        );
    }

    async fn sync_once(client: &Client) {
        use futures_util::{StreamExt, pin_mut};
        use matrix_sdk::{SlidingSyncList, sliding_sync::Version};
        client.set_sliding_sync_version(Version::Native);
        let sliding_sync = match client
            .sliding_sync("packs-test")
            .map(|builder| builder.add_list(SlidingSyncList::builder("all")))
        {
            Ok(builder) => match builder.build().await {
                Ok(sliding_sync) => sliding_sync,
                Err(error) => panic!("building sliding sync failed: {error:?}"),
            },
            Err(error) => panic!("starting sliding sync failed: {error:?}"),
        };
        let responses = sliding_sync.sync();
        pin_mut!(responses);
        match responses.next().await {
            Some(Ok(_)) => {}
            other => panic!("the sliding sync response was not applied: {other:?}"),
        }
    }

    fn updates_with(room_id: &str, events: &[Value]) -> RoomUpdates {
        updates_of(room_id, events, false)
    }

    fn updates_of(room_id: &str, events: &[Value], limited: bool) -> RoomUpdates {
        use matrix_sdk::{
            deserialized_responses::TimelineEvent,
            sync::{JoinedRoomUpdate, Timeline},
        };
        let events = events
            .iter()
            .map(|event| {
                TimelineEvent::from_plaintext(Raw::new(event).map_or_else(
                    |error| panic!("serializing the event failed: {error:?}"),
                    |raw| raw.cast_unchecked(),
                ))
            })
            .collect();
        let room = JoinedRoomUpdate {
            timeline: Timeline {
                limited,
                prev_batch: None,
                events,
            },
            ..Default::default()
        };
        let mut updates = RoomUpdates::default();
        match RoomId::parse(room_id) {
            Ok(room_id) => updates.joined.insert(room_id, room),
            Err(error) => panic!("{error:?}"),
        };
        updates
    }

    #[test]
    fn only_a_room_pack_state_event_changes_the_packs() {
        let event = |event_type: &str, state_key: Option<&str>| {
            let mut event = json!({
                "type": event_type,
                "event_id": format!("${event_type}"),
                "sender": "@peer:localhost",
                "origin_server_ts": 1,
                "content": {},
            });
            if let Some(state_key) = state_key {
                event["state_key"] = json!(state_key);
            }
            event
        };
        let changed = |events: &[Value]| {
            let updates = updates_with("!packs:localhost", events);
            rooms_with_pack_changes(&updates, |_, _| false)
                .map(|room_id| room_id.to_string())
                .collect::<Vec<_>>()
        };

        assert_eq!(
            changed(&[event(ROOM_EMOTES, Some("cats"))]),
            ["!packs:localhost"]
        );
        assert_eq!(
            changed(&[event(ROOM_EMOTES, Some(""))]),
            ["!packs:localhost"]
        );
        assert!(changed(&[event(ROOM_EMOTES, None)]).is_empty());
        assert!(changed(&[event("m.room.name", Some(""))]).is_empty());
        assert!(changed(&[event("m.room.message", None)]).is_empty());
    }

    /// Neither a redaction nor a gap in the timeline names the pack it
    /// changes, so they count only for a room whose packs were fetched, and
    /// a redaction only for one of the pack events fetched.
    #[test]
    fn a_redacted_pack_or_a_gap_changes_the_packs_fetched() {
        const ROOM: &str = "!packs:localhost";
        let redaction = |redacts: Value| {
            let mut event = json!({
                "type": "m.room.redaction",
                "event_id": "$redaction",
                "sender": "@peer:localhost",
                "origin_server_ts": 1,
                "content": {},
            });
            match redacts {
                Value::Object(content) => event["content"] = Value::Object(content),
                event_id => event["redacts"] = event_id,
            }
            event
        };
        let message = json!({
            "type": "m.room.message",
            "event_id": "$message",
            "sender": "@peer:localhost",
            "origin_server_ts": 1,
            "content": {"msgtype": "m.text", "body": "hi"},
        });
        let changed = |events: &[Value], limited: bool, fetched: bool| {
            let updates = updates_of(ROOM, events, limited);
            rooms_with_pack_changes(&updates, |room_id, evidence| {
                fetched
                    && room_id.as_str() == ROOM
                    && match evidence {
                        PackEvidence::Gap => true,
                        PackEvidence::Redaction(event_id) => event_id.as_str() == "$cats",
                    }
            })
            .count()
                == 1
        };

        assert!(changed(&[redaction(json!("$cats"))], false, true));
        assert!(changed(
            &[redaction(json!({"redacts": "$cats"}))],
            false,
            true
        ));
        assert!(!changed(&[redaction(json!("$message"))], false, true));
        assert!(!changed(&[redaction(json!("$cats"))], false, false));
        assert!(changed(std::slice::from_ref(&message), true, true));
        assert!(!changed(std::slice::from_ref(&message), true, false));
        assert!(!changed(std::slice::from_ref(&message), false, true));
    }

    /// Once the server answered, a failed request still lists its packs,
    /// while a successful one without them clears them.
    #[tokio::test]
    async fn packs_fetched_once_stay_while_the_server_fails() {
        use crate::client::testing::homeserver::{Route, routed_client};
        const ROOM: &str = "!offline:localhost";
        let answers = std::sync::Mutex::new(std::collections::VecDeque::from([
            Route::ok(json!({
                "pos": "1",
                "rooms": {ROOM: {"required_state": [{
                    "type": ROOM_EMOTES,
                    "state_key": "cats",
                    "event_id": "$cats",
                    "sender": "@peer:localhost",
                    "origin_server_ts": 1,
                    "content": {"images": {"cat": {"url": "mxc://localhost/cat"}}},
                }]}},
            })),
            Route {
                status: "502 Bad Gateway",
                body: String::new(),
                delay: Duration::ZERO,
            },
            Route::ok(json!({"pos": "1", "rooms": {}})),
            Route {
                status: "502 Bad Gateway",
                body: String::new(),
                delay: Duration::ZERO,
            },
        ]));
        let (client, _requests) = routed_client(ROOM, move |line| {
            line.contains("/org.matrix.simplified_msc3575/sync")
                .then(|| answers.lock().ok()?.pop_front())
                .flatten()
        })
        .await;
        let shortcodes = || async {
            match collect_image_packs(&client, Some(ROOM), &Value::Null, &Value::Null).await {
                Ok(packs) => packs
                    .iter()
                    .flat_map(|pack| pack.images.iter().map(|image| image.shortcode.clone()))
                    .collect::<Vec<_>>(),
                Err(error) => panic!("listing the packs failed: {}", error.message),
            }
        };

        assert_eq!(shortcodes().await, ["cat"]);
        assert_eq!(shortcodes().await, ["cat"], "kept while the server fails");
        assert!(shortcodes().await.is_empty(), "cleared by the server");
        assert!(
            shortcodes().await.is_empty(),
            "still cleared while it fails"
        );
    }

    /// The packs come from one sliding sync request of their own that asks
    /// for nothing but pack state: every pack of the open room, and only the
    /// enabled pack of another room.
    #[tokio::test]
    async fn room_packs_are_asked_for_on_a_connection_of_their_own() {
        use crate::client::testing::homeserver::{Route, routed_client};
        const OPEN: &str = "!open:localhost";
        const OTHER: &str = "!other:localhost";
        let pack_event = |state_key: &str, shortcode: &str| {
            json!({
                "type": ROOM_EMOTES,
                "state_key": state_key,
                "event_id": format!("${shortcode}"),
                "sender": "@peer:localhost",
                "origin_server_ts": 1,
                "content": {
                    "pack": {"display_name": shortcode},
                    "images": {shortcode: {"url": format!("mxc://localhost/{shortcode}")}},
                },
            })
        };
        let response = json!({
            "pos": "1",
            "rooms": {
                OPEN: {"required_state": [pack_event("cats", "cat"), pack_event("", "empty")]},
                OTHER: {"required_state": [pack_event("dogs", "dog"), pack_event("mice", "mouse")]},
            },
        });
        // The first request is the sync that makes the other room known.
        let pack_requests = std::sync::atomic::AtomicUsize::new(0);
        let (client, requests) = routed_client(OPEN, move |line| {
            if !line.contains("/org.matrix.simplified_msc3575/sync") {
                return None;
            }
            let known_rooms =
                json!({"pos": "0", "rooms": {OTHER: {"name": "Other", "initial": true}}});
            Some(Route::ok(
                if pack_requests.fetch_add(1, std::sync::atomic::Ordering::SeqCst) == 0 {
                    known_rooms
                } else {
                    response.clone()
                },
            ))
        })
        .await;
        sync_once(&client).await;
        let Some(other_room) = RoomId::parse(OTHER)
            .ok()
            .and_then(|room_id| client.get_room(&room_id))
        else {
            panic!("the other room is unknown");
        };
        let emote_rooms = json!({"rooms": {
            OPEN: {"cats": {}},
            other_room.room_id().as_str(): {"dogs": {}},
        }});

        let packs = match collect_image_packs(&client, Some(OPEN), &Value::Null, &emote_rooms).await
        {
            Ok(packs) => packs,
            Err(error) => panic!("listing the packs failed: {}", error.message),
        };

        let Some(body) = requests.json_body("/org.matrix.simplified_msc3575/sync") else {
            panic!("no pack request was sent");
        };
        assert_eq!(body["conn_id"], json!(PACK_CONNECTION_ID));
        assert!(body.get("lists").is_none(), "{body}");
        assert_eq!(
            body["room_subscriptions"],
            json!({
                OPEN: {"required_state": [[ROOM_EMOTES, "*"]], "timeline_limit": 0},
                OTHER: {"required_state": [[ROOM_EMOTES, "dogs"]], "timeline_limit": 0},
            })
        );
        let listed: Vec<(ImagePackSource, &str, bool)> = packs
            .iter()
            .map(|pack| {
                (
                    pack.source,
                    pack.state_key.as_deref().unwrap_or_default(),
                    pack.is_enabled_globally,
                )
            })
            .collect();
        assert_eq!(
            listed,
            [
                (ImagePackSource::User, "", false),
                (ImagePackSource::Room, "", false),
                (ImagePackSource::Room, "cats", true),
                (ImagePackSource::Global, "dogs", true),
            ]
        );
    }

    const STICKER_URL: &str = "mxc://localhost/wave";

    /// The event [`sticker_info`] leads to, as raw JSON.
    async fn sticker_event(client: &Client, image: &ImagePackImageData) -> Value {
        let url = OwnedMxcUri::from(image.url.clone());
        let info = sticker_info(client, image, &url).await;
        let content = StickerEventContent::new(image_body(image), info, url);
        serde_json::to_value(content).unwrap_or_else(|error| panic!("serializing failed: {error}"))
    }

    /// A homeserver that has the sticker's file but would hang on serving it.
    async fn client_hanging_on_sticker() -> (Client, Requests) {
        routed_client(ROOM_ID, |line| {
            line.contains("/media/download/").then(|| Route {
                status: "200 OK",
                body: "GIF89a".to_owned(),
                delay: Duration::from_secs(3600),
            })
        })
        .await
    }

    async fn cache_sticker_file(client: &Client, file: &[u8]) {
        let request = MediaRequestParameters {
            source: MediaSource::Plain(OwnedMxcUri::from(STICKER_URL)),
            format: MediaFormat::File,
        };
        let stored = match client.media_store().lock().await {
            Ok(store) => {
                store
                    .add_media_content(&request, file.to_vec(), IgnoreMediaRetentionPolicy::No)
                    .await
            }
            Err(error) => panic!("locking the media store failed: {error}"),
        };
        if let Err(error) = stored {
            panic!("caching the sticker failed: {error}");
        }
    }

    fn assert_not_downloaded(requests: &Requests) {
        assert!(
            !requests
                .beyond_sync()
                .iter()
                .any(|line| line.contains("/media/download/")),
            "sending the sticker asked the homeserver for its file"
        );
    }

    fn undescribed_sticker() -> ImagePackImageData {
        ImagePackImageData {
            mime_type: None,
            ..image("wave", STICKER_URL)
        }
    }

    #[tokio::test]
    async fn a_sticker_takes_its_mimetype_from_the_pack() {
        let (client, requests) = client_hanging_on_sticker().await;
        cache_sticker_file(&client, b"GIF89a").await;

        let event = sticker_event(&client, &image("wave", STICKER_URL)).await;

        assert_eq!(event["info"]["mimetype"], "image/png");
        assert_not_downloaded(&requests);
    }

    #[tokio::test]
    async fn an_undescribed_sticker_gets_the_mimetype_of_its_cached_file() {
        let (client, requests) = client_hanging_on_sticker().await;
        cache_sticker_file(&client, b"GIF89a").await;

        let event = sticker_event(&client, &undescribed_sticker()).await;

        assert_eq!(event["info"]["mimetype"], "image/gif");
        assert_not_downloaded(&requests);
    }

    #[tokio::test]
    async fn an_undescribed_sticker_that_is_not_cached_goes_out_at_once_without_a_mimetype() {
        let (client, requests) = client_hanging_on_sticker().await;

        let event = sticker_event(&client, &undescribed_sticker()).await;

        assert_eq!(event["url"], STICKER_URL);
        assert!(event["info"].get("mimetype").is_none());
        assert_not_downloaded(&requests);
    }

    #[tokio::test]
    async fn a_sticker_of_an_unknown_type_is_still_sent() {
        let (client, _) = client_hanging_on_sticker().await;
        cache_sticker_file(&client, b"not an image").await;

        let event = sticker_event(&client, &undescribed_sticker()).await;

        assert_eq!(event["url"], STICKER_URL);
        assert!(event["info"].get("mimetype").is_none());
    }

    #[tokio::test]
    async fn an_uploaded_image_without_a_type_is_saved_as_what_it_was_uploaded_as() {
        let (client, requests) = routed_client(ROOM_ID, |line| {
            line.contains(USER_EMOTES).then(|| Route::ok(json!({})))
        })
        .await;
        let untyped = ImagePackImageData {
            mime_type: None,
            ..image("wave", "")
        };

        let uploaded = upload_image_to_user_pack_with(&client, untyped, vec![1], None).await;

        if let Err(error) = uploaded {
            panic!("uploading failed: {}", error.message);
        }
        let Some(pack) = requests.json_body(USER_EMOTES) else {
            panic!("the pack was not saved");
        };
        assert_eq!(pack["images"]["wave"]["info"]["mimetype"], "image/png");
    }

    #[tokio::test]
    async fn an_image_without_a_shortcode_is_refused_before_it_is_uploaded() {
        let (client, requests) = crate::client::testing::homeserver::recorded_client("PACK").await;

        let uploaded =
            upload_image_to_user_pack_with(&client, image("  ", ""), vec![1, 2, 3], None).await;

        assert_eq!(
            uploaded.err().map(|error| error.code),
            Some(crate::error::ErrorCode::Invalid)
        );
        assert!(
            !requests
                .beyond_sync()
                .iter()
                .any(|line| line.contains("/media/v3/upload")),
            "the refused image was uploaded"
        );
    }
}
