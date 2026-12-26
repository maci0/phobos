import json
import os
import random
import sqlite3
import threading
from collections.abc import Iterator
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest

from tools.perf_harness import plot_perf, printer_bench


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    state = "standby"

    def do_GET(self) -> None:
        known = self.path.startswith("/printer") or self.path == "/good"
        status = {"print_stats": {"state": self.state}, "extruder": {"target": 0}}
        body = json.dumps({"result": {"status": status}}).encode()
        self.send_response(200 if known else 404)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format: str, *args: object) -> None:  # noqa: A002
        pass


@pytest.fixture
def port() -> Iterator[int]:
    server = ThreadingHTTPServer((printer_bench.HOST, 0), Handler)
    thread = threading.Thread(target=server.serve_forever)
    thread.start()
    yield server.server_port
    server.shutdown()
    thread.join(10)
    server.server_close()


def test_attack_counts_answers_and_failures(port: int) -> None:
    result = printer_bench.attack(port, ("/good", "/bad"), 200, 0.1)
    assert result["requests"] == 20
    assert result["status_codes"] == {"200": 10, "404": 10}
    assert result["success"] == 0.5
    times = result["latencies"]
    assert 0 < times["min"] <= times["50th"] <= times["99th"] <= times["max"]


def test_attack_reports_a_server_that_is_gone(port: int) -> None:
    result = printer_bench.attack(1, ("/good",), 200, 0.05)
    assert result["success"] == 0
    assert result["status_codes"] == {"0": 10}
    assert result["errors"] == ["ConnectionRefusedError"]
    with pytest.raises(RuntimeError, match="404"):
        printer_bench.fetch(port, "/bad")


def test_guard_refuses_a_printer_that_works(
    port: int, monkeypatch: pytest.MonkeyPatch
) -> None:
    printer_bench.guard(port)
    monkeypatch.setattr(Handler, "state", "printing")
    with pytest.raises(RuntimeError, match="not idle"):
        printer_bench.guard(port)


def test_loads_and_percentiles() -> None:
    assert printer_bench.parse_loads("info=50:12,history=2.5:3") == [
        ("info", 50, 12),
        ("history", 2.5, 3),
    ]
    assert len(printer_bench.parse_loads(printer_bench.DEFAULT_LOADS)) == 5
    for text in ("", "other=1:1", "info=0:1", "info=1", "info=1:-1"):
        with pytest.raises(ValueError, match=r"unknown or empty|could not convert"):
            printer_bench.parse_loads(text)
    values = [float(value) for value in range(100, 0, -1)]
    assert printer_bench.percentile(values, 0.5) == 50
    assert printer_bench.percentile(values, 0.99) == 99
    assert printer_bench.percentile([7], 0.01) == 7
    with pytest.raises(ValueError, match="needs values"):
        printer_bench.percentile([], 0.5)


def test_random_loads_never_crash() -> None:
    choice = random.Random(1)  # noqa: S311
    for _ in range(500):
        text = "".join(choice.choices("info=history:,.0159-", k=choice.randrange(24)))
        try:
            loads = printer_bench.parse_loads(text)
        except ValueError:
            continue
        assert all(rate > 0 and seconds > 0 for _, rate, seconds in loads)


def test_seed_leaves_the_source_alone(tmp_path: Path) -> None:
    source = tmp_path / "a?b.db"
    with sqlite3.connect(source) as link:
        link.execute("CREATE TABLE job_history (id)")
        link.execute("CREATE TABLE namespace_store (namespace)")
        link.execute("INSERT INTO job_history VALUES (1), (2)")
        link.execute("INSERT INTO namespace_store VALUES ('history'), ('kept')")
    link.close()
    before = source.read_bytes()
    target = tmp_path / "seed.db"
    assert printer_bench.make_seed(source, target) == 2
    assert source.read_bytes() == before
    with sqlite3.connect(target) as link:
        assert link.execute("SELECT * FROM namespace_store").fetchall() == [("kept",)]
    link.close()


def test_frames_carry_the_masked_text() -> None:
    mask = b"\x01\x02\x03\x04"
    for size, head in ((5, 6), (125, 6), (126, 8), (65535, 8), (65536, 14)):
        data = os.urandom(size)
        framed = printer_bench.frame(data, mask)
        assert len(framed) == head + size
        assert framed[0] == 129
        assert framed[1] & 128
        assert framed[head - 4 : head] == mask
        assert bytes(c ^ mask[i % 4] for i, c in enumerate(framed[head:])) == data


def test_sampler_writes_what_the_charts_read(tmp_path: Path) -> None:
    with printer_bench.Sampler(os.getpid(), 0.01) as sampler:
        sum(range(100_000))
    process = sampler.report(10)
    assert len(sampler.rows) >= 2
    assert isinstance(process["rss_kib_max"], int)
    assert process["rss_kib_max"] > 0
    row: dict[str, object] = {
        "workload": "info-50",
        "repetition": 1,
        "requested_rate": 50.0,
        "duration_seconds": 12.0,
        "vegeta": {
            "throughput": 50,
            "success": 1,
            "latencies": {"50th": 1e6, "99th": 2e6},
        },
        "process": process,
    }
    path = tmp_path / "summary.json"
    rows = [{**row, "backend": name} for name in ("phobos", "moonraker")]
    path.write_text(json.dumps(rows))
    assert plot_perf.load_trials(path)[0].p99_ms == 2


def test_fingerprint_compares_numbers_and_not_their_text() -> None:
    known = printer_bench.fingerprint({"a": [220, "x"], "b": 0.5})
    assert known == printer_bench.fingerprint({"b": 0.5, "a": [220.0, "x"]})
    assert known != printer_bench.fingerprint({"b": 0.5, "a": [221, "x"]})
    assert known != printer_bench.fingerprint({"b": 0.5, "a": ["220", "x"]})
