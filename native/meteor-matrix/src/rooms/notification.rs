//! What a notification says about its room and sender, read the way the room
//! list reads it, so that the two agree.

use super::{RoomsModel, account::AccountView, list, push::RoomPush, push::Verdict};
use meteor_store::{ReadTx, StoreError};
use ruma::{
    OwnedRoomId, OwnedUserId, UserId,
    events::{AnySyncTimelineEvent, StateEventType, room::member::MembershipState},
    serde::Raw,
};

/// What a notification shows of its room.
pub(crate) struct NotifiedRoom {
    pub(crate) name: String,
    pub(crate) avatar_url: Option<String>,
    pub(crate) is_direct: bool,
}

/// How the room and the user's rules take an event of the room.
pub(crate) struct NotifiedEvent {
    pub(crate) room: NotifiedRoom,
    pub(crate) sender_name: Option<String>,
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
                    let Some(summary) = list::summary(tx, &room, rules.as_ref(), &account)? else {
                        return Ok(None);
                    };
                    let verdict = RoomPush::of(tx, &room, &account)?.verdict(&event);
                    let sender_name = tx
                        .member(&room_id, &sender)?
                        .and_then(|member| member.display_name);
                    Ok(Some(NotifiedEvent {
                        room: NotifiedRoom {
                            name: summary.name,
                            avatar_url: summary.avatar_url,
                            is_direct: summary.is_direct,
                        },
                        sender_name,
                        sender_is_ignored: account.ignored.contains(&sender),
                        verdict,
                    }))
                }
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
