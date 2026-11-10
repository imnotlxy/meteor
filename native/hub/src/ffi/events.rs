//! Delivers what the account runtime emits to Dart. Event names and payload
//! shapes are defined by `meteor_matrix::accounts::events` and mirrored by
//! `HubEvents` in `lib/services/native/hub.dart`.

use super::runtime::post_event;
#[cfg(feature = "headless")]
use super::runtime::room_for_events;
#[cfg(feature = "headless")]
use futures_util::future::BoxFuture;
use meteor_dto::{AccountId, CommandTroubleData, HubError, ShareProgressData};
use meteor_matrix::accounts::{AccountEvent, AppEvent, EventSink};

/// The [`EventSink`] of the app.
pub(super) struct DartEvents;

impl EventSink for DartEvents {
    fn emit(&self, account: &AccountId, event: AccountEvent) {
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

/// The command `request_id` failed with `error` and is trying again.
pub(super) fn emit_command_trouble(request_id: u64, error: HubError) {
    let trouble = CommandTroubleData {
        request_id,
        error_code: error.code.wire_name().to_owned(),
        message: error.message,
    };
    post("command_trouble", serde_json::to_string(&trouble), None);
}

/// How far the share the extension is sending has got.
pub(super) fn emit_share_progress(progress: ShareProgressData) {
    post("share_progress", serde_json::to_string(&progress), None);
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
