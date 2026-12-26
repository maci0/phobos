# Read performance capture, 2026-10-22

Candidate: unpublished phobos `0.2.2` dev build (`ReleaseFast`, 64 KiB Klippy reader, standard startup allocator; no added deps). Full source parent, Zig source blobs, binary/seed SHA-256s, compiler, and reference versions live in environment JSON. Earlier [study](../optimization-20261022/) unchanged.

Active charts show candidate vs Moonraker (`all-builds.json` retains `ReleaseSmall` baseline). Compare only matching fixture/rate/duration/collector/environment rows. Tables = 3-trial medians; whiskers = min–max (not CIs or pooled percentiles). Lower CPU/latency/RSS better; paced throughput measures meeting offered rate.

## Fixtures and fidelity

Fresh isolated copies of frozen SQLite seed (266 legacy history jobs, 7 null end times, synthetic 64 KiB DB item; empty fixture gets 64 KiB item only; production DB untouched). Preflights verify 6 history queries, DB item, and config reply before timing; Vegeta uses `-max-body=0` (drains full responses; `bytes_in: 0` = retained bytes). `independent` cycles server info, config, system info, DB namespaces, 20-job history, and access info (no Klippy). Config workload queries a large synthetic stub response (no status flood).

## Physical Forge-X

Forge-X 1.4.2 chroot Moonraker (API 1.4.0, Python 3.11.10) vs candidate sequentially on loopback 7126 (prod 7125 paused/restored). Server on Cortex-A7 CPU 1, Python fixed-arrival generator on CPU 0 (SSH off timed path; no hardware/print/heat/reboot/swap changes).

HTTP (12 s, keepalive, <=8 workers, 3 s timeout, latency includes queueing): 50/s info, 75/s independent, 10/s history, 10/s 64 KiB DB. Sampling: ~100 ms load, ~250 ms idle/lifetime (`VmHWM` includes preflights). Health guard: Klippy ready, complete/standby, idle, zero targets, >=16 MiB `MemAvailable`; pre-existing swap recorded separately.

Subscriptions: 21 fresh full-object WS subscriptions over 12 s at 1.75/s (<=2 workers; 4/7 s spacing samples 7 phases of Klippy's 250 ms tick × 3; earlier 1 Hz run archived). Scheduled/start latencies use `CLOCK_MONOTONIC`; post-snapshot latency subtracts Klippy `eventtime` from `CLOCK_MONOTONIC_RAW` (matching live chelper clock; includes Klippy encode, transport, server, client decode; not Fluidd page load; live source hashes recorded; earlier mixed-clock assertion failure archived).

## Isolated native KVM

Remote Ryzen 9 5950X (8 GiB guest disk) and local Ryzen 9 9950X (16 GiB guest disk): private 4-vCPU KVM guest, 4 GiB locked RAM, no NIC, Moonraker `900848584374` (`msgspec` enabled).

cgroup reserves L3 group CPUs 8–15, 24–31 (excluded from user/system slices); vCPUs 0–3 pinned to CPUs 10–13 (`SCHED_OTHER` nice -20, no idle poll; emulator CPU 8); guest server CPU 1, Vegeta 2–3, stub/controller 0; swap forbidden; host governor untouched. Retains all steal, run-queue delay, affinity, memlock, swap, quota, and frequency observations without discarding noisy trials.

Rich rates: 5,000/s info, 1,200/s independent, 200/s history, 200/s DB, 50/s config (empty: 1,200/s independent). Trials run >=10 s and >=2,000 reqs (config 40 s, others 10 s, giving >5 p99 tail samples; earlier 10 s config trials archived and excluded from cross-duration speedups). Per process: preflights -> 2 s settle -> 5 s idle -> 2 s 200/s warmup; varied orders; Vegeta 8 workers, keepalive, 2 s timeout. Clean guest read-only remount and host cgroup/slice restoration recorded in cleanup JSON (remote sudo rule + sleep inhibitor retained per user request).

## Reproduction and limits

Harness: [`tools/perf_harness/README.md`](../../../tools/perf_harness/README.md). Regenerate plots (repeat for `vm-rich`, `vm-empty`):

```sh
uv run --locked python tools/perf_harness/plot_perf.py \
  --input docs/perf/optimization-20261022-2/printer/summary.json \
  --output-dir docs/perf/optimization-20261022-2/printer \
  --title 'phobos development vs Moonraker, Forge-X Cortex-A7'
```

Private seeds/bodies/logs/profiles/captures stay in `.scratch/`. Earlier/rejected numeric runs (incl. an invalid local FIFO+idle-poll run that starved a host kernel worker) remain in `experiments/`. Does not measure saturation, printing, uploads, drivers, file backend, soaks, or notification floods; only ARM32 FP probes and Cortex-A7 ran on hardware.
