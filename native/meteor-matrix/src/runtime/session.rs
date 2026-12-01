//! What a restore makes of an account's files: everything the account's work
//! goes through, ready before anything connects.

use super::supervision::SyncControl;
use crate::accounts::{Account, layout::AccountDir};
use crate::crypto::{CryptoDriver, CryptoError, CryptoStoreAccess, Holder, Security};
use crate::error::Context;
use crate::error::{OpError, OpResult};
use crate::media::Media;
use crate::ops::{
    AccountOps, CallLog, Calls, DirectChatLocks, FolderEdits, KeyedLocks, LinkPreviews,
    ReadReceipts, RoomVersions, SpaceLists, WatchedKnocks,
};
use crate::rooms::{RoomRules, RoomsModel};
use crate::rtc::Rtc;
use crate::search::{IndexInbox, Search};
use crate::send::{MachineMessages, RoomGates, SendQueue, draft_wording};
use crate::timelines::{TimelineParts, Timelines};
use crate::uninterrupted::AccountLease;
use matrix_sdk_crypto::store::CryptoStoreError;
use meteor_dto::ErrorCode;
use meteor_net::{
    AccountTasks, AuthInput, EndpointFailure, Net, NetError, PathInput, RetryWatch, SendOptions,
    SessionStore, StoredSession,
};
use meteor_store::{Store, is_database_damage, remove_database};
use ruma::{OwnedRoomId, api::OutgoingRequest};
use std::{path::Path, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

pub(crate) const STATE_DATABASE: &str = "meteor.sqlite3";

/// Who a session runs for, which decides how it shares the account's files.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum SessionRole {
    App,
    /// A button of a notification, in a process that may have started just
    /// for it.
    NotificationAction,
}

impl SessionRole {
    fn holder(self) -> Holder {
        match self {
            Self::App => Holder::MainApp,
            Self::NotificationAction => Holder::NotificationAction,
        }
    }
}

/// The running parts of one signed-in account.
pub struct Session {
    pub net: Net,
    pub crypto: CryptoDriver,
    pub security: Arc<Security>,
    pub store: Arc<Store>,
    pub rooms: Arc<RoomsModel>,
    pub sync: Arc<SyncControl>,
    pub direct_chats: DirectChatLocks,
    pub timelines: Timelines,
    pub search: Arc<Search>,
    pub send: Arc<SendQueue>,
    pub media: Media,
    pub account: AccountOps,
    pub power_level_writes: KeyedLocks<OwnedRoomId>,
    pub link_previews: LinkPreviews,
    pub knocks: WatchedKnocks,
    pub spaces: SpaceLists,
    pub reads: ReadReceipts,
    pub folders: FolderEdits,
    pub room_versions: RoomVersions,
    pub rtc: Rtc,
    pub calls: Calls,
    pub call_log: Arc<CallLog>,
    tasks: AccountTasks,
}

impl Session {
    /// For what a person waits for and the server may safely be asked again:
    /// rate limits and server errors are waited out, a lost connection is
    /// reported.
    pub async fn send_until_answered<R>(&self, request: R) -> Result<R::IncomingResponse, NetError>
    where
        R: OutgoingRequest,
        R::Authentication: AuthInput,
        R::PathBuilder: PathInput,
        R::EndpointError: EndpointFailure,
    {
        self.send_while_running(request, SendOptions::until_cancelled())
            .await
    }

    /// For what a person waits for and must not happen twice: only a rate
    /// limit says that the server did nothing.
    pub async fn send_waiting_out_limits<R>(
        &self,
        request: R,
    ) -> Result<R::IncomingResponse, NetError>
    where
        R: OutgoingRequest,
        R::Authentication: AuthInput,
        R::PathBuilder: PathInput,
        R::EndpointError: EndpointFailure,
    {
        self.send_while_running(request, SendOptions::waiting_out_rate_limits())
            .await
    }

