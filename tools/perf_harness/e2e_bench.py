"""Reproducible end-to-end phobos benchmark suite (stdlib-only Python).

Measures startup, HTTP/WS workloads, JWT auth, 280-object WS subscriptions,
SQLite history/database64k, G-code directory metadata scans, temperature/gcode
stores, and concurrency saturation against a local Klippy stub. Supports
alternating A/B trials across two or more binaries and records CPU, latency
percentiles, RSS/VmHWM, page faults, context switches, and /proc/<pid>/io stats.
"""

from __future__ import annotations

import argparse
import base64
import contextlib
import hashlib
import http.client
import json
import math
import os
import platform
import shutil
import signal
import socket
import sqlite3
import statistics
import struct
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import TYPE_CHECKING, Any

if TYPE_CHECKING:
    from collections.abc import Callable

HOST = "127.0.0.1"
KIB = 1024
CLK_TCK = os.sysconf(os.sysconf_names["SC_CLK_TCK"])

BASE_OBJECTS = [
    "webhooks",
    "configfile",
    "mcu",
    "gcode_move",
    "toolhead",
    "extruder",
    "heater_bed",
    "fan",
    "print_stats",
    "virtual_sdcard",
    "gcode",
    "gcode_macro M117",
    "idle_timeout",
    "display_status",
    "pause_resume",
    "system_stats",
]


def percentile(values: list[float], share: float) -> float:
    """Return the smallest value that at least `share` of values do not exceed."""
    if not values:
        return 0.0
    ordered = sorted(values)
    idx = max(0, min(len(ordered) - 1, math.ceil(share * len(ordered)) - 1))
    return ordered[idx]


def latency_stats(samples_ms: list[float]) -> dict[str, float]:
    """Summarize latency samples in milliseconds."""
    if not samples_ms:
        return {}
    return {
        "min": round(min(samples_ms), 4),
        "p50": round(percentile(samples_ms, 0.50), 4),
        "p90": round(percentile(samples_ms, 0.90), 4),
        "p95": round(percentile(samples_ms, 0.95), 4),
        "p99": round(percentile(samples_ms, 0.99), 4),
        "p999": round(percentile(samples_ms, 0.999), 4),
        "max": round(max(samples_ms), 4),
        "mean": round(statistics.fmean(samples_ms), 4),
        "stdev": round(statistics.pstdev(samples_ms), 4),
    }


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind((HOST, 0))
        return int(s.getsockname()[1])


def read_proc_stat(pid: int) -> dict[str, int]:
    """Read utime, stime, minflt, majflt from /proc/<pid>/stat."""
    text = Path(f"/proc/{pid}/stat").read_text(encoding="utf-8")
    after_comm = text.rsplit(") ", 1)[1].split()
    return {
        "minflt": int(after_comm[7]),
        "majflt": int(after_comm[9]),
        "utime_ticks": int(after_comm[11]),
        "stime_ticks": int(after_comm[12]),
    }


def read_proc_status(pid: int) -> dict[str, int]:
    """Read memory (KiB) and context switch counters from /proc/<pid>/status."""
    want = {
        "VmRSS",
        "VmHWM",
        "RssAnon",
        "RssFile",
        "VmSwap",
        "Threads",
        "voluntary_ctxt_switches",
        "nonvoluntary_ctxt_switches",
    }
    out: dict[str, int] = {}
    for line in Path(f"/proc/{pid}/status").read_text(encoding="utf-8").splitlines():
        key, sep, rest = line.partition(":")
        if sep and key in want:
            parts = rest.split()
            if parts:
                out[key] = int(parts[0])
    return out


def read_proc_io(pid: int) -> dict[str, int]:
    """Read rchar/wchar/syscr/syscw from /proc/<pid>/io if permitted."""
    out: dict[str, int] = {}
    try:
        text = Path(f"/proc/{pid}/io").read_text(encoding="utf-8")
    except OSError:
        return out
    for line in text.splitlines():
        key, sep, rest = line.partition(":")
        if sep and key in {"rchar", "wchar", "syscr", "syscw", "read_bytes"}:
            out[key] = int(rest.strip())
    return out


