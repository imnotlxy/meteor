#!/usr/bin/env python3
"""Upgrades a live data directory of an SDK-based build and judges it by what
the user would notice: nothing undecryptable, the same identity and
verification, history, drafts and unsent messages all there.

With `--crash-at`, the first start of the new build dies at that crash point
and a second one has to end up the same. With `--cold-start`, the server has
forgotten the connection the import goes on with.
"""
from __future__ import annotations

import argparse
import shutil
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "stack-diff"))

from harness.headless import Client, ClientDied, Launch, Stalled  # noqa: E402
from harness.matrix import PASSWORD  # noqa: E402
from harness.proxy import Proxy  # noqa: E402
from sdk_workload import account_named, item_with_body, items, join, listed_room, run_workload, say  # noqa: E402


ROOMS_CONNECTION = "room-list"


class Judge:
    def __init__(self) -> None:
        self.failures: list[str] = []

    def check(self, what: str, holds: bool, detail: object = "") -> None:
        print(f"{'ok' if holds else 'FAILED'}: {what}{f' ({detail})' if detail and not holds else ''}", flush=True)
        if not holds:
            self.failures.append(what)

    def eventually(self, client: Client, what: str, reached) -> None:
        try:
            client.until(reached, what)
            self.check(what, True)
        except Stalled as stalled:
            self.check(what, False, stalled)


def changed(old: object, new: object) -> dict:
    """What `new` tells differently from `old`, leaving out what only `new`
    knows of."""
    if isinstance(old, dict) and isinstance(new, dict):
        nested = {key: changed(old[key], new.get(key)) for key in old}
        return {key: difference for key, difference in nested.items() if difference}
    return {} if old == new else {"was": old, "is": new}


def undecryptable(timeline: list[dict]) -> list[str]:
    return [item.get("eventId", "?") for item in timeline if kind_of(item) == "unableToDecrypt"]


def kind_of(item: dict) -> str | None:
    """Builds before the tagged message content said what an item is in flat fields."""
    if "content" in item:
        return item["content"]["kind"]
    return "unableToDecrypt" if item.get("isUnableToDecrypt") else None


def file_name_of(item: dict) -> str | None:
    if "content" in item:
        return (item["content"].get("file") or {}).get("name")
    return item.get("fileName")


def shown_events(timeline: list[dict]) -> dict[str, str]:
    return {item["eventId"]: item.get("body", "") for item in timeline if item.get("eventId")}


def start_upgraded(launch: Launch, data: Path, log: Path, crash_at: str | None, judge: Judge) -> Client:
    if crash_at:
        armed = Launch(launch.binary, (("METEOR_CRASH_AT", f"{crash_at}:1"),), launch.stall_limit)
        client = Client(armed, data, log)
        try:
            client.configure()
            judge.check(f"the import reached {crash_at}", False)
        except ClientDied as death:
            judge.check(f"the import died at {crash_at}", death.killed, death)
        finally:
            client.close()
    client = Client(launch, data, log)
    client.command("configure_storage", {"dataDir": str(data)})
    restored = client.wait_event(lambda event: event["event"] == "session_restored")
    judge.check("the session is restored", restored["data"] is True)
    return client


def check_account(client: Client, account: dict, judge: Judge) -> None:
    identifier = account["id"]
    for draft in account["drafts"]:
        args = {"roomId": draft["room"], "slot": draft["slot"]}
        if draft["thread"]:
            args["threadRootEventId"] = draft["thread"]
        loaded = client.command("load_composer_draft", args, identifier) or {}
        same = loaded.get("plainText") == draft["text"] and loaded.get("target") == draft["target"]
        judge.check(f"draft {draft['text']!r} is there", same, loaded)


def check_first_look(client: Client, account: dict, judge: Judge) -> None:
    """What the first frame shows, before anything came from the server."""
    identifier, rooms, seen = account["id"], account["rooms"], account["seen"]
    listed = client.command("room_list", {}, identifier)
    before = {room["id"]: room for room in seen["rooms"]}
    after = {room["id"]: room for room in (listed["rooms"] if isinstance(listed, dict) else listed)}
    judge.check("the room list is the same", set(before) == set(after), set(before) ^ set(after))
    for room, old in before.items():
        difference = changed(old, after.get(room, {}))
        if room == rooms["plain"]:
            # Told from the timeline open at the time. After a restart the
            # SDK-based build says "sending" for an unsent message as well.
            difference.pop("lastMessage", None)
        judge.check(f"{old.get('name') or room} looks the same", not difference, difference)
    judge.check("the left room stayed left", listed_room(client, rooms["left"], identifier) is None)


def last_body(client: Client, room: str, account: str) -> str | None:
    entry = listed_room(client, room, account) or {}
    return ((entry.get("lastMessage") or {}).get("preview") or {}).get("body")


def missing_history(client: Client, room: str, account: str, old: list[dict]) -> dict[str, str]:
    shown = shown_events(items(client, room, account))
    return {event: body for event, body in shown_events(old).items() if event not in shown}


def check_history_without_server(client: Client, proxy: Proxy, account: dict, judge: Judge) -> None:
    """Right after the first answer, with nothing to go back through: what the
    import brought along shows, whatever the new connection has yet to connect
    it to."""
    identifier = account["id"]
    proxy.set_offline(True)
    for room, old in account["seen"]["timelines"].items():
        client.command("timeline_open", {"roomId": room}, identifier)
        missing = missing_history(client, room, identifier, old)
        judge.check(f"the history of {room} shows without the server", not missing, missing)
    proxy.set_offline(False)


