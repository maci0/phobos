# Performance

This page compares the speed of **phobos v0.2.3 and Moonraker, measured on 2026-10-23**. All pictures
show these two versions. None of this is a measurement of the latest release; the
[change ledger](PROVENANCE.md) says what has changed since.

The phobos programs are ReleaseFast builds whose hashes match the release matrix. They already had the
changes described [below](#why-these-paths-changed): long ASCII strings copied as a block, buffered JSON
output, reused SQLite statements, file checks from metadata only, smaller console snapshots and limited
worker stacks. The [method](perf/optimization-20261023/METHOD.md) has the exact sources, hashes, test data
and controls. Earlier [results](perf/optimization-20261022/) and rejected or unfinished
[experiments](perf/optimization-20261022-2/experiments/) are archived.

## Result

In every HTTP case that was measured, on both PCs and the printer, phobos had a lower median p99 and used
less memory in the samples (RSS). It also used less CPU time in every case but one: for the large Klipper
config on the benchmark PC it needed 2.0% more than Moonraker, 1.025 against 1.005 ms per request. The
ranges of the subscription latency overlap. These are the cases that were measured, and other workloads
or printers can differ.

**Lower CPU time, latency and RSS are better. Higher successful throughput is better.** Requests arrive at
a fixed rate, so the tests show whether a server keeps up with that rate and not the most it can do. Tiny
differences in throughput near the rate decide nothing. The tables show the median of three trials. The
whiskers in the pictures go from the lowest to the highest trial and are not confidence intervals. A CPU
value of 100% means one core.

## Physical Forge-X printer

The servers ran in the Forge-X 1.4.2 chroot on Linux 5.4.61, with two Cortex-A7 cores and 110,404 KiB of
RAM. The comparison is the installed Moonraker, API 1.4.0, on Python 3.11.10. The normal server was paused
during the load. Both test servers used their own copy of the same database with 266 jobs, on loopback
port 7126. No test opened the live database.

The load generator ran on CPU 0 and all server threads on CPU 1. SSH was not part of the timed requests.
Checks that only read made sure that the printer was ready and idle with all heater targets at zero during
the whole test. Nothing was printed, moved, heated or restarted.

All 24 HTTP trials of twelve seconds succeeded, with **10,440 requests** in total. So did **126 full
WebSocket subscriptions** and 36 comparisons of the history. The content of the requests was checked before
the timing.

| Workload | phobos CPU ms/req ↓ | Moonraker CPU ms/req ↓ | phobos p99 ms ↓ | Moonraker p99 ms ↓ |
| --- | ---: | ---: | ---: | ---: |
| database64k10 | 3.92 | 15.3 | 23.5 | 29.1 |
| history10 | 8.08 | 26.8 | 26.2 | 41.3 |
| independent75 | 2.08 | 10.7 | 19.7 | 52.1 |
| info50 | 0.5 | 7.63 | 15.1 | 32.8 |

![CPU on the printer in percent of one core, phobos v0.2.3 against Moonraker: server info 2.50 and 38.1, mixed reads 15.5 and 80.1, job history 8.12 and 26.9, database item 3.94 and 15.4](perf/optimization-20261023/printer/cpu.png)
![p99 reply time on the printer in milliseconds, phobos v0.2.3 against Moonraker, as in the table above](perf/optimization-20261023/printer/latency.png)
![Requests served on the printer: phobos v0.2.3 and Moonraker both keep up with every offered rate](perf/optimization-20261023/printer/throughput.png)

The pictures use these names for the workloads: `info` is server info, `independent` mixed reads, `history`
job history, `database64k` the 64 KiB database item and `klippy-config` the large Klipper config; CPU is in
percent of one core. In the tables, the number after a name is the rate in requests per second.

Each subscription asked for all 268 objects in the test configuration, including six pins that the normal
Fluidd configuration hides. In each repetition, 21 new connections arrived at 1.75 per second. That rate
meets Klippy's subscription tick of 250 ms at seven different points, where a rate of 1 Hz would always meet
the same one.

- CPU time per subscription was **48.10 ms against 86.19 ms**.
- The median time from the planned arrival to the decoded reply was **299.98 ms against 314.14 ms**.
- The median time after Klippy's snapshot, by its CLOCK_MONOTONIC_RAW eventtime, was **153.02 ms against
  154.65 ms**.

The names of all objects matched. The times include decoding in the client and are not the time that Fluidd
needs to load. [All subscription trials](perf/optimization-20261023/printer/subscriptions.json) has the
ranges and every request. No trial was left out because of its result.

[The state after the benchmark](perf/optimization-20261023/printer/final-state.json) shows the normal server
back on 7125, ready and idle with zero targets, the board not restarted, and nothing listening on 7126. The
installation afterwards is recorded separately. [Known differences](perf/optimization-20261023/mismatches.json)
separates bugs from differences in identity, in supported defaults, on purpose, or because of the test
environment. The API version stays 1.5.0 with phobos as its name. The Python placeholder, the empty list
when CAN is missing and the optional components were not changed.

## KVM on the benchmark PC

The PC is a Ryzen 9 5950X at 192.168.0.99. It ran a private virtual machine with four vCPUs, 4 GiB of RAM
that was reserved and locked, and no network card. Moonraker was pinned to `900848584374`, on Python 3.12.12
with msgspec. Fresh databases, one with history and one empty, used the same test data as the printer. The
artificial config reply does nothing on hardware, and the replacement for Klippy does not imitate a flood of
status updates.

A cgroup reserved a whole L3 group for the machine: host CPUs 8-15/24-31, including the SMT siblings. The
vCPUs were pinned to separate physical cores, 10/11/12/13, and the emulator to CPU 8. In the guest, the
server used CPU 1, the load generator 2/3, and the Klippy replacement and the controller 0. Scheduling was
SCHED_OTHER with nice -20 and without idle polling. The frequency settings of the host were not changed.
**It is not proven that the frequency was fixed or that no time at all was stolen.** These values were
measured:

- The steal ticks in the guest add up to `{"cpu": 0, "cpu0": 0, "cpu1": 0, "cpu2": 0, "cpu3": 0}`.
- The server vCPU waited in the run queue for at most 0.002091% of a trial, and no vCPU for more than
  0.004400%.
- The locked RAM stayed at 4,837,408 KiB or more.
- The virtual machine and its cgroup did not swap and were not throttled by a quota.

[Every isolation window](perf/optimization-20261023/vm-isolation-summary.json) and the
[cleanup](perf/optimization-20261023/vm-cleanup.json) are archived.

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

All **36 trials and 479,993 requests** succeeded, with 72 matching comparisons of the history. Every trial
compares v0.2.3 with Moonraker, and the pictures contain no earlier program. A trial lasted at least
10 seconds and had at least 2,000 requests, so the config case, at 50 per second, took 40 seconds. This
minimum was set before the final measurements, to get better p99 values. Every server got the same rate for
the same time.

A second PC with a Ryzen 9 9950X confirmed the results in **36 trials with 479,975 successful requests**,
with the same build, method and seed. Its [measurements](perf/optimization-20261023/local-vm/trials.json),
[isolation](perf/optimization-20261023/local-vm/isolation-summary.json) and
[cleanup](perf/optimization-20261023/local-vm/cleanup.json) are kept apart, and the times of the two PCs are
not mixed.

## Why these paths changed

Before, the largest gap was the reply with the large Klipper config. ReleaseSmall copies in small steps, and
phobos decoded JSON more than once and escaped it byte by byte. That took more CPU time than Moonraker's
accelerated JSON library. Now phobos parses the reply once and keeps the result until the waiting request
has copied it. It reads through a standard buffer of 64 KiB and escapes through a buffer with portable Zig
vectors. The standard library still handles punctuation, simple values and unusual string options, and it
generates the required escapes when phobos is compiled.

An old history that was migrated, without changed records in the key-value store, is read with an ordered
SQL LIMIT/OFFSET, and only the selected rows are decoded. Mixed histories keep the older, checked way. One
status update from Klippy now becomes one message for each client that wants it, filtered to its objects and
fields, and connections keep their owner. Unit and fuzz tests cover malformed input, failed allocations and
writes, large frames in a row and several clients. The [memory report](MEMORY.md) separates allocations from
RSS.

The [archive of experiments](perf/optimization-20261022-2/experiments/) also has slower variants, results
whose latencies overlap, and failures of the test tools. One local trial with FIFO scheduling and idle
polling starved a kernel worker of the host and does not count. The valid runs use neither. An early test
tool on the printer mixed two clocks; it was corrected against the live Klippy sources before the final
measurements. Neither failure is presented as a crash of phobos or as a gain. Earlier, shorter trials of the
config case are not used to calculate a speedup in percent.

The [ten profiling rounds](perf/optimization-20261023/profiling/README.md) have the CPU profiles, paired
diagnostics and rejected variants. Seven rounds led to changes that were kept, and the last three found no
reason for more. Their builds with symbols and their timings with instrumentation are separate from the
comparisons above. The changes were these:

- Console snapshots reserve only the requested entries, with three fields each.
- SQLite reuses two statements and caches no results.
- Whether a file exists is read from checked metadata.
- Long ASCII strings use the standard JSON reader with an adapter that copies them as a block. Short
  documents, Unicode, keys and structure use the standard way.
- Worker stacks are limited to 1 MiB, and child processes get the real environment of the start.

## Limits

These measurements do not show the maximum capacity, and they do not show that phobos is faster everywhere.
Printing, uploads, the file backend, running for a long time and a flood of notifications were not measured.

All five ARM32 programs and the floating-point probes pass on this Cortex-A7. Other printer models are not
certified, and native AArch64 runs are part of CI. The kernel of the printer has no perf events, so the small
benchmarks there use the CPU counters of the process and no sampled profile. The
[method](perf/optimization-20261023/METHOD.md) has the commands that draw the pictures again, and the limits.

The [publication record](perf/optimization-20261023/publication.json) checks that both CI runs succeeded and
that every downloaded file has the bytes that were measured. A separate
[check on the printer](perf/optimization-20261023/printer/post-publication-state.json) confirms the installed
published program and all four temperature stores of 1,200 samples.