def binary_info(bin_path: Path) -> dict[str, Any]:
    """Collect binary size and ELF section sizes."""
    info: dict[str, Any] = {
        "path": str(bin_path),
        "size_bytes": bin_path.stat().st_size,
        "sha256": hashlib.sha256(bin_path.read_bytes()).hexdigest()[:16],
    }
    size_bin = shutil.which("size")
    if size_bin:
        res = subprocess.run(  # noqa: S603
            [size_bin, str(bin_path)],
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode == 0:
            lines = [ln.strip() for ln in res.stdout.splitlines() if ln.strip()]
            if len(lines) >= 2:
                cols = lines[1].split()
                if len(cols) >= 4:
                    info["text_bytes"] = int(cols[0])
                    info["data_bytes"] = int(cols[1])
                    info["bss_bytes"] = int(cols[2])
    return info


def seed_database(db_path: Path, gcode_dir: Path, job_count: int = 200) -> None:
    """Create a realistic SQLite DB with migrated job_history and 64K items."""
    conn = sqlite3.connect(db_path)
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute(
        "CREATE TABLE IF NOT EXISTS namespace_store "
        "(namespace TEXT NOT NULL, key TEXT NOT NULL, value BLOB NOT NULL, "
        "PRIMARY KEY (namespace, key))"
    )
    conn.execute(
        "CREATE TABLE IF NOT EXISTS job_history ("
        "job_id INTEGER PRIMARY KEY, "
        "filename TEXT, status TEXT, user TEXT, "
        "start_time REAL, end_time REAL, "
        "print_duration REAL, total_duration REAL, "
        "filament_used REAL, metadata TEXT, auxiliary_data TEXT)"
    )
    conn.execute(
        "CREATE TABLE IF NOT EXISTS job_totals ("
        "id INTEGER PRIMARY KEY CHECK (id = 1), "
        "total_jobs INTEGER, total_time REAL, total_print_time REAL, "
        "total_filament_used REAL, longest_job REAL, longest_print REAL, "
        "auxiliary_totals TEXT)"
    )

    blob_str = b"s" + (b"x" * (64 * KIB))
    cfg_obj = {
        "general": {
            "instanceName": "AD5M-Bench",
            "calcEstimateTime": ["file", "filament"],
        },
        "presets": [
            {
                "id": i,
                "name": f"PLA_Preset_{i:03d}",
                "values": {
                    "extruder": {"active": True, "value": 210 + (i % 20)},
                    "heater_bed": {"active": True, "value": 60 + (i % 15)},
                },
                "gcode": f"M117 Preset {i}\nG28\nBED_MESH_PROFILE LOAD=default\n",
            }
            for i in range(280)
        ],
    }
    cfg_bytes = json.dumps(cfg_obj, separators=(",", ":")).encode("utf-8")
    conn.execute(
        "INSERT OR REPLACE INTO namespace_store VALUES (?, ?, ?)",
        ("bench", "blob", blob_str),
    )
    conn.execute(
        "INSERT OR REPLACE INTO namespace_store VALUES (?, ?, ?)",
        ("bench", "cfg", cfg_bytes),
    )

    # Seed realistic gcode files on disk and matching job_history rows.
    gcode_dir.mkdir(parents=True, exist_ok=True)
    gcode_files: list[tuple[str, float]] = []
    thumb_b64 = base64.b64encode(b"\x89PNG\r\n\x1a\n" + b"A" * 3000).decode("ascii")
    thumb_lines = "\n".join(
        f"; {thumb_b64[i:i + 76]}" for i in range(0, len(thumb_b64), 76)
    )
    for i in range(50):
        fname = f"bench_part_{i:03d}.gcode"
        fpath = gcode_dir / fname
        body = (
            "; generated by OrcaSlicer 2.2.0 on 2026-10-01 at 12:00:00 UTC\n"
            "; thumbnail begin 96x96 4012\n"
            f"{thumb_lines}\n"
            "; thumbnail end\n"
            "; total layer number: 120\n"
            "; filament_diameter = 1.75\n"
            "; nozzle_diameter = 0.4\n"
            "; layer_height = 0.2\n"
            "; first_layer_height = 0.2\n"
            "; first_layer_temperature = 215\n"
            "; first_layer_bed_temperature = 60\n"
            "G28\nG1 Z0.2 F1200\n"
            + ("G1 X100.0 Y100.0 E0.5 F3000\n" * 600)
            + "; filament used [mm] = 4321.5\n"
            "; filament used [cm3] = 10.39\n"
            "; filament used [g] = 12.88\n"
            "; estimated printing time (normal mode) = 42m 15s\n"
            "; max_z_height: 24.00\n"
        )
        fpath.write_text(body, encoding="utf-8")
        st = fpath.stat()
        gcode_files.append((fname, st.st_mtime))

    for job_id in range(1, job_count + 1):
        fname, mtime = gcode_files[job_id % len(gcode_files)]
        start_t = 1700000000.0 + job_id * 300.0
        end_t = start_t + 1800.0
        meta = json.dumps(
            {
                "size": 24576,
                "modified": mtime,
                "slicer": "OrcaSlicer",
                "slicer_version": "2.2.0",
                "layer_height": 0.2,
                "first_layer_height": 0.2,
                "object_height": 24.0,
                "filament_total": 4321.5,
                "filament_weight_total": 12.88,
                "estimated_time": 2535,
                "first_layer_extr_temp": 215.0,
                "first_layer_bed_temp": 60.0,
                "thumbnails": [
                    {
                        "width": 96,
                        "height": 96,
                        "size": 3008,
                        "relative_path": f".thumbs/{fname[:-6]}-96x96.png",
                    }
                ],
            },
            separators=(",", ":"),
        )
        aux = json.dumps(
            [
                {
                    "provider": "sensors",
                    "name": "chamber_temp",
                    "value": 36.4,
                    "description": "Chamber Temperature",
                    "units": "C",
                }
            ],
            separators=(",", ":"),
        )
        conn.execute(
            "INSERT OR REPLACE INTO job_history VALUES "
            "(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (
                job_id,
                fname,
                "completed",
                "_TRUSTED_USER_",
                start_t,
                end_t,
                1750.0,
                1800.0,
                4321.5,
                meta,
                aux,
            ),
        )

    conn.execute(
        "INSERT OR REPLACE INTO job_totals VALUES (1, ?, ?, ?, ?, ?, ?, '[]')",
        (
            job_count,
            job_count * 1800.0,
            job_count * 1750.0,
            job_count * 4321.5,
            1800.0,
            1750.0,
        ),
    )
    conn.commit()
    conn.close()


