"""The fixed workload of a crash test, and how a case is judged.

Two clients share an encrypted room, a second one that starts a new Megolm
session later, and a plain one. `A` is the client under test; `B` is never armed
and stands for the rest of the world. `A` talks through a proxy of its own, which
tells what happened on the wire and can take the network away at an exact moment.

A case has one of two forms. A crash case arms `A` with a crash point, in the
process that signs in or in the one after a clean restart, because a process
that starts with rooms syncs differently. When it dies, the case restarts it and
goes on at the stage it died in. A scenario kills `A` itself at a moment the wire
defines, which needs no crash point.

Nothing here is judged by how long something took. A check waits for a condition
that is bound to come, and what it finds then is the evidence: when `A` has shown
a message `B` sent later, an earlier one that is not there is lost. A wait that
never ends runs into the watchdog, and that makes the case unfinished, which is
neither a pass nor a violation.
"""

from __future__ import annotations

import sqlite3
from collections import Counter
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable

from harness.headless import (
    Client,
    ClientDied,
    CommandFailed,
    HeadlessError,
    Launch,
    Pending,
    Stalled,
)
from harness.fences import item_by_event, settled_item, to_device_fence
from harness.matrix import PASSWORD, User, register
from harness.proxy import Proxy

HELD, VIOLATED, NOT_APPLICABLE = "held", "violated", "notApplicable"
UNCOVERED, UNFINISHED = "uncovered", "unfinished"
INVARIANTS = ("restart", "noNewUtd", "toDevice", "messages", "queue", "reads")
NOT_PORTED = "notPorted"
FRESH, RESTORED = "fresh", "restored"
PHASES = (FRESH, RESTORED)
READABLE, UNDECRYPTABLE, MISSING = "readable", "undecryptable", "missing"
PENDING, DELIVERED, FAILED, LOST = "pending", "delivered", "failed", "lost"
KILLED = -9
# More than a sync brings of a room the client was away from.
GAP_LENGTH = 60
PAGE_SIZE = 50


# Each command, the room and receipts the server has to get for it, and the
# points past which the command has stored what it was asked.
READS = {
    "mark_room_read_up_to": (
        "secret",
        ("/receipt/m.fully_read/", "/receipt/m.read"),
        "read.progress.",
        "pending_read_progress",
    ),
    "mark_room_as_read": ("later", ("/receipt/m.read",), "read.receipt.", "pending_reads"),
}


def reads_pending_in(database: Path | None) -> set[tuple[str, str]]:
    """The table and room of each read a client's store says is still to go.
    A commit tells nobody what it held, and a crash right behind one leaves
    this as the only witness. Read-only, as it may be all that is left of a
    client, or one that is still running."""
    if database is None or not database.exists():
        return set()
    tables = sorted({read[3] for read in READS.values()})
    connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True)
    try:
        return {
            (table, room)
            for table in tables
            for (room,) in connection.execute(f"SELECT room_id FROM {table}")
        }
    finally:
        connection.close()


class CaseFailed(Exception):
    """An invariant does not hold, and the case can't go on past it."""


@dataclass
class Server:
    url: str
    registration_token: str


@dataclass
class Outcome:
    point: str | None
    passing: int | None
    phase: str | None = None
    fired: bool = False
    died_in_stage: str | None = None
    invariants: dict[str, str] = field(default_factory=dict)
    details: dict[str, str] = field(default_factory=dict)

    @property
    def name(self) -> str:
        return f"{self.point}:{self.passing}@{self.phase}"

    def record(self, invariant: str, verdict: str, detail: str = "") -> None:
        if self.invariants.get(invariant) != VIOLATED:
            self.invariants[invariant] = verdict
            if detail:
                self.details[invariant] = detail

    def finish(self, verdict: str, reason: str) -> None:
        """Every invariant nothing was found out about gets `verdict`."""
        self.details.setdefault("case", reason)
        for invariant in INVARIANTS:
            self.invariants.setdefault(invariant, verdict)


