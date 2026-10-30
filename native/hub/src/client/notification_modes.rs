//! Per-room notification modes backed by the account's push rules, so the
//! homeserver's pushes and unread counts follow the same setting as local
//! notifications and it carries over to the user's other clients.

use super::{
    rooms::{push_room_summary_update, request_room_list_refresh},
    session::issuing_session_client,
};
use crate::dto::RoomNotificationModeData;
use crate::error::{HubError, HubResult};
use matrix_sdk::{
    Client, Room, RoomState,
    notification_settings::{IsEncrypted, IsOneToOne, NotificationSettings, RoomNotificationMode},
};
use once_cell::sync::Lazy;
use std::sync::Arc;
use tokio::sync::{RwLock, broadcast::error::RecvError};
use tokio_util::sync::CancellationToken;

/// One instance per session: it follows push rule changes from sync, which
/// a fresh `Client::notification_settings()` per room list rebuild would have
/// to re-read from the store every time.
static NOTIFICATION_SETTINGS: Lazy<RwLock<Option<InstalledSettings>>> =
    Lazy::new(|| RwLock::new(None));

/// Kept with the client it was made for, so that a command still running
/// against a replaced session never mixes that client with the next
/// session's push rules.
#[derive(Clone)]
struct InstalledSettings {
    client: Arc<Client>,
    settings: NotificationSettings,
}

impl InstalledSettings {
    fn for_client(&self, client: &Arc<Client>) -> Option<NotificationSettings> {
        Arc::ptr_eq(&self.client, client).then(|| self.settings.clone())
    }
}

/// Installs the session's settings and rebuilds the room list whenever the
/// push rules change, here or on another device.
pub(super) async fn start_notification_settings(client: &Arc<Client>, cancel: CancellationToken) {
    let settings = client.notification_settings().await;
    let mut changes = settings.subscribe_to_changes();
    *NOTIFICATION_SETTINGS.write().await = Some(InstalledSettings {
        client: client.clone(),
        settings,
    });
    tokio::spawn(async move {
        loop {
            tokio::select! {
                _ = cancel.cancelled() => break,
                change = changes.recv() => match change {
                    Ok(()) | Err(RecvError::Lagged(_)) => request_room_list_refresh(),
                    Err(RecvError::Closed) => break,
                },
            }
        }
    });
}

pub(super) async fn clear_notification_settings() {
    *NOTIFICATION_SETTINGS.write().await = None;
}

pub(super) async fn session_notification_settings(client: &Arc<Client>) -> NotificationSettings {
    let installed = NOTIFICATION_SETTINGS
        .read()
        .await
        .as_ref()
        .and_then(|installed| installed.for_client(client));
    match installed {
        Some(settings) => settings,
        None => client.notification_settings().await,
    }
}

pub(super) async fn effective_notification_mode(
    settings: &NotificationSettings,
    room: &Room,
) -> RoomNotificationModeData {
    let mode = match settings
        .get_user_defined_room_notification_mode(room.room_id())
        .await
    {
        Some(mode) => mode,
        None => {
            let is_encrypted = room.encryption_state().is_encrypted();
            let is_one_to_one = room.active_members_count() == 2;
            settings
                .get_default_room_notification_mode(
                    IsEncrypted::from(is_encrypted),
                    IsOneToOne::from(is_one_to_one),
                )
                .await
        }
    };
    mode_to_data(mode)
}

fn mode_to_data(mode: RoomNotificationMode) -> RoomNotificationModeData {
    match mode {
        RoomNotificationMode::AllMessages => RoomNotificationModeData::AllMessages,
        RoomNotificationMode::MentionsAndKeywordsOnly => RoomNotificationModeData::MentionsOnly,
        RoomNotificationMode::Mute => RoomNotificationModeData::Mute,
    }
}

fn mode_from_data(mode: RoomNotificationModeData) -> RoomNotificationMode {
    match mode {
        RoomNotificationModeData::AllMessages => RoomNotificationMode::AllMessages,
        RoomNotificationModeData::MentionsOnly => RoomNotificationMode::MentionsAndKeywordsOnly,
        RoomNotificationModeData::Mute => RoomNotificationMode::Mute,
    }
}

