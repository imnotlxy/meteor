// On a session bus `dbus-daemon` starts for each test, see `crate::testing`.

use super::{CallNotifications, MessageTarget, show_message};
use crate::{
    CallLabels, CallPress, CallPressed, NotifiedCall, Record,
    testing::{FakePortal, PortalNotification, TestBus},
};
use std::{collections::HashMap, sync::Arc};
use tokio::{sync::mpsc::UnboundedReceiver, task::JoinHandle};

const CALL_OPTIONS: &[(&str, &[&str])] = &[
    ("category", &["im.received", "call.incoming"]),
    (
        "button-purpose",
        &["call.accept", "call.decline", "call.hang-up"],
    ),
];

fn labels() -> CallLabels {
    CallLabels {
        open: "Open".to_owned(),
        answer: "Answer".to_owned(),
        decline: "Decline".to_owned(),
    }
}

fn call(call_id: &str) -> NotifiedCall {
    NotifiedCall {
        account_id: Some("@me:x".to_owned()),
        room_id: "!room:x".to_owned(),
        call_id: call_id.to_owned(),
    }
}

struct App {
    notifications: Arc<CallNotifications>,
    presses: UnboundedReceiver<CallPressed>,
}

impl App {
    fn on(bus: &TestBus, record: Option<Record>) -> Self {
        let (notifications, presses) = CallNotifications::new(bus.bus(), record);
        Self {
            notifications: Arc::new(notifications),
            presses,
        }
    }

    async fn show_call(&self, call_id: &str, rings_here: bool) -> bool {
        self.notifications
            .show_call(
                call(call_id),
                "Bob",
                "Incoming voice call",
                labels(),
                rings_here,
            )
            .await
    }

    fn showing_call(&self, call_id: &'static str) -> JoinHandle<bool> {
        let notifications = Arc::clone(&self.notifications);
        tokio::spawn(async move {
            notifications
                .show_call(call(call_id), "Bob", "Incoming voice call", labels(), true)
                .await
        })
    }

    /// The presses since this was last asked, once everything the portal
    /// sent so far is taken in.
    async fn events(&mut self) -> Vec<String> {
        self.notifications.settled().await;
        std::iter::from_fn(|| self.presses.try_recv().ok())
            .map(|pressed| {
                let CallPressed {
                    call,
                    press,
                    activation_token,
                } = pressed;
                let token = activation_token.as_deref().unwrap_or("null").to_owned();
                match press {
                    CallPress::Open => format!("open {} {token}", call.call_id),
                    CallPress::Answer => format!(
                        "answer {} of {} in {} {token}",
                        call.call_id,
                        call.account_id.as_deref().unwrap_or("null"),
                        call.room_id
                    ),
                    CallPress::Decline => format!("decline {}", call.call_id),
                }
            })
            .collect()
    }
}

fn only(added: &[Arc<PortalNotification>]) -> Arc<PortalNotification> {
    match added {
        [one] => Arc::clone(one),
        other => panic!("expected one notification, got {}", other.len()),
    }
}

fn button(fields: &[(&str, &str)]) -> HashMap<String, String> {
    fields
        .iter()
        .map(|(name, value)| ((*name).to_owned(), (*value).to_owned()))
        .collect()
}

#[tokio::test]
async fn uses_the_call_category_and_button_purposes_the_portal_lists() {
    let bus = TestBus::start("portal-lists");
    let portal = FakePortal::start(&bus, 2, CALL_OPTIONS).await;
    let app = App::on(&bus, None);

    assert!(app.show_call("$ring", true).await);

    let added = only(&portal.added());
    assert_eq!(added.id, "$ring");
    assert_eq!(added.string("title").as_deref(), Some("Bob"));
    assert_eq!(added.string("body").as_deref(), Some("Incoming voice call"));
    assert_eq!(added.string("category").as_deref(), Some("call.incoming"));
    assert_eq!(added.string("priority").as_deref(), Some("urgent"));
    assert_eq!(added.string("sound").as_deref(), Some("silent"));
    assert_eq!(added.string("default-action").as_deref(), Some("call-open"));
    assert_eq!(
        added.buttons(),
        [
            button(&[
                ("label", "Decline"),
                ("action", "call-decline"),
                ("target", "$ring"),
                ("purpose", "call.decline"),
            ]),
            button(&[
                ("label", "Answer"),
                ("action", "call-accept"),
                ("target", "$ring"),
                ("purpose", "call.accept"),
            ]),
        ]
    );
}

