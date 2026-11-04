//! The "Hide unknown events" setting: whether messages of a `msgtype` Meteor
//! does not know are hidden, as the SDK's own timeline filter would, instead
//! of shown by their body as the spec has clients do.
//!
//! The timeline, the room list previews, thread lists and summaries, and
//! notifications all ask [`hides`], so they agree on which messages exist.

use crate::client::{rooms::list::request_room_list_refresh, timeline::refilter_open_timelines};
use matrix_sdk::ruma::events::room::message::MessageType;
use serde::Deserialize;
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

/// Whether a message of `msgtype` is left out while unknown events are
/// `hidden`.
pub(in crate::client) fn hides_msgtype(msgtype: &MessageType, hidden: bool) -> bool {
    hidden && matches!(msgtype, MessageType::_Custom(_))
}

/// [`hides_msgtype`] under the current setting.
pub(in crate::client) fn hides(msgtype: &MessageType) -> bool {
    hides_msgtype(msgtype, are_hidden())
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

/// The setting as Dart last saved it, for processes that resolve a push
/// without the app's hub, such as notification service extensions: nothing
/// there could have been told the setting.
pub(in crate::client) fn hidden_in_settings_file(data_dir: &Path) -> bool {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Settings {
        #[serde(default)]
        hide_unknown_events: bool,
    }
    std::fs::read(data_dir.join(SETTINGS_FILE))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Settings>(&bytes).ok())
        .is_some_and(|settings| settings.hide_unknown_events)
}

#[cfg(test)]
mod tests {
    use super::{hidden_in_settings_file, hides_msgtype};
    use matrix_sdk::ruma::events::room::message::MessageType;
    use serde_json::json;

    #[test]
    fn only_unknown_msgtypes_are_hidden_and_only_while_the_setting_is_on() {
        let custom = MessageType::new(
            "org.example.weather",
            "Sunny".to_owned(),
            Default::default(),
        );
        let Ok(custom) = custom else {
            panic!("a custom msgtype builds");
        };
        let text = MessageType::text_plain("hi");
        assert!(hides_msgtype(&custom, true));
        assert!(!hides_msgtype(&custom, false));
        assert!(!hides_msgtype(&text, true));
    }

    #[test]
    fn the_settings_file_is_read_leniently() -> Result<(), Box<dyn std::error::Error>> {
        let dir =
            std::env::temp_dir().join(format!("meteor-unknown-msgtypes-{}", std::process::id()));
        std::fs::create_dir_all(&dir)?;
        let file = dir.join("settings.json");
        let _ = std::fs::remove_file(&file);
        assert!(!hidden_in_settings_file(&dir));

        std::fs::write(&file, b"not json")?;
        assert!(!hidden_in_settings_file(&dir));

        std::fs::write(&file, serde_json::to_vec(&json!({ "themeMode": "dark" }))?)?;
        assert!(!hidden_in_settings_file(&dir));

        std::fs::write(
            &file,
            serde_json::to_vec(&json!({ "themeMode": "dark", "hideUnknownEvents": true }))?,
        )?;
        let hidden = hidden_in_settings_file(&dir);
        std::fs::remove_dir_all(&dir)?;
        assert!(hidden);
        Ok(())
    }
}
