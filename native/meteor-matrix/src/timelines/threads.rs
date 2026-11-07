//! The list of a room's threads, as `/threads` pages it.
//!
//! A page says how a thread stood when the server answered. What came since
//! is in the store, and is worked out whenever the list is read: replies newer
//! than the newest the server knew of count on top of its count, and those it
//! counted that were redacted since come off it. The list keeps its order and
//! takes in no new threads until it is reloaded.
//!
//! A count only means something with how far it goes, so the two always come
//! from one snapshot. Synapse bundles both. Continuwuity bundles neither the
//! ID nor the time of the latest reply and never lowers its count, so there
//! the replies are listed instead, see [`ListedReplies`].

use super::{
    Timelines, lock,
    pagination::{ids_of, store_error},
};
use crate::rooms::event_log;
use futures_util::{
    FutureExt, StreamExt,
    future::{BoxFuture, Shared, join_all},
    stream::FuturesUnordered,
};
use meteor_dto::{HubResult, RoomThreadData, RoomThreadsPageData, ThreadEventPreviewData};
use meteor_store::{ReadTx, StoreError, ThreadCountRow};
use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedRoomId, RoomId,
    api::{
        Direction,
        client::{relations::get_relating_events_with_rel_type, threads::get_threads},
    },
    events::{AnySyncTimelineEvent, relation::RelationType},
    serde::Raw,
    uint,
};
use serde::Deserialize;
use std::{
    collections::{HashMap, HashSet},
    sync::Arc,
};
use tokio::sync::{Mutex as AsyncMutex, mpsc};

/// A room's list. Requests go one at a time, as a reload clears what another
/// request is about to read.
#[derive(Default)]
struct ThreadList {
    next_batch: Option<String>,
    end_reached: bool,
    threads: Vec<ListedThread>,
    /// Latest replies on their way, which whoever else needs them joins.
    fills: HashMap<OwnedEventId, ReplyFill>,
    /// Which load of the list this is, as a fill outliving a reload must not
    /// write to the thread of the same root in the new list.
    generation: u64,
}

type ReplyFill = Shared<BoxFuture<'static, Option<Fill>>>;

#[derive(Clone)]
struct ListedThread {
    root: OwnedEventId,
    latest: Option<OwnedEventId>,
    num_replies: u32,
    /// How far `num_replies` goes. Unknown as long as the server only gave
    /// the content of the latest reply, until that reply is fetched.
    counted: Option<Counted>,
}

/// The replies `num_replies` took in.
#[derive(Clone, Copy)]
struct Counted {
    until: MilliSecondsSinceUnixEpoch,
    /// Redacted before the count, which so left them out.
    redacted: u64,
}

impl Counted {
    fn at(
        tx: &ReadTx<'_>,
        room_id: &RoomId,
        root: &EventId,
        until: MilliSecondsSinceUnixEpoch,
    ) -> Result<Self, StoreError> {
        let redacted = tx.thread_redacted_until(room_id, root, until)?;
        Ok(Self { until, redacted })
    }
}

/// A reply fetched for a thread the list has none to show of.
#[derive(Clone)]
struct LatestReply {
    event_id: OwnedEventId,
    preview: Option<ThreadEventPreviewData>,
}

/// What a fill found. A thread whose count goes by nothing also gets a new
/// count, as the one the page gave says nothing of the replies now known.
#[derive(Clone)]
struct Fill {
    latest: LatestReply,
    listed: Option<Arc<ListedReplies>>,
}

/// The replies of a thread as `/relations` lists them, from the newest of its
/// first page back. Later pages go on from that page, so replies sent in the
/// meantime stay out however busy the thread is, and come on top by their
/// time. Redacted replies are not listed, which makes this the count too.
struct ListedReplies {
    replies: Vec<OwnedEventId>,
    latest: OwnedEventId,
    until: MilliSecondsSinceUnixEpoch,
}

impl ListedReplies {
    /// Those a redaction seen since being listed has not taken away.
    fn standing(&self, tx: &ReadTx<'_>, room_id: &RoomId) -> Result<u64, StoreError> {
        let mut standing = 0;
        for reply in &self.replies {
            standing += u64::from(tx.event_stands(room_id, reply)?);
        }
        Ok(standing)
    }
}

