# Performance

This page compares the speed of **phobos v0.15.0 and Moonraker, measured on 2026-12-26**, on a real
printer and on a PC. The [method](perf/20261226-v0.15.0/METHOD.md) has the programs, their hashes, the
test data and the limits. The measurements of v0.2.3 from October are
[below](#v023-on-2026-10-23).

## Result

phobos needed less CPU time and less memory than Moonraker in every HTTP workload, on both machines. Its
median p99 was lower in each of them too, but for the large Klipper configuration the trials overlap on
the PC, and on the printer nearly all of that time is Klipper's.

One result goes the other way: after Klipper's snapshot of all objects, a new subscriber waited 131 ms for
the reply of phobos and 123 ms for that of Moonraker.

**Lower CPU time, latency and RSS are better.** Requests arrive at a fixed rate, so the tests do not show
the most that a server can do. The tables show the median of three trials. The thin lines in the charts go
from the lowest to the highest trial and are not confidence intervals. The number after the name of a
workload is its rate in requests per second.

## Printer

FlashForge Adventurer 5M, Forge-X 1.4.2, two Cortex-A7 cores, with the Moonraker that Forge-X installs on
Python 3.11.10. Both servers had the same minimal configuration and copies of the same database with 169
jobs. All 30 trials with **10,800 requests** succeeded, and all 36 comparisons of the history matched.

| Workload | phobos CPU ms/req ↓ | Moonraker CPU ms/req ↓ | phobos p99 ms ↓ | Moonraker p99 ms ↓ |
| --- | ---: | ---: | ---: | ---: |
| info-50 | 0.37 | 6.28 | 3.45 | 14.8 |
| independent-75 | 1.30 | 8.92 | 8.69 | 24.9 |
| database64k-10 | 2.25 | 11.3 | 5.63 | 15.9 |
| history-10 | 5.83 | 21.2 | 9.22 | 32.0 |
| klippy-config-2 | 12.7 | 44.0 | 298 | 319 |

`info` is server info, `independent` mixed reads, `database64k` a database item of 64 KiB, `history` 20
jobs of the history and `klippy-config` Klipper's whole configuration, about 350 KB. Klipper answers such
a request at its next tick of 250 ms. With 60 requests in a trial, the p99 of `klippy-config` is the
slowest one.

![CPU on the printer in percent of one core, phobos v0.15.0 against Moonraker: server info 1.83 and 31.3, mixed reads 9.71 and 66.6, job history 5.85 and 21.2, database item 2.26 and 11.3, large Klipper config 2.56 and 8.90](perf/20261226-v0.15.0/printer/cpu.png)
![p99 reply time on the printer in milliseconds, phobos v0.15.0 against Moonraker, as in the table above](perf/20261226-v0.15.0/printer/latency.png)
![Requests served on the printer: phobos v0.15.0 and Moonraker both keep up with every offered rate](perf/20261226-v0.15.0/printer/throughput.png)

### Subscriptions

In each trial, 21 new WebSocket connections subscribed to all 280 objects, 126 in total. Medians:

| | phobos | Moonraker |
| --- | ---: | ---: |
| CPU time per subscription, ms | 50.0 | 68.6 |
| Planned start to decoded reply, ms | 267 | 276 |
| Klipper's snapshot to decoded reply, ms | 131 | 123 |

The first time depends on where in Klipper's tick a request arrives, and its trials overlap. The time after
the snapshot does not: it was 130 to 131 ms in the three trials of phobos and 121 to 124 ms in those of
Moonraker. The cause has not been looked into. [Every subscription](perf/20261226-v0.15.0/printer/subscriptions.json)
is recorded.

## PC

A cloud VM with four CPUs, with Moonraker `73e8d797660c` on Python 3.12.11 with msgspec and uvloop, a
stand-in for Klipper and an empty history. All 24 trials with **90,000 requests** succeeded, and all 36
comparisons of the history matched.

| Workload | phobos CPU ms/req ↓ | Moonraker CPU ms/req ↓ | phobos p99 ms ↓ | Moonraker p99 ms ↓ |
| --- | ---: | ---: | ---: | ---: |
| info-1000 | 0.016 | 0.232 | 0.28 | 0.55 |
| independent-300 | 0.030 | 0.377 | 0.36 | 0.92 |
| database64k-100 | 0.18 | 0.56 | 0.63 | 1.01 |
| klippy-config-50 | 0.98 | 1.37 | 3.24 | 3.30 |

![CPU on the PC in percent of one core, phobos v0.15.0 against Moonraker: server info 1.59 and 23.1, mixed reads 0.896 and 11.2, database item 1.79 and 5.58, large Klipper config 4.89 and 6.84](perf/20261226-v0.15.0/pc/cpu.png)
![p99 reply time on the PC in milliseconds, phobos v0.15.0 against Moonraker, as in the table above](perf/20261226-v0.15.0/pc/latency.png)
![Requests served on the PC: phobos v0.15.0 and Moonraker both keep up with every offered rate](perf/20261226-v0.15.0/pc/throughput.png)

In October the large configuration was the one case that cost phobos more CPU time, 1.03 ms against 1.00.
That test used other data and another machine, so this result does not show that phobos became faster.

## v0.2.3 on 2026-10-23

The earlier comparison ran v0.2.3 on the same printer and in an isolated virtual machine on two PCs, where
the server had a core of its own and the stolen time was measured. The
[method](perf/optimization-20261023/METHOD.md) and all trials are archived:
[printer](perf/optimization-20261023/printer/summary.json),
[PC](perf/optimization-20261023/vm-rich/summary.json) and
[second PC](perf/optimization-20261023/local-vm/trials.json). The page with its tables and charts is in the
[tag v0.15.0](https://github.com/maci0/phobos/blob/v0.15.0/docs/PERFORMANCE.md).

[Known differences](perf/optimization-20261023/mismatches.json) lists where the answers of v0.2.3 and
Moonraker differed and why. The [publication record](perf/optimization-20261023/publication.json) shows that
the published files of v0.2.3 are the ones that were measured.

## Why these paths changed

These notes are about the work that led to v0.2.3. Before it, the largest gap was the reply with the large Klipper config. ReleaseSmall copies in small steps, and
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
Only one printer was measured. Its kernel has no perf events, so CPU time comes from the counters of the
process and there is no sampled profile.
