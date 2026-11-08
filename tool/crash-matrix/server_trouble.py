#!/usr/bin/env python3
"""Sends and syncs through a server in trouble, on a real homeserver.

Each kind of trouble hits the sends and then the sync of a client that stays
up, and last the answer to a send that did reach the server gets lost. What was
sent has to reach the server once, what the server got has to reach the client,
and nobody has to do anything for it. Once for an encrypted room is what a
second client reads there: transactions can't tell a message sent again under a
new one. Exit status: 0 it all recovered; a run that does not finish ends in the
stall limit's exception.
"""

from __future__ import annotations

import argparse
import sys
import tempfile
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "stack-diff"))

from harness.fences import item_by_event
from harness.headless import Client, Launch
from harness.homeservers import REGISTRATION_TOKEN, Continuwuity, Synapse
from harness.matrix import PASSWORD, register
from harness.proxy import SEND_PATH, SYNC_PATH, Proxy

CUT_OFF = None
TROUBLES = (429, 500, 502, 503, CUT_OFF)
ANSWERS_PER_TROUBLE = 3
LOST_ANSWER = "the answer got lost"
LAST = "last"


def create_room(client: Client, encrypted: bool) -> str:
    created = client.command(
        "create_room",
        {
            "name": "trouble",
            "inviteUserIds": [],
            "joinRule": "invite",
            "publishInDirectory": False,
            "isEncrypted": encrypted,
        },
    )
    return created if isinstance(created, str) else created["roomId"]


def sends_get_through(client: Client, proxy: Proxy, room: str, trouble: int | None) -> None:
    proxy.make_trouble(SEND_PATH, [trouble] * ANSWERS_PER_TROUBLE)
    accepted_before = set(proxy.accepted)
    client.command("send_message", {"roomId": room, "body": f"through {trouble}", "mentions": []})

    def accepted() -> set[str]:
        return set(proxy.accepted) - accepted_before

    new = client.until(accepted, f"waiting for the send through {trouble}")
    for transaction in new:
        events = set(proxy.accepted[transaction])
        assert len(events) == 1, f"{transaction} became {events}"


def answer_gets_lost(client: Client, proxy: Proxy, room: str) -> None:
    """Its command only answers once the client heard back from a retry."""
    lost_before = len(proxy.answers_lost)
    proxy.lose_send_answers(True)
    sending = client.start(
        "send_message", {"roomId": room, "body": LOST_ANSWER, "mentions": []}
    )
    client.until(
        lambda: len(proxy.answers_lost) > lost_before, "waiting for the send to reach the server"
    )
    proxy.lose_send_answers(False)
    client.response(sending)


def sync_gets_through(client: Client, proxy: Proxy, peer, room: str, trouble: int | None) -> None:
    proxy.make_trouble(SYNC_PATH, [trouble] * ANSWERS_PER_TROUBLE)
    event = peer.send(room, "m.room.message", {"msgtype": "m.text", "body": f"sync {trouble}"})
    client.until(lambda: item_by_event(client, room, event), f"waiting for {event}")
    client.until(lambda: not proxy.troubles, f"waiting for the sync through {trouble}")


def not_once(seen: Counter, sent: list[str]) -> dict[str, int]:
    """What of `sent` did not arrive exactly once, with how often it did."""
    return {body: seen[body] for body in sent if seen[body] != 1}


def read_by(reader: Client, sender: Client, room: str) -> Counter:
    """All that `sender` sent, as `reader` can read it: behind a last message,
    which the send queue and then sync put after all earlier ones."""
    sender.command("send_message", {"roomId": room, "body": LAST, "mentions": []})

    def last_arrived() -> bool:
        snapshot = reader.snapshot(room) or {"items": []}
        return any(item.get("body") == LAST for item in snapshot["items"])

    reader.until(last_arrived, "waiting for the last message at the reader")
    reader.command("retry_room_decryption", {"roomId": room})

    def settled() -> dict | None:
        snapshot = reader.snapshot(room) or {"items": []}
        busy = any(item.get("decryption") == "decrypting" for item in snapshot["items"])
        return None if busy else snapshot

    items = reader.until(settled, "waiting for the room to settle at the reader")["items"]
    unreadable = [item for item in items if item["content"]["kind"] == "unableToDecrypt"]
    assert not unreadable, f"{len(unreadable)} messages the reader can't read"
    return Counter(item.get("body") for item in items)


def join_as_reader(client: Client, reader: Client, reader_user, room: str) -> None:
    """Returns once `client` knows of the reader, so that its keys go there."""
    client.command("timeline_open", {"roomId": room})
    client.command("invite_user_to_room", {"roomId": room, "userId": reader_user.user_id})
    reader_user.join(room)
    hello = reader_user.send(room, "m.room.message", {"msgtype": "m.text", "body": "hello"})
    client.until(lambda: item_by_event(client, room, hello), "waiting for the reader to join")
    reader.command("timeline_open", {"roomId": room})


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", type=Path, required=True)
    parser.add_argument("--server", choices=("continuwuity", "synapse"), default="synapse")
    parser.add_argument("--continuwuity", type=Path)
    parser.add_argument("--synapse-image")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as scratch:
        directory = Path(scratch)
        server_directory = directory / "server"
        server_directory.mkdir()
        server = (
            Synapse(server_directory, args.synapse_image)
            if args.server == "synapse"
            else Continuwuity(server_directory, args.continuwuity)
        )
        with server, Proxy(server.url) as proxy:
            register(server.url, "admin", server.first_registration_token())
            user = register(server.url, "trouble", REGISTRATION_TOKEN)
            peer = register(server.url, "peer", REGISTRATION_TOKEN)
            reader_user = register(server.url, "reader", REGISTRATION_TOKEN)
            (directory / "client").mkdir()
            client = Client(Launch(args.build), directory / "client", directory / "client.log")
            proxy.listeners.append(client.notify)
            client.configure()
            client.login(proxy.url, user.username, PASSWORD, None)
            plain = create_room(client, encrypted=False)
            secret = create_room(client, encrypted=True)
            client.command("invite_user_to_room", {"roomId": plain, "userId": peer.user_id})
            peer.join(plain)
            client.command("timeline_open", {"roomId": plain})
            (directory / "reader").mkdir()
            reader = Client(Launch(args.build), directory / "reader", directory / "reader.log")
            reader.configure()
            reader.login(server.url, reader_user.username, PASSWORD, None)
            join_as_reader(client, reader, reader_user, secret)
            for trouble in TROUBLES:
                sends_get_through(client, proxy, plain, trouble)
                sends_get_through(client, proxy, secret, trouble)
                sync_gets_through(client, proxy, peer, plain, trouble)
                print(f"recovered from {trouble}", flush=True)
            answer_gets_lost(client, proxy, plain)
            answer_gets_lost(client, proxy, secret)
            sent = [f"through {trouble}" for trouble in TROUBLES] + [LOST_ANSWER]
            seen_in_secret = read_by(reader, client, secret)
            assert not not_once(seen_in_secret, sent), not_once(seen_in_secret, sent)
            client.command("send_message", {"roomId": plain, "body": LAST, "mentions": []})
            bodies = client.until(
                lambda: (
                    found
                    if LAST in (found := Counter(m["content"].get("body") for m in user.messages(plain)))
                    else None
                ),
                "waiting for the last message on the server",
            )
            assert not not_once(bodies, sent), not_once(bodies, sent)
            reader.close()
            client.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
