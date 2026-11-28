//! The account's own profile on its card, which is all the switcher has of
//! an account that does not run: one that never comes to the front fetches
//! it nowhere else.
//!
//! A card without the profile, without a copy of its avatar, or marked stale
//! by a sign from sync that the profile changed gets one attempt at each
//! catch-up of sync and at once with such a sign. An attempt asks the server
//! once: a rate limit or a lost connection fails it, and so does sync losing
//! the server meanwhile, which ends what is still waiting for an answer.
//! What it leaves missing stays on the card for the next catch-up or start.
//!
//! Every fetch of the profile, this one's and [`super::account_info`]'s,
//! takes a ticket before it asks, and the card only takes an answer newer
//! than the one it holds, so a late answer never takes back a newer profile.

use super::support::{own_user, while_running};
use crate::accounts::{Account, layout::AccountDir};
use crate::media::small_avatar_once;
use crate::runtime::Session;
use meteor_dto::{HubError, SyncState};
use meteor_net::{NetError, SendOptions};
use ruma::{
    UserId,
    api::{client::profile::get_profile, error::ErrorKind},
    events::AnySyncTimelineEvent,
    profile::{ProfileFieldName, UserProfileUpdate},
    serde::Raw,
};
use serde_json::Value;
use std::sync::{Arc, Mutex, PoisonError};
use tokio::sync::watch;

/// What the switcher fetches the kept avatar copy at: it shows it 40 points
/// wide, which this covers up to three pixels a point.
const KEPT_AVATAR_SIZE: u32 = 128;

const MEMBER_EVENT: &str = "m.room.member";

/// Where an account that stopped syncing waits for the signs of a change to
/// be marked on the card.
pub(crate) const NOTICING: &str = "own_profile.noticing";

/// Where an account about to leave starts waiting for the keeping of the
/// profile to have had its chance.
pub(crate) const SETTLING: &str = "own_profile.settling";

/// Where an attempt starts looking out for sync losing the server.
pub(crate) const WATCHING_SYNC: &str = "own_profile.watching_sync";

/// The display name, the user ID where there is none, and the avatar URL.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Profile {
    pub(crate) display_name: String,
    pub(crate) avatar_url: Option<String>,
}

/// What sync says of the account's own profile. `None` for what it does not
/// say; a display name it says there is none of is the user ID, as in
/// [`Profile`].
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct ProfileSign {
    display_name: Option<String>,
    avatar_url: Option<Option<String>>,
}

impl ProfileSign {
    /// A join of `user_id` in a timeline: a profile change is one, in every
    /// room the user is in.
    pub(crate) fn from_member_event(
        event: &Raw<AnySyncTimelineEvent>,
        user_id: &UserId,
    ) -> Option<Self> {
        let field = |name: &str| event.get_field::<String>(name).ok().flatten();
        if field("type").as_deref() != Some(MEMBER_EVENT)
            || field("state_key").as_deref() != Some(user_id.as_str())
        {
            return None;
        }
        let content = event.get_field::<Value>("content").ok().flatten()?;
        if content.get("membership").and_then(Value::as_str) != Some("join") {
            return None;
        }
        let text = |name: &str| content.get(name).and_then(Value::as_str).map(str::to_owned);
        Some(Self {
            display_name: Some(text("displayname").unwrap_or_else(|| user_id.to_string())),
            avatar_url: Some(text("avatar_url")),
        })
    }

    /// What the profiles extension tells of `user_id`.
    pub(crate) fn from_update(update: &UserProfileUpdate, user_id: &UserId) -> Option<Self> {
        let UserProfileUpdate::Updated(changes) = update else {
            return None;
        };
        let said = |name: ProfileFieldName| -> Option<Option<String>> {
            if changes.removed.contains(&name) {
                return Some(None);
            }
            let value = changes.updated.get(&name)?;
            Some(value.as_str().map(str::to_owned))
        };
        let sign = Self {
            display_name: said(ProfileFieldName::DisplayName)
                .map(|name| name.unwrap_or_else(|| user_id.to_string())),
            avatar_url: said(ProfileFieldName::AvatarUrl),
        };
        (sign != Self::default()).then_some(sign)
    }

