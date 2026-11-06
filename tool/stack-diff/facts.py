"""What a workload itself says the two stacks should differ in.

An explanation of a difference is only as good as what it is tied to: "a message
taken back no longer counts" says nothing about a room where no message was
taken back. So these are worked out from the steps, per barrier and room, and an
allowlist entry that names a fact only holds where the steps bear it out.
"""

from __future__ import annotations

from collections import defaultdict
from dataclasses import dataclass, field

# What counts as unread on both stacks. A reply in a thread doesn't, as long as
# it is there.
COUNTED = frozenset({"peer_message", "peer_reply", "peer_undecryptable"})
SEEN = frozenset({"tested_read", "tested_send"})
# What the baseline added to the count of the room with history when it was
# opened: the page of old messages it loaded, less the newest it had counted.
LOADED_AT_FIRST_LOOK = 19
ROOM_WITH_HISTORY = "history"


@dataclass(frozen=True)
class UnreadGap:
    """By how much the baseline's counts of a room are above the new stack's."""

    messages: int = 0
    mentions: int = 0


@dataclass
class RoomState:
    unread: set[str] = field(default_factory=set)
    unread_mentions: set[str] = field(default_factory=set)
    unread_thread_replies: set[str] = field(default_factory=set)
    thread_replies: set[str] = field(default_factory=set)
    redacted_thread_replies: set[str] = field(default_factory=set)
    taken_back: int = 0
    mentions_taken_back: int = 0
    loaded: int = 0
    seen_once: bool = False
    opened_once: bool = False

    def apply(self, step: dict) -> None:
        operation = step["op"]
        if operation in COUNTED:
            self.unread.add(step["label"])
            if step.get("mention"):
                self.unread_mentions.add(step["label"])
        elif operation == "peer_thread":
            self.thread_replies.add(step["label"])
            self.unread_thread_replies.add(step["label"])
        elif operation == "peer_redact":
            self.redact(step["target"])
        elif operation in SEEN:
            self.seen()
        elif operation == "tested_open":
            self.open(step["room"])

    def redact(self, target: str) -> None:
        if target in self.thread_replies:
            self.redacted_thread_replies.add(target)
        if target in self.unread or target in self.unread_thread_replies:
            self.taken_back += 1
        self.unread.discard(target)
        self.unread_thread_replies.discard(target)
        if target in self.unread_mentions:
            self.unread_mentions.discard(target)
            self.mentions_taken_back += 1

    def seen(self) -> None:
        self.unread.clear()
        self.unread_mentions.clear()
        self.unread_thread_replies.clear()
        self.taken_back = self.mentions_taken_back = self.loaded = 0
        self.seen_once = True

    def open(self, room: str) -> None:
        if room == ROOM_WITH_HISTORY and not self.opened_once and not self.seen_once:
            self.loaded = LOADED_AT_FIRST_LOOK
        self.opened_once = True

    def gap(self) -> UnreadGap:
        return UnreadGap(self.taken_back + self.loaded, self.mentions_taken_back)


@dataclass
class WorkloadFacts:
    unread_gaps: dict[str, dict[str, UnreadGap]] = field(default_factory=dict)
    redacted_thread_replies: dict[str, dict[str, frozenset[str]]] = field(default_factory=dict)

    def gap(self, barrier: str, room: str) -> UnreadGap:
        return self.unread_gaps.get(barrier, {}).get(room, UnreadGap())

    def is_redacted_thread_reply(self, barrier: str, room: str, label: str) -> bool:
        return label in self.redacted_thread_replies.get(barrier, {}).get(room, frozenset())

    def note_barrier(self, barrier: int, rooms: dict[str, RoomState]) -> None:
        self.unread_gaps[str(barrier)] = {label: room.gap() for label, room in rooms.items()}
        self.redacted_thread_replies[str(barrier)] = {
            label: frozenset(room.redacted_thread_replies) for label, room in rooms.items()
        }


def facts_of(steps: list[dict]) -> WorkloadFacts:
    """A run ends with one more barrier, after the surfaces, numbered by the
    length of the workload. The surfaces keep to rooms of their own."""
    facts = WorkloadFacts()
    rooms: dict[str, RoomState] = defaultdict(RoomState)
    for step in steps:
        if step["op"] == "barrier":
            facts.note_barrier(step["index"], rooms)
        elif "room" in step:
            rooms[step["room"]].apply(step)
    facts.note_barrier(len(steps), rooms)
    return facts
