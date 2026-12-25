# Memory footprint

This page compares the memory use of **phobos v0.2.3 and Moonraker, measured on 2026-10-23**. The
ReleaseFast programs come from the release matrix. All pictures and tables show these two versions, except
one [check of v0.13.2 on a PC](#idle-on-a-pc-v0132). The [release overview](../README.md#status) and the
[change ledger](PROVENANCE.md) say what has changed since v0.2.3. The [performance report](PERFORMANCE.md) and
the [method](perf/optimization-20261023/METHOD.md) describe the sources, the hashes of the programs, the
test data, the request rates and the measured limits of the scheduling.

The figures are RSS, the memory pages of a process that are in RAM. **Lower is better.** KiB means 1,024
bytes. RSS includes the program code and pages that the allocator keeps. It is not the sum of all
allocations and not the private memory of the process.

An idle value is the median of three trials, each with a fresh process, and the range of the three is in
brackets. A load value is the highest sample over all workloads and repetitions. The pictures show, for
each workload, the median of the highest values of the trials, with whiskers from the lowest to the
highest. Samples can miss a short peak. VmSize and VmHWM are different measures.

## Cortex-A7 printer

Both servers ran in the Forge-X 1.4.2 chroot on Linux 5.4.61, with 110,404 KiB of RAM. The installed
Moonraker used Python 3.11.10. The normal server was paused during the load. The test servers used the same minimal
configuration, a history of 266 jobs and an artificial 64 KiB item. They had fewer components than the
normal server. All server threads ran on CPU 1.

| Process | Median idle KiB ↓ (trial range) | Maximum sampled load KiB ↓ |
| --- | ---: | ---: |
| phobos v0.2.3 | 4,512 (4,388.0 to 4,652) | 5,968 |
| Moonraker | 37,536 (37,276 to 37,820) | 37,532 |

![Memory on the printer: phobos v0.2.3 between 4.41 and 4.57 MiB, Moonraker between 34.6 and 36.7 MiB, idle and under four loads](perf/optimization-20261023/printer/memory.png)

The table includes the samples from HTTP requests and full subscriptions. The picture covers HTTP
requests and idle. Samples were taken about every 100 ms under load and about every 250 ms when idle and
over the lifetime of a process.

VmHWM can still show an earlier peak, from a preparatory request for an unlimited history, so it is not
the peak of a workload. MemAvailable of the board stayed above 19,668 KiB, with a guard at 16 MiB.
VmSwap of the test servers stayed at 0 KiB. SwapFree of the board was between 0 and 204 KiB, so the zero
does not prove that the whole board did without swapping. The swap settings were not changed.
[Board observations](perf/optimization-20261023/printer/board-memory.json) has these values.

## KVM on the benchmark PC, populated history

The virtual machine had four vCPUs and 4 GiB of locked RAM. The server, the load generator and the
replacement for Klippy had separate CPUs in an L3 group of their own, and the machine did not swap. Both
servers used the same test data. The settings for the runtime, SQLite and scheduling are in the
[performance report](PERFORMANCE.md).

| Process | Median idle KiB ↓ (trial range) | Maximum sampled load KiB ↓ |
| --- | ---: | ---: |
| phobos v0.2.3 | 5,200 (5,196 to 5,200) | 6,164 |
| Moonraker | 58,868 (58,020 to 58,912) | 60,324 |

![Memory on the PC with populated history: phobos v0.2.3 between 5.08 and 6.00 MiB, Moonraker between 57.5 and 58.5 MiB, idle and under five loads](perf/optimization-20261023/vm-rich/memory.png)

## KVM on the benchmark PC, empty history

The setup was the same, with new databases that contain only the 64 KiB item.

| Process | Median idle KiB ↓ (trial range) | Maximum sampled load KiB ↓ |
| --- | ---: | ---: |
| phobos v0.2.3 | 4,700 (4,696 to 4,700) | 4,712 |
| Moonraker | 58,220 (58,076 to 58,608) | 58,800 |

![Memory on the PC with empty history: phobos v0.2.3 4.59 MiB idle and 4.60 under load, Moonraker 56.9 and 57.3](perf/optimization-20261023/vm-empty/memory.png)

The RAM that QEMU locks on the host is not part of these figures. RSS can differ by several MiB between
two fresh phobos processes, because of the allocator, the workers and the address layout. Three trials
cannot separate these effects. The measurements on a [second PC](perf/optimization-20261023/local-vm/)
confirm the results but are not mixed with those of the first.

## Idle on a PC, v0.13.2

Later releases do more and use more memory. On 2026-12-25 the published x86-64 files of v0.13.2 and v0.2.3
and Moonraker `73e8d79` with Python 3.12.12 ran one after the other on a Ryzen 9 9950X, with the same
configuration, an empty history and a stand-in for Klipper.

| Process | Median idle KiB ↓ (trial range) |
| --- | ---: |
| phobos v0.13.2 | 6,284 (6,280 to 6,292) |
| phobos v0.2.3 | 4,832 (4,832 to 4,836) |
| Moonraker | 56,744 (54,700 to 56,892) |

This is a check of the idle memory only, without load, pinned cores or a virtual machine, so do not
compare it with the tables above. Of the 1,452 KiB between the two releases, 1,220 are pages of the
program file. The idle memory of v0.13.2 on the printer has not been measured.
[The trials](perf/idle-20261225.json) have the method and the hashes.

## Allocation and ownership

These notes describe how phobos uses memory and what was changed to need less.

### Allocator

phobos starts with `std.process.Init.gpa`. In Zig 0.17 that is a checking allocator in Debug and
ReleaseSafe, and `std.heap.c_allocator` for this program in ReleaseFast, because it links libc. Before,
phobos replaced it with the SMP allocator in release builds. Components and requests still receive their
allocator explicitly. Comparisons of the allocators are archived. They do not show that this choice
always lowers memory use.

### Replies from Klippy

The reader for Klippy has a permanent buffer of 64 KiB. phobos parses a reply once into an arena of its
own, copies it into the allocator of the caller and frees the arena. This costs some peak memory on
purpose. The first test with a reply of 256 KiB saw about 580 KiB (594,223 bytes) of parsed data, less
than 2.5 times the size of the message plus 4 KiB. The spare room comes from the way the standard
library grows JSON strings and arenas.

Later, long ASCII strings got a reader that reserves their memory once and shrinks it. Its test with
256 KiB and the Klippy test lower the limit to twice the size of the message plus 4 KiB. The same limit
holds for a JSON record of 256 KiB from SQLite, decoded into the arena of a caller, even after the
encoded input was overwritten. Unicode and other strings use the standard way. These limits count
allocations and promise nothing about RSS. In the first profiling trials the RSS of fresh processes even
rose, although the parser allocated less, so no saving in RAM is claimed for this change.

### Worker stacks

Worker threads have stacks of 1 MiB. The default is 16 MiB. In three alternating trials on the benchmark
PC, the median of the highest RSS fell from 10,016 to 5,952 KiB. CPU time rose from 1.020 to 1.063 ms per
request, and p99 from 1.862 to 1.917 ms. After the load, `smaps_rollup` showed 4,096 and 6,144 KiB of
anonymous huge pages in two trials with the old stacks and none in the trials with the new ones beside
them. The third pair had none, and its RSS was similar. The setting of the host for transparent huge
pages was not changed. These trials used pinned cores but no isolated virtual machine. The comparisons
above include this change. On ARM32 the stacks were 1 MiB already.

### Status and console

The connection to Klippy keeps 16 bytes for each subscribed status field, so that a new subscription
sends the other clients only values that differ. The table has at most 4,096 fields. That is 136 KiB at
the limit and 34 KiB for the 1,500 fields of a large printer. Values beyond the limit count as changed.
The table is freed when the connection ends.

A request for the console history reserves only the requested entries, with three fields each, and does
not copy the whole ring first. A test limits a request for one entry to 8 KiB and one for all 1,000
entries to 512 KiB, including the growth of the arena. When an allocation fails, the memory of the
request is freed. These too are limits for allocations and not measurements of RSS.

### JSON output

A long string of valid UTF-8 is written through a buffer of 1 KiB on the stack and an escape table of 896
bytes, which the standard encoder generates when phobos is compiled. SIMD comparisons find the parts that
need no escaping. Other options and invalid UTF-8 use the standard way. Status updates are collected
before they are filtered for each client, so there is no separate message per object. References to
connections, deadlines, authentication and the selection of fields are kept.

### History

For an old SQL history without changed records in the key-value store, phobos reads only the requested
page. Before, it collected every ID and sent one query per row. A test with 10,000 jobs and a page of one
row checks the content and allows less than 64 KiB for the request. If both kinds of records exist,
phobos collects the IDs up to the end of the page and decodes only the page. A filtered list with a limit
reads 64 jobs at a time until the page is full. A list without a limit decodes the whole history. The
rings for temperatures have a fixed size.

The file backend still links SQLite and was not measured. It parses a whole namespace for each read and
writes it again for each change. Listing or finishing a job therefore takes memory and time in proportion
to the stored history.

## What these figures do not cover

ReleaseFast programs are larger than ReleaseSmall ones and may keep more code in RAM. Comparisons with
earlier builds do not show less memory everywhere: some of it was spent to lower the CPU time of requests,
where that was measured. The published studies of [v0.2.2](perf/v0.2.2/) and earlier are unchanged.

These measurements say nothing about memory use while printing, about running for a long time, or about
all ARM and AArch64 hardware.
