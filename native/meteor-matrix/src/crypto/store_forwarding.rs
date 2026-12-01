//! Every method of the SDK's `CryptoStore`, once, for the stores that wrap
//! another one and step in at a few of them.
//!
//! Each method is filed as one that reads or one that changes something: the
//! file, a lease or the connections. A wrapper takes on one of two traits,
//! whose methods it overrides where it steps in:
//!
//! - [`Forwards`] passes everything on.
//! - [`ForwardsReads`] passes on what reads, and has no answer of its own to
//!   what changes. That is for a wrapper which must let no change through: it
//!   does not compile until it says what becomes of each.
//!
//! What keeps a method the SDK adds later from getting past such a wrapper:
//!
//! - One the SDK requires does not compile until it is filed here, as one
//!   that reads or one that changes.
//! - One the SDK provides a body for is denied by
//!   `clippy::missing_trait_methods` on the impls made here, until it is filed
//!   here as well. Left alone, its body would run on the wrapper, with only
//!   the wrapper's methods to reach the store through.
//! - Filed as one that changes, it is in [`CHANGES`], which the tests of the
//!   wrappers hold what they call against.
//! - Filed as one that reads against its name, it fails the test of the
//!   names here.

use async_trait::async_trait;
use matrix_sdk_common::cross_process_lock::CrossProcessLockGeneration;
use matrix_sdk_crypto::{
    Account, DeviceData, GossipRequest, SecretInfo, UserIdentityData,
    olm::{
        InboundGroupSession, OlmMessageHash, OutboundGroupSession, PrivateCrossSigningIdentity,
        SenderDataType, Session,
    },
    store::{
        DynCryptoStore, Result,
        types::{
            BackupKeys, Changes, DehydratedDeviceKey, PendingChanges, RoomKeyCounts,
            RoomKeyWithheldEntry, RoomPendingKeyBundleDetails, RoomSettings,
            StoredRoomKeyBundleData, TrackedUser,
        },
    },
    vodozemac::Curve25519PublicKey,
};
use ruma::{
    DeviceId, OwnedDeviceId, RoomId, TransactionId, UserId, events::secret::request::SecretName,
};
use std::collections::HashMap;
use zeroize::Zeroizing;

/// Hands the methods of `CryptoStore` to the macro `$then`, after whatever
/// else it was given.
macro_rules! with_crypto_store_methods {
    ($then:ident $($given:tt)*) => {
        $then! {
            $($given)*
            reads {
                async fn load_account(&self) -> Option<Account>;
                async fn load_identity(&self) -> Option<PrivateCrossSigningIdentity>;
                async fn get_sessions(&self, sender_key: &str) -> Option<Vec<Session>>;
                async fn get_inbound_group_session(
                    &self,
                    room_id: &RoomId,
                    session_id: &str,
                ) -> Option<InboundGroupSession>;
                async fn get_withheld_info(
                    &self,
                    room_id: &RoomId,
                    session_id: &str,
                ) -> Option<RoomKeyWithheldEntry>;
                async fn get_withheld_sessions_by_room_id(
                    &self,
                    room_id: &RoomId,
                ) -> Vec<RoomKeyWithheldEntry>;
                async fn get_inbound_group_sessions(&self) -> Vec<InboundGroupSession>;
                async fn inbound_group_session_counts(
                    &self,
                    backup_version: Option<&str>,
                ) -> RoomKeyCounts;
                async fn get_inbound_group_sessions_by_room_id(
                    &self,
                    room_id: &RoomId,
                ) -> Vec<InboundGroupSession>;
                async fn get_inbound_group_sessions_for_device_batch(
                    &self,
                    sender_key: Curve25519PublicKey,
                    sender_data_type: SenderDataType,
                    after_session_id: Option<String>,
                    limit: usize,
                ) -> Vec<InboundGroupSession>;
                async fn inbound_group_sessions_for_backup(
                    &self,
                    backup_version: &str,
                    limit: usize,
                ) -> Vec<InboundGroupSession>;
                async fn load_backup_keys(&self) -> BackupKeys;
                async fn load_dehydrated_device_pickle_key(&self) -> Option<DehydratedDeviceKey>;
                async fn get_outbound_group_session(
                    &self,
                    room_id: &RoomId,
                ) -> Option<OutboundGroupSession>;
                async fn load_tracked_users(&self) -> Vec<TrackedUser>;
                async fn get_device(
                    &self,
                    user_id: &UserId,
                    device_id: &DeviceId,
                ) -> Option<DeviceData>;
                async fn get_user_devices(
                    &self,
                    user_id: &UserId,
                ) -> HashMap<OwnedDeviceId, DeviceData>;
                async fn get_own_device(&self) -> DeviceData;
                async fn get_user_identity(&self, user_id: &UserId) -> Option<UserIdentityData>;
                async fn is_message_known(&self, message_hash: &OlmMessageHash) -> bool;
                async fn get_outgoing_secret_requests(
                    &self,
                    request_id: &TransactionId,
                ) -> Option<GossipRequest>;
                async fn get_secret_request_by_info(
                    &self,
                    secret_info: &SecretInfo,
                ) -> Option<GossipRequest>;
                async fn get_unsent_secret_requests(&self) -> Vec<GossipRequest>;
                async fn get_secrets_from_inbox(
                    &self,
                    secret_name: &SecretName,
                ) -> Vec<Zeroizing<String>>;
                async fn get_room_settings(&self, room_id: &RoomId) -> Option<RoomSettings>;
                async fn get_received_room_key_bundle_data(
                    &self,
                    room_id: &RoomId,
                    user_id: &UserId,
                ) -> Option<StoredRoomKeyBundleData>;
                async fn get_pending_key_bundle_details_for_room(
                    &self,
                    room_id: &RoomId,
                ) -> Option<RoomPendingKeyBundleDetails>;
                async fn get_all_rooms_pending_key_bundles(
                    &self,
                ) -> Vec<RoomPendingKeyBundleDetails>;
                async fn has_downloaded_all_room_keys(&self, room_id: &RoomId) -> bool;
                async fn get_custom_value(&self, key: &str) -> Option<Vec<u8>>;
                async fn next_batch_token(&self) -> Option<String>;
                async fn get_size(&self) -> Option<usize>;
            }
            changes {
                async fn save_changes(&self, changes: Changes) -> ();
                async fn save_pending_changes(&self, changes: PendingChanges) -> ();
                async fn save_inbound_group_sessions(
                    &self,
                    sessions: Vec<InboundGroupSession>,
                    backed_up_to_version: Option<&str>,
                ) -> ();
                async fn mark_inbound_group_sessions_as_backed_up(
                    &self,
                    backup_version: &str,
                    room_and_session_ids: &[(&RoomId, &str)],
                ) -> ();
                async fn reset_backup_state(&self) -> ();
                async fn delete_dehydrated_device_pickle_key(&self) -> ();
                async fn save_tracked_users(&self, users: &[(&UserId, bool)]) -> ();
                async fn delete_outgoing_secret_requests(
                    &self,
                    request_id: &TransactionId,
                ) -> ();
                async fn delete_secrets_from_inbox(&self, secret_name: &SecretName) -> ();
                async fn set_custom_value(&self, key: &str, value: Vec<u8>) -> ();
                async fn remove_custom_value(&self, key: &str) -> ();
                async fn try_take_leased_lock(
                    &self,
                    lease_duration_ms: u32,
                    key: &str,
                    holder: &str,
                ) -> Option<CrossProcessLockGeneration>;
                async fn close(&self) -> ();
                async fn reopen(&self) -> ();
            }
        }
    };
}

