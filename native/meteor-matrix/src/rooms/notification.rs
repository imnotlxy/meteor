//! What a notification says about its room and sender, read the way the room
//! list reads it, so that the two agree.

use super::{
    RoomsModel,
    account::AccountView,
    event_log::effective_raw,
    list,
    push::{RoomPush, Verdict},
    rules::RoomRules,
    unread::{Counted, walk_unread_events},
};
use crate::ops::{notification_ringing_in, now};
use meteor_dto::IncomingCallData;
use meteor_store::{ReadTx, RoomRow as StoredRoom, StoreError, StoredEvent};
use ruma::{
    OwnedRoomId, OwnedUserId, UserId,
    events::{AnySyncTimelineEvent, StateEventType, room::member::MembershipState},
    serde::Raw,
};
use std::ops::ControlFlow;

/// What a notification shows of its room.
pub(crate) struct NotifiedRoom {
    pub(crate) name: String,
    pub(crate) avatar_url: Option<String>,
    pub(crate) is_direct: bool,
    /// The user went on to the room's new version, which hides this one
    /// from the room list.
    pub(crate) is_outdated_version: bool,
}

/// How the room and the user's rules take an event of the room.
pub(crate) struct NotifiedEvent {
    pub(crate) room: NotifiedRoom,
    /// `None` for a sender the room has no display name of.
    pub(crate) sender_name: Option<String>,
    pub(crate) sender_avatar_url: Option<String>,
    pub(crate) sender_is_ignored: bool,
    pub(crate) verdict: Verdict,
}

/// An invitation, which is all the user can see of its room.
pub(crate) struct NotifiedInvite {
    pub(crate) room: NotifiedRoom,
    pub(crate) inviter: Option<OwnedUserId>,
    pub(crate) inviter_name: Option<String>,
    pub(crate) verdict: Verdict,
}

impl RoomsModel {
    pub(crate) fn own_user_id(&self) -> &UserId {
        &self.user_id
    }

    /// `None` for a room the user is neither in nor invited to.
    pub(crate) async fn notified_event(
        &self,
        room_id: OwnedRoomId,
        sender: OwnedUserId,
        event: Raw<AnySyncTimelineEvent>,
    ) -> Result<Option<NotifiedEvent>, StoreError> {
        let store = self.store.clone();
        let user_id = self.user_id.clone();
        store
            .read({
                let rules = self.rules.clone();
                move |tx| {
                    let Some(room) = tx.room(&room_id)? else {
                        return Ok(None);
                    };
                    let account = AccountView::read(tx, &user_id)?;
                    let verdict = RoomPush::of(tx, &room, &account)?.verdict(&event);
                    notified(tx, &room, rules.as_ref(), &account, &sender, verdict)
                }
            })
            .await
    }

    /// Reads the room for whoever tells of its events one by one: all that
    /// `look` asks comes from one view of the store. `None` for a room the
    /// user is not in.
    pub(crate) async fn look_at_unread<T: Send + 'static>(
        &self,
        room_id: OwnedRoomId,
        look: impl FnOnce(&UnreadRoom<'_>) -> Result<T, StoreError> + Send + 'static,
    ) -> Result<Option<T>, StoreError> {
        let user_id = self.user_id.clone();
        let rules = self.rules.clone();
        self.store
            .read(move |tx| {
                let Some(room) = tx.room(&room_id)? else {
                    return Ok(None);
                };
                if room.membership != MembershipState::Join {
                    return Ok(None);
                }
                let account = AccountView::read(tx, &user_id)?;
                let push = RoomPush::of(tx, &room, &account)?;
                look(&UnreadRoom {
                    tx,
                    room: &room,
                    rules: rules.as_ref(),
                    account: &account,
                    push: &push,
                })
                .map(Some)
            })
            .await
    }