class WsClient:
    """Minimal RFC 6455 client over stdlib socket."""

    def __init__(self, host: str, port: int, timeout: float = 15.0) -> None:
        self.sock = socket.create_connection((host, port), timeout=timeout)
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.buf = bytearray()
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        req = (
            f"GET /websocket HTTP/1.1\r\n"
            f"Host: {host}:{port}\r\n"
            f"Upgrade: websocket\r\n"
            f"Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            f"Sec-WebSocket-Version: 13\r\n\r\n"
        )
        self.sock.sendall(req.encode("ascii"))
        while b"\r\n\r\n" not in self.buf:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise ConnectionError("EOF during WS upgrade")
            self.buf.extend(chunk)
        head, rest = self.buf.split(b"\r\n\r\n", 1)
        if b" 101 " not in head.split(b"\r\n", 1)[0]:
            raise ConnectionError(f"WS upgrade rejected: {head[:80]!r}")
        self.buf = bytearray(rest)

    def send_text(self, text: str) -> None:
        payload = text.encode("utf-8")
        mask = os.urandom(4)
        header = bytearray([0x81])
        length = len(payload)
        if length < 126:
            header.append(0x80 | length)
        elif length < 65536:
            header.append(0x80 | 126)
            header.extend(struct.pack("!H", length))
        else:
            header.append(0x80 | 127)
            header.extend(struct.pack("!Q", length))
        header.extend(mask)
        masked = bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
        self.sock.sendall(bytes(header) + masked)

    def _read_exact(self, n: int) -> bytes:
        while len(self.buf) < n:
            chunk = self.sock.recv(max(65536, n - len(self.buf)))
            if not chunk:
                raise ConnectionError("WS EOF")
            self.buf.extend(chunk)
        out = bytes(self.buf[:n])
        del self.buf[:n]
        return out

    def recv_json_for_id(self, req_id: int) -> dict[str, Any]:
        while True:
            b0, b1 = self._read_exact(2)
            opcode = b0 & 0x0F
            length = b1 & 0x7F
            if length == 126:
                length = struct.unpack("!H", self._read_exact(2))[0]
            elif length == 127:
                length = struct.unpack("!Q", self._read_exact(8))[0]
            if b1 & 0x80:
                mask = self._read_exact(4)
                raw = self._read_exact(length)
                data = bytes(b ^ mask[i & 3] for i, b in enumerate(raw))
            else:
                data = self._read_exact(length)
            if opcode == 9:  # ping -> pong
                mask = os.urandom(4)
                masked = bytes(b ^ mask[i & 3] for i, b in enumerate(data))
                self.sock.sendall(bytes([0x8A, 0x80 | len(data)]) + mask + masked)
                continue
            if opcode == 8:
                raise ConnectionError("WS closed")
            if opcode == 1:
                msg = json.loads(data)
                if msg.get("id") == req_id:
                    return msg

    def close(self) -> None:
        with contextlib.suppress(OSError):
            self.sock.close()


def start_klippy_stub(
    repo_root: Path, sock_path: Path, macros: int
) -> subprocess.Popen[bytes]:
    proc = subprocess.Popen(  # noqa: S603
        [
            sys.executable,
            str(repo_root / "tools/perf_harness/klippy_stub.py"),
            str(sock_path),
            str(macros),
        ],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
    )
    deadline = time.monotonic() + 10.0
    while time.monotonic() < deadline:
        if sock_path.exists():
            return proc
        if proc.poll() is not None:
            err = proc.stderr.read().decode("utf-8", "replace") if proc.stderr else ""
            raise RuntimeError(f"klippy_stub exited early: {err}")
        time.sleep(0.02)
    raise TimeoutError("klippy_stub did not create socket")


