# Memory footprint

RSS comparison of **phobos v0.15.0 vs Moonraker, measured 2026-12-26**. Programs, hashes, test data, and limits: [METHOD.md](perf/20261226-v0.15.0/METHOD.md); CPU/latency from the same runs: [PERFORMANCE.md](PERFORMANCE.md).

Figures are RSS in KiB (1,024 B); **lower is better**. RSS includes resident code and allocator-retained pages (not heap sum or private memory). Idle = median of 3 fresh-process trials `[min..max]`; load = peak sample across all workloads/repetitions (sampled every 250 ms idle, 100 ms under load — brief spikes may be missed).

## Printer

FlashForge Adventurer 5M (117,664 KiB RAM), Forge-X 1.4.2, Forge-X Moonraker on Python 3.11.10; identical minimal config, 169-job history, 64 KiB DB item; normal server stopped.

| Process | Median idle KiB ↓ (trial range) | Max sampled load KiB ↓ |
| --- | ---: | ---: |
| phobos v0.15.0 | 6,096 (6,028–6,176) | 8,436 |
| Moonraker | 36,608 (35,744–37,892) | 37,340 |

![Memory on the printer: phobos v0.15.0 between 5.95 and 7.13 MiB, Moonraker between 34.7 and 35.9 MiB, idle and under five loads](perf/20261226-v0.15.0/printer/memory.png)

phobos peaked during full-object subscriptions (excluded from chart; HTTP peak was 7,316 KiB). Idle RSS is ~1,300 KiB data + ~4,800 KiB binary pages. Moonraker swapped up to 484 KiB under load (uncounted in RSS); phobos swapped 0. Available RAM stayed >27,800 KiB (Moonraker) vs >47,800 KiB (phobos).

With full Forge-X config, v0.14.8 (identical code except version) used 6,108 KiB after startup, 9,476 KiB after uploads + 3 web UIs (peak 10,496 KiB).

## PC

4-CPU cloud VM, Moonraker `73e8d797660c` on Python 3.12.11, empty history, Klipper stub.

| Process | Median idle KiB ↓ (trial range) | Max sampled load KiB ↓ |
| --- | ---: | ---: |
| phobos v0.15.0 | 6,088 (6,080–6,088) | 7,632 |
| Moonraker | 55,352 (55,220–55,400) | 57,380 |

![Memory on the PC: phobos v0.15.0 between 5.95 and 7.45 MiB, Moonraker between 54.1 and 56.0 MiB, idle and under four loads](perf/20261226-v0.15.0/pc/memory.png)

## Earlier releases

Feature growth raised RSS vs October: on the same printer (2026-10-23), v0.2.3 idle was 4,512 KiB vs Moonraker 37,536 KiB. On PC (2026-12-25), v0.13.2 idle was 6,284 KiB vs v0.2.3 4,832 KiB (+1,220 KiB of the +1,452 KiB delta was binary pages). Archived trials: [October](perf/optimization-20261023/METHOD.md), [2026-12-25](perf/idle-20261225.json).

## Allocation and ownership

### Allocator

Uses `std.process.Init.gpa` (checked allocator in Debug/ReleaseSafe; `std.heap.c_allocator` in ReleaseFast via musl libc; previously replaced with SMP allocator in release). Components/requests take allocators explicitly; archived allocator comparisons do not show lower RSS universally.

### Replies from Klippy

Permanent 64 KiB reader buffer. Replies parse once into a dedicated arena, copy into the caller's allocator, and free the arena (deliberate peak tradeoff). Initial 256 KiB reply test allocated 594,223 B (<2.5× + 4 KiB).

A block-copying long-ASCII reader subsequently tightened the 256 KiB Klippy and SQLite JSON decode tests to <=2× + 4 KiB (surviving overwritten input; Unicode/other strings use stdlib). These bound allocations, not RSS (early profiling showed higher fresh-process RSS, so no RAM saving is claimed).

### Worker stacks

Worker stacks capped at 1 MiB (vs 16 MiB default; ARM32 was already 1 MiB). Across 3 alternating pinned-core PC trials (non-VM, host THP unchanged), median peak RSS dropped 10,016 -> 5,952 KiB while CPU rose 1.020 -> 1.063 ms/req and p99 1.862 -> 1.917 ms; `smaps_rollup` showed 4,096 and 6,144 KiB anon huge pages in two old-stack runs vs 0 in new-stack runs (third pair had none and similar RSS).

### Status and console

Klippy stores 16 B per subscribed status field (<=4,096 fields: 136 KiB max, ~34 KiB for 1,500 fields; overflow treated as changed; freed on disconnect) so new subscriptions send other clients only diffs.

Console history reserves only requested entries (3 fields each) without copying the full ring; tests cap 1-entry requests at 8 KiB and 1,000-entry requests at 512 KiB (including arena growth), freeing cleanly on OOM. Allocation bounds only, not RSS.

### JSON output

Long valid UTF-8 strings serialize via a 1 KiB stack buffer, comptime-generated 896 B escape table, and SIMD unescaped-run scans (other options/invalid UTF-8 use stdlib). Status updates batch before per-client filtering (preserving connection refs, deadlines, auth, field selection).

### History

Migrated SQL histories without KV shadows read only the requested page via SQL `LIMIT`/`OFFSET` (10,000-job, 1-row test caps request allocation at <64 KiB). Mixed histories collect IDs up to page end and decode only the page; filtered limited lists read 64 jobs per batch; unlimited lists decode all. Temperature rings are fixed-size.

File backend still links SQLite, is unmeasured, and parses/rewrites whole namespaces per read/write (memory/time proportional to stored history).

## What these figures do not cover

`ReleaseFast` binaries are larger than `ReleaseSmall` and may hold more code in RAM; some RAM was traded for lower request CPU. Published studies for [v0.2.2](perf/v0.2.2/) and earlier remain unchanged. Figures do not cover active printing, uploads, long-running stability, or all ARM/AArch64 hardware.
