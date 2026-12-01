//! Resolving pushes into notifications and running their actions.
//!
//! Both have two ways of working. The account's session does it when the
//! account runs in this process; its sync takes in the keys. Otherwise the
//! work happens beside whatever else may be running the account elsewhere,
//! see [`standalone`] and [`actions`]. What decides is the account of the
//! push: on a phone, only the account in front runs, and a push of another one
//! is resolved as in a process of its own.
//!
//! Neither way needs the account's `meteor.sqlite3` to exist. An upgrade's
//! import makes it when the app next starts, and nothing here creates it:
//! until then pushes resolve the same, and what buttons ask for waits in the
//! account's [`inbox`].
//!
//! Nothing here has a time limit of its own. How long there is to work is the
//! platform's to say, and it says so through `cancel`, or by ending the
//! process. Resolving a push comes in two steps for that: without the wait for
//! the key it ends as soon as there is something to show, for a platform that
//! gives no warning, and [`PushNotificationData::awaiting_key`] says whether a
//! second one with the wait has anything to add.

mod actions;
mod avatar;
mod gateway_push;
mod in_session;
mod inbox;
mod live;
mod preview;
mod resolve;
mod settings;
mod standalone;
#[cfg(test)]
mod tests;
mod told;
mod wanted_keys;
mod wording;

pub(crate) use avatar::{AVATAR_CACHE_DIR, cached_avatar};
pub(crate) use inbox::INBOX_DIR;
pub(crate) use standalone::crypto_store_of;
pub(crate) use told::{COUNTED_DIR, TOLD_DIR};
pub(crate) use wanted_keys::WANTED_KEYS_DIR;

pub use crate::rtc::Silence;
pub use actions::ActionOutcome;
pub use gateway_push::parse_gateway_push;
pub use inbox::keep_taking_in_actions;
#[cfg(test)]
pub(crate) use live::told_of;
pub(crate) use live::{Arrival, Arrivals};
pub use live::{keep_telling, standing};
pub use settings::NotificationSettings;
pub use told::{Mark, mark_told};
pub use wanted_keys::keep_asking_for_wanted_keys;
pub use wording::set_system_locales;

use crate::accounts::{
    Account, GlobalSettings,
    layout::{self, AccountDir},
};
use crate::ops::{KeyedLocks, RingStatus};
use crate::runtime::Session;
use actions::lost;
use inbox::ActionEntry;
use meteor_dto::{MessagePreviewData, PushNotificationData, PushNotificationStatus};
use resolve::Pushed;
use ruma::{EventId, RoomId};
use standalone::{AccountFiles, CalledOff};
use std::{
    fs::File,
    io,
    path::{Path, PathBuf},
    sync::{Arc, LazyLock},
};
use tokio_util::sync::CancellationToken;

const CALLED_OFF: &str = "The platform ended the work";

/// Work beside the app takes turns per account: two of it in this process
/// would share one lease holder's name, and so not keep each other out.
static STANDALONE_TURNS: LazyLock<KeyedLocks<PathBuf>> = LazyLock::new(KeyedLocks::default);

/// Which account's work this is, and the app's directory it is in.
pub struct NotificationScope {
    pub app_dir: PathBuf,
    /// What the push carried. One naming an account that is gone is dropped
    /// without showing anything, and one naming none is for the one account
    /// signed in.
    pub account_id: Option<String>,
}

/// How far to take a push.
#[derive(Clone, Debug, Default)]
pub struct Resolving {
    /// Goes on until the event is decrypted, the session ends or `cancel`
    /// comes, instead of ending with an event that shows as encrypted.
    pub waits_for_key: bool,
    /// The platform wants the work to end. What is there by then is the
    /// result, and all that was taken for the work is given back first.
    pub cancel: CancellationToken,
}

/// The account of `dir` if it runs in this process.
pub type RunningAccount<'a> = &'a (dyn Fn(&AccountDir) -> Option<Arc<Account>> + Send + Sync);

