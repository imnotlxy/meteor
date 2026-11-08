"""A client of the protocol in `native/headless/PROTOCOL.md`."""

from __future__ import annotations

import base64
import json
import os
import subprocess
import threading
import time
from collections import deque
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable

# Baseline builds speak 2, in which signing in also starts sync.
PROTOCOL_VERSIONS = (2, 3, 4)
SYNC_ON_COMMAND = 3

EventMatcher = Callable[[dict], bool]


class HeadlessError(Exception):
    """Base of everything that stops a tool from talking to a client."""


class CommandFailed(HeadlessError):
    """A command was answered with `error`. `code` is the only thing a tool
    may decide on, see "Error codes" in `PROTOCOL.md`."""

    def __init__(self, cmd: str, code: str, message: str):
        super().__init__(f"{cmd} failed with {code}: {message}")
        self.cmd = cmd
        self.code = code


class ClientDied(HeadlessError):
    """The process ended while something was waiting for it."""

    def __init__(self, returncode: int | None):
        super().__init__(f"the client ended with status {returncode}")
        self.returncode = returncode

    @property
    def killed(self) -> bool:
        return self.returncode == -9


class Stalled(HeadlessError):
    """A wait went on for `stall_limit` seconds. This is a watchdog: it says
    that a run did not finish, never that something is right or wrong, so no
    result depends on how long something took."""


@dataclass(frozen=True)
class Launch:
    """How to start a build. `env` is added to the tool's own environment."""

    binary: Path
    env: tuple[tuple[str, str], ...] = ()
    stall_limit: float = 120.0


