//! The sliding sync connection state machine. Sans-IO: no network and no
//! clock, so a run replays exactly.
//!
//! An account runs two [`Connection`]s, one for rooms and one for encryption,
//! and the runtime around them owns everything that waits or touches a disk.
//! One turn of a connection:
//!
//! 1. [`Connection::next_request`] gives the request to send. A connection has
//!    at most one exchange going, from here until the end of step 3.
//! 2. [`Connection::on_response`] turns the answer into a [`SyncBatch`], or
//!    [`Connection::on_failure`] tells how to recover.
//! 3. The caller makes the batch durable together with [`SyncBatch::pos`], then
//!    calls [`Connection::commit`]. Only that moves the connection forward, so
//!    a crash before it repeats the same position and gets the same data.
//!
//! The position is not kept across runs here: the caller stores it and hands
//! it back to [`Connection::rooms`] or [`Connection::e2ee`]. Neither does the
//! engine keep the to-device token, which belongs to the crypto store so that
//! it moves atomically with the Olm state; see [`RequestInput`].
//!
//! The position only goes away on `M_UNKNOWN_POS`, and on the e2ee connection
//! also on a 500 to a request that carried it. Whatever else fails leaves it
//! alone, however often, and comes with [`Connection::last_failure`] for the
//! runtime to report.
//!
//! Each new connection instance takes a [`Generation`] no earlier one had, so
//! the callbacks of a replaced instance are [`Stale`] rather than taken for the
//! exchange of its successor.

mod batch;
mod config;
mod connection;
mod failure;
pub mod sticky;
mod subscriptions;
pub mod tape;
mod window;

pub use batch::{
    BatchId, EncryptionBatch, RoomBatch, StateCoverage, StateScope, StateSelectors, SyncBatch,
};
pub use config::{
    ALL_ROOMS_LIST, E2EE_CONNECTION, MAX_OPENED_ROOMS, NETWORK_TIMEOUT, POLL_TIMEOUT,
    PUSH_KEY_NEWS_CONNECTION, PUSH_KEYS_CONNECTION, PUSH_ROOM_CONNECTION, RING_WATCH_CONNECTION,
    ROOMS_CONNECTION, SHARE_ROOMS_CONNECTION,
};
pub use connection::{
    Busy, Connection, Generation, Outgoing, RequestInput, RequestToken, Stale, SubscriptionChange,
};
pub use failure::{Backoff, EarliestRetry, Recovery, SyncFailure};
