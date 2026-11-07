//! One timeline as Dart reads it: a range of the room's events, what of it
//! shows, and the snapshot of that. Which events a view holds and where is
//! decided here; what they read like comes from outside, one item at a time.

use meteor_dto::ChatMessageData;
use meteor_timeline::{
    item::ItemId,
    snapshot::{MessageListDiff, RepeatedId, SnapshotItems, SnapshotStore},
};
use ruma::{OwnedEventId, OwnedTransactionId};
use std::collections::HashMap;

/// Above any event's rank, which only ever gets further from zero by one per
/// event.
const LOCAL_RANK: i64 = i64::MAX / 2;

/// Where a view's event sits: lower is older. Prepending goes below zero, so
/// no rank changes on the hot paths.
type Rank = i64;

#[derive(Clone, Debug)]
struct Shown {
    rank: Rank,
    id: ItemId,
}

/// See the module's introduction.
pub(super) struct View {
    /// Everything in range, shown or not. An event hidden now may show later:
    /// what is still encrypted can turn out to be anything.
    ranks: HashMap<OwnedEventId, Rank>,
    oldest_rank: Rank,
    newest_rank: Rank,
    /// In range, oldest first, the same as `ranks`.
    order: Vec<OwnedEventId>,
    /// Oldest first, and parallel to `messages`.
    shown: Vec<Shown>,
    messages: Vec<ChatMessageData>,
    items: SnapshotItems,
    next_local_rank: Rank,
    local_ranks: HashMap<OwnedTransactionId, Rank>,
    changed: bool,
    published_once: bool,
    /// What shows changed in a way that can move read receipts: whoever sends
    /// a message has read up to it.
    reshaped: bool,
}

impl View {
    pub(super) fn new() -> Self {
        Self {
            ranks: HashMap::new(),
            oldest_rank: 0,
            newest_rank: -1,
            order: Vec::new(),
            shown: Vec::new(),
            messages: Vec::new(),
            items: SnapshotItems::from_messages(&[]),
            next_local_rank: LOCAL_RANK,
            local_ranks: HashMap::new(),
            changed: false,
            published_once: false,
            reshaped: false,
        }
    }

    pub(super) fn contains(&self, event_id: &ruma::EventId) -> bool {
        self.ranks.contains_key(event_id)
    }

    /// `None` unless the range holds both.
    pub(super) fn compare(
        &self,
        a: &ruma::EventId,
        b: &ruma::EventId,
    ) -> Option<std::cmp::Ordering> {
        Some(self.ranks.get(a)?.cmp(self.ranks.get(b)?))
    }

    pub(super) fn oldest_event(&self) -> Option<&OwnedEventId> {
        self.order.first()
    }

    /// In range, oldest first, shown or not.
    pub(super) fn order(&self) -> &[OwnedEventId] {
        &self.order
    }

    pub(super) fn messages(&self) -> &[ChatMessageData] {
        &self.messages
    }

    /// What shows, oldest first.
    pub(super) fn shown(&self) -> impl Iterator<Item = (&ItemId, &ChatMessageData)> {
        self.shown
            .iter()
            .map(|shown| &shown.id)
            .zip(self.messages.iter())
    }

    pub(super) fn note_receipts_changed(&mut self) {
        self.reshaped = true;
    }

    /// Whether receipts may sit elsewhere now, which is reset by asking.
    pub(super) fn take_reshaped(&mut self) -> bool {
        std::mem::take(&mut self.reshaped)
    }

    /// Adds `event_id` as the newest of the range. An event already in range
    /// stays where it is.
    pub(super) fn push_newest(&mut self, event_id: OwnedEventId) -> bool {
        if self.ranks.contains_key(&event_id) {
            return false;
        }
        self.newest_rank += 1;
        self.ranks.insert(event_id.clone(), self.newest_rank);
        self.order.push(event_id);
        self.reshaped = true;
        true
    }

    /// Adds events older than the range, the newest of them first.
    pub(super) fn extend_oldest(&mut self, newest_first: impl IntoIterator<Item = OwnedEventId>) {
        let mut added = Vec::new();
        for event_id in newest_first {
            if self.ranks.contains_key(&event_id) {
                continue;
            }
            self.oldest_rank -= 1;
            self.ranks.insert(event_id.clone(), self.oldest_rank);
            added.push(event_id);
        }
        added.reverse();
        self.reshaped |= !added.is_empty();
        self.order.splice(0..0, added);
    }