macro_rules! forwarding_traits {
    (
        reads { $(async fn $read:ident(&self $(, $read_arg:ident: $read_type:ty)* $(,)?) -> $read_out:ty;)* }
        changes { $(async fn $change:ident(&self $(, $change_arg:ident: $change_type:ty)* $(,)?) -> $change_out:ty;)* }
    ) => {
        /// A store over another one that everything goes on to, but for the
        /// methods it overrides.
        #[async_trait]
        pub(super) trait Forwards: Send + Sync {
            fn wrapped(&self) -> &DynCryptoStore;

            $(async fn $read(&self $(, $read_arg: $read_type)*) -> Result<$read_out> {
                self.wrapped().$read($($read_arg),*).await
            })*

            $(async fn $change(&self $(, $change_arg: $change_type)*) -> Result<$change_out> {
                self.wrapped().$change($($change_arg),*).await
            })*
        }

        /// A store over another one that it reads from, but for the methods
        /// it overrides, and that says itself what becomes of every change.
        #[async_trait]
        pub(super) trait ForwardsReads: Send + Sync {
            fn wrapped(&self) -> &DynCryptoStore;

            $(async fn $read(&self $(, $read_arg: $read_type)*) -> Result<$read_out> {
                self.wrapped().$read($($read_arg),*).await
            })*

            $(async fn $change(&self $(, $change_arg: $change_type)*) -> Result<$change_out>;)*
        }

        /// The methods filed as reading.
        #[cfg(test)]
        pub(super) const READS: &[&str] = &[$(stringify!($read)),*];

        /// The methods filed as changing something.
        #[cfg(test)]
        pub(super) const CHANGES: &[&str] = &[$(stringify!($change)),*];
    };
}

with_crypto_store_methods!(forwarding_traits);

macro_rules! crypto_store_impl {
    (
        $wrapper:ty, $forwarding:ident,
        reads { $(async fn $read:ident(&self $(, $read_arg:ident: $read_type:ty)* $(,)?) -> $read_out:ty;)* }
        changes { $(async fn $change:ident(&self $(, $change_arg:ident: $change_type:ty)* $(,)?) -> $change_out:ty;)* }
    ) => {
        // A method the SDK provides a body for has to be filed above too.
        #[deny(clippy::missing_trait_methods)]
        #[async_trait::async_trait]
        impl matrix_sdk_crypto::store::CryptoStore for $wrapper {
            type Error = matrix_sdk_crypto::store::CryptoStoreError;

            $(async fn $read(&self $(, $read_arg: $read_type)*) -> Result<$read_out> {
                <Self as $forwarding>::$read(self $(, $read_arg)*).await
            })*

            $(async fn $change(&self $(, $change_arg: $change_type)*) -> Result<$change_out> {
                <Self as $forwarding>::$change(self $(, $change_arg)*).await
            })*
        }
    };
}