    /// `None` unless the user is invited to the room.
    pub(crate) async fn notified_invite(
        &self,
        room_id: OwnedRoomId,
    ) -> Result<Option<NotifiedInvite>, StoreError> {
        let store = self.store.clone();
        let user_id = self.user_id.clone();
        store
            .read({
                let rules = self.rules.clone();
                move |tx| {
                    let Some(room) = tx.room(&room_id)? else {
                        return Ok(None);
                    };
                    if room.membership != MembershipState::Invite {
                        return Ok(None);
                    }
                    let account = AccountView::read(tx, &user_id)?;
                    let Some(summary) = list::summary(tx, &room, rules.as_ref(), &account)? else {
                        return Ok(None);
                    };
                    let verdict = invite_verdict(tx, &room, &account, &user_id)?;
                    let (inviter, inviter_name) = summary.inviter.map_or((None, None), |inviter| {
                        (
                            UserId::parse(&inviter.user_id).ok(),
                            Some(inviter.display_name),
                        )
                    });
                    Ok(Some(NotifiedInvite {
                        room: NotifiedRoom {
                            name: summary.name,
                            avatar_url: summary.avatar_url,
                            is_direct: summary.is_direct,
                            is_outdated_version: summary.is_outdated_version,
                        },
                        inviter,
                        inviter_name,
                        verdict,
                    }))
                }
            })
            .await
    }
}

/// A room the user is in, as one view of the store has it.
pub(crate) struct UnreadRoom<'a> {
    tx: &'a ReadTx<'a>,
    room: &'a StoredRoom,
    rules: &'a RoomRules,
    account: &'a AccountView,
    push: &'a RoomPush<'a>,
}

impl UnreadRoom<'_> {
    /// What the user has not read, newest first, as the room's counts take
    /// it: see [`walk_unread_events`].
    pub(crate) fn walk<B>(
        &self,
        each: impl FnMut(&StoredEvent, Counted) -> ControlFlow<B>,
    ) -> Result<Option<B>, StoreError> {
        walk_unread_events(self.tx, self.room, self.push, self.account, each)
    }

    /// What shows of `event`, which the walk gave `verdict` for. `None` for
    /// a room the room list has no row for.
    pub(crate) fn notified(
        &self,
        event: &StoredEvent,
        verdict: Verdict,
    ) -> Result<Option<NotifiedEvent>, StoreError> {
        let (tx, room) = (self.tx, self.room);
        notified(tx, room, self.rules, self.account, &event.sender, verdict)
    }

    /// The call a notification event rings, see [`notification_ringing_in`].
    pub(crate) fn ringing(
        &self,
        event: &StoredEvent,
    ) -> Result<Option<IncomingCallData>, StoreError> {
        let (room_id, own) = (&self.room.room_id, &self.account.user_id);
        notification_ringing_in(self.tx, room_id, own, effective_raw(event), now())
    }
}

fn notified(
    tx: &ReadTx<'_>,
    room: &StoredRoom,
    rules: &RoomRules,
    account: &AccountView,
    sender: &UserId,
    verdict: Verdict,
) -> Result<Option<NotifiedEvent>, StoreError> {
    let Some(summary) = list::summary(tx, room, rules, account)? else {
        return Ok(None);
    };
    let member = tx.member(&room.room_id, sender)?;
    let sender_avatar_url = member
        .as_ref()
        .and_then(|member| member.avatar.clone())
        .map(|url| url.to_string());
    let sender_name = member.and_then(|member| member.display_name);
    Ok(Some(NotifiedEvent {
        room: NotifiedRoom {
            name: summary.name,
            avatar_url: summary.avatar_url,
            is_direct: summary.is_direct,
            is_outdated_version: summary.is_outdated_version,
        },
        sender_name,
        sender_avatar_url,
        sender_is_ignored: account.ignored.contains(sender),
        verdict,
    }))
}

/// The rules look at the fields a stripped member event has too, which is
/// what `.m.rule.invite_for_me` is made for.
fn invite_verdict(
    tx: &ReadTx<'_>,
    room: &meteor_store::RoomRow,
    account: &AccountView,
    user_id: &UserId,
) -> Result<Verdict, StoreError> {
    let stripped = tx.stripped_state(&room.room_id)?;
    let own_member = stripped.into_iter().find(|state| {
        state.event_type == StateEventType::RoomMember && state.state_key == user_id.as_str()
    });
    let push = RoomPush::of(tx, room, account)?;
    Ok(match own_member {
        Some(member) => push.verdict(&member.raw.cast_unchecked()),
        None => Verdict {
            notifies: true,
            highlights: false,
            sounds: true,
        },
    })
}
