//! Finds rooms the user left from another session when sync never says so.
//!
//! Continuwuity's sliding sync drops a room the user left elsewhere from the
//! room list without sending the leave, even to a room subscription, so the
//! room stays joined here. An invite declined elsewhere or withdrawn by the
//! inviter disappears the same way and stays invited. Two server answers
//! still give it away: the room list's count falling below the joined and
//! invited rooms known here, and a send refused as forbidden. Either asks the
//! server which rooms are joined and which are invited, and marks the others
//! left, which a server that does send the leave does through sync. One check
//! also follows the first sync of each start, since a leave and a join made
//! while the app was closed leave the count unchanged.

use super::{RoomsModel, upgrades};
use crate::accounts::AccountTasks;
use meteor_store::StoreError;
use ruma::{OwnedRoomId, events::room::member::MembershipState};
use serde_json::{Value, json};
use std::{collections::BTreeSet, future::Future, sync::Arc};
use tokio::sync::Notify;

/// The account's one check for rooms left elsewhere. Asking while it runs
/// makes it run once more afterwards, however often it was asked, so the
/// server is never asked twice at once and answers cannot arrive out of order.
#[derive(Clone)]
pub struct LeftElsewhereChecks {
    wanted: Arc<Notify>,
}

impl LeftElsewhereChecks {
    pub fn spawn<F, Fut>(tasks: &AccountTasks, check: F) -> Self
    where
        F: Fn() -> Fut + Send + 'static,
        Fut: Future<Output = CheckOutcome> + Send,
    {
        let wanted = Arc::new(Notify::new());
        let checks = Self {
            wanted: wanted.clone(),
        };
        tasks.spawn(async move {
            loop {
                wanted.notified().await;
                if check().await == CheckOutcome::Inconclusive {
                    wanted.notify_one();
                }
            }
        });
        checks
    }

