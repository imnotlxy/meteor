"""Turns what a client reported into something two runs can agree on.

Two runs share neither event IDs, nor room IDs, nor clocks. Here each ID becomes
the label the workload gave it and each timestamp its place among the others of
its container, which is all a user can see of it. Nothing else changes: a field
this module does not know is compared as it came.
"""

from __future__ import annotations

import re
from collections import Counter
from typing import Any, Callable

ID_PATTERN = re.compile(r"[$!#@][^\s\"<>]+|mxc://[^\s\"<>]+")
TIMESTAMP_KEYS = frozenset({"timestampMillis", "timestamp", "originServerTs", "ts"})
# Random by nature, so only whether they are there can be compared.
PRESENCE_ONLY_KEYS = frozenset({"transactionId", "source", "thumbnailSource"})
# The id of a timeline item is an implementation detail of a build; what it
# stands for is the event, which `eventId` compares.
ITEM_IDENTITY_KEYS = frozenset({"id"})
# What the headless protocol added for the crypto test suite: `targetId` tells
# whom a member event is about, and the baseline has no such field.
ADDED_FOR_THE_PROTOCOL_KEYS = frozenset({"targetId"})
# A barrier's own reaction, on whichever message was newest when it ran.
BARRIER_REACTION_PREFIX = "barrier "
# What builds before the tagged message `content` said of an item in flat fields.
LEGACY_CONTENT_KEYS = frozenset(
    {
        "isSystem", "roomEvent", "isUnableToDecrypt", "redaction", "textKind",
        "imageSource", "imageThumbnailSource", "imageBlurhash", "imageWidth",
        "imageHeight", "imageFileName", "imageMimeType", "imageSize",
        "imageIsAnimated", "isSticker", "isSpoiler", "spoilerReason", "audioSource",
        "audioMimeType", "audioDurationMillis", "audioSize", "audioFileName",
        "audioWaveform", "isVoiceMessage", "fileSource", "fileName", "fileMimeType",
        "fileSize", "video", "poll", "call",
    }
)


def content_of(item: dict) -> dict:
    """What a timeline item is, as `MessageContent` in `meteor-dto` tells it,
    whichever build reported it."""
    content = item.get("content")
    return content if isinstance(content, dict) else legacy_content(item)


def legacy_content(item: dict) -> dict:
    def spoiler() -> dict | None:
        return {"reason": item.get("spoilerReason")} if item.get("isSpoiler") else None

    def file() -> dict:
        return {
            "source": item.get("fileSource"),
            "name": item.get("fileName"),
            "mimeType": item.get("fileMimeType"),
            "size": item.get("fileSize"),
        }

    if item.get("call"):
        return {"kind": "call", "call": item["call"]}
    if item.get("roomEvent"):
        return {"kind": "roomEvent", "event": item["roomEvent"]}
    if item.get("redaction"):
        return {"kind": "redacted", "redaction": item["redaction"]}
    if item.get("isUnableToDecrypt"):
        return {"kind": "unableToDecrypt"}
    if item.get("poll"):
        return {"kind": "poll", "poll": item["poll"]}
    if item.get("imageSource"):
        image = {
            "source": item["imageSource"],
            "thumbnailSource": item.get("imageThumbnailSource"),
            "blurhash": item.get("imageBlurhash"),
            "width": item.get("imageWidth"),
            "height": item.get("imageHeight"),
            "fileName": item.get("imageFileName"),
            "mimeType": item.get("imageMimeType"),
            "size": item.get("imageSize"),
            "isAnimated": item.get("imageIsAnimated"),
        }
        if item.get("isSticker"):
            return {"kind": "sticker", "image": image}
        return {"kind": "image", "image": image, "spoiler": spoiler()}
    if item.get("video") and item.get("fileSource"):
        return {"kind": "video", "file": file(), "video": item["video"], "spoiler": spoiler()}
    if item.get("audioSource"):
        audio = {
            "source": item["audioSource"],
            "mimeType": item.get("audioMimeType"),
            "durationMillis": item.get("audioDurationMillis"),
            "size": item.get("audioSize"),
            "fileName": item.get("audioFileName"),
            "waveform": item.get("audioWaveform", []),
        }
        return {"kind": "voice" if item.get("isVoiceMessage") else "audio", "audio": audio}
    if item.get("fileSource"):
        return {"kind": "file", "file": file()}
    return {"kind": item.get("textKind") or "text"}


