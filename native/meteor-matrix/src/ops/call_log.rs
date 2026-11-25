//! The call log: the calls of all the account's rooms in one list, newest
//! first, for the calls section.
//!
//! Each room's calls are drawn from its stored events of calls the way its
//! timeline draws them ([`meteor_timeline::calls::calls_of`]), whenever sync,
//! history or a key brings such events, and kept in the store with what the
//! user did to them here: hidden, or seen while missed. Only what is stored
//! counts, so calls from before the history the store holds are not in it.

use super::calls::now;
use super::support::{own_user, parse_room, session_of, store_failure};
use crate::accounts::{Account, AccountEvent};
use crate::rooms::{account::AccountView, effective_raw, state};
use crate::runtime::Session;
use meteor_dto::{
    CallIntentData, CallLogChangedData, CallLogEntryData, CallLogPageData, CallLogPositionData,
    ChatCallData, ChatCallOutcomeData, ChatCallParticipantData, HubError,
};
use meteor_rules::calls::CallIntent;
use meteor_store::{
    CallLogFilter, CallLogIntent, CallLogOutcome, CallLogPosition, CallLogRow, MetaKey, ReadTx,
    StoreError,
};
use meteor_timeline::calls::{CallOutcome, CallSession, room_calls_of};
use ruma::{EventId, MilliSecondsSinceUnixEpoch, OwnedRoomId, OwnedUserId, RoomId, UInt, UserId};
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet, HashSet},
    sync::{Arc, Mutex, PoisonError},
    time::Duration,
};
use tokio::{
    sync::{broadcast::error::RecvError, mpsc},
    time::Instant,
};

/// The most calls a page of the call log holds.
const MAX_PAGE: u32 = 200;
/// The most people a search of the call log looks for by name.
const SEARCHED_PEOPLE: u32 = 200;
/// Where telling of the log has counted the missed calls but not yet told
/// the count.
pub(super) const COUNTED_MISSED_CALLS: &str = "call_log.counted";

/// Where the rooms whose calls may read differently are told of.
pub struct CallLog {
    changed: mpsc::UnboundedSender<LogChange>,
    changes: Mutex<Option<mpsc::UnboundedReceiver<LogChange>>>,
}

/// What sync changed that the call log may read differently by.
#[derive(Default)]
pub(crate) struct LogChange {
    /// Rooms that got events of calls, or lost some.
    pub(crate) events: BTreeSet<OwnedRoomId>,
    /// Rooms whose state changed: the user's membership, which decides
    /// whether their calls are listed, or the power levels their calls are
    /// read with.
    pub(crate) state: BTreeSet<OwnedRoomId>,
    /// Rooms that are gone from the account, with their calls.
    pub(crate) gone: BTreeSet<OwnedRoomId>,
    /// Changes were missed, so any room may read differently.
    pub(crate) all: bool,
    /// The user hid calls or saw the missed ones, so the count of unseen
    /// missed calls may read differently with the same calls.
    pub(crate) marked: bool,
}

impl Default for CallLog {
    fn default() -> Self {
        let (changed, changes) = mpsc::unbounded_channel();
        Self {
            changed,
            changes: Mutex::new(Some(changes)),
        }
    }
}

impl CallLog {
    /// `rooms` got events of calls, or lost some.
    pub(crate) fn rooms_changed(&self, rooms: BTreeSet<OwnedRoomId>) {
        self.changed(LogChange {
            events: rooms,
            ..LogChange::default()
        });
    }

    pub(crate) fn changed(&self, change: LogChange) {
        let nothing = change.events.is_empty()
            && change.state.is_empty()
            && change.gone.is_empty()
            && !change.all
            && !change.marked;
        if !nothing {
            // Nobody listening means the account is going away.
            let _ = self.changed.send(change);
        }
    }

    /// The user hid calls or saw the missed ones. The count is told by the
    /// task that tells of everything else in the log, so a count taken
    /// before is never told after it.
    fn marked(&self) {
        self.changed(LogChange {
            marked: true,
            ..LogChange::default()
        });
    }
}

