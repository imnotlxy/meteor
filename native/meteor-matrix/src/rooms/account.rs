//! The account-wide inputs of a room's row: push rules, ignored users,
//! direct chats and media preview settings, read once per pass over the rooms.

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
    serde::Raw,
};
use serde::Deserialize;
use serde::de::DeserializeOwned;
use std::collections::{BTreeMap, BTreeSet};

#[derive(Deserialize)]
struct Envelope<C> {
    content: C,
}

fn content_of<T, C: DeserializeOwned>(raw: &Raw<T>) -> Option<C> {
    raw.deserialize_as_unchecked::<Envelope<C>>()
        .ok()
        .map(|envelope| envelope.content)
}

pub(crate) struct AccountView {
    pub(crate) user_id: OwnedUserId,
    /// The rules as the server has them, which changing them starts from.
    pub(crate) ruleset: Ruleset,
    /// The rules events are judged by here.
    pub(crate) evaluated: Ruleset,
    pub(crate) ignored: BTreeSet<OwnedUserId>,
    direct_targets: BTreeMap<OwnedRoomId, BTreeSet<OwnedUserId>>,
    /// Rooms `m.direct` also lists under something else than a user, such as
    /// the address of an email invite.
    shared_beyond_users: BTreeSet<OwnedRoomId>,
    /// MSC4278 settings of the account, before any room overrides them.
    pub(crate) media_previews: MediaPreviewConfig,
}

impl AccountView {
    pub(crate) fn read(tx: &ReadTx<'_>, user_id: &UserId) -> Result<Self, StoreError> {
        let ruleset = tx
            .account_data(&GlobalAccountDataEventType::PushRules)?
            .and_then(|raw| content_of::<_, PushRulesEventContent>(&raw))
            .map_or_else(
                || Ruleset::server_default(user_id),
                |content| content.global,
            );
        let ignored = tx
            .account_data(&GlobalAccountDataEventType::IgnoredUserList)?
            .and_then(|raw| content_of::<_, IgnoredUserListEventContent>(&raw))
            .map(|content| content.ignored_users.into_keys().collect())
            .unwrap_or_default();
        let mut direct_targets: BTreeMap<OwnedRoomId, BTreeSet<OwnedUserId>> = BTreeMap::new();
        let direct = tx
            .account_data(&GlobalAccountDataEventType::Direct)?
            .and_then(|raw| content_of::<_, DirectEventContent>(&raw));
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
        Ok(Self {
            user_id: user_id.to_owned(),
            evaluated: with_call_rules(ruleset.clone(), user_id),
            ruleset,
            ignored,
            direct_targets,
            shared_beyond_users,
            media_previews: media_previews::global(tx)?,
        })
    }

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
