//! A push for an account that runs in this process, whose sync takes in the
//! keys and whose [`Security`] fetches what the backup has of them: here they
//! are only asked for and waited for.
//!
//! The push may be ahead of that sync, which Android holds up for an app in
//! the background. Whether a call rings is then read from a look at the room
//! as in a process of its own, and not from rooms stored before the call.
//! A notification found ringing that way is kept with the session's calls,
//! for what watches, answers or declines it while sync stays behind.

use super::standalone::{CalledOff, present_from_server, ring_status_at_server, sleep_until};
use super::{
    CALLED_OFF, Resolving,
    avatar::attach_room_avatar,
    resolve::{
        Pushed, Trouble, Way, find_event, is_call_notification, present_event, present_invite,
    },
};
use crate::accounts::layout::AccountDir;
use crate::crypto::{Security, pause};
use crate::media::AvatarReach;
use crate::ops::{RingStatus, keep_pushed_ring, now, pushed_ring, ring_status, ringing_worked_out};
use crate::rooms::event_log::{effective_raw, is_undecrypted};
use crate::rtc::{NotificationEvent, Silence};
use crate::runtime::Session;
use crate::timelines::decrypt_event;
use meteor_dto::{PushNotificationData, PushNotificationStatus};
use meteor_store::StoredEvent;
use ruma::{MilliSecondsSinceUnixEpoch, RoomId, events::AnySyncTimelineEvent, serde::Raw};
use std::path::Path;
use tokio::sync::broadcast::error::RecvError;

/// What looking for the push came to.
enum Found {
    Event(Box<StoredEvent>),
    /// All there is to say, without an event.
    Answer(Box<PushNotificationData>),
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
        Found::Event(event) => *event,
        Found::Answer(data) => return Ok(*data),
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
            let called_off = CalledOff {
                cancel: &resolving.cancel,
                ended,
            };
            let data = present_from_server(session, dir, pushed, &event, called_off)
                .await
                .map_err(|error| error.to_string())?;
            if data.ringing.is_some() {
                keep_pushed_ring(session, &pushed.room_id, effective_raw(&event));
            }
            data
        }
        false => present_event(&session.rooms, pushed, &event, Way::Push).await?,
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
        return Ok(Found::Answer(Box::new(invite)));
    }
    let known = session
        .rooms
        .membership(pushed.room_id.clone())
        .await
        .map_err(|error| error.to_string())?;
    if known.is_none() {
        let unknown = pushed.empty(PushNotificationStatus::NotFound);
        return Ok(Found::Answer(Box::new(unknown)));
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
        Some(event) => Found::Event(Box::new(event)),
        None => Found::Answer(Box::new(pushed.empty(PushNotificationStatus::NotFound))),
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
/// though no longer than the notification itself says, which is known from
/// the push that rang it.
pub(super) async fn watch_ring(
    session: &Session,
    dir: &AccountDir,
    pushed: &Pushed,
    called_off: CalledOff<'_>,
) -> Option<Silence> {
    let own_user_id = session.net.meta()?.user_id.clone();
    let mut worked_out = ringing_worked_out(session);
    let rings_out_at = match rings_out_at(session, dir, pushed, called_off).await {
        Ok(at) => at,
        Err(end) => return end,
    };
    loop {
        worked_out.borrow_and_update();
        let status = ring_status(session, &pushed.room_id, &own_user_id, &pushed.event_id).await;
        let next_change = match status {
            Ok(RingStatus::Silenced(silence)) => return Some(silence),
            Ok(RingStatus::Ringing { next_change }) => Some(next_change),
            Ok(RingStatus::Unknown) => match rings_out_at {
                Some(at) if at <= now() => return Some(Silence::RangOut),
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
            () = called_off.come() => return None,
        }
    }
}

/// When the pushed notification stops ringing by what it says itself: as
/// kept from the push, or as stored. One that is neither is asked of the
/// server once, which ends the watch with `Err` unless it rings there.
/// `Ok(None)` for one stored that can't be read yet, like one whose key is
/// to come, which sync tells of.
async fn rings_out_at(
    session: &Session,
    dir: &AccountDir,
    pushed: &Pushed,
    called_off: CalledOff<'_>,
) -> Result<Option<MilliSecondsSinceUnixEpoch>, Option<Silence>> {
    if let Some((_, expires_at)) = pushed_ring(session, &pushed.event_id) {
        return Ok(Some(expires_at));
    }
    let (room_id, event_id) = (pushed.room_id.clone(), pushed.event_id.clone());
    let stored = session
        .store
        .read(move |tx| tx.event(&room_id, &event_id))
        .await;
    match stored {
        Ok(Some(event)) => {
            let clear = clear_notification(session, &pushed.room_id, &event).await;
            let invite = clear.and_then(|clear| NotificationEvent::parse(&clear)?.invite);
            Ok(invite.map(|invite| invite.expires_at))
        }
        Ok(None) => match ring_at_server(session, dir, pushed, called_off).await {
            Ok(RingStatus::Ringing { .. }) => {
                let kept = pushed_ring(session, &pushed.event_id);
                Ok(kept.map(|(_, expires_at)| expires_at))
            }
            Ok(RingStatus::Silenced(silence)) => Err(Some(silence)),
            Ok(RingStatus::Unknown) => Err(None),
            Err(error) => {
                eprintln!("meteor: asking the server of a ringing call failed: {error}");
                Err(None)
            }
        },
        Err(error) => {
            eprintln!("meteor: looking up a ringing call failed: {error}");
            Err(None)
        }
    }
}

/// `event` in the clear if it is a call's notification that can be read.
async fn clear_notification(
    session: &Session,
    room_id: &RoomId,
    event: &StoredEvent,
) -> Option<Raw<AnySyncTimelineEvent>> {
    let clear = match is_undecrypted(event) {
        true => &decrypted_now(session, room_id, event).await?,
        false => event,
    };
    is_call_notification(clear).then(|| effective_raw(clear).clone())
}

/// Where the ring of `pushed` stands with its room as the server has it
/// now, for a ring sync has not told the session of: sync being behind
/// says nothing of the call. A ring found ringing is kept as one a push
/// told of. `Unknown` for an event the server doesn't have, or that can't
/// be read as the notification of a call.
pub(super) async fn ring_at_server(
    session: &Session,
    dir: &AccountDir,
    pushed: &Pushed,
    called_off: CalledOff<'_>,
) -> Result<RingStatus, Trouble> {
    let clear = match pushed_ring(session, &pushed.event_id) {
        Some((clear, _)) => clear,
        None => {
            let (store, net) = (&session.store, &session.net);
            let found = tokio::select! {
                found = find_event(store, net, &pushed.room_id, &pushed.event_id) => found?,
                () = called_off.come() => return Err(Trouble::Other(CALLED_OFF.to_owned())),
            };
            let Some(event) = found else {
                return Ok(RingStatus::Unknown);
            };
            match clear_notification(session, &pushed.room_id, &event).await {
                Some(clear) => clear,
                None => return Ok(RingStatus::Unknown),
            }
        }
    };
    let status = ring_status_at_server(session, dir, pushed, clear.clone(), called_off).await?;
    if matches!(status, RingStatus::Ringing { .. }) {
        keep_pushed_ring(session, &pushed.room_id, &clear);
    }
    Ok(status)
}