/// What a round of keeping the log up has to do.
#[derive(Default)]
struct Round {
    rooms: BTreeSet<OwnedRoomId>,
    /// Rooms whose state changed, which read differently if they have calls
    /// in the log even when their calls do not change.
    state: BTreeSet<OwnedRoomId>,
    all: bool,
    /// The log may read differently without its calls changing: calls
    /// started or ended, or rooms went away.
    must_tell: bool,
}

impl Round {
    fn add(&mut self, change: LogChange) {
        self.rooms.extend(change.events);
        self.rooms.extend(change.state.iter().cloned());
        self.state.extend(change.state);
        self.must_tell |= !change.gone.is_empty() || change.marked;
        self.rooms.extend(change.gone);
        self.all |= change.all;
    }
}

/// When the calls still going on in each room run out if nothing comes to
/// keep them going.
type OpenUntil = BTreeMap<OwnedRoomId, MilliSecondsSinceUnixEpoch>;

/// The rooms whose calls ran out by now, and how long until the next does.
fn run_out(open: &OpenUntil) -> (BTreeSet<OwnedRoomId>, Option<Duration>) {
    let now = u64::from(now().get());
    let mut due = BTreeSet::new();
    let mut next = None::<u64>;
    for (room_id, until) in open {
        let until = u64::from(until.get());
        match until <= now {
            true => {
                due.insert(room_id.clone());
            }
            false => next = Some(next.map_or(until - now, |next| next.min(until - now))),
        }
    }
    (due, next.map(Duration::from_millis))
}

/// Keeps the call log drawn for as long as the account runs, and tells Dart
/// whenever it reads differently.
pub(crate) async fn follow_call_log(account: Arc<Account>, session: Arc<Session>) {
    let Some(mut changes) = session
        .call_log
        .changes
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .take()
    else {
        return;
    };
    let mut decrypted = session.security.events_decrypted();
    let mut sticky = session.rtc.sticky.changes();
    let mut round = Round {
        all: true,
        ..Round::default()
    };
    let mut open = OpenUntil::new();
    loop {
        draw(&account, &session, std::mem::take(&mut round), &mut open).await;
        let (due, next) = run_out(&open);
        if !due.is_empty() {
            round.rooms = due;
            continue;
        }
        let ran_out = async {
            match next {
                Some(next) => tokio::time::sleep_until(Instant::now() + next).await,
                None => std::future::pending().await,
            }
        };
        tokio::select! {
            changed = changes.recv() => match changed {
                Some(change) => round.add(change),
                None => return,
            },
            () = ran_out => {
                round.rooms = run_out(&open).0;
            },
            decrypted = decrypted.recv() => match decrypted {
                Ok(decrypted) => {
                    round.rooms.insert(decrypted.room_id);
                }
                Err(RecvError::Lagged(_)) => round.all = true,
                Err(RecvError::Closed) => return,
            },
            room = sticky.recv() => match room {
                Ok(_) => round.must_tell = true,
                Err(RecvError::Lagged(_)) => round.must_tell = true,
                Err(RecvError::Closed) => return,
            },
        }
        account.room_for_events().await;
        while let Ok(change) = changes.try_recv() {
            round.add(change);
        }
    }
}

async fn draw(account: &Account, session: &Session, round: Round, open: &mut OpenUntil) {
    let drawn = match round.all {
        true => draw_all(session, open).await,
        false => draw_rooms(session, round.rooms, open).await,
    };
    let told_of = match drawn {
        Ok(changed) if changed || round.all || round.must_tell => true,
        Ok(_) if round.state.is_empty() => false,
        Ok(_) => in_log(session, round.state).await,
        Err(error) => {
            eprintln!("meteor: drawing the call log failed: {error}");
            false
        }
    };
    if told_of {
        tell(account, session).await;
    }
}

/// Whether any of `rooms` has calls in the log.
async fn in_log(session: &Session, rooms: BTreeSet<OwnedRoomId>) -> bool {
    let logged = session.store.read(|tx| tx.rooms_in_call_log()).await;
    match logged {
        Ok(logged) => logged.iter().any(|room_id| rooms.contains(room_id)),
        Err(error) => {
            eprintln!("meteor: reading the call log failed: {error}");
            false
        }
    }
}

