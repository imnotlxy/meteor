//! Lets what lacks a room key see the e2ee connection take in what the server
//! already holds, which a long poll under way may be sitting on.
//!
//! A sync response brings a message over the rooms connection and its key over
//! this one, in no set order. Whoever is about to tell of the message as
//! unreadable asks here first. The connection breaks off its long poll and asks
//! once without waiting, so all that asked before that request share it.

use tokio::sync::watch;

#[derive(Clone, Copy, Default)]
struct State {
    asked: u64,
    answered: u64,
    /// The latest request asked for whose answer held no to-device messages.
    drained: u64,
    /// The connection is talking to the server and has not found the lease
    /// with another process. Otherwise no answer is in sight, and nobody is
    /// to wait for one.
    reachable: bool,
}

pub struct CatchUp {
    state: watch::Sender<State>,
}

impl CatchUp {
    pub(super) fn new() -> Self {
        Self {
            state: watch::Sender::new(State::default()),
        }
    }

    /// Returns once the connection took in an answer asked for after this was
    /// called, which may not be all the server holds: nothing is to wait for
    /// a queue that may never run empty. Returns at once if the connection
    /// can't get at the server now: offline, or with the lease in another
    /// process, which takes the keys in itself.
    pub async fn settled(&self) {
        let mut ticket = None;
        self.state.send_if_modified(|state| {
            if state.reachable {
                state.asked += 1;
                ticket = Some(state.asked);
            }
            state.reachable
        });
        let Some(ticket) = ticket else {
            return;
        };
        let mut state = self.state.subscribe();
        let answered = state.wait_for(|state| !state.reachable || state.answered >= ticket);
        let _ = answered.await;
    }

    /// Returns once an answer asked for after this was called held no
    /// to-device messages: the server has none left for this device. Asks
    /// again for as long as they keep coming, and waits for the connection
    /// while it can't get at the server.
    pub async fn drained(&self) {
        let mut state = self.state.subscribe();
        loop {
            // The sender is `self`.
            let _ = state.wait_for(|state| state.reachable).await;
            let mut ticket = None;
            self.state.send_if_modified(|state| {
                if state.reachable {
                    state.asked += 1;
                    ticket = Some(state.asked);
                }
                state.reachable
            });
            let Some(ticket) = ticket else {
                continue;
            };
            let answered = state.wait_for(|state| !state.reachable || state.answered >= ticket);
            if answered.await.is_ok_and(|state| state.drained >= ticket) {
                return;
            }
        }
    }

    /// What a request sent now would answer, if anyone is waiting.
    pub(super) fn wanted(&self) -> Option<u64> {
        let state = *self.state.borrow();
        (state.asked > state.answered).then_some(state.asked)
    }

    /// Returns once someone waits, to break off a long poll for them.
    pub(super) async fn until_wanted(&self) {
        let mut state = self.state.subscribe();
        let wanted = state.wait_for(|state| state.asked > state.answered);
        let _ = wanted.await;
    }

    /// `none_left` says that the answer held no to-device messages.
    pub(super) fn answer(&self, covered: u64, none_left: bool) {
        self.state.send_modify(|state| {
            state.answered = state.answered.max(covered);
            if none_left {
                state.drained = state.drained.max(covered);
            }
        });
    }

    pub(super) fn reachable(&self) {
        self.state.send_if_modified(|state| {
            let changed = !state.reachable;
            state.reachable = true;
            changed
        });
    }

    pub(super) fn unreachable(&self) {
        self.state.send_if_modified(|state| {
            let changed = state.reachable;
            state.reachable = false;
            state.answered = state.asked;
            changed
        });
    }
}

#[cfg(test)]
#[path = "catch_up_tests.rs"]
mod tests;
