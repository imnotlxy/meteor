//! What a room shows before joining it: its summary, and the recent history
//! of a room that lets anyone read it. Nothing of it is stored, and no sync
//! connection hears of the room, so closing the preview leaves nothing
//! behind.

use super::rooms_discovery::routing_servers;
use super::support::{own_user, session_of, store_failure};
use crate::accounts::Account;
use crate::rooms::account::AccountView;
use crate::runtime::Session;
use meteor_dto::{
    ChatReadReceiptData, ChatReplyDetailsData, ChatThreadSummaryData, ErrorCode, HubError,
    RoomPreviewData,
};
use meteor_net::NetError;
use meteor_rules::text::trimmed_non_empty;
use meteor_timeline::aggregator::{Aggregator, RoomContext};
use meteor_timeline::event::{Encryption, StoredEvent};
use meteor_timeline::item::ItemId;
use meteor_timeline::project::{
    ItemDetails, Profile, Profiles, ProjectionContext, RoomMessagePermissions, project,
    thread_event_preview,
};
use ruma::{
    EventId, OwnedEventId, OwnedRoomId, OwnedUserId, RoomOrAliasId, UInt, UserId,
    api::client::{
        filter::{LazyLoadOptions, RoomEventFilter},
        message::get_message_events,
        room::get_summary,
    },
    events::{AnyStateEvent, AnySyncTimelineEvent, AnyTimelineEvent, StateEventType},
    room::RoomSummary,
    serde::Raw,
};
use std::collections::{BTreeSet, HashMap, HashSet};
use std::sync::Arc;

/// Enough to get a feel for the room without paging.
const HISTORY_LIMIT: u32 = 30;

/// The summary of the room at `room_id_or_alias`, and its recent history when
/// anyone may read it. A server that does not tell, or refuses to, leaves the
/// preview empty rather than failing it: the room can be joined all the same.
pub async fn preview_room(
    account: &Arc<Account>,
    room_id_or_alias: &str,
    via: &[String],
) -> Result<RoomPreviewData, HubError> {
    let address = RoomOrAliasId::parse(room_id_or_alias.trim())
        .map_err(|error| HubError::invalid(format!("Invalid room address: {error}")))?;
    let session = session_of(account)?;
    let mut servers = routing_servers(&address, via);
    if servers.is_empty() {
        servers.push(session.crypto.machine().user_id().server_name().to_owned());
    }
    let request = get_summary::v1::Request::new(address.clone(), servers);
    let summary = match session.send_until_answered(request).await {
        Ok(response) => response.summary,
        Err(error) if is_refusal(&error) => return Ok(RoomPreviewData::default()),
        Err(error) => return Err(error.to_hub("Failed to preview the room")),
    };
    let mut preview = summary_data(&summary);
    if shows_history(&summary) {
        preview.history = recent_history(&session, &summary.room_id).await?;
    }
    Ok(preview)
}

fn summary_data(summary: &RoomSummary) -> RoomPreviewData {
    RoomPreviewData {
        topic: trimmed_non_empty(summary.topic.as_deref()),
        joined_members: Some(summary.num_joined_members.into()),
        history: None,
    }
}

/// An encrypted room's history could only be read with keys the user gets
/// by joining, so it shows nothing but undecryptable messages before.
fn shows_history(summary: &RoomSummary) -> bool {
    summary.world_readable && summary.encryption.is_none()
}

/// The server's answer that the user may not have something, or that it has
/// no such thing to give, as opposed to not answering at all.
fn is_refusal(error: &NetError) -> bool {
    matches!(error, NetError::Api(_))
        && matches!(
            error.code(),
            ErrorCode::Forbidden
                | ErrorCode::NotFound
                | ErrorCode::Unsupported
                | ErrorCode::Invalid
        )
}

async fn recent_history(
    session: &Session,
    room_id: &OwnedRoomId,
) -> Result<Option<Vec<meteor_dto::ChatMessageData>>, HubError> {
    let mut request = get_message_events::v3::Request::backward(room_id.clone());
    request.limit = UInt::from(HISTORY_LIMIT);
    request.filter = RoomEventFilter::default();
    request.filter.lazy_load_options = LazyLoadOptions::Enabled {
        include_redundant_members: false,
    };
    let response = match session.send_until_answered(request).await {
        Ok(response) => response,
        Err(error) if is_refusal(&error) => return Ok(None),
        Err(error) => return Err(error.to_hub("Failed to load the room's history")),
    };
    let own_user_id = own_user(session)?;
    let ignored = ignored_users(session, &own_user_id).await?;
    Ok(Some(history_messages(
        &own_user_id,
        &ignored,
        &response.chunk,
        &response.state,
    )))
}

async fn ignored_users(
    session: &Session,
    own_user_id: &UserId,
) -> Result<BTreeSet<OwnedUserId>, HubError> {
    let user_id = own_user_id.to_owned();
    session
        .store
        .read(move |tx| Ok(AccountView::read(tx, &user_id)?.ignored.clone()))
        .await
        .map_err(store_failure)
}

