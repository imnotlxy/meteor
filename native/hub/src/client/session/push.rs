//! Push notifications: pusher registration with the homeserver and resolving
//! `event_id_only` pushes into displayable content.
//!
//! Resolution has two modes. When the main client is running in this process
//! (Android background isolate while the app is alive) the event is fetched
//! through it and decryption piggybacks on the running sync. Otherwise (iOS and
//! macOS notification service extensions, Android with a dead app process) a
//! short-lived standalone client is restored from the shared session store and
//! `NotificationClient` takes care of fetching missing room keys.

use super::layout::AccountDir;
use super::lifecycle::{current_client, running_session, with_standalone_client};
use super::registry::{self, Session};
use super::{layout, legacy_layout};
use crate::client::messages::content::{
    MediaPreviewHints, poll_start_question, room_preview_from_msgtype, sticker_preview,
};
use crate::client::rooms::list::{known_room_name, room_identity};
use crate::client::timeline::room_events::{RoomEventDraft, sync_state_event};
use crate::client::timeline::unknown_msgtypes;
use crate::dto::{MessagePreviewData, PushNotificationData, PushNotificationStatus};
use crate::error::{HubError, HubResult};
use crate::ffi::runtime;
use matrix_sdk::{
    Client, Room,
    deserialized_responses::{TimelineEvent, TimelineEventKind},
    media::{MediaFormat, MediaRequestParameters, MediaThumbnailSettings},
    ruma::{
        EventId, OwnedEventId, OwnedMxcUri, OwnedRoomId, RoomId, UserId,
        api::{
            client::push::{Pusher, PusherIds, PusherInit, PusherKind},
            error::ErrorKind,
        },
        events::room::MediaSource,
        events::{
            AnySyncMessageLikeEvent, AnySyncTimelineEvent, SyncMessageLikeEvent,
            room::{encrypted::OriginalSyncRoomEncryptedEvent, message::SyncRoomMessageEvent},
        },
        push::{Action, HttpPusherData, PushFormat},
        serde::Raw,
    },
};
use matrix_sdk_ui::notification_client::{
    NotificationClient, NotificationEvent, NotificationItem, NotificationProcessSetup,
    NotificationStatus,
};
use std::{path::Path, sync::Arc, sync::mpsc::RecvTimeoutError, time::Duration};

const APP_DISPLAY_NAME: &str = "Meteor";
const STANDALONE_LOCK_HOLDER: &str = "push";
/// Notification service extensions get roughly 30 seconds; leave headroom for
/// the caller to fall back to the generic payload.
const STANDALONE_TIMEOUT: Duration = Duration::from_secs(20);
/// The background push handler (FCM on Android) waits here, and the system
/// stops a handler that runs past its time limit before it can show anything;
/// giving up first leaves it time to show the generic notification instead.
const IN_PROCESS_TIMEOUT: Duration = Duration::from_secs(25);
/// The avatar is decoration; never let it eat into the event fetch budget.
const AVATAR_DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(5);
const AVATAR_THUMBNAIL_SIZE: u32 = 128;
const AVATAR_CACHE_DIR: &str = "notification_avatars";
/// Names the account's directory (see [`super::layout`]) in the push, so that it can
/// be traced back to the account it is for. Sent inside
/// [`DEFAULT_PAYLOAD_PUSHER_DATA`]: of the pusher's data, that is all Sygnal
/// copies into a push, at its top level, while hedwig passes the whole data
/// on as JSON in the push's `devices`. The push entry points read both.
const ACCOUNT_PUSHER_DATA: &str = "meteor_account";
const DEFAULT_PAYLOAD_PUSHER_DATA: &str = "default_payload";

pub struct SetPusherRequest {
    pub pushkey: String,
    pub app_id: String,
    pub gateway_url: String,
    pub data_message: Option<String>,
    pub device_display_name: Option<String>,
    pub lang: String,
}