    fn differs_from(&self, profile: &Profile) -> bool {
        self.display_name
            .as_ref()
            .is_some_and(|name| *name != profile.display_name)
            || self
                .avatar_url
                .as_ref()
                .is_some_and(|url| *url != profile.avatar_url)
    }
}

/// The fetches of the profile, by the order they asked in.
#[derive(Default)]
struct Tickets {
    issued: u64,
    /// The ticket of the answer the card holds.
    committed: u64,
    /// The last ticket issued before sync last told of a change: an answer
    /// to it may be from before that change.
    invalidated_at: u64,
    /// What the card holds.
    known: Option<Profile>,
    /// The last sign a fetch was started for, which more rooms bring again.
    acted_on: Option<ProfileSign>,
}

/// How the keeping of the profile stands, for an account that may only
/// leave once it had its chance.
#[derive(Clone, Copy, Debug)]
struct Keeping {
    /// The card lacks some of the profile, or holds a stale one.
    pending: bool,
    attempting: bool,
    /// The catch-up of sync the last attempt was for.
    tried_for: u64,
    /// The signs of a change the card is marked stale for, as counted by
    /// [`OwnProfile::changes`].
    noticed: u64,
    /// `tried_for` and `noticed` of the last attempt that ended. The next
    /// one may already be under way when a waiter gets to look.
    ended_for: u64,
    ended_noticed: u64,
}

/// Before the keeper looked at the card, it may be lacking anything.
impl Default for Keeping {
    fn default() -> Self {
        Self {
            pending: true,
            attempting: false,
            tried_for: 0,
            noticed: 0,
            ended_for: 0,
            ended_noticed: 0,
        }
    }
}

/// Where the fetches of the account's own profile meet, one per session.
#[derive(Default)]
pub(crate) struct OwnProfile {
    tickets: Mutex<Tickets>,
    keeping: watch::Sender<Keeping>,
    changes: watch::Sender<u64>,
    /// How many attempts ended, however.
    #[cfg(test)]
    attempts: watch::Sender<u64>,
}

impl OwnProfile {
    fn tickets(&self) -> std::sync::MutexGuard<'_, Tickets> {
        self.tickets.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Takes in what sync says of the profile, with the commit that brought
    /// it: a sign that is neither what the card holds nor what a fetch was
    /// started for already starts one.
    pub(crate) fn note_signs(&self, signs: impl IntoIterator<Item = ProfileSign>) {
        let mut changed = false;
        {
            let mut tickets = self.tickets();
            for sign in signs {
                let known = tickets.known.as_ref();
                if known.is_some_and(|known| !sign.differs_from(known))
                    || tickets.acted_on.as_ref() == Some(&sign)
                {
                    continue;
                }
                tickets.acted_on = Some(sign);
                changed = true;
            }
        }
        if changed {
            self.changes.send_modify(|count| *count += 1);
        }
    }

    /// How many signs from sync started a fetch.
    #[cfg(test)]
    pub(crate) fn changes_noted(&self) -> u64 {
        *self.changes.borrow()
    }

    #[cfg(test)]
    pub(crate) fn attempts(&self) -> u64 {
        *self.attempts.borrow()
    }

    #[cfg(test)]
    pub(crate) async fn until_attempts(&self, attempts: u64) {
        let mut ended = self.attempts.subscribe();
        // The sender is `self`.
        let _ = ended.wait_for(|ended| *ended >= attempts).await;
    }

    pub(crate) fn subscribe_to_changes(&self) -> watch::Receiver<u64> {
        self.changes.subscribe()
    }

    /// Returns once the keeping of the profile had its chance at catch-up
    /// `caught_up` of sync and with every sign of a change, or has nothing
    /// left to fetch: then an account can leave without taking it from it.
    pub(crate) async fn settled_for(&self, caught_up: u64) {
        crate::crypto::pause::at(SETTLING).await;
        self.until_keeping(|keeping, changes| {
            let had_its_chance =
                keeping.ended_for >= caught_up.max(1) && keeping.ended_noticed >= changes;
            let nothing_left =
                !keeping.attempting && !keeping.pending && keeping.noticed >= changes;
            had_its_chance || nothing_left
        })
        .await;
    }

    /// Returns once an attempt for catch-up `caught_up` of sync or a later
    /// one is under way.
    #[cfg(test)]
    pub(crate) async fn until_attempting_for(&self, caught_up: u64) {
        self.until_keeping(|keeping, _| keeping.attempting && keeping.tried_for >= caught_up)
            .await;
    }

