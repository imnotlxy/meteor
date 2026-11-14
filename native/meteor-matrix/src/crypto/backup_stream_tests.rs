use super::*;
use serde_json::{Value, json};

fn key() -> Value {
    json!({
        "first_message_index": 0,
        "forwarded_count": 0,
        "is_verified": false,
        "session_data": { "ephemeral": "e", "ciphertext": "c", "mac": "m" },
    })
}

fn answer_with(sessions: usize) -> Vec<u8> {
    let sessions: serde_json::Map<String, Value> = (0..sessions)
        .map(|session| (format!("session{session}"), key()))
        .collect();
    json!({ "other": { "sessions": 1 }, "sessions": sessions })
        .to_string()
        .into_bytes()
}

/// The sizes of the batches, with no batch waiting for the one before.
fn batch_sizes(answer: &[u8]) -> (Vec<usize>, serde_json::Result<()>) {
    let (batches, mut taken) = mpsc::channel(1024);
    let read = read_sessions(answer, &batches);
    drop(batches);
    let mut sizes = Vec::new();
    while let Ok(batch) = taken.try_recv() {
        sizes.push(batch.len());
    }
    (sizes, read)
}

#[test]
fn sessions_come_in_batches_of_a_bounded_size() {
    let (sizes, read) = batch_sizes(&answer_with(ROOM_KEYS_PER_IMPORT * 2 + 1));

    assert!(read.is_ok(), "{read:?}");
    assert_eq!(sizes, [ROOM_KEYS_PER_IMPORT, ROOM_KEYS_PER_IMPORT, 1]);
}

#[test]
fn a_room_without_keys_makes_no_batch() {
    let (sizes, read) = batch_sizes(br#"{"sessions":{}}"#);

    assert!(read.is_ok(), "{read:?}");
    assert!(sizes.is_empty());
}

#[test]
fn an_answer_cut_off_keeps_the_batches_that_were_whole() {
    let answer = answer_with(ROOM_KEYS_PER_IMPORT + 5);

    let (sizes, read) = batch_sizes(&answer[..answer.len() - 100]);

    assert!(read.is_err());
    assert_eq!(sizes, [ROOM_KEYS_PER_IMPORT]);
}

#[test]
fn nobody_taking_the_batches_ends_the_reading() {
    let (batches, taken) = mpsc::channel(1);
    drop(taken);

    let read = read_sessions(&answer_with(ROOM_KEYS_PER_IMPORT)[..], &batches);

    assert!(read.is_err());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn chunks_read_as_one_answer_however_they_are_cut() {
    let answer = answer_with(3);
    let (sender, chunks) = mpsc::channel(answer.len());
    for byte in &answer {
        assert!(sender.try_send(Bytes::copy_from_slice(&[*byte])).is_ok());
    }
    drop(sender);

    let read = tokio::task::spawn_blocking(move || {
        let mut all = Vec::new();
        Chunks::new(chunks).read_to_end(&mut all).map(|_| all)
    })
    .await;

    assert!(matches!(read, Ok(Ok(all)) if all == answer));
}
