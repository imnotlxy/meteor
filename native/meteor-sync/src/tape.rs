//! Recorded runs of a connection. A tape holds everything that went into the
//! engine, so replaying it yields the same requests and batches every time.
//! Tests use tapes as input for whatever consumes batches, and a tape that
//! records the requests also pins down what the engine asked for.
//!
//! The format is JSON lines: a [`TapeHeader`], then one [`TapeEntry`] per
//! line. Response bodies are the bytes from the wire, not a parsed form, so
//! old tapes keep testing the parser too.

use crate::{
    Busy, Connection, Generation, Outgoing, Recovery, RequestInput, RequestToken, Stale,
    SubscriptionChange, SyncBatch, SyncFailure,
};
use ruma::{
    OwnedRoomId, OwnedUserId,
    api::{
        IncomingResponseExt, OutgoingRequestExt, SupportedVersions,
        auth_scheme::SendAccessToken,
        client::sync::sync_events::v5,
        error::{FromHttpResponseError, IntoHttpError},
    },
};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{borrow::Cow, collections::BTreeSet, fmt, time::Duration};

pub const TAPE_VERSION: u32 = 1;

/// Which connection a tape is of, and where it started.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TapeHeader {
    pub version: u32,
    pub connection: TapeConnection,
    pub pos: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum TapeConnection {
    Rooms {
        #[serde(rename = "userId")]
        user_id: OwnedUserId,
    },
    E2ee,
}

/// A request the way it goes over the wire.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct WireRequest {
    pub query: String,
    pub body: Value,
}

impl WireRequest {
    pub fn of(request: &v5::Request) -> Result<Self, IntoHttpError> {
        let versions = SupportedVersions {
            versions: BTreeSet::new(),
            features: BTreeSet::new(),
        };
        let http_request = request.clone().try_into_http_request::<Vec<u8>>(
            "http://tape.invalid",
            SendAccessToken::IfRequired("tape"),
            Cow::Owned(versions),
        )?;
        Ok(Self {
            query: http_request.uri().query().unwrap_or_default().to_owned(),
            body: serde_json::from_slice(http_request.body())?,
        })
    }
}

/// One thing that happened to a connection.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "entry", rename_all = "camelCase")]
pub enum TapeEntry {
    /// `sent` is checked on replay; `None` skips that.
    #[serde(rename_all = "camelCase")]
    Request {
        to_device_since: Option<String>,
        quiet_for_ms: u64,
        sent: Option<WireRequest>,
    },
    Response {
        body: Value,
    },
    Commit,
    Abandon,
    Failure {
        failure: SyncFailure,
    },
    Reachable,
    Cancel,
    Stop,
    #[serde(rename_all = "camelCase")]
    OpenRoom {
        room_id: OwnedRoomId,
    },
    #[serde(rename_all = "camelCase")]
    PinRooms {
        room_ids: BTreeSet<OwnedRoomId>,
    },
    /// The process died and came back with `pos` as the stored position.
    Restart {
        pos: Option<String>,
    },
}

impl TapeEntry {
    pub fn request(input: &RequestInput, outgoing: &Outgoing) -> Result<Self, IntoHttpError> {
        Ok(Self::Request {
            to_device_since: input.to_device_since.clone(),
            quiet_for_ms: u64::try_from(input.quiet_for.as_millis()).unwrap_or(u64::MAX),
            sent: Some(WireRequest::of(&outgoing.request)?),
        })
    }
}

/// What a replay gives back at each entry that yields something.
#[derive(Clone, Debug)]
pub enum ReplayStep {
    Request(WireRequest),
    Batch(Box<SyncBatch>),
    Recovery(Recovery),
    Subscriptions(SubscriptionChange),
}

#[derive(Debug)]
pub enum TapeError {
    Empty,
    UnsupportedVersion(u32),
    Line {
        line: usize,
        error: serde_json::Error,
    },
    /// An entry does not fit the exchange going on at that point.
    OutOfOrder {
        entry: usize,
    },
    Unencodable {
        entry: usize,
        error: IntoHttpError,
    },
    /// The recorded body does not parse as a sync response.
    Unreadable {
        entry: usize,
        error: FromHttpResponseError<ruma::api::error::Error>,
    },
    /// The engine now asks for something else than it did when recording.
    Diverged {
        entry: usize,
        recorded: Box<WireRequest>,
        replayed: Box<WireRequest>,
    },
}

impl fmt::Display for TapeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{self:?}")
    }
}

impl std::error::Error for TapeError {}

/// A recorded run of one connection.
#[derive(Clone, Debug, PartialEq)]
pub struct Tape {
    pub header: TapeHeader,
    pub entries: Vec<TapeEntry>,
}

impl Tape {
    pub fn new(connection: TapeConnection, pos: Option<String>) -> Self {
        Self {
            header: TapeHeader {
                version: TAPE_VERSION,
                connection,
                pos,
            },
            entries: Vec::new(),
        }
    }

