//! A push for an account that runs in this process, whose sync takes in the
//! keys and whose [`Security`] fetches what the backup has of them: here they
//! are only asked for and waited for.
//!
//! The push may be ahead of that sync, which Android holds up for an app in
//! the background. Whether a call rings is then read from a look at the room
//! as in a process of its own, and not from rooms stored before the call.

use super::standalone::{present_from_server, sleep_until};
use super::{
    CALLED_OFF, Resolving,
    avatar::attach_room_avatar,
    resolve::{Pushed, find_event, is_call_notification, present_event, present_invite},
};
use crate::accounts::layout::AccountDir;
use crate::crypto::{Security, pause};
use crate::media::AvatarReach;
use crate::ops::{RingStatus, ring_status, ringing_worked_out};
use crate::rooms::event_log::{effective_raw, is_undecrypted};
use crate::rtc::{NotificationEvent, Silence};
use crate::runtime::Session;
use crate::timelines::decrypt_event;
use meteor_dto::{PushNotificationData, PushNotificationStatus};
use meteor_store::StoredEvent;
use ruma::{MilliSecondsSinceUnixEpoch, RoomId};
use std::path::Path;
use tokio::sync::broadcast::error::RecvError;
use tokio_util::sync::CancellationToken;

/// What looking for the push came to.
enum Found {
    Event(StoredEvent),
    /// All there is to say, without an event.
    Answer(PushNotificationData),
}

pub(super) async fn resolve(
    session: &Session,
    ended: &tokio_util::sync::CancellationToken,
    dir: &AccountDir,
    app_dir: &Path,
    pushed: &Pushed,
    resolving: &Resolving,
) -> Result<PushNotificationData, String> {
    let looking = look_up(session, pushed);
    let looked = resolving.cancel.run_until_cancelled(looking).await;
    let event = match looked.ok_or_else(|| CALLED_OFF.to_owned())?? {
        Found::Event(event) => event,
        Found::Answer(data) => return Ok(data),
    };
    let lacks_key = is_undecrypted(&event) && !event.redacted;
    let (event, awaiting_key) = match lacks_key {
        true => {
            let clear = match resolving.waits_for_key {
                true => {
                    let waiting = wait_for_key(session, &pushed.room_id, &event);
                    tokio::select! {
                        clear = waiting => Some(clear),
                        () = ended.cancelled() => None,
                        () = resolving.cancel.cancelled() => None,
                    }
                }
                false => decrypted_now(session, &pushed.room_id, &event).await,
            };
            let awaiting_key = clear.is_none();
            (clear.unwrap_or(event), awaiting_key)
        }
        false => (event, false),
    };
    let mut data = match is_call_notification(&event) && !has_synced(session, pushed).await? {
        true => {
            let (net, rooms, cancel) = (&session.net, &session.rooms, &resolving.cancel);
            present_from_server(net, dir, rooms, pushed, &event, cancel).await?
        }
        false => present_event(&session.rooms, pushed, &event).await?,
    };
    data.awaiting_key = awaiting_key;
    let reach = AvatarReach::Picture;
    attach_room_avatar(&session.net, app_dir, &mut data, &resolving.cancel, reach).await;
    Ok(data)
}

/// What the server may be needed for, which `cancel` ends. An event in hand
/// is there to show by then.
async fn look_up(session: &Session, pushed: &Pushed) -> Result<Found, String> {
    if let Some(invite) = present_invite(&session.rooms, pushed).await? {
        return Ok(Found::Answer(invite));
    }
    let known = session
        .rooms
        .membership(pushed.room_id.clone())
        .await
        .map_err(|error| error.to_string())?;
    if known.is_none() {
        return Ok(Found::Answer(
            pushed.empty(PushNotificationStatus::NotFound),
        ));
    }
    let event = find_event(
        &session.store,
        &session.net,
        &pushed.room_id,
        &pushed.event_id,
    )
    .await
    .map_err(|error| error.to_string())?;
    Ok(match event {
        Some(event) => Found::Event(event),
        None => Found::Answer(pushed.empty(PushNotificationStatus::NotFound)),
    })
}