    /// Returns once the card is marked stale for every sign of a change
    /// sync brought, so that an account that stopped syncing can end without
    /// losing one, as sync does not bring it again.
    pub(crate) async fn until_noticed(&self) {
        crate::crypto::pause::at(NOTICING).await;
        self.until_keeping(|keeping, changes| keeping.noticed >= changes)
            .await;
    }

    async fn until_keeping(&self, done: impl Fn(&Keeping, u64) -> bool) {
        let mut keeping = self.keeping.subscribe();
        // The sender is `self`.
        let _ = keeping
            .wait_for(|keeping| done(keeping, *self.changes.borrow()))
            .await;
    }

    fn issue(&self) -> u64 {
        let mut tickets = self.tickets();
        tickets.issued += 1;
        tickets.issued
    }

    /// Puts `profile`, the answer to `ticket`, on the card, unless the card
    /// holds a newer answer.
    async fn commit(self: &Arc<Self>, account: &Account, ticket: u64, profile: Profile) {
        let this = self.clone();
        account
            .record_card(move |card| {
                let mut tickets = this.tickets();
                if ticket <= tickets.committed {
                    return;
                }
                tickets.committed = ticket;
                if ticket > tickets.invalidated_at {
                    card.profile_stale = false;
                }
                card.display_name = Some(profile.display_name.clone());
                card.avatar_url.clone_from(&profile.avatar_url);
                tickets.known = Some(profile);
            })
            .await;
    }

    /// No answer to a fetch that asked before this is new enough to clear
    /// the mark it leaves on the card.
    async fn invalidate(self: &Arc<Self>, account: &Account) {
        let this = self.clone();
        account
            .record_card(move |card| {
                let mut tickets = this.tickets();
                tickets.invalidated_at = tickets.issued;
                card.profile_stale = true;
            })
            .await;
    }
}

/// The account's own profile, asked for with `options`. A server that knows
/// no profile of the user answers that it has none.
pub(super) async fn fetch_own_profile(
    account: &Account,
    session: &Session,
    user_id: &UserId,
    options: SendOptions,
) -> Result<Result<Profile, NetError>, HubError> {
    let request = get_profile::v3::Request::new(user_id.to_owned());
    // A server may keep profiles from those it does not know.
    let options = options.with_forced_auth();
    let answer = while_running(account, session.net.send_with(request, options)).await?;
    Ok(match answer {
        Ok(profile) => Ok(Profile {
            display_name: profile
                .data
                .get("displayname")
                .and_then(|name| name.as_str())
                .map_or_else(|| user_id.to_string(), str::to_owned),
            avatar_url: profile
                .data
                .get("avatar_url")
                .and_then(|url| url.as_str())
                .map(str::to_owned),
        }),
        Err(error) if error.api_kind() == Some(&ErrorKind::NotFound) => Ok(Profile {
            display_name: user_id.to_string(),
            avatar_url: None,
        }),
        Err(error) => Err(error),
    })
}

/// Asks with `options` and puts the answer on the card, unless the card holds
/// a newer one by then.
pub(super) async fn fetch_into_card(
    account: &Account,
    session: &Session,
    user_id: &UserId,
    options: SendOptions,
) -> Result<Result<(), NetError>, HubError> {
    let own = &session.account.own_profile;
    let ticket = own.issue();
    match fetch_own_profile(account, session, user_id, options).await? {
        Ok(profile) => {
            own.commit(account, ticket, profile).await;
            Ok(Ok(()))
        }
        Err(error) => Ok(Err(error)),
    }
}

/// What the account card lacks of the account's own profile.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Missing {
    Nothing,
    AvatarCopy,
    Profile,
}

async fn missing_from(account: &Account) -> Missing {
    let dir = account.dir().clone();
    let missing = account
        .tasks()
        .run_blocking(move || missing_from_card(&dir));
    missing.await.unwrap_or(Missing::Nothing)
}

fn missing_from_card(dir: &AccountDir) -> Missing {
    let card = dir.card();
    if card.display_name.is_none() || card.profile_stale {
        Missing::Profile
    } else if card.avatar_url.is_some()
        && (card.avatar_file.is_none() || dir.kept_avatar(&card).is_none())
    {
        Missing::AvatarCopy
    } else {
        Missing::Nothing
    }
}