def with_content(item: dict) -> dict:
    """`item` in the shape of the builds that have `content`."""
    if "content" in item:
        return item
    kept = {key: value for key, value in item.items() if key not in LEGACY_CONTENT_KEYS}
    return kept | {"content": legacy_content(item)}


class Labels:
    """What the workload calls the IDs of this run."""

    def __init__(self) -> None:
        self.known: dict[str, str] = {}
        self.media: dict[str, str] = {}
        self.sequence: dict[str, int] = {}

    def name(self, identifier: str, label: str) -> None:
        self.known[identifier] = label
        self.sequence[label] = len(self.sequence)

    def rewrite(self, text: str) -> str:
        def replacement(match: re.Match) -> str:
            found = match.group(0)
            if found in self.known:
                return self.known[found]
            if found.startswith("mxc://"):
                return self.media.setdefault(found, f"mxc:{len(self.media)}")
            if found.startswith("$"):
                return "$unlabelled"
            return found

        return ID_PATTERN.sub(replacement, text)


def rewrite_ids(value: Any, labels: Labels) -> Any:
    if isinstance(value, str):
        return labels.rewrite(value)
    if isinstance(value, list):
        return [rewrite_ids(item, labels) for item in value]
    if isinstance(value, dict):
        return {key: rewrite_ids(item, labels) for key, item in value.items()}
    return value


def _timestamp_slots(value: Any, path: str, slots: dict[str, list], labels: Labels) -> None:
    if isinstance(value, list):
        for item in value:
            _timestamp_slots(item, path, slots, labels)
    elif isinstance(value, dict):
        for key, item in value.items():
            if key in TIMESTAMP_KEYS and type(item) in (int, float):
                group = slots.setdefault(f"{path}/{key}", [])
                made = labels.sequence.get(value.get("eventId"), len(labels.sequence))
                group.append((item, made, len(group), value, key))
            else:
                _timestamp_slots(item, f"{path}/{key}", slots, labels)


def rank_timestamps(container: Any, labels: Labels, newest_is_largest: bool = True) -> None:
    """Replaces every timestamp in `container` by its place among those of the
    same field, counted from the newest, so that one more old item leaves the
    others as they are. Equal ones go by the order the workload made them in,
    because whether two events landed in the same millisecond is an accident of
    the run. Timestamps of different fields are not ranked together: how a receipt
    and a message fell in time is not something the client decides. Ranking what
    is ranked already, with some items gone, takes `newest_is_largest=False`."""
    slots: dict[str, list] = {}
    _timestamp_slots(container, "", slots, labels)
    for group in slots.values():
        ordered = sorted(group, key=lambda slot: slot[:3], reverse=newest_is_largest)
        for rank, (_, _, _, holder, key) in enumerate(ordered):
            holder[key] = rank


def strip_run_specifics(value: Any) -> Any:
    if isinstance(value, list):
        return [strip_run_specifics(item) for item in value]
    if isinstance(value, dict):
        kept = {}
        for key, item in value.items():
            if key in PRESENCE_ONLY_KEYS:
                kept[key] = item is not None
            elif key not in ITEM_IDENTITY_KEYS | ADDED_FOR_THE_PROTOCOL_KEYS:
                kept[key] = strip_run_specifics(item)
        return kept
    return value