class Client:
    """One running client and everything it said that nobody asked about yet.

    Reads stdout on a thread of its own, as the protocol demands. Responses go
    to whoever waits for their `id`, and events into `events`, so commands can
    run side by side and a tool can wait for what happens during one.
    """

    def __init__(self, launch: Launch, data_dir: Path, log: Path | None = None):
        self.data_dir = data_dir
        self.stall_limit = launch.stall_limit
        self.events: deque[dict] = deque()
        self._condition = threading.Condition()
        self._answers: dict[int, dict] = {}
        self._wakes = 0
        self._ended = False
        self._next_id = 1
        self._log = open(log, "ab") if log else subprocess.DEVNULL
        self.process = subprocess.Popen(
            [str(launch.binary)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self._log,
            env={**os.environ, **dict(launch.env)},
            cwd=data_dir,
        )
        threading.Thread(target=self._read, daemon=True).start()
        ready = self.wait_event(lambda event: event["event"] == "ready")
        version = ready["data"]["protocolVersion"]
        if version not in PROTOCOL_VERSIONS:
            raise HeadlessError(f"protocol version {version}, not one of {PROTOCOL_VERSIONS}")
        self.protocol_version = version

    def _read(self) -> None:
        assert self.process.stdout is not None
        for raw in self.process.stdout:
            try:
                line = json.loads(raw)
            except json.JSONDecodeError:
                # After SIGKILL the last line may be cut off; the protocol says
                # to discard it, and the end of the stream follows.
                continue
            with self._condition:
                if "event" in line:
                    self.events.append(line)
                    self._wakes += 1
                else:
                    self._answers[line["id"]] = line
                self._condition.notify_all()
        with self._condition:
            self._ended = True
            self._condition.notify_all()

    def _wait(self, reached: Callable[[], Any], waiting_for: str) -> Any:
        """Holds the lock; `reached` looks at what the reader thread stored."""
        deadline = time.monotonic() + self.stall_limit
        with self._condition:
            while True:
                result = reached()
                if result:
                    return result
                if self._ended:
                    raise ClientDied(self.process.wait())
                left = deadline - time.monotonic()
                if left <= 0:
                    raise Stalled(f"{waiting_for} for {self.stall_limit}s")
                self._condition.wait(left)

    def notify(self) -> None:
        """Something other than this client changed: `until` looks again."""
        with self._condition:
            self._wakes += 1
            self._condition.notify_all()

    def _write(self, line: dict) -> None:
        assert self.process.stdin is not None
        try:
            self.process.stdin.write(json.dumps(line).encode() + b"\n")
            self.process.stdin.flush()
        except (BrokenPipeError, ValueError):
            raise ClientDied(self.process.wait())

    def start(
        self,
        cmd: str,
        args: dict | None = None,
        account: str | None = None,
        payload: bytes | None = None,
    ) -> "Pending":
        """Runs `cmd` without waiting for it."""
        command_id = self._next_id
        self._next_id += 1
        line: dict = {"id": command_id, "cmd": cmd, "args": args or {}}
        if account is not None:
            line["accountId"] = account
        if payload is not None:
            line["payload"] = base64.b64encode(payload).decode()
        self._write(line)
        return Pending(cmd, command_id)

    def answered(self, pending: "Pending") -> bool:
        with self._condition:
            return pending.id in self._answers

    def response(self, pending: "Pending") -> dict:
        answer = self._wait(
            lambda: self._answers.get(pending.id), f"waiting for {pending.cmd} to answer"
        )
        if "error" in answer:
            error = answer["error"]
            raise CommandFailed(pending.cmd, error["code"], error.get("message", ""))
        return answer

    def command(self, cmd: str, args: dict | None = None, account: str | None = None) -> Any:
        """Runs `cmd` and returns its `ok`, or raises `CommandFailed`."""
        return self.response(self.start(cmd, args, account)).get("ok")

    def fetch_bytes(self, cmd: str, args: dict) -> bytes | None:
        """Runs a media command and returns the bytes it answered with."""
        answer = self.response(self.start(cmd, args))
        return base64.b64decode(answer["bytes"]) if "bytes" in answer else None

    def wait_event(self, matches: EventMatcher) -> dict:
        """The first event `matches` accepts, which is taken from `events`."""

        def first() -> dict | None:
            for index, event in enumerate(self.events):
                if matches(event):
                    del self.events[index]
                    return event
            return None

        return self._wait(first, "waiting for an event")

    def until(self, reached: Callable[[], Any], waiting_for: str) -> Any:
        """Calls `reached` now and after every event or `notify` since, until it
        returns something true. The event only says when to look again; the
        state read is what counts, so nothing depends on which event a build
        emits for a change. Wakes are counted before the look rather than after
        it: one that comes during the look may be about a change it just missed."""
        deadline = time.monotonic() + self.stall_limit
        while True:
            with self._condition:
                self.events.clear()
                wakes = self._wakes
            result = reached()
            if result:
                return result
            with self._condition:
                while self._wakes == wakes:
                    if self._ended:
                        raise ClientDied(self.process.wait())
                    left = deadline - time.monotonic()
                    if left <= 0:
                        raise Stalled(f"{waiting_for} for {self.stall_limit}s")
                    self._condition.wait(left)
            if time.monotonic() > deadline:
                raise Stalled(f"{waiting_for} for {self.stall_limit}s")

    def configure(self) -> bool:
        """Points the client at its data directory; tells if it restored."""
        self.command("configure_storage", {"dataDir": str(self.data_dir)})
        event = self.wait_event(lambda e: e["event"] == "session_restored")
        restored = event["data"] is True
        if restored:
            self.start_sync()
        return restored

    def start_sync(self) -> None:
        if self.protocol_version >= SYNC_ON_COMMAND:
            self.command("start_sync")

    def login(self, homeserver: str, username: str, password: str, device: str | None) -> None:
        args = {"homeserverUrl": homeserver, "username": username, "password": password}
        if device:
            args["deviceId"] = device
        self.command("login", args)
        self.wait_event(
            lambda e: e["event"] == "login_completed" and e["data"]["success"] is True
        )
        self.start_sync()

    def snapshot(self, room_id: str) -> dict | None:
        return self.command("timeline_snapshot", {"timelineKey": room_id})

    def shutdown(self) -> None:
        """Ends the process cleanly and waits until it is gone."""
        try:
            self.command("shutdown")
            self._wait(lambda: False, "waiting for the client to end")
        except ClientDied:
            pass
        finally:
            self.close()

    def kill(self) -> None:
        self.process.kill()
        self.process.wait()
        self.close()

    def close(self) -> None:
        if self.process.poll() is None:
            self.process.kill()
            self.process.wait()
        if self.process.stdin:
            try:
                self.process.stdin.close()
            except BrokenPipeError:
                pass
        if self._log is not subprocess.DEVNULL:
            self._log.close()
            self._log = subprocess.DEVNULL


@dataclass(frozen=True)
class Pending:
    """A command that was written and maybe answered."""

    cmd: str
    id: int