/// A thread's size and how far it goes, as of one moment.
enum ThreadSnapshot {
    Stated {
        count: u64,
        until: MilliSecondsSinceUnixEpoch,
        /// When the replies known as redacted before asking were sent. Only
        /// those are sure to be out of `count`: one seen later may be news
        /// to the answer.
        redacted_before: Vec<MilliSecondsSinceUnixEpoch>,
    },
    Listed(ListedReplies),
}

impl ThreadSnapshot {
    fn row(
        self,
        tx: &ReadTx<'_>,
        room_id: &RoomId,
        root: &EventId,
    ) -> Result<ThreadCountRow, StoreError> {
        let (replies, until, redacted) = match self {
            Self::Stated {
                count,
                until,
                redacted_before,
            } => {
                let before = redacted_before.iter().filter(|ts| **ts <= until);
                (count, until, before.count() as u64)
            }
            Self::Listed(listed) => {
                let redacted = tx.thread_redacted_until(room_id, root, listed.until)?;
                (listed.standing(tx, room_id)?, listed.until, redacted)
            }
        };
        Ok(ThreadCountRow {
            room_id: room_id.to_owned(),
            thread_root: root.to_owned(),
            replies,
            until: Some(until),
            redacted,
        })
    }
}

#[derive(Default)]
pub(super) struct ThreadLists(HashMap<OwnedRoomId, Arc<AsyncMutex<ThreadList>>>);

impl ThreadLists {
    fn of(&mut self, room_id: &RoomId) -> Arc<AsyncMutex<ThreadList>> {
        self.0.entry(room_id.to_owned()).or_default().clone()
    }
}

#[derive(Deserialize)]
struct RootHead {
    unsigned: Option<RootUnsigned>,
}

#[derive(Deserialize)]
struct RootUnsigned {
    #[serde(rename = "m.relations")]
    relations: Option<RootRelations>,
}

#[derive(Deserialize)]
struct RootRelations {
    #[serde(rename = "m.thread")]
    thread: Option<RootThread>,
}

#[derive(Deserialize)]
struct RootThread {
    count: Option<u32>,
    latest_event: Option<Raw<AnySyncTimelineEvent>>,
}

fn thread_of(root: &Raw<AnySyncTimelineEvent>) -> Option<RootThread> {
    root.deserialize_as_unchecked::<RootHead>()
        .ok()?
        .unsigned?
        .relations?
        .thread
}

impl Timelines {
    /// The room's threads in the homeserver's order, by latest activity.
    /// Without `load_more` the list is reloaded from the start.
    pub async fn room_threads(
        &self,
        room_id: &RoomId,
        load_more: bool,
    ) -> HubResult<RoomThreadsPageData> {
        let list = lock(&self.inner.thread_lists).of(room_id);
        let (threads, end_reached, generation) = {
            let mut list = list.lock().await;
            if !load_more {
                *list = ThreadList {
                    generation: list.generation + 1,
                    ..ThreadList::default()
                };
            }
            if !list.end_reached {
                self.load_thread_page(room_id, &mut list).await?;
            }
            (list.threads.clone(), list.end_reached, list.generation)
        };
        let shown = self.threads_as_shown(room_id, threads).await?;
        let threads = self
            .with_latest_replies(room_id, &list, generation, shown)
            .await;
        Ok(RoomThreadsPageData {
            threads,
            end_reached,
        })
    }

