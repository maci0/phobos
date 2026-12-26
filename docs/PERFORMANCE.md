# Performance

Speed comparison of **phobos v0.15.0 vs Moonraker, measured 2026-12-26** on printer and PC. Programs, hashes, test data, and limits: [METHOD.md](perf/20261226-v0.15.0/METHOD.md); October v0.2.3 archive [below](#v023-on-2026-10-23).

## Result

phobos used less CPU and RAM than Moonraker across all HTTP workloads on both hosts, with lower median p99 (PC `klippy-config` trials overlap; printer `klippy-config` is dominated by Klipper).

Exception: after Klipper's full-object snapshot, a new subscriber waited 131 ms on phobos vs 123 ms on Moonraker.

**Lower CPU, latency, and RSS are better.** Fixed offered rates (`<name>-<req/s>`) do not measure saturation. Tables show medians of 3 trials; chart range lines show min–max (not confidence intervals).

## Printer

FlashForge Adventurer 5M, Forge-X 1.4.2, dual-core Cortex-A7, Forge-X Moonraker on Python 3.11.10; identical minimal config, 169-job DB. All 30 trials (**10,800 requests**) succeeded; 36/36 history comparisons matched.

| Workload | phobos CPU ms/req ↓ | Moonraker CPU ms/req ↓ | phobos p99 ms ↓ | Moonraker p99 ms ↓ |
| --- | ---: | ---: | ---: | ---: |
| info-50 | 0.37 | 6.28 | 3.45 | 14.8 |
| independent-75 | 1.30 | 8.92 | 8.69 | 24.9 |
| database64k-10 | 2.25 | 11.3 | 5.63 | 15.9 |
| history-10 | 5.83 | 21.2 | 9.22 | 32.0 |
| klippy-config-2 | 12.7 | 44.0 | 298 | 319 |

Workloads: `info` = `/server/info`; `independent` = mixed reads; `database64k` = 64 KiB DB item; `history` = 20 jobs; `klippy-config` = ~350 KB full Klipper config (Klipper replies on its 250 ms tick; at 60 req/trial, p99 is max).

![CPU on the printer in percent of one core, phobos v0.15.0 against Moonraker: server info 1.83 and 31.3, mixed reads 9.71 and 66.6, job history 5.85 and 21.2, database item 2.26 and 11.3, large Klipper config 2.56 and 8.90](perf/20261226-v0.15.0/printer/cpu.png)
![p99 reply time on the printer in milliseconds, phobos v0.15.0 against Moonraker, as in the table above](perf/20261226-v0.15.0/printer/latency.png)
![Requests served on the printer: phobos v0.15.0 and Moonraker both keep up with every offered rate](perf/20261226-v0.15.0/printer/throughput.png)

### Subscriptions

21 new WebSocket subscriptions to all 280 objects per trial (126 total). Medians:

| | phobos | Moonraker |
| --- | ---: | ---: |
| CPU ms/subscription | 50.0 | 68.6 |
| Planned start to decoded reply (ms) | 267 | 276 |
| Klipper snapshot to decoded reply (ms) | 131 | 123 |

Start-to-reply depends on Klipper tick phase (trials overlap). Post-snapshot latency does not: 130–131 ms (phobos) vs 121–124 ms (Moonraker), root cause uninvestigated ([subscriptions.json](perf/20261226-v0.15.0/printer/subscriptions.json)).

## PC

4-CPU cloud VM, Moonraker `73e8d797660c` on Python 3.12.11 (`msgspec` + `uvloop`), Klipper stub, empty history. All 24 trials (**90,000 requests**) succeeded; 36/36 history comparisons matched.

| Workload | phobos CPU ms/req ↓ | Moonraker CPU ms/req ↓ | phobos p99 ms ↓ | Moonraker p99 ms ↓ |
| --- | ---: | ---: | ---: | ---: |
| info-1000 | 0.016 | 0.232 | 0.28 | 0.55 |
| independent-300 | 0.030 | 0.377 | 0.36 | 0.92 |
| database64k-100 | 0.18 | 0.56 | 0.63 | 1.01 |
| klippy-config-50 | 0.98 | 1.37 | 3.24 | 3.30 |

![CPU on the PC in percent of one core, phobos v0.15.0 against Moonraker: server info 1.59 and 23.1, mixed reads 0.896 and 11.2, database item 1.79 and 5.58, large Klipper config 4.89 and 6.84](perf/20261226-v0.15.0/pc/cpu.png)
![p99 reply time on the PC in milliseconds, phobos v0.15.0 against Moonraker, as in the table above](perf/20261226-v0.15.0/pc/latency.png)
![Requests served on the PC: phobos v0.15.0 and Moonraker both keep up with every offered rate](perf/20261226-v0.15.0/pc/throughput.png)

In October `klippy-config` cost phobos more CPU (1.03 vs 1.00 ms) on different data and hardware, so this is not claimed as a speedup.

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

Post-v0.15.0 micro-optimizations (`e290dea`) added ASCII fast paths in `unicode_case` (20.5×) and `json.params.parseFloat` (6.5×), Dekker `f64` rounding (20.9×), and faster `sensor_template` rendering (2.0×). Subsequent memory-reduction work (`CompactAllocator`, SQLite `-Oz` / zero lookaside / `-64 KiB` cache, hot/cold linker scripts, lazy caches/workers, zero-clone WS subscribe) cut idle and active RSS by 32–73% ([MEMORY.md](MEMORY.md)); in alternating 3-trial VM A/B benchmarks (`e2e_bench.py`), `/server/info` improved (`0.0289 -> 0.0261 ms/req`, 1.11×; 2-client `info-c2` 1.15×), `auth-jwt` and `ws-subscribe-280` stayed neutral (1.00×), and SQLite-heavy paths traded modest CPU for RAM (`history-20` `0.58 -> 0.74 ms/req`, `database64k-str` `0.22 -> 0.31 ms/req`).

## Limits

Does not measure peak saturation, active printing, uploads, file backend, long-run stability, or notification floods. Only one printer was measured (kernel lacks perf events; CPU from process counters, no sampled profile).
