"""What a user of the SDK-based build leaves behind: a data directory with two
signed-in accounts, in every state an upgrade has to carry over.

`Peer` is the rest of the world, a client of its own that is never upgraded.
"""

from __future__ import annotations

import json
import time
from dataclasses import dataclass, field
from pathlib import Path

from harness.headless import Client, Launch
from harness.matrix import PASSWORD, User, quote, register
from harness.proxy import Proxy

TEXT_BATCH = 70
ENCRYPTION = {"type": "m.room.encryption", "state_key": "", "content": {"algorithm": "m.megolm.v1.aes-sha2"}}


@dataclass
class Manifest:
    """What the data directory should hold, for whoever checks it later."""

    homeserver: str
    accounts: dict[str, dict] = field(default_factory=dict)
    peer: dict = field(default_factory=dict)

    def write(self, path: Path) -> None:
        path.write_text(json.dumps(self.__dict__, indent=2, sort_keys=True) + "\n")


def account_named(client: Client, user_id: str) -> str:
    listed = client.command("list_accounts")["accounts"]
    return next(account["id"] for account in listed if account["userId"] == user_id)


def items(client: Client, room: str, account: str | None = None) -> list[dict]:
    snapshot = client.command("timeline_snapshot", {"timelineKey": room}, account)
    return (snapshot or {"items": []})["items"]


def item_with_body(client: Client, room: str, body: str, account: str | None = None) -> dict:
    def found() -> dict | None:
        return next((item for item in items(client, room, account) if item.get("body") == body), None)

    return client.until(found, f"waiting for {body!r} in {room}")


def listed_room(client: Client, room: str, account: str | None) -> dict | None:
    listed = client.command("room_list", {}, account)
    rooms = listed["rooms"] if isinstance(listed, dict) else listed
    return next((entry for entry in rooms if entry["id"] == room), None)


def join(client: Client, room: str, account: str | None = None) -> None:
    found = client.until(lambda: listed_room(client, room, account), f"waiting for {room}")
    if found["isInvited"]:
        client.command("accept_room_invite", {"roomId": room}, account)
    client.until(
        lambda: (entry := listed_room(client, room, account)) and not entry["isInvited"],
        f"waiting to be in {room}",
    )
    client.command("timeline_open", {"roomId": room}, account)


def say(client: Client, room: str, body: str, account: str | None = None, **more) -> str:
    args = {"roomId": room, "body": body, "mentions": [], **more}
    return client.command("send_message", args, account)["eventId"]


def draft(client: Client, room: str, account: str | None, slot: str, thread: str | None, text: str, target=None) -> dict:
    data = {"plainText": text, "htmlText": None, "target": target}
    args = {"roomId": room, "slot": slot, "draft": data}
    if thread:
        args["threadRootEventId"] = thread
    client.command("save_composer_draft", args, account)
    return {"room": room, "slot": slot, "thread": thread, "text": text, "target": target}


def what_is_seen(client: Client, account: dict) -> dict:
    """The room list and the open timelines, as the user sees them."""
    rooms = account["rooms"]
    joined = [room for name, room in rooms.items() if name not in ("left", "pending")]
    for room in joined:
        client.command("timeline_open", {"roomId": room}, account["id"])
    listed = client.command("room_list", {}, account["id"])
    return {
        "rooms": listed["rooms"] if isinstance(listed, dict) else listed,
        "timelines": {room: items(client, room, account["id"]) for room in joined},
    }