def wait_server_ready(port: int, timeout: float = 10.0) -> float:
    t0 = time.perf_counter()
    deadline = t0 + timeout
    while time.perf_counter() < deadline:
        try:
            conn = http.client.HTTPConnection(HOST, port, timeout=1.0)
            conn.request("GET", "/server/info")
            resp = conn.getresponse()
            body = resp.read()
            conn.close()
            if resp.status == 200:
                data = json.loads(body)
                if data.get("result", {}).get("klippy_state") == "ready":
                    return (time.perf_counter() - t0) * 1000.0
        except OSError:
            pass
        time.sleep(0.01)
    raise TimeoutError("phobos did not become ready")


def write_config(data_dir: Path, port: int, klippy_sock: Path) -> Path:
    cfg_dir = data_dir / "config"
    cfg_dir.mkdir(parents=True, exist_ok=True)
    cfg = cfg_dir / "moonraker.conf"
    cfg.write_text(
        f"[server]\n"
        f"host: {HOST}\n"
        f"port: {port}\n"
        f"klippy_uds_address: {klippy_sock}\n"
        f"[machine]\n"
        f"provider: none\n"
        f"validate_service: false\n"
        f"[file_manager]\n"
        f"file_system_observer: none\n"
        f"[authorization]\n"
        f"trusted_clients:\n"
        f"    127.0.0.1\n"
        f"    10.0.0.0/8\n"
        f"    192.168.0.0/16\n"
        f"[announcements]\n"
        f"dev_mode: true\n"
        f"[history]\n",
        encoding="utf-8",
    )
    return cfg


def run_http_workload(
    port: int,
    paths: list[str],
    duration_s: float,
    concurrency: int,
    headers: dict[str, str] | None = None,
    warmup_s: float = 0.5,
) -> tuple[list[float], int]:
    """Run closed-loop keep-alive HTTP requests across `concurrency` threads."""
    hdrs = headers or {}
    latencies: list[float] = []
    errors = 0
    lock = threading.Lock()
    stop_at = time.perf_counter() + warmup_s + duration_s
    record_from = time.perf_counter() + warmup_s

    def worker(wid: int) -> None:
        nonlocal errors
        local_lat: list[float] = []
        local_err = 0
        conn = http.client.HTTPConnection(HOST, port, timeout=10.0)
        idx = wid
        while True:
            now = time.perf_counter()
            if now >= stop_at:
                break
            path = paths[idx % len(paths)]
            idx += 1
            t0 = time.perf_counter()
            try:
                conn.request("GET", path, headers=hdrs)
                resp = conn.getresponse()
                body = resp.read()
                dt_ms = (time.perf_counter() - t0) * 1000.0
                if resp.status != 200 or not body:
                    local_err += 1
                elif t0 >= record_from:
                    local_lat.append(dt_ms)
            except OSError:
                local_err += 1
                with contextlib.suppress(OSError):
                    conn.close()
                conn = http.client.HTTPConnection(HOST, port, timeout=10.0)
        conn.close()
        with lock:
            latencies.extend(local_lat)
            errors += local_err

    with ThreadPoolExecutor(max_workers=concurrency) as pool:
        futs = [pool.submit(worker, i) for i in range(concurrency)]
        for f in futs:
            f.result()
    return latencies, errors


def run_ws_query_workload(
    port: int,
    method: str,
    params: dict[str, Any],
    count: int,
) -> tuple[list[float], int]:
    """Run sequential WebSocket JSON-RPC requests over a persistent connection."""
    ws = WsClient(HOST, port)
    latencies: list[float] = []
    errors = 0
    try:
        # Warmup 3 requests
        for wid in range(1, 4):
            ws.send_text(
                json.dumps(
                    {"jsonrpc": "2.0", "method": method, "params": params, "id": wid}
                )
            )
            ws.recv_json_for_id(wid)
        for req_id in range(10, 10 + count):
            payload = json.dumps(
                {"jsonrpc": "2.0", "method": method, "params": params, "id": req_id}
            )
            t0 = time.perf_counter()
            ws.send_text(payload)
            reply = ws.recv_json_for_id(req_id)
            dt_ms = (time.perf_counter() - t0) * 1000.0
            if "result" not in reply:
                errors += 1
            else:
                latencies.append(dt_ms)
    finally:
        ws.close()
    return latencies, errors


def run_ws_subscribe_280(port: int, count: int = 21) -> dict[str, Any]:
    """Measure new WS connections subscribing to 280 objects (incl. configfile)."""
    objs: dict[str, None] = dict.fromkeys(BASE_OBJECTS)
    for i in range(280 - len(objs)):
        objs[f"gcode_macro BENCH_{i}"] = None
    sub_msg = json.dumps(
        {
            "jsonrpc": "2.0",
            "method": "printer.objects.subscribe",
            "params": {"objects": objs},
            "id": 1,
        },
        separators=(",", ":"),
    )
    total_ms: list[float] = []
    after_snapshot_ms: list[float] = []
    errors = 0
    for _ in range(count):
        ws = WsClient(HOST, port)
        try:
            t0 = time.perf_counter()
            ws.send_text(sub_msg)
            reply = ws.recv_json_for_id(1)
            t1 = time.perf_counter()
            mono_after = time.monotonic()
            res = reply.get("result")
            if not isinstance(res, dict) or "eventtime" not in res:
                errors += 1
            else:
                total_ms.append((t1 - t0) * 1000.0)
                after_snapshot_ms.append(
                    (mono_after - float(res["eventtime"])) * 1000.0
                )
        finally:
            ws.close()
    return {
        "total_ms": total_ms,
        "after_snapshot_ms": after_snapshot_ms,
        "errors": errors,
    }


