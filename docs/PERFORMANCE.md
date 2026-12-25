# Performance

Archived measurements comparing **phobos v0.2.3 (ReleaseFast) with Moonraker** (2026-10-23; release-matrix hashes). Method/sources/fixtures: [METHOD.md](perf/optimization-20261023/METHOD.md); earlier runs: [optimization-20261022/](perf/optimization-20261022/), [experiments/](perf/optimization-20261022-2/experiments/). Not measurements of later releases ([PROVENANCE.md](PROVENANCE.md)).

Phobos achieves lower median p99 and sampled RSS in every measured HTTP case on both PCs and the printer. Remote large-config CPU is 2.0% above Moonraker (1.025 vs 1.005 ms/req); all other HTTP CPU medians favor phobos. Subscription latency ranges overlap. **Lower CPU/latency/RSS is better; higher throughput is better.** Tables show medians of 3 trials; whiskers show min/max (fixed-arrival rate tests, not max capacity; CPU 100% = 1 core).

## Physical Forge-X printer

Forge-X 1.4.2 chroot, Linux 5.4.61, 2× Cortex-A7, 110,404 KiB RAM. Reference: Moonraker API 1.4.0 / Python 3.11.10. Production paused; private copies of 266-job DB on loopback 7126; generator on CPU 0, server on CPU 1 (read-only, idle, zero targets). All 24 twelve-second HTTP trials (**10,440 requests**), **126 full WS subscriptions**, and 36 history comparisons succeeded.

| Workload | phobos CPU ms/req ↓ | Moonraker CPU ms/req ↓ | phobos p99 ms ↓ | Moonraker p99 ms ↓ |
| --- | ---: | ---: | ---: | ---: |
| database64k10 | 3.92 | 15.3 | 23.5 | 29.1 |
| history10 | 8.08 | 26.8 | 26.2 | 41.3 |
| independent75 | 2.08 | 10.7 | 19.7 | 52.1 |
| info50 | 0.5 | 7.63 | 15.1 | 32.8 |

The pictures use names for the workloads: `info` is server info, `independent` mixed reads, `history` job history, `database64k` the 64 KiB database item, `klippy-config` the large Klipper config. They show CPU as percent of one core.

![CPU on the printer in percent of one core, phobos v0.2.3 against Moonraker: server info 2.50 and 38.1, mixed reads 15.5 and 80.1, job history 8.12 and 26.9, database item 3.94 and 15.4](perf/optimization-20261023/printer/cpu.png)
![p99 reply time on the printer in milliseconds, phobos v0.2.3 against Moonraker, as in the table above](perf/optimization-20261023/printer/latency.png)
![Requests served on the printer: phobos v0.2.3 and Moonraker both keep up with every offered rate](perf/optimization-20261023/printer/throughput.png)

Full subscriptions (268 objects, 21 fresh conns/rep at 1.75/s across 7 phases of Klippy's 250 ms tick): CPU **48.10 vs 86.19 ms/sub**, arrival-to-reply **299.98 vs 314.14 ms**, post-snapshot **153.02 vs 154.65 ms** ([subscriptions.json](perf/optimization-20261023/printer/subscriptions.json)). Restoration & known diffs: [final-state.json](perf/optimization-20261023/printer/final-state.json), [mismatches.json](perf/optimization-20261023/mismatches.json).

## KVM on benchmark PC

Ryzen 9 5950X (`192.168.0.99`), 4 vCPUs, 4 GiB locked RAM, no NIC. Moonraker `900848584374` / Python 3.12.12 + msgspec. Isolated L3 group (CPUs 8–15/24–31; vCPUs pinned to 10/11/12/13, emulator 8; guest: server 1, generator 2/3, stub 0; `SCHED_OTHER`, nice -20, no idle polling). Guest steal ticks: all 0. Max server-vCPU run-queue delay: 0.002091% (any vCPU: 0.004400%); locked RAM ≥4,837,408 KiB; zero swap/throttling ([vm-isolation-summary.json](perf/optimization-20261023/vm-isolation-summary.json), [vm-cleanup.json](perf/optimization-20261023/vm-cleanup.json)).

### Populated history

| Workload | phobos CPU ms/req ↓ | Moonraker CPU ms/req ↓ | phobos p99 ms ↓ | Moonraker p99 ms ↓ |
| --- | ---: | ---: | ---: | ---: |
| database64k-200 | 0.195 | 0.44 | 0.294 | 0.487 |
| history-200 | 0.505 | 0.8 | 0.622 | 0.874 |
| independent-1200 | 0.11 | 0.295 | 0.663 | 0.921 |
| info-5000 | 0.0114 | 0.165 | 0.148 | 1.3 |
| klippy-config-50 | 1.03 | 1 | 2.42 | 2.76 |

![CPU on the PC with populated history in percent of one core, phobos v0.2.3 against Moonraker: server info 5.69 and 82.3, mixed reads 13.2 and 35.3, job history 10.1 and 16.0, database item 3.89 and 8.78, large Klipper config 5.12 and 5.02](perf/optimization-20261023/vm-rich/cpu.png)
![p99 reply time on the PC with populated history in milliseconds, phobos v0.2.3 against Moonraker, as in the table above](perf/optimization-20261023/vm-rich/latency.png)
![Requests served on the PC with populated history: phobos v0.2.3 and Moonraker both keep up with every offered rate](perf/optimization-20261023/vm-rich/throughput.png)

### Empty history

| Workload | phobos CPU ms/req ↓ | Moonraker CPU ms/req ↓ | phobos p99 ms ↓ | Moonraker p99 ms ↓ |
| --- | ---: | ---: | ---: | ---: |
| independent-1200 | 0.0225 | 0.246 | 0.13 | 0.602 |

![CPU on the PC with empty history in percent of one core: phobos v0.2.3 2.69, Moonraker 29.4 for mixed reads](perf/optimization-20261023/vm-empty/cpu.png)
![p99 reply time on the PC with empty history: phobos v0.2.3 0.130 ms, Moonraker 0.602 ms](perf/optimization-20261023/vm-empty/latency.png)
![Requests served on the PC with empty history: phobos v0.2.3 and Moonraker both reach 1,200 a second](perf/optimization-20261023/vm-empty/throughput.png)

All **36 trials / 479,993 requests** and 72 history comparisons succeeded (≥10 s, ≥2,000 reqs per trial; config case 40 s). Local Ryzen 9 5950X corroboration (unpooled): **36 trials / 479,975 requests** ([local-vm/](perf/optimization-20261023/local-vm/trials.json), [isolation](perf/optimization-20261023/local-vm/isolation-summary.json), [cleanup](perf/optimization-20261023/local-vm/cleanup.json)).

## Key changes and limits

Retained optimizations across [10 profiling rounds](perf/optimization-20261023/profiling/README.md) (7 fixes, 3 no-op audits): ReleaseFast, single-parse Klippy replies with 64 KiB reader, bulk ASCII JSON token adapter, buffered SIMD JSON escaping (comptime escape table), reused SQLite statements (no result cache), ordered LIMIT/OFFSET legacy history queries, metadata-only file checks, exact-sized console snapshots, single filtered status frame per client, 1 MiB worker stacks, and startup env propagation.

Limits: does not measure max capacity, printing/upload, file backend, long soaks, or notification floods. All 5 ARM32 assets + FP probes passed on Cortex-A7 (other models uncertified; native AArch64 runs in CI; printer disables perf events). Records: [publication.json](perf/optimization-20261023/publication.json), [post-publication-state.json](perf/optimization-20261023/printer/post-publication-state.json).
