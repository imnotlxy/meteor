//! The camera portal against a stand-in on a private bus, which answers as
//! told and reports what the scanner asked of it.

use crate::camera::CameraFailure;
use crate::portal::{self, CAMERA, DESTINATION, NOT_ALLOWED, PATH, REQUEST};
use gio::prelude::*;
use gstreamer::glib;
use std::os::fd::OwnedFd;
use std::sync::mpsc::{self, Receiver, Sender};
use std::thread::JoinHandle;
use std::time::Duration;

const WAIT: Duration = Duration::from_secs(20);

const INTERFACES: &str = r#"<node>
  <interface name="org.freedesktop.portal.Camera">
    <method name="AccessCamera">
      <arg type="a{sv}" name="options" direction="in"/>
      <arg type="o" name="handle" direction="out"/>
    </method>
    <method name="OpenPipeWireRemote">
      <arg type="a{sv}" name="options" direction="in"/>
      <arg type="h" name="fd" direction="out"/>
    </method>
    <property name="IsCameraPresent" type="b" access="read"/>
  </interface>
  <interface name="org.freedesktop.portal.Request">
    <method name="Close"/>
  </interface>
</node>"#;

#[derive(Clone, Copy)]
enum Access {
    /// Answers with this response code.
    Respond(u32),
    /// Refuses the call itself, as camera lockdown does.
    Refuse,
    /// Leaves the user deciding.
    Pending,
}

#[derive(Clone, Copy)]
enum Remote {
    Open,
    Refuse,
}

#[derive(Debug, PartialEq)]
enum Seen {
    Asked,
    Closed,
}

/// A private session bus, taken down with the test.
struct Bus(gio::TestDBus);

impl Bus {
    fn up() -> Self {
        let bus = gio::TestDBus::new(gio::TestDBusFlags::NONE);
        bus.up();
        Self(bus)
    }

    fn address(&self) -> String {
        match self.0.bus_address() {
            Some(address) => address.to_string(),
            None => panic!("the test bus has no address"),
        }
    }

    fn connect(&self) -> gio::DBusConnection {
        connect(&self.address())
    }
}

impl Drop for Bus {
    fn drop(&mut self) {
        self.0.down();
    }
}

fn connect(address: &str) -> gio::DBusConnection {
    let flags = gio::DBusConnectionFlags::AUTHENTICATION_CLIENT
        | gio::DBusConnectionFlags::MESSAGE_BUS_CONNECTION;
    match gio::DBusConnection::for_address_sync(address, flags, None, gio::Cancellable::NONE) {
        Ok(connection) => connection,
        Err(error) => panic!("could not connect to the test bus: {error}"),
    }
}

/// The stand-in portal, serving from its own thread until it leaves.
struct FakePortal {
    main_loop: glib::MainLoop,
    seen: Receiver<Seen>,
    thread: Option<JoinHandle<()>>,
}

impl FakePortal {
    fn start(bus: &Bus, access: Access, remote: Remote) -> Self {
        let address = bus.address();
        let (ready, started) = mpsc::channel();
        let (saw, seen) = mpsc::channel();
        let thread = std::thread::spawn(move || {
            let context = glib::MainContext::new();
            let served = context.with_thread_default(|| {
                let main_loop = glib::MainLoop::new(Some(&context), false);
                let connection = serve(&address, access, remote, saw);
                let _ = ready.send(main_loop.clone());
                main_loop.run();
                let _ = connection.close_sync(gio::Cancellable::NONE);
            });
            if served.is_err() {
                panic!("the portal's context was taken");
            }
        });
        let Ok(main_loop) = started.recv_timeout(WAIT) else {
            panic!("the portal did not start");
        };
        Self {
            main_loop,
            seen,
            thread: Some(thread),
        }
    }

    fn next(&self) -> Seen {
        match self.seen.recv_timeout(WAIT) {
            Ok(seen) => seen,
            Err(error) => panic!("the portal saw nothing: {error}"),
        }
    }

