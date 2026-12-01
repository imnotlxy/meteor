//! The list of a room's threads, as `/threads` pages it.
//!
//! A page says how a thread stood when the server answered. What came since
//! is in the store, and is worked out whenever the list is read: replies newer
//! than the newest the server knew of count on top of its count, and those it
//! counted that were redacted after it answered come off it. The list keeps
//! its order and takes in no new threads until it is reloaded.
//!
//! Which redactions a server had seen when it answered is only certain for
//! those the store held before asking, as everything in the store came from
//! that server. The time of a redaction tells nothing of when it reached the
//! server, which federation may take long for, and neither does the time of
//! the answer, which servers need not give. So a count with a redaction of a
//! reply it took in that the store learned of later, or of no known time, is
//! shown less that reply, and asked for anew when it shows. Replies older
//! than the latest one the server knew of are taken to be in its count
//! whenever they arrive.
//!
//! A count only means something with how far it goes, so the two always come
//! from one snapshot. Synapse bundles both. Continuwuity bundles neither the
//! ID nor the time of the latest reply and never lowers its count, so there
//! the replies are listed instead, see [`ListedReplies`].

use super::{
    Timelines, lock,
    pagination::{ids_of, store_error},
};
use crate::rooms::{account::AccountView, event_log};
use futures_util::{
    FutureExt, StreamExt,
    future::{BoxFuture, Shared, join_all},
    stream::FuturesUnordered,
};
use meteor_dto::{HubResult, RoomThreadData, RoomThreadsPageData, ThreadEventPreviewData};
use meteor_net::{NetError, SendOptions};
use meteor_store::{ReadTx, RedactedReply, StoreError, ThreadCountRow};
use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedRoomId, OwnedUserId, RoomId,
    api::{
        Direction,
        client::{
            relations::get_relating_events_with_rel_type, room::get_room_event,
            threads::get_threads,
        },
    },
    events::{AnySyncTimelineEvent, relation::RelationType},
    serde::Raw,
    uint,
};
use serde::Deserialize;
use std::{
    collections::{BTreeSet, HashMap, HashSet},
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
    fills: HashMap<(OwnedEventId, Lack), ReplyFill>,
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
    /// What `num_replies` took in. Unknown as long as the server gave no time
    /// of the latest reply, until the replies are listed.
    counted: Option<Counted>,
}

/// The replies a server's answer took in, which left out those of whom the
/// user ignored then.
#[derive(Clone)]
struct Counted {
    ignored: Arc<BTreeSet<OwnedUserId>>,
    replies: CountedReplies,
}

#[derive(Clone)]
enum CountedReplies {
    /// Those up to `until`, of which the server had left out at least the
    /// `redacted` the store knew as redacted before asking.
    Stated {
        until: MilliSecondsSinceUnixEpoch,
        redacted: Option<u64>,
    },
    Listed(Arc<ListedReplies>),
}

impl Counted {
    fn until(&self) -> MilliSecondsSinceUnixEpoch {
        match &self.replies {
            CountedReplies::Stated { until, .. } => *until,
            CountedReplies::Listed(listed) => listed.until,
        }
    }
}

/// What a thread of the list lacks, which only the server can tell.
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
enum Lack {
    /// Its count is sure, but not which reply is the latest.
    Latest,
    /// A count that is sure.
    Count,
    /// A count that goes by anything, as the server gave no time with it.
    Bound,
}

/// What a fill found. A count comes with what it took in, as the one the page
/// gave says nothing of the replies now known.
#[derive(Clone)]
struct Fill {
    latest: Option<OwnedEventId>,
    counted: Option<(u32, Counted)>,
}

/// The replies of a thread as `/relations` lists them, newest first, from the
/// newest of its first page back. Later pages go on from that page, so
/// replies sent in the meantime stay out however busy the thread is, and come
/// on top by their time. Redacted replies are not listed, so those listed
/// that still stand are the count.
struct ListedReplies {
    replies: Vec<OwnedEventId>,
    latest: OwnedEventId,
    until: MilliSecondsSinceUnixEpoch,
}

/// A thread's size and how far it goes, as of one answer.
enum ThreadSnapshot {
    Stated {
        count: u64,
        until: MilliSecondsSinceUnixEpoch,
        latest: Option<OwnedEventId>,
        redacted: u64,
    },
    Listed(ListedReplies),
}