    /// For what can safely happen twice and ends when the person waiting for
    /// it moves on, which drops the future.
    pub async fn send_while_wanted<R>(&self, request: R) -> Result<R::IncomingResponse, NetError>
    where
        R: OutgoingRequest,
        R::Authentication: AuthInput,
        R::PathBuilder: PathInput,
        R::EndpointError: EndpointFailure,
    {
        self.send_while_running(request, SendOptions::while_wanted())
            .await
    }

    /// [`Self::send_while_wanted`] for a query whose failures its owner shows
    /// and whose next attempt the owner can ask for through `watch`. One
    /// attempt ends after `attempt_timeout`, which only leads to the next.
    pub async fn send_watched<R>(
        &self,
        request: R,
        attempt_timeout: Duration,
        watch: &RetryWatch,
    ) -> Result<R::IncomingResponse, NetError>
    where
        R: OutgoingRequest,
        R::Authentication: AuthInput,
        R::PathBuilder: PathInput,
        R::EndpointError: EndpointFailure,
    {
        let options = SendOptions::while_wanted().with_timeout(attempt_timeout);
        self.tasks
            .token()
            .run_until_cancelled(self.net.send_watched(request, options, watch))
            .await
            .unwrap_or(Err(NetError::NotSignedIn))
    }

    /// A server can ask for a wait of any length, which must not outlast the
    /// account: the session stays held for as long as this runs.
    async fn send_while_running<R>(
        &self,
        request: R,
        options: SendOptions,
    ) -> Result<R::IncomingResponse, NetError>
    where
        R: OutgoingRequest,
        R::Authentication: AuthInput,
        R::PathBuilder: PathInput,
        R::EndpointError: EndpointFailure,
    {
        let answer = self.answer(request, options).await;
        answer.unwrap_or(Err(NetError::NotSignedIn))
    }

    /// Sends a request for as long as the account runs, which is what every
    /// other way of sending one here comes down to. The outer error says that
    /// the account ended first; the inner one is for whoever has to look at
    /// the failure before reporting it.
    pub(crate) async fn answer<R>(
        &self,
        request: R,
        options: SendOptions,
    ) -> OpResult<Result<R::IncomingResponse, NetError>>
    where
        R: OutgoingRequest,
        R::Authentication: AuthInput,
        R::PathBuilder: PathInput,
        R::EndpointError: EndpointFailure,
    {
        let sent = self.net.send_with(request, options);
        let answer = self.tasks.token().run_until_cancelled(sent).await;
        answer.ok_or_else(OpError::not_logged_in)
    }

    /// Sends a request someone is waiting for and that must not happen twice,
    /// and reports its failure as `failure`.
    pub(crate) async fn ask<R>(&self, request: R, failure: &str) -> OpResult<R::IncomingResponse>
    where
        R: OutgoingRequest,
        R::Authentication: AuthInput,
        R::PathBuilder: PathInput,
        R::EndpointError: EndpointFailure,
    {
        let options = SendOptions::waiting_out_rate_limits();
        self.ask_with(request, options, failure).await
    }

    /// [`Self::ask`] for a request that `options` says more of, such as that
    /// it may safely happen twice.
    pub(crate) async fn ask_with<R>(
        &self,
        request: R,
        options: SendOptions,
        failure: &str,
    ) -> OpResult<R::IncomingResponse>
    where
        R: OutgoingRequest,
        R::Authentication: AuthInput,
        R::PathBuilder: PathInput,
        R::EndpointError: EndpointFailure,
    {
        self.answer(request, options).await?.context(failure)
    }

    /// Needs nothing of the network. [`ErrorCode::NeedsSignIn`] means that only
    /// a new login brings the account back, and marks it so.
    ///
    /// A start called off drops this, which must not leave the stores to
    /// close by themselves some time later: the account's files are only free
    /// once they are, and Windows deletes no file that is open. So the opening
    /// goes on under the account's lease, closes what nobody took, and once
    /// called off cuts a wait for the crypto lease short and opens no store
    /// after the one at hand.
    pub(crate) async fn open(account: &Arc<Account>, role: SessionRole) -> Result<Self, OpError> {
        let lease = account.lease().ok_or_else(account_ended)?;
        let opening = {
            let (account, lease) = (account.clone(), lease.clone());
            move |called_off: CancellationToken| async move {
                Self::open_unless_called_off(&account, &lease, role, &called_off).await
            }
        };
        let closing = |opened: Result<Self, OpError>| async move {
            if let Ok(session) = opened {
                session.close().await;
            }
        };
        let opened = lease.run_to_end(opening, closing).await;
        opened.unwrap_or_else(|| Err(shutting_down()))
    }

