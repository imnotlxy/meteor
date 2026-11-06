//! The list of a room's threads, as `/threads` pages it.
//!
//! A page says how a thread stood when the server answered. What came since
//! is in the store, and is worked out whenever the list is read: replies newer
//! than the newest the server knew of count on top of its count, and those it
//! counted that were redacted since come off it. Like the list of the SDK this
//! replaces, the list keeps its order and takes in no new threads until it is
//! reloaded.

use super::{
    Timelines, lock,
    pagination::{ids_of, store_error},
};
use crate::rooms::event_log;
use futures_util::{
    FutureExt,
    future::{BoxFuture, Shared, join_all},
};
use meteor_dto::{HubResult, RoomThreadData, RoomThreadsPageData, ThreadEventPreviewData};
use meteor_store::{ReadTx, StoreError};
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
use std::{collections::HashMap, sync::Arc};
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
}

type ReplyFill = Shared<BoxFuture<'static, Option<LatestReply>>>;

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
    ts: MilliSecondsSinceUnixEpoch,
    preview: Option<ThreadEventPreviewData>,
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
        let (threads, end_reached) = {
            let mut list = list.lock().await;
            if !load_more {
                *list = ThreadList::default();
            }
            if !list.end_reached {
                self.load_thread_page(room_id, &mut list).await?;
            }
            (list.threads.clone(), list.end_reached)
        };
        let shown = self.threads_as_shown(room_id, threads).await?;
        let threads = self.with_latest_replies(room_id, &list, shown).await;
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
        shown: Vec<ShownThread>,
    ) -> Vec<RoomThreadData> {
        let fills: Vec<_> = {
            let mut list = list.lock().await;
            shown
                .iter()
                .map(|thread| {
                    thread
                        .needs_latest_reply
                        .then(|| self.fill_of(&mut list, room_id, &thread.root_id))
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
        self.remember_latest_replies(room_id, list, &shown, &fetched)
            .await;
        let threads = shown.into_iter().zip(fetched);
        threads
            .map(|(thread, fetched)| RoomThreadData {
                root: thread.root,
                num_replies: thread.num_replies,
                latest_reply: match fetched {
                    Some(fetched) => fetched.preview,
                    None => thread.latest_reply,
                },
            })
            .collect()
    }

    fn fill_of(&self, list: &mut ThreadList, room_id: &RoomId, root: &EventId) -> ReplyFill {
        let (this, room_id, owned_root) = (self.clone(), room_id.to_owned(), root.to_owned());
        list.fills
            .entry(root.to_owned())
            .or_insert_with(|| {
                async move { this.fetch_latest_reply(&room_id, &owned_root).await }
                    .boxed()
                    .shared()
            })
            .clone()
    }

    /// What was fetched is not asked for again until the thread changes.
    /// What failed gets its next chance when the list is next read.
    async fn remember_latest_replies(
        &self,
        room_id: &RoomId,
        list: &AsyncMutex<ThreadList>,
        shown: &[ShownThread],
        fetched: &[Option<LatestReply>],
    ) {
        let filled: Vec<_> = shown.iter().zip(fetched).collect();
        let asked = filled
            .iter()
            .filter(|(thread, _)| thread.needs_latest_reply);
        if asked.clone().next().is_none() {
            return;
        }
        let uncounted: Vec<_> = filled
            .iter()
            .filter_map(|(thread, fetched)| Some((thread.root_id.clone(), fetched.as_ref()?.ts)))
            .collect();
        let read_room = room_id.to_owned();
        let counted = self
            .inner
            .store
            .read(move |tx| {
                let counted = uncounted.into_iter().map(|(root, ts)| {
                    let counted = Counted::at(tx, &read_room, &root, ts)?;
                    Ok((root, counted))
                });
                counted.collect::<Result<HashMap<_, _>, StoreError>>()
            })
            .await;
        let Ok(counted) = counted else { return };
        let mut list = list.lock().await;
        for (thread, fetched) in asked {
            list.fills.remove(&thread.root_id);
            let Some(fetched) = fetched else { continue };
            let mut threads = list.threads.iter_mut();
            let Some(listed) = threads.find(|listed| listed.root == thread.root_id) else {
                continue;
            };
            listed.latest = Some(fetched.event_id.clone());
            if listed.counted.is_none() {
                listed.counted = counted.get(&thread.root_id).copied();
            }
        }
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
                });
            }
            Ok(shown)
        })
        .await
    }

    /// For thread summaries without a latest reply to show, because some
    /// homeservers bundle only its content.
    /// Answers what threads whose server gave no time for their count ask
    /// for, one at a time. Runs as long as the account does.
    pub(super) async fn bound_thread_counts(
        &self,
        mut unbounded: mpsc::UnboundedReceiver<(OwnedRoomId, OwnedEventId)>,
    ) {
        while let Some((room_id, root)) = unbounded.recv().await {
            let bounded = self.bound_thread_count(&room_id, &root).await;
            if bounded.is_none()
                && let Some(core) = self.existing_core(&room_id)
            {
                lock(&core).bound_not_found(&root);
            }
        }
    }

    /// What the stored root says may date from long before the replies
    /// stored since, so both the count and how far it goes are asked for
    /// anew, and belong together. The reply is merged into the store by its
    /// ID, like any other copy of it.
    async fn bound_thread_count(&self, room_id: &RoomId, root: &EventId) -> Option<()> {
        let fresh = self.request_event(room_id, root).await.ok()?;
        let bundled = event_log::bundled_thread_of(&fresh).unwrap_or_default();
        let until = match bundled.latest {
            Some(latest) => latest,
            None if bundled.count == 0 => fresh.get_field("origin_server_ts").ok()??,
            None => self.fetch_latest_reply(room_id, root).await?.ts,
        };
        let (wanted, thread) = (room_id.to_owned(), root.to_owned());
        self.inner
            .store
            .write_replayable(move |tx| {
                let count = event_log::thread_count_of(tx, &wanted, &thread, bundled, Some(until));
                tx.put_thread_count(&count?)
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

    pub async fn thread_latest_reply(
        &self,
        room_id: &RoomId,
        root: &EventId,
    ) -> HubResult<Option<ThreadEventPreviewData>> {
        let fetched = self.fetch_latest_reply(room_id, root).await;
        Ok(fetched.and_then(|fetched| fetched.preview))
    }

    async fn fetch_latest_reply(&self, room_id: &RoomId, root: &EventId) -> Option<LatestReply> {
        let mut request = get_relating_events_with_rel_type::v1::Request::new(
            room_id.to_owned(),
            root.to_owned(),
            RelationType::Thread,
        );
        request.dir = Direction::Backward;
        request.limit = Some(uint!(1));
        let response = self.inner.net.send(request).await.ok()?;
        let events: Vec<Raw<AnySyncTimelineEvent>> = response
            .chunk
            .into_iter()
            .map(Raw::cast_unchecked)
            .collect();
        self.store_events(room_id, &events).await.ok()?;
        let event_id = ids_of(room_id, &events).into_iter().next()?;
        let ts = events.first()?.get_field("origin_server_ts").ok()??;
        let shown_id = event_id.clone();
        let preview = self
            .with_core(room_id, move |core, tx, _| {
                core.preview_of_stored(tx, &shown_id)
            })
            .await
            .ok()?;
        Some(LatestReply {
            event_id,
            ts,
            preview,
        })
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
    let num_replies = u32::try_from(num_replies).unwrap_or(u32::MAX);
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
