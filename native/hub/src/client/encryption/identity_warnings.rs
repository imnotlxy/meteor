//! Warnings about room members whose cryptographic identity changed, and
//! acknowledging those changes.
//!
//! The SDK tracks, per room, which members' identities are in pin violation
//! (an unverified identity changed after it was first seen) or in
//! verification violation (a verified identity changed). Each encrypted room
//! shown in a chat view follows that stream while the view is open and
//! publishes the full list as `room_identity_warnings` events; the latest
//! list is kept so the chat page can read it when it opens.
//!
//! Every change to any stored identity, including the user's own trust in it
//! (verifying, accepting a change), is also reported as
//! `user_identities_changed`, so pages showing a member's identity status
//! follow it even when no room's warnings change.

use crate::client::session::lifecycle::{
    check_issuing_session, check_session, current_client, current_session, issuing_session,
};
use crate::client::session::registry;
use crate::client::session::registry::Session;
use crate::client::session::registry::spawn;
use crate::client::session::registry::{SessionGuard, SessionLocal};
use crate::client::session::tasks::SessionTasks;
use crate::dto::{
    IdentityWarningData, IdentityWarningKindData, RoomIdentityWarningsData,
    UserIdentitiesChangedData, UserVerificationStatusData,
};
use crate::error::{HubError, HubResult};
use crate::ffi::events;
use futures_util::{StreamExt, pin_mut};
use matrix_sdk::{
    Client, Room,
    ruma::{
        OwnedUserId, UserId,
        events::room::member::{MembershipState, SyncRoomMemberEvent},
    },
};
use matrix_sdk_crypto::{IdentityState, IdentityStatusChange, RoomIdentityProvider};
use std::{
    collections::{BTreeMap, HashMap},
    sync::Arc,
};
use tokio::{sync::Notify, task::JoinHandle};

/// A room's last published list and the session it was published in.
struct PublishedWarnings {
    session: u64,
    warnings: Vec<IdentityWarningData>,
}

static ROOM_WARNINGS: SessionLocal<parking_lot::Mutex<HashMap<String, PublishedWarnings>>> =
    SessionLocal::new(Default::default);

static FOLLOWERS: SessionLocal<parking_lot::Mutex<HashMap<String, IdentityWarningsFollower>>> =
    SessionLocal::new(Default::default);

fn room_warnings() -> SessionGuard<HashMap<String, PublishedWarnings>> {
    ROOM_WARNINGS.current().lock_arc()
}

fn followers() -> SessionGuard<HashMap<String, IdentityWarningsFollower>> {
    FOLLOWERS.current().lock_arc()
}

fn publish(room_id: &str, session: u64, warnings: Vec<IdentityWarningData>) {
    let mut room_warnings = room_warnings();
    // Checked under the lock: a follower the session switch has not aborted
    // yet must not leave its list for the next account to read.
    if check_session(Some(session)).is_err() {
        return;
    }
    let previous = room_warnings
        .get(room_id)
        .filter(|published| published.session == session)
        .map_or(&[][..], |published| published.warnings.as_slice());
    if previous == warnings.as_slice() {
        return;
    }
    if warnings.is_empty() {
        room_warnings.remove(room_id);
    } else {
        room_warnings.insert(
            room_id.to_owned(),
            PublishedWarnings {
                session,
                warnings: warnings.clone(),
            },
        );
    }
    // Emitted under the lock so two followers' lists for the same room reach
    // Dart in the order they were stored.
    events::room_identity_warnings(
        &registry::running(),
        &RoomIdentityWarningsData {
            room_id: room_id.to_owned(),
            warnings,
        },
    );
}

/// Follows the identity warnings of one room until dropped.
struct IdentityWarningsFollower {
    session: u64,
    task: JoinHandle<()>,
    #[cfg(test)]
    handled_batches: tokio::sync::watch::Receiver<u64>,
}

impl Drop for IdentityWarningsFollower {
    fn drop(&mut self) {
        self.task.abort();
    }
}

