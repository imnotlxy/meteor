//! Message search through the homeserver's `/search`, for rooms the server
//! can read. Unlike the local search it is not limited to the history the
//! client loaded. One page is exactly one request, so its failure reaches the
//! caller as is and the search can resume from the same cursor.

use super::{Timelines, pagination::store_error};
use meteor_dto::{ChatMessageData, HubResult};
use meteor_rules::names::name_without_profile;
use meteor_timeline::project::search_result_to_chat_message;
use ruma::{
    OwnedRoomId, OwnedUserId, RoomId, UInt, UserId,
    api::client::{
        filter::RoomEventFilter,
        search::search_events::v3::{
            Categories, Criteria, EventContext, OrderBy, Request, ResultRoomEvents, SearchKeys,
            UserProfile,
        },
        state::get_state_event_for_key,
    },
    events::{StateEventType, room::member::RoomMemberEventContent},
};
use std::collections::{BTreeMap, HashMap};

/// One page of a search on the homeserver.
pub struct ServerSearchRequest {
    pub room_id: OwnedRoomId,
    pub query: String,
    pub senders: Vec<OwnedUserId>,
    pub limit: u32,
    pub next_batch: Option<String>,
}

/// What the caller makes of a result, for what the server can't filter by.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ServerSearchVerdict {
    Keep,
    Skip,
    /// Results come newest first, so none after this one matters.
    PassedRange,
}

/// The page of what passed. It can be empty with a cursor when the verdicts
/// dropped all of it.
#[derive(Default)]
pub struct ServerSearchPage {
    pub messages: Vec<ChatMessageData>,
    pub next_batch: Option<String>,
}

impl Timelines {
    /// An unknown state is taken for encrypted: the search term must not
    /// reach the server of a room that may be private to its members' devices.
    pub async fn server_can_read(&self, room_id: &RoomId) -> HubResult<bool> {
        let wanted = room_id.to_owned();
        self.inner
            .store
            .read(move |tx| {
                let knows_state = tx
                    .state_event(&wanted, &StateEventType::RoomCreate, "")?
                    .is_some();
                let is_encrypted = tx
                    .state_event(&wanted, &StateEventType::RoomEncryption, "")?
                    .is_some();
                Ok(knows_state && !is_encrypted)
            })
            .await
            .map_err(store_error)
    }

    pub async fn search_on_server(
        &self,
        request: ServerSearchRequest,
        verdict: impl Fn(&ChatMessageData) -> ServerSearchVerdict,
    ) -> HubResult<ServerSearchPage> {
        let room_id = request.room_id.clone();
        let response = self
            .inner
            .net
            .send(search_request(request))
            .await
            .map_err(|error| error.to_hub("Failed to search messages"))?;
        let room_events = response.search_categories.room_events;
        let next_batch = room_events.next_batch.clone();
        let (messages, passed_range) = self.messages_in(&room_id, room_events, verdict).await;
        Ok(ServerSearchPage {
            messages,
            next_batch: next_batch.filter(|_| !passed_range),
        })
    }

    async fn messages_in(
        &self,
        room_id: &RoomId,
        room_events: ResultRoomEvents,
        verdict: impl Fn(&ChatMessageData) -> ServerSearchVerdict,
    ) -> (Vec<ChatMessageData>, bool) {
        let mut messages = Vec::new();
        let mut senders = SenderProfiles::default();
        for result in room_events.results {
            let Some(event) = result.result else {
                continue;
            };
            let event = event.cast_ref_unchecked();
            let Some(sender_id) = event.get_field::<OwnedUserId>("sender").ok().flatten() else {
                continue;
            };
            let (name, avatar_url) = senders
                .resolve(self, room_id, &sender_id, &result.context.profile_info)
                .await;
            let Some(message) =
                search_result_to_chat_message(event, name, avatar_url, &self.inner.own_user_id)
            else {
                continue;
            };
            match verdict(&message) {
                ServerSearchVerdict::Keep => messages.push(message),
                ServerSearchVerdict::Skip => {}
                ServerSearchVerdict::PassedRange => return (messages, true),
            }
        }
        (messages, false)
    }

