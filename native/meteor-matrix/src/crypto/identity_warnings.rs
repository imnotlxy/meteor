//! Warnings about room members whose cryptographic identity changed, and
//! acknowledging those changes.
//!
//! A pin violation is an unverified identity that changed after it was first
//! seen, a verification violation a verified one that changed. Each encrypted
//! room shown in a chat view is followed while the view is open, and its list
//! published in full; the latest list is kept so the chat page can read it
//! when it opens, and the rooms whose list changed are kept until taken, so
//! that a slow reader misses no room. Identities only change in the crypto store and members only
//! in the state store, so a list changes with an identity update or with
//! [`Security::on_members_changed`].

use super::{security::Security, verification::parse_user_id};
use matrix_sdk_crypto::{CryptoStoreError, UserIdentity};
use meteor_dto::{
    ErrorCode, HubError, IdentityWarningData, IdentityWarningKindData, RoomIdentityWarningsData,
    UserVerificationStatusData, UserVerificationStatusResponse,
};
use ruma::{OwnedRoomId, OwnedUserId, RoomId, UserId, events::room::member::MembershipState};
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::{Arc, Mutex as StdMutex, MutexGuard, PoisonError},
};
use tokio::sync::watch;

/// The warnings side of [`Security`].
pub(super) struct WarningsSide {
    followed: StdMutex<BTreeSet<OwnedRoomId>>,
    published: StdMutex<BTreeMap<OwnedRoomId, Vec<IdentityWarningData>>>,
    unannounced: StdMutex<BTreeSet<OwnedRoomId>>,
    changes: watch::Sender<u64>,
    #[cfg(test)]
    rescans: watch::Sender<u64>,
}

impl Default for WarningsSide {
    fn default() -> Self {
        Self {
            followed: StdMutex::default(),
            published: StdMutex::default(),
            unannounced: StdMutex::default(),
            changes: watch::Sender::new(0),
            #[cfg(test)]
            rescans: watch::Sender::new(0),
        }
    }
}

impl WarningsSide {
    fn followed(&self) -> MutexGuard<'_, BTreeSet<OwnedRoomId>> {
        self.followed.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn published(&self) -> MutexGuard<'_, BTreeMap<OwnedRoomId, Vec<IdentityWarningData>>> {
        self.published
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
    }

    fn unannounced(&self) -> MutexGuard<'_, BTreeSet<OwnedRoomId>> {
        self.unannounced
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
    }

    /// Only a change goes out, and a room without warnings is no entry.
    pub(super) fn publish(&self, room_id: &RoomId, warnings: Vec<IdentityWarningData>) {
        {
            let mut published = self.published();
            let before = published.get(room_id).map_or(&[][..], Vec::as_slice);
            if before == warnings {
                return;
            }
            if warnings.is_empty() {
                published.remove(room_id);
            } else {
                published.insert(room_id.to_owned(), warnings);
            }
        }
        self.unannounced().insert(room_id.to_owned());
        self.changes.send_modify(|changes| *changes += 1);
    }
}

fn state_of(identity: &UserIdentity) -> UserVerificationStatusData {
    if identity.is_verified() {
        return UserVerificationStatusData::Verified;
    }
    if identity.has_verification_violation() {
        return UserVerificationStatusData::VerificationViolation;
    }
    match identity {
        UserIdentity::Other(other) if other.identity_needs_user_approval() => {
            UserVerificationStatusData::PinViolation
        }
        _ => UserVerificationStatusData::Unverified,
    }
}

fn warning_kind(status: &UserVerificationStatusData) -> Option<IdentityWarningKindData> {
    match status {
        UserVerificationStatusData::PinViolation => Some(IdentityWarningKindData::PinViolation),
        UserVerificationStatusData::VerificationViolation => {
            Some(IdentityWarningKindData::VerificationViolation)
        }
        _ => None,
    }
}

impl Security {
    /// Moves on with every list that changes, for
    /// [`Self::take_identity_warning_changes`] to tell which.
    pub fn identity_warning_changes(&self) -> watch::Receiver<u64> {
        self.warnings.changes.subscribe()
    }

    /// The latest list of every room that changed since the last call.
    pub fn take_identity_warning_changes(&self) -> Vec<RoomIdentityWarningsData> {
        let rooms = std::mem::take(&mut *self.warnings.unannounced());
        let published = self.warnings.published();
        rooms
            .into_iter()
            .map(|room_id| RoomIdentityWarningsData {
                warnings: published.get(&room_id).cloned().unwrap_or_default(),
                room_id: room_id.to_string(),
            })
            .collect()
    }

    /// The last list of the room.
    pub fn room_identity_warnings(
        &self,
        room_id: &str,
    ) -> Result<RoomIdentityWarningsData, HubError> {
        let parsed = RoomId::parse(room_id)
            .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
        let warnings = self.warnings.published().get(&parsed).cloned();
        Ok(RoomIdentityWarningsData {
            room_id: room_id.to_owned(),
            warnings: warnings.unwrap_or_default(),
        })
    }

