//! MSC4278 media preview settings: whether the timeline shows images and
//! videos before the user asks for them, and whether invites show avatars.
//!
//! Element X reads `m.media_preview_config` and falls back to the unstable
//! `io.element.msc4278.media_preview_config` it writes; Element Web reads and
//! writes only the unstable name. Both read the same content in room account
//! data as an override of the global one, field by field.

use super::state;
use meteor_dto::{MediaPreviewConfigData, MediaPreviewsData};
use meteor_store::{ReadTx, StoreError};
use ruma::{
    RoomId,
    events::{
        GlobalAccountDataEventType, RoomAccountDataEventType, StateEventType,
        room::join_rules::{JoinRule, RoomJoinRulesEventContent},
    },
};
use serde_json::Value;

pub const MEDIA_PREVIEW_CONFIG: &str = "m.media_preview_config";
pub const UNSTABLE_MEDIA_PREVIEW_CONFIG: &str = "io.element.msc4278.media_preview_config";

/// Stable first: the unstable copy only counts while there is no stable one.
pub const MEDIA_PREVIEW_CONFIG_TYPES: [&str; 2] =
    [MEDIA_PREVIEW_CONFIG, UNSTABLE_MEDIA_PREVIEW_CONFIG];

const MEDIA_PREVIEWS_FIELD: &str = "media_previews";
const INVITE_AVATARS_FIELD: &str = "invite_avatars";

/// What one event says. A field that is missing or holds a value this client
/// does not know says nothing, and the next level decides, as in Element.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MediaPreviewConfig {
    pub media_previews: Option<MediaPreviewsData>,
    pub hides_invite_avatars: Option<bool>,
}

impl MediaPreviewConfig {
    pub fn of_content(content: &Value) -> Self {
        let field = |name: &str| content.get(name).and_then(Value::as_str);
        Self {
            media_previews: match field(MEDIA_PREVIEWS_FIELD) {
                Some("on") => Some(MediaPreviewsData::On),
                Some("private") => Some(MediaPreviewsData::Private),
                Some("off") => Some(MediaPreviewsData::Off),
                _ => None,
            },
            hides_invite_avatars: match field(INVITE_AVATARS_FIELD) {
                Some("on") => Some(false),
                Some("off") => Some(true),
                _ => None,
            },
        }
    }

    /// `self` overrides `fallback` where it says anything.
    pub fn over(self, fallback: Self) -> Self {
        Self {
            media_previews: self.media_previews.or(fallback.media_previews),
            hides_invite_avatars: self.hides_invite_avatars.or(fallback.hides_invite_avatars),
        }
    }

    /// Element's defaults: previews everywhere, avatars in invites.
    pub fn applied(self) -> MediaPreviewConfigData {
        MediaPreviewConfigData {
            media_previews: self.media_previews.unwrap_or_default(),
            hides_invite_avatars: self.hides_invite_avatars.unwrap_or(false),
        }
    }

    /// Writes what `self` says into `content`, keeping every other field.
    pub fn write_into(self, content: &mut Value) {
        if !content.is_object() {
            *content = Value::Object(serde_json::Map::new());
        }
        let Some(fields) = content.as_object_mut() else {
            return;
        };
        if let Some(previews) = self.media_previews {
            let value = match previews {
                MediaPreviewsData::On => "on",
                MediaPreviewsData::Private => "private",
                MediaPreviewsData::Off => "off",
            };
            fields.insert(MEDIA_PREVIEWS_FIELD.to_owned(), value.into());
        }
        if let Some(hides) = self.hides_invite_avatars {
            let value = if hides { "off" } else { "on" };
            fields.insert(INVITE_AVATARS_FIELD.to_owned(), value.into());
        }
    }
}

fn content_of(raw: &ruma::serde::Raw<impl Sized>) -> Value {
    raw.get_field::<Value>("content")
        .ok()
        .flatten()
        .unwrap_or(Value::Null)
}

/// The account's own settings, from what sync stored.
pub fn global(tx: &ReadTx<'_>) -> Result<MediaPreviewConfig, StoreError> {
    for name in MEDIA_PREVIEW_CONFIG_TYPES {
        if let Some(raw) = tx.account_data(&GlobalAccountDataEventType::from(name))? {
            return Ok(MediaPreviewConfig::of_content(&content_of(&raw)));
        }
    }
    Ok(MediaPreviewConfig::default())
}

fn of_room(tx: &ReadTx<'_>, room_id: &RoomId) -> Result<MediaPreviewConfig, StoreError> {
    for name in MEDIA_PREVIEW_CONFIG_TYPES {
        let event_type = RoomAccountDataEventType::from(name);
        if let Some(raw) = tx.room_account_data(room_id, &event_type)? {
            return Ok(MediaPreviewConfig::of_content(&content_of(&raw)));
        }
    }
    Ok(MediaPreviewConfig::default())
}

/// Element X's reading of "private": every join rule that keeps strangers
/// out, so direct chats too. A room whose rule is not known counts as public.
fn is_private(join_rule: Option<&JoinRule>) -> bool {
    matches!(
        join_rule,
        Some(
            JoinRule::Invite
                | JoinRule::Knock
                | JoinRule::Restricted(_)
                | JoinRule::KnockRestricted(_)
        )
    )
}

/// Whether an invite to the room shows no avatar, its own setting over the
/// account's. Only asked of rooms the user is invited to.
pub fn hides_invite_avatar(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    global: MediaPreviewConfig,
) -> Result<bool, StoreError> {
    Ok(of_room(tx, room_id)?
        .over(global)
        .applied()
        .hides_invite_avatars)
}

/// Whether others' images and videos in the room show before the user asks
/// for them; the user's own always do.
pub fn shows_media_previews(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    global: MediaPreviewConfig,
) -> Result<bool, StoreError> {
    let applied = of_room(tx, room_id)?.over(global).applied();
    Ok(match applied.media_previews {
        MediaPreviewsData::On => true,
        MediaPreviewsData::Off => false,
        MediaPreviewsData::Private => {
            let join_rules = state::content::<RoomJoinRulesEventContent>(
                tx,
                room_id,
                &StateEventType::RoomJoinRules,
                "",
            )?;
            is_private(join_rules.as_ref().map(|content| &content.join_rule))
        }
    })
}
