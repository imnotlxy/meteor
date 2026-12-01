// On a session bus `dbus-daemon` starts for each test, see `crate::testing`.

use super::{Connector, Distributor, Event};
use crate::{
    Bus,
    testing::{FakeDistributor, TestBus},
    unifiedpush::{CONNECTOR_INTERFACE, CONNECTOR_PATH, SERVICE, failure},
};
use std::collections::HashMap;
use tokio::sync::mpsc::UnboundedReceiver;
use zbus::{
    Variant,
    fdo::{RequestNameFlags, RequestNameReply},
};

const TEST_DISTRIBUTOR: &str = "org.unifiedpush.Distributor.test";

struct Rig {
    bus: TestBus,
    distributor: FakeDistributor,
}

impl Rig {
    async fn set_up(name: &str) -> Self {
        let bus = TestBus::start(name);
        let distributor = FakeDistributor::start(&bus, TEST_DISTRIBUTOR).await;
        Self { bus, distributor }
    }

    fn connector(&self) -> (Connector, UnboundedReceiver<Event>) {
        Connector::new(self.bus.bus(), SERVICE, self.bus.dir())
    }

    /// A connector that registered and got its endpoint.
    async fn registered(&self) -> (Connector, UnboundedReceiver<Event>, String) {
        let (up, mut events) = self.connector();
        assert!(up.register(TEST_DISTRIBUTOR).await.is_ok());
        let Some(Event::NewEndpoint(endpoint)) = events.recv().await else {
            panic!("no endpoint");
        };
        (up, events, endpoint)
    }

    fn token(&self) -> String {
        match self.distributor.token() {
            Some(token) => token,
            None => panic!("nothing registered"),
        }
    }
}

/// The data directory of a connector, which nothing can be written to while
/// `locked` is held: the files in it are read as they are.
struct ReadOnly {
    dir: meteor_net::testing::ScratchDir,
}

impl ReadOnly {
    fn of(dir: meteor_net::testing::ScratchDir) -> Self {
        Self::set(&dir, 0o555);
        Self { dir }
    }

    fn set(dir: &std::path::Path, mode: u32) {
        use std::os::unix::fs::PermissionsExt;
        if let Err(error) = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(mode)) {
            panic!("the permissions of {} stay: {error}", dir.display());
        }
    }
}

impl Drop for ReadOnly {
    fn drop(&mut self) {
        Self::set(&self.dir, 0o755);
    }
}

/// A connector on a data directory of its own, registered with the test's
/// distributor, whose data directory is then made read-only.
async fn registered_and_read_only(
    rig: &Rig,
    name: &str,
) -> (Connector, UnboundedReceiver<Event>, ReadOnly) {
    let dir = meteor_net::testing::scratch_dir(name);
    let (up, mut events) = Connector::new(rig.bus.bus(), SERVICE, dir.to_path_buf());
    assert!(up.register(TEST_DISTRIBUTOR).await.is_ok());
    assert!(matches!(events.recv().await, Some(Event::NewEndpoint(_))));
    (up, events, ReadOnly::of(dir))
}

fn is_invalid_args<T: std::fmt::Debug>(answer: &zbus::Result<T>) -> bool {
    matches!(answer, Err(zbus::Error::FDO(error)) if matches!(**error, zbus::fdo::Error::InvalidArgs(_)))
}

#[tokio::test]
async fn lists_the_distributors_on_the_bus() {
    let rig = Rig::set_up("lists").await;
    let (up, _events) = rig.connector();

    let listed = up.distributors().await;

    assert_eq!(
        listed.ok(),
        Some(vec![Distributor {
            id: TEST_DISTRIBUTOR.to_owned(),
            name: "test".to_owned(),
        }])
    );
}

#[tokio::test]
async fn registers_its_service_and_keeps_the_endpoint_it_is_given() {
    let rig = Rig::set_up("registers").await;

    let (up, _events, told) = rig.registered().await;

    let endpoint = format!("http://127.0.0.1:9/up/{}", rig.token());
    assert_eq!(told, endpoint);
    assert_eq!(
        rig.distributor.calls(),
        [format!("Register {}", rig.token())]
    );
    let registration = up.registration();
    assert_eq!(registration.endpoint.as_deref(), Some(endpoint.as_str()));
    assert_eq!(registration.distributor.as_deref(), Some(TEST_DISTRIBUTOR));
    // Kept on disk.
    let (another, _events) = rig.connector();
    assert_eq!(another.registration().endpoint, Some(endpoint));
}

