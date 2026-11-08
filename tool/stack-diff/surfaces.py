"""What a build has to get through besides the seeded workload.

Each surface is a fixed series of steps that the same seed-independent script
runs against the tested client, together with a real encrypted peer: a second
client with a crypto stack of its own, which the Matrix API users of the
workload are not. A surface ends with what the tested client shows, normalized
as everything else, so that it takes part in the comparison.

A surface a build can't do yet is not a pass: `REQUIRED_SURFACES` is what a
comparison asks for, and `compare.gaps` turns all that isn't `EXERCISED` into
exit status 2. See the README for which migration task lights up which surface.
"""

from __future__ import annotations

import hashlib
import struct
import zlib
from functools import partial
from pathlib import Path
from typing import TYPE_CHECKING, Any, Callable

from harness.fences import item_by_event, settled_item, to_device_fence
from harness.headless import Client, CommandFailed, Launch
from harness.matrix import PASSWORD, quote
from normalize import (
    TIMESTAMP_KEYS,
    content_of,
    keyed_by,
    normalize_timeline,
    normalize_verification,
    rank_timestamps,
    rewrite_ids,
    strip_run_specifics,
)
from workload import PEER, TESTED

if TYPE_CHECKING:
    from run import Run

NOT_PORTED = "notPorted"
# Older builds only; the command surface of this one has no such command.
OLDER_BUILDS_PIN = "set_room_pinned"
EXERCISED, UNCOVERED = "exercised", "uncovered"

CONVERSATION = "encryptedConversation"
DRAFTS = "drafts"
MEMBERS = "membersAndPowerLevels"
SHIELDS = "verificationShields"
SAS = "sasVerification"
MEDIA = "media"
ATTACHMENTS = "attachments"
OFFLINE = "offlineRecovery"
NOTIFICATIONS = "notificationMode"
PUSH_RULES = "pushRulesAndKeywords"
KEY_BACKUP = "keyBackup"
BACKUP_RESTORE = "backupRestore"
IDENTITY_CHANGE = "identityChange"
IDENTITY_RESET = "identityReset"
ORGANIZING = "favouritesAndFolders"
SPACES = "spaces"
KNOCKING = "knocking"
THREADS = "threadsEditsAndPins"
# In the order they run. The last two change identities for good.
REQUIRED_SURFACES = (
    CONVERSATION,
    DRAFTS,
    MEMBERS,
    ORGANIZING,
    SPACES,
    KNOCKING,
    SHIELDS,
    SAS,
    MEDIA,
    ATTACHMENTS,
    OFFLINE,
    NOTIFICATIONS,
    THREADS,
    PUSH_RULES,
    KEY_BACKUP,
    BACKUP_RESTORE,
    IDENTITY_CHANGE,
    IDENTITY_RESET,
)
# The room a surface works in comes from another one.
BUILDS_ON = {
    DRAFTS: (CONVERSATION,),
    SHIELDS: (CONVERSATION,),
    SAS: (CONVERSATION,),
    MEDIA: (CONVERSATION,),
    ATTACHMENTS: (CONVERSATION,),
    OFFLINE: (CONVERSATION,),
    NOTIFICATIONS: (MEMBERS,),
    PUSH_RULES: (NOTIFICATIONS,),
    BACKUP_RESTORE: (CONVERSATION, KEY_BACKUP),
    IDENTITY_CHANGE: (SAS,),
    ORGANIZING: (MEMBERS,),
    SPACES: (MEMBERS,),
    THREADS: (MEMBERS,),
}

SECRET_ROOM = "e2ee"
OWN_ROOM = "own"
KEYWORD = "comet"
OWN_SPACE = "ownSpace"
DOOR_ROOM = "door"
IMAGE_SIDE = 2
MODERATOR_LEVEL = 50
ATTACHMENT_SIZE = 300_000
# More than any homeserver allows. The file stays sparse: nothing may read it.
SIZE_NO_SERVER_ALLOWS = 1 << 40
NOT_A_RECOVERY_KEY = "EsTc not a key"


def tiny_png(red: int) -> bytes:
    """A real image of `IMAGE_SIDE` pixels a side, the same in every run."""

    def chunk(kind: bytes, data: bytes) -> bytes:
        checked = kind + data
        return struct.pack(">I", len(data)) + checked + struct.pack(">I", zlib.crc32(checked))

    header = struct.pack(">IIBBBBB", IMAGE_SIDE, IMAGE_SIDE, 8, 2, 0, 0, 0)
    row = b"\0" + bytes((red, 0, 0)) * IMAGE_SIDE
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", header)
        + chunk(b"IDAT", zlib.compress(row * IMAGE_SIDE))
        + chunk(b"IEND", b"")
    )


def digest(data: bytes | None) -> str | None:
    return hashlib.sha256(data).hexdigest() if data is not None else None


class WrongCounts(Exception):
    """A client counted against what the push rules say."""


def keyword_counts(before: dict, plain: dict, keyword: dict) -> dict:
    """What each message added to the room's counts. Both builds being wrong
    the same way would not show in comparing them."""
    fields = ("unreadCount", "unreadMentionsCount")
    added = {
        "plain": {field: plain[field] - before[field] for field in fields},
        "keyword": {field: keyword[field] - plain[field] for field in fields},
    }
    if any(added["plain"].values()) or not all(added["keyword"].values()):
        raise WrongCounts(str(added))
    return {**added, "notificationMode": keyword["notificationMode"]}


def own_status(client: Client) -> dict:
    return client.command("verification_status")