    /// Fills in what the list has no latest reply of. That goes to the
    /// network, which the next request need not wait for.
    async fn with_latest_replies(
        &self,
        room_id: &RoomId,
        list: &AsyncMutex<ThreadList>,
        generation: u64,
        shown: Vec<ShownThread>,
    ) -> Vec<RoomThreadData> {
        let fills: Vec<_> = {
            let mut list = list.lock().await;
            shown
                .iter()
                .map(|thread| {
                    thread
                        .needs_latest_reply
                        .then(|| self.fill_of(&mut list, room_id, thread))
                })
                .collect()
        };
        let fetched = join_all(fills.into_iter().map(|fill| async move {
            match fill {
                Some(fill) => fill.await,
                None => None,
            }
        }))
        .await;
        let recounted = self
            .remember_fills(room_id, list, generation, &shown, &fetched)
            .await;
        let threads = shown.into_iter().zip(fetched);
        threads
            .map(|(thread, fetched)| RoomThreadData {
                num_replies: recounted
                    .get(&thread.root_id)
                    .copied()
                    .unwrap_or(thread.num_replies),
                root: thread.root,
                latest_reply: match fetched {
                    Some(fetched) => fetched.latest.preview,
                    None => thread.latest_reply,
                },
            })
            .collect()
    }

    fn fill_of(&self, list: &mut ThreadList, room_id: &RoomId, thread: &ShownThread) -> ReplyFill {
        let (this, room_id) = (self.clone(), room_id.to_owned());
        let (root, uncounted) = (thread.root_id.clone(), thread.uncounted);
        list.fills
            .entry(thread.root_id.clone())
            .or_insert_with(|| {
                async move { this.fill_thread(&room_id, &root, uncounted).await }
                    .boxed()
                    .shared()
            })
            .clone()
    }

    async fn fill_thread(&self, room_id: &RoomId, root: &EventId, uncounted: bool) -> Option<Fill> {
        if !uncounted {
            let latest = self.fetch_latest_reply(room_id, root).await?;
            return Some(Fill {
                latest,
                listed: None,
            });
        }
        let listed = self.list_replies(room_id, root).await?;
        let latest = self.latest_reply(room_id, listed.latest.clone()).await?;
        Some(Fill {
            latest,
            listed: Some(Arc::new(listed)),
        })
    }

    /// What was fetched is not asked for again until the thread changes.
    /// What failed gets its next chance when the list is next read. Gives the
    /// count of each thread that got a new one.
    async fn remember_fills(
        &self,
        room_id: &RoomId,
        list: &AsyncMutex<ThreadList>,
        generation: u64,
        shown: &[ShownThread],
        fetched: &[Option<Fill>],
    ) -> HashMap<OwnedEventId, u32> {
        let filled: Vec<_> = shown.iter().zip(fetched).collect();
        let asked = filled
            .iter()
            .filter(|(thread, _)| thread.needs_latest_reply);
        if asked.clone().next().is_none() {
            return HashMap::new();
        }
        let listed: Vec<_> = filled
            .iter()
            .filter_map(|(thread, fetched)| {
                let listed = fetched.as_ref()?.listed.clone()?;
                Some((thread.root_id.clone(), listed))
            })
            .collect();
        let read_room = room_id.to_owned();
        let recounted = self
            .inner
            .store
            .read(move |tx| {
                let recounted = listed.into_iter().map(|(root, listed)| {
                    let recount = Recount::of(tx, &read_room, &root, &listed)?;
                    Ok((root, recount))
                });
                recounted.collect::<Result<HashMap<_, _>, StoreError>>()
            })
            .await;
        let Ok(recounted) = recounted else {
            return HashMap::new();
        };
        let mut list = list.lock().await;
        if list.generation == generation {
            for (thread, fetched) in asked {
                list.fills.remove(&thread.root_id);
                let Some(fetched) = fetched else { continue };
                let mut threads = list.threads.iter_mut();
                let Some(listed) = threads.find(|listed| listed.root == thread.root_id) else {
                    continue;
                };
                listed.latest = Some(fetched.latest.event_id.clone());
                if let Some(recount) = recounted.get(&thread.root_id) {
                    listed.num_replies = recount.num_replies;
                    listed.counted = Some(recount.counted);
                }
            }
        }
        let shown = recounted.into_iter();
        shown.map(|(root, recount)| (root, recount.shown)).collect()
    }

