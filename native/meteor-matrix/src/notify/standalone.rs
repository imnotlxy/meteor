//! A push for an account that nothing runs in this process: the iOS and macOS
//! notification service extension, or Android with the app's process gone, all
//! next to a main app that may well run in another process.
//!
//! Looking up the event takes no lease, which the main app may be holding to
//! save a sync answer: one sync on a connection of its own brings the room into
//! a store that is thrown away afterwards. Being separate, that store works
//! the same whether or not the account's `meteor.sqlite3` is there yet, and
//! never creates it. Only a key that is missing takes the lease, which then
//! is what makes taking in to-device messages safe to do from here.
//!
//! The key of a message may come long after the message. Waiting for it takes
//! nothing that anyone else needs: a request held open at the server, with the
//! token of the crypto store so that it acknowledges nothing, is what says that
//! something came. Who takes it in is open: this process if the lease is free,
//! and if not, whoever has the lease, whose result is in the store to read.
//!
//! There is no [`crate::crypto::Security`] here, which takes a session of the
//! account, so that nothing is fetched from the backup either. Nor does this
//! process ask other devices for a key it lacks, which the reader's machine
//! would save without the lease. It leaves the event in the account's
//! [`wanted_keys`] instead, for the app to ask for the key once it runs.

use super::{
    CALLED_OFF, Resolving, STANDALONE_TURNS,
    avatar::attach_room_avatar,
    resolve::{Pushed, Trouble, Way, find_event, present_event, present_invite},
    wanted_keys,
};
use crate::accounts::layout::AccountDir;
use crate::crypto::{
    CryptoDriver, CryptoError, CryptoStoreAccess, Holder, KeysTrouble, LeaseLooks, WaitingKeys,
    pause, sync_failure, take_in_waiting_keys,
};
use crate::media::AvatarReach;
use crate::ops::{RingStatus, ring_status_in};
use crate::rooms::{
    RoomRules, RoomsModel,
    event_log::{effective_raw, is_undecrypted, walk_newest_first},
};
use crate::rtc::{RINGING_HORIZON, Silence, decrypt_sticky_with};
use crate::runtime::{Session, probe_backoff};
use crate::send::draft_wording;
use crate::timelines::decrypt_event;
use meteor_dto::{PushNotificationData, PushNotificationStatus};
use meteor_net::{AccountTasks, Net, NetError, SendOptions, StoredSession};
use meteor_store::{Store, StoredEvent, remove_database};
use meteor_sync::{Connection, Generation, Recovery, RequestInput, SyncFailure};
use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedUserId, RoomId, UInt, UserId,
    api::{
        client::{
            config::get_global_account_data, context::get_context, filter::LazyLoadOptions,
            push::get_pushrules_all, state::get_state_event_for_key::v3 as get_state,
            sync::sync_events::v5,
        },
        error::ErrorKind,
    },
    events::{
        AnySyncTimelineEvent, GlobalAccountDataEventType, StateEventType,
        room::member::RoomMemberEventContent,
    },
    serde::Raw,
};
use serde_json::json;
use std::{
    collections::{BTreeMap, BTreeSet, HashMap},
    fs::File,
    ops::ControlFlow,
    path::{Path, PathBuf},
    sync::{Arc, LazyLock, Mutex, PoisonError},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

const ROOM_VIEW_DATABASE: &str = "push-room-view.sqlite3";
const PROBE_TIMEOUT: Duration = Duration::from_secs(10);

/// Everything this process needs to reach the server and the keys.
struct Standalone {
    net: Net,
    /// What `net` runs beside its requests, like the refresh of its tokens.
    tasks: AccountTasks,
    access: CryptoStoreAccess,
}

/// When the tasks of the last [`Standalone`] opened end, for tests to act on.
#[cfg(test)]
#[derive(Default)]
pub(super) struct OpenedTasks(Mutex<Option<CancellationToken>>);

#[cfg(test)]
impl OpenedTasks {
    fn note(&self, tasks: &AccountTasks) {
        *self.0.lock().unwrap_or_else(PoisonError::into_inner) = Some(tasks.token().clone());
    }

    pub(super) fn last(&self) -> Option<CancellationToken> {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }
}

/// The crypto store of `dir` for a process that doesn't hold the account's
/// `.lock`.
pub(crate) async fn crypto_store_of(
    dir: &AccountDir,
    stored: &StoredSession,
    holder: Holder,
) -> Result<CryptoStoreAccess, String> {
    let user = stored.session.meta().clone();
    CryptoStoreAccess::open(&dir.store(), user.user_id, user.device_id, holder)
        .await
        .map_err(|error| error.to_string())
}

/// What it takes to open an account's network side from its files.
pub(super) struct AccountFiles<'a> {
    pub(super) dir: &'a AccountDir,
    pub(super) stored: StoredSession,
}

/// What a look at the push came to, with the event if it still lacks its key.
struct Looked {
    data: PushNotificationData,
    lacking_key: Option<StoredEvent>,
}

/// What ended a wait.
enum Waited {
    KeyMayBeIn,
    SessionOver,
}

pub(super) async fn resolve(
    files: AccountFiles<'_>,
    hold: File,
    app_dir: &Path,
    hides_unknown_msgtypes: bool,
    pushed: &Pushed,
    resolving: &Resolving,
) -> Result<PushNotificationData, String> {
    let dir = files.dir;
    let user_id = files.stored.session.meta().user_id.clone();
    let standalone = Standalone::open(files, &resolving.cancel).await?;
    let view = Viewing {
        dir,
        user_id,
        app_dir,
        hides_unknown_msgtypes,
    };
    let resolved = until_done(&standalone, &view, hold, pushed, resolving).await;
    standalone.close(dir).await;
    resolved
}

