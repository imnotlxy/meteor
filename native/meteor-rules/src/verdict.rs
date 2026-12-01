//! What one event reads as, for everything that has to agree on it: the
//! timeline, the room list's preview, the unread counts and the search index.
//!
//! Each of them holds events in its own form and looks at them at its own
//! pace: the room list walks the store newest first and stops at the first
//! event that shows, the timeline has everything loaded. So what is shared is
//! the judgement of a single event from a few facts, which each of them reads
//! off its own form. The edit in effect on a message is the first of
//! [`crate::edits::valid_edits_latest_first`] that its reader can show, asked
//! for only once an event turns out to show.

use ruma::events::{TimelineEventType, relation::RelationType};

/// What the type of an event, the clear one once decrypted, makes of it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TypeKind {
    /// `m.room.message`, the only type an edit applies to here.
    RoomMessage,
    /// `m.room.encrypted`: still unread, or a payload that is encrypted again.
    Encrypted,
    /// Stickers, polls and what else can leave a room unread.
    OtherMessage,
    Reaction,
    Redaction,
    Other,
}

impl TypeKind {
    pub fn of(event_type: &TimelineEventType) -> Self {
        match event_type {
            TimelineEventType::RoomMessage => Self::RoomMessage,
            TimelineEventType::RoomEncrypted => Self::Encrypted,
            TimelineEventType::Sticker
            | TimelineEventType::Message
            | TimelineEventType::PollStart
            | TimelineEventType::UnstablePollStart
            | TimelineEventType::PollEnd
            | TimelineEventType::UnstablePollEnd => Self::OtherMessage,
            TimelineEventType::Reaction => Self::Reaction,
            TimelineEventType::RoomRedaction => Self::Redaction,
            _ => Self::Other,
        }
    }

    /// [`Self::of`] of a type by its name, without making a type of it.
    pub fn of_name(event_type: &str) -> Self {
        match event_type {
            "m.room.message" => Self::RoomMessage,
            "m.room.encrypted" => Self::Encrypted,
            "m.sticker"
            | "m.message"
            | "m.poll.start"
            | "org.matrix.msc3381.poll.start"
            | "m.poll.end"
            | "org.matrix.msc3381.poll.end" => Self::OtherMessage,
            "m.reaction" => Self::Reaction,
            "m.room.redaction" => Self::Redaction,
            _ => Self::Other,
        }
    }
}

/// How an event relates to another, as far as judging it goes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RelationKind {
    Replacement,
    Annotation,
    Thread,
    Other,
}

impl RelationKind {
    pub fn of(rel_type: &RelationType) -> Self {
        match rel_type {
            RelationType::Replacement => Self::Replacement,
            RelationType::Annotation => Self::Annotation,
            RelationType::Thread => Self::Thread,
            _ => Self::Other,
        }
    }

    /// [`Self::of`] of a relation by its name.
    pub fn of_name(rel_type: &str) -> Self {
        match rel_type {
            "m.replace" => Self::Replacement,
            "m.annotation" => Self::Annotation,
            "m.thread" => Self::Thread,
            _ => Self::Other,
        }
    }
}

/// What judging an event takes of it and of what relates to it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct EventFacts {
    pub kind: TypeKind,
    /// The key has not come, so the type and content are unknown. The
    /// relation stays in the clear.
    pub undecrypted: bool,
    pub relation: Option<RelationKind>,
    /// A redaction that does its work on another event.
    pub redacts: bool,
    /// Stripped by the server, or a redaction of it is known.
    pub redacted: bool,
    pub in_thread: bool,
    /// The account ignores whoever sent it.
    pub sender_ignored: bool,
}

/// What an event is to the events around it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Role {
    /// Takes another event away and shows nothing itself.
    Redaction,
    /// A reaction, known for one by its relation while its key is missing.
    Reaction,
    /// Replaces what another event says, likewise known by its relation.
    Edit,
    /// Stands for itself.
    Own,
}

/// What an event reads as.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Verdict {
    pub role: Role,
    pub kind: TypeKind,
    pub undecrypted: bool,
    pub redacted: bool,
    pub in_thread: bool,
    pub sender_ignored: bool,
}

