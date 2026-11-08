"""The workload: a seed in, a list of steps out, and nothing else in between.

`generate` is a pure function of the seed and knows no homeserver and no build,
so two runs of a seed perform the same steps. It keeps a small model of the
rooms only to pick steps that make sense, such as never editing a message that
is gone. Every event a step creates gets a label here, which is what the
comparison later knows the event by.
"""

from __future__ import annotations

import random
from dataclasses import dataclass, field

TESTED = "tested"
PEERS = ("peer1", "peer2")
# A real client with its own crypto stack, see `surfaces.py`.
PEER = "peer"
REACTIONS = ("👍", "❤️", "😂", "🎉")
HISTORY_LENGTH = 120
# What these do depends on how far sync got, such as which event a read marker
# lands on, so they wait for a barrier after anything a peer did in the room.
ACTS_ON_WHAT_IS_SHOWN = frozenset(
    {"tested_read", "tested_open", "tested_close", "tested_paginate"}
)


@dataclass(frozen=True)
class RoomPlan:
    """A room before the tested client signs in. `peer1` creates all of them."""

    label: str
    direct: bool = False
    encrypted: bool = False
    joined: bool = True
    peer2: bool = False
    history: int = 0
    name: str | None = None


ROOMS = (
    RoomPlan("group", name="Group", peer2=True),
    RoomPlan("quiet", name="Quiet", peer2=True),
    RoomPlan("direct", direct=True),
    RoomPlan("history", name="History", history=HISTORY_LENGTH),
    RoomPlan("secret", name="Secret", encrypted=True),
    RoomPlan("invited", name="Invited", joined=False),
)

# Takes no part in the steps; a barrier uses it, see `Run.barrier`.
CLOCK = RoomPlan("clock", name="Clock")


@dataclass
class Message:
    label: str
    sender: str
    redacted: bool = False
    poll: bool = False
    closed: bool = False
    in_thread: bool = False
    root: str | None = None
    reactions: set[tuple[str, str]] = field(default_factory=set)


@dataclass
class RoomModel:
    plan: RoomPlan
    joined: bool
    is_open: bool = False
    next_label: int = 0
    peer2_in: bool = False
    messages: list[Message] = field(default_factory=list)

    def label(self) -> str:
        self.next_label += 1
        return f"{self.plan.label}.{self.next_label}"

    def live(self, sender: str | None = None) -> list[Message]:
        return [
            message
            for message in self.messages
            if not message.redacted and (sender is None or message.sender == sender)
        ]