impl Standalone {
    async fn open(files: AccountFiles<'_>, cancel: &CancellationToken) -> Result<Self, String> {
        let AccountFiles { dir, stored } = files;
        let turns = STANDALONE_TURNS.of(dir.path());
        pause::at("notify.turn").await;
        let turn = cancel
            .run_until_cancelled(turns.lock())
            .await
            .ok_or_else(|| CALLED_OFF.to_owned())?;
        let access = crypto_store_of(dir, &stored, Holder::Push).await?;
        let refresh_lock = Arc::new(access.refresh_lock());
        let tasks = AccountTasks::new();
        #[cfg(test)]
        crate::testing::scope::part::<OpenedTasks>().note(&tasks);
        let net = Net::restore(stored, dir.session_store(), refresh_lock, tasks.clone());
        drop(turn);
        match net {
            Ok(net) => Ok(Self { net, tasks, access }),
            Err(error) => {
                access.close().await;
                Err(error.to_string())
            }
        }
    }

    /// A refresh whose token went out is waited for: the process may end
    /// right after this, and servers that take a refresh token only once,
    /// such as continuwuity, would turn it down when the next one tries it.
    async fn close(self, dir: &AccountDir) {
        self.net.close_to_requests();
        self.tasks.end().await;
        let turns = STANDALONE_TURNS.of(dir.path());
        let turn = turns.lock().await;
        self.access.close().await;
        drop(turn);
    }
}

/// Only an event that can be read ends this when it waits for the key. What
/// fails along the way may pass, so that only says to wait for the server.
async fn until_done(
    standalone: &Standalone,
    view: &Viewing<'_>,
    hold: File,
    pushed: &Pushed,
    resolving: &Resolving,
) -> Result<PushNotificationData, String> {
    let cancel = &resolving.cancel;
    let mut hold = Some(hold);
    let mut best = None;
    loop {
        let looked = look(standalone, view, pushed, cancel).await;
        drop(hold.take());
        let waited = match looked {
            Ok(Looked {
                data,
                lacking_key: None,
            }) => return Ok(data),
            Ok(Looked {
                data,
                lacking_key: Some(_),
            }) if !resolving.waits_for_key => return Ok(data),
            Ok(Looked {
                data,
                lacking_key: Some(event),
            }) => {
                best = Some(data);
                let waiting = wait_for_key(standalone, view.dir, &pushed.room_id, &event);
                cancel.run_until_cancelled(waiting).await
            }
            Err(Trouble::Net(error)) if resolving.waits_for_key && may_pass(&error) => {
                let waiting = until_reachable(&standalone.net);
                cancel.run_until_cancelled(waiting).await
            }
            Err(error) => return best.ok_or_else(|| error.to_string()),
        };
        match waited {
            Some(Waited::KeyMayBeIn) => {}
            Some(Waited::SessionOver) | None => {
                return best.ok_or_else(|| CALLED_OFF.to_owned());
            }
        }
    }
}

fn may_pass(error: &NetError) -> bool {
    !matches!(sync_failure(error), SyncFailure::InvalidSession)
        && error.api_kind() != Some(&ErrorKind::Forbidden)
}

async fn until_reachable(net: &Net) -> Waited {
    let mut attempt = 0;
    while net.probe(PROBE_TIMEOUT).await.is_err() {
        tokio::time::sleep(probe_backoff(attempt)).await;
        attempt += 1;
    }
    Waited::KeyMayBeIn
}

/// Waits for news of keys, and takes them in if that is free to do. Ends when
/// the event can be read, which [`look`] then sees for itself.
async fn wait_for_key(
    standalone: &Standalone,
    dir: &AccountDir,
    room_id: &RoomId,
    event: &StoredEvent,
) -> Waited {
    let Standalone { net, access, .. } = standalone;
    let reader = match access.reader().await {
        Ok(Some(reader)) => reader,
        Ok(None) => return Waited::SessionOver,
        Err(error) => {
            eprintln!("meteor: opening the crypto store for a push failed: {error}");
            return Waited::SessionOver;
        }
    };
    let mut news = Connection::key_news(Generation::default());
    let mut keys = WaitingKeys::default();
    let mut left_on_server = None;
    loop {
        // Before the look at the store: what that misses, the server still
        // has past this token.
        let token = match reader.store().next_batch_token().await {
            Ok(token) => token,
            Err(error) => {
                eprintln!("meteor: reading the crypto store for a push failed: {error}");
                return Waited::SessionOver;
            }
        };
        if decrypt_event(&reader, room_id, event).await.is_some() {
            return Waited::KeyMayBeIn;
        }
        match take_in_if_free(standalone, dir, &mut keys, room_id, event).await {
            Ok(true) => return Waited::KeyMayBeIn,
            Ok(false) => {}
            Err(trouble) => {
                eprintln!("meteor: taking in keys for a push failed: {trouble}");
                match after_trouble(net, &mut keys, trouble).await {
                    Some(TakingIn::Again) => continue,
                    Some(TakingIn::Over) => return Waited::SessionOver,
                    None => {}
                }
            }
        }
        if left_on_server.as_ref() == Some(&token) {
            match kept_from_store(access, &token).await {
                Ok(true) => continue,
                Ok(false) => {}
                Err(error) => {
                    eprintln!("meteor: reading the crypto store for a push failed: {error}");
                    return Waited::SessionOver;
                }
            }
        }
        left_on_server = match next_news(net, &mut news, token.clone()).await {
            News::Over(over) => return over,
            News::Messages => Some(token),
            News::Nothing => None,
        };
    }
}

