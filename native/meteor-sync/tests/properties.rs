//! Whatever happens in whichever order, a connection keeps its promises.
//! Each run is a seeded random walk over everything that can happen to a
//! connection, against a model of what the store and the server have seen.

mod common;

use common::{Random, TestResult, answer, list_range, me, room, wire};
use meteor_sync::{
    BatchId, Connection, EarliestRetry, Generation, MAX_OPENED_ROOMS, Outgoing, POLL_TIMEOUT,
    Recovery, RequestInput, RequestToken, Stale, SyncFailure,
};
use std::{collections::BTreeSet, time::Duration};

const RUNS: u64 = 300;
const STEPS: usize = 400;
/// Reaches back past a crash, where an old instance's serials meet the new ones.
const STALE_TRIED: usize = 8;

#[derive(Clone, Copy)]
enum Going {
    Nothing,
    Request(RequestToken),
    Batch(BatchId),
}

struct Walk {
    connection: Connection,
    is_rooms: bool,
    going: Going,
    /// What the store holds, the only thing a crash leaves.
    stored_pos: Option<String>,
    /// What moving forward has been told to the store but not the engine.
    storing: Option<String>,
    /// What the crypto store holds, which only moves along with its batch.
    stored_since: Option<String>,
    storing_since: Option<String>,
    generation: Generation,
    stale_tokens: Vec<RequestToken>,
    stale_batches: Vec<BatchId>,
    next_pos: u64,
    pinned: usize,
}

impl Walk {
    fn new(is_rooms: bool) -> Self {
        Self {
            connection: Self::connect(is_rooms, None, Generation::default()),
            is_rooms,
            going: Going::Nothing,
            stored_pos: None,
            storing: None,
            stored_since: None,
            storing_since: None,
            generation: Generation::default(),
            stale_tokens: Vec::new(),
            stale_batches: Vec::new(),
            next_pos: 0,
            pinned: 0,
        }
    }

    fn connect(is_rooms: bool, pos: Option<String>, generation: Generation) -> Connection {
        if is_rooms {
            Connection::rooms(&me(), pos, generation)
        } else {
            Connection::e2ee(pos, generation)
        }
    }

    fn check_request(&self, outgoing: &Outgoing) -> TestResult {
        assert_eq!(
            outgoing.request.pos, self.stored_pos,
            "a request goes on from what is stored, and from nothing else"
        );
        assert!(!wire(outgoing)?.body.to_string().contains("$ME"));
        if self.is_rooms {
            let Some((start, _)) = list_range(outgoing) else {
                panic!("the rooms connection always has its list");
            };
            assert_eq!(start, 0);
            assert!(outgoing.request.room_subscriptions.len() <= MAX_OPENED_ROOMS + self.pinned);
        } else {
            assert!(outgoing.request.lists.is_empty());
            assert_eq!(
                outgoing.request.extensions.to_device.since,
                self.stored_since
            );
            assert_eq!(outgoing.request.timeout, Some(POLL_TIMEOUT));
        }
        Ok(())
    }

    fn recovered(&mut self, recovery: Recovery) {
        self.going = Going::Nothing;
        match recovery {
            Recovery::ResetConnection => self.stored_pos = None,
            Recovery::Offline => self.connection.on_reachable(),
            Recovery::Retry(backoff) | Recovery::Rejected(backoff) => {
                assert!(backoff.delay <= Duration::from_secs(10));
            }
            Recovery::SessionInvalid => {}
        }
    }

    fn step(&mut self, random: &mut Random) -> TestResult {
        match random.below(11) {
            0..=2 => self.request(random)?,
            3..=4 => self.answer(random)?,
            5 => self.fail(random)?,
            6 => self.commit()?,
            7 => self.abandon()?,
            8 => self.cancel_or_stop(random)?,
            9 => self.change_subscriptions(random)?,
            _ => self.crash(random),
        }
        self.stale_calls_change_nothing()
    }

