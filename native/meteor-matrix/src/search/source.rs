//! What the index is built from, kept apart from how the account stores it.
//! The index only ever asks for the current state of things, so that the order
//! events arrive in changes nothing, and it never sees a Matrix event: what
//! decides how an event reads stays with those who hold the event.

use async_trait::async_trait;
use meteor_net::NetError;
use meteor_store::StoreError;
use ruma::{OwnedEventId, OwnedRoomId, RoomId};

/// Why the source had no answer. What the server said decides when it gets
/// asked again.
#[derive(Debug, thiserror::Error)]
pub enum SourceError {
    #[error("store: {0}")]
    Store(#[from] StoreError),
    #[error("server: {0}")]
    Net(#[from] NetError),
    #[error("{0}")]
    Local(String),
}

/// A room the index is for, and how recently something happened in it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct EncryptedRoom {
    pub room_id: OwnedRoomId,
    pub recency: Option<i64>,
    /// It has a [`ChunkContent::BridgedGap`], and the backfill waits for that
    /// to close: until then what it finds in the room is not what is missing.
    pub is_bridging: bool,
}

/// How an event bears on the index.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum EventEffect {
    /// Nothing can be told before its key arrives.
    Undecrypted,
    /// A message, which the event itself is.
    Message,
    /// Changes what the message with this ID reads like.
    Replaces(OwnedEventId),
    /// Takes away the message or the edit with this ID, which the event may
    /// be the leftover of.
    Redacts(OwnedEventId),
    /// None at all.
    None,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SourceEvent {
    pub event_id: OwnedEventId,
    pub effect: EventEffect,
}

/// A stretch of a room's ordered history.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ChunkContent {
    /// Oldest first.
    Events(Vec<SourceEvent>),
    /// History that is missing here, and the token that leads into it.
    Gap(String),
    /// History that is missing here, which the timelines are fetching
    /// themselves. Its pages reach the index as any page of theirs does, so
    /// that a walk of its own would only fetch them over again.
    BridgedGap,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SourceChunk {
    pub id: u64,
    pub content: ChunkContent,
}

/// What the source makes of a message right now.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum MessageState {
    /// Waits for its key, and until then says nothing.
    Undecrypted,
    /// Reads like this, with its newest valid edit taken into account.
    Readable {
        timestamp: i64,
        /// Separate texts, which a phrase cannot span.
        texts: Vec<String>,
        /// The edits that stand, valid or not.
        edits: Vec<String>,
    },
    /// Redacted, or nothing a search finds.
    Gone,
}

/// A page of history on its way past the source, which holds it from then on.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SourcePage {
    /// Oldest first.
    pub events: Vec<SourceEvent>,
    /// Leads further back; `None` at the start of the room.
    pub end: Option<String>,
    /// Events the page put in the timeline's order, which says nothing of
    /// whether it arrived at what the store held in order before.
    pub placed: Vec<OwnedEventId>,
}

/// See the module's introduction.
#[async_trait]
pub trait IndexSource: Send + Sync + 'static {
    /// The encrypted rooms the account is in.
    async fn encrypted_rooms(&self) -> Result<Vec<EncryptedRoom>, SourceError>;

    async fn is_encrypted(&self, room_id: &RoomId) -> Result<bool, SourceError>;

    /// The newest chunk of the room's ordered history.
    async fn newest_chunk(&self, room_id: &RoomId) -> Result<Option<SourceChunk>, SourceError>;

    /// The chunk that comes before the one with the ID `chunk`.
    async fn chunk_before(
        &self,
        room_id: &RoomId,
        chunk: u64,
    ) -> Result<Option<SourceChunk>, SourceError>;

    /// The chunk the event has its place in, if it has one.
    async fn chunk_of(
        &self,
        room_id: &RoomId,
        event_id: OwnedEventId,
    ) -> Result<Option<u64>, SourceError>;

    /// Whether any of the events has its place in the ordered history, unlike
    /// those that only went past on a page.
    async fn any_in_order(
        &self,
        room_id: &RoomId,
        events: Vec<OwnedEventId>,
    ) -> Result<bool, SourceError>;

    /// Those of the events that the source holds.
    async fn events(
        &self,
        room_id: &RoomId,
        events: Vec<OwnedEventId>,
    ) -> Result<Vec<SourceEvent>, SourceError>;

    /// The state of each of the messages the source holds, in one moment of
    /// it. A message it doesn't hold is left out: what relates to it has
    /// nothing to go on yet.
    async fn messages(
        &self,
        room_id: &RoomId,
        messages: Vec<OwnedEventId>,
    ) -> Result<Vec<(OwnedEventId, MessageState)>, SourceError>;

    /// Fetches the page of history that `from` leads to, the latest messages
    /// without it, and stores it, in the timeline's order where it fits there.
    /// Dropping the future abandons the request.
    async fn history_page(
        &self,
        room_id: &RoomId,
        from: Option<&str>,
        limit: u16,
    ) -> Result<SourcePage, SourceError>;
}
