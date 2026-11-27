//! Taking the calls the bus held for the helper while it started it.

use super::{Call, SERVICE, take_calls};
use crate::testing::TestBus;
use futures_util::StreamExt;
use std::collections::HashMap;
use std::num::NonZeroU32;
use zbus::{
    Connection, Message, MessageStream, Variant,
    fdo::{RequestNameFlags, RequestNameReply},
    message::Type,
};

const TOKEN: &str = "the-apps-token";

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
    let bus = TestBus::start("takes_every_call");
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

    let taken = match take_calls(&helper, |token| token == TOKEN).await {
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
    let bus = TestBus::start("wrong_types");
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

    let taken = take_calls(&helper, |token| token == TOKEN).await;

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

    let taken = take_calls(&helper, |_| true).await;

    assert!(matches!(taken, Ok(None)), "{taken:?}");
}

#[tokio::test]
async fn gives_the_name_back_once_done() {
    let bus = TestBus::start("gives_name_back");
    let helper = bus.connect().await;
    let taken = take_calls(&helper, |_| true).await;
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
