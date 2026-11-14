//! Typed queries, one module per group of tables, as methods on
//! [`crate::ReadTx`], [`crate::ReplayableTx`] and [`crate::DurableTx`].

pub(crate) mod account_data;
pub(crate) mod call_log;
pub(crate) mod chunks;
pub(crate) mod drafts;
pub(crate) mod events;
pub(crate) mod link_previews;
pub(crate) mod members;
pub(crate) mod meta;
pub(crate) mod receipts;
pub(crate) mod rooms;
pub(crate) mod send_queue;
pub(crate) mod state;
pub(crate) mod sticky;
pub(crate) mod unread_baselines;

#[cfg(test)]
mod call_log_tests;
#[cfg(test)]
mod tests;