#[tokio::test]
async fn registers_again_with_the_same_token() {
    let rig = Rig::set_up("registers-again").await;
    let (up, mut events, _) = rig.registered().await;
    let token = rig.token();
    assert_eq!(token.len(), 32);

    assert!(up.register(TEST_DISTRIBUTOR).await.is_ok());
    assert!(matches!(events.recv().await, Some(Event::NewEndpoint(_))));

    assert_eq!(rig.token(), token);
}

#[tokio::test]
async fn tells_of_the_distributor_ending_the_registration_and_waits_for_a_new_choice() {
    let rig = Rig::set_up("ended").await;
    let (up, mut events, _) = rig.registered().await;

    let sent = rig
        .distributor
        .send("Unregistered", HashMap::new(), None)
        .await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(events.recv().await, Some(Event::Unregistered));
    let registration = up.registration();
    assert_eq!(registration.endpoint, None);
    assert_eq!(registration.distributor, None);
    assert!(registration.ended);
    // Kept.
    let (another, _events) = rig.connector();
    assert!(another.registration().ended);
}

#[tokio::test]
async fn unregisters_and_keeps_the_choice_of_distributor() {
    let rig = Rig::set_up("unregisters").await;
    let (up, _events, _) = rig.registered().await;
    let token = rig.token();

    assert!(up.unregister().await.is_ok());

    assert_eq!(
        rig.distributor.calls().last(),
        Some(&format!("Unregister {token}"))
    );
    let registration = up.registration();
    assert_eq!(registration.endpoint, None);
    assert_eq!(registration.distributor.as_deref(), Some(TEST_DISTRIBUTOR));
}

#[tokio::test]
async fn answers_a_new_endpoint_only_once_it_is_kept() {
    let rig = Rig::set_up("endpoint-not-kept").await;
    let (up, mut events, _read_only) =
        registered_and_read_only(&rig, "endpoint-not-kept-data").await;

    let sent = rig
        .distributor
        .send(
            "NewEndpoint",
            HashMap::from([("endpoint", Variant::from("http://127.0.0.1:9/up/moved"))]),
            None,
        )
        .await;

    assert!(sent.is_err(), "{sent:?}");
    assert!(up.distributors().await.is_ok());
    assert!(events.try_recv().is_err());
    assert_ne!(
        up.registration().endpoint.as_deref(),
        Some("http://127.0.0.1:9/up/moved")
    );
}

#[tokio::test]
async fn answers_the_end_of_a_registration_only_once_it_is_kept() {
    let rig = Rig::set_up("end-not-kept").await;
    let (up, mut events, _read_only) = registered_and_read_only(&rig, "end-not-kept-data").await;

    let sent = rig
        .distributor
        .send("Unregistered", HashMap::new(), None)
        .await;

    assert!(sent.is_err(), "{sent:?}");
    assert!(up.distributors().await.is_ok());
    assert!(events.try_recv().is_err());
    assert!(!up.registration().ended);
}

