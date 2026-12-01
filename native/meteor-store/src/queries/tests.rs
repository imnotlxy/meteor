//! Every table reads back what was written, and the rules the queries promise.

use super::{
    chunks::{EVENT_POSITION_SQL, gap_with_token_sql, last_chunk_sql},
    events::{
        THREAD_ROOTS_AMONG_SQL, UNDECRYPTED_AMONG_SQL, aggregated_events_of_many_sql,
        call_events_sql, events_among_sql, events_missing_session_sql, messages_newest_first_sql,
        related_events_of_many_sql, related_events_sql, rooms_with_call_events_sql,
        thread_events_sql,
    },
    members::{MESSAGES_SENT_LAST_SQL, MESSAGES_TELLING_OF_CONTACT},
    rooms::{ROOMS_NEEDING_BACKFILL_SQL, ROOMS_UPGRADED_FROM_SQL, ROOMS_UPGRADED_TO_SQL},
};
use crate::{
    ChunkEventPosition, ChunkRow, DraftKind, DraftRow, HeroRow, LinkPreviewRow, ListedRow,
    ListedSummary, MemberRow, MetaKey, PendingReadProgressRow, PendingReadRow, PreviewStatus,
    ReceiptRow, RoomEncryption, RoomRow, SendDependencyKind, SendKind, SendRow, SendStage,
    Staleness, StateRow, StickyEventRow, Store, StoreError, StoredEvent, StrippedStateRow,
    SyncConnection,
};
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedRoomId, OwnedTransactionId, RoomId, TransactionId, UInt,
    event_id,
    events::{
        GlobalAccountDataEventType, RoomAccountDataEventType, StateEventType, TimelineEventType,
        receipt::{ReceiptThread, ReceiptType},
        relation::RelationType,
        room::member::MembershipState,
    },
    mxc_uri, owned_event_id, owned_room_id, owned_user_id, room_id,
    serde::Raw,
    user_id,
};
use rusqlite::{Connection, params_from_iter, types::Value};
use std::path::PathBuf;
use tempfile::TempDir;

type TestResult = Result<(), Box<dyn std::error::Error>>;

struct Fixture {
    store: Store,
    path: PathBuf,
    _directory: TempDir,
}

async fn fixture() -> Result<Fixture, Box<dyn std::error::Error>> {
    let directory = tempfile::tempdir()?;
    let path = directory.path().join("meteor.sqlite3");
    Ok(Fixture {
        store: Store::open(&path).await?,
        path,
        _directory: directory,
    })
}

fn raw<T>(json: &str) -> Result<Raw<T>, serde_json::Error> {
    Raw::from_json_string(json.to_owned())
}

fn queued_time() -> MilliSecondsSinceUnixEpoch {
    MilliSecondsSinceUnixEpoch(UInt::from(1_700_000_000_u32))
}

pub(super) fn room(room_id: OwnedRoomId) -> RoomRow {
    RoomRow {
        room_id,
        membership: MembershipState::Join,
        name: Some("Name".to_owned()),
        avatar: Some(mxc_uri!("mxc://server/avatar").to_owned()),
        encryption: RoomEncryption::Encrypted,
        is_direct: true,
        is_space: false,
        bump_stamp: Some(7),
        members_complete: true,
        joined_count: 4,
        invited_count: 1,
        notification_count: 3,
        highlight_count: 2,
        unread_messages: 5,
        marked_unread: true,
        read_up_to: Some(owned_event_id!("$read")),
        local_read_echo: Some(owned_event_id!("$echo")),
        unread_floor: Some(owned_event_id!("$floor")),
        notifies_after: Some(owned_event_id!("$silent")),
        own_member_known: true,
        invite_seen_at: Some(queued_time()),
        sync_generation: 9,
        successor: Some(owned_room_id!("!next:server")),
        predecessor: Some(owned_room_id!("!old:server")),
        preview: Some(vec![1, 2]),
        preview_status: PreviewStatus::Known,
        stale: Staleness::Summary,
    }
}

