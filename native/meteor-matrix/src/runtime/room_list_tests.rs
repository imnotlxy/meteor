use super::{Pending, encoded_room_list};
use crate::rooms::{RoomListChange, RoomListRow};
use ruma::{OwnedRoomId, owned_room_id};
use std::{collections::BTreeSet, sync::Arc};
use tokio::sync::broadcast;

fn known() -> BTreeSet<OwnedRoomId> {
    BTreeSet::from([owned_room_id!("!a:x"), owned_room_id!("!b:x")])
}

fn change(changed: &[OwnedRoomId], removed: &[OwnedRoomId]) -> RoomListChange {
    RoomListChange {
        revision: 1,
        changed: changed.to_vec(),
        removed: removed.to_vec(),
    }
}

#[test]
fn a_known_room_changing_is_news_of_that_room_alone() {
    let mut pending = Pending::default();
    pending.add(change(&[owned_room_id!("!a:x")], &[]), &known());
    assert!(!pending.whole_list);
    assert_eq!(pending.changed, BTreeSet::from([owned_room_id!("!a:x")]));
}

#[test]
fn a_new_room_or_one_gone_takes_the_whole_list() {
    let mut new = Pending::default();
    new.add(change(&[owned_room_id!("!new:x")], &[]), &known());
    assert!(new.whole_list);

    let mut gone = Pending::default();
    gone.add(change(&[], &[owned_room_id!("!a:x")]), &known());
    assert!(gone.whole_list);
}

#[test]
fn a_burst_comes_out_as_one_change_per_room() {
    let (sender, mut changes) = broadcast::channel(4);
    for _ in 0..3 {
        let sent = sender.send(change(&[owned_room_id!("!a:x")], &[]));
        assert!(sent.is_ok());
    }
    let mut pending = Pending::default();
    assert!(pending.drain(&mut changes, &known()));
    assert_eq!(pending.changed.len(), 1);
    assert!(!pending.whole_list);
}

#[test]
fn falling_behind_takes_the_whole_list() {
    let (sender, mut changes) = broadcast::channel(1);
    for _ in 0..3 {
        let sent = sender.send(change(&[owned_room_id!("!a:x")], &[]));
        assert!(sent.is_ok());
    }
    let mut pending = Pending::default();
    assert!(pending.drain(&mut changes, &known()));
    assert!(pending.whole_list);
}

#[test]
fn the_end_of_the_rooms_ends_the_forwarding() {
    let (sender, mut changes) = broadcast::channel::<RoomListChange>(1);
    drop(sender);
    assert!(!Pending::default().drain(&mut changes, &known()));
}

#[test]
fn rows_join_into_one_json_list() {
    let rows: Vec<Arc<RoomListRow>> = Vec::new();
    assert_eq!(encoded_room_list(&rows).into_string(), "[]");
}
