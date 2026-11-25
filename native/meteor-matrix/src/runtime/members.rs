//! What the members of rooms mean for the machine, which has to know before
//! the sync data that brought them is committed.

use super::Session;
use crate::{
    crypto::{CryptoError, RoomMembersChange, changes_key_recipients, pause},
    rooms::MembersAsked,
};
use meteor_net::{NetError, SendOptions};
use meteor_store::StoreError;
use meteor_sync::SyncBatch;
use ruma::{
    OwnedEventId, OwnedRoomId, OwnedUserId, RoomId, UserId,
    api::{
        client::{
            membership::get_member_events,
            state::get_state_event_for_key::{self, v3::StateEventFormat},
        },
        error::ErrorKind,
    },
    events::{
        StateEventType, TimelineEventType,
        room::member::{MembershipState, RoomMemberEvent, RoomMemberEventContent},
    },
    serde::Raw,
};
use serde::Deserialize;
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::Arc,
};
use tokio::sync::OwnedMutexGuard;

#[derive(Debug, thiserror::Error)]
pub(crate) enum MembersError {
    #[error(transparent)]
    Crypto(#[from] CryptoError),
    #[error(transparent)]
    Store(#[from] StoreError),
    #[error(transparent)]
    Net(#[from] NetError),
}

#[derive(Deserialize)]
struct Head {
    #[serde(rename = "type")]
    event_type: TimelineEventType,
    state_key: Option<String>,
}

/// What a response says of the members of one room.
#[derive(Default)]
struct RoomMembers {
    turns_encrypted: bool,
    /// Joined or invited, going by the response's state.
    changed: BTreeSet<OwnedUserId>,
    /// In the order they happened, as far as a response tells that.
    transitions: Vec<(OwnedUserId, MembershipState)>,
}

fn is_active(membership: Option<&MembershipState>) -> bool {
    matches!(
        membership,
        Some(MembershipState::Join | MembershipState::Invite)
    )
}

fn membership_in<T>(raw: &Raw<T>) -> Option<MembershipState> {
    let content = raw.get_field::<RoomMemberEventContent>("content");
    Some(content.ok()??.membership)
}

fn members_of<T>(required_state: &[Raw<T>], timeline: &[Raw<impl Sized>]) -> RoomMembers {
    let mut members = RoomMembers::default();
    for raw in required_state {
        let Ok(head) = raw.deserialize_as_unchecked::<Head>() else {
            continue;
        };
        match (head.event_type, head.state_key) {
            (TimelineEventType::RoomEncryption, _) => members.turns_encrypted = true,
            (TimelineEventType::RoomMember, Some(state_key)) => {
                let Ok(user_id) = UserId::parse(&state_key) else {
                    continue;
                };
                let membership = membership_in(raw);
                if is_active(membership.as_ref()) {
                    members.changed.insert(user_id.clone());
                }
                if let Some(membership) = membership {
                    members.transitions.push((user_id, membership));
                }
            }
            _ => {}
        }
    }
    for raw in timeline {
        let Ok(Head {
            event_type: TimelineEventType::RoomMember,
            state_key: Some(state_key),
        }) = raw.deserialize_as_unchecked::<Head>()
        else {
            continue;
        };
        if let (Ok(user_id), Some(membership)) = (UserId::parse(&state_key), membership_in(raw)) {
            if is_active(Some(&membership)) {
                members.changed.insert(user_id.clone());
            }
            members.transitions.push((user_id, membership));
        }
    }
    members
}

/// What the store says of a room, before the response goes in.
struct StoredMembers {
    encrypted: bool,
    memberships: BTreeMap<OwnedUserId, MembershipState>,
}

/// Whether anything in `transitions` changes who gets the room's keys. A
/// member can come and go within one response, which only taking the events
/// one by one tells.
fn recipients_change(
    mut memberships: BTreeMap<OwnedUserId, MembershipState>,
    transitions: Vec<(OwnedUserId, MembershipState)>,
) -> bool {
    let mut changes = false;
    for (user_id, membership) in transitions {
        changes |= changes_key_recipients(memberships.get(&user_id), &membership);
        memberships.insert(user_id, membership);
    }
    changes
}

/// Who `transitions` bring into the room, joined or invited, from anything
/// else they were. Being there already says nothing new, however many times a
/// response repeats it or a profile changes.
fn arrivals(
    memberships: &BTreeMap<OwnedUserId, MembershipState>,
    transitions: &[(OwnedUserId, MembershipState)],
) -> BTreeSet<OwnedUserId> {
    let mut memberships = memberships.clone();
    let mut arrived = BTreeSet::new();
    for (user_id, membership) in transitions {
        let before = memberships.insert(user_id.clone(), membership.clone());
        if !is_active(Some(membership)) {
            arrived.remove(user_id);
        } else if before.as_ref() != Some(membership) {
            arrived.insert(user_id.clone());
        }
    }
    arrived
}

/// Tells the machine of the members in `batch`. Rooms the batch has nothing
/// to say about the members of cost nothing, and the store is asked once.
/// The members turns of rooms the batch may turn encrypted come back, to be
/// held until the batch is committed.
pub(super) async fn follow_batch(
    session: &Session,
    batch: &SyncBatch,
) -> Result<Vec<OwnedMutexGuard<()>>, MembersError> {
    let by_room: BTreeMap<&OwnedRoomId, RoomMembers> = batch
        .rooms
        .iter()
        .filter_map(|(room_id, room)| Some((room_id, room.room.as_ref()?)))
        .filter(|(_, room)| room.invite_state.is_none())
        .map(|(room_id, room)| (room_id, members_of(&room.required_state, &room.timeline)))
        .filter(|(_, members)| members.turns_encrypted || !members.transitions.is_empty())
        .collect();
    if by_room.is_empty() {
        return Ok(Vec::new());
    }
    let mut turns = Vec::new();
    for (room_id, _) in by_room.iter().filter(|(_, room)| room.turns_encrypted) {
        turns.push(session.rooms.members_turn(room_id).await);
    }
    let wanted: Vec<(OwnedRoomId, BTreeSet<OwnedUserId>)> = by_room
        .iter()
        .map(|(room_id, members)| {
            let users = members.transitions.iter().map(|(user, _)| user.clone());
            ((*room_id).clone(), users.collect())
        })
        .collect();
    let mut stored = session
        .store
        .read(move |tx| {
            let mut stored = BTreeMap::new();
            for (room_id, users) in wanted {
                let encrypted = tx.room(&room_id)?.is_some_and(|room| room.is_encrypted());
                let mut memberships = BTreeMap::new();
                for user_id in users.into_iter().filter(|_| encrypted) {
                    if let Some(member) = tx.member(&room_id, &user_id)? {
                        memberships.insert(user_id, member.membership);
                    }
                }
                let members = StoredMembers {
                    encrypted,
                    memberships,
                };
                stored.insert(room_id, members);
            }
            Ok(stored)
        })
        .await?;
    let mut arrived = BTreeSet::new();
    let mut reached = Vec::new();
    for (room_id, members) in by_room {
        let before = stored.remove(room_id);
        let (was_encrypted, memberships) = before.map_or((false, BTreeMap::new()), |before| {
            (before.encrypted, before.memberships)
        });
        let is_encrypted = was_encrypted || members.turns_encrypted;
        let active = match is_encrypted && !was_encrypted {
            true => active_members(session, room_id, &members.changed).await?,
            false => BTreeSet::new(),
        };
        session
            .crypto
            .follow_room_members(RoomMembersChange {
                is_encrypted,
                was_encrypted,
                changed: &members.changed,
                active: &active,
            })
            .await?;
        arrived.extend(active);
        if was_encrypted {
            let room_arrivals = arrivals(&memberships, &members.transitions);
            if !room_arrivals.is_empty() {
                reached.push(room_id);
            }
            arrived.extend(room_arrivals);
            if recipients_change(memberships, members.transitions) {
                session.crypto.discard_room_key(room_id).await?;
            }
        } else if is_encrypted {
            reached.push(room_id);
        }
    }
    session.crypto.refresh_devices_of(&arrived).await?;
    // Only a message to each keeper: their sending takes no members turn,
    // so the turns held for the batch can't keep it.
    for room_id in reached {
        session.calls.new_key_recipients(room_id);
    }
    Ok(turns)
}

async fn active_members(
    session: &Session,
    room_id: &RoomId,
    changed: &BTreeSet<OwnedUserId>,
) -> Result<BTreeSet<OwnedUserId>, MembersError> {
    let room = room_id.to_owned();
    let stored = session.store.read(move |tx| tx.members(&room)).await?;
    Ok(stored
        .into_iter()
        .filter(|member| {
            matches!(
                member.membership,
                MembershipState::Join | MembershipState::Invite
            )
        })
        .map(|member| member.user_id)
        .chain(changed.iter().cloned())
        .collect())
}

/// Whether an answer holds all members of a room or only those asked for.
enum AnswerScope {
    All,
    Some,
}

/// A `/members` answer, with what the store knew when it was asked for.
struct MembersAnswer {
    asked: Arc<MembersAsked>,
    chunk: Arc<[Raw<RoomMemberEvent>]>,
}

async fn fetch_members(
    session: &Session,
    room_id: &RoomId,
    options: SendOptions,
) -> Result<MembersAnswer, MembersError> {
    let asked = session.rooms.members_asked(room_id).await?;
    let request = get_member_events::v3::Request::new(room_id.to_owned());
    let response = session.net.send_with(request, options).await?;
    Ok(MembersAnswer {
        asked: Arc::new(asked),
        chunk: response.chunk.into(),
    })
}

/// Sending trusts the members as soon as they are stored, and a next reload
/// finds nothing new in them, so the machine has to know first: all this is
/// kept in the store of the machine and survives whatever stops this here.
/// Doing it for a store that then fails costs a look at some devices.
async fn take_in_members(
    session: &Session,
    room_id: &RoomId,
    answer: MembersAnswer,
    scope: AnswerScope,
) -> Result<(), MembersError> {
    let MembersAnswer { asked, chunk } = answer;
    let _members_turn = session.rooms.members_turn(room_id).await;
    let found = session
        .rooms
        .members_found(room_id, asked.clone(), chunk.clone())
        .await?;
    pause::at("rooms.members.found").await;
    if found.encrypted {
        let no_change = BTreeSet::new();
        session
            .crypto
            .follow_room_members(RoomMembersChange {
                is_encrypted: true,
                was_encrypted: false,
                changed: &no_change,
                active: &found.active,
            })
            .await?;
        session.crypto.refresh_devices_of(&found.arrived).await?;
        if found.recipients_changed {
            session.crypto.discard_room_key(room_id).await?;
        }
        if !found.arrived.is_empty() {
            session.calls.new_key_recipients(room_id);
        }
    }
    let rooms = &session.rooms;
    let changed = match scope {
        AnswerScope::All => rooms.store_all_members(room_id, asked, chunk).await?,
        AnswerScope::Some => rooms.store_some_members(room_id, asked, chunk).await?,
    };
    session.timelines.members_changed(room_id, changed);
    Ok(())
}

/// Fetches all members of a room. What sync brings is never all of them, so
/// this is also how anyone who joined and left unseen comes up. Reloading says
/// nothing by itself: the room key stays unless who gets it changed. No event
/// of the room gets ready while the answer goes in.
pub(crate) async fn reload_members(
    session: &Session,
    room_id: &RoomId,
    options: SendOptions,
) -> Result<(), MembersError> {
    let answer = fetch_members(session, room_id, options).await?;
    let gates = session.send.gates();
    let _key_turn = gates.key_turn(room_id).await;
    take_in_members(session, room_id, answer, AnswerScope::All).await
}

/// [`reload_members`] for who holds the room's key turn already.
pub(crate) async fn reload_members_in_key_turn(
    session: &Session,
    room_id: &RoomId,
    options: SendOptions,
) -> Result<(), MembersError> {
    let answer = fetch_members(session, room_id, options).await?;
    take_in_members(session, room_id, answer, AnswerScope::All).await
}

/// What came of looking up one member.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum MemberLookup {
    /// The store has a member of them by now, or they aren't in the room:
    /// nothing was asked.
    NotNeeded,
    Answered,
}

/// Fetches the member event of someone sync brought no member event of,
/// which servers that take `$LAZY` for a state key never do. It goes in as
/// `/members` answers do, with the machine told first, so that sending finds
/// the same either way. A member sync brought meanwhile stays as sync left
/// them.
pub(crate) async fn look_up_member(
    session: &Session,
    room_id: &RoomId,
    user_id: &UserId,
    options: SendOptions,
) -> Result<MemberLookup, MembersError> {
    let Some(asked) = session.rooms.member_asked(room_id, user_id).await? else {
        return Ok(MemberLookup::NotNeeded);
    };
    let mut request = get_state_event_for_key::v3::Request::new(
        room_id.to_owned(),
        StateEventType::RoomMember,
        user_id.to_string(),
    );
    request.format = StateEventFormat::Event;
    let response = session.net.send_with(request, options).await?;
    let event = response.into_event();
    if !matches!(event.get_field::<OwnedEventId>("event_id"), Ok(Some(_))) {
        // What the server sends for a `format` it doesn't know, and nothing
        // here can store.
        eprintln!("meteor: the member event of {user_id} in {room_id} came without its event ID");
        return Ok(MemberLookup::Answered);
    }
    let answer = MembersAnswer {
        asked: Arc::new(asked),
        chunk: Arc::new([event.cast_unchecked()]),
    };
    let gates = session.send.gates();
    let _key_turn = gates.key_turn(room_id).await;
    take_in_members(session, room_id, answer, AnswerScope::Some).await?;
    Ok(MemberLookup::Answered)
}

/// Asks the server whether a room is encrypted and keeps the answer. Only a
/// plain "no such state" proves it isn't: whatever else goes wrong says
/// nothing of the room.
pub(crate) async fn settle_room_encryption(
    session: &Session,
    room_id: &RoomId,
    options: SendOptions,
) -> Result<bool, MembersError> {
    let request = get_state_event_for_key::v3::Request::new(
        room_id.to_owned(),
        StateEventType::RoomEncryption,
        String::new(),
    );
    let encrypted = match session.net.send_with(request, options).await {
        Ok(_) => true,
        Err(error) if matches!(error.api_kind(), Some(ErrorKind::NotFound)) => false,
        Err(error) => return Err(error.into()),
    };
    session.rooms.settle_encryption(room_id, encrypted).await?;
    Ok(encrypted)
}

#[cfg(test)]
#[path = "members_tests.rs"]
mod tests;
