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

use crate::present::Shown;
use std::collections::HashMap;
use zbus::{Connection, Variant};

const PORTAL: &str = "org.freedesktop.portal.Desktop";
const PORTAL_PATH: &str = "/org/freedesktop/portal/desktop";
const PORTAL_INTERFACE: &str = "org.freedesktop.portal.Notification";
const SERVER: &str = "org.freedesktop.Notifications";
const SERVER_PATH: &str = "/org/freedesktop/Notifications";
const APP_ID: &str = "cc.lxy.meteor";
const APP_NAME: &str = "Meteor";
/// The action of the app's GApplication that opens a notification's room.
pub const OPEN_ACTION: &str = "app.open-notification";
const CATEGORY: &str = "im.received";
const SERVER_DEFAULT_TIMEOUT: i32 = -1;

/// Which way notifications go out.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Outlet {
    Portal,
    Server,
}

impl Outlet {
    /// The portal inside a Flatpak, as for the app's call notifications.
    pub fn here() -> Self {
        if std::env::var_os("FLATPAK_ID").is_some() {
            Self::Portal
        } else {
            Self::Server
        }
    }
}

pub async fn show(connection: &Connection, outlet: Outlet, shown: &Shown) -> zbus::Result<()> {
    match outlet {
        Outlet::Portal => {
            let target = (
                shown.target.account.as_str(),
                shown.target.room.as_str(),
                shown.target.event.as_str(),
            );
            let options: HashMap<&str, Variant<'_>> = HashMap::from([
                ("title", Variant::from(shown.title.as_str())),
                ("body", Variant::from(shown.body.as_str())),
                ("priority", Variant::from("high")),
                ("default-action", Variant::from(OPEN_ACTION)),
                ("default-action-target", Variant::from(target)),
            ]);
            connection
                .call_method(
                    Some(PORTAL),
                    PORTAL_PATH,
                    Some(PORTAL_INTERFACE),
                    "AddNotification",
                    &(shown.id.as_str(), options),
                )
                .await?;
        }
        Outlet::Server => {
            let hints: HashMap<&str, Variant<'_>> = HashMap::from([
                ("desktop-entry", Variant::from(APP_ID)),
                ("category", Variant::from(CATEGORY)),
            ]);
            let actions: Vec<&str> = Vec::new();
            connection
                .call_method(
                    Some(SERVER),
                    SERVER_PATH,
                    Some(SERVER),
                    "Notify",
                    &(
                        APP_NAME,
                        0_u32,
                        APP_ID,
                        shown.title.as_str(),
                        shown.body.as_str(),
                        actions,
                        hints,
                        SERVER_DEFAULT_TIMEOUT,
                    ),
                )
                .await?;
        }
    }
    Ok(())
}
