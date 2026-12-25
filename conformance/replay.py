#!/usr/bin/env python3
"""Send the recorded requests to phobos and compare its answers with Moonraker's.

The script reads a file that ``capture.py`` wrote and starts phobos with an
equivalent configuration. It sends the same requests in the same order and
compares the replies and notifications of phobos with the recorded ones. Some
values always differ, such as ids and times. The manifest below (§8a) says which
fields are masked, sorted or changed on both sides before the comparison.

The rules for this are only in this file.

Usage:
  zig build --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug --prefix .scratch/conformance
  python3 conformance/replay.py --phobos .scratch/conformance/bin/phobos --golden conformance/golden/capture.json
"""

from __future__ import annotations

import argparse
import asyncio
import copy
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
# Dependencies
# ---------------------------------------------------------------------------
# httpx and websockets are imported only when they are needed. `--help` and
# usage errors must also work with a Python that has no packages installed.
_MISSING_DEPS = ("httpx and websockets are needed. Run: "
                 "uv run --locked python conformance/replay.py ...")

httpx = None  # set by _require_deps()
ws_connect = None  # set by _require_deps()


def _require_deps() -> tuple:
    """Import httpx and the websockets client, or exit 1 with how to get them."""
    global httpx, ws_connect
    try:
        # The names without the underscore are used below.
        import httpx as _httpx
        from websockets.asyncio.client import connect as _ws_connect
    except ImportError:
        print(_MISSING_DEPS, file=sys.stderr)
        sys.exit(1)
    httpx, ws_connect = _httpx, _ws_connect
    return httpx, ws_connect


# ===========================================================================
# §8a Normalization manifest
# ===========================================================================

MANIFEST: list[dict[str, Any]] = [
    # --- server.connection.identify ---
    {"method": "server.connection.identify", "field": "connection_id", "rule": "mask"},
    # --- server.websocket.id ---
    {"method": "server.websocket.id", "field": "websocket_id", "rule": "mask"},
    # --- server.info ---
    {"method": "server.info", "field": "moonraker_version", "rule": "version_pin"},
    {"method": "server.info", "field": "software_version", "rule": "version_pin"},
    {"method": "server.info", "field": "components", "rule": "sort_array"},
    {"method": "server.info", "field": "failed_components", "rule": "sort_array"},
    {"method": "server.info", "field": "registered_directories", "rule": "path_relativize"},
    {"method": "server.info", "field": "warnings", "rule": "structure_compare"},
    {"method": "server.info", "field": "klippy_state", "rule": "mask"},
    {"method": "server.info", "field": "klippy_connected", "rule": "mask"},
    {"method": "server.info", "field": "websocket_count", "rule": "mask"},
    # --- server.config ---
    {"method": "server.config", "field": "config_file", "rule": "path_relativize"},
    {"method": "server.config", "field": "config", "rule": "structure_compare"},
    {"method": "server.config", "field": "orig", "rule": "structure_compare"},
    {"method": "server.config", "field": "files", "rule": "files_compare"},
    {"method": "server.config", "field": "filename", "rule": "path_relativize"},
    # --- server.files.list ---
    {"method": "server.files.list", "field": "path", "rule": "path_relativize"},
    {"method": "server.files.list", "field": "", "rule": "sort_array"},
    # --- server.files.roots ---
    {"method": "server.files.roots", "field": "path", "rule": "path_relativize"},
    {"method": "server.files.roots", "field": "", "rule": "sort_array"},
    # --- server.files.directory ---
    {"method": "server.files.directory", "field": "files", "rule": "sort_array"},
    {"method": "server.files.directory", "field": "dirs", "rule": "sort_array"},
    {"method": "server.files.directory", "field": "files.path", "rule": "path_relativize"},
    {"method": "server.files.directory", "field": "files.filename", "rule": "path_relativize"},
    {"method": "server.files.directory", "field": "root_info.path", "rule": "path_relativize"},
    {"method": "server.files.directory", "field": "dirs.dirname", "rule": "path_relativize"},
    {"method": "server.files.directory", "field": "dirs.path", "rule": "path_relativize"},
    {"method": "server.files.directory", "field": "disk_usage", "rule": "structure_compare"},
    # --- server.database.list ---
    {"method": "server.database.list", "field": "", "rule": "mask"},
    # --- access.info ---
    {"method": "access.info", "field": "trusted", "rule": "mask"},
    # --- access.user ---
    {"method": "*", "field": "created_on", "rule": "mask"},
    # --- machine.proc_stats ---
    {"method": "machine.proc_stats", "field": "", "rule": "mask"},
    # --- machine.system_info ---
    {"method": "machine.system_info", "field": "", "rule": "mask"},
    # --- machine.peripherals.serial ---
    {"method": "machine.peripherals.serial", "field": "serial_devices", "rule": "structure_compare"},
    # --- machine.peripherals.usb ---
    {"method": "machine.peripherals.usb", "field": "usb_devices", "rule": "structure_compare"},
    # --- machine.peripherals.video ---
    {"method": "machine.peripherals.video", "field": "v4l2_devices", "rule": "mask"},
    # --- wildcards ---
    {"method": "*", "field": "*_id", "rule": "mask"},
    {"method": "*", "field": "*_time", "rule": "mask"},
    {"method": "*", "field": "*_timestamp", "rule": "mask"},
    {"method": "*", "field": "*_uptime", "rule": "mask"},
]


