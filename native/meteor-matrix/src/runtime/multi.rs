//! What an account shows of itself while another one is in front.

use crate::accounts::Account;
use crate::rooms::{RoomListRow, RoomsModel};
use meteor_dto::AccountUnreadData;
use std::sync::Arc;
use tokio::sync::broadcast::error::RecvError;

/// Keeps the account's total up to date for as long as it runs. A receiver
/// that lagged only missed changes the next look at the list shows anyway.
pub(super) async fn follow_unread(account: Arc<Account>, rooms: Arc<RoomsModel>) {
    let mut changes = rooms.subscribe();
    loop {
        account.publish_unread(total_of(&rooms.snapshot().rows));
        if matches!(changes.recv().await, Err(RecvError::Closed)) {
            return;
        }
        account.room_for_events().await;
    }
}

pub(super) fn total_of(rows: &[Arc<RoomListRow>]) -> AccountUnreadData {
    rows.iter()
        .fold(AccountUnreadData::default(), |total, row| {
            AccountUnreadData {
                unread_count: total.unread_count.saturating_add(row.unread.unread_count),
                unread_mentions_count: total
                    .unread_mentions_count
                    .saturating_add(row.unread.unread_mentions_count),
            }
        })
}

#[cfg(test)]
#[path = "multi_tests.rs"]
mod tests;