def obtain_jwt(port: int) -> str:
    """Create a benchmark user and return a valid Ed25519 access JWT."""
    conn = http.client.HTTPConnection(HOST, port, timeout=10.0)
    body = json.dumps({"username": "benchuser", "password": "benchpassword123"})
    conn.request(
        "POST", "/access/user", body=body, headers={"Content-Type": "application/json"}
    )
    resp = conn.getresponse()
    raw = resp.read()
    conn.close()
    if resp.status not in (200, 201):
        # User already exists -> login
        conn = http.client.HTTPConnection(HOST, port, timeout=10.0)
        conn.request(
            "POST",
            "/access/login",
            body=body,
            headers={"Content-Type": "application/json"},
        )
        resp = conn.getresponse()
        raw = resp.read()
        conn.close()
    data = json.loads(raw)
    return str(data["result"]["token"])


def measure_window[T](pid: int, fn: Callable[[], T]) -> dict[str, Any]:
    """Run `fn()` while sampling RSS, CPU ticks, faults, ctx switches, and I/O."""
    rss_samples: list[int] = []
    anon_max = 0
    file_max = 0
    stop = threading.Event()

    def sampler() -> None:
        nonlocal anon_max, file_max
        while not stop.is_set():
            try:
                st = read_proc_status(pid)
                if "VmRSS" in st:
                    rss_samples.append(st["VmRSS"])
                anon_max = max(anon_max, st.get("RssAnon", 0))
                file_max = max(file_max, st.get("RssFile", 0))
            except OSError:
                return
            stop.wait(0.05)

    s0 = read_proc_stat(pid)
    st0 = read_proc_status(pid)
    io0 = read_proc_io(pid)
    t_thread = threading.Thread(target=sampler, daemon=True)
    t_thread.start()
    t0 = time.perf_counter()
    result = fn()
    elapsed_s = time.perf_counter() - t0
    stop.set()
    t_thread.join(timeout=1.0)
    s1 = read_proc_stat(pid)
    st1 = read_proc_status(pid)
    io1 = read_proc_io(pid)

    user_s = (s1["utime_ticks"] - s0["utime_ticks"]) / CLK_TCK
    sys_s = (s1["stime_ticks"] - s0["stime_ticks"]) / CLK_TCK
    total_cpu_s = user_s + sys_s
    return {
        "result": result,
        "elapsed_s": round(elapsed_s, 4),
        "cpu": {
            "user_s": round(user_s, 4),
            "sys_s": round(sys_s, 4),
            "total_s": round(total_cpu_s, 4),
            "cpu_pct_one_core": (
                round((total_cpu_s / elapsed_s) * 100.0, 2) if elapsed_s > 0 else 0.0
            ),
        },
        "memory": {
            "rss_kib_median": (
                int(statistics.median(rss_samples))
                if rss_samples
                else st1.get("VmRSS", 0)
            ),
            "rss_kib_max": max(rss_samples) if rss_samples else st1.get("VmRSS", 0),
            "vm_hwm_kib": st1.get("VmHWM", 0),
            "rss_anon_kib_max": max(anon_max, st1.get("RssAnon", 0)),
            "rss_file_kib_max": max(file_max, st1.get("RssFile", 0)),
        },
        "system": {
            "minflt": s1["minflt"] - s0["minflt"],
            "majflt": s1["majflt"] - s0["majflt"],
            "voluntary_ctxt_switches": st1.get("voluntary_ctxt_switches", 0)
            - st0.get("voluntary_ctxt_switches", 0),
            "nonvoluntary_ctxt_switches": st1.get("nonvoluntary_ctxt_switches", 0)
            - st0.get("nonvoluntary_ctxt_switches", 0),
            "rchar": io1.get("rchar", 0) - io0.get("rchar", 0),
            "wchar": io1.get("wchar", 0) - io0.get("wchar", 0),
            "syscr": io1.get("syscr", 0) - io0.get("syscr", 0),
            "syscw": io1.get("syscw", 0) - io0.get("syscw", 0),
        },
    }