/// The server has messages past `token`, which only the holder of the lease
/// can take in, and asking it again with the same token would only bring the
/// same answer at once. So if that holder is another process, this waits for
/// it to take them in or to let go of the lease, and says so. Neither is
/// signalled, so it looks at the store again like [`CryptoStoreAccess::driver`]
/// does, and asks no server meanwhile.
async fn kept_from_store(
    access: &CryptoStoreAccess,
    token: &Option<String>,
) -> Result<bool, CryptoError> {
    let mut waited = false;
    let mut looks = LeaseLooks::default();
    while access.lease_is_with_another().await? && access.to_device_token().await? == *token {
        waited = true;
        pause::at("notify.key_wait.kept_from_store").await;
        looks.wait().await;
    }
    Ok(waited)
}

/// Takes turns with the pushes of this process, which share the name of the
/// lease's holder.
async fn take_in_if_free(
    standalone: &Standalone,
    dir: &AccountDir,
    keys: &mut WaitingKeys,
    room_id: &RoomId,
    event: &StoredEvent,
) -> Result<bool, KeysTrouble> {
    let turns = STANDALONE_TURNS.of(dir.path());
    let _turn = turns.lock().await;
    let clear = take_in_keys(standalone, keys, room_id, event).await?;
    Ok(clear.is_some())
}

enum TakingIn {
    /// What was in the way of taking the keys in has passed.
    Again,
    /// Nothing in this process gets them in.
    Over,
}

/// The server still has the keys that were not taken in, and says so at once
/// to whoever asks it for news, so going on as if there were none would ask
/// it over and over. What failed decides what is worth waiting for instead:
///
/// - a request: what its connection says, as with any sync request;
/// - another process at the store meanwhile: nothing, as the wait finds out
///   by itself whether that one is still there (`None`);
/// - anything else is of this process or of the store, and no waiting
///   changes it.
async fn after_trouble(
    net: &Net,
    keys: &mut WaitingKeys,
    trouble: KeysTrouble,
) -> Option<TakingIn> {
    match trouble {
        KeysTrouble::Request(_, recovery) => {
            pause::at("notify.key_wait.request_failed").await;
            match recover(net, recovery).await {
                Recovered::Over => Some(TakingIn::Over),
                Recovered::Reachable => {
                    keys.on_reachable();
                    Some(TakingIn::Again)
                }
                Recovered::Waited => Some(TakingIn::Again),
            }
        }
        KeysTrouble::Other(CryptoError::Outrun) => None,
        KeysTrouble::Other(_) => Some(TakingIn::Over),
    }
}

enum Recovered {
    Waited,
    /// The server answered a probe, which its connection is to hear of.
    Reachable,
    Over,
}

/// Leaves the server alone for as long as a failed sync request asks for.
async fn recover(net: &Net, recovery: Recovery) -> Recovered {
    match recovery {
        Recovery::Retry(backoff) | Recovery::Rejected(backoff) => {
            let earliest = crate::crypto::earliest_of(backoff, std::time::SystemTime::now());
            leave_alone(earliest.max(backoff.delay)).await;
            Recovered::Waited
        }
        Recovery::ResetConnection => Recovered::Waited,
        Recovery::Offline => {
            until_reachable(net).await;
            Recovered::Reachable
        }
        Recovery::SessionInvalid => Recovered::Over,
    }
}

/// Returns once the server has been left alone for all of `wait`.
pub(super) async fn leave_alone(wait: Duration) {
    #[cfg(test)]
    if let Some(over) = stand_in::rest(wait) {
        let _ = over.await;
        return;
    }
    tokio::time::sleep(wait).await;
}

/// What the server asks for can take longer than a test may run, and a test
/// is to tell what happens during a wait from what happens after it. So a
/// test can have each wait handed to it instead, to end it when it likes.
#[cfg(test)]
pub(super) mod stand_in {
    use super::{Duration, Mutex, PoisonError};
    use crate::testing::scope;
    use tokio::sync::{mpsc, oneshot};

    #[derive(Default)]
    struct Rests(Mutex<Option<mpsc::UnboundedSender<Rest>>>);

    /// A wait that goes on until this ends or is dropped.
    pub(in super::super) struct Rest {
        pub(in super::super) wait: Duration,
        over: oneshot::Sender<()>,
    }

    impl Rest {
        pub(in super::super) fn end(self) {
            let _ = self.over.send(());
        }
    }

    pub(in super::super) fn rests() -> mpsc::UnboundedReceiver<Rest> {
        let (sender, rests) = mpsc::unbounded_channel();
        *scope::part::<Rests>()
            .0
            .lock()
            .unwrap_or_else(PoisonError::into_inner) = Some(sender);
        rests
    }

    pub(super) fn rest(wait: Duration) -> Option<oneshot::Receiver<()>> {
        let rests = scope::part::<Rests>();
        let rests = rests.0.lock().unwrap_or_else(PoisonError::into_inner);
        let (over, ended) = oneshot::channel();
        rests.as_ref()?.send(Rest { wait, over }).ok()?;
        Some(ended)
    }
}

enum News {
    /// The server has to-device messages past the token.
    Messages,
    Nothing,
    /// Listening is over.
    Over(Waited),
}