class Case:
    def __init__(
        self,
        name: str,
        server: Server,
        directory: Path,
        launches: dict[str, Launch],
        unarmed: Launch,
        outcome: Outcome,
        scenario: str | None = None,
    ):
        self.server = server
        self.directory = directory
        self.launches = launches
        self.unarmed = unarmed
        self.outcome = outcome
        self.scenario = scenario
        self.a_user = register(server.url, f"a{name}", server.registration_token)
        self.b_user = register(server.url, f"b{name}", server.registration_token)
        self.proxy = Proxy(server.url)
        self.proxy.listeners.append(self.wake_clients)
        self.a: Client | None = None
        self.b: Client | None = None
        self.rooms: dict[str, str] = {}
        self.opened: set[str] = set()
        self.signed_in = False
        self.restarted_cleanly = False
        self.account: str | None = None
        self.incoming: dict[str, str] = {}
        self.incoming_rooms: dict[str, str] = {}
        self.decrypted: set[str] = set()
        self.decrypted_before_crash: set[str] = set()
        self.counter = 0
        # Body to room: all a crash may have cut off, so at most once.
        self.attempted: dict[str, str] = {}
        # Body to transaction ID: the client said it has it, so exactly once.
        self.enqueued: dict[str, str | None] = {}
        self.gap: list[str] = []
        self.reads_asked: set[str] = set()
        self.reads_answered: set[str] = set()
        # In the store when the client died, whatever the command got to say.
        self.reads_stored: set[str] = set()

    def wake_clients(self) -> None:
        for client in (self.a, self.b):
            if client:
                client.notify()

    def next_number(self) -> int:
        self.counter += 1
        return self.counter

    def stages(self) -> list[tuple[str, Callable[[], None]]]:
        beginning = [
            ("a starts", self.a_starts),
            ("a signs in", self.a_signs_in),
            ("b invites a", self.b_invites_a),
            ("a joins first rooms", lambda: self.a_joins("secret", "plain")),
            ("a restarts cleanly", self.a_restarts_cleanly),
        ]
        if self.scenario == "queuedMessage":
            return beginning + [("kill", self.kill_with_messages_queued)]
        if self.scenario == "sendAnswerLost":
            return beginning + [("kill", self.kill_with_send_answer_lost)]
        if self.scenario == "historyGap":
            return beginning + [("kill", self.kill_and_miss_history)]
        return beginning + [
            ("b sends first", lambda: self.b_sends("secret", "first")),
            ("a reads first", lambda: self.a_reads("first")),
            ("a sends one", lambda: self.a_sends("one")),
            ("a joins second room", lambda: self.a_joins("later")),
            ("b sends second", lambda: self.b_sends("later", "second")),
            ("a reads second", lambda: self.a_reads("second")),
            ("b sends third", lambda: self.b_sends("secret", "third")),
            ("a sends two", lambda: self.a_sends("two")),
            ("a reads third", lambda: self.a_reads("third")),
            ("a marks rooms read", self.a_marks_rooms_read),
            ("a sends three", lambda: self.a_sends("three")),
            ("a sends after", lambda: self.a_sends("after")),
        ]

    def checks(self) -> list[tuple[str, Callable[[], None]]]:
        if self.scenario == "historyGap":
            return [("check history", self.check_history)]
        return [
            ("check decryption", self.check_decryption),
            ("check queue", self.check_queue),
            ("check messages", self.check_messages),
            ("check reads", self.check_reads),
        ]

    # Setup and restarts.

    def start_b(self) -> None:
        directory = self.directory / "b"
        directory.mkdir(parents=True)
        self.b = Client(self.unarmed, directory, self.directory / "b.log")
        self.b.configure()
        self.b.login(self.server.url, self.b_user.username, PASSWORD, None)
        for label, encrypted in (("secret", True), ("later", True), ("plain", False)):
            created = self.b.command(
                "create_room",
                {
                    "name": label,
                    "inviteUserIds": [],
                    "joinRule": "invite",
                    "publishInDirectory": False,
                    "isEncrypted": encrypted,
                },
            )
            room = created if isinstance(created, str) else created["roomId"]
            self.rooms[label] = room
            self.b.command("timeline_open", {"roomId": room})

    def start_a(self, launch: Launch) -> bool:
        directory = self.directory / "a"
        directory.mkdir(parents=True, exist_ok=True)
        if self.a:
            self.a.close()
        self.a = Client(launch, directory, self.directory / "a.log")
        return self.a.configure()

    def a_starts(self) -> None:
        if self.a is None:
            self.start_a(self.launches[FRESH])

    def a_restarts_cleanly(self) -> None:
        """Marked as done first: a crash in here must not lead to a second try
        with the crash point still armed."""
        if self.restarted_cleanly:
            return
        self.restarted_cleanly = True
        assert self.a
        self.a.shutdown()
        if self.a.process.returncode == KILLED:
            raise ClientDied(KILLED)
        self.bring_back(self.launches[RESTORED] if not self.outcome.fired else self.unarmed)

    def bring_back(self, launch: Launch) -> None:
        restored = self.start_a(launch)
        if self.signed_in and not restored:
            self.outcome.record("restart", VIOLATED, "the account was not restored")
            raise CaseFailed("a signed-in account is gone")
        if restored:
            self.check_account_kept()
        self.signed_in = restored
        assert self.a
        for room in sorted(self.opened):
            self.a.command("timeline_open", {"roomId": self.rooms[room]})

    def restart(self) -> None:
        """What a user does after a crash: start the app again."""
        try:
            self.bring_back(self.unarmed)
            self.outcome.record("restart", HELD)
        except ClientDied as death:
            self.outcome.record("restart", VIOLATED, f"the restarted client died: {death}")
            raise CaseFailed(str(death)) from None

    def check_account_kept(self) -> None:
        assert self.a
        accounts = self.a.command("list_accounts")["accounts"]
        ids = [account["id"] for account in accounts]
        if self.account is not None and ids != [self.account]:
            self.outcome.record("restart", VIOLATED, f"accounts {ids}, was {self.account}")
            raise CaseFailed("the account changed")
        self.account = ids[0] if ids else None

    # Stages.

    def a_signs_in(self) -> None:
        assert self.a
        if not self.signed_in:
            self.a.login(self.proxy.url, self.a_user.username, PASSWORD, None)
            self.signed_in = True
        self.check_account_kept()

    def b_invites_a(self) -> None:
        """Only once A's device keys are on the server, because B starts
        tracking A's devices with the invite, and a server may never mention
        keys that were uploaded before two users shared a room."""
        assert self.a and self.b
        self.a.until(lambda: self.proxy.device_keys_uploaded, "waiting for A's device keys")
        for room in self.rooms.values():
            self.b.command("invite_user_to_room", {"roomId": room, "userId": self.a_user.user_id})

    def a_joins(self, *labels: str) -> None:
        assert self.a and self.b
        for label in labels:
            room = self.rooms[label]

            def summary() -> dict | None:
                listed = self.a.command("room_list")
                rooms = listed["rooms"] if isinstance(listed, dict) else listed
                return next((entry for entry in rooms if entry["id"] == room), None)

            found = self.a.until(summary, f"waiting for {label} in the room list")
            if found["isInvited"]:
                self.accept(room)
            self.a.until(
                lambda: (entry := summary()) and not entry["isInvited"],
                f"waiting to be in {label}",
            )
            self.a.command("timeline_open", {"roomId": room})
            self.opened.add(label)
        for label in labels:
            self.a_introduces_itself(label)

    def accept(self, room: str) -> None:
        """After a crash the join may be done on the server while the client
        still lists the invite. Being refused then is fine, because what counts
        is that the invite goes away, which the caller waits for."""
        assert self.a
        try:
            self.a.command("accept_room_invite", {"roomId": room})
        except CommandFailed as failure:
            if failure.code == NOT_PORTED or not self.outcome.fired:
                raise

    def a_introduces_itself(self, label: str) -> None:
        """B shares a key with the members and devices its own sync told it
        about. The sync that brings A's message brought A's join and device list
        with it or before, so a message from B after this one is readable to A
        for sure, and a key that never comes is the crash's doing."""
        assert self.b
        body = f"introduction {self.next_number()}"
        event_id = self.send(label, body)
        room = self.rooms[label]

        def arrived() -> bool:
            snapshot = self.b.snapshot(room) or {"items": []}
            return any(item.get("eventId") == event_id for item in snapshot["items"])

        self.b.until(arrived, f"waiting for {body} at B")

    def b_sends(self, label: str, name: str) -> None:
        assert self.b
        if name not in self.incoming:
            answer = self.b.command(
                "send_message",
                {"roomId": self.rooms[label], "body": f"incoming {name}", "mentions": []},
            )
            self.incoming[name] = answer["eventId"]
            self.incoming_rooms[name] = label

    def a_reads(self, name: str) -> None:
        if self.settle(self.incoming_rooms[name], self.incoming[name]) == READABLE:
            self.decrypted.add(name)

    def a_marks_rooms_read(self) -> None:
        """A command the crash interrupted isn't given again: what it stored
        has to go out by itself."""
        assert self.a
        args = {
            "mark_room_read_up_to": {
                "roomId": self.rooms["secret"],
                "eventId": self.incoming["third"],
                "reachedLatest": False,
            },
            "mark_room_as_read": {"roomId": self.rooms["later"]},
        }
        for command in READS:
            if command not in self.reads_asked:
                self.reads_asked.add(command)
                self.a.command(command, args[command])
                self.reads_answered.add(command)

    def a_sends(self, tag: str) -> None:
        """A command the crash interrupted has an unknown outcome, so it isn't
        sent again: the client's own queue is what has to finish it."""
        for label in ("plain", "secret"):
            body = f"outgoing {tag} {label}"
            if body not in self.attempted:
                self.send(label, body)

    def send(self, label: str, body: str) -> str:
        assert self.a
        self.attempted[body] = label
        pending = self.a.start(
            "send_message", {"roomId": self.rooms[label], "body": body, "mentions": []}
        )
        self.a.until(lambda: self.confirm_enqueued(body, pending), f"waiting for {body} to queue")
        answer = self.a.response(pending)
        self.enqueued.setdefault(body, None)
        return answer["ok"]["eventId"]

    def confirm_enqueued(self, body: str, pending: Pending | None) -> bool:
        """The local echo is what the app takes for "it is safe now", and it
        comes after the queue has stored the message. The answer to the command
        comes after the server took it, which only says more."""
        assert self.a
        echo = self.item_with_body(self.attempted[body], body)
        if echo and echo.get("transactionId"):
            self.enqueued[body] = echo["transactionId"]
            return True
        return pending is not None and self.a.answered(pending)

    def item_with_body(self, label: str, body: str) -> dict | None:
        assert self.a
        snapshot = self.a.snapshot(self.rooms[label]) or {"items": []}
        return next((item for item in snapshot["items"] if item.get("body") == body), None)

    # Scenarios.

    def die_now(self) -> None:
        """Stands for a crash at the moment the scenario reached."""
        assert self.a
        self.a.kill()
        self.outcome.fired = True
        self.decrypted_before_crash = set(self.decrypted)
        self.reads_stored = self.reads_on_disk()

    def kill_with_messages_queued(self) -> None:
        assert self.a
        self.proxy.hold_sends()
        bodies = {"plain": "queued plain", "secret": "queued secret"}
        for label, body in bodies.items():
            self.attempted[body] = label
            self.a.start(
                "send_message", {"roomId": self.rooms[label], "body": body, "mentions": []}
            )
        self.a.until(
            lambda: all([self.confirm_enqueued(body, None) for body in bodies.values()])
            and len(self.proxy.held_sends) == len(bodies),
            "waiting for the sends to reach the proxy",
        )
        self.die_now()
        self.proxy.drop_held_sends()
        self.restart()

    def kill_with_send_answer_lost(self) -> None:
        assert self.a
        self.proxy.lose_send_answers(True)
        body = "answer lost"
        self.attempted[body] = "secret"
        self.a.start(
            "send_message", {"roomId": self.rooms["secret"], "body": body, "mentions": []}
        )
        self.a.until(
            lambda: self.confirm_enqueued(body, None) and self.proxy.answers_lost,
            "waiting for the server to take the message",
        )
        self.die_now()
        self.proxy.lose_send_answers(False)
        self.restart()

    def kill_and_miss_history(self) -> None:
        self.proxy.set_offline(True)
        self.die_now()
        room = self.rooms["plain"]
        self.gap = [
            self.b_user.send(room, "m.room.message", {"msgtype": "m.text", "body": f"gap {n}"})
            for n in range(GAP_LENGTH)
        ]
        self.proxy.set_offline(False)
        self.restart()

    # What a check builds on.

    def sync_fence(self, label: str) -> str:
        """Sends an event and waits for `A` to show it. Events are delivered
        and applied in order, so all sent before it have been handled."""
        assert self.a
        room = self.rooms[label]
        fence = self.b_user.send(
            room, "m.room.message", {"msgtype": "m.text", "body": f"fence {self.next_number()}"}
        )

        def shown() -> bool:
            snapshot = self.a.snapshot(room) or {"items": []}
            return any(item.get("eventId") == fence for item in snapshot["items"])

        self.a.until(shown, f"waiting for a fence in {label}")
        return fence

    def to_device_fence(self) -> None:
        assert self.a
        marker = f"marker {self.next_number()}"
        to_device_fence(self.a, self.proxy, self.b_user, self.a_user.user_id, marker)

    def item_by_event(self, label: str, event_id: str) -> dict | None:
        assert self.a
        return item_by_event(self.a, self.rooms[label], event_id)

    def settle(self, label: str, event_id: str) -> str:
        """What became of an incoming event, once both of its ways in have
        passed it: the sync that brings the event and the one that brings the
        key. No pagination, which could repair what is being looked for."""
        assert self.a
        self.to_device_fence()
        self.sync_fence(label)
        item = self.item_by_event(label, event_id)
        if item is None:
            return MISSING
        if item["content"]["kind"] != "unableToDecrypt":
            return READABLE
        settled = settled_item(self.a, self.rooms[label], event_id)
        return UNDECRYPTABLE if settled["content"]["kind"] == "unableToDecrypt" else READABLE

    # The verdict.

    def check_decryption(self) -> None:
        for name, event_id in self.incoming.items():
            invariant = "noNewUtd" if name in self.decrypted_before_crash else "toDevice"
            state = self.settle(self.incoming_rooms[name], event_id)
            if state == READABLE:
                self.outcome.record(invariant, HELD)
            elif state == MISSING:
                self.outcome.record("messages", VIOLATED, f"{name} never reached the timeline")
            else:
                self.outcome.record(invariant, VIOLATED, f"{name} stays undecryptable")
        for invariant in ("noNewUtd", "toDevice"):
            self.outcome.invariants.setdefault(invariant, NOT_APPLICABLE)

    def delivery(self, body: str) -> str:
        """Where a message the client took on is. Only called on a timeline
        known to work, so an item that is not there has really gone."""
        item = self.item_with_body(self.attempted[body], body)
        if item:
            state = item.get("sendState")
            if not state:
                return DELIVERED
            return FAILED if state == "failed" else PENDING
        transaction = self.enqueued[body]
        return DELIVERED if transaction is None or self.proxy.was_accepted(transaction) else LOST

    def check_queue(self) -> None:
        assert self.a
        for label in sorted(set(self.attempted.values())):
            self.sync_fence(label)
        states = {}
        for body in sorted(self.enqueued):
            states[body] = self.a.until(
                lambda: (state := self.delivery(body)) != PENDING and state,
                f"waiting for {body} to leave the queue",
            )
        failed = sorted(body for body, state in states.items() if state == FAILED)
        lost = sorted(body for body, state in states.items() if state == LOST)
        if failed:
            self.outcome.record("queue", VIOLATED, f"failed for good: {failed}")
        if lost:
            self.outcome.record("queue", VIOLATED, f"the queue forgot {lost}")
        self.outcome.record("queue", HELD)

    def reached_the_server(self, command: str) -> bool:
        label, receipts, _, _ = READS[command]
        room = self.rooms[label]
        accepted = [path for path in self.proxy.reads_accepted if room in path]
        return all(any(receipt in path for path in accepted) for receipt in receipts)

    def reads_on_disk(self) -> set[str]:
        """A crash before any read may well leave a store with no tables yet."""
        if not self.reads_asked:
            return set()
        database = next((self.directory / "a").glob("**/meteor.sqlite3"), None)
        pending = reads_pending_in(database)
        return {
            command
            for command in self.reads_asked
            if (READS[command][3], self.rooms[READS[command][0]]) in pending
        }

    def read_is_settled(self, command: str) -> bool:
        """Asks the store first: a row goes only after its request was
        answered, which the proxy has noted by then."""
        return command not in self.reads_on_disk() or self.reached_the_server(command)

    def check_reads(self) -> None:
        """A read that was cut off counts when it is known to be stored."""
        assert self.a
        point = self.outcome.point or ""
        stored = {c for c in self.reads_asked if point.startswith(READS[c][2])}
        wanted = self.reads_answered | stored | self.reads_stored
        if not wanted:
            return
        for command in sorted(wanted):
            self.a.until(
                lambda: self.read_is_settled(command),
                f"waiting for the read of {command} to reach the server",
            )
            if not self.reached_the_server(command):
                self.outcome.record("reads", VIOLATED, f"{command} was dropped")
        self.outcome.record("reads", HELD)

    def bodies_at_b(self) -> Counter:
        """What arrived, as B reads it, plain room from the server itself and
        encrypted rooms from B's timeline, the only place their text exists."""
        assert self.b
        seen: Counter = Counter()
        for label in ("secret", "later"):
            if label in self.opened:
                seen.update(self.bodies_in_timeline_of_b(label))
        for event in self.b_user.messages(self.rooms["plain"]):
            if event["type"] == "m.room.message":
                seen[event["content"].get("body")] += 1
        return seen

    def bodies_in_timeline_of_b(self, label: str) -> Counter:
        """Behind a message from A sent now, and so after all earlier ones."""
        assert self.b
        room = self.rooms[label]
        fence = f"last {label} {self.next_number()}"
        self.send(label, fence)

        def fenced() -> dict | None:
            snapshot = self.b.snapshot(room) or {"items": []}
            bodies = [item.get("body") for item in snapshot["items"]]
            return snapshot if fence in bodies else None

        self.b.until(fenced, f"waiting for the last message in {label} at B")
        self.b.command("retry_room_decryption", {"roomId": room})

        def settled() -> dict | None:
            snapshot = self.b.snapshot(room) or {"items": []}
            busy = any(item.get("decryption") == "decrypting" for item in snapshot["items"])
            return None if busy else snapshot

        snapshot = self.b.until(settled, f"waiting for {label} to settle at B")
        unreadable = [item for item in snapshot["items"] if item["content"]["kind"] == "unableToDecrypt"]
        if unreadable:
            self.outcome.record("messages", VIOLATED, f"{len(unreadable)} unreadable at B")
        return Counter(item.get("body") for item in snapshot["items"])

    def check_messages(self) -> None:
        seen = self.bodies_at_b()
        lost = sorted(body for body in self.enqueued if seen[body] == 0)
        repeated = sorted(body for body in self.attempted if seen[body] > 1)
        if lost or repeated:
            self.outcome.record("messages", VIOLATED, f"lost {lost}, repeated {repeated}")
        else:
            self.outcome.record("messages", HELD)

    def check_history(self) -> None:
        """Here paginating is the point: a client that was away gets a gap, and
        what the gap hides has to come back, once each and in order."""
        assert self.a
        room = self.rooms["plain"]
        self.sync_fence("plain")
        at_start = False
        while not at_start:
            at_start = self.a.command("timeline_load_previous", {"roomId": room, "limit": PAGE_SIZE})
        snapshot = self.a.snapshot(room) or {"items": []}
        shown = [item.get("eventId") for item in snapshot["items"]]
        missing = [event for event in self.gap if event not in shown]
        repeated = [event for event in self.gap if shown.count(event) > 1]
        in_order = [event for event in shown if event in self.gap] == [
            event for event in self.gap if event in shown
        ]
        if missing or repeated or not in_order:
            detail = f"{len(missing)} missing, {len(repeated)} repeated, in order: {in_order}"
            self.outcome.record("messages", VIOLATED, detail)
        else:
            self.outcome.record("messages", HELD)
        self.outcome.record("queue", NOT_APPLICABLE)

    def run(self) -> None:
        self.start_b()
        stages = self.stages()
        checks_start = len(stages)
        stages += self.checks()
        index = 0
        while index < len(stages):
            name, stage = stages[index]
            try:
                stage()
                index += 1
            except ClientDied as death:
                if self.outcome.fired:
                    self.outcome.record("restart", VIOLATED, f"died again in {name}: {death}")
                    raise CaseFailed(str(death)) from None
                self.note_crash(name, death)
                self.restart()
                # What was checked before the crash has to hold after it too.
                index = min(index, checks_start)
        for invariant in INVARIANTS:
            self.outcome.invariants.setdefault(invariant, NOT_APPLICABLE)

    def note_crash(self, stage: str, death: ClientDied) -> None:
        if not death.killed:
            self.outcome.record("restart", VIOLATED, f"not a crash point: {death}")
            raise CaseFailed(str(death))
        self.outcome.fired = True
        self.outcome.died_in_stage = stage
        self.decrypted_before_crash = set(self.decrypted)
        self.reads_stored = self.reads_on_disk()

    def close(self) -> None:
        for client in (self.a, self.b):
            if client:
                client.close()
        self.proxy.close()


def run_case(case: Case) -> Outcome:
    outcome = case.outcome
    try:
        case.run()
    except CommandFailed as failure:
        if failure.code == NOT_PORTED:
            outcome.finish(UNCOVERED, f"{failure.cmd} is not ported")
        else:
            outcome.finish(VIOLATED, str(failure))
    except Stalled as stalled:
        outcome.finish(UNFINISHED, str(stalled))
    except (CaseFailed, HeadlessError) as failure:
        outcome.finish(VIOLATED, f"{type(failure).__name__}: {failure}")
    finally:
        case.close()
    return outcome
