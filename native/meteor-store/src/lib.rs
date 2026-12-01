//! The per-account SQLite state store: schema, migrations, the single writer,
//! the read pool and typed queries.
//!
//! One database holds an account's rooms, timeline, send queue and drafts, so
//! one transaction can cover what must not diverge, such as a sync response
//! and its `pos`. All writes go through one thread in order; reads run on a
//! pool of WAL connections and neither wait for writes nor hold them up.
//!
//! A write says what it holds. Synced data the homeserver can give again goes
//! through [`ReplayableTx`], without an fsync per commit; what exists nowhere
//! else goes through [`DurableTx`], which is on disk before it returns. The
//! queries for such data only exist on `DurableTx`.
//!
//! The store knows the shape of the data and nothing about sync or timeline
//! rules. It never holds to-device state: that cursor belongs to the crypto
//! store, where it commits together with the Olm changes.

mod connection;
mod error;
mod migrations;
mod queries;
#[cfg(feature = "query-stats")]
pub mod query_stats;
mod read_pool;
#[cfg(test)]
mod schema_shape;
mod sql;
mod store;
mod tx;
mod writer;

pub use error::{StoreError, is_database_damage};
pub use queries::{
    call_log::{CallLogFilter, CallLogIntent, CallLogOutcome, CallLogPosition, CallLogRow},
    chunks::{ChunkEventPosition, ChunkRow},
    drafts::{DraftKind, DraftRow},
    events::{RedactedReply, SenderEncryptionInfo, StoredEvent, ThreadCountRow},
    link_previews::LinkPreviewRow,
    members::{MemberRow, RoomMate},
    meta::{MetaKey, SyncConnection},
    receipts::{PendingReadProgressRow, PendingReadRow, ReceiptRow},
    rooms::{HeroRow, ListedRow, ListedSummary, PreviewStatus, RoomEncryption, RoomRow, Staleness},
    send_queue::{SendDependencyKind, SendKind, SendRow, SendStage},
    state::{StateRow, StrippedStateRow},
    sticky::StickyEventRow,
};
pub use read_pool::ReadStore;
pub use store::{Store, remove_database};
pub use tx::{DurableTx, ReadTx, ReplayableTx};