def _method_matches(pattern: str, method: str) -> bool:
    if pattern == "*":
        return True
    if pattern == method:
        return True
    # Compare without a query string ("server.files.directory?path=gcodes").
    if "?" in method:
        base = method.split("?", 1)[0]
        if pattern == base:
            return True
    return False


def _field_matches(pattern: str, field: str) -> bool:
    if pattern == field:
        return True
    if pattern.startswith("*") and len(pattern) > 1 and "*" not in pattern[1:]:
        return field.endswith(pattern[1:])
    # A "*" stands for one part of a path: "result.*.path" matches "result.foo.path".
    if "*" in pattern:
        import re
        regex = re.escape(pattern).replace(r"\*", r"[^.]+")
        if re.fullmatch(regex, field):
            return True
    # A name also matches the last part of a path: "klippy_state" matches
    # "result.klippy_state".
    if "." in field:
        last = field.rsplit(".", 1)[-1]
        if pattern == last:
            return True
    return False


def _should_apply(field_path: str, method: str, rule: str) -> bool:
    for entry in MANIFEST:
        if entry["rule"] != rule:
            continue
        if not _method_matches(entry["method"], method):
            continue
        if _field_matches(entry["field"], field_path):
            return True
    return False


def _norm_mask(value: Any) -> Any:
    if isinstance(value, bool):
        return False
    if isinstance(value, int) and not isinstance(value, bool):
        return -1
    if isinstance(value, float):
        return -1.0
    if isinstance(value, str):
        return "MASKED"
    return value  # null, arrays and objects stay as they are


def _norm_version_pin(value: Any) -> Any:
    if isinstance(value, str):
        return "__VERSION__"
    return value


def _norm_path_relativize(value: Any) -> Any:
    if isinstance(value, str):
        markers = ["phobos/", "moonraker/"]
        for marker in markers:
            idx = value.find(marker)
            if idx >= 0:
                return "<DATADIR>/" + value[idx + len(marker):]
        # Without a marker, keep only the file name.
        base = os.path.basename(value) if "/" in value or "\\" in value else value
        return "<DATADIR>/" + base
    return value


def _norm_sort_array(value: Any) -> Any:
    if isinstance(value, list):
        try:
            return sorted(value, key=lambda x: json.dumps(x, sort_keys=True))
        except (TypeError, ValueError):
            return value
    return value


def _mask_leaf(value: Any) -> Any:
    if isinstance(value, bool):
        return False
    return 0 if isinstance(value, (int, float)) else "MASKED"