    async fn open_unless_called_off(
        account: &Arc<Account>,
        lease: &AccountLease,
        role: SessionRole,
        called_off: &CancellationToken,
    ) -> Result<Self, OpError> {
        let dir = account.dir().clone();
        if session_was_ended(&dir).await {
            return Err(OpError::new(
                ErrorCode::NeedsSignIn,
                "The server ended this session",
            ));
        }
        let sessions = SessionStore::at(dir.path());
        let stored = stored_session(&sessions).await;
        let stored = match stored {
            Ok(stored) => stored,
            Err(error) => return Err(needs_sign_in_if_so(account, error).await),
        };
        let meta = stored.session.meta().clone();
        let user_id = meta.user_id.clone();
        let access = CryptoStoreAccess::open_leased(
            lease,
            &dir.store(),
            meta.user_id.clone(),
            meta.device_id,
            role.holder(),
        )
        .await;
        let access = match access {
            Ok(access) => access,
            Err(error) => return Err(needs_sign_in_if_so(account, crypto_failure(error)).await),
        };
        let crypto = match called_off.run_until_cancelled(access.driver()).await {
            Some(Ok(crypto)) => crypto,
            Some(Err(error)) => {
                access.close().await;
                return Err(needs_sign_in_if_so(account, crypto_failure(error)).await);
            }
            None => {
                access.close().await;
                return Err(account_ended());
            }
        };
        let opened = match unless_called_off(CRYPTO_DRIVEN, &dir, called_off).await {
            Ok(()) => open_rest(account, lease, stored, sessions, &crypto, role, called_off).await,
            Err(error) => Err(error),
        };
        if opened.is_err() {
            crypto.close().await;
        }
        let (net, store, rooms) = opened?;
        crate::crypto::pause::at_of(SESSION_OPENED, || dir.path().display().to_string()).await;
        let gates = Arc::<RoomGates>::default();
        let machine_messages = Arc::new(MachineMessages::new(
            net.clone(),
            store.clone(),
            gates.clone(),
        ));
        let security = Security::new(
            crypto.clone(),
            net.clone(),
            store.clone(),
            account.tasks().clone(),
            machine_messages.clone(),
        );
        let rtc = Rtc::new(
            net.clone(),
            store.clone(),
            crypto.clone(),
            security.clone(),
            machine_messages,
        );
        let media = Media::open(
            account,
            net.clone(),
            store.clone(),
            &dir.native().join("media"),
        );
        media.recover_from_last_run().await;
        let sync = Arc::<SyncControl>::default();
        let send = Arc::new(SendQueue::new(
            store.clone(),
            rooms.clone(),
            user_id,
            Arc::new(media.clone()),
            gates,
        ));
        let search_inbox = Arc::<IndexInbox>::default();
        let call_log = Arc::<CallLog>::default();
        let timelines = Timelines::new(
            account,
            TimelineParts {
                own_user_id: meta.user_id,
                store: store.clone(),
                rooms: rooms.clone(),
                crypto: crypto.clone(),
                security: security.clone(),
                net: net.clone(),
                sync: sync.clone(),
                send: send.clone(),
                search_inbox: search_inbox.clone(),
                call_log: call_log.clone(),
            },
        );
        let search = Arc::new(Search::new(account, timelines.clone(), search_inbox));
        Ok(Self {
            tasks: account.tasks().clone(),
            net,
            crypto,
            security,
            store,
            rooms,
            sync,
            direct_chats: DirectChatLocks::default(),
            timelines,
            search,
            send,
            media,
            account: AccountOps::default(),
            power_level_writes: KeyedLocks::default(),
            link_previews: LinkPreviews::default(),
            knocks: WatchedKnocks::default(),
            spaces: SpaceLists::default(),
            reads: ReadReceipts::default(),
            room_versions: RoomVersions::default(),
            folders: FolderEdits::default(),
            rtc,
            calls: Calls::default(),
            call_log,
        })
    }

