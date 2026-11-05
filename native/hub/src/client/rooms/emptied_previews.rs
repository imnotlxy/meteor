//! Keeps room list previews through the SDK emptying its event caches.
//!
//! Every change of the ignored user list makes the SDK clear the event cache
//! of every room and erase their latest events, and nothing brings them back
//! on its own: sync only delivers what is new, so a room stays without a
//! preview until its next message. A room without a preview therefore recovers
//! here: it keeps the preview last shown for it, unless that came from someone
//! now ignored, until its history has been fetched back far enough to either
//! find a message or prove that there is none.

use crate::client::{
    rooms::{
        latest_message::event_cache_shows_a_message,
        list::{push_room_summary_update, request_room_list_refresh},
    },
    session::{registry::SessionLocal, sync::subscribe_to_sync_recoveries, tasks::SessionTasks},
};
use crate::dto::RoomMessageBriefData;
use matrix_sdk::{
    Client, Room,
    event_cache::EventCacheError,
    latest_events::LatestEventValue,
    ruma::{OwnedEventId, RoomId, UserId},
};
use matrix_sdk_base::RoomInfoNotableUpdateReasons;
use std::{
    collections::{HashMap, HashSet},
    sync::Arc,
};
use tokio::sync::{Notify, Semaphore, broadcast::error::RecvError};

static PREVIEWS: SessionLocal<parking_lot::Mutex<KeptPreviews>> =
    SessionLocal::new(|| parking_lot::Mutex::new(KeptPreviews::default()));
static RECOVERY_QUEUED: SessionLocal<Notify> = SessionLocal::new(Notify::new);

const RECOVERY_BATCH_SIZE: u16 = 20;
/// Emptying hits every room at once, which must not become as many requests
/// at once.
const CONCURRENT_RECOVERIES: usize = 4;

#[derive(Clone, Copy, Debug, PartialEq)]
enum Recovery {
    Queued,
    /// `connection_came_back` tells a failure that the connection it failed
    /// on may be gone by now, as the signal will not come a second time.
    Running {
        connection_came_back: bool,
    },
    /// Waits for sync to recover.
    Failed,
}

#[derive(Default)]
struct KeptPreviews {
    shown: HashMap<String, RoomMessageBriefData>,
    recoveries: HashMap<String, Recovery>,
}

impl KeptPreviews {
    /// Whether this made the room start recovering.
    fn queue(&mut self, room_id: &str) -> bool {
        if self.recoveries.contains_key(room_id) {
            return false;
        }
        self.recoveries.insert(room_id.to_owned(), Recovery::Queued);
        true
    }

    fn take_queued(&mut self) -> Vec<String> {
        let mut queued = Vec::new();
        for (room_id, recovery) in &mut self.recoveries {
            if *recovery == Recovery::Queued {
                *recovery = Recovery::Running {
                    connection_came_back: false,
                };
                queued.push(room_id.clone());
            }
        }
        queued
    }

    fn on_connection_back(&mut self) {
        for recovery in self.recoveries.values_mut() {
            *recovery = match *recovery {
                Recovery::Failed | Recovery::Queued => Recovery::Queued,
                Recovery::Running { .. } => Recovery::Running {
                    connection_came_back: true,
                },
            };
        }
    }

    fn on_failed(&mut self, room_id: &str) {
        let retry = self.recoveries.get(room_id)
            == Some(&Recovery::Running {
                connection_came_back: true,
            });
        let next = if retry {
            Recovery::Queued
        } else {
            Recovery::Failed
        };
        self.recoveries.insert(room_id.to_owned(), next);
    }

    /// Without a message in its whole history, the room has nothing to preview
    /// and what it showed is gone for good.
    fn on_finished(&mut self, room_id: &str, found_a_message: bool) {
        self.recoveries.remove(room_id);
        if !found_a_message {
            self.shown.remove(room_id);
        }
    }
}

/// Previews without an event are the local echo and invites, which say nothing
/// about the room's history.
pub(super) fn remember_shown_preview(room_id: &str, preview: &RoomMessageBriefData) {
    if preview.event_id.is_some() {
        PREVIEWS
            .current()
            .lock()
            .shown
            .insert(room_id.to_owned(), preview.clone());
    }
}