/// Follows the warnings of `room_id` exactly while `is_shown` says a chat
/// view shows it, asked under the followers' lock so that concurrent opens
/// and closes of its views settle on the answer of the last one. Starting
/// needs the encrypted `room`; a close passes `None`, as it only ever stops
/// following.
pub(in crate::client) fn follow_while_shown(
    room_id: &str,
    room: Option<&Room>,
    is_shown: impl FnOnce() -> bool,
) {
    let session = issuing_session().unwrap_or_else(current_session);
    let mut followers = followers();
    if !is_shown() {
        followers.remove(room_id);
        return;
    }
    if followers
        .get(room_id)
        .is_some_and(|follower| follower.session == session)
    {
        return;
    }
    let Some(room) = room.filter(|room| room.encryption_state().is_encrypted()) else {
        return;
    };
    // Identities may have changed while nobody followed the room, so the
    // list a previous follower left is stale until the SDK reports anew.
    publish(room_id, session, Vec::new());
    #[cfg(test)]
    let (handled_batches_sender, handled_batches) = tokio::sync::watch::channel(0);
    let task = spawn(follow_identity_warnings(
        room.clone(),
        session,
        #[cfg(test)]
        handled_batches_sender,
    ));
    followers.insert(
        room_id.to_owned(),
        IdentityWarningsFollower {
            session,
            task,
            #[cfg(test)]
            handled_batches,
        },
    );
}

async fn follow_identity_warnings(
    room: Room,
    session: u64,
    #[cfg(test)] handled_batches: tokio::sync::watch::Sender<u64>,
) {
    let room_id = room.room_id().to_string();
    // Fails only without an encryption machine, i.e. no warning can arise.
    let Ok(changes) = room.subscribe_to_identity_status_changes().await else {
        return;
    };
    pin_mut!(changes);
    // The SDK keeps reporting members after they left: its membership check
    // only asks whether the room knows them. Leaving clears their warning
    // once, but a later change of their identity raises it again, and
    // rejoining with an identity still in violation reports nothing. So the
    // list is filtered by membership and rebuilt whenever it changes.
    let memberships_changed = Arc::new(Notify::new());
    let notify = memberships_changed.clone();
    let handle =
        room.client()
            .add_room_event_handler(room.room_id(), move |_: SyncRoomMemberEvent| {
                notify.notify_one();
                async {}
            });
    let _handler_guard = room.client().event_handler_drop_guard(handle);
    let mut violations = BTreeMap::new();
    loop {
        tokio::select! {
            batch = changes.next() => {
                let Some(batch) = batch else {
                    return;
                };
                apply_changes(&mut violations, batch);
            }
            () = memberships_changed.notified() => {}
        }
        let warnings = if room.encryption_state().is_encrypted() {
            warnings_of_members(&room, &violations).await
        } else {
            Vec::new()
        };
        publish(&room_id, session, warnings);
        #[cfg(test)]
        handled_batches.send_modify(|handled| *handled += 1);
    }
}

/// The SDK's first batch lists every member in violation; later batches only
/// carry the members whose state changed.
fn apply_changes(
    violations: &mut BTreeMap<OwnedUserId, IdentityWarningKindData>,
    batch: Vec<IdentityStatusChange>,
) {
    for change in batch {
        match warning_kind(&change.changed_to) {
            Some(kind) => violations.insert(change.user_id, kind),
            None => violations.remove(&change.user_id),
        };
    }
}

fn warning_kind(state: &IdentityState) -> Option<IdentityWarningKindData> {
    match state {
        IdentityState::PinViolation => Some(IdentityWarningKindData::PinViolation),
        IdentityState::VerificationViolation => {
            Some(IdentityWarningKindData::VerificationViolation)
        }
        IdentityState::Verified | IdentityState::Pinned => None,
    }
}

/// The violations of members who are joined or invited.
async fn warnings_of_members(
    room: &Room,
    violations: &BTreeMap<OwnedUserId, IdentityWarningKindData>,
) -> Vec<IdentityWarningData> {
    let mut warnings = Vec::with_capacity(violations.len());
    for (user_id, kind) in violations {
        let Ok(Some(member)) = room.get_member_no_sync(user_id).await else {
            continue;
        };
        if !matches!(
            member.membership(),
            MembershipState::Join | MembershipState::Invite
        ) {
            continue;
        }
        warnings.push(IdentityWarningData {
            user_id: user_id.to_string(),
            display_name: member.name().to_owned(),
            kind: *kind,
        });
    }
    warnings
}

