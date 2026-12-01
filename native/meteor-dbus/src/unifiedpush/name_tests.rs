//! Taking the calls the bus held for the helper while it started it, and the
//! name changing hands between the helper and the app.

use super::take_calls;
use crate::{
    testing::{FakeDistributor, TestBus},
    unifiedpush::{Call, Connector, Event, Registration, SERVICE},
};
use futures_util::StreamExt;
use meteor_net::testing::ScratchDir;
use std::collections::HashMap;
use std::num::NonZeroU32;
use zbus::{
    Connection, Message, MessageStream, Variant,
    fdo::{RequestNameFlags, RequestNameReply},
    message::Type,
};

const TOKEN: &str = "the-apps-token";

/// A data directory with a registration of the app under [`TOKEN`].
fn registered(name: &str) -> ScratchDir {
    let dir = meteor_net::testing::scratch_dir(name);
    let registration = Registration {
        distributor: Some("org.unifiedpush.Distributor.test".to_owned()),
        token: Some(TOKEN.to_owned()),
        endpoint: Some("https://up.example/up/0".to_owned()),
        ended: false,
    };
    if let Err(error) = registration.save(&dir) {
        panic!("no registration: {error}");
    }
    dir
}

fn call(method: &str, args: HashMap<&str, Variant<'_>>) -> Message {
    let built = Message::method_call("/org/unifiedpush/Connector", method)
        .destination(SERVICE)
        .interface("org.unifiedpush.Connector2")
        .build(&(args,));
    match built {
        Ok(message) => message,
        Err(error) => panic!("no call: {error}"),
    }
}

/// Sends the calls, and returns once the bus has taken in all of them, which
/// holds them while it starts the service.
async fn queue(distributor: &Connection, calls: &[Message]) -> Vec<NonZeroU32> {
    let mut serials = Vec::new();
    for call in calls {
        if let Err(error) = distributor.send(call).await {
            panic!("not sent: {error}");
        }
        serials.push(call.primary_header().serial_num());
    }
    // The bus answers one connection's messages in order.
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
    serials
}

/// Whether each call got a return rather than an error, in order.
async fn answers(incoming: &mut MessageStream, serials: &[NonZeroU32]) -> Vec<bool> {
    let mut answered = HashMap::new();
    while answered.len() < serials.len() {
        let Some(Ok(message)) = incoming.next().await else {
            panic!("the distributor's connection ended");
        };
        let header = message.header();
        if let Some(serial) = header.reply_serial()
            && serials.contains(&serial)
        {
            answered.insert(serial, message.message_type() == Type::MethodReturn);
        }
    }
    serials.iter().map(|serial| answered[serial]).collect()
}

#[tokio::test]
async fn takes_every_call_held_for_it_in_order_and_answers_each() {
    let bus = TestBus::holding_activation_of("takes_every_call", SERVICE);
    let distributor = bus.connect().await;
    let mut incoming = MessageStream::from(&distributor);
    let helper = bus.connect().await;
    let serials = queue(
        &distributor,
        &[
            call(
                "NewEndpoint",
                HashMap::from([
                    ("token", Variant::from(TOKEN)),
                    ("endpoint", Variant::from("https://up.example/up/1")),
                ]),
            ),
            call(
                "Message",
                HashMap::from([
                    ("token", Variant::from(TOKEN)),
                    ("message", Variant::from(&b"{}"[..])),
                    ("id", Variant::from("1")),
                ]),
            ),
            call(
                "Message",
                HashMap::from([
                    ("token", Variant::from("another-apps-token")),
                    ("message", Variant::from(&b"{}"[..])),
                ]),
            ),
            call(
                "Unregistered",
                HashMap::from([("token", Variant::from(TOKEN))]),
            ),
        ],
    )
    .await;

    let dir = registered("takes_every_call_data");
    let taken = match take_calls(&helper, SERVICE, &dir).await {
        Ok(Some(calls)) => calls,
        other => panic!("took {other:?}"),
    };

    assert_eq!(
        taken,
        vec![
            Call::NewEndpoint {
                token: TOKEN.to_owned(),
                endpoint: "https://up.example/up/1".to_owned(),
            },
            Call::Message {
                token: TOKEN.to_owned(),
                content: b"{}".to_vec(),
            },
            Call::Unregistered {
                token: TOKEN.to_owned(),
            },
        ]
    );
    assert_eq!(
        answers(&mut incoming, &serials).await,
        [true, true, false, true]
    );
}

