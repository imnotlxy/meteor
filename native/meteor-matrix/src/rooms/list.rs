//! A room's row as the room list shows it.

use super::{
    account::AccountView,
    direct, media_previews, name, preview,
    push::{self, RoomPush},
    row::active_members,
    rules::RoomRules,
    settings::stored_encryption,
    state::{RoomStateView, power_levels_in},
    tags::{FAVOURITE_TAG, LOW_PRIORITY_TAG, USER_TAG_PREFIX, stored_tags},
    upgrades,
};
use meteor_dto::{
    AccountUnreadData, InviterData, MessagePreviewData, RoomMessageBriefData,
    RoomNotificationModeData, RoomSummaryData,
};
use meteor_store::{
    DraftKind, MemberRow, ReadTx, RoomEncryption, RoomRow as StoredRoom, StoreError,
};
use ruma::{
    OwnedUserId,
    events::{MessageLikeEventType, room::member::MembershipState},
};
use serde_json::Value;

struct RoomTags {
    is_pinned: bool,
    is_low_priority: bool,
    favourite_order: Option<f64>,
    folders: Vec<String>,
}

fn room_tags(tx: &ReadTx<'_>, room: &StoredRoom) -> Result<RoomTags, StoreError> {
    let tags = stored_tags(tx, &room.room_id)?;
    let mut folders: Vec<String> = tags
        .keys()
        .filter_map(|tag| tag.strip_prefix(USER_TAG_PREFIX))
        .map(str::to_owned)
        .collect();
    folders.sort();
    Ok(RoomTags {
        is_pinned: tags.contains_key(FAVOURITE_TAG),
        is_low_priority: tags.contains_key(LOW_PRIORITY_TAG),
        favourite_order: tags
            .get(FAVOURITE_TAG)
            .and_then(|tag| tag.get("order"))
            .and_then(Value::as_f64),
        folders,
    })
}

fn is_active(member: &MemberRow) -> bool {
    direct::is_present(&member.membership)
}

/// The partner named in `m.direct`, for when the member list has not been
/// loaded yet, as sliding sync leaves it until a room is opened.
fn sole_direct_target(room: &StoredRoom, account: &AccountView) -> Option<OwnedUserId> {
    let mut targets = account.direct_targets(&room.room_id)?.iter();
    let target = targets.next()?;
    targets.next().is_none().then(|| target.clone())
}

/// Rooms the user is neither in nor invited to have no row.
pub(crate) fn summary(
    tx: &ReadTx<'_>,
    room: &StoredRoom,
    rules: &RoomRules,
    account: &AccountView,
) -> Result<Option<RoomSummaryData>, StoreError> {
    let is_invited = match room.membership {
        MembershipState::Join => false,
        MembershipState::Invite => true,
        _ => return Ok(None),
    };
    let room_id = room.room_id.as_ref();
    let mut view = RoomStateView::read(tx, room_id, &room.membership)?;
    upgrades::drop_circular_links(tx, room_id, &mut view)?;

    let known_members = if room.is_direct {
        name::known_members(tx, room_id, &room.membership)?
    } else {
        Vec::new()
    };
    let direct_partner = direct::partner(room, account, &known_members);
    let direct_member = known_members
        .into_iter()
        .find(|member| is_active(member) && member.user_id != account.user_id);
    let hides_avatar =
        is_invited && media_previews::hides_invite_avatar(tx, room_id, account.media_previews)?;
    let avatar_url = direct_member
        .as_ref()
        .and_then(|member| member.avatar.as_ref())
        .or(room.avatar.as_ref())
        .filter(|_| !hides_avatar)
        .map(ToString::to_string);
    let direct_user_id = direct_member
        .map(|member| member.user_id)
        .or_else(|| {
            room.is_direct
                .then(|| sole_direct_target(room, account))
                .flatten()
        })
        .map(|user_id| user_id.to_string());

    let aliases = view
        .canonical_alias
        .iter()
        .flat_map(|content| content.alias.iter().chain(content.alt_aliases.iter()))
        .map(ToString::to_string)
        .collect();
    let hero_names = tx
        .room_heroes(room_id)?
        .into_iter()
        .map(|hero| {
            hero.name
                .unwrap_or_else(|| hero.user_id.localpart().to_owned())
        })
        .collect();
    let tags = room_tags(tx, room)?;

    let successor_membership = match upgrades::successor_of(&view) {
        Some(successor) => tx.room(&successor)?.map(|room| room.membership),
        None => None,
    };
    let links = upgrades::links(&view, &room.membership, successor_membership.as_ref());

    let push = RoomPush::of(tx, room, account)?;
    let draft_preview = if is_invited {
        None
    } else {
        tx.draft(room_id, None, DraftKind::Message)?
            .and_then(|draft| rules.draft_preview(&draft))
    };
    let inviter = if is_invited {
        preview::inviter_of(tx, room_id, &account.user_id)?.map(|(user_id, profile)| {
            let (display_name, avatar_url) = profile
                .map(|profile| (profile.displayname, profile.avatar_url))
                .unwrap_or_default();
            InviterData {
                display_name: display_name.unwrap_or_else(|| user_id.to_string()),
                avatar_url: avatar_url
                    .filter(|_| !hides_avatar)
                    .map(|url| url.to_string()),
                user_id: user_id.to_string(),
            }
        })
    } else {
        None
    };

    let can_send_messages = !is_invited
        && power_levels_in(tx, room_id, &view)?
            .user_can_send_message(&account.user_id, MessageLikeEventType::RoomMessage);
    let shows_media_previews =
        media_previews::shows_media_previews(tx, room_id, account.media_previews)?;
    let mut last_message = preview::brief(tx, room, rules, &push, account)?;
    if !shows_media_previews {
        last_message.iter_mut().for_each(hide_others_thumbnail);
    }

    let encryption = stored_encryption(tx, room)?;

    Ok(Some(RoomSummaryData {
        id: room_id.to_string(),
        name: room.name.clone().unwrap_or_else(|| room_id.to_string()),
        avatar_url,
        is_invited,
        is_encrypted: encryption == RoomEncryption::Encrypted,
        is_encryption_known: encryption != RoomEncryption::Unknown,
        is_pinned: tags.is_pinned,
        is_low_priority: tags.is_low_priority,
        favourite_order: tags.favourite_order,
        folders: tags.folders,
        is_direct: room.is_direct,
        is_space: room.is_space,
        active_members_count: u32::try_from(active_members(room)).unwrap_or(u32::MAX),
        joined_members_count: u32::try_from(room.joined_count).unwrap_or(u32::MAX),
        last_message,
        unread_count: u32::try_from(room.notification_count).unwrap_or(u32::MAX),
        unread_mentions_count: u32::try_from(room.highlight_count).unwrap_or(u32::MAX),
        is_marked_unread: !is_invited && room.marked_unread,
        direct_user_id,
        direct_partner,
        aliases,
        hero_names,
        draft_preview,
        notification_mode: push::notification_mode(
            &account.ruleset,
            room_id,
            room.is_encrypted(),
            active_members(room),
        ),
        inviter,
        successor: links.successor,
        predecessor: links.predecessor,
        is_outdated_version: links.is_outdated_version,
        shows_media_previews,
        can_send_messages,
    }))
}

