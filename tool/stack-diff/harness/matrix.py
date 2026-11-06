"""The Client-Server API, spoken directly: what other users do, and what the
server itself thinks, without going through the client under test."""

from __future__ import annotations

import json
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from itertools import count
from typing import Any

PASSWORD = "stack-diff-password"


class MatrixError(Exception):
    def __init__(self, status: int, body: dict):
        super().__init__(f"{status}: {body}")
        self.status = status
        self.errcode = body.get("errcode")
        self.body = body


def quote(value: str) -> str:
    return urllib.parse.quote(value, safe="")


def request(url: str, method: str, path: str, token: str | None, body: Any) -> dict:
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    data = None if body is None else json.dumps(body).encode()
    prepared = urllib.request.Request(url + path, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(prepared) as response:
            return json.load(response)
    except urllib.error.HTTPError as error:
        raise MatrixError(error.code, json.load(error)) from None


def register(url: str, username: str, registration_token: str | None) -> "User":
    """Registers `username`, answering whichever flow the server offers."""
    body: dict = {"username": username, "password": PASSWORD, "inhibit_login": False}
    try:
        answer = request(url, "POST", "/_matrix/client/v3/register", None, body)
    except MatrixError as error:
        if error.status != 401:
            raise
        stages = {stage for flow in error.body["flows"] for stage in flow["stages"]}
        auth = {"session": error.body.get("session")}
        if "m.login.dummy" in stages:
            auth["type"] = "m.login.dummy"
        else:
            auth["type"] = "m.login.registration_token"
            auth["token"] = registration_token
        answer = request(url, "POST", "/_matrix/client/v3/register", None, {**body, "auth": auth})
    return User(url, answer["user_id"], answer["access_token"], username)


@dataclass
class User:
    """A user acting on the homeserver without any client in between."""

    url: str
    user_id: str
    token: str
    username: str

    def __post_init__(self) -> None:
        self._txn = count(1)

    def call(self, method: str, path: str, body: Any = None) -> dict:
        return request(self.url, method, "/_matrix/client/v3" + path, self.token, body)

    def create_room(self, **body: Any) -> str:
        return self.call("POST", "/createRoom", body)["room_id"]

    def send(self, room: str, event_type: str, content: dict) -> str:
        txn = f"{self.username}-{next(self._txn)}"
        path = f"/rooms/{quote(room)}/send/{quote(event_type)}/{txn}"
        return self.call("PUT", path, content)["event_id"]

    def state(self, room: str, event_type: str, content: dict, state_key: str = "") -> str:
        path = f"/rooms/{quote(room)}/state/{quote(event_type)}/{quote(state_key)}"
        return self.call("PUT", path, content)["event_id"]

    def redact(self, room: str, event_id: str) -> str:
        txn = f"{self.username}-{next(self._txn)}"
        path = f"/rooms/{quote(room)}/redact/{quote(event_id)}/{txn}"
        return self.call("PUT", path, {})["event_id"]

    def invite(self, room: str, user_id: str) -> None:
        self.call("POST", f"/rooms/{quote(room)}/invite", {"user_id": user_id})

    def join(self, room: str) -> None:
        self.call("POST", f"/rooms/{quote(room)}/join", {})

    def leave(self, room: str) -> None:
        self.call("POST", f"/rooms/{quote(room)}/leave", {})

    def messages(self, room: str) -> list[dict]:
        """Every event of the room the server gives this user, oldest first."""
        events: list[dict] = []
        token = None
        while True:
            query = "dir=b&limit=100" + (f"&from={quote(token)}" if token else "")
            page = self.call("GET", f"/rooms/{quote(room)}/messages?{query}")
            events.extend(page.get("chunk", []))
            token = page.get("end")
            if not token or not page.get("chunk"):
                return list(reversed(events))