#[tokio::test]
async fn turns_down_arguments_of_the_wrong_type() {
    let bus = TestBus::holding_activation_of("wrong_types", SERVICE);
    let distributor = bus.connect().await;
    let mut incoming = MessageStream::from(&distributor);
    let helper = bus.connect().await;
    let serials = queue(
        &distributor,
        &[
            call(
                "NewEndpoint",
                HashMap::from([("token", Variant::from(7_u32))]),
            ),
            call(
                "NewEndpoint",
                HashMap::from([
                    ("token", Variant::from(TOKEN)),
                    ("endpoint", Variant::from(1_u8)),
                ]),
            ),
            call(
                "Message",
                HashMap::from([
                    ("token", Variant::from(TOKEN)),
                    ("message", Variant::from("text")),
                ]),
            ),
            call("Bogus", HashMap::from([("token", Variant::from(TOKEN))])),
        ],
    )
    .await;

    let dir = registered("wrong_types_data");
    let taken = take_calls(&helper, SERVICE, &dir).await;

    assert!(
        matches!(taken, Ok(Some(ref calls)) if calls.is_empty()),
        "{taken:?}"
    );
    assert_eq!(
        answers(&mut incoming, &serials).await,
        [false, false, false, false]
    );
}

#[tokio::test]
async fn leaves_the_name_to_the_app_holding_it() {
    let bus = TestBus::start("app_holds_name");
    let app = bus.connect().await;
    let held = app
        .request_name_with_flags(
            SERVICE,
            RequestNameFlags::DO_NOT_QUEUE | RequestNameFlags::REPLACE_EXISTING,
        )
        .await;
    assert!(
        matches!(held, Ok(RequestNameReply::PrimaryOwner)),
        "{held:?}"
    );
    let helper = bus.connect().await;
    let dir = registered("app_holds_name_data");

    let taken = take_calls(&helper, SERVICE, &dir).await;

    assert!(matches!(taken, Ok(None)), "{taken:?}");
}

#[tokio::test]
async fn gives_the_name_back_once_done() {
    let bus = TestBus::start("gives_name_back");
    let helper = bus.connect().await;
    let dir = registered("gives_name_back_data");
    let taken = take_calls(&helper, SERVICE, &dir).await;
    assert!(matches!(taken, Ok(Some(_))), "{taken:?}");

    let app = bus.connect().await;
    let held = app
        .request_name_with_flags(SERVICE, RequestNameFlags::DO_NOT_QUEUE)
        .await;

    assert!(
        matches!(held, Ok(RequestNameReply::PrimaryOwner)),
        "{held:?}"
    );
}

#[tokio::test]
async fn a_push_held_for_the_helper_and_one_after_the_app_took_the_name_each_reach_one_of_them() {
    let bus = TestBus::holding_activation_of("hand_over", SERVICE);
    let distributor = FakeDistributor::start(&bus, "org.unifiedpush.Distributor.test").await;
    // The app registered when it last ran.
    let (earlier, mut told) = Connector::new(bus.bus(), SERVICE, bus.dir());
    assert!(
        earlier
            .register("org.unifiedpush.Distributor.test")
            .await
            .is_ok()
    );
    assert!(matches!(told.recv().await, Some(Event::NewEndpoint(_))));
    earlier.close().await;
    let Some(token) = distributor.token() else {
        panic!("nothing registered");
    };

    // A push while the app does not run is held until the helper is up.
    let sender = bus.connect().await;
    let mut answered = MessageStream::from(&sender);
    let message = |content: &[u8]| {
        call(
            "Message",
            HashMap::from([
                ("token", Variant::from(token.as_str())),
                ("message", Variant::from(content)),
            ]),
        )
    };
    let held = queue(&sender, &[message(b"while away")]).await;
    let helper = bus.connect().await;
    let taken = take_calls(&helper, SERVICE, bus.dir()).await;
    assert_eq!(answers(&mut answered, &held).await, [true]);

    // The app starts and takes the name; the next push is its own.
    let (app, mut told) = Connector::new(bus.bus(), SERVICE, bus.dir());
    assert!(app.distributors().await.is_ok());
    let later = queue(&sender, &[message(b"while running")]).await;
    assert_eq!(answers(&mut answered, &later).await, [true]);

    assert!(
        matches!(taken, Ok(Some(ref calls)) if *calls == [Call::Message {
            token: token.clone(),
            content: b"while away".to_vec(),
        }]),
        "{taken:?}"
    );
    assert_eq!(
        told.recv().await,
        Some(Event::Message(b"while running".to_vec()))
    );
    assert!(told.try_recv().is_err());
}

#[tokio::test]
async fn a_helper_started_while_the_app_holds_the_name_takes_nothing_of_the_apps() {
    let bus = TestBus::start("helper_after_app");
    let distributor = FakeDistributor::start(&bus, "org.unifiedpush.Distributor.test").await;
    let (app, mut told) = Connector::new(bus.bus(), SERVICE, bus.dir());
    assert!(
        app.register("org.unifiedpush.Distributor.test")
            .await
            .is_ok()
    );
    assert!(matches!(told.recv().await, Some(Event::NewEndpoint(_))));

    let helper = bus.connect().await;
    let taken = take_calls(&helper, SERVICE, bus.dir()).await;
    assert!(matches!(taken, Ok(None)), "{taken:?}");

    let pushed = distributor
        .send(
            "Message",
            HashMap::from([("message", Variant::from(&b"{}"[..]))]),
            None,
        )
        .await;
    assert!(pushed.is_ok(), "{pushed:?}");
    assert_eq!(told.recv().await, Some(Event::Message(b"{}".to_vec())));
}