    fn request(&mut self, random: &mut Random) -> TestResult {
        let input = RequestInput {
            to_device_since: self.stored_since.clone(),
            quiet_for: Duration::from_secs(u64::try_from(random.below(4000)).unwrap_or(0)),
        };
        match (self.connection.next_request(input), self.going) {
            (Ok(outgoing), Going::Nothing) => {
                self.check_request(&outgoing)?;
                self.going = Going::Request(outgoing.token);
            }
            (Err(_), Going::Request(_) | Going::Batch(_)) => {}
            (Ok(_), _) => panic!("a second exchange started while one was going on"),
            (Err(busy), Going::Nothing) => panic!("busy with nothing going on: {busy:?}"),
        }
        Ok(())
    }

    fn answer(&mut self, random: &mut Random) -> TestResult {
        if let Going::Request(token) = self.going {
            self.next_pos += 1;
            let pos = self.next_pos.to_string();
            let count = u32::try_from(random.below(500)).unwrap_or(0);
            let batch = self.connection.on_response(token, answer(&pos, count))?;
            assert_eq!(self.connection.pos(), self.stored_pos.as_deref());
            self.stale_tokens.push(token);
            self.storing = Some(batch.pos.clone());
            self.storing_since = Some(format!("since-{pos}"));
            self.going = Going::Batch(batch.id());
        }
        Ok(())
    }

    fn fail(&mut self, random: &mut Random) -> TestResult {
        if let Going::Request(token) = self.going {
            let failures = [
                SyncFailure::UnknownPos,
                SyncFailure::Transport,
                SyncFailure::Unavailable { status: 503 },
                SyncFailure::Unavailable { status: 500 },
                SyncFailure::Rejected {
                    status: 400,
                    errcode: None,
                },
                SyncFailure::Malformed {
                    detail: String::new(),
                },
                SyncFailure::RateLimited { retry_after: None },
                SyncFailure::RateLimited {
                    retry_after: Some(EarliestRetry::After(Duration::from_secs(3600))),
                },
            ];
            let failure = failures[random.below(failures.len())].clone();
            let failed_at_e2ee_position = !self.is_rooms
                && self.stored_pos.is_some()
                && failure == (SyncFailure::Unavailable { status: 500 });
            let gives_up_position = failure == SyncFailure::UnknownPos || failed_at_e2ee_position;
            let recovery = self.connection.on_failure(token, failure)?;
            assert_eq!(
                recovery == Recovery::ResetConnection,
                gives_up_position,
                "only an unknown position or a 500 at the e2ee position resets, and they always do"
            );
            self.stale_tokens.push(token);
            self.recovered(recovery);
        }
        Ok(())
    }

    fn commit(&mut self) -> TestResult {
        if let Going::Batch(batch) = self.going {
            self.stored_pos = self.storing.take();
            self.stored_since = self.storing_since.take();
            self.connection.commit(batch)?;
            assert_eq!(self.connection.pos(), self.stored_pos.as_deref());
            self.stale_batches.push(batch);
            self.going = Going::Nothing;
        }
        Ok(())
    }

    fn abandon(&mut self) -> TestResult {
        if let Going::Batch(batch) = self.going {
            let recovery = self.connection.abandon(batch)?;
            self.stale_batches.push(batch);
            self.storing = None;
            self.storing_since = None;
            self.recovered(recovery);
        }
        Ok(())
    }

    fn cancel_or_stop(&mut self, random: &mut Random) -> TestResult {
        match self.going {
            Going::Request(token) if random.below(2) == 0 => {
                self.connection.cancel(token)?;
                self.stale_tokens.push(token);
                self.going = Going::Nothing;
            }
            Going::Nothing => {}
            Going::Request(token) => {
                self.connection.stop();
                self.stale_tokens.push(token);
                self.going = Going::Nothing;
            }
            Going::Batch(batch) => {
                self.connection.stop();
                self.stale_batches.push(batch);
                self.storing = None;
                self.storing_since = None;
                self.going = Going::Nothing;
            }
        }
        Ok(())
    }