def _norm_structure_compare(value: Any) -> Any:
    """Keep the length and structure of a list, and mask its values.

    The keys of each object stay. Numbers become 0, bools become false, and
    strings and null become "MASKED". The list is sorted by its original content
    before the values are masked, so that the order is always the same.
    """
    if not isinstance(value, list):
        return value
    # Lists of devices or namespaces have no fixed order.
    try:
        items = sorted(value, key=lambda x: json.dumps(x, sort_keys=True))
    except (TypeError, ValueError):
        items = value
    return [
        _norm_object_compare(item) if isinstance(item, dict) else _mask_leaf(item)
        for item in items
    ]


def _norm_files_compare(value: Any) -> Any:
    """Mask the files of server.config, but keep file names and section names."""
    if not isinstance(value, list):
        return value
    result = []
    for item in value:
        if isinstance(item, dict):
            new_item = {}
            for k, v in item.items():
                if k == "filename":
                    new_item[k] = _norm_path_relativize(v)
                elif isinstance(v, list):
                    new_item[k] = sorted(v)
                else:
                    new_item[k] = "MASKED"
            result.append(new_item)
    return sorted(result, key=lambda x: json.dumps(x, sort_keys=True))


def _norm_object_compare(value: Any) -> Any:
    """Keep the keys and the nesting of an object, and mask its values.

    Numbers become 0, bools become false, and strings and null become "MASKED".
    Nested lists and objects are treated the same way. Two objects are then
    equal when they have the same keys at every level, whatever the values are.
    """
    if not isinstance(value, dict):
        return value
    result = {}
    for k, v in value.items():
        if isinstance(v, dict):
            result[k] = _norm_object_compare(v)
        elif isinstance(v, list):
            result[k] = _norm_structure_compare(v)
        else:
            result[k] = _mask_leaf(v)
    return result


def normalize(obj: Any, method: str, path: str = "") -> Any:
    """Apply the rules of the manifest for `method` to `obj` and everything in it."""
    # The rule "mask" replaces a whole list or object.
    if isinstance(obj, (dict, list)) and _should_apply(path, method, "mask"):
        return "MASKED"

    if isinstance(obj, dict):
        if _should_apply(path, method, "structure_compare"):
            return _norm_object_compare(obj)
        result = {}
        for key, val in obj.items():
            child_path = f"{path}.{key}" if path else key
            result[key] = normalize(val, method, child_path)
        return result

    if isinstance(obj, list):
        if _should_apply(path, method, "files_compare"):
            return _norm_files_compare(obj)
        if _should_apply(path, method, "structure_compare"):
            return _norm_structure_compare(obj)
        if _should_apply(path, method, "sort_array"):
            result = [normalize(item, method, path) for item in obj]
            return _norm_sort_array(result)
        return [normalize(item, method, path) for item in obj]

    if isinstance(obj, str):
        if _should_apply(path, method, "mask"):
            return _norm_mask(obj)
        if _should_apply(path, method, "version_pin"):
            return _norm_version_pin(obj)
        if _should_apply(path, method, "path_relativize"):
            return _norm_path_relativize(obj)
        return obj

    if isinstance(obj, bool):
        if _should_apply(path, method, "mask"):
            return _norm_mask(obj)
        return obj

    if isinstance(obj, int):
        if _should_apply(path, method, "mask"):
            return _norm_mask(obj)
        return obj

    if isinstance(obj, float):
        if _should_apply(path, method, "mask"):
            return _norm_mask(obj)
        return obj

    return obj  # null


def _coerce_ints_to_floats(obj: Any) -> Any:
    """Change every int in `obj` to a float.

    Zig writes the float 20.0 as `20`, and Python writes it as `20.0`. The same
    value, such as `default_metadata_parser_timeout`, is then read as an int from
    phobos and as a float from the golden file, and the texts would differ.
    """
    if isinstance(obj, int) and not isinstance(obj, bool):
        return float(obj)
    if isinstance(obj, dict):
        return {k: _coerce_ints_to_floats(v) for k, v in obj.items()}
    if isinstance(obj, list):
        return [_coerce_ints_to_floats(v) for v in obj]
    return obj


