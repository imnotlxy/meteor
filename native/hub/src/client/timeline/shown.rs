//! The messages a timeline shows, as one list for Dart and Rust alike.

use crate::dto::ChatMessageData;
use std::ops::Deref;

/// Exactly what the published snapshot shows: the history a rebuilt timeline
/// carries (see `CarriedHistory`) ahead of the timeline's own messages. Every
/// message Dart names, e.g. as the anchor of a search or a media page, is
/// looked up here, carried or not.
#[derive(Default)]
pub(in crate::client) struct ShownMessages {
    messages: Vec<ChatMessageData>,
    carried: usize,
}

impl Deref for ShownMessages {
    type Target = [ChatMessageData];

    fn deref(&self) -> &[ChatMessageData] {
        &self.messages
    }
}

impl ShownMessages {
    pub(super) fn new(carried: Vec<ChatMessageData>, own: Vec<ChatMessageData>) -> Self {
        let mut shown = Self::default();
        shown.join(carried, own);
        shown
    }

    /// How many carried messages come ahead of the timeline's own.
    pub(super) fn carried_len(&self) -> usize {
        self.carried
    }

    /// The timeline's own messages, which follow its items.
    #[cfg(test)]
    pub(in crate::client) fn own(&self) -> &[ChatMessageData] {
        &self.messages[self.carried..]
    }

    /// Takes the carried and the own messages apart for editing; [`join`]
    /// puts them back. Without carried history neither copies anything.
    ///
    /// [`join`]: Self::join
    pub(super) fn split(&mut self) -> (Vec<ChatMessageData>, Vec<ChatMessageData>) {
        let own = if self.carried == 0 {
            std::mem::take(&mut self.messages)
        } else {
            self.messages.split_off(self.carried)
        };
        self.carried = 0;
        (std::mem::take(&mut self.messages), own)
    }

    pub(super) fn join(&mut self, carried: Vec<ChatMessageData>, own: Vec<ChatMessageData>) {
        self.carried = carried.len();
        if carried.is_empty() {
            self.messages = own;
        } else {
            self.messages = carried;
            self.messages.extend(own);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::dto::test_chat_message;

    fn message(id: &str) -> ChatMessageData {
        ChatMessageData {
            id: id.to_owned(),
            ..test_chat_message(id, "")
        }
    }

    fn ids(messages: &[ChatMessageData]) -> Vec<&str> {
        messages.iter().map(|message| message.id.as_str()).collect()
    }

    #[test]
    fn carried_messages_are_shown_ahead_of_the_own_ones() {
        let mut shown = ShownMessages::new(vec![message("c")], vec![message("a"), message("b")]);
        assert_eq!(ids(&shown), ["c", "a", "b"]);
        assert_eq!(ids(shown.own()), ["a", "b"]);

        let (carried, mut own) = shown.split();
        assert_eq!(ids(&carried), ["c"]);
        own.push(message("d"));
        shown.join(Vec::new(), own);
        assert_eq!(ids(&shown), ["a", "b", "d"]);
        assert_eq!(ids(shown.own()), ["a", "b", "d"]);
    }
}