async fn draw_all(session: &Session, open: &mut OpenUntil) -> Result<bool, StoreError> {
    let first = session
        .store
        .read(|tx| tx.meta(MetaKey::CallLogSince))
        .await?
        .is_none();
    if first {
        let since = u64::from(now().get()).to_be_bytes().to_vec();
        session
            .store
            .write_replayable(move |tx| tx.set_meta(MetaKey::CallLogSince, &since))
            .await?;
    }
    let rooms = session
        .store
        .read(|tx| {
            let mut rooms: BTreeSet<OwnedRoomId> =
                tx.rooms_with_call_events()?.into_iter().collect();
            rooms.extend(tx.rooms_in_call_log()?);
            Ok(rooms)
        })
        .await?;
    open.clear();
    draw_rooms(session, rooms, open).await
}

/// Draws the calls of `rooms` anew. Returns whether the log reads
/// differently.
async fn draw_rooms(
    session: &Session,
    rooms: BTreeSet<OwnedRoomId>,
    open: &mut OpenUntil,
) -> Result<bool, StoreError> {
    if rooms.is_empty() {
        return Ok(false);
    }
    let Some(own_user_id) = session.net.meta().map(|meta| meta.user_id.clone()) else {
        return Ok(false);
    };
    let at = now();
    let drawn = session
        .store
        .read(move |tx| {
            let account = AccountView::read(tx, &own_user_id)?;
            rooms
                .into_iter()
                .map(|room_id| {
                    let calls = room_calls(tx, &room_id, &own_user_id, &account, at)?;
                    Ok((room_id, calls))
                })
                .collect::<Result<Vec<_>, StoreError>>()
        })
        .await?;
    for (room_id, calls) in &drawn {
        match calls.open_until {
            Some(until) => open.insert(room_id.clone(), until),
            None => open.remove(room_id),
        };
    }
    session
        .store
        .write_replayable(move |tx| {
            let mut changed = false;
            for (room_id, calls) in &drawn {
                changed |= tx.replace_room_calls(room_id, &calls.rows)?;
            }
            Ok(changed)
        })
        .await
}

/// A room's calls as the log lists them.
struct DrawnCalls {
    rows: Vec<CallLogRow>,
    /// When the call still going on runs out if nothing comes to keep it
    /// going.
    open_until: Option<MilliSecondsSinceUnixEpoch>,
}

/// The calls of a room as of `at`, as its stored events of calls tell them
/// together with the call memberships sync brought only as state: a sync
/// that skips events of a room brings just the latest of each membership,
/// and without those a call whose last leaves were skipped would never end.
/// A call nobody keeps going ends when its memberships, or the notifications
/// of a call nobody joined, run out.
fn room_calls(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    own_user_id: &UserId,
    account: &AccountView,
    at: MilliSecondsSinceUnixEpoch,
) -> Result<DrawnCalls, StoreError> {
    let stored = tx.call_events(room_id)?;
    let stored_ids: HashSet<&EventId> = stored.iter().map(|event| &*event.event_id).collect();
    let as_state = tx.call_state_events(room_id)?;
    let events: Vec<Value> = stored
        .iter()
        .filter_map(|event| effective_raw(event).deserialize_as_unchecked().ok())
        .chain(
            as_state
                .iter()
                .filter(|(event_id, _)| !stored_ids.contains(&**event_id))
                .filter_map(|(_, raw)| raw.deserialize_as_unchecked().ok()),
        )
        .collect();
    if events.is_empty() {
        return Ok(DrawnCalls {
            rows: Vec::new(),
            open_until: None,
        });
    }
    let power_levels = match tx.room(room_id)? {
        Some(_) => Some(state::power_levels(tx, room_id)?),
        None => None,
    };
    let direct = account.direct_targets(room_id).is_some();
    let calls = room_calls_of(&events);
    let open_until = calls.open_until.filter(|until| *until > at);
    let ran_out = calls.open_until.filter(|until| *until <= at);
    let rows = calls
        .sessions
        .into_iter()
        .map(|mut session| {
            if let Some(ran_out) = ran_out.filter(|_| session.is_open) {
                session.is_open = false;
                session.ended_at.get_or_insert(ran_out);
            }
            let outcome = session.outcome(own_user_id, power_levels.as_ref(), direct);
            log_row(room_id, own_user_id, session, outcome)
        })
        .collect();
    Ok(DrawnCalls { rows, open_until })
}

