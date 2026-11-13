//! The call log reads back by page, keeps what the user did to a call while
//! the call is drawn anew, and counts the missed calls not seen.

use crate::{CallLogFilter, CallLogIntent, CallLogOutcome, CallLogRow, Store, StoredEvent};
use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedRoomId, RoomId, UInt, event_id,
    events::TimelineEventType, events::room::member::MembershipState, owned_user_id, room_id,
    serde::Raw,
};
use tempfile::TempDir;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn at(millis: u32) -> MilliSecondsSinceUnixEpoch {
    MilliSecondsSinceUnixEpoch(UInt::from(millis))
}

pub(super) fn call(room_id: &RoomId, anchor: &str, started_at: u32) -> CallLogRow {
    CallLogRow {
        room_id: room_id.to_owned(),
        anchor: EventId::parse(anchor).unwrap_or_else(|error| panic!("{anchor}: {error}")),
        started_at: at(started_at),
        ended_at: Some(at(started_at + 100)),
        started_by: owned_user_id!("@alice:server"),
        intent: Some(CallLogIntent::Video),
        outcome: CallLogOutcome::Missed,
        is_open: false,
        participants: vec![owned_user_id!("@alice:server")],
        decliners: vec![],
        hidden: false,
        seen: false,
    }
}

async fn store_with_rooms(
    rooms: &[&RoomId],
) -> Result<(Store, TempDir), Box<dyn std::error::Error>> {
    let directory = tempfile::tempdir()?;
    let store = Store::open(directory.path().join("meteor.sqlite3")).await?;
    let rooms: Vec<OwnedRoomId> = rooms.iter().map(|room| (*room).to_owned()).collect();
    store
        .write_durable(move |tx| {
            for room_id in rooms {
                tx.put_room(&crate::RoomRow {
                    membership: MembershipState::Join,
                    ..super::tests::room(room_id)
                })?;
            }
            Ok(())
        })
        .await?;
    Ok((store, directory))
}

fn anchors(rows: &[CallLogRow]) -> Vec<&str> {
    rows.iter().map(|row| row.anchor.as_str()).collect()
}

#[tokio::test]
async fn calls_come_newest_first_a_page_at_a_time() -> TestResult {
    let (here, there) = (room_id!("!here:server"), room_id!("!there:server"));
    let (store, _directory) = store_with_rooms(&[here, there]).await?;
    store
        .write_replayable(move |tx| {
            tx.replace_room_calls(here, &[call(here, "$a", 10), call(here, "$c", 30)])?;
            tx.replace_room_calls(
                there,
                &[
                    call(there, "$b", 20),
                    CallLogRow {
                        outcome: CallLogOutcome::Ended,
                        ..call(there, "$d", 40)
                    },
                ],
            )
        })
        .await?;

    let filter = CallLogFilter::default();
    let first = store
        .read(move |tx| tx.call_log_page(None, 3, &filter))
        .await?;
    assert_eq!(anchors(&first), ["$d", "$c", "$b"]);
    let last = first[2].position();
    let filter = CallLogFilter::default();
    let rest = store
        .read(move |tx| tx.call_log_page(Some(&last), 3, &filter))
        .await?;
    assert_eq!(anchors(&rest), ["$a"]);

    let missed = CallLogFilter {
        missed_only: true,
        matching: None,
    };
    let missed = store
        .read(move |tx| tx.call_log_page(None, 10, &missed))
        .await?;
    assert_eq!(anchors(&missed), ["$c", "$b", "$a"]);
    Ok(())
}

#[tokio::test]
async fn a_search_finds_the_calls_of_rooms_and_of_people() -> TestResult {
    let (here, there) = (room_id!("!here:server"), room_id!("!there:server"));
    let (store, _directory) = store_with_rooms(&[here, there]).await?;
    store
        .write_replayable(move |tx| {
            tx.replace_room_calls(here, &[call(here, "$here", 10)])?;
            tx.replace_room_calls(
                there,
                &[
                    CallLogRow {
                        participants: vec![
                            owned_user_id!("@alice:server"),
                            owned_user_id!("@bob:server"),
                        ],
                        ..call(there, "$with_bob", 20)
                    },
                    call(there, "$without_bob", 30),
                    CallLogRow {
                        started_by: owned_user_id!("@bob:server"),
                        ..call(there, "$started_by_bob", 40)
                    },
                ],
            )
        })
        .await?;
    let search = |rooms: Vec<OwnedRoomId>, users| {
        let filter = CallLogFilter {
            missed_only: false,
            matching: Some((rooms, users)),
        };
        store.read(move |tx| tx.call_log_page(None, 10, &filter))
    };

    assert_eq!(
        anchors(&search(vec![here.to_owned()], vec![]).await?),
        ["$here"]
    );
    assert_eq!(
        anchors(&search(vec![], vec![owned_user_id!("@bob:server")]).await?),
        ["$started_by_bob", "$with_bob"]
    );
    assert!(search(vec![], vec![]).await?.is_empty());
    Ok(())
}

#[tokio::test]
async fn a_call_drawn_anew_keeps_what_the_user_did_to_it() -> TestResult {
    let room = room_id!("!room:server");
    let (store, _directory) = store_with_rooms(&[room]).await?;
    store
        .write_replayable(move |tx| {
            tx.replace_room_calls(
                room,
                &[call(room, "$hidden", 10), call(room, "$seen", 1_000)],
            )
        })
        .await?;
    store
        .write_durable(move |tx| {
            tx.hide_call(room, event_id!("$hidden"))?;
            tx.mark_missed_calls_seen()
        })
        .await?;

    let changed = store
        .write_replayable(move |tx| {
            tx.replace_room_calls(
                room,
                &[
                    CallLogRow {
                        participants: vec![],
                        ..call(room, "$hidden", 10)
                    },
                    // History brought an earlier start of the second call.
                    call(room, "$earlier", 990),
                ],
            )
        })
        .await?;

    assert!(changed);
    let calls = store.read(move |tx| tx.room_calls(room)).await?;
    assert_eq!(anchors(&calls), ["$hidden", "$earlier"]);
    assert!(calls[0].hidden && calls[0].participants.is_empty());
    assert!(calls[1].seen && !calls[1].hidden);
    let same = calls.clone();
    let unchanged = store
        .write_replayable(move |tx| tx.replace_room_calls(room, &same))
        .await?;
    assert!(!unchanged);
    Ok(())
}