/// Returns when the server has something past `token` or has held the request
/// for as long as it does.
async fn next_news(net: &Net, news: &mut Connection, token: Option<String>) -> News {
    let outgoing = match news.next_request(RequestInput {
        to_device_since: token,
        quiet_for: Duration::ZERO,
    }) {
        Ok(outgoing) => outgoing,
        Err(_) => {
            *news = Connection::key_news(Generation::default());
            return News::Nothing;
        }
    };
    let options = SendOptions::default().with_timeout(outgoing.deadline);
    let failure = match net.send_with(outgoing.request, options).await {
        Ok(response) => {
            let Ok(batch) = news.on_response(outgoing.token, response) else {
                *news = Connection::key_news(Generation::default());
                return News::Nothing;
            };
            let has_messages = !batch.encryption.to_device_events.is_empty();
            // Some servers, Continuwuity among them, go by the position of a
            // request and not by its `since`, and take what the position was
            // given out with as acknowledged. So the connection only moves
            // past answers without messages, and the messages stay for
            // whoever takes them in.
            let settled = match has_messages {
                true => news.set_aside(batch.id()),
                false => news.commit(batch.id()),
            };
            if settled.is_err() {
                *news = Connection::key_news(Generation::default());
            }
            return match has_messages {
                true => News::Messages,
                false => News::Nothing,
            };
        }
        Err(error) => sync_failure(&error),
    };
    let Ok(recovery) = news.on_failure(outgoing.token, failure) else {
        *news = Connection::key_news(Generation::default());
        return News::Nothing;
    };
    if recovery == Recovery::ResetConnection {
        *news = Connection::key_news(Generation::default());
    }
    match recover(net, recovery).await {
        Recovered::Waited => News::Nothing,
        Recovered::Reachable => {
            news.on_reachable();
            News::Nothing
        }
        Recovered::Over => News::Over(Waited::SessionOver),
    }
}

/// What a store of one room needs to come up.
struct Viewing<'a> {
    dir: &'a AccountDir,
    user_id: OwnedUserId,
    app_dir: &'a Path,
    hides_unknown_msgtypes: bool,
}

/// One look at the push, in a store of its own that is gone again afterwards:
/// waiting for a key leaves nothing of it for the next push to run into.
async fn look(
    standalone: &Standalone,
    viewing: &Viewing<'_>,
    pushed: &Pushed,
    cancel: &CancellationToken,
) -> Result<Looked, Trouble> {
    let turns = STANDALONE_TURNS.of(viewing.dir.path());
    let Some(turn) = cancel.run_until_cancelled(turns.lock()).await else {
        return Err(Trouble::Other(CALLED_OFF.to_owned()));
    };
    let view = RoomView::open(
        viewing.dir,
        ROOM_VIEW_DATABASE,
        viewing.user_id.clone(),
        viewing.hides_unknown_msgtypes,
    )
    .await?;
    let work = look_up(standalone, viewing.dir, &view, pushed);
    let looked = cancel.run_until_cancelled(work).await;
    view.remove().await;
    drop(turn);
    let mut looked = looked.ok_or_else(|| Trouble::Other(CALLED_OFF.to_owned()))??;
    let net = &standalone.net;
    // On iOS this is the notification extension, which has no memory for a
    // whole picture.
    let reach = AvatarReach::beside_the_app();
    attach_room_avatar(net, viewing.app_dir, &mut looked.data, cancel, reach).await;
    Ok(looked)
}

/// What ends work for a push in a running session before it is done: the
/// platform calling it off, or the session ending.
#[derive(Clone, Copy)]
pub(super) struct CalledOff<'a> {
    pub(super) cancel: &'a CancellationToken,
    pub(super) ended: &'a CancellationToken,
}

impl CalledOff<'_> {
    pub(super) async fn come(self) {
        tokio::select! {
            () = self.cancel.cancelled() => {}
            () = self.ended.cancelled() => {}
        }
    }
}

/// One look at the room of `pushed` as the server has it now, for a running
/// session that has not synced the event yet: what such a session has
/// stored is older than the push, and tells nothing of a call that started
/// since. The store the room is read into is gone again afterwards.
async fn look_beside_session<T>(
    session: &Session,
    dir: &AccountDir,
    pushed: &Pushed,
    called_off: CalledOff<'_>,
    read: impl AsyncFnOnce(&RoomView) -> Result<T, String>,
) -> Result<T, Trouble> {
    let (net, rooms) = (&session.net, &session.rooms);
    let turns = STANDALONE_TURNS.of(dir.path());
    let turn = tokio::select! {
        turn = turns.lock() => turn,
        () = called_off.come() => return Err(Trouble::Other(CALLED_OFF.to_owned())),
    };
    let view = RoomView::open(
        dir,
        ROOM_VIEW_DATABASE,
        rooms.own_user_id().to_owned(),
        rooms.hides_unknown_msgtypes(),
    )
    .await?;
    let work = async {
        pause::at("notify.look_beside_session").await;
        view.bring_in_room(net, &pushed.room_id, &pushed.event_id)
            .await?;
        Ok(read(&view).await?)
    };
    let looked = tokio::select! {
        looked = work => Some(looked),
        () = called_off.come() => None,
    };
    view.remove().await;
    drop(turn);
    looked.unwrap_or_else(|| Err(Trouble::Other(CALLED_OFF.to_owned())))
}

/// What `event` shows as with its room as the server has it now. `event` is
/// decrypted if the session could.
pub(super) async fn present_from_server(
    session: &Session,
    dir: &AccountDir,
    pushed: &Pushed,
    event: &StoredEvent,
    called_off: CalledOff<'_>,
) -> Result<PushNotificationData, Trouble> {
    let present =
        async |view: &RoomView| present_event(&view.rooms, pushed, event, Way::Push).await;
    look_beside_session(session, dir, pushed, called_off, present).await
}

/// Where the ring of the notification `clear` stands with its room as the
/// server has it now.
pub(super) async fn ring_status_at_server(
    session: &Session,
    dir: &AccountDir,
    pushed: &Pushed,
    clear: Raw<AnySyncTimelineEvent>,
    called_off: CalledOff<'_>,
) -> Result<RingStatus, Trouble> {
    let Pushed { room_id, event_id } = pushed;
    let status = async |view: &RoomView| {
        ring_status_in(&view.store, room_id, &view.user_id, event_id, vec![clear])
            .await
            .map_err(|error| error.to_string())
    };
    look_beside_session(session, dir, pushed, called_off, status).await
}

