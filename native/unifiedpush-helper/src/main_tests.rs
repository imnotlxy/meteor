//! A batch of a distributor's calls, from the bus to the desktop.

use super::run_on;
use crate::notifications::Outlet;
use futures_util::StreamExt;
use meteor_dbus::{
    portal::OPEN_MESSAGE_ACTION as OPEN_ACTION,
    testing::TestBus,
    unifiedpush::{Registration, SERVICE},
};
use meteor_net::testing::{ScratchDir, scratch_dir};
use serde_json::json;
use std::{
    collections::HashMap,
    fs,
    sync::{Arc, Mutex},
};
use zbus::{Message, MessageStream, OwnedVariant, Variant, message::Type};

const TOKEN: &str = "the-apps-token";

/// A notification server or portal that takes every call to `name` and
/// keeps its arguments.
struct Desktop {
    shown: Arc<Mutex<Vec<Message>>>,
}

impl Desktop {
    async fn serve(bus: &TestBus, name: &'static str) -> Self {
        let connection = bus.connect().await;
        if let Err(error) = connection.request_name(name).await {
            panic!("{name} not taken: {error}");
        }
        let shown = Arc::new(Mutex::new(Vec::new()));
        let kept = shown.clone();
        tokio::spawn(async move {
            let mut incoming = MessageStream::from(&connection);
            while let Some(Ok(message)) = incoming.next().await {
                if message.message_type() != Type::MethodCall {
                    continue;
                }
                let header = message.header();
                let _ = connection.reply(&header, &(1_u32,)).await;
                if let Ok(mut shown) = kept.lock() {
                    shown.push(message.clone());
                }
            }
        });
        Self { shown }
    }

    fn shown(&self) -> Vec<Message> {
        self.shown
            .lock()
            .map(|shown| shown.clone())
            .unwrap_or_default()
    }
}

fn data_dir(name: &str, provider: &str) -> ScratchDir {
    data_dir_with(name, json!({"pushProviderId": provider, "language": "en"}))
}

fn data_dir_with(name: &str, settings: serde_json::Value) -> ScratchDir {
    let dir = scratch_dir(name);
    let registration = Registration {
        distributor: Some("org.unifiedpush.Distributor.test".to_owned()),
        token: Some(TOKEN.to_owned()),
        endpoint: Some("https://up.example/up/1".to_owned()),
        ended: false,
    };
    let written = registration
        .save(&dir)
        .and_then(|()| fs::write(dir.join("settings.json"), settings.to_string()));
    if let Err(error) = written {
        panic!("no data directory: {error}");
    }
    dir
}

fn push(account: Option<&str>) -> Vec<u8> {
    let data = match account {
        Some(account) => json!({"default_payload": {"meteor_account": account}}),
        None => json!({}),
    };
    json!({"notification": {
        "room_id": "!room:localhost",
        "event_id": "$event",
        "devices": [{"app_id": "cc.lxy.meteor", "pushkey": "key", "data": data}],
    }})
    .to_string()
    .into_bytes()
}

fn call(method: &str, args: HashMap<&str, Variant<'_>>) -> Message {
    match Message::method_call("/org/unifiedpush/Connector", method)
        .destination(SERVICE)
        .interface("org.unifiedpush.Connector2")
        .build(&(args,))
    {
        Ok(message) => message,
        Err(error) => panic!("no call: {error}"),
    }
}

fn message(token: &str, content: Vec<u8>) -> Message {
    call(
        "Message",
        HashMap::from([
            ("token", Variant::from(token)),
            ("message", Variant::from(content)),
        ]),
    )
}

/// Has the bus hold `calls` for the helper, then runs the helper.
async fn run(bus: &TestBus, dir: &ScratchDir, outlet: Outlet, calls: Vec<Message>) {
    run_answered(bus, dir, outlet, calls).await;
}