#[tokio::test]
async fn without_them_in_supported_options_sends_plain_labelled_buttons() {
    let bus = TestBus::start("portal-plain");
    let portal = FakePortal::start(&bus, 2, &[("category", &["im.received"])]).await;
    let app = App::on(&bus, None);

    app.show_call("$ring", false).await;

    let added = only(&portal.added());
    assert!(!added.field_names().contains(&"category"));
    assert!(!added.field_names().contains(&"sound"));
    assert_eq!(added.string("priority").as_deref(), Some("high"));
    let buttons = added.buttons();
    let labels: Vec<Option<&str>> = buttons
        .iter()
        .map(|button| button.get("label").map(String::as_str))
        .collect();
    assert_eq!(labels, [Some("Decline"), Some("Answer")]);
    assert!(buttons.iter().all(|button| !button.contains_key("purpose")));
}

#[tokio::test]
async fn sends_nothing_of_version_2_to_a_portal_of_version_1() {
    let bus = TestBus::start("portal-v1");
    let portal = FakePortal::start(&bus, 1, &[]).await;
    let app = App::on(&bus, None);

    app.show_call("$ring", true).await;

    let added = only(&portal.added());
    assert_eq!(
        added.field_names(),
        [
            "body",
            "buttons",
            "default-action",
            "default-action-target",
            "priority",
            "title",
        ]
    );
    assert!(
        added
            .buttons()
            .iter()
            .all(|button| !button.contains_key("purpose"))
    );
}

#[tokio::test]
async fn the_buttons_answer_and_decline_with_the_activation_token() {
    let bus = TestBus::start("portal-presses");
    let portal = FakePortal::start(&bus, 2, CALL_OPTIONS).await;
    let mut app = App::on(&bus, None);
    app.show_call("$one", true).await;
    app.show_call("$two", true).await;

    portal
        .invoke("$two", "call-accept", Some("$two"), Some("token-2"))
        .await;
    portal
        .invoke("$one", "call-decline", Some("$one"), None)
        .await;
    portal
        .invoke("$one", "call-open", Some("$one"), Some("token-1"))
        .await;

    assert_eq!(
        app.events().await,
        [
            "answer $two of @me:x in !room:x token-2",
            "decline $one",
            "open $one token-1",
        ]
    );
}

#[tokio::test]
async fn a_portal_of_version_1_hands_no_token_along() {
    let bus = TestBus::start("portal-v1-token");
    let portal = FakePortal::start(&bus, 1, &[]).await;
    let mut app = App::on(&bus, None);
    app.show_call("$ring", true).await;

    portal
        .invoke("$ring", "call-accept", Some("$ring"), None)
        .await;

    assert_eq!(
        app.events().await,
        ["answer $ring of @me:x in !room:x null"]
    );
}

#[tokio::test]
async fn is_taken_back_once_the_call_stops_ringing_and_ignores_its_buttons_from_then_on() {
    let bus = TestBus::start("portal-taken-back");
    let portal = FakePortal::start(&bus, 2, &[]).await;
    let mut app = App::on(&bus, None);
    app.show_call("$ring", true).await;

    app.notifications.close_call("$ring").await;
    assert_eq!(portal.removed(), ["$ring"]);

    portal.invoke("$ring", "call-accept", None, None).await;
    assert!(app.events().await.is_empty());
}

#[tokio::test]
async fn one_taken_back_while_the_portal_is_asked_what_it_offers_is_never_added() {
    let bus = TestBus::start("portal-asked");
    let portal = FakePortal::start(&bus, 2, CALL_OPTIONS).await;
    let gate = portal.hold_properties();
    let app = App::on(&bus, None);

    let showing = app.showing_call("$ring");
    portal.property_read(0).await;
    app.notifications.close_call("$ring").await;
    gate.cancel();

    assert_eq!(showing.await.ok(), Some(false));
    assert!(portal.added().is_empty());
}

#[tokio::test]
async fn one_taken_back_while_being_added_is_removed() {
    let bus = TestBus::start("portal-adding");
    let portal = FakePortal::start(&bus, 2, &[]).await;
    let gate = portal.hold_replies();
    let app = App::on(&bus, None);

    let showing = app.showing_call("$ring");
    portal.addition(0).await;
    app.notifications.close_call("$ring").await;
    gate.cancel();

    assert_eq!(showing.await.ok(), Some(false));
    assert_eq!(portal.removal(0).await, "$ring");
    assert_eq!(only(&portal.added()).id, "$ring");
}