async fn look_up(
    standalone: &Standalone,
    dir: &AccountDir,
    view: &RoomView,
    pushed: &Pushed,
) -> Result<Looked, Trouble> {
    let net = &standalone.net;
    view.bring_in_room(net, &pushed.room_id, &pushed.event_id)
        .await?;
    let mut lacking_key = None;
    let mut data = match present_invite(&view.rooms, pushed).await? {
        Some(invite) => invite,
        None => {
            let event = find_event(&view.store, net, &pushed.room_id, &pushed.event_id).await?;
            let Some(event) = event else {
                return Ok(Looked {
                    data: pushed.empty(PushNotificationStatus::NotFound),
                    lacking_key: None,
                });
            };
            let event = match is_undecrypted(&event) && !event.redacted {
                true => match decrypted(standalone, &pushed.room_id, &event).await {
                    Some(decrypted) => decrypted,
                    None => {
                        leave_key_to_the_app(dir, &pushed.room_id, &event);
                        lacking_key = Some(event.clone());
                        event
                    }
                },
                false => event,
            };
            let mut data = present_event(&view.rooms, pushed, &event, Way::Push).await?;
            fill_in_sender_name(net, &pushed.room_id, &mut data).await;
            data
        }
    };
    data.awaiting_key = lacking_key.is_some();
    Ok(Looked { data, lacking_key })
}

/// The app asks for the key when it next runs, as nothing here asks for it,
/// and nothing may bring the event before the app again. A key that comes
/// before that leaves the app nothing to do.
fn leave_key_to_the_app(dir: &AccountDir, room_id: &RoomId, event: &StoredEvent) {
    if let Err(error) = wanted_keys::save(dir, room_id, event.raw.clone().cast_unchecked()) {
        eprintln!("meteor: leaving the key a push lacks to the app failed: {error}");
    }
}

/// A sender outside what the sync brought, whose member event only the server
/// has. Its name is all that is missing then.
async fn fill_in_sender_name(net: &Net, room_id: &RoomId, data: &mut PushNotificationData) {
    if data.status != PushNotificationStatus::Event || data.sender_name.is_some() {
        return;
    }
    let Some(sender) = data.sender_id.as_deref() else {
        return;
    };
    let Ok(sender) = UserId::parse(sender) else {
        return;
    };
    let request = get_state::Request::new(
        room_id.to_owned(),
        StateEventType::RoomMember,
        sender.to_string(),
    );
    let Ok(response) = net.send(request).await else {
        return;
    };
    data.sender_name = response
        .into_content()
        .deserialize_as_unchecked::<RoomMemberEventContent>()
        .ok()
        .and_then(|member| member.displayname);
}

/// The key may be in the store already, or on the server with nobody at the
/// lease to take it in. Without an account in the store there is nothing to
/// decrypt with, and it is not for this process to make one.
async fn decrypted(
    standalone: &Standalone,
    room_id: &RoomId,
    event: &StoredEvent,
) -> Option<StoredEvent> {
    let reader = match standalone.access.reader().await {
        Ok(Some(reader)) => reader,
        Ok(None) => return None,
        Err(error) => {
            eprintln!("meteor: opening the crypto store for a push failed: {error}");
            return None;
        }
    };
    if let Some(clear) = decrypt_event(&reader, room_id, event).await {
        return Some(clear);
    }
    let mut keys = WaitingKeys::default();
    match take_in_keys(standalone, &mut keys, room_id, event).await {
        Ok(clear) => clear,
        Err(error) => {
            eprintln!("meteor: taking in keys for a push failed: {error}");
            None
        }
    }
}

/// `None` also if the lease is taken: whoever has it takes in the keys. And
/// if the server has nothing to take in, which leaves the lease alone.
async fn take_in_keys(
    standalone: &Standalone,
    keys: &mut WaitingKeys,
    room_id: &RoomId,
    event: &StoredEvent,
) -> Result<Option<StoredEvent>, KeysTrouble> {
    let Standalone { net, access, .. } = standalone;
    let Some(driver) = driver_for_waiting_keys(access, net, keys).await? else {
        return Ok(None);
    };
    keys.take_in(&driver, net).await?;
    let machine = driver.machine();
    let clear = decrypt_event(&machine, room_id, event).await;
    drop(machine);
    Ok(clear)
}

async fn driver_for_waiting_keys(
    access: &CryptoStoreAccess,
    net: &Net,
    keys: &mut WaitingKeys,
) -> Result<Option<CryptoDriver>, KeysTrouble> {
    if access.lease_is_with_another().await? {
        return Ok(None);
    }
    match keys.are_waiting(access, net).await? {
        true => Ok(access.free_driver().await?),
        false => Ok(None),
    }
}

/// A store of one room, for one push.
struct RoomView {
    path: PathBuf,
    store: Arc<Store>,
    rooms: RoomsModel,
    user_id: OwnedUserId,
}

impl RoomView {
    /// Replaces what a process that died left there. Pushes of the account
    /// take turns in this process, and two processes never handle them.
    async fn open(
        dir: &AccountDir,
        name: &str,
        user_id: OwnedUserId,
        hides_unknown_msgtypes: bool,
    ) -> Result<Self, String> {
        let path = dir.path().join(name);
        remove_database(&path).map_err(|error| error.to_string())?;
        let store = Store::open(&path)
            .await
            .map(Arc::new)
            .map_err(|error| error.to_string())?;
        let rules = RoomRules::new(hides_unknown_msgtypes, draft_wording);
        let rooms = RoomsModel::open(store.clone(), user_id.clone(), Arc::new(rules))
            .await
            .map_err(|error| error.to_string())?;
        Ok(Self {
            path,
            store,
            rooms,
            user_id,
        })
    }

