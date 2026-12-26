# Optimization capture method

Compares pre-change `7764f3697a04117543f2d6a793e679fa7ab4a6f3` against the development build (source blobs and binary SHA-256s in environment records; both report `0.2.2`, unpublished; Zig 0.17.0, static musl, `ReleaseSmall`, embedded SQLite 3.54.1, no new deps/flags). Active plots show candidate vs Moonraker; `all-builds.json` retains baseline.

Private seed: 266 migrated history jobs (7 null end times) + synthetic 64 KiB JSON record; each fresh process gets isolated copy/config/logs/temps (empty VM fixture gets only the 64 KiB record; production DB untouched; update components omitted).

`independent` cycles `/server/info`, `/server/config`, `/machine/system_info`, `/server/database/list`, `/server/history/list?limit=20`, `/access/info` (no Klippy). 6 history parity checks: `limit=20`, `limit=7&start=3&order=asc`, `limit=0`, `limit=20&since=0`, `limit=0&before=2000000000`, `limit=1&start=9223372036854775807`.

## Real printer

Forge-X 1.4.2 chroot (Linux 5.4.61, 2× Cortex-A7, 110,404 KiB RAM); installed Moonraker (Python 3.11.10, API 1.4.0); Cortex-A7 hardfp phobos builds. Production paused; sequential probes on `127.0.0.1:7126` vs real Klippy UDS (no hardware/target/reboot/swap changes).

Server pinned to CPU 1; fixed-arrival Python generator on CPU 0 loopback (SSH off timed path; <=8 keepalive workers, 3 s timeout; latency includes queueing; validates status, JSON, and all returned subscription object names):

| Workload | Rate (req/s) | Duration |
| --- | ---: | ---: |
| info50 | 50 | 12 s |
| independent75 | 75 | 12 s |
| history10 | 10 | 12 s |
| database64k10 | 10 | 12 s |
| full WS subscription (268 objs; +6 vs prod Fluidd) | 1 | 12 s |

Fresh processes per repetition (rep 2 reverses server and HTTP order): preflights -> 5 s idle -> HTTP loads -> 12 full WS subscriptions (timings include client JSON decode, not browser page load). Health thread polls ready/idle/zero-targets (~700 ms + req time, counted in server CPU) with 16 MiB `MemAvailable` abort floor. Load RSS uses 100 ms samples (~250 ms lifetime sampler; `VmHWM` includes preflights). Counters are 100 Hz; kernel disables perf events.

## Isolated KVM guest

Ryzen 9 5950X host running private 4-vCPU KVM guest (4 GiB preallocated locked RAM, no NIC, 16 GiB disk with 2 GiB free floor, loopback inside guest). Moonraker pinned to `9008485843740c93e0154ccbdac1fc2b02b03aaa`.

cgroup v2 isolated partition reserves L3 group CPUs 8–15, 24–31 (excluded from user/system slices); vCPUs 0–3 pinned to CPUs 10–13 (`SCHED_FIFO` prio 10; emulator CPU 8; SMT unused); guest server CPU 1, Vegeta CPUs 2–3, controller/stub CPU 0; `idle=poll nohz_full=1-3 rcu_nocbs=1-3 irqaffinity=0` (measurement control only). Host governor/bounds unchanged; swap disallowed + monitored every 1 s; sleep/idle inhibited; clean teardown restores prior slice limits and remounts guest disk read-only before extraction.

| Populated-history workload | Rate (req/s) | Duration |
| --- | ---: | ---: |
| info-5000 | 5,000 | 10 s |
| independent-1200 | 1,200 | 10 s |
| history-200 | 200 | 10 s |
| database64k-200 | 200 | 10 s |
| klippy-config-50 (`klippy328k-50`, synthetic stub configfile) | 50 | 10 s |

Empty fixture runs `independent-1200` only. 3 rotated repetitions (rep 2 reverses workloads); per process: preflights -> 2 s settle -> 5 s idle -> 2 s 200/s warmup; Vegeta 8 workers, keepalive, 2 s timeout, `-max-body=0` (drains bodies; `bytes_in: 0` = retained bytes, see [Vegeta v12.13.0](https://github.com/tsenart/vegeta/blob/v12.13.0/lib/attack.go#L558-L569)); ~100 ms sampling; CPU = `(user+sys)/ok_reqs`. An earlier 20 s run that filled an 8 GiB disk (44 trials) is archived separately and excluded.

Captures guest `/proc/stat` steal (index 7, 100 Hz) and host vCPU affinity, ns run-queue delay, and cgroup CPU counters (incl. 250 ms lead/collection). Positive counters are retained; exclusive cores do not guarantee literal zero steal.

## Interpretation

Lower CPU, latency, and RSS are better; paced throughput measures meeting offered rate. Tables report 3-trial medians; whiskers show min–max (not CIs or pooled percentiles). RSS is resident pages (not allocations/private memory; brief spikes may be missed). Negative/interrupted runs stay archived. Raw DBs/bodies/logs/captures stay in `.scratch/`; [`plot_perf.py`](../../../tools/perf_harness/plot_perf.py) regenerates figures from `summary.json` + idle summaries with input hashes. Earlier study: [`v0.2.2`](../v0.2.2/).
