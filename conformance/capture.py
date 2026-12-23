#!/usr/bin/env python3
"""Golden capture harness for the phobos conformance oracle.

Boots stock Moonraker (vendored, commit 73e8d79) **without Klippy**, sends a
scripted sequence of HTTP REST + HTTP JSON-RPC + WebSocket JSON-RPC requests,
captures the ordered response+notification stream, and writes the result as
JSON golden files under ``conformance/golden/``.

Usage:
  (cd vendor/moonraker && uv sync --locked)
  uv run --locked python conformance/capture.py

The script starts Moonraker as a subprocess, waits for it to become ready, then
runs the request sequence.  It does NOT import any Moonraker code; it is a
pure black-box client, so the capture is independent of Moonraker internals.
"""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import pathlib
import signal
import socket
import subprocess
import sys
import tempfile
import time
from typing import Any

# ---------------------------------------------------------------------------
# Dependencies (checked lazily, after argument parsing)
# ---------------------------------------------------------------------------
# httpx/websockets are imported inside the request paths below, not at
# module top: `--help` and usage errors must work with a bare interpreter
# that has no project dependencies installed (argparse exits 0/2 before
# any network dependency is touched).
_MISSING_DEPS = ("httpx required: uv run --locked python conformance/capture.py ... "
                 "(project dev dependencies)")

httpx = None  # imported lazily by _require_deps()
ws_connect = None  # imported lazily by _require_deps()


def _require_deps() -> tuple:
    """Import httpx and the websockets client, or exit 1 with how to get them."""
    global httpx, ws_connect
    try:
        # Availability probe only: the client symbols below are what run.
        import httpx as _httpx
        from websockets.asyncio.client import connect as _ws_connect
    except ImportError:
        print(_MISSING_DEPS, file=sys.stderr)
        sys.exit(1)
    httpx, ws_connect = _httpx, _ws_connect
    return httpx, ws_connect


# ---------------------------------------------------------------------------
# Minimal Moonraker config (no Klippy, no database persistence)
# ---------------------------------------------------------------------------
MINIMAL_CONFIG = """\
[server]
host: 127.0.0.1
port: {port}
klippy_uds_address: /tmp/phobos-oracle-nonexistent-klippy.sock

[authorization]
trusted_clients:
  127.0.0.1

[machine]
provider: none

[data_store]
temperature_store_size: 0
gcode_store_size: 0
"""


