"""A proxy between one client and its homeserver.

It is what lets a tool wait for what a client does on the wire instead of
polling the server, and take the network away at exact moments. Everything it
learns ends up in a call of `listeners`, so a waiting tool looks again.
"""

from __future__ import annotations

import http.client
import json
import re
import threading
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Callable

MARKER_TYPE = "org.meteor.tool.marker"
SEND_PATH = re.compile(r"/rooms/[^/]+/send/[^/]+/([^/?]+)")
SYNC_PATH = re.compile(r"/sync(\?|$)")
LOGIN_PATH = re.compile(r"/login(\?|$)")
DROPPED_REQUEST_HEADERS = {"host", "accept-encoding", "connection", "content-length"}
DROPPED_RESPONSE_HEADERS = {"connection", "transfer-encoding", "content-length", "server", "date"}


def with_user_named(body: bytes, user_id: str) -> bytes:
    """`$ME` is gone from MSC4186, and a server may take it for a user nobody
    has heard of: the client then lacks its own membership, and with it all it
    works out from the push rules."""
    return body.replace(b'"$ME"', json.dumps(user_id).encode())


class _Dropped(Exception):
    """The request ends here, the way a lost connection would end it."""


class Proxy:
    def __init__(self, upstream: str):
        parsed = urllib.parse.urlsplit(upstream)
        self.upstream = (parsed.hostname, parsed.port)
        self.listeners: list[Callable[[], None]] = []
        self._lock = threading.Condition()
        self.offline = False
        self.holding_sends = False
        self.losing_send_answers = False
        self._held_generation = 0
        self.held_sends: list[str] = []
        self.answers_lost: list[str] = []
        self.accepted: dict[str, list[str]] = {}
        self.reads_accepted: list[str] = []
        self.device_id: str | None = None
        self.device_keys_uploaded = False
        self.markers_delivered: dict[str, str] = {}
        self.markers_processed: set[str] = set()
        self.sync_positions: list[tuple[str | None, str | None]] = []
        self.positions_to_refuse: dict[str, int] = {}
        self.troubles: list[tuple[re.Pattern, int | None]] = []
        self.names_me_as: str | None = None
        owner = self

        class Handler(_Handler):
            proxy = owner

        self._server = _Server(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self._server.server_address[1]}"
        threading.Thread(target=self._server.serve_forever, daemon=True).start()

    def __enter__(self) -> "Proxy":
        return self

    def __exit__(self, *_: object) -> None:
        self.close()

    def close(self) -> None:
        self.drop_held_sends()
        self._server.shutdown()
        self._server.server_close()

    def changed(self) -> None:
        for listener in self.listeners:
            listener()

    def set_offline(self, offline: bool) -> None:
        self.offline = offline

    def hold_sends(self) -> None:
        with self._lock:
            self.holding_sends = True

    def drop_held_sends(self) -> None:
        """What was held never reaches the server, and later sends pass."""
        with self._lock:
            self.holding_sends = False
            self._held_generation += 1
            self.held_sends.clear()
            self._lock.notify_all()

    def lose_send_answers(self, losing: bool) -> None:
        self.losing_send_answers = losing

    def refuse_positions(self, connection: str, times: int) -> None:
        """The server has forgotten where `connection` was, for the next
        `times` requests that say."""
        self.positions_to_refuse[connection] = times

    def make_trouble(self, path: re.Pattern, answers: list[int | None]) -> None:
        """The next requests for `path` get these statuses instead of reaching
        the server, in order, and `None` is a connection cut off."""
        with self._lock:
            self.troubles += [(path, answer) for answer in answers]

    def trouble_for(self, path: str) -> tuple[bool, int | None]:
        with self._lock:
            found = next((t for t in self.troubles if t[0].search(path)), None)
            if found is None:
                return False, None
            self.troubles.remove(found)
        self.changed()
        return True, found[1]

    def was_accepted(self, transaction_id: str) -> bool:
        return transaction_id in self.accepted

    # What the handler reports.

    def park(self, transaction_id: str) -> None:
        with self._lock:
            if not self.holding_sends:
                return
            generation = self._held_generation
            self.held_sends.append(transaction_id)
        self.changed()
        with self._lock:
            while self._held_generation == generation:
                self._lock.wait()
        raise _Dropped

    def refuses_position(self, path: str, body: bytes) -> bool:
        """Takes note of where a sync request goes on from."""
        query = urllib.parse.parse_qs(urllib.parse.urlsplit(path).query)
        position = query.get("pos", [None])[0]
        connection = _json(body).get("conn_id")
        self.sync_positions.append((connection, position))
        left = self.positions_to_refuse.get(connection, 0)
        if position is None or left == 0:
            return False
        self.positions_to_refuse[connection] = left - 1
        return True

    def note_sync_request(self, body: bytes) -> None:
        since = ((_json(body).get("extensions") or {}).get("to_device") or {}).get("since")
        processed = {m for m, batch in self.markers_delivered.items() if batch == since}
        if processed - self.markers_processed:
            self.markers_processed |= processed
            self.changed()

    def note_sync_answer(self, body: bytes) -> None:
        to_device = (_json(body).get("extensions") or {}).get("to_device") or {}
        for event in to_device.get("events") or []:
            if event.get("type") == MARKER_TYPE:
                self.markers_delivered[event["content"]["marker"]] = to_device.get("next_batch")

    def note_keys_upload(self, request: bytes) -> None:
        if "device_keys" in _json(request):
            self.device_keys_uploaded = True
            self.changed()