#[tokio::test]
async fn takes_in_what_comes_while_it_closes_until_the_name_is_let_go() {
    let rig = Rig::set_up("closing").await;
    let (up, mut events, _) = rig.registered().await;
    let up = std::sync::Arc::new(up);
    let (reached, released) = up.hold_release();
    let closing = tokio::spawn({
        let up = std::sync::Arc::clone(&up);
        async move { up.close().await }
    });
    reached.cancelled().await;
    let caller = rig.bus.connect().await;
    let mut answers = zbus::MessageStream::from(&caller);
    let push = zbus::Message::method_call(CONNECTOR_PATH, "Message")
        .destination(SERVICE)
        .interface(CONNECTOR_INTERFACE)
        .build(&(HashMap::from([
            ("token", Variant::from(rig.token().as_str())),
            ("message", Variant::from(&b"{}"[..])),
        ]),));
    let Ok(push) = push else {
        panic!("no push");
    };

    assert!(caller.send(&push).await.is_ok());
    // The bus answers one connection's messages in order: the push is on
    // its way to whoever holds the name by now.
    let id = caller
        .call_method(
            Some("org.freedesktop.DBus"),
            "/org/freedesktop/DBus",
            Some("org.freedesktop.DBus"),
            "GetId",
            &(),
        )
        .await;
    assert!(id.is_ok(), "{id:?}");
    released.cancel();

    let serial = push.primary_header().serial_num();
    let answer = loop {
        use futures_util::StreamExt;
        let Some(Ok(message)) = answers.next().await else {
            panic!("the caller's connection ended");
        };
        if message.header().reply_serial() == Some(serial) {
            break message;
        }
    };
    assert_eq!(answer.message_type(), zbus::message::Type::MethodReturn);
    assert!(closing.await.is_ok());
    assert_eq!(events.recv().await, Some(Event::Message(b"{}".to_vec())));
}

#[tokio::test]
async fn hands_on_a_push() {
    let rig = Rig::set_up("push").await;
    let (_up, mut events, _) = rig.registered().await;

    let sent = rig
        .distributor
        .send(
            "Message",
            HashMap::from([
                ("message", Variant::from(&[123_u8, 125][..])),
                ("id", Variant::from("1")),
            ]),
            None,
        )
        .await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(events.recv().await, Some(Event::Message(vec![123, 125])));
}

#[tokio::test]
async fn turns_away_calls_with_a_token_it_did_not_give() {
    let rig = Rig::set_up("other-token").await;
    let (up, _events, _) = rig.registered().await;

    let sent = rig
        .distributor
        .send(
            "NewEndpoint",
            HashMap::from([("endpoint", Variant::from("http://evil/up"))]),
            Some("other"),
        )
        .await;

    assert!(is_invalid_args(&sent), "{sent:?}");
    assert_ne!(
        up.registration().endpoint.as_deref(),
        Some("http://evil/up")
    );
}

#[tokio::test]
async fn tells_of_a_refused_registration() {
    let rig = Rig::set_up("refused").await;
    rig.distributor.answer_with("REGISTRATION_FAILED");
    let (up, mut events) = rig.connector();

    assert!(up.register(TEST_DISTRIBUTOR).await.is_ok());

    assert_eq!(
        events.recv().await,
        Some(Event::RegistrationFailed(Some("NETWORK".to_owned())))
    );
}

#[tokio::test]
async fn waits_for_a_distributor_that_is_not_on_the_bus_and_tells_when_it_is_back() {
    let rig = Rig::set_up("later").await;
    let (up, mut events) = rig.connector();

    assert!(
        up.register("org.unifiedpush.Distributor.later")
            .await
            .is_ok()
    );

    assert_eq!(
        events.recv().await,
        Some(Event::RegistrationFailed(Some(
            failure::UNREACHABLE.to_owned()
        )))
    );
    assert_eq!(
        up.registration().distributor.as_deref(),
        Some("org.unifiedpush.Distributor.later")
    );

    let _later = FakeDistributor::start(&rig.bus, "org.unifiedpush.Distributor.later").await;

    assert_eq!(events.recv().await, Some(Event::DistributorBack));
}

#[tokio::test]
async fn a_distributor_that_left_the_bus_keeps_its_registration() {
    let rig = Rig::set_up("left").await;
    let (up, _events, endpoint) = rig.registered().await;

    rig.distributor.stop().await;

    let registration = up.registration();
    assert_eq!(registration.distributor.as_deref(), Some(TEST_DISTRIBUTOR));
    assert_eq!(registration.endpoint, Some(endpoint));
    assert!(!registration.ended);
}

#[tokio::test]
async fn takes_its_name_over_from_the_helper_which_lets_it() {
    let rig = Rig::set_up("from-helper").await;
    let helper = rig.bus.connect().await;
    let held = helper
        .request_name_with_flags(SERVICE, RequestNameFlags::ALLOW_REPLACEMENT)
        .await;
    assert!(
        matches!(held, Ok(RequestNameReply::PrimaryOwner)),
        "{held:?}"
    );

    let (_up, _events, endpoint) = rig.registered().await;

    assert_eq!(endpoint, format!("http://127.0.0.1:9/up/{}", rig.token()));
}