/// Whether the session's sync has brought the pushed event. A push often
/// comes first, to an app in the background above all, whose sync Android
/// holds up: the session's rooms are then as they were before the event, and
/// whether a call rings is not for them to tell.
async fn has_synced(session: &Session, pushed: &Pushed) -> Result<bool, String> {
    let (room_id, event_id) = (pushed.room_id.clone(), pushed.event_id.clone());
    let stored = session
        .store
        .read(move |tx| tx.event(&room_id, &event_id))
        .await
        .map_err(|error| error.to_string())?;
    Ok(stored.is_some())
}

async fn decrypted_now(
    session: &Session,
    room_id: &RoomId,
    event: &StoredEvent,
) -> Option<StoredEvent> {
    let machine = session.crypto.machine();
    decrypt_event(&machine, room_id, event).await
}

/// Only a decrypted event ends this. What wakes it is the event's copy being
/// stored, or a chance of decrypting it: a pushed event that sync has yet to
/// bring has no copy to store. Watching starts before anything is asked for,
/// so that nothing can slip by in between.
async fn wait_for_key(session: &Session, room_id: &RoomId, event: &StoredEvent) -> StoredEvent {
    let security: &Security = &session.security;
    let mut decrypted = security.events_decrypted();
    let mut chances = security.decryption_chances();
    let mut rebuilds = session.crypto.rebuilds();
    security.want_room_key(room_id, &event.raw.clone().cast_unchecked());
    pause::at("notify.key_wait").await;
    loop {
        if let Some(clear) = decrypted_now(session, room_id, event).await {
            return clear;
        }
        tokio::select! {
            news = decrypted.recv() => match news {
                Ok(_) | Err(RecvError::Lagged(_)) => {}
                // The senders live as long as `security`.
                Err(RecvError::Closed) => std::future::pending().await,
            },
            changed = chances.changed() => {
                if changed.is_err() {
                    std::future::pending::<()>().await;
                }
            }
            changed = rebuilds.changed() => {
                if changed.is_err() {
                    std::future::pending::<()>().await;
                }
            }
        }
    }
}

/// Follows a call the push rang until the running session says it stopped
/// ringing: each time its ringing is worked out, and when it would change by
/// itself. A notification sync has not brought yet rings on until it has,
/// though no longer than the notification itself says.
pub(super) async fn watch_ring(
    session: &Session,
    ended: &CancellationToken,
    pushed: &Pushed,
    cancel: &CancellationToken,
) -> Option<Silence> {
    let own_user_id = session.net.meta()?.user_id.clone();
    let mut worked_out = ringing_worked_out(session);
    let rings_out_at = rings_out_at(session, pushed).await;
    loop {
        worked_out.borrow_and_update();
        let status = ring_status(session, &pushed.room_id, &own_user_id, &pushed.event_id).await;
        let next_change = match status {
            Ok(RingStatus::Silenced(silence)) => return Some(silence),
            Ok(RingStatus::Ringing { next_change }) => Some(next_change),
            Ok(RingStatus::Unknown) => match rings_out_at {
                Some(at) if at <= MilliSecondsSinceUnixEpoch::now() => {
                    return Some(Silence::RangOut);
                }
                at => at,
            },
            Err(error) => {
                eprintln!("meteor: reading whether a call still rings failed: {error}");
                return None;
            }
        };
        tokio::select! {
            changed = worked_out.changed() => {
                if changed.is_err() {
                    return None;
                }
            }
            () = sleep_until(next_change) => {}
            () = ended.cancelled() => return None,
            () = cancel.cancelled() => return None,
        }
    }
}

/// When the pushed notification stops ringing by what it says itself.
/// `None` if it can't be read here, like one whose key is yet to come.
async fn rings_out_at(session: &Session, pushed: &Pushed) -> Option<MilliSecondsSinceUnixEpoch> {
    let (store, net) = (&session.store, &session.net);
    let event = find_event(store, net, &pushed.room_id, &pushed.event_id)
        .await
        .ok()??;
    let event = match is_undecrypted(&event) {
        true => decrypted_now(session, &pushed.room_id, &event).await?,
        false => event,
    };
    let notification = NotificationEvent::parse(effective_raw(&event))?;
    Some(notification.invite?.expires_at)
}