    pub fn request(&self) {
        self.wanted.notify_one();
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CheckOutcome {
    Done,
    /// A room the server no longer has joined changed while the server was
    /// asked, so its answer may already be out of date for that room.
    Inconclusive,
    Failed,
}

/// Remembers the server's latest room count and compares it with the rooms
/// held joined or invited whenever either changes. The first sync always
/// wants a check.
#[derive(Default)]
pub struct RoomCountWatch {
    listed: Option<u32>,
    compared: Option<(u32, usize)>,
    first_sync_seen: bool,
}

impl RoomCountWatch {
    /// Whether what a sync response left behind calls for a check.
    pub fn on_sync(&mut self, list_count: Option<u32>, known: usize) -> bool {
        let first_sync = !std::mem::replace(&mut self.first_sync_seen, true);
        self.listed = list_count.or(self.listed);
        self.shows_rooms_left(known) || first_sync
    }

    fn shows_rooms_left(&mut self, known: usize) -> bool {
        let Some(listed) = self.listed else {
            return false;
        };
        if self.compared == Some((listed, known)) {
            return false;
        }
        self.compared = Some((listed, known));
        usize::try_from(listed).is_ok_and(|listed| listed < known)
    }
}

/// Why the server's pending invites are not known.
#[derive(Debug)]
pub enum InvitesUnknown {
    /// The server has no sliding sync, or answered without the invite list.
    Unsupported,
    /// Asking again later may succeed.
    Failed,
}

/// The answer to [`invite_check_body`].
#[derive(Debug, Default)]
pub struct InvitePage {
    pub rooms: BTreeSet<OwnedRoomId>,
    /// The size of the whole list.
    pub count: usize,
}

/// The joined room listing failed; asking again later may succeed.
#[derive(Debug)]
pub struct JoinedRoomsUnknown;

/// What the checks ask the server.
pub trait ServerRooms: Send + Sync {
    /// `GET /joined_rooms`.
    fn joined_rooms(
        &self,
    ) -> impl Future<Output = Result<BTreeSet<OwnedRoomId>, JoinedRoomsUnknown>> + Send;

    /// A sliding sync `POST` of [`invite_check_body`], with `timeout=0`.
    fn invites(
        &self,
        wanted: usize,
    ) -> impl Future<Output = Result<InvitePage, InvitesUnknown>> + Send;
}

/// The list [`invite_check_body`] asks for, by which the answer names it.
pub const INVITE_CHECK_LIST: &str = "invites";

/// A sliding sync request for the first rooms of a list of invites only.
/// Continuwuity's sliding sync filters a list down to invites, as the spec
/// asks, even though it never tells the room list that an invite went away.
/// The request has a connection of its own, so the room list's stays as it
/// is, and it asks for no room details at all, which Synapse wants spelled
/// out as an empty `required_state`.
pub fn invite_check_body(rooms: usize) -> Value {
    json!({
        "conn_id": "meteor-invite-check",
        "lists": {
            INVITE_CHECK_LIST: {
                "ranges": [[0, rooms.saturating_sub(1)]],
                "filters": { "is_invite": true },
                "required_state": [],
                "timeline_limit": 0,
            },
        },
    })
}

/// The list is sorted by recency, so a newer invite yet to arrive here can
/// push a known one out of the first `expected` rooms: then the server's
/// count says how many to ask for.
async fn invited_rooms_on_server(
    server: &impl ServerRooms,
    expected: usize,
) -> Result<BTreeSet<OwnedRoomId>, InvitesUnknown> {
    let mut wanted = expected;
    loop {
        let page = server.invites(wanted).await?;
        if page.count <= wanted {
            return Ok(page.rooms);
        }
        wanted = page.count;
    }
}

/// The rooms the server holds the user joined to and invited to; `None`
/// invites when the server could not list them.
#[derive(Default)]
struct OnServer {
    joined: BTreeSet<OwnedRoomId>,
    invited: Option<BTreeSet<OwnedRoomId>>,
}

impl OnServer {
    /// An invite the server shows joined was accepted elsewhere, which sync
    /// does deliver, so it is not left.
    fn still_holds(&self, room: &AskedRoom) -> bool {
        self.joined.contains(&room.room_id)
            || (room.membership == MembershipState::Invite
                && self
                    .invited
                    .as_ref()
                    .is_none_or(|invited| invited.contains(&room.room_id)))
    }
}

/// A room joined or invited to when the server was asked.
#[derive(Clone, Debug)]
struct AskedRoom {
    room_id: OwnedRoomId,
    membership: MembershipState,
    sync_generation: u64,
}

enum Marking {
    Left,
    /// Sync, or the user in this app, already moved the room on from the
    /// membership it had when the server was asked, which settles it.
    Settled,
    /// As it was when the server was asked, but changed since.
    Changed,
}

/// Asks the server which rooms are joined and invited, and marks the rooms
/// held joined or invited here but not by the server as left, unless they
/// changed while the server was asked. Invites the server could not list stay
/// as they are, but joined rooms are still checked.
pub async fn mark_rooms_left_elsewhere(
    model: &RoomsModel,
    server: &impl ServerRooms,
) -> CheckOutcome {
    let Ok(asked) = asked_rooms(model).await else {
        return CheckOutcome::Failed;
    };
    let pending_invites = asked
        .iter()
        .filter(|room| room.membership == MembershipState::Invite)
        .count();
    let invited = match pending_invites {
        0 => Ok(BTreeSet::new()),
        expected => invited_rooms_on_server(server, expected).await,
    };
    // Asked after the invites, so that an invite accepted elsewhere in
    // between, which neither answer would otherwise hold, is among these.
    let Ok(joined) = server.joined_rooms().await else {
        return CheckOutcome::Failed;
    };
    let (invited, invites_failed) = match invited {
        Ok(invited) => (Some(invited), false),
        Err(InvitesUnknown::Unsupported) => (None, false),
        Err(InvitesUnknown::Failed) => (None, true),
    };
    let on_server = OnServer { joined, invited };
    let not_held: Vec<AskedRoom> = asked
        .into_iter()
        .filter(|room| !on_server.still_holds(room))
        .collect();
    match mark_left_unless_changed(model, not_held).await {
        Ok(CheckOutcome::Done) if invites_failed => CheckOutcome::Failed,
        Ok(outcome) => outcome,
        Err(_) => CheckOutcome::Failed,
    }
}

/// A room joined or invited to after this may be missing from the answer
/// without having been left, which is why it is not among these.
async fn asked_rooms(model: &RoomsModel) -> Result<Vec<AskedRoom>, StoreError> {
    model
        .store()
        .read(|tx| {
            Ok(tx
                .rooms()?
                .into_iter()
                .filter(|room| {
                    matches!(
                        room.membership,
                        MembershipState::Join | MembershipState::Invite
                    )
                })
                .map(|room| AskedRoom {
                    sync_generation: room.sync_generation,
                    room_id: room.room_id,
                    membership: room.membership,
                })
                .collect())
        })
        .await
}

/// The store has one writer, which sync's responses pass through too, so
/// nothing can change a room between looking at it here and marking it.
async fn mark_left_unless_changed(
    model: &RoomsModel,
    not_held: Vec<AskedRoom>,
) -> Result<CheckOutcome, StoreError> {
    if not_held.is_empty() {
        return Ok(CheckOutcome::Done);
    }
    let (outcome, left) = model
        .store()
        .write_replayable(move |tx| {
            let mut outcome = CheckOutcome::Done;
            let mut left = BTreeSet::new();
            for asked in not_held {
                let Some(mut room) = tx.room(&asked.room_id)? else {
                    continue;
                };
                let marking = if room.membership != asked.membership {
                    Marking::Settled
                } else if room.sync_generation != asked.sync_generation {
                    Marking::Changed
                } else {
                    Marking::Left
                };
                match marking {
                    Marking::Left => {
                        room.membership = MembershipState::Leave;
                        room.members_complete = false;
                        tx.put_room(&room)?;
                        left.insert(asked.room_id);
                    }
                    Marking::Settled => {}
                    Marking::Changed => outcome = CheckOutcome::Inconclusive,
                }
            }
            let dependents = upgrades::dependents(tx, &left)?;
            left.extend(dependents);
            Ok((outcome, left))
        })
        .await?;
    model.publish_left(left).await?;
    Ok(outcome)
}