/// Like [`run`], and says of each call whether it got a return rather than
/// an error.
async fn run_answered(
    bus: &TestBus,
    dir: &ScratchDir,
    outlet: Outlet,
    calls: Vec<Message>,
) -> Vec<bool> {
    let distributor = bus.connect().await;
    let mut incoming = MessageStream::from(&distributor);
    for call in &calls {
        if let Err(error) = distributor.send(call).await {
            panic!("not sent: {error}");
        }
    }
    let id = distributor
        .call_method(
            Some("org.freedesktop.DBus"),
            "/org/freedesktop/DBus",
            Some("org.freedesktop.DBus"),
            "GetId",
            &(),
        )
        .await;
    if let Err(error) = id {
        panic!("no answer from the bus: {error}");
    }
    let helper = bus.connect().await;
    if let Err(error) = run_on(&helper, dir, outlet).await {
        panic!("the helper failed: {error}");
    }
    let serials: Vec<_> = calls
        .iter()
        .map(|call| call.primary_header().serial_num())
        .collect();
    let mut answered = HashMap::new();
    while answered.len() < serials.len() {
        let Some(Ok(message)) = incoming.next().await else {
            panic!("the distributor's connection ended");
        };
        if let Some(serial) = message.header().reply_serial()
            && serials.contains(&serial)
        {
            answered.insert(serial, message.message_type() == Type::MethodReturn);
        }
    }
    serials.iter().map(|serial| answered[serial]).collect()
}

fn summary_and_body(message: &Message) -> (String, String) {
    type Notify<'a> = (
        String,
        u32,
        String,
        String,
        String,
        Vec<String>,
        HashMap<String, OwnedVariant>,
        i32,
    );
    match message.body().deserialize::<Notify<'_>>() {
        Ok((_, _, _, summary, body, ..)) => (summary, body),
        Err(error) => panic!("not a Notify call: {error}"),
    }
}

#[tokio::test]
async fn keeps_a_new_endpoint_for_the_app() {
    let bus = TestBus::holding_activation_of("keeps_endpoint", SERVICE);
    let dir = data_dir("keeps_endpoint_data", "unifiedpush");
    let endpoint = call(
        "NewEndpoint",
        HashMap::from([
            ("token", Variant::from(TOKEN)),
            ("endpoint", Variant::from("https://up.example/up/2")),
        ]),
    );

    run(&bus, &dir, Outlet::Server, vec![endpoint]).await;

    let kept = Registration::load(&dir);
    assert_eq!(kept.endpoint.as_deref(), Some("https://up.example/up/2"));
    assert_eq!(kept.token.as_deref(), Some(TOKEN));
}

#[tokio::test]
async fn answers_a_new_endpoint_only_once_it_is_kept() {
    use std::os::unix::fs::PermissionsExt;
    let bus = TestBus::holding_activation_of("endpoint_not_kept", SERVICE);
    let dir = data_dir("endpoint_not_kept_data", "unifiedpush");
    let set = |mode| fs::set_permissions(&*dir, fs::Permissions::from_mode(mode));
    assert!(set(0o555).is_ok());
    let endpoint = call(
        "NewEndpoint",
        HashMap::from([
            ("token", Variant::from(TOKEN)),
            ("endpoint", Variant::from("https://up.example/up/2")),
        ]),
    );

    let answers = run_answered(&bus, &dir, Outlet::Server, vec![endpoint]).await;

    assert!(set(0o755).is_ok());
    assert_eq!(answers, [false]);
    assert_eq!(
        Registration::load(&dir).endpoint.as_deref(),
        Some("https://up.example/up/1")
    );
}

#[tokio::test]
async fn keeps_an_ended_registration_and_shows_no_push_after_it() {
    let bus = TestBus::holding_activation_of("keeps_ending", SERVICE);
    let server = Desktop::serve(&bus, "org.freedesktop.Notifications").await;
    let dir = data_dir("keeps_ending_data", "unifiedpush");
    let ended = call(
        "Unregistered",
        HashMap::from([("token", Variant::from(TOKEN))]),
    );

    run(
        &bus,
        &dir,
        Outlet::Server,
        vec![ended, message(TOKEN, push(None))],
    )
    .await;

    let kept = Registration::load(&dir);
    assert_eq!(
        kept,
        Registration {
            distributor: None,
            token: None,
            endpoint: None,
            ended: true,
        }
    );
    assert!(server.shown().is_empty());
}

#[tokio::test]
async fn a_push_that_cannot_be_resolved_shows_that_a_message_came() {
    let bus = TestBus::holding_activation_of("unresolved", SERVICE);
    let server = Desktop::serve(&bus, "org.freedesktop.Notifications").await;
    // No account is signed in here, so the push resolves to a failure.
    let dir = data_dir("unresolved_data", "unifiedpush");

    run(&bus, &dir, Outlet::Server, vec![message(TOKEN, push(None))]).await;

    let shown = server.shown();
    assert_eq!(shown.len(), 1);
    assert_eq!(
        summary_and_body(&shown[0]),
        ("Meteor".to_owned(), "You have a new message".to_owned())
    );
}

