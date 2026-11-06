"""Waits that end on what a client did, not on how long it took."""

from __future__ import annotations

from harness.headless import Client
from harness.matrix import User, quote
from harness.proxy import MARKER_TYPE, Proxy


def to_device_fence(client: Client, proxy: Proxy, sender: User, user_id: str, marker: str) -> None:
    """Sends a to-device message and waits for `client` to go on past it. They
    are delivered in order, and a client asks for more only after handling
    what it got, so all sent before it have been handled."""
    messages = {user_id: {proxy.device_id: {"marker": marker}}}
    path = f"/sendToDevice/{quote(MARKER_TYPE)}/{quote(marker)}"
    sender.call("PUT", path, {"messages": messages})
    client.until(lambda: marker in proxy.markers_processed, "waiting for a to-device fence")


def item_by_event(client: Client, room: str, event_id: str) -> dict | None:
    snapshot = client.snapshot(room) or {"items": []}
    return next((item for item in snapshot["items"] if item.get("eventId") == event_id), None)


def settled_item(client: Client, room: str, event_id: str) -> dict:
    """The item after a last try to decrypt it, for when the key had its chance
    to arrive. `failed` isn't final, but a try that ends says all it can."""
    client.command("retry_room_decryption", {"roomId": room})

    def settled() -> dict | None:
        found = item_by_event(client, room, event_id)
        return found if found and found.get("decryption") != "decrypting" else None

    return client.until(settled, f"waiting for {event_id} to settle")
