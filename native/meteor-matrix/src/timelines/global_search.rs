//! What a search of every room at once asks of the timelines: which rooms
//! there are to search, a page of the homeserver's `/search` across them, and
//! a page of the messages this device holds, for when the server is not to be
//! asked. How these come together is in `search/global.rs`.

use super::index_source::{latest_version, standing_edits};
use super::pagination::store_error;
use super::server_search::search_request_of;
use super::{HitLoader, Timelines};
use crate::rooms::{is_known_clear, is_known_encrypted};
use meteor_dto::{ChatMessageData, HubResult};
use meteor_timeline::project::search_result_to_chat_message;
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedRoomId, OwnedUserId, RoomId, UserId,
    api::client::search::search_events::v3::UserProfile,
    events::{relation::RelationType, room::member::MembershipState},
};
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    sync::Arc,
};

/// The rooms the user is in, by who can search them: the index for the
/// encrypted ones, the homeserver or the store for the clear ones. A room it
/// is not known of which it is is in neither: its messages may be encrypted,
/// and the index is only for rooms known to be.
#[derive(Default)]
pub(crate) struct SearchableRooms {
    pub(crate) encrypted: Vec<OwnedRoomId>,
    pub(crate) clear: Arc<HashSet<OwnedRoomId>>,
}

/// A result and the room it is in.
#[derive(Clone)]
pub(crate) struct FoundInRoom {
    pub(crate) room_id: OwnedRoomId,
    pub(crate) message: ChatMessageData,
    /// The profiles the server sent along, until the sender has a name:
    /// finding one can take a request, which only results that get shown
    /// are worth. See [`Timelines::name_senders`].
    pub(crate) unnamed: Option<BTreeMap<OwnedUserId, UserProfile>>,
}

/// One page of a search on the homeserver, of one room or of all the user is
/// in.
pub(crate) struct AllRoomsSearchRequest {
    pub(crate) room: Option<OwnedRoomId>,
    pub(crate) query: String,
    pub(crate) senders: Vec<OwnedUserId>,
    pub(crate) limit: u32,
    pub(crate) next_batch: Option<String>,
}

/// What the server found, in its order.
#[derive(Default)]
pub(crate) struct AllRoomsSearchPage {
    pub(crate) found: Vec<FoundInRoom>,
    /// How many results the server sent, whatever became of them, in all and
    /// for each room that was kept.
    pub(crate) returned: usize,
    pub(crate) returned_in: HashMap<OwnedRoomId, usize>,
    pub(crate) next_batch: Option<String>,
}

/// Where a walk through the stored messages goes on.
#[derive(Clone, Debug)]
pub(crate) struct StoredPosition {
    ts: MilliSecondsSinceUnixEpoch,
    event_id: OwnedEventId,
}

impl StoredPosition {
    pub(crate) fn timestamp_millis(&self) -> i64 {
        self.ts.0.into()
    }
}

#[derive(Default)]
pub(crate) struct StoredMessagesPage {
    pub(crate) found: Vec<FoundInRoom>,
    /// `None` once every stored message was looked at.
    pub(crate) next: Option<StoredPosition>,
}

impl Timelines {
    pub(crate) async fn searchable_rooms(&self) -> HubResult<SearchableRooms> {
        self.inner
            .store
            .read(|tx| {
                let mut encrypted = Vec::new();
                let mut clear = HashSet::new();
                for room in tx.rooms()? {
                    if room.membership != MembershipState::Join {
                        continue;
                    }
                    if is_known_encrypted(tx, &room.room_id)? {
                        encrypted.push(room.room_id);
                    } else if is_known_clear(tx, &room.room_id)? {
                        clear.insert(room.room_id);
                    }
                }
                Ok(SearchableRooms {
                    encrypted,
                    clear: Arc::new(clear),
                })
            })
            .await
            .map_err(store_error)
    }

