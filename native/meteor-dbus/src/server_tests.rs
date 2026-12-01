// On a session bus `dbus-daemon` starts for each test, see `crate::testing`.

use super::{Event, Notifications, RoomLabels};
use crate::{
    Bus, CallLabels, CallPress, CallPressed, Image, NotifiedCall, Record,
    testing::{FakeServer, Gate, Received, TestBus},
};
use std::sync::Arc;
use tokio::{sync::mpsc::UnboundedReceiver, task::JoinHandle};

const ROOM_A: &str = "!a:localhost";
const ROOM_B: &str = "!b:localhost";
const ACCOUNT: &str = "@me:localhost";

/// A question of which server answered, held back by a test.
#[derive(Clone)]
pub(super) struct HeldQuestion {
    pub(super) asked: Gate,
    pub(super) released: Gate,
}

fn labels() -> RoomLabels {
    RoomLabels {
        open: "打开".to_owned(),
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

fn call(call_id: &str, account: &str) -> NotifiedCall {
    NotifiedCall {
        account_id: Some(account.to_owned()),
        room_id: ROOM_B.to_owned(),
        call_id: call_id.to_owned(),
    }
}

/// The app's side of a test: its notifications and what the user did with
/// them so far.
struct App {
    notifications: Arc<Notifications>,
    events: UnboundedReceiver<Event>,
}

impl App {
    fn on(bus: Bus, record: Option<Record>) -> Self {
        let (notifications, events) = Notifications::new(bus, record);
        Self {
            notifications: Arc::new(notifications),
            events,
        }
    }

    async fn started(bus: &TestBus) -> Self {
        let app = Self::on(bus.bus(), None);
        app.notifications.start().await;
        app
    }

    async fn show(&self, room_id: &str) {
        self.show_saying(room_id, "hello").await;
    }

    async fn show_saying(&self, room_id: &str, body: &str) {
        self.notifications
            .show(room_id, "Room", body, labels(), None, false)
            .await;
    }

    /// A show that goes on while the test does something else.
    fn showing(&self, room_id: &'static str, body: &'static str) -> JoinHandle<()> {
        let notifications = Arc::clone(&self.notifications);
        tokio::spawn(async move {
            notifications
                .show(room_id, "Room", body, labels(), None, false)
                .await;
        })
    }

    async fn show_call(&self, call_id: &str) {
        self.show_call_of(call_id, ACCOUNT, true).await;
    }

    async fn show_call_of(&self, call_id: &str, account: &str, rings_here: bool) {
        self.notifications
            .show_call(
                call(call_id, account),
                "Bob",
                "Incoming voice call",
                call_labels(),
                rings_here,
            )
            .await;
    }

    fn showing_call(&self, call_id: &'static str) -> JoinHandle<()> {
        let notifications = Arc::clone(&self.notifications);
        tokio::spawn(async move {
            notifications
                .show_call(
                    call(call_id, ACCOUNT),
                    "Bob",
                    "Incoming voice call",
                    call_labels(),
                    true,
                )
                .await;
        })
    }

    /// What the user did since this was last asked, once everything the
    /// server sent so far is taken in.
    async fn events(&mut self) -> Vec<Event> {
        self.notifications.settled().await;
        std::iter::from_fn(|| self.events.try_recv().ok()).collect()
    }

    async fn opened_rooms(&mut self) -> Vec<String> {
        let events = self.events().await;
        events
            .into_iter()
            .filter_map(|event| match event {
                Event::Opened { room_id } => Some(room_id),
                _ => None,
            })
            .collect()
    }

    /// The presses on calls since this was last asked, as `press call token`.
    async fn call_events(&mut self) -> Vec<String> {
        self.pressed_calls().await.iter().map(described).collect()
    }

    async fn pressed_calls(&mut self) -> Vec<CallPressed> {
        let events = self.events().await;
        events
            .into_iter()
            .filter_map(|event| match event {
                Event::Call(pressed) => Some(pressed),
                _ => None,
            })
            .collect()
    }
}

fn described(pressed: &CallPressed) -> String {
    let press = match pressed.press {
        CallPress::Open => "open",
        CallPress::Answer => "answer",
        CallPress::Decline => "decline",
    };
    match (&pressed.activation_token, pressed.press) {
        (_, CallPress::Decline) => format!("{press} {}", pressed.call.call_id),
        (token, _) => format!(
            "{press} {} {}",
            pressed.call.call_id,
            token.as_deref().unwrap_or("null")
        ),
    }
}

async fn done(task: JoinHandle<()>) {
    if let Err(error) = task.await {
        panic!("the show did not finish: {error}");
    }
}

fn only(received: &[Arc<Received>]) -> Arc<Received> {
    match received {
        [one] => Arc::clone(one),
        other => panic!("expected one notification, got {}", other.len()),
    }
}

fn bodies(server: &FakeServer) -> Vec<String> {
    server
        .received()
        .iter()
        .map(|sent| sent.body.clone())
        .collect()
}

fn ids(server: &FakeServer) -> Vec<u32> {
    server.received().iter().map(|sent| sent.id).collect()
}

/// Presses `action` of notification `id`, which the server then closes, as
/// real servers do.
async fn press(server: &FakeServer, id: u32, action: &str, token: Option<&str>) {
    if let Some(token) = token {
        server.activation_token(id, token).await;
    }
    server.invoke(id, action).await;
    server.expire(id).await;
}

/// Replaces `server` by a new one that counts IDs from the start, and
/// returns once the app knows.
async fn restart(bus: &TestBus, app: &App, server: FakeServer) -> FakeServer {
    server.stop().await;
    let next = FakeServer::start(bus).await;
    app.notifications.settled().await;
    next
}

mod with_a_notification_server {
    use super::*;

    async fn set_up(name: &str) -> (TestBus, FakeServer, App) {
        let bus = TestBus::start(name);
        let server = FakeServer::start(&bus).await;
        let app = App::started(&bus).await;
        (bus, server, app)
    }

    #[tokio::test]
    async fn identifies_the_app_and_the_kind_of_notification() {
        let (_bus, server, app) = set_up("identifies").await;
        app.show_saying(ROOM_A, "hi there").await;

        let sent = only(&server.received());
        assert_eq!(sent.app_name, "Meteor");
        assert_eq!(sent.app_icon, "cc.lxy.meteor");
        assert_eq!(sent.summary, "Room");
        assert_eq!(sent.body, "hi there");
        assert_eq!(
            sent.actions,
            ["default", "打开", "mark-read", "Mark as read"]
        );
        assert_eq!(sent.expire_timeout, -1);
        assert_eq!(sent.hint_names(), ["category", "desktop-entry"]);
        assert_eq!(
            sent.string_hint("desktop-entry").as_deref(),
            Some("cc.lxy.meteor")
        );
        assert_eq!(sent.string_hint("category").as_deref(), Some("im.received"));
    }

    #[tokio::test]
    async fn sends_an_image_as_raw_rgba_rows() {
        let (_bus, server, app) = set_up("image").await;
        let pixels: Vec<u8> = (0..2 * 3 * 4).collect();
        let image = Image {
            width: 2,
            height: 3,
            rgba: pixels.clone(),
        };
        app.notifications
            .show(ROOM_A, "Room", "hello", labels(), Some(image), false)
            .await;

        let sent = only(&server.received());
        assert_eq!(sent.image(), Some((2, 3, 8, true, 8, 4, pixels)));
    }

    #[tokio::test]
    async fn a_new_message_replaces_the_one_of_the_same_room_only() {
        let (_bus, server, app) = set_up("replaces").await;
        app.show(ROOM_A).await;
        app.show(ROOM_B).await;
        app.show(ROOM_A).await;

        let received = server.received();
        let [first, other, second] = received.as_slice() else {
            panic!("expected three notifications");
        };
        assert_eq!(first.replaces_id, 0);
        assert_eq!(other.replaces_id, 0);
        assert_eq!(second.replaces_id, first.id);
    }

    #[tokio::test]
    async fn does_not_replace_a_notification_that_is_gone() {
        let (_bus, server, app) = set_up("gone").await;
        app.show(ROOM_A).await;
        server.expire(only(&server.received()).id).await;
        app.notifications.settled().await;
        app.show(ROOM_A).await;

        assert_eq!(server.received()[1].replaces_id, 0);
    }

    #[tokio::test]
    async fn a_click_opens_the_room_of_that_notification() {
        let (_bus, server, mut app) = set_up("click").await;
        app.show(ROOM_A).await;
        app.show(ROOM_B).await;

        server.click(server.received()[1].id).await;

        assert_eq!(app.opened_rooms().await, [ROOM_B]);
    }

    #[tokio::test]
    async fn ignores_clicks_on_notifications_of_other_apps() {
        let (_bus, server, mut app) = set_up("other-apps").await;
        app.show(ROOM_A).await;

        server.click(only(&server.received()).id + 1).await;

        assert!(app.opened_rooms().await.is_empty());
    }

    #[tokio::test]
    async fn a_restarted_server_reusing_an_id_opens_the_right_room() {
        let (bus, server, mut app) = set_up("reused-id").await;
        app.show(ROOM_A).await;
        let old_id = only(&server.received()).id;

        let server = restart(&bus, &app, server).await;
        app.show(ROOM_B).await;
        let new_notification = only(&server.received());
        assert_eq!(new_notification.id, old_id);
        assert_eq!(new_notification.replaces_id, 0);

        server.click(new_notification.id).await;
        assert_eq!(app.opened_rooms().await, [ROOM_B]);
    }

    #[tokio::test]
    async fn never_replaces_an_id_of_the_server_before_a_restart() {
        let (bus, server, app) = set_up("never-replaces").await;
        app.show(ROOM_A).await;

        let server = restart(&bus, &app, server).await;
        app.show(ROOM_A).await;

        assert_eq!(only(&server.received()).replaces_id, 0);
    }

    #[tokio::test]
    async fn drops_the_answer_of_a_server_that_has_gone() {
        let (bus, server, app) = set_up("answer-of-gone").await;
        let gate = server.hold_replies();
        let shown = app.showing(ROOM_A, "hello");
        let sent = server.arrival(0).await;

        server.resign().await;
        let next = FakeServer::start(&bus).await;
        app.notifications.settled().await;
        gate.cancel();
        done(shown).await;

        app.show(ROOM_A).await;
        assert_eq!(only(&next.received()).replaces_id, 0);
        assert!(next.closed_ids().is_empty());
        assert_eq!(only(&next.received()).id, sent.id);
    }

    #[tokio::test]
    async fn ignores_signals_of_anyone_but_the_server() {
        let (bus, server, mut app) = set_up("impostor").await;
        app.show(ROOM_A).await;
        let impostor = FakeServer::impostor(&bus).await;
        let id = only(&server.received()).id;

        impostor.click(id).await;
        server.expire(id).await;

        assert!(app.opened_rooms().await.is_empty());
    }

    #[tokio::test]
    async fn a_later_message_waits_for_the_id_of_the_one_on_its_way() {
        let (_bus, server, app) = set_up("waits-for-id").await;
        let gate = server.hold_replies();
        let first = app.showing(ROOM_A, "first");
        server.arrival(0).await;

        app.show_saying(ROOM_A, "second").await;
        app.show_saying(ROOM_A, "third").await;
        assert_eq!(server.received().len(), 1);
        server.answer_at_once();
        gate.cancel();
        done(first).await;
        server.arrival(1).await;

        let received = server.received();
        let bodies: Vec<&str> = received.iter().map(|sent| sent.body.as_str()).collect();
        assert_eq!(bodies, ["first", "third"]);
        assert_eq!(received[1].replaces_id, received[0].id);
    }

    #[tokio::test]
    async fn a_room_closed_as_its_next_message_is_about_to_go_gets_nothing_more() {
        let (_bus, server, app) = set_up("closed-before-next").await;
        let gate = server.hold_replies();
        let first = app.showing(ROOM_A, "first");
        let sent = server.arrival(0).await;
        app.show_saying(ROOM_A, "second").await;
        let held = app.notifications.hold_next_send();
        server.answer_at_once();
        gate.cancel();
        held.asked.cancelled().await;

        app.notifications.close(ROOM_A).await;
        held.released.cancel();
        done(first).await;
        app.show_saying(ROOM_B, "other room").await;

        assert_eq!(bodies(&server), ["first", "other room"]);
        assert_eq!(server.closed_ids(), [sent.id]);
    }

    #[tokio::test]
    async fn a_room_closed_before_the_answer_does_not_stay_up() {
        let (_bus, server, mut app) = set_up("closed-before-answer").await;
        let gate = server.hold_replies();
        let shown = app.showing(ROOM_A, "hello");
        let sent = server.arrival(0).await;

        app.notifications.close(ROOM_A).await;
        server.click(sent.id).await;
        app.notifications.settled().await;
        gate.cancel();
        done(shown).await;

        assert_eq!(server.close(0).await, sent.id);
        assert!(app.opened_rooms().await.is_empty());
    }

    #[tokio::test]
    async fn closes_a_room_or_all_rooms_it_has_a_notification_for() {
        let (_bus, server, app) = set_up("closes").await;
        app.show(ROOM_A).await;
        app.show(ROOM_B).await;
        let shown = ids(&server);
        let [id_a, id_b] = shown.as_slice() else {
            panic!("expected two notifications");
        };

        app.notifications.close(ROOM_A).await;
        app.notifications.close("!unknown:localhost").await;
        assert_eq!(server.closed_ids(), [*id_a]);

        app.notifications.close_all().await;
        assert_eq!(server.closed_ids(), [*id_a, *id_b]);
    }

    #[tokio::test]
    async fn offers_to_reply_where_the_server_declares_inline_replies() {
        let (_bus, server, mut app) = set_up("inline-reply").await;
        server.declare(&["actions", "inline-reply"]);
        app.show(ROOM_A).await;

        let sent = only(&server.received());
        assert_eq!(
            sent.actions,
            [
                "default",
                "打开",
                "mark-read",
                "Mark as read",
                "inline-reply",
                "Reply"
            ]
        );
        assert_eq!(
            sent.string_hint("x-kde-reply-placeholder-text").as_deref(),
            Some("Write a reply")
        );
        assert_eq!(
            sent.string_hint("x-kde-reply-submit-button-text")
                .as_deref(),
            Some("Reply")
        );

        server.reply(sent.id, "On my way").await;
        server.invoke(sent.id, "mark-read").await;
        server.dismiss(sent.id).await;
        assert_eq!(
            app.events().await,
            [
                Event::Replied {
                    room_id: ROOM_A.to_owned(),
                    text: "On my way".to_owned()
                },
                Event::MarkedRead {
                    room_id: ROOM_A.to_owned()
                },
                Event::Dismissed {
                    room_id: ROOM_A.to_owned()
                },
            ]
        );
    }

    #[tokio::test]
    async fn a_server_that_declares_no_inline_replies_gets_no_reply_field() {
        let (_bus, server, app) = set_up("no-inline-reply").await;
        server.declare(&["actions", "body", "body-markup"]);
        app.show(ROOM_A).await;

        let sent = only(&server.received());
        assert_eq!(
            sent.actions,
            ["default", "打开", "mark-read", "Mark as read"]
        );
        assert_eq!(sent.hint_names(), ["category", "desktop-entry"]);
    }

    #[tokio::test]
    async fn a_change_to_what_was_told_of_asks_for_no_sound() {
        let (_bus, server, app) = set_up("silently").await;
        app.notifications
            .show(ROOM_A, "Room", "hello", labels(), None, true)
            .await;

        assert_eq!(
            only(&server.received()).bool_hint("suppress-sound"),
            Some(true)
        );
    }

    mod of_a_call {
        use super::*;

        #[tokio::test]
        async fn has_labelled_buttons_to_answer_and_decline_and_stays_up() {
            let (_bus, server, app) = set_up("call-buttons").await;
            app.show_call("$ring").await;

            let sent = only(&server.received());
            assert_eq!(sent.summary, "Bob");
            assert_eq!(sent.body, "Incoming voice call");
            assert_eq!(
                sent.actions,
                [
                    "default",
                    "Open",
                    "call-decline",
                    "Decline",
                    "call-accept",
                    "Answer"
                ]
            );
            assert_eq!(sent.expire_timeout, 0);
            assert_eq!(
                sent.hint_names(),
                ["category", "desktop-entry", "suppress-sound", "urgency"]
            );
            assert_eq!(
                sent.string_hint("desktop-entry").as_deref(),
                Some("cc.lxy.meteor")
            );
            assert_eq!(
                sent.string_hint("category").as_deref(),
                Some("call.incoming")
            );
            assert_eq!(sent.byte_hint("urgency"), Some(2));
            assert_eq!(sent.bool_hint("suppress-sound"), Some(true));
        }

        #[tokio::test]
        async fn leaves_the_sound_to_the_server_when_the_app_does_not_ring() {
            let (_bus, server, app) = set_up("call-sound").await;
            app.show_call_of("$ring", ACCOUNT, false).await;

            assert!(
                !only(&server.received())
                    .hint_names()
                    .contains(&"suppress-sound")
            );
        }

        #[tokio::test]
        async fn the_buttons_answer_and_decline_with_the_activation_token() {
            let (_bus, server, mut app) = set_up("call-presses").await;
            app.show_call("$one").await;
            app.show_call("$two").await;
            let shown = ids(&server);
            let [one, two] = shown.as_slice() else {
                panic!("expected two notifications");
            };

            press(&server, *two, "call-accept", Some("token-2")).await;
            press(&server, *one, "call-decline", Some("token-1")).await;

            let events = app.events().await;
            let presses: Vec<String> = events
                .iter()
                .filter_map(|event| match event {
                    Event::Call(pressed) => Some(described(pressed)),
                    _ => None,
                })
                .collect();
            assert_eq!(presses, ["answer $two token-2", "decline $one"]);
            assert!(
                !events
                    .iter()
                    .any(|event| matches!(event, Event::Opened { .. }))
            );
        }

        #[tokio::test]
        async fn a_click_on_the_notification_opens_the_app() {
            let (_bus, server, mut app) = set_up("call-click").await;
            app.show_call("$ring").await;

            press(&server, only(&server.received()).id, "default", None).await;

            let events = app.events().await;
            let [Event::Call(pressed)] = events.as_slice() else {
                panic!("expected one press, got {events:?}");
            };
            assert_eq!(described(pressed), "open $ring null");
        }

        #[tokio::test]
        async fn a_room_and_a_call_of_the_same_id_are_told_apart() {
            let (_bus, server, mut app) = set_up("call-and-room").await;
            app.show(ROOM_A).await;
            app.show_call(ROOM_A).await;
            let received = server.received();
            let [room, call] = received.as_slice() else {
                panic!("expected two notifications");
            };
            assert_eq!(call.replaces_id, 0);

            press(&server, call.id, "default", None).await;
            server.click(room.id).await;

            let events = app.events().await;
            let [Event::Call(pressed), Event::Opened { room_id }] = events.as_slice() else {
                panic!("expected a press and a click, got {events:?}");
            };
            assert_eq!(described(pressed), format!("open {ROOM_A} null"));
            assert_eq!(room_id, ROOM_A);
        }

        #[tokio::test]
        async fn is_taken_back_once_the_call_stops_ringing() {
            let (_bus, server, mut app) = set_up("call-taken-back").await;
            app.show_call("$ring").await;
            let call = only(&server.received());

            app.notifications.close_call("$ring").await;
            assert_eq!(server.close(0).await, call.id);
            assert_eq!(server.closed_ids(), [call.id]);

            server.invoke(call.id, "call-accept").await;
            server.expire(call.id).await;
            assert!(app.call_events().await.is_empty());
        }

        #[tokio::test]
        async fn a_press_the_server_sent_before_it_heard_of_the_take_back_still_counts_with_the_account_and_room_of_the_call()
         {
            let (_bus, server, mut app) = set_up("call-press-before-take-back").await;
            server.tell_closes(false);
            app.show_call_of("$ring", "@other:x", true).await;
            let shown = only(&server.received());
            app.notifications.close_call("$ring").await;

            // The server closes what was pressed, which also tells it closed.
            press(&server, shown.id, "call-accept", None).await;
            let pressed = app.pressed_calls().await;
            let [first] = pressed.as_slice() else {
                panic!("expected one press, got {pressed:?}");
            };
            assert_eq!(described(first), "answer $ring null");
            assert_eq!(first.call, call("$ring", "@other:x"));

            press(&server, shown.id, "call-accept", None).await;
            assert!(app.call_events().await.is_empty());
        }

        #[tokio::test]
        async fn a_press_that_comes_in_before_the_answer_naming_its_notification_counts_once_the_answer_is_in()
         {
            let (_bus, server, mut app) = set_up("early-press").await;
            let gate = server.hold_replies();
            let showing = app.showing_call("$ring");
            let shown = server.arrival(0).await;

            server.invoke(shown.id, "call-decline").await;
            assert!(app.call_events().await.is_empty());
            gate.cancel();
            done(showing).await;

            assert_eq!(app.call_events().await, ["decline $ring"]);
        }

        #[tokio::test]
        async fn a_press_on_a_notification_of_none_of_the_answers_that_were_due_does_not_count_for_one_shown_later()
         {
            let (_bus, server, mut app) = set_up("press-of-none").await;
            server.invoke(1, "call-decline").await;
            app.notifications.settled().await;
            let gate = server.hold_replies();
            let showing = app.showing_call("$one");
            server.arrival(0).await;
            server.invoke(2, "call-decline").await;
            app.notifications.settled().await;
            gate.cancel();
            done(showing).await;
            server.answer_at_once();

            app.show_call("$two").await;
            assert_eq!(ids(&server), [1, 2]);

            assert!(app.call_events().await.is_empty());
        }

        #[tokio::test]
        async fn presses_on_notifications_not_of_this_app_while_an_answer_is_due_are_let_go_once_it_is_in()
         {
            let (_bus, server, mut app) = set_up("presses-let-go").await;
            let gate = server.hold_replies();
            let showing = app.showing_call("$ring");
            server.arrival(0).await;
            for id in 100..150 {
                server.invoke(id, "call-decline").await;
            }
            app.notifications.settled().await;
            assert_eq!(app.notifications.early_action_count(), 50);

            gate.cancel();
            done(showing).await;

            assert_eq!(app.notifications.early_action_count(), 0);
            assert!(app.call_events().await.is_empty());
        }

        #[tokio::test]
        async fn nothing_waits_for_an_answer_while_the_server_is_asked_what_it_can_do() {
            let (_bus, server, mut app) = set_up("asked-what-it-can-do").await;
            let gate = server.hold_capabilities();
            let showing = app.showing_call("$ring");
            server.asked_what_it_can_do(1).await;

            server.invoke(1, "call-decline").await;
            app.notifications.settled().await;
            assert_eq!(app.notifications.early_action_count(), 0);

            gate.cancel();
            done(showing).await;
            assert_eq!(only(&server.received()).id, 1);
            assert!(app.call_events().await.is_empty());
        }

        #[tokio::test]
        async fn the_account_changing_ends_the_wait_for_an_answer_that_may_never_come() {
            let (_bus, server, app) = set_up("account-changing").await;
            let gate = server.hold_replies();
            let showing = app.showing_call("$ring");
            server.arrival(0).await;
            server.invoke(100, "call-decline").await;
            app.notifications.settled().await;

            app.notifications.close_all().await;
            assert_eq!(app.notifications.early_action_count(), 0);
            server.invoke(101, "call-decline").await;
            app.notifications.settled().await;
            assert_eq!(app.notifications.early_action_count(), 0);

            gate.cancel();
            done(showing).await;
            let shown = only(&server.received()).id;
            assert_eq!(server.close(0).await, shown);
            assert_eq!(server.closed_ids(), [shown]);
        }

        #[tokio::test]
        async fn the_last_answer_due_failing_lets_go_of_the_presses_kept_for_it() {
            let (_bus, server, app) = set_up("answer-failing").await;
            app.show_call("$first").await;
            let gate = server.hold_replies();
            server.refuse(true);
            let showing = app.showing_call("$ring");
            server.arrival(1).await;
            server.invoke(100, "call-decline").await;
            app.notifications.settled().await;
            assert_eq!(app.notifications.early_action_count(), 1);

            gate.cancel();
            done(showing).await;

            assert_eq!(app.notifications.early_action_count(), 0);
        }

        #[tokio::test]
        async fn answers_coming_in_the_other_order_each_take_their_own_press() {
            let (_bus, server, mut app) = set_up("other-order").await;
            let first_gate = server.hold_replies();
            let showing_one = app.showing_call("$one");
            let one = server.arrival(0).await;
            let second_gate = server.hold_replies();
            let showing_two = app.showing_call("$two");
            let two = server.arrival(1).await;
            server.invoke(one.id, "call-decline").await;
            server.invoke(two.id, "call-accept").await;
            app.notifications.settled().await;

            second_gate.cancel();
            done(showing_two).await;
            assert_eq!(app.call_events().await, ["answer $two null"]);
            assert_eq!(app.notifications.early_action_count(), 1);

            first_gate.cancel();
            done(showing_one).await;
            assert_eq!(app.call_events().await, ["decline $one"]);
        }

        #[tokio::test]
        async fn a_click_its_token_and_the_close_all_before_the_answer_act_once_with_the_token() {
            let (_bus, server, mut app) = set_up("all-before-answer").await;
            let gate = server.hold_replies();
            let showing = app.showing_call("$ring");
            let shown = server.arrival(0).await;
            press(&server, shown.id, "call-accept", Some("token-1")).await;
            app.notifications.settled().await;
            assert_eq!(app.notifications.early_action_count(), 1);

            gate.cancel();
            done(showing).await;

            assert_eq!(app.call_events().await, ["answer $ring token-1"]);
            // The close came first as well, so nothing is left to take back.
            app.notifications.close_call("$ring").await;
            assert!(server.closed_ids().is_empty());
        }

        #[tokio::test]
        async fn a_press_after_the_close_both_before_the_answer_does_not_count() {
            let (_bus, server, mut app) = set_up("press-after-close").await;
            let gate = server.hold_replies();
            let showing = app.showing_call("$ring");
            let shown = server.arrival(0).await;
            server.expire(shown.id).await;
            server.invoke(shown.id, "call-decline").await;
            app.notifications.settled().await;

            gate.cancel();
            done(showing).await;

            assert!(app.call_events().await.is_empty());
        }

        #[tokio::test]
        async fn a_close_of_a_notification_of_none_of_the_answers_that_were_due_does_not_close_one_shown_later()
         {
            let (_bus, server, app) = set_up("close-of-none").await;
            let gate = server.hold_replies();
            let showing = app.showing_call("$one");
            server.arrival(0).await;
            server.expire(2).await;
            app.notifications.settled().await;
            gate.cancel();
            done(showing).await;
            server.answer_at_once();

            app.show_call("$two").await;
            assert_eq!(ids(&server), [1, 2]);
            app.notifications.close_call("$two").await;

            assert_eq!(server.closed_ids(), [2]);
        }

        #[tokio::test]
        async fn a_press_and_the_close_that_come_while_the_app_asks_which_server_answered_act_once_the_answer_is_in()
         {
            let (_bus, server, mut app) = set_up("asks-which-server").await;
            let held = HeldQuestion {
                asked: Gate::new(),
                released: Gate::new(),
            };
            let (asked, released) = (held.asked.clone(), held.released.clone());
            *app.notifications
                .inner
                .held_server_question
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(held);
            let showing = app.showing_call("$ring");
            asked.cancelled().await;

            press(&server, only(&server.received()).id, "call-decline", None).await;
            app.notifications.settled().await;
            released.cancel();
            done(showing).await;

            assert_eq!(app.call_events().await, ["decline $ring"]);
            app.notifications.close_call("$ring").await;
            assert!(server.closed_ids().is_empty());
        }

        #[tokio::test]
        async fn a_press_kept_for_one_taken_back_before_the_answer_still_reaches_the_handlers() {
            let (_bus, server, mut app) = set_up("press-kept").await;
            let gate = server.hold_replies();
            let showing = app.showing_call("$ring");
            let shown = server.arrival(0).await;
            server.invoke(shown.id, "call-decline").await;
            app.notifications.settled().await;
            app.notifications.close_call("$ring").await;

            gate.cancel();
            done(showing).await;

            assert_eq!(app.call_events().await, ["decline $ring"]);
            assert_eq!(server.close(0).await, shown.id);
            assert_eq!(server.closed_ids(), [shown.id]);
        }

        #[tokio::test]
        async fn a_press_kept_for_a_server_that_went_does_not_reach_a_notification_of_the_next_one_under_the_same_id()
         {
            let (bus, server, mut app) = set_up("press-for-gone-server").await;
            let _gate = server.hold_replies();
            let _showing = app.showing_call("$old");
            let old = server.arrival(0).await;
            server.invoke(old.id, "call-decline").await;
            app.notifications.settled().await;

            let server = restart(&bus, &app, server).await;
            app.show_call("$new").await;
            assert_eq!(only(&server.received()).id, old.id);

            assert!(app.call_events().await.is_empty());
        }

        #[tokio::test]
        async fn one_taken_back_on_its_way_does_not_stay_up() {
            let (_bus, server, app) = set_up("taken-back-on-its-way").await;
            let gate = server.hold_replies();
            let showing = app.showing_call("$ring");
            server.arrival(0).await;

            app.notifications.close_call("$ring").await;
            gate.cancel();
            done(showing).await;

            assert_eq!(server.close(0).await, only(&server.received()).id);
        }

        #[tokio::test]
        async fn a_press_on_one_taken_back_on_its_way_which_the_server_has_not_closed_yet_reaches_the_handlers_as_it_names_its_account()
         {
            let (_bus, server, mut app) = set_up("press-on-taken-back").await;
            server.tell_closes(false);
            let gate = server.hold_replies();
            let showing = app.showing_call("$ring");
            server.arrival(0).await;

            app.notifications.close_call("$ring").await;
            gate.cancel();
            done(showing).await;
            server.close(0).await;

            server
                .invoke(only(&server.received()).id, "call-decline")
                .await;
            let pressed = app.pressed_calls().await;
            let [press] = pressed.as_slice() else {
                panic!("expected one press, got {pressed:?}");
            };
            assert_eq!(described(press), "decline $ring");
            assert_eq!(press.call.account_id.as_deref(), Some(ACCOUNT));
        }
    }
}

mod of_calls_left_up_by_an_earlier_run {
    use super::*;

    struct Runs {
        bus: TestBus,
        server: FakeServer,
        record: Record,
    }

    impl Runs {
        async fn set_up(name: &str) -> Self {
            let bus = TestBus::start(name);
            let server = FakeServer::start(&bus).await;
            let record = Record::at(bus.dir().join("call_notifications.json"));
            Self {
                bus,
                server,
                record,
            }
        }

        /// A run of the app, as a hot restart starts one: a new connection,
        /// the same record.
        async fn run(&self) -> App {
            let app = App::on(self.bus.bus(), Some(self.record.clone()));
            app.notifications.start().await;
            app
        }

        fn entries(&self) -> Vec<String> {
            std::fs::read(self.bus.dir().join("call_notifications.json"))
                .ok()
                .and_then(|bytes| serde_json::from_slice(&bytes).ok())
                .unwrap_or_default()
        }

        /// Returns once the record holds `count` entries.
        async fn written(&self, count: usize) {
            while self.entries().len() != count {
                tokio::task::yield_now().await;
            }
        }

        async fn leave_call_up(&self, run: &App, call_id: &str) -> u32 {
            let before = self.entries().len();
            run.show_call(call_id).await;
            self.written(before + 1).await;
            match self.server.received().last() {
                Some(sent) => sent.id,
                None => panic!("no notification of the call"),
            }
        }
    }

    #[tokio::test]
    async fn are_taken_back_by_the_next_run() {
        let runs = Runs::set_up("leftovers-taken-back").await;
        let earlier = runs.run().await;
        let left = runs.leave_call_up(&earlier, "$ring").await;
        assert!(runs.server.closed_ids().is_empty());

        let _next = runs.run().await;

        assert_eq!(runs.server.close(0).await, left);
        runs.written(0).await;
    }

    #[tokio::test]
    async fn are_written_down_only_while_up_and_only_for_calls() {
        let runs = Runs::set_up("leftovers-written").await;
        let earlier = runs.run().await;
        earlier.show(ROOM_A).await;
        runs.leave_call_up(&earlier, "$ring").await;
        assert_eq!(runs.entries().len(), 1);

        earlier.notifications.close_call("$ring").await;
        runs.written(0).await;

        let closed_call = match runs.server.received().last() {
            Some(sent) => sent.id,
            None => panic!("no notification of the call"),
        };
        let next = runs.run().await;
        // Sent after any taking back, on the same connection.
        runs.leave_call_up(&next, "$next").await;
        assert_eq!(runs.server.closed_ids(), [closed_call]);
    }

    #[tokio::test]
    async fn are_left_alone_once_the_server_they_were_on_has_gone() {
        let mut runs = Runs::set_up("leftovers-of-gone-server").await;
        let earlier = runs.run().await;
        runs.leave_call_up(&earlier, "$ring").await;
        runs.server.stop().await;
        runs.server = FakeServer::start(&runs.bus).await;

        let next = runs.run().await;
        runs.written(0).await;
        // Sent after any taking back, on the same connection.
        runs.leave_call_up(&next, "$next").await;
        assert!(runs.server.closed_ids().is_empty());
    }
}

mod on_a_bus_without_a_notification_server {
    use super::*;

    #[tokio::test]
    async fn drops_notifications_without_an_error() {
        let bus = TestBus::start("no-server");
        let app = App::started(&bus).await;

        app.show(ROOM_A).await;
        app.notifications.close(ROOM_A).await;
        app.notifications.close_all().await;
    }

    #[tokio::test]
    async fn uses_a_server_that_starts_later() {
        let bus = TestBus::start("late-server");
        let mut app = App::started(&bus).await;
        app.show(ROOM_A).await;

        let server = FakeServer::start(&bus).await;
        app.notifications.settled().await;
        app.show(ROOM_A).await;
        server.click(only(&server.received()).id).await;

        assert_eq!(only(&server.received()).replaces_id, 0);
        assert_eq!(app.opened_rooms().await, [ROOM_A]);
    }
}

mod without_a_session_bus {
    use super::*;

    async fn expect_nothing_to_happen(bus: Bus) {
        let mut app = App::on(bus, None);
        app.notifications.start().await;
        app.show(ROOM_A).await;
        app.notifications.close(ROOM_A).await;
        app.notifications.close_all().await;
        assert!(app.events().await.is_empty());
        assert!(!app.notifications.is_connected());
    }

    #[tokio::test]
    async fn drops_notifications_when_nothing_listens_on_the_socket() {
        let dir = meteor_net::testing::scratch_dir("no-socket");
        let missing = dir.join("missing");
        expect_nothing_to_happen(Bus::at(format!("unix:path={}", missing.display()))).await;
    }

    #[tokio::test]
    async fn drops_notifications_with_an_address_the_client_cannot_use() {
        expect_nothing_to_happen(Bus::at("unixexec:path=/bin/false")).await;
    }

    #[tokio::test]
    async fn drops_notifications_with_a_malformed_address() {
        expect_nothing_to_happen(Bus::at("no-colon")).await;
    }
}

/// Returns once the app has noticed that its bus is gone.
async fn app_notices_the_loss(app: &App) {
    while app.notifications.is_connected() {
        tokio::task::yield_now().await;
    }
}

#[tokio::test]
async fn drops_notifications_quietly_while_the_session_bus_is_away() {
    let mut bus = TestBus::start("bus-away");
    let server = FakeServer::start(&bus).await;
    let app = App::started(&bus).await;
    app.show(ROOM_A).await;

    bus.stop();
    app_notices_the_loss(&app).await;
    app.show(ROOM_A).await;
    app.show(ROOM_A).await;

    assert_eq!(server.received().len(), 1);
}

#[tokio::test]
async fn a_call_the_bus_took_down_with_it_does_not_block_anything() {
    let mut bus = TestBus::start("bus-took-call");
    let server = FakeServer::start(&bus).await;
    let app = App::started(&bus).await;
    let _gate = server.hold_replies();
    let unanswered = app.showing(ROOM_A, "hello");
    server.arrival(0).await;

    bus.stop();
    app_notices_the_loss(&app).await;
    app.notifications.close(ROOM_A).await;
    app.notifications.close_all().await;
    app.show(ROOM_B).await;

    done(unanswered).await;
    app.show(ROOM_A).await;
    assert_eq!(server.received().len(), 1);
}

/// What `test/services/linux_session_bus_test.dart` held the app's own D-Bus
/// connection to: a session bus that starts late, goes and comes back.
mod across_restarts_of_the_bus {
    use super::*;
    use crate::testing::ConnectGate;

    async fn opened_room(app: &mut App) -> String {
        loop {
            match app.events.recv().await {
                Some(Event::Opened { room_id }) => return room_id,
                Some(_) => {}
                None => panic!("the notifications ended"),
            }
        }
    }

    async fn expect_click_opens(app: &mut App, server: &FakeServer, room_id: &str) {
        let Some(last) = server.received().last().map(|sent| sent.id) else {
            panic!("nothing shown");
        };
        server.click(last).await;
        assert_eq!(opened_room(app).await, room_id);
    }

    #[tokio::test]
    async fn reach_a_bus_that_starts_after_the_app() {
        let mut bus = TestBus::restartable("late-bus");
        let address = bus.address.clone();
        bus.stop();
        let mut app = App::on(Bus::at(address), None);
        app.notifications.start().await;
        app.show_saying(ROOM_A, "nobody is there").await;

        bus.restart();
        let server = FakeServer::start(&bus).await;
        app.show_saying(ROOM_A, "made it").await;
        server.arrival(0).await;
        app.notifications.settled().await;
        // Answered after the one above, so the app knows both IDs by now.
        app.show_saying(ROOM_B, "connected by now").await;

        assert_eq!(bodies(&server), ["made it", "connected by now"]);
        expect_click_opens(&mut app, &server, ROOM_B).await;
    }

    #[tokio::test]
    async fn reach_a_bus_that_restarted_from_the_first_one_on() {
        let mut bus = TestBus::restartable("restarted-bus");
        let before = FakeServer::start(&bus).await;
        let mut app = App::on(Bus::at(bus.address.clone()), None);
        app.notifications.start().await;
        app.show(ROOM_A).await;
        assert_eq!(before.received().len(), 1);

        bus.stop();
        app_notices_the_loss(&app).await;
        bus.restart();
        let after = FakeServer::start(&bus).await;
        app.show_saying(ROOM_A, "reveals the restart").await;

        let sent = after.arrival(0).await;
        assert_eq!(sent.body, "reveals the restart");
        assert_eq!(sent.replaces_id, 0);

        app.notifications.settled().await;
        app.show_saying(ROOM_A, "replaces it").await;
        assert_eq!(after.arrival(1).await.replaces_id, sent.id);
        expect_click_opens(&mut app, &after, ROOM_A).await;
    }

    #[tokio::test]
    async fn forget_nothing_across_several_restarts() {
        let mut bus = TestBus::restartable("several-restarts");
        let _first = FakeServer::start(&bus).await;
        let app = App::on(Bus::at(bus.address.clone()), None);
        app.notifications.start().await;
        app.show(ROOM_A).await;

        for _ in 0..2 {
            bus.stop();
            app_notices_the_loss(&app).await;
            app.show_saying(ROOM_A, "bus is away").await;
            bus.restart();
            let server = FakeServer::start(&bus).await;
            app.show_saying(ROOM_A, "bus is back").await;
            server.arrival(0).await;
            app.notifications.settled().await;
            assert_eq!(bodies(&server), ["bus is back"]);
        }
    }

    #[tokio::test]
    async fn a_call_the_bus_took_down_ends_with_the_next_message() {
        let mut bus = TestBus::restartable("took-down-next");
        let before = FakeServer::start(&bus).await;
        let app = App::on(Bus::at(bus.address.clone()), None);
        app.notifications.start().await;
        let _gate = before.hold_replies();
        let unanswered = app.showing(ROOM_A, "on its way");
        before.arrival(0).await;

        bus.stop();
        app_notices_the_loss(&app).await;
        bus.restart();
        let after = FakeServer::start(&bus).await;
        app.show_saying(ROOM_A, "queued behind it").await;

        done(unanswered).await;
        assert_eq!(after.arrival(0).await.body, "queued behind it");
        assert_eq!(only(&after.received()).replaces_id, 0);
    }

    #[tokio::test]
    async fn a_message_for_another_room_also_ends_such_a_call() {
        let mut bus = TestBus::restartable("took-down-other");
        let before = FakeServer::start(&bus).await;
        let app = App::on(Bus::at(bus.address.clone()), None);
        app.notifications.start().await;
        let _gate = before.hold_replies();
        let unanswered = app.showing(ROOM_A, "hello");
        before.arrival(0).await;

        bus.stop();
        app_notices_the_loss(&app).await;
        bus.restart();
        let after = FakeServer::start(&bus).await;
        app.show_saying(ROOM_B, "other room").await;

        done(unanswered).await;
        assert_eq!(after.arrival(0).await.body, "other room");
    }

    #[tokio::test]
    async fn a_room_closed_during_the_outage_stays_closed() {
        let mut bus = TestBus::restartable("closed-in-outage");
        let before = FakeServer::start(&bus).await;
        let app = App::on(Bus::at(bus.address.clone()), None);
        app.notifications.start().await;
        let _gate = before.hold_replies();
        let unanswered = app.showing(ROOM_A, "hello");
        before.arrival(0).await;
        app.show_saying(ROOM_A, "queued").await;

        app.notifications.close(ROOM_A).await;
        bus.stop();
        app_notices_the_loss(&app).await;
        bus.restart();
        let after = FakeServer::start(&bus).await;
        app.show_saying(ROOM_B, "hello").await;
        done(unanswered).await;

        assert_eq!(after.arrival(0).await.body, "hello");
        app.notifications.settled().await;
        assert_eq!(bodies(&after), ["hello"]);
    }

    mod while_the_connection_is_being_made {
        use super::*;

        struct Slow {
            bus: TestBus,
            gate: ConnectGate,
            app: App,
        }

        fn slow(name: &str) -> Slow {
            let bus = TestBus::restartable(name);
            let gate = ConnectGate::new();
            let app = App::on(Bus::gated(bus.address.clone(), gate.clone()), None);
            Slow { bus, gate, app }
        }

        fn starting(app: &App) -> JoinHandle<()> {
            let notifications = Arc::clone(&app.notifications);
            tokio::spawn(async move { notifications.start().await })
        }

        #[tokio::test]
        async fn every_room_gets_its_latest_message_once_it_is_up() {
            let Slow { bus, gate, app } = slow("slow-latest");
            let server = FakeServer::start(&bus).await;
            let connected = starting(&app);
            gate.reached().await;

            app.show_saying(ROOM_A, "outdated").await;
            app.show_saying(ROOM_A, "latest").await;
            app.show_saying(ROOM_B, "other room").await;
            gate.release();
            done(connected).await;
            server.arrival(1).await;

            let mut sent = bodies(&server);
            sent.sort();
            assert_eq!(sent, ["latest", "other room"]);
        }

        #[tokio::test]
        async fn a_closed_room_sends_nothing() {
            let Slow { bus, gate, app } = slow("slow-closed");
            let server = FakeServer::start(&bus).await;
            let connected = starting(&app);
            gate.reached().await;

            app.show_saying(ROOM_A, "read by now").await;
            app.show_saying(ROOM_B, "still unread").await;
            app.notifications.close(ROOM_A).await;
            gate.release();
            done(connected).await;
            server.arrival(0).await;
            app.notifications.settled().await;

            assert_eq!(bodies(&server), ["still unread"]);
        }

        #[tokio::test]
        async fn a_room_closed_as_what_waited_is_about_to_go_sends_nothing() {
            let Slow { bus, gate, app } = slow("slow-closed-on-its-way");
            let server = FakeServer::start(&bus).await;
            let connected = starting(&app);
            gate.reached().await;
            app.show_saying(ROOM_A, "read by now").await;
            let held = app.notifications.hold_next_send();
            gate.release();
            held.asked.cancelled().await;

            app.notifications.close(ROOM_A).await;
            held.released.cancel();
            done(connected).await;
            app.show_saying(ROOM_B, "still unread").await;

            assert_eq!(bodies(&server), ["still unread"]);
        }

        #[tokio::test]
        async fn signing_out_sends_nothing() {
            let Slow { bus, gate, app } = slow("slow-signed-out");
            let server = FakeServer::start(&bus).await;
            let connected = starting(&app);
            gate.reached().await;

            app.show_saying(ROOM_A, "last account").await;
            app.notifications.close_all().await;
            gate.release();
            done(connected).await;
            app.show_saying(ROOM_B, "next account").await;

            assert_eq!(bodies(&server), ["next account"]);
        }

        #[tokio::test]
        async fn a_failed_connection_takes_what_waited_for_it_along() {
            let Slow { mut bus, gate, app } = slow("slow-failed");
            bus.stop();
            let connected = starting(&app);
            gate.reached().await;
            app.show_saying(ROOM_A, "out of date").await;
            gate.release();
            done(connected).await;

            bus.restart();
            let server = FakeServer::start(&bus).await;
            app.show_saying(ROOM_B, "current").await;
            server.arrival(0).await;
            app.notifications.settled().await;

            assert_eq!(bodies(&server), ["current"]);
        }

        #[tokio::test]
        async fn signing_out_during_a_reconnection_sends_nothing() {
            let Slow { mut bus, gate, app } = slow("slow-reconnecting");
            FakeServer::start(&bus).await;
            gate.release();
            app.notifications.start().await;
            gate.arm();

            bus.stop();
            app_notices_the_loss(&app).await;
            bus.restart();
            let server = FakeServer::start(&bus).await;
            app.show_saying(ROOM_A, "last account").await;
            gate.reached().await;
            app.notifications.close_all().await;
            gate.release();
            while !app.notifications.is_connected() {
                tokio::task::yield_now().await;
            }
            app.notifications.settled().await;
            app.show_saying(ROOM_B, "next account").await;

            assert_eq!(bodies(&server), ["next account"]);
        }
    }

    #[tokio::test]
    async fn nothing_waits_for_a_peer_that_accepts_and_never_answers() {
        let dir = meteor_net::testing::scratch_dir("silent-peer");
        let path = dir.join("silent");
        let listener = match std::os::unix::net::UnixListener::bind(&path) {
            Ok(listener) => listener,
            Err(error) => panic!("no socket: {error}"),
        };
        let (accepted, was_accepted) = tokio::sync::oneshot::channel();
        // Takes the connection and keeps it open, saying nothing.
        let peer = std::thread::spawn(move || {
            let held = listener.accept();
            let _ = accepted.send(());
            held
        });
        let app = App::on(Bus::at(format!("unix:path={}", path.display())), None);
        let starting = {
            let notifications = Arc::clone(&app.notifications);
            tokio::spawn(async move { notifications.start().await })
        };
        let _ = was_accepted.await;

        app.show_saying(ROOM_A, "dropped").await;
        app.notifications.close(ROOM_A).await;
        app.notifications.close_all().await;

        starting.abort();
        drop(peer);
    }
}