def normalized_equal(golden: Any, phobos: Any, method: str) -> bool:
    """Return True if both are equal after the rules for `method` were applied."""
    try:
        a = normalize(copy.deepcopy(golden), method)
        b = normalize(copy.deepcopy(phobos), method)
        a = _coerce_ints_to_floats(a)
        b = _coerce_ints_to_floats(b)
        return json.dumps(a, sort_keys=True) == json.dumps(b, sort_keys=True)
    except Exception:
        return False


def responses_match(golden: dict, phobos: dict, method: str) -> bool:
    """Compare two replies.

    A `result` never matches an error, also when the manifest masks the whole
    result of the method.
    """
    if ("result" in golden) != ("result" in phobos):
        return False
    return normalized_equal(
        golden.get("result", golden), phobos.get("result", phobos), method)


def _extract_method(req: dict) -> str:
    """Return the JSON-RPC method name of a request."""
    if "method" in req:
        return req["method"]
    # A REST request has only a path. Its method name follows from it.
    path = req.get("path", "")
    return path.lstrip("/").replace("/", ".")


def require_free_port(port: int) -> None:
    """Raise an error if another process has the port, because it would answer."""
    with socket.socket() as probe:
        probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            probe.bind(("127.0.0.1", port))
        except OSError as err:
            raise RuntimeError(f"port {port} is not available: {err}") from err


# ===========================================================================
# The phobos process
# ===========================================================================
class PhobosRunner:
    """Starts and stops one phobos process."""

    def __init__(self, binary: pathlib.Path, port: int, workdir: pathlib.Path):
        self.binary = binary
        self.port = port
        self.workdir = workdir
        self.proc: subprocess.Popen | None = None

    def start(self) -> None:
        """Write the configuration, start phobos and wait until it is ready."""
        # Each run has its own data directory, so runs at the same time cannot
        # use or delete each other's files.
        data_path = self.workdir / "data"
        cfg_path = self.workdir / "moonraker.conf"
        cfg_path.write_text(
            f"[server]\n"
            f"host: 127.0.0.1\n"
            f"port: {self.port}\n"
            f"klippy_uds_address: /tmp/phobos-oracle-nonexistent-klippy.sock\n"
            f"\n"
            f"[authorization]\n"
            f"trusted_clients: 127.0.0.1\n"
            f"\n"
            f"[data_store]\n"
            f"gcode_store_size: 0\n"
            f"temperature_store_size: 0\n"
            f"\n"
            f"[machine]\n"
            f"provider: none\n"
        )

        require_free_port(self.port)
        proc = self.proc = subprocess.Popen(
            [str(self.binary), "-c", str(cfg_path), "-d", str(data_path)],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )

        deadline = time.monotonic() + 10.0
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                raise RuntimeError(f"phobos exited with status {proc.returncode}")
            try:
                s = socket.create_connection(("127.0.0.1", self.port), timeout=1)
                s.close()
                break
            except Exception:
                time.sleep(0.2)
        else:
            raise RuntimeError("phobos did not become ready within 10s")

        # klippy_state can be "connecting" for a moment after the start. Wait
        # until it is "disconnected".
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            try:
                import urllib.request
                resp = urllib.request.urlopen(
                    f"http://127.0.0.1:{self.port}/server/info", timeout=2
                )
                import json as _json
                body = _json.loads(resp.read())
                state = body.get("result", body).get("klippy_state", "")
                if state == "disconnected":
                    break
            except Exception:
                pass
            time.sleep(0.3)

    def stop(self) -> None:
        """Stop phobos."""
        if self.proc is None:
            return
        self.proc.send_signal(signal.SIGTERM)
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()