    /// Quits, which drops its name from the bus.
    fn leave(&mut self) {
        self.main_loop.quit();
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

impl Drop for FakePortal {
    fn drop(&mut self) {
        self.leave();
    }
}

fn serve(address: &str, access: Access, remote: Remote, saw: Sender<Seen>) -> gio::DBusConnection {
    let connection = connect(address);
    let node = match gio::DBusNodeInfo::for_xml(INTERFACES) {
        Ok(node) => node,
        Err(error) => panic!("bad interface XML: {error}"),
    };
    let (Some(camera), Some(request)) = (
        node.lookup_interface(CAMERA),
        node.lookup_interface(REQUEST),
    ) else {
        panic!("interfaces missing from the XML");
    };
    let registered = connection
        .register_object(PATH, &camera)
        .method_call(
            move |connection, sender, _, _, method, parameters, invocation| match method {
                "AccessCamera" => access_camera(
                    &connection,
                    sender.unwrap_or_default(),
                    &parameters,
                    invocation,
                    access,
                    &request,
                    &saw,
                ),
                "OpenPipeWireRemote" => open_remote(invocation, remote),
                _ => invocation.return_dbus_error(
                    "org.freedesktop.DBus.Error.UnknownMethod",
                    "no such method",
                ),
            },
        )
        .property(|_, _, _, _, _| true.to_variant())
        .build();
    if let Err(error) = registered {
        panic!("could not serve the portal: {error}");
    }
    let named = connection.call_sync(
        Some("org.freedesktop.DBus"),
        "/org/freedesktop/DBus",
        "org.freedesktop.DBus",
        "RequestName",
        Some(&(DESTINATION, 4u32).to_variant()),
        glib::VariantTy::new("(u)").ok(),
        gio::DBusCallFlags::NONE,
        -1,
        gio::Cancellable::NONE,
    );
    if let Err(error) = named {
        panic!("could not take the portal's name: {error}");
    }
    connection
}

fn access_camera(
    connection: &gio::DBusConnection,
    sender: &str,
    parameters: &glib::Variant,
    invocation: gio::DBusMethodInvocation,
    access: Access,
    request: &gio::DBusInterfaceInfo,
    saw: &Sender<Seen>,
) {
    if let Access::Refuse = access {
        invocation.return_dbus_error(NOT_ALLOWED, "Camera access is locked down");
        return;
    }
    let token = parameters
        .get::<(glib::VariantDict,)>()
        .and_then(|(options,)| options.lookup::<String>("handle_token").ok().flatten())
        .unwrap_or_default();
    let path = format!(
        "{PATH}/request/{}/{token}",
        sender.trim_start_matches(':').replace('.', "_")
    );
    let closed = saw.clone();
    let served = connection
        .register_object(&path, request)
        .method_call(move |_, _, _, _, _, _, invocation| {
            let _ = closed.send(Seen::Closed);
            invocation.return_value(None);
        })
        .build();
    if let Err(error) = served {
        panic!("could not serve the request: {error}");
    }
    let Ok(handle) = glib::variant::ObjectPath::try_from(path.clone()) else {
        panic!("bad request path {path}");
    };
    invocation.return_value(Some(&(handle,).to_variant()));
    match access {
        Access::Respond(code) => {
            let _ = connection.emit_signal(
                Some(sender),
                &path,
                REQUEST,
                "Response",
                Some(&(code, glib::VariantDict::new(None).end()).to_variant()),
            );
        }
        Access::Pending => {
            let _ = saw.send(Seen::Asked);
        }
        Access::Refuse => {}
    }
}

fn open_remote(invocation: gio::DBusMethodInvocation, remote: Remote) {
    match remote {
        Remote::Refuse => invocation.return_dbus_error(NOT_ALLOWED, "Camera access was taken back"),
        Remote::Open => {
            let fds = gio::UnixFDList::new();
            let appended = std::fs::File::open("/dev/null")
                .map_err(|error| error.to_string())
                .and_then(|file| fds.append(file).map_err(|error| error.to_string()));
            match appended {
                Ok(index) => invocation.return_value_with_unix_fd_list(
                    Some(&(glib::variant::Handle(index),).to_variant()),
                    Some(&fds),
                ),
                Err(error) => panic!("no fd to hand out: {error}"),
            }
        }
    }
}

/// Opens the remote on its own thread, as the scanner's listing does, for
/// the test to act while it waits.
fn opening(bus: &Bus, cancel: &gio::Cancellable) -> JoinHandle<Result<OwnedFd, CameraFailure>> {
    let connection = bus.connect();
    let cancel = cancel.clone();
    std::thread::spawn(move || portal::open_remote_on(&connection, &cancel))
}

fn open(bus: &Bus) -> Result<OwnedFd, CameraFailure> {
    match opening(bus, &gio::Cancellable::new()).join() {
        Ok(result) => result,
        Err(_) => panic!("opening the remote panicked"),
    }
}

fn joined(opening: JoinHandle<Result<OwnedFd, CameraFailure>>) -> Result<OwnedFd, CameraFailure> {
    match opening.join() {
        Ok(result) => result,
        Err(_) => panic!("opening the remote panicked"),
    }
}

#[test]
fn granted_access_opens_the_remote() {
    let bus = Bus::up();
    let _portal = FakePortal::start(&bus, Access::Respond(0), Remote::Open);
    assert!(open(&bus).is_ok());
}

#[test]
fn the_user_declining_is_a_permission_problem() {
    let bus = Bus::up();
    let _portal = FakePortal::start(&bus, Access::Respond(1), Remote::Open);
    assert_eq!(open(&bus).err(), Some(CameraFailure::PermissionDenied));
}

#[test]
fn access_the_portal_refuses_outright_is_a_permission_problem() {
    let bus = Bus::up();
    let _portal = FakePortal::start(&bus, Access::Refuse, Remote::Open);
    assert_eq!(open(&bus).err(), Some(CameraFailure::PermissionDenied));
}

#[test]
fn a_remote_refused_after_access_was_granted_is_a_permission_problem() {
    let bus = Bus::up();
    let _portal = FakePortal::start(&bus, Access::Respond(0), Remote::Refuse);
    assert_eq!(open(&bus).err(), Some(CameraFailure::PermissionDenied));
}

#[test]
fn other_answers_are_no_permission_problem() {
    let bus = Bus::up();
    let _portal = FakePortal::start(&bus, Access::Respond(2), Remote::Open);
    assert_eq!(open(&bus).err(), Some(CameraFailure::Other));
}

#[test]
fn cancelling_while_the_user_decides_closes_the_request() {
    let bus = Bus::up();
    let portal = FakePortal::start(&bus, Access::Pending, Remote::Open);
    let (blocking, blocked) = mpsc::channel();
    portal::BLOCKING
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .replace(blocking);
    let cancel = gio::Cancellable::new();
    let opening = opening(&bus, &cancel);
    assert_eq!(portal.next(), Seen::Asked);
    // Past its last look at the cancellable, so only the wakeup ends it.
    if blocked.recv_timeout(WAIT).is_err() {
        panic!("the wait never blocked");
    }

    cancel.cancel();

    assert_eq!(joined(opening).err(), Some(CameraFailure::Other));
    assert_eq!(portal.next(), Seen::Closed);
}

#[test]
fn a_portal_that_leaves_while_the_user_decides_ends_the_wait() {
    let bus = Bus::up();
    let mut portal = FakePortal::start(&bus, Access::Pending, Remote::Open);
    let opening = opening(&bus, &gio::Cancellable::new());
    assert_eq!(portal.next(), Seen::Asked);

    portal.leave();

    assert_eq!(joined(opening).err(), Some(CameraFailure::Other));
}