def require_free_port(port: int) -> None:
    """Refuse a port that another process serves: it would answer instead."""
    with socket.socket() as probe:
        probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            probe.bind(("127.0.0.1", port))
        except OSError as err:
            raise RuntimeError(f"port {port} is not available: {err}") from err


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
class OracleCapture:
    """Manages a single Moonraker process and records its observable output."""

    def __init__(self, port: int, workdir: pathlib.Path, moonraker_dir: pathlib.Path):
        self.port = port
        self.workdir = workdir
        self.moonraker_dir = moonraker_dir
        self.proc: subprocess.Popen | None = None
        self.stream: list[dict[str, Any]] = []  # ordered capture log
        self._ws_notifications: list[dict[str, Any]] = []  # from WS listener

    # ------------------------------------------------------------------
    # Lifecycle
    # ------------------------------------------------------------------
    async def start(self) -> None:
        """Write config, start Moonraker subprocess, wait for it to accept."""
        cfg = MINIMAL_CONFIG.format(port=self.port)
        cfg_path = self.workdir / "moonraker.conf"
        cfg_path.write_text(cfg)

        env = os.environ.copy()
        env["PYTHONPATH"] = str(self.moonraker_dir)
        # Ensure Moonraker writes its log somewhere isolated.
        log_path = self.workdir / "moonraker.log"

        # Run Moonraker with its own locked environment directly, like
        # tools/perf_harness/bench_local.sh: bare `uv run` (even with a
        # --with pin) re-resolves over the network with no lockfile hashes,
        # so the oracle's Moonraker would drift from the vendored commit
        # (73e8d79) it is meant to pin. The operator syncs that checkout
        # once (`uv sync --locked` in vendor/moonraker); fail here with
        # that instruction instead of resolving anything.
        moonraker_python = os.environ.get(
            "MOONRAKER_PYTHON",
            str(self.moonraker_dir / ".venv" / "bin" / "python"),
        )
        if not pathlib.Path(moonraker_python).is_file():
            raise FileNotFoundError(
                f"Moonraker interpreter not found: {moonraker_python}. "
                "Sync the vendored checkout first (uv sync --locked in "
                "vendor/moonraker) or set MOONRAKER_PYTHON to an existing "
                "Moonraker environment."
            )
        require_free_port(self.port)
        self.proc = subprocess.Popen(
            [
                moonraker_python,
                "-m", "moonraker",
                # Without -d Moonraker would open the operator's ~/printer_data.
                "-d", str(self.workdir / "data"),
                "-c", str(cfg_path),
                "-l", str(log_path),
            ],
            cwd=str(self.moonraker_dir),
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        await self._wait_ready(timeout=15.0)

    async def stop(self) -> None:
        """Terminate the Moonraker process."""
        if self.proc is None:
            return
        self.proc.send_signal(signal.SIGTERM)
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()

    async def _wait_ready(self, timeout: float) -> None:
        """Poll /server/info until Moonraker responds."""
        deadline = time.monotonic() + timeout
        httpx, _ws = _require_deps()
        assert self.proc is not None
        while time.monotonic() < deadline:
            if self.proc.poll() is not None:
                raise RuntimeError(
                    f"Moonraker exited with status {self.proc.returncode}")
            try:
                async with httpx.AsyncClient() as cli:
                    resp = await cli.get(
                        f"http://127.0.0.1:{self.port}/server/info",
                        timeout=2,
                    )
                    if resp.status_code == 200:
                        return
            except Exception:
                pass
            await asyncio.sleep(0.3)
        raise RuntimeError(f"Moonraker did not become ready within {timeout}s")

    # ------------------------------------------------------------------
    # Request helpers
    # ------------------------------------------------------------------
    def _record(self, kind: str, request: dict, response: Any) -> None:
        self.stream.append({
            "kind": kind,
            "request": request,
            "response": response,
        })

    async def http_get(self, path: str):
        """REST GET, captured."""
        httpx, _ws = _require_deps()
        async with httpx.AsyncClient() as cli:
            resp = await cli.get(
                f"http://127.0.0.1:{self.port}{path}",
                timeout=5,
            )
            body = resp.json()
            self._record("http_get", {"path": path}, body)
            return resp

    async def http_post_jsonrpc(self, method: str, params: Any = None, req_id: int = 1) -> dict:
        """JSON-RPC over HTTP POST /server/jsonrpc, captured."""
        payload: dict[str, Any] = {
            "jsonrpc": "2.0",
            "method": method,
            "id": req_id,
        }
        if params is not None:
            payload["params"] = params

        httpx, _ws = _require_deps()
        async with httpx.AsyncClient() as cli:
            resp = await cli.post(
                f"http://127.0.0.1:{self.port}/server/jsonrpc",
                json=payload,
                timeout=5,
            )
            body = resp.json()
            self._record("http_jsonrpc", payload, body)
            return body

    async def ws_request(self, method: str, params: Any = None, req_id: int = 1) -> dict:
        """Single JSON-RPC request over WebSocket, captured."""
        payload: dict[str, Any] = {
            "jsonrpc": "2.0",
            "method": method,
            "id": req_id,
        }
        if params is not None:
            payload["params"] = params

        _http, ws_connect = _require_deps()
        async with ws_connect(f"ws://127.0.0.1:{self.port}/websocket") as ws:
            await ws.send(json.dumps(payload))
            # Skip notifications (notify_proc_stat_update can arrive first).
            while True:
                raw = await asyncio.wait_for(ws.recv(), timeout=5)
                assert isinstance(raw, str)
                body = json.loads(raw)
                if body.get("id") == req_id:
                    break
            self._record("ws_jsonrpc", payload, body)
            return body

    async def ws_capture_notifications(self, duration: float) -> None:
        """Connect a WebSocket and capture all notifications for `duration` seconds."""
        captured: list[dict] = []

        async def listener():
            _http, ws_connect = _require_deps()
            async with ws_connect(f"ws://127.0.0.1:{self.port}/websocket") as ws:
                # Identify so we get subscribed to notifications.
                await ws.send(json.dumps({
                    "jsonrpc": "2.0",
                    "method": "server.connection.identify",
                    "params": {
                        "client_name": "oracle-capture",
                        "version": "1.0",
                        "type": "web",
                        "url": "http://localhost",
                    },
                    "id": 9999,
                }))
                # Discard the identify response.
                await asyncio.wait_for(ws.recv(), timeout=5)

                deadline = time.monotonic() + duration
                while time.monotonic() < deadline:
                    try:
                        raw = await asyncio.wait_for(ws.recv(), timeout=1.0)
                        assert isinstance(raw, str)
                        msg = json.loads(raw)
                        if "method" in msg and "id" not in msg:
                            captured.append(msg)
                    except TimeoutError:
                        continue
                    except Exception:
                        break

        await asyncio.wait_for(listener(), timeout=duration + 5)
        self._ws_notifications = captured
        for n in captured:
            self._record("ws_notification", {}, n)

    # ------------------------------------------------------------------
    # Golden serialization
    # ------------------------------------------------------------------
    def write_golden(self, outdir: pathlib.Path) -> None:
        """Write the capture stream as a golden JSON file."""
        outdir.mkdir(parents=True, exist_ok=True)
        golden = {
            "moonraker_commit": "73e8d79",
            "port": self.port,
            "stream": self.stream,
        }
        outfile = outdir / "capture.json"
        outfile.write_text(json.dumps(golden, indent=2, sort_keys=True))


# ---------------------------------------------------------------------------
# Request sequence
# ---------------------------------------------------------------------------
async def run_sequence(cap: OracleCapture) -> None:
    """Execute the comprehensive request sequence against the running Moonraker.

    Only includes methods validated against the pinned vendored Moonraker
    (commit 73e8d79).  Components the minimal config does not load (sensor,
    spoolman, notifier, wled, td1, power, update_manager, octoprint_compat)
    are excluded from the golden capture.
    """

    # ── Phase 1: HTTP REST read-only endpoints ──
    rest_gets = [
        # server
        "/server/info",
        "/server/config",
        "/server/temperature_store",
        "/server/gcode_store",
        "/server/history/list",
        "/server/history/totals",
        "/server/job_queue/status",
        "/server/files/list",
        "/server/files/roots",
        "/server/files/thumbnails?filename=",
        "/server/files/directory?path=gcodes",
        "/server/announcements/list",
        "/server/announcements/feeds",
        "/server/webcams/list",
        "/server/extensions/list",
        "/server/database/list",
        # access
        "/access/info",
        "/access/users/list",
        "/access/user",
        # machine
        "/machine/proc_stats",
        "/machine/system_info",
        "/machine/peripherals/serial",
        "/machine/peripherals/usb",
        "/machine/peripherals/video",
        "/machine/sudo/info",
    ]
    for path in rest_gets:
        await cap.http_get(path)

    # ── Phase 2: HTTP JSON-RPC read-only methods ──
    jsonrpc_gets = [
        "server.info",
        "server.config",
        "server.temperature_store",
        "server.gcode_store",
        "server.history.list",
        "server.history.totals",
        "server.job_queue.status",
        "server.files.list",
        "server.files.roots",
        "server.announcements.list",
        "server.announcements.feeds",
        "server.webcams.list",
        "server.extensions.list",
        "server.database.list",
        "access.info",
        "access.users.list",
        "machine.proc_stats",
        "machine.system_info",
        "machine.peripherals.serial",
        "machine.peripherals.usb",
        "machine.peripherals.video",
        "machine.sudo.info",
    ]
    req_id = 1
    for method in jsonrpc_gets:
        await cap.http_post_jsonrpc(method, req_id=req_id)
        req_id += 1

    # ── Phase 3: HTTP JSON-RPC with params ──
    await cap.http_post_jsonrpc("server.files.thumbnails", {"filename": ""}, req_id=req_id)
    req_id += 1

    # ── Phase 4: WebSocket JSON-RPC ──
    ws_req_id = 9900
    await cap.ws_request("server.info", req_id=ws_req_id)
    ws_req_id += 1
    await cap.ws_request("server.connection.identify", {
        "client_name": "oracle",
        "version": "1.0",
        "type": "web",
        "url": "http://localhost",
    }, req_id=ws_req_id)
    ws_req_id += 1
    await cap.ws_request("server.websocket.id", req_id=ws_req_id)
    ws_req_id += 1

    # ── Phase 5: Captured notifications ──
    await cap.ws_capture_notifications(3.5)


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
async def main() -> None:
    parser = argparse.ArgumentParser(description="Moonraker golden capture")
    parser.add_argument("--moonraker-dir", default=None,
                        help="Path to vendored Moonraker checkout")
    parser.add_argument("--port", type=int, default=7020,
                        help="Port for Moonraker to listen on")
    parser.add_argument("--outdir", default=pathlib.Path(__file__).resolve().parent / "golden",
                        help="Output directory for golden files")
    args = parser.parse_args()

    moonraker_dir = pathlib.Path(args.moonraker_dir) if args.moonraker_dir else (
        pathlib.Path(__file__).resolve().parent.parent / "vendor" / "moonraker"
    )
    if not moonraker_dir.is_dir():
        print(f"Moonraker dir not found: {moonraker_dir}", file=sys.stderr)
        sys.exit(1)

    outdir = pathlib.Path(args.outdir).resolve()

    with tempfile.TemporaryDirectory(prefix="phobos-oracle-") as tmpdir:
        workdir = pathlib.Path(tmpdir)
        cap = OracleCapture(args.port, workdir, moonraker_dir)

        print(f"Starting Moonraker on port {args.port}...")
        try:
            await cap.start()
            print("Moonraker ready. Running request sequence...")
            await run_sequence(cap)
        finally:
            print("Stopping Moonraker...")
            await cap.stop()

        cap.write_golden(outdir)
        print(f"Golden written to {outdir / 'capture.json'} "
              f"({len(cap.stream)} events)")


if __name__ == "__main__":
    asyncio.run(main())
