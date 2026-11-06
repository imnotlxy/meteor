//! Whose backfill goes next. Accounts running side by side share one machine,
//! so of all of them only one fetches history at a time, a page per turn, and
//! none does while the user waits for anything. An account has a seat for each
//! of its jobs that fetch history, which take turns between themselves:
//! - Commands the user waits for go first, whichever account they are of.
//! - Then the foreground account, for as long as it has history to fetch.
//! - Then the others, each in turn.

use meteor_dto::AccountId;
use std::sync::Arc;
use tokio::sync::watch;

#[derive(Default)]
struct Turns {
    foreground_account: Option<AccountId>,
    /// Commands at work that the user waits for.
    foreground_work: usize,
    taken: bool,
    /// The seats with history to fetch, the one served longest ago first.
    waiting: Vec<SeatId>,
}

impl Turns {
    fn is_next(&self, seat: &SeatId) -> bool {
        let of_foreground = self
            .waiting
            .iter()
            .find(|waiting| Some(&waiting.account) == self.foreground_account.as_ref());
        of_foreground.or(self.waiting.first()) == Some(seat)
    }

    fn take(&mut self, seat: &SeatId) -> bool {
        if self.taken || self.foreground_work > 0 || !self.is_next(seat) {
            return false;
        }
        self.taken = true;
        self.waiting.retain(|waiting| waiting != seat);
        self.waiting.push(seat.clone());
        true
    }
}

/// A session that went on to the next one of its account hands its seat on
/// with this, whatever became of the old one.
#[derive(Clone, PartialEq)]
struct SeatId {
    account: AccountId,
    job: Job,
}

#[derive(Clone, Copy, PartialEq)]
enum Job {
    SearchBackfill,
    BridgingOldHistory,
}

/// See the module's introduction. There is one for the whole app.
#[derive(Default)]
pub struct BackfillTurns {
    turns: watch::Sender<Turns>,
}

impl BackfillTurns {
    pub(crate) fn set_foreground_account(&self, account: Option<AccountId>) {
        self.turns
            .send_modify(|turns| turns.foreground_account = account);
    }

    /// Marks a command the user waits for as at work until this is dropped.
    pub(crate) fn foreground_work(self: &Arc<Self>) -> ForegroundWork {
        self.turns.send_modify(|turns| turns.foreground_work += 1);
        ForegroundWork(self.clone())
    }

    pub(crate) fn seat(self: &Arc<Self>, account: AccountId) -> BackfillSeat {
        self.seat_for(account, Job::SearchBackfill)
    }

    pub(crate) fn bridging_seat(self: &Arc<Self>, account: AccountId) -> BackfillSeat {
        self.seat_for(account, Job::BridgingOldHistory)
    }

    fn seat_for(self: &Arc<Self>, account: AccountId, job: Job) -> BackfillSeat {
        BackfillSeat {
            turns: self.clone(),
            id: SeatId { account, job },
        }
    }

    #[cfg(test)]
    pub(crate) fn foreground_account(&self) -> Option<AccountId> {
        self.turns.borrow().foreground_account.clone()
    }

    #[cfg(test)]
    pub(crate) fn turn_is_taken(&self) -> bool {
        self.turns.borrow().taken
    }

    #[cfg(test)]
    pub(crate) async fn until_in_line(&self, count: usize) {
        let mut turns = self.turns.subscribe();
        let _ = turns.wait_for(|turns| turns.waiting.len() == count).await;
    }

    #[cfg(test)]
    pub(crate) async fn until_foreground_work(&self, count: usize) {
        let mut turns = self.turns.subscribe();
        let _ = turns.wait_for(|turns| turns.foreground_work == count).await;
    }
}

/// See [`BackfillTurns::foreground_work`].
pub(crate) struct ForegroundWork(Arc<BackfillTurns>);

impl Drop for ForegroundWork {
    fn drop(&mut self) {
        self.0.turns.send_modify(|turns| turns.foreground_work -= 1);
    }
}

/// A place at [`BackfillTurns`] for a job of an account.
pub(crate) struct BackfillSeat {
    turns: Arc<BackfillTurns>,
    id: SeatId,
}

impl BackfillSeat {
    /// The job has history to fetch, and is in line from now on.
    pub(crate) fn wants_turns(&self) {
        self.turns.turns.send_if_modified(|turns| {
            let joins = !turns.waiting.contains(&self.id);
            if joins {
                turns.waiting.push(self.id.clone());
            }
            joins
        });
    }

    /// The job has nothing to fetch for now, and holds up no one.
    pub(crate) fn wants_no_turns(&self) {
        self.turns.turns.send_if_modified(|turns| {
            let before = turns.waiting.len();
            turns.waiting.retain(|waiting| *waiting != self.id);
            turns.waiting.len() != before
        });
    }

    /// Returns once it is the job's turn, which lasts until the result is
    /// dropped. Dropping the future gives up nothing but the wait.
    pub(crate) async fn turn(&self) -> BackfillTurn {
        let mut changes = self.turns.turns.subscribe();
        while !self
            .turns
            .turns
            .send_if_modified(|turns| turns.take(&self.id))
        {
            // The seat keeps the sender alive.
            let _ = changes.changed().await;
        }
        BackfillTurn(self.turns.clone())
    }
}

impl Drop for BackfillSeat {
    fn drop(&mut self) {
        self.wants_no_turns();
    }
}

/// See [`BackfillSeat::turn`].
pub(crate) struct BackfillTurn(Arc<BackfillTurns>);

impl Drop for BackfillTurn {
    fn drop(&mut self) {
        self.0.turns.send_modify(|turns| turns.taken = false);
    }
}