def run_workload(
    launch: Launch,
    data_dir: Path,
    peer_dir: Path,
    homeserver: str,
    registration_token: str | None,
    proxy: Proxy,
    log_dir: Path,
) -> tuple[Manifest, Client]:
    """Leaves `data_dir` as a client that was shut down does, and returns the
    peer, which goes on running."""
    stamp = str(time.time_ns())
    first = register(homeserver, f"first{stamp}", registration_token)
    second = register(homeserver, f"second{stamp}", registration_token)
    other = register(homeserver, f"peer{stamp}", registration_token)
    knocker = register(homeserver, f"knocker{stamp}", registration_token)
    manifest = Manifest(homeserver=proxy.url)

    peer = Client(launch, peer_dir, log_dir / "peer.log")
    peer.configure()
    peer.login(homeserver, other.username, PASSWORD, None)

    client = Client(launch, data_dir, log_dir / "client.log")
    client.configure()
    client.login(proxy.url, first.username, PASSWORD, None)
    first_id = account_named(client, first.user_id)
    client.until(lambda: proxy.device_keys_uploaded, "waiting for the device keys")

    public = {"preset": "public_chat"}
    private = {"preset": "private_chat", "initial_state": [ENCRYPTION]}
    encrypted = other.create_room(name="Encrypted", invite=[first.user_id, second.user_id], **private)
    direct = other.create_room(invite=[first.user_id], is_direct=True, **private)
    plain = other.create_room(name="Plain", topic="Plain talk", invite=[first.user_id], **public)
    long = other.create_room(name="Long", invite=[first.user_id], **public)
    space = other.create_room(
        name="Space", invite=[first.user_id], creation_content={"type": "m.space"}, **public
    )
    left = other.create_room(name="Left", invite=[first.user_id], **public)
    pending = other.create_room(name="Pending invite", **public)
    other.state(space, "m.space.child", {"via": ["localhost"]}, plain)
    for index in range(TEXT_BATCH):
        other.send(long, "m.room.message", {"msgtype": "m.text", "body": f"Long {index}"})

    for room in (encrypted, direct, plain, long, space, left):
        join(client, room, first_id)
    peer_id = account_named(peer, other.user_id)
    for room in (encrypted, direct):
        join(peer, room, peer_id)

    introduced = say(client, encrypted, "From first", first_id)
    item_with_body(peer, encrypted, "From first", peer_id)
    root = say(peer, encrypted, "Thread root", peer_id)
    item_with_body(client, encrypted, "Thread root", first_id)
    say(peer, encrypted, "In the thread", peer_id, threadRootEventId=root)
    reply = say(peer, encrypted, "A reply", peer_id, replyToEventId=introduced)
    item_with_body(client, encrypted, "A reply", first_id)
    client.command(
        "edit_message",
        {"roomId": encrypted, "eventId": introduced, "body": "From first, edited", "mentions": []},
        first_id,
    )
    item_with_body(client, encrypted, "From first, edited", first_id)
    client.command("toggle_reaction", {"roomId": encrypted, "eventId": reply, "key": "+1"}, first_id)
    gone = say(peer, encrypted, "To be deleted", peer_id)
    item_with_body(client, encrypted, "To be deleted", first_id)
    peer.command("delete_message", {"roomId": encrypted, "eventId": gone}, peer_id)
    say(client, direct, "Hello direct", first_id)
    item_with_body(peer, direct, "Hello direct", peer_id)
    say(peer, direct, "Direct answer", peer_id)
    item_with_body(client, direct, "Direct answer", first_id)

    plain_read = other.send(plain, "m.room.message", {"msgtype": "m.text", "body": "Plain read"})
    item_with_body(client, plain, "Plain read", first_id)
    client.command("mark_room_as_read", {"roomId": plain}, first_id)
    other.send(plain, "m.room.message", {"msgtype": "m.text", "body": "Plain unread"})
    item_with_body(client, plain, "Plain unread", first_id)
    deleted = other.send(plain, "m.room.message", {"msgtype": "m.text", "body": "Plain deleted"})
    item_with_body(client, plain, "Plain deleted", first_id)
    other.redact(plain, deleted)
    client.command("set_room_marked_unread", {"roomId": direct, "unread": True}, first_id)
    client.command("set_room_pinned", {"roomId": plain, "isPinned": True}, first_id)
    client.command("timeline_load_previous", {"roomId": long, "limit": 20}, first_id)
    client.command("leave_room", {"roomId": left}, first_id)
    client.command("update_account_profile", {"displayName": "First Person", "avatar": {"kind": "keep"}}, first_id)
    client.command("account_info", {}, first_id)
    client.command("record_recent_emoji", {"emoji": ["+1"]}, first_id)
    key = client.command("enable_backup", {}, first_id)

    knocking = first.create_room(name="Knocking", **public)
    first.state(knocking, "m.room.join_rules", {"join_rule": "knock"})
    join(client, knocking, first_id)
    knocker.call("POST", f"/knock/{quote(knocking)}", {})
    def knock_requests() -> list:
        client.command("room_members", {"roomId": knocking}, first_id)
        return client.command("knock_requests", {"roomId": knocking}, first_id)["requests"]
    client.until(knock_requests, "waiting for the knock")
    client.command("mark_knock_requests_seen", {"roomId": knocking, "userIds": [knocker.user_id]}, first_id)

    other.invite(pending, first.user_id)
    client.until(lambda: listed_room(client, pending, first_id), "waiting for the late invite")

    drafts = [
        draft(client, encrypted, first_id, "message", None, "Unfinished message"),
        draft(client, plain, first_id, "message", None, "Unfinished reply", {"kind": "reply", "eventId": plain_read}),
        draft(client, encrypted, first_id, "edit", None, "Unfinished edit", {"kind": "edit", "eventId": introduced}),
        draft(client, encrypted, first_id, "message", root, "Unfinished thread reply"),
    ]

    status = client.command("verification_status", {}, first_id)
    client.login(proxy.url, second.username, PASSWORD, None)
    second_id = account_named(client, second.user_id)
    join(client, encrypted, second_id)
    # Its own message: on Synapse the SDK-based peer never asks for the devices
    # of this member, so a message of the peer's stays undecryptable here.
    say(client, encrypted, "For the second account", second_id)
    item_with_body(client, encrypted, "For the second account", second_id)
    second_drafts = [draft(client, encrypted, second_id, "message", None, "Second account draft")]
    client.command("switch_account", {"accountId": first_id})
    client.until(lambda: listed_room(client, plain, first_id), "waiting for the first account to run")
    client.command("timeline_open", {"roomId": plain}, first_id)

    proxy.hold_sends()
    client.start("send_message", {"roomId": plain, "body": "Queued text", "mentions": []}, first_id)
    client.until(lambda: proxy.held_sends, "waiting for the send to be held")
    item = item_with_body(client, plain, "Queued text", first_id)
    proxy.set_offline(True)
    attachment = data_dir.parent / "queued.txt"
    attachment.write_text("Queued file")
    file_args = {
        "roomId": plain, "fileName": "queued.txt", "mimeType": "text/plain",
        "sourcePath": str(attachment), "fileSize": attachment.stat().st_size,
    }
    client.command("send_file", file_args, first_id)
    manifest.accounts = {
        first.user_id: {
            "id": first_id,
            "recoveryKey": key,
            "verification": status,
            "drafts": drafts,
            "queued": item.get("transactionId"),
            "rooms": {
                "encrypted": encrypted, "direct": direct, "plain": plain, "long": long,
                "space": space, "left": left, "pending": pending, "knocking": knocking,
            },
            "knocker": knocker.user_id,
        },
        second.user_id: {"id": second_id, "drafts": second_drafts, "rooms": {"encrypted": encrypted}},
    }
    manifest.peer = {"userId": other.user_id, "username": other.username, "id": peer_id}
    manifest.accounts[first.user_id]["seen"] = what_is_seen(client, manifest.accounts[first.user_id])
    proxy.drop_held_sends()
    client.shutdown()
    proxy.set_offline(False)
    return manifest, peer