/// A call rings for a while and then no longer does, with nothing stored
/// changing: such a row is only good at the time it was read.
pub(super) fn reads_differently_in_time(summary: &RoomSummaryData) -> bool {
    let rings = |brief: &RoomMessageBriefData| {
        brief.ringing.is_some() || brief.covered.as_ref().is_some_and(|c| c.ringing.is_some())
    };
    summary.last_message.as_ref().is_some_and(rings)
}

/// The room list would otherwise download what the timeline holds back.
fn hide_others_thumbnail(brief: &mut RoomMessageBriefData) {
    if let Some(covered) = &mut brief.covered {
        hide_others_thumbnail(covered);
    }
    if brief.is_own_message {
        return;
    }
    match &mut brief.preview {
        MessagePreviewData::Image { thumbnail, .. }
        | MessagePreviewData::Video { thumbnail, .. }
        | MessagePreviewData::Sticker { thumbnail, .. } => *thumbnail = None,
        _ => {}
    }
}

/// What a room adds to its account's total: what is unread and would notify.
/// A room's mark as unread is a note to self and counts for nothing, and a
/// room the user followed to its new version is not listed.
pub(super) fn unread_of(room: &RoomSummaryData) -> AccountUnreadData {
    counted(
        room.is_outdated_version,
        room.notification_mode,
        room.unread_count,
        room.unread_mentions_count,
    )
}

fn counted(
    is_outdated: bool,
    mode: RoomNotificationModeData,
    unread: u32,
    mentions: u32,
) -> AccountUnreadData {
    if is_outdated {
        return AccountUnreadData::default();
    }
    match mode {
        RoomNotificationModeData::Mute => AccountUnreadData::default(),
        RoomNotificationModeData::MentionsOnly => AccountUnreadData {
            unread_count: mentions,
            unread_mentions_count: mentions,
        },
        RoomNotificationModeData::AllMessages => AccountUnreadData {
            unread_count: unread.max(mentions),
            unread_mentions_count: mentions,
        },
    }
}

#[cfg(test)]
mod unread_tests {
    use super::{AccountUnreadData, RoomNotificationModeData as Mode, counted};

    fn unread(unread_count: u32, unread_mentions_count: u32) -> AccountUnreadData {
        AccountUnreadData {
            unread_count,
            unread_mentions_count,
        }
    }

    #[test]
    fn a_room_counts_as_far_as_it_would_notify() {
        assert_eq!(counted(false, Mode::Mute, 5, 2), unread(0, 0));
        assert_eq!(counted(false, Mode::MentionsOnly, 5, 2), unread(2, 2));
        assert_eq!(counted(false, Mode::AllMessages, 5, 2), unread(5, 2));
    }

    #[test]
    fn a_mention_counts_even_when_it_is_not_counted_as_unread() {
        assert_eq!(counted(false, Mode::AllMessages, 1, 3), unread(3, 3));
    }

    #[test]
    fn a_room_that_was_replaced_counts_for_nothing() {
        assert_eq!(counted(true, Mode::AllMessages, 5, 2), unread(0, 0));
    }
}
