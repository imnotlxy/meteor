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
//! An account the app has not imported yet is no different, but for one step:
//! opening its crypto store upgrades that in place, which two processes must
//! not do at once. So it opens under [`import::take_migration_turn`], for as
//! long as the upgrade takes, or waits for the app that is importing to let go
//! of it. Nothing else of the import happens here.
//!
//! The key of a message may come long after the message. Waiting for it takes
//! nothing that anyone else needs: a request held open at the server, with the
//! token of the crypto store so that it acknowledges nothing, is what says that
//! something came. Who takes it in is open: this process if the lease is free,
//! and if not, whoever has the lease, whose result is in the store to read.
//!
//! There is no [`crate::crypto::Security`] here, which takes a session of the
//! account, so that nothing is fetched from the backup either: the main app
//! does that once it runs.

use super::{
    CALLED_OFF, Resolving, STANDALONE_TURNS,
    avatar::attach_room_avatar,
    resolve::{Pushed, Trouble, find_event, present_event, present_invite},
};
use crate::accounts::layout::AccountDir;
use crate::crypto::{
    CryptoError, CryptoStoreAccess, Holder, pause, sync_failure, take_in_waiting_keys,
};
use crate::import;
use crate::rooms::{RoomRules, RoomsModel, event_log::is_undecrypted};
use crate::runtime::probe_backoff;
use crate::send::draft_wording;
use crate::timelines::decrypt_event;
use meteor_dto::{PushNotificationData, PushNotificationStatus};
use meteor_net::{AccountTasks, Net, NetError, ProcessRole, SendOptions, StoredSession};
use meteor_store::{Store, StoredEvent, remove_database};
use meteor_sync::{Connection, Generation, Recovery, RequestInput, SyncFailure};
use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedUserId, RoomId, UInt, UserId,
    api::{
        client::{
            config::get_global_account_data, context::get_context, filter::LazyLoadOptions,
            push::get_pushrules_all, state::get_state_event_for_key::v3 as get_state,
            sync::sync_events::v5,
        },
        error::ErrorKind,
    },
    events::{GlobalAccountDataEventType, StateEventType, room::member::RoomMemberEventContent},
    serde::Raw,
};
use serde_json::json;
use std::{
    fs::File,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};
use tokio_util::sync::CancellationToken;

const ROOM_VIEW_DATABASE: &str = "push-room-view.sqlite3";
const PROBE_TIMEOUT: Duration = Duration::from_secs(10);

/// Everything this process needs to reach the server and the keys.
struct Standalone {
    net: Net,
    access: CryptoStoreAccess,
}

/// The crypto store of `dir` for a process that doesn't hold the account's
/// `.lock`. Upgrading can't be cut short, so only the wait for the turn ends
/// with `cancel`.
async fn crypto_store_of(
    dir: &AccountDir,
    stored: &StoredSession,
    holder: Holder,
    cancel: &CancellationToken,
) -> Result<CryptoStoreAccess, String> {
    let user = stored.session.meta().clone();
    let turn = cancel
        .run_until_cancelled(import::take_migration_turn(dir))
        .await
        .ok_or_else(|| CALLED_OFF.to_owned())?
        .map_err(|error| error.to_string())?;
    if turn.is_some() {
        import::keep_what_upgrading_drops(dir, &user.user_id)
            .await
            .map_err(|error| error.to_string())?;
    }
    let access = CryptoStoreAccess::open(&dir.store(), user.user_id, user.device_id, holder).await;
    drop(turn);
    access.map_err(|error| error.to_string())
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
    let AccountFiles { dir, stored } = files;
    let user_id = stored.session.meta().user_id.clone();
    let turns = STANDALONE_TURNS.of(dir.path());
    pause::at("notify.turn").await;
    let turn = resolving
        .cancel
        .run_until_cancelled(turns.lock())
        .await
        .ok_or_else(|| CALLED_OFF.to_owned())?;
    let access = crypto_store_of(dir, &stored, Holder::Push, &resolving.cancel).await?;
    let refresh_lock = Arc::new(access.refresh_lock());
    let net = Net::restore(
        stored,
        dir.session_store(),
        ProcessRole::Background,
        refresh_lock,
        AccountTasks::new(),
    );
    drop(turn);
    let net = match net {
        Ok(net) => net,
        Err(error) => {
            access.close().await;
            return Err(error.to_string());
        }
    };
    let standalone = Standalone { net, access };
    let view = Viewing {
        dir,
        user_id,
        app_dir,
        hides_unknown_msgtypes,
    };
    let resolved = until_done(&standalone, &view, hold, pushed, resolving).await;
    let turn = turns.lock().await;
    standalone.access.close().await;
    drop(turn);
    resolved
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
    let Standalone { net, access } = standalone;
    let reader = match access.reader().await {
        Ok(Some(reader)) => reader,
        Ok(None) => return Waited::SessionOver,
        Err(error) => {
            eprintln!("meteor: opening the crypto store for a push failed: {error}");
            return Waited::SessionOver;
        }
    };
    let mut news = Connection::key_news(Generation::default());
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
        if take_in_if_free(access, dir, net, room_id, event).await {
            return Waited::KeyMayBeIn;
        }
        if let Some(over) = next_news(net, &mut news, token).await {
            return over;
        }
    }
}