def other_device_trusted(status: dict, trusted: bool) -> bool:
    others = [device for device in status["devices"] if not device["isCurrentDevice"]]
    return bool(others) and all(device["isCrossSigned"] == trusted for device in others)


def own_device_trusted(status: dict) -> bool:
    return any(device["isCurrentDevice"] and device["isCrossSigned"] for device in status["devices"])


def identity_reset(client: Client) -> dict:
    """Runs a reset through its password prompt, and tells what it asked for."""
    asked = client.command("start_identity_reset")
    done = client.command("submit_identity_reset_password", {"password": PASSWORD})
    return {"asked": asked, "done": done}


def without_times(value: Any) -> Any:
    if isinstance(value, list):
        return [without_times(item) for item in value]
    if isinstance(value, dict):
        kept = {key: item for key, item in value.items() if key not in TIMESTAMP_KEYS}
        return {key: without_times(item) for key, item in kept.items()}
    return value


def rooms_of(client: Client) -> list[dict]:
    listed = client.command("room_list")
    return listed["rooms"] if isinstance(listed, dict) else listed


def attachment_of(item: dict, name: str) -> str | None:
    """The media source of `item` if it is the attachment called `name`."""
    content = content_of(item)
    audio = content.get("audio") or {}
    file = content.get("file") or {}
    candidates = (
        (audio.get("fileName"), audio.get("source")),
        (file.get("name"), file.get("source")),
    )
    if not item.get("eventId"):
        return None
    return next((source for found, source in candidates if found == name), None)


def join_when_invited(client: Client, room: str, who: str) -> None:
    def summary() -> dict | None:
        return next((entry for entry in rooms_of(client) if entry["id"] == room), None)

    client.until(summary, f"waiting for {who} to be invited")
    client.command("accept_room_invite", {"roomId": room})
    client.until(
        lambda: (entry := summary()) and not entry["isInvited"], f"waiting for {who} to join"
    )


def pin_room(client: Client, room: str, pinned: bool) -> None:
    """Pins `room` or lets go of the pin. Builds before low priority only pin,
    with a command that took its place and that newer builds answer
    `notPorted`, as older ones do the newer command."""
    try:
        priority = "favourite" if pinned else "normal"
        client.command("set_room_priority", {"roomId": room, "priority": priority})
    except CommandFailed as failure:
        if failure.code != NOT_PORTED:
            raise
        client.command(OLDER_BUILDS_PIN, {"roomId": room, "isPinned": pinned})


