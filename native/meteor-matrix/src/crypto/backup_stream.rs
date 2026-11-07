//! Reading the keys of a room out of a backup's answer while it arrives, as a
//! room can hold more keys than a device can keep in memory at once.

use bytes::Bytes;
use ruma::{api::client::backup::KeyBackupData, serde::Raw};
use serde::{
    Deserializer,
    de::{DeserializeSeed, Error, IgnoredAny, MapAccess, Visitor},
};
use std::{
    collections::BTreeMap,
    fmt,
    io::{BufReader, Read},
};
use tokio::sync::mpsc;

/// Bounds what one import holds in memory and in one store transaction. It
/// says nothing about how many keys a room can have.
pub(super) const ROOM_KEYS_PER_IMPORT: usize = 500;

pub(super) type BackedUpSessions = BTreeMap<String, Raw<KeyBackupData>>;

/// What arrives over the network, for the thread that parses it.
pub(super) struct Chunks {
    chunks: mpsc::Receiver<Bytes>,
    current: Bytes,
}

impl Chunks {
    pub(super) fn new(chunks: mpsc::Receiver<Bytes>) -> Self {
        Self {
            chunks,
            current: Bytes::new(),
        }
    }
}

impl Read for Chunks {
    fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
        while self.current.is_empty() {
            match self.chunks.blocking_recv() {
                Some(chunk) => self.current = chunk,
                None => return Ok(0),
            }
        }
        let length = buffer.len().min(self.current.len());
        let taken = self.current.split_to(length);
        buffer[..length].copy_from_slice(&taken);
        Ok(length)
    }
}

/// Goes through an answer of `/room_keys/keys/{roomId}` and hands on its
/// sessions batch by batch. Blocks, also for whoever takes the batches.
pub(super) fn read_sessions(
    answer: impl Read,
    batches: &mpsc::Sender<BackedUpSessions>,
) -> serde_json::Result<()> {
    serde_json::Deserializer::from_reader(BufReader::new(answer))
        .deserialize_map(RoomAnswer { batches })
}

struct RoomAnswer<'a> {
    batches: &'a mpsc::Sender<BackedUpSessions>,
}

impl<'de> Visitor<'de> for RoomAnswer<'_> {
    type Value = ();

    fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("the room keys of a backup")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<(), A::Error> {
        while let Some(field) = map.next_key::<String>()? {
            if field == "sessions" {
                map.next_value_seed(Sessions {
                    batches: self.batches,
                })?;
            } else {
                map.next_value::<IgnoredAny>()?;
            }
        }
        Ok(())
    }
}

struct Sessions<'a> {
    batches: &'a mpsc::Sender<BackedUpSessions>,
}

impl<'de> DeserializeSeed<'de> for Sessions<'_> {
    type Value = ();

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<(), D::Error> {
        deserializer.deserialize_map(self)
    }
}

impl<'de> Visitor<'de> for Sessions<'_> {
    type Value = ();

    fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("sessions by their ID")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<(), A::Error> {
        let mut batch = BackedUpSessions::new();
        while let Some((session_id, key)) = map.next_entry()? {
            batch.insert(session_id, key);
            if batch.len() >= ROOM_KEYS_PER_IMPORT {
                hand_on(self.batches, std::mem::take(&mut batch))?;
            }
        }
        if !batch.is_empty() {
            hand_on(self.batches, batch)?;
        }
        Ok(())
    }
}

fn hand_on<E: Error>(
    batches: &mpsc::Sender<BackedUpSessions>,
    batch: BackedUpSessions,
) -> Result<(), E> {
    batches
        .blocking_send(batch)
        .map_err(|_| E::custom("nobody takes the keys any more"))
}

#[cfg(test)]
#[path = "backup_stream_tests.rs"]
mod tests;
