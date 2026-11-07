"""Throwaway homeservers on private ports, each one new and empty.

Starting from nothing rather than from a seeded copy means a run needs nothing
but the server itself, and both kinds begin from the same state.
"""

from __future__ import annotations

import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

REGISTRATION_TOKEN = "stack-diff"
REPOSITORY = Path(__file__).resolve().parents[3]
DEFAULT_SYNAPSE_IMAGE = "localhost/complement-synapse:latest"
STARTUP_LIMIT_SECONDS = 120.0
ANSI_COLOUR = re.compile(r"\x1b\[[0-9;]*m")


def free_port() -> int:
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def wait_until_up(url: str, process: subprocess.Popen | None) -> None:
    """A server tells nobody that it is listening, so this is the one place
    that has to ask until it answers."""
    deadline = time.monotonic() + STARTUP_LIMIT_SECONDS
    while time.monotonic() < deadline:
        if process and process.poll() is not None:
            raise RuntimeError(f"the homeserver ended with {process.returncode}")
        try:
            with urllib.request.urlopen(url + "/_matrix/client/versions"):
                return
        except (urllib.error.URLError, ConnectionError):
            time.sleep(0.05)
    raise RuntimeError(f"no homeserver on {url} after {STARTUP_LIMIT_SECONDS}s")


class Continuwuity:
    kind = "continuwuity"
    expands_me = False

    def __init__(self, directory: Path, binary: Path | None = None):
        self.directory = directory
        self.binary = binary or self._pinned_binary()
        self.port = free_port()
        self.url = f"http://127.0.0.1:{self.port}"
        self.process: subprocess.Popen | None = None

    @staticmethod
    def _pinned_binary() -> Path:
        script = REPOSITORY / "tool/e2e/homeservers/continuwuity.sh"
        return Path(subprocess.check_output([script], text=True).strip())

    def __enter__(self) -> "Continuwuity":
        self.directory.mkdir(parents=True, exist_ok=True)
        config = self.directory / "continuwuity.toml"
        config.write_text(
            f"""[global]
server_name = "localhost"
database_path = "{self.directory}/data"
address = ["127.0.0.1"]
port = {self.port}
allow_federation = false
allow_registration = true
registration_token = "{REGISTRATION_TOKEN}"
allow_encryption = true
new_user_displayname_suffix = ""
log = "warn"
"""
        )
        with open(self.directory / "server.log", "wb") as log:
            self.process = subprocess.Popen(
                [str(self.binary), "-c", str(config)], stdout=log, stderr=log
            )
        wait_until_up(self.url, self.process)
        return self

    def first_registration_token(self) -> str:
        """A new Continuwuity takes only a one-time token until its first account
        exists, and the only place it tells that token is its log."""
        deadline = time.monotonic() + STARTUP_LIMIT_SECONDS
        while time.monotonic() < deadline:
            log = (self.directory / "server.log").read_text(errors="replace")
            found = re.search(r"registration token (\S+) ", ANSI_COLOUR.sub("", log))
            if found:
                return found.group(1)
            time.sleep(0.05)
        raise RuntimeError("the homeserver never logged its first registration token")

    def __exit__(self, *_: object) -> None:
        assert self.process is not None
        # Nothing of a throwaway server is worth a clean stop, which can take
        # as long as its open sync requests do.
        self.process.kill()
        self.process.wait()
        shutil.rmtree(self.directory / "data", ignore_errors=True)


class Synapse:
    """The Complement image of Synapse, run with its own SQLite database.

    `image` is one built from Synapse's `docker/complement/Dockerfile`. The
    image insists on a certificate authority for federation, which nothing
    here uses, so a throwaway one is made for each run.
    """

    kind = "synapse"
    expands_me = True

    def __init__(self, directory: Path, image: str = DEFAULT_SYNAPSE_IMAGE):
        self.directory = directory
        self.image = image
        self.port = free_port()
        self.url = f"http://127.0.0.1:{self.port}"
        self.name = f"stack-diff-{os.getpid()}-{self.port}"
        self.engine = shutil.which("podman") or shutil.which("docker") or "podman"

    def __enter__(self) -> "Synapse":
        authority = self.directory / "ca"
        authority.mkdir(parents=True, exist_ok=True)
        subprocess.run(
            [
                "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                "-keyout", str(authority / "ca.key"), "-out", str(authority / "ca.crt"),
                "-days", "2", "-subj", "/CN=stack-diff",
            ],
            check=True,
            capture_output=True,
        )
        shared = self.shared_config()
        subprocess.run(
            [
                self.engine, "run", "--detach", "--rm", "--name", self.name,
                "--publish", f"127.0.0.1:{self.port}:8008",
                "--volume", f"{authority}:/complement/ca:ro",
                "--volume", f"{shared}:/conf/shared.yaml.j2:ro",
                "--env", "SERVER_NAME=localhost",
                "--env", "SYNAPSE_COMPLEMENT_DATABASE=sqlite",
                self.image,
            ],
            check=True,
            capture_output=True,
        )
        wait_until_up(self.url, None)
        return self

    def shared_config(self) -> Path:
        """The image's config with this server's real address: a login answer
        names `public_baseurl`, and clients go on with what it says."""
        template = subprocess.check_output(
            [self.engine, "run", "--rm", "--entrypoint", "cat", self.image, "/conf/shared.yaml.j2"],
            text=True,
        )
        patched, replaced = re.subn(
            r"^public_baseurl:.*$", f"public_baseurl: {self.url}/", template, flags=re.MULTILINE
        )
        if not replaced:
            raise RuntimeError(f"{self.image} sets no public_baseurl in its shared config")
        path = self.directory / "shared.yaml.j2"
        path.write_text(patched)
        return path

    def first_registration_token(self) -> str:
        return REGISTRATION_TOKEN

    def __exit__(self, *_: object) -> None:
        subprocess.run([self.engine, "rm", "--force", self.name], capture_output=True)
        shutil.rmtree(self.directory / "ca", ignore_errors=True)


def stop_cleanly_on_sigterm() -> None:
    """Without this a terminated tool would leave its homeserver running, since
    Python only unwinds `with` blocks for an exception."""
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(128 + signal.SIGTERM))


def homeserver(kind: str, directory: Path, continuwuity: Path | None, synapse_image: str | None):
    if kind == "continuwuity":
        return Continuwuity(directory, continuwuity)
    if kind == "synapse":
        return Synapse(directory, synapse_image or DEFAULT_SYNAPSE_IMAGE)
    raise ValueError(f"no such homeserver kind: {kind}")
