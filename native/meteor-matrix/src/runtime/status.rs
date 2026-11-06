//! What sync tells the user: the header of the room list, worked out from
//! how the two connections are doing. Nothing here touches a connection, so
//! that each decision can be tested on its own.

use meteor_dto::{ErrorCode, SyncState, SyncStatusData};
use meteor_net::SLIDING_SYNC_UNSUPPORTED;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const SYNC_KEEPS_FAILING_DETAILS: &str =
    "The homeserver is reachable, but its sync requests keep failing.";

/// The category and the full description of why sync fails.
pub(super) type Cause = (ErrorCode, String);

/// One of the two connections of an account.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Link {
    Rooms,
    E2ee,
}

/// How a connection is doing.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
enum LinkState {
    #[default]
    Fine,
    /// Goes on by itself at this time.
    Waiting { until: SystemTime },
    /// Goes on once the server answers.
    Offline,
    /// The request goes out again, but the server keeps failing it, so going
    /// back to "updating" in between would only flicker.
    KeepsFailing,
}

impl LinkState {
    fn is_failing(self) -> bool {
        self != Self::Fine
    }
}

/// What the status changes to, and what follows from it.
#[derive(Debug, PartialEq)]
pub(super) struct Report {
    pub(super) status: SyncStatusData,
    /// The room list is up to date, after it was not.
    pub(super) caught_up: bool,
    /// It is, after sync failed: what waits for the network can go on.
    pub(super) recovered: bool,
}

/// The state behind [`SyncStatusData`].
#[derive(Default)]
pub(super) struct SyncHealth {
    rooms: LinkState,
    e2ee: LinkState,
    /// [`meteor_sync::Connection::keeps_failing`] of each connection: one
    /// getting through says nothing of the other.
    rooms_keeps_failing: bool,
    e2ee_keeps_failing: bool,
    /// The room list has caught up since it last started over.
    rooms_running: bool,
    /// Failed since sync was last up to date.
    failed: bool,
    /// What the latest failed look at the server found. Gone with the next
    /// answer it gives.
    probed: Option<Cause>,
    /// A failure of our own side: the connections start over.
    restart: Option<(SystemTime, Cause)>,
    unsupported: bool,
    was_idle: bool,
}

impl SyncHealth {
    fn link_mut(&mut self, link: Link) -> &mut LinkState {
        match link {
            Link::Rooms => &mut self.rooms,
            Link::E2ee => &mut self.e2ee,
        }
    }

    fn keeps_failing_mut(&mut self, link: Link) -> &mut bool {
        match link {
            Link::Rooms => &mut self.rooms_keeps_failing,
            Link::E2ee => &mut self.e2ee_keeps_failing,
        }
    }

    /// A round went through.
    pub(super) fn on_progress(&mut self, link: Link, rooms_running: bool) -> Report {
        *self.link_mut(link) = LinkState::Fine;
        *self.keeps_failing_mut(link) = false;
        self.probed = None;
        self.restart = None;
        if link == Link::Rooms {
            self.rooms_running = rooms_running;
        }
        self.report()
    }

    /// `link` waits until `until` before trying again.
    pub(super) fn on_waiting(
        &mut self,
        link: Link,
        until: SystemTime,
        keeps_failing: bool,
    ) -> Report {
        self.note_failure(link, keeps_failing);
        *self.link_mut(link) = LinkState::Waiting { until };
        self.report()
    }

    /// `link` waits for the server to answer at all.
    pub(super) fn on_offline(&mut self, link: Link, keeps_failing: bool) -> Report {
        self.note_failure(link, keeps_failing);
        *self.link_mut(link) = LinkState::Offline;
        self.report()
    }

    /// `link` is about to try again, as the wait is over.
    pub(super) fn on_resuming(&mut self, link: Link, keeps_failing: bool) -> Report {
        *self.keeps_failing_mut(link) = keeps_failing;
        *self.link_mut(link) = if keeps_failing {
            LinkState::KeepsFailing
        } else {
            LinkState::Fine
        };
        self.report()
    }