/// The preview of a room whose events show none right now. If it had one, that
/// only stays gone once recovering proves it, unless `redacted_event_ids`, the
/// redactions among those events, already do.
pub(super) async fn kept_preview(
    room: &Room,
    room_id: &str,
    redacted_event_ids: &HashSet<OwnedEventId>,
) -> Option<RoomMessageBriefData> {
    let preview = {
        let previews = PREVIEWS.current();
        let mut previews = previews.lock();
        let shown = previews.shown.get(room_id).cloned()?;
        let is_redacted = redacted_event_ids
            .iter()
            .any(|event_id| shown.event_id.as_deref() == Some(event_id.as_str()));
        if is_redacted {
            previews.shown.remove(room_id);
            return None;
        }
        if previews.queue(room_id) {
            RECOVERY_QUEUED.current().notify_one();
        }
        shown
    };
    let sender = UserId::parse(&preview.sender_id).ok()?;
    let is_ignored = room.client().is_user_ignored(&sender).await;
    (!is_ignored).then_some(preview)
}

/// Whether the history holds a message. Stops at the first one, as that is the
/// room's preview whatever came before it.
async fn fetch_until_a_message_shows(room: &Room) -> Result<bool, EventCacheError> {
    let (event_cache, _drop_handles) = room.event_cache().await?;
    loop {
        if event_cache_shows_a_message(room).await {
            return Ok(true);
        }
        let outcome = event_cache
            .pagination()
            .run_backwards_once(RECOVERY_BATCH_SIZE)
            .await?;
        if outcome.reached_start {
            return Ok(event_cache_shows_a_message(room).await);
        }
    }
}

fn spawn_recovery(room: Room, permits: Arc<Semaphore>, tasks: &SessionTasks) {
    tasks.spawn(async move {
        let Ok(_permit) = permits.acquire().await else {
            return;
        };
        let room_id = room.room_id().as_str();
        match fetch_until_a_message_shows(&room).await {
            Ok(found_a_message) => {
                PREVIEWS
                    .current()
                    .lock()
                    .on_finished(room_id, found_a_message);
                push_room_summary_update(room_id).await;
            }
            Err(error) => {
                eprintln!("meteor: recovering the preview of {room_id} failed: {error}");
                PREVIEWS.current().lock().on_failed(room_id);
                RECOVERY_QUEUED.current().notify_one();
            }
        }
    });
}

fn start_queued_recoveries(client: &Client, permits: &Arc<Semaphore>, tasks: &SessionTasks) {
    let queued = PREVIEWS.current().lock().take_queued();
    for room_id in queued {
        let room = RoomId::parse(&room_id)
            .ok()
            .and_then(|parsed| client.get_room(&parsed));
        match room {
            Some(room) => spawn_recovery(room, permits.clone(), tasks),
            None => PREVIEWS.current().lock().on_finished(&room_id, false),
        }
    }
}

/// A recovery lives in memory, so one the app quit during leaves nothing but a
/// room without a preview, which is also all this can go by.
async fn queue_rooms_without_a_preview(client: &Client) {
    for room in client.joined_rooms() {
        if matches!(room.latest_event(), LatestEventValue::None)
            && !event_cache_shows_a_message(&room).await
        {
            PREVIEWS.current().lock().queue(room.room_id().as_str());
        }
    }
}

