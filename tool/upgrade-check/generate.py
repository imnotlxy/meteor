#!/usr/bin/env python3
"""Runs the workload with an SDK-based build and keeps what it leaves behind."""
from __future__ import annotations

import argparse
import shutil
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "stack-diff"))

from harness.headless import Launch  # noqa: E402
from harness.proxy import Proxy  # noqa: E402
from sdk_workload import run_workload  # noqa: E402


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", type=Path, required=True, help="headless binary of the SDK-based build")
    parser.add_argument("--homeserver", required=True)
    parser.add_argument("--registration-token")
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()

    shutil.rmtree(args.out, ignore_errors=True)
    data, peer_dir, logs = args.out / "data", args.out / "peer", args.out / "logs"
    for directory in (data, peer_dir, logs):
        directory.mkdir(parents=True)
    with Proxy(args.homeserver) as proxy:
        launch = Launch(args.build, stall_limit=60)
        manifest, peer = run_workload(
            launch, data, peer_dir, args.homeserver, args.registration_token, proxy, logs
        )
        manifest.write(args.out / "manifest.json")
        peer.shutdown()


if __name__ == "__main__":
    main()