    /// Takes over `order`, for when more than the ends changed. What is out of
    /// range goes, and what no longer comes after what it came after is taken
    /// out and returned: it shows again once placed anew.
    pub(super) fn set_order(&mut self, order: Vec<OwnedEventId>) -> Vec<ItemId> {
        self.ranks = order
            .iter()
            .enumerate()
            .map(|(rank, id)| (id.clone(), Rank::try_from(rank).unwrap_or(Rank::MAX)))
            .collect();
        self.reshaped = true;
        self.oldest_rank = 0;
        self.newest_rank = Rank::try_from(order.len()).unwrap_or(Rank::MAX) - 1;
        self.order = order;

        let mut displaced = Vec::new();
        let mut last = Rank::MIN;
        let mut index = 0;
        while let Some(shown) = self.shown.get(index) {
            let rank = match &shown.id {
                ItemId::Event(event_id) => self.ranks.get(event_id).copied(),
                ItemId::Local(_) => Some(shown.rank),
            };
            match rank.filter(|rank| *rank > last) {
                Some(rank) => {
                    last = rank;
                    if let Some(shown) = self.shown.get_mut(index) {
                        shown.rank = rank;
                    }
                    index += 1;
                }
                None => {
                    if rank.is_some() {
                        displaced.push(shown.id.clone());
                    }
                    self.remove_at(index);
                }
            }
        }
        displaced
    }

    /// Takes in how `id` reads now, `None` if it shows nothing.
    pub(super) fn place(&mut self, id: &ItemId, message: Option<ChatMessageData>) {
        let Some(rank) = self.rank_of(id, message.is_some()) else {
            return;
        };
        let index = self.shown.partition_point(|shown| shown.rank < rank);
        let is_shown = self
            .shown
            .get(index)
            .is_some_and(|shown| shown.rank == rank);
        match (message, is_shown) {
            (None, false) => {}
            (None, true) => self.remove_at(index),
            (Some(message), true) => {
                if self.messages.get(index) != Some(&message) {
                    let slot = self.messages.get_mut(index);
                    if let Some(slot) = slot {
                        slot.clone_from(&message);
                    }
                    self.items.apply(
                        0,
                        &MessageListDiff::Set {
                            index,
                            message: Box::new(message),
                        },
                    );
                    self.changed = true;
                }
            }
            (Some(message), false) => {
                self.reshaped |= self
                    .shown
                    .get(index)
                    .is_some_and(|next| matches!(next.id, ItemId::Event(_)));
                self.shown.insert(
                    index,
                    Shown {
                        rank,
                        id: id.clone(),
                    },
                );
                self.messages.insert(index, message.clone());
                self.items.apply(
                    0,
                    &MessageListDiff::Insert {
                        index,
                        messages: vec![message],
                    },
                );
                self.changed = true;
            }
        }
    }

    fn rank_of(&mut self, id: &ItemId, shows: bool) -> Option<Rank> {
        match id {
            ItemId::Event(event_id) => self.ranks.get(event_id).copied(),
            ItemId::Local(transaction_id) => {
                if let Some(rank) = self.local_ranks.get(transaction_id) {
                    return Some(*rank);
                }
                shows.then(|| {
                    let rank = self.next_local_rank;
                    self.next_local_rank += 1;
                    self.local_ranks.insert(transaction_id.clone(), rank);
                    rank
                })
            }
        }
    }

    fn remove_at(&mut self, index: usize) {
        self.reshaped = true;
        self.shown.remove(index);
        self.messages.remove(index);
        self.items.apply(0, &MessageListDiff::Remove { index });
        self.changed = true;
    }

    /// The index of the first message at or after `event_id`, as far as the
    /// range tells.
    pub(super) fn shown_index_from(&self, event_id: &ruma::EventId) -> Option<usize> {
        let rank = *self.ranks.get(event_id)?;
        let index = self.shown.partition_point(|shown| shown.rank < rank);
        (index < self.shown.len()).then_some(index)
    }

    /// The index of the first message after `event_id`.
    pub(super) fn shown_index_after(&self, event_id: &ruma::EventId) -> Option<usize> {
        let rank = *self.ranks.get(event_id)?;
        let index = self.shown.partition_point(|shown| shown.rank <= rank);
        (index < self.shown.len()).then_some(index)
    }

    pub(super) fn set_read_marker(&mut self, index: Option<usize>) {
        self.changed |= self.items.set_read_marker(index);
    }

    /// Whether there is anything to publish, which is reset by asking. A
    /// view's first snapshot goes out even with nothing in it: Dart waits for
    /// it to know that the timeline is there.
    pub(super) fn take_change(&mut self) -> bool {
        let change = self.changed || !self.published_once;
        self.changed = false;
        self.published_once = true;
        change
    }

    /// Publishes what changed. What cannot be published counts as changed
    /// still, so the next refresh tries again.
    pub(super) fn publish(
        &mut self,
        snapshots: &SnapshotStore,
        key: &str,
        notify: impl FnOnce(u64),
    ) -> Result<(), RepeatedId> {
        if !self.take_change() {
            return Ok(());
        }
        let published = self.items.publish(snapshots, key, || false, notify);
        self.changed = published.is_err();
        published
    }

    /// The local rows shown, which come after everything else.
    pub(super) fn local_rows(&self) -> Vec<OwnedTransactionId> {
        let newest_first = self.shown.iter().rev().map_while(|shown| match &shown.id {
            ItemId::Local(transaction_id) => Some(transaction_id.clone()),
            ItemId::Event(_) => None,
        });
        newest_first.collect()
    }