/// Makes `wrapper` a `CryptoStore` out of its [`Forwards`] or
/// [`ForwardsReads`], whichever `forwarding` names.
macro_rules! crypto_store_of {
    ($wrapper:ty, $forwarding:ident) => {
        with_crypto_store_methods!(crypto_store_impl $wrapper, $forwarding,);
    };
}

crypto_store_of!(super::store::CrashPointStore, Forwards);
crypto_store_of!(super::reader_store::ReaderStore, ForwardsReads);

#[cfg(test)]
mod tests {
    use super::{CHANGES, READS};
    use crate::{
        crypto::reader_store::{ReaderStore, ReaderTakesNoLease},
        testing::scratch_dir,
    };
    use matrix_sdk_crypto::{
        Account,
        store::{
            CryptoStore, IntoCryptoStore,
            types::{Changes, PendingChanges},
        },
    };
    use meteor_crypto_store::OlmStore;
    use ruma::{device_id, events::secret::request::SecretName, room_id, user_id};
    use std::error::Error;

    /// How the SDK names what only reads. A method filed as reading under
    /// another name is either a change filed wrongly, which a reader would
    /// pass on to the file, or a new way of naming to add here once that is
    /// ruled out.
    const NAMED_AS_READING: [&str; 6] = [
        "get_",
        "load_",
        "is_",
        "has_",
        "inbound_group_session",
        "next_batch_token",
    ];

    #[test]
    fn nothing_filed_as_reading_is_named_like_a_change() {
        let misfiled: Vec<_> = READS
            .iter()
            .filter(|read| !NAMED_AS_READING.iter().any(|name| read.starts_with(name)))
            .collect();

        assert!(misfiled.is_empty(), "{misfiled:?}");
    }

    #[test]
    fn nothing_filed_as_changing_is_named_like_a_read() {
        let misfiled: Vec<_> = CHANGES
            .iter()
            .filter(|change| NAMED_AS_READING.iter().any(|name| change.starts_with(name)))
            .collect();

        assert!(misfiled.is_empty(), "{misfiled:?}");
    }

    /// Calls a change on the reader and notes its name, for the list of them
    /// to be held against [`CHANGES`].
    macro_rules! changed {
        ($called:ident, $reader:ident.$change:ident($($arg:expr),*)) => {{
            $called.push(stringify!($change));
            CryptoStore::$change(&$reader $(, $arg)*).await
        }};
    }

    /// The store under the reader is one that writes without a lease, so
    /// whatever the reader passed on would reach the file. A change that is
    /// added to [`CHANGES`] fails this until it is called here.
    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_reader_starts_no_write_whatever_change_it_is_asked_for() -> Result<(), Box<dyn Error>>
    {
        let dir = scratch_dir("reader-changes");
        let store = OlmStore::open_alone(&*dir).await?;
        let reader = ReaderStore::over(store.clone().into_crypto_store());
        let account = Account::with_device_id(user_id!("@alice:localhost"), device_id!("ALICE"));
        let (room_key_changes, pending) = (
            Changes {
                next_batch_token: Some("token".to_owned()),
                ..Changes::default()
            },
            PendingChanges {
                account: Some(account),
            },
        );
        let (room, name) = (room_id!("!room:localhost"), SecretName::RecoveryKey);
        let before = store.write_cost();
        let mut called = Vec::new();

        changed!(called, reader.save_changes(room_key_changes))?;
        changed!(called, reader.save_pending_changes(pending))?;
        changed!(
            called,
            reader.save_inbound_group_sessions(Vec::new(), Some("1"))
        )?;
        changed!(
            called,
            reader.mark_inbound_group_sessions_as_backed_up("1", &[(room, "session")])
        )?;
        changed!(called, reader.reset_backup_state())?;
        changed!(called, reader.delete_dehydrated_device_pickle_key())?;
        changed!(
            called,
            reader.save_tracked_users(&[(user_id!("@bob:localhost"), true)])
        )?;
        changed!(
            called,
            reader.delete_outgoing_secret_requests("request".into())
        )?;
        changed!(called, reader.delete_secrets_from_inbox(&name))?;
        changed!(called, reader.set_custom_value("key", vec![1]))?;
        changed!(called, reader.remove_custom_value("key"))?;
        let lease = changed!(called, reader.try_take_leased_lock(1000, "key", "reader"));
        changed!(called, reader.close())?;
        changed!(called, reader.reopen())?;

        assert_eq!(called, CHANGES);
        let refused = lease.err().map(|error| error.to_string());
        assert_eq!(refused, Some(ReaderTakesNoLease.to_string()));
        assert_eq!(store.write_cost(), before);
        // Closing the reader left the store open.
        assert_eq!(store.next_batch_token().await?, None);
        assert_eq!(store.get_custom_value("key").await?, None);
        store.close().await?;
        Ok(())
    }
}
