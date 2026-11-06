//! The "Hide unknown events" setting: whether messages of a `msgtype` Meteor
//! does not know are hidden, as the SDK's own timeline filter would, instead
//! of shown by their body as the spec has clients do.
//!
//! The timeline, the room list previews, thread lists and summaries, and
//! notifications all ask [`hides`], so they agree on which messages exist.

use crate::client::{rooms::list::request_room_list_refresh, timeline::refilter_open_timelines};
use matrix_sdk::ruma::events::room::message::MessageType;
use std::{
    path::Path,
    sync::atomic::{AtomicBool, Ordering},
};

/// Set from Dart's settings before a session is restored, and again
/// whenever the user flips the switch. A device setting, not an account's,
/// so it stays process-wide.
static HIDDEN: AtomicBool = AtomicBool::new(false);

/// Dart's settings file in the app data directory, see `AppSettingsController`.
const SETTINGS_FILE: &str = "settings.json";

pub(in crate::client) fn are_hidden() -> bool {
    HIDDEN.load(Ordering::Acquire)
}

/// [`hides_msgtype`] under the current setting.
pub(in crate::client) fn hides(msgtype: &MessageType) -> bool {
    meteor_rules::unknown_msgtypes::hides_msgtype(msgtype, are_hidden())
}

#[cfg(test)]
pub(in crate::client) fn set_hidden_for_tests(hide: bool) {
    HIDDEN.store(hide, Ordering::Release);
}

/// Applies the setting. Open timelines are rebuilt with the new filter, then
/// the room list previews refreshed from them, so nothing needs a restart.
pub async fn set_hide_unknown_events(hide: bool) {
    if HIDDEN.swap(hide, Ordering::AcqRel) == hide {
        return;
    }
    refilter_open_timelines().await;
    request_room_list_refresh();
}

/// The setting as Dart last saved it, see [`meteor_rules::unknown_msgtypes`].
pub(in crate::client) fn hidden_in_settings_file(data_dir: &Path) -> bool {
    std::fs::read(data_dir.join(SETTINGS_FILE))
        .is_ok_and(|bytes| meteor_rules::unknown_msgtypes::hidden_in_settings(&bytes))
}