class Generator:
    def __init__(self, seed: int, length: int, receipts: bool = True):
        self.receipts = receipts
        self.random = random.Random(seed)
        # Its own, so that the receipts leave the other steps of a seed as
        # they were.
        self.receipts_random = random.Random(f"receipts {seed}")
        self.read_elsewhere: set[str] = set()
        self.length = length
        self.steps: list[dict] = []
        self.rooms: dict[str, RoomModel] = {}
        self.barriers = 0
        self.touched: set[str] = set()
        self.unseen: set[str] = set()
        for plan in ROOMS:
            model = RoomModel(plan, plan.joined, peer2_in=plan.peer2)
            self.rooms[plan.label] = model
            for _ in range(plan.history + 1):
                model.messages.append(Message(model.label(), "peer1"))
        # A step adds its message to the model before the barrier it may need,
        # and a receipt is only for what is already there.
        self.sent = {message.label for room in self.rooms.values() for message in room.messages}

    def joined(self) -> list[RoomModel]:
        return [room for room in self.rooms.values() if room.joined]

    def add(self, op: str, room: RoomModel | None = None, **fields: object) -> None:
        step: dict = {"op": op, **fields}
        if room:
            step["room"] = room.plan.label
            if not room.is_open and op.startswith("peer_"):
                self.separate_from_earlier_steps(room)
            if op in ACTS_ON_WHAT_IS_SHOWN and room.plan.label in self.unseen:
                self.barrier()
            if op.startswith("peer_"):
                self.unseen.add(room.plan.label)
        if isinstance(fields.get("label"), str):
            self.sent.add(fields["label"])
        self.steps.append(step)

    def separate_from_earlier_steps(self, room: RoomModel) -> None:
        """A closed room is synced with a short timeline, so of two events in
        quick succession the client may see one or both, depending on when sync
        ran. A real client has that race too; a comparison can't, so a closed
        room gets one event per barrier."""
        if room.plan.label in self.touched:
            self.barrier()
        self.touched.add(room.plan.label)

    def peer_in(self, room: RoomModel) -> str:
        return self.random.choice(PEERS) if room.peer2_in else "peer1"

    def message(self, room: RoomModel) -> None:
        sender = self.peer_in(room)
        label = room.label()
        mention = self.random.random() < 0.2
        room.messages.append(Message(label, sender))
        self.add("peer_message", room, sender=sender, label=label, mention=mention)

    def reply(self, room: RoomModel) -> None:
        target = self.random.choice(room.live()[-10:])
        sender = self.peer_in(room)
        label = room.label()
        room.messages.append(Message(label, sender))
        self.add("peer_reply", room, sender=sender, label=label, target=target.label)

    def thread(self, room: RoomModel) -> None:
        roots = [
            message for message in room.live()[-10:] if not message.poll and not message.in_thread
        ]
        if not roots:
            return
        target = self.random.choice(roots)
        sender = self.peer_in(room)
        label = room.label()
        room.messages.append(Message(label, sender, in_thread=True, root=target.label))
        self.add("peer_thread", room, sender=sender, label=label, target=target.label)

    def edit(self, room: RoomModel) -> None:
        sender = self.peer_in(room)
        mine = [message for message in room.live(sender)[-10:] if not message.poll]
        if mine:
            target = self.random.choice(mine)
            self.add(
                "peer_edit", room, sender=sender, label=room.label(), target=target.label
            )

    def react(self, room: RoomModel) -> None:
        sender = self.peer_in(room)
        target = self.random.choice(room.live()[-10:])
        key = self.random.choice(REACTIONS)
        if (sender, key) not in target.reactions:
            target.reactions.add((sender, key))
            self.add(
                "peer_react",
                room,
                sender=sender,
                label=room.label(),
                target=target.label,
                key=key,
            )

    def redact(self, room: RoomModel) -> None:
        sender = self.peer_in(room)
        # The first message stays, so that a barrier always has one to react to.
        mine = [message for message in room.live(sender)[-10:] if message is not room.messages[0]]
        if mine:
            target = self.random.choice(mine)
            target.redacted = True
            self.add(
                "peer_redact", room, sender=sender, label=room.label(), target=target.label
            )

    def poll(self, room: RoomModel) -> None:
        polls = [message for message in room.live() if message.poll and not message.closed]
        if not polls:
            label = room.label()
            room.messages.append(Message(label, "peer1", poll=True))
            self.add("peer_poll_start", room, sender="peer1", label=label)
            return
        target = self.random.choice(polls)
        if self.random.random() < 0.3 and target.sender == "peer1":
            target.closed = True
            self.add(
                "peer_poll_end", room, sender="peer1", label=room.label(), target=target.label
            )
        else:
            self.add(
                "peer_poll_vote",
                room,
                sender=self.peer_in(room),
                label=room.label(),
                target=target.label,
                answer=self.random.choice(("yes", "no")),
            )

    def membership(self, room: RoomModel) -> None:
        if room.plan.label not in ("group", "quiet"):
            return
        room.peer2_in = not room.peer2_in
        self.add("peer_join" if room.peer2_in else "peer_leave", room, sender="peer2")

    def undecryptable(self, room: RoomModel) -> None:
        label = room.label()
        room.messages.append(Message(label, "peer1"))
        self.add("peer_undecryptable", room, sender="peer1", label=label)

    def send(self, room: RoomModel) -> None:
        label = room.label()
        room.messages.append(Message(label, TESTED))
        self.add("tested_send", room, label=label)

    def read(self, room: RoomModel) -> None:
        self.add("tested_read", room)

    def open_or_close(self, room: RoomModel) -> None:
        room.is_open = not room.is_open
        self.add("tested_open" if room.is_open else "tested_close", room)

    def paginate(self, room: RoomModel) -> None:
        if room.is_open:
            self.add("tested_paginate", room, limit=self.random.choice((10, 30)))

    def accept(self) -> None:
        room = self.rooms["invited"]
        if not room.joined:
            room.joined = True
            self.add("tested_accept", room)

    def elsewhere_reads(self) -> None:
        """The tested user reads on another device, which only sends
        receipts: a thread receipt for the newest reply of a thread, or one of
        `main` for the newest message outside threads. Each is about
        something not read there yet."""
        for room in self.joined():
            there = [message for message in room.live() if message.label in self.sent]
            newest: dict[str, Message] = {}
            for message in there:
                if message.in_thread and message.root:
                    newest[message.root] = message
            unread = [reply for reply in newest.values() if reply.label not in self.read_elsewhere]
            if unread and self.receipts_random.random() < 0.5:
                reply = self.receipts_random.choice(unread)
                self.read_elsewhere.add(reply.label)
                self.add("elsewhere_read", room, target=reply.label, thread=reply.root)
            main = [message for message in there if not message.in_thread]
            if (
                main
                and main[-1].label not in self.read_elsewhere
                and self.receipts_random.random() < 0.3
            ):
                self.read_elsewhere.add(main[-1].label)
                self.add("elsewhere_read", room, target=main[-1].label, thread="main")

    def barrier(self) -> None:
        if self.receipts:
            self.elsewhere_reads()
        self.barriers += 1
        self.touched.clear()
        self.unseen.clear()
        self.add("barrier", index=self.barriers)

    def actions(self, room: RoomModel) -> list:
        if room.plan.encrypted:
            return [self.undecryptable, self.send, self.read, self.open_or_close]
        return [
            self.message, self.message, self.message, self.reply, self.thread, self.edit,
            self.react, self.redact, self.poll, self.membership, self.send, self.read,
            self.open_or_close, self.paginate,
        ]

    def generate(self) -> list[dict]:
        self.barrier()
        until_barrier = self.random.randint(3, 6)
        for index in range(self.length):
            if index == self.length // 2:
                self.accept()
            room = self.random.choice(self.joined())
            self.random.choice(self.actions(room))(room)
            until_barrier -= 1
            if until_barrier == 0:
                self.barrier()
                until_barrier = self.random.randint(3, 6)
        self.barrier()
        return self.steps


def generate(seed: int, length: int, receipts: bool = True) -> list[dict]:
    """`receipts=False` leaves out the receipts from another device, for
    telling that they changed nothing else."""
    return Generator(seed, length, receipts).generate()