pub async fn set_pusher(request: SetPusherRequest) -> HubResult<()> {
    let client = current_client().await?;

    let device_display_name = match request.device_display_name {
        Some(name) if !name.trim().is_empty() => name,
        _ => own_device_display_name(&client)
            .await
            .unwrap_or_else(|| APP_DISPLAY_NAME.to_owned()),
    };

    let mut data = HttpPusherData::new(request.gateway_url);
    data.format = Some(PushFormat::EventIdOnly);
    if let Some(data_message) = request.data_message {
        data.data.insert(
            "data_message".to_owned(),
            serde_json::Value::String(data_message),
        );
    }
    if let Some(account_id) = registry::running().account_dir().and_then(AccountDir::id) {
        data.data.insert(
            DEFAULT_PAYLOAD_PUSHER_DATA.to_owned(),
            serde_json::json!({ ACCOUNT_PUSHER_DATA: account_id }),
        );
    }

    let pusher: Pusher = PusherInit {
        ids: PusherIds::new(request.pushkey, request.app_id),
        kind: PusherKind::Http(data),
        app_display_name: APP_DISPLAY_NAME.to_owned(),
        device_display_name,
        profile_tag: None,
        lang: request.lang,
    }
    .into();

    // `append = true`: every account signed in on this device registers the
    // same push key, and without it a homeserver drops the pushers of the
    // other accounts it hosts.
    client
        .pusher()
        .set(pusher, true)
        .await
        .map_err(|e| HubError::sdk("Failed to register pusher", &e))
}

pub async fn delete_pusher(pushkey: String, app_id: String) -> HubResult<()> {
    let client = current_client().await?;
    client
        .pusher()
        .delete(PusherIds::new(pushkey, app_id))
        .await
        .map_err(|e| HubError::sdk("Failed to delete pusher", &e))
}

async fn own_device_display_name(client: &Client) -> Option<String> {
    let own_device_id = client.device_id()?;
    let devices = client.devices().await.ok()?.devices;
    devices
        .into_iter()
        .find(|device| device.device_id == own_device_id)
        .and_then(|device| device.display_name)
        .filter(|name| !name.trim().is_empty())
}

/// Resolves a push into displayable content, blocking the calling thread.
/// Safe to call from any non-runtime thread; never panics on bad input.
/// `account_id` is what the push carried under [`ACCOUNT_PUSHER_DATA`]: a
/// push naming an account that is gone is dropped without showing anything,
/// and one naming none is for the one account signed in.
pub fn fetch_push_notification_blocking(
    data_dir: &str,
    account_id: Option<&str>,
    room_id: &str,
    event_id: &str,
) -> PushNotificationData {
    let (Ok(parsed_room_id), Ok(parsed_event_id)) =
        (RoomId::parse(room_id), EventId::parse(event_id))
    else {
        return PushNotificationData::failed(room_id, event_id, "Invalid room or event id");
    };

    let data_dir = Path::new(data_dir);
    // Held until the client is closed, its tokens written back included.
    let layout_hold = match layout::hold_layout(data_dir) {
        Ok(layout) => layout,
        Err(error) => {
            return PushNotificationData::failed(
                room_id,
                event_id,
                format!("Failed to lock the data directory: {error}"),
            );
        }
    };
    let Some(account) = legacy_layout::account_for_push(data_dir, account_id) else {
        return if account_id.is_some() {
            PushNotificationData::empty(
                PushNotificationStatus::FilteredOut,
                &parsed_room_id,
                &parsed_event_id,
            )
        } else {
            PushNotificationData::failed(room_id, event_id, "No account to fetch the push with")
        };
    };
    if let Some(client) = client_of_account(&running_session(), &account) {
        drop(layout_hold);
        return fetch_in_process(client, data_dir, parsed_room_id, parsed_event_id);
    }
    let hides_unknown_msgtypes = unknown_msgtypes::hidden_in_settings_file(data_dir);
    fetch_standalone(
        data_dir,
        account.path(),
        parsed_room_id,
        parsed_event_id,
        hides_unknown_msgtypes,
    )
}

/// The client of `session` if it runs `account`. A push of any other account
/// must not be read with it, which could not decrypt it anyway.
fn client_of_account(session: &Session, account: &AccountDir) -> Option<Arc<Client>> {
    session
        .account_dir()
        .is_some_and(|running| running.id() == account.id())
        .then(|| session.client().cloned())
        .flatten()
}