def run_trial(
    bin_path: Path,
    klippy_sock: Path,
    seed_dir: Path,
    duration_s: float,
    *,
    quick: bool,
) -> dict[str, Any]:
    """Run one full trial of startup + all workloads on a fresh phobos instance."""
    with tempfile.TemporaryDirectory(prefix="phobos-bench-") as tmp:
        data_dir = Path(tmp) / "data"
        shutil.copytree(seed_dir, data_dir)
        port = free_port()
        cfg = write_config(data_dir, port, klippy_sock)

        # 1. Measure --version CLI startup
        t_v0 = time.perf_counter()
        subprocess.run(  # noqa: S603
            [str(bin_path), "--version"], check=True, stdout=subprocess.DEVNULL
        )
        cli_ms = (time.perf_counter() - t_v0) * 1000.0

        # 2. Pin server to CPU 0-1 (load gen gets 2-3) if taskset is available
        cmd = [str(bin_path), "-d", str(data_dir), "-c", str(cfg)]
        if shutil.which("taskset") and (os.cpu_count() or 1) >= 4:
            cmd = ["taskset", "-c", "0,1", *cmd]

        t_boot0 = time.perf_counter()
        proc = subprocess.Popen(  # noqa: S603
            cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE
        )
        try:
            wait_server_ready(port)
            boot_ms = (time.perf_counter() - t_boot0) * 1000.0
            time.sleep(0.3)
            idle_mem = read_proc_status(proc.pid)

            workloads: dict[str, Any] = {}

            def record_http(
                name: str,
                paths: list[str],
                dur: float,
                conc: int,
                hdrs: dict[str, str] | None = None,
            ) -> None:
                m = measure_window(
                    proc.pid,
                    lambda: run_http_workload(port, paths, dur, conc, hdrs),
                )
                lats, errs = m["result"]
                n = len(lats)
                cpu_ms_req = (m["cpu"]["total_s"] * 1000.0 / n) if n else 0.0
                workloads[name] = {
                    "requests": n,
                    "errors": errs,
                    "concurrency": conc,
                    "elapsed_s": m["elapsed_s"],
                    "throughput_rps": round(n / dur, 2) if dur > 0 else 0.0,
                    "cpu_ms_per_req": round(cpu_ms_req, 5),
                    "latency_ms": latency_stats(lats),
                    "cpu": m["cpu"],
                    "memory": m["memory"],
                    "system": m["system"],
                }

            # Cold gcode extended dir scan (before cache warm)
            m_cold = measure_window(
                proc.pid,
                lambda: run_http_workload(
                    port,
                    ["/server/files/directory?path=gcodes&extended=true"],
                    duration_s=0.001,
                    concurrency=1,
                    warmup_s=0.0,
                ),
            )
            cold_lats, cold_errs = m_cold["result"]
            workloads["gcode-dir-cold"] = {
                "requests": len(cold_lats),
                "errors": cold_errs,
                "elapsed_s": m_cold["elapsed_s"],
                "cpu_ms_per_req": round(
                    m_cold["cpu"]["total_s"] * 1000.0 / max(1, len(cold_lats)), 4
                ),
                "latency_ms": latency_stats(cold_lats),
                "cpu": m_cold["cpu"],
                "memory": m_cold["memory"],
                "system": m_cold["system"],
            }

            # Warm HTTP workloads
            record_http("info", ["/server/info"], duration_s, 4)
            record_http(
                "independent",
                [
                    "/server/info",
                    "/server/config",
                    "/machine/system_info",
                    "/server/database/list",
                    "/server/history/list?limit=20",
                    "/access/info",
                ],
                duration_s,
                4,
            )
            record_http("history-20", ["/server/history/list?limit=20"], duration_s, 4)
            record_http(
                "history-filtered",
                ["/server/history/list?limit=20&since=1700010000&before=1700050000"],
                duration_s,
                4,
            )
            record_http(
                "database64k-str",
                ["/server/database/item?namespace=bench&key=blob"],
                duration_s,
                4,
            )
            record_http(
                "database64k-json",
                ["/server/database/item?namespace=bench&key=cfg"],
                duration_s,
                4,
            )
            record_http(
                "klippy-config-http",
                ["/printer/objects/query?configfile"],
                duration_s,
                4,
            )
            record_http(
                "gcode-dir-warm",
                ["/server/files/directory?path=gcodes&extended=true"],
                duration_s,
                4,
            )
            record_http(
                "temp-gcode-store",
                ["/server/temperature_store", "/server/gcode_store"],
                duration_s,
                4,
            )

            # JWT authenticated workload
            token = obtain_jwt(port)
            record_http(
                "auth-jwt",
                ["/server/info"],
                duration_s,
                4,
                {"Authorization": f"Bearer {token}"},
            )

            # WS JSON-RPC klippy-config
            ws_count = 30 if quick else 80
            m_ws = measure_window(
                proc.pid,
                lambda: run_ws_query_workload(
                    port,
                    "printer.objects.query",
                    {"objects": {"configfile": None}},
                    ws_count,
                ),
            )
            ws_lats, ws_errs = m_ws["result"]
            workloads["klippy-config-ws"] = {
                "requests": len(ws_lats),
                "errors": ws_errs,
                "elapsed_s": m_ws["elapsed_s"],
                "throughput_rps": round(len(ws_lats) / max(1e-6, m_ws["elapsed_s"]), 2),
                "cpu_ms_per_req": round(
                    m_ws["cpu"]["total_s"] * 1000.0 / max(1, len(ws_lats)), 4
                ),
                "latency_ms": latency_stats(ws_lats),
                "cpu": m_ws["cpu"],
                "memory": m_ws["memory"],
                "system": m_ws["system"],
            }

            # WS 280-object subscribe (exact docs/PERFORMANCE.md scenario)
            sub_count = 15 if quick else 21
            m_sub = measure_window(
                proc.pid, lambda: run_ws_subscribe_280(port, sub_count)
            )
            sub_res = m_sub["result"]
            n_sub = len(sub_res["total_ms"])
            workloads["ws-subscribe-280"] = {
                "requests": n_sub,
                "errors": sub_res["errors"],
                "elapsed_s": m_sub["elapsed_s"],
                "throughput_rps": round(n_sub / max(1e-6, m_sub["elapsed_s"]), 2),
                "cpu_ms_per_req": round(
                    m_sub["cpu"]["total_s"] * 1000.0 / max(1, n_sub), 4
                ),
                "latency_ms": latency_stats(sub_res["total_ms"]),
                "after_snapshot_ms": latency_stats(sub_res["after_snapshot_ms"]),
                "cpu": m_sub["cpu"],
                "memory": m_sub["memory"],
                "system": m_sub["system"],
            }

            # Concurrency saturation sweep on /server/info
            if not quick:
                for conc in (1, 2, 4, 8, 16):
                    record_http(
                        f"info-c{conc}",
                        ["/server/info"],
                        max(1.5, duration_s * 0.6),
                        conc,
                    )

            return {
                "startup": {
                    "cli_version_ms": round(cli_ms, 3),
                    "boot_to_ready_ms": round(boot_ms, 3),
                    "idle_memory": idle_mem,
                },
                "workloads": workloads,
            }
        finally:
            proc.send_signal(signal.SIGTERM)
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()


