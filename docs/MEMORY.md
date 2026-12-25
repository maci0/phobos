# Memory footprint

Archived measurements comparing **phobos v0.2.3 with Moonraker** (2026-10-23; ReleaseFast release-matrix binaries). Sources, hashes, fixtures, rates, and scheduling limits: [PERFORMANCE.md](PERFORMANCE.md), [method](perf/optimization-20261023/METHOD.md). Not measurements of later releases (see [README](../README.md#status), [PROVENANCE.md](PROVENANCE.md)).

**Lower RSS is better.** KiB = 1,024 bytes. RSS includes executable text and allocator-retained pages (not total allocations or private memory). Idle = median of 3 fresh-process trial medians (with range); load = max sampled RSS across all workloads/repetitions. Plots show median trial max with min/max whiskers (samples can miss brief peaks; VmSize/VmHWM differ).

## Cortex-A7 printer

Forge-X 1.4.2 chroot, Linux 5.4.61, 110,404 KiB RAM (production paused; private minimal-config probes, 266-job seed, 64 KiB synthetic item; server threads on CPU 1; Python 3.11.10).

| Process | Median idle KiB ↓ (range) | Max sampled load KiB ↓ |
| --- | ---: | ---: |
| phobos v0.2.3 | 4,512 (4,388.0–4,652) | 5,968 |
| Moonraker | 37,536 (37,276–37,820) | 37,532 |

![Memory on the printer: phobos v0.2.3 between 4.41 and 4.57 MiB, Moonraker between 34.6 and 36.7 MiB, idle and under four loads](perf/optimization-20261023/printer/memory.png)

Table includes HTTP + full-subscription samples; plot covers HTTP + idle (~100 ms load / ~250 ms idle sampling). `MemAvailable` stayed >19,668 KiB (16 MiB guard); probe `VmSwap` = 0 KiB (board `SwapFree` 0–204 KiB). See [board-memory.json](perf/optimization-20261023/printer/board-memory.json).

## KVM on benchmark PC, populated history

4 vCPUs, 4 GiB locked RAM, separate server/generator/stub CPUs, isolated L3 group, no VM swap (controls in [PERFORMANCE.md](PERFORMANCE.md)).

| Process | Median idle KiB ↓ (range) | Max sampled load KiB ↓ |
| --- | ---: | ---: |
| phobos v0.2.3 | 5,200 (5,196–5,200) | 6,164 |
| Moonraker | 58,868 (58,020–58,912) | 60,324 |

![Memory on the PC with populated history: phobos v0.2.3 between 5.08 and 6.00 MiB, Moonraker between 57.5 and 58.5 MiB, idle and under five loads](perf/optimization-20261023/vm-rich/memory.png)

## KVM on benchmark PC, empty history

Same controls, fresh DB containing only the 64 KiB item.

| Process | Median idle KiB ↓ (range) | Max sampled load KiB ↓ |
| --- | ---: | ---: |
| phobos v0.2.3 | 4,700 (4,696–4,700) | 4,712 |
| Moonraker | 58,220 (58,076–58,608) | 58,800 |

![Memory on the PC with empty history: phobos v0.2.3 4.59 MiB idle and 4.60 under load, Moonraker 56.9 and 57.3](perf/optimization-20261023/vm-empty/memory.png)

QEMU locked RAM is excluded from daemon RSS. Fresh-process RSS can vary by several MiB from allocator/worker/layout effects; local-host [corroboration](perf/optimization-20261023/local-vm/) is not pooled with remote results.

## Allocation and ownership

- **Entry allocator**: `std.process.Init.gpa` (checked in Debug/ReleaseSafe; `std.heap.c_allocator` in libc-linked ReleaseFast).
- **Klippy reader**: persistent 64 KiB buffer; parses each reply once into its arena, copies to caller allocator, frees. 256 KiB baseline reply peak: ~580 KiB (594,223 B, <2.5× wire + 4 KiB). Long-ASCII token adapter reserves once and shrinks (256 KiB ownership/dispatch/SQLite-JSON tests bounded to 2× wire + 4 KiB; Unicode keeps standard path). Allocation budgets are not RSS promises.
- **Worker stacks**: 1 MiB (vs default 16 MiB). 3 alternating remote trials cut median trial-max RSS 10,016→5,952 KiB (CPU 1.020→1.063 ms/req, p99 1.862→1.917 ms); two baseline trials showed 4–6 MiB THP anonymous huge pages (`smaps_rollup`), none in candidates (diagnostic trials pinned without VM isolation; ARM32 already used 1 MiB).
- **Status digests**: 16 B/subscribed field (≤4,096 fields = 136 KiB; 34 KiB for 1,500 fields). Past bound counts as changed; freed on disconnect.
- **Console snapshots**: reserves exact requested array + 3-field maps (no full-ring copy). Wrapped-ring tests bound 1 entry to 8 KiB, 1,000 entries to 512 KiB.
- **JSON encoding**: long valid UTF-8 uses 1 KiB stack buffer + 896 B comptime escape table + SIMD unescaped-run scans (invalid UTF-8/nondefault options use standard path). Status updates batch before per-client filtering.
- **History**: legacy SQL without KV overrides selects only the requested page (10,000-job 1-row test <64 KiB request alloc). Mixed KV/table collects IDs through page end and decodes only page; filtered-with-limit reads 64 jobs/batch; unlimited reads full history. File backend still links SQLite and parses/rewrites whole namespaces per op (unmeasured).

ReleaseFast binaries are larger than ReleaseSmall (trading code pages/memory for lower CPU). Earlier [v0.2.2](perf/v0.2.2/) studies remain archived. These figures do not cover printing memory, long soaks, or all ARM/AArch64 hardware.