    fn change_subscriptions(&mut self, random: &mut Random) -> TestResult {
        let change = if random.below(4) == 0 {
            self.pinned = random.below(3);
            let pinned: BTreeSet<_> = (100..100 + self.pinned).map(room).collect();
            self.connection.set_pinned_rooms(pinned)
        } else {
            self.connection.open_room(&room(random.below(9)))
        };
        if !self.is_rooms {
            assert_eq!(change, Default::default());
        }
        if let Some(interrupted) = change.interrupt {
            let Going::Request(token) = self.going else {
                panic!("interrupted with no request going");
            };
            assert_eq!(interrupted, token);
            self.connection.cancel(token)?;
            self.stale_tokens.push(token);
            self.going = Going::Nothing;
        }
        Ok(())
    }

    fn crash(&mut self, random: &mut Random) {
        if random.below(4) == 0 {
            match self.going {
                Going::Request(token) => self.stale_tokens.push(token),
                Going::Batch(batch) => self.stale_batches.push(batch),
                Going::Nothing => {}
            }
            self.generation = self.generation.next();
            self.connection =
                Self::connect(self.is_rooms, self.stored_pos.clone(), self.generation);
            self.going = Going::Nothing;
            self.storing = None;
            self.storing_since = None;
            self.pinned = 0;
        }
    }

    fn stale_calls_change_nothing(&mut self) -> TestResult {
        let pos = self.connection.pos().map(str::to_owned);
        let tokens = self.stale_tokens.iter().rev().take(STALE_TRIED).copied();
        for token in tokens.collect::<Vec<_>>() {
            assert!(matches!(
                self.connection.on_response(token, answer("stale", 1)),
                Err(Stale)
            ));
            assert_eq!(
                self.connection.on_failure(token, SyncFailure::UnknownPos),
                Err(Stale)
            );
            assert_eq!(self.connection.cancel(token), Err(Stale));
        }
        let batches = self.stale_batches.iter().rev().take(STALE_TRIED).copied();
        for batch in batches.collect::<Vec<_>>() {
            assert_eq!(self.connection.commit(batch), Err(Stale));
            assert_eq!(self.connection.abandon(batch), Err(Stale));
            assert_eq!(self.connection.set_aside(batch), Err(Stale));
        }
        assert_eq!(self.connection.pos().map(str::to_owned), pos);
        Ok(())
    }
}

fn walk(is_rooms: bool) -> TestResult {
    for seed in 0..RUNS {
        let mut random = Random::new(seed);
        let mut walk = Walk::new(is_rooms);
        for _ in 0..STEPS {
            walk.step(&mut random)?;
        }
    }
    Ok(())
}

#[test]
fn the_rooms_connection_keeps_its_promises_on_any_walk() -> TestResult {
    walk(true)
}

#[test]
fn the_e2ee_connection_keeps_its_promises_on_any_walk() -> TestResult {
    walk(false)
}

/// The window never skips rooms: from any state, an answered window that
/// does not yet cover the list grows, and a quiet connection reaches the end.
#[test]
fn the_window_reaches_every_room_of_any_list() -> TestResult {
    let mut random = Random::new(7);
    for _ in 0..500 {
        let count = u32::try_from(random.below(5000)).unwrap_or(0);
        let last = u64::from(count.saturating_sub(1));
        let mut connection = common::rooms_connection(None);
        let mut previous_end = 0;
        let mut turns = 0;
        loop {
            let outgoing = connection.next_request(RequestInput::default())?;
            let Some((_, end)) = list_range(&outgoing) else {
                panic!("no list");
            };
            if outgoing.request.timeout == Some(POLL_TIMEOUT) {
                assert_eq!(end, last, "long-polling covers exactly the whole list");
                break;
            }
            if turns > 1 {
                assert!(end > previous_end || end == last);
            }
            previous_end = end;
            turns += 1;
            assert!(turns < 60, "the window stopped growing at {end} of {last}");
            let batch =
                connection.on_response(outgoing.token, answer(&turns.to_string(), count))?;
            connection.commit(batch.id())?;
        }
    }
    Ok(())
}
