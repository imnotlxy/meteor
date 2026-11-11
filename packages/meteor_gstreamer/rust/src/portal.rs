//! The camera portal, the only way to a camera from inside Flatpak: the user
//! grants access once, and PipeWire then opens a remote that sees nothing
//! but cameras.

use crate::camera::CameraFailure;
use gio::prelude::*;
use gstreamer::glib;
use std::os::fd::OwnedFd;
use std::sync::Once;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc;

pub(crate) const DESTINATION: &str = "org.freedesktop.portal.Desktop";
pub(crate) const PATH: &str = "/org/freedesktop/portal/desktop";
pub(crate) const CAMERA: &str = "org.freedesktop.portal.Camera";
pub(crate) const REQUEST: &str = "org.freedesktop.portal.Request";
pub(crate) const NOT_ALLOWED: &str = "org.freedesktop.portal.Error.NotAllowed";

/// What the portal's `Response` signal says. Others are failures.
const RESPONSE_GRANTED: u32 = 0;
const RESPONSE_CANCELLED: u32 = 1;

/// The portal's own D-Bus errors, which GDBus turns into this domain once
/// registered, so they are told apart by code like any other `GError`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum PortalError {
    NotAllowed,
}

impl glib::error::ErrorDomain for PortalError {
    fn domain() -> glib::Quark {
        glib::Quark::from_str("meteor-portal-error-quark")
    }

    fn code(self) -> i32 {
        match self {
            Self::NotAllowed => 1,
        }
    }

    fn from(code: i32) -> Option<Self> {
        match code {
            1 => Some(Self::NotAllowed),
            _ => None,
        }
    }
}

fn register_errors() {
    static REGISTERED: Once = Once::new();
    REGISTERED.call_once(|| {
        gio::DBusError::register_error(
            <PortalError as glib::error::ErrorDomain>::domain(),
            glib::error::ErrorDomain::code(PortalError::NotAllowed),
            NOT_ALLOWED,
        );
    });
}

/// A portal call that failed: refused access reads as such, whether the
/// desktop locks the camera down or the user took access back.
fn failure(error: &glib::Error) -> CameraFailure {
    if error.matches(PortalError::NotAllowed) {
        CameraFailure::PermissionDenied
    } else {
        CameraFailure::Other
    }
}

/// The `(a{sv})` arguments of a portal method: a tuple of the dictionary
/// itself, where a tuple of a `Variant` would wrap it as `(v)`.
fn options(options: glib::VariantDict) -> glib::Variant {
    glib::Variant::tuple_from_iter([options.end()])
}

pub fn in_flatpak() -> bool {
    std::path::Path::new("/.flatpak-info").exists()
}

/// Asks for camera access on the session bus, which may show the user a
/// dialog and waits as long as they take, then opens the PipeWire remote
/// for the cameras. Cancelling `cancel` closes the dialog and ends the wait.
pub fn open_camera_remote(cancel: &gio::Cancellable) -> Result<OwnedFd, CameraFailure> {
    let connection = gio::bus_get_sync(gio::BusType::Session, Some(cancel))
        .map_err(|_| CameraFailure::Unavailable)?;
    open_remote_on(&connection, cancel)
}

pub(crate) fn open_remote_on(
    connection: &gio::DBusConnection,
    cancel: &gio::Cancellable,
) -> Result<OwnedFd, CameraFailure> {
    register_errors();
    let context = glib::MainContext::new();
    context
        .with_thread_default(|| open_in(connection, &context, cancel))
        .unwrap_or(Err(CameraFailure::Other))
}

fn open_in(
    connection: &gio::DBusConnection,
    context: &glib::MainContext,
    cancel: &gio::Cancellable,
) -> Result<OwnedFd, CameraFailure> {
    if !camera_present(connection, cancel)? {
        return Err(CameraFailure::NoCamera);
    }
    access_camera(connection, context, cancel)?;
    let (reply, fds) = connection
        .call_with_unix_fd_list_sync(
            Some(DESTINATION),
            PATH,
            CAMERA,
            "OpenPipeWireRemote",
            Some(&options(glib::VariantDict::new(None))),
            Some(glib::VariantTy::new("(h)").map_err(|_| CameraFailure::Other)?),
            gio::DBusCallFlags::NONE,
            -1,
            gio::UnixFDList::NONE,
            Some(cancel),
        )
        .map_err(|error| failure(&error))?;
    let (index,) = reply
        .get::<(glib::variant::Handle,)>()
        .ok_or(CameraFailure::Other)?;
    fds.ok_or(CameraFailure::Other)?
        .get(index.0)
        .map_err(|_| CameraFailure::Other)
}

/// Whether the portal knows a camera, which it tells without asking the
/// user for access.
pub fn is_camera_present(cancel: &gio::Cancellable) -> Result<bool, CameraFailure> {
    let connection = gio::bus_get_sync(gio::BusType::Session, Some(cancel))
        .map_err(|_| CameraFailure::Unavailable)?;
    camera_present(&connection, cancel)
}

