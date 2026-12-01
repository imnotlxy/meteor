//! Delivers what the account runtime emits to Dart. Event names and payload
//! shapes are defined by `meteor_matrix::accounts::events`, and those of the
//! shell itself here; the streams of `HubEvents` in Dart are generated from
//! both.

use super::runtime::post_event;
#[cfg(feature = "headless")]
use super::runtime::room_for_events;
#[cfg(feature = "headless")]
use futures_util::future::BoxFuture;
use meteor_dto::{
    AccountId, CommandTroubleData, DesktopCallPressData, DesktopNotificationEventData, HubError,
    ShareProgressData, UnifiedPushEventData,
};
use meteor_matrix::accounts::{AccountEvent, AppEvent, EventSink};

/// The [`EventSink`] of the app.
pub(super) struct DartEvents;

impl EventSink for DartEvents {
    fn emit(&self, account: &AccountId, event: AccountEvent) {
        #[cfg(target_os = "linux")]
        if let AccountEvent::Notification(news) = &event {
            super::desktop::tell_of(account, news);
        }
        post(event.name(), event.to_json(), Some(account));
    }

    fn emit_app(&self, event: AppEvent) {
        post(event.name(), event.to_json(), None);
    }

    #[cfg(feature = "headless")]
    fn room_for_events(&self) -> BoxFuture<'static, ()> {
        room_for_events()
    }
}

meteor_matrix::events! {
    /// An event of the shell itself, which no account and no sink is behind.
    ShellEvent {
        /// A command failed and is trying again; see `CommandCancellation`.
        #[dart(manual)]
        CommandTrouble(CommandTroubleData) = "command_trouble",
        /// How far the share the extension is sending has got.
        ShareProgress(ShareProgressData) = "share_progress",
        /// What the user did with a room's notification on the Linux
        /// desktop, with what it leads to by then.
        #[dart(name = "desktopNotifications")]
        DesktopNotification(DesktopNotificationEventData) = "desktop_notification",
        /// A press on the notification of a ringing call on the Linux
        /// desktop.
        #[dart(name = "desktopCallPresses")]
        DesktopCallPressed(DesktopCallPressData) = "desktop_call_pressed",
        /// What a UnifiedPush distributor told the app on Linux, or what
        /// became of a registration.
        UnifiedPush(UnifiedPushEventData) = "unified_push",
    }
}

fn emit_of_the_shell(event: ShellEvent) {
    post(event.name(), event.to_json(), None);
}

/// The command `request_id` failed with `error` and is trying again.
pub(super) fn emit_command_trouble(request_id: u64, error: HubError) {
    emit_of_the_shell(ShellEvent::CommandTrouble(CommandTroubleData {
        request_id,
        error_code: error.code.wire_name().to_owned(),
        message: error.message,
    }));
}

/// How far the share the extension is sending has got.
pub(super) fn emit_share_progress(progress: ShareProgressData) {
    emit_of_the_shell(ShellEvent::ShareProgress(progress));
}

/// What the user did with a room's notification on the Linux desktop.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(super) fn emit_desktop_notification(event: DesktopNotificationEventData) {
    emit_of_the_shell(ShellEvent::DesktopNotification(event));
}

/// A press on the notification of a ringing call on the Linux desktop.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(super) fn emit_desktop_call_pressed(pressed: DesktopCallPressData) {
    emit_of_the_shell(ShellEvent::DesktopCallPressed(pressed));
}

/// What a UnifiedPush distributor said on Linux.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(super) fn emit_unified_push(event: UnifiedPushEventData) {
    emit_of_the_shell(ShellEvent::UnifiedPush(event));
}

fn post(name: &str, json: serde_json::Result<String>, account: Option<&AccountId>) {
    match json {
        Ok(json) => post_event(name, json, account),
        Err(error) => eprintln!("meteor: failed to encode event {name}: {error}"),
    }
}

#[cfg(test)]
mod tests {
    use super::DartEvents;
    use crate::ffi::runtime::posted_events_for_tests;
    use meteor_dto::AccountId;
    use meteor_matrix::accounts::{AccountEvent, AppEvent, EventSink};
    use serde_json::json;

    #[test]
    fn an_event_of_the_app_reaches_the_port_under_its_name_without_an_account() {
        DartEvents.emit_app(AppEvent::SessionRestored(true));
        assert_eq!(
            posted_events_for_tests("session_restored"),
            [(None, json!(true))]
        );
    }

    #[test]
    fn an_event_of_an_account_says_whose_it_is() {
        let account = AccountId::new("k3j9");
        DartEvents.emit(
            &account,
            AccountEvent::RoomDetailsChanged("!r:x".to_owned()),
        );
        assert_eq!(
            posted_events_for_tests("room_details_changed"),
            [(Some("k3j9".to_owned()), json!("!r:x"))]
        );
    }
}