class _Server(ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, *_: object) -> None:
        """A client killed in the middle of a request is what this is for."""


class _Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    proxy: Proxy

    def log_message(self, *_: object) -> None:
        pass

    def forward(self) -> None:
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length)
        try:
            self.relay(body)
        except (_Dropped, OSError):
            self.close_connection = True

    def relay(self, body: bytes) -> None:
        proxy = self.proxy
        if proxy.offline:
            raise _Dropped
        if self.path.startswith("/.well-known/"):
            self.answer(404, [], b"{}")
            return
        troubled, status = proxy.trouble_for(self.path)
        if troubled:
            self.answer_with_trouble(status)
            return
        send = SEND_PATH.search(self.path) if self.command == "PUT" else None
        sync = SYNC_PATH.search(self.path)
        if send:
            proxy.park(send.group(1))
        if sync:
            if proxy.refuses_position(self.path, body):
                unknown = {"errcode": "M_UNKNOWN_POS", "error": "Unknown position"}
                self.answer(400, [("Content-Type", "application/json")], json.dumps(unknown).encode())
                return
            proxy.note_sync_request(body)
            if proxy.names_me_as:
                body = with_user_named(body, proxy.names_me_as)
        status, headers, answer = self.ask_upstream(body)
        if proxy.offline:
            raise _Dropped
        if send and status == 200:
            proxy.accepted.setdefault(send.group(1), []).append(_json(answer).get("event_id"))
            proxy.changed()
            if proxy.losing_send_answers:
                proxy.answers_lost.append(send.group(1))
                proxy.changed()
                raise _Dropped
        if status == 200 and "/receipt/" in self.path:
            proxy.reads_accepted.append(urllib.parse.unquote(self.path))
            proxy.changed()
        if sync and status == 200:
            proxy.note_sync_answer(answer)
        if status == 200 and self.path.endswith("/keys/upload"):
            proxy.note_keys_upload(body)
        if status == 200 and LOGIN_PATH.search(self.path) and self.command == "POST":
            answer = self.without_redirect(answer)
        self.answer(status, headers, answer)

    def answer_with_trouble(self, status: int | None) -> None:
        if status is None:
            raise _Dropped
        headers = [("Content-Type", "application/json")]
        body = {"errcode": "M_UNKNOWN", "error": "Trouble"}
        if status == 429:
            headers.append(("Retry-After", "1"))
            body = {"errcode": "M_LIMIT_EXCEEDED", "error": "Slow down"}
        self.answer(status, headers, json.dumps(body).encode())

    def without_redirect(self, answer: bytes) -> bytes:
        """A login answer can name the server's own address, and the client
        would go on there, past this proxy."""
        login = _json(answer)
        login.pop("well_known", None)
        self.proxy.device_id = login.get("device_id")
        return json.dumps(login).encode()

    def ask_upstream(self, body: bytes) -> tuple[int, list, bytes]:
        connection = http.client.HTTPConnection(*self.proxy.upstream)
        headers = {
            key: value
            for key, value in self.headers.items()
            if key.lower() not in DROPPED_REQUEST_HEADERS
        }
        try:
            connection.request(self.command, self.path, body, headers)
            response = connection.getresponse()
            return response.status, response.getheaders(), response.read()
        finally:
            connection.close()

    def answer(self, status: int, headers: list, body: bytes) -> None:
        self.send_response(status)
        for key, value in headers:
            if key.lower() not in DROPPED_RESPONSE_HEADERS:
                self.send_header(key, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_GET = do_POST = do_PUT = do_DELETE = do_OPTIONS = forward


def _json(body: bytes) -> dict:
    try:
        value = json.loads(body)
    except ValueError:
        return {}
    return value if isinstance(value, dict) else {}
