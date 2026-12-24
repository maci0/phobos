"""Check on a real phobos process that `server.restart` starts it again.

Usage: python tools/release/restart_smoke.py <phobos binary>

The process id must stay the same, no descriptor may leak into the new image,
and SIGTERM must end the restarted process with status 0, also during a restart.
Runs with a temporary data directory on a free loopback port and without Klippy.
"""

from __future__ import annotations

import http.client
import json
import os
import signal
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

DEADLINE = 20.0


def free_port() -> int:
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return int(probe.getsockname()[1])


def request(port: int, method: str, path: str) -> object:
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        connection.request(method, path)
        return json.load(connection.getresponse())["result"]
    finally:
        connection.close()


def wait_for_starts(child: subprocess.Popen[bytes], log: Path, starts: int) -> None:
    """Wait until the log holds `starts` lines of a listening server."""
    end = time.monotonic() + DEADLINE
    while log.read_text(encoding="utf-8").count("listening on http://") < starts:
        if child.poll() is not None or time.monotonic() > end:
            raise SystemExit(
                f"start {starts} did not happen:\n{log.read_text(encoding='utf-8')}"
            )
        time.sleep(0.05)


def inherited(pid: int) -> set[int]:
    """Descriptors of `pid` that an exec does not close."""
    kept = set()
    for entry in Path(f"/proc/{pid}/fdinfo").iterdir():
        try:
            text = entry.read_text(encoding="utf-8")
        except FileNotFoundError:
            continue
        flags = next(line for line in text.splitlines() if line.startswith("flags:"))
        if not int(flags.split()[1], 8) & os.O_CLOEXEC:
            kept.add(int(entry.name))
    return kept


def main() -> None:
    binary = str(Path(sys.argv[1]).resolve())
    port = free_port()
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        config = root / "moonraker.conf"
        config.write_text(
            f"[server]\nhost: 127.0.0.1\nport: {port}\n"
            f"klippy_uds_address: {root}/absent\n",
            encoding="utf-8",
        )
        log = root / "log"
        with log.open("wb") as output:
            child = subprocess.Popen(
                [binary, "-c", str(config), "-d", str(root / "data")],
                stdin=subprocess.DEVNULL,
                stdout=output,
                stderr=output,
            )
        try:
            for start in range(1, 4):
                wait_for_starts(child, log, start)
                request(port, "GET", "/server/info")
                leaked = inherited(child.pid) - {0, 1, 2}
                if leaked:
                    raise SystemExit(f"descriptors {leaked} survive a restart")
                if request(port, "POST", "/server/restart") != "ok":
                    raise SystemExit("restart was not accepted")
            # The third restart is due in 100 ms; SIGTERM comes first and wins.
            child.send_signal(signal.SIGTERM)
            if status := child.wait(timeout=DEADLINE):
                raise SystemExit(f"SIGTERM after a restart ended with {status}")
            if "exiting on SIGTERM" not in log.read_text(encoding="utf-8"):
                raise SystemExit("SIGTERM did not end the process")
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
    print("restart smoke: two restarts under one process id, clean SIGTERM exit")


if __name__ == "__main__":
    main()
