//! Requests the workload behind the fixture can't leave behind: acting on a
//! local echo, and sends the SDK gave up on.

use super::{RoomQueue, failure_of, import_acting_row, target_of};
use crate::import::legacy::LegacyDependent;
use crate::import::sdk_types::DependentQueuedRequestKind;
use crate::send::{SendFailure, Target};
use matrix_sdk_base::store::{QueueWedgeError, SentRequestKey};
use meteor_store::{SendDependencyKind, SendKind};
use ruma::{
    OwnedRoomId, OwnedTransactionId, events::AnyMessageLikeEventContent, owned_device_id,
    owned_event_id, owned_user_id,
};
use serde_json::json;
use std::collections::BTreeMap;

const PARENT: &str = "parent-txn";
const OWN: &str = "own-txn";

fn room() -> OwnedRoomId {
    match "!room:localhost".try_into() {
        Ok(room) => room,
        Err(error) => panic!("{error}"),
    }
}

fn dependent(parent_key: Option<Vec<u8>>) -> LegacyDependent {
    LegacyDependent {
        parent: PARENT.to_owned(),
        own: OWN.to_owned(),
        parent_key,
        content: Vec::new(),
        created_at: Some(1_000),
    }
}

fn sent_parent() -> Vec<u8> {
    let content = AnyMessageLikeEventContent::RoomMessage(
        ruma::events::room::message::RoomMessageEventContent::text_plain("sent"),
    );
    let key = SentRequestKey::Event {
        event_id: owned_event_id!("$sent:localhost"),
        event: ruma::serde::Raw::new(&content)
            .map(|raw| raw.cast_unchecked())
            .unwrap_or_else(|error| panic!("{error}")),
        event_type: "m.room.message".to_owned(),
    };
    serde_json::to_vec(&key).unwrap_or_else(|error| panic!("{error}"))
}

fn payload_text(queue: &RoomQueue) -> String {
    String::from_utf8_lossy(&queue.rows[0].payload).into_owned()
}

#[test]
fn a_reaction_to_an_unsent_message_waits_for_it() {
    let mut queue = RoomQueue::default();
    let kind = DependentQueuedRequestKind::ReactEvent {
        key: "+1".to_owned(),
    };

    import_acting_row(&room(), &mut queue, &dependent(None), kind);

    assert_eq!(queue.rows.len(), 1);
    assert_eq!(queue.rows[0].kind, SendKind::Reaction);
    let parent = OwnedTransactionId::from(PARENT);
    let own = OwnedTransactionId::from(OWN);
    assert_eq!(
        queue.dependencies,
        [(parent, own, SendDependencyKind::Event)]
    );
}

#[test]
fn a_reaction_to_a_message_that_went_out_names_its_event() {
    let mut queue = RoomQueue::default();
    let kind = DependentQueuedRequestKind::ReactEvent {
        key: "+1".to_owned(),
    };

    import_acting_row(&room(), &mut queue, &dependent(Some(sent_parent())), kind);

    assert!(queue.dependencies.is_empty());
    assert!(payload_text(&queue).contains("$sent:localhost"));
}

#[test]
fn a_parent_key_of_something_else_acts_on_nothing() {
    let unusable = serde_json::to_vec(&json!({ "not": "a key" }));
    let unusable = unusable.unwrap_or_else(|error| panic!("{error}"));
    assert!(target_of(&dependent(Some(unusable))).is_none());
    assert!(matches!(
        target_of(&dependent(None)),
        Some(Target::Pending(_))
    ));
}

/// The SDK stores wedge reasons with `rmp_serde::to_vec_named`.
fn stored(wedge: &QueueWedgeError) -> Vec<u8> {
    rmp_serde::to_vec_named(wedge).unwrap_or_else(|error| panic!("{error}"))
}

#[test]
fn what_the_sdk_gave_up_on_is_told_in_the_words_of_the_new_queue() {
    let failure = |wedge: QueueWedgeError| failure_of(Some(&stored(&wedge)));
    let user = || owned_user_id!("@someone:localhost");

    for encryption in [
        QueueWedgeError::CrossVerificationRequired,
        QueueWedgeError::InsecureDevices {
            user_device_map: BTreeMap::from([(user(), vec![owned_device_id!("DEVICE")])]),
        },
        QueueWedgeError::IdentityViolations {
            users: vec![user()],
        },
    ] {
        assert_eq!(failure(encryption), Some(SendFailure::Encryption));
    }
    assert_eq!(
        failure(QueueWedgeError::MissingMediaContent),
        Some(SendFailure::FileChanged)
    );
    assert_eq!(
        failure(QueueWedgeError::GenericApiError {
            msg: "refused".to_owned()
        }),
        Some(SendFailure::Refused)
    );
    assert_eq!(failure_of(None), None);
}

#[test]
fn a_reason_that_can_not_be_read_is_still_a_failure() {
    assert_eq!(failure_of(Some(b"\xc1")), Some(SendFailure::Refused));
}