fn log_row(
    room_id: &RoomId,
    own_user_id: &UserId,
    session: CallSession,
    outcome: CallOutcome,
) -> CallLogRow {
    let decliners = session.decliners(own_user_id).cloned().collect();
    CallLogRow {
        room_id: room_id.to_owned(),
        anchor: session.anchor,
        started_at: session.started_at,
        ended_at: session.ended_at,
        started_by: session.started_by,
        intent: session.intent.map(|intent| match intent {
            CallIntent::Audio => CallLogIntent::Audio,
            CallIntent::Video => CallLogIntent::Video,
        }),
        outcome: match outcome {
            CallOutcome::Ended => CallLogOutcome::Ended,
            CallOutcome::Missed => CallLogOutcome::Missed,
            CallOutcome::DeclinedByUser => CallLogOutcome::Declined,
            CallOutcome::DeclinedByOthers => CallLogOutcome::DeclinedByOthers,
            CallOutcome::NoAnswer => CallLogOutcome::NoAnswer,
        },
        is_open: session.is_open,
        participants: session.participants,
        decliners,
        hidden: false,
        seen: false,
    }
}

async fn tell(account: &Account, session: &Session) {
    match unseen_missed(session).await {
        Ok(unseen_missed) => {
            crate::crypto::pause::at(COUNTED_MISSED_CALLS).await;
            account.emit(AccountEvent::CallLogChanged(CallLogChangedData {
                unseen_missed,
            }));
        }
        Err(error) => eprintln!("meteor: counting missed calls failed: {error}"),
    }
}

async fn unseen_missed(session: &Session) -> Result<u64, StoreError> {
    session
        .store
        .read(|tx| {
            let since = tx
                .meta(MetaKey::CallLogSince)?
                .and_then(|bytes| <[u8; 8]>::try_from(bytes).ok())
                .map(u64::from_be_bytes)
                .and_then(UInt::new)
                .map(MilliSecondsSinceUnixEpoch);
            match since {
                Some(since) => tx.unseen_missed_calls(since),
                None => Ok(0),
            }
        })
        .await
}

/// A page of the call log after `before`, of missed calls only if
/// `missed_only`, and of the rooms or people whose name holds `query`.
pub async fn call_log(
    account: &Arc<Account>,
    before: Option<CallLogPositionData>,
    limit: u32,
    missed_only: bool,
    query: Option<String>,
) -> Result<CallLogPageData, HubError> {
    let session = session_of(account)?;
    let own_user_id = own_user(&session)?;
    let before = before
        .map(|position| -> Result<CallLogPosition, HubError> {
            Ok(CallLogPosition {
                started_at: MilliSecondsSinceUnixEpoch(
                    UInt::new(position.started_at_millis).unwrap_or(UInt::MAX),
                ),
                room_id: parse_room(&position.room_id)?,
                anchor: EventId::parse(&position.event_id)
                    .map_err(|error| HubError::invalid(format!("Invalid event id: {error}")))?,
            })
        })
        .transpose()?;
    let query = query
        .map(|query| query.trim().to_owned())
        .filter(|query| !query.is_empty());
    let matching = query.as_ref().map(|query| rooms_named(&session, query));
    let limit = limit.clamp(1, MAX_PAGE);
    let page = session
        .store
        .read(move |tx| {
            let matching = match (matching, &query) {
                (Some(rooms), Some(query)) => {
                    let people = tx
                        .room_mates(query, SEARCHED_PEOPLE)?
                        .into_iter()
                        .map(|mate| mate.user_id)
                        .collect();
                    Some((rooms, people))
                }
                _ => None,
            };
            let filter = CallLogFilter {
                missed_only,
                matching,
            };
            let mut rows = tx.call_log_page(before.as_ref(), limit + 1, &filter)?;
            let has_more = rows.len() > limit as usize;
            rows.truncate(limit as usize);
            let entries = rows
                .into_iter()
                .map(|row| entry_data(tx, row, &own_user_id))
                .collect::<Result<_, StoreError>>()?;
            Ok(CallLogPageData { entries, has_more })
        })
        .await
        .map_err(store_failure)?;
    Ok(page)
}