/// Writes the room's push rule and only then re-emits its summary, so the UI
/// never shows a mode the server did not accept. Bound to the session it was
/// issued in: a command queued by one account must not rewrite the push
/// rules of the next one, even when both are in the room.
pub async fn set_room_notification_mode(
    room_id: &str,
    mode: RoomNotificationModeData,
) -> HubResult<()> {
    let client = issuing_session_client().await?;
    let parsed_room_id = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    let room = client
        .get_room(&parsed_room_id)
        .ok_or_else(|| HubError::not_found("Room not found"))?;
    if !matches!(room.state(), RoomState::Joined) {
        return Err(HubError::invalid("Room is not in joined state"));
    }

    let settings = session_notification_settings(&client).await;
    settings
        .set_room_notification_mode(room.room_id(), mode_from_data(mode))
        .await
        .map_err(|error| HubError::sdk("Failed to update the room notification mode", &error))?;
    room.update_cached_user_defined_notification_mode(mode_from_data(mode));
    push_room_summary_update(room_id).await;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::session::{current_session, replace_session_for_tests, run_in_session};
    use crate::error::ErrorCode;
    use matrix_sdk::{
        SessionMeta, SessionTokens,
        authentication::matrix::MatrixSession,
        ruma::{owned_device_id, owned_user_id},
    };

    /// Logged in without any network, since reading the push rules
    /// requires a session.
    async fn offline_client() -> Arc<Client> {
        let client = match Client::builder()
            .homeserver_url("http://127.0.0.1:1")
            .build()
            .await
        {
            Ok(client) => client,
            Err(error) => panic!("building the client failed: {error:?}"),
        };
        let session = MatrixSession {
            meta: SessionMeta {
                user_id: owned_user_id!("@me:localhost"),
                device_id: owned_device_id!("DEVICE"),
            },
            tokens: SessionTokens {
                access_token: "token".to_owned(),
                refresh_token: None,
            },
        };
        if let Err(error) = client.restore_session(session).await {
            panic!("restoring the session failed: {error:?}");
        }
        Arc::new(client)
    }

    #[tokio::test]
    async fn a_command_from_a_replaced_session_changes_no_push_rules() {
        let issued = current_session();
        replace_session_for_tests();
        let result = run_in_session(
            issued,
            set_room_notification_mode("!room:localhost", RoomNotificationModeData::Mute),
        )
        .await;
        match result {
            Err(error) => assert_eq!(error.code, ErrorCode::Forbidden),
            Ok(()) => panic!("a stale command changed the notification mode"),
        }
    }

    #[tokio::test]
    async fn installed_settings_serve_only_the_client_they_were_made_for() {
        let own_client = offline_client().await;
        let next_client = offline_client().await;
        let installed = InstalledSettings {
            client: own_client.clone(),
            settings: own_client.notification_settings().await,
        };
        assert!(installed.for_client(&own_client).is_some());
        assert!(installed.for_client(&next_client).is_none());
    }

    #[test]
    fn modes_round_trip_between_the_sdk_and_the_dto() {
        for mode in [
            RoomNotificationModeData::AllMessages,
            RoomNotificationModeData::MentionsOnly,
            RoomNotificationModeData::Mute,
        ] {
            assert_eq!(mode_to_data(mode_from_data(mode)), mode);
        }
    }

    #[test]
    fn modes_use_camel_case_on_the_wire() {
        match serde_json::to_string(&RoomNotificationModeData::MentionsOnly) {
            Ok(encoded) => assert_eq!(encoded, "\"mentionsOnly\""),
            Err(error) => panic!("serializing failed: {error:?}"),
        }
        match serde_json::from_str::<RoomNotificationModeData>("\"mute\"") {
            Ok(decoded) => assert_eq!(decoded, RoomNotificationModeData::Mute),
            Err(error) => panic!("deserializing failed: {error:?}"),
        }
    }
}
