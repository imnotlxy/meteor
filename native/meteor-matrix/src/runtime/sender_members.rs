//! Names for whoever writes in a room without sync bringing their member
//! event. Servers that take `$LAZY` for a state key send none with the
//! messages, so rows and timelines would show the sender's bare user ID until
//! all members are fetched, which only opening the room does.

use super::{
    Session,
    members::{MemberLookup, MembersError, look_up_member},
};
use crate::accounts::Account;
use crate::crypto::pause;
use futures_util::{StreamExt, stream::FuturesUnordered};
use meteor_net::SendOptions;
use ruma::{
    OwnedRoomId, OwnedUserId, api::error::ErrorKind, events::AnySyncTimelineEvent, serde::Raw,
};
use std::{
    collections::{BTreeMap, BTreeSet, HashSet, VecDeque},
    sync::Arc,
};
use tokio::sync::mpsc;

/// Who wrote in each room, as a sync round tells it.
pub(super) type Senders = BTreeMap<OwnedRoomId, BTreeSet<OwnedUserId>>;

type Wanted = (OwnedRoomId, OwnedUserId);

/// A first sync of many rooms names a sender in each of them. A few lookups
/// at a time get the top of the room list named soon without crowding out
/// whatever else the account asks of the server.
const LOOKUPS_AT_ONCE: usize = 4;

pub(super) fn senders_of<'a>(
    timeline: impl IntoIterator<Item = &'a Raw<AnySyncTimelineEvent>>,
) -> BTreeSet<OwnedUserId> {
    timeline
        .into_iter()
        .filter_map(|event| event.get_field::<OwnedUserId>("sender").ok().flatten())
        .collect()
}

/// What a round of the rooms connection hands over.
struct Round {
    senders: Senders,
    /// The connection is back, or up for the first time in this run: rooms
    /// that won't come up in a batch again may still show someone unnamed.
    resumed: bool,
}

/// Where the rounds hand over their senders.
#[derive(Clone)]
pub(super) struct SenderLookups(mpsc::UnboundedSender<Round>);

impl SenderLookups {
    pub(super) fn start(account: &Arc<Account>, session: Arc<Session>) -> Self {
        let (sender, receiver) = mpsc::unbounded_channel();
        account.tasks().spawn(look_up(session, receiver));
        Self(sender)
    }

    pub(super) fn consider(&self, senders: Senders, resumed: bool) {
        if resumed || !senders.is_empty() {
            // Nobody listening means the account is going away.
            let _ = self.0.send(Round { senders, resumed });
        }
    }
}

/// Who is to be looked up, and who was.
#[derive(Default)]
struct Lookups {
    /// Queued, under way or answered: a sender the server has no member
    /// event of keeps having none for the run.
    asked: HashSet<Wanted>,
    queued: VecDeque<Wanted>,
    /// Those the server gave no answer about, for when the connection is
    /// back.
    unanswered: BTreeSet<Wanted>,
}

impl Lookups {
    async fn take_in(&mut self, session: &Session, round: Round) {
        let own_user = session.crypto.machine().user_id().to_owned();
        let mut wanted: Vec<Wanted> = round
            .senders
            .into_iter()
            .flat_map(|(room_id, users)| users.into_iter().map(move |user| (room_id.clone(), user)))
            .filter(|(_, user_id)| *user_id != own_user)
            .collect();
        if round.resumed {
            wanted.extend(std::mem::take(&mut self.unanswered));
            match session.rooms.unnamed_in_previews().await {
                Ok(unnamed) => wanted.extend(unnamed),
                Err(error) => {
                    eprintln!("meteor: looking for rows naming no member failed: {error}");
                }
            }
        }
        for pair in wanted {
            if self.asked.insert(pair.clone()) {
                self.queued.push_back(pair);
            }
        }
    }

    fn settle(&mut self, pair: Wanted, found: Result<MemberLookup, MembersError>) {
        match found {
            Ok(MemberLookup::Answered) => {}
            // Whatever the store comes to lack later is looked at again.
            Ok(MemberLookup::NotNeeded) => {
                self.asked.remove(&pair);
            }
            Err(error) => {
                let (room_id, user_id) = &pair;
                eprintln!("meteor: fetching the member {user_id} of {room_id} failed: {error}");
                if !is_answer(&error) {
                    self.asked.remove(&pair);
                    self.unanswered.insert(pair);
                }
            }
        }
    }
}

async fn look_up(session: Arc<Session>, mut rounds: mpsc::UnboundedReceiver<Round>) {
    let mut lookups = Lookups::default();
    let mut under_way = FuturesUnordered::new();
    loop {
        tokio::select! {
            round = rounds.recv() => match round {
                Some(round) => lookups.take_in(&session, round).await,
                None => return,
            },
            Some(done) = under_way.next() => {
                let (pair, found): Looked = done;
                let user_id = pair.1.clone();
                lookups.settle(pair, found);
                pause::at_of("rooms.sender.settled", || user_id.to_string()).await;
            }
        }
        while under_way.len() < LOOKUPS_AT_ONCE
            && let Some(pair) = lookups.queued.pop_front()
        {
            under_way.push(look_up_one(session.clone(), pair));
        }
    }
}

type Looked = (Wanted, Result<MemberLookup, MembersError>);

async fn look_up_one(session: Arc<Session>, pair: Wanted) -> Looked {
    let (room_id, user_id) = &pair;
    // A server that fails says nothing more by being asked again right away,
    // so only what it asks to be waited out is.
    let options = SendOptions::waiting_out_rate_limits();
    let found = look_up_member(&session, room_id, user_id, options).await;
    (pair, found)
}

/// The server telling there is no such member event to see is an answer.
fn is_answer(error: &MembersError) -> bool {
    match error {
        MembersError::Net(error) => matches!(
            error.api_kind(),
            Some(ErrorKind::NotFound | ErrorKind::Forbidden)
        ),
        _ => false,
    }
}

#[cfg(test)]
#[path = "sender_members_tests.rs"]
mod tests;