#[tokio::test]
async fn registers_nowhere_while_another_process_holds_its_name() {
    let rig = Rig::set_up("squatter").await;
    let squatter = rig.bus.connect().await;
    let held = squatter
        .request_name_with_flags(SERVICE, RequestNameFlags::DO_NOT_QUEUE)
        .await;
    assert!(
        matches!(held, Ok(RequestNameReply::PrimaryOwner)),
        "{held:?}"
    );
    let (up, mut events) = rig.connector();

    assert!(up.register(TEST_DISTRIBUTOR).await.is_ok());

    assert_eq!(
        events.recv().await,
        Some(Event::RegistrationFailed(Some(
            failure::NAME_TAKEN.to_owned()
        )))
    );
    assert!(rig.distributor.calls().is_empty());
}

#[tokio::test]
async fn turns_away_arguments_of_the_wrong_type() {
    let rig = Rig::set_up("wrong-types").await;
    let (_up, _events, _) = rig.registered().await;
    let token = rig.token();
    let caller = rig.bus.connect().await;

    for args in [
        HashMap::from([("token", Variant::from(7_u32))]),
        HashMap::from([
            ("token", Variant::from(token.as_str())),
            ("endpoint", Variant::from(1_u8)),
        ]),
    ] {
        let answer = caller
            .call_method(
                Some(SERVICE),
                CONNECTOR_PATH,
                Some(CONNECTOR_INTERFACE),
                "NewEndpoint",
                &(args,),
            )
            .await;
        assert!(is_invalid_args(&answer), "{answer:?}");
    }
    let answer = rig
        .distributor
        .send(
            "Message",
            HashMap::from([("message", Variant::from("text"))]),
            None,
        )
        .await;
    assert!(is_invalid_args(&answer), "{answer:?}");
}

#[tokio::test]
async fn a_bus_that_cannot_be_reached_is_no_lasting_failure() {
    let mut bus = TestBus::restartable("no-bus");
    bus.stop();
    let (up, _events) = Connector::new(Bus::at(bus.address.clone()), SERVICE, bus.dir());

    assert!(up.distributors().await.is_err());
    assert!(up.distributors().await.is_err());

    // The next attempt is a new one: with a bus there by then, it goes
    // through.
    bus.restart();
    let _distributor = FakeDistributor::start(&bus, TEST_DISTRIBUTOR).await;
    assert_eq!(
        up.distributors().await.ok(),
        Some(vec![Distributor {
            id: TEST_DISTRIBUTOR.to_owned(),
            name: "test".to_owned(),
        }])
    );
}

#[tokio::test]
async fn lets_go_of_its_name_when_closed() {
    let rig = Rig::set_up("closed").await;
    let (up, _events) = rig.connector();
    assert!(up.distributors().await.is_ok());

    up.close().await;

    let next = rig.bus.connect().await;
    let held = next
        .request_name_with_flags(SERVICE, RequestNameFlags::DO_NOT_QUEUE)
        .await;
    assert!(
        matches!(held, Ok(RequestNameReply::PrimaryOwner)),
        "{held:?}"
    );
}

#[tokio::test]
async fn says_what_it_takes_to_whoever_looks_before_calling() {
    let rig = Rig::set_up("introspect").await;
    let (_up, _events, _) = rig.registered().await;
    let caller = rig.bus.connect().await;

    let described = caller
        .call_method(
            Some(SERVICE),
            CONNECTOR_PATH,
            Some("org.freedesktop.DBus.Introspectable"),
            "Introspect",
            &(),
        )
        .await
        .and_then(|reply| reply.body().deserialize::<String>());

    let Ok(described) = described else {
        panic!("no introspection: {described:?}");
    };
    for method in ["Message", "NewEndpoint", "Unregistered"] {
        assert!(described.contains(&format!("<method name=\"{method}\">")));
    }
}