/// Which account a push is for, as far as this process may go with it.
enum Located {
    Account(AccountDir),
    /// The account's session ended, and only a new login brings it back:
    /// trying the stored one would only fail, and for an OAuth session hand
    /// the server a refresh token it saw before.
    WaitsForSignIn,
    Nowhere,
}

impl Located {
    fn into_dir(self) -> Option<AccountDir> {
        match self {
            Self::Account(dir) => Some(dir),
            Self::WaitsForSignIn | Self::Nowhere => None,
        }
    }
}

/// The directory of the scope's account, with the hold that keeps it there.
async fn locate(scope: &NotificationScope) -> io::Result<(File, Located)> {
    let app_dir = scope.app_dir.clone();
    let account_id = scope.account_id.clone();
    let located = tokio::task::spawn_blocking(move || {
        let hold = layout::hold_layout(&app_dir)?;
        let located = match layout::account_for_push(&app_dir, account_id.as_deref()) {
            Some(dir) if dir.waits_for_sign_in(&dir.card()) => Located::WaitsForSignIn,
            Some(dir) => Located::Account(dir),
            None => Located::Nowhere,
        };
        Ok((hold, located))
    });
    located
        .await
        .unwrap_or_else(|error| Err(io::Error::other(error)))
}

/// Settings of the device, for a process that has not been told them.
pub(crate) fn settings_of(app_dir: Option<&Path>) -> GlobalSettings {
    app_dir
        .map(NotificationSettings::load)
        .unwrap_or_default()
        .for_session()
}

/// What the device's settings leave of what the account's rules found, in
/// the words it shows with: the last step of every way an event is told of,
/// so that whoever shows it has nothing left to decide.
///
/// An event the settings hold back keeps all that was found of it but its
/// status: a call still rings where the system rings for calls, and one
/// whose key is yet to come may turn out to mention the user.
pub(crate) fn conclude(
    mut data: PushNotificationData,
    settings: &NotificationSettings,
) -> PushNotificationData {
    let is_event = data.status == PushNotificationStatus::Event;
    if !settings.notifications_enabled {
        return PushNotificationData::empty(
            PushNotificationStatus::FilteredOut,
            &data.room_id,
            &data.event_id,
        );
    }
    if is_event && settings.notify_mentions_only && !data.is_mention {
        data.status = PushNotificationStatus::FilteredOut;
    }
    data.is_unreadable = data.status != PushNotificationStatus::Event
        || data.awaiting_key
        || matches!(
            data.preview,
            Some(MessagePreviewData::Encrypted | MessagePreviewData::UnableToDecrypt)
        );
    match data.status {
        PushNotificationStatus::Event | PushNotificationStatus::Failed => {
            wording::Wording::of(settings.language.as_deref()).word(&mut data);
        }
        PushNotificationStatus::NotFound
        | PushNotificationStatus::FilteredOut
        | PushNotificationStatus::Redacted => {}
    }
    data
}

/// Resolves an `event_id_only` push into what to show. Never fails: the status
/// of what it returns says how it went.
pub async fn fetch(
    scope: NotificationScope,
    room_id: &str,
    event_id: &str,
    resolving: Resolving,
    running: RunningAccount<'_>,
) -> PushNotificationData {
    let settings = NotificationSettings::load(&scope.app_dir);
    if !settings.notifications_enabled {
        let nothing =
            PushNotificationData::empty(PushNotificationStatus::FilteredOut, room_id, event_id);
        return conclude(nothing, &settings);
    }
    let found = find(scope, room_id, event_id, resolving, running).await;
    conclude(found, &settings)
}