def check_after_sync(client: Client, account: dict, judge: Judge) -> None:
    identifier = account["id"]
    judge.check(
        "the verification state is the same",
        client.command("verification_status", {}, identifier) == account["verification"],
    )
    for room, old in account["seen"]["timelines"].items():
        missing = missing_history(client, room, identifier, old)
        judge.check(f"the history of {room} is there", not missing, missing)
        events = [item["eventId"] for item in items(client, room, identifier) if item.get("eventId")]
        judge.check(f"nothing of {room} shows twice", len(events) == len(set(events)), events)
        judge.eventually(
            client,
            f"nothing of {room} is undecryptable",
            lambda room=room: not undecryptable(items(client, room, identifier)),
        )


def check_next_start(launch: Launch, data: Path, log: Path, account: dict, judge: Judge) -> None:
    """The first answer of the new connection repeats what the import brought
    along. What it left in the store shows when a timeline starts from there."""
    client = Client(launch, data, log)
    client.command("configure_storage", {"dataDir": str(data)})
    client.wait_event(lambda event: event["event"] == "session_restored")
    for room, old in account["seen"]["timelines"].items():
        client.command("timeline_open", {"roomId": room}, account["id"])
        missing = missing_history(client, room, account["id"], old)
        judge.check(f"the history of {room} is there on the next start", not missing, missing)
    client.shutdown()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", type=Path, required=True, help="headless binary of the SDK-based build")
    parser.add_argument("--build", type=Path, required=True, help="headless binary of this build")
    parser.add_argument("--homeserver", required=True)
    parser.add_argument("--registration-token")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--crash-at", help="crash point the first start dies at")
    parser.add_argument("--cold-start", action="store_true", help="the server has forgotten the rooms connection")
    args = parser.parse_args()

    shutil.rmtree(args.out, ignore_errors=True)
    data, peer_dir, late_dir, logs = (args.out / name for name in ("data", "peer", "late-peer", "logs"))
    for directory in (data, peer_dir, late_dir, logs):
        directory.mkdir(parents=True)
    judge = Judge()
    baseline = Launch(args.baseline, stall_limit=60)
    with Proxy(args.homeserver) as proxy:
        manifest, peer = run_workload(baseline, data, peer_dir, args.homeserver, args.registration_token, proxy, logs)
        manifest.write(args.out / "manifest.json")
        first, second = manifest.accounts.values()
        encrypted, plain = first["rooms"]["encrypted"], first["rooms"]["plain"]

        # A device the account has never heard of: its room key can only come
        # to-device, while the account is down.
        late = Client(baseline, late_dir, logs / "late-peer.log")
        late.configure()
        late.login(args.homeserver, manifest.peer["username"], PASSWORD, None)
        late_id = account_named(late, manifest.peer["userId"])
        join(late, encrypted, late_id)
        say(late, encrypted, "Sent while upgrading", late_id)
        late.shutdown()

        uploads_before = proxy.device_keys_uploaded
        proxy.sync_positions.clear()
        if args.cold_start:
            proxy.refuse_positions(ROOMS_CONNECTION, len(manifest.accounts))
        upgraded = Launch(args.build, stall_limit=60)
        client = start_upgraded(upgraded, data, logs / "client.log", args.crash_at, judge)
        listed = client.command("list_accounts")["accounts"]
        judge.check("both accounts are signed in", len(listed) == 2 and not any(a.get("needsSignIn") for a in listed), listed)
        check_first_look(client, first, judge)
        for account in (first, second):
            client.command("switch_account", {"accountId": account["id"]})
            check_account(client, account, judge)
            client.start_sync()
        client.command("switch_account", {"accountId": first["id"]})
        judge.eventually(client, "the key sent while away arrived", lambda: last_body(client, encrypted, first["id"]) == "Sent while upgrading")
        check_history_without_server(client, proxy, first, judge)
        starts = [position for connection, position in proxy.sync_positions if connection == ROOMS_CONNECTION]
        if args.cold_start:
            judge.check("the rooms connections started over once refused", None in starts, starts)
        else:
            judge.check("the rooms connections went on from where they were", all(starts[: len(manifest.accounts)]), starts)
        check_after_sync(client, first, judge)
        judge.check("no new device keys were published", proxy.device_keys_uploaded == uploads_before, proxy.device_keys_uploaded)

        peer_id = manifest.peer["id"]
        say(peer, encrypted, "After the upgrade", peer_id)
        item_with_body(client, encrypted, "After the upgrade", first["id"])
        say(client, encrypted, "Sent by the upgraded app", first["id"])
        item_with_body(peer, encrypted, "Sent by the upgraded app", peer_id)
        judge.check("messages go both ways", True)

        def sent_once(body: str) -> bool:
            timeline = items(client, plain, first["id"])
            shown = [item for item in timeline if body in (item.get("body"), file_name_of(item)) and item.get("eventId")]
            return len(shown) == 1

        judge.eventually(client, "the queued text went out", lambda: sent_once("Queued text"))
        judge.eventually(client, "the queued file went out", lambda: sent_once("queued.txt"))
        client.shutdown()
        check_next_start(upgraded, data, logs / "client.log", first, judge)
        peer.shutdown()
    if judge.failures:
        sys.exit(f"{len(judge.failures)} failed: {judge.failures}")
    print("nothing the user would notice")


if __name__ == "__main__":
    main()