    async fn load_thread_page(&self, room_id: &RoomId, list: &mut ThreadList) -> HubResult<()> {
        let mut request = get_threads::v1::Request::new(room_id.to_owned());
        request.from = list.next_batch.clone();
        let response = self
            .inner
            .net
            .send(request)
            .await
            .map_err(|error| error.to_hub("Failed to load threads"))?;
        let roots: Vec<Raw<AnySyncTimelineEvent>> = response
            .chunk
            .into_iter()
            .map(Raw::cast_unchecked)
            .collect();
        let latest: Vec<_> = roots
            .iter()
            .filter_map(|root| thread_of(root)?.latest_event)
            .collect();
        self.store_events(room_id, &roots).await?;
        self.store_events(room_id, &latest).await?;
        let read_room = room_id.to_owned();
        let listed = self
            .inner
            .store
            .read(move |tx| {
                let readable = roots.iter().filter_map(|root| {
                    let event = event_log::stored_event(&read_room, root)?;
                    Some((event.event_id, thread_of(root)))
                });
                readable
                    .map(|(root, summary)| listed_thread(tx, &read_room, root, summary))
                    .collect::<Result<Vec<_>, _>>()
            })
            .await
            .map_err(store_error)?;
        list.threads.extend(listed);
        list.end_reached = response.next_batch.is_none();
        list.next_batch = response.next_batch;
        Ok(())
    }

    /// What of `threads` shows, as they stand now: a root that's hidden takes
    /// its thread along.
    async fn threads_as_shown(
        &self,
        room_id: &RoomId,
        threads: Vec<ListedThread>,
    ) -> HubResult<Vec<ShownThread>> {
        let owned_room = room_id.to_owned();
        self.with_core(room_id, move |core, tx, _| {
            let mut shown = Vec::with_capacity(threads.len());
            for thread in threads {
                let Some(root) = core.preview_of_stored(tx, &thread.root)? else {
                    continue;
                };
                let (num_replies, latest) = standing_of(tx, &owned_room, &thread)?;
                let latest_reply = match &latest {
                    Some(latest) => core.preview_of_stored(tx, latest)?,
                    None => None,
                };
                shown.push(ShownThread {
                    root,
                    root_id: thread.root,
                    num_replies,
                    latest_reply,
                    needs_latest_reply: latest.is_none() && num_replies > 0,
                    uncounted: thread.counted.is_none(),
                });
            }
            Ok(shown)
        })
        .await
    }

    /// For thread summaries without a latest reply to show, because some
    /// homeservers bundle only its content.
    /// Answers what threads whose server gave no time for their count ask
    /// for, side by side so that a long thread holds up no other. Runs as
    /// long as the account does.
    pub(super) async fn bound_thread_counts(
        &self,
        mut unbounded: mpsc::UnboundedReceiver<(OwnedRoomId, OwnedEventId)>,
    ) {
        let mut answering = FuturesUnordered::new();
        loop {
            tokio::select! {
                asked = unbounded.recv() => {
                    let Some((room_id, root)) = asked else { return };
                    answering.push(self.answer_bound(room_id, root));
                }
                Some(()) = answering.next() => {}
            }
        }
    }

    async fn answer_bound(&self, room_id: OwnedRoomId, root: OwnedEventId) {
        let bounded = self.bound_thread_count(&room_id, &root).await;
        if bounded.is_none()
            && let Some(core) = self.existing_core(&room_id)
        {
            lock(&core).bound_not_found(&root);
        }
    }

    /// What the stored root says may date from long before the replies
    /// stored since, so the count and how far it goes are asked for anew.
    async fn bound_thread_count(&self, room_id: &RoomId, root: &EventId) -> Option<()> {
        let snapshot = self.thread_snapshot(room_id, root).await?;
        let (wanted, thread) = (room_id.to_owned(), root.to_owned());
        self.inner
            .store
            .write_replayable(move |tx| {
                let count = snapshot.row(tx, &wanted, &thread)?;
                tx.put_thread_count(&count)
            })
            .await
            .ok()?;
        let core = self.existing_core(room_id)?;
        let root = root.to_owned();
        self.run_on(core, move |core, tx, sink| {
            core.thread_count_changed(tx, &root, sink)
        })
        .await
        .ok()
    }