    /// A server without the sync endpoint this asks, or that can't serve it
    /// right now, still has `/context`. What says the session or the room are
    /// out of reach goes for that as well.
    async fn bring_in_room(
        &self,
        net: &Net,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> Result<(), Trouble> {
        match self.sync_room(net, room_id).await {
            Err(Trouble::Net(error)) if may_pass(&error) => {
                eprintln!("meteor: syncing the room of a push failed: {error}");
                self.room_from_context(net, room_id, event_id).await
            }
            synced => synced,
        }
    }

    async fn sync_room(&self, net: &Net, room_id: &RoomId) -> Result<(), Trouble> {
        let mut connection = Connection::push_room(&self.user_id, room_id, Generation::default());
        let outgoing = connection
            .next_request(RequestInput {
                to_device_since: None,
                quiet_for: Duration::ZERO,
            })
            .map_err(|error| error.to_string())?;
        let options = SendOptions::default().with_timeout(outgoing.deadline);
        let response = net
            .send_with(outgoing.request, options)
            .await
            .map_err(Trouble::Net)?;
        let batch = connection
            .on_response(outgoing.token, response)
            .map_err(|error| error.to_string())?;
        self.rooms
            .apply(Arc::new(batch), MilliSecondsSinceUnixEpoch::now())
            .await
            .map_err(|error| error.to_string())?;
        Ok(())
    }

    /// The room as `/context` tells of it, taken in as if sync had brought it,
    /// so that the notification comes about the same way. An event the server
    /// doesn't have leaves the room out, which [`find_event`] then finds out.
    async fn room_from_context(
        &self,
        net: &Net,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> Result<(), Trouble> {
        let mut request = get_context::v3::Request::new(room_id.to_owned(), event_id.to_owned());
        request.limit = UInt::MIN;
        request.filter.lazy_load_options = LazyLoadOptions::Enabled {
            include_redundant_members: false,
        };
        let context = match net.send(request).await {
            Ok(context) => context,
            Err(error) if error.api_kind() == Some(&ErrorKind::NotFound) => return Ok(()),
            Err(error) => return Err(Trouble::Net(error)),
        };
        let mut room = v5::response::Room::new();
        room.timeline.extend(context.event.map(Raw::cast_unchecked));
        room.required_state
            .extend(context.state.into_iter().map(Raw::cast_unchecked));
        room.required_state
            .extend(self.own_member_event(net, room_id).await);
        let mut response = v5::Response::new("context".to_owned());
        response.rooms.insert(room_id.to_owned(), room);
        response.extensions.account_data.global = account_data(net, &self.user_id).await;
        let mut connection = Connection::push_room(&self.user_id, room_id, Generation::default());
        let outgoing = connection
            .next_request(RequestInput {
                to_device_since: None,
                quiet_for: Duration::ZERO,
            })
            .map_err(|error| error.to_string())?;
        let batch = connection
            .on_response(outgoing.token, response)
            .map_err(|error| error.to_string())?;
        self.rooms
            .apply(Arc::new(batch), MilliSecondsSinceUnixEpoch::now())
            .await
            .map_err(|error| error.to_string())?;
        Ok(())
    }

    /// Lazy loading leaves it out unless the user sent the event, and the room
    /// is not one of theirs to the store without it.
    async fn own_member_event(
        &self,
        net: &Net,
        room_id: &RoomId,
    ) -> Option<Raw<ruma::events::AnySyncStateEvent>> {
        let request = get_state::Request::new(
            room_id.to_owned(),
            StateEventType::RoomMember,
            self.user_id.to_string(),
        );
        let content = net.send(request).await.ok()?.into_content();
        let event = json!({
            "type": "m.room.member",
            "state_key": self.user_id,
            "sender": self.user_id,
            "event_id": "$own-membership",
            "origin_server_ts": 0,
            "content": content,
        });
        serde_json::from_value(event).ok()
    }

    async fn remove(&self) {
        if let Err(error) = self.store.close().await {
            eprintln!("meteor: closing a push's room view failed: {error}");
        }
        if let Err(error) = remove_database(&self.path) {
            eprintln!("meteor: removing a push's room view failed: {error}");
        }
    }
}

/// What the push room's sync gets along with the room: the rules, the
/// ignored users and which rooms are direct. Without one of them the
/// notification is built on the defaults, as at a server that has none.
async fn account_data(
    net: &Net,
    user_id: &UserId,
) -> Vec<Raw<ruma::events::AnyGlobalAccountDataEvent>> {
    let mut events = Vec::new();
    for kind in [
        GlobalAccountDataEventType::Direct,
        GlobalAccountDataEventType::IgnoredUserList,
    ] {
        let request = get_global_account_data::v3::Request::new(user_id.to_owned(), kind.clone());
        if let Ok(response) = net.send(request).await {
            let event = json!({ "type": kind.to_string(), "content": response.account_data });
            events.extend(serde_json::from_value(event).ok());
        }
    }
    if let Ok(response) = net.send(get_pushrules_all::v3::Request::new()).await {
        let event = json!({ "type": "m.push_rules", "content": { "global": response.global } });
        events.extend(serde_json::from_value(event).ok());
    }
    events
}

/// The instances of the ring watches running in this process, by account.
static RING_WATCHES: LazyLock<Mutex<HashMap<PathBuf, BTreeSet<u32>>>> =
    LazyLock::new(Mutex::default);

/// Which of the account's ring watches running at once this is: each has a
/// store and a connection of its own, so that every call that rings is
/// followed from the start. The lowest number free is taken, and given back
/// as this is dropped.
struct RingWatchInstance {
    account: PathBuf,
    number: u32,
}

impl RingWatchInstance {
    fn take(account: &Path) -> Self {
        let mut running = RING_WATCHES.lock().unwrap_or_else(PoisonError::into_inner);
        let taken = running.entry(account.to_owned()).or_default();
        let number = (0..u32::MAX)
            .find(|number| !taken.contains(number))
            .unwrap_or(u32::MAX);
        taken.insert(number);
        Self {
            account: account.to_owned(),
            number,
        }
    }

    fn database(&self) -> String {
        format!("ring-watch-{}.sqlite3", self.number)
    }
}

impl Drop for RingWatchInstance {
    fn drop(&mut self) {
        let mut running = RING_WATCHES.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(taken) = running.get_mut(&self.account) {
            taken.remove(&self.number);
            if taken.is_empty() {
                running.remove(&self.account);
            }
        }
    }
}

/// Follows the room of a call that rang until it stops ringing, on a
/// connection that holds each request until the room has news. What only
/// this process can read, it decrypts: the notification, the declines of the
/// user's other devices and the sticky memberships. `None` if it could not
/// tell, or `cancel` came first.
pub(super) async fn watch_ring(
    files: AccountFiles<'_>,
    hold: File,
    hides_unknown_msgtypes: bool,
    pushed: &Pushed,
    cancel: &CancellationToken,
) -> Option<Silence> {
    let dir = files.dir;
    let user_id = files.stored.session.meta().user_id.clone();
    let instance = RingWatchInstance::take(dir.path());
    pause::at("notify.ring_watch.started").await;
    let opened = Standalone::open(files, cancel).await;
    drop(hold);
    let standalone = match opened {
        Ok(standalone) => standalone,
        Err(error) => {
            eprintln!("meteor: opening the account to watch a call failed: {error}");
            return None;
        }
    };
    let watched =
        match RoomView::open(dir, &instance.database(), user_id, hides_unknown_msgtypes).await {
            Ok(view) => {
                let watching = RingWatch::new(&standalone, &view, dir, pushed, instance.number);
                let silence = cancel.run_until_cancelled(watching.run()).await.flatten();
                view.remove().await;
                silence
            }
            Err(error) => {
                eprintln!("meteor: opening the store to watch a call failed: {error}");
                None
            }
        };
    standalone.close(dir).await;
    watched
}

struct RingWatch<'a> {
    standalone: &'a Standalone,
    view: &'a RoomView,
    dir: &'a AccountDir,
    pushed: &'a Pushed,
    instance: u32,
    /// The clear text of the room's encrypted events, by event, and the
    /// notification however it came.
    clear: BTreeMap<OwnedEventId, Raw<AnySyncTimelineEvent>>,
}

impl<'a> RingWatch<'a> {
    fn new(
        standalone: &'a Standalone,
        view: &'a RoomView,
        dir: &'a AccountDir,
        pushed: &'a Pushed,
        instance: u32,
    ) -> Self {
        Self {
            standalone,
            view,
            dir,
            pushed,
            instance,
            clear: BTreeMap::new(),
        }
    }