    /// What shows with the message id, for telling what went wrong.
    pub(super) fn items_with_id(&self, message_id: &str) -> Vec<&ItemId> {
        let shown = self.shown();
        shown
            .filter(|(_, message)| message.id == message_id)
            .map(|(id, _)| id)
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::View;
    use meteor_dto::{ChatMessageData, plain_chat_message};
    use meteor_timeline::{
        item::ItemId,
        snapshot::{RepeatedId, SnapshotStore},
    };
    use ruma::{EventId, OwnedEventId};

    fn id(name: &str) -> OwnedEventId {
        match EventId::parse(format!("${name}")) {
            Ok(id) => id,
            Err(error) => panic!("{error}"),
        }
    }

    fn message(name: &str) -> ChatMessageData {
        ChatMessageData {
            id: name.to_owned(),
            ..plain_chat_message(
                None,
                "@a:localhost".to_owned(),
                String::new(),
                String::new(),
            )
        }
    }

    fn show(view: &mut View, name: &str) {
        view.place(&ItemId::Event(id(name)), Some(message(name)));
    }

    fn shown(view: &View) -> Vec<String> {
        view.messages().iter().map(|m| m.id.clone()).collect()
    }

    fn with(names: &[&str]) -> View {
        let mut view = View::new();
        for name in names {
            view.push_newest(id(name));
            show(&mut view, name);
        }
        view
    }

    #[test]
    fn older_events_go_in_front_in_their_order() {
        let mut view = with(&["c"]);
        view.extend_oldest([id("b"), id("a")]);
        show(&mut view, "a");
        show(&mut view, "b");

        assert_eq!(shown(&view), ["a", "b", "c"]);
    }

    #[test]
    fn an_event_that_stops_showing_comes_back_at_its_place() {
        let mut view = with(&["a", "b", "c"]);
        view.place(&ItemId::Event(id("b")), None);
        assert_eq!(shown(&view), ["a", "c"]);

        show(&mut view, "b");

        assert_eq!(shown(&view), ["a", "b", "c"]);
    }

    #[test]
    fn an_unchanged_message_changes_nothing() {
        let mut view = with(&["a"]);
        assert!(view.take_change());

        show(&mut view, "a");

        assert!(!view.take_change());
    }

    #[test]
    fn a_new_order_gives_back_what_moved_and_drops_what_left() {
        let mut view = with(&["a", "b", "c", "d"]);

        let displaced = view.set_order(vec![id("b"), id("c"), id("a")]);

        assert_eq!(displaced, [ItemId::Event(id("b")), ItemId::Event(id("c"))]);
        assert_eq!(shown(&view), ["a"]);
        show(&mut view, "b");
        show(&mut view, "c");
        assert_eq!(shown(&view), ["b", "c", "a"]);
    }

    #[test]
    fn events_go_in_front_of_local_echoes() {
        use ruma::TransactionId;
        let mut view = with(&["a"]);
        let local = ItemId::Local(TransactionId::new());
        view.place(&local, Some(message("local")));

        view.push_newest(id("b"));
        show(&mut view, "b");

        assert_eq!(shown(&view), ["a", "b", "local"]);
    }

    #[test]
    fn what_could_not_be_published_goes_out_once_it_can() {
        let snapshots = SnapshotStore::default();
        let mut view = with(&["a"]);
        let local = ItemId::Local("t".into());
        view.place(&local, Some(message("a")));

        let refused = view.publish(&snapshots, "room", |_| {});
        assert_eq!(refused, Err(RepeatedId("a".to_owned())));
        let event = ItemId::Event(id("a"));
        assert_eq!(view.items_with_id("a"), [&event, &local]);
        let refused_again = view.publish(&snapshots, "room", |_| {});
        assert_eq!(refused_again, Err(RepeatedId("a".to_owned())));
        assert_eq!(shown(&view), ["a", "a"]);

        view.place(&local, None);
        assert_eq!(view.publish(&snapshots, "room", |_| {}), Ok(()));
        let published = snapshots
            .current("room")
            .map(|snapshot| snapshot.items.len());
        assert_eq!(published, Some(1));
    }

    #[test]
    fn nothing_new_is_not_published_again() {
        let snapshots = SnapshotStore::default();
        let mut view = with(&["a"]);
        assert_eq!(view.publish(&snapshots, "room", |_| {}), Ok(()));

        let notified = std::cell::Cell::new(false);
        assert_eq!(
            view.publish(&snapshots, "room", |_| notified.set(true)),
            Ok(())
        );

        assert!(!notified.get());
    }

    #[test]
    fn the_first_snapshot_goes_out_with_nothing_to_show() {
        let mut view = View::new();
        assert!(view.take_change());
        assert!(!view.take_change());
    }
}