impl ThreadSnapshot {
    fn row(self, room_id: &RoomId, root: &EventId) -> ThreadCountRow {
        let (replies, until, redacted, listed) = match self {
            Self::Stated {
                count,
                until,
                redacted,
                ..
            } => (count, until, Some(redacted), Vec::new()),
            Self::Listed(listed) => {
                let replies = listed.replies.len() as u64;
                (replies, listed.until, None, listed.replies)
            }
        };
        ThreadCountRow {
            room_id: room_id.to_owned(),
            thread_root: root.to_owned(),
            replies,
            until: Some(until),
            redacted,
            listed,
        }
    }

    fn into_fill(self, ignored: BTreeSet<OwnedUserId>) -> Fill {
        let ignored = Arc::new(ignored);
        let (num_replies, latest, replies) = match self {
            Self::Stated {
                count,
                until,
                latest,
                redacted,
            } => {
                let redacted = Some(redacted);
                (count, latest, CountedReplies::Stated { until, redacted })
            }
            Self::Listed(listed) => {
                let num_replies = listed.replies.len() as u64;
                let latest = Some(listed.latest.clone());
                (
                    num_replies,
                    latest,
                    CountedReplies::Listed(Arc::new(listed)),
                )
            }
        };
        Fill {
            latest,
            counted: Some((saturated(num_replies), Counted { ignored, replies })),
        }
    }
}

/// What the store knew before a server was asked: who was ignored, and which
/// replies were redacted.
struct KnownBefore {
    ignored: BTreeSet<OwnedUserId>,
    redacted: Vec<RedactedReply>,
}

impl KnownBefore {
    /// How many replies of the thread up to `until` that the server counts
    /// it had left out as redacted.
    fn redacted(&self, root: &EventId, until: MilliSecondsSinceUnixEpoch) -> u64 {
        let redacted = self.redacted.iter().filter(|reply| {
            reply.thread_root == root && reply.ts <= until && !self.ignored.contains(&reply.sender)
        });
        redacted.count() as u64
    }
}

/// A count as it stands by what the store holds now.
pub(super) struct Standing {
    pub(super) count: u64,
    /// Whether the server's count is known to hold all the redactions it
    /// took off. One it may have missed was taken off as well, but only the
    /// server can tell.
    pub(super) sure: bool,
}

/// Which replies of a thread count, by what the store holds now: those not
/// redacted, by no one ignored. A server leaves out the replies of those
/// ignored too.
pub(super) struct Counting<'a> {
    pub(super) tx: &'a ReadTx<'a>,
    pub(super) room_id: &'a RoomId,
    pub(super) root: &'a EventId,
    pub(super) ignored: &'a BTreeSet<OwnedUserId>,
}

