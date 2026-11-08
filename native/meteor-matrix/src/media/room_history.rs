//! The room media grid: pages through the room's history with `/messages`,
//! independently of the live timeline, and keeps only image and video
//! messages.

use super::Media;
use crate::crypto::CryptoDriver;
use matrix_sdk_crypto::{DecryptionSettings, TrustRequirement};
use meteor_dto::{HubError, RoomMediaHistoryItemData, RoomMediaHistoryPageData};
use meteor_net::SendOptions;
use meteor_rules::{
    blurhash::media_blurhash,
    content::{media_source_json, visual_media},
    spoilers::media_spoiler_from_event_json,
};
use meteor_timeline::event::read_event;
use ruma::{
    RoomId, UInt, UserId,
    api::{
        Direction,
        client::{filter::RoomEventFilter, message::get_message_events},
    },
    events::{
        AnySyncMessageLikeEvent, AnySyncTimelineEvent, AnyTimelineEvent, SyncMessageLikeEvent,
        room::message::Relation,
    },
    serde::Raw,
};

const REQUEST_BATCH_SIZE: u32 = 100;
/// Bounds one call when the room is mostly text, so the grid can show what it
/// has and ask again instead of waiting on a long scan.
const MAX_REQUESTS_PER_PAGE: usize = 8;

impl Media {
    /// Loads media older than `from` (newest first), or the newest media
    /// when `from` is `None`. A missing `next_token` means the start of the
    /// room's visible history was reached.
    pub async fn room_media_history(
        &self,
        crypto: &CryptoDriver,
        room_id: &RoomId,
        from: Option<&str>,
        limit: u32,
    ) -> Result<RoomMediaHistoryPageData, HubError> {
        let limit = limit.clamp(1, 100) as usize;
        let mut items = Vec::new();
        let mut token = from.map(str::to_owned);
        for _ in 0..MAX_REQUESTS_PER_PAGE {
            let mut request =
                get_message_events::v3::Request::new(room_id.to_owned(), Direction::Backward);
            request.from.clone_from(&token);
            request.limit = UInt::from(REQUEST_BATCH_SIZE);
            request.filter = media_event_filter();
            let messages = self
                .inner
                .net
                .send_with(request, SendOptions::waiting_out_rate_limits())
                .await
                .map_err(|error| error.to_hub("Failed to load room media"))?;
            let own_user = crypto.machine().user_id().to_owned();
            for event in &messages.chunk {
                let plain = readable(crypto, room_id, event).await;
                items.extend(plain.and_then(|event| room_media_item(&event, &own_user)));
            }
            // Some servers answer the last page with an unchanged token
            // instead of omitting it, which would otherwise page forever.
            let is_stuck = messages.chunk.is_empty() && messages.end.as_deref() == token.as_deref();
            token = if is_stuck { None } else { messages.end };
            if token.is_none() || items.len() >= limit {
                break;
            }
        }
        Ok(RoomMediaHistoryPageData {
            items,
            next_token: token,
        })
    }
}

/// `event` as `room_media_item` can read it, if the keys for it are there.
async fn readable(
    crypto: &CryptoDriver,
    room_id: &RoomId,
    event: &Raw<AnyTimelineEvent>,
) -> Option<Raw<AnySyncTimelineEvent>> {
    if event.get_field::<String>("type").ok().flatten().as_deref() != Some("m.room.encrypted") {
        return Some(event.clone().cast_unchecked());
    }
    let settings = DecryptionSettings {
        sender_device_trust_requirement: TrustRequirement::Untrusted,
    };
    let decrypted = crypto
        .machine()
        .decrypt_room_event(event.cast_ref_unchecked(), room_id, &settings)
        .await
        .ok()?;
    Some(decrypted.event.cast_unchecked())
}

/// Encrypted events are requested too, since their type only becomes
/// `m.room.message` once decrypted.
fn media_event_filter() -> RoomEventFilter {
    let mut filter = RoomEventFilter::default();
    filter.types = Some(vec![
        "m.room.message".to_owned(),
        "m.room.encrypted".to_owned(),
    ]);
    filter
}

/// Redacted and undecryptable events, edits and other message types yield
/// `None`. Stickers are left out like in the image gallery: they are reactions
/// more than shared media.
fn room_media_item(
    raw: &Raw<AnySyncTimelineEvent>,
    own_user: &UserId,
) -> Option<RoomMediaHistoryItemData> {
    let Ok(AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(
        SyncMessageLikeEvent::Original(event),
    ))) = read_event(raw)
    else {
        return None;
    };
    if matches!(event.content.relates_to, Some(Relation::Replacement(_))) {
        return None;
    }

    let media = visual_media(&event.content.msgtype)?;
    let spoiler = media_spoiler_from_event_json(raw.json().get());
    Some(RoomMediaHistoryItemData {
        event_id: event.event_id.to_string(),
        kind: media.kind,
        source: media_source_json(media.source)?,
        thumbnail_source: media.thumbnail_source.and_then(media_source_json),
        blurhash: media_blurhash([raw], media.info_blurhash),
        width: media.width,
        height: media.height,
        duration_millis: media.duration_millis,
        file_name: media.file_name.to_owned(),
        mime_type: media.mime_type.map(str::to_owned),
        size: media.size,
        is_spoiler: spoiler.is_some(),
        spoiler_reason: spoiler.and_then(|spoiler| spoiler.reason),
        is_me: event.sender == own_user,
        timestamp_millis: event.origin_server_ts.get().into(),
    })
}

#[cfg(test)]
#[path = "room_history_tests.rs"]
mod tests;
