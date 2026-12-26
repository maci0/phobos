# Performance harness

Compares phobos vs stock Moonraker on identical hardware and profiles phobos CPU under load.

Archived reports and limits: [`docs/PERFORMANCE.md`](../../docs/PERFORMANCE.md), [`docs/MEMORY.md`](../../docs/MEMORY.md) (v0.15.0 on 2026-12-26 via `printer_bench.py` in [`docs/perf/20261226-v0.15.0/`](../../docs/perf/20261226-v0.15.0/); October VM/printer study in [`docs/perf/optimization-20261023/`](../../docs/perf/optimization-20261023/) with [`METHOD.md`](../../docs/perf/optimization-20261023/METHOD.md); its isolation controls guarantee neither zero steal time nor constant hardware speed). Higher throughput and lower latency/RSS/CPU-per-request are better.

## Layout

| File | Purpose |
|---|---|
| `targets.txt` | Vegeta common read targets (`info`, `config`, `system_info`, DB item, `objects/query`, `history`); replaces `TARGET`. |
| `targets-fast.txt` | Same without `printer.objects.query` (isolates phobos from Klippy round-trips). |
| `loadtest.sh` | `loadtest.sh <host:port> <label> [rate] [dur]` -> latency report + histogram under `.scratch/load-*/`. |
| `compare.sh` | `compare.sh <hostA:portA> <labelA> <hostB:portB> <labelB> [rate] [dur]` -> sequential identical load. |
| `bench_local.sh` | Builds ReleaseFast phobos, runs both servers against `klippy_stub.py`, writes `.scratch/bench-*/`. |
| `klippy_stub.py` | Fixed-response Klippy UDS stub (optional trailing count adds synthetic macros; no status floods). |
| `printer_bench.py` | Stdlib-only Python 3.11 sequential on-printer benchmark producing `plot_perf.py` inputs. |
| `profile.sh` | Builds `-Doptimize=ReleaseFast -Dprofile` (release LTO + symbols + frame pointers), drives load, builds `perf` (or `USE_BPFTRACE=1`) flamegraph. |
| `plot_perf.py` | Generates throughput, p99, RSS, and CPU PNGs + input SHA-256s from measured JSON trials. |

Dependencies (not auto-installed): [`vegeta`](https://github.com/tsenart/vegeta), `perf`/`bpftrace`, `curl`, `jq`, `uv`, Zig, `$FLAMEGRAPH_DIR` ([FlameGraph](https://github.com/brendangregg/FlameGraph) for `profile.sh`), and `MOONRAKER_PYTHON` (default `vendor/moonraker/.venv/bin/python` for `bench_local.sh`).

## Running

```sh
tools/perf_harness/bench_local.sh
tools/perf_harness/profile.sh /server/info 4000 10
tools/perf_harness/loadtest.sh 127.0.0.1:7140 local 200 15s
```

Each run isolates configs, fresh DBs (`dev_mode` announcements, auto-refresh off, empty local `usb.ids`), sockets (rejects >107 B Linux UDS paths), logs, and captures under `.scratch/`, never touching installed binaries or live Klippy sockets, and terminates only its own child PIDs with bounded TERM waits. Default ports: 7140 (`bench_local.sh`), 7141 (`profile.sh`); override via `PHOBOS_PERF_PORT` (refuses 7125 and active HTTP ports; `ZIG` selects compiler). Load starts only after Klippy reports ready.

### Profiling & Vegeta notes

- `profile.sh <endpoint> <rate> <seconds> [svg_out]`: profiles after 2 s warmup, fails on any failed/zero requests, saves Vegeta JSON + folded stacks (+ raw stacks/flat report under `perf`). Frame pointers alter codegen: never use profiling builds for latency/CPU comparisons. Set `PERF_SUDO=1` to run only `perf` via `sudo -n`.
- All load runs pass `-max-body=0` (Vegeta still reads full bodies for timing, so `bytes_in: 0` reflects storage, not wire bytes). Verify response correctness separately before loading.

### Charts

```sh
uv run --locked tools/perf_harness/plot_perf.py --input <capture>/summary.json --output-dir <capture>/plots
```

Requires matching `backend`/`workload`/`repetition`/`requested_rate`/`duration_seconds`, `vegeta`, `process.{cpu_percent_one_core,rss_kib_max}`, and sibling `{phobos,moonraker}/idle.json` (`rss_kib_median`, `cpu_percent_one_core`). Rejects missing/invalid data, plots min–max ranges, writes input SHA-256s, and writes only to `--output-dir`.

## On-printer method

Runs under printer's Moonraker Python (no extra packages); stop production server first (~14 min):

```sh
/etc/init.d/S90phobos stop
/root/moonraker-env/bin/python3 printer_bench.py --subscriptions \
  --phobos ./phobos --python /root/moonraker-env/bin/python3 \
  --moonraker /root/moonraker-env/moonraker/moonraker.py --klippy /tmp/uds \
  --make-seed /root/printer_data/database/moonraker-sql.db --out results --work work
/etc/init.d/S90phobos start
```

Spawns fresh processes on port 7126 (refuses 7125) with minimal config and copied DB, pinning server to CPU 1 and load to CPU 0. Pre-load guard aborts unless printer is idle, all heater targets are 0, and >=16 MiB RAM is free. Result JSON omits job names (logs may retain them).

Rules for custom benchmarks: identical copied inputs/rates/durations/collectors; compute `(user+sys CPU ticks)/completed_reqs`; keep actual throughput when falling behind fixed rate; record available RAM and swap alongside RSS; verify ready/idle guard; kill only own child PIDs; omit `[update_manager]` on private Moonraker (`enable_auto_refresh: false` still runs initial refresh); isolate all state from production (Forge-X kernel disables perf events).

## Tests

```sh
timeout 90 bash tools/perf_harness/tests/smoke.sh   # macOS/BSD: gtimeout
uv run --locked python -m pytest tools/perf_harness/tests --basetemp=.scratch/metrics-tests
```

`smoke.sh` mocks external binaries (no real load or privileged profiler) and checks setup, capture paths, failure reporting, and child cleanup.