    /// The room of a command, which has to be one the account knows.
    pub async fn known_room(&self, room_id: &str) -> Result<OwnedRoomId, OpError> {
        let room_id = OwnedRoomId::try_from(room_id)
            .map_err(|error| OpError::invalid(format!("Invalid room id: {error}")))?;
        let membership = self.rooms.membership(room_id.clone()).await?;
        match membership {
            Some(_) => Ok(room_id),
            None => Err(OpError::not_found("Room not found")),
        }
    }

    /// Everything of the account is done by now. When this returns, nothing
    /// holds its databases any more and they can be opened again.
    pub(crate) async fn close(&self) {
        self.search.close().await;
        if let Err(error) = self.store.close().await {
            eprintln!("meteor: closing the store failed: {error}");
        }
        self.crypto.close().await;
    }
}

fn account_ended() -> OpError {
    OpError::new(ErrorCode::SessionEnded, "The account has ended")
}

async fn open_rest(
    account: &Arc<Account>,
    lease: &AccountLease,
    stored: StoredSession,
    sessions: SessionStore,
    crypto: &CryptoDriver,
    role: SessionRole,
    called_off: &CancellationToken,
) -> Result<(Net, Arc<Store>, Arc<RoomsModel>), OpError> {
    let user_id = stored.session.meta().user_id.clone();
    let rules = Arc::new(RoomRules::new(
        account.settings().hide_unknown_events(),
        draft_wording,
    ));
    let store = Arc::new(open_state_store(lease, &account.dir().native(), role).await?);
    let on_store = async {
        unless_called_off(STATE_STORE_OPENED, account.dir(), called_off).await?;
        if crate::crypto::pause::fails_of(OPENING_THE_ROOMS, || {
            account.dir().path().display().to_string()
        }) {
            return Err(OpError::new(ErrorCode::Unknown, "Opening the rooms failed"));
        }
        let rooms = RoomsModel::open(store.clone(), user_id, rules).await?;
        let net = Net::restore(
            stored,
            sessions,
            Arc::new(crypto.refresh_lock()),
            account.session_tasks().clone(),
        )
        .context("Failed to restore the session")?;
        Ok((net, Arc::new(rooms)))
    };
    match on_store.await {
        Ok((net, rooms)) => Ok((net, store, rooms)),
        Err(error) => {
            if let Err(error) = store.close().await {
                eprintln!("meteor: closing the store failed: {error}");
            }
            Err(error)
        }
    }
}

/// Where an opening called off stops going on, as nobody waits for it any
/// more. A test calls it off at `point`.
async fn unless_called_off(
    point: &'static str,
    dir: &AccountDir,
    called_off: &CancellationToken,
) -> Result<(), OpError> {
    let reached = crate::crypto::pause::at_of(point, || dir.path().display().to_string());
    called_off.run_until_cancelled(reached).await;
    match called_off.is_cancelled() {
        true => Err(account_ended()),
        false => Ok(()),
    }
}

/// What the file says, off the runtime's threads.
async fn stored_session(sessions: &SessionStore) -> Result<StoredSession, Failure> {
    let sessions = sessions.clone();
    let parsed = tokio::task::spawn_blocking(move || sessions.parse())
        .await
        .map_err(|error| Failure::Passing(OpError::new(ErrorCode::Unknown, error.to_string())))?;
    match parsed {
        Ok(Ok(stored)) => Ok(stored),
        Ok(Err(error)) => Err(Failure::SessionLost(error.to_string())),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            Err(Failure::SessionLost("no stored session".to_owned()))
        }
        Err(error) => Err(Failure::Passing(OpError::new(
            ErrorCode::Unknown,
            error.to_string(),
        ))),
    }
}

