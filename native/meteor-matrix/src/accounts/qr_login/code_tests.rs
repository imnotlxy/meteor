//! MSC4388 codes against the bytes the proposal gives for them.

use super::{CodeError, Scanned, SequencedCode};
use matrix_sdk_crypto::vodozemac::Curve25519PublicKey;

const KEY: [u8; 32] = [
    0xd8, 0x86, 0x68, 0x6a, 0xb2, 0x19, 0x7b, 0x78, 0x0e, 0x30, 0x0a, 0x9d, 0x4a, 0x21, 0x47, 0x48,
    0x07, 0x00, 0xd7, 0x92, 0x9f, 0x39, 0xab, 0x31, 0xb9, 0xe5, 0x14, 0x37, 0x02, 0x48, 0xed, 0x6b,
];
const RENDEZVOUS_ID: &str = "e8da6355-550b-4a32-a193-1619d9830668";
const BASE_URL: &str = "https://matrix-client.matrix.org";

/// The proposal's example of a code an existing device shows, with the
/// unstable prefix.
const OF_AN_EXISTING_DEVICE: &[u8] = &[
    0x49, 0x4F, 0x5F, 0x45, 0x4C, 0x45, 0x4D, 0x45, 0x4E, 0x54, 0x5F, 0x4D, 0x53, 0x43, 0x34, 0x33,
    0x38, 0x38, 0x03, 0x01, 0xd8, 0x86, 0x68, 0x6a, 0xb2, 0x19, 0x7b, 0x78, 0x0e, 0x30, 0x0a, 0x9d,
    0x4a, 0x21, 0x47, 0x48, 0x07, 0x00, 0xd7, 0x92, 0x9f, 0x39, 0xab, 0x31, 0xb9, 0xe5, 0x14, 0x37,
    0x02, 0x48, 0xed, 0x6b, 0x24, 0x65, 0x38, 0x64, 0x61, 0x36, 0x33, 0x35, 0x35, 0x2D, 0x35, 0x35,
    0x30, 0x62, 0x2D, 0x34, 0x61, 0x33, 0x32, 0x2D, 0x61, 0x31, 0x39, 0x33, 0x2D, 0x31, 0x36, 0x31,
    0x39, 0x64, 0x39, 0x38, 0x33, 0x30, 0x36, 0x36, 0x38, 0x20, 0x68, 0x74, 0x74, 0x70, 0x73, 0x3A,
    0x2F, 0x2F, 0x6D, 0x61, 0x74, 0x72, 0x69, 0x78, 0x2D, 0x63, 0x6C, 0x69, 0x65, 0x6E, 0x74, 0x2E,
    0x6D, 0x61, 0x74, 0x72, 0x69, 0x78, 0x2E, 0x6F, 0x72, 0x67,
];

fn of_an_existing_device() -> SequencedCode {
    SequencedCode {
        from_new_device: false,
        public_key: Curve25519PublicKey::from_bytes(KEY),
        rendezvous_id: RENDEZVOUS_ID.to_owned(),
        base_url: BASE_URL.to_owned(),
    }
}

fn sequenced(bytes: &[u8]) -> SequencedCode {
    match Scanned::read(bytes) {
        Ok(Scanned::Sequenced(code)) => code,
        Ok(Scanned::Etag(_)) => panic!("read as a 2024 code"),
        Err(error) => panic!("{error}"),
    }
}

#[test]
fn the_code_of_the_proposal_is_read() {
    assert_eq!(sequenced(OF_AN_EXISTING_DEVICE), of_an_existing_device());
}

#[test]
fn a_code_is_written_as_the_proposal_has_it() {
    assert_eq!(
        of_an_existing_device().to_bytes().as_deref(),
        Ok(OF_AN_EXISTING_DEVICE)
    );
}

#[test]
fn the_intent_tells_which_device_shows_the_code() {
    let mut of_a_new_device = OF_AN_EXISTING_DEVICE.to_vec();
    of_a_new_device[19] = 0x00;

    let read = sequenced(&of_a_new_device);

    assert!(read.from_new_device);
    assert_eq!(read.to_bytes(), Ok(of_a_new_device));
}

#[test]
fn a_field_of_255_bytes_fits_and_a_longer_one_does_not() {
    let longest = SequencedCode {
        rendezvous_id: "s".repeat(255),
        base_url: format!("https://{}", "h".repeat(247)),
        ..of_an_existing_device()
    };
    let written = longest.to_bytes().unwrap_or_else(|error| panic!("{error}"));
    assert_eq!(sequenced(&written), longest);

    let session_too_long = SequencedCode {
        rendezvous_id: "s".repeat(256),
        ..of_an_existing_device()
    };
    assert_eq!(session_too_long.to_bytes(), Err(CodeError::FieldTooLong));
    let address_too_long = SequencedCode {
        base_url: format!("https://{}", "h".repeat(248)),
        ..of_an_existing_device()
    };
    assert_eq!(address_too_long.to_bytes(), Err(CodeError::FieldTooLong));
}

#[test]
fn a_code_with_two_bytes_for_a_length_is_not_read() {
    let mut code = OF_AN_EXISTING_DEVICE[..52].to_vec();
    for field in [RENDEZVOUS_ID, BASE_URL] {
        code.extend(u16::try_from(field.len()).unwrap_or_default().to_be_bytes());
        code.extend(field.as_bytes());
    }

    assert!(matches!(
        Scanned::read(&code),
        Err(CodeError::NotALoginCode)
    ));
}

#[test]
fn a_code_cut_short_or_of_another_kind_is_not_read() {
    for length in [18, 19, 20, 51, 52, 60, OF_AN_EXISTING_DEVICE.len() - 1] {
        assert!(Scanned::read(&OF_AN_EXISTING_DEVICE[..length]).is_err());
    }
    for (at, byte) in [(18, 0x02), (19, 0x02)] {
        let mut other = OF_AN_EXISTING_DEVICE.to_vec();
        other[at] = byte;
        assert!(Scanned::read(&other).is_err());
    }
}

#[test]
fn the_address_is_kept_as_it_is_spelled() {
    // The other device authenticates the bytes it wrote, not what a URL
    // parser makes of them.
    for spelled in ["https://matrix.example.org", "https://MATRIX.example.org/"] {
        let code = SequencedCode {
            base_url: spelled.to_owned(),
            ..of_an_existing_device()
        };
        let written = code.to_bytes().unwrap_or_else(|error| panic!("{error}"));
        assert_eq!(sequenced(&written).base_url, spelled);
    }
}