fn event(room_id: &RoomId, id: &str) -> Result<StoredEvent, Box<dyn std::error::Error>> {
    Ok(StoredEvent {
        room_id: room_id.to_owned(),
        event_id: ruma::EventId::parse(id)?,
        sender: owned_user_id!("@alice:server"),
        ts: MilliSecondsSinceUnixEpoch(UInt::from(1_700_000_000_u32)),
        event_type: TimelineEventType::RoomEncrypted,
        raw: raw(r#"{"type":"m.room.encrypted"}"#)?,
        decrypted: None,
        utd_session_id: None,
        encryption_info: None,
        relates_to: None,
        rel_type: None,
        thread_root: None,
        push_actions: None,
        redacted: false,
    })
}

#[tokio::test]
async fn a_room_reads_back_whole_and_a_bare_one_too() -> TestResult {
    let fixture = fixture().await?;
    let full = room(owned_room_id!("!full:server"));
    let bare = RoomRow {
        name: None,
        avatar: None,
        bump_stamp: None,
        read_up_to: None,
        local_read_echo: None,
        unread_floor: None,
        notifies_after: None,
        own_member_known: false,
        invite_seen_at: None,
        successor: None,
        predecessor: None,
        preview: None,
        preview_status: PreviewStatus::Unset,
        membership: MembershipState::from("org.example.custom"),
        ..room(owned_room_id!("!bare:server"))
    };
    let rows = [full.clone(), bare.clone()];
    fixture
        .store
        .write_replayable(move |tx| {
            for row in &rows {
                tx.put_room(row)?;
                tx.row_follows_writes(&row.room_id);
            }
            Ok(())
        })
        .await?;

    let (read_full, read_bare, all) = fixture
        .store
        .read(|tx| {
            Ok((
                tx.room(room_id!("!full:server"))?,
                tx.room(room_id!("!bare:server"))?,
                tx.rooms()?,
            ))
        })
        .await?;

    assert_eq!(read_full, Some(full));
    assert_eq!(read_bare, Some(bare));
    assert_eq!(all.len(), 2);
    Ok(())
}

#[tokio::test]
async fn only_rooms_waiting_for_a_backfill_are_listed_for_one() -> TestResult {
    let fixture = fixture().await?;
    fixture
        .store
        .write_replayable(|tx| {
            tx.put_room(&room(owned_room_id!("!known:server")))?;
            tx.put_room(&RoomRow {
                preview_status: PreviewStatus::NeedsBackfill,
                ..room(owned_room_id!("!waiting:server"))
            })
        })
        .await?;

    let waiting = fixture
        .store
        .read(|tx| tx.rooms_needing_preview_backfill())
        .await?;

    assert_eq!(waiting, [owned_room_id!("!waiting:server")]);
    Ok(())
}

#[tokio::test]
async fn sync_positions_are_kept_apart_and_can_be_forgotten() -> TestResult {
    let fixture = fixture().await?;
    fixture
        .store
        .write_replayable(|tx| {
            tx.set_sync_pos(SyncConnection::Rooms, "rooms-1")?;
            tx.set_sync_pos(SyncConnection::E2ee, "e2ee-1")?;
            tx.set_sync_pos(SyncConnection::Rooms, "rooms-2")?;
            tx.clear_sync_pos(SyncConnection::E2ee)
        })
        .await?;

    let (rooms, e2ee) = fixture
        .store
        .read(|tx| {
            Ok((
                tx.sync_pos(SyncConnection::Rooms)?,
                tx.sync_pos(SyncConnection::E2ee)?,
            ))
        })
        .await?;

    assert_eq!(rooms.as_deref(), Some("rooms-2"));
    assert_eq!(e2ee, None);
    Ok(())
}

#[tokio::test]
async fn meta_values_are_opaque_bytes() -> TestResult {
    let fixture = fixture().await?;
    fixture
        .store
        .write_replayable(|tx| tx.set_meta(MetaKey::ServerCapabilities, &[0, 255]))
        .await?;
    let value = fixture
        .store
        .read(|tx| tx.meta(MetaKey::ServerCapabilities))
        .await?;
    assert_eq!(value.as_deref(), Some(&[0, 255][..]));
    Ok(())
}

#[tokio::test]
async fn state_is_found_by_key_and_by_type_and_a_new_event_replaces_the_old() -> TestResult {
    let fixture = fixture().await?;
    let room_id = owned_room_id!("!room:server");
    let state = |key: &str, id, json: &str| -> Result<StateRow, serde_json::Error> {
        Ok(StateRow {
            room_id: room_id.clone(),
            event_type: StateEventType::RoomMember,
            state_key: key.to_owned(),
            event_id: id,
            raw: raw(json)?,
        })
    };
    let rows = [
        state("@a:server", owned_event_id!("$1"), r#"{"v":1}"#)?,
        state("@a:server", owned_event_id!("$2"), r#"{"v":2}"#)?,
        state("@b:server", owned_event_id!("$3"), r#"{"v":3}"#)?,
    ];
    let topic = StateRow {
        event_type: StateEventType::RoomTopic,
        state_key: String::new(),
        ..state("", owned_event_id!("$4"), r#"{"v":4}"#)?
    };
    fixture
        .store
        .write_replayable(move |tx| {
            for row in &rows {
                tx.put_state_event(row)?;
            }
            tx.put_state_event(&topic)
        })
        .await?;

    let (one, members, all) = fixture
        .store
        .read(|tx| {
            let room = room_id!("!room:server");
            Ok((
                tx.state_event(room, &StateEventType::RoomMember, "@a:server")?,
                tx.state_events_of_type(room, &StateEventType::RoomMember)?,
                tx.room_state(room)?,
            ))
        })
        .await?;

    let one = one.ok_or("no state event")?;
    assert_eq!(one.event_id, owned_event_id!("$2"));
    assert_eq!(one.raw.json().get(), r#"{"v":2}"#);
    assert_eq!(members.len(), 2);
    assert_eq!(all.len(), 3);
    Ok(())
}

#[tokio::test]
async fn stripped_state_goes_when_the_invite_is_settled() -> TestResult {
    let fixture = fixture().await?;
    let row = StrippedStateRow {
        room_id: owned_room_id!("!invite:server"),
        event_type: StateEventType::RoomName,
        state_key: String::new(),
        raw: raw(r#"{"type":"m.room.name"}"#)?,
    };
    fixture
        .store
        .write_replayable(move |tx| tx.put_stripped_state(&row))
        .await?;
    let before = fixture
        .store
        .read(|tx| tx.stripped_state(room_id!("!invite:server")))
        .await?;
    assert_eq!(before.len(), 1);

    fixture
        .store
        .write_replayable(|tx| tx.clear_stripped_state(room_id!("!invite:server")))
        .await?;

    let after = fixture
        .store
        .read(|tx| tx.stripped_state(room_id!("!invite:server")))
        .await?;
    assert!(after.is_empty());
    Ok(())
}

fn listed(summary: &[u8], stale: Staleness) -> ListedSummary<'_> {
    ListedSummary {
        summary: Some(summary),
        unread: 3,
        mentions: 1,
        stale,
    }
}

async fn listed_row(fixture: &Fixture, room_id: &RoomId) -> Result<Option<ListedRow>, StoreError> {
    let room_id = room_id.to_owned();
    fixture.store.read(move |tx| tx.listed_row(&room_id)).await
}

/// A room with its list row stored, as fresh.
async fn listed_room(fixture: &Fixture, room_id: &RoomId) -> TestResult {
    let stored = room(room_id.to_owned());
    fixture
        .store
        .write_replayable(move |tx| {
            tx.put_room(&stored)?;
            tx.row_worked_out(&stored.room_id);
            tx.set_listed_row(&stored.room_id, &listed(b"the row", Staleness::Fresh))
        })
        .await?;
    Ok(())
}

#[tokio::test]
async fn a_list_row_reads_back_with_its_room_and_among_all() -> TestResult {
    let fixture = fixture().await?;
    let room_id = room_id!("!room:server");
    let new = room(room_id.to_owned());
    fixture
        .store
        .write_replayable(move |tx| tx.put_room(&new))
        .await?;
    let unlisted = listed_row(&fixture, room_id).await?.ok_or("no room")?;
    assert_eq!(unlisted.summary, None);
    assert_eq!(unlisted.stale, Staleness::Row);

    listed_room(&fixture, room_id).await?;

    let expected = ListedRow {
        summary: Some(b"the row".to_vec()),
        unread: 3,
        mentions: 1,
        stale: Staleness::Fresh,
        preview_status: PreviewStatus::Known,
    };
    assert_eq!(listed_row(&fixture, room_id).await?, Some(expected.clone()));
    let (all, stored, stale) = fixture
        .store
        .read(move |tx| {
            Ok((
                tx.listed_rows()?,
                tx.room(room_id)?,
                tx.stale_rooms(Staleness::Summary)?,
            ))
        })
        .await?;
    assert_eq!(all, [(room_id.to_owned(), expected)]);
    assert_eq!(stored.map(|room| room.stale), Some(Staleness::Fresh));
    assert!(stale.is_empty());
    assert_eq!(listed_row(&fixture, room_id!("!none:server")).await?, None);
    Ok(())
}

/// A row is only as good as what it was encoded from.
#[tokio::test]
async fn a_write_to_what_a_list_row_is_encoded_from_leaves_it_stale() -> TestResult {
    let fixture = fixture().await?;
    let room_id = room_id!("!room:server");
    type Write = fn(&mut crate::ReplayableTx<'_>) -> Result<(), StoreError>;
    let writes: [(&str, Write); 5] = [
        ("the room", |tx| {
            tx.put_room(&room(owned_room_id!("!room:server")))
        }),
        ("a member", |tx| {
            tx.put_member(&MemberRow {
                room_id: owned_room_id!("!room:server"),
                user_id: owned_user_id!("@a:server"),
                membership: MembershipState::Join,
                display_name: None,
                avatar: None,
                power: 0,
            })
        }),
        ("an event", |tx| {
            let event = event(room_id!("!room:server"), "$new").map_err(|_| StoreError::Closed)?;
            tx.put_event(&event)
        }),
        ("the heroes", |tx| {
            tx.set_room_heroes(room_id!("!room:server"), &[])
        }),
        ("its account data", |tx| {
            let tags = raw(r#"{"type":"m.tag","content":{}}"#).map_err(|_| StoreError::Closed)?;
            let event_type = RoomAccountDataEventType::from("m.tag");
            tx.put_room_account_data(room_id!("!room:server"), &event_type, &tags)
        }),
    ];
    for (what, write) in writes {
        listed_room(&fixture, room_id).await?;
        fixture.store.write_replayable(write).await?;
        let row = listed_row(&fixture, room_id).await?.ok_or("no room")?;
        assert_eq!(row.stale, Staleness::Row, "{what}");
        assert_eq!(row.summary.as_deref(), Some(&b"the row"[..]), "{what}");

        // A summary stored anew says nothing of the row it was encoded from.
        fixture
            .store
            .write_replayable(move |tx| {
                write(tx)?;
                tx.set_listed_row(room_id, &listed(b"the row", Staleness::Fresh))
            })
            .await?;
        let row = listed_row(&fixture, room_id).await?.ok_or("no room")?;
        assert_eq!(row.stale, Staleness::Row, "{what}");

        // Worked out and stored anew in the same write, the row is as good
        // as that write.
        fixture
            .store
            .write_replayable(move |tx| {
                write(tx)?;
                assert!(tx.row_is_behind(room_id), "{what}");
                tx.row_worked_out(room_id);
                assert!(!tx.row_is_behind(room_id), "{what}");
                tx.set_listed_row(room_id, &listed(b"the row", Staleness::Fresh))
            })
            .await?;
        let row = listed_row(&fixture, room_id).await?.ok_or("no room")?;
        assert_eq!(row.stale, Staleness::Fresh, "{what}");
    }
    Ok(())
}

/// Who writes a row by hand answers for it, which holds for what that write
/// wrote and for nothing a row was left to wait for before.
#[tokio::test]
async fn answering_for_a_row_covers_the_writes_of_its_transaction_alone() -> TestResult {
    let fixture = fixture().await?;
    let room_id = room_id!("!room:server");
    listed_room(&fixture, room_id).await?;

    fixture
        .store
        .write_replayable(move |tx| {
            tx.put_room(&room(room_id.to_owned()))?;
            tx.row_follows_writes(room_id);
            tx.set_listed_row(room_id, &listed(b"by hand", Staleness::Fresh))
        })
        .await?;
    let row = listed_row(&fixture, room_id).await?.ok_or("no room")?;
    assert_eq!(row.stale, Staleness::Fresh);

    fixture
        .store
        .write_replayable(move |tx| {
            tx.put_room(&room(room_id.to_owned()))?;
            tx.row_follows_writes(room_id);
            tx.put_room(&room(room_id.to_owned()))?;
            tx.set_listed_row(room_id, &listed(b"by hand", Staleness::Fresh))
        })
        .await?;
    let row = listed_row(&fixture, room_id).await?.ok_or("no room")?;
    assert_eq!(row.stale, Staleness::Row);

    fixture
        .store
        .write_replayable(move |tx| {
            tx.put_room(&room(room_id.to_owned()))?;
            tx.row_follows_writes(room_id);
            tx.set_listed_row(room_id, &listed(b"by hand", Staleness::Fresh))
        })
        .await?;
    let row = listed_row(&fixture, room_id).await?.ok_or("no room")?;
    assert_eq!(row.stale, Staleness::Row);
    assert_eq!(row.summary.as_deref(), Some(&b"by hand"[..]));
    Ok(())
}

/// A row worked out whole no longer waits for that, whether or not its
/// summary gets stored in the same write.
#[tokio::test]
async fn a_row_worked_out_stops_waiting_even_without_a_summary() -> TestResult {
    let fixture = fixture().await?;
    let room_id = room_id!("!room:server");
    listed_room(&fixture, room_id).await?;
    fixture
        .store
        .write_replayable(|tx| tx.mark_rooms_stale(Staleness::Row))
        .await?;

    fixture
        .store
        .write_replayable(move |tx| {
            tx.row_worked_out(room_id);
            Ok(())
        })
        .await?;

    let row = listed_row(&fixture, room_id).await?.ok_or("no room")?;
    assert_eq!(row.stale, Staleness::Summary);
    Ok(())
}

/// A draft shows beside what the row holds and changes none of it.
#[tokio::test]
async fn a_write_beside_a_row_leaves_only_its_summary_stale() -> TestResult {
    let fixture = fixture().await?;
    let room_id = room_id!("!room:server");
    listed_room(&fixture, room_id).await?;

    fixture
        .store
        .write_durable(move |tx| {
            tx.put_draft(&crate::DraftRow {
                room_id: room_id.to_owned(),
                thread: None,
                kind: crate::DraftKind::Message,
                body: b"a draft".to_vec(),
            })?;
            assert!(!tx.row_is_behind(room_id));
            Ok(())
        })
        .await?;

    let row = listed_row(&fixture, room_id).await?.ok_or("no room")?;
    assert_eq!(row.stale, Staleness::Summary);
    Ok(())
}

#[tokio::test]
async fn a_write_never_makes_a_list_row_less_stale() -> TestResult {
    let fixture = fixture().await?;
    let room_id = room_id!("!room:server");
    listed_room(&fixture, room_id).await?;
    fixture
        .store
        .write_replayable(|tx| tx.mark_rooms_stale(Staleness::Row))
        .await?;

    fixture
        .store
        .write_replayable(move |tx| {
            tx.put_room(&room(room_id.to_owned()))?;
            tx.mark_room_stale(room_id, Staleness::Summary)?;
            tx.mark_rooms_stale(Staleness::Summary)
        })
        .await?;

    let row = listed_row(&fixture, room_id).await?.ok_or("no room")?;
    assert_eq!(row.stale, Staleness::Row);
    let stale = fixture
        .store
        .read(|tx| tx.stale_rooms(Staleness::Row))
        .await?;
    assert_eq!(stale, [room_id.to_owned()]);
    Ok(())
}

/// The stored row may hold the words of the event.
#[tokio::test]
async fn a_redaction_takes_the_stored_list_row_along() -> TestResult {
    let fixture = fixture().await?;
    let room_id = room_id!("!room:server");
    let said = event(room_id, "$said")?;
    fixture
        .store
        .write_replayable(move |tx| tx.put_event(&said))
        .await?;
    listed_room(&fixture, room_id).await?;

    let copy = StoredEvent {
        redacted: true,
        ..event(room_id, "$said")?
    };
    let redacted = fixture
        .store
        .write_replayable(move |tx| tx.redact_event(&copy))
        .await?;

    assert!(redacted);
    let row = listed_row(&fixture, room_id).await?.ok_or("no room")?;
    assert_eq!(row.summary, None);
    assert_eq!(row.stale, Staleness::Row);
    Ok(())
}

/// A part of a write that is taken back takes the row it stored back too, so
/// that what the rest of the write did to the room still shows as unlisted.
#[tokio::test]
async fn a_list_row_stored_in_a_part_that_fails_does_not_count() -> TestResult {
    let fixture = fixture().await?;
    let room_id = room_id!("!room:server");
    listed_room(&fixture, room_id).await?;

    fixture
        .store
        .write_replayable(move |tx| {
            tx.put_room(&room(room_id.to_owned()))?;
            let failed = tx.all_or_nothing(|tx| {
                tx.set_listed_row(room_id, &listed(b"half done", Staleness::Fresh))?;
                Err::<(), _>(StoreError::Closed)
            });
            assert!(failed.is_err());
            Ok(())
        })
        .await?;

    let row = listed_row(&fixture, room_id).await?.ok_or("no room")?;
    assert_eq!(row.summary.as_deref(), Some(&b"the row"[..]));
    assert_eq!(row.stale, Staleness::Row);
    Ok(())
}

#[tokio::test]
async fn member_powers_are_set_for_the_whole_room_at_once() -> TestResult {
    let fixture = fixture().await?;
    let member = |room: &str, user: &str| -> Result<MemberRow, Box<dyn std::error::Error>> {
        Ok(MemberRow {
            room_id: RoomId::parse(room)?,
            user_id: ruma::UserId::parse(user)?,
            membership: MembershipState::Join,
            display_name: Some("Name".to_owned()),
            avatar: None,
            power: 1,
        })
    };
    let members = [
        member("!room:server", "@admin:server")?,
        member("!room:server", "@creator:server")?,
        member("!room:server", "@muted:server")?,
        member("!room:server", "@someone:server")?,
        member("!other:server", "@admin:server")?,
    ];
    let stored = members.clone();
    fixture
        .store
        .write_replayable(move |tx| {
            for member in &stored {
                tx.put_member(member)?;
            }
            let named = format!(
                r#"{{"@admin:server":100,"@creator:server":{},"@muted:server":-1,"@gone:server":50}}"#,
                i64::MAX
            );
            tx.set_member_powers(room_id!("!room:server"), &named, 7)
        })
        .await?;

    let (room, other) = fixture
        .store
        .read(|tx| {
            Ok((
                tx.members(room_id!("!room:server"))?,
                tx.members(room_id!("!other:server"))?,
            ))
        })
        .await?;
    let powers: Vec<(String, i64)> = room
        .iter()
        .map(|member| (member.user_id.to_string(), member.power))
        .collect();
    assert_eq!(
        powers,
        [
            ("@admin:server".to_owned(), 100),
            ("@creator:server".to_owned(), i64::MAX),
            ("@muted:server".to_owned(), -1),
            ("@someone:server".to_owned(), 7),
        ]
    );
    assert!(room.iter().all(|member| member.display_name.is_some()));
    assert_eq!(other, [members[4].clone()]);
    Ok(())
}

#[tokio::test]
async fn members_read_back_per_room() -> TestResult {
    let fixture = fixture().await?;
    let member = MemberRow {
        room_id: owned_room_id!("!room:server"),
        user_id: owned_user_id!("@a:server"),
        membership: MembershipState::Invite,
        display_name: Some("A".to_owned()),
        avatar: Some(mxc_uri!("mxc://server/a").to_owned()),
        power: 50,
    };
    let stored = member.clone();
    fixture
        .store
        .write_replayable(move |tx| tx.put_member(&stored))
        .await?;

    let (one, all, elsewhere) = fixture
        .store
        .read(|tx| {
            Ok((
                tx.member(room_id!("!room:server"), user_id!("@a:server"))?,
                tx.members(room_id!("!room:server"))?,
                tx.members(room_id!("!other:server"))?,
            ))
        })
        .await?;

    assert_eq!(one.as_ref(), Some(&member));
    assert_eq!(all, [member]);
    assert!(elsewhere.is_empty());
    Ok(())
}

fn mate(
    room_id: &RoomId,
    user_id: &str,
    name: Option<&str>,
) -> Result<MemberRow, ruma::IdParseError> {
    Ok(MemberRow {
        room_id: room_id.to_owned(),
        user_id: ruma::UserId::parse(user_id)?,
        membership: MembershipState::Join,
        display_name: name.map(str::to_owned),
        avatar: None,
        power: 0,
    })
}

fn sent(
    room_id: &RoomId,
    id: &str,
    sender: &str,
    ts: u32,
) -> Result<StoredEvent, Box<dyn std::error::Error>> {
    Ok(StoredEvent {
        sender: ruma::UserId::parse(sender)?,
        ts: MilliSecondsSinceUnixEpoch(UInt::from(ts)),
        ..event(room_id, id)?
    })
}

#[tokio::test]
async fn room_mates_come_by_last_contact_then_direct_chats_then_name() -> TestResult {
    let fixture = fixture().await?;
    let group = room_id!("!group:server");
    let direct = room_id!("!direct:server");
    let quiet_direct = room_id!("!quiet:server");
    let left = room_id!("!left:server");
    let space = room_id!("!space:server");
    let rows = vec![
        RoomRow {
            is_direct: false,
            ..room(group.to_owned())
        },
        room(direct.to_owned()),
        room(quiet_direct.to_owned()),
        RoomRow {
            membership: MembershipState::Leave,
            is_direct: false,
            ..room(left.to_owned())
        },
        RoomRow {
            is_direct: false,
            is_space: true,
            ..room(space.to_owned())
        },
    ];
    let members = vec![
        mate(group, "@me:server", Some("Me"))?,
        mate(group, "@zoe:server", Some("Zoe"))?,
        mate(group, "@adam:server", None)?,
        mate(group, "@bea:server", Some("Bea"))?,
        mate(group, "@carol:server", Some("Carol in the group"))?,
        MemberRow {
            membership: MembershipState::Invite,
            ..mate(group, "@invited:server", None)?
        },
        MemberRow {
            membership: MembershipState::Leave,
            ..mate(group, "@gone:server", Some("Gone"))?
        },
        mate(direct, "@me:server", Some("Me"))?,
        mate(direct, "@carol:server", Some("Carol"))?,
        mate(quiet_direct, "@zoe:server", None)?,
        mate(quiet_direct, "@me:server", Some("Me"))?,
        mate(quiet_direct, "@yan:server", Some("Yan"))?,
        mate(left, "@stranger:server", Some("Stranger"))?,
        mate(space, "@spacer:server", Some("Spacer"))?,
    ];
    let events = vec![
        sent(group, "$1", "@zoe:server", 10)?,
        sent(group, "$2", "@me:server", 20)?,
        sent(group, "$3", "@bea:server", 25)?,
        sent(direct, "$7", "@unloaded:server", 12)?,
        sent(group, "$6", "@unloaded:server", 15)?,
        sent(direct, "$4", "@me:server", 30)?,
        sent(left, "$5", "@stranger:server", 40)?,
    ];
    fixture
        .store
        .write_replayable(move |tx| {
            for row in &rows {
                tx.put_room(row)?;
            }
            for member in &members {
                tx.put_member(member)?;
            }
            for event in &events {
                tx.put_event(event)?;
            }
            Ok(())
        })
        .await?;

    let (all, named, by_id, few) = fixture
        .store
        .read(|tx| {
            Ok((
                tx.room_mates("", 50)?,
                tx.room_mates("caro", 50)?,
                tx.room_mates("@ad", 50)?,
                tx.room_mates("", 2)?,
            ))
        })
        .await?;

    let ids = |mates: &[crate::RoomMate]| -> Vec<String> {
        mates.iter().map(|mate| mate.user_id.to_string()).collect()
    };
    // Carol and the user were in touch in the direct chat last, Bea spoke
    // before that and Zoe, though of a direct chat, earlier still; Yan of a
    // direct chat precedes Adam and Gone, who never spoke either. Who spoke
    // is offered even while lazy loading has not brought their membership.
    assert_eq!(
        ids(&all),
        [
            "@carol:server",
            "@me:server",
            "@bea:server",
            "@unloaded:server",
            "@zoe:server",
            "@yan:server",
            "@adam:server",
            "@gone:server"
        ]
    );
    assert_eq!(all[0].display_name.as_deref(), Some("Carol"));
    assert_eq!(all[4].display_name.as_deref(), Some("Zoe"));
    // Only the one without a membership is to be looked up, where they spoke
    // last.
    let unnamed: Vec<_> = all
        .iter()
        .map(|mate| mate.unnamed_in.as_ref().map(|room| room.as_str()))
        .collect();
    assert_eq!(
        unnamed,
        [
            None,
            None,
            None,
            Some(group.as_str()),
            None,
            None,
            None,
            None
        ]
    );
    assert_eq!(ids(&named), ["@carol:server"]);
    assert_eq!(ids(&by_id), ["@adam:server"]);
    assert_eq!(ids(&few), ["@carol:server", "@me:server"]);
    Ok(())
}

#[tokio::test]
async fn room_mates_last_in_touch_stay_first_after_old_history_is_backfilled() -> TestResult {
    let fixture = fixture().await?;
    let group = room_id!("!group:server");
    let rows = vec![RoomRow {
        is_direct: false,
        ..room(group.to_owned())
    }];
    let members = vec![
        mate(group, "@me:server", Some("Me"))?,
        mate(group, "@archivist:server", Some("Archivist"))?,
    ];
    // Today's message is stored first, then more history than is read.
    let mut events = vec![sent(group, "$today", "@unloaded:server", 1_000_000)?];
    for ts in 1..=MESSAGES_TELLING_OF_CONTACT + 1 {
        events.push(sent(group, &format!("$old{ts}"), "@archivist:server", ts)?);
    }
    fixture
        .store
        .write_replayable(move |tx| {
            for row in &rows {
                tx.put_room(row)?;
            }
            for member in &members {
                tx.put_member(member)?;
            }
            for event in &events {
                tx.put_event(event)?;
            }
            Ok(())
        })
        .await?;

    let mates = fixture.store.read(|tx| tx.room_mates("", 50)).await?;

    let firsts: Vec<_> = mates
        .iter()
        .map(|mate| (mate.user_id.as_str(), mate.unnamed_in.as_deref()))
        .collect();
    assert_eq!(
        firsts,
        [
            ("@unloaded:server", Some(group)),
            ("@archivist:server", None),
            ("@me:server", None),
        ]
    );
    Ok(())
}

#[tokio::test]
async fn room_mates_match_names_in_any_case_of_any_script() -> TestResult {
    let fixture = fixture().await?;
    let group = room_id!("!group:server");
    let rows = vec![room(group.to_owned())];
    let members = vec![
        mate(group, "@elodie:server", Some("Élodie"))?,
        mate(group, "@other:server", Some("Odile"))?,
    ];
    fixture
        .store
        .write_replayable(move |tx| {
            for row in &rows {
                tx.put_room(row)?;
            }
            for member in &members {
                tx.put_member(member)?;
            }
            Ok(())
        })
        .await?;

    for search in ["élodie", "Élodie", "ÉLOD"] {
        let found = fixture
            .store
            .read(move |tx| tx.room_mates(search, 1))
            .await?;
        let ids: Vec<_> = found.iter().map(|mate| mate.user_id.as_str()).collect();
        assert_eq!(ids, ["@elodie:server"], "{search}");
    }
    Ok(())
}

#[tokio::test]
async fn account_data_is_kept_globally_and_per_room() -> TestResult {
    let fixture = fixture().await?;
    let global = raw(r#"{"type":"m.direct","content":{}}"#)?;
    let per_room = raw(r#"{"type":"m.tag","content":{"tags":{}}}"#)?;
    fixture
        .store
        .write_replayable(move |tx| {
            tx.put_account_data(&GlobalAccountDataEventType::Direct, &global)?;
            tx.put_room_account_data(
                room_id!("!room:server"),
                &RoomAccountDataEventType::Tag,
                &per_room,
            )
        })
        .await?;

    let (global, per_room, elsewhere) = fixture
        .store
        .read(|tx| {
            Ok((
                tx.account_data(&GlobalAccountDataEventType::Direct)?,
                tx.room_account_data(room_id!("!room:server"), &RoomAccountDataEventType::Tag)?,
                tx.room_account_data(room_id!("!other:server"), &RoomAccountDataEventType::Tag)?,
            ))
        })
        .await?;

    assert!(
        global
            .ok_or("no global data")?
            .json()
            .get()
            .contains("m.direct")
    );
    assert!(
        per_room
            .ok_or("no room data")?
            .json()
            .get()
            .contains("m.tag")
    );
    assert!(elsewhere.is_none());
    Ok(())
}

#[tokio::test]
async fn receipts_of_each_thread_stay_apart() -> TestResult {
    let fixture = fixture().await?;
    let receipt = |thread, event_id, ts| ReceiptRow {
        room_id: owned_room_id!("!room:server"),
        thread,
        receipt_type: ReceiptType::Read,
        user_id: owned_user_id!("@a:server"),
        event_id,
        ts,
    };
    let unthreaded = receipt(
        ReceiptThread::Unthreaded,
        owned_event_id!("$1"),
        Some(MilliSecondsSinceUnixEpoch(UInt::from(5_u32))),
    );
    let main = receipt(ReceiptThread::Main, owned_event_id!("$2"), None);
    let thread = receipt(
        ReceiptThread::Thread(owned_event_id!("$root")),
        owned_event_id!("$2"),
        None,
    );
    let rows = [unthreaded.clone(), main.clone(), thread.clone()];
    fixture
        .store
        .write_replayable(move |tx| {
            for row in &rows {
                tx.put_receipt(row)?;
            }
            Ok(())
        })
        .await?;

    let (read_unthreaded, read_thread, all, on_event) = fixture
        .store
        .read(|tx| {
            let room = room_id!("!room:server");
            let user = user_id!("@a:server");
            Ok((
                tx.receipt(room, &ReceiptThread::Unthreaded, &ReceiptType::Read, user)?,
                tx.receipt(
                    room,
                    &ReceiptThread::Thread(owned_event_id!("$root")),
                    &ReceiptType::Read,
                    user,
                )?,
                tx.room_receipts(room)?,
                tx.receipts_on_event(room, event_id!("$2"))?,
            ))
        })
        .await?;

    assert_eq!(read_unthreaded, Some(unthreaded));
    assert_eq!(read_thread, Some(thread));
    assert_eq!(all.len(), 3);
    assert_eq!(on_event.len(), 2);
    Ok(())
}

#[tokio::test]
async fn a_copy_arriving_again_keeps_what_decryption_stored() -> TestResult {
    let fixture = fixture().await?;
    let room = room_id!("!room:server");
    let original = event(room, "$event")?;
    let decrypted = StoredEvent {
        decrypted: Some(raw(r#"{"type":"m.room.message"}"#)?),
        encryption_info: Some(vec![9]),
        ..original.clone()
    };

    let (first, second) = fixture
        .store
        .write_replayable(move |tx| {
            let first = tx.insert_event(&original)?;
            tx.put_event(&decrypted)?;
            Ok((first, tx.insert_event(&original)?))
        })
        .await?;

    assert!(first);
    assert!(!second);
    let stored = fixture
        .store
        .read(|tx| tx.event(room_id!("!room:server"), event_id!("$event")))
        .await?
        .ok_or("no event")?;
    assert!(stored.decrypted.is_some());
    assert_eq!(stored.encryption_info, Some(vec![9]));
    Ok(())
}

#[tokio::test]
async fn an_event_in_one_room_can_not_replace_the_same_id_in_another() -> TestResult {
    let fixture = fixture().await?;
    let mine = event(room_id!("!mine:server"), "$same")?;
    let hostile = StoredEvent {
        sender: owned_user_id!("@mallory:evil"),
        ..event(room_id!("!hostile:evil"), "$same")?
    };
    fixture
        .store
        .write_replayable(move |tx| {
            tx.put_event(&mine)?;
            tx.put_event(&hostile)
        })
        .await?;

    let stored = fixture
        .store
        .read(|tx| tx.event(room_id!("!mine:server"), event_id!("$same")))
        .await?
        .ok_or("the event went away")?;
    assert_eq!(stored.sender, owned_user_id!("@alice:server"));
    Ok(())
}

#[tokio::test]
async fn events_waiting_for_a_key_are_found_by_their_session() -> TestResult {
    let fixture = fixture().await?;
    let room = room_id!("!room:server");
    let waiting = StoredEvent {
        utd_session_id: Some("session".to_owned()),
        ..event(room, "$waiting")?
    };
    let other = StoredEvent {
        utd_session_id: Some("other".to_owned()),
        ..event(room, "$other")?
    };
    let elsewhere = StoredEvent {
        utd_session_id: Some("session".to_owned()),
        ..event(room_id!("!elsewhere:server"), "$elsewhere")?
    };
    let settled = StoredEvent {
        utd_session_id: None,
        ..waiting.clone()
    };
    fixture
        .store
        .write_replayable(move |tx| {
            tx.put_event(&waiting)?;
            tx.put_event(&other)?;
            tx.put_event(&elsewhere)
        })
        .await?;

    let found = fixture
        .store
        .read(|tx| tx.events_missing_session(room_id!("!room:server"), "session"))
        .await?;
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].event_id, event_id!("$waiting"));

    fixture
        .store
        .write_replayable(move |tx| tx.put_event(&settled))
        .await?;
    let found = fixture
        .store
        .read(|tx| tx.events_missing_session(room_id!("!room:server"), "session"))
        .await?;
    assert!(found.is_empty());
    Ok(())
}

#[tokio::test]
async fn relations_and_threads_are_found_from_their_target() -> TestResult {
    let fixture = fixture().await?;
    let room = room_id!("!room:server");
    let edit = StoredEvent {
        relates_to: Some(owned_event_id!("$target")),
        rel_type: Some(RelationType::Replacement),
        ..event(room, "$edit")?
    };
    let reaction = StoredEvent {
        relates_to: Some(owned_event_id!("$target")),
        rel_type: Some(RelationType::Annotation),
        ..event(room, "$reaction")?
    };
    let reply = StoredEvent {
        relates_to: Some(owned_event_id!("$root")),
        rel_type: Some(RelationType::Thread),
        thread_root: Some(owned_event_id!("$root")),
        ..event(room, "$reply")?
    };
    fixture
        .store
        .write_replayable(move |tx| {
            tx.put_event(&edit)?;
            tx.put_event(&reaction)?;
            tx.put_event(&reply)
        })
        .await?;

    let (edits, all, thread) = fixture
        .store
        .read(|tx| {
            let room = room_id!("!room:server");
            Ok((
                tx.related_events(room, event_id!("$target"), Some(&RelationType::Replacement))?,
                tx.related_events(room, event_id!("$target"), None)?,
                tx.thread_events(room, event_id!("$root"))?,
            ))
        })
        .await?;

    assert_eq!(edits.len(), 1);
    assert_eq!(edits[0].event_id, event_id!("$edit"));
    assert_eq!(edits[0].rel_type, Some(RelationType::Replacement));
    assert_eq!(all.len(), 2);
    assert_eq!(thread.len(), 1);
    Ok(())
}

#[tokio::test]
async fn lookups_of_many_events_say_what_the_lookups_of_each_say() -> TestResult {
    let fixture = fixture().await?;
    let room = room_id!("!room:server");
    let related = |id: &str, target: &str, rel_type: RelationType| {
        Ok::<_, Box<dyn std::error::Error>>(StoredEvent {
            relates_to: Some(target.try_into()?),
            rel_type: Some(rel_type),
            ..event(room, id)?
        })
    };
    let reply = StoredEvent {
        thread_root: Some(owned_event_id!("$root")),
        ..related("$reply", "$root", RelationType::Thread)?
    };
    let stored = [
        event(room, "$target")?,
        event(room, "$other")?,
        event(room_id!("!elsewhere:server"), "$target")?,
        related("$edit", "$target", RelationType::Replacement)?,
        related("$reaction", "$target", RelationType::Annotation)?,
        related("$another", "$other", RelationType::Annotation)?,
        related("$elsewhere", "$target", RelationType::Annotation).map(|event| StoredEvent {
            room_id: owned_room_id!("!elsewhere:server"),
            ..event
        })?,
        reply,
    ];
    fixture
        .store
        .write_replayable(move |tx| stored.iter().try_for_each(|event| tx.put_event(event)))
        .await?;
    let asked = vec![
        owned_event_id!("$other"),
        owned_event_id!("$missing"),
        owned_event_id!("$target"),
        owned_event_id!("$root"),
        owned_event_id!("$other"),
    ];
    let ids = |events: &[StoredEvent]| -> Vec<String> {
        let ids = events.iter().map(|event| event.event_id.to_string());
        ids.collect()
    };

    let (each, among, related_to_each, related_to_many, aggregated, roots) = fixture
        .store
        .read(move |tx| {
            let room = room_id!("!room:server");
            let mut each = Vec::new();
            let mut related_to_each = Vec::new();
            for id in &asked {
                each.extend(tx.event(room, id)?);
                related_to_each.extend(tx.related_events(room, id, None)?);
            }
            Ok((
                each,
                tx.events_among(room, &asked)?,
                related_to_each,
                tx.related_events_of_many(room, &asked)?,
                tx.aggregated_events_of_many(room, &asked)?,
                tx.thread_roots_among(room, &asked)?,
            ))
        })
        .await?;

    assert_eq!(ids(&among), ["$other", "$target", "$other"]);
    assert_eq!(ids(&among), ids(&each));
    assert!(among.iter().all(|event| event.room_id == room));
    assert_eq!(
        ids(&related_to_many),
        ["$another", "$reaction", "$edit", "$reply", "$another"]
    );
    assert_eq!(ids(&related_to_many), ids(&related_to_each));
    assert!(related_to_many.iter().all(|event| event.room_id == room));
    assert_eq!(
        ids(&aggregated),
        ["$another", "$reaction", "$edit", "$another"]
    );
    assert_eq!(roots.into_iter().collect::<Vec<_>>(), ["$root"]);
    Ok(())
}

/// A relation of a kind unknown here, or of none, is no reply in a thread.
#[tokio::test]
async fn only_replies_in_threads_are_left_out_of_what_is_part_of_its_target() -> TestResult {
    let fixture = fixture().await?;
    let room = room_id!("!room:server");
    let on_target = |id: &str, rel_type: Option<&str>| {
        Ok::<_, Box<dyn std::error::Error>>(StoredEvent {
            relates_to: Some(owned_event_id!("$target")),
            rel_type: rel_type.map(RelationType::from),
            ..event(room, id)?
        })
    };
    let stored = [
        on_target("$untyped", None)?,
        on_target("$reference", Some("m.reference"))?,
        on_target("$custom", Some("org.example.custom"))?,
        on_target("$reply", Some("m.thread"))?,
    ];
    fixture
        .store
        .write_replayable(move |tx| stored.iter().try_for_each(|event| tx.put_event(event)))
        .await?;

    let aggregated = fixture
        .store
        .read(move |tx| tx.aggregated_events_of_many(room, &[owned_event_id!("$target")]))
        .await?;

    let mut ids: Vec<&str> = aggregated.iter().map(|e| e.event_id.as_str()).collect();
    ids.sort_unstable();
    assert_eq!(ids, ["$custom", "$reference", "$untyped"]);
    Ok(())
}

#[tokio::test]
async fn only_events_without_their_key_are_read_as_lacking_one() -> TestResult {
    let fixture = fixture().await?;
    let room = room_id!("!room:server");
    let plain = StoredEvent {
        event_type: TimelineEventType::RoomMessage,
        raw: raw(r#"{"type":"m.room.message"}"#)?,
        ..event(room, "$plain")?
    };
    let decrypted = StoredEvent {
        decrypted: Some(raw(r#"{"type":"m.room.message"}"#)?),
        ..event(room, "$decrypted")?
    };
    let lacking = StoredEvent {
        raw: raw(r#"{"type":"m.room.encrypted","event_id":"$lacking"}"#)?,
        ..event(room, "$lacking")?
    };
    let elsewhere = event(room_id!("!elsewhere:server"), "$plain")?;
    let stored = [plain, decrypted, lacking, elsewhere];
    fixture
        .store
        .write_replayable(move |tx| stored.iter().try_for_each(|event| tx.put_event(event)))
        .await?;
    let readable = vec![owned_event_id!("$plain"), owned_event_id!("$decrypted")];
    let mut all = readable.clone();
    all.extend([owned_event_id!("$lacking"), owned_event_id!("$missing")]);

    let (of_readable, of_all) = fixture
        .store
        .read(move |tx| {
            Ok((
                tx.undecrypted_among(room, &readable)?,
                tx.undecrypted_among(room, &all)?,
            ))
        })
        .await?;

    assert!(of_readable.is_empty());
    let ids = of_all.iter().map(|raw| raw.get_field::<String>("event_id"));
    assert_eq!(
        ids.map(|id| id.ok().flatten()).collect::<Vec<_>>(),
        [Some("$lacking".to_owned())]
    );
    Ok(())
}

#[tokio::test]
async fn a_thread_known_by_its_count_alone_is_a_thread() -> TestResult {
    let fixture = fixture().await?;
    let count = crate::ThreadCountRow {
        room_id: owned_room_id!("!room:server"),
        thread_root: owned_event_id!("$counted"),
        replies: 3,
        until: None,
        redacted: None,
        listed: Vec::new(),
    };
    fixture
        .store
        .write_replayable(move |tx| tx.put_thread_count(&count))
        .await?;

    let roots = fixture
        .store
        .read(|tx| {
            let asked = [owned_event_id!("$plain"), owned_event_id!("$counted")];
            tx.thread_roots_among(room_id!("!room:server"), &asked)
        })
        .await?;

    assert_eq!(roots.into_iter().collect::<Vec<_>>(), ["$counted"]);
    Ok(())
}

#[tokio::test]
async fn a_chunk_chain_keeps_its_links_gaps_and_order() -> TestResult {
    let fixture = fixture().await?;
    let room_id = owned_room_id!("!room:server");
    let gap = ChunkRow {
        room_id: room_id.clone(),
        chunk_id: 1,
        prev: None,
        next: Some(2),
        gap_token: Some("token".to_owned()),
    };
    let items = ChunkRow {
        room_id,
        chunk_id: 2,
        prev: Some(1),
        next: None,
        gap_token: None,
    };
    let (stored_gap, stored_items) = (gap.clone(), items.clone());
    fixture
        .store
        .write_replayable(move |tx| {
            let room = room_id!("!room:server");
            tx.put_chunk(&stored_gap)?;
            tx.put_chunk(&stored_items)?;
            for (position, event) in [(1, event_id!("$b")), (0, event_id!("$a"))] {
                let at = ChunkEventPosition {
                    chunk_id: 2,
                    position,
                };
                tx.put_chunk_event(room, at, event)?;
            }
            Ok(())
        })
        .await?;

    let (one, last, all, events, position) = fixture
        .store
        .read(|tx| {
            let room = room_id!("!room:server");
            Ok((
                tx.chunk(room, 1)?,
                tx.last_chunk(room)?,
                tx.chunks(room)?,
                tx.chunk_events(room, 2)?,
                tx.event_position(room, event_id!("$b"))?,
            ))
        })
        .await?;

    assert_eq!(one, Some(gap));
    assert_eq!(last, Some(items));
    assert_eq!(all.len(), 2);
    assert_eq!(events, [owned_event_id!("$a"), owned_event_id!("$b")]);
    assert_eq!(
        position,
        Some(ChunkEventPosition {
            chunk_id: 2,
            position: 1
        })
    );
    Ok(())
}

#[tokio::test]
async fn removing_a_chunk_takes_its_events_along() -> TestResult {
    let fixture = fixture().await?;
    fixture
        .store
        .write_replayable(|tx| {
            let room = room_id!("!room:server");
            tx.put_chunk(&ChunkRow {
                room_id: room.to_owned(),
                chunk_id: 1,
                prev: None,
                next: None,
                gap_token: None,
            })?;
            for position in 0..2 {
                let at = ChunkEventPosition {
                    chunk_id: 1,
                    position,
                };
                tx.put_chunk_event(room, at, event_id!("$a"))?;
            }
            tx.remove_chunk_event(
                room,
                ChunkEventPosition {
                    chunk_id: 1,
                    position: 0,
                },
            )
        })
        .await?;
    let left = fixture
        .store
        .read(|tx| tx.chunk_events(room_id!("!room:server"), 1))
        .await?;
    assert_eq!(left.len(), 1);

    fixture
        .store
        .write_replayable(|tx| tx.remove_chunk(room_id!("!room:server"), 1))
        .await?;

    let (chunk, events) = fixture
        .store
        .read(|tx| {
            let room = room_id!("!room:server");
            Ok((tx.chunk(room, 1)?, tx.chunk_events(room, 1)?))
        })
        .await?;
    assert_eq!(chunk, None);
    assert!(events.is_empty());
    Ok(())
}

#[tokio::test]
async fn a_room_queue_keeps_its_order_and_the_transaction_id() -> TestResult {
    let fixture = fixture().await?;
    let seqs = fixture
        .store
        .write_durable(|tx| {
            let room = room_id!("!room:server");
            Ok([
                tx.enqueue_send("first".into(), room, SendKind::Message, b"1", queued_time())?,
                tx.enqueue_send(
                    "second".into(),
                    room,
                    SendKind::Reaction,
                    b"2",
                    queued_time(),
                )?,
                tx.enqueue_send(
                    "elsewhere".into(),
                    room_id!("!other:server"),
                    SendKind::Upload,
                    b"3",
                    queued_time(),
                )?,
            ])
        })
        .await?;
    assert_eq!(seqs, [1, 2, 1]);

    let (room_queue, all) = fixture
        .store
        .read(|tx| Ok((tx.room_sends(room_id!("!room:server"))?, tx.all_sends()?)))
        .await?;

    let ids: Vec<&str> = room_queue.iter().map(|send| send.txn_id.as_str()).collect();
    assert_eq!(ids, ["first", "second"]);
    assert_eq!(room_queue[1].kind, SendKind::Reaction);
    assert_eq!(room_queue[1].stage, SendStage::Queued);
    assert_eq!(all.len(), 3);
    Ok(())
}

#[tokio::test]
async fn a_failure_is_recorded_and_clears_on_the_next_stage() -> TestResult {
    let fixture = fixture().await?;
    let id: &TransactionId = "txn".into();
    fixture
        .store
        .write_durable(move |tx| {
            let room = room_id!("!room:server");
            tx.enqueue_send(id, room, SendKind::Message, b"body", queued_time())?;
            tx.set_send_stage(id, SendStage::Failed, Some(b"why"))
        })
        .await?;
    let failed = fixture.store.read(move |tx| tx.queued_send(id)).await?;
    assert_eq!(
        failed
            .as_ref()
            .map(|send| (send.stage, send.error.as_deref())),
        Some((SendStage::Failed, Some(&b"why"[..])))
    );

    fixture
        .store
        .write_durable(move |tx| tx.set_send_stage(id, SendStage::Sending, None))
        .await?;

    let resumed = fixture.store.read(move |tx| tx.queued_send(id)).await?;
    assert_eq!(
        resumed
            .as_ref()
            .map(|send| (send.stage, send.error.as_deref())),
        Some((SendStage::Sending, None))
    );
    Ok(())
}

#[tokio::test]
async fn a_row_stored_whole_keeps_its_place() -> TestResult {
    let fixture = fixture().await?;
    let row = SendRow {
        txn_id: "stored".into(),
        room_id: owned_room_id!("!room:server"),
        seq: 41,
        kind: SendKind::Edit,
        payload: vec![1],
        stage: SendStage::Prepared,
        error: None,
        queued_at: queued_time(),
    };
    let stored = row.clone();
    let next = fixture
        .store
        .write_durable(move |tx| {
            tx.put_send(&stored)?;
            tx.enqueue_send(
                "next".into(),
                room_id!("!room:server"),
                SendKind::Message,
                b"",
                queued_time(),
            )
        })
        .await?;
    assert_eq!(next, 42);
    let read = fixture
        .store
        .read(|tx| tx.queued_send("stored".into()))
        .await?;
    assert_eq!(read, Some(row));
    Ok(())
}

fn queued(txn_id: &str, seq: i64, payload: &[u8]) -> SendRow {
    SendRow {
        txn_id: txn_id.into(),
        room_id: owned_room_id!("!room:server"),
        seq,
        kind: SendKind::Message,
        payload: payload.to_vec(),
        stage: SendStage::Queued,
        error: None,
        queued_at: queued_time(),
    }
}

async fn queue_with_a_dependency(store: &Store) -> Result<Vec<SendRow>, StoreError> {
    let (first, second) = (queued("first", 1, b"a"), queued("second", 2, b"b"));
    store
        .write_durable(move |tx| {
            tx.put_send(&first)?;
            tx.put_send(&second)?;
            tx.add_send_dependency("first".into(), "second".into(), SendDependencyKind::Event)?;
            tx.room_sends(room_id!("!room:server"))
        })
        .await
}

async fn assert_queue_unchanged(store: &Store, queue: Vec<SendRow>) -> TestResult {
    let (now, dependents) = store
        .read(|tx| {
            Ok((
                tx.room_sends(room_id!("!room:server"))?,
                tx.send_dependents("first".into())?,
            ))
        })
        .await?;
    assert_eq!(now, queue);
    assert_eq!(
        dependents,
        [(
            OwnedTransactionId::from("second"),
            SendDependencyKind::Event
        )]
    );
    Ok(())
}

#[tokio::test]
async fn a_new_request_can_not_take_the_place_of_a_queued_one() -> TestResult {
    let fixture = fixture().await?;
    let queue = queue_with_a_dependency(&fixture.store).await?;

    let refused = fixture
        .store
        .write_durable(|tx| {
            tx.put_send(&queued("earlier write", 9, b"c"))?;
            tx.put_send(&queued("intruder", 1, b"d"))
        })
        .await;

    assert!(
        matches!(refused, Err(StoreError::Constraint(_))),
        "{refused:?}"
    );
    assert_queue_unchanged(&fixture.store, queue).await
}

#[tokio::test]
async fn a_request_can_not_move_onto_the_place_of_another() -> TestResult {
    let fixture = fixture().await?;
    let queue = queue_with_a_dependency(&fixture.store).await?;

    let refused = fixture
        .store
        .write_durable(|tx| tx.put_send(&queued("second", 1, b"b")))
        .await;

    assert!(
        matches!(refused, Err(StoreError::Constraint(_))),
        "{refused:?}"
    );
    assert_queue_unchanged(&fixture.store, queue).await
}

#[tokio::test]
async fn putting_a_request_again_updates_it_and_keeps_its_dependencies() -> TestResult {
    let fixture = fixture().await?;
    queue_with_a_dependency(&fixture.store).await?;

    let updated = queued("first", 5, b"new");
    let stored = updated.clone();
    fixture
        .store
        .write_durable(move |tx| tx.put_send(&stored))
        .await?;

    let (read, dependents) = fixture
        .store
        .read(|tx| {
            Ok((
                tx.queued_send("first".into())?,
                tx.send_dependents("first".into())?,
            ))
        })
        .await?;
    assert_eq!(read, Some(updated));
    assert_eq!(dependents.len(), 1);
    Ok(())
}

#[tokio::test]
async fn dependencies_read_from_both_ends_and_go_with_the_request() -> TestResult {
    let fixture = fixture().await?;
    let (upload, message, edit): (&TransactionId, &TransactionId, &TransactionId) =
        ("upload".into(), "message".into(), "edit".into());
    fixture
        .store
        .write_durable(move |tx| {
            let room = room_id!("!room:server");
            tx.enqueue_send(upload, room, SendKind::Upload, b"", queued_time())?;
            tx.enqueue_send(message, room, SendKind::Message, b"", queued_time())?;
            tx.enqueue_send(edit, room, SendKind::Edit, b"", queued_time())?;
            tx.add_send_dependency(upload, message, SendDependencyKind::Upload)?;
            tx.add_send_dependency(message, edit, SendDependencyKind::Event)
        })
        .await?;

    let (dependents, parents) = fixture
        .store
        .read(move |tx| Ok((tx.send_dependents(upload)?, tx.send_parents(edit)?)))
        .await?;
    assert_eq!(
        dependents,
        [(message.to_owned(), SendDependencyKind::Upload)]
    );
    assert_eq!(parents, [(message.to_owned(), SendDependencyKind::Event)]);

    fixture
        .store
        .write_durable(move |tx| tx.remove_send(message))
        .await?;

    let (dependents, parents) = fixture
        .store
        .read(move |tx| Ok((tx.send_dependents(upload)?, tx.send_parents(edit)?)))
        .await?;
    assert!(dependents.is_empty());
    assert!(parents.is_empty());
    Ok(())
}

#[tokio::test]
async fn link_previews_are_kept_by_url_and_forgotten_by_age() -> TestResult {
    let fixture = fixture().await?;
    let at = |millis: u32| MilliSecondsSinceUnixEpoch(UInt::from(millis));
    let row = move |url: &str, millis, open_graph: Option<&str>| LinkPreviewRow {
        url: url.to_owned(),
        fetched_at: at(millis),
        open_graph: open_graph.map(ToOwned::to_owned),
    };
    let rows = [
        row("https://old.example/", 10, Some(r#"{"og:title":"Old"}"#)),
        row("https://new.example/", 30, Some(r#"{"og:title":"New"}"#)),
        row("https://failed.example/", 30, None),
    ];
    fixture
        .store
        .write_replayable(move |tx| {
            for row in &rows {
                tx.put_link_preview(row)?;
            }
            tx.put_link_preview(&row("https://new.example/", 40, Some("{}")))?;
            tx.remove_link_previews_before(at(20))
        })
        .await?;

    let read = fixture
        .store
        .read(|tx| {
            Ok([
                tx.link_preview("https://old.example/")?,
                tx.link_preview("https://new.example/")?,
                tx.link_preview("https://failed.example/")?,
            ])
        })
        .await?;

    assert_eq!(
        read,
        [
            None,
            Some(row("https://new.example/", 40, Some("{}"))),
            Some(row("https://failed.example/", 30, None)),
        ]
    );
    Ok(())
}

#[tokio::test]
async fn drafts_have_a_slot_per_kind_and_thread() -> TestResult {
    let fixture = fixture().await?;
    let draft = |thread, kind, body: &[u8]| DraftRow {
        room_id: owned_room_id!("!room:server"),
        thread,
        kind,
        body: body.to_vec(),
    };
    let rows = [
        draft(None, DraftKind::Message, b"main"),
        draft(None, DraftKind::Edit, b"edit"),
        draft(
            Some(owned_event_id!("$root")),
            DraftKind::Message,
            b"thread",
        ),
    ];
    let written = rows.clone();
    fixture
        .store
        .write_durable(move |tx| {
            for row in &written {
                tx.put_draft(row)?;
            }
            Ok(())
        })
        .await?;

    let read = fixture
        .store
        .read(|tx| {
            let room = room_id!("!room:server");
            Ok([
                tx.draft(room, None, DraftKind::Message)?,
                tx.draft(room, None, DraftKind::Edit)?,
                tx.draft(room, Some(event_id!("$root")), DraftKind::Message)?,
                tx.draft(room, Some(event_id!("$root")), DraftKind::Edit)?,
            ])
        })
        .await?;
    assert_eq!(
        read,
        [
            Some(b"main".to_vec()),
            Some(b"edit".to_vec()),
            Some(b"thread".to_vec()),
            None
        ]
    );
    let mut all = fixture.store.read(|tx| tx.drafts()).await?;
    all.sort_by_key(|row| row.body.clone());
    let mut expected = rows.to_vec();
    expected.sort_by_key(|row| row.body.clone());
    assert_eq!(all, expected);

    fixture
        .store
        .write_durable(|tx| tx.remove_draft(room_id!("!room:server"), None, DraftKind::Message))
        .await?;
    let gone = fixture
        .store
        .read(|tx| tx.draft(room_id!("!room:server"), None, DraftKind::Message))
        .await?;
    assert_eq!(gone, None);
    Ok(())
}

#[tokio::test]
async fn removing_a_room_leaves_nothing_of_it_and_nothing_else_goes() -> TestResult {
    let fixture = fixture().await?;
    let gone = room_id!("!gone:server");
    let kept = room_id!("!kept:server");
    let rows = [(gone, event(gone, "$gone")?), (kept, event(kept, "$kept")?)];
    let state_raw = raw::<_>("{}")?;
    let stripped_raw = raw::<_>("{}")?;
    let room_data_raw = raw::<_>("{}")?;
    fixture
        .store
        .write_durable(move |tx| {
            for (room_id, event) in &rows {
                let room_id = *room_id;
                tx.put_room(&room(room_id.to_owned()))?;
                tx.put_event(event)?;
                tx.put_state_event(&StateRow {
                    room_id: room_id.to_owned(),
                    event_type: StateEventType::RoomName,
                    state_key: String::new(),
                    event_id: event.event_id.clone(),
                    raw: state_raw.clone(),
                })?;
                tx.put_stripped_state(&StrippedStateRow {
                    room_id: room_id.to_owned(),
                    event_type: StateEventType::RoomName,
                    state_key: String::new(),
                    raw: stripped_raw.clone(),
                })?;
                tx.put_member(&MemberRow {
                    room_id: room_id.to_owned(),
                    user_id: owned_user_id!("@a:server"),
                    membership: MembershipState::Join,
                    display_name: None,
                    avatar: None,
                    power: 0,
                })?;
                tx.put_room_account_data(room_id, &RoomAccountDataEventType::Tag, &room_data_raw)?;
                tx.put_receipt(&ReceiptRow {
                    room_id: room_id.to_owned(),
                    thread: ReceiptThread::Unthreaded,
                    receipt_type: ReceiptType::Read,
                    user_id: owned_user_id!("@a:server"),
                    event_id: event.event_id.clone(),
                    ts: None,
                })?;
                tx.put_chunk(&ChunkRow {
                    room_id: room_id.to_owned(),
                    chunk_id: 1,
                    prev: None,
                    next: None,
                    gap_token: None,
                })?;
                let at = ChunkEventPosition {
                    chunk_id: 1,
                    position: 0,
                };
                tx.put_chunk_event(room_id, at, &event.event_id)?;
                tx.put_draft(&DraftRow {
                    room_id: room_id.to_owned(),
                    thread: None,
                    kind: DraftKind::Message,
                    body: vec![1],
                })?;
                let parent = TransactionId::new();
                let child = TransactionId::new();
                tx.enqueue_send(&parent, room_id, SendKind::Message, b"", queued_time())?;
                tx.enqueue_send(&child, room_id, SendKind::Edit, b"", queued_time())?;
                tx.add_send_dependency(&parent, &child, SendDependencyKind::Event)?;
                tx.put_sticky_event(&sticky(room_id, "$sticky", 1_000))?;
                tx.replace_room_calls(
                    room_id,
                    &[super::call_log_tests::call(room_id, "$call", 1)],
                )?;
            }
            Ok(())
        })
        .await?;

    fixture
        .store
        .write_durable(move |tx| tx.remove_room(gone))
        .await?;
    fixture.store.close().await?;

    let connection = Connection::open(&fixture.path)?;
    let tables = [
        "rooms",
        "room_state",
        "stripped_state",
        "members",
        "room_account_data",
        "receipts",
        "events",
        "chunks",
        "chunk_events",
        "send_queue",
        "drafts",
        "sticky_events",
        "call_log",
    ];
    for table in tables {
        let rows_left = |room: &RoomId| -> rusqlite::Result<i64> {
            connection.query_row(
                &format!("SELECT COUNT(*) FROM {table} WHERE room_id = ?1"),
                [room.as_str()],
                |row| row.get(0),
            )
        };
        assert_eq!(rows_left(gone)?, 0, "{table}");
        assert!(rows_left(kept)? > 0, "{table}");
    }
    let dependencies: i64 =
        connection.query_row("SELECT COUNT(*) FROM send_dependencies", [], |row| {
            row.get(0)
        })?;
    assert_eq!(dependencies, 1);
    Ok(())
}

#[tokio::test]
async fn a_row_that_no_longer_parses_fails_alone_and_is_no_corruption() -> TestResult {
    let fixture = fixture().await?;
    let room_id = room_id!("!room:server");
    fixture
        .store
        .write_replayable(|tx| tx.put_room(&room(owned_room_id!("!room:server"))))
        .await?;
    let connection = Connection::open(&fixture.path)?;
    connection.execute("UPDATE rooms SET read_up_to = 'not an event id'", [])?;

    let read = fixture.store.read(move |tx| tx.room(room_id)).await;

    match read {
        Err(error @ StoreError::Decode(_)) => assert!(!error.is_corrupt()),
        other => panic!("{other:?}"),
    }
    Ok(())
}

#[tokio::test]
async fn a_stage_this_build_does_not_know_is_a_decode_failure() -> TestResult {
    let fixture = fixture().await?;
    fixture
        .store
        .write_durable(|tx| {
            tx.enqueue_send(
                "txn".into(),
                room_id!("!room:server"),
                SendKind::Message,
                b"",
                queued_time(),
            )
        })
        .await?;
    let connection = Connection::open(&fixture.path)?;
    connection.execute("UPDATE send_queue SET stage = 99", [])?;

    let read = fixture.store.read(|tx| tx.queued_send("txn".into())).await;

    assert!(matches!(read, Err(StoreError::Decode(_))), "{read:?}");
    Ok(())
}

#[tokio::test]
async fn a_thread_count_comes_back_as_written_and_leaves_with_its_room() -> TestResult {
    let fixture = fixture().await?;
    let room = owned_room_id!("!counted:localhost");
    let root = owned_event_id!("$root");
    let count = crate::ThreadCountRow {
        room_id: room.clone(),
        thread_root: root.clone(),
        replies: 5,
        until: None,
        redacted: None,
        listed: Vec::new(),
    };
    let bounded = crate::ThreadCountRow {
        until: Some(MilliSecondsSinceUnixEpoch(ruma::uint!(7))),
        redacted: Some(2),
        listed: vec![owned_event_id!("$b"), owned_event_id!("$a")],
        ..count.clone()
    };
    let written = count.clone();
    fixture
        .store
        .write_replayable(move |tx| tx.put_thread_count(&written))
        .await?;
    let (wanted, thread) = (room.clone(), root.clone());
    let stated = fixture
        .store
        .read(move |tx| tx.thread_count(&wanted, &thread));
    assert_eq!(stated.await?, Some(count));

    let replacing = bounded.clone();
    fixture
        .store
        .write_replayable(move |tx| tx.put_thread_count(&replacing))
        .await?;
    let (wanted, thread) = (room.clone(), root.clone());
    let stated = fixture
        .store
        .read(move |tx| tx.thread_count(&wanted, &thread));
    assert_eq!(stated.await?, Some(bounded));

    let gone = room.clone();
    fixture
        .store
        .write_durable(move |tx| tx.remove_room(&gone))
        .await?;
    let stated = fixture.store.read(move |tx| tx.thread_count(&room, &root));
    assert_eq!(stated.await?, None);
    Ok(())
}

#[tokio::test]
async fn pending_read_progress_comes_back_as_written_and_leaves_with_its_room() -> TestResult {
    let fixture = fixture().await?;
    let mine = owned_room_id!("!a:localhost");
    let other = owned_room_id!("!b:localhost");
    let whole = PendingReadProgressRow {
        room_id: mine.clone(),
        fully_read: Some(owned_event_id!("$marker")),
        read: Some(owned_event_id!("$receipt")),
        settles_at: Some(owned_event_id!("$newest")),
    };
    let settling = PendingReadProgressRow {
        room_id: other.clone(),
        fully_read: None,
        read: None,
        settles_at: Some(owned_event_id!("$newest")),
    };

    let (row, kept, rest) = (room(mine.clone()), whole.clone(), settling.clone());
    fixture
        .store
        .write_replayable(move |tx| {
            tx.put_room(&row)?;
            tx.put_pending_read_progress(&kept)?;
            tx.put_pending_read_progress(&rest)
        })
        .await?;

    let wanted = mine.clone();
    let found = fixture
        .store
        .read(move |tx| tx.pending_read_progress(&wanted))
        .await?;
    assert_eq!(found, Some(whole.clone()));
    let all = fixture
        .store
        .read(|tx| tx.all_pending_read_progress())
        .await?;
    assert_eq!(all, vec![whole, settling.clone()]);

    fixture
        .store
        .write_durable(move |tx| tx.remove_room(&mine))
        .await?;
    let all = fixture
        .store
        .read(|tx| tx.all_pending_read_progress())
        .await?;
    assert_eq!(all, vec![settling]);

    fixture
        .store
        .write_replayable(move |tx| tx.remove_pending_read_progress(&other))
        .await?;
    let all = fixture
        .store
        .read(|tx| tx.all_pending_read_progress())
        .await?;
    assert_eq!(all, vec![]);
    Ok(())
}

#[tokio::test]
async fn a_pending_read_comes_back_as_written_and_leaves_with_its_room() -> TestResult {
    let fixture = fixture().await?;
    let mine = owned_room_id!("!a:localhost");
    let other = owned_room_id!("!b:localhost");
    let read = PendingReadRow {
        room_id: mine.clone(),
        event_id: Some(owned_event_id!("$read")),
        receipt_type: "m.read.private".to_owned(),
        clears_mark: true,
        echo_before: Some(owned_event_id!("$before")),
        sets_fully_read: false,
    };
    let only_the_mark = PendingReadRow {
        room_id: other.clone(),
        event_id: None,
        receipt_type: "m.read".to_owned(),
        clears_mark: true,
        echo_before: None,
        sets_fully_read: false,
    };

    let (row, kept, mark) = (room(mine.clone()), read.clone(), only_the_mark.clone());
    fixture
        .store
        .write_replayable(move |tx| {
            tx.put_room(&row)?;
            tx.put_pending_read(&kept)?;
            tx.put_pending_read(&mark)
        })
        .await?;

    let wanted = mine.clone();
    let found = fixture
        .store
        .read(move |tx| tx.pending_read(&wanted))
        .await?;
    assert_eq!(found, Some(read.clone()));
    let all = fixture.store.read(|tx| tx.pending_reads()).await?;
    assert_eq!(all, vec![read, only_the_mark.clone()]);

    fixture
        .store
        .write_durable(move |tx| tx.remove_room(&mine))
        .await?;
    let all = fixture.store.read(|tx| tx.pending_reads()).await?;
    assert_eq!(all, vec![only_the_mark]);

    fixture
        .store
        .write_replayable(move |tx| tx.remove_pending_read(&other))
        .await?;
    let all = fixture.store.read(|tx| tx.pending_reads()).await?;
    assert_eq!(all, vec![]);
    Ok(())
}

#[test]
fn stored_enums_keep_their_numbers() {
    assert_eq!(
        [
            SendKind::Message as i64,
            SendKind::Edit as i64,
            SendKind::Reaction as i64,
            SendKind::Redaction as i64,
            SendKind::PollResponse as i64,
            SendKind::Upload as i64,
        ],
        [0, 1, 2, 3, 4, 5]
    );
    assert_eq!(
        [
            SendStage::Queued as i64,
            SendStage::Uploading as i64,
            SendStage::Prepared as i64,
            SendStage::Sending as i64,
            SendStage::Sent as i64,
            SendStage::Failed as i64,
        ],
        [0, 1, 2, 3, 4, 5]
    );
    assert_eq!(
        [
            SendDependencyKind::Event as i64,
            SendDependencyKind::Upload as i64
        ],
        [0, 1]
    );
    assert_eq!([DraftKind::Message as i64, DraftKind::Edit as i64], [0, 1]);
    assert_eq!(
        [
            PreviewStatus::Unset as i64,
            PreviewStatus::Known as i64,
            PreviewStatus::NeedsBackfill as i64,
        ],
        [0, 1, 2]
    );
    assert_eq!(
        [
            RoomEncryption::NotEncrypted as i64,
            RoomEncryption::Encrypted as i64,
            RoomEncryption::Unknown as i64,
        ],
        [0, 1, 2]
    );
}

#[tokio::test]
async fn the_hot_lookups_use_their_index() -> TestResult {
    let fixture = fixture().await?;
    let connection = Connection::open(&fixture.path)?;
    for (query, index) in [
        (events_missing_session_sql(), "events_utd"),
        (call_events_sql(), "events_calls"),
        (rooms_with_call_events_sql(), "events_calls"),
        (related_events_sql(), "events_rel"),
        (thread_events_sql(), "events_thread"),
        (messages_newest_first_sql(), "events_messages_by_time"),
        (MESSAGES_SENT_LAST_SQL.to_owned(), "events_contact_by_time"),
        (EVENT_POSITION_SQL.to_owned(), "chunk_events_event"),
        (last_chunk_sql(), "chunks_tail"),
        (gap_with_token_sql(), "chunks_gap"),
        (
            ROOMS_NEEDING_BACKFILL_SQL.to_owned(),
            "rooms_preview_backfill",
        ),
        (ROOMS_UPGRADED_TO_SQL.to_owned(), "rooms_successor"),
        (ROOMS_UPGRADED_FROM_SQL.to_owned(), "rooms_predecessor"),
    ] {
        let mut statement = connection.prepare(&format!("EXPLAIN QUERY PLAN {query}"))?;
        let unbound = vec![Value::Null; statement.parameter_count()];
        let plan: String = statement.query_row(params_from_iter(unbound), |row| row.get(3))?;
        assert!(plan.contains(index), "{query}: {plan}");
    }
    Ok(())
}

/// A lookup of many walks the IDs it was given and finds what belongs to
/// each by an index, so it reads no more of a room than the lookups of each.
#[tokio::test]
async fn the_lookups_of_many_use_an_index_for_each_one_looked_up() -> TestResult {
    let fixture = fixture().await?;
    let connection = Connection::open(&fixture.path)?;
    for (query, indexes) in [
        (events_among_sql(), vec!["sqlite_autoindex_events_1"]),
        (
            UNDECRYPTED_AMONG_SQL.to_owned(),
            vec!["sqlite_autoindex_events_1"],
        ),
        (related_events_of_many_sql(), vec!["events_rel"]),
        (aggregated_events_of_many_sql(), vec!["events_rel"]),
        (
            THREAD_ROOTS_AMONG_SQL.to_owned(),
            vec!["events_thread", "thread_counts USING PRIMARY KEY"],
        ),
    ] {
        let mut statement = connection.prepare(&format!("EXPLAIN QUERY PLAN {query}"))?;
        let unbound = vec![Value::Null; statement.parameter_count()];
        let steps = statement.query_map(params_from_iter(unbound), |row| row.get(3))?;
        let steps = steps.collect::<Result<Vec<String>, _>>()?;
        for index in indexes {
            let uses_index = |step: &String| step.starts_with("SEARCH") && step.contains(index);
            assert!(steps.iter().any(uses_index), "{query}: {steps:?}");
        }
        let mut scans = steps.iter().filter(|step| step.starts_with("SCAN"));
        assert!(
            scans.all(|scan| scan.starts_with("SCAN wanted")),
            "{query}: {steps:?}"
        );
    }
    Ok(())
}

fn message_at(
    room_id: &RoomId,
    id: &str,
    ts: u32,
) -> Result<StoredEvent, Box<dyn std::error::Error>> {
    Ok(StoredEvent {
        ts: MilliSecondsSinceUnixEpoch(UInt::from(ts)),
        event_type: TimelineEventType::RoomMessage,
        raw: raw(r#"{"type":"m.room.message"}"#)?,
        ..event(room_id, id)?
    })
}

#[tokio::test]
async fn the_messages_of_all_rooms_come_newest_first_a_page_at_a_time() -> TestResult {
    let fixture = fixture().await?;
    let (here, there) = (room_id!("!here:server"), room_id!("!there:server"));
    let stored = [
        message_at(here, "$oldest", 10)?,
        message_at(there, "$b", 20)?,
        message_at(here, "$a", 20)?,
        message_at(there, "$newest", 30)?,
        StoredEvent {
            ts: MilliSecondsSinceUnixEpoch(UInt::from(25_u32)),
            ..event(here, "$encrypted")?
        },
    ];
    fixture
        .store
        .write_replayable(move |tx| stored.iter().try_for_each(|event| tx.put_event(event)))
        .await?;

    let ids = |events: &[StoredEvent]| -> Vec<String> {
        events
            .iter()
            .map(|event| event.event_id.to_string())
            .collect()
    };
    let first = fixture
        .store
        .read(|tx| tx.messages_newest_first(None, 2))
        .await?;
    assert_eq!(ids(&first), ["$newest", "$b"]);
    let last = first.last().ok_or("the page is empty")?.clone();
    let rest = fixture
        .store
        .read(move |tx| tx.messages_newest_first(Some((last.ts, &last.event_id)), 5))
        .await?;
    assert_eq!(ids(&rest), ["$a", "$oldest"]);
    assert_eq!(rest[0].room_id, here);
    Ok(())
}

fn redacted_copy(room_id: &RoomId, id: &str) -> Result<StoredEvent, Box<dyn std::error::Error>> {
    Ok(StoredEvent {
        raw: raw(r#"{"type":"m.room.encrypted","unsigned":{"redacted_because":{}}}"#)?,
        redacted: true,
        ..event(room_id, id)?
    })
}

#[tokio::test]
async fn a_redacted_copy_takes_the_plaintext_and_keeps_the_relation() -> TestResult {
    let fixture = fixture().await?;
    let room = room_id!("!room:server");
    let stored = StoredEvent {
        decrypted: Some(raw(
            r#"{"type":"m.room.message","content":{"body":"secret"}}"#,
        )?),
        utd_session_id: Some("session".to_owned()),
        encryption_info: Some(vec![1]),
        push_actions: Some(vec![2]),
        relates_to: Some(owned_event_id!("$root")),
        rel_type: Some(ruma::events::relation::RelationType::Thread),
        thread_root: Some(owned_event_id!("$root")),
        ..event(room, "$event")?
    };
    let copy = StoredEvent {
        push_actions: Some(vec![3]),
        ..redacted_copy(room, "$event")?
    };
    let (first, second) = fixture
        .store
        .write_replayable(move |tx| {
            tx.put_event(&stored)?;
            Ok((tx.redact_event(&copy)?, tx.redact_event(&copy)?))
        })
        .await?;
    assert!(first);
    assert!(!second, "a redaction happens once");
    let event = fixture
        .store
        .read(|tx| tx.event(room_id!("!room:server"), event_id!("$event")))
        .await?
        .ok_or("the event stays")?;
    assert!(event.redacted);
    assert!(event.raw.json().get().contains("redacted_because"));
    assert!(event.decrypted.is_none());
    assert!(event.utd_session_id.is_none());
    assert!(event.encryption_info.is_none());
    assert_eq!(event.push_actions, Some(vec![3]));
    assert_eq!(event.thread_root, Some(owned_event_id!("$root")));
    assert_eq!(event.relates_to, Some(owned_event_id!("$root")));
    Ok(())
}

#[tokio::test]
async fn nothing_brings_a_redacted_event_back() -> TestResult {
    let fixture = fixture().await?;
    let room = room_id!("!room:server");
    let copy = redacted_copy(room, "$event")?;
    let late_decryption = StoredEvent {
        decrypted: Some(raw(
            r#"{"type":"m.room.message","content":{"body":"secret"}}"#,
        )?),
        ..event(room, "$event")?
    };
    fixture
        .store
        .write_replayable(move |tx| {
            tx.insert_event(&copy)?;
            tx.put_event(&late_decryption)?;
            tx.insert_event(&late_decryption)?;
            Ok(())
        })
        .await?;
    let event = fixture
        .store
        .read(|tx| tx.event(room_id!("!room:server"), event_id!("$event")))
        .await?
        .ok_or("the event stays")?;
    assert!(event.redacted);
    assert!(event.decrypted.is_none());
    Ok(())
}

#[tokio::test]
async fn a_state_event_can_go_and_heroes_stay_in_order() -> TestResult {
    let fixture = fixture().await?;
    let room = room_id!("!room:server");
    let hero = |user: &str| -> Result<HeroRow, ruma::IdParseError> {
        Ok(HeroRow {
            user_id: ruma::UserId::parse(user)?,
            name: None,
            avatar: None,
        })
    };
    let (zoe, adam) = (hero("@zoe:server")?, hero("@adam:server")?);
    let heroes = [zoe.clone(), adam.clone()];
    let state = StateRow {
        room_id: room.to_owned(),
        event_type: StateEventType::RoomTopic,
        state_key: String::new(),
        event_id: owned_event_id!("$topic"),
        raw: raw("{}")?,
    };
    let (shown, topic) = fixture
        .store
        .write_replayable(move |tx| {
            tx.set_room_heroes(room_id!("!room:server"), &heroes[..1])?;
            tx.set_room_heroes(room_id!("!room:server"), &heroes)?;
            tx.put_state_event(&state)?;
            tx.remove_state_event(room_id!("!room:server"), &StateEventType::RoomTopic, "")?;
            let room = room_id!("!room:server");
            Ok((
                tx.room_heroes(room)?,
                tx.state_event(room, &StateEventType::RoomTopic, "")?,
            ))
        })
        .await?;
    assert_eq!(shown, [zoe, adam]);
    assert!(topic.is_none());
    fixture
        .store
        .write_durable(|tx| tx.remove_room(room_id!("!room:server")))
        .await?;
    let left = fixture
        .store
        .read(|tx| tx.room_heroes(room_id!("!room:server")))
        .await?;
    assert!(left.is_empty(), "heroes go with the room");
    Ok(())
}

#[tokio::test]
async fn rooms_are_found_by_what_they_upgrade_to() -> TestResult {
    let fixture = fixture().await?;
    let first = room(owned_room_id!("!first:server"));
    fixture
        .store
        .write_replayable(move |tx| tx.put_room(&first))
        .await?;
    let (to, from, neither) = fixture
        .store
        .read(|tx| {
            Ok((
                tx.rooms_upgraded_to(room_id!("!next:server"))?,
                tx.rooms_upgraded_from(room_id!("!old:server"))?,
                tx.rooms_upgraded_to(room_id!("!old:server"))?,
            ))
        })
        .await?;
    assert_eq!(to, [owned_room_id!("!first:server")]);
    assert_eq!(from, [owned_room_id!("!first:server")]);
    assert!(neither.is_empty());
    Ok(())
}

#[tokio::test]
async fn a_chunk_reads_back_newest_first_page_by_page() -> TestResult {
    let fixture = fixture().await?;
    let room = room_id!("!room:server");
    let events = [event(room, "$a")?, event(room, "$b")?, event(room, "$c")?];
    fixture
        .store
        .write_replayable(move |tx| {
            for (position, event) in (0..).zip(&events) {
                tx.put_event(event)?;
                let at = ChunkEventPosition {
                    chunk_id: 1,
                    position: position * 2,
                };
                tx.put_chunk_event(&event.room_id, at, &event.event_id)?;
            }
            Ok(())
        })
        .await?;
    let (first, rest, fill) = fixture
        .store
        .read(|tx| {
            let room = room_id!("!room:server");
            Ok((
                tx.chunk_events_newest_first(room, 1, None, 2)?,
                tx.chunk_events_newest_first(room, 1, Some(2), 2)?,
                tx.chunk_fill(room, 1)?,
            ))
        })
        .await?;
    let ids = |page: &[(i64, StoredEvent)]| -> Vec<(i64, String)> {
        page.iter()
            .map(|(at, event)| (*at, event.event_id.to_string()))
            .collect()
    };
    assert_eq!(ids(&first), [(4, "$c".to_owned()), (2, "$b".to_owned())]);
    assert_eq!(ids(&rest), [(0, "$a".to_owned())]);
    assert_eq!(fill, (3, 5));
    Ok(())
}

#[tokio::test]
async fn the_oldest_message_on_its_way_comes_from_the_queue() -> TestResult {
    let fixture = fixture().await?;
    let room = room_id!("!room:server");
    let at = |millis: u32| MilliSecondsSinceUnixEpoch(UInt::from(millis));
    fixture
        .store
        .write_durable(move |tx| {
            tx.enqueue_send("reaction".into(), room, SendKind::Reaction, b"", at(1))?;
            tx.enqueue_send("failed".into(), room, SendKind::Message, b"", at(2))?;
            tx.enqueue_send("sent".into(), room, SendKind::Message, b"", at(3))?;
            tx.enqueue_send("waiting".into(), room, SendKind::Message, b"", at(4))?;
            tx.enqueue_send("later".into(), room, SendKind::Message, b"", at(5))?;
            tx.set_send_stage("failed".into(), SendStage::Failed, Some(b"no"))?;
            tx.set_send_stage("sent".into(), SendStage::Sent, None)
        })
        .await?;
    let oldest = fixture
        .store
        .read(|tx| tx.oldest_unsent_message(room_id!("!room:server")))
        .await?;
    assert_eq!(oldest, Some(at(4)));
    Ok(())
}

fn at(ms: u32) -> MilliSecondsSinceUnixEpoch {
    MilliSecondsSinceUnixEpoch(UInt::from(ms))
}

fn sticky(room_id: &RoomId, event_id: &str, expires_at: u32) -> StickyEventRow {
    let event_id = match ruma::EventId::parse(event_id) {
        Ok(event_id) => event_id,
        Err(error) => panic!("{error}"),
    };
    StickyEventRow {
        room_id: room_id.to_owned(),
        event_id,
        sender: owned_user_id!("@a:server"),
        event_type: "m.room.encrypted".to_owned(),
        sticky_key: None,
        origin_server_ts: at(1),
        duration_ms: 3_600_000,
        expires_at: at(expires_at),
        raw: match raw(r#"{"type":"m.room.encrypted"}"#) {
            Ok(raw) => raw,
            Err(error) => panic!("{error}"),
        },
        clear: None,
    }
}

#[tokio::test]
async fn sticky_events_read_back_while_they_are_sticky() -> TestResult {
    let fixture = fixture().await?;
    let room_id = room_id!("!room:server");
    let short = sticky(room_id, "$short", 2_000);
    let long = sticky(room_id, "$long", 5_000);
    let elsewhere = sticky(room_id!("!other:server"), "$elsewhere", 5_000);
    let rows = [short.clone(), long.clone(), elsewhere];
    fixture
        .store
        .write_replayable(move |tx| {
            for row in &rows {
                tx.put_sticky_event(row)?;
            }
            Ok(())
        })
        .await?;

    let (before, after) = fixture
        .store
        .read(move |tx| {
            Ok((
                tx.sticky_events(room_id, at(1_999))?,
                tx.sticky_events(room_id, at(2_000))?,
            ))
        })
        .await?;

    let ids =
        |rows: Vec<StickyEventRow>| rows.into_iter().map(|row| row.event_id).collect::<Vec<_>>();
    assert_eq!(ids(before), vec![long.event_id.clone(), short.event_id]);
    assert_eq!(ids(after), vec![long.event_id]);
    Ok(())
}

#[tokio::test]
async fn a_sticky_event_keeps_its_decryption_when_it_comes_again() -> TestResult {
    let fixture = fixture().await?;
    let room_id = room_id!("!room:server");
    let first = sticky(room_id, "$event", 5_000);
    let again = StickyEventRow {
        expires_at: at(9_000),
        ..first.clone()
    };
    let clear = raw(r#"{"type":"m.rtc.member"}"#)?;
    let stored_clear = clear.clone();
    let news = fixture
        .store
        .write_replayable(move |tx| {
            let new = tx.put_sticky_event(&first)?;
            tx.put_clear_sticky_event(
                room_id,
                event_id!("$event"),
                "m.rtc.member",
                Some("device"),
                &stored_clear,
            )?;
            let new_again = tx.put_sticky_event(&again)?;
            Ok((new, new_again))
        })
        .await?;
    assert_eq!(news, (true, false));

    let rows = fixture
        .store
        .read(move |tx| tx.sticky_events(room_id, at(1)))
        .await?;

    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].event_type, "m.rtc.member");
    assert_eq!(rows[0].sticky_key.as_deref(), Some("device"));
    assert_eq!(rows[0].expires_at, at(5_000));
    assert_eq!(
        rows[0].clear.as_ref().map(|clear| clear.json().get()),
        Some(clear.json().get())
    );
    Ok(())
}

#[tokio::test]
async fn redacted_and_expired_sticky_events_go() -> TestResult {
    let fixture = fixture().await?;
    let room_id = room_id!("!room:server");
    let rows = [
        sticky(room_id, "$redacted", 9_000),
        sticky(room_id, "$expired", 2_000),
        sticky(room_id, "$kept", 9_000),
    ];
    let removed = fixture
        .store
        .write_replayable(move |tx| {
            for row in &rows {
                tx.put_sticky_event(row)?;
            }
            let removed = tx.remove_sticky_event(room_id, event_id!("$redacted"))?;
            let again = tx.remove_sticky_event(room_id, event_id!("$redacted"))?;
            tx.remove_expired_sticky_events(at(2_000))?;
            Ok((removed, again))
        })
        .await?;

    let left = fixture
        .store
        .read(move |tx| tx.sticky_events(room_id, at(0)))
        .await?;

    assert_eq!(removed, (true, false));
    let ids: Vec<_> = left.into_iter().map(|row| row.event_id).collect();
    assert_eq!(ids, vec![owned_event_id!("$kept")]);
    Ok(())
}

#[tokio::test]
async fn only_sticky_events_still_encrypted_wait_for_decryption() -> TestResult {
    let fixture = fixture().await?;
    let decrypted = sticky(room_id!("!a:server"), "$decrypted", 5_000);
    let expired = sticky(room_id!("!a:server"), "$expired", 1_000);
    let plain = StickyEventRow {
        event_type: "m.rtc.member".to_owned(),
        ..sticky(room_id!("!a:server"), "$plain", 5_000)
    };
    let waiting = sticky(room_id!("!b:server"), "$waiting", 5_000);
    let clear = raw(r#"{"type":"m.rtc.member"}"#)?;
    fixture
        .store
        .write_replayable(move |tx| {
            for row in [&decrypted, &expired, &plain, &waiting] {
                tx.put_sticky_event(row)?;
            }
            tx.put_clear_sticky_event(
                room_id!("!a:server"),
                event_id!("$decrypted"),
                "m.rtc.member",
                None,
                &clear,
            )
        })
        .await?;

    let undecrypted = fixture
        .store
        .read(|tx| tx.undecrypted_sticky_events(at(2_000)))
        .await?;

    let ids: Vec<_> = undecrypted.into_iter().map(|row| row.event_id).collect();
    assert_eq!(ids, vec![event_id!("$waiting").to_owned()]);
    Ok(())
}

#[tokio::test]
async fn a_thread_reply_is_redacted_once_however_many_say_so() -> TestResult {
    let fixture = fixture().await?;
    let room = room_id!("!room:server");
    let at = |ms: u32| MilliSecondsSinceUnixEpoch(UInt::from(ms));
    let reply =
        |id: &str, root: &str, ts: u32| -> Result<StoredEvent, Box<dyn std::error::Error>> {
            Ok(StoredEvent {
                ts: at(ts),
                thread_root: Some(ruma::OwnedEventId::try_from(root)?),
                ..event(room, id)?
            })
        };
    let redaction = |id: &str, ts: u32| -> Result<StoredEvent, Box<dyn std::error::Error>> {
        Ok(StoredEvent {
            ts: at(ts),
            event_type: TimelineEventType::RoomRedaction,
            relates_to: Some(owned_event_id!("$by_both")),
            ..event(room, id)?
        })
    };
    let events = [
        StoredEvent {
            raw: raw(r#"{"unsigned":{"redacted_because":{"origin_server_ts":9}}}"#)?,
            redacted: true,
            ..reply("$by_both", "$root", 2)?
        },
        redaction("$redaction", 5)?,
        redaction("$again", 15)?,
        reply("$standing", "$root", 3)?,
        StoredEvent {
            redacted: true,
            ..reply("$elsewhere", "$other", 4)?
        },
    ];
    fixture
        .store
        .write_replayable(move |tx| events.iter().try_for_each(|event| tx.put_event(event)))
        .await?;

    let redacted = fixture
        .store
        .read(move |tx| {
            let of_root = tx.redacted_thread_replies(room, Some(event_id!("$root")))?;
            let of_room = tx.redacted_thread_replies(room, None)?;
            Ok((of_root, of_room.len()))
        })
        .await?;

    let by_both = crate::RedactedReply {
        thread_root: owned_event_id!("$root"),
        ts: at(2),
        sender: event(room, "$by_both")?.sender,
    };
    assert_eq!(redacted, (vec![by_both], 2));
    Ok(())
}
