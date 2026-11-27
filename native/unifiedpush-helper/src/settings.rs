//! What the helper reads of the app's `settings.json` (`AppSettingsController`
//! in `lib/app_settings.dart`).

use std::{fs, path::Path};

const FILE: &str = "settings.json";
const UNIFIED_PUSH: &str = "unifiedpush";

#[derive(Debug, PartialEq, Eq)]
pub struct Settings {
    pub notifications_enabled: bool,
    pub notify_mentions_only: bool,
    pub push_provider: Option<String>,
    pub language: Option<String>,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            notifications_enabled: true,
            notify_mentions_only: false,
            push_provider: None,
            language: None,
        }
    }
}

impl Settings {
    /// The app's defaults where the file is missing or unreadable, as the app
    /// itself falls back to them. Its fields are read one by one, so a value
    /// of the wrong type spoils only that one.
    pub fn load(data_dir: &Path) -> Self {
        let Ok(bytes) = fs::read(data_dir.join(FILE)) else {
            return Self::default();
        };
        let Ok(serde_json::Value::Object(entries)) = serde_json::from_slice(&bytes) else {
            return Self::default();
        };
        let defaults = Self::default();
        Self {
            notifications_enabled: entries
                .get("notificationsEnabled")
                .and_then(serde_json::Value::as_bool)
                .unwrap_or(defaults.notifications_enabled),
            notify_mentions_only: entries
                .get("notifyMentionsOnly")
                .and_then(serde_json::Value::as_bool)
                .unwrap_or(defaults.notify_mentions_only),
            push_provider: entries
                .get("pushProviderId")
                .and_then(serde_json::Value::as_str)
                .map(str::to_owned),
            language: entries
                .get("language")
                .and_then(serde_json::Value::as_str)
                .map(str::to_owned),
        }
    }

    /// Only a push the user still wants through UnifiedPush is shown: one
    /// that comes after switching away is from a registration on its way out.
    pub fn takes_pushes(&self) -> bool {
        self.notifications_enabled && self.push_provider.as_deref() == Some(UNIFIED_PUSH)
    }
}