/// The messages of a `/messages` page read backwards, oldest first, as the
/// room's timeline would show them: edits, deletions and reactions within
/// the page are applied, and replies in threads are left to their threads.
pub(super) fn history_messages(
    own_user_id: &UserId,
    ignored: &BTreeSet<OwnedUserId>,
    newest_first: &[Raw<AnyTimelineEvent>],
    state: &[Raw<AnyStateEvent>],
) -> Vec<meteor_dto::ChatMessageData> {
    let context = RoomContext {
        own_user_id,
        power_levels: None,
        push: None,
        hide_unknown_msgtypes: true,
        is_direct: false,
        ignored,
    };
    let mut aggregator = Aggregator::default();
    let mut order = Vec::with_capacity(newest_first.len());
    for raw in newest_first.iter().rev() {
        let raw: Raw<AnySyncTimelineEvent> = raw.clone().cast_unchecked();
        let Some(event_id) = raw.get_field::<OwnedEventId>("event_id").ok().flatten() else {
            continue;
        };
        if !is_in_thread(&raw) {
            order.push(event_id);
        }
        aggregator.apply(
            StoredEvent {
                raw,
                encryption: Encryption::Plain,
            },
            &context,
        );
    }
    let profiles = MemberProfiles::from_state(state, newest_first);
    let details = PageDetails {
        aggregator: &aggregator,
        context: &context,
        profiles: &profiles,
    };
    let projection = ProjectionContext {
        own_user_id,
        permissions: RoomMessagePermissions {
            can_redact_own: false,
            can_redact_others: false,
            can_send_room_message: false,
            can_pin: false,
            can_react: false,
        },
        pinned_event_ids: &HashSet::new(),
        send_queue_paused: false,
        profiles: &profiles,
        details: &details,
    };
    order
        .into_iter()
        .filter_map(|event_id| aggregator.item(&ItemId::Event(event_id), &context))
        .map(|item| project(&item, &projection))
        .collect()
}

fn is_in_thread(raw: &Raw<AnySyncTimelineEvent>) -> bool {
    raw.get_field::<serde_json::Value>("content")
        .ok()
        .flatten()
        .and_then(|content| {
            let rel_type = content.get("m.relates_to")?.get("rel_type")?;
            Some(rel_type.as_str()? == "m.thread")
        })
        .unwrap_or(false)
}

/// Names and avatars from the members the page brought along, and from the
/// page's own membership events for those it didn't.
struct MemberProfiles(HashMap<OwnedUserId, Profile>);

impl MemberProfiles {
    fn from_state(state: &[Raw<AnyStateEvent>], newest_first: &[Raw<AnyTimelineEvent>]) -> Self {
        let mut profiles = HashMap::new();
        let page_members = newest_first.iter().map(|raw| raw.cast_ref_unchecked());
        for raw in state.iter().chain(page_members) {
            let event_type = raw.get_field::<StateEventType>("type").ok().flatten();
            if event_type != Some(StateEventType::RoomMember) {
                continue;
            }
            let Some(user_id) = raw.get_field::<OwnedUserId>("state_key").ok().flatten() else {
                continue;
            };
            let content = raw
                .get_field::<serde_json::Value>("content")
                .ok()
                .flatten()
                .unwrap_or_default();
            let text = |key: &str| {
                content
                    .get(key)
                    .and_then(serde_json::Value::as_str)
                    .map(str::to_owned)
            };
            profiles.entry(user_id).or_insert(Profile {
                display_name: text("displayname"),
                avatar_url: text("avatar_url"),
            });
        }
        Self(profiles)
    }
}

impl Profiles for MemberProfiles {
    fn profile(&self, user_id: &UserId) -> Option<Profile> {
        self.0.get(user_id).cloned()
    }
}

/// Replies quote what the page holds; anything older can't be fetched
/// without joining.
struct PageDetails<'a> {
    aggregator: &'a Aggregator,
    context: &'a RoomContext<'a>,
    profiles: &'a MemberProfiles,
}

impl ItemDetails for PageDetails<'_> {
    fn reply_details(&self, event_id: &str) -> ChatReplyDetailsData {
        let item = EventId::parse(event_id)
            .ok()
            .and_then(|event_id| self.aggregator.item(&ItemId::Event(event_id), self.context));
        match item {
            Some(item) => ChatReplyDetailsData::Ready {
                preview: Box::new(thread_event_preview(&item, self.profiles)),
            },
            None => ChatReplyDetailsData::Error,
        }
    }

    fn thread_summary(&self, _: &EventId) -> Option<ChatThreadSummaryData> {
        None
    }

    fn read_receipts(&self, _: &EventId) -> Vec<ChatReadReceiptData> {
        Vec::new()
    }
}

#[cfg(test)]
#[path = "rooms_preview_tests.rs"]
mod tests;