    async fn run(mut self) -> Option<Silence> {
        let Pushed { room_id, event_id } = self.pushed;
        let net = &self.standalone.net;
        let notification = loop {
            match find_event(&self.view.store, net, room_id, event_id).await {
                Ok(found) => break found?,
                Err(Trouble::Net(error)) if may_pass(&error) => {
                    until_reachable(net).await;
                }
                Err(error) => {
                    eprintln!("meteor: looking up a ringing call failed: {error}");
                    return None;
                }
            }
        };
        self.take_clear(&notification).await;
        let mut connection = Connection::ring_watch(
            &self.view.user_id,
            room_id,
            self.instance,
            Generation::default(),
        );
        loop {
            let outgoing = match connection.next_request(RequestInput {
                to_device_since: None,
                quiet_for: Duration::ZERO,
            }) {
                Ok(outgoing) => outgoing,
                Err(_) => {
                    connection = Connection::ring_watch(
                        &self.view.user_id,
                        room_id,
                        self.instance,
                        Generation::default(),
                    );
                    continue;
                }
            };
            let options = SendOptions::default().with_timeout(outgoing.deadline);
            let sending = net.send_with(outgoing.request, options);
            tokio::pin!(sending);
            let answered = loop {
                let next_change = match self.status().await? {
                    RingStatus::Silenced(silence) => return Some(silence),
                    RingStatus::Ringing { next_change } => Some(next_change),
                    RingStatus::Unknown => None,
                };
                tokio::select! {
                    answered = &mut sending => break answered,
                    () = sleep_until(next_change) => {}
                }
            };
            match answered {
                Ok(response) => {
                    let taken = connection
                        .on_response(outgoing.token, response)
                        .ok()
                        .map(Arc::new);
                    let Some(batch) = taken else {
                        connection = Connection::ring_watch(
                            &self.view.user_id,
                            room_id,
                            self.instance,
                            Generation::default(),
                        );
                        continue;
                    };
                    let applied = self
                        .view
                        .rooms
                        .apply(batch.clone(), MilliSecondsSinceUnixEpoch::now())
                        .await;
                    if let Err(error) = applied {
                        eprintln!("meteor: taking in the room of a ringing call failed: {error}");
                        return None;
                    }
                    if connection.commit(batch.id()).is_err() {
                        connection = Connection::ring_watch(
                            &self.view.user_id,
                            room_id,
                            self.instance,
                            Generation::default(),
                        );
                    }
                    self.decrypt_news().await;
                }
                Err(error) => {
                    let failure = sync_failure(&error);
                    let Ok(recovery) = connection.on_failure(outgoing.token, failure) else {
                        connection = Connection::ring_watch(
                            &self.view.user_id,
                            room_id,
                            self.instance,
                            Generation::default(),
                        );
                        continue;
                    };
                    match recovery {
                        Recovery::Retry(backoff) | Recovery::Rejected(backoff) => {
                            let earliest =
                                crate::crypto::earliest_of(backoff, std::time::SystemTime::now());
                            tokio::time::sleep(earliest.max(backoff.delay)).await;
                        }
                        Recovery::ResetConnection => {
                            connection = Connection::ring_watch(
                                &self.view.user_id,
                                room_id,
                                self.instance,
                                Generation::default(),
                            );
                        }
                        Recovery::Offline => {
                            until_reachable(net).await;
                            connection.on_reachable();
                        }
                        Recovery::SessionInvalid => return None,
                    }
                }
            }
        }
    }