/// What the account's rules and the server say of the pushed event.
async fn find(
    scope: NotificationScope,
    room_id: &str,
    event_id: &str,
    resolving: Resolving,
    running: RunningAccount<'_>,
) -> PushNotificationData {
    let (Ok(parsed_room), Ok(parsed_event)) = (RoomId::parse(room_id), EventId::parse(event_id))
    else {
        return PushNotificationData::failed(room_id, event_id, "Invalid room or event id");
    };
    let pushed = Pushed {
        room_id: parsed_room,
        event_id: parsed_event,
    };
    let (hold, located) = match resolving.cancel.run_until_cancelled(locate(&scope)).await {
        Some(Ok(located)) => located,
        Some(Err(error)) => {
            return pushed.failed(format!("Failed to lock the data directory: {error}"));
        }
        None => return pushed.failed(CALLED_OFF),
    };
    let dir = match located {
        Located::Account(dir) => dir,
        Located::WaitsForSignIn => return pushed.empty(PushNotificationStatus::FilteredOut),
        Located::Nowhere => {
            return match scope.account_id {
                Some(_) => pushed.empty(PushNotificationStatus::FilteredOut),
                None => pushed.failed("No account to fetch the push with"),
            };
        }
    };
    let account = running(&dir);
    let resolved = match account
        .as_ref()
        .and_then(|account| Some((account, account.session()?)))
    {
        Some((account, session)) => {
            drop(hold);
            let ended = account.tasks().token();
            in_session::resolve(&session, ended, &dir, &scope.app_dir, &pushed, &resolving).await
        }
        None => {
            let resolved =
                resolve_standalone(&dir, hold, &scope.app_dir, &pushed, &resolving).await;
            if !resolving.waits_for_key {
                count_as_unread(&dir, &pushed, &resolved).await;
            }
            resolved
        }
    };
    resolved.unwrap_or_else(|error| pushed.failed(error))
}

/// Follows the call that `event_id` of `room_id` rang the account into,
/// after a push told of it, until it stops ringing: the same rules as the
/// ringing state, in a process of its own as in the running session. Says
/// why it stopped; `None` if that can't be told, or `cancel` came first.
pub async fn watch_ring(
    scope: NotificationScope,
    room_id: &str,
    event_id: &str,
    cancel: CancellationToken,
    running: RunningAccount<'_>,
) -> Option<Silence> {
    let (Ok(room_id), Ok(event_id)) = (RoomId::parse(room_id), EventId::parse(event_id)) else {
        return None;
    };
    let pushed = Pushed { room_id, event_id };
    let (hold, located) = cancel.run_until_cancelled(locate(&scope)).await?.ok()?;
    let dir = located.into_dir()?;
    if let Some(account) = running(&dir)
        && let Some(session) = account.session()
    {
        drop(hold);
        let called_off = CalledOff {
            cancel: &cancel,
            ended: account.tasks().token(),
        };
        return in_session::watch_ring(&session, &dir, &pushed, called_off).await;
    }
    let stored = dir.session_store().parse().ok()?.ok()?;
    let files = AccountFiles { dir: &dir, stored };
    let hides_unknown = NotificationSettings::load(&scope.app_dir).hide_unknown_events;
    standalone::watch_ring(files, hold, hides_unknown, &pushed, &cancel).await
}

/// Whether the call `event_id` of `room_id` rang with still rings as the
/// server tells, for a ring the session's sync has not told of when the
/// user answers it. A server that can't be asked leaves it ringing: the
/// join that follows then says what is wrong, where taking the caller for
/// gone would not.
pub(crate) async fn rings_at_server(
    account: &Account,
    session: &Session,
    room_id: &RoomId,
    event_id: &EventId,
) -> bool {
    let pushed = Pushed {
        room_id: room_id.to_owned(),
        event_id: event_id.to_owned(),
    };
    let ended = account.tasks().token();
    let called_off = CalledOff {
        cancel: ended,
        ended,
    };
    match in_session::ring_at_server(session, account.dir(), &pushed, called_off).await {
        Ok(status) => matches!(status, RingStatus::Ringing { .. }),
        Err(error) => {
            eprintln!("meteor: asking the server of an answered call failed: {error}");
            true
        }
    }
}

