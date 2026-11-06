//! The "Hide unknown events" setting: whether messages of a `msgtype` Meteor
//! does not know are hidden instead of shown by their body as the spec has
//! clients do. The timeline, the room list previews, thread lists and
//! notifications all ask here, so they agree on which messages exist.

use ruma::events::room::message::MessageType;
use serde::Deserialize;

/// Whether a message of `msgtype` is left out while unknown events are
/// `hidden`.
pub fn hides_msgtype(msgtype: &MessageType, hidden: bool) -> bool {
    hidden && matches!(msgtype, MessageType::_Custom(_))
}

/// The setting as Dart saved it in `settings_json`, for processes that
/// resolve a push without the app's hub, such as notification service
/// extensions: nothing there could have been told the setting.
pub fn hidden_in_settings(settings_json: &[u8]) -> bool {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Settings {
        #[serde(default)]
        hide_unknown_events: bool,
    }
    serde_json::from_slice::<Settings>(settings_json)
        .is_ok_and(|settings| settings.hide_unknown_events)
}

#[cfg(test)]
mod tests {
    use super::{hidden_in_settings, hides_msgtype};
    use ruma::events::room::message::MessageType;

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
    fn the_settings_are_read_leniently() {
        assert!(!hidden_in_settings(b""));
        assert!(!hidden_in_settings(b"not json"));
        assert!(!hidden_in_settings(br#"{"themeMode":"dark"}"#));
        assert!(hidden_in_settings(
            br#"{"themeMode":"dark","hideUnknownEvents":true}"#
        ));
    }
}
