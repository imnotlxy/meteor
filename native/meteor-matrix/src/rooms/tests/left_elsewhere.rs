//! Rooms that sync never says were left.

use super::{BOB, Fixture, ME, ROOM, TestResult, joined_room, member, room_id, text, update};
use crate::accounts::AccountTasks;
use crate::rooms::{
    CheckOutcome, INVITE_CHECK_LIST, InvitePage, InvitesUnknown, JoinedRoomsUnknown,
    LeftElsewhereChecks, RoomCountWatch, ServerRooms, invite_check_body, mark_rooms_left_elsewhere,
};
use futures_util::future::BoxFuture;
use ruma::{OwnedRoomId, events::room::member::MembershipState};
use serde_json::{Value, json};
use std::{
    collections::BTreeSet,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
};
use tokio::sync::{Notify, mpsc};

const INVITED_ROOM: &str = "!invited:localhost";

/// A server's answers. `while_joined_is_asked` runs in between the question
/// and its answer.
#[derive(Default)]
struct FakeServer<'a> {
    joined: Vec<&'static str>,
    invites: Option<Result<Vec<&'static str>, FakeInviteFailure>>,
    while_joined_is_asked: Mutex<Option<BoxFuture<'a, ()>>>,
    invite_requests: Mutex<Vec<usize>>,
    questions: Mutex<Vec<&'static str>>,
}

#[derive(Clone, Copy)]
enum FakeInviteFailure {
    Unsupported,
    Failed,
}

fn room_set(rooms: &[&str]) -> BTreeSet<OwnedRoomId> {
    rooms.iter().copied().map(room_id).collect()
}

impl ServerRooms for FakeServer<'_> {
    async fn joined_rooms(&self) -> Result<BTreeSet<OwnedRoomId>, JoinedRoomsUnknown> {
        self.questions
            .lock()
            .map_err(|_| JoinedRoomsUnknown)?
            .push("joined");
        let meanwhile = self
            .while_joined_is_asked
            .lock()
            .map_err(|_| JoinedRoomsUnknown)?
            .take();
        if let Some(meanwhile) = meanwhile {
            meanwhile.await;
        }
        Ok(room_set(&self.joined))
    }

    async fn invites(&self, wanted: usize) -> Result<InvitePage, InvitesUnknown> {
        self.questions
            .lock()
            .map_err(|_| InvitesUnknown::Failed)?
            .push("invites");
        self.invite_requests
            .lock()
            .map_err(|_| InvitesUnknown::Failed)?
            .push(wanted);
        match &self.invites {
            None => panic!("the server was asked for invites"),
            Some(Err(FakeInviteFailure::Unsupported)) => Err(InvitesUnknown::Unsupported),
            Some(Err(FakeInviteFailure::Failed)) => Err(InvitesUnknown::Failed),
            Some(Ok(rooms)) => Ok(InvitePage {
                rooms: room_set(&rooms[..wanted.min(rooms.len())]),
                count: rooms.len(),
            }),
        }
    }
}

fn invite() -> Value {
    json!({
        "initial": true,
        "invite_state": [{
            "type": "m.room.member",
            "state_key": ME,
            "sender": BOB,
            "content": { "membership": "invite" },
        }],
    })
}

async fn fixture_with_rooms(name: &str) -> Result<Fixture, Box<dyn std::error::Error>> {
    let fixture = Fixture::new(name).await?;
    fixture.joined(ROOM, vec![text("$a", "hi")]).await?;
    fixture.sync_room(INVITED_ROOM, invite()).await?;
    Ok(fixture)
}

