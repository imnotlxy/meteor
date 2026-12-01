//! Searches what a room's main timeline shows, going back in it as far as the
//! search may, for what no index or server can answer. Hit loading for the
//! search of the index lives here too, as it reads events the way a timeline
//! does.

use super::index_source::latest_version;
use super::pagination::{CARRIED_HISTORY_BATCH, OlderEnd, store_error};
use super::server_search::SenderProfiles;
use super::{TimelineTarget, Timelines, lock};
use crate::rooms::{account::AccountView, event_log::is_undecrypted};
use crate::search::MessageSearchCriteria;
use meteor_dto::{ChatMessageData, HubError, HubResult};
use meteor_store::StoredEvent;
use meteor_timeline::project::search_result_to_chat_message;
use ruma::{EventId, OwnedRoomId, OwnedUserId, RoomId, events::relation::RelationType};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use tokio_util::sync::CancellationToken;

const BACKFILL_BATCH: usize = 100;
const MIN_BACKWARDS_LIMIT: u32 = 100;
const MAX_BACKWARDS_LIMIT: u32 = 5000;

/// One page of a search of the timeline.
pub(crate) struct WindowSearch<'a> {
    room_id: &'a RoomId,
    criteria: &'a MessageSearchCriteria,
    anchor_message_id: Option<&'a str>,
    limit: usize,
    window: usize,
}

impl<'a> WindowSearch<'a> {
    pub(crate) fn new(
        room_id: &'a RoomId,
        criteria: &'a MessageSearchCriteria,
        anchor_message_id: Option<&'a str>,
        limit: u32,
        search_backwards_limit: u32,
    ) -> Self {
        let limit = limit.clamp(1, 50);
        let window = search_backwards_limit
            .max(limit)
            .clamp(MIN_BACKWARDS_LIMIT, MAX_BACKWARDS_LIMIT);
        Self {
            room_id,
            criteria,
            anchor_message_id,
            limit: limit as usize,
            window: window as usize,
        }
    }

    /// The newest matches before the anchor, and whether the searched part of
    /// the history already reaches back past the date range, so older history
    /// cannot match.
    fn results_in(&self, messages: &[ChatMessageData]) -> HubResult<(Vec<ChatMessageData>, bool)> {
        let search_start = messages.len().saturating_sub(self.window);
        let anchor = anchor_index(messages, self.anchor_message_id)?.unwrap_or(messages.len());
        let passed_date_range = messages
            .get(search_start)
            .is_some_and(|oldest| self.criteria.precedes_date_range(oldest));
        if anchor <= search_start {
            return Ok((Vec::new(), passed_date_range));
        }
        let results = messages[search_start..anchor]
            .iter()
            .rev()
            .filter(|message| self.criteria.matches(message))
            .take(self.limit)
            .cloned()
            .collect();
        Ok((results, passed_date_range))
    }
}

/// Where the anchor Dart names is shown, if it names one. An anchor that is
/// gone is reported rather than taken for the newest or the oldest message.
fn anchor_index(messages: &[ChatMessageData], anchor: Option<&str>) -> HubResult<Option<usize>> {
    let Some(anchor) = anchor else {
        return Ok(None);
    };
    messages
        .iter()
        .position(|message| message.id == anchor)
        .map(Some)
        .ok_or_else(|| HubError::not_found("The anchor message is no longer in the timeline"))
}

/// What the view says to a search of it.
struct WindowState {
    results: Vec<ChatMessageData>,
    passed_date_range: bool,
    loaded: usize,
    reached_start: bool,
}

impl Timelines {
    /// Goes back until the newest `limit` matches are found or the window is
    /// covered. The window counts both loaded messages and requested events,
    /// so history full of hidden events cannot make the search page back
    /// forever. Returns the matches and whether nothing further can match.
    pub(crate) async fn search_window(
        &self,
        search: &WindowSearch<'_>,
        cancel: &CancellationToken,
    ) -> HubResult<(Vec<ChatMessageData>, bool)> {
        let target = TimelineTarget::room(search.room_id);
        let opened = cancel
            .run_until_cancelled(self.ensure_view(&target))
            .await
            .transpose()?;
        if opened.is_none() {
            return Ok((Vec::new(), false));
        }
        let mut requested = 0;
        loop {
            let state = self.window_state(&target, search)?;
            if state.results.len() >= search.limit {
                return Ok((state.results, false));
            }
            let covered = state.loaded.max(requested);
            // Timestamps come from the senders' servers and can be out of
            // order, so this may miss an in-range message behind a skewed
            // older one; accepted so a date range never pages through all
            // older history.
            if state.passed_date_range || state.reached_start || covered >= search.window {
                return Ok((state.results, true));
            }
            let step = (search.window - covered).min(BACKFILL_BATCH);
            let stepped = cancel
                .run_until_cancelled(self.search_step(&target, step))
                .await;
            match stepped {
                Some(stepped) => requested += stepped?,
                None => return Ok((state.results, false)),
            }
        }
    }

