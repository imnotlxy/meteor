//! Verification events that a process other than the app took in, kept for
//! the app: the notification process takes in every to-device message waiting
//! on the server, the server sends none of them again, and only the app has
//! anyone to show a verification to.
//!
//! They wait in the crypto store, in the order they came. The process that
//! took them in writes them in the transaction that saves the to-device token
//! and the Olm changes of their sync, see
//! [`OlmStore::hold_sync_saves`](meteor_crypto_store::OlmStore::hold_sync_saves),
//! so a crash leaves either all of a sync or nothing of it. The app takes
//! them in before its next request, see
//! [`CryptoDriver::receive_handed_over`](super::CryptoDriver::receive_handed_over).
//!
//! The machine takes a request in only from a device it has the keys of, and
//! says nothing about one it passed over. So before the app's machine gets
//! them, the app asks the server for every sending device it does not know,
//! see [`senders_to_know`]. Until the server answered, they keep waiting, and
//! what comes for their flows meanwhile joins them, see [`joined`]: a cancel
//! must not get to the machine ahead of the request it ends.
//!
//! An event that came encrypted waits as what it decrypted to, which the
//! machine gives as an event in the clear: its Olm message can't be decrypted
//! a second time, and the machine takes a verification event in the clear
//! for what it says.

use super::verification::VERIFICATION_LIFETIME;
use matrix_sdk_common::deserialized_responses::ProcessedToDeviceEvent;
use ruma::{OwnedDeviceId, OwnedUserId, events::AnyToDeviceEvent, serde::Raw};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeSet;

pub(super) const HANDED_OVER: &str = "meteor.handed-over-verifications";
pub(super) const SENT_TO_THE_APP: &str = "meteor.verifications-sent-to-the-app";
const VERIFICATION_PREFIX: &str = "m.key.verification.";
const CANCEL: &str = "m.key.verification.cancel";

#[derive(Serialize, Deserialize)]
struct Waiting {
    /// By the store's time of day, in milliseconds.
    received_at: u64,
    event: Raw<AnyToDeviceEvent>,
}

impl Waiting {
    /// A request is void once it is as old as the spec lets one get, and
    /// every other step belongs to a request no younger than itself.
    fn can_still_matter(&self, now: u64) -> bool {
        now.saturating_sub(self.received_at) < VERIFICATION_LIFETIME.as_millis() as u64
    }
}

pub(super) fn is_verification(event: &Raw<AnyToDeviceEvent>) -> bool {
    event
        .get_field::<String>("type")
        .ok()
        .flatten()
        .is_some_and(|event_type| event_type.starts_with(VERIFICATION_PREFIX))
}

/// By what the JSON says, as a server may write an event out anew each time.
fn same(left: &Raw<AnyToDeviceEvent>, right: &Raw<AnyToDeviceEvent>) -> bool {
    let value = |event: &Raw<AnyToDeviceEvent>| event.deserialize_as_unchecked::<Value>().ok();
    match (value(left), value(right)) {
        (Some(left), Some(right)) => left == right,
        _ => left.json().get() == right.json().get(),
    }
}

/// The verification events among what the machine made of `given`, as the
/// app's machine is to get them. The machine also tells of requests it let
/// time out, in events of its own making that look like they were sent in
/// the clear, and those are nothing the app's machine knows of.
pub(super) fn verification_events(
    given: &[Raw<AnyToDeviceEvent>],
    processed: &[ProcessedToDeviceEvent],
) -> Vec<Raw<AnyToDeviceEvent>> {
    processed
        .iter()
        .filter_map(|event| match event {
            ProcessedToDeviceEvent::Decrypted { raw, .. } if is_verification(raw) => {
                Some(raw.clone())
            }
            ProcessedToDeviceEvent::PlainText(raw)
                if is_verification(raw) && given.iter().any(|given| same(given, raw)) =>
            {
                Some(raw.clone())
            }
            _ => None,
        })
        .collect()
}

fn read(stored: Option<&[u8]>) -> Vec<Waiting> {
    let Some(stored) = stored else {
        return Vec::new();
    };
    match serde_json::from_slice(stored) {
        Ok(waiting) => waiting,
        Err(error) => {
            eprintln!("meteor: dropping unreadable handed-over verification events: {error}");
            Vec::new()
        }
    }
}

/// What waits once `fresh` came at `now`: an event the server sent a second
/// time waits once, and one that can no longer matter waits no more.
pub(super) fn appended(
    stored: Option<Vec<u8>>,
    fresh: Vec<Raw<AnyToDeviceEvent>>,
    now: u64,
) -> Result<Option<Vec<u8>>, serde_json::Error> {
    let mut waiting = read(stored.as_deref());
    waiting.retain(|waiting| waiting.can_still_matter(now));
    for event in fresh {
        if waiting.iter().all(|waiting| !same(&waiting.event, &event)) {
            waiting.push(Waiting {
                received_at: now,
                event,
            });
        }
    }
    match waiting.is_empty() {
        true => Ok(None),
        false => serde_json::to_vec(&waiting).map(Some),
    }
}