class Surfaces:
    def __init__(self, run: "Run", peer: Client):
        self.run = run
        self.peer = peer
        self.results: dict[str, dict] = {}
        self.marks = 0
        self.said_before_the_new_device: str | None = None
        self.restored: Client | None = None

    @property
    def tested(self) -> Client:
        assert self.run.client
        return self.run.client

    @property
    def secret(self) -> str:
        return self.run.room_ids[SECRET_ROOM]

    # Running them.

    def perform(self) -> dict[str, dict]:
        try:
            for name in REQUIRED_SURFACES:
                self.results[name] = self.outcome(name, partial(STEPS[name], self))
        finally:
            if self.restored:
                self.restored.close()
        return self.results

    def outcome(self, name: str, step: Callable[[], dict]) -> dict:
        for base in BUILDS_ON.get(name, ()):
            if self.results[base]["state"] != EXERCISED:
                return {"state": UNCOVERED, "why": f"needs {base}"}
        try:
            return {"state": EXERCISED, "export": step()}
        except CommandFailed as failure:
            if failure.code != NOT_PORTED:
                raise
            return {"state": UNCOVERED, "why": f"{failure.cmd} is not ported"}

    # What the surfaces build on.

    def label(self, event_id: str, label: str) -> str:
        self.run.remember(label, event_id)
        return event_id

    def peer_says(self, body: str, label: str) -> str:
        answer = self.peer.command(
            "send_message", {"roomId": self.secret, "body": body, "mentions": []}
        )
        return self.label(answer["eventId"], label)

    def tested_says(self, body: str, label: str) -> str:
        answer = self.tested.command(
            "send_message", {"roomId": self.secret, "body": body, "mentions": []}
        )
        event_id = self.label(answer["eventId"], label)
        self.await_item(self.peer, event_id, f"{label} at the peer")
        return event_id

    def await_item(self, client: Client, event_id: str, what: str) -> None:
        client.until(lambda: item_by_event(client, self.secret, event_id), f"waiting for {what}")

    def await_readable(self, event_id: str, what: str) -> dict:
        """The item `event_id` once both its ways in have passed it: the sync
        that brings the event, and the to-device messages that bring its key."""
        self.await_item(self.tested, event_id, what)
        self.marks += 1
        to_device_fence(
            self.tested,
            self.run.proxy,
            self.run.users["peer1"],
            self.run.users[TESTED].user_id,
            f"surface mark {self.marks}",
        )
        return settled_item(self.tested, self.secret, event_id)

    def timeline(self) -> dict | None:
        return normalize_timeline(self.tested.snapshot(self.secret), self.run.labels)

    def at_peer(self, event_id: str) -> dict:
        """What became of a message of the tested client at the other end. Only
        that: the peer is not what is being compared."""
        snapshot = self.peer.snapshot(self.secret) or {"items": []}
        shown = [item for item in snapshot["items"] if item.get("eventId") == event_id]
        return {
            "times": len(shown),
            "readable": [content_of(item)["kind"] != "unableToDecrypt" for item in shown],
        }

    def exported(self, value: Any) -> Any:
        return strip_run_specifics(rewrite_ids(value, self.run.labels))

    # The surfaces.

    def conversation(self) -> dict:
        """Two real crypto stacks in one room, and each reads the other. The
        invite waits for the keys of the tested device, because a server may
        never mention keys uploaded before two users shared a room."""
        run = self.run
        self.tested.until(lambda: run.proxy.device_keys_uploaded, "waiting for the device keys")
        created = self.peer.command(
            "create_room",
            {
                "name": "Encrypted",
                "inviteUserIds": [],
                "joinRule": "invite",
                "publishInDirectory": False,
                "isEncrypted": True,
            },
        )
        room = created if isinstance(created, str) else created["roomId"]
        run.room_ids[SECRET_ROOM] = room
        run.labels.name(room, f"room:{SECRET_ROOM}")
        self.peer.command("timeline_open", {"roomId": room})
        self.peer.command(
            "invite_user_to_room", {"roomId": room, "userId": run.users[TESTED].user_id}
        )
        join_when_invited(self.tested, room, "the tested client")
        run.joined.add(SECRET_ROOM)
        self.tested.command("timeline_open", {"roomId": room})
        # The peer shares keys with the devices its sync told it about, and the
        # sync that brings this message brought those.
        hello = self.tested_says("hello from the tested client", "e2ee.hello")
        incoming = self.peer_says("hello from the peer", "e2ee.answer")
        self.await_readable(incoming, "the answer of the peer")
        return {"timeline": self.timeline(), "atPeer": self.at_peer(hello)}

    def drafts(self) -> dict:
        """Saved, and read back after a restart, which is what they are for."""
        target = self.run.event_ids["e2ee.answer"]
        own = self.run.event_ids["e2ee.hello"]
        room = self.secret
        drafts = {
            "message": {
                "plainText": "a draft",
                "htmlText": "<b>a</b> draft",
                "target": {"kind": "reply", "eventId": target},
            },
            "edit": {
                "plainText": "an edit",
                "htmlText": None,
                "target": {"kind": "edit", "eventId": own},
            },
        }
        for slot, draft in drafts.items():
            args = {"roomId": room, "slot": slot, "draft": draft}
            self.tested.command("save_composer_draft", args)
        self.run.restart_tested()
        self.tested.command("timeline_open", {"roomId": room})
        return {
            slot: self.exported(
                self.tested.command("load_composer_draft", {"roomId": room, "slot": slot})
            )
            for slot in drafts
        }

    def members(self) -> dict:
        """A room of the tested client, where its own commands decide."""
        run = self.run
        created = self.tested.command(
            "create_room",
            {
                "name": "Own",
                "inviteUserIds": [],
                "joinRule": "invite",
                "publishInDirectory": False,
                "isEncrypted": False,
            },
        )
        room = created if isinstance(created, str) else created["roomId"]
        run.room_ids[OWN_ROOM] = room
        run.labels.name(room, f"room:{OWN_ROOM}")
        run.joined.add(OWN_ROOM)
        peer_id = run.users[PEER].user_id
        self.tested.command("invite_user_to_room", {"roomId": room, "userId": peer_id})
        join_when_invited(self.peer, room, "the peer")

        def member() -> dict | None:
            listed = self.tested.command("room_members", {"roomId": room})["members"]
            return next(
                (m for m in listed if m["userId"] == peer_id and m["membership"] == "joined"),
                None,
            )

        self.tested.until(member, "waiting for the peer to be a member")
        self.tested.command(
            "set_room_member_power_level",
            {"roomId": room, "userId": peer_id, "powerLevel": MODERATOR_LEVEL},
        )
        self.tested.until(
            lambda: (found := member()) and found["powerLevel"] == MODERATOR_LEVEL,
            "waiting for the new power level",
        )

        def levelled() -> bool:
            settings = self.peer.command("room_power_level_settings", {"roomId": room})
            return settings["ownLevel"] == MODERATOR_LEVEL

        self.peer.until(levelled, "waiting for the peer to see its power level")
        ids = [run.users[TESTED].user_id, peer_id]
        profiles = self.tested.command("room_member_profiles", {"roomId": room, "userIds": ids})
        return {
            "members": self.members_of(room),
            "profiles": self.exported(profiles),
            "details": self.exported(self.tested.command("room_details", {"roomId": room})),
            "powerLevels": self.exported(
                self.tested.command("room_power_level_settings", {"roomId": room})
            ),
        }

    def members_of(self, room: str) -> dict:
        listed = self.exported(self.tested.command("room_members", {"roomId": room}))
        return listed | {"members": keyed_by(listed["members"], lambda m: m["userId"])}

    def trust(self) -> dict:
        user = self.run.users[PEER].user_id
        return {
            "own": normalize_verification(self.tested.command("verification_status")),
            "peer": self.exported(
                self.tested.command("user_verification_status", {"userId": user})
            ),
            "warnings": self.exported(
                self.tested.command("room_identity_warnings", {"roomId": self.secret})
            ),
            "members": self.members_of(self.secret),
        }

    def shields(self) -> dict:
        """What an unverified peer looks like, in the room and on its messages."""
        event_id = self.peer_says("said while unverified", "e2ee.unverified")
        item = self.await_readable(event_id, "the unverified message")
        # The Matrix API has no crypto, which is what this shield is about.
        clear = self.run.users[PEER].send(
            self.secret, "m.room.message", {"msgtype": "m.text", "body": "said in the clear"}
        )
        self.label(clear, "e2ee.clear")
        self.await_item(self.tested, clear, "the message in the clear")
        in_clear = item_by_event(self.tested, self.secret, clear)
        return {
            **self.trust(),
            "shield": self.exported(item.get("shield")),
            "clearShield": self.exported(in_clear.get("shield")),
        }

    def sas(self) -> dict:
        """The tested client verifies the peer, and what that changes."""
        user = self.run.users[PEER].user_id
        tested_id = self.run.users[TESTED].user_id
        # A user is verified in a direct room, and one made by the request would
        # carry it before the peer is there to get it.
        created = self.tested.command("create_direct_chat", {"userId": user})
        direct = created if isinstance(created, str) else created["roomId"]
        self.run.labels.name(direct, "room:verification")
        join_when_invited(self.peer, direct, "the peer")
        self.tested.command("timeline_open", {"roomId": direct})
        self.peer.command("timeline_open", {"roomId": direct})
        self.tested.until(
            lambda: any(
                m["userId"] == user and m["membership"] == "joined"
                for m in self.tested.command("room_members", {"roomId": direct})["members"]
            ),
            "waiting for the peer in the direct room",
        )
        flow = self.tested.command("start_user_verification", {"userId": user})

        def flows_of(client: Client) -> list[dict]:
            return client.command("verification_status")["flows"]

        def flow_at(client: Client, state: str | None) -> dict | None:
            return next(
                (
                    found
                    for found in flows_of(client)
                    if found["flowId"] == flow and state in (None, found["state"])
                ),
                None,
            )

        self.peer.until(lambda: flow_at(self.peer, None), "waiting for the request at the peer")
        at_peer = {"userId": tested_id, "flowId": flow}
        at_tested = {"userId": user, "flowId": flow}
        self.peer.command("accept_sas_verification", at_peer)
        # The side that asked starts the comparison by itself, see `sas.rs`.
        compare = "readyToCompare"
        self.tested.until(lambda: flow_at(self.tested, compare), "waiting for the emoji")
        self.peer.until(lambda: flow_at(self.peer, compare), "waiting for the emoji at the peer")
        emoji = [flow_at(client, compare)["emojis"] for client in (self.tested, self.peer)]
        self.tested.command("confirm_sas_verification", at_tested)
        self.peer.command("confirm_sas_verification", at_peer)
        self.tested.until(lambda: flow_at(self.tested, "done"), "waiting for the verification")
        self.peer.until(lambda: flow_at(self.peer, "done"), "waiting for it at the peer")
        event_id = self.peer_says("said once verified", "e2ee.verified")
        item = self.await_readable(event_id, "the verified message")
        return {
            **self.trust(),
            "sameEmoji": emoji[0] == emoji[1],
            "shield": self.exported(item.get("shield")),
        }

    def send_image(self, client: Client, name: str, data: bytes) -> None:
        args = {
            "roomId": self.secret,
            "fileName": name,
            "mimeType": "image/png",
            "width": IMAGE_SIDE,
            "height": IMAGE_SIDE,
            "isSpoiler": False,
            "sendOriginal": True,
        }
        client.response(client.start("send_image", args, payload=data))

    def image_item(self, client: Client, name: str) -> dict:
        def sent() -> dict | None:
            snapshot = client.snapshot(self.secret) or {"items": []}
            return next(
                (
                    item
                    for item in snapshot["items"]
                    if (content_of(item).get("image") or {}).get("fileName") == name
                    and item.get("eventId")
                ),
                None,
            )

        return client.until(sent, f"waiting for {name}")

    def fetched_image(self, client: Client, item: dict) -> bytes | None:
        return client.fetch_bytes(
            "message_image",
            {
                "roomId": self.secret,
                "imageSource": content_of(item)["image"]["source"],
                "imageThumbnailSource": content_of(item)["image"].get("thumbnailSource"),
                "width": IMAGE_SIDE,
                "height": IMAGE_SIDE,
                "original": True,
            },
        )

    def media(self) -> dict:
        """An encrypted image each way, down to its bytes."""
        outgoing, incoming = tiny_png(200), tiny_png(100)
        self.send_image(self.tested, "from-tested.png", outgoing)
        seen_at_peer = self.image_item(self.peer, "from-tested.png")
        self.label(seen_at_peer["eventId"], "e2ee.outgoing-image")
        self.send_image(self.peer, "from-peer.png", incoming)
        sent_by_peer = self.image_item(self.peer, "from-peer.png")
        self.label(sent_by_peer["eventId"], "e2ee.incoming-image")
        item = self.await_readable(sent_by_peer["eventId"], "the image of the peer")
        return {
            "outgoingIntact": digest(self.fetched_image(self.peer, seen_at_peer))
            == digest(outgoing),
            "incomingIntact": digest(self.fetched_image(self.tested, item)) == digest(incoming),
            "timeline": self.timeline(),
        }

    def attachment_file(self, client: Client, name: str) -> tuple[Path, bytes]:
        data = hashlib.sha256(name.encode()).digest() * (ATTACHMENT_SIZE // 32)
        path = client.data_dir / name
        path.write_bytes(data)
        return path, data

    def send_video(self, client: Client, name: str) -> bytes:
        path, data = self.attachment_file(client, name)
        client.command(
            "send_video",
            {
                "roomId": self.secret,
                "fileName": name,
                "mimeType": "video/mp4",
                "sourcePath": str(path),
                "fileSize": len(data),
                "width": IMAGE_SIDE,
                "height": IMAGE_SIDE,
                "durationMillis": 1000,
            },
        )
        return data

    def send_audio(self, client: Client, name: str) -> bytes:
        path, data = self.attachment_file(client, name)
        client.command(
            "send_audio",
            {
                "roomId": self.secret,
                "fileName": name,
                "mimeType": "audio/ogg",
                "sourcePath": str(path),
                "durationMillis": 1000,
            },
        )
        return data

    def send_file(self, client: Client, name: str) -> bytes:
        path, data = self.attachment_file(client, name)
        client.command(
            "send_file",
            {
                "roomId": self.secret,
                "fileName": name,
                "mimeType": "application/octet-stream",
                "sourcePath": str(path),
                "fileSize": len(data),
            },
        )
        return data

    def attachment_at(self, client: Client, name: str) -> dict:
        def sent() -> dict | None:
            snapshot = client.snapshot(self.secret) or {"items": []}
            return next(
                (item for item in snapshot["items"] if attachment_of(item, name)), None
            )

        return client.until(sent, f"waiting for {name}")

    def fetched_attachment(self, client: Client, item: dict, name: str) -> bytes:
        answer = client.command(
            "message_media_file",
            {
                "roomId": self.secret,
                "mediaSource": attachment_of(item, name),
                "fileName": name,
            },
        )
        data = Path(answer["path"]).read_bytes()
        client.command("message_media_file_release", {"lease": answer["lease"]})
        return data

    def refusal_of_oversized_file(self) -> str | None:
        path = self.tested.data_dir / "oversized.bin"
        with open(path, "wb") as file:
            file.truncate(SIZE_NO_SERVER_ALLOWS)
        try:
            self.tested.command(
                "send_file",
                {
                    "roomId": self.secret,
                    "fileName": path.name,
                    "mimeType": "application/octet-stream",
                    "sourcePath": str(path),
                    "fileSize": SIZE_NO_SERVER_ALLOWS,
                },
            )
        except CommandFailed as failure:
            if failure.code == NOT_PORTED:
                raise
            return failure.code
        return None

    def attachments(self) -> dict:
        """A video, an audio message and a file each way, encrypted and down to
        their bytes, and what the upload limit of the server does to a file."""
        intact = {}
        sends = {"video": self.send_video, "audio": self.send_audio, "file": self.send_file}
        for kind, send in sends.items():
            outgoing, incoming = f"from-tested.{kind}", f"from-peer.{kind}"
            sent = send(self.tested, outgoing)
            seen_at_peer = self.attachment_at(self.peer, outgoing)
            self.label(seen_at_peer["eventId"], f"e2ee.outgoing-{kind}")
            intact[f"outgoing-{kind}"] = digest(
                self.fetched_attachment(self.peer, seen_at_peer, outgoing)
            ) == digest(sent)
            received = send(self.peer, incoming)
            sent_by_peer = self.attachment_at(self.peer, incoming)
            self.label(sent_by_peer["eventId"], f"e2ee.incoming-{kind}")
            item = self.await_readable(sent_by_peer["eventId"], f"the {kind} of the peer")
            intact[f"incoming-{kind}"] = digest(
                self.fetched_attachment(self.tested, item, incoming)
            ) == digest(received)
        return {
            "intact": intact,
            "oversizedFile": self.refusal_of_oversized_file(),
            "timeline": self.timeline(),
        }

    def offline(self) -> dict:
        """The connection goes, things happen on both sides, and it comes back:
        a message written meanwhile arrives once, and what was missed shows up
        by itself, without anybody paginating."""
        run = self.run
        run.proxy.set_offline(True)
        # Sync sits in a long poll, which only finds out when it ends.
        clock = run.room_ids["clock"]
        run.users["peer1"].send(clock, "m.room.message", {"msgtype": "m.text", "body": "wake"})
        self.tested.until(
            lambda: self.tested.command("sync_state")["state"] == "connecting",
            "waiting for the client to notice",
        )
        body = "written while offline"
        writing = self.tested.start(
            "send_message", {"roomId": self.secret, "body": body, "mentions": []}
        )

        def echoed() -> bool:
            snapshot = self.tested.snapshot(self.secret) or {"items": []}
            return any(item.get("body") == body for item in snapshot["items"])

        self.tested.until(echoed, "waiting for the local echo")
        missed = [self.peer_says(f"missed {n}", f"e2ee.missed.{n}") for n in (1, 2)]
        run.proxy.set_offline(False)
        sent = self.label(self.tested.response(writing)["ok"]["eventId"], "e2ee.offline")
        self.await_item(self.peer, sent, "the message written offline")
        readable = [self.await_readable(event, "a missed message") for event in missed]
        return {
            "timeline": self.timeline(),
            "missedReadable": [
                content_of(item)["kind"] != "unableToDecrypt" for item in readable
            ],
            "atPeer": self.at_peer(sent),
            "syncState": self.tested.command("sync_state")["state"],
        }

    def uploaded_keys(self) -> int:
        """Asked of the server, as the app has no point that says so: a build
        uploads in the background, or on `upload_room_keys`."""
        user = self.run.users[TESTED]
        version = user.call("GET", "/room_keys/version")["version"]
        rooms = user.call("GET", f"/room_keys/keys?version={version}")["rooms"]
        return sum(len(room["sessions"]) for room in rooms.values())

    def key_backup(self) -> dict:
        """The tested client makes a backup; a new device of the same user is
        turned down with a wrong recovery key and let in with the right one."""
        key = self.tested.command("enable_backup")
        enabled = self.tested.until(
            lambda: (status := own_status(self.tested))["recoveryState"] == "enabled"
            and status["keyBackupState"] == "active"
            and status,
            "waiting for the backup",
        )
        if self.results[CONVERSATION]["state"] == EXERCISED:
            self.said_before_the_new_device = self.tested_says(
                "said before the new device", "e2ee.beforeNewDevice"
            )
            self.tested.until(self.uploaded_keys, "waiting for the room keys in the backup")
        data = self.run.options.directory / "restored"
        data.mkdir(exist_ok=True)
        launch = Launch(self.run.options.binary, stall_limit=self.run.options.stall_limit)
        self.restored = Client(launch, data, self.run.options.directory / "restored.log")
        self.restored.configure()
        self.restored.login(self.run.url, TESTED, PASSWORD, None)
        restored = self.restored
        locked = restored.until(
            lambda: (status := own_status(restored))["recoveryState"] == "incomplete"
            and all(device["displayName"] for device in status["devices"])
            and status,
            "waiting for the new device to see the recovery and its own name",
        )
        try:
            restored.command("recover_with_key", {"recoveryKey": NOT_A_RECOVERY_KEY})
            refused = None
        except CommandFailed as failure:
            refused = failure.code
        restored.command("recover_with_key", {"recoveryKey": key})
        opened = restored.until(
            lambda: (status := own_status(restored))["recoveryState"] == "enabled"
            and status["keyBackupState"] == "active"
            and status["ownDeviceStatus"] == "verified"
            and status,
            "waiting for the new device to open the backup",
        )
        self.tested.until(
            lambda: other_device_trusted(own_status(self.tested), True),
            "waiting for the signed new device",
        )
        return {
            "enabled": normalize_verification(enabled),
            "beforeTheKey": normalize_verification(locked),
            "wrongKey": refused,
            "afterTheKey": normalize_verification(opened),
        }

    def backup_restore(self) -> dict:
        """The new device reads what was said before it existed, whose room key
        only the backup can give it."""
        restored = self.restored
        event_id = self.said_before_the_new_device
        assert restored and event_id
        restored.command("timeline_open", {"roomId": self.secret})
        item = restored.until(
            lambda: (found := item_by_event(restored, self.secret, event_id))
            and content_of(found)["kind"] != "unableToDecrypt"
            and found,
            "waiting for the new device to read the message",
        )
        return {"body": item["body"], "shield": self.exported(item.get("shield"))}

    def identity_change(self) -> dict:
        """A verified contact gets a new identity, which stands out until the
        verification is withdrawn."""
        user = self.run.users[PEER].user_id

        def status() -> str:
            answer = self.tested.command("user_verification_status", {"userId": user})
            return answer["status"]

        reset = identity_reset(self.peer)
        self.tested.until(
            lambda: status() == "verificationViolation", "waiting for the changed identity"
        )
        changed = self.trust()
        self.tested.command("acknowledge_identity_change", {"userId": user})
        self.tested.until(lambda: status() == "unverified", "waiting for the withdrawal")
        return {"peerReset": reset, "changed": changed, "acknowledged": self.trust()}

    def own_identity_reset(self) -> dict:
        """The tested client starts over, which takes its backup with it."""
        reset = identity_reset(self.tested)
        after = self.tested.until(
            lambda: (status := own_status(self.tested))["keyBackupState"] == "notSetUp"
            and status["recoveryState"] == "disabled"
            and status["ownDeviceStatus"] == "verified"
            and own_device_trusted(status)
            and other_device_trusted(status, False)
            and status,
            "waiting for the backup, recovery and the old signatures to go",
        )
        return {"reset": reset, "status": normalize_verification(after)}

    def notifications(self) -> dict:
        room = self.run.room_ids[OWN_ROOM]
        mode = "mentionsOnly"
        self.tested.command("set_room_notification_mode", {"roomId": room, "mode": mode})

        def details() -> dict | None:
            found = self.tested.command("room_details", {"roomId": room})
            return found if found["notificationMode"] == mode else None

        return {"details": self.exported(self.tested.until(details, "waiting for the new mode"))}

    def row_of(self, room: str) -> dict | None:
        return next((row for row in rooms_of(self.tested) if row["id"] == room), None)

    def await_mode(self, room: str, mode: str) -> dict:
        def in_mode() -> dict | None:
            row = self.row_of(room)
            return row if row and row["notificationMode"] == mode else None

        return self.tested.until(in_mode, f"waiting for the room to say {mode}")

    def await_keyword_rule(self, room: str, mode: str) -> dict:
        """The rules reach a client as one event, and nothing shows the keyword.
        So a second change that does show follows it: the client that shows the
        room muted has committed the rules with the keyword in them."""
        user = self.run.users[TESTED]
        user.call(
            "PUT",
            f"/pushrules/global/content/{KEYWORD}",
            {"pattern": KEYWORD, "actions": ["notify", {"set_tweak": "highlight"}]},
        )
        mute = f"/pushrules/global/override/{quote(room)}"
        match_room = {"kind": "event_match", "key": "room_id", "pattern": room}
        user.call("PUT", mute, {"conditions": [match_room], "actions": []})
        self.await_mode(room, "mute")
        user.call("DELETE", mute)
        return self.await_mode(room, mode)

    def row_after_peer_says(self, room: str, body: str) -> dict:
        sent = self.peer.command("send_message", {"roomId": room, "body": body, "mentions": []})

        def shown() -> dict | None:
            row = self.row_of(room)
            last = (row or {}).get("lastMessage") or {}
            return row if last.get("eventId") == sent["eventId"] else None

        return self.tested.until(shown, f"waiting for {body!r}")

    def push_rules(self) -> dict:
        """A keyword set on another device counts in the room that only notifies
        of mentions: a message without it does not, one with it does."""
        room = self.run.room_ids[OWN_ROOM]
        before = self.await_keyword_rule(room, "mentionsOnly")
        plain = self.row_after_peer_says(room, "Nothing to see")
        keyword = self.row_after_peer_says(room, f"Look, a {KEYWORD}")
        return keyword_counts(before, plain, keyword)
    def summary_once(self, room: str, reached: Callable[[dict], Any], what: str) -> dict:
        """The tested client's summary of `room`, as soon as `reached` accepts it."""

        def summary() -> dict | None:
            found = next((entry for entry in rooms_of(self.tested) if entry["id"] == room), None)
            return found if found and reached(found) else None

        found = self.exported(self.tested.until(summary, what))
        rank_timestamps(found, self.run.labels)
        return found

    def organizing(self) -> dict:
        """Everything the user sorts the room list with, each change seen through
        the room list: that is where sync and the tested command have to meet."""
        room = self.run.room_ids[OWN_ROOM]
        tested = self.tested
        steps = {}

        pin_room(tested, room, True)
        steps["pinned"] = self.summary_once(room, lambda r: r["isPinned"], "waiting for the pin")

        orders = [{"roomId": room, "order": 0.25}]
        tested.command("set_room_favourite_orders", {"orders": orders})
        steps["ordered"] = self.summary_once(
            room, lambda r: r["favouriteOrder"] == 0.25, "waiting for the order"
        )

        tested.command(
            "save_room_folder",
            {"previousName": None, "name": "Work", "addedRoomIds": [room], "removedRoomIds": []},
        )
        self.summary_once(room, lambda r: r["folders"] == ["Work"], "waiting for the folder")
        tested.command(
            "save_room_folder",
            {"previousName": "Work", "name": "Job", "addedRoomIds": [], "removedRoomIds": []},
        )
        steps["renamed"] = self.summary_once(
            room, lambda r: r["folders"] == ["Job"], "waiting for the renamed folder"
        )

        tested.command("set_room_folders", {"roomId": room, "added": ["Side"], "removed": []})
        self.summary_once(room, lambda r: len(r["folders"]) == 2, "waiting for the second folder")
        tested.command("delete_room_folder", {"name": "Job"})
        steps["deleted"] = self.summary_once(
            room, lambda r: r["folders"] == ["Side"], "waiting for the folder to go"
        )

        tested.command("set_room_marked_unread", {"roomId": room, "unread": True})
        steps["marked"] = self.summary_once(
            room, lambda r: r["isMarkedUnread"], "waiting for the mark"
        )
        tested.command("set_room_marked_unread", {"roomId": room, "unread": False})
        self.summary_once(room, lambda r: not r["isMarkedUnread"], "waiting for the mark to go")

        pin_room(tested, room, False)
        steps["unpinned"] = self.summary_once(
            room, lambda r: not r["isPinned"], "waiting for the pin to go"
        )
        return steps

    def spaces(self) -> dict:
        run, tested = self.run, self.tested
        room = run.room_ids[OWN_ROOM]
        space = tested.command(
            "create_space", {"name": "Own space", "topic": "Of this run", "isPublic": False}
        )
        space = space if isinstance(space, str) else space["roomId"]
        run.room_ids[OWN_SPACE] = space
        run.labels.name(space, f"room:{OWN_SPACE}")
        added = tested.command("add_rooms_to_space", {"spaceId": space, "roomIds": [room]})

        def top_level() -> list[dict] | None:
            listed = tested.command("space_list")
            own = next((entry for entry in listed if entry["roomId"] == space), None)
            return listed if own and own["childrenCount"] == 1 else None

        spaces = tested.until(top_level, "waiting for the space to show its room")
        tested.command("open_space_room_list", {"spaceId": space})

        def is_listed(event: dict) -> bool:
            data = event.get("data") or {}
            return (
                event.get("event") == "space_room_list"
                and data.get("spaceId") == space
                and not data.get("isLoading")
            )

        rooms = tested.wait_event(is_listed)["data"]
        preview = tested.command("leave_space_preview", {"spaceId": space})
        tested.command("close_space_room_list", {"spaceId": space})
        return {
            "added": self.exported(added),
            "topLevel": keyed_by(
                [entry for entry in self.exported(spaces) if entry["name"] == "Own space"],
                lambda entry: entry["roomId"],
            ),
            "rooms": self.exported(rooms),
            "leaving": self.exported(preview),
        }

    def follow_requests(self, room: str) -> None:
        """The old stack reports requests to join only for a room with an open
        timeline; the new one needs none, and has no timelines before T14."""
        try:
            self.tested.command("timeline_open", {"roomId": room})
        except CommandFailed as failure:
            if failure.code != NOT_PORTED:
                raise

    def knocking(self) -> dict:
        """The peer asks to join a room of the tested client, which sees it, marks
        it seen and lets the peer in."""
        run, tested, peer = self.run, self.tested, self.peer
        created = tested.command(
            "create_room",
            {
                "name": "Door",
                "inviteUserIds": [],
                "joinRule": "invite",
                "publishInDirectory": False,
                "isEncrypted": False,
            },
        )
        room = created if isinstance(created, str) else created["roomId"]
        run.room_ids[DOOR_ROOM] = room
        run.labels.name(room, f"room:{DOOR_ROOM}")

        def may_change_rule() -> bool:
            settings = tested.command("room_security_settings", {"roomId": room})
            return settings["permissions"]["canChangeJoinRule"]

        tested.until(may_change_rule, "waiting for the room's power levels")
        tested.command("set_room_join_rule", {"roomId": room, "joinRule": "knock"})
        self.follow_requests(room)
        peer_id = run.users[PEER].user_id
        knocked = peer.command(
            "knock_discovered_room",
            {"roomIdOrAlias": room, "reason": "Let me in", "joinAction": "knock"},
        )

        def requests(seen: bool) -> dict | None:
            found = tested.command("knock_requests", {"roomId": room})
            shown = found["requests"]
            return found if shown and all(r["isSeen"] == seen for r in shown) else None

        asked = tested.until(lambda: requests(False), "waiting for the request to join")
        tested.command("mark_knock_requests_seen", {"roomId": room, "userIds": [peer_id]})
        seen = tested.until(lambda: requests(True), "waiting for the request to be seen")
        settings = tested.command("room_security_settings", {"roomId": room})
        tested.command("accept_knock_request", {"roomId": room, "userId": peer_id})
        join_when_invited(peer, room, "the peer who asked")

        def answered() -> dict | None:
            found = tested.command("knock_requests", {"roomId": room})
            return found if not found["requests"] else None

        after = tested.until(answered, "waiting for the request to be answered")

        def peer_joined() -> bool:
            listed = tested.command("room_members", {"roomId": room})["members"]
            return any(m["userId"] == peer_id and m["membership"] == "joined" for m in listed)

        tested.until(peer_joined, "waiting for the peer to be a member")
        requests_seen = [self.exported(asked), self.exported(seen)]
        rank_timestamps(requests_seen, run.labels)
        return {
            "knocked": self.exported(knocked),
            "asked": requests_seen[0],
            "seen": requests_seen[1],
            "security": self.exported(settings),
            "answered": self.exported(after),
            "peerMembership": self.exported(peer.command("own_membership", {"roomId": room})),
            "members": self.members_of(room),
        }

    def thread_reply(self, client: Client, room: str, root: str, body: str, label: str) -> str:
        answer = client.command(
            "send_message",
            {"roomId": room, "threadRootEventId": root, "body": body, "mentions": []},
        )
        return self.label(answer["eventId"], label)

    def threads(self) -> dict:
        """A thread as its own timeline, the versions of an edited message and
        the pins of the room, in the room of the tested client."""
        room = self.run.room_ids[OWN_ROOM]
        self.tested.command("timeline_open", {"roomId": room})
        answer = self.tested.command(
            "send_message", {"roomId": room, "body": "thread root", "mentions": []}
        )
        root = self.label(answer["eventId"], "own.root")
        self.tested.command("timeline_open", {"roomId": room, "threadRootEventId": root})
        self.thread_reply(self.tested, room, root, "mine in the thread", "own.mine")
        theirs = self.thread_reply(self.peer, room, root, "theirs in the thread", "own.theirs")
        thread_key = f"{room}|thread|{root}"

        def shows(key: str, event_id: str, body: str | None = None) -> dict | None:
            snapshot = self.tested.snapshot(key) or {"items": []}
            items = [item for item in snapshot["items"] if item.get("eventId") == event_id]
            return next((i for i in items if body is None or i["body"] == body), None)

        self.tested.until(lambda: shows(thread_key, theirs), "waiting for the reply in the thread")
        self.tested.until(
            lambda: (shows(room, root) or {}).get("threadSummary"), "waiting for the summary"
        )
        self.tested.command(
            "edit_message",
            {"roomId": room, "eventId": root, "body": "thread root, edited", "mentions": []},
        )
        self.tested.until(
            lambda: (shows(room, root, "thread root, edited") or {}).get("latestEditEventId"),
            "waiting for the edit to come back",
        )
        self.tested.command("pin_message", {"roomId": room, "eventId": root})

        def pin_came_back() -> bool:
            snapshot = self.tested.snapshot(room) or {"items": []}
            events = [content_of(item).get("event") or {} for item in snapshot["items"]]
            return any(event.get("kind") == "messagePinned" for event in events)

        self.tested.until(pin_came_back, "waiting for the pin to come back")
        self.tested.command(
            "timeline_load_previous",
            {"roomId": room, "threadRootEventId": root, "limit": 30},
        )
        self.tested.until(lambda: shows(thread_key, root), "waiting for the root in the thread")
        history = self.tested.command(
            "message_edit_history",
            {"roomId": room, "eventId": root, "shownEditEventId": None},
        )
        pins = self.tested.command("pinned_messages", {"roomId": room})
        return {
            "thread": normalize_timeline(self.tested.snapshot(thread_key), self.run.labels),
            "main": normalize_timeline(self.tested.snapshot(room), self.run.labels),
            "editHistory": without_times(self.exported(history)),
            "pins": without_times(self.exported(pins)),
        }


def start_peer(run: "Run", options: Any) -> Client:
    data = options.directory / "peer"
    data.mkdir(exist_ok=True)
    launch = Launch(options.peer_binary, stall_limit=options.stall_limit)
    peer = Client(launch, data, options.directory / "peer.log")
    peer.configure()
    peer.login(run.url, PEER, PASSWORD, None)
    return peer


# Every required surface and what performs it. Being looked up here, a method
# that fell out of the class stops the tool from starting.
STEPS: dict[str, Callable[[Surfaces], dict]] = {
    CONVERSATION: Surfaces.conversation,
    DRAFTS: Surfaces.drafts,
    MEMBERS: Surfaces.members,
    SHIELDS: Surfaces.shields,
    SAS: Surfaces.sas,
    MEDIA: Surfaces.media,
    ATTACHMENTS: Surfaces.attachments,
    OFFLINE: Surfaces.offline,
    ORGANIZING: Surfaces.organizing,
    SPACES: Surfaces.spaces,
    KNOCKING: Surfaces.knocking,
    NOTIFICATIONS: Surfaces.notifications,
    THREADS: Surfaces.threads,
    PUSH_RULES: Surfaces.push_rules,
    KEY_BACKUP: Surfaces.key_backup,
    BACKUP_RESTORE: Surfaces.backup_restore,
    IDENTITY_CHANGE: Surfaces.identity_change,
    IDENTITY_RESET: Surfaces.own_identity_reset,
}