impl Counting<'_> {
    /// Of the `replies` a server counted up to `until`, how many still count,
    /// with the `redacted` known before asking as left out already.
    pub(super) fn stated(
        &self,
        replies: u64,
        until: MilliSecondsSinceUnixEpoch,
        redacted: Option<u64>,
    ) -> Result<Standing, StoreError> {
        let now = self
            .tx
            .redacted_thread_replies(self.room_id, Some(self.root))?;
        let now = now
            .iter()
            .filter(|reply| reply.ts <= until && self.counts(&reply.sender))
            .count() as u64;
        let since = now.saturating_sub(redacted.unwrap_or_default());
        Ok(Standing {
            count: replies.saturating_sub(since),
            sure: since == 0,
        })
    }

    /// Those of `listed` that still count, in their order.
    pub(super) fn listed(&self, listed: &[OwnedEventId]) -> Result<Vec<OwnedEventId>, StoreError> {
        let standing = self.tx.standing_senders(self.room_id, listed)?;
        Ok(self.counted(standing))
    }

    /// The replies newer than `after` that count, newest first.
    fn newer(&self, after: MilliSecondsSinceUnixEpoch) -> Result<Vec<OwnedEventId>, StoreError> {
        let standing = self
            .tx
            .thread_standing_after(self.room_id, self.root, Some(after))?;
        Ok(self.counted(standing))
    }

    /// Whether the reply is stored, not redacted and by no one ignored.
    fn shows(&self, reply: &OwnedEventId) -> Result<bool, StoreError> {
        let standing = self
            .tx
            .standing_senders(self.room_id, std::slice::from_ref(reply))?;
        Ok(!self.counted(standing).is_empty())
    }

    fn counted(&self, replies: Vec<(OwnedEventId, OwnedUserId)>) -> Vec<OwnedEventId> {
        let counted = replies
            .into_iter()
            .filter(|(_, sender)| self.counts(sender));
        counted.map(|(reply, _)| reply).collect()
    }

    fn counts(&self, sender: &OwnedUserId) -> bool {
        !self.ignored.contains(sender)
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
        let shown = self.threads_as_shown(room_id, threads.clone()).await?;
        let threads = self
            .with_latest_replies(room_id, &list, generation, threads, shown)
            .await?;
        Ok(RoomThreadsPageData {
            threads,
            end_reached,
        })
    }

    /// Fills in what the list lacks of its threads. That goes to the network,
    /// which the next request need not wait for. A reply may come with the
    /// fill, so the threads are shown anew from the store afterwards, the
    /// count along with the latest reply.
    async fn with_latest_replies(
        &self,
        room_id: &RoomId,
        list: &AsyncMutex<ThreadList>,
        generation: u64,
        threads: Vec<ListedThread>,
        shown: Vec<ShownThread>,
    ) -> HubResult<Vec<RoomThreadData>> {
        let fills: Vec<_> = {
            let mut list = list.lock().await;
            shown
                .iter()
                .map(|thread| {
                    let lack = thread.lack?;
                    Some(self.fill_of(&mut list, room_id, &thread.root_id, lack))
                })
                .collect()
        };
        if fills.iter().all(Option::is_none) {
            return Ok(shown.into_iter().map(ShownThread::into_data).collect());
        }
        let fetched = join_all(fills.into_iter().map(|fill| async move {
            match fill {
                Some(fill) => fill.await,
                None => None,
            }
        }))
        .await;
        let threads = remember_fills(list, generation, threads, &shown, &fetched).await;
        let shown = self.threads_as_shown(room_id, threads).await?;
        Ok(shown.into_iter().map(ShownThread::into_data).collect())
    }

    fn fill_of(
        &self,
        list: &mut ThreadList,
        room_id: &RoomId,
        root: &EventId,
        lack: Lack,
    ) -> ReplyFill {
        let (this, room_id, root) = (self.clone(), room_id.to_owned(), root.to_owned());
        list.fills
            .entry((root.clone(), lack))
            .or_insert_with(|| {
                async move { this.fill_thread(&room_id, &root, lack).await }
                    .boxed()
                    .shared()
            })
            .clone()
    }

    async fn fill_thread(&self, room_id: &RoomId, root: &EventId, lack: Lack) -> Option<Fill> {
        match lack {
            Lack::Latest => Some(Fill {
                latest: Some(self.fetch_latest_reply(room_id, root).await?),
                counted: None,
            }),
            Lack::Count => {
                let (ignored, snapshot) = self.thread_snapshot(room_id, root).await?;
                Some(snapshot.into_fill(ignored))
            }
            Lack::Bound => {
                let known = self.known_before(room_id, Some(root)).await.ok()?;
                let listed = self.list_replies(room_id, root).await?;
                Some(ThreadSnapshot::Listed(listed).into_fill(known.ignored))
            }
        }
    }

    async fn load_thread_page(&self, room_id: &RoomId, list: &mut ThreadList) -> HubResult<()> {
        let known = self
            .known_before(room_id, None)
            .await
            .map_err(store_error)?;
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
        let ignored = Arc::new(known.ignored.clone());
        let listed = roots.iter().filter_map(|root| {
            let event = event_log::stored_event(room_id, root)?;
            Some(listed_thread(event.event_id, root, &known, &ignored))
        });
        list.threads.extend(listed);
        list.end_reached = response.next_batch.is_none();
        list.next_batch = response.next_batch;
        Ok(())
    }

    /// Who is ignored and what replies of the room's threads, or of the
    /// thread of `root`, the store knows as redacted, to read before asking
    /// the server.
    async fn known_before(
        &self,
        room_id: &RoomId,
        root: Option<&EventId>,
    ) -> Result<KnownBefore, StoreError> {
        let own_user_id = self.inner.own_user_id.clone();
        let (room_id, root) = (room_id.to_owned(), root.map(ToOwned::to_owned));
        self.inner
            .store
            .read(move |tx| {
                Ok(KnownBefore {
                    ignored: AccountView::read(tx, &own_user_id)?.ignored.clone(),
                    redacted: tx.redacted_thread_replies(&room_id, root.as_deref())?,
                })
            })
            .await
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
                let counting = Counting {
                    tx,
                    room_id: &owned_room,
                    root: &thread.root,
                    ignored: core.ignored(),
                };
                let (num_replies, latest, sure) = standing_of(&counting, &thread)?;
                let latest_reply = match &latest {
                    Some(latest) => core.preview_of_stored(tx, latest)?,
                    None => None,
                };
                let lack = match &thread.counted {
                    Some(counted) if !sure || *counted.ignored != *core.ignored() => {
                        Some(Lack::Count)
                    }
                    _ if num_replies == 0 => None,
                    None => Some(Lack::Bound),
                    Some(_) => latest.is_none().then_some(Lack::Latest),
                };
                shown.push(ShownThread {
                    root,
                    root_id: thread.root,
                    num_replies,
                    latest_reply,
                    lack,
                });
            }
            Ok(shown)
        })
        .await
    }

    /// Answers what threads ask whose count goes by nothing, or by what only
    /// the server can confirm, side by side so that a long thread holds up
    /// no other. Runs as long as the account does.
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
    /// stored since, so the count and how far it goes are asked for anew. A
    /// count the server gave before the user ignored someone else, or no
    /// longer did, says nothing any more and is asked for again.
    async fn bound_thread_count(&self, room_id: &RoomId, root: &EventId) -> Option<()> {
        loop {
            let (ignored, snapshot) = self.thread_snapshot(room_id, root).await?;
            let row = snapshot.row(room_id, root);
            let own_user_id = self.inner.own_user_id.clone();
            let written = self
                .inner
                .store
                .write_replayable(move |tx| {
                    if AccountView::read(tx, &own_user_id)?.ignored != ignored {
                        return Ok(false);
                    }
                    tx.put_thread_count(&row)?;
                    Ok(true)
                })
                .await
                .ok()?;
            if written {
                break;
            }
        }
        let core = self.existing_core(room_id)?;
        let root = root.to_owned();
        self.run_on(core, move |core, tx, sink| {
            core.thread_count_changed(tx, &root, sink)
        })
        .await
        .ok()
    }

    /// The thread as the server tells of it now, with who was ignored when
    /// it was asked.
    async fn thread_snapshot(
        &self,
        room_id: &RoomId,
        root: &EventId,
    ) -> Option<(BTreeSet<OwnedUserId>, ThreadSnapshot)> {
        let known = self.known_before(room_id, Some(root)).await.ok()?;
        let fresh = self.event_now(room_id, root).await.ok()?;
        let latest = thread_of(&fresh).and_then(|thread| thread.latest_event);
        self.store_events(room_id, latest.as_slice()).await.ok()?;
        let bundled = event_log::bundled_thread_of(&fresh).unwrap_or_default();
        let until = match (bundled.latest, &bundled.latest_id) {
            (Some(latest), _) => latest,
            (None, Some(latest)) => self.time_of(room_id, latest).await?,
            (None, None) if bundled.count == 0 => fresh.get_field("origin_server_ts").ok()??,
            (None, None) => {
                let listed = self.list_replies(room_id, root).await?;
                return Some((known.ignored, ThreadSnapshot::Listed(listed)));
            }
        };
        let snapshot = ThreadSnapshot::Stated {
            count: bundled.count,
            until,
            latest: bundled.latest_id,
            redacted: known.redacted(root, until),
        };
        Some((known.ignored, snapshot))
    }

    /// An event as the server has it now. A rate limit is waited out, as
    /// what asks for it waits for nothing else.
    async fn event_now(
        &self,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> Result<Raw<AnySyncTimelineEvent>, NetError> {
        let request = get_room_event::v3::Request::new(room_id.to_owned(), event_id.to_owned());
        let options = SendOptions::waiting_out_rate_limits();
        let response = self.inner.net.send_with(request, options).await?;
        Ok(response.event.cast_unchecked())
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
        let fetched = self.event_now(room_id, event_id).await.ok()?;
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
            let options = SendOptions::waiting_out_rate_limits();
            let response = self.inner.net.send_with(request, options).await.ok()?;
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
        let Some(latest) = self.fetch_latest_reply(room_id, root).await else {
            return Ok(None);
        };
        self.with_core(room_id, move |core, tx, _| {
            core.preview_of_stored(tx, &latest)
        })
        .await
    }

    async fn fetch_latest_reply(&self, room_id: &RoomId, root: &EventId) -> Option<OwnedEventId> {
        let mut request = thread_relations(room_id, root);
        request.limit = Some(uint!(1));
        let options = SendOptions::waiting_out_rate_limits();
        let response = self.inner.net.send_with(request, options).await.ok()?;
        let events: Vec<Raw<AnySyncTimelineEvent>> = response
            .chunk
            .into_iter()
            .map(Raw::cast_unchecked)
            .collect();
        self.store_events(room_id, &events).await.ok()?;
        ids_of(room_id, &events).into_iter().next()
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
    lack: Option<Lack>,
}

impl ShownThread {
    fn into_data(self) -> RoomThreadData {
        RoomThreadData {
            root: self.root,
            num_replies: self.num_replies,
            latest_reply: self.latest_reply,
        }
    }
}

/// What was fetched is not asked for again until the thread changes. What
/// failed gets its next chance when the list is next read. Gives `threads`
/// with what was fetched.
async fn remember_fills(
    list: &AsyncMutex<ThreadList>,
    generation: u64,
    mut threads: Vec<ListedThread>,
    shown: &[ShownThread],
    fetched: &[Option<Fill>],
) -> Vec<ListedThread> {
    let mut list = list.lock().await;
    let current = list.generation == generation;
    for (thread, fetched) in shown.iter().zip(fetched) {
        let Some(lack) = thread.lack else { continue };
        if current {
            list.fills.remove(&(thread.root_id.clone(), lack));
        }
        let Some(fetched) = fetched else { continue };
        let listed = current
            .then_some(list.threads.iter_mut())
            .into_iter()
            .flatten();
        for filled in threads.iter_mut().chain(listed) {
            if filled.root == thread.root_id {
                take_fill(filled, fetched);
            }
        }
    }
    threads
}

fn take_fill(thread: &mut ListedThread, fill: &Fill) {
    match &fill.counted {
        Some((num_replies, counted)) => {
            thread.latest = fill.latest.clone();
            thread.num_replies = *num_replies;
            thread.counted = Some(counted.clone());
        }
        None => thread.latest = fill.latest.clone().or(thread.latest.take()),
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
    root: OwnedEventId,
    raw: &Raw<AnySyncTimelineEvent>,
    known: &KnownBefore,
    ignored: &Arc<BTreeSet<OwnedUserId>>,
) -> ListedThread {
    let Some(summary) = thread_of(raw) else {
        return ListedThread {
            root,
            latest: None,
            num_replies: 0,
            counted: None,
        };
    };
    let bundled = event_log::bundled_thread_of(raw).unwrap_or_default();
    let latest = summary.latest_event.as_ref();
    let latest = latest.and_then(|latest| latest.get_field("event_id").ok().flatten());
    let counted = bundled.latest.map(|until| Counted {
        ignored: ignored.clone(),
        replies: CountedReplies::Stated {
            until,
            redacted: Some(known.redacted(&root, until)),
        },
    });
    ListedThread {
        root,
        latest,
        num_replies: summary.count.unwrap_or_default(),
        counted,
    }
}

/// The number of replies, the latest of them, and whether the number is
/// sure, as they are by now. `None` for the latest when only the server can
/// tell.
fn standing_of(
    counting: &Counting<'_>,
    thread: &ListedThread,
) -> Result<(u32, Option<OwnedEventId>, bool), StoreError> {
    let Some(counted) = &thread.counted else {
        return Ok((thread.num_replies, thread.latest.clone(), true));
    };
    let newer = counting.newer(counted.until())?;
    let (taken_in, latest, sure) = match &counted.replies {
        CountedReplies::Stated { until, redacted } => {
            let latest = match &thread.latest {
                Some(latest) if counting.shows(latest)? => Some(latest.clone()),
                _ => None,
            };
            let replies = u64::from(thread.num_replies);
            let standing = counting.stated(replies, *until, *redacted)?;
            (standing.count, latest, standing.sure)
        }
        CountedReplies::Listed(listed) => {
            let standing = counting.listed(&listed.replies)?;
            (standing.len() as u64, standing.into_iter().next(), true)
        }
    };
    let num_replies = saturated(taken_in + newer.len() as u64);
    Ok((num_replies, newer.into_iter().next().or(latest), sure))
}