fn fetch_in_process(
    client: Arc<Client>,
    data_dir: &Path,
    room_id: OwnedRoomId,
    event_id: OwnedEventId,
) -> PushNotificationData {
    let Some(handle) = runtime::handle() else {
        return PushNotificationData::failed(&room_id, &event_id, "Hub runtime not running");
    };

    let task_room_id = room_id.clone();
    let task_event_id = event_id.clone();
    let task_data_dir = data_dir.to_path_buf();
    let fetch = async move {
        let mut result = fetch_with_client(
            &client,
            &task_room_id,
            &task_event_id,
            unknown_msgtypes::are_hidden(),
        )
        .await;
        if let Ok(data) = &mut result {
            attach_room_avatar(&client, &task_data_dir, data).await;
        }
        result
    };

    match wait_on_runtime(&handle, IN_PROCESS_TIMEOUT, fetch) {
        Ok(Ok(data)) => data,
        Ok(Err(error)) => PushNotificationData::failed(&room_id, &event_id, error),
        Err(RecvTimeoutError::Timeout) => {
            PushNotificationData::failed(&room_id, &event_id, "Timed out fetching event")
        }
        Err(RecvTimeoutError::Disconnected) => {
            PushNotificationData::failed(&room_id, &event_id, "Fetching the event failed")
        }
    }
}

/// Runs `task` on the hub runtime and blocks this thread until it finishes or
/// `limit` elapses. A task given up on is aborted, so pushes that keep
/// arriving while the homeserver is unreachable do not pile up fetches.
fn wait_on_runtime<T: Send + 'static>(
    handle: &tokio::runtime::Handle,
    limit: Duration,
    task: impl Future<Output = T> + Send + 'static,
) -> Result<T, RecvTimeoutError> {
    let (tx, rx) = std::sync::mpsc::channel();
    let running = handle.spawn(async move {
        let _ = tx.send(task.await);
    });
    let result = rx.recv_timeout(limit);
    if result.is_err() {
        running.abort();
    }
    result
}

fn fetch_standalone(
    data_dir: &Path,
    account_dir: &Path,
    room_id: OwnedRoomId,
    event_id: OwnedEventId,
    hides_unknown_msgtypes: bool,
) -> PushNotificationData {
    let Ok(rt) = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    else {
        return PushNotificationData::failed(&room_id, &event_id, "Failed to start runtime");
    };

    let result = rt.block_on(fetch_with_standalone_client(
        data_dir,
        account_dir,
        &room_id,
        &event_id,
        hides_unknown_msgtypes,
    ));
    // The SDK leaves background tasks behind; do not wait for them.
    rt.shutdown_background();

    result.unwrap_or_else(|error| PushNotificationData::failed(&room_id, &event_id, error))
}

async fn fetch_with_standalone_client(
    data_dir: &Path,
    account_dir: &Path,
    room_id: &RoomId,
    event_id: &EventId,
    hides_unknown_msgtypes: bool,
) -> Result<PushNotificationData, String> {
    with_standalone_client(
        account_dir,
        STANDALONE_LOCK_HOLDER,
        room_id,
        tokio::time::Instant::now() + STANDALONE_TIMEOUT,
        |client| async move {
            let notification_client = NotificationClient::new(
                client.clone(),
                NotificationProcessSetup::MultipleProcesses,
            )
            .await
            .map_err(|e| format!("Failed to create notification client: {e}"))?;
            let mut data = notification_data(
                &client,
                &notification_client,
                room_id,
                event_id,
                hides_unknown_msgtypes,
            )
            .await?;
            attach_room_avatar(&client, data_dir, &mut data).await;
            Ok(data)
        },
    )
    .await
}

async fn notification_data(
    client: &Client,
    notification_client: &NotificationClient,
    room_id: &RoomId,
    event_id: &EventId,
    hides_unknown_msgtypes: bool,
) -> Result<PushNotificationData, String> {
    let status = match notification_client
        .get_notification(room_id, event_id)
        .await
    {
        Ok(status) => status,
        // Homeservers without sliding sync fail the first strategy outright;
        // `/context` only needs the room to be in the state store.
        Err(sliding_sync_error) => notification_client
            .get_notification_with_context(room_id, event_id)
            .await
            .map_err(|e| format!("{sliding_sync_error}; {e}"))?,
    };

    Ok(match status {
        NotificationStatus::Event(item) => {
            let own_user_id = client
                .user_id()
                .map(ToString::to_string)
                .unwrap_or_default();
            let mut data = notification_item_to_data(
                *item,
                room_id,
                event_id,
                &own_user_id,
                hides_unknown_msgtypes,
            );
            // The parent client only holds the state loaded at startup; the
            // notification client keeps its own store and has just synced
            // the room. Without that sync, the `/context` fallback built the
            // item from the parent's room, so that one is no staler.
            if let Some(room) = notification_client
                .get_room(room_id)
                .or_else(|| client.get_room(room_id))
            {
                apply_room_identity(&mut data, &room).await;
            }
            data
        }
        NotificationStatus::EventNotFound => {
            PushNotificationData::empty(PushNotificationStatus::NotFound, room_id, event_id)
        }
        NotificationStatus::EventFilteredOut => {
            PushNotificationData::empty(PushNotificationStatus::FilteredOut, room_id, event_id)
        }
        NotificationStatus::EventRedacted => {
            PushNotificationData::empty(PushNotificationStatus::Redacted, room_id, event_id)
        }
    })
}

