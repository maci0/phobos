# Performance

Speed comparison of **phobos v0.16.0 (`db176e8`) vs Moonraker, measured 2026-12-26** on printer and PC. Programs, hashes, test data, and limits: [METHOD.md](perf/20261226-db176e8/METHOD.md); earlier [v0.15.0](perf/20261226-v0.15.0/METHOD.md) and October v0.2.3 archive [below](#v023-on-2026-10-23).

## Result

phobos used less CPU, lower median p99 latency, and less RAM than Moonraker across **every HTTP and WebSocket workload on both hosts** — including 280-object WebSocket subscriptions (where v0.15.0 previously trailed post-snapshot latency) and PC `klippy-config` (4.4× less CPU, 1.9× lower p99).

**Lower CPU, latency, and RSS are better.** Fixed offered rates (`<name>-<req/s>`) do not measure saturation. Tables show medians of 3 trials; chart range lines show min–max (not confidence intervals).

## Printer

FlashForge Adventurer 5M, Forge-X 1.4.2, dual-core Cortex-A7, Forge-X Moonraker on Python 3.11.10; identical minimal config, 169-job DB. All 30 trials (**10,800 requests**) succeeded; 36/36 history comparisons matched.

| Workload | phobos CPU ms/req ↓ | Moonraker CPU ms/req ↓ | phobos p99 ms ↓ | Moonraker p99 ms ↓ |
| --- | ---: | ---: | ---: | ---: |
| info-50 | 0.37 | 6.22 | 3.09 | 9.42 |
| independent-75 | 0.98 | 8.99 | 6.85 | 24.8 |
| database64k-10 | 2.00 | 11.3 | 5.74 | 17.0 |
| history-10 | 3.92 | 21.3 | 7.73 | 24.1 |
| klippy-config-2 | 8.33 | 43.2 | 291 | 319 |

Workloads: `info` = `/server/info`; `independent` = mixed reads; `database64k` = 64 KiB DB item; `history` = 20 jobs; `klippy-config` = ~350 KB full Klipper config (Klipper replies on its 250 ms tick; at 60 req/trial, p99 is max).

![CPU on the printer in percent of one core, phobos v0.16.0 against Moonraker: server info 1.83 and 31.0, mixed reads 7.30 and 67.1, job history 3.93 and 21.4, database item 2.01 and 11.3, large Klipper config 1.69 and 8.73](perf/20261226-db176e8/printer/cpu.png)
![p99 reply time on the printer in milliseconds, phobos v0.16.0 against Moonraker, as in the table above](perf/20261226-db176e8/printer/latency.png)
![Requests served on the printer: phobos v0.16.0 and Moonraker both keep up with every offered rate](perf/20261226-db176e8/printer/throughput.png)

### Subscriptions

21 new WebSocket subscriptions to all 280 objects per trial (126 total). Medians (trial ranges in [subscriptions.json](perf/20261226-db176e8/printer/subscriptions.json)):

| | phobos v0.16.0 (`db176e8`) | Moonraker |
| --- | ---: | ---: |
| CPU ms/subscription ↓ | 35.2 | 72.9 |
| Planned start to decoded reply p50 (ms) ↓ | 239 | 272 |
| Klipper snapshot to decoded reply p50 (ms) ↓ | 111 | 122 |
| Klipper snapshot to decoded reply p99 (ms) ↓ | 115 | 418 |

Zero-DOM raw JSON subscription forwarding cut phobos CPU from 50.0 to 35.2 ms/sub (2.1× less than Moonraker) and post-snapshot latency from 131 to 111 ms (110.4–110.7 ms vs Moonraker's 119.1–123.6 ms; p99 115 vs 418 ms).

## PC

4-CPU cloud VM, Moonraker `73e8d797660c` on Python 3.12.11 (`msgspec` + `uvloop`), Klipper stub, empty history. All 24 trials (**90,000 requests**) succeeded; 36/36 history comparisons matched.

| Workload | phobos CPU ms/req ↓ | Moonraker CPU ms/req ↓ | phobos p99 ms ↓ | Moonraker p99 ms ↓ |
| --- | ---: | ---: | ---: | ---: |
| info-1000 | 0.022 | 0.284 | 0.34 | 0.72 |
| independent-300 | 0.033 | 0.443 | 0.42 | 0.98 |
| database64k-100 | 0.130 | 0.660 | 0.57 | 1.58 |
| klippy-config-50 | 0.440 | 1.92 | 2.77 | 5.17 |

![CPU on the PC in percent of one core, phobos v0.16.0 against Moonraker: server info 2.19 and 28.3, mixed reads 0.995 and 13.2, database item 1.29 and 6.57, large Klipper config 2.20 and 9.58](perf/20261226-db176e8/pc/cpu.png)
![p99 reply time on the PC in milliseconds, phobos v0.16.0 against Moonraker, as in the table above](perf/20261226-db176e8/pc/latency.png)
![Requests served on the PC: phobos v0.16.0 and Moonraker both keep up with every offered rate](perf/20261226-db176e8/pc/throughput.png)

## v0.2.3 on 2026-10-23

Earlier comparison on the same printer and an isolated VM on two PCs (dedicated core, steal time measured): [METHOD.md](perf/optimization-20261023/METHOD.md), [printer](perf/optimization-20261023/printer/summary.json), [PC](perf/optimization-20261023/vm-rich/summary.json), [second PC](perf/optimization-20261023/local-vm/trials.json), full report at [tag v0.15.0](https://github.com/maci0/phobos/blob/v0.15.0/docs/PERFORMANCE.md). Response diffs: [mismatches.json](perf/optimization-20261023/mismatches.json); published-binary provenance: [publication.json](perf/optimization-20261023/publication.json).

## Why these paths changed

Work leading to v0.2.3 eliminated the `klippy-config` gap (previously `ReleaseSmall`, double JSON decode, byte-by-byte escaping):
- Single-parse Klippy replies held until copied; 64 KiB std reader buffer; SIMD-buffered UTF-8 string escaping with comptime escape table (stdlib handles punctuation/simple values/unusual options).
- Pure migrated SQL histories use ordered `LIMIT`/`OFFSET` decoding only requested rows (mixed histories keep the checked path).
- Per-client batched, filtered status messages preserving connection ownership; unit/fuzz tests cover malformed input, OOM/write failures, consecutive large frames, and multiple clients ([MEMORY.md](MEMORY.md) separates allocations from RSS).

[Experiment archive](perf/optimization-20261022-2/experiments/) retains slower variants, overlapping latencies, and harness failures (excluded: one FIFO+idle-poll trial that starved a host kernel worker; an early dual-clock printer script fixed against live Klippy before final runs; short early config trials are not used for speedup claims).

[Ten profiling rounds](perf/optimization-20261023/profiling/README.md) (separate symbol/instrumented builds; 7 kept, 3 stopped with no gain) yielded:
- Console snapshots reserve only requested entries (3 fields each).
- SQLite reuses 2 statements (no result cache).
- File-existence checks use checked metadata.
- Block-copying adapter on std JSON reader for long ASCII strings (stdlib for short docs/Unicode/keys/structure).
- 1 MiB worker stacks; child processes inherit real startup environment.

Post-v0.15.0 micro-optimizations (`e290dea`) added ASCII fast paths in `unicode_case` (20.5×) and `json.params.parseFloat` (6.5×), Dekker `f64` rounding (20.9×), and faster `sensor_template` rendering (2.0×). Subsequent memory-reduction work (`CompactAllocator`, SQLite `-Oz` / zero lookaside / `-64 KiB` cache, hot/cold linker scripts, lazy caches/workers, zero-clone WS subscribe) cut idle and active RSS by 32–73% ([MEMORY.md](MEMORY.md)).

Commit `db176e8` then cut request CPU by up to 92.5% without raising idle RSS (`3,936 -> 3,848 KiB` on VM):
- 16-byte SIMD zero-alloc JSON scanner (`src/json/raw_scan.zig`) and zero-DOM raw JSON handlers for database get/list, history list (with SQLite `since`/`before` `WHERE` pushdown), gcode directory metadata splicing, gcode/temperature stores, access info, and Klippy query/subscribe filtering.
- Boot-time `hasInProgressHistoryJobs` SQL probe (eliminating full-DB history decode at startup) and `getFileMetadataJobs` projection.
- Bounded 16-slot SHA-256 verified JWT cache on `AuthCtx` (live `exp`/user/key checks; invalidated on user mutation).
- Bounded 64 KiB-step large-block reuse cache in `CompactAllocator` (purged post-startup/handshake) + 512 KiB active HTTP keep-alive arena retention + 16 KiB Klippy reader buffer.

In alternating 3-trial VM A/B `e2e_bench.py` runs (`4fcd7fb` -> `db176e8`): `database64k-json` `1.105 -> 0.082 ms/req` (13.4×, -92.5%), `gcode-dir-warm` `1.155 -> 0.165` (7.0×, -85.7%), `auth-jwt` `0.114 -> 0.019` (6.1×, -83.7%), `klippy-config-http` `1.436 -> 0.402` (3.6×, -72.0%), `history-filtered` `0.907 -> 0.257` (3.5×, -71.7%), `database64k-str` `0.188 -> 0.068` (2.8×, -64.1%), `history-20` `0.533 -> 0.207` (2.6×, -61.1%), `ws-subscribe-280` `3.33 -> 1.43` (2.3×, -57.1%), `independent` `0.094 -> 0.046` (2.0×, -51.0%), `info` `0.020 -> 0.013` (1.5×, -33.8%).

## Limits

Does not measure peak saturation, active printing, uploads, file backend, long-run stability, or notification floods. Only one printer was measured (kernel lacks perf events; CPU from process counters, no sampled profile).