    /// Exactly one `/search` request, so that its failure reaches the caller
    /// as is. Results of rooms `keep_room` turns down and of ignored users
    /// are dropped.
    pub(crate) async fn search_all_rooms_on_server(
        &self,
        request: AllRoomsSearchRequest,
        loader: &HitLoader,
        keep_room: impl Fn(&RoomId) -> bool,
    ) -> HubResult<AllRoomsSearchPage> {
        let search = search_request_of(
            request.room.map(|room| vec![room]),
            request.query,
            request.senders,
            request.limit,
            request.next_batch,
        );
        let response = self
            .inner
            .net
            .send(search)
            .await
            .map_err(|error| error.to_hub("Failed to search messages"))?;
        let room_events = response.search_categories.room_events;
        let mut page = AllRoomsSearchPage {
            returned: room_events.results.len(),
            next_batch: room_events.next_batch,
            ..AllRoomsSearchPage::default()
        };
        for result in room_events.results {
            let Some(event) = result.result else {
                continue;
            };
            let event = event.cast_ref_unchecked();
            let Some(room_id) = event.get_field::<OwnedRoomId>("room_id").ok().flatten() else {
                continue;
            };
            if !keep_room(&room_id) {
                continue;
            }
            *page.returned_in.entry(room_id.clone()).or_default() += 1;
            let sender_id = event.get_field::<OwnedUserId>("sender").ok().flatten();
            if sender_id.is_none_or(|sender_id| loader.ignored.contains(&sender_id)) {
                continue;
            }
            let message =
                search_result_to_chat_message(event, String::new(), None, &self.inner.own_user_id);
            if let Some(message) = message {
                page.found.push(FoundInRoom {
                    room_id,
                    message,
                    unnamed: Some(result.context.profile_info),
                });
            }
        }
        Ok(page)
    }

    /// Looks at the next `limit` messages the store holds unencrypted, newest
    /// first, and hands back those of `rooms` that `matches` as they read
    /// now. The store has what this device loaded, so this finds nothing the
    /// user would have to page back for.
    pub(crate) async fn stored_messages_page(
        &self,
        rooms: Arc<HashSet<OwnedRoomId>>,
        after: Option<StoredPosition>,
        limit: u32,
        loader: &HitLoader,
        matches: impl Fn(&ChatMessageData) -> bool,
    ) -> HubResult<StoredMessagesPage> {
        let (candidates, next) = self
            .inner
            .store
            .read(move |tx| {
                let after = after
                    .as_ref()
                    .map(|after| (after.ts, after.event_id.as_ref()));
                let stored = tx.messages_newest_first(after, limit)?;
                let next = stored
                    .last()
                    .filter(|_| stored.len() >= limit as usize)
                    .map(|last| StoredPosition {
                        ts: last.ts,
                        event_id: last.event_id.clone(),
                    });
                let mut candidates = Vec::new();
                for message in stored {
                    let is_edit = message.rel_type == Some(RelationType::Replacement);
                    if is_edit
                        || message.redacted
                        || !rooms.contains(&message.room_id)
                        || !tx.event_stands(&message.room_id, &message.event_id)?
                    {
                        continue;
                    }
                    let edits = standing_edits(tx, &message.room_id, &message)?;
                    candidates.push((message, edits));
                }
                Ok((candidates, next))
            })
            .await
            .map_err(store_error)?;

        let rules = self.inner.rooms.rules();
        let mut found = Vec::new();
        for (stored, edits) in candidates {
            if loader.ignored.contains(&stored.sender) {
                continue;
            }
            let message = latest_version(&rules, &stored, &edits).and_then(|latest| {
                search_result_to_chat_message(&latest, String::new(), None, &self.inner.own_user_id)
            });
            if let Some(message) = message.filter(|message| matches(message)) {
                found.push(FoundInRoom {
                    room_id: stored.room_id,
                    message,
                    unnamed: Some(BTreeMap::new()),
                });
            }
        }
        Ok(StoredMessagesPage { found, next })
    }

    /// Gives the results that lack them their senders' names and avatars.
    pub(crate) async fn name_senders(&self, loader: &mut HitLoader, found: &mut [FoundInRoom]) {
        for result in found {
            let Some(returned) = result.unnamed.take() else {
                continue;
            };
            let Ok(sender_id) = UserId::parse(&result.message.sender_id) else {
                continue;
            };
            let (name, avatar_url) = loader
                .senders
                .entry(result.room_id.clone())
                .or_default()
                .resolve(self, &result.room_id, &sender_id, &returned)
                .await;
            result.message.sender_name = name;
            result.message.sender_avatar_url = avatar_url;
        }
    }
}
