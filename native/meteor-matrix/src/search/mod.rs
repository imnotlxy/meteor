//! Message search of a room. Rooms the server can read are searched on the
//! server, encrypted ones through the account's own index, and what neither
//! can do, such as a query of only filters, in the history the timeline holds.
//!
//! Commands of this domain find all of it on [`Search`], one per session.

mod analyzer;
mod backfill;
mod criteria;
mod global;
mod inbox;
mod index;
mod indexer;
mod on_index;
mod setbacks;
mod source;
#[cfg(test)]
mod tests;
mod turns;

pub(crate) use criteria::MessageSearchCriteria;
pub use global::GlobalMessageSearchRequest;
pub(crate) use inbox::IndexInbox;
pub(crate) use source::{
    ChunkContent, EncryptedRoom, EventEffect, IndexSource, MessageState, SourceChunk, SourceError,
    SourceEvent, SourcePage,
};
pub use turns::BackfillTurns;
pub(crate) use turns::{BackfillSeat, ForegroundWork};

use crate::accounts::{Account, AccountEvent, AccountTasks, events::SearchIndexCoverage};
use crate::crypto::Security;
use crate::error::{OpError, OpResult};
use crate::runtime::{Session, SyncControl};
use crate::timelines::{ServerSearchRequest, ServerSearchVerdict, Timelines, WindowSearch};
use index::MessageIndex;
use indexer::AccountSearchIndex;
use meteor_dto::{
    ChatMessageData, MessageSearchFilterData, MessageSearchPage, SearchIndexCoverageData,
};
use ruma::{OwnedRoomId, RoomId, UserId};
use std::{
    collections::HashMap,
    path::PathBuf,
    sync::{
        Arc, Mutex, MutexGuard, PoisonError, Weak,
        atomic::{AtomicU64, Ordering},
    },
};
use tokio::sync::OnceCell;
use tokio_util::sync::CancellationToken;

/// One page of a room message search.
pub struct MessageSearchRequest {
    pub room_id: String,
    pub query: String,
    pub filter: MessageSearchFilterData,
    /// Continues a search of the timeline after this message.
    pub anchor_message_id: Option<String>,
    pub limit: u32,
    pub search_backwards_limit: u32,
    /// Starts the search on the homeserver if the room allows it.
    pub use_server_search: bool,
    /// Searches the index of an encrypted room instead of the loaded history.
    pub use_local_index: bool,
    /// Continues a server search or a search of the index.
    pub server_next_batch: Option<String>,
}

type RoomSearches = HashMap<OwnedRoomId, (u64, CancellationToken)>;

#[cfg(test)]
pub(crate) const OPENING_THE_INDEX: &str = "search.index.open";

/// The index once it is open, for closing it. Whoever waits for the opening
/// may be dropped with the account's tasks, and the opening goes on without
/// them, so this is set by the opening itself.
type OpenedIndex = Arc<parking_lot::Mutex<Option<Arc<MessageIndex>>>>;

/// See the module's introduction.
pub struct Search {
    timelines: Timelines,
    own_account: Weak<Account>,
    inbox: Arc<IndexInbox>,
    index_path: PathBuf,
    backfill_seat: BackfillSeat,
    /// Opened by the first of the indexer and a search to need it, and `None`
    /// if that failed, when searches do without it.
    index: OnceCell<Option<Arc<AccountSearchIndex>>>,
    opened_index: OpenedIndex,
    tasks: AccountTasks,
    /// One search per room: the search page only shows its latest request, so
    /// a new one supersedes whatever is still going on.
    searches: Mutex<RoomSearches>,
    global: Mutex<Option<global::GlobalRun>>,
    next_search_id: AtomicU64,
}

/// A running search. It stops being the room's when dropped.
struct Registration<'a> {
    search: &'a Search,
    room_id: OwnedRoomId,
    id: u64,
    cancel: CancellationToken,
}

impl Drop for Registration<'_> {
    fn drop(&mut self) {
        let mut searches = self.search.locked_searches();
        if searches
            .get(&self.room_id)
            .is_some_and(|(id, _)| *id == self.id)
        {
            searches.remove(&self.room_id);
        }
    }
}

impl Search {
    pub(crate) fn new(
        account: &Arc<Account>,
        timelines: Timelines,
        inbox: Arc<IndexInbox>,
    ) -> Self {
        Self {
            timelines,
            own_account: Arc::downgrade(account),
            inbox,
            index_path: account.dir().search_index(),
            backfill_seat: account.backfill_turns().seat(account.id().clone()),
            index: OnceCell::new(),
            opened_index: OpenedIndex::default(),
            tasks: account.tasks().clone(),
            searches: Mutex::default(),
            global: Mutex::default(),
            next_search_id: AtomicU64::new(0),
        }
    }

