//! What a process needs to take over the call membership of one before it on
//! the same device that ended without leaving, as a crash or a kill does.
//!
//! Such a membership stays in the call until its delayed leave fires. A new
//! membership beside it would have a LiveKit identity of its own, and Element
//! Call hands a media key to the oldest membership of the device that sent
//! it, whatever member the key names: the media of the new one would find no
//! key there. Taking over the member instead keeps its identity, as a device
//! that loses its membership and joins again in the same process does. The
//! delayed leaves of the membership are kept here, so that the next process
//! can call them off before they end the membership it took over.

use crate::runtime::Session;
use meteor_store::{MetaKey, ReadTx, StoreError};
use ruma::{OwnedRoomId, RoomId};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// A sticky membership of this device and the delayed leaves that may still
/// end it: a leave handed to the JWT service is scheduled before the one it
/// replaces is cancelled, and both are kept meanwhile.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct Handover {
    pub(super) member_id: String,
    pub(super) delay_ids: Vec<String>,
}

type Handovers = BTreeMap<OwnedRoomId, Handover>;

fn handovers(tx: &ReadTx<'_>) -> Result<Handovers, StoreError> {
    let stored = tx.meta(MetaKey::CallHandovers)?;
    Ok(stored
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default())
}

/// The membership in `room_id` that the process before left, if it kept one.
pub(super) async fn left_behind(session: &Session, room_id: &RoomId) -> Option<Handover> {
    let room_id = room_id.to_owned();
    match session
        .store
        .read(move |tx| Ok(handovers(tx)?.remove(&room_id)))
        .await
    {
        Ok(handover) => handover,
        Err(error) => {
            eprintln!("meteor: reading the call membership to take over failed: {error}");
            None
        }
    }
}

/// Keeps `handover` as the membership in `room_id`, or forgets it for `None`.
pub(super) async fn keep(session: &Session, room_id: &RoomId, handover: Option<Handover>) {
    let room_id = room_id.to_owned();
    let kept = session
        .store
        .write_replayable(move |tx| {
            let mut all = handovers(tx)?;
            let changed = match handover {
                Some(handover) => all.insert(room_id, handover.clone()) != Some(handover),
                None => all.remove(&room_id).is_some(),
            };
            if !changed {
                return Ok(());
            }
            if all.is_empty() {
                return tx.remove_meta(MetaKey::CallHandovers);
            }
            match serde_json::to_vec(&all) {
                Ok(bytes) => tx.set_meta(MetaKey::CallHandovers, &bytes),
                Err(error) => {
                    eprintln!("meteor: keeping the call membership failed: {error}");
                    Ok(())
                }
            }
        })
        .await;
    if let Err(error) = kept {
        eprintln!("meteor: keeping the call membership failed: {error}");
    }
}
