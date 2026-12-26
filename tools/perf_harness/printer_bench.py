"""Compare phobos with Moonraker on one machine, one server at a time.

Needs only the Python standard library, so that it runs on a printer. The caller
stops the production server first and starts it again afterwards. Nothing is
printed, moved or heated: the requests only read, except for one database item
in the private copy of the database.

Writes summary.json, <backend>/idle.json, idle-trials.json, subscriptions.json
and checks.json to --out, in the format that plot_perf.py reads.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import http.client
import itertools
import json
import math
import os
import shutil
import signal
import socket
import sqlite3
import statistics
import struct
import subprocess
import threading
import time
from collections import Counter
from pathlib import Path
from typing import Self
from urllib.parse import quote

HOST = "127.0.0.1"
KIB = 1024
ITEM = "x" * (64 * KIB)
READS = (
    "/server/info",
    "/server/config",
    "/machine/system_info",
    "/server/database/list",
    "/server/history/list?limit=20",
    "/access/info",
)
PATHS = {
    "info": READS[:1],
    "independent": READS,
    "history": ("/server/history/list?limit=20",),
    "database64k": ("/server/database/item?namespace=bench&key=blob",),
    "klippy-config": ("/printer/objects/query?configfile",),
}
HISTORY_CASES = (
    "limit=20",
    "limit=7&start=3&order=asc",
    "limit=0",
    "limit=20&since=0",
    "limit=0&before=2000000000",
    "limit=1&start=9223372036854775807",
)
DEFAULT_LOADS = (
    "info=50:12,independent=75:12,history=10:12,database64k=10:12,klippy-config=2:30"
)
WORKERS = 8
SUBSCRIPTIONS, SUBSCRIPTION_RATE = 21, 1.75
MEMORY_KEYS = {"VmRSS", "RssAnon", "RssFile", "VmHWM", "VmSwap", "Threads"}
LEAST_MEMORY_KIB = 16 * KIB
CONFIG = """[server]
host: {host}
port: {port}
klippy_uds_address: {klippy}
[machine]
provider: none
validate_service: false
[file_manager]
file_system_observer: none
[authorization]
trusted_clients:
    127.0.0.1