# ===========================================================================
# Replay
# ===========================================================================
class ReplayEngine:
    """Sends the recorded requests to phobos and collects the differences."""

    def __init__(self, port: int, golden_stream: list[dict], verbose: bool = False):
        self.port = port
        self.golden_stream = golden_stream
        self.verbose = verbose
        self.failures: list[str] = []

    async def replay(self) -> bool:
        """Replay all events. Return True if none of them differs."""
        ws_conn = None
        ws_notifications: list[dict] = []

        async def ws_recv_response(ws, req_id):
            """Read from the WebSocket until the reply to `req_id` arrives.

            Notifications have a "method" and no "id". They are kept for later.
            """
            nonlocal ws_notifications
            while True:
                raw = await asyncio.wait_for(ws.recv(), timeout=5)
                assert isinstance(raw, str)
                msg = json.loads(raw)
                if msg.get("id") == req_id:
                    return msg
                if "method" in msg and "id" not in msg:
                    ws_notifications.append(msg)

        async def ws_drain_notifications(ws, timeout: float = 0.5):
            """Read the notifications that still arrive after the last request."""
            nonlocal ws_notifications
            deadline = asyncio.get_event_loop().time() + timeout
            while asyncio.get_event_loop().time() < deadline:
                try:
                    raw = await asyncio.wait_for(
                        ws.recv(), timeout=deadline - asyncio.get_event_loop().time()
                    )
                    assert isinstance(raw, str)
                    msg = json.loads(raw)
                    if "method" in msg and "id" not in msg:
                        ws_notifications.append(msg)
                except Exception:
                    break

        idx = 0
        for event in self.golden_stream:
            idx += 1
            kind = event["kind"]
            req = event.get("request", {})
            golden_resp = event.get("response", {})
            method = _extract_method(req)

            if kind == "http_get":
                path = req["path"]
                httpx, _ws = _require_deps()
                try:
                    async with httpx.AsyncClient() as cli:
                        resp = await cli.get(
                            f"http://127.0.0.1:{self.port}{path}",
                            timeout=5,
                        )
                        phobos_resp = resp.json()
                except Exception as e:
                    self.failures.append(f"[{idx}] http_get {path}: {e}")
                    continue

                if not responses_match(golden_resp, phobos_resp, method):
                    self.failures.append(
                        f"[{idx}] http_get {path}: the answers differ\n"
                        f"  method: {method}\n"
                        f"  golden: {json.dumps(golden_resp)[:200]}\n"
                        f"  phobos: {json.dumps(phobos_resp)[:200]}"
                    )
                elif self.verbose:
                    print(f"  ✓ [{idx}] http_get {path}")

            elif kind == "http_jsonrpc":
                httpx, _ws = _require_deps()
                try:
                    async with httpx.AsyncClient() as cli:
                        resp = await cli.post(
                            f"http://127.0.0.1:{self.port}/server/jsonrpc",
                            json=req,
                            timeout=5,
                        )
                        phobos_resp = resp.json()
                except Exception as e:
                    self.failures.append(f"[{idx}] http_jsonrpc {method}: {e}")
                    continue

                if not responses_match(golden_resp, phobos_resp, method):
                    self.failures.append(
                        f"[{idx}] http_jsonrpc {method}: the answers differ\n"
                        f"  golden: {json.dumps(golden_resp)[:200]}\n"
                        f"  phobos: {json.dumps(phobos_resp)[:200]}"
                    )
                elif self.verbose:
                    print(f"  ✓ [{idx}] http_jsonrpc {method}")

            elif kind == "ws_jsonrpc":
                if ws_conn is None:
                    _http, ws_connect = _require_deps()
                    ws_conn = await ws_connect(f"ws://127.0.0.1:{self.port}/websocket")
                    # phobos sends its process statistics once a second. The
                    # first one may come before this connection is open, so wait
                    # for the next.
                    await asyncio.sleep(1.1)

                try:
                    await ws_conn.send(json.dumps(req))
                    phobos_resp = await ws_recv_response(ws_conn, req["id"])
                except Exception as e:
                    self.failures.append(f"[{idx}] ws_jsonrpc {method}: {e}")
                    continue

                if not responses_match(golden_resp, phobos_resp, method):
                    self.failures.append(
                        f"[{idx}] ws_jsonrpc {method}: the answers differ\n"
                        f"  golden: {json.dumps(golden_resp)[:200]}\n"
                        f"  phobos: {json.dumps(phobos_resp)[:200]}"
                    )
                elif self.verbose:
                    print(f"  ✓ [{idx}] ws_jsonrpc {method}")

            elif kind == "ws_notification":
                # Notifications are compared at the end.
                pass

        # Compare the notifications.
        if ws_conn is not None:
            await ws_drain_notifications(ws_conn, timeout=0.5)
            await ws_conn.close()

        golden_notifs = [e["response"] for e in self.golden_stream
                         if e["kind"] == "ws_notification"]
        if golden_notifs or ws_notifications:
            if self.verbose:
                print(f"  Comparing notifications: "
                      f"golden={len(golden_notifs)} phobos={len(ws_notifications)}")
            # Compare only the names, because the content always changes and the
            # number depends on the timing. Every recorded name must also come
            # from phobos. phobos may send others that did not occur during the
            # recording, such as notify_klippy_disconnected.
            golden_names = sorted({n.get("method", "") for n in golden_notifs})
            phobos_names = sorted({n.get("method", "") for n in ws_notifications})
            missing = [n for n in golden_names if n not in phobos_names]
            if missing:
                self.failures.append(
                    f"Missing golden notifications (not in phobos):\n"
                    f"  missing: {missing}\n"
                    f"  golden:  {golden_names}\n"
                    f"  phobos:  {phobos_names}"
                )
            elif self.verbose:
                extra = [n for n in phobos_names if n not in golden_names]
                print(f"  ✓ notifications ok ({len(golden_names)} golden events"
                      f"{f', +{len(extra)} extra: {extra}' if extra else ''})")

        return len(self.failures) == 0