async fn resolve_standalone(
    dir: &AccountDir,
    hold: File,
    app_dir: &Path,
    pushed: &Pushed,
    resolving: &Resolving,
) -> Result<PushNotificationData, String> {
    let stored = dir
        .session_store()
        .parse()
        .map_err(|error| error.to_string())?
        .map_err(|error| error.to_string())?;
    let files = AccountFiles { dir, stored };
    let hides_unknown = NotificationSettings::load(app_dir).hide_unknown_events;
    standalone::resolve(files, hold, app_dir, hides_unknown, pushed, resolving).await
}

/// The account's card has to do until it runs again, which puts it right: on
/// a phone that is how the account switcher hears of what came in meanwhile.
/// An event pushed again counts once.
async fn count_as_unread(
    dir: &AccountDir,
    pushed: &Pushed,
    resolved: &Result<PushNotificationData, String>,
) {
    let Ok(data) = resolved else { return };
    if data.status != PushNotificationStatus::Event {
        return;
    }
    let (dir, is_mention, pushed) = (dir.clone(), data.is_mention, pushed.clone());
    let counted = tokio::task::spawn_blocking(move || {
        let _hold = dir.app_dir().map(layout::hold_layout).transpose()?;
        if !dir.has_session() {
            return Ok(());
        }
        // One that can't be marked counts, as before there were marks.
        match told::mark_counted(&dir, &pushed.room_id, &pushed.event_id) {
            Ok(Mark::Again) => return Ok(()),
            Ok(Mark::First) => {}
            Err(error) => eprintln!("meteor: marking a counted push failed: {error}"),
        }
        dir.update_card(|card| {
            card.unread.unread_count = card.unread.unread_count.saturating_add(1);
            if is_mention {
                card.unread.unread_mentions_count =
                    card.unread.unread_mentions_count.saturating_add(1);
            }
            Ok(())
        })
    })
    .await;
    if !matches!(counted, Ok(Ok(()))) {
        eprintln!("meteor: counting a push on the account's card failed");
    }
}

/// Runs a button of a message notification. `read_up_to` is the newest message
/// it showed, read once this ran. What the button asks for is safe in the
/// account's inbox before anything else happens.
pub async fn perform_action(
    scope: NotificationScope,
    room_id: &str,
    read_up_to: Option<&str>,
    reply: Option<String>,
    cancel: CancellationToken,
    running: RunningAccount<'_>,
) -> ActionOutcome {
    let given_up = lost(reply.as_deref());
    let Ok(room_id) = RoomId::parse(room_id) else {
        return given_up;
    };
    let read_up_to = read_up_to.and_then(|event_id| EventId::parse(event_id).ok());
    let entry = ActionEntry::new(room_id, reply, read_up_to);
    perform(scope, entry, given_up, cancel, running).await
}

/// Declines the call `event_id` of `room_id` rang with, from its
/// notification: like the other buttons, by way of the account's inbox.
pub async fn decline_call(
    scope: NotificationScope,
    room_id: &str,
    event_id: &str,
    cancel: CancellationToken,
    running: RunningAccount<'_>,
) -> ActionOutcome {
    let (Ok(room_id), Ok(event_id)) = (RoomId::parse(room_id), EventId::parse(event_id)) else {
        return ActionOutcome::Done;
    };
    let entry = ActionEntry::declining(room_id, event_id);
    perform(scope, entry, ActionOutcome::Done, cancel, running).await
}

async fn perform(
    scope: NotificationScope,
    entry: ActionEntry,
    given_up: ActionOutcome,
    cancel: CancellationToken,
    running: RunningAccount<'_>,
) -> ActionOutcome {
    let Ok((hold, Located::Account(dir))) = locate(&scope).await else {
        return given_up;
    };
    if let Err(error) = inbox::save(&dir, &entry) {
        eprintln!("meteor: saving a notification action failed: {error}");
        return given_up;
    }
    let account = running(&dir);
    if let Some(account) = account
        && let Some(session) = account.session()
    {
        drop(hold);
        return actions::in_session(&account, &session, entry, &cancel).await;
    }
    actions::standalone(dir, hold, entry, &cancel).await
}