pub fn judge(facts: EventFacts) -> Verdict {
    let role = if facts.redacts {
        Role::Redaction
    } else if facts.kind == TypeKind::Reaction
        || (facts.undecrypted && facts.relation == Some(RelationKind::Annotation))
    {
        Role::Reaction
    } else if facts.relation == Some(RelationKind::Replacement) {
        Role::Edit
    } else {
        Role::Own
    };
    Verdict {
        role,
        kind: facts.kind,
        undecrypted: facts.undecrypted,
        redacted: facts.redacted,
        in_thread: facts.in_thread,
        sender_ignored: facts.sender_ignored,
    }
}

impl Verdict {
    /// Nothing of the event shows where the room's main timeline is read:
    /// it was taken back, its sender is ignored, or it belongs to a thread.
    pub fn is_out_of_sight(&self) -> bool {
        self.sender_ignored || self.redacted || self.in_thread
    }

    /// A reaction whose key is missing. It is no message, and nothing tells
    /// what it says.
    pub fn is_unread_reaction(&self) -> bool {
        self.role == Role::Reaction && self.undecrypted
    }

    /// An edit of a message. One still encrypted is taken for that: what it
    /// edits is the only thing known of it.
    pub fn edits_a_message(&self) -> bool {
        self.role == Role::Edit && (self.undecrypted || self.kind == TypeKind::RoomMessage)
    }

    /// A relation whose event can be read does its work on its target and
    /// shows nothing of its own. One that can't be read is only known to
    /// exist, which the timeline shows.
    pub fn is_read_aggregation(&self) -> bool {
        matches!(self.role, Role::Reaction | Role::Edit) && !self.undecrypted
    }

    /// A message that leaves the room unread: it stands for itself, still
    /// stands, and is of a type that says something.
    pub fn counts_as_message(&self) -> bool {
        self.role == Role::Own
            && !self.is_out_of_sight()
            && matches!(
                self.kind,
                TypeKind::RoomMessage | TypeKind::Encrypted | TypeKind::OtherMessage
            )
    }

    /// A readable `m.room.message` that stands for itself, which is what
    /// search indexes.
    pub fn is_readable_message(&self) -> bool {
        self.role == Role::Own && !self.undecrypted && self.kind == TypeKind::RoomMessage
    }
}

#[cfg(test)]
mod tests {
    use super::{EventFacts, RelationKind, Role, TypeKind, judge};
    use ruma::events::{TimelineEventType, relation::RelationType};

    fn facts(kind: TypeKind) -> EventFacts {
        EventFacts {
            kind,
            undecrypted: kind == TypeKind::Encrypted,
            relation: None,
            redacts: false,
            redacted: false,
            in_thread: false,
            sender_ignored: false,
        }
    }

    #[test]
    fn a_message_stands_for_itself_and_counts() {
        let verdict = judge(facts(TypeKind::RoomMessage));
        assert_eq!(verdict.role, Role::Own);
        assert!(verdict.counts_as_message());
        assert!(verdict.is_readable_message());
        assert!(!verdict.is_out_of_sight());
    }

    #[test]
    fn an_event_whose_key_is_missing_counts_but_is_not_readable() {
        let verdict = judge(facts(TypeKind::Encrypted));
        assert_eq!(verdict.role, Role::Own);
        assert!(verdict.counts_as_message());
        assert!(!verdict.is_readable_message());
    }

    #[test]
    fn a_relation_in_the_clear_tells_what_an_unread_event_is() {
        let reaction = judge(EventFacts {
            relation: Some(RelationKind::Annotation),
            ..facts(TypeKind::Encrypted)
        });
        assert_eq!(reaction.role, Role::Reaction);
        assert!(reaction.is_unread_reaction());
        assert!(!reaction.is_read_aggregation());
        assert!(!reaction.counts_as_message());

        let edit = judge(EventFacts {
            relation: Some(RelationKind::Replacement),
            ..facts(TypeKind::Encrypted)
        });
        assert_eq!(edit.role, Role::Edit);
        assert!(edit.edits_a_message());
        assert!(!edit.is_read_aggregation());
        assert!(!edit.counts_as_message());
    }

