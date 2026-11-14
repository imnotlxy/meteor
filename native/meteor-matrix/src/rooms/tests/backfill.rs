//! Previews the stored events can't settle by themselves.

use super::{
    Fixture, ROOM, TestResult, edit_by, encrypted, event, joined_room, reaction_by, redacted_copy,
    redaction, room_id, text, text_by, update,
};
use crate::rooms::backfill::backfill_previews;
use crate::rooms::{
    BackfillSink, Backfills, FoundInHistory, HistoryPage, HistoryUnavailable, RoomHistory,
};
use meteor_store::{PreviewStatus, StoreError};
use ruma::{EventId, RoomId, events::AnySyncTimelineEvent, serde::Raw};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    sync::{
        Mutex,
        atomic::{AtomicUsize, Ordering},
    },
};
use tokio::sync::watch;

const IGNORED: &str = "@ignored:localhost";
const MALLORY: &str = "@mallory:localhost";

/// A server's `/messages`, a page per `from` token.
#[derive(Default)]
struct FakeHistory {
    pages: BTreeMap<&'static str, (Vec<Value>, Option<&'static str>)>,
    asked: Mutex<Vec<String>>,
    /// Events by ID. One that isn't listed takes a server that can't be
    /// reached, and `None` one that doesn't have the event.
    events: BTreeMap<&'static str, Option<Value>>,
    asked_events: Mutex<Vec<String>>,
}

impl RoomHistory for FakeHistory {
    async fn page(
        &self,
        _room_id: &RoomId,
        from: &str,
        _limit: u16,
    ) -> Result<HistoryPage, HistoryUnavailable> {
        self.asked
            .lock()
            .map_err(|_| HistoryUnavailable)?
            .push(from.to_owned());
        let (events, end) = self.pages.get(from).ok_or(HistoryUnavailable)?;
        let events = events
            .iter()
            .map(|event| Raw::new(event).map(Raw::cast_unchecked))
            .collect::<Result<_, _>>()
            .map_err(|_| HistoryUnavailable)?;
        Ok(HistoryPage {
            events,
            end: end.map(str::to_owned),
        })
    }

    async fn event(
        &self,
        _room_id: &RoomId,
        event_id: &EventId,
    ) -> Result<Option<Raw<AnySyncTimelineEvent>>, HistoryUnavailable> {
        let mut asked = self.asked_events.lock().map_err(|_| HistoryUnavailable)?;
        let event = self.events.get(event_id.as_str());
        assert!(
            event.is_none() || !asked.iter().any(|known| known == event_id.as_str()),
            "{event_id} was asked for again after the server answered"
        );
        asked.push(event_id.to_string());
        drop(asked);
        let event = event.ok_or(HistoryUnavailable)?;
        event
            .as_ref()
            .map(|event| Raw::new(event).map(Raw::cast_unchecked))
            .transpose()
            .map_err(|_| HistoryUnavailable)
    }
}

fn hidden(id: &str) -> Value {
    event(
        super::BOB,
        id,
        "m.room.message",
        json!({ "msgtype": "org.example.hidden", "body": "hidden" }),
    )
}

fn limited(timeline: Vec<Value>) -> Value {
    let mut entry = joined_room(timeline);
    entry["limited"] = json!(true);
    entry["prev_batch"] = json!("older");
    entry
}

fn limited_update(timeline: Vec<Value>, token: &str) -> Value {
    let mut entry = update(timeline);
    entry["limited"] = json!(true);
    entry["prev_batch"] = json!(token);
    entry
}

async fn status(fixture: &Fixture) -> Result<PreviewStatus, Box<dyn std::error::Error>> {
    let room = room_id(ROOM);
    let status = fixture
        .store
        .read(move |tx| Ok(tx.room(&room)?.map(|room| room.preview_status)))
        .await?;
    Ok(status.ok_or("no room")?)
}

