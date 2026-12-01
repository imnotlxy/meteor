//! What a room's notification shows: its latest messages, oldest first.

use meteor_dto::{DesktopNotificationTargetData, PushNotificationData};

/// How many of a room's latest messages its notification keeps.
pub(super) const MAX_LINES: usize = 6;

/// One message of a room's notification.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Line {
    /// `None` for the user's own line.
    pub(crate) sender_id: Option<String>,
    /// The message for a plain text notification, naming its sender if
    /// needed.
    pub(crate) body: String,
    pub(crate) timestamp_millis: i64,
    pub(crate) event_id: Option<String>,
}

impl Line {
    /// What the user tried to send themselves.
    pub(super) fn own(text: String, timestamp_millis: i64) -> Self {
        Self {
            sender_id: None,
            body: text,
            timestamp_millis,
            event_id: None,
        }
    }

    /// By the event where both lines know it, and else by the sender and
    /// the moment, as the notifications of the other systems tell messages
    /// apart.
    pub(super) fn is_same_message_as(&self, other: &Line) -> bool {
        match (&self.event_id, &other.event_id) {
            (Some(mine), Some(theirs)) => mine == theirs,
            _ => {
                self.sender_id == other.sender_id && self.timestamp_millis == other.timestamp_millis
            }
        }
    }
}

/// A message for a room's notification.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Message {
    /// `None` for the account that is running.
    pub(crate) account_id: Option<String>,
    pub(crate) room_id: String,
    pub(crate) room_name: String,
    pub(crate) event_id: Option<String>,
    pub(crate) avatar_url: Option<String>,
    /// The file Rust keeps a small picture of `avatar_url` in, if it has
    /// one.
    pub(crate) avatar_path: Option<String>,
    pub(crate) sender_avatar_path: Option<String>,
    /// Says only that the message is encrypted, which nothing that told of
    /// it already may be replaced with.
    pub(crate) is_unreadable: bool,
    pub(crate) line: Line,
}

impl Message {
    /// What Rust said to show of an event, as it is. `now_millis` stands in
    /// for an event that has no moment of its own, like an invite.
    pub(super) fn of(content: &PushNotificationData, now_millis: i64) -> Self {
        let title = content.title.clone().unwrap_or_default();
        Self {
            account_id: None,
            room_id: content.room_id.clone(),
            room_name: title,
            event_id: Some(content.event_id.clone()),
            avatar_url: content.room_avatar_url.clone(),
            avatar_path: content.room_avatar_path.clone(),
            sender_avatar_path: content.sender_avatar_path.clone(),
            is_unreadable: content.is_unreadable,
            line: Line {
                sender_id: Some(
                    content
                        .sender_id
                        .clone()
                        .unwrap_or_else(|| content.room_id.clone()),
                ),
                body: content.body.clone().unwrap_or_default(),
                timestamp_millis: content.timestamp_millis.unwrap_or(now_millis),
                event_id: Some(content.event_id.clone()),
            },
        }
    }
}

/// How far a line has come on its way to the desktop.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Stage {
    /// Of an event Rust told of, which may have been read since it was last
    /// asked about: it is asked about again right before it goes out.
    Unconfirmed,
    /// To go out with the next notification that alerts the user.
    Ready,
    /// On the desktop.
    Shown,
}

#[derive(Clone, Debug)]
pub(super) struct Entry {
    pub(super) line: Line,
    pub(super) stage: Stage,
}

/// A room's notification as it was last asked to show, and the messages on
/// their way to it.
#[derive(Default)]
pub(super) struct Conversation {
    /// Tells this conversation from the room's earlier and later ones, as
    /// one taken away and begun anew.
    pub(super) id: u64,
    /// What a click on the notification opens: the latest message added.
    pub(super) target: DesktopNotificationTargetData,
    pub(super) room_name: String,
    pub(super) image: Option<meteor_dbus::Image>,
    pub(super) entries: Vec<Entry>,
}

impl Conversation {
    pub(super) fn new(id: u64) -> Self {
        Self {
            id,
            ..Self::default()
        }
    }

    pub(super) fn add(&mut self, message: &Message, running_account: Option<String>, stage: Stage) {
        self.target = DesktopNotificationTargetData {
            account_id: message.account_id.clone().or(running_account),
            room_id: message.room_id.clone(),
            event_id: message.event_id.clone(),
            timestamp_millis: Some(message.line.timestamp_millis),
        };
        self.room_name = message.room_name.clone();
        self.add_line(message.line.clone(), stage);
    }

