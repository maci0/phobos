# Performance harness

Tools to compare phobos vs stock Moonraker on identical hardware and profile phobos's on-CPU hot path under load. Archived v0.2.3 vs Moonraker (2026-10-23) reports and limits: [`docs/PERFORMANCE.md`](../../docs/PERFORMANCE.md), [`docs/MEMORY.md`](../../docs/MEMORY.md), [`docs/perf/optimization-20261023/METHOD.md`](../../docs/perf/optimization-20261023/METHOD.md). Higher throughput is better; lower latency, RSS, and CPU/req are better.

## Layout

| File | Purpose |
|---|---|
| `targets.txt` | Vegeta targets: hot read endpoints (`TARGET` replaced with `host:port`). |
| `targets-fast.txt` | Klippy-independent subset (excludes `printer.objects.query`). |
| `loadtest.sh` | `loadtest.sh <host:port> <label> [rate] [dur]`: load one backend, print latency report + histogram. |
| `compare.sh` | `compare.sh <hostA:portA> <labelA> <hostB:portB> <labelB> [rate] [dur]`: side-by-side run. |
| `bench_local.sh` | Builds isolated ReleaseFast binary, runs both servers vs `klippy_stub.py`, writes under `.scratch/bench-*/`. |
| `klippy_stub.py` | Canned Klipper API replies (removes Klippy latency; no status floods). |
| `profile.sh` | Builds `-Doptimize=ReleaseFast -Dprofile` (symbols + frame pointers), runs load vs stub, renders `perf` (or `USE_BPFTRACE=1`) on-CPU flamegraph. |
| `plot_perf.py` | Plots throughput, p99, RSS, and CPU from measured trial JSON into selected output dir (does not write `docs/`). |

Requires [`vegeta`](https://github.com/tsenart/vegeta), `perf`/`bpftrace`, `curl`, `jq`, `uv`, Zig. `profile.sh` requires [FlameGraph](https://github.com/brendangregg/FlameGraph) at `$FLAMEGRAPH_DIR` (no default). `MOONRAKER_PYTHON` defaults to `vendor/moonraker/.venv/bin/python`. Scripts never install deps.

Each run uses a unique `.scratch/` dir (fresh DBs, sockets, logs, captures; leaves host binary and shared Klippy sockets untouched; cleanup kills only owned child PIDs with bounded TERM wait). Local ports default to 7140 (compare) and 7141 (profile); override via `PHOBOS_PERF_PORT` (7125 and active listeners refused). `ZIG` selects compiler. Moonraker comparison rejects Unix socket paths >107 bytes.

```sh
tools/perf_harness/bench_local.sh
tools/perf_harness/profile.sh /server/info 4000 10
tools/perf_harness/loadtest.sh 127.0.0.1:7140 local 200 15s
```

`profile.sh` takes endpoint, rate, seconds, optional SVG path (2 s warmup; rejects failed/empty request sets; `PERF_SUDO=1` runs only counter collection/decoding via `sudo -n`). Load commands pass `-max-body=0` (drains bodies without retaining them; validate responses separately). Run `uv run --locked tools/perf_harness/plot_perf.py --input <capture>/summary.json --output-dir <capture>/plots` (requires matching workloads/rates/durations/repetitions and sibling `phobos/idle.json`, `moonraker/idle.json`).

## On-printer method

1. Copy DB + equivalent configs into isolated dirs (keep production running; never benchmark during printing).
2. Bind candidate to separate loopback port; sample `VmRSS`/`Threads` from `/proc/<pid>/status`.
3. Collect user/system CPU ticks before/after each trial; normalize by completed requests; record board available RAM/swap; kill only owned probe PID. Omit update components on private Moonraker probes (initial refresh runs even with `enable_auto_refresh: false`).

## Helper checks

- `timeout 90 bash tools/perf_harness/tests/smoke.sh` (macOS: `gtimeout`)
- `uv run --locked python -m pytest tools/perf_harness/tests --basetemp=.scratch/metrics-tests`
