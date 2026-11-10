//! The done of the other side of an emoji verification that gets here
//! before its MAC. The other side sends both once it took in ours, and
//! nothing keeps their order on the way, but the machine drops a done while
//! its SAS still waits for the MAC, and the flow would wait for a done then
//! until it timed out. So such a done waits here, out of the machine, until
//! the machine took in the MAC.
//!
//! Only a plain to-device done can wait: an encrypted one reaches the machine
//! before anything can look at it. The machine sends the steps unencrypted,
//! and so does every client that does them through it.

use matrix_sdk_common::deserialized_responses::ProcessedToDeviceEvent;
use matrix_sdk_crypto::{OlmMachine, Sas};
use ruma::{
    OwnedUserId,
    events::{AnyMessageLikeEvent, AnyToDeviceEvent},
    serde::Raw,
};
use serde::Deserialize;
use std::collections::HashSet;

const DONE: &str = "m.key.verification.done";
const MAC: &str = "m.key.verification.mac";

type FlowKey = (OwnedUserId, String);

/// What waits, and which SAS took in a MAC already. Kept under the lock
/// events go into the machine with.
#[derive(Default)]
pub(super) struct EarlyDones {
    macs_taken: HashSet<FlowKey>,
    to_device: Vec<(FlowKey, Raw<AnyToDeviceEvent>)>,
    room: Vec<(FlowKey, AnyMessageLikeEvent)>,
}

#[derive(Deserialize)]
struct ToDeviceStep {
    #[serde(rename = "type")]
    event_type: String,
    sender: OwnedUserId,
    content: ToDeviceStepContent,
}

#[derive(Deserialize)]
struct ToDeviceStepContent {
    transaction_id: Option<String>,
}

fn to_device_step(raw: &Raw<AnyToDeviceEvent>) -> Option<(String, FlowKey)> {
    let step = raw.deserialize_as_unchecked::<ToDeviceStep>().ok()?;
    let flow_id = step.content.transaction_id?;
    Some((step.event_type, (step.sender, flow_id)))
}

fn room_step(event: &AnyMessageLikeEvent) -> Option<(&'static str, FlowKey)> {
    let (event_type, flow_id) = match event {
        AnyMessageLikeEvent::KeyVerificationDone(done) => {
            (DONE, &done.as_original()?.content.relates_to.event_id)
        }
        AnyMessageLikeEvent::KeyVerificationMac(mac) => {
            (MAC, &mac.as_original()?.content.relates_to.event_id)
        }
        _ => return None,
    };
    Some((event_type, (event.sender().to_owned(), flow_id.to_string())))
}

fn sas_of(machine: &OlmMachine, (user, flow_id): &FlowKey) -> Option<Box<Sas>> {
    machine.get_verification(user, flow_id)?.sas_v1()
}

fn is_going_on(sas: &Sas) -> bool {
    !sas.is_done() && !sas.is_cancelled()
}

impl EarlyDones {
    /// Takes the dones out of `events` that came before their MAC. One that
    /// follows its MAC in `events` goes in right after it.
    pub(super) fn hold_to_device(
        &mut self,
        machine: &OlmMachine,
        events: &mut Vec<Raw<AnyToDeviceEvent>>,
    ) {
        self.forget_ended(machine);
        let mut macs_ahead = HashSet::new();
        events.retain(|raw| match to_device_step(raw) {
            Some((event_type, flow)) if event_type == MAC => {
                macs_ahead.insert(flow);
                true
            }
            Some((event_type, flow))
                if event_type == DONE
                    && !macs_ahead.contains(&flow)
                    && self.waits(machine, &flow) =>
            {
                self.to_device.push((flow, raw.clone()));
                false
            }
            _ => true,
        });
    }

    /// Notes the MACs among what the machine took in, and hands back the
    /// dones that waited for them.
    pub(super) fn took_in_to_device(
        &mut self,
        machine: &OlmMachine,
        taken_in: &[ProcessedToDeviceEvent],
    ) -> Vec<Raw<AnyToDeviceEvent>> {
        for event in taken_in {
            let raw = match event {
                ProcessedToDeviceEvent::PlainText(raw)
                | ProcessedToDeviceEvent::Decrypted { raw, .. } => raw,
                _ => continue,
            };
            if let Some((event_type, flow)) = to_device_step(raw)
                && event_type == MAC
            {
                self.mac_taken(machine, flow);
            }
        }
        let (released, waiting) = std::mem::take(&mut self.to_device)
            .into_iter()
            .partition(|(flow, _)| self.macs_taken.contains(flow));
        self.to_device = waiting;
        released.into_iter().map(|(_, raw)| raw).collect()
    }

    /// Keeps `event` if it is a done that came before its MAC.
    pub(super) fn holds_room(&mut self, machine: &OlmMachine, event: &AnyMessageLikeEvent) -> bool {
        self.forget_ended(machine);
        match room_step(event) {
            Some((DONE, flow)) if self.waits(machine, &flow) => {
                self.room.push((flow, event.clone()));
                true
            }
            _ => false,
        }
    }

    /// Notes `event` if it is a MAC the machine took in, and hands back the
    /// dones that waited for it.
    pub(super) fn took_in_room(
        &mut self,
        machine: &OlmMachine,
        event: &AnyMessageLikeEvent,
    ) -> Vec<AnyMessageLikeEvent> {
        let Some((MAC, flow)) = room_step(event) else {
            return Vec::new();
        };
        self.mac_taken(machine, flow);
        let (released, waiting) = std::mem::take(&mut self.room)
            .into_iter()
            .partition(|(flow, _)| self.macs_taken.contains(flow));
        self.room = waiting;
        released.into_iter().map(|(_, event)| event).collect()
    }

    /// A MAC that does not fit cancels the SAS, which leaves nothing for its
    /// done to go into.
    fn mac_taken(&mut self, machine: &OlmMachine, flow: FlowKey) {
        if sas_of(machine, &flow).is_some_and(|sas| is_going_on(&sas)) {
            self.macs_taken.insert(flow);
        }
    }

    /// Whether the SAS of `flow` would drop its done: this side confirmed,
    /// which is what has the other side send its MAC and done, and the MAC
    /// is not in yet. A done before this side confirmed is no step the
    /// other side could take, and goes in for the flow to cancel.
    fn waits(&self, machine: &OlmMachine, flow: &FlowKey) -> bool {
        !self.macs_taken.contains(flow)
            && sas_of(machine, flow).is_some_and(|sas| sas.have_we_confirmed() && is_going_on(&sas))
    }

    fn forget_ended(&mut self, machine: &OlmMachine) {
        let going_on = |flow: &FlowKey| sas_of(machine, flow).is_some_and(|sas| is_going_on(&sas));
        self.macs_taken.retain(|flow| going_on(flow));
        self.to_device.retain(|(flow, _)| going_on(flow));
        self.room.retain(|(flow, _)| going_on(flow));
    }
}