# ===========================================================================
# Main
# ===========================================================================
async def main() -> None:
    parser = argparse.ArgumentParser(
        description="Send the recorded requests to phobos and compare its answers "
                    "with those of Moonraker.")
    parser.add_argument("--phobos", required=True, help="phobos binary")
    parser.add_argument("--golden", required=True,
                        help="recorded answers, conformance/golden/capture.json")
    parser.add_argument("--port", type=int, default=7021,
                        help="port for phobos (default: %(default)s)")
    parser.add_argument("--verbose", "-v", action="store_true",
                        help="also print the events that match")
    args = parser.parse_args()

    phobos_bin = pathlib.Path(args.phobos)
    if not phobos_bin.is_file():
        print(f"phobos binary not found: {phobos_bin}", file=sys.stderr)
        sys.exit(1)

    golden_path = pathlib.Path(args.golden)
    if not golden_path.is_file():
        print(f"golden file not found: {golden_path}", file=sys.stderr)
        sys.exit(1)

    golden_data = json.loads(golden_path.read_text())
    golden_stream = golden_data.get("stream", [])
    print(f"Loaded {len(golden_stream)} recorded events.")

    with tempfile.TemporaryDirectory(prefix="phobos-replay-") as tmpdir:
        workdir = pathlib.Path(tmpdir)
        runner = PhobosRunner(phobos_bin, args.port, workdir)

        print(f"Starting phobos on port {args.port}...")
        try:
            runner.start()
            print("phobos is ready. Sending the requests...")
            engine = ReplayEngine(args.port, golden_stream, verbose=args.verbose)
            await engine.replay()
        finally:
            print("Stopping phobos...")
            runner.stop()

        if engine.failures:
            print(f"\nFAILURES ({len(engine.failures)}):")
            for f in engine.failures:
                print(f)
            sys.exit(1)
        else:
            print(f"\n✓ All {len(golden_stream)} events match.")
            sys.exit(0)


if __name__ == "__main__":
    asyncio.run(main())
