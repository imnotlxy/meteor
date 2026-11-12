//! One query over several rooms: which rooms it reaches, the order of what
//! it finds, and which room each result is said to be in.

use crate::search::analyzer::query_groups;
use crate::search::index::{HitPosition, IndexChange, MessageIndex, RoomHit};
use crate::testing::scratch_dir;
use std::path::Path;

const HERE: &str = "!here:localhost";
const THERE: &str = "!there:localhost";
const ELSEWHERE: &str = "!elsewhere:localhost";

fn opened(path: &Path) -> MessageIndex {
    match MessageIndex::open(path) {
        Ok(index) => index,
        Err(error) => panic!("the index should open: {error}"),
    }
}

fn said(index: &MessageIndex, room_id: &str, event_id: &str, timestamp: i64) {
    let change = IndexChange::Upsert {
        event_id: event_id.to_owned(),
        room_id: room_id.to_owned(),
        timestamp,
        texts: vec!["needle in a haystack".to_owned()],
        edits: Vec::new(),
    };
    if let Err(error) = index.apply(vec![change]) {
        panic!("the message should be indexed: {error}");
    }
}

fn found(
    index: &MessageIndex,
    rooms: &[&str],
    position: Option<&HitPosition>,
    limit: usize,
) -> Vec<RoomHit> {
    let rooms: Vec<String> = rooms.iter().map(|room| (*room).to_owned()).collect();
    match index.search_rooms(&rooms, &query_groups("needle"), position, limit) {
        Ok(hits) => hits,
        Err(error) => panic!("the search should run: {error}"),
    }
}

fn named(hits: &[RoomHit]) -> Vec<(&str, &str)> {
    hits.iter()
        .map(|found| (found.room_id.as_str(), found.hit.event_id.as_str()))
        .collect()
}

/// Every message is a commit of its own here, and so a segment of its own
/// until a merge: the rooms are told apart across segments.
fn three_rooms(path: &Path) -> MessageIndex {
    let index = opened(path);
    said(&index, HERE, "$here-old", 10);
    said(&index, THERE, "$there-old", 20);
    said(&index, ELSEWHERE, "$elsewhere", 30);
    said(&index, HERE, "$here-new", 40);
    said(&index, THERE, "$there-new", 50);
    index
}

#[test]
fn the_rooms_asked_for_are_searched_together_newest_first() {
    let dir = scratch_dir("search-rooms");
    let index = three_rooms(&dir.join("index"));

    let hits = found(&index, &[HERE, THERE], None, 10);

    assert_eq!(
        named(&hits),
        [
            (THERE, "$there-new"),
            (HERE, "$here-new"),
            (THERE, "$there-old"),
            (HERE, "$here-old"),
        ]
    );
}

#[test]
fn a_room_not_asked_for_is_left_out() {
    let dir = scratch_dir("search-rooms");
    let index = three_rooms(&dir.join("index"));

    let hits = found(&index, &[ELSEWHERE, "!unknown:localhost"], None, 10);

    assert_eq!(named(&hits), [(ELSEWHERE, "$elsewhere")]);
    assert!(found(&index, &[], None, 10).is_empty());
}

#[test]
fn a_search_of_several_rooms_goes_on_where_it_stopped() {
    let dir = scratch_dir("search-rooms");
    let index = three_rooms(&dir.join("index"));
    said(&index, HERE, "$here-same", 20);
    let rooms = [HERE, THERE, ELSEWHERE];

    let first = found(&index, &rooms, None, 3);
    assert_eq!(
        named(&first),
        [
            (THERE, "$there-new"),
            (HERE, "$here-new"),
            (ELSEWHERE, "$elsewhere"),
        ]
    );
    let mut position = HitPosition {
        timestamp: 30,
        seen_at_timestamp: vec!["$elsewhere".to_owned()],
    };
    let second = found(&index, &rooms, Some(&position), 1);
    assert_eq!(second.len(), 1);
    assert_eq!(second[0].hit.timestamp, 20);
    position.timestamp = 20;
    position.seen_at_timestamp = vec![second[0].hit.event_id.clone()];

    let rest = found(&index, &rooms, Some(&position), 10);

    assert_eq!(rest.len(), 2);
    assert_eq!(rest[0].hit.timestamp, 20);
    assert_ne!(rest[0].hit.event_id, second[0].hit.event_id);
    assert_eq!(named(&rest)[1], (HERE, "$here-old"));
}

#[test]
fn rooms_sharing_a_segment_are_told_apart() {
    let dir = scratch_dir("search-rooms");
    let index = opened(&dir.join("index"));
    let batch = [
        (HERE, "$a", 1),
        (THERE, "$b", 2),
        (HERE, "$c", 3),
        (THERE, "$d", 4),
    ]
    .into_iter()
    .map(|(room_id, event_id, timestamp)| IndexChange::Upsert {
        event_id: event_id.to_owned(),
        room_id: room_id.to_owned(),
        timestamp,
        texts: vec!["needle".to_owned()],
        edits: Vec::new(),
    })
    .collect();
    if let Err(error) = index.apply(batch) {
        panic!("the messages should be indexed: {error}");
    }

    let hits = found(&index, &[THERE, HERE], None, 10);

    assert_eq!(
        named(&hits),
        [(THERE, "$d"), (HERE, "$c"), (THERE, "$b"), (HERE, "$a")]
    );
}