    /// A line for a message already there takes its place, as when a
    /// message that could not be read gets decrypted.
    pub(super) fn add_line(&mut self, line: Line, stage: Stage) {
        match self
            .entries
            .iter_mut()
            .find(|entry| line.is_same_message_as(&entry.line))
        {
            Some(entry) => *entry = Entry { line, stage },
            None => self.entries.push(Entry { line, stage }),
        }
        // Stable, so lines of the same moment stay in the order they came
        // in.
        self.entries
            .sort_by_key(|entry| entry.line.timestamp_millis);
        let excess = self.entries.len().saturating_sub(MAX_LINES);
        self.entries.drain(..excess);
    }

    fn entry_of(&mut self, line: &Line) -> Option<&mut Entry> {
        self.entries
            .iter_mut()
            .find(|entry| line.is_same_message_as(&entry.line))
    }

    /// Takes what Rust said by now of the unconfirmed line of `event_id`:
    /// ready to go out where it `still_shows`, and else out. Whether it is
    /// ready now.
    pub(super) fn confirm(&mut self, event_id: &str, still_shows: bool) -> bool {
        let Some(index) = self.entries.iter().position(|entry| {
            entry.stage == Stage::Unconfirmed && entry.line.event_id.as_deref() == Some(event_id)
        }) else {
            return false;
        };
        if still_shows {
            if let Some(entry) = self.entries.get_mut(index) {
                entry.stage = Stage::Ready;
            }
        } else {
            self.entries.remove(index);
        }
        still_shows
    }

    /// The lines of `event_ids` that were confirmed and did not go out are
    /// to be asked about again.
    pub(super) fn unconfirm(&mut self, event_ids: &[String]) {
        for entry in &mut self.entries {
            if entry.stage == Stage::Ready
                && entry
                    .line
                    .event_id
                    .as_ref()
                    .is_some_and(|event_id| event_ids.contains(event_id))
            {
                entry.stage = Stage::Unconfirmed;
            }
        }
    }

    /// The stage the line of the same message is at, if there is one.
    pub(super) fn stage_of(&self, line: &Line) -> Option<Stage> {
        self.entries
            .iter()
            .find(|entry| line.is_same_message_as(&entry.line))
            .map(|entry| entry.stage)
    }

    /// The line of the same message, now saying what `line` says, at the
    /// stage it was at.
    pub(super) fn replace_line(&mut self, line: Line) -> Option<Stage> {
        let entry = self.entry_of(&line)?;
        entry.line = line;
        Some(entry.stage)
    }

    /// The stage of the line of the same message that was taken out.
    pub(super) fn remove_line(&mut self, line: &Line) -> Option<Stage> {
        let index = self
            .entries
            .iter()
            .position(|entry| line.is_same_message_as(&entry.line))?;
        Some(self.entries.remove(index).stage)
    }

    /// The events of the lines to be asked about before the next alert.
    pub(super) fn unconfirmed(&self) -> Vec<String> {
        self.entries
            .iter()
            .filter(|entry| entry.stage == Stage::Unconfirmed)
            .filter_map(|entry| entry.line.event_id.clone())
            .collect()
    }

    /// Whether anything of it is on the desktop.
    pub(super) fn is_shown(&self) -> bool {
        self.entries.iter().any(|entry| entry.stage == Stage::Shown)
    }

    /// What the notification shows: with `alerting`, the lines that are
    /// ready to go out as well.
    pub(super) fn body(&self, alerting: bool) -> String {
        let bodies: Vec<&str> = self
            .entries
            .iter()
            .filter(|entry| {
                entry.stage == Stage::Shown || (alerting && entry.stage == Stage::Ready)
            })
            .map(|entry| entry.line.body.as_str())
            .collect();
        bodies.join("\n")
    }

    /// The lines that were ready went out.
    pub(super) fn alerted(&mut self) {
        for entry in &mut self.entries {
            if entry.stage == Stage::Ready {
                entry.stage = Stage::Shown;
            }
        }
    }

    /// The user closed it: what it showed is not shown again with the next
    /// message, which begins a conversation of its own.
    pub(super) fn dismissed(&mut self, id: u64) {
        self.entries.retain(|entry| entry.stage != Stage::Shown);
        self.id = id;
    }
}
