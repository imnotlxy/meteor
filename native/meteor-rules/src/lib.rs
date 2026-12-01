//! Pure product rules shared by the room list and the timeline: content
//! conversion, preview text, HTML, spoilers, poll results, highlights, edit
//! validity. No I/O.

pub mod animation;
pub mod blurhash;
pub mod calls;
pub mod content;
pub mod document;
pub mod edits;
pub mod emoticons;
pub mod highlights;
pub mod html;
pub mod html_budget;
pub mod link_previews;
pub mod names;
pub mod polls;
pub mod preview;
pub mod raw;
pub mod reactions;
pub mod redactions;
pub mod reply_quote;
pub mod room_events;
pub mod spoilers;
pub mod text;
pub mod unknown_msgtypes;
pub mod verdict;
