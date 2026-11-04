//! The "Send read receipts" setting: whether reading a room tells its other
//! members with a public `m.read` receipt or only the user's own devices with
//! `m.read.private`. The `m.fully_read` marker is unaffected either way.

use matrix_sdk::ruma::api::client::receipt::create_receipt::v3::ReceiptType;
use std::sync::atomic::{AtomicBool, Ordering};

/// Set from Dart's settings before a session is restored, and again
/// whenever the user flips the switch. A device setting, not an account's,
/// so it stays process-wide.
static SENDS_PUBLIC: AtomicBool = AtomicBool::new(true);

pub fn set_send_read_receipts(send: bool) {
    SENDS_PUBLIC.store(send, Ordering::Release);
}

/// The receipt that marks an event as read under the current setting.
pub(in crate::client) fn read_receipt_type() -> ReceiptType {
    read_receipt_type_for(SENDS_PUBLIC.load(Ordering::Acquire))
}

fn read_receipt_type_for(sends_public: bool) -> ReceiptType {
    if sends_public {
        ReceiptType::Read
    } else {
        ReceiptType::ReadPrivate
    }
}

#[cfg(test)]
#[path = "read_receipt_privacy_live_tests.rs"]
mod live_tests;

#[cfg(test)]
mod tests {
    use super::read_receipt_type_for;
    use matrix_sdk::ruma::api::client::receipt::create_receipt::v3::ReceiptType;

    #[test]
    fn only_the_switched_on_setting_sends_public_receipts() {
        assert_eq!(read_receipt_type_for(true), ReceiptType::Read);
        assert_eq!(read_receipt_type_for(false), ReceiptType::ReadPrivate);
    }
}