fn notification_item_to_data(
    item: NotificationItem,
    room_id: &RoomId,
    event_id: &EventId,
    own_user_id: &str,
    hides_unknown_msgtypes: bool,
) -> PushNotificationData {
    let (sender_id, preview) = match &item.event {
        NotificationEvent::Timeline(event) => (
            event.sender().to_string(),
            describe_timeline_event(event, hides_unknown_msgtypes),
        ),
        NotificationEvent::Invite(event) => (
            event.sender.to_string(),
            Some(PreviewDraft::Ready(MessagePreviewData::Invitation)),
        ),
    };
    let Some(preview) = preview else {
        return PushNotificationData::empty(PushNotificationStatus::FilteredOut, room_id, event_id);
    };
    let sender_name = item.sender_display_name;
    let preview = preview.resolve(
        &sender_id,
        sender_name.clone().unwrap_or_else(|| sender_id.clone()),
        own_user_id,
    );

    let is_mention = item.has_mention.unwrap_or(false)
        || item
            .actions
            .as_deref()
            .is_some_and(|actions| actions.iter().any(Action::is_highlight));

    PushNotificationData {
        status: PushNotificationStatus::Event,
        room_id: room_id.to_string(),
        event_id: event_id.to_string(),
        room_name: Some(item.room_computed_display_name),
        room_avatar_url: item.room_avatar_url,
        room_avatar_path: None,
        is_direct: item.is_direct_message_room || item.room_is_dm,
        sender_id: Some(sender_id),
        sender_name,
        preview: Some(preview),
        is_mention,
        is_noisy: item.is_noisy.unwrap_or(true),
        error: None,
    }
}