    #[test]
    fn a_readable_annotation_is_a_reaction_only_by_its_type() {
        let reaction = judge(facts(TypeKind::Reaction));
        assert_eq!(reaction.role, Role::Reaction);
        assert!(reaction.is_read_aggregation());
        assert!(!reaction.is_unread_reaction());

        let annotated_message = judge(EventFacts {
            relation: Some(RelationKind::Annotation),
            ..facts(TypeKind::RoomMessage)
        });
        assert_eq!(annotated_message.role, Role::Own);
        assert!(annotated_message.counts_as_message());
    }

    #[test]
    fn only_an_edit_of_a_message_goes_to_what_it_edits() {
        let edit = judge(EventFacts {
            relation: Some(RelationKind::Replacement),
            ..facts(TypeKind::RoomMessage)
        });
        assert_eq!(edit.role, Role::Edit);
        assert!(edit.edits_a_message());
        assert!(edit.is_read_aggregation());
        assert!(!edit.counts_as_message());
        assert!(!edit.is_readable_message());

        let sticker = judge(EventFacts {
            relation: Some(RelationKind::Replacement),
            ..facts(TypeKind::OtherMessage)
        });
        assert_eq!(sticker.role, Role::Edit);
        assert!(!sticker.edits_a_message());
        assert!(!sticker.counts_as_message());
    }

    #[test]
    fn a_redaction_at_work_is_one_whatever_else_it_says() {
        let redaction = judge(EventFacts {
            redacts: true,
            relation: Some(RelationKind::Replacement),
            sender_ignored: true,
            ..facts(TypeKind::Redaction)
        });
        assert_eq!(redaction.role, Role::Redaction);
        assert!(!redaction.counts_as_message());

        let without_target = judge(facts(TypeKind::Redaction));
        assert_eq!(without_target.role, Role::Own);
        assert!(!without_target.counts_as_message());
    }

    #[test]
    fn what_is_out_of_sight_is_no_message() {
        for hidden in [
            EventFacts {
                redacted: true,
                ..facts(TypeKind::RoomMessage)
            },
            EventFacts {
                in_thread: true,
                ..facts(TypeKind::RoomMessage)
            },
            EventFacts {
                sender_ignored: true,
                ..facts(TypeKind::RoomMessage)
            },
        ] {
            let verdict = judge(hidden);
            assert!(verdict.is_out_of_sight(), "{hidden:?}");
            assert!(!verdict.counts_as_message(), "{hidden:?}");
        }
    }

    #[test]
    fn types_are_told_apart_by_name_as_by_value() {
        for (name, kind) in [
            ("m.room.message", TypeKind::RoomMessage),
            ("m.room.encrypted", TypeKind::Encrypted),
            ("m.sticker", TypeKind::OtherMessage),
            ("m.message", TypeKind::OtherMessage),
            ("m.poll.start", TypeKind::OtherMessage),
            ("org.matrix.msc3381.poll.start", TypeKind::OtherMessage),
            ("m.poll.end", TypeKind::OtherMessage),
            ("org.matrix.msc3381.poll.end", TypeKind::OtherMessage),
            ("m.reaction", TypeKind::Reaction),
            ("m.room.redaction", TypeKind::Redaction),
            ("m.room.member", TypeKind::Other),
            ("org.example.custom", TypeKind::Other),
        ] {
            assert_eq!(TypeKind::of_name(name), kind, "{name}");
            assert_eq!(TypeKind::of(&TimelineEventType::from(name)), kind, "{name}");
        }
        for (name, kind) in [
            ("m.replace", RelationKind::Replacement),
            ("m.annotation", RelationKind::Annotation),
            ("m.thread", RelationKind::Thread),
            ("m.reference", RelationKind::Other),
        ] {
            assert_eq!(RelationKind::of_name(name), kind, "{name}");
            assert_eq!(RelationKind::of(&RelationType::from(name)), kind, "{name}");
        }
    }
}