    async fn thread_snapshot(&self, room_id: &RoomId, root: &EventId) -> Option<ThreadSnapshot> {
        let redacted_before = self.redacted_replies(room_id, root).await?;
        let fresh = self.request_event(room_id, root).await.ok()?;
        let bundled = event_log::bundled_thread_of(&fresh).unwrap_or_default();
        let until = match (bundled.latest, &bundled.latest_id) {
            (Some(latest), _) => latest,
            (None, Some(latest)) => self.time_of(room_id, latest).await?,
            (None, None) if bundled.count == 0 => fresh.get_field("origin_server_ts").ok()??,
            (None, None) => {
                let listed = self.list_replies(room_id, root).await?;
                return Some(ThreadSnapshot::Listed(listed));
            }
        };
        Some(ThreadSnapshot::Stated {
            count: bundled.count,
            until,
            redacted_before,
        })
    }

    async fn redacted_replies(
        &self,
        room_id: &RoomId,
        root: &EventId,
    ) -> Option<Vec<MilliSecondsSinceUnixEpoch>> {
        let (wanted, thread) = (room_id.to_owned(), root.to_owned());
        self.inner
            .store
            .read(move |tx| {
                let mut redacted = Vec::new();
                for reply in tx.thread_events(&wanted, &thread)? {
                    if !tx.event_stands(&wanted, &reply.event_id)? {
                        redacted.push(reply.ts);
                    }
                }
                Ok(redacted)
            })
            .await
            .ok()
    }