async fn fetch_with_client(
    client: &Client,
    room_id: &RoomId,
    event_id: &EventId,
    hides_unknown_msgtypes: bool,
) -> Result<PushNotificationData, String> {
    let Some(room) = client.get_room(room_id) else {
        return Ok(PushNotificationData::empty(
            PushNotificationStatus::NotFound,
            room_id,
            event_id,
        ));
    };

    let mut event = match room.event(event_id, None).await {
        Ok(event) => event,
        Err(matrix_sdk::Error::Http(error))
            if error
                .client_api_error_kind()
                .is_some_and(|kind| matches!(kind, ErrorKind::NotFound)) =>
        {
            return Ok(PushNotificationData::empty(
                PushNotificationStatus::NotFound,
                room_id,
                event_id,
            ));
        }
        Err(error) => return Err(format!("Failed to fetch event: {error}")),
    };

    let parsed: AnySyncTimelineEvent = event
        .raw()
        .deserialize()
        .map_err(|e| format!("Invalid event: {e}"))?;
    if let AnySyncTimelineEvent::MessageLike(message_like) = &parsed
        && message_like.is_redacted()
    {
        return Ok(PushNotificationData::empty(
            PushNotificationStatus::Redacted,
            room_id,
            event_id,
        ));
    }

    let push_context = room.push_context().await.ok().flatten();
    if event.kind.is_utd()
        && let Some(decrypted) = wait_for_decryption(&room, &event, push_context.as_ref()).await
    {
        event = decrypted;
    }

    let actions = match event.push_actions() {
        Some(actions) => Some(actions.to_vec()),
        None => match &push_context {
            Some(context) => Some(context.for_event(event.raw()).await),
            None => None,
        },
    };
    if actions
        .as_deref()
        .is_some_and(|actions| !actions.iter().any(Action::should_notify))
    {
        return Ok(PushNotificationData::empty(
            PushNotificationStatus::FilteredOut,
            room_id,
            event_id,
        ));
    }

    let (sender_id, preview) = if event.kind.is_utd() {
        (
            event.sender().map(|sender| sender.to_string()),
            Some(PreviewDraft::Ready(MessagePreviewData::Encrypted)),
        )
    } else {
        let parsed: AnySyncTimelineEvent = event
            .raw()
            .deserialize()
            .map_err(|e| format!("Invalid decrypted event: {e}"))?;
        (
            Some(parsed.sender().to_string()),
            describe_timeline_event(&parsed, hides_unknown_msgtypes),
        )
    };
    let Some(preview) = preview else {
        return Ok(PushNotificationData::empty(
            PushNotificationStatus::FilteredOut,
            room_id,
            event_id,
        ));
    };

    let sender_name = match &sender_id {
        Some(sender_id) => sender_display_name(&room, sender_id).await,
        None => None,
    };
    let preview_sender_id = sender_id.as_deref().unwrap_or_default();
    let preview = preview.resolve(
        preview_sender_id,
        sender_name
            .clone()
            .unwrap_or_else(|| preview_sender_id.to_owned()),
        room.own_user_id().as_str(),
    );
    let identity = room_identity(&room).await;

    Ok(PushNotificationData {
        status: PushNotificationStatus::Event,
        room_id: room_id.to_string(),
        event_id: event_id.to_string(),
        room_name: Some(identity.name),
        room_avatar_url: identity.avatar_url,
        room_avatar_path: None,
        is_direct: identity.is_direct,
        sender_id,
        sender_name,
        preview: Some(preview),
        is_mention: actions
            .as_deref()
            .is_some_and(|actions| actions.iter().any(Action::is_highlight)),
        is_noisy: actions
            .as_deref()
            .is_none_or(|actions| actions.iter().any(|action| action.sound().is_some())),
        error: None,
    })
}

/// The notification item names a direct chat after its counterpart but shows
/// only the room's own avatar; show it the way the room list does. Whatever
/// `room` does not know keeps the item's value, and `is_direct` is already
/// the item's reading of the same room.
async fn apply_room_identity(data: &mut PushNotificationData, room: &Room) {
    let identity = room_identity(room).await;
    if known_room_name(room).is_some() {
        data.room_name = Some(identity.name);
    }
    if identity.avatar_url.is_some() {
        data.room_avatar_url = identity.avatar_url;
    }
}

/// Fills `room_avatar_path` with a cached thumbnail of the room avatar.
///
/// Thumbnails are keyed by their `mxc://` URI under the shared data directory,
/// so a room only costs one download until its avatar changes. Failures are
/// swallowed: the notification is still shown, just without an avatar.
async fn attach_room_avatar(client: &Client, data_dir: &Path, data: &mut PushNotificationData) {
    if data.status != PushNotificationStatus::Event {
        return;
    }
    let Some(avatar_url) = data
        .room_avatar_url
        .as_deref()
        .filter(|url| !url.is_empty())
    else {
        return;
    };

    let cache_dir = data_dir.join(AVATAR_CACHE_DIR);
    let path = cache_dir.join(avatar_cache_file_name(avatar_url));
    if path.is_file() {
        data.room_avatar_path = Some(path.to_string_lossy().into_owned());
        return;
    }

    let request = MediaRequestParameters {
        source: MediaSource::Plain(OwnedMxcUri::from(avatar_url.to_owned())),
        format: MediaFormat::Thumbnail(MediaThumbnailSettings::new(
            AVATAR_THUMBNAIL_SIZE.into(),
            AVATAR_THUMBNAIL_SIZE.into(),
        )),
    };
    let Ok(Ok(bytes)) = tokio::time::timeout(
        AVATAR_DOWNLOAD_TIMEOUT,
        client.media().get_media_content(&request, true),
    )
    .await
    else {
        return;
    };

    if std::fs::create_dir_all(&cache_dir).is_err() {
        return;
    }
    // Write-then-rename so a concurrent notification never reads a partial file.
    let tmp_path = path.with_extension("tmp");
    if std::fs::write(&tmp_path, &bytes).is_ok() && std::fs::rename(&tmp_path, &path).is_ok() {
        data.room_avatar_path = Some(path.to_string_lossy().into_owned());
    }
}

