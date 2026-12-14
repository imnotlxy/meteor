//! What the app's `settings.json` says of notifications, as
//! `AppSettingsController` (`lib/app_settings.dart`) writes it. Every process
//! that tells of an event reads it here, each time it has one to tell of: the
//! app, its push handlers, the notification service extensions and the
//! UnifiedPush helper then go by the same switches, flipped a moment ago or
//! long before the process started.

use crate::accounts::{GlobalSettings, NotificationSwitches};
use meteor_rules::unknown_msgtypes::{hidden_in_settings, read_receipts_sent_in_settings};
use serde_json::Value;
use std::path::Path;

const SETTINGS_FILE: &str = "settings.json";

/// The device's switches for notifications. Where the file is missing or
/// unreadable these are the app's defaults, as the app itself falls back to
/// them, and a value of the wrong type spoils only itself.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NotificationSettings {
    pub notifications_enabled: bool,
    pub notify_mentions_only: bool,
    /// Calls ring with alerts of their own where the platform has them.
    pub calls_enabled: bool,
    /// The `id` of the push provider the user chose; `None` while they chose
    /// none, which is no push.
    pub push_provider: Option<String>,
    /// `en`, `zh_Hans`, or anything else to follow the system.
    pub language: Option<String>,
    pub hide_unknown_events: bool,
    pub send_read_receipts: bool,
}

impl Default for NotificationSettings {
    fn default() -> Self {
        Self {
            notifications_enabled: true,
            notify_mentions_only: false,
            calls_enabled: false,
            push_provider: None,
            language: None,
            hide_unknown_events: false,
            send_read_receipts: true,
        }
    }
}

impl NotificationSettings {
    pub fn load(app_dir: &Path) -> Self {
        match std::fs::read(app_dir.join(SETTINGS_FILE)) {
            Ok(bytes) => Self::parse(&bytes),
            Err(_) => Self::default(),
        }
    }

    fn parse(bytes: &[u8]) -> Self {
        let defaults = Self::default();
        let Ok(Value::Object(entries)) = serde_json::from_slice(bytes) else {
            return defaults;
        };
        let flag = |name: &str, default: bool| {
            entries
                .get(name)
                .and_then(Value::as_bool)
                .unwrap_or(default)
        };
        let text = |name: &str| entries.get(name).and_then(Value::as_str).map(str::to_owned);
        Self {
            notifications_enabled: flag("notificationsEnabled", defaults.notifications_enabled),
            notify_mentions_only: flag("notifyMentionsOnly", defaults.notify_mentions_only),
            calls_enabled: flag("callsEnabled", defaults.calls_enabled),
            push_provider: text("pushProviderId"),
            language: text("language"),
            hide_unknown_events: hidden_in_settings(bytes),
            send_read_receipts: read_receipts_sent_in_settings(bytes),
        }
    }

    /// Whether a push that came through `provider` is still wanted: one that
    /// comes after the user switched away is from a registration on its way
    /// out.
    pub fn takes_pushes_of(&self, provider: &str) -> bool {
        self.notifications_enabled && self.push_provider.as_deref() == Some(provider)
    }

    /// With the switches the app told this process, which hold whatever its
    /// file says: the app goes by them even where it could not write them.
    pub(crate) fn with_switches(mut self, told: Option<NotificationSwitches>) -> Self {
        if let Some(told) = told {
            self.notifications_enabled = told.enabled;
            self.notify_mentions_only = told.mentions_only;
        }
        self
    }

    /// The settings a session is given, for a process that was not told them.
    pub(crate) fn for_session(&self) -> GlobalSettings {
        let settings = GlobalSettings::default();
        settings.set_hide_unknown_events(self.hide_unknown_events);
        settings.set_send_read_receipts(self.send_read_receipts);
        settings
    }
}

#[cfg(test)]
mod tests {
    use super::NotificationSettings;
    use crate::testing::scratch_dir;

    fn written(json: &str) -> NotificationSettings {
        let dir = scratch_dir("notification-settings");
        assert!(std::fs::write(dir.join("settings.json"), json).is_ok());
        NotificationSettings::load(&dir)
    }

    #[test]
    fn a_missing_file_gives_the_defaults_of_the_app() {
        let dir = scratch_dir("notification-settings-missing");
        let settings = NotificationSettings::load(&dir);
        assert_eq!(settings, NotificationSettings::default());
        assert!(settings.notifications_enabled);
        assert!(!settings.notify_mentions_only);
        assert!(!settings.calls_enabled);
        assert!(settings.send_read_receipts);
    }

    #[test]
    fn the_file_is_read_as_the_app_wrote_it() {
        let settings = written(
            r#"{"notificationsEnabled":false,"notifyMentionsOnly":true,"callsEnabled":true,
                "pushProviderId":"unifiedpush","language":"zh_Hans",
                "hideUnknownEvents":true,"sendReadReceipts":false}"#,
        );
        assert_eq!(
            settings,
            NotificationSettings {
                notifications_enabled: false,
                notify_mentions_only: true,
                calls_enabled: true,
                push_provider: Some("unifiedpush".to_owned()),
                language: Some("zh_Hans".to_owned()),
                hide_unknown_events: true,
                send_read_receipts: false,
            }
        );
    }

    #[test]
    fn a_value_of_the_wrong_type_spoils_only_itself() {
        let settings = written(r#"{"notificationsEnabled":"no","notifyMentionsOnly":true}"#);
        assert!(settings.notifications_enabled);
        assert!(settings.notify_mentions_only);
    }

    #[test]
    fn a_file_that_is_no_json_gives_the_defaults() {
        assert_eq!(written("{"), NotificationSettings::default());
    }

    #[test]
    fn only_the_chosen_provider_takes_pushes_and_only_while_notifications_are_on() {
        let chosen = written(r#"{"pushProviderId":"unifiedpush"}"#);
        assert!(chosen.takes_pushes_of("unifiedpush"));
        assert!(!chosen.takes_pushes_of("fcm"));
        let off = written(r#"{"pushProviderId":"unifiedpush","notificationsEnabled":false}"#);
        assert!(!off.takes_pushes_of("unifiedpush"));
        assert!(!NotificationSettings::default().takes_pushes_of("unifiedpush"));
    }
}