/// The rooms whose name in the room list holds `query`, in any case.
fn rooms_named(session: &Session, query: &str) -> Vec<OwnedRoomId> {
    let query = query.to_lowercase();
    session
        .rooms
        .snapshot()
        .rows
        .iter()
        .filter(|row| {
            serde_json::from_slice::<Value>(&row.encoded)
                .ok()
                .and_then(|summary| summary.get("name")?.as_str().map(str::to_lowercase))
                .is_some_and(|name| name.contains(&query))
        })
        .map(|row| row.room_id.clone())
        .collect()
}

fn entry_data(
    tx: &ReadTx<'_>,
    row: CallLogRow,
    own_user_id: &UserId,
) -> Result<CallLogEntryData, StoreError> {
    let participant = |user_id: &OwnedUserId| -> Result<ChatCallParticipantData, StoreError> {
        let member = tx.member(&row.room_id, user_id)?;
        Ok(ChatCallParticipantData {
            user_id: user_id.to_string(),
            name: member
                .as_ref()
                .and_then(|member| member.display_name.clone())
                .unwrap_or_else(|| user_id.localpart().to_owned()),
            avatar_url: member
                .and_then(|member| member.avatar)
                .map(|avatar| avatar.to_string()),
            is_me: user_id == own_user_id,
        })
    };
    let call = ChatCallData {
        intent: row.intent.map(|intent| match intent {
            CallLogIntent::Audio => CallIntentData::Audio,
            CallLogIntent::Video => CallIntentData::Video,
        }),
        outcome: match row.outcome {
            CallLogOutcome::Ended => ChatCallOutcomeData::Ended,
            CallLogOutcome::Missed => ChatCallOutcomeData::Missed,
            CallLogOutcome::Declined => ChatCallOutcomeData::Declined,
            CallLogOutcome::DeclinedByOthers => ChatCallOutcomeData::DeclinedByOthers,
            CallLogOutcome::NoAnswer => ChatCallOutcomeData::NoAnswer,
        },
        is_outgoing: row.started_by == own_user_id,
        is_open: row.is_open,
        started_at_millis: row.started_at.get().into(),
        ended_at_millis: row.ended_at.map(|ended_at| ended_at.get().into()),
        participants: row
            .participants
            .iter()
            .map(participant)
            .collect::<Result<_, _>>()?,
        decliners: row
            .decliners
            .iter()
            .map(participant)
            .collect::<Result<_, _>>()?,
    };
    Ok(CallLogEntryData {
        room_id: row.room_id.to_string(),
        event_id: row.anchor.to_string(),
        call,
    })
}

/// Takes a call out of the log on this device.
pub async fn hide_call_log_entry(
    account: &Arc<Account>,
    room_id: &str,
    event_id: &str,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = parse_room(room_id)?;
    let anchor = EventId::parse(event_id)
        .map_err(|error| HubError::invalid(format!("Invalid event id: {error}")))?;
    let hidden = session
        .store
        .write_durable(move |tx| tx.hide_call(&room_id, &anchor))
        .await
        .map_err(store_failure)?;
    if hidden {
        session.call_log.marked();
    }
    Ok(())
}

/// The user saw the missed calls there are.
pub async fn mark_missed_calls_seen(account: &Arc<Account>) -> Result<(), HubError> {
    let session = session_of(account)?;
    let marked = session
        .store
        .write_durable(|tx| tx.mark_missed_calls_seen())
        .await
        .map_err(store_failure)?;
    if marked {
        session.call_log.marked();
    }
    Ok(())
}

/// How many missed calls the user has not seen.
pub async fn unseen_missed_calls(account: &Arc<Account>) -> Result<u64, HubError> {
    let session = session_of(account)?;
    unseen_missed(&session).await.map_err(store_failure)
}

#[cfg(test)]
#[path = "call_log_tests.rs"]
mod tests;