/// After a hot restart: the new interface shows the call that still rings
/// under its ID before the take-back of the old one's went out.
#[tokio::test]
async fn one_shown_again_while_all_are_taken_back_stays_up() {
    let bus = TestBus::start("portal-taken-back-shown-again");
    let portal = FakePortal::start(&bus, 2, &[]).await;
    let app = App::on(&bus, None);
    assert!(app.show_call("$ring", true).await);

    let taking_back = app.notifications.close_all_now();
    let shown_again = app.notifications.show_call_now(
        call("$ring"),
        "Bob",
        "Incoming voice call",
        labels(),
        true,
    );
    let (shown_again, ()) = futures_util::future::join(shown_again, taking_back).await;

    assert!(shown_again);
    app.notifications.settled().await;
    assert_eq!(portal.added().len(), 2);
    assert!(portal.removed().is_empty(), "{:?}", portal.removed());
}

mod of_calls_left_up_by_an_earlier_run {
    use super::*;

    fn record(bus: &TestBus) -> Record {
        Record::at(bus.dir().join("portal_call_notifications.json"))
    }

    fn entries(bus: &TestBus) -> Vec<String> {
        std::fs::read(bus.dir().join("portal_call_notifications.json"))
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default()
    }

    async fn written(bus: &TestBus, expected: &[&str]) {
        while entries(bus) != expected {
            tokio::task::yield_now().await;
        }
    }

    fn leave(bus: &TestBus, left: &[&str]) {
        let written = serde_json::to_vec(left)
            .map_err(std::io::Error::other)
            .and_then(|json| {
                std::fs::write(bus.dir().join("portal_call_notifications.json"), json)
            });
        if let Err(error) = written {
            panic!("the record of the earlier run was not written: {error}");
        }
    }

    #[tokio::test]
    async fn are_written_down_only_while_up() {
        let bus = TestBus::start("portal-written");
        let _portal = FakePortal::start(&bus, 2, &[]).await;
        let earlier = App::on(&bus, Some(record(&bus)));

        earlier.show_call("$ring", true).await;
        written(&bus, &["$ring"]).await;

        earlier.notifications.close_call("$ring").await;
        written(&bus, &[]).await;
    }

    #[tokio::test]
    async fn are_taken_back_by_the_next_run_once_it_starts() {
        let bus = TestBus::start("portal-leftovers");
        let portal = FakePortal::start(&bus, 2, &[]).await;
        leave(&bus, &["$left"]);

        let next = App::on(&bus, Some(record(&bus)));
        next.notifications.start().await;

        assert_eq!(portal.removal(0).await, "$left");
        written(&bus, &[]).await;
    }

    #[tokio::test]
    async fn one_of_a_call_still_ringing_is_shown_again_not_taken_back() {
        let bus = TestBus::start("portal-still-ringing");
        let portal = FakePortal::start(&bus, 2, &[]).await;
        leave(&bus, &["$ringing"]);

        let next = App::on(&bus, Some(record(&bus)));
        next.show_call("$ringing", true).await;
        portal.addition(0).await;
        next.notifications.inner.leftovers_removed.cancelled().await;

        assert!(portal.removed().is_empty());
        assert_eq!(entries(&bus), ["$ringing"]);
    }
}

#[tokio::test]
async fn without_a_portal_drops_notifications_without_an_error() {
    let bus = TestBus::start("no-portal");
    let app = App::on(&bus, None);

    assert!(!app.show_call("$ring", true).await);
    app.notifications.close_call("$ring").await;
}

#[tokio::test]
async fn a_message_names_what_its_click_opens_in_the_app() {
    let bus = TestBus::start("portal-message");
    let portal = FakePortal::start(&bus, 2, &[]).await;
    let connection = bus.connect().await;
    let target = MessageTarget {
        account: "k3j9".to_owned(),
        room: "!room:x".to_owned(),
        event: "$event".to_owned(),
    };

    let shown = show_message(&connection, "room:k3j9:!room:x", "Room", "hello", &target).await;

    assert!(shown.is_ok());
    let added = only(&portal.added());
    assert_eq!(added.id, "room:k3j9:!room:x");
    assert_eq!(added.string("title").as_deref(), Some("Room"));
    assert_eq!(added.string("body").as_deref(), Some("hello"));
    assert_eq!(added.string("priority").as_deref(), Some("high"));
    assert_eq!(
        added.string("default-action").as_deref(),
        Some("app.open-notification")
    );
    assert_eq!(
        added.message_target(),
        Some(("k3j9".to_owned(), "!room:x".to_owned(), "$event".to_owned()))
    );
}