pub(in crate::client) fn spawn_preview_recovery(client: Arc<Client>, tasks: &SessionTasks) {
    let mut updates = client.room_info_notable_update_receiver();
    let mut sync_recoveries = subscribe_to_sync_recoveries();
    let queued = RECOVERY_QUEUED.current();
    let spawner = tasks.clone();
    tasks.spawn(async move {
        let permits = Arc::new(Semaphore::new(CONCURRENT_RECOVERIES));
        queue_rooms_without_a_preview(&client).await;
        loop {
            start_queued_recoveries(&client, &permits, &spawner);
            tokio::select! {
                update = updates.recv() => match update {
                    Ok(update) => {
                        let erased_latest_event = update
                            .reasons
                            .contains(RoomInfoNotableUpdateReasons::LATEST_EVENT)
                            && client.get_room(&update.room_id).is_some_and(|room| {
                                matches!(room.latest_event(), LatestEventValue::None)
                            });
                        // Building the preview is what starts the recovery,
                        // and replaces the previews of ignored users.
                        if erased_latest_event {
                            request_room_list_refresh();
                        }
                    }
                    Err(RecvError::Lagged(_)) => request_room_list_refresh(),
                    Err(RecvError::Closed) => break,
                },
                () = queued.notified() => {}
                changed = sync_recoveries.changed() => {
                    if changed.is_err() {
                        break;
                    }
                    PREVIEWS.current().lock().on_connection_back();
                }
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::{
        rooms::latest_message::build_last_message,
        session::{
            registry::{self, Session},
            sync::announce_sync_recovery_for_tests,
        },
        testing::homeserver::{ROOM_ID, synced_client},
    };
    use crate::dto::MessagePreviewData;
    use matrix_sdk::ruma::{events::GlobalAccountDataEventType, room_id, serde::Raw};
    use matrix_sdk_base::StateChanges;
    use serde_json::{Value, json};
    use std::sync::atomic::{AtomicUsize, Ordering};

    const SENDER: &str = "@bob:localhost";

    fn message(event_id: &str) -> Value {
        json!({
            "type": "m.room.message",
            "sender": SENDER,
            "event_id": event_id,
            "origin_server_ts": 10,
            "content": { "msgtype": "m.text", "body": "hello" },
        })
    }

    fn reaction(event_id: &str) -> Value {
        json!({
            "type": "m.reaction",
            "sender": SENDER,
            "event_id": event_id,
            "origin_server_ts": 20,
            "content": {
                "m.relates_to": { "rel_type": "m.annotation", "event_id": "$gone", "key": "x" },
            },
        })
    }

    fn redaction_of(event_id: &str) -> Value {
        json!({
            "type": "m.room.redaction",
            "sender": SENDER,
            "event_id": "$redaction",
            "redacts": event_id,
            "origin_server_ts": 30,
            "content": { "redacts": event_id },
        })
    }

    fn nothing_older() -> Value {
        json!({ "chunk": [], "start": "p0" })
    }

    fn page(chunk: Vec<Value>, end: &str) -> Value {
        json!({ "chunk": chunk, "start": "p0", "end": end })
    }

    fn the_room(client: &Client) -> Room {
        match client.get_room(room_id!("!room:localhost")) {
            Some(room) => room,
            None => panic!("the synced room is missing"),
        }
    }

    async fn client_with(timeline: Vec<Value>) -> (Client, Room) {
        let client = synced_client(timeline, nothing_older).await;
        let room = the_room(&client);
        (client, room)
    }

    fn shown(event_id: &str) -> RoomMessageBriefData {
        RoomMessageBriefData {
            event_id: Some(event_id.to_owned()),
            preview: MessagePreviewData::Message,
            timestamp_millis: 10,
            sender_id: SENDER.to_owned(),
            sender_name: SENDER.to_owned(),
            sender_avatar_url: None,
            is_own_message: false,
            is_system: false,
            is_mention: false,
            is_replacement: false,
        }
    }

    fn recovery_of_the_room() -> Option<Recovery> {
        PREVIEWS.current().lock().recoveries.get(ROOM_ID).copied()
    }

    /// What a change of the ignored users does to a room, up to the SDK having
    /// erased its latest event.
    async fn emptied(client: &Client, room: &Room) {
        let mut latest = match client
            .latest_events()
            .await
            .listen_and_subscribe_to_room(room.room_id())
            .await
        {
            Ok(Some(latest)) => latest,
            other => panic!("subscribing to the latest event failed: {other:?}"),
        };
        if let Err(error) = client.event_cache().clear_all_rooms().await {
            panic!("clearing the event caches failed: {error}");
        }
        while !matches!(latest.get().await, LatestEventValue::None) {
            latest.next().await;
        }
        while !matches!(room.latest_event(), LatestEventValue::None) {
            tokio::task::yield_now().await;
        }
    }

    async fn ignore(client: &Client, user_id: &str) {
        let content = json!({
            "type": "m.ignored_user_list",
            "content": { "ignored_users": { user_id: {} } },
        });
        let mut changes = StateChanges::default();
        changes.account_data.insert(
            GlobalAccountDataEventType::IgnoredUserList,
            Raw::from_json(match serde_json::value::to_raw_value(&content) {
                Ok(raw) => raw,
                Err(error) => panic!("the event does not serialize: {error}"),
            }),
        );
        if let Err(error) = client.state_store().save_changes(&changes).await {
            panic!("saving the ignored users failed: {error}");
        }
    }

    #[tokio::test(flavor = "current_thread")]
    async fn an_emptied_room_keeps_the_preview_it_showed() {
        let (client, room) = client_with(vec![message("$message")]).await;
        assert!(build_last_message(&room, ROOM_ID).await.is_some());

        emptied(&client, &room).await;

        let Some(kept) = build_last_message(&room, ROOM_ID).await else {
            panic!("the preview should outlast the event cache");
        };
        assert_eq!(kept.event_id.as_deref(), Some("$message"));
        assert_eq!(recovery_of_the_room(), Some(Recovery::Queued));
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_preview_by_someone_now_ignored_is_not_kept() {
        let (client, room) = client_with(vec![message("$message")]).await;
        assert!(build_last_message(&room, ROOM_ID).await.is_some());

        ignore(&client, SENDER).await;
        emptied(&client, &room).await;

        assert!(build_last_message(&room, ROOM_ID).await.is_none());
        assert_eq!(recovery_of_the_room(), Some(Recovery::Queued));
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_redacted_preview_does_not_come_back_with_the_next_emptying() {
        let (client, room) = client_with(vec![message("$message"), redaction_of("$message")]).await;
        remember_shown_preview(ROOM_ID, &shown("$message"));
        assert!(build_last_message(&room, ROOM_ID).await.is_none());

        emptied(&client, &room).await;

        assert!(build_last_message(&room, ROOM_ID).await.is_none());
        assert_eq!(recovery_of_the_room(), None);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_page_of_hidden_events_leaves_the_preview_in_place() {
        let (_client, room) = client_with(vec![reaction("$reaction")]).await;
        remember_shown_preview(ROOM_ID, &shown("$message"));

        let Some(kept) = build_last_message(&room, ROOM_ID).await else {
            panic!("hidden events prove nothing about the preview");
        };
        assert_eq!(kept.event_id.as_deref(), Some("$message"));
    }

    #[tokio::test(flavor = "current_thread")]
    async fn recovering_fetches_past_pages_of_hidden_events() {
        let pages = AtomicUsize::new(0);
        let client = synced_client(vec![reaction("$newest")], move || {
            match pages.fetch_add(1, Ordering::SeqCst) {
                0 => page(vec![reaction("$newer")], "p1"),
                1 => page(vec![reaction("$older")], "p2"),
                _ => page(vec![message("$found")], "p3"),
            }
        })
        .await;
        let room = the_room(&client);

        assert!(matches!(fetch_until_a_message_shows(&room).await, Ok(true)));

        let Some(brief) = build_last_message(&room, ROOM_ID).await else {
            panic!("the message found should be the preview");
        };
        assert_eq!(brief.event_id.as_deref(), Some("$found"));
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_history_without_messages_ends_the_kept_preview() {
        let (_client, room) = client_with(vec![reaction("$reaction")]).await;
        remember_shown_preview(ROOM_ID, &shown("$message"));
        assert!(build_last_message(&room, ROOM_ID).await.is_some());

        assert!(matches!(
            fetch_until_a_message_shows(&room).await,
            Ok(false)
        ));
        PREVIEWS.current().lock().on_finished(ROOM_ID, false);

        assert!(build_last_message(&room, ROOM_ID).await.is_none());
        assert_eq!(recovery_of_the_room(), None);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_failed_recovery_resumes_once_sync_recovers() {
        let requests = AtomicUsize::new(0);
        let client = Arc::new(
            synced_client(vec![reaction("$reaction")], move || {
                match requests.fetch_add(1, Ordering::SeqCst) {
                    0 => json!({ "chunk": "not a list of events" }),
                    _ => page(vec![message("$found")], "p1"),
                }
            })
            .await,
        );
        let room = the_room(&client);
        remember_shown_preview(ROOM_ID, &shown("$message"));
        let tasks = SessionTasks::new();
        spawn_preview_recovery(client.clone(), &tasks);

        assert!(build_last_message(&room, ROOM_ID).await.is_some());
        while recovery_of_the_room() != Some(Recovery::Failed) {
            tokio::task::yield_now().await;
        }
        let kept = build_last_message(&room, ROOM_ID).await;
        assert_eq!(
            kept.and_then(|preview| preview.event_id).as_deref(),
            Some("$message")
        );

        announce_sync_recovery_for_tests();
        while recovery_of_the_room().is_some() {
            tokio::task::yield_now().await;
        }
        let recovered = build_last_message(&room, ROOM_ID).await;
        assert_eq!(
            recovered.and_then(|preview| preview.event_id).as_deref(),
            Some("$found")
        );
        tasks.end().await;
    }

    #[test]
    fn the_connection_coming_back_during_an_attempt_is_not_lost_on_its_failure() {
        let mut previews = KeptPreviews::default();
        previews.queue(ROOM_ID);
        assert_eq!(previews.take_queued(), [ROOM_ID]);

        previews.on_connection_back();
        previews.on_failed(ROOM_ID);

        assert_eq!(previews.take_queued(), [ROOM_ID]);
    }

    #[test]
    fn a_failed_room_is_not_retried_without_the_connection_coming_back() {
        let mut previews = KeptPreviews::default();
        previews.queue(ROOM_ID);
        previews.take_queued();

        previews.on_failed(ROOM_ID);
        assert!(!previews.queue(ROOM_ID));
        assert!(previews.take_queued().is_empty());

        previews.on_connection_back();
        assert_eq!(previews.take_queued(), [ROOM_ID]);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_preview_stays_with_the_account_that_showed_it() {
        let (client, room) = client_with(vec![message("$message")]).await;
        assert!(build_last_message(&room, ROOM_ID).await.is_some());
        emptied(&client, &room).await;

        let kept = registry::run_in(
            Session::other_for_tests(),
            kept_preview(&room, ROOM_ID, &HashSet::new()),
        )
        .await;

        assert!(kept.is_none());
    }
}