#[tokio::test]
async fn missed_calls_count_until_seen_or_hidden_and_only_in_joined_rooms() -> TestResult {
    let (joined, left) = (room_id!("!joined:server"), room_id!("!left:server"));
    let (store, _directory) = store_with_rooms(&[joined]).await?;
    store
        .write_replayable(move |tx| {
            tx.replace_room_calls(
                joined,
                &[
                    call(joined, "$old", 5),
                    call(joined, "$a", 10),
                    call(joined, "$b", 20),
                    CallLogRow {
                        outcome: CallLogOutcome::Declined,
                        ..call(joined, "$declined", 30)
                    },
                ],
            )?;
            tx.replace_room_calls(left, &[call(left, "$elsewhere", 40)])
        })
        .await?;
    let unseen = || store.read(|tx| tx.unseen_missed_calls(at(10)));

    assert_eq!(unseen().await?, 2);
    store
        .write_durable(move |tx| tx.hide_call(joined, event_id!("$a")))
        .await?;
    assert_eq!(unseen().await?, 1);
    let shown = store
        .read(|tx| tx.call_log_page(None, 10, &CallLogFilter::default()))
        .await?;
    assert_eq!(anchors(&shown), ["$declined", "$b", "$old"]);
    let marked = store
        .write_durable(|tx| tx.mark_missed_calls_seen())
        .await?;
    assert!(marked);
    assert_eq!(unseen().await?, 0);
    Ok(())
}

#[tokio::test]
async fn a_call_still_ringing_is_missed_only_once_it_ends() -> TestResult {
    let room = room_id!("!room:server");
    let (store, _directory) = store_with_rooms(&[room]).await?;
    let ringing = CallLogRow {
        is_open: true,
        ended_at: None,
        ..call(room, "$ringing", 10)
    };
    store
        .write_replayable(move |tx| tx.replace_room_calls(room, &[ringing]))
        .await?;
    let unseen = || store.read(|tx| tx.unseen_missed_calls(at(0)));
    let missed = || {
        store.read(|tx| {
            tx.call_log_page(
                None,
                10,
                &CallLogFilter {
                    missed_only: true,
                    ..CallLogFilter::default()
                },
            )
        })
    };

    assert_eq!(unseen().await?, 0);
    assert!(missed().await?.is_empty());
    let marked = store
        .write_durable(|tx| tx.mark_missed_calls_seen())
        .await?;
    assert!(!marked);
    store
        .write_replayable(move |tx| tx.replace_room_calls(room, &[call(room, "$ringing", 10)]))
        .await?;
    assert_eq!(unseen().await?, 1);
    assert_eq!(anchors(&missed().await?), ["$ringing"]);
    Ok(())
}

fn call_event(room_id: &RoomId, id: &str, ts: u32, event_type: &str) -> StoredEvent {
    let raw = format!(r#"{{"type":"{event_type}","event_id":"{id}"}}"#);
    StoredEvent {
        room_id: room_id.to_owned(),
        event_id: EventId::parse(id).unwrap_or_else(|error| panic!("{id}: {error}")),
        sender: owned_user_id!("@alice:server"),
        ts: at(ts),
        event_type: event_type.into(),
        raw: Raw::from_json_string(raw).unwrap_or_else(|error| panic!("{error}")),
        decrypted: None,
        utd_session_id: None,
        encryption_info: None,
        relates_to: None,
        rel_type: None,
        thread_root: None,
        push_actions: None,
        redacted: false,
    }
}

#[tokio::test]
async fn the_events_of_calls_are_found_clear_or_decrypted() -> TestResult {
    let (room, quiet) = (room_id!("!room:server"), room_id!("!quiet:server"));
    let (store, _directory) = store_with_rooms(&[room, quiet]).await?;
    let decrypted = StoredEvent {
        decrypted: Some(Raw::from_json_string(
            r#"{"type":"org.matrix.msc4075.rtc.notification","event_id":"$ring"}"#.to_owned(),
        )?),
        ..call_event(room, "$ring", 20, "m.room.encrypted")
    };
    let stored = [
        call_event(room, "$member", 10, "org.matrix.msc4143.rtc.member"),
        decrypted,
        call_event(room, "$encrypted", 30, "m.room.encrypted"),
        call_event(room, "$message", 40, "m.room.message"),
        StoredEvent {
            redacted: true,
            ..call_event(room, "$redacted", 50, "m.rtc.decline")
        },
        call_event(
            quiet,
            "$chat",
            60,
            TimelineEventType::RoomMessage.to_string().as_str(),
        ),
    ];
    store
        .write_replayable(move |tx| {
            for event in &stored {
                tx.put_event(event)?;
            }
            Ok(())
        })
        .await?;

    let found = store.read(move |tx| tx.call_events(room)).await?;
    let ids: Vec<&str> = found.iter().map(|event| event.event_id.as_str()).collect();
    assert_eq!(ids, ["$member", "$ring"]);
    let rooms = store.read(|tx| tx.rooms_with_call_events()).await?;
    assert_eq!(rooms, [room.to_owned()]);
    Ok(())
}