/// Trying the stored session again would be another request the server
/// turns down, and for an OAuth session a refresh token it saw before.
async fn session_was_ended(dir: &AccountDir) -> bool {
    let dir = dir.clone();
    tokio::task::spawn_blocking(move || dir.card().session_ended)
        .await
        .unwrap_or(false)
}

/// How a restore failed, for the account's next start.
enum Failure {
    /// Only a new login brings the account back.
    SessionLost(String),
    /// May pass by itself.
    Passing(OpError),
}

async fn needs_sign_in_if_so(account: &Account, failure: Failure) -> OpError {
    match failure {
        Failure::Passing(error) => error,
        Failure::SessionLost(reason) => {
            let dir = account.dir().clone();
            let marked = tokio::task::spawn_blocking(move || dir.set_needs_sign_in(true)).await;
            if !matches!(marked, Ok(Ok(()))) {
                eprintln!("meteor: marking the account as signed out failed");
            }
            OpError::new(ErrorCode::NeedsSignIn, reason)
        }
    }
}

/// Unlike the state store, the crypto store can't come back from the server,
/// so a damaged one stays for the user to decide on, as does the account.
fn crypto_failure(error: CryptoError) -> Failure {
    match error {
        CryptoError::Store(CryptoStoreError::MismatchedAccount { .. }) => {
            Failure::SessionLost(error.to_string())
        }
        error if is_database_damage(&error) => Failure::SessionLost(error.to_string()),
        other => Failure::Passing(OpError::new(ErrorCode::Unknown, other.to_string())),
    }
}

pub(crate) const CRYPTO_DRIVEN: &str = "runtime.crypto.driven";
pub(crate) const STATE_STORE_OPENED: &str = "runtime.state_store.opened";
pub(crate) const OPENING_THE_ROOMS: &str = "runtime.rooms.open";
pub(crate) const SESSION_OPENED: &str = "runtime.session.opened";
pub(crate) const OPENING_THE_STATE_STORE: &str = "runtime.state_store.open";
pub(crate) const STATE_STORE_SETTLED: &str = "runtime.state_store.settled";

/// Under `lease`, taking turns with the upgrades of other stores. A start
/// called off doesn't stop this, see [`Session::open`].
async fn open_state_store(
    lease: &AccountLease,
    native_dir: &Path,
    role: SessionRole,
) -> Result<Store, OpError> {
    let native_dir = native_dir.to_owned();
    let open = async move {
        crate::crypto::pause::at_of(OPENING_THE_STATE_STORE, || native_dir.display().to_string())
            .await;
        let store = open_or_rebuild_state_store(&native_dir, role).await;
        crate::crypto::pause::at_of(STATE_STORE_SETTLED, || native_dir.display().to_string()).await;
        store
    };
    lease.run(open).await.map_err(|_| shutting_down())?
}

fn shutting_down() -> OpError {
    OpError::new(ErrorCode::SessionEnded, "The app is shutting down")
}

/// What a damaged state database held comes back with the next sync, except
/// for drafts and unsent messages, which go with it. So does a database of a
/// build from before the first release, which no build upgrades. Only the app
/// starts one over: a notification's button would give up what is in its inbox
/// on an empty store, which the app keeps for after its first sync.
pub(super) async fn open_or_rebuild_state_store(
    native_dir: &Path,
    role: SessionRole,
) -> Result<Store, OpError> {
    std::fs::create_dir_all(native_dir)
        .map_err(|error| OpError::new(ErrorCode::Unknown, error.to_string()))?;
    let path = native_dir.join(STATE_DATABASE);
    match Store::open(&path).await {
        Err(error) if error.needs_rebuild() && role == SessionRole::App => {
            eprintln!("meteor: starting the state store over: {error}");
            remove_database(&path)
                .map_err(|error| OpError::new(ErrorCode::Unknown, error.to_string()))?;
            Ok(Store::open(&path).await?)
        }
        opened => Ok(opened?),
    }
}

#[cfg(test)]
#[path = "store_damage_tests.rs"]
mod store_damage_tests;
