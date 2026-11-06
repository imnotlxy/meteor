//! The send queue: what the user sends, on its way to the server.
//!
//! A row goes into `send_queue` in a durable transaction before anything else
//! happens, under a transaction ID that stays the same across retries, so the
//! worst a crash can do is send the same request again, which the server
//! answers with the event it made the first time. Encrypting happens for each
//! attempt, and a second attempt reusing the ID gets the same answer whatever
//! its ciphertext.
//!
//! [`run`] is the only thing that sends. Each row that can start gets a task,
//! with [`Lane`](request::Lane) and [`OrderKey`](request::OrderKey) saying what
//! has to wait for what. A row that gets no answer waits on its own, for any
//! sign of the server, which doesn't take sync.
//!
//! A row can wait for another row through `send_dependencies`: the redaction
//! of a reaction that is still being sent, or the message of an upload. Marking
//! a row sent completes those in the same transaction, so a crash finds them
//! either still waiting or ready to go.
//!
//! This replaces the SDK's send queue, `Timeline::send` and its handles, and
//! the backoff around them, for which the queue had to be disabled and resumed.

mod actions;
mod attachments;
mod content;
mod drafts;
mod echo;
mod events;
mod limits;
mod machine_messages;
mod pipeline;
mod queue;
mod request;
mod runner;

pub use actions::SendTarget;
pub use attachments::follow_uploads;
pub use content::{OutgoingText, PollDraft};
pub use drafts::draft_wording;
pub(crate) use drafts::imported_draft;
pub use echo::{LocalEcho, SendUpdate, apply_to_aggregator};
pub use limits::RoomGates;
pub use machine_messages::MachineMessages;
pub use pipeline::{MediaUploader, NoUploader, RoomMessages, UploadError};
pub use queue::{SendOutcome, SendQueue};
pub(crate) use request::{QueuedRequest, Target};
pub use request::{SendFailure, unsent_attachment};
pub use runner::run;

#[cfg(test)]
mod crash_tests;
#[cfg(test)]
mod live_tests;
#[cfg(test)]
mod machine_tests;
#[cfg(test)]
mod queue_tests;
#[cfg(test)]
mod recovery_tests;
#[cfg(test)]
mod send_tests;
#[cfg(test)]
mod unsettled_tests;