    /// For the chat view, as it shows or stops showing an encrypted room. A
    /// list left from an earlier visit may be stale, and goes first. Following
    /// starts before this returns, so that a close right after finds it; the
    /// new list takes crypto work nobody waits for.
    pub fn follow_identities_while_shown(self: &Arc<Self>, room_id: &RoomId, is_shown: bool) {
        if !is_shown {
            self.warnings.followed().remove(room_id);
            return;
        }
        if !self.warnings.followed().insert(room_id.to_owned()) {
            return;
        }
        self.warnings.publish(room_id, Vec::new());
        let security = self.clone();
        let room_id = room_id.to_owned();
        self.tasks.spawn(async move {
            security.on_members_changed(&room_id).await;
        });
    }

    #[cfg(test)]
    pub(crate) fn follows_identities_of(&self, room_id: &RoomId) -> bool {
        self.warnings.followed().contains(room_id)
    }

    #[cfg(test)]
    pub(crate) fn identity_rescans(&self) -> watch::Receiver<u64> {
        self.warnings.rescans.subscribe()
    }

    /// The room's members changed, in sync or by loading them.
    pub async fn on_members_changed(&self, room_id: &RoomId) {
        if self.warnings.followed().contains(room_id) {
            self.rescan_warnings(room_id).await;
        }
    }

    pub(super) async fn on_identities_changed(&self, _users: &[OwnedUserId]) {
        let followed: Vec<_> = self.warnings.followed().iter().cloned().collect();
        for room_id in followed {
            self.rescan_warnings(&room_id).await;
        }
    }

    async fn rescan_warnings(&self, room_id: &RoomId) {
        match self.warnings_of(room_id).await {
            Ok(warnings) => self.warnings.publish(room_id, warnings),
            Err(error) => eprintln!("meteor: reading identity warnings failed: {error}"),
        }
        #[cfg(test)]
        self.warnings.rescans.send_modify(|rescans| *rescans += 1);
    }

    async fn warnings_of(&self, room_id: &RoomId) -> Result<Vec<IdentityWarningData>, String> {
        let owned_room = room_id.to_owned();
        let members = self
            .store
            .read(move |tx| tx.members(&owned_room))
            .await
            .map_err(|error| error.to_string())?;
        let machine = self.driver.machine();
        let own_user = machine.user_id().to_owned();
        let mut warnings = Vec::new();
        for member in members {
            if member.user_id == own_user
                || !matches!(
                    member.membership,
                    MembershipState::Join | MembershipState::Invite
                )
            {
                continue;
            }
            let identity = machine
                .get_identity(&member.user_id, None)
                .await
                .map_err(|error| error.to_string())?;
            let kind = identity
                .as_ref()
                .and_then(|identity| warning_kind(&state_of(identity)));
            if let Some(kind) = kind {
                warnings.push(IdentityWarningData {
                    display_name: member
                        .display_name
                        .unwrap_or_else(|| member.user_id.localpart().to_owned()),
                    user_id: member.user_id.to_string(),
                    kind,
                });
            }
        }
        Ok(warnings)
    }

    /// Asks the server for the user's keys, as stored ones may be old.
    pub async fn user_verification_status(&self, user_id: &str) -> UserVerificationStatusResponse {
        let status = self.fetch_user_status(user_id).await;
        match status {
            Ok(status) => UserVerificationStatusResponse {
                user_id: user_id.to_owned(),
                status,
                error: None,
            },
            Err(error) => UserVerificationStatusResponse {
                user_id: user_id.to_owned(),
                status: UserVerificationStatusData::Unknown,
                error: Some(error.message),
            },
        }
    }

    async fn fetch_user_status(
        &self,
        user_id: &str,
    ) -> Result<UserVerificationStatusData, HubError> {
        let user_id = parse_user_id(user_id)?;
        self.query_user(&user_id)
            .await
            .map_err(|error| HubError::new(ErrorCode::Unknown, error.to_string()))?;
        let identity = self
            .driver
            .machine()
            .get_identity(&user_id, None)
            .await
            .map_err(|error| identity_failure(&error))?;
        Ok(identity
            .as_ref()
            .map_or(UserVerificationStatusData::NoIdentity, state_of))
    }

    pub(super) async fn query_user(&self, user_id: &UserId) -> Result<(), super::CryptoError> {
        self.outgoing.query_users([user_id].into_iter()).await
    }

    /// A changed verified identity stops being verified, and any other
    /// becomes the one to compare with from now on.
    pub async fn acknowledge_identity_change(&self, user_id: &str) -> Result<(), HubError> {
        let user_id = parse_user_id(user_id)?;
        let guard = self
            .driver
            .guard()
            .await
            .map_err(|error| HubError::new(ErrorCode::Unknown, error.to_string()))?;
        let identity = guard
            .get_identity(&user_id, None)
            .await
            .map_err(|error| identity_failure(&error))?
            .ok_or_else(|| HubError::not_found("This user does not have an encryption identity"))?;
        let acknowledged = if identity.has_verification_violation() {
            identity.withdraw_verification().await
        } else {
            identity.pin().await
        };
        acknowledged.map_err(|error| identity_failure(&error))
    }
}

fn identity_failure(error: &CryptoStoreError) -> HubError {
    HubError::new(
        ErrorCode::Unknown,
        format!("Failed to load user identity: {error}"),
    )
}