async fn needing_backfill(name: &str) -> Result<Fixture, Box<dyn std::error::Error>> {
    let fixture = Fixture::new(name).await?;
    fixture
        .sync_room(ROOM, limited(vec![hidden("$new")]))
        .await?;
    Ok(fixture)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn history_backfilled_behind_a_first_history_counts_nothing() -> TestResult {
    let fixture = needing_backfill("backfill-keeps-unread").await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 0));
    let history = FakeHistory {
        pages: BTreeMap::from([("older", (vec![text("$old", "from before")], None))]),
        ..FakeHistory::default()
    };

    backfill_previews(&fixture.model, &history, vec![room_id(ROOM)]).await;

    assert_eq!(status(&fixture).await?, PreviewStatus::Known);
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("from before"));
    assert_eq!(fixture.counts(ROOM)?, (1, 0));
    fixture
        .global_data("m.ignored_user_list", json!({ "ignored_users": {} }))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_before_a_gap_stays_shown_with_nothing_newer_to_show() -> TestResult {
    let fixture = Fixture::new("kept").await?;
    fixture.joined(ROOM, vec![text("$a", "shown")]).await?;
    fixture
        .sync_room(ROOM, limited_update(vec![hidden("$b")], "older"))
        .await?;
    assert_eq!(status(&fixture).await?, PreviewStatus::Known);
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("shown"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_preview_by_someone_now_ignored_is_not_kept() -> TestResult {
    let fixture = Fixture::new("kept-ignored").await?;
    fixture
        .joined(ROOM, vec![super::text_by(IGNORED, "$a", "shown")])
        .await?;
    fixture
        .sync_room(ROOM, limited_update(vec![hidden("$b")], "older"))
        .await?;
    fixture
        .global_data(
            "m.ignored_user_list",
            json!({ "ignored_users": { IGNORED: {} } }),
        )
        .await?;
    assert_eq!(fixture.preview_body(ROOM)?, None);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redacted_preview_does_not_come_back_with_the_next_emptying() -> TestResult {
    let fixture = Fixture::new("kept-redacted").await?;
    fixture.joined(ROOM, vec![text("$a", "shown")]).await?;
    fixture
        .sync_room(ROOM, update(vec![redaction("$r", "$a")]))
        .await?;
    fixture
        .sync_room(ROOM, limited_update(vec![hidden("$b")], "older"))
        .await?;
    assert_eq!(fixture.preview_body(ROOM)?, None);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_of_hidden_events_leaves_the_preview_in_place() -> TestResult {
    let fixture = Fixture::new("hidden-page").await?;
    fixture.joined(ROOM, vec![text("$a", "shown")]).await?;
    fixture
        .sync_room(ROOM, limited_update(vec![hidden("$b")], "older"))
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$a"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn recovering_fetches_past_pages_of_hidden_events() -> TestResult {
    let fixture = needing_backfill("past-hidden").await?;
    let history = FakeHistory {
        pages: BTreeMap::from([
            ("older", (vec![hidden("$h1")], Some("oldest"))),
            ("oldest", (vec![text("$m", "found")], Some("beyond"))),
        ]),
        ..FakeHistory::default()
    };
    let rooms = fixture.model.rooms_needing_backfill().await?;
    assert_eq!(rooms, [room_id(ROOM)]);
    let failed = backfill_previews(&fixture.model, &history, rooms)
        .await
        .failed;
    assert!(failed.is_empty());
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("found"));
    assert_eq!(status(&fixture).await?, PreviewStatus::Known);
    assert_eq!(
        *history.asked.lock().map_err(|_| "poisoned")?,
        ["older", "oldest"]
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_history_without_messages_ends_the_kept_preview() -> TestResult {
    let fixture = Fixture::new("no-messages").await?;
    fixture.joined(ROOM, vec![text("$a", "shown")]).await?;
    fixture
        .sync_room(ROOM, update(vec![redaction("$r", "$a")]))
        .await?;
    fixture
        .sync_room(ROOM, limited_update(vec![hidden("$b")], "older"))
        .await?;
    let history = FakeHistory {
        pages: BTreeMap::from([("older", (vec![hidden("$h1")], None))]),
        ..FakeHistory::default()
    };
    let rooms = fixture.model.rooms_needing_backfill().await?;
    backfill_previews(&fixture.model, &history, rooms).await;
    assert_eq!(fixture.preview_event(ROOM)?, None);
    assert_eq!(status(&fixture).await?, PreviewStatus::Known);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_recovery_is_handed_back_and_resumes_where_it_stopped() -> TestResult {
    let fixture = needing_backfill("failed").await?;
    let first = FakeHistory {
        pages: BTreeMap::from([("older", (vec![hidden("$h1")], Some("oldest")))]),
        ..FakeHistory::default()
    };
    let rooms = fixture.model.rooms_needing_backfill().await?;
    let failed = backfill_previews(&fixture.model, &first, rooms)
        .await
        .failed;
    assert!(failed.contains(&room_id(ROOM)));
    assert_eq!(status(&fixture).await?, PreviewStatus::NeedsBackfill);

    let second = FakeHistory {
        pages: BTreeMap::from([("oldest", (vec![text("$m", "found")], None))]),
        ..FakeHistory::default()
    };
    let rooms = fixture.model.rooms_needing_backfill().await?;
    let failed = backfill_previews(&fixture.model, &second, rooms)
        .await
        .failed;
    assert!(failed.is_empty());
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("found"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_room_is_not_asked_again_by_itself() -> TestResult {
    let fixture = needing_backfill("no-retry").await?;
    let history = FakeHistory::default();
    let rooms = fixture.model.rooms_needing_backfill().await?;
    backfill_previews(&fixture.model, &history, rooms).await;
    assert_eq!(history.asked.lock().map_err(|_| "poisoned")?.len(), 1);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_needing_backfill_still_does_after_a_restart() -> TestResult {
    let fixture = needing_backfill("restart").await?;
    let fixture = fixture.reopened().await?;
    assert_eq!(
        fixture.model.rooms_needing_backfill().await?,
        [room_id(ROOM)]
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_arriving_settles_the_preview_without_asking_the_server() -> TestResult {
    let fixture = needing_backfill("settled").await?;
    fixture
        .sync_room(ROOM, update(vec![text("$new-message", "new")]))
        .await?;
    assert_eq!(status(&fixture).await?, PreviewStatus::Known);
    assert!(fixture.model.rooms_needing_backfill().await?.is_empty());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn accounts_keep_their_previews_apart() -> TestResult {
    let first = Fixture::new("account-a").await?;
    let second = Fixture::new("account-b").await?;
    first.joined(ROOM, vec![text("$a", "for one")]).await?;
    second.joined(ROOM, vec![text("$b", "for two")]).await?;
    assert_eq!(first.preview_body(ROOM)?.as_deref(), Some("for one"));
    assert_eq!(second.preview_body(ROOM)?.as_deref(), Some("for two"));
    Ok(())
}

/// An answer of nothing but a gap has nothing to show, and still says that
/// what is stored no longer is all there is.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_gap_alone_opens_a_settled_room_up_to_history_again() -> TestResult {
    let fixture = Fixture::new("gap-alone").await?;
    fixture.joined(ROOM, vec![hidden("$a")]).await?;
    assert_eq!(status(&fixture).await?, PreviewStatus::Known);
    fixture
        .sync_room(ROOM, limited_update(Vec::new(), "older"))
        .await?;
    assert_eq!(status(&fixture).await?, PreviewStatus::NeedsBackfill);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_gets_its_text_once_its_original_is_fetched() -> TestResult {
    let fixture = Fixture::new("orphan-fetched").await?;
    fixture
        .joined(ROOM, vec![edit_by(super::BOB, "$edit", "$gone", "edited")])
        .await?;
    assert_eq!(fixture.preview_body(ROOM)?, None);
    assert_eq!(status(&fixture).await?, PreviewStatus::NeedsBackfill);

    let history = FakeHistory {
        events: BTreeMap::from([("$gone", Some(text("$gone", "original")))]),
        ..FakeHistory::default()
    };
    let failed = backfill_previews(&fixture.model, &history, vec![room_id(ROOM)])
        .await
        .failed;

    assert!(failed.is_empty());
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("edited"));
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$gone"));
    assert_eq!(status(&fixture).await?, PreviewStatus::Known);
    assert_eq!(
        *history.asked_events.lock().map_err(|_| "poisoned")?,
        ["$gone"]
    );
    let fixture = fixture.reopened().await?;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("edited"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_fetched_original_puts_a_forged_edit_in_its_place() -> TestResult {
    let fixture = Fixture::new("orphan-forged").await?;
    fixture
        .joined(ROOM, vec![edit_by(MALLORY, "$edit", "$gone", "forged")])
        .await?;
    let history = FakeHistory {
        events: BTreeMap::from([("$gone", Some(text("$gone", "original")))]),
        ..FakeHistory::default()
    };
    backfill_previews(&fixture.model, &history, vec![room_id(ROOM)]).await;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("original"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_with_another_event_is_no_original() -> TestResult {
    let fixture = Fixture::new("orphan-wrong-id").await?;
    fixture
        .joined(ROOM, vec![edit_by(super::BOB, "$edit", "$gone", "edited")])
        .await?;
    let history = FakeHistory {
        events: BTreeMap::from([("$gone", Some(text("$other", "something else")))]),
        ..FakeHistory::default()
    };
    backfill_previews(&fixture.model, &history, vec![room_id(ROOM)]).await;
    assert_eq!(fixture.preview_body(ROOM)?, None);
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$gone"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_original_the_server_does_not_have_is_asked_for_once() -> TestResult {
    let fixture = Fixture::new("orphan-missing").await?;
    fixture
        .joined(ROOM, vec![edit_by(super::BOB, "$edit", "$gone", "edited")])
        .await?;
    let history = FakeHistory {
        events: BTreeMap::from([("$gone", None)]),
        ..FakeHistory::default()
    };
    let failed = backfill_previews(&fixture.model, &history, vec![room_id(ROOM)])
        .await
        .failed;
    assert!(failed.is_empty());
    assert_eq!(status(&fixture).await?, PreviewStatus::Known);
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$gone"));
    assert!(fixture.model.rooms_needing_backfill().await?.is_empty());

    backfill_previews(&fixture.model, &history, vec![room_id(ROOM)]).await;
    fixture.model.refresh_all().await?;
    assert_eq!(status(&fixture).await?, PreviewStatus::Known);
    assert_eq!(
        history.asked_events.lock().map_err(|_| "poisoned")?.len(),
        1
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_out_of_reach_leaves_the_original_to_be_asked_for_again() -> TestResult {
    let fixture = Fixture::new("orphan-offline").await?;
    fixture
        .joined(ROOM, vec![edit_by(super::BOB, "$edit", "$gone", "edited")])
        .await?;
    let offline = FakeHistory::default();
    let failed = backfill_previews(&fixture.model, &offline, vec![room_id(ROOM)])
        .await
        .failed;
    assert_eq!(failed.len(), 1);
    assert_eq!(status(&fixture).await?, PreviewStatus::NeedsBackfill);

    let online = FakeHistory {
        events: BTreeMap::from([("$gone", Some(text("$gone", "original")))]),
        ..FakeHistory::default()
    };
    let failed = backfill_previews(&fixture.model, &online, vec![room_id(ROOM)])
        .await
        .failed;
    assert!(failed.is_empty());
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("edited"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn history_still_finds_an_original_the_server_would_not_hand_out_by_id() -> TestResult {
    let fixture = Fixture::new("orphan-gap").await?;
    fixture
        .sync_room(
            ROOM,
            limited(vec![edit_by(super::BOB, "$edit", "$gone", "edited")]),
        )
        .await?;
    let history = FakeHistory {
        events: BTreeMap::from([("$gone", None)]),
        pages: BTreeMap::from([("older", (vec![text("$gone", "original")], None))]),
        ..FakeHistory::default()
    };
    backfill_previews(&fixture.model, &history, vec![room_id(ROOM)]).await;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("edited"));
    assert_eq!(status(&fixture).await?, PreviewStatus::Known);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_newer_message_takes_over_from_a_waiting_edit() -> TestResult {
    let fixture = Fixture::new("orphan-superseded").await?;
    fixture
        .joined(ROOM, vec![edit_by(super::BOB, "$edit", "$gone", "edited")])
        .await?;
    fixture
        .sync_room(ROOM, update(vec![text("$new", "newer")]))
        .await?;
    assert_eq!(status(&fixture).await?, PreviewStatus::Known);
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("newer"));
    Ok(())
}

/// A copy from history has what a redaction left, and the plaintext goes.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redacted_copy_from_history_takes_the_place_of_what_was_decrypted() -> TestResult {
    let fixture = Fixture::new("redacted-in-history").await?;
    fixture
        .sync_room(ROOM, limited(vec![encrypted("$secret")]))
        .await?;
    fixture
        .decrypt(
            ROOM,
            "$secret",
            "m.room.message",
            json!({ "msgtype": "org.example.hidden", "body": "secret" }),
        )
        .await?;
    assert_eq!(status(&fixture).await?, PreviewStatus::NeedsBackfill);
    let copy = redacted_copy(super::BOB, "$secret", "m.room.encrypted");
    let history = FakeHistory {
        pages: BTreeMap::from([("older", (vec![copy, text("$old", "older")], None))]),
        ..FakeHistory::default()
    };
    let backfilled = backfill_previews(&fixture.model, &history, vec![room_id(ROOM)]).await;

    assert_eq!(
        backfilled.redacted[&room_id(ROOM)],
        [ruma::event_id!("$secret").to_owned()]
    );
    let room = room_id(ROOM);
    let stored = fixture
        .store
        .read(move |tx| tx.event(&room, ruma::event_id!("$secret")))
        .await?
        .ok_or("no event")?;
    assert!(stored.redacted);
    assert!(stored.decrypted.is_none());
    assert!(!stored.raw.json().get().contains("ciphertext"));
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("older"));
    Ok(())
}

/// Has nothing older for any room, and keeps its answers until told. The
/// first `failures` answers fail.
struct GatedHistory {
    asking: watch::Sender<usize>,
    most_asking: AtomicUsize,
    asked: AtomicUsize,
    open: watch::Sender<bool>,
    failures: usize,
}

impl GatedHistory {
    fn failing(failures: usize) -> Self {
        Self {
            asking: watch::Sender::new(0),
            most_asking: AtomicUsize::new(0),
            asked: AtomicUsize::new(0),
            open: watch::Sender::new(false),
            failures,
        }
    }
}

impl RoomHistory for GatedHistory {
    async fn page(
        &self,
        _room_id: &RoomId,
        _from: &str,
        _limit: u16,
    ) -> Result<HistoryPage, HistoryUnavailable> {
        let turn = self.asked.fetch_add(1, Ordering::SeqCst);
        self.asking.send_modify(|asking| {
            *asking += 1;
            self.most_asking.fetch_max(*asking, Ordering::SeqCst);
        });
        let opened = self.open.subscribe().wait_for(|open| *open).await.is_ok();
        self.asking.send_modify(|asking| *asking -= 1);
        if !opened || turn < self.failures {
            return Err(HistoryUnavailable);
        }
        Ok(HistoryPage {
            events: Vec::new(),
            end: None,
        })
    }

    async fn event(
        &self,
        _room_id: &RoomId,
        _event_id: &EventId,
    ) -> Result<Option<Raw<AnySyncTimelineEvent>>, HistoryUnavailable> {
        Err(HistoryUnavailable)
    }
}

struct NoSink;

impl BackfillSink for NoSink {
    async fn take(&self, _room_id: &RoomId, _found: FoundInHistory) {}
}

async fn until_asking<H: RoomHistory, S: BackfillSink>(
    backfills: &mut Backfills<'_, H, S>,
    history: &GatedHistory,
    count: usize,
) {
    let mut asking = history.asking.subscribe();
    tokio::select! {
        () = backfills.next_finished() => panic!("a room finished before history answered"),
        reached = asking.wait_for(|asking| *asking >= count) => assert!(reached.is_ok()),
    }
}

async fn until_all_finished<H: RoomHistory, S: BackfillSink>(backfills: &mut Backfills<'_, H, S>) {
    while backfills.is_busy() {
        backfills.next_finished().await;
    }
}

async fn status_of_any_room(fixture: &Fixture) -> Result<(), StoreError> {
    fixture
        .store
        .read(|tx| tx.room(&room_id("!room0:localhost")).map(drop))
        .await
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_a_few_rooms_ask_for_history_at_a_time() -> TestResult {
    let fixture = Fixture::new("backfills-at-a-time").await?;
    let mut rooms = Vec::new();
    for number in 0..6 {
        let room = format!("!room{number}:localhost");
        fixture
            .sync_room(&room, limited(vec![hidden("$new")]))
            .await?;
        rooms.push(room_id(&room));
    }
    let history = GatedHistory::failing(0);
    let mut backfills = Backfills::new(&fixture.model, &history, &NoSink);

    backfills.want(rooms);
    until_asking(&mut backfills, &history, 4).await;
    // Rooms past the limit would get here through the store as well, so going
    // through the store gives them the time to show up.
    let store_round_trips = async {
        for _ in 0..100 {
            assert!(status_of_any_room(&fixture).await.is_ok());
        }
    };
    tokio::select! {
        () = backfills.next_finished() => panic!("a room finished before history answered"),
        () = store_round_trips => {}
    }
    history.open.send_replace(true);
    until_all_finished(&mut backfills).await;

    assert_eq!(history.asked.load(Ordering::SeqCst), 6);
    assert_eq!(history.most_asking.load(Ordering::SeqCst), 4);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_wanted_again_while_busy_gets_another_walk_after_this_one() -> TestResult {
    let fixture = needing_backfill("backfill-again").await?;
    let history = GatedHistory::failing(1);
    let mut backfills = Backfills::new(&fixture.model, &history, &NoSink);

    backfills.want(vec![room_id(ROOM)]);
    until_asking(&mut backfills, &history, 1).await;
    backfills.want(vec![room_id(ROOM)]);
    history.open.send_replace(true);
    until_all_finished(&mut backfills).await;

    assert_eq!(history.most_asking.load(Ordering::SeqCst), 1);
    assert_eq!(status(&fixture).await?, PreviewStatus::Known);
    Ok(())
}

/// Bob reacted to a message from before what the user's device has of the room.
async fn reacted_before_the_stored_history(
    name: &str,
) -> Result<Fixture, Box<dyn std::error::Error>> {
    let fixture = Fixture::new(name).await?;
    fixture
        .joined(
            ROOM,
            vec![
                text("$latest", "latest"),
                reaction_by(super::BOB, "$r", "$gone", "👍"),
            ],
        )
        .await?;
    Ok(fixture)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reaction_shows_once_the_own_message_it_is_to_is_fetched() -> TestResult {
    let fixture = reacted_before_the_stored_history("reaction-fetched").await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$latest"));
    assert_eq!(status(&fixture).await?, PreviewStatus::NeedsBackfill);
    let counts = fixture.counts(ROOM)?;

    let history = FakeHistory {
        events: BTreeMap::from([("$gone", Some(text_by(super::ME, "$gone", "mine")))]),
        ..FakeHistory::default()
    };
    let failed = backfill_previews(&fixture.model, &history, vec![room_id(ROOM)])
        .await
        .failed;

    assert!(failed.is_empty());
    assert_eq!(status(&fixture).await?, PreviewStatus::Known);
    let brief = fixture.row(ROOM)?["lastMessage"].clone();
    assert_eq!(brief["eventId"], json!("$r"));
    assert_eq!(brief["preview"]["message"]["body"], json!("mine"));
    assert_eq!(brief["covered"]["eventId"], json!("$latest"));
    assert_eq!(fixture.counts(ROOM)?, counts);
    assert_eq!(
        *history.asked_events.lock().map_err(|_| "poisoned")?,
        ["$gone"]
    );
    let fixture = fixture.reopened().await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$r"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_fetched_message_of_someone_else_leaves_its_reaction_out() -> TestResult {
    let fixture = reacted_before_the_stored_history("reaction-not-mine").await?;
    let history = FakeHistory {
        events: BTreeMap::from([("$gone", Some(text("$gone", "not mine")))]),
        ..FakeHistory::default()
    };
    backfill_previews(&fixture.model, &history, vec![room_id(ROOM)]).await;
    assert_eq!(status(&fixture).await?, PreviewStatus::Known);
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$latest"));
    assert_eq!(fixture.row(ROOM)?["lastMessage"].get("covered"), None);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reacted_message_the_server_does_not_have_is_asked_for_once() -> TestResult {
    let fixture = reacted_before_the_stored_history("reaction-missing").await?;
    let history = FakeHistory {
        events: BTreeMap::from([("$gone", None)]),
        ..FakeHistory::default()
    };
    let failed = backfill_previews(&fixture.model, &history, vec![room_id(ROOM)])
        .await
        .failed;
    assert!(failed.is_empty());
    assert_eq!(status(&fixture).await?, PreviewStatus::Known);
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$latest"));
    assert!(fixture.model.rooms_needing_backfill().await?.is_empty());

    fixture
        .sync_room(ROOM, update(vec![redaction("$x", "$unrelated")]))
        .await?;
    fixture.model.refresh_all().await?;
    backfill_previews(&fixture.model, &history, vec![room_id(ROOM)]).await;
    assert_eq!(status(&fixture).await?, PreviewStatus::Known);
    assert_eq!(
        history.asked_events.lock().map_err(|_| "poisoned")?.len(),
        1
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_older_reaction_shows_when_the_newest_is_to_a_message_nobody_has() -> TestResult {
    let fixture = Fixture::new("reaction-missing-older").await?;
    fixture
        .joined(
            ROOM,
            vec![
                text_by(super::ME, "$mine", "mine"),
                reaction_by(super::BOB, "$r1", "$mine", "🎉"),
                reaction_by(super::BOB, "$r2", "$gone", "👍"),
            ],
        )
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$mine"));
    let history = FakeHistory {
        events: BTreeMap::from([("$gone", None)]),
        ..FakeHistory::default()
    };
    backfill_previews(&fixture.model, &history, vec![room_id(ROOM)]).await;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$r1"));
    assert_eq!(status(&fixture).await?, PreviewStatus::Known);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reaction_to_a_message_taken_back_before_the_latest_one_gives_way() -> TestResult {
    let fixture = Fixture::new("reaction-to-redacted-earlier").await?;
    fixture
        .joined(
            ROOM,
            vec![
                super::redaction("$x", "$gone"),
                text_by(super::ME, "$mine", "mine"),
                reaction_by(super::BOB, "$r1", "$mine", "🎉"),
                reaction_by(super::BOB, "$r2", "$gone", "👍"),
            ],
        )
        .await?;
    assert_eq!(status(&fixture).await?, PreviewStatus::Known);
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$r1"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_out_of_reach_leaves_the_reacted_message_to_be_asked_for_again() -> TestResult {
    let fixture = reacted_before_the_stored_history("reaction-offline").await?;
    let offline = FakeHistory::default();
    let failed = backfill_previews(&fixture.model, &offline, vec![room_id(ROOM)])
        .await
        .failed;
    assert_eq!(failed.len(), 1);
    assert_eq!(status(&fixture).await?, PreviewStatus::NeedsBackfill);
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$latest"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_newer_message_does_not_wait_for_a_reacted_message() -> TestResult {
    let fixture = reacted_before_the_stored_history("reaction-superseded").await?;
    fixture
        .sync_room(ROOM, update(vec![text("$new", "newer")]))
        .await?;
    assert_eq!(status(&fixture).await?, PreviewStatus::Known);
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$new"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reacted_message_known_to_be_taken_back_is_not_asked_for() -> TestResult {
    let fixture = Fixture::new("reaction-to-redacted").await?;
    fixture
        .joined(
            ROOM,
            vec![
                text("$latest", "latest"),
                reaction_by(super::BOB, "$r", "$gone", "👍"),
                super::redaction("$x", "$gone"),
            ],
        )
        .await?;
    assert_eq!(status(&fixture).await?, PreviewStatus::Known);
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$latest"));
    Ok(())
}
