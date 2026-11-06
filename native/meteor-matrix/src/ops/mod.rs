//! Account and room operations that are plain requests.

mod rooms_create;

pub use rooms_create::{DirectChatLocks, NewRoom, create_direct_chat, create_room};
