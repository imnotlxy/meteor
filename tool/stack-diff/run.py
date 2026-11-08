"""Performs a workload against one build on one new homeserver."""

from __future__ import annotations

import json
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from harness.headless import Client, ClientDied, CommandFailed, HeadlessError, Launch, Stalled
from harness.homeservers import REGISTRATION_TOKEN, homeserver
from harness.matrix import PASSWORD, quote, register
from harness.proxy import Proxy
from normalize import (
    BARRIER_REACTION_PREFIX,
    Labels,
    content_of,
    normalize_rooms,
    normalize_timeline,
)
from surfaces import Surfaces, start_peer
from workload import CLOCK, PEER, ROOMS, RoomPlan, TESTED

# The first user of a Continuwuity becomes its admin and is treated differently
# from then on, so that seat goes to somebody who takes no part.
SEAT_FILLER = "admin"
LOG_TAIL_LINES = 20


def text(label: str, kind: str = "message") -> str:
    return f"{kind} {label}"


@dataclass
class Options:
    binary: Path
    peer_binary: Path
    seed: int
    length: int
    server: str
    directory: Path
    continuwuity: Path | None = None
    synapse_image: str | None = None
    stall_limit: float = 120.0


class Run:
    def __init__(self, options: Options, steps: list[dict], server: Any, proxy: Proxy):
        self.options = options
        self.plan = steps
        self.url = server.url
        self.proxy = proxy
        self.labels = Labels()
        self.room_ids: dict[str, str] = {}
        self.event_ids: dict[str, str] = {}
        self.open_rooms: set[str] = set()
        self.joined: set[str] = set()
        self.tagged: dict[str, str] = {}
        self.outcomes: dict[str, Any] = {}
        self.barriers: dict[str, Any] = {}
        self.surfaces: dict[str, dict] = {}
        self.client: Client | None = None
        register(self.url, SEAT_FILLER, server.first_registration_token())
        self.users = {
            name: register(self.url, name, REGISTRATION_TOKEN)
            for name in (TESTED, "peer1", "peer2", PEER)
        }
        for name, user in self.users.items():
            self.labels.name(user.user_id, name)

    # The rooms, before the tested client exists.

    def create(self, plan: RoomPlan) -> None:
        creator = self.users["peer1"]
        tested = self.users[TESTED]
        body: dict = {"preset": "private_chat"}
        if plan.name:
            body["name"] = plan.name
        if plan.direct:
            body["is_direct"] = True
        if plan.encrypted:
            body["initial_state"] = [
                {
                    "type": "m.room.encryption",
                    "state_key": "",
                    "content": {"algorithm": "m.megolm.v1.aes-sha2"},
                }
            ]
        room = creator.create_room(**body)
        self.room_ids[plan.label] = room
        self.labels.name(room, f"room:{plan.label}")
        creator.invite(room, tested.user_id)
        if plan.joined:
            tested.join(room)
            self.joined.add(plan.label)
        if plan.peer2:
            creator.invite(room, self.users["peer2"].user_id)
            self.users["peer2"].join(room)
        if plan.direct:
            path = f"/user/{quote(tested.user_id)}/account_data/m.direct"
            tested.call("PUT", path, {creator.user_id: [room]})
        for index in range(1, plan.history + 2):
            label = f"{plan.label}.{index}"
            if plan.encrypted:
                event = creator.send(room, "m.room.encrypted", undecryptable_content())
            else:
                event = creator.send(room, "m.room.message", plain(text(label)))
            self.remember(label, event)
        self.label_the_rest(plan.label, room)

    def label_the_rest(self, label: str, room: str) -> None:
        """Gives a label to what happened in the room without the workload
        getting an event ID for it, such as a membership change."""
        for event in self.users["peer1"].messages(room):
            if event["event_id"] not in self.labels.known:
                what = event["type"].removeprefix("m.room.")
                self.remember(f"{label}:{what}:{len(self.labels.known)}", event["event_id"])

    def remember(self, label: str, event_id: str) -> None:
        self.event_ids[label] = event_id
        self.labels.name(event_id, label)

    def room(self, step: dict) -> str:
        return self.room_ids[step["room"]]

    def target(self, step: dict) -> str:
        return self.event_ids[step["target"]]

    # The steps.

    def perform(self, index: int, step: dict) -> None:
        operation = getattr(self, step["op"])
        if step["op"].startswith("tested_"):
            try:
                result = operation(step)
                self.outcomes[str(index)] = {"op": step["op"], "ok": self.clean(result)}
            except CommandFailed as failure:
                self.outcomes[str(index)] = {"op": step["op"], "error": failure.code}
        else:
            operation(step)

    def clean(self, value: Any) -> Any:
        return value if isinstance(value, (bool, int, type(None))) else "answered"

    def peer_message(self, step: dict) -> None:
        body = text(step["label"])
        content = plain(body)
        if step["mention"]:
            tested = self.users[TESTED].user_id
            content["body"] = f"{tested} {body}"
            content["m.mentions"] = {"user_ids": [tested]}
        self.send_as(step, "m.room.message", content)

    def peer_reply(self, step: dict) -> None:
        content = plain(text(step["label"], "reply"))
        content["m.relates_to"] = {"m.in_reply_to": {"event_id": self.target(step)}}
        self.send_as(step, "m.room.message", content)

    def peer_thread(self, step: dict) -> None:
        content = plain(text(step["label"], "thread"))
        root = self.target(step)
        content["m.relates_to"] = {
            "rel_type": "m.thread",
            "event_id": root,
            "is_falling_back": True,
            "m.in_reply_to": {"event_id": root},
        }
        self.send_as(step, "m.room.message", content)

    def peer_edit(self, step: dict) -> None:
        body = text(step["label"], "edit")
        content = plain(f"* {body}")
        content["m.new_content"] = plain(body)
        content["m.relates_to"] = {"rel_type": "m.replace", "event_id": self.target(step)}
        self.send_as(step, "m.room.message", content)

    def peer_react(self, step: dict) -> None:
        relation = {"rel_type": "m.annotation", "event_id": self.target(step), "key": step["key"]}
        self.send_as(step, "m.reaction", {"m.relates_to": relation})

    def peer_redact(self, step: dict) -> None:
        user = self.users[step["sender"]]
        self.remember(step["label"], user.redact(self.room(step), self.target(step)))

    def peer_poll_start(self, step: dict) -> None:
        question = text(step["label"], "poll")
        answers = [
            {"m.id": answer, "m.text": [{"body": answer}]} for answer in ("yes", "no")
        ]
        content = {
            "m.text": [{"body": question}],
            "m.poll": {
                "kind": "m.disclosed",
                "max_selections": 1,
                "question": {"m.text": [{"body": question}]},
                "answers": answers,
            },
        }
        self.send_as(step, "m.poll.start", content)

    def peer_poll_vote(self, step: dict) -> None:
        content = {
            "m.relates_to": {"rel_type": "m.reference", "event_id": self.target(step)},
            "m.selections": [step["answer"]],
        }
        self.send_as(step, "m.poll.response", content)

    def peer_poll_end(self, step: dict) -> None:
        content = {
            "m.relates_to": {"rel_type": "m.reference", "event_id": self.target(step)},
            "m.text": [{"body": text(step["label"], "poll end")}],
            "m.poll.end": {},
        }
        self.send_as(step, "m.poll.end", content)

    def peer_undecryptable(self, step: dict) -> None:
        self.send_as(step, "m.room.encrypted", undecryptable_content())

    def peer_join(self, step: dict) -> None:
        self.users["peer1"].invite(self.room(step), self.users["peer2"].user_id)
        self.users["peer2"].join(self.room(step))
        self.label_the_rest(step["room"], self.room(step))

    def peer_leave(self, step: dict) -> None:
        self.users["peer2"].leave(self.room(step))
        self.label_the_rest(step["room"], self.room(step))

    def elsewhere_read(self, step: dict) -> None:
        receipt = f"/rooms/{quote(self.room(step))}/receipt/m.read/{quote(self.target(step))}"
        thread = step["thread"]
        thread_id = thread if thread == "main" else self.event_ids[thread]
        self.users[TESTED].call("POST", receipt, {"thread_id": thread_id})

    def send_as(self, step: dict, event_type: str, content: dict) -> None:
        user = self.users[step["sender"]]
        self.remember(step["label"], user.send(self.room(step), event_type, content))

    def tested_send(self, step: dict) -> Any:
        assert self.client
        answer = self.client.command(
            "send_message",
            {"roomId": self.room(step), "body": text(step["label"]), "mentions": []},
        )
        self.remember(step["label"], answer["eventId"])
        return None

    def tested_read(self, step: dict) -> Any:
        assert self.client
        return self.client.command("mark_room_as_read", {"roomId": self.room(step)})

    def tested_open(self, step: dict) -> Any:
        assert self.client
        result = self.client.command("timeline_open", {"roomId": self.room(step)})
        self.open_rooms.add(step["room"])
        return result

    def tested_close(self, step: dict) -> Any:
        assert self.client
        self.open_rooms.discard(step["room"])
        return self.client.command("timeline_close", {"roomId": self.room(step)})

    def tested_paginate(self, step: dict) -> Any:
        assert self.client
        args = {"roomId": self.room(step), "limit": step["limit"]}
        return self.client.command("timeline_load_previous", args)

    def tested_accept(self, step: dict) -> Any:
        assert self.client
        result = self.client.command("accept_room_invite", {"roomId": self.room(step)})
        self.joined.add(step["room"])
        self.label_the_rest(step["room"], self.room(step))
        return result

    # The barrier.

    def barrier(self, step: dict) -> None:
        """Marks every room, waits until the client shows each mark, then
        exports what it shows.

        Each room gets a mark of its own, because a mark seen in one room says
        nothing about how far the client got in another. The marks leave
        previews and unread counts alone, or they would hide what the steps
        before them did. The first mark is a tag, which also keeps out of the
        timeline: a closed room is synced with a short timeline, and another
        event there could push the one under test out of it.

        A tag shows that sync delivered everything before it, but a preview is
        worked out from stored events, which can come later. So once all tags
        are in, the clock room gets a message. It is delivered after them, and
        room updates are applied in order, so its preview shows that what was
        delivered before has been applied too. An open timeline is one step
        further on, so it gets a reaction on its newest message, which it
        applies after everything before it; normalizing removes the reaction.
        """
        assert self.client
        index = step["index"]
        tags = {label: self.mark_tag(label, index) for label in sorted(self.joined)}
        missing: list[str] = []

        def tagged() -> bool:
            by_id = {room["id"]: room for room in self.room_list()}
            missing[:] = [
                label
                for label, tag in tags.items()
                if tag not in by_id.get(self.room_ids[label], {}).get("folders", [])
            ]
            return not missing

        try:
            self.client.until(tagged, f"waiting for the tags of barrier {index}")
        except Stalled as stalled:
            raise Stalled(f"{stalled}: {missing}") from None
        tick = self.users["peer1"].send(
            self.room_ids[CLOCK.label], "m.room.message", plain(f"tick {index}")
        )
        self.labels.name(tick, f"tick.{index}")

        def ticked() -> bool:
            for room in self.room_list():
                if room["id"] == self.room_ids[CLOCK.label]:
                    last = room["lastMessage"]
                    return bool(last) and last["eventId"] == tick
            return False

        self.client.until(ticked, f"waiting for tick {index}")
        key = f"{BARRIER_REACTION_PREFIX}{index}"
        for label in sorted(self.open_rooms):
            self.await_reaction(label, key)
        timelines = {
            label: normalize_timeline(self.client.snapshot(self.room_ids[label]), self.labels)
            for label in sorted(self.open_rooms)
        }
        self.barriers[str(index)] = {
            "rooms": normalize_rooms(self.room_list(), self.labels),
            "timelines": timelines,
        }

    def mark_tag(self, label: str, index: int) -> str:
        tested = self.users[TESTED]
        tags = f"/user/{quote(tested.user_id)}/rooms/{quote(self.room_ids[label])}/tags"
        if label in self.tagged:
            tested.call("DELETE", f"{tags}/{quote(self.tagged[label])}")
        folder = f"barrier {index}"
        self.tagged[label] = f"u.{folder}"
        tested.call("PUT", f"{tags}/{quote(self.tagged[label])}", {})
        return folder

    def await_reaction(self, label: str, key: str) -> None:
        assert self.client
        room = self.room_ids[label]
        items = (self.client.snapshot(room) or {}).get("items", [])
        reactable = [
            item["eventId"]
            for item in items
            if item.get("eventId")
            and content_of(item)["kind"] not in ("call", "roomEvent", "redacted")
        ]
        if not reactable:
            return
        anchor = reactable[-1]
        relation = {"rel_type": "m.annotation", "event_id": anchor, "key": key}
        self.users["peer1"].send(room, "m.reaction", {"m.relates_to": relation})

        def shown() -> bool:
            for item in (self.client.snapshot(room) or {}).get("items", []):
                if item.get("eventId") == anchor:
                    return any(found.get("key") == key for found in item["reactions"])
            return False

        self.client.until(shown, f"waiting for {key} in {label}")

    def tested_client(self) -> Client:
        launch = Launch(self.options.binary, stall_limit=self.options.stall_limit)
        directory = self.options.directory
        return Client(launch, directory / "client", directory / "client.log")

    def restart_tested(self) -> None:
        assert self.client
        self.client.shutdown()
        self.client = self.tested_client()
        self.client.configure()

    def wake_tested(self) -> None:
        if self.client:
            self.client.notify()

    def room_list(self) -> list[dict]:
        assert self.client
        listed = self.client.command("room_list")
        return listed["rooms"] if isinstance(listed, dict) else listed

    def result(self, blocked: str | None) -> dict:
        log = self.options.directory / "client.log"
        tail = log.read_text(errors="replace").splitlines()[-LOG_TAIL_LINES:] if blocked else []
        return {
            "log": tail,
            "seed": self.options.seed,
            "length": self.options.length,
            "server": self.options.server,
            "build": str(self.options.binary),
            "peerBuild": str(self.options.peer_binary),
            "blocked": blocked,
            "steps": self.outcomes,
            "barriers": self.barriers,
            "surfaces": self.surfaces,
        }