/// Stops following every room and forgets the lists without telling Dart,
/// after logging out.
pub(in crate::client) fn forget_identity_warnings(ended: &Session) {
    FOLLOWERS.of(ended).lock().clear();
    ROOM_WARNINGS.of(ended).lock().clear();
}

/// The latest list of the room; later changes arrive as
/// `room_identity_warnings` events while a chat view shows it.
pub fn room_identity_warnings(room_id: &str) -> HubResult<RoomIdentityWarningsData> {
    let session = issuing_session().unwrap_or_else(current_session);
    let room_warnings = room_warnings();
    // Checked under the lock, see `check_issuing_session`.
    check_issuing_session()?;
    Ok(RoomIdentityWarningsData {
        room_id: room_id.to_owned(),
        warnings: room_warnings
            .get(room_id)
            .filter(|published| published.session == session)
            .map(|published| published.warnings.clone())
            .unwrap_or_default(),
    })
}

/// Reports every change to a stored identity as `user_identities_changed`
/// until the session ends.
pub(in crate::client) fn spawn_identity_changes_listener(
    client: Arc<Client>,
    tasks: &SessionTasks,
) {
    tasks.spawn(async move {
        // Fails only without an encryption machine, i.e. no identity is stored.
        let Ok(updates) = client.encryption().user_identities_stream().await else {
            return;
        };
        pin_mut!(updates);
        let own_user_id = client.user_id().map(ToOwned::to_owned);
        while let Some(updates) = updates.next().await {
            let user_ids = updates
                .new
                .keys()
                .chain(updates.changed.keys())
                .collect::<Vec<_>>();
            events::user_identities_changed(
                &registry::running(),
                &UserIdentitiesChangedData {
                    // Every other identity counts as verified only through the
                    // user's own one.
                    own_identity_changed: own_user_id
                        .as_ref()
                        .is_some_and(|own| user_ids.contains(&own)),
                    user_ids: user_ids.iter().map(ToString::to_string).collect(),
                },
            );
        }
    });
}

/// How far the user trusts `user_id`'s identity, read from the local crypto
/// store only.
///
/// The SDK tells pin violations apart only through [`RoomIdentityProvider`];
/// its lookups ignore the room's membership, so any of the client's rooms
/// answers for any user.
pub(in crate::client) async fn stored_identity_status(
    room: &Room,
    user_id: &UserId,
) -> UserVerificationStatusData {
    let Some(identity) = RoomIdentityProvider::user_identity(room, user_id).await else {
        return UserVerificationStatusData::NoIdentity;
    };
    match room.state_of(&identity) {
        IdentityState::Verified => UserVerificationStatusData::Verified,
        IdentityState::Pinned => UserVerificationStatusData::Unverified,
        IdentityState::PinViolation => UserVerificationStatusData::PinViolation,
        IdentityState::VerificationViolation => UserVerificationStatusData::VerificationViolation,
    }
}

/// Accepts the user's current identity so that it no longer raises a
/// warning.
///
/// A verified identity that changed is in verification violation;
/// withdrawing the verification also pins the new identity, after which it
/// counts as an unverified one. Any other changed identity only needs
/// pinning.
pub async fn acknowledge_identity_change(user_id: &str) -> HubResult<()> {
    let client = current_client().await?;
    let user_id = UserId::parse(user_id)
        .map_err(|error| HubError::invalid(format!("Invalid user id: {error}")))?;
    let identity = client
        .encryption()
        .get_user_identity(&user_id)
        .await
        .map_err(|error| HubError::sdk("Failed to load user identity", &error))?
        .ok_or_else(|| HubError::not_found("This user does not have an encryption identity"))?;
    let acknowledged = if identity.has_verification_violation() {
        identity.withdraw_verification().await
    } else {
        identity.pin().await
    };
    acknowledged.map_err(|error| HubError::sdk("Failed to accept the new identity", &error))
}

#[cfg(test)]
pub(in crate::client) fn is_followed_for_tests(room_id: &str) -> bool {
    followers().contains_key(room_id)
}

/// Counts the batches the room's follower handled, from the SDK or from
/// membership changes alike.
#[cfg(test)]
pub(in crate::client) fn handled_batches_for_tests(
    room_id: &str,
) -> tokio::sync::watch::Receiver<u64> {
    match followers().get(room_id) {
        Some(follower) => follower.handled_batches.clone(),
        None => panic!("{room_id} is not followed"),
    }
}