    fn note_failure(&mut self, link: Link, keeps_failing: bool) {
        self.failed = true;
        *self.keeps_failing_mut(link) = keeps_failing;
        if link == Link::Rooms {
            self.rooms_running = false;
        }
    }

    /// The answer of a look at the server: `None` if it gave one.
    pub(super) fn on_probed(&mut self, cause: Option<Cause>) -> Report {
        self.probed = cause;
        self.report()
    }

    /// Both connections went down over something on this side, and start over
    /// at `at`.
    pub(super) fn on_restart_due(&mut self, at: SystemTime, cause: Cause) -> Report {
        self.failed = true;
        self.rooms_running = false;
        self.rooms = LinkState::Fine;
        self.e2ee = LinkState::Fine;
        self.restart = Some((at, cause));
        self.report()
    }

    /// The connections went down on purpose, and nothing of how they were
    /// doing counts for the next time.
    pub(super) fn on_stopped(&mut self) -> Report {
        *self = Self {
            was_idle: self.was_idle,
            ..Self::default()
        };
        self.report()
    }

    pub(super) fn on_unsupported(&mut self, unsupported: bool) -> Report {
        self.unsupported = unsupported;
        self.report()
    }

    fn report(&mut self) -> Report {
        let status = self.status();
        let idle = status.state == SyncState::Idle;
        let caught_up = idle && !self.was_idle;
        let recovered = idle && std::mem::take(&mut self.failed);
        self.was_idle = idle;
        Report {
            status,
            caught_up,
            recovered,
        }
    }

    fn status(&self) -> SyncStatusData {
        if self.unsupported {
            return SyncStatusData {
                state: SyncState::Connecting,
                error_code: Some(ErrorCode::Unsupported),
                error_details: Some(SLIDING_SYNC_UNSUPPORTED.to_owned()),
                retry_at_millis: None,
                persistent: true,
            };
        }
        if let Some((at, (code, details))) = &self.restart {
            return SyncStatusData {
                state: SyncState::Connecting,
                error_code: Some(*code),
                error_details: Some(details.clone()),
                retry_at_millis: Some(unix_millis(*at)),
                persistent: false,
            };
        }
        if self.rooms.is_failing() || self.e2ee.is_failing() {
            let (error_code, error_details) = self.cause().unzip();
            return SyncStatusData {
                state: SyncState::Connecting,
                error_code,
                error_details,
                retry_at_millis: self.retry_at().map(unix_millis),
                persistent: false,
            };
        }
        SyncStatusData::without_error(match self.rooms_running {
            true => SyncState::Idle,
            false => SyncState::Updating,
        })
    }

    /// Why the server can't be reached if that is so, or else the note that
    /// sync fails against a server that still answers.
    fn cause(&self) -> Option<Cause> {
        self.probed.clone().or_else(|| {
            (self.rooms_keeps_failing || self.e2ee_keeps_failing).then(|| {
                (
                    ErrorCode::SyncKeepsFailing,
                    SYNC_KEEPS_FAILING_DETAILS.to_owned(),
                )
            })
        })
    }

    /// `None` while a connection waits for the server rather than the clock.
    fn retry_at(&self) -> Option<SystemTime> {
        let mut retry_at = None;
        for link in [self.rooms, self.e2ee] {
            match link {
                LinkState::Offline => return None,
                LinkState::Waiting { until } => {
                    retry_at = Some(retry_at.map_or(until, |at: SystemTime| at.max(until)));
                }
                LinkState::Fine | LinkState::KeepsFailing => {}
            }
        }
        retry_at
    }
}

fn unix_millis(time: SystemTime) -> u64 {
    time.duration_since(UNIX_EPOCH)
        .unwrap_or(Duration::ZERO)
        .as_millis()
        .try_into()
        .unwrap_or(u64::MAX)
}

#[cfg(test)]
#[path = "status_tests.rs"]
mod tests;
