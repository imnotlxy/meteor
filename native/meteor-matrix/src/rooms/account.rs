//! The account-wide inputs of a room's row: push rules, ignored users,
//! direct chats and media preview settings, read once per pass over the rooms
//! and parsed once per change of what is stored.

use super::call_rules::with_call_rules;
use super::media_previews::{self, MediaPreviewConfig};
use meteor_store::{ReadTx, StoreError};
use ruma::{
    OwnedRoomId, OwnedUserId, RoomId, UserId,
    events::{
        GlobalAccountDataEventType, direct::DirectEventContent,
        ignored_user_list::IgnoredUserListEventContent, push_rules::PushRulesEventContent,
    },
    push::Ruleset,
};
use serde::Deserialize;
use serde::de::DeserializeOwned;
use std::{
    collections::{BTreeMap, BTreeSet},
    ops::Deref,
    sync::{Arc, Mutex, PoisonError},
};

#[derive(Deserialize)]
struct Envelope<C> {
    content: C,
}

/// What the account's push rules, ignored users and direct chats parse to.
/// Rooms are judged by it many times a second, and it rarely changes.
pub(crate) struct AccountRules {
    /// The rules as the server has them, which changing them starts from.
    pub(crate) ruleset: Ruleset,
    /// [`Self::ruleset`] written out, for telling one set from another.
    pub(crate) ruleset_json: Arc<str>,
    /// The rules events are judged by here.
    pub(crate) evaluated: Ruleset,
    pub(crate) ignored: BTreeSet<OwnedUserId>,
    direct_targets: BTreeMap<OwnedRoomId, BTreeSet<OwnedUserId>>,
    /// Rooms `m.direct` also lists under something else than a user, such as
    /// the address of an email invite.
    shared_beyond_users: BTreeSet<OwnedRoomId>,
    sources: Sources,
}

/// The stored events an [`AccountRules`] was parsed from.
#[derive(PartialEq, Eq)]
struct Sources {
    push_rules: Option<Box<str>>,
    ignored: Option<Box<str>>,
    direct: Option<Box<str>>,
}

impl Sources {
    fn read(tx: &ReadTx<'_>) -> Result<Self, StoreError> {
        let stored = |event_type: GlobalAccountDataEventType| {
            let raw = tx.account_data(&event_type)?;
            Ok::<_, StoreError>(raw.map(|raw| raw.into_json().into()))
        };
        Ok(Self {
            push_rules: stored(GlobalAccountDataEventType::PushRules)?,
            ignored: stored(GlobalAccountDataEventType::IgnoredUserList)?,
            direct: stored(GlobalAccountDataEventType::Direct)?,
        })
    }
}

fn content_of_text<C: DeserializeOwned>(event: Option<&str>) -> Option<C> {
    serde_json::from_str::<Envelope<C>>(event?)
        .ok()
        .map(|envelope| envelope.content)
}

pub(crate) struct AccountView {
    pub(crate) user_id: OwnedUserId,
    rules: Arc<AccountRules>,
    /// MSC4278 settings of the account, before any room overrides them.
    pub(crate) media_previews: MediaPreviewConfig,
}

impl Deref for AccountView {
    type Target = AccountRules;

    fn deref(&self) -> &AccountRules {
        &self.rules
    }
}

/// The rules last parsed for each account that is open. An entry is only
/// ever taken for the stored events it was parsed from, so whoever writes
/// account data, in sync or out of it, in this transaction or another, needs
/// to tell nobody: a read that finds other events parses them.
static PARSED: Mutex<BTreeMap<OwnedUserId, Kept>> = Mutex::new(BTreeMap::new());

#[derive(Default)]
struct Kept {
    /// The [`ParsedRulesKept`] there are for the user.
    holders: usize,
    rules: Option<Arc<AccountRules>>,
}

fn parsed() -> std::sync::MutexGuard<'static, BTreeMap<OwnedUserId, Kept>> {
    PARSED.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Has what a user's rules parse to kept between reads, for as long as this
/// lives: an account that is gone leaves none of its rules, ignored users or
/// direct chats behind in memory. Reads for a user nobody holds this for
/// parse each time.
pub(crate) struct ParsedRulesKept(OwnedUserId);

impl ParsedRulesKept {
    pub(crate) fn of(user_id: &UserId) -> Self {
        parsed().entry(user_id.to_owned()).or_default().holders += 1;
        Self(user_id.to_owned())
    }
}

