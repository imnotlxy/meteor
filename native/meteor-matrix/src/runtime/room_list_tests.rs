use super::drain;
use crate::rooms::RoomListChange;
use ruma::owned_room_id;
use tokio::sync::broadcast::{self, error::TryRecvError};

fn change() -> RoomListChange {
    RoomListChange {
        revision: 1,
        changed: vec![owned_room_id!("!a:x")],
        removed: Vec::new(),
    }
}

#[test]
fn a_burst_comes_out_as_one_event() {
    let (sender, mut changes) = broadcast::channel(4);
    for _ in 0..3 {
        let sent = sender.send(change());
        assert!(sent.is_ok());
    }
    assert!(drain(&mut changes));
    assert!(matches!(changes.try_recv(), Err(TryRecvError::Empty)));
}

#[test]
fn falling_behind_still_comes_out_as_one_event() {
    let (sender, mut changes) = broadcast::channel(1);
    for _ in 0..3 {
        let sent = sender.send(change());
        assert!(sent.is_ok());
    }
    assert!(drain(&mut changes));
    assert!(matches!(changes.try_recv(), Err(TryRecvError::Empty)));
}

#[test]
fn the_end_of_the_rooms_ends_the_forwarding() {
    let (sender, mut changes) = broadcast::channel::<RoomListChange>(1);
    drop(sender);
    assert!(!drain(&mut changes));
}
