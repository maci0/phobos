# phobos v0.16.0 (`db176e8`) against Moonraker, 2026-12-26

Both runs used [`printer_bench.py`](../../../tools/perf_harness/printer_bench.py), following the [2026-10-23 method](../optimization-20261023/METHOD.md). Measured binaries were built by `scripts/build-release.sh` (`ReleaseFast`, Zig 0.17.1, static musl) from commit `db176e8` (released as `v0.16.0` with only a `src/util/sort.zig` asymmetric rotation-merge fix, updated welcome-page SVG, and version bump):

| Program | SHA-256 |
| --- | --- |
| `phobos-v0.15.1-arm-linux-musleabihf` (`db176e8`) | `0dfd1150cec5f9c87fa408e5d1ab9e9fda7c421104240ae9b49961d92d832920` |
| `phobos-v0.15.1-x86_64-linux-musl` (`db176e8`) | `2212a2e0990667f7e670c0576ed38a7fcee1509cc97fe4f7480095ec0b5a06de` |

## Shared protocol

3 alternating repetitions; each trial launches a fresh process with identical minimal config, new datadir, and private DB copy:
1. Write/read 64 KiB DB item + 6 history parity checks (numeric value equality, e.g. `220 == 220.0`).
2. 2 s settle + 6 s idle (250 ms sampling).
3. 2 s warm-up.
4. Workloads in per-repetition varied order (100 ms sampling).

Fixed-arrival requests (latency includes queueing); 8 keepalive workers, 3 s timeout; Python generator overhead applies equally to both servers. CPU = process ticks (10 ms) / completed requests. `independent` cycles server info, config, system info, DB list, 20-job history, and access info; `klippy-config` queries `configfile` through Klipper.

## Printer

FlashForge Adventurer 5M (2× Cortex-A7, 117,664 KiB RAM, Linux 5.4.61) inside Forge-X 1.4.2 chroot vs Forge-X Moonraker (API 1.4.0, Python 3.11.10, SQLite 3.44.2, `MALLOC_ARENA_MAX=2`). Server on CPU 1, load on CPU 0; copied 169-job DB; live Klipper (280 objects, ~350 KB configfile). Production server stopped during runs; pre-workload guard enforces idle printer, zero targets, >=16 MiB free RAM (no print/motion/heat).

Trial end: 21 new WS subscriptions to all objects at 1.75/s (2 workers); `after_snapshot_ms` = decoded reply minus Klipper `eventtime`.

## PC

4-CPU cloud VM (Linux 6.12), Moonraker `73e8d797660c` on Python 3.12.11 (`msgspec` 0.23.0, `uvloop` 0.24.0), empty history. Server CPU 1, load CPU 2, `klippy_stub.py` (145 macros, ~336 KB) CPU 0. Shared host without frequency/steal controls — compare servers within this run only, not against earlier isolated VMs.

## Artifacts & plotting

Published: `summary.json`, `idle-trials.json`, `checks.json`, `{phobos,moonraker}/idle.json`, printer `subscriptions.json` (logs/DBs omitted). Regenerate charts:

```sh
uv run --locked python tools/perf_harness/plot_perf.py \
  --input docs/perf/20261226-db176e8/printer/summary.json \
  --output-dir docs/perf/20261226-db176e8/printer \
  --title 'phobos v0.16.0 (db176e8) vs Moonraker, Forge-X Cortex-A7'
```