    async fn time_of(
        &self,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> Option<MilliSecondsSinceUnixEpoch> {
        let (wanted, id) = (room_id.to_owned(), event_id.to_owned());
        let stored = self
            .inner
            .store
            .read(move |tx| tx.event(&wanted, &id))
            .await
            .ok()?;
        if let Some(stored) = stored {
            return Some(stored.ts);
        }
        let fetched = self.request_event(room_id, event_id).await.ok()?;
        fetched.get_field("origin_server_ts").ok()?
    }

    /// Walks the thread back from what its first page holds. A walk ends with
    /// the history it started from: Continuwuity repeats the event at a page
    /// boundary, so replies go by their ID, and a page without a new one ends
    /// it as well as the last page does.
    async fn list_replies(&self, room_id: &RoomId, root: &EventId) -> Option<ListedReplies> {
        let mut seen = HashSet::new();
        let mut replies = Vec::new();
        let mut until = None;
        let mut from = None;
        loop {
            let mut request = thread_relations(room_id, root);
            request.limit = Some(uint!(100));
            request.from = from;
            let response = self.inner.net.send(request).await.ok()?;
            let events: Vec<Raw<AnySyncTimelineEvent>> = response
                .chunk
                .into_iter()
                .map(Raw::cast_unchecked)
                .collect();
            self.store_events(room_id, &events).await.ok()?;
            let known = replies.len();
            for event in &events {
                let Some(stored) = event_log::stored_event(room_id, event) else {
                    continue;
                };
                if seen.insert(stored.event_id.clone()) {
                    until = until.max(Some(stored.ts));
                    replies.push(stored.event_id);
                }
            }
            from = response.next_batch.filter(|_| replies.len() > known);
            if from.is_none() {
                break;
            }
        }
        Some(ListedReplies {
            latest: replies.first()?.clone(),
            until: until?,
            replies,
        })
    }

    pub async fn thread_latest_reply(
        &self,
        room_id: &RoomId,
        root: &EventId,
    ) -> HubResult<Option<ThreadEventPreviewData>> {
        let fetched = self.fetch_latest_reply(room_id, root).await;
        Ok(fetched.and_then(|fetched| fetched.preview))
    }

    async fn fetch_latest_reply(&self, room_id: &RoomId, root: &EventId) -> Option<LatestReply> {
        let mut request = thread_relations(room_id, root);
        request.limit = Some(uint!(1));
        let response = self.inner.net.send(request).await.ok()?;
        let events: Vec<Raw<AnySyncTimelineEvent>> = response
            .chunk
            .into_iter()
            .map(Raw::cast_unchecked)
            .collect();
        self.store_events(room_id, &events).await.ok()?;
        let event_id = ids_of(room_id, &events).into_iter().next()?;
        self.latest_reply(room_id, event_id).await
    }

    async fn latest_reply(&self, room_id: &RoomId, event_id: OwnedEventId) -> Option<LatestReply> {
        let shown_id = event_id.clone();
        let preview = self
            .with_core(room_id, move |core, tx, _| {
                core.preview_of_stored(tx, &shown_id)
            })
            .await
            .ok()?;
        Some(LatestReply { event_id, preview })
    }

    /// Those holding on to the room's fills, each of which the list holds too.
    #[cfg(test)]
    pub(super) async fn thread_fill_readers(&self, room_id: &RoomId) -> usize {
        let list = lock(&self.inner.thread_lists).of(room_id);
        let list = list.lock().await;
        let fills = list.fills.values();
        fills.filter_map(Shared::strong_count).sum::<usize>() - list.fills.len()
    }

    /// The user left the room: its list means nothing any more.
    pub(super) fn forget_thread_list(&self, room_id: &RoomId) {
        lock(&self.inner.thread_lists).0.remove(room_id);
    }
}

struct ShownThread {
    root: ThreadEventPreviewData,
    root_id: OwnedEventId,
    num_replies: u32,
    latest_reply: Option<ThreadEventPreviewData>,
    needs_latest_reply: bool,
    uncounted: bool,
}

/// A list entry's count as listing its replies gave it.
struct Recount {
    num_replies: u32,
    counted: Counted,
    /// With the replies stored since on top.
    shown: u32,
}

impl Recount {
    fn of(
        tx: &ReadTx<'_>,
        room_id: &RoomId,
        root: &EventId,
        listed: &ListedReplies,
    ) -> Result<Self, StoreError> {
        let standing = listed.standing(tx, room_id)?;
        let newer = tx.thread_replies_after(room_id, root, Some(listed.until))?;
        Ok(Self {
            num_replies: saturated(standing),
            counted: Counted::at(tx, room_id, root, listed.until)?,
            shown: saturated(standing + newer),
        })
    }
}

fn saturated(count: u64) -> u32 {
    u32::try_from(count).unwrap_or(u32::MAX)
}

fn thread_relations(
    room_id: &RoomId,
    root: &EventId,
) -> get_relating_events_with_rel_type::v1::Request {
    let mut request = get_relating_events_with_rel_type::v1::Request::new(
        room_id.to_owned(),
        root.to_owned(),
        RelationType::Thread,
    );
    request.dir = Direction::Backward;
    request
}

fn listed_thread(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    root: OwnedEventId,
    summary: Option<RootThread>,
) -> Result<ListedThread, StoreError> {
    let Some(summary) = summary else {
        return Ok(ListedThread {
            root,
            latest: None,
            num_replies: 0,
            counted: None,
        });
    };
    let bundled = summary.latest_event.as_ref();
    let latest = bundled.and_then(|latest| latest.get_field("event_id").ok().flatten());
    let until = bundled.and_then(|latest| latest.get_field("origin_server_ts").ok().flatten());
    let counted = until
        .map(|until| Counted::at(tx, room_id, &root, until))
        .transpose()?;
    Ok(ListedThread {
        root,
        latest,
        num_replies: summary.count.unwrap_or_default(),
        counted,
    })
}

/// The number of replies and the latest of them, as they are by now. `None`
/// for the latest when only the server can tell.
fn standing_of(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    thread: &ListedThread,
) -> Result<(u32, Option<OwnedEventId>), StoreError> {
    let Some(counted) = thread.counted else {
        return Ok((thread.num_replies, thread.latest.clone()));
    };
    let newer = tx.thread_replies_after(room_id, &thread.root, Some(counted.until))?;
    let redacted = tx.thread_redacted_until(room_id, &thread.root, counted.until)?;
    let num_replies = (u64::from(thread.num_replies) + newer)
        .saturating_sub(redacted.saturating_sub(counted.redacted));
    let num_replies = saturated(num_replies);
    if newer > 0 {
        let latest = tx.thread_latest_unredacted(room_id, &thread.root)?;
        return Ok((num_replies, latest.map(|latest| latest.event_id)));
    }
    let latest = match &thread.latest {
        Some(latest) if tx.event_stands(room_id, latest)? => Some(latest.clone()),
        _ => None,
    };
    Ok((num_replies, latest))
}
