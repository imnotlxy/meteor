//! Composing, sending and changing messages, and what the parts of a message turn into for Dart.

pub(super) mod actions;
pub(super) mod content;
pub(super) mod drafts;
pub(super) mod edit_history;
#[cfg(test)]
pub(super) mod edit_history_tests;
pub(super) mod html;
pub(super) mod pinned;
#[cfg(test)]
pub(super) mod poll_live_tests;
pub(super) mod poll_outcomes;
#[cfg(test)]
pub(super) mod poll_tests;
pub(super) mod reaction_shortcodes;
pub(super) mod redactions;
pub(super) mod send_queue;
#[cfg(test)]
pub(super) mod shortcode_lookup_tests;
pub(super) mod spoilers;
