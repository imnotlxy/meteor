//! Whom a direct chat is with, which is more than whom its row in the room
//! list shows: the row names somebody in any room marked as direct.

use super::{account::AccountView, row::active_members};
use meteor_dto::DirectPartnerData;
use meteor_store::{MemberRow, RoomRow as StoredRoom};
use ruma::events::room::member::MembershipState;

/// Whether somebody of this membership still gets what is written in a room.
pub(crate) fn is_present(membership: &MembershipState) -> bool {
    matches!(membership, MembershipState::Join | MembershipState::Invite)
}

/// The one other person of the chat. There is none when `m.direct` has the
/// room with several people or with the user themselves, and none once anybody
/// else is in it, whom the counts tell of before the members are loaded.
/// A partner who left stays the partner, as the chat was with nobody else.
/// Until the partner's own member event is loaded, the counts also tell
/// whether they are still in the chat.
pub(crate) fn partner(
    room: &StoredRoom,
    account: &AccountView,
    known_members: &[MemberRow],
) -> Option<DirectPartnerData> {
    let partner = account
        .only_direct_target(&room.room_id)
        .filter(|partner| **partner != account.user_id)?;
    let is_between_the_two =
        |member: &MemberRow| member.user_id == account.user_id || member.user_id == *partner;
    let has_others = active_members(room) > 2
        || known_members
            .iter()
            .any(|member| is_present(&member.membership) && !is_between_the_two(member));
    if has_others {
        return None;
    }
    let is_present = match known_members
        .iter()
        .find(|member| member.user_id == *partner)
    {
        Some(member) => is_present(&member.membership),
        None => !room.members_complete && active_members(room) == 2,
    };
    Some(DirectPartnerData {
        user_id: partner.to_string(),
        is_present,
    })
}
