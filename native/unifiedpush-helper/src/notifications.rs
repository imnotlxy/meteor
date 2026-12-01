//! Shows a notification on the desktop, and makes its click open the room in
//! the app even after this process has ended.
//!
//! In the Flatpak that goes through the notification portal, as the app's
//! call notifications do: the portal keeps the notification by the app's ID
//! and, on a click, calls `org.freedesktop.Application.ActivateAction` on
//! the app's name, which the bus starts the app for if it does not run. The
//! app's `open-notification` action takes the room (`linux/runner`). Outside
//! the Flatpak the notification goes to `org.freedesktop.Notifications`,
//! whose clicks only reach a process that is still there.
//!
//! Either way it is sent with what the app sends its own with
//! (`meteor_dbus`), so that a notification looks the same whoever shows it.

use crate::present::Shown;
use meteor_dbus::{Image, portal, server};
use zbus::Connection;

/// Which way notifications go out.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Outlet {
    Portal,
    Server,
}

impl Outlet {
    /// The portal inside a Flatpak, as for the app's call notifications.
    pub fn here() -> Self {
        if meteor_dbus::in_flatpak() {
            Self::Portal
        } else {
            Self::Server
        }
    }
}

pub async fn show(connection: &Connection, outlet: Outlet, shown: &Shown) -> zbus::Result<()> {
    match outlet {
        Outlet::Portal => {
            portal::show_message(
                connection,
                &shown.id,
                &shown.title,
                &shown.body,
                &shown.target,
            )
            .await
        }
        Outlet::Server => {
            let image = shown
                .picture
                .as_deref()
                .and_then(|path| Image::from_png_file(path.as_ref()));
            server::show_once(connection, &shown.title, &shown.body, image.as_ref()).await
        }
    }
}