/// Takes turns with the pushes of this process, which share the name of the
/// lease's holder.
async fn take_in_if_free(
    access: &CryptoStoreAccess,
    dir: &AccountDir,
    net: &Net,
    room_id: &RoomId,
    event: &StoredEvent,
) -> bool {
    let turns = STANDALONE_TURNS.of(dir.path());
    let _turn = turns.lock().await;
    match take_in_keys(access, net, room_id, event).await {
        Ok(clear) => clear.is_some(),
        Err(error) => {
            eprintln!("meteor: taking in keys for a push failed: {error}");
            false
        }
    }
}

/// Returns when the server has something past `token` or has held the request
/// for as long as it does. `Some` if listening is over.
async fn next_news(net: &Net, news: &mut Connection, token: Option<String>) -> Option<Waited> {
    let outgoing = match news.next_request(RequestInput {
        to_device_since: token,
        quiet_for: Duration::ZERO,
    }) {
        Ok(outgoing) => outgoing,
        Err(_) => {
            *news = Connection::key_news(Generation::default());
            return None;
        }
    };
    let options = SendOptions::default().with_timeout(outgoing.deadline);
    let failure = match net.send_with(outgoing.request, options).await {
        Ok(response) => {
            let committed = news
                .on_response(outgoing.token, response)
                .ok()
                .and_then(|batch| news.commit(batch.id()).ok());
            if committed.is_none() {
                *news = Connection::key_news(Generation::default());
            }
            return None;
        }
        Err(error) => sync_failure(&error),
    };
    let Ok(recovery) = news.on_failure(outgoing.token, failure) else {
        *news = Connection::key_news(Generation::default());
        return None;
    };
    match recovery {
        Recovery::Retry(backoff) | Recovery::Rejected(backoff) => {
            let earliest = crate::crypto::earliest_of(backoff, std::time::SystemTime::now());
            tokio::time::sleep(earliest.max(backoff.delay)).await;
            None
        }
        Recovery::ResetConnection => {
            *news = Connection::key_news(Generation::default());
            None
        }
        Recovery::Offline => {
            until_reachable(net).await;
            news.on_reachable();
            None
        }
        Recovery::SessionInvalid => Some(Waited::SessionOver),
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
        viewing.user_id.clone(),
        viewing.hides_unknown_msgtypes,
    )
    .await?;
    let work = look_up(standalone, &view, pushed);
    let looked = cancel.run_until_cancelled(work).await;
    view.remove().await;
    drop(turn);
    let mut looked = looked.ok_or_else(|| Trouble::Other(CALLED_OFF.to_owned()))??;
    let net = &standalone.net;
    attach_room_avatar(net, viewing.app_dir, &mut looked.data, cancel).await;
    Ok(looked)
}

async fn look_up(
    standalone: &Standalone,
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
                        lacking_key = Some(event.clone());
                        event
                    }
                },
                false => event,
            };
            let mut data = present_event(&view.rooms, pushed, &event).await?;
            fill_in_sender_name(net, &pushed.room_id, &mut data).await;
            data
        }
    };
    data.awaiting_key = lacking_key.is_some();
    Ok(Looked { data, lacking_key })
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
    let Standalone { net, access } = standalone;
    let reader = match access.reader().await {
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
    match take_in_keys(access, net, room_id, event).await {
        Ok(clear) => clear,
        Err(error) => {
            eprintln!("meteor: taking in keys for a push failed: {error}");
            None
        }
    }
}

/// `None` also if the lease is taken: whoever has it takes in the keys.
async fn take_in_keys(
    access: &CryptoStoreAccess,
    net: &Net,
    room_id: &RoomId,
    event: &StoredEvent,
) -> Result<Option<StoredEvent>, CryptoError> {
    let Some(driver) = access.free_driver().await? else {
        return Ok(None);
    };
    take_in_waiting_keys(&driver, net).await?;
    let machine = driver.machine();
    let clear = decrypt_event(&machine, room_id, event).await;
    drop(machine);
    Ok(clear)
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
        user_id: OwnedUserId,
        hides_unknown_msgtypes: bool,
    ) -> Result<Self, String> {
        let path = dir.path().join(ROOM_VIEW_DATABASE);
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
