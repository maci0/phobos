# Read performance capture, 2026-10-23

Candidate: phobos `v0.2.3` (`ReleaseFast`, bulk ASCII JSON decode, direct buffered encode, reused SQLite statements, stat-only existence checks, compact console snapshots, 1 MiB worker stacks; binaries match release matrix; no added deps). Full provenance hashes live in environment JSON. Earlier [study](https://github.com/maci0/phobos/tree/v0.16.0/docs/perf/optimization-20261022) unchanged.

Active charts and `all-builds.json` compare candidate vs Moonraker. Compare only matching fixture/rate/duration/collector/environment rows. Tables = 3-trial medians; whiskers = min–max (not CIs or pooled percentiles). Lower CPU/latency/RSS better; paced throughput measures meeting offered rate.

## Fixtures and fidelity

Identical to [2026-10-22](https://github.com/maci0/phobos/blob/v0.16.0/docs/perf/optimization-20261022-2/METHOD.md#fixtures-and-fidelity): frozen 266-job SQLite seed (7 null end times) + 64 KiB DB item (empty fixture: 64 KiB item only; prod DB untouched); 6 history parity + DB/config preflights; Vegeta `-max-body=0` drains full bodies; `independent` cycles 6 non-Klippy endpoints; synthetic config stub (no status flood).

## Physical Forge-X

Identical protocol to [2026-10-22](https://github.com/maci0/phobos/blob/v0.16.0/docs/perf/optimization-20261022-2/METHOD.md#physical-forge-x): Forge-X 1.4.2 chroot Moonraker (API 1.4.0, Python 3.11.10) vs candidate on loopback 7126 (prod 7125 paused/restored); server CPU 1, Python generator CPU 0; 12 s HTTP at 50/75/10/10 req/s (keepalive, <=8 workers, 3 s timeout); ~100 ms load / ~250 ms idle sampling; health guard (ready, standby/complete, idle, zero targets, >=16 MiB `MemAvailable`); 21 full WS subscriptions at 1.75/s (4/7 s interval across 7 Klippy tick phases, `CLOCK_MONOTONIC` + `CLOCK_MONOTONIC_RAW` post-snapshot delta; earlier mixed-clock failure archived).

## Isolated native KVM

Remote Ryzen 9 5950X (8 GiB disk) and local Ryzen 9 9950X (16 GiB disk), 4-vCPU private KVM guest, 4 GiB locked RAM, no NIC, Moonraker `900848584374` (`msgspec` enabled; inherited guest template has an unused baseline binary, never run).

L3 partition CPUs 8–15, 24–31; vCPUs 0–3 pinned to 10–13 (`SCHED_OTHER` nice -20, no idle poll; emulator CPU 8); guest server CPU 1, Vegeta 2–3, stub/controller 0; no VM swap; governor unchanged; all steal/run-queue/affinity/memlock/swap/quota/frequency counters retained. Rates: 5,000/s info, 1,200/s independent, 200/s history, 200/s DB, 50/s config (40 s; others 10 s, >=2,000 reqs/trial; empty: 1,200/s independent). Per process: preflights -> 2 s settle -> 5 s idle -> 2 s 200/s warmup; Vegeta 8 workers, keepalive, 2 s timeout. Clean guest/host teardown recorded in cleanup JSON (remote sudo rule + sleep inhibitor kept per user request).

## Reproduction and limits

```sh
uv run --locked python tools/perf_harness/plot_perf.py \
  --input docs/perf/optimization-20261023/printer/summary.json \
  --output-dir docs/perf/optimization-20261023/printer \
  --title 'phobos v0.2.3 vs Moonraker, Forge-X Cortex-A7'
```

Repeat for `vm-rich`, `vm-empty`. Ten profiling rounds (incl. rejected variants and no-change audits): [profiling/README.md](profiling/README.md). No valid final study uses FIFO or idle polling. Does not measure saturation, printing, uploads, drivers, file backend, soaks, or notification floods; all 5 compatible ARM32 binaries + FP probes ran on hardware.

## Additional physical release checks

Post-benchmark, all 5 ARM32 binaries ran against live Klippy on Cortex-A7 (full Forge-X config, private DB copy, loopback 7126, auto-updates and job-queue startup off): verified v0.2.3, 26 components, 262 objects, dir capacity, private Fluidd array-key round trips, config values, 20-job history, 5 s advancement of all 4 temp stores, plus C/Zig FP probes (certifies this board only, not native ARMv6 or other models; boot ID unchanged, no hardware commands, raw logs/DBs private). Report dates use Asia/Singapore; raw captures keep UTC.

## Post-capture test synchronization

First native AArch64 ReleaseFast CI run hit an MQTT test race (asserted 130 subscriptions before broker receipt); test now uses its existing bounded wait (production MQTT unchanged). Captured source blobs match `15370cd8b9f474b15f6aa1225643c51b46b56b03`; [post-capture-verification.json](post-capture-verification.json) records the test-only diff and byte-identical rebuilt native/Cortex-A7 binaries. Tag withheld until all 7 CI assets match measured binaries.