    async fn ensure_view(&self, target: &TimelineTarget) -> HubResult<()> {
        if self.snapshot_of(target).is_none() {
            self.open(target).await?;
            self.close(target).await;
        }
        Ok(())
    }

    fn window_state(
        &self,
        target: &TimelineTarget,
        search: &WindowSearch<'_>,
    ) -> HubResult<WindowState> {
        let core = self.existing_core(&target.room_id);
        let core = core.as_ref().map(|core| lock(core));
        let Some(entry) = core.as_ref().and_then(|core| core.views.get(&target.key())) else {
            return Ok(WindowState {
                results: Vec::new(),
                passed_date_range: false,
                loaded: 0,
                reached_start: true,
            });
        };
        let messages = entry.view.messages();
        let (results, passed_date_range) = search.results_in(messages)?;
        Ok(WindowState {
            results,
            passed_date_range,
            loaded: messages.len(),
            reached_start: entry.reached_start,
        })
    }

    /// One step back, however little of it shows, in the turn of the
    /// timeline's other paging: the user going back at the same time gets
    /// in between. Returns how many events this asked the server for.
    async fn search_step(&self, target: &TimelineTarget, limit: usize) -> HubResult<usize> {
        let _foreground = self.foreground_work();
        self.with_paging(&target.key(), async |_| {
            self.close_gaps_of(target).await?;
            let revealed = self.reveal(target, limit).await?;
            match revealed.end {
                OlderEnd::Gap(gap) if !revealed.any_shows => {
                    let asked = u32::try_from(limit).unwrap_or(CARRIED_HISTORY_BATCH);
                    self.fill(&target.room_id, gap, asked).await?;
                    Ok(limit)
                }
                _ => Ok(0),
            }
        })
        .await
    }

    /// Reads what hits are shown with, for one search.
    pub(crate) async fn hit_loader(&self) -> HubResult<HitLoader> {
        let user_id = self.inner.own_user_id.clone();
        let ignored = self
            .inner
            .store
            .read(move |tx| Ok(AccountView::read(tx, &user_id)?.ignored.clone()))
            .await
            .map_err(store_error)?;
        Ok(HitLoader {
            ignored,
            senders: HashMap::new(),
        })
    }

    async fn stored_with_edits(
        &self,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> Option<(StoredEvent, Vec<StoredEvent>)> {
        let (wanted_room, wanted_event) = (room_id.to_owned(), event_id.to_owned());
        self.inner
            .store
            .read(move |tx| {
                let Some(message) = tx.event(&wanted_room, &wanted_event)? else {
                    return Ok(None);
                };
                if message.redacted || !tx.event_stands(&wanted_room, &wanted_event)? {
                    return Ok(None);
                }
                let mut edits = Vec::new();
                let related = tx.related_events(
                    &wanted_room,
                    &wanted_event,
                    Some(&RelationType::Replacement),
                )?;
                for edit in related {
                    if tx.event_stands(&wanted_room, &edit.event_id)? {
                        edits.push(edit);
                    }
                }
                Ok(Some((message, edits)))
            })
            .await
            .ok()
            .flatten()
    }
}

/// See [`Timelines::hit_loader`].
pub(crate) struct HitLoader {
    pub(super) ignored: BTreeSet<OwnedUserId>,
    /// By room, as a name is the one its bearer has there.
    pub(super) senders: HashMap<OwnedRoomId, SenderProfiles>,
}

impl HitLoader {
    /// The message as it reads now, from the store or else the server. `None`
    /// for one that can't show.
    pub(crate) async fn load(
        &mut self,
        timelines: &Timelines,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> Option<ChatMessageData> {
        let (mut message, sender) = self.load_unnamed(timelines, room_id, event_id).await?;
        let (name, avatar_url) = self
            .senders
            .entry(room_id.to_owned())
            .or_default()
            .resolve(timelines, room_id, &sender, &BTreeMap::new())
            .await;
        message.sender_name = name;
        message.sender_avatar_url = avatar_url;
        Some(message)
    }

    /// [`Self::load`] without the name and avatar of the sender, which is
    /// handed back for whoever finds them.
    pub(crate) async fn load_unnamed(
        &self,
        timelines: &Timelines,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> Option<(ChatMessageData, OwnedUserId)> {
        timelines.fetch_event_if_missing(room_id, event_id).await;
        let (message, edits) = timelines.stored_with_edits(room_id, event_id).await?;
        if is_undecrypted(&message) || self.ignored.contains(&message.sender) {
            return None;
        }
        let rules = timelines.inner.rooms.rules();
        let latest = latest_version(&rules, &message, &edits)?;
        let own_user_id = &timelines.inner.own_user_id;
        let unnamed = search_result_to_chat_message(&latest, String::new(), None, own_user_id)?;
        Some((unnamed, message.sender))
    }
}
