//! An event cache store for tests that need the SDK to wait for it.

use async_trait::async_trait;
use matrix_sdk::{
    cross_process_lock::CrossProcessLockGeneration,
    linked_chunk::{
        ChunkIdentifier, ChunkIdentifierGenerator, ChunkMetadata, LinkedChunkId, Position,
        RawChunk, Update,
    },
    ruma::{EventId, OwnedEventId, RoomId, events::relation::RelationType},
};
use matrix_sdk_base::event_cache::{
    Event, Gap,
    store::{EventCacheStore, EventCacheStoreError, MemoryStore},
};
use std::{sync::Arc, time::Duration};

/// An in-memory event cache store that takes `delay_of(event_id)` to find an
/// event, like a busy database.
pub(in crate::client) struct SlowEventLookup {
    store: MemoryStore,
    delay_of: Arc<dyn Fn(&EventId) -> Duration + Send + Sync>,
}

impl SlowEventLookup {
    pub(in crate::client) fn new(
        delay_of: impl Fn(&EventId) -> Duration + Send + Sync + 'static,
    ) -> Self {
        Self {
            store: MemoryStore::new(),
            delay_of: Arc::new(delay_of),
        }
    }
}

impl std::fmt::Debug for SlowEventLookup {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("SlowEventLookup")
            .finish_non_exhaustive()
    }
}

#[async_trait]
impl EventCacheStore for SlowEventLookup {
    type Error = EventCacheStoreError;

    async fn try_take_leased_lock(
        &self,
        lease_duration_ms: u32,
        key: &str,
        holder: &str,
    ) -> Result<Option<CrossProcessLockGeneration>, Self::Error> {
        self.store
            .try_take_leased_lock(lease_duration_ms, key, holder)
            .await
    }

    async fn handle_linked_chunk_updates(
        &self,
        linked_chunk_id: LinkedChunkId<'_>,
        updates: Vec<Update<Event, Gap>>,
    ) -> Result<(), Self::Error> {
        self.store
            .handle_linked_chunk_updates(linked_chunk_id, updates)
            .await
    }

    async fn load_all_chunks(
        &self,
        linked_chunk_id: LinkedChunkId<'_>,
    ) -> Result<Vec<RawChunk<Event, Gap>>, Self::Error> {
        self.store.load_all_chunks(linked_chunk_id).await
    }

    async fn load_all_chunks_metadata(
        &self,
        linked_chunk_id: LinkedChunkId<'_>,
    ) -> Result<Vec<ChunkMetadata>, Self::Error> {
        self.store.load_all_chunks_metadata(linked_chunk_id).await
    }

    async fn load_last_chunk(
        &self,
        linked_chunk_id: LinkedChunkId<'_>,
    ) -> Result<(Option<RawChunk<Event, Gap>>, ChunkIdentifierGenerator), Self::Error> {
        self.store.load_last_chunk(linked_chunk_id).await
    }

    async fn load_previous_chunk(
        &self,
        linked_chunk_id: LinkedChunkId<'_>,
        before_chunk_identifier: ChunkIdentifier,
    ) -> Result<Option<RawChunk<Event, Gap>>, Self::Error> {
        self.store
            .load_previous_chunk(linked_chunk_id, before_chunk_identifier)
            .await
    }

    async fn clear_all_linked_chunks(&self) -> Result<(), Self::Error> {
        self.store.clear_all_linked_chunks().await
    }

    async fn filter_duplicated_events(
        &self,
        linked_chunk_id: LinkedChunkId<'_>,
        events: Vec<OwnedEventId>,
    ) -> Result<Vec<(OwnedEventId, Position)>, Self::Error> {
        self.store
            .filter_duplicated_events(linked_chunk_id, events)
            .await
    }

    async fn find_event(
        &self,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> Result<Option<Event>, Self::Error> {
        tokio::time::sleep((self.delay_of)(event_id)).await;
        self.store.find_event(room_id, event_id).await
    }

    async fn find_event_relations(
        &self,
        room_id: &RoomId,
        event_id: &EventId,
        filter: Option<&[RelationType]>,
    ) -> Result<Vec<(Event, Option<Position>)>, Self::Error> {
        self.store
            .find_event_relations(room_id, event_id, filter)
            .await
    }

    async fn get_room_events(
        &self,
        room_id: &RoomId,
        event_type: Option<&str>,
        session_id: Option<&str>,
    ) -> Result<Vec<Event>, Self::Error> {
        self.store
            .get_room_events(room_id, event_type, session_id)
            .await
    }

    async fn save_event(&self, room_id: &RoomId, event: Event) -> Result<(), Self::Error> {
        self.store.save_event(room_id, event).await
    }

    async fn close(&self) -> Result<(), Self::Error> {
        self.store.close().await
    }

    async fn reopen(&self) -> Result<(), Self::Error> {
        self.store.reopen().await
    }

    async fn optimize(&self) -> Result<(), Self::Error> {
        self.store.optimize().await
    }

    async fn get_size(&self) -> Result<Option<usize>, Self::Error> {
        self.store.get_size().await
    }
}