fn avatar_cache_file_name(avatar_url: &str) -> String {
    avatar_url
        .trim_start_matches("mxc://")
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '_' })
        .collect()
}

/// The running sync receives room keys shortly after the message that
/// triggered the push; give it a few hundred milliseconds before giving up.
async fn wait_for_decryption(
    room: &Room,
    event: &TimelineEvent,
    push_context: Option<&matrix_sdk::room::PushContext>,
) -> Option<TimelineEvent> {
    let raw: &Raw<OriginalSyncRoomEncryptedEvent> = event.raw().cast_ref_unchecked();
    let mut wait = Duration::from_millis(200);
    for _ in 0..3 {
        tokio::time::sleep(wait).await;
        let decrypted = room.decrypt_event(raw, push_context).await.ok()?;
        match &decrypted.kind {
            TimelineEventKind::UnableToDecrypt { utd_info, .. } => {
                if !utd_info.reason.is_missing_room_key() {
                    return None;
                }
                wait *= 2;
            }
            _ => return Some(decrypted),
        }
    }
    None
}

async fn sender_display_name(room: &Room, sender_id: &str) -> Option<String> {
    let user_id = UserId::parse(sender_id).ok()?;
    room.get_member_no_sync(&user_id)
        .await
        .ok()
        .flatten()
        .and_then(|member| member.display_name().map(|name| name.to_owned()))
}

enum PreviewDraft {
    Ready(MessagePreviewData),
    RoomEvent(RoomEventDraft),
}

impl PreviewDraft {
    fn resolve(
        self,
        sender_id: &str,
        sender_name: String,
        own_user_id: &str,
    ) -> MessagePreviewData {
        match self {
            Self::Ready(preview) => preview,
            Self::RoomEvent(draft) => MessagePreviewData::RoomEvent {
                event: draft.into_data(sender_id, sender_name, own_user_id),
            },
        }
    }
}

