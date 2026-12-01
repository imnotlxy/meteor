//! Pages of the images in a room's main timeline, which the gallery swipes
//! through. Going back pages the timeline itself, so what the gallery reached
//! also shows in the chat behind it.

use super::{TimelineTarget, Timelines};
use crate::error::{OpError, OpResult};
use meteor_dto::{RoomMediaItemData, RoomMediaPageData, RoomMediaPageDirection};
use meteor_timeline::snapshot::{SnapshotItem, TimelineSnapshot};
use ruma::RoomId;
use serde::Deserialize;
use serde::de::IgnoredAny;
use std::sync::Arc;

const MAX_ITEMS: u32 = 100;
const EVENTS_PER_BATCH: u32 = 100;
/// A long room without images would otherwise be paged to its start for one
/// answer. The gallery asks again when the user reaches the end of the page.
const MAX_BATCHES: u8 = 12;

/// What an item of a snapshot has to say about its image.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ShownItem {
    content: ShownContent,
    #[serde(default)]
    is_me: bool,
    timestamp_millis: i64,
}

/// Stickers and the rest stay out of the gallery.
#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
enum ShownContent {
    Image {
        image: ShownImage,
        spoiler: Option<IgnoredAny>,
    },
    #[serde(other)]
    Other,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ShownImage {
    source: String,
    thumbnail_source: Option<String>,
    blurhash: Option<String>,
    width: Option<u32>,
    height: Option<u32>,
    file_name: Option<String>,
    mime_type: Option<String>,
    size: Option<u64>,
}

fn media_item(item: &SnapshotItem) -> Option<RoomMediaItemData> {
    let shown: ShownItem = serde_json::from_slice(&item.encoded).ok()?;
    let ShownContent::Image { image, spoiler } = shown.content else {
        return None;
    };
    Some(RoomMediaItemData {
        message_id: item.message_id.clone(),
        image_source: image.source,
        image_thumbnail_source: image.thumbnail_source,
        image_blurhash: image.blurhash,
        image_width: image.width,
        image_height: image.height,
        image_file_name: image.file_name,
        image_mime_type: image.mime_type,
        image_size: image.size,
        is_spoiler: spoiler.is_some(),
        is_me: shown.is_me,
        timestamp_millis: shown.timestamp_millis,
    })
}

fn anchor_index(snapshot: &TimelineSnapshot, anchor: Option<&str>) -> OpResult<Option<usize>> {
    let Some(anchor) = anchor else {
        return Ok(None);
    };
    snapshot
        .items
        .iter()
        .position(|item| item.message_id == anchor)
        .map(Some)
        .ok_or_else(|| OpError::not_found("The anchor message is no longer in the timeline"))
}

fn items_before(
    snapshot: &TimelineSnapshot,
    anchor: Option<&str>,
    limit: usize,
) -> OpResult<Vec<RoomMediaItemData>> {
    let end = anchor_index(snapshot, anchor)?.unwrap_or(snapshot.items.len());
    let mut items: Vec<_> = snapshot.items[..end]
        .iter()
        .rev()
        .filter_map(|item| media_item(item))
        .take(limit)
        .collect();
    items.reverse();
    Ok(items)
}

fn items_after(
    snapshot: &TimelineSnapshot,
    anchor: Option<&str>,
    limit: usize,
) -> OpResult<Vec<RoomMediaItemData>> {
    let start = anchor_index(snapshot, anchor)?.map_or(0, |index| index + 1);
    Ok(snapshot.items[start..]
        .iter()
        .filter_map(|item| media_item(item))
        .take(limit)
        .collect())
}

impl Timelines {
    /// The images next to `anchor`, oldest first. Without an anchor, those at
    /// the end the direction leads away from.
    pub async fn room_media_page(
        &self,
        room_id: &RoomId,
        anchor: Option<&str>,
        direction: RoomMediaPageDirection,
        limit: u32,
    ) -> OpResult<RoomMediaPageData> {
        let target = TimelineTarget::room(room_id);
        let limit = limit.clamp(1, MAX_ITEMS) as usize;
        if self.snapshot_of(&target).is_none() {
            self.open(&target).await?;
            self.close(&target).await;
        }
        match direction {
            RoomMediaPageDirection::Newer => {
                let items =
                    self.read_page(&target, |snapshot| items_after(snapshot, anchor, limit))?;
                let reached_boundary = items.len() < limit;
                Ok(RoomMediaPageData {
                    items,
                    reached_boundary,
                })
            }
            RoomMediaPageDirection::Older => self.page_older(&target, anchor, limit).await,
        }
    }

    async fn page_older(
        &self,
        target: &TimelineTarget,
        anchor: Option<&str>,
        limit: usize,
    ) -> OpResult<RoomMediaPageData> {
        let read = |snapshot: &TimelineSnapshot| items_before(snapshot, anchor, limit);
        for _ in 0..MAX_BATCHES {
            let items = self.read_page(target, read)?;
            if items.len() >= limit {
                return Ok(RoomMediaPageData {
                    items,
                    reached_boundary: false,
                });
            }
            if self.load_previous(target, EVENTS_PER_BATCH).await? {
                return Ok(RoomMediaPageData {
                    items: self.read_page(target, read)?,
                    reached_boundary: true,
                });
            }
        }
        Ok(RoomMediaPageData {
            items: self.read_page(target, read)?,
            reached_boundary: false,
        })
    }

    pub(super) fn snapshot_of(&self, target: &TimelineTarget) -> Option<Arc<TimelineSnapshot>> {
        self.inner.sink.snapshots.current(&target.key())
    }

    fn read_page(
        &self,
        target: &TimelineTarget,
        read: impl FnOnce(&TimelineSnapshot) -> OpResult<Vec<RoomMediaItemData>>,
    ) -> OpResult<Vec<RoomMediaItemData>> {
        self.snapshot_of(target)
            .map_or_else(|| Ok(Vec::new()), |snapshot| read(&snapshot))
    }
}