[announcements]
dev_mode: true
[history]
"""


def parse_loads(text: str) -> list[tuple[str, float, float]]:
    """`name=rate:seconds,...` as (name, rate, seconds)."""
    loads = []
    for part in text.split(","):
        name, _, numbers = part.partition("=")
        rate, _, seconds = numbers.partition(":")
        if name not in PATHS or float(rate) <= 0 or float(seconds) <= 0:
            raise ValueError(f"unknown or empty workload: {part}")
        loads.append((name, float(rate), float(seconds)))
    return loads


def percentile(values: list[float], share: float) -> float:
    """The smallest value that at least `share` of the values do not exceed."""
    if not values or not 0 < share <= 1:
        raise ValueError("percentile needs values and a share above 0")
    return sorted(values)[math.ceil(share * len(values)) - 1]


def make_seed(source: Path, target: Path) -> int:
    """Copy a database and keep the history that both servers read. Count its jobs."""
    with (
        sqlite3.connect(f"file:{quote(str(source))}?mode=ro", uri=True) as old,
        sqlite3.connect(target) as new,
    ):
        old.backup(new)
        new.execute(
            "DELETE FROM namespace_store "
            "WHERE namespace IN ('history', 'history_totals')"
        )
        new.commit()
        new.execute("PRAGMA journal_mode=DELETE")
        jobs = new.execute("SELECT count(*) FROM job_history").fetchone()[0]
    old.close()
    new.close()
    return int(jobs)


def meminfo(key: str) -> int:
    for line in Path("/proc/meminfo").read_text().splitlines():
        if line.startswith(key + ":"):
            return int(line.split()[1])
    raise ValueError(f"no {key} in /proc/meminfo")


def sample(pid: int) -> dict[str, float]:
    """CPU ticks and memory of a process and the free memory of the machine."""
    ticks = Path(f"/proc/{pid}/stat").read_text().rpartition(")")[2].split()[11:13]
    row: dict[str, float] = {
        "monotonic_ns": time.monotonic_ns(),
        "ticks": sum(map(int, ticks)),
        "MemAvailable": meminfo("MemAvailable"),
        "SwapFree": meminfo("SwapFree"),
    }
    for line in Path(f"/proc/{pid}/status").read_text().splitlines():
        key, _, value = line.partition(":")
        if key in MEMORY_KEYS:
            row[key] = int(value.split()[0])
    return row


class Sampler:
    """Samples a process in the background until the block ends."""

    def __init__(self, pid: int, every: float) -> None:
        self.pid, self.every = pid, every
        self.rows = [sample(pid)]
        self.stop = threading.Event()
        self.thread = threading.Thread(target=self.run, daemon=True)

    def run(self) -> None:
        while not self.stop.wait(self.every):
            self.rows.append(sample(self.pid))

    def __enter__(self) -> Self:
        self.thread.start()
        return self

    def __exit__(self, *_: object) -> None:
        self.stop.set()
        self.thread.join()
        self.rows.append(sample(self.pid))

    def report(self, requests: int) -> dict[str, object]:
        first, last = self.rows[0], self.rows[-1]
        cpu = (last["ticks"] - first["ticks"]) / os.sysconf("SC_CLK_TCK")
        seconds = (last["monotonic_ns"] - first["monotonic_ns"]) / 1e9
        return {
            "cpu_us_per_request": cpu * 1e6 / requests if requests else 0,
            "cpu_percent_one_core": 100 * cpu / seconds,
            "rss_kib_median": statistics.median(row["VmRSS"] for row in self.rows),
            "rss_kib_max": max(row["VmRSS"] for row in self.rows),
            "swap_kib_max": max(row["VmSwap"] for row in self.rows),
            "threads_max": max(row["Threads"] for row in self.rows),
            "available_min_kib": min(row["MemAvailable"] for row in self.rows),
            "elapsed_seconds": seconds,
            "before": first,
            "after": last,
        }


def fetch(port: int, path: str, method: str = "GET", body: object = None) -> object:
    link = http.client.HTTPConnection(HOST, port, timeout=30)
    try:
        data = None if body is None else json.dumps(body)
        headers = {} if body is None else {"Content-Type": "application/json"}
        link.request(method, path, data, headers)
        reply = link.getresponse()
        content = reply.read()
        if reply.status != 200:
            raise RuntimeError(f"{method} {path}: {reply.status} {content[:200]!r}")
        return json.loads(content)["result"]
    finally:
        link.close()


def attack(port: int, paths: tuple[str, ...], rate: float, seconds: float) -> dict:
    """Requests at fixed times. The latency counts from the planned time."""
    total = round(rate * seconds)
    turns = itertools.count()
    lock = threading.Lock()
    latencies: list[float] = []
    codes: Counter[str] = Counter()
    errors: set[str] = set()
    start = time.monotonic() + 0.05

    def work() -> None:
        link = http.client.HTTPConnection(HOST, port, timeout=3)
        while (turn := next(turns)) < total:
            due = start + turn / rate
            if (wait := due - time.monotonic()) > 0:
                time.sleep(wait)
            try:
                link.request("GET", paths[turn % len(paths)])
                reply = link.getresponse()
                while reply.read(64 * KIB):
                    pass
                code = str(reply.status)
            except (OSError, http.client.HTTPException) as error:
                link.close()
                code = "0"
                errors.add(type(error).__name__)
            took = time.monotonic() - due
            with lock:
                latencies.append(took * 1e9)
                codes[code] += 1

    workers = [threading.Thread(target=work) for _ in range(WORKERS)]
    for worker in workers:
        worker.start()
    for worker in workers:
        worker.join()
    good = codes["200"]
    return {
        "requests": total,
        "success": good / total,
        "errors": sorted(errors),
        "throughput": good / (time.monotonic() - start),
        "latencies": {
            "mean": statistics.fmean(latencies),
            "50th": percentile(latencies, 0.5),
            "99th": percentile(latencies, 0.99),
            "min": min(latencies),
            "max": max(latencies),
        },
        "status_codes": dict(codes),
    }


class WebSocket:
    """As much of RFC 6455 as one JSON-RPC call needs."""

    def __init__(self, port: int) -> None:
        self.link = socket.create_connection((HOST, port), timeout=20)
        key = base64.b64encode(os.urandom(16)).decode()
        self.link.sendall(
            f"GET /websocket HTTP/1.1\r\nHost: {HOST}:{port}\r\nUpgrade: websocket\r\n"
            f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\n"
            "Sec-WebSocket-Version: 13\r\n\r\n".encode()
        )
        self.input = self.link.makefile("rb", 64 * KIB)
        if b" 101 " not in self.input.readline():
            raise RuntimeError("no WebSocket")
        while self.input.readline().strip():
            pass

    def send(self, text: str) -> None:
        self.link.sendall(frame(text.encode(), os.urandom(4)))

    def receive(self) -> bytes:
        """The next whole text message. Pings stay unanswered in this short time."""
        message = b""
        while True:
            first, second = self.input.read(2)
            size = second & 127
            if size > 125:
                form = "!H" if size == 126 else "!Q"
                size = struct.unpack(form, self.input.read(struct.calcsize(form)))[0]
            data = self.input.read(size)
            if first & 15 == 8:
                raise RuntimeError("the server closed the WebSocket")
            if first & 15 < 3:
                message += data
                if first & 128:
                    return message

    def close(self) -> None:
        self.input.close()
        self.link.close()


def frame(data: bytes, mask: bytes) -> bytes:
    """A final, masked text frame."""
    size = len(data)
    if size < 126:
        head = struct.pack("!BB", 129, 128 | size)
    elif size < 1 << 16:
        head = struct.pack("!BBH", 129, 128 | 126, size)
    else:
        head = struct.pack("!BBQ", 129, 128 | 127, size)
    return head + mask + bytes(c ^ m for c, m in zip(data, itertools.cycle(mask)))


def subscribe(port: int, request: str, due: float) -> dict[str, float]:
    """Open a connection, subscribe to every object and wait for the reply."""
    begun = time.monotonic()
    link = WebSocket(port)
    try:
        link.send(request)
        while True:
            data = link.receive()
            reply = json.loads(data)
            if reply.get("id") == 1:
                break
    finally:
        link.close()
    done, raw = time.monotonic(), time.clock_gettime(time.CLOCK_MONOTONIC_RAW)
    result = reply["result"]
    return {
        "latency_ms": (done - due) * 1000,
        "service_ms": (done - begun) * 1000,
        "after_snapshot_ms": (raw - result["eventtime"]) * 1000,
        "objects": len(result["status"]),
        "response_json_bytes": len(data),
    }


def subscriptions(port: int, pid: int) -> dict[str, object]:
    names = fetch(port, "/printer/objects/list")
    if not isinstance(names, dict):
        raise TypeError("no list of objects")
    objects = dict.fromkeys(names["objects"])
    request = json.dumps(
        {
            "jsonrpc": "2.0",
            "method": "printer.objects.subscribe",
            "params": {"objects": objects},
            "id": 1,
        }
    )
    turns = itertools.count()
    trials: list[dict[str, float]] = []
    start = time.monotonic() + 0.05

    def work() -> None:
        while (turn := next(turns)) < SUBSCRIPTIONS:
            due = start + turn / SUBSCRIPTION_RATE
            if (wait := due - time.monotonic()) > 0:
                time.sleep(wait)
            trials.append(subscribe(port, request, due))

    with Sampler(pid, 0.1) as sampler:
        workers = [threading.Thread(target=work) for _ in range(2)]
        for worker in workers:
            worker.start()
        for worker in workers:
            worker.join()
    if len(trials) != SUBSCRIPTIONS:
        raise RuntimeError(f"{SUBSCRIPTIONS - len(trials)} subscriptions failed")
    return {
        "requested_rate": SUBSCRIPTION_RATE,
        "requests": len(trials),
        **sampler.report(len(trials)),
        "trials": trials,
    }


def fingerprint(value: object) -> str:
    """A hash that is the same for 220 and 220.0."""
    numbers = json.loads(json.dumps(value), parse_int=float)
    return hashlib.sha256(json.dumps(numbers, sort_keys=True).encode()).hexdigest()


def guard(port: int) -> None:
    """Refuse to go on if the printer works or memory gets short."""
    if meminfo("MemAvailable") < LEAST_MEMORY_KIB:
        raise RuntimeError("less than 16 MiB of memory available")
    reply = fetch(port, "/printer/objects/query?print_stats&extruder&heater_bed")
    if not isinstance(reply, dict):
        raise TypeError("no printer status")
    status = reply["status"]
    if status.get("print_stats", {}).get("state", "standby") not in {
        "standby",
        "complete",
        "cancelled",
    } or any(
        status.get(name, {}).get("target", 0) for name in ("extruder", "heater_bed")
    ):
        raise RuntimeError("the printer is not idle")


class Bench:
    def __init__(self, options: argparse.Namespace) -> None:
        self.options = options
        self.port: int = options.port
        self.out: Path = options.out
        self.loads = parse_loads(options.loads)
        self.rows: list[dict[str, object]] = []
        self.idle: list[dict[str, object]] = []
        self.subscribed: list[dict[str, object]] = []
        self.history: dict[str, str] = {}
        self.parity: dict[str, bool] = {}
        self.commands = {
            "phobos": [str(options.phobos)],
            "moonraker": [str(options.python), str(options.moonraker)],
        }

    def start(self, backend: str, home: Path) -> subprocess.Popen[bytes]:
        for name in ("config", "database", "gcodes", "logs", "comms"):
            (home / name).mkdir(parents=True)
        if self.options.seed:
            shutil.copy(self.options.seed, home / "database/moonraker-sql.db")
        (home / "config/moonraker.conf").write_text(
            CONFIG.format(host=HOST, port=self.port, klippy=self.options.klippy)
        )
        env = dict(os.environ)
        if backend == "moonraker":
            env["MALLOC_ARENA_MAX"] = "2"  # as Forge-X starts it
        with (self.out / f"{backend}.log").open("ab") as log:
            server = subprocess.Popen(  # noqa: S603
                [*self.commands[backend], "-d", str(home)],
                stdin=subprocess.DEVNULL,
                stdout=log,
                stderr=log,
                env=env,
            )
        # Threads inherit the CPU of the thread that starts them.
        os.sched_setaffinity(server.pid, {self.options.server_cpu})
        deadline = time.monotonic() + 120
        while time.monotonic() < deadline and server.poll() is None:
            try:
                info = fetch(self.port, "/server/info")
            except (OSError, http.client.HTTPException, RuntimeError):
                info = None
            if isinstance(info, dict) and info["klippy_state"] == "ready":
                return server
            time.sleep(0.25)
        stop(server)
        raise RuntimeError(f"{backend} did not become ready")

    def preflight(self, backend: str, repetition: int) -> None:
        body = {"namespace": "bench", "key": "blob", "value": ITEM}
        fetch(self.port, "/server/database/item", "POST", body)
        item = fetch(self.port, PATHS["database64k"][0])
        if not isinstance(item, dict) or item["value"] != ITEM:
            raise RuntimeError("the database item changed")
        for case in HISTORY_CASES:
            jobs = fetch(self.port, f"/server/history/list?{case}")
            digest = fingerprint(jobs)
            known = self.history.setdefault(case, digest)
            self.parity[f"{backend}-r{repetition}:{case}"] = known == digest

    def measure(self, backend: str, repetition: int, pid: int) -> None:
        self.preflight(backend, repetition)
        time.sleep(self.options.settle)
        head: dict[str, object] = {"backend": backend, "repetition": repetition}
        with Sampler(pid, 0.25) as sampler:
            time.sleep(self.options.idle)
        self.idle.append({**head, **sampler.report(0)})
        attack(self.port, READS, self.options.warmup_rate, 2)
        shift = repetition % len(self.loads)
        for name, rate, seconds in self.loads[shift:] + self.loads[:shift]:
            guard(self.port)
            time.sleep(1)
            with Sampler(pid, 0.1) as sampler:
                result = attack(self.port, PATHS[name], rate, seconds)
            row = {
                **head,
                "workload": f"{name}-{rate:g}",
                "requested_rate": rate,
                "duration_seconds": seconds,
                "vegeta": result,
                "process": sampler.report(result["requests"]),
            }
            self.rows.append(row)
            print(json.dumps({key: row[key] for key in list(row)[:3]}), flush=True)
        if self.options.subscriptions:
            guard(self.port)
            self.subscribed.append({**head, **subscriptions(self.port, pid)})

    def run(self) -> None:
        backends = ["phobos", "moonraker"]
        for repetition in range(1, self.options.repetitions + 1):
            for backend in backends:
                home = self.options.work / "home"
                shutil.rmtree(home, ignore_errors=True)
                server = self.start(backend, home)
                try:
                    self.measure(backend, repetition, server.pid)
                finally:
                    stop(server)
                    shutil.rmtree(home, ignore_errors=True)
                    self.write()
            backends.reverse()

    def write(self) -> None:
        self.save("summary.json", self.rows)
        self.save("idle-trials.json", self.idle)
        self.save("subscriptions.json", self.subscribed)
        self.save("checks.json", {"history_equal": self.parity})
        for backend in self.commands:
            rows = [row for row in self.idle if row["backend"] == backend]
            if rows:
                (self.out / backend).mkdir(exist_ok=True)
                self.save(
                    f"{backend}/idle.json",
                    {
                        key: statistics.median(float(str(row[key])) for row in rows)
                        for key in ("rss_kib_median", "cpu_percent_one_core")
                    },
                )

    def save(self, name: str, value: object) -> None:
        (self.out / name).write_text(json.dumps(value, indent=1) + "\n")


def stop(server: subprocess.Popen[bytes]) -> None:
    server.send_signal(signal.SIGTERM)
    try:
        server.wait(30)
    except subprocess.TimeoutExpired:
        server.kill()
        server.wait(10)


def parser() -> argparse.ArgumentParser:
    options = argparse.ArgumentParser(description=(__doc__ or "").split("\n", 1)[0])
    options.add_argument("--phobos", type=Path, required=True)
    options.add_argument("--python", type=Path, required=True, help="for Moonraker")
    options.add_argument("--moonraker", type=Path, required=True, help="moonraker.py")
    options.add_argument("--out", type=Path, required=True)
    options.add_argument("--work", type=Path, required=True, help="scratch directory")
    options.add_argument("--seed", type=Path, help="database from --make-seed")
    options.add_argument("--klippy", required=True, help="Klipper's socket")
    options.add_argument("--port", type=int, default=7126)
    options.add_argument("--loads", default=DEFAULT_LOADS)
    options.add_argument("--repetitions", type=int, default=3)
    options.add_argument("--settle", type=float, default=2)
    options.add_argument("--idle", type=float, default=6)
    options.add_argument("--warmup-rate", type=float, default=50)
    options.add_argument("--server-cpu", type=int, default=1)
    options.add_argument("--own-cpu", type=int, default=0)
    options.add_argument("--subscriptions", action="store_true")
    options.add_argument("--make-seed", type=Path, metavar="DATABASE")
    return options


def main() -> int:
    options = parser().parse_args()
    if options.port == 7125:
        raise SystemExit("port 7125 belongs to the production server")
    options.out.mkdir(parents=True, exist_ok=True)
    options.work.mkdir(parents=True, exist_ok=True)
    options.work = options.work.resolve()
    if options.make_seed:
        options.seed = options.work / "seed.db"
        print("jobs", make_seed(options.make_seed, options.seed), flush=True)
    os.sched_setaffinity(0, {options.own_cpu})
    Bench(options).run()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
