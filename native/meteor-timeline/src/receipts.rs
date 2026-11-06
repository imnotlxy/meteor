//! Who has read how far. A user's receipts are kept as a set too: a public
//! and a private one, or those of threads, may point anywhere, and which is
//! the furthest depends on where the events turn out to sit, which the caller
//! knows and this does not.

use meteor_dto::ChatReadReceiptData;
use ruma::{EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedUserId, UserId};
use std::collections::{BTreeMap, HashMap};

/// An event in timeline order, and whether it has an item receipts can sit on.
pub struct ReceiptPosition<'a> {
    pub event_id: &'a EventId,
    pub is_visible: bool,
}

#[derive(Default)]
pub struct Receipts {
    by_user: BTreeMap<OwnedUserId, BTreeMap<OwnedEventId, Option<MilliSecondsSinceUnixEpoch>>>,
}

impl Receipts {
    /// Returns whether this was news.
    pub fn apply(
        &mut self,
        user_id: &UserId,
        event_id: &EventId,
        timestamp: Option<MilliSecondsSinceUnixEpoch>,
    ) -> bool {
        self.by_user
            .entry(user_id.to_owned())
            .or_default()
            .insert(event_id.to_owned(), timestamp)
            != Some(timestamp)
    }

    /// The receipts to show on each visible event of `timeline`, oldest
    /// event first: everyone but `own_user_id` sits on the furthest event
    /// they read, or the nearest visible one before it. Users whose receipts
    /// all point outside `timeline` are left out.
    pub fn placed(
        &self,
        timeline: &[ReceiptPosition<'_>],
        own_user_id: &UserId,
    ) -> HashMap<OwnedEventId, Vec<ChatReadReceiptData>> {
        let mut last_visible = None;
        let mut shown_at: HashMap<&EventId, _> = HashMap::with_capacity(timeline.len());
        for (index, position) in timeline.iter().enumerate() {
            if position.is_visible {
                last_visible = Some(position.event_id);
            }
            shown_at.insert(position.event_id, (index, last_visible));
        }
        let mut placed: HashMap<OwnedEventId, Vec<ChatReadReceiptData>> = HashMap::new();
        for (user_id, receipts) in &self.by_user {
            if user_id == own_user_id {
                continue;
            }
            let furthest = receipts
                .iter()
                .filter_map(|(event_id, timestamp)| {
                    let event_id: &EventId = event_id;
                    let (index, visible) = shown_at.get(event_id)?;
                    Some((*index, *visible, *timestamp))
                })
                .max_by_key(|(index, ..)| *index);
            if let Some((_, Some(visible), timestamp)) = furthest {
                placed
                    .entry(visible.to_owned())
                    .or_default()
                    .push(ChatReadReceiptData {
                        user_id: user_id.to_string(),
                        timestamp: timestamp.map(|timestamp| timestamp.get().into()),
                    });
            }
        }
        placed
    }
}

#[cfg(test)]
mod tests {
    use super::{ReceiptPosition, Receipts};
    use ruma::{EventId, event_id, user_id};

    fn visible(event_id: &EventId) -> ReceiptPosition<'_> {
        ReceiptPosition {
            event_id,
            is_visible: true,
        }
    }

    fn hidden(event_id: &EventId) -> ReceiptPosition<'_> {
        ReceiptPosition {
            event_id,
            is_visible: false,
        }
    }

    #[test]
    fn a_user_sits_on_the_furthest_event_whichever_receipt_came_last() {
        let (a, b) = (event_id!("$a"), event_id!("$b"));
        let alice = user_id!("@alice:localhost");
        let mut receipts = Receipts::default();
        assert!(receipts.apply(alice, b, None));
        assert!(receipts.apply(alice, a, None));
        assert!(!receipts.apply(alice, a, None));

        let placed = receipts.placed(&[visible(a), visible(b)], user_id!("@me:localhost"));

        assert_eq!(placed.len(), 1);
        assert_eq!(placed.get(b).map(Vec::len), Some(1));
    }

    #[test]
    fn a_receipt_on_a_hidden_event_sits_on_the_visible_one_before_it() {
        let (a, b) = (event_id!("$a"), event_id!("$b"));
        let mut receipts = Receipts::default();
        receipts.apply(user_id!("@alice:localhost"), b, None);

        let placed = receipts.placed(&[visible(a), hidden(b)], user_id!("@me:localhost"));

        assert_eq!(placed.get(a).map(Vec::len), Some(1));
    }

    #[test]
    fn own_receipts_and_those_outside_the_timeline_are_left_out() {
        let a = event_id!("$a");
        let me = user_id!("@me:localhost");
        let mut receipts = Receipts::default();
        receipts.apply(me, a, None);
        receipts.apply(user_id!("@alice:localhost"), event_id!("$elsewhere"), None);

        assert!(receipts.placed(&[visible(a)], me).is_empty());
    }
}