    async fn status(&self) -> Option<RingStatus> {
        let Pushed { room_id, event_id } = self.pushed;
        let arrived = self.clear.values().cloned().collect();
        let status = ring_status_in(
            &self.view.store,
            room_id,
            &self.view.user_id,
            event_id,
            arrived,
        )
        .await;
        match status {
            Ok(status) => Some(status),
            Err(error) => {
                eprintln!("meteor: reading whether a call still rings failed: {error}");
                None
            }
        }
    }

    /// Keeps the clear text of `event`, if it is encrypted and can be read.
    async fn take_clear(&mut self, event: &StoredEvent) {
        if event.redacted || self.clear.contains_key(&event.event_id) {
            return;
        }
        if !is_undecrypted(event) {
            self.clear
                .insert(event.event_id.clone(), effective_raw(event).clone());
            return;
        }
        if let Some(clear) = decrypted(self.standalone, &self.pushed.room_id, event).await {
            self.clear
                .insert(event.event_id.clone(), effective_raw(&clear).clone());
        }
    }

    /// Decrypts what the last answer brought: the room's newest encrypted
    /// events, which it tries each time until they decrypt, and its
    /// encrypted sticky events. Keys missing for them are taken in if the
    /// lease is free.
    async fn decrypt_news(&mut self) {
        let room_id = self.pushed.room_id.clone();
        let since = MilliSecondsSinceUnixEpoch(UInt::new_saturating(
            u64::from(MilliSecondsSinceUnixEpoch::now().0)
                .saturating_sub(u64::try_from(RINGING_HORIZON.as_millis()).unwrap_or(u64::MAX)),
        ));
        let tried: BTreeSet<OwnedEventId> = self.clear.keys().cloned().collect();
        let walked_room = room_id.clone();
        let waiting = self
            .view
            .store
            .read(move |tx| {
                let mut waiting = Vec::new();
                walk_newest_first(tx, &walked_room, |event| {
                    if event.ts < since {
                        return Ok(ControlFlow::Break(()));
                    }
                    if is_undecrypted(event) && !tried.contains(&event.event_id) {
                        waiting.push(event.clone());
                    }
                    Ok(ControlFlow::Continue(()))
                })?;
                Ok(waiting)
            })
            .await
            .unwrap_or_default();
        for event in waiting {
            self.take_clear(&event).await;
        }
        let reader = match self.standalone.access.reader().await {
            Ok(Some(reader)) => reader,
            _ => return,
        };
        match decrypt_sticky_with(&self.view.store, &reader).await {
            Ok(false) => {}
            Ok(true) => {
                let Standalone { net, access, .. } = &self.standalone;
                if let Ok(Some(driver)) =
                    driver_for_waiting_keys(access, net, &mut WaitingKeys::default()).await
                {
                    let turns = STANDALONE_TURNS.of(self.dir.path());
                    let _turn = turns.lock().await;
                    if let Err(error) = take_in_waiting_keys(&driver, &self.standalone.net).await {
                        eprintln!("meteor: taking in keys for a ringing call failed: {error}");
                    }
                    drop(driver);
                    if let Err(error) = decrypt_sticky_with(&self.view.store, &reader).await {
                        eprintln!("meteor: decrypting the call's sticky events failed: {error}");
                    }
                }
            }
            Err(error) => {
                eprintln!("meteor: decrypting the call's sticky events failed: {error}");
            }
        }
    }
}

/// Sleeps until `at`, or for good with nothing to wake for.
pub(super) async fn sleep_until(at: Option<MilliSecondsSinceUnixEpoch>) {
    let Some(at) = at else {
        return std::future::pending().await;
    };
    #[cfg(test)]
    if crate::ops::test_clock::waited_until(at).await {
        return;
    }
    let now = u64::from(MilliSecondsSinceUnixEpoch::now().0);
    let wait = u64::from(at.0).saturating_sub(now);
    tokio::time::sleep(Duration::from_millis(wait)).await;
}

#[cfg(test)]
mod ring_watch_instance_tests {
    use super::RingWatchInstance;
    use std::path::Path;

    #[test]
    fn watches_at_once_each_have_their_own_store_and_free_ones_are_taken_again() {
        let account = Path::new("/accounts/one");
        let first = RingWatchInstance::take(account);
        let second = RingWatchInstance::take(account);
        let elsewhere = RingWatchInstance::take(Path::new("/accounts/two"));
        assert_eq!((first.number, second.number, elsewhere.number), (0, 1, 0));
        assert_ne!(first.database(), second.database());
        drop(first);
        assert_eq!(RingWatchInstance::take(account).number, 0);
    }
}