def aggregate_trials(trials: list[dict[str, Any]]) -> dict[str, Any]:
    """Compute medians and min-max ranges across repeated trials."""
    startup = {
        "cli_version_ms_median": round(
            statistics.median([t["startup"]["cli_version_ms"] for t in trials]), 3
        ),
        "boot_to_ready_ms_median": round(
            statistics.median([t["startup"]["boot_to_ready_ms"] for t in trials]), 3
        ),
        "idle_rss_kib_median": int(
            statistics.median(
                [t["startup"]["idle_memory"].get("VmRSS", 0) for t in trials]
            )
        ),
        "idle_hwm_kib_median": int(
            statistics.median(
                [t["startup"]["idle_memory"].get("VmHWM", 0) for t in trials]
            )
        ),
    }
    wl_names = list(trials[0]["workloads"].keys())
    workloads: dict[str, Any] = {}
    for name in wl_names:
        items = [t["workloads"][name] for t in trials]
        cpus = [it["cpu_ms_per_req"] for it in items]
        rps = [it.get("throughput_rps", 0.0) for it in items]
        p50s = [it["latency_ms"].get("p50", 0.0) for it in items]
        p95s = [it["latency_ms"].get("p95", 0.0) for it in items]
        p99s = [it["latency_ms"].get("p99", 0.0) for it in items]
        hwms = [it["memory"].get("vm_hwm_kib", 0) for it in items]
        rss_max = [it["memory"].get("rss_kib_max", 0) for it in items]
        entry: dict[str, Any] = {
            "trials": len(items),
            "requests_median": int(statistics.median([it["requests"] for it in items])),
            "errors_total": sum(it["errors"] for it in items),
            "throughput_rps_median": round(statistics.median(rps), 2),
            "cpu_ms_per_req_median": round(statistics.median(cpus), 5),
            "cpu_ms_per_req_min": round(min(cpus), 5),
            "cpu_ms_per_req_max": round(max(cpus), 5),
            "p50_ms_median": round(statistics.median(p50s), 4),
            "p95_ms_median": round(statistics.median(p95s), 4),
            "p99_ms_median": round(statistics.median(p99s), 4),
            "rss_kib_max_median": int(statistics.median(rss_max)),
            "vm_hwm_kib_max": max(hwms),
            "syscalls_median": int(
                statistics.median(
                    [
                        it["system"].get("syscr", 0) + it["system"].get("syscw", 0)
                        for it in items
                    ]
                )
            ),
        }
        if "after_snapshot_ms" in items[0]:
            after_p50 = [it["after_snapshot_ms"].get("p50", 0.0) for it in items]
            after_p99 = [it["after_snapshot_ms"].get("p99", 0.0) for it in items]
            entry["after_snapshot_p50_ms_median"] = round(
                statistics.median(after_p50), 4
            )
            entry["after_snapshot_p99_ms_median"] = round(
                statistics.median(after_p99), 4
            )
        workloads[name] = entry
    return {"startup": startup, "workloads": workloads, "raw_trials": trials}


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="End-to-end phobos performance benchmark")
    ap.add_argument(
        "--bin",
        action="append",
        required=True,
        help="label=/path/to/phobos (repeatable for alternating A/B trials)",
    )
    ap.add_argument("--trials", type=int, default=3, help="repetitions per binary")
    ap.add_argument(
        "--duration", type=float, default=3.0, help="seconds per HTTP workload"
    )
    ap.add_argument(
        "--macros", type=int, default=145, help="Klippy stub macro count (~350 KiB)"
    )
    ap.add_argument(
        "--quick",
        action="store_true",
        help="skip concurrency sweep and shorten WS runs",
    )
    ap.add_argument("--out", type=Path, required=True, help="JSON output path")
    args = ap.parse_args(argv)

    repo_root = Path(__file__).resolve().parents[2]
    bins: list[tuple[str, Path]] = []
    for spec in args.bin:
        label, sep, p = spec.partition("=")
        if not sep:
            ap.error(f"--bin expects label=path, got {spec!r}")
        bins.append((label, Path(p).resolve()))

    with tempfile.TemporaryDirectory(prefix="phobos-seed-") as seed_tmp:
        seed_path = Path(seed_tmp)
        seed_data = seed_path / "data"
        (seed_data / "database").mkdir(parents=True)
        seed_database(seed_data / "database" / "moonraker-sql.db", seed_data / "gcodes")
        klippy_sock = seed_path / "klippy.sock"
        stub = start_klippy_stub(repo_root, klippy_sock, args.macros)
        try:
            per_label: dict[str, list[dict[str, Any]]] = {
                label: [] for label, _ in bins
            }
            for rep in range(args.trials):
                for label, bpath in bins:
                    print(
                        f"[{rep + 1}/{args.trials}] running {label} ({bpath.name})...",
                        flush=True,
                    )
                    per_label[label].append(
                        run_trial(
                            bpath,
                            klippy_sock,
                            seed_data,
                            args.duration,
                            quick=args.quick,
                        )
                    )
        finally:
            stub.terminate()
            stub.wait(timeout=5)

    git_bin = shutil.which("git") or "git"
    git_rev = subprocess.check_output(  # noqa: S603
        [git_bin, "rev-parse", "--short", "HEAD"], text=True, cwd=repo_root
    ).strip()
    report: dict[str, Any] = {
        "meta": {
            "git_rev": git_rev,
            "timestamp_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "host": platform.node(),
            "kernel": platform.release(),
            "arch": platform.machine(),
            "cpus": os.cpu_count(),
            "python": platform.python_version(),
            "trials": args.trials,
            "duration_s": args.duration,
            "macros": args.macros,
            "quick": args.quick,
        },
        "binaries": {label: binary_info(bpath) for label, bpath in bins},
        "results": {label: aggregate_trials(ts) for label, ts in per_label.items()},
    }

    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    # Print compact comparison table
    labels = [label for label, _ in bins]
    print("\n=== SUMMARY (medians) ===")
    for label in labels:
        st = report["results"][label]["startup"]
        bi = report["binaries"][label]
        print(
            f"  {label}: size={bi['size_bytes']:,}B text={bi.get('text_bytes', 0):,}B "
            f"boot={st['boot_to_ready_ms_median']}ms "
            f"idle_rss={st['idle_rss_kib_median']}KiB"
        )
    wl_names = list(report["results"][labels[0]]["workloads"].keys())
    hdr = f"{'workload':<20} " + " | ".join(
        f"{lb + ' cpu/req(ms)':>18} {'p99(ms)':>9} {'rps':>9}" for lb in labels
    )
    print(hdr)
    print("-" * len(hdr))
    for name in wl_names:
        cols = []
        for lb in labels:
            w = report["results"][lb]["workloads"][name]
            cpu_v = w["cpu_ms_per_req_median"]
            p99_v = w["p99_ms_median"]
            rps_v = w["throughput_rps_median"]
            cols.append(f"{cpu_v:>18.4f} {p99_v:>9.2f} {rps_v:>9.1f}")
        extra = ""
        if len(labels) == 2:
            c0 = report["results"][labels[0]]["workloads"][name][
                "cpu_ms_per_req_median"
            ]
            c1 = report["results"][labels[1]]["workloads"][name][
                "cpu_ms_per_req_median"
            ]
            if c0 > 0 and c1 > 0:
                extra = f"  [{c0 / c1:.2f}x]"
        print(f"{name:<20} " + " | ".join(cols) + extra)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