    fn locked_searches(&self) -> MutexGuard<'_, RoomSearches> {
        self.searches.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn register(&self, room_id: &RoomId) -> Registration<'_> {
        let id = self.next_search_id.fetch_add(1, Ordering::Relaxed);
        let cancel = CancellationToken::new();
        let superseded = self
            .locked_searches()
            .insert(room_id.to_owned(), (id, cancel.clone()));
        if let Some((_, superseded)) = superseded {
            superseded.cancel();
        }
        Registration {
            search: self,
            room_id: room_id.to_owned(),
            id,
            cancel,
        }
    }

    /// Cancels the room's search under way, as when its page closes.
    pub fn cancel(&self, room_id: &RoomId) {
        if let Some((_, cancel)) = self.locked_searches().remove(room_id) {
            cancel.cancel();
        }
    }

    async fn index(&self) -> Option<Arc<AccountSearchIndex>> {
        self.index.get_or_init(|| self.open_index()).await.clone()
    }

    async fn open_index(&self) -> Option<Arc<AccountSearchIndex>> {
        let source: Arc<dyn IndexSource> = Arc::new(self.timelines.clone());
        let opened = open_for_account(
            &self.tasks,
            self.index_path.clone(),
            source,
            self.inbox.clone(),
            self.opened_index.clone(),
        )
        .await;
        match opened {
            Some(Ok(index)) => Some(index),
            Some(Err(error)) => {
                eprintln!("meteor: opening the search index failed: {error}");
                self.inbox.close();
                None
            }
            None => {
                self.inbox.close();
                None
            }
        }
    }

    /// How much of the history of the room searching it goes through, for
    /// the search page.
    pub async fn coverage(&self, room_id: &RoomId) -> SearchIndexCoverageData {
        match self.index().await {
            Some(index) => index.coverage(room_id).await,
            None => SearchIndexCoverageData::default(),
        }
    }

    /// Runs one page of a search on the homeserver or, for what it must not
    /// or cannot search, locally: a query of only filters, which `/search`
    /// cannot run, and encrypted rooms, whose messages it cannot read.
    ///
    /// A server page is exactly one `/search` request, so its failure reaches
    /// the caller as is and the search can resume from the same cursor. The
    /// page can come back empty with a cursor when the filters the server
    /// cannot apply (date, kind) dropped all of it.
    ///
    /// A room can turn encrypted between pages. Its cursor is then dropped and
    /// the search starts over locally, which the page tells by
    /// `searched_on_server`.
    async fn run_search(
        &self,
        room_id: &RoomId,
        request: &MessageSearchRequest,
        cancel: &CancellationToken,
    ) -> OpResult<MessageSearchPage> {
        if request.use_local_index
            && let Some(page) = self.search_on_index(room_id, request, cancel).await?
        {
            return Ok(page);
        }
        let continues_on_server = request.server_next_batch.is_some();
        let starts_on_server = request.use_server_search && request.anchor_message_id.is_none();
        if (continues_on_server || starts_on_server)
            && let Some(page) = self.search_on_server(room_id, request, cancel).await?
        {
            return Ok(page);
        }
        let anchor = request
            .anchor_message_id
            .as_deref()
            .filter(|_| !continues_on_server);
        let (messages, reached_start) = self
            .search_timeline(room_id, request, anchor, cancel)
            .await?;
        Ok(MessageSearchPage {
            messages,
            reached_start,
            server_next_batch: None,
            searched_on_server: false,
            searched_index: false,
        })
    }

    /// `None` when the search has to run locally instead. A cancelled search
    /// gets an empty page nobody is waiting for any more.
    async fn search_on_server(
        &self,
        room_id: &RoomId,
        request: &MessageSearchRequest,
        cancel: &CancellationToken,
    ) -> OpResult<Option<MessageSearchPage>> {
        let query = request.query.trim();
        let Some(criteria) =
            MessageSearchCriteria::new(query, &request.filter).filter(|_| !query.is_empty())
        else {
            return Ok(None);
        };
        let search = async {
            if !self.timelines.server_can_read(room_id).await? {
                return Ok(None);
            }
            let page = self
                .timelines
                .search_on_server(
                    ServerSearchRequest {
                        room_id: room_id.to_owned(),
                        query: query.to_owned(),
                        senders: criteria
                            .sender_ids()
                            .iter()
                            .filter_map(|sender| UserId::parse(sender).ok())
                            .collect(),
                        limit: request.limit,
                        next_batch: request.server_next_batch.clone(),
                    },
                    |message| verdict_on(&criteria, message),
                )
                .await?;
            Ok::<_, OpError>(Some(MessageSearchPage {
                messages: page.messages,
                reached_start: page.next_batch.is_none(),
                server_next_batch: page.next_batch,
                searched_on_server: true,
                searched_index: false,
            }))
        };
        cancel
            .run_until_cancelled(search)
            .await
            .unwrap_or_else(|| Ok(Some(cancelled_server_page())))
    }

    /// Searches the room's timeline, going back in it as far as
    /// `search_backwards_limit` allows.
    async fn search_timeline(
        &self,
        room_id: &RoomId,
        request: &MessageSearchRequest,
        anchor: Option<&str>,
        cancel: &CancellationToken,
    ) -> OpResult<(Vec<ChatMessageData>, bool)> {
        let Some(criteria) = MessageSearchCriteria::new(&request.query, &request.filter) else {
            return Ok((Vec::new(), true));
        };
        self.timelines
            .search_window(
                &WindowSearch::new(
                    room_id,
                    &criteria,
                    anchor,
                    request.limit,
                    request.search_backwards_limit,
                ),
                cancel,
            )
            .await
    }

    /// Keeps the index of the encrypted rooms up to date for as long as the
    /// account runs, and fills it with their history from the server.
    pub(crate) async fn run(&self, sync: Arc<SyncControl>, security: Arc<Security>) {
        let decrypted = security.events_decrypted();
        let Some(index) = self.index().await else {
            return;
        };
        let own_account = self.own_account.clone();
        let announce = move |room_id: &RoomId, coverage: &SearchIndexCoverageData| {
            if let Some(account) = own_account.upgrade() {
                account.emit(AccountEvent::SearchIndexCoverage(SearchIndexCoverage {
                    room_id: room_id.to_string(),
                    coverage: coverage.clone(),
                }));
            }
        };
        tokio::join!(
            indexer::follow_changes(&index, &self.inbox, sync.subscribe_to_states(), decrypted),
            backfill::run_backfill(
                &index,
                sync.subscribe_to_states(),
                sync.subscribe_to_reachable(),
                &self.backfill_seat,
                &announce,
            ),
            backfill::announce_coverage_changes(&index, &announce),
        );
    }

    /// What the index itself holds, which what a search shows is checked
    /// against the store on top of.
    #[cfg(test)]
    pub(crate) async fn indexed_events(&self, room_id: &RoomId, query: &str) -> Vec<String> {
        let Some(account_index) = self.index().await else {
            return Vec::new();
        };
        let groups = analyzer::query_groups(query);
        let hits = account_index
            .index
            .search(room_id.as_str(), &groups, None, 50);
        hits.map(|hits| hits.into_iter().map(|hit| hit.event_id).collect())
            .unwrap_or_default()
    }

    /// Releases the index's files, which the end of a session may be about to
    /// delete. Indexing has stopped by now.
    pub(crate) async fn close(&self) {
        for (_, cancel) in self.locked_searches().values() {
            cancel.cancel();
        }
        self.cancel_global();
        close_opened(&self.opened_index).await;
    }
}