    /// A profile only decorates a result, so failing to get it is no reason
    /// to retry, nor to fail the page.
    async fn fetch_member_profile(
        &self,
        room_id: &RoomId,
        sender_id: &UserId,
    ) -> Option<(String, Option<String>)> {
        let request = get_state_event_for_key::v3::Request::new(
            room_id.to_owned(),
            StateEventType::RoomMember,
            sender_id.to_string(),
        );
        let response = self.inner.net.send(request).await.ok()?;
        let member = response
            .into_content()
            .deserialize_as_unchecked::<RoomMemberEventContent>()
            .ok()?;
        Some((
            member
                .displayname
                .unwrap_or_else(|| name_without_profile(sender_id)),
            member.avatar_url.as_ref().map(ToString::to_string),
        ))
    }
}

fn search_request(request: ServerSearchRequest) -> Request {
    search_request_of(
        Some(vec![request.room_id]),
        request.query,
        request.senders,
        request.limit,
        request.next_batch,
    )
}

/// Without `rooms` the server searches every room the user is in.
pub(super) fn search_request_of(
    rooms: Option<Vec<OwnedRoomId>>,
    query: String,
    senders: Vec<OwnedUserId>,
    limit: u32,
    next_batch: Option<String>,
) -> Request {
    let mut filter = RoomEventFilter::default();
    filter.rooms = rooms;
    filter.types = Some(vec!["m.room.message".to_owned()]);
    filter.limit = Some(UInt::from(limit.clamp(1, 50)));
    if !senders.is_empty() {
        filter.senders = Some(senders);
    }

    // No surrounding events, only the senders' profiles.
    let mut event_context = EventContext::new();
    event_context.before_limit = UInt::MIN;
    event_context.after_limit = UInt::MIN;
    event_context.include_profile = true;

    let mut criteria = Criteria::new(query);
    criteria.keys = Some(vec![SearchKeys::ContentBody]);
    criteria.filter = filter;
    criteria.order_by = Some(OrderBy::Recent);
    criteria.event_context = event_context;

    let mut categories = Categories::new();
    categories.room_events = Some(criteria);
    let mut search = Request::new(categories);
    search.next_batch = next_batch;
    search
}

/// Names and avatars of result senders, preferring what the server returned
/// with the results, then the members this device knows, then the sender's
/// own member event, then the bare user id. Not every server returns profiles
/// and member lists load lazily, so the member event is often all there is.
#[derive(Default)]
pub(super) struct SenderProfiles(HashMap<OwnedUserId, (String, Option<String>)>);

impl SenderProfiles {
    pub(super) async fn resolve(
        &mut self,
        timelines: &Timelines,
        room_id: &RoomId,
        sender_id: &UserId,
        returned: &BTreeMap<OwnedUserId, UserProfile>,
    ) -> (String, Option<String>) {
        if let Some(profile) = returned.get(sender_id)
            && let Some(name) = &profile.displayname
        {
            let resolved = (
                name.clone(),
                profile.avatar_url.as_ref().map(ToString::to_string),
            );
            self.0.insert(sender_id.to_owned(), resolved.clone());
            return resolved;
        }
        if let Some(known) = self.0.get(sender_id) {
            return known.clone();
        }
        let (wanted_room, wanted_user) = (room_id.to_owned(), sender_id.to_owned());
        let known_member = timelines
            .inner
            .store
            .read(move |tx| {
                Ok(tx.member(&wanted_room, &wanted_user)?.map(|member| {
                    (
                        member
                            .display_name
                            .unwrap_or_else(|| wanted_user.localpart().to_owned()),
                        member.avatar.as_ref().map(ToString::to_string),
                    )
                }))
            })
            .await
            .ok()
            .flatten();
        let member = match known_member {
            Some(member) => Some(member),
            None => timelines.fetch_member_profile(room_id, sender_id).await,
        };
        let resolved = member.unwrap_or_else(|| (sender_id.to_string(), None));
        self.0.insert(sender_id.to_owned(), resolved.clone());
        resolved
    }
}
