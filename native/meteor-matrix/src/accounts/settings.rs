//! Settings of the device rather than of one account. Every account follows
//! them, and they hold from before the first one starts.

use std::sync::{Mutex, PoisonError};
use tokio::sync::watch;

/// Dart sets these before anything is restored and again whenever the user
/// flips a switch. A setting is a watch so that what depends on it, such as
/// the filter of an open timeline, can follow without a restart.
pub struct GlobalSettings {
    hide_unknown_events: watch::Sender<bool>,
    send_read_receipts: watch::Sender<bool>,
    notification_switches: Mutex<Option<NotificationSwitches>>,
}

/// The switches for notifications as the app has them right now, which is
/// what it goes by even where it could not write them to its settings file.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct NotificationSwitches {
    pub enabled: bool,
    pub mentions_only: bool,
}

impl Default for GlobalSettings {
    fn default() -> Self {
        Self {
            hide_unknown_events: watch::Sender::new(false),
            send_read_receipts: watch::Sender::new(true),
            notification_switches: Mutex::new(None),
        }
    }
}

impl GlobalSettings {
    pub fn hide_unknown_events(&self) -> bool {
        *self.hide_unknown_events.borrow()
    }

    /// Setting the value it has wakes nobody.
    pub fn set_hide_unknown_events(&self, hide: bool) {
        self.hide_unknown_events.send_if_modified(|hidden| {
            let changed = *hidden != hide;
            *hidden = hide;
            changed
        });
    }

    pub fn subscribe_to_hide_unknown_events(&self) -> watch::Receiver<bool> {
        self.hide_unknown_events.subscribe()
    }

    /// Whether reading a room tells its members with a public `m.read`
    /// receipt, rather than only the user's devices with `m.read.private`.
    pub fn send_read_receipts(&self) -> bool {
        *self.send_read_receipts.borrow()
    }

    pub fn set_send_read_receipts(&self, send: bool) {
        self.send_read_receipts.send_replace(send);
    }

    /// `None` in a process the app never told them, which reads the
    /// settings file instead.
    pub fn notification_switches(&self) -> Option<NotificationSwitches> {
        *self
            .notification_switches
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
    }

    pub fn set_notification_switches(&self, switches: NotificationSwitches) {
        *self
            .notification_switches
            .lock()
            .unwrap_or_else(PoisonError::into_inner) = Some(switches);
    }
}

#[cfg(test)]
mod tests {
    use super::GlobalSettings;

    #[test]
    fn read_receipts_are_sent_and_unknown_events_shown_until_told_otherwise() {
        let settings = GlobalSettings::default();
        assert!(settings.send_read_receipts());
        assert!(!settings.hide_unknown_events());
    }

    #[test]
    fn only_a_change_of_the_filter_wakes_those_following_it() {
        let settings = GlobalSettings::default();
        let mut following = settings.subscribe_to_hide_unknown_events();

        settings.set_hide_unknown_events(false);
        assert_eq!(following.has_changed().ok(), Some(false));

        settings.set_hide_unknown_events(true);
        assert_eq!(following.has_changed().ok(), Some(true));
        assert!(*following.borrow_and_update());
    }
}
