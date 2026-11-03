//! MSC2545 image packs: custom stickers and emoticons.
//!
//! Packs are read as raw JSON rather than through ruma's unstable types so
//! that unknown fields written by other clients survive our edits.

use super::{
    session::current_client,
    timeline::{TimelineTarget, ensure_timeline},
};
use crate::dto::{ImagePackData, ImagePackImageData, ImagePackSource};
use crate::error::{HubError, HubResult};
use matrix_sdk::{
    Client, Room,
    deserialized_responses::RawAnySyncOrStrippedState,
    ruma::{
        EventId, OwnedEventId, OwnedMxcUri, RoomId, UInt,
        events::{
            AnyGlobalAccountDataEventContent, AnyMessageLikeEventContent,
            GlobalAccountDataEventType, StateEventType,
            relation::{InReplyTo, Reply, Thread},
            room::{ImageInfo, message::Relation},
            sticker::{StickerEventContent, StickerEventContentWithoutRelation},
        },
        serde::Raw,
    },
};
use once_cell::sync::Lazy;
use serde_json::{Map, Value, json};
use tokio::sync::Mutex;

const USER_EMOTES: &str = "im.ponies.user_emotes";
const ROOM_EMOTES: &str = "im.ponies.room_emotes";
const EMOTE_ROOMS: &str = "im.ponies.emote_rooms";
const USER_PACK_ID: &str = "user";
const USAGE_STICKER: &str = "sticker";
const USAGE_EMOTICON: &str = "emoticon";

/// Account data edits are read-modify-write; two quick edits from this device
/// must not overwrite each other.
static ACCOUNT_DATA_EDIT: Lazy<Mutex<()>> = Lazy::new(|| Mutex::new(()));

pub async fn image_packs(room_id: Option<&str>) -> HubResult<Vec<ImagePackData>> {
    let client = current_client().await?;
    let user_pack = stored_account_data(&client, USER_EMOTES).await;
    let emote_rooms = stored_account_data(&client, EMOTE_ROOMS).await;
    collect_image_packs(&client, room_id, &user_pack, &emote_rooms).await
}

pub async fn send_sticker(
    target: TimelineTarget<'_>,
    image: ImagePackImageData,
    reply_to_event_id: Option<String>,
) -> HubResult<()> {
    let url = OwnedMxcUri::from(image.url.clone());
    if !url.is_valid() {
        return Err("Invalid sticker URL".into());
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
    let room_timeline = ensure_timeline(target)
        .await
        .ok_or_else(|| "Room timeline is not available".to_string())?;

    let mut content = StickerEventContent::new(image_body(&image), image_info(&image), url);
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
        return Err("Invalid image URL".into());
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
    RoomId::parse(pack_room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    let client = current_client().await?;
    let _edit = ACCOUNT_DATA_EDIT.lock().await;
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
    let _edit = ACCOUNT_DATA_EDIT.lock().await;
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
        .map(|room_id| {
            RoomId::parse(room_id)
                .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))
                .and_then(|room_id| {
                    client
                        .get_room(&room_id)
                        .ok_or_else(|| HubError::not_found("Room not found"))
                })
        })
        .transpose()?;
    if let Some(room) = current_room.as_ref() {
        let states = room
            .get_state_events(StateEventType::from(ROOM_EMOTES))
            .await
            .map_err(|error| HubError::sdk("Failed to read room image packs", &error))?;
        let room_name = room_display_name(room).await;
        for state in states {
            let Some((state_key, content)) = raw_state_key_and_content(&state) else {
                continue;
            };
            let is_enabled_globally = enabled_rooms
                .iter()
                .any(|(id, key)| id == room.room_id().as_str() && *key == state_key);
            let pack = parse_pack(
                &content,
                room_pack_origin(
                    room,
                    &room_name,
                    state_key,
                    ImagePackSource::Room,
                    is_enabled_globally,
                ),
            );
            if !pack.images.is_empty() {
                packs.push(pack);
            }
        }
    }

    for (pack_room_id, state_key) in enabled_rooms {
        if current_room
            .as_ref()
            .is_some_and(|room| room.room_id().as_str() == pack_room_id)
        {
            continue;
        }
        let Some(room) = RoomId::parse(&pack_room_id)
            .ok()
            .and_then(|room_id| client.get_room(&room_id))
        else {
            continue;
        };
        let Ok(Some(state)) = room
            .get_state_event(StateEventType::from(ROOM_EMOTES), &state_key)
            .await
        else {
            continue;
        };
        let Some((state_key, content)) = raw_state_key_and_content(&state) else {
            continue;
        };
        let room_name = room_display_name(&room).await;
        let pack = parse_pack(
            &content,
            room_pack_origin(&room, &room_name, state_key, ImagePackSource::Global, true),
        );
        if !pack.images.is_empty() {
            packs.push(pack);
        }
    }

    Ok(packs)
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

fn raw_state_key_and_content(state: &RawAnySyncOrStrippedState) -> Option<(String, Value)> {
    let json = match state {
        RawAnySyncOrStrippedState::Sync(raw) => raw.json().get(),
        RawAnySyncOrStrippedState::Stripped(raw) => raw.json().get(),
    };
    let mut event: Value = serde_json::from_str(json).ok()?;
    let state_key = event.get("state_key")?.as_str()?.to_string();
    Some((state_key, event.get_mut("content")?.take()))
}

async fn stored_account_data(client: &Client, event_type: &str) -> Value {
    client
        .account()
        .account_data_raw(GlobalAccountDataEventType::from(event_type))
        .await
        .ok()
        .flatten()
        .and_then(|raw| serde_json::from_str(raw.json().get()).ok())
        .unwrap_or_else(|| json!({}))
}

/// Edits start from the server copy: the store lags behind until the next
/// sync, and editing a stale copy would drop changes made elsewhere.
async fn fetched_account_data(client: &Client, event_type: &str) -> HubResult<Value> {
    let raw = client
        .account()
        .fetch_account_data(GlobalAccountDataEventType::from(event_type))
        .await
        .map_err(|error| HubError::sdk(&format!("Failed to load {event_type}"), &error))?;
    let value = raw
        .and_then(|raw| serde_json::from_str::<Value>(raw.json().get()).ok())
        .filter(Value::is_object)
        .unwrap_or_else(|| json!({}));
    Ok(value)
}

async fn save_account_data(client: &Client, event_type: &str, content: &Value) -> HubResult<()> {
    let raw = Raw::new(content)
        .map_err(|error| HubError::sdk(&format!("Failed to encode {event_type}"), &error))?
        .cast_unchecked::<AnyGlobalAccountDataEventContent>();
    client
        .account()
        .set_account_data_raw(GlobalAccountDataEventType::from(event_type), raw)
        .await
        .map(|_| ())
        .map_err(|error| HubError::sdk(&format!("Failed to save {event_type}"), &error))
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
        return Err("This image is already in your pack".into());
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
mod tests {
    use super::*;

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

    #[tokio::test]
    async fn an_image_without_a_shortcode_is_refused_before_it_is_uploaded() {
        let (client, requests) = crate::client::test_homeserver::recorded_client("PACK").await;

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