/// Preview for a notification event, mirroring the room list preview so the
/// notification and the room list agree. `None` means the event has no
/// user-visible representation and should not be shown, like a message the
/// timeline hides with `hides_unknown_msgtypes`.
fn describe_timeline_event(
    event: &AnySyncTimelineEvent,
    hides_unknown_msgtypes: bool,
) -> Option<PreviewDraft> {
    let preview = match event {
        AnySyncTimelineEvent::MessageLike(message_like) => match message_like {
            AnySyncMessageLikeEvent::RoomMessage(SyncRoomMessageEvent::Original(message)) => {
                if unknown_msgtypes::hides_msgtype(&message.content.msgtype, hides_unknown_msgtypes)
                {
                    return None;
                }
                room_preview_from_msgtype(
                    &message.content.msgtype,
                    false,
                    &MediaPreviewHints::default(),
                )
            }
            AnySyncMessageLikeEvent::RoomEncrypted(_) => MessagePreviewData::Encrypted,
            AnySyncMessageLikeEvent::Sticker(SyncMessageLikeEvent::Original(sticker)) => {
                sticker_preview(&sticker.content)
            }
            AnySyncMessageLikeEvent::Sticker(_) => MessagePreviewData::Sticker {
                body: None,
                thumbnail: None,
            },
            AnySyncMessageLikeEvent::CallInvite(_) | AnySyncMessageLikeEvent::CallNotify(_) => {
                MessagePreviewData::IncomingCall
            }
            other => MessagePreviewData::Poll {
                question: poll_start_question(other)?,
            },
        },
        AnySyncTimelineEvent::State(state) => {
            return sync_state_event(state.clone()).map(PreviewDraft::RoomEvent);
        }
    };
    Some(PreviewDraft::Ready(preview))
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use super::{
        client_of_account, fetch_push_notification_blocking, fetch_with_client, notification_data,
        wait_on_runtime,
    };
    use crate::client::rooms::list::room_identity;
    use crate::client::session::{
        layout::{self, AccountDir, SESSION_FILE},
        lifecycle::MAIN_SESSION_TESTS,
        registry,
    };
    use crate::client::testing::homeserver::{OWN_USER_ID, direct_chat_client};
    use crate::dto::{MessagePreviewData, PushNotificationStatus};
    use matrix_sdk::{
        ruma::{event_id, room_id},
        sliding_sync::Version as SlidingSyncVersion,
    };
    use matrix_sdk_ui::notification_client::{NotificationClient, NotificationProcessSetup};
    use serde_json::{Value, json};

    const DIRECT_ROOM_ID: &str = "!direct-push:localhost";

    struct SignalOnDrop(std::sync::mpsc::Sender<()>);

    impl Drop for SignalOnDrop {
        fn drop(&mut self) {
            let _ = self.0.send(());
        }
    }

    fn signed_in_account(app: &std::path::Path, name: &str) -> AccountDir {
        let account = AccountDir::at(layout::accounts_dir(app).join(name));
        let stored = std::fs::create_dir_all(account.path())
            .and_then(|()| std::fs::write(account.path().join(SESSION_FILE), "{}"));
        assert!(stored.is_ok(), "{stored:?}");
        account
    }

    #[tokio::test]
    async fn the_running_client_only_reads_pushes_of_its_own_account() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let app = std::env::temp_dir().join(format!("meteor-push-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&app);
        let running = signed_in_account(&app, "running");
        let other = signed_in_account(&app, "other");
        let client = direct_chat_client(DIRECT_ROOM_ID, BOB, vec![], vec![], None).await;
        let (_, session) = registry::replace(Some(Arc::new(client)), Some(running.clone()));

        let for_running = client_of_account(&session, &running);
        let for_other = client_of_account(&session, &other);
        let unnamed = fetch_push_notification_blocking(
            &app.to_string_lossy(),
            None,
            DIRECT_ROOM_ID,
            "$event:localhost",
        );
        registry::replace(None, None);
        let _ = std::fs::remove_dir_all(&app);

        assert!(for_running.is_some());
        assert!(for_other.is_none());
        assert!(matches!(unnamed.status, PushNotificationStatus::Failed));
    }

    #[test]
    fn a_fetch_given_up_on_stops_running() {
        let runtime = match tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
        {
            Ok(runtime) => runtime,
            Err(error) => panic!("starting the runtime failed: {error:?}"),
        };
        let handle = runtime.handle().clone();
        let (stop_tx, stop_rx) = tokio::sync::oneshot::channel::<()>();
        let driver = std::thread::spawn(move || {
            runtime.block_on(async {
                let _ = stop_rx.await;
            });
        });
        let (dropped_tx, dropped_rx) = std::sync::mpsc::channel();
        let guard = SignalOnDrop(dropped_tx);
        let hanging_fetch = async move {
            let _guard = guard;
            std::future::pending::<()>().await;
        };

        let result = wait_on_runtime(&handle, std::time::Duration::from_millis(10), hanging_fetch);

        assert_eq!(result, Err(std::sync::mpsc::RecvTimeoutError::Timeout));
        assert_eq!(
            dropped_rx.recv(),
            Ok(()),
            "the abandoned fetch must be dropped, not left running"
        );
        let _ = stop_tx.send(());
        let _ = driver.join();
    }
    const BOB: &str = "@bob:localhost";

    #[tokio::test]
    async fn a_direct_chat_push_shows_the_counterpart_like_the_room_list() {
        let bob = json!({
            "type": "m.room.member",
            "state_key": BOB,
            "sender": BOB,
            "event_id": "$bob-member",
            "origin_server_ts": 3,
            "content": {
                "membership": "join",
                "displayname": "Bob",
                "avatar_url": "mxc://localhost/bob",
            },
        });
        let message = json!({
            "type": "m.room.message",
            "sender": BOB,
            "event_id": "$hello",
            "origin_server_ts": 4,
            "content": { "msgtype": "m.text", "body": "hello" },
        });
        let client = direct_chat_client(DIRECT_ROOM_ID, BOB, vec![bob], vec![message], None).await;
        let room_id = room_id!("!direct-push:localhost");
        let Some(room) = client.get_room(room_id) else {
            panic!("the synced room is missing");
        };

        let data = match fetch_with_client(&client, room_id, event_id!("$hello"), false).await {
            Ok(data) => data,
            Err(error) => panic!("fetching the push failed: {error}"),
        };
        let listed = room_identity(&room).await;

        assert!(matches!(data.status, PushNotificationStatus::Event));
        assert!(data.is_direct);
        assert_eq!(data.room_avatar_url.as_deref(), Some("mxc://localhost/bob"));
        assert_eq!(data.room_avatar_url, listed.avatar_url);
        assert_eq!(data.room_name, Some(listed.name));
    }

    #[tokio::test]
    async fn a_push_for_an_unknown_msgtype_is_filtered_out_while_those_are_hidden() {
        let weather = json!({
            "type": "m.room.message",
            "sender": BOB,
            "event_id": "$weather",
            "origin_server_ts": 4,
            "content": { "msgtype": "org.example.weather", "body": "Sunny" },
        });
        let client = direct_chat_client(
            DIRECT_ROOM_ID,
            BOB,
            vec![bob_member("$bob-member", "Bob", "mxc://localhost/bob")],
            vec![weather],
            None,
        )
        .await;
        let room_id = room_id!("!direct-push:localhost");
        let fetch = |hidden| fetch_with_client(&client, room_id, event_id!("$weather"), hidden);

        let shown = match fetch(false).await {
            Ok(data) => data,
            Err(error) => panic!("fetching the push failed: {error}"),
        };
        let hidden = match fetch(true).await {
            Ok(data) => data,
            Err(error) => panic!("fetching the push failed: {error}"),
        };

        assert!(matches!(shown.status, PushNotificationStatus::Event));
        assert!(matches!(
            shown.preview,
            Some(MessagePreviewData::Text { ref body, .. }) if body == "Sunny"
        ));
        assert!(matches!(hidden.status, PushNotificationStatus::FilteredOut));
        assert!(hidden.preview.is_none());
    }

    fn bob_member(event_id: &str, displayname: &str, avatar_url: &str) -> Value {
        json!({
            "type": "m.room.member",
            "state_key": BOB,
            "sender": BOB,
            "event_id": event_id,
            "origin_server_ts": 3,
            "content": {
                "membership": "join",
                "displayname": displayname,
                "avatar_url": avatar_url,
            },
        })
    }

    /// A notification service extension restores the client from the state
    /// stored when the app last ran; the notification client then syncs the
    /// room into a store of its own.
    #[tokio::test]
    async fn a_standalone_push_trusts_the_notification_sync_over_the_stale_store() {
        let message = json!({
            "type": "m.room.message",
            "sender": BOB,
            "event_id": "$renamed",
            "origin_server_ts": 5,
            "content": { "msgtype": "m.text", "body": "new name" },
        });
        let own_member = json!({
            "type": "m.room.member",
            "state_key": OWN_USER_ID,
            "sender": OWN_USER_ID,
            "event_id": "$member",
            "origin_server_ts": 2,
            "content": { "membership": "join" },
        });
        let current_bob = bob_member("$bob-renamed", "Robert", "mxc://localhost/robert");
        let sliding_sync = json!({
            "pos": "1",
            "lists": { "invites": { "count": 0 } },
            "rooms": { DIRECT_ROOM_ID: {
                "initial": true,
                "required_state": [own_member, current_bob],
                "timeline": [message],
                "joined_count": 2,
                "invited_count": 0,
            } },
            "extensions": { "account_data": { "global": [{
                "type": "m.direct",
                "content": { BOB: [DIRECT_ROOM_ID] },
            }] } },
        });
        let stale_bob = bob_member("$bob-member", "Bob", "mxc://localhost/bob");
        let client = direct_chat_client(
            DIRECT_ROOM_ID,
            BOB,
            vec![stale_bob],
            Vec::new(),
            Some(sliding_sync),
        )
        .await;
        client.set_sliding_sync_version(SlidingSyncVersion::Native);
        let notification_client = match NotificationClient::new(
            client.clone(),
            NotificationProcessSetup::MultipleProcesses,
        )
        .await
        {
            Ok(notification_client) => notification_client,
            Err(error) => panic!("creating the notification client failed: {error}"),
        };

        let data = match notification_data(
            &client,
            &notification_client,
            room_id!("!direct-push:localhost"),
            event_id!("$renamed"),
            false,
        )
        .await
        {
            Ok(data) => data,
            Err(error) => panic!("fetching the push failed: {error}"),
        };

        assert!(matches!(data.status, PushNotificationStatus::Event));
        assert!(data.is_direct);
        assert_eq!(data.room_name.as_deref(), Some("Robert"));
        assert_eq!(
            data.room_avatar_url.as_deref(),
            Some("mxc://localhost/robert")
        );
    }
}
