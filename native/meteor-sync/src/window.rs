//! How much of the room list a connection asks for.

use crate::config::{GROWTH, PRIMING_END};

/// Starts small so that the top of the list arrives quickly, then grows until
/// it covers every room, and only then does the connection long-poll.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum ListWindow {
    Priming,
    Growing {
        /// The rooms the last answer covered; the next range adds to these.
        fetched: u32,
        covers_all: bool,
        /// Where the range stands once it covers every room.
        end: u32,
    },
}

impl ListWindow {
    /// The inclusive end of the range to ask for, the start always being 0.
    /// `count` is what the server last said the list holds, if known.
    pub(crate) fn requested_end(self, count: Option<u32>) -> u32 {
        match self {
            Self::Priming => PRIMING_END,
            Self::Growing {
                covers_all: true,
                end,
                ..
            } => end,
            Self::Growing { fetched, .. } => {
                let wanted = fetched.saturating_add(GROWTH);
                count
                    .map_or(wanted, |count| wanted.min(count))
                    .saturating_sub(1)
            }
        }
    }

    /// The window after an answer to a request for `requested_end`, with
    /// `count` being the size of the list if the answer told it. A list that
    /// grew past a window covering all of it goes back to growing.
    pub(crate) fn after_answer(self, requested_end: u32, count: Option<u32>) -> Self {
        match (self, count) {
            (Self::Priming, _) => Self::Growing {
                fetched: 0,
                covers_all: false,
                end: 0,
            },
            (growing, None) => growing,
            (Self::Growing { .. }, Some(count)) => {
                let last_room = count.saturating_sub(1);
                if requested_end < last_room {
                    Self::Growing {
                        fetched: requested_end.saturating_add(1),
                        covers_all: false,
                        end: requested_end,
                    }
                } else {
                    Self::Growing {
                        fetched: last_room,
                        covers_all: true,
                        end: last_room,
                    }
                }
            }
        }
    }

    pub(crate) fn covers_all(self) -> bool {
        matches!(
            self,
            Self::Growing {
                covers_all: true,
                ..
            }
        )
    }
}
