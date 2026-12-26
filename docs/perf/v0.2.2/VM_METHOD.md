# KVM capture method

Compares published phobos `v0.2.2` vs Moonraker `9008485843740c93e0154ccbdac1fc2b02b03aaa` sequentially inside a private KVM guest (no NIC, no printer) against [`klippy_stub.py`](../../../tools/perf_harness/klippy_stub.py) on guest loopback `127.0.0.1:17413` and local UDS.

## Host and guest controls

Host: Ryzen 9 5950X, 64 GiB RAM, Linux 7.2.9-2-cachyos. Second L3 group (CPUs 8–15, 24–31) reserved via cgroup v2 `isolated` + `cpuset.cpus.exclusive`, excluded from user/system slices (verified affinity failure for ordinary processes; services kept running).

QEMU: 4 vCPUs (`SCHED_FIFO` prio 10) pinned to CPUs 10–13 (SMT unused; emulator CPU 8); guest server CPU 1, generator 2–3, controller/stub 0; kernel args `idle=poll nohz_full=1-3 rcu_nocbs=1-3 irqaffinity=0` (full args in [vm-qemu-command.json](vm-qemu-command.json)). 4 GiB preallocated locked RAM (unprivileged QEMU, unlimited memlock), `memory.swap.max=0`, no guest swap; 1 s root monitor checks memlock/swap/freqs and zero cgroup quota throttling; performance governor unchanged; sleep/idle inhibited.

Guest disk: private 16 GiB ext4 (host kernel, static BusyBox, Python 3.12.12 + Moonraker env, host-compatible Vegeta 12.13.0 — incompatible first-PC BusyBox/Vegeta replaced before measured trials; 2 s smoke preflight per backend/fixture).

## Inputs and collection

Isolated config, logs, temps, and DB per process: populated fixture copies 266-job migrated seed (7 null end times); empty starts fresh; both insert 65,536-byte `'x'` record at `perf`/`large`. Hashes and separate Python/embedded SQLite versions recorded.

```ini
[server]
host: 127.0.0.1
port: 17413
klippy_uds_address: /bench/k.sock
[machine]
provider: none
[authorization]
trusted_clients: 127.0.0.1
[announcements]
dev_mode: true
[history]
[job_queue]
load_on_startup: false
automatic_transition: false
```

Moonraker gets `-n` and its own Unix API socket (no update components). Preflights verify `klippy_state=ready`, 7 read endpoints (200), exact synthetic DB value, and 6 history queries (`limit=20`, `limit=7&start=3&order=asc`, `limit=0`, `limit=20&since=0`, `limit=0&before=2000000000`, `limit=1&start=9223372036854775807`) across 3 fresh processes/backend/fixture (72 checks).

Per process: 2 s settle -> 5 s idle -> 2 s 200/s `independent` warmup -> 20 s timed loads (Vegeta 8 workers, keepalive, 2 s timeout; >2 GiB free-disk guard):

| Workload | Targets | Rate (req/s) |
| --- | --- | ---: |
| info-5000 | `/server/info` | 5,000 |
| independent-600 | `/server/{info,config,database/list,history/list?limit=20}`, `/machine/system_info`, `/access/info` | 600 |
| independent-1200 | same 6 non-Klippy endpoints | 1,200 |
| history-200 | `/server/history/list?limit=20` | 200 |
| database64k-200 | `/server/database/item?namespace=perf&key=large` | 200 |

Populated runs all 5; empty runs `info-5000` and `independent-1200`. Backend order alternates (`phobos/Moonraker`, `Moonraker/phobos`, `phobos/Moonraker`); rep 2 reverses workloads; all completed trials retained.

Sampling (~100 ms): `/proc/<pid>/stat` (user+sys ticks / successful reqs, incl. generator start/finish) and `/proc/<pid>/status` (RSS/threads; brief peaks may be missed; VM occupies 4 cores via `idle=poll`). Captures guest `/proc/stat` steal (index 7, 100 Hz; aggregate + per-CPU deltas kept) and host vCPU `/proc/<tid>/schedstat` run-queue delay, affinity, and cgroup counters across serial `BEGIN` (250 ms lead) to `END` (post-report).

## Cleanup and interpretation

Guest stops children, syncs, remounts read-only; host stops QEMU, checks governor, removes CPU partition, removes temp sudo/inhibitors, extracts JSON read-only. Exclusive cores reduce but do not guarantee literal zero steal ([vm-isolation-summary.json](vm-isolation-summary.json)). First-PC partial archive: [vm-local-partial/README.md](vm-local-partial/README.md).

Refs: [isolated cpusets](https://www.kernel.org/doc/html/latest/admin-guide/cgroup-v2.html#cpuset), [KVM steal](https://docs.kernel.org/virt/kvm/x86/msr.html#custom-msr-list), [schedstat](https://www.kernel.org/doc/html/latest/scheduler/sched-stats.html).
