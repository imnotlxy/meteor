// What Dart and sync ask of the desktop, as the commands and events that
// carry it are issued.

use crate::ffi::{issued_command, test_fixture::two_accounts};
use meteor_matrix::accounts::SyncPolicy;
use meteor_net::RetryWatch;
use serde_json::json;

fn presence(in_front: bool, open_room_id: Option<&str>) -> String {
    json!({
        "shows": true,
        "inFront": in_front,
        "openRoomId": open_room_id,
        "notifiesInFront": false,
        "alertedCalls": [],
        "labels": {
            "open": "Open",
            "markRead": "Mark as read",
            "reply": "Reply",
            "replyPlaceholder": "Write a reply",
        },
    })
    .to_string()
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn the_presence_dart_said_last_counts_whichever_runs_first() {
    let fixture = two_accounts("presence-order", SyncPolicy::ForegroundOnly);
    let manager = &fixture.manager;
    let issue = |args: String| {
        issued_command(
            manager,
            None,
            "desktop_set_presence".to_owned(),
            args,
            Vec::new(),
            RetryWatch::default(),
        )
    };
    let in_front = issue(presence(true, Some("!a:localhost")));
    let away = issue(presence(false, Some("!a:localhost")));

    // Polled first, as the later command may well start first.
    let (away, in_front) = futures_util::future::join(away, in_front).await;

    assert!(away.is_ok() && in_front.is_ok());
    assert!(!super::shell().presence().in_front);
}

/// Each against a notification server of its own, on a session bus
/// `dbus-daemon` starts for it (`meteor_dbus::testing`).
mod in_the_order_issued {
    use super::super::{Ask, Desktop, Issued, Knows, Message, Presence, Shell};
    use crate::ffi::desktop::Line;
    use futures_util::{FutureExt, future::BoxFuture};
    use meteor_dbus::{
        CallLabels, NotifiedCall,
        server::{Notifications, RoomLabels},
        testing::{FakeServer, TestBus},
    };
    use meteor_dto::{
        AccountId, HubError, NotificationActionData, NotificationNewsData, PushNotificationData,
        PushNotificationStatus,
    };
    use std::sync::{Arc, Mutex, PoisonError};

    const ROOM: &str = "!room:localhost";

    fn labels() -> RoomLabels {
        RoomLabels {
            open: "Open".to_owned(),
            mark_read: "Mark as read".to_owned(),
            reply: "Reply".to_owned(),
            reply_placeholder: "Write a reply".to_owned(),
        }
    }

    fn call_labels() -> CallLabels {
        CallLabels {
            open: "Open".to_owned(),
            answer: "Answer".to_owned(),
            decline: "Decline".to_owned(),
        }
    }

    fn presence(in_front: bool, open_room_id: Option<&str>) -> Presence {
        Presence {
            shows: true,
            in_front,
            open_room_id: open_room_id.map(str::to_owned),
            notifies_in_front: true,
            alerted_calls: Vec::new(),
            labels: Some(labels()),
        }
    }

    fn content(event_id: &str, body: &str) -> PushNotificationData {
        let mut data = PushNotificationData::empty(PushNotificationStatus::Event, ROOM, event_id);
        data.title = Some("Room".to_owned());
        data.body = Some(body.to_owned());
        data.sender_id = Some("@ann:localhost".to_owned());
        data.timestamp_millis = Some(5);
        data
    }

    fn told(event_id: &str) -> NotificationNewsData {
        NotificationNewsData {
            action: NotificationActionData::Tell,
            notification: content(event_id, event_id),
        }
    }

    fn message(event_id: &str, body: &str) -> Message {
        Message {
            account_id: None,
            room_id: ROOM.to_owned(),
            room_name: "Room".to_owned(),
            event_id: Some(event_id.to_owned()),
            avatar_url: None,
            avatar_path: None,
            sender_avatar_path: None,
            is_unreadable: false,
            line: Line {
                sender_id: Some("@ann:localhost".to_owned()),
                body: body.to_owned(),
                timestamp_millis: 1,
                event_id: Some(event_id.to_owned()),
            },
        }
    }

    fn call(call_id: &str) -> NotifiedCall {
        NotifiedCall {
            account_id: Some("@me:localhost".to_owned()),
            room_id: ROOM.to_owned(),
            call_id: call_id.to_owned(),
        }
    }

    /// Every event unread, as a test has none read, and the app's say as
    /// the shell has it.
    struct Unread<'a> {
        shell: &'a Shell,
        read: Mutex<Vec<String>>,
    }

    impl Knows for Unread<'_> {
        fn account_id(&self) -> Option<String> {
            Some("account".to_owned())
        }

        fn standing<'a>(
            &'a self,
            _room_id: &'a str,
            event_id: &'a str,
        ) -> BoxFuture<'a, Result<PushNotificationData, HubError>> {
            let is_read = self
                .read
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .iter()
                .any(|read| read == event_id);
            let data = match is_read {
                true => {
                    PushNotificationData::empty(PushNotificationStatus::FilteredOut, ROOM, event_id)
                }
                false => content(event_id, event_id),
            };
            async move { Ok(data) }.boxed()
        }

        fn may_show(&self, room_id: &str, _is_mention: bool) -> bool {
            self.shell.presence().allows(room_id)
        }

        fn picture<'a>(&'a self, _avatar_url: &'a str) -> BoxFuture<'a, Option<String>> {
            async { None }.boxed()
        }

        fn is_first_to_tell<'a>(
            &'a self,
            _room_id: &'a str,
            _event_id: &'a str,
        ) -> BoxFuture<'a, bool> {
            async { true }.boxed()
        }
    }

    struct Rig {
        _bus: TestBus,
        server: FakeServer,
        notifications: Arc<Notifications>,
        shell: Shell,
    }

    impl Rig {
        async fn set_up(name: &str) -> Self {
            let bus = TestBus::start(name);
            let server = FakeServer::start(&bus).await;
            let (notifications, _events) = Notifications::new(bus.bus(), None);
            let notifications = Arc::new(notifications);
            notifications.start().await;
            let shell = Shell::over(Desktop::over(Arc::clone(&notifications), None));
            Self {
                _bus: bus,
                server,
                notifications,
                shell,
            }
        }

        fn knows(&self) -> Unread<'_> {
            Unread {
                shell: &self.shell,
                read: Mutex::default(),
            }
        }

        fn desktop(&self) -> &Desktop {
            match self.shell.started() {
                Ok(desktop) => desktop,
                Err(error) => panic!("no desktop: {}", error.message),
            }
        }

        async fn show(&self, knows: &Unread<'_>, message: Message, issued: Issued) -> bool {
            let ask = Ask {
                room_id: ROOM.to_owned(),
                event_id: message.event_id.clone(),
                message: Some(message),
                standing: None,
                in_place_of_withdrawn: false,
                labels: labels(),
            };
            match self.desktop().rooms.show(knows, ask, issued).await {
                Ok(shown) => shown.shown,
                Err(error) => panic!("not shown: {}", error.message),
            }
        }

        async fn show_call(&self, call_id: &str, issued: Issued) -> bool {
            let shown = self
                .shell
                .show_call(call(call_id), "Bob", "Calling", call_labels(), true, issued)
                .await;
            shown.unwrap_or_else(|error| panic!("no call shown: {}", error.message))
        }

        async fn bodies(&self) -> Vec<String> {
            self.notifications.settled().await;
            self.server
                .received()
                .iter()
                .map(|sent| sent.body.clone())
                .collect()
        }
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn a_room_opened_in_front_loses_its_notification_before_what_comes_after() {
        let rig = Rig::set_up("opened-in-front-first").await;
        let knows = rig.knows();
        let _ = rig
            .shell
            .set_presence(presence(false, None), Issued::now())
            .await;
        assert!(
            rig.show(&knows, message("$one", "one"), Issued::now())
                .await
        );
        let shown = rig.server.arrival(0).await;

        let opened = rig
            .shell
            .set_presence(presence(true, Some(ROOM)), Issued::after_dart());
        let away = rig
            .shell
            .set_presence(presence(false, None), Issued::after_dart());
        let next = rig.show(&knows, message("$two", "two"), Issued::after_dart());
        // Polled last first, as the tasks may start in any order.
        let (shown_next, _, _) = futures_util::future::join3(next, away, opened).await;

        assert!(shown_next);
        assert_eq!(rig.bodies().await, ["one", "two"]);
        assert_eq!(rig.server.closed_ids(), [shown.id]);
        assert!(!rig.shell.presence().in_front);
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn a_call_taken_back_right_after_it_was_shown_stays_taken_back() {
        let rig = Rig::set_up("call-shown-taken-back").await;
        let shown = rig.show_call("$ring", Issued::after_dart());
        let taken_back = rig.shell.close_call("$ring", Issued::after_dart());

        let (taken_back, _) = futures_util::future::join(taken_back, shown).await;

        assert!(taken_back.is_ok());
        rig.notifications.settled().await;
        let closed = rig.server.closed_ids();
        let left_up: Vec<u32> = rig
            .server
            .received()
            .iter()
            .map(|sent| sent.id)
            .filter(|id| !closed.contains(id))
            .collect();
        assert!(left_up.is_empty());
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn what_sync_told_of_before_the_app_said_anything_shows_once_it_did() {
        let rig = Rig::set_up("told-before-ready").await;
        let knows = rig.knows();
        let account = AccountId::new("account");

        rig.shell
            .tell(&knows, &account, &told("$early"), Issued::now())
            .await;
        assert!(rig.bodies().await.is_empty());
        let kept = rig
            .shell
            .set_presence(presence(false, None), Issued::now())
            .await;
        for (account, news) in &kept {
            rig.shell.tell(&knows, account, news, Issued::now()).await;
        }

        assert_eq!(rig.bodies().await, ["$early"]);
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn what_sync_told_of_before_the_desktop_started_is_kept() {
        let shell = Shell::new();
        let knows = Unread {
            shell: &shell,
            read: Mutex::default(),
        };
        let account = AccountId::new("account");

        shell
            .tell(&knows, &account, &told("$early"), Issued::now())
            .await;
        let _ = shell
            .set_presence(presence(false, None), Issued::now())
            .await;

        let kept = shell.kept.lock().unwrap_or_else(PoisonError::into_inner);
        let events: Vec<&str> = kept
            .iter()
            .map(|(_, news)| news.notification.event_id.as_str())
            .collect();
        assert_eq!(events, ["$early"]);
    }

    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn a_read_while_it_was_kept_leaves_nothing_to_show() {
        let rig = Rig::set_up("kept-then-read").await;
        let knows = rig.knows();
        let account = AccountId::new("account");
        rig.shell
            .tell(&knows, &account, &told("$early"), Issued::now())
            .await;

        knows
            .read
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push("$early".to_owned());
        let kept = rig
            .shell
            .set_presence(presence(false, None), Issued::now())
            .await;
        for (account, news) in &kept {
            rig.shell.tell(&knows, account, news, Issued::now()).await;
        }

        assert_eq!(kept.len(), 1);
        assert!(rig.bodies().await.is_empty());
    }

    /// After a hot restart: the new interface shows the call that still
    /// rings, before the take-back of the old one's got to the server.
    #[tokio::test(crate = "meteor_net::testing::scoped")]
    async fn a_call_shown_again_after_a_hot_restart_stays_up() {
        let rig = Rig::set_up("hot-restart-call").await;
        let _ = rig
            .shell
            .set_presence(presence(false, None), Issued::now())
            .await;
        assert!(rig.show_call("$ring", Issued::now()).await);
        let before = rig.server.arrival(0).await;

        let taking_back = rig.desktop().take_back_calls_now();
        let shown_again = rig.show_call("$ring", Issued::now());
        let (shown_again, ()) = futures_util::future::join(shown_again, taking_back).await;

        assert!(shown_again);
        let again = rig.server.arrival(1).await;
        rig.notifications.settled().await;
        assert_eq!(again.replaces_id, 0);
        assert_eq!(rig.server.closed_ids(), [before.id]);
    }
}