    pub fn parse(text: &str) -> Result<Self, TapeError> {
        let mut lines = text
            .lines()
            .enumerate()
            .filter(|(_, line)| !line.is_empty());
        let (_, header) = lines.next().ok_or(TapeError::Empty)?;
        let header: TapeHeader =
            serde_json::from_str(header).map_err(|error| TapeError::Line { line: 1, error })?;
        if header.version != TAPE_VERSION {
            return Err(TapeError::UnsupportedVersion(header.version));
        }
        let entries = lines
            .map(|(index, line)| {
                serde_json::from_str(line).map_err(|error| TapeError::Line {
                    line: index + 1,
                    error,
                })
            })
            .collect::<Result<_, _>>()?;
        Ok(Self { header, entries })
    }

    pub fn to_lines(&self) -> Result<String, serde_json::Error> {
        let mut text = serde_json::to_string(&self.header)?;
        text.push('\n');
        for entry in &self.entries {
            text.push_str(&serde_json::to_string(entry)?);
            text.push('\n');
        }
        Ok(text)
    }

    fn connection(&self, pos: Option<String>, generation: Generation) -> Connection {
        match &self.header.connection {
            TapeConnection::Rooms { user_id } => Connection::rooms(user_id, pos, generation),
            TapeConnection::E2ee => Connection::e2ee(pos, generation),
        }
    }

    /// Runs the tape through a new connection.
    pub fn replay(&self) -> Result<Vec<ReplayStep>, TapeError> {
        let mut generation = Generation::default();
        let mut replay = Replay {
            connection: self.connection(self.header.pos.clone(), generation),
            token: None,
            batch: None,
            steps: Vec::new(),
        };
        for (entry, recorded) in self.entries.iter().enumerate() {
            if let TapeEntry::Restart { pos } = recorded {
                generation = generation.next();
                replay.connection = self.connection(pos.clone(), generation);
                replay.token = None;
                replay.batch = None;
            } else {
                replay.apply(entry, recorded)?;
            }
        }
        Ok(replay.steps)
    }
}

struct Replay {
    connection: Connection,
    token: Option<RequestToken>,
    batch: Option<crate::BatchId>,
    steps: Vec<ReplayStep>,
}

impl Replay {
    fn apply(&mut self, entry: usize, recorded: &TapeEntry) -> Result<(), TapeError> {
        let out_of_order = |_: Stale| TapeError::OutOfOrder { entry };
        let busy = |_: Busy| TapeError::OutOfOrder { entry };
        match recorded {
            TapeEntry::Request {
                to_device_since,
                quiet_for_ms,
                sent,
            } => {
                let outgoing = self
                    .connection
                    .next_request(RequestInput {
                        to_device_since: to_device_since.clone(),
                        quiet_for: Duration::from_millis(*quiet_for_ms),
                    })
                    .map_err(busy)?;
                let replayed = WireRequest::of(&outgoing.request)
                    .map_err(|error| TapeError::Unencodable { entry, error })?;
                if let Some(sent) = sent.as_ref().filter(|sent| **sent != replayed) {
                    return Err(TapeError::Diverged {
                        entry,
                        recorded: Box::new(sent.clone()),
                        replayed: Box::new(replayed),
                    });
                }
                self.token = Some(outgoing.token);
                self.steps.push(ReplayStep::Request(replayed));
            }
            TapeEntry::Response { body } => {
                let token = self.take_token(entry)?;
                let bytes = body.to_string();
                let response =
                    v5::Response::try_from_http_response(http::Response::new(bytes.as_bytes()))
                        .map_err(|error| TapeError::Unreadable { entry, error })?;
                let batch = self
                    .connection
                    .on_response(token, response)
                    .map_err(out_of_order)?;
                self.batch = Some(batch.id());
                self.steps.push(ReplayStep::Batch(Box::new(batch)));
            }
            TapeEntry::Commit => {
                let batch = self.take_batch(entry)?;
                self.connection.commit(batch).map_err(out_of_order)?;
            }
            TapeEntry::Abandon => {
                let batch = self.take_batch(entry)?;
                let recovery = self.connection.abandon(batch).map_err(out_of_order)?;
                self.steps.push(ReplayStep::Recovery(recovery));
            }
            TapeEntry::Failure { failure } => {
                let token = self.take_token(entry)?;
                let recovery = self
                    .connection
                    .on_failure(token, failure.clone())
                    .map_err(out_of_order)?;
                self.steps.push(ReplayStep::Recovery(recovery));
            }
            TapeEntry::Reachable => self.connection.on_reachable(),
            TapeEntry::Cancel => {
                let token = self.take_token(entry)?;
                self.connection.cancel(token).map_err(out_of_order)?;
            }
            TapeEntry::Stop => {
                self.connection.stop();
                self.token = None;
                self.batch = None;
            }
            TapeEntry::OpenRoom { room_id } => {
                let change = self.connection.open_room(room_id);
                self.steps.push(ReplayStep::Subscriptions(change));
            }
            TapeEntry::PinRooms { room_ids } => {
                let change = self.connection.set_pinned_rooms(room_ids.clone());
                self.steps.push(ReplayStep::Subscriptions(change));
            }
            TapeEntry::Restart { .. } => return Err(TapeError::OutOfOrder { entry }),
        }
        Ok(())
    }

    fn take_token(&mut self, entry: usize) -> Result<RequestToken, TapeError> {
        self.token.take().ok_or(TapeError::OutOfOrder { entry })
    }

    fn take_batch(&mut self, entry: usize) -> Result<crate::BatchId, TapeError> {
        self.batch.take().ok_or(TapeError::OutOfOrder { entry })
    }
}