async fn membership(
    fixture: &Fixture,
    room: &str,
) -> Result<MembershipState, Box<dyn std::error::Error>> {
    Ok(fixture
        .model
        .membership(room_id(room))
        .await?
        .ok_or("no such room")?)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_the_server_no_longer_has_joined_is_marked_left() -> TestResult {
    let fixture = fixture_with_rooms("gone").await?;
    let server = FakeServer {
        invites: Some(Ok(vec![INVITED_ROOM])),
        ..FakeServer::default()
    };
    let outcome = mark_rooms_left_elsewhere(&fixture.model, &server).await;
    assert_eq!(outcome, CheckOutcome::Done);
    assert_eq!(membership(&fixture, ROOM).await?, MembershipState::Leave);
    assert_eq!(fixture.try_row(ROOM)?, None);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_still_joined_on_the_server_stays_joined() -> TestResult {
    let fixture = fixture_with_rooms("kept").await?;
    let server = FakeServer {
        joined: vec![ROOM],
        invites: Some(Ok(vec![INVITED_ROOM])),
        ..FakeServer::default()
    };
    let outcome = mark_rooms_left_elsewhere(&fixture.model, &server).await;
    assert_eq!(outcome, CheckOutcome::Done);
    assert_eq!(membership(&fixture, ROOM).await?, MembershipState::Join);
    assert_eq!(
        membership(&fixture, INVITED_ROOM).await?,
        MembershipState::Invite
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_touched_while_the_server_was_asked_is_checked_again() -> TestResult {
    let fixture = fixture_with_rooms("touched").await?;
    let server = FakeServer {
        invites: Some(Ok(vec![INVITED_ROOM])),
        while_joined_is_asked: Mutex::new(Some(Box::pin(async {
            let synced = fixture.sync_room(ROOM, update(vec![text("$b", "again")]));
            if let Err(error) = synced.await {
                panic!("{error}");
            }
        }))),
        ..FakeServer::default()
    };
    let outcome = mark_rooms_left_elsewhere(&fixture.model, &server).await;
    assert_eq!(outcome, CheckOutcome::Inconclusive);
    assert_eq!(membership(&fixture, ROOM).await?, MembershipState::Join);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_banned_from_while_the_server_was_asked_stays_banned() -> TestResult {
    let fixture = fixture_with_rooms("banned").await?;
    let server = FakeServer {
        invites: Some(Ok(vec![INVITED_ROOM])),
        while_joined_is_asked: Mutex::new(Some(Box::pin(async {
            let entry = json!({ "required_state": [member(ME, "ban", None)] });
            if let Err(error) = fixture.sync_room(ROOM, entry).await {
                panic!("{error}");
            }
        }))),
        ..FakeServer::default()
    };
    let outcome = mark_rooms_left_elsewhere(&fixture.model, &server).await;
    assert_eq!(outcome, CheckOutcome::Done);
    assert_eq!(membership(&fixture, ROOM).await?, MembershipState::Ban);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_invited_to_while_the_server_was_asked_stays_invited() -> TestResult {
    let fixture = fixture_with_rooms("reinvited").await?;
    let server = FakeServer {
        invites: Some(Ok(vec![INVITED_ROOM])),
        while_joined_is_asked: Mutex::new(Some(Box::pin(async {
            if let Err(error) = fixture.sync_room(ROOM, invite()).await {
                panic!("{error}");
            }
        }))),
        ..FakeServer::default()
    };
    mark_rooms_left_elsewhere(&fixture.model, &server).await;
    assert_eq!(membership(&fixture, ROOM).await?, MembershipState::Invite);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_joined_after_the_question_is_not_held_against_the_answer() -> TestResult {
    let fixture = fixture_with_rooms("joined-later").await?;
    let server = FakeServer {
        joined: vec![ROOM],
        invites: Some(Ok(vec![INVITED_ROOM])),
        while_joined_is_asked: Mutex::new(Some(Box::pin(async {
            let joined = fixture.joined("!new:localhost", vec![text("$n", "new")]);
            if let Err(error) = joined.await {
                panic!("{error}");
            }
        }))),
        ..FakeServer::default()
    };
    let outcome = mark_rooms_left_elsewhere(&fixture.model, &server).await;
    assert_eq!(outcome, CheckOutcome::Done);
    assert_eq!(
        membership(&fixture, "!new:localhost").await?,
        MembershipState::Join
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_invite_the_server_no_longer_has_is_marked_left() -> TestResult {
    let fixture = fixture_with_rooms("withdrawn").await?;
    let server = FakeServer {
        joined: vec![ROOM],
        invites: Some(Ok(Vec::new())),
        ..FakeServer::default()
    };
    mark_rooms_left_elsewhere(&fixture.model, &server).await;
    assert_eq!(
        membership(&fixture, INVITED_ROOM).await?,
        MembershipState::Leave
    );
    assert_eq!(fixture.try_row(INVITED_ROOM)?, None);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_invite_accepted_elsewhere_is_left_to_sync() -> TestResult {
    let fixture = fixture_with_rooms("accepted").await?;
    let server = FakeServer {
        joined: vec![ROOM, INVITED_ROOM],
        invites: Some(Ok(Vec::new())),
        ..FakeServer::default()
    };
    mark_rooms_left_elsewhere(&fixture.model, &server).await;
    assert_eq!(
        membership(&fixture, INVITED_ROOM).await?,
        MembershipState::Invite
    );
    Ok(())
}

/// Joined rooms are asked for last: an invite accepted in between is then in
/// that answer, while the other way round it would be in neither.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_invite_accepted_elsewhere_between_the_questions_stays_invited() -> TestResult {
    let fixture = fixture_with_rooms("between").await?;
    let server = FakeServer {
        joined: vec![ROOM, INVITED_ROOM],
        invites: Some(Ok(Vec::new())),
        ..FakeServer::default()
    };
    mark_rooms_left_elsewhere(&fixture.model, &server).await;
    assert_eq!(
        *server.questions.lock().map_err(|_| "poisoned")?,
        ["invites", "joined"]
    );
    assert_eq!(
        membership(&fixture, INVITED_ROOM).await?,
        MembershipState::Invite
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn invites_beyond_the_range_asked_for_are_asked_for_again() -> TestResult {
    let fixture = fixture_with_rooms("beyond-range").await?;
    let server = FakeServer {
        joined: vec![ROOM],
        invites: Some(Ok(vec!["!newer:localhost", INVITED_ROOM])),
        ..FakeServer::default()
    };
    mark_rooms_left_elsewhere(&fixture.model, &server).await;
    assert_eq!(
        membership(&fixture, INVITED_ROOM).await?,
        MembershipState::Invite
    );
    assert_eq!(
        *server.invite_requests.lock().map_err(|_| "poisoned")?,
        [1, 2]
    );
    Ok(())
}

#[test]
fn the_invite_check_sends_an_empty_required_state() {
    let body = invite_check_body(3);
    let list = &body["lists"][INVITE_CHECK_LIST];
    assert_eq!(list["required_state"], json!([]));
    assert_eq!(list["ranges"], json!([[0, 2]]));
    assert_eq!(list["filters"]["is_invite"], json!(true));
    assert_eq!(list["timeline_limit"], json!(0));
    assert_eq!(body["conn_id"], json!("meteor-invite-check"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn invites_a_server_cannot_list_stay_while_joined_rooms_are_checked() -> TestResult {
    let fixture = fixture_with_rooms("unsupported").await?;
    let server = FakeServer {
        invites: Some(Err(FakeInviteFailure::Unsupported)),
        ..FakeServer::default()
    };
    let outcome = mark_rooms_left_elsewhere(&fixture.model, &server).await;
    assert_eq!(outcome, CheckOutcome::Done);
    assert_eq!(membership(&fixture, ROOM).await?, MembershipState::Leave);
    assert_eq!(
        membership(&fixture, INVITED_ROOM).await?,
        MembershipState::Invite
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_invite_check_still_checks_joined_rooms_and_reports_the_failure() -> TestResult {
    let fixture = fixture_with_rooms("failed").await?;
    let server = FakeServer {
        invites: Some(Err(FakeInviteFailure::Failed)),
        ..FakeServer::default()
    };
    let outcome = mark_rooms_left_elsewhere(&fixture.model, &server).await;
    assert_eq!(outcome, CheckOutcome::Failed);
    assert_eq!(membership(&fixture, ROOM).await?, MembershipState::Leave);
    assert_eq!(
        membership(&fixture, INVITED_ROOM).await?,
        MembershipState::Invite
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn without_invites_the_server_is_not_asked_for_them() -> TestResult {
    let fixture = Fixture::new("no-invites").await?;
    fixture.joined(ROOM, vec![text("$a", "hi")]).await?;
    let server = FakeServer {
        joined: vec![ROOM],
        ..FakeServer::default()
    };
    let outcome = mark_rooms_left_elsewhere(&fixture.model, &server).await;
    assert_eq!(outcome, CheckOutcome::Done);
    Ok(())
}

#[test]
fn counts_are_compared_again_when_either_side_changes() {
    let mut watch = RoomCountWatch::default();
    assert!(watch.on_sync(Some(3), 3));
    assert!(!watch.on_sync(Some(3), 3));
    assert!(watch.on_sync(Some(2), 3));
    assert!(!watch.on_sync(None, 3));
    assert!(watch.on_sync(None, 4));
}

#[test]
fn the_first_sync_checks_once_even_when_the_counts_match() {
    let mut watch = RoomCountWatch::default();
    assert!(watch.on_sync(Some(1), 1));
    assert!(!watch.on_sync(Some(1), 1));
}

#[test]
fn a_room_list_count_matching_the_joined_rooms_asks_the_server_nothing() {
    let mut watch = RoomCountWatch::default();
    watch.on_sync(Some(2), 2);
    assert!(!watch.on_sync(Some(3), 3));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_list_that_shrank_below_the_joined_rooms_marks_the_missing_one_left() -> TestResult {
    let fixture = fixture_with_rooms("shrank").await?;
    let mut watch = RoomCountWatch::default();
    watch.on_sync(Some(2), 2);
    let outcome = fixture
        .sync(json!({ "lists": { "all": { "count": 1 } } }))
        .await?;
    drop(outcome);
    assert!(watch.on_sync(Some(1), 2));
    let server = FakeServer {
        invites: Some(Ok(vec![INVITED_ROOM])),
        ..FakeServer::default()
    };
    mark_rooms_left_elsewhere(&fixture.model, &server).await;
    assert_eq!(membership(&fixture, ROOM).await?, MembershipState::Leave);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn checks_asked_for_while_one_runs_run_once_more_and_never_at_once() -> TestResult {
    let tasks = AccountTasks::new();
    let running = Arc::new(AtomicUsize::new(0));
    let release = Arc::new(Notify::new());
    let (started_sender, mut started) = mpsc::unbounded_channel();
    let checks = LeftElsewhereChecks::spawn(&tasks, {
        let running = running.clone();
        let release = release.clone();
        move || {
            let running = running.clone();
            let release = release.clone();
            let started_sender = started_sender.clone();
            async move {
                assert_eq!(running.fetch_add(1, Ordering::SeqCst), 0);
                let _ = started_sender.send(());
                release.notified().await;
                running.fetch_sub(1, Ordering::SeqCst);
                CheckOutcome::Done
            }
        }
    });
    checks.request();
    started.recv().await.ok_or("no check started")?;
    checks.request();
    checks.request();
    checks.request();
    release.notify_one();
    started.recv().await.ok_or("no second check")?;
    release.notify_one();
    tokio::task::yield_now().await;
    assert!(started.try_recv().is_err());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_inconclusive_check_runs_again() -> TestResult {
    let tasks = AccountTasks::new();
    let (started_sender, mut started) = mpsc::unbounded_channel();
    let attempts = Arc::new(AtomicUsize::new(0));
    let checks = LeftElsewhereChecks::spawn(&tasks, move || {
        let attempts = attempts.clone();
        let started_sender = started_sender.clone();
        async move {
            let attempt = attempts.fetch_add(1, Ordering::SeqCst);
            let _ = started_sender.send(attempt);
            if attempt == 0 {
                CheckOutcome::Inconclusive
            } else {
                CheckOutcome::Done
            }
        }
    });
    checks.request();
    assert_eq!(started.recv().await, Some(0));
    assert_eq!(started.recv().await, Some(1));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_sliding_sync_leave_moves_the_room_to_left() -> TestResult {
    let fixture = Fixture::new("sync-leave").await?;
    let mut changes = fixture.model.subscribe();
    fixture.sync_room(ROOM, joined_room(Vec::new())).await?;
    assert_eq!(
        super::next_change(&mut changes).await?.changed,
        [room_id(ROOM)]
    );
    let outcome = fixture
        .sync_room(
            ROOM,
            json!({ "required_state": [member(ME, "leave", None)] }),
        )
        .await?;
    assert_eq!(membership(&fixture, ROOM).await?, MembershipState::Leave);
    assert_eq!(outcome.membership_changes.len(), 1);
    assert_eq!(fixture.try_row(ROOM)?, None);
    assert_eq!(
        super::next_change(&mut changes).await?.removed,
        [room_id(ROOM)]
    );
    Ok(())
}

/// The old room's row says whether the user moved on, which an invite to the
/// new room leaves open and leaving it does not.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_invite_gone_elsewhere_reaches_the_room_it_was_to_replace() -> TestResult {
    let fixture = Fixture::new("left-successor").await?;
    let mut old_room = joined_room(Vec::new());
    if let Some(state) = old_room["required_state"].as_array_mut() {
        state.push(super::state_event(
            "m.room.tombstone",
            "",
            json!({ "body": "moved", "replacement_room": INVITED_ROOM }),
        ));
    }
    fixture.sync_room(ROOM, old_room).await?;
    fixture.sync_room(INVITED_ROOM, invite()).await?;
    assert_eq!(fixture.row(ROOM)?["isOutdatedVersion"], json!(false));

    let server = FakeServer {
        joined: vec![ROOM],
        invites: Some(Ok(Vec::new())),
        ..FakeServer::default()
    };
    mark_rooms_left_elsewhere(&fixture.model, &server).await;

    assert_eq!(fixture.row(ROOM)?["isOutdatedVersion"], json!(true));
    Ok(())
}