def item_key(
    item: dict, identity: str | None, seen: dict[str, int], given: dict[str, str]
) -> str:
    """What a timeline item is called. A labelled event goes by its label. An
    event the workload did not create, such as a membership change, goes by what
    it is, numbered, so that one extra item doesn't rename all the others. Only
    `identity`, its ID as the client reported it, tells one event shown twice
    from two of a kind: the second gets the name of the first, which is what
    `keyed_by` marks."""
    label = item.get("eventId")
    if isinstance(label, str) and not label.startswith("$"):
        return label
    if identity in given:
        return given[identity]
    room_event = content_of(item).get("event") or {}
    kind = f"{item.get('senderId')}:{room_event.get('kind', 'item')}"
    seen[kind] = seen.get(kind, 0) + 1
    key = f"{kind}:{seen[kind]}"
    if identity:
        given[identity] = key
    return key


def keyed_by(entries: list[dict], key_of: Callable[[dict], str]) -> dict[str, dict]:
    """A list as a dictionary. An entry shown twice stays twice, the second
    one as `key#2`: showing something twice is what is being looked for."""
    keyed: dict[str, dict] = {}
    counts: Counter = Counter()
    for entry in entries:
        key = key_of(entry)
        counts[key] += 1
        keyed[key if counts[key] == 1 else f"{key}#{counts[key]}"] = entry
    return keyed


def comparable_receipts(receipts: list[dict]) -> list[dict]:
    """The app sorts the readers of a message by name and shows a time only in a
    room of two, so who read it counts, and whether that came with a time."""
    kept = [receipt | {"timestamp": receipt.get("timestamp") is not None} for receipt in receipts]
    return sorted(kept, key=lambda receipt: receipt["userId"])


def normalize_timeline(snapshot: dict | None, labels: Labels) -> dict | None:
    """A timeline as a dictionary by item, and their order as a list of its own,
    so that a moved item is one difference and not one per item after it."""
    if snapshot is None:
        return None
    reported = [with_content(item) for item in snapshot.get("items", [])]
    items = strip_run_specifics(rewrite_ids(reported, labels))
    for item in items:
        item["reactions"] = [
            reaction
            for reaction in item["reactions"]
            if not reaction["key"].startswith(BARRIER_REACTION_PREFIX)
        ]
    # Ties among the items of a timeline go by the order it lists them in, which
    # is compared on its own.
    rank_timestamps(items, Labels())
    for item in items:
        if "readReceipts" in item:
            item["readReceipts"] = comparable_receipts(item["readReceipts"])
    # Numbered from the newest, so that a longer window leaves the numbers of the
    # items both windows hold as they are.
    seen: dict[str, int] = {}
    given: dict[str, str] = {}
    keys = [
        item_key(item, original.get("eventId"), seen, given)
        for item, original in zip(reversed(items), reversed(reported))
    ]
    keyed = keyed_by(items, lambda _: keys.pop())
    return {
        "order": list(keyed),
        "readMarkerIndex": snapshot.get("readMarkerIndex"),
        "items": keyed,
    }


def normalize_rooms(rooms: list[dict], labels: Labels) -> dict:
    """The room list by room. The order of the list means nothing, the app sorts
    it by what the rooms say, and those fields are compared."""
    rewritten = strip_run_specifics_of_rooms(rewrite_ids(rooms, labels))
    rewritten.sort(key=lambda room: room["roomLabel"])
    rank_timestamps(rewritten, labels)
    return keyed_by(rewritten, lambda room: room["roomLabel"])


def normalize_verification(status: dict) -> dict:
    """Device IDs and flow IDs are random. What is left of a device is what it
    shows; devices have no order, so they are compared as a sorted list."""
    devices = [
        {key: value for key, value in device.items() if key != "deviceId"}
        for device in status["devices"]
    ]
    kept = {key: value for key, value in status.items() if key != "flows"}
    return kept | {"devices": sorted(devices, key=lambda device: sorted(map(str, device.items())))}


def strip_run_specifics_of_rooms(rooms: list[dict]) -> list[dict]:
    kept = []
    for room in rooms:
        room = dict(room)
        room["roomLabel"] = room.pop("id")
        kept.append(strip_run_specifics(room))
    return kept
