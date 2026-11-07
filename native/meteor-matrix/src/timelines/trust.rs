//! What decrypted events say of their sender follows what is known of them.
//!
//! The answer of the crypto store is taken for each session of those whose
//! devices or identity changed, and stored events get it wherever it reads
//! differently. Nothing is decrypted again. That own identity decides how all
//! others are trusted is why a change of it goes over everyone.
//!
//! The crypto store only ever moves a session towards more trust, or to a
//! violation of it: what was read as trusted stays that way, as it was at the
//! time of reading.

use super::Timelines;
use super::pagination::store_error;
use futures_util::{FutureExt, StreamExt};
use matrix_sdk_common::deserialized_responses::EncryptionInfo;
use matrix_sdk_crypto::store::types::{DeviceChanges, IdentityChanges};
use meteor_store::SenderEncryptionInfo;
use ruma::{OwnedEventId, OwnedRoomId, OwnedUserId, UserId};
use std::collections::{BTreeMap, BTreeSet};
use tokio::sync::mpsc;

/// Whose events a change may read differently.
#[derive(Debug, Default, PartialEq, Eq)]
pub(super) enum Affected {
    Everyone,
    Senders(BTreeSet<OwnedUserId>),
    #[default]
    Nobody,
}

impl Affected {
    fn add(&mut self, sender: OwnedUserId) {
        match self {
            Self::Everyone => {}
            Self::Senders(senders) => {
                senders.insert(sender);
            }
            Self::Nobody => *self = Self::Senders(BTreeSet::from([sender])),
        }
    }

    fn take_in(&mut self, own: &UserId, identities: &IdentityChanges, devices: &DeviceChanges) {
        let changed_identities = identities.new.iter().chain(&identities.changed);
        for identity in changed_identities {
            if identity.user_id() == own {
                *self = Self::Everyone;
                return;
            }
            self.add(identity.user_id().to_owned());
        }
        let changed_devices = devices.new.iter().chain(&devices.changed);
        for device in changed_devices.chain(&devices.deleted) {
            self.add(device.user_id().to_owned());
        }
    }
}

impl Timelines {
    /// Keeps up with the crypto store for as long as the account runs. On a
    /// task of its own because its stream drops what isn't read in time;
    /// what comes in while the last change is dealt with goes in one round.
    pub(super) fn follow_trust(&self) -> mpsc::UnboundedReceiver<Affected> {
        let (changed, receiver) = mpsc::unbounded_channel();
        let crypto = self.inner.crypto.clone();
        let cancel = self.inner.cancel.child_token();
        self.inner.tasks.spawn(async move {
            let own = crypto.machine().user_id().to_owned();
            let mut rebuilds = crypto.rebuilds();
            let mut changes = crypto.machine().store().identities_stream_raw().boxed();
            loop {
                let change = tokio::select! {
                    change = changes.next() => change,
                    rebuilt = rebuilds.changed() => {
                        if rebuilt.is_err() {
                            return;
                        }
                        changes = crypto.machine().store().identities_stream_raw().boxed();
                        continue;
                    }
                    () = cancel.cancelled() => return,
                };
                // A machine that was replaced ends its stream, which can be
                // the first thing heard of that.
                let Some((identities, devices)) = change else {
                    changes = crypto.machine().store().identities_stream_raw().boxed();
                    continue;
                };
                let mut affected = Affected::default();
                affected.take_in(&own, &identities, &devices);
                while let Some(Some((identities, devices))) = changes.next().now_or_never() {
                    affected.take_in(&own, &identities, &devices);
                }
                if changed.send(affected).is_err() {
                    return;
                }
            }
        });
        receiver
    }

    pub(super) async fn refresh_encryption_info(&self, affected: Affected) {
        let stored = self
            .inner
            .store
            .read(move |tx| match affected {
                Affected::Nobody => Ok(Vec::new()),
                Affected::Everyone => tx.encryption_infos(),
                Affected::Senders(senders) => {
                    let mut stored = Vec::new();
                    for sender in senders {
                        stored.extend(tx.encryption_infos_of(&sender)?);
                    }
                    Ok(stored)
                }
            })
            .await;
        let stored = match stored {
            Ok(stored) => stored,
            Err(error) => {
                eprintln!("meteor: reading what decrypting said failed: {error}");
                return;
            }
        };
        let mut outdated = Vec::new();
        for info in stored {
            if let Some(current) = self.current_encryption_info(&info).await {
                outdated.push((info, current));
            }
        }
        if outdated.is_empty() {
            return;
        }
        let replaced = self
            .inner
            .store
            .write_replayable(move |tx| {
                let mut replaced: BTreeMap<OwnedRoomId, Vec<OwnedEventId>> = BTreeMap::new();
                for (stored, current) in &outdated {
                    let ids = tx.replace_encryption_info(stored, current)?;
                    let room = replaced.entry(stored.room_id.clone()).or_default();
                    room.extend(ids);
                }
                Ok(replaced)
            })
            .await
            .map_err(store_error);
        match replaced {
            Ok(replaced) => {
                for (room_id, ids) in replaced {
                    self.show_rewritten(&room_id, ids).await;
                }
            }
            Err(error) => eprintln!("meteor: storing trust failed: {}", error.message),
        }
    }

    /// What the crypto store says now, if that is something else.
    async fn current_encryption_info(&self, stored: &SenderEncryptionInfo) -> Option<Vec<u8>> {
        let info: EncryptionInfo = serde_json::from_slice(&stored.encryption_info).ok()?;
        let session_id = info.session_id()?;
        let machine = self.inner.crypto.machine();
        let current = machine
            .get_session_encryption_info(&stored.room_id, session_id, &stored.sender)
            .await
            .ok()?;
        let current = serde_json::to_vec(&*current).ok()?;
        (current != stored.encryption_info).then_some(current)
    }
}