def plain(body: str) -> dict:
    return {"msgtype": "m.text", "body": body}


def undecryptable_content() -> dict:
    """An event of the right shape that no key will ever open, which is all a
    script without a crypto stack can contribute to an encrypted room."""
    return {
        "algorithm": "m.megolm.v1.aes-sha2",
        "ciphertext": "AwgAEhA",
        "device_id": "NOSUCHDEVICE",
        "sender_key": "A" * 43,
        "session_id": "B" * 43,
    }


def execute(options: Options, steps: list[dict]) -> dict:
    """The result of a run. A run a build cannot get through says why in
    `blocked`, which is never mistaken for agreement: see `compare.py`."""
    options.directory.mkdir(parents=True, exist_ok=True)
    data = options.directory / "client"
    data.mkdir(exist_ok=True)
    server = homeserver(
        options.server, options.directory / "server", options.continuwuity, options.synapse_image
    )
    with server, Proxy(server.url) as proxy:
        run = Run(options, steps, server, proxy)
        if not server.expands_me:
            proxy.names_me_as = run.users[TESTED].user_id
        proxy.listeners.append(run.wake_tested)
        for plan in (*ROOMS, CLOCK):
            run.create(plan)
        run.client = run.tested_client()
        peer: Client | None = None
        blocked = None
        try:
            run.client.configure()
            run.client.login(proxy.url, TESTED, PASSWORD, None)
            for index, step in enumerate(steps):
                run.perform(index, step)
            peer = start_peer(run, options)
            proxy.listeners.append(peer.notify)
            surfaces = Surfaces(run, peer)
            run.surfaces = surfaces.results
            surfaces.perform()
            final = len(steps)
            run.perform(final, {"op": "barrier", "index": final})
        except CommandFailed as failure:
            blocked = f"{failure.cmd}: {failure.code}"
        except (ClientDied, HeadlessError) as failure:
            blocked = f"{type(failure).__name__}: {failure}"
        finally:
            run.client.close()
            if peer:
                peer.close()
        return run.result(blocked)


def save(result: dict, path: Path) -> None:
    path.write_text(json.dumps(result, ensure_ascii=False, indent=1, sort_keys=True))