#[tokio::test]
async fn a_push_shows_in_the_language_of_the_apps_settings() {
    let bus = TestBus::holding_activation_of("chinese", SERVICE);
    let server = Desktop::serve(&bus, "org.freedesktop.Notifications").await;
    let settings = json!({"pushProviderId": "unifiedpush", "language": "zh_Hans"});
    let dir = data_dir_with("chinese_data", settings);

    run(&bus, &dir, Outlet::Server, vec![message(TOKEN, push(None))]).await;

    let shown = server.shown();
    assert_eq!(shown.len(), 1);
    assert_eq!(
        summary_and_body(&shown[0]),
        ("Meteor".to_owned(), "你有一条新消息".to_owned())
    );
}

#[tokio::test]
async fn shows_nothing_while_notifications_are_off() {
    let bus = TestBus::holding_activation_of("off", SERVICE);
    let server = Desktop::serve(&bus, "org.freedesktop.Notifications").await;
    let settings = json!({"pushProviderId": "unifiedpush", "notificationsEnabled": false});
    let dir = data_dir_with("off_data", settings);

    run(&bus, &dir, Outlet::Server, vec![message(TOKEN, push(None))]).await;

    assert!(server.shown().is_empty());
}

#[tokio::test]
async fn a_push_of_an_account_that_is_gone_shows_nothing() {
    let bus = TestBus::holding_activation_of("account_gone", SERVICE);
    let server = Desktop::serve(&bus, "org.freedesktop.Notifications").await;
    let dir = data_dir("account_gone_data", "unifiedpush");

    run(
        &bus,
        &dir,
        Outlet::Server,
        vec![message(TOKEN, push(Some("gone")))],
    )
    .await;

    assert!(server.shown().is_empty());
}

#[tokio::test]
async fn shows_nothing_once_the_user_chose_another_push_service() {
    let bus = TestBus::holding_activation_of("other_service", SERVICE);
    let server = Desktop::serve(&bus, "org.freedesktop.Notifications").await;
    let dir = data_dir("other_service_data", "disabled");

    run(&bus, &dir, Outlet::Server, vec![message(TOKEN, push(None))]).await;

    assert!(server.shown().is_empty());
}

#[tokio::test]
async fn shows_nothing_for_a_token_that_is_not_the_apps() {
    let bus = TestBus::holding_activation_of("not_the_apps", SERVICE);
    let server = Desktop::serve(&bus, "org.freedesktop.Notifications").await;
    let dir = data_dir("not_the_apps_data", "unifiedpush");

    run(
        &bus,
        &dir,
        Outlet::Server,
        vec![message("someone-else", push(None))],
    )
    .await;

    assert!(server.shown().is_empty());
    assert_eq!(
        Registration::load(&dir).endpoint.as_deref(),
        Some("https://up.example/up/1")
    );
}

#[tokio::test]
async fn through_the_portal_a_click_opens_the_room_in_the_app() {
    let bus = TestBus::holding_activation_of("portal", SERVICE);
    let portal = Desktop::serve(&bus, "org.freedesktop.portal.Desktop").await;
    let dir = data_dir("portal_data", "unifiedpush");

    run(&bus, &dir, Outlet::Portal, vec![message(TOKEN, push(None))]).await;

    let shown = portal.shown();
    assert_eq!(shown.len(), 1);
    let header = shown[0].header();
    assert_eq!(header.member().map(|m| m.as_str()), Some("AddNotification"));
    let (id, mut options): (String, HashMap<String, OwnedVariant>) =
        match shown[0].body().deserialize() {
            Ok(body) => body,
            Err(error) => panic!("not AddNotification: {error}"),
        };
    assert_eq!(id, "room::!room:localhost");
    let action = options
        .remove("default-action")
        .and_then(|value| String::try_from(value).ok());
    assert_eq!(action.as_deref(), Some(OPEN_ACTION));
    let target = options
        .remove("default-action-target")
        .and_then(|value| <(String, String, String)>::try_from(value).ok());
    assert_eq!(
        target,
        Some((
            String::new(),
            "!room:localhost".to_owned(),
            "$event".to_owned()
        ))
    );
}