impl Drop for ParsedRulesKept {
    fn drop(&mut self) {
        let mut parsed = parsed();
        if let Some(kept) = parsed.get_mut(&self.0) {
            kept.holders -= 1;
            if kept.holders == 0 {
                parsed.remove(&self.0);
            }
        }
    }
}

#[cfg(test)]
pub(crate) fn rules_are_kept_for(user_id: &UserId) -> bool {
    parsed()
        .get(user_id)
        .is_some_and(|kept| kept.rules.is_some())
}

impl AccountRules {
    fn of(tx: &ReadTx<'_>, user_id: &UserId) -> Result<Arc<Self>, StoreError> {
        let sources = Sources::read(tx)?;
        let kept = parsed().get(user_id).and_then(|kept| kept.rules.clone());
        if let Some(kept) = kept.filter(|kept| kept.sources == sources) {
            return Ok(kept);
        }
        let rules = Arc::new(Self::parse(sources, user_id));
        if let Some(kept) = parsed().get_mut(user_id) {
            kept.rules = Some(rules.clone());
        }
        Ok(rules)
    }

    fn parse(sources: Sources, user_id: &UserId) -> Self {
        let ruleset = content_of_text::<PushRulesEventContent>(sources.push_rules.as_deref())
            .map_or_else(
                || Ruleset::server_default(user_id),
                |content| content.global,
            );
        let ignored = content_of_text::<IgnoredUserListEventContent>(sources.ignored.as_deref())
            .map(|content| content.ignored_users.into_keys().collect())
            .unwrap_or_default();
        let mut direct_targets: BTreeMap<OwnedRoomId, BTreeSet<OwnedUserId>> = BTreeMap::new();
        let direct = content_of_text::<DirectEventContent>(sources.direct.as_deref());
        let mut shared_beyond_users = BTreeSet::new();
        for (target, rooms) in direct.into_iter().flat_map(|content| content.0) {
            let Some(user) = target.into_user_id() else {
                shared_beyond_users.extend(rooms);
                continue;
            };
            for room in rooms {
                direct_targets.entry(room).or_default().insert(user.clone());
            }
        }
        Self {
            evaluated: with_call_rules(ruleset.clone(), user_id),
            ruleset_json: serde_json::to_string(&ruleset).unwrap_or_default().into(),
            ruleset,
            ignored,
            direct_targets,
            shared_beyond_users,
            sources,
        }
    }

    /// Whether the two judge every event alike and name every room's
    /// notification mode alike.
    pub(crate) fn judges_like(&self, other: &Self) -> bool {
        self.ruleset_json == other.ruleset_json && self.ignored == other.ignored
    }

    /// The rooms `m.direct` says something else of here than there.
    pub(crate) fn rooms_direct_differs_in(&self, other: &Self) -> BTreeSet<OwnedRoomId> {
        let mut rooms: BTreeSet<&OwnedRoomId> = self
            .shared_beyond_users
            .symmetric_difference(&other.shared_beyond_users)
            .collect();
        let named = self
            .direct_targets
            .keys()
            .chain(other.direct_targets.keys());
        rooms.extend(
            named.filter(|room| self.direct_targets.get(*room) != other.direct_targets.get(*room)),
        );
        rooms.into_iter().cloned().collect()
    }
}

impl AccountView {
    pub(crate) fn read(tx: &ReadTx<'_>, user_id: &UserId) -> Result<Self, StoreError> {
        Ok(Self {
            user_id: user_id.to_owned(),
            rules: AccountRules::of(tx, user_id)?,
            media_previews: media_previews::global(tx)?,
        })
    }
}

impl AccountRules {
    /// Whether `m.direct` has the room as a chat with `user_id` and nobody else.
    pub(crate) fn is_direct_with_only(&self, room_id: &RoomId, user_id: &UserId) -> bool {
        self.only_direct_target(room_id) == Some(user_id)
    }

    /// Whom `m.direct` has the room as a chat with, when that is one user and
    /// nobody else.
    pub(crate) fn only_direct_target(&self, room_id: &RoomId) -> Option<&UserId> {
        if self.shared_beyond_users.contains(room_id) {
            return None;
        }
        let mut targets = self.direct_targets(room_id)?.iter();
        let target = targets.next()?;
        targets.next().is_none().then_some(target.as_ref())
    }

    pub(crate) fn direct_targets(&self, room_id: &RoomId) -> Option<&BTreeSet<OwnedUserId>> {
        self.direct_targets.get(room_id)
    }
}