/// What the app keeps of a batch the server sent it: the steps that came in
/// the clear. A server that takes a request as acknowledging what its
/// position was given out with, whatever its `since`, as Continuwuity does,
/// holds them until the next request of the app is answered, a whole long
/// poll later, and sends them again to whoever asks meanwhile without that
/// position: the notification process, or the app itself once its position
/// was reset or not saved before it died. An Olm message the app took in
/// fails to decrypt a second time, a step in the clear does not. Each batch
/// is acknowledged by the request after it, so only the last one with
/// to-device messages can come again.
pub(super) fn sent_to_the_app(
    given: &[Raw<AnyToDeviceEvent>],
) -> Result<Option<Vec<u8>>, serde_json::Error> {
    let steps: Vec<_> = given
        .iter()
        .filter(|event| is_verification(event))
        .collect();
    match steps.is_empty() {
        true => Ok(None),
        false => serde_json::to_vec(&steps).map(Some),
    }
}

/// `events` but for the steps the server sent to the app already, which the
/// app took in.
pub(super) fn not_sent_to_the_app(
    events: Vec<Raw<AnyToDeviceEvent>>,
    sent: Option<&[u8]>,
) -> Vec<Raw<AnyToDeviceEvent>> {
    let Some(sent) = sent else {
        return events;
    };
    let sent: Vec<Raw<AnyToDeviceEvent>> = match serde_json::from_slice(sent) {
        Ok(sent) => sent,
        Err(error) => {
            eprintln!("meteor: ignoring unreadable verification events sent to the app: {error}");
            return events;
        }
    };
    events
        .into_iter()
        .filter(|event| sent.iter().all(|sent| !same(sent, event)))
        .collect()
}

/// What of a step tells whose flow it belongs to and which device sent it.
#[derive(Deserialize)]
struct Step {
    #[serde(rename = "type")]
    kind: String,
    sender: OwnedUserId,
    content: StepContent,
}

#[derive(Deserialize)]
struct StepContent {
    transaction_id: Option<String>,
    /// There in the steps the machine wants to know the sending device for.
    from_device: Option<OwnedDeviceId>,
}

fn steps(events: &[Raw<AnyToDeviceEvent>]) -> Vec<Step> {
    let steps = events
        .iter()
        .map(|event| event.deserialize_as_unchecked::<Step>());
    steps.filter_map(Result::ok).collect()
}

/// The devices the machine has to have the keys of to take `events` in. A
/// flow that `events` cancel needs none: it is over either way.
pub(super) fn senders_to_know(
    events: &[Raw<AnyToDeviceEvent>],
) -> BTreeSet<(OwnedUserId, OwnedDeviceId)> {
    let steps = steps(events);
    let cancelled: BTreeSet<_> = steps
        .iter()
        .filter(|step| step.kind == CANCEL)
        .filter_map(|step| Some((&step.sender, step.content.transaction_id.as_ref()?)))
        .collect();
    steps
        .iter()
        .filter(|step| match &step.content.transaction_id {
            Some(flow_id) => !cancelled.contains(&(&step.sender, flow_id)),
            None => true,
        })
        .filter_map(|step| Some((step.sender.clone(), step.content.from_device.clone()?)))
        .collect()
}

/// What waits once the app itself was sent `fresh` at `now`, while `stored`
/// was waiting for a device to be known: the steps of the flows that wait
/// join them, in the order they came. The app's machine took the others in.
/// What waited already waits no second time, which is how it is when the
/// app's machine is given what waits.
pub(super) fn joined(
    stored: Option<Vec<u8>>,
    fresh: Vec<Raw<AnyToDeviceEvent>>,
    now: u64,
) -> Result<Option<Vec<u8>>, serde_json::Error> {
    let Some(stored) = stored else {
        return Ok(None);
    };
    let waiting: Vec<_> = read(Some(&stored))
        .into_iter()
        .map(|waiting| waiting.event)
        .collect();
    let flows: BTreeSet<_> = steps(&waiting)
        .into_iter()
        .filter_map(|step| Some((step.sender, step.content.transaction_id?)))
        .collect();
    let of_a_waiting_flow = |event: &Raw<AnyToDeviceEvent>| {
        event.deserialize_as_unchecked::<Step>().is_ok_and(|step| {
            let flow_id = step.content.transaction_id;
            flow_id.is_some_and(|flow_id| flows.contains(&(step.sender, flow_id)))
        })
    };
    let fresh: Vec<_> = fresh.into_iter().filter(of_a_waiting_flow).collect();
    match fresh.is_empty() {
        true => Ok(Some(stored)),
        false => appended(Some(stored), fresh, now),
    }
}

/// The events of `stored` that can still matter at `now`, oldest first.
pub(super) fn still_mattering(stored: &[u8], now: u64) -> Vec<Raw<AnyToDeviceEvent>> {
    read(Some(stored))
        .into_iter()
        .filter(|waiting| waiting.can_still_matter(now))
        .map(|waiting| waiting.event)
        .collect()
}

#[cfg(test)]
#[path = "handover_tests.rs"]
mod tests;