/// Opens the index unless the account has ended, which gives `None`. The end
/// of the account waits for an opening under way, so that its folder can go
/// and the index can be opened again from then on.
async fn open_for_account(
    tasks: &AccountTasks,
    path: PathBuf,
    source: Arc<dyn IndexSource>,
    inbox: Arc<IndexInbox>,
    opened: OpenedIndex,
) -> Option<Result<Arc<AccountSearchIndex>, tantivy::TantivyError>> {
    tasks
        .run_blocking(move || {
            #[cfg(test)]
            tokio::runtime::Handle::current().block_on(crate::crypto::pause::at(OPENING_THE_INDEX));
            let index = Arc::new(AccountSearchIndex::open(&path, source, inbox)?);
            *opened.lock() = Some(index.index.clone());
            Ok(index)
        })
        .await
}

async fn close_opened(opened: &OpenedIndex) {
    let Some(index) = opened.lock().take() else {
        return;
    };
    if let Err(error) = tokio::task::spawn_blocking(move || index.close()).await {
        eprintln!("meteor: closing the search index failed: {error}");
    }
}

fn verdict_on(criteria: &MessageSearchCriteria, message: &ChatMessageData) -> ServerSearchVerdict {
    if criteria.precedes_date_range(message) {
        ServerSearchVerdict::PassedRange
    } else if criteria.matches_filters(message) {
        ServerSearchVerdict::Keep
    } else {
        ServerSearchVerdict::Skip
    }
}

fn cancelled_server_page() -> MessageSearchPage {
    MessageSearchPage {
        messages: Vec::new(),
        reached_start: false,
        server_next_batch: None,
        searched_on_server: true,
        searched_index: false,
    }
}

impl Session {
    /// See [`Search`]. The search registers before anything else: commands
    /// start in the order they were issued, so this keeps an older search from
    /// superseding a newer one and lets closing the page cancel all of it.
    pub async fn search_messages(
        &self,
        request: MessageSearchRequest,
    ) -> OpResult<MessageSearchPage> {
        let room_id = RoomId::parse(&request.room_id)
            .map_err(|error| OpError::invalid(format!("Invalid room id: {error}")))?;
        let registration = self.search.register(&room_id);
        self.known_room(room_id.as_str()).await?;
        self.search
            .run_search(&room_id, &request, &registration.cancel)
            .await
    }
}