/// Keeps the account's own profile on its card, see the module.
pub(crate) async fn keep_own_profile(
    account: Arc<Account>,
    session: Arc<Session>,
    mut caught_up: watch::Receiver<u64>,
    mut changes: watch::Receiver<u64>,
    sync: SyncWatch,
) {
    let SyncWatch {
        states: sync_states,
        mut losses,
    } = sync;
    let own = session.account.own_profile.clone();
    let Some(card) = account.card().await else {
        return;
    };
    own.tickets().known = card.display_name.map(|display_name| Profile {
        display_name,
        avatar_url: card.avatar_url,
    });
    let mut keeping = Keeping {
        noticed: *changes.borrow_and_update(),
        ..Keeping::default()
    };
    loop {
        keeping.pending = missing_from(&account).await != Missing::Nothing;
        keeping.attempting = false;
        own.keeping.send_replace(keeping);
        let mut changed = tokio::select! {
            moved_on = caught_up.changed(), if keeping.pending => {
                if moved_on.is_err() {
                    return;
                }
                false
            }
            moved_on = changes.changed() => {
                if moved_on.is_err() {
                    return;
                }
                true
            }
        };
        keeping.tried_for = *caught_up.borrow_and_update();
        // A newer sign of a change starts the attempt over.
        loop {
            if changed {
                let noticed = *changes.borrow_and_update();
                own.invalidate(&account).await;
                keeping.noticed = noticed;
            }
            keeping.pending = true;
            keeping.attempting = true;
            own.keeping.send_replace(keeping);
            losses.mark_unchanged();
            changed = tokio::select! {
                biased;
                moved_on = changes.changed() => moved_on.is_ok(),
                () = until_sync_lost(&sync_states, &mut losses) => false,
                () = complete_card(&account, &session) => false,
            };
            if !changed {
                break;
            }
        }
        keeping.ended_for = keeping.tried_for;
        keeping.ended_noticed = keeping.noticed;
        #[cfg(test)]
        own.attempts.send_modify(|attempts| *attempts += 1);
    }
}

/// What the keeping of the profile follows of sync.
pub(crate) struct SyncWatch {
    pub(crate) states: watch::Receiver<SyncState>,
    /// Moves on whenever sync loses the server, which it may well have got
    /// back by the time anyone looks at `states`.
    pub(crate) losses: watch::Receiver<u64>,
}

/// Returns if sync is without the server, or once it loses it after
/// `losses` was last marked seen. Never returns once the session is over:
/// its end ends the waiting.
async fn until_sync_lost(states: &watch::Receiver<SyncState>, losses: &mut watch::Receiver<u64>) {
    crate::crypto::pause::at(WATCHING_SYNC).await;
    if *states.borrow() == SyncState::Connecting {
        return;
    }
    if losses.changed().await.is_err() {
        std::future::pending::<()>().await;
    }
}

/// One attempt at what the card lacks.
async fn complete_card(account: &Account, session: &Session) {
    let Ok(user_id) = own_user(session) else {
        return;
    };
    if missing_from(account).await == Missing::Profile {
        match fetch_into_card(account, session, &user_id, SendOptions::default()).await {
            Ok(Ok(())) => {}
            Ok(Err(error)) => {
                eprintln!("meteor: fetching the own profile failed: {error}");
                return;
            }
            Err(_) => return,
        }
    }
    if missing_from(account).await == Missing::AvatarCopy {
        keep_avatar_copy(account, session).await;
    }
    account.tell_accounts_changed();
}

async fn keep_avatar_copy(account: &Account, session: &Session) {
    let Some(avatar_url) = account.card().await.and_then(|card| card.avatar_url) else {
        return;
    };
    let uri = ruma::OwnedMxcUri::from(avatar_url.clone());
    let image = small_avatar_once(&session.net, &uri, KEPT_AVATAR_SIZE);
    match while_running(account, image).await {
        Ok(Ok(bytes)) => account.record_avatar(avatar_url, bytes).await,
        Ok(Err(error)) => eprintln!("meteor: keeping the account avatar failed: {error}"),
        Err(_) => {}
    }
}

#[cfg(test)]
#[path = "own_profile_tests.rs"]
mod tests;