/// A portal without the camera interface, as on desktops without a
/// PipeWire camera backend, has no camera to offer either.
fn camera_present(
    connection: &gio::DBusConnection,
    cancel: &gio::Cancellable,
) -> Result<bool, CameraFailure> {
    let reply = connection.call_sync(
        Some(DESTINATION),
        PATH,
        "org.freedesktop.DBus.Properties",
        "Get",
        Some(&(CAMERA, "IsCameraPresent").to_variant()),
        Some(glib::VariantTy::new("(v)").map_err(|_| CameraFailure::Other)?),
        gio::DBusCallFlags::NONE,
        -1,
        Some(cancel),
    );
    match reply {
        Ok(reply) => Ok(reply
            .get::<(glib::Variant,)>()
            .and_then(|(present,)| present.get::<bool>())
            .unwrap_or(false)),
        Err(error) if error.matches(gio::DBusError::ServiceUnknown) => {
            Err(CameraFailure::Unavailable)
        }
        Err(error)
            if error.matches(gio::DBusError::UnknownInterface)
                || error.matches(gio::DBusError::UnknownProperty)
                || error.matches(gio::DBusError::InvalidArgs) =>
        {
            Ok(false)
        }
        Err(error) => Err(failure(&error)),
    }
}

static TOKENS: AtomicU64 = AtomicU64::new(0);

/// Told each time the wait for the user's answer is about to block, for
/// tests to act once nothing but a wakeup can end it.
#[cfg(test)]
pub(crate) static BLOCKING: std::sync::Mutex<Option<mpsc::Sender<()>>> =
    std::sync::Mutex::new(None);

/// What ends the wait for the user's answer, besides cancelling.
enum Wake {
    Answered(Option<u32>),
    PortalLeft,
}

fn access_camera(
    connection: &gio::DBusConnection,
    context: &glib::MainContext,
    cancel: &gio::Cancellable,
) -> Result<(), CameraFailure> {
    let token = format!(
        "meteor_camera_{}_{}",
        std::process::id(),
        TOKENS.fetch_add(1, Ordering::Relaxed)
    );
    // Subscribed to before asking, at the path the portal will answer on,
    // so the answer cannot come before anyone listens for it.
    let sender = connection
        .unique_name()
        .ok_or(CameraFailure::Other)?
        .trim_start_matches(':')
        .replace('.', "_");
    let request_path = format!("{PATH}/request/{sender}/{token}");
    let (wake, woken) = mpsc::channel();
    let answered = wake.clone();
    let _response = connection.subscribe_to_signal(
        Some(DESTINATION),
        Some(REQUEST),
        Some("Response"),
        Some(&request_path),
        None,
        gio::DBusSignalFlags::NONE,
        move |signal| {
            // `(ua{sv})`, of which only the code matters here.
            let code = signal
                .parameters
                .try_child_value(0)
                .and_then(|code| code.get::<u32>());
            let _ = answered.send(Wake::Answered(code));
        },
    );
    // A portal that goes away never answers.
    let _owner = connection.subscribe_to_signal(
        Some("org.freedesktop.DBus"),
        Some("org.freedesktop.DBus"),
        Some("NameOwnerChanged"),
        Some("/org/freedesktop/DBus"),
        Some(DESTINATION),
        gio::DBusSignalFlags::NONE,
        move |signal| {
            let gone = signal
                .parameters
                .get::<(String, String, String)>()
                .is_some_and(|(_, _, owner)| owner.is_empty());
            if gone {
                let _ = wake.send(Wake::PortalLeft);
            }
        },
    );
    let woken_by_cancel = cancel.connect_cancelled({
        let context = context.clone();
        move |_| context.wakeup()
    });
    let result = wait_for_access(connection, context, cancel, &token, &woken);
    if let Some(handler) = woken_by_cancel {
        cancel.disconnect_cancelled(handler);
    }
    result
}

fn wait_for_access(
    connection: &gio::DBusConnection,
    context: &glib::MainContext,
    cancel: &gio::Cancellable,
    token: &str,
    woken: &mpsc::Receiver<Wake>,
) -> Result<(), CameraFailure> {
    if cancel.is_cancelled() {
        return Err(CameraFailure::Other);
    }
    let asked = glib::VariantDict::new(None);
    asked.insert("handle_token", token);
    // Not cancelled midway, which could leave a dialog nobody closes: the
    // portal answers at once, and a cancel from then on closes the request.
    let request = connection
        .call_sync(
            Some(DESTINATION),
            PATH,
            CAMERA,
            "AccessCamera",
            Some(&options(asked)),
            Some(glib::VariantTy::new("(o)").map_err(|_| CameraFailure::Other)?),
            gio::DBusCallFlags::NONE,
            -1,
            gio::Cancellable::NONE,
        )
        .map_err(|error| failure(&error))?
        .get::<(glib::variant::ObjectPath,)>()
        .ok_or(CameraFailure::Other)?
        .0;
    let wake = loop {
        if let Ok(wake) = woken.try_recv() {
            break wake;
        }
        if cancel.is_cancelled() {
            // Takes the dialog away; the portal answers nothing after.
            let _ = connection.call_sync(
                Some(DESTINATION),
                request.as_str(),
                REQUEST,
                "Close",
                None,
                None,
                gio::DBusCallFlags::NONE,
                -1,
                gio::Cancellable::NONE,
            );
            return Err(CameraFailure::Other);
        }
        #[cfg(test)]
        if let Some(blocking) = BLOCKING
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .as_ref()
        {
            let _ = blocking.send(());
        }
        // Returns with the answer, with the portal gone, or when cancelling
        // wakes the context.
        context.iteration(true);
    };
    match wake {
        Wake::Answered(Some(RESPONSE_GRANTED)) => Ok(()),
        Wake::Answered(Some(RESPONSE_CANCELLED)) => Err(CameraFailure::PermissionDenied),
        Wake::Answered(_) | Wake::PortalLeft => Err(CameraFailure::Other),
    }
}
