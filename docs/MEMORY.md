# Memory footprint

This page compares the memory use of **phobos v0.15.0 and Moonraker, measured on 2026-12-26**. The
[method](perf/20261226-v0.15.0/METHOD.md) has the programs, their hashes, the test data and the limits, and
the [performance report](PERFORMANCE.md) the CPU time and latency of the same runs.

The figures are RSS, the memory pages of a process that are in RAM. **Lower is better.** KiB means 1,024
bytes. RSS includes the program code and pages that the allocator keeps. It is not the sum of all
allocations and not the private memory of the process.

An idle value is the median of three trials, each with a fresh process, and the range of the three is in
brackets. A load value is the highest sample over all workloads and repetitions. Samples were taken every
250 ms when idle and every 100 ms under load, so they can miss a short peak.

## Printer

FlashForge Adventurer 5M with 117,664 KiB of memory, Forge-X 1.4.2 and the Moonraker that Forge-X installs,
on Python 3.11.10. Both servers had the same minimal configuration, a history of 169 jobs and a database
item of 64 KiB. The normal server was stopped.

| Process | Median idle KiB ↓ (trial range) | Maximum sampled load KiB ↓ |
| --- | ---: | ---: |
| phobos v0.15.0 | 6,096 (6,028 to 6,176) | 8,436 |
| Moonraker | 36,608 (35,744 to 37,892) | 37,340 |

![Memory on the printer: phobos v0.15.0 between 5.95 and 7.13 MiB, Moonraker between 34.7 and 35.9 MiB, idle and under five loads](perf/20261226-v0.15.0/printer/memory.png)

phobos had its highest value during the subscriptions to all objects, which the chart does not include. Over
the HTTP requests it was 7,316 KiB. Of the idle memory of phobos about 1,300 KiB are data and 4,800 KiB pages
of the program file.

Up to 484 KiB of Moonraker were in the swap during the loads, and RSS does not count them. phobos had none
there. The available memory of the printer stayed above 27,800 KiB with Moonraker and 47,800 KiB with phobos.

With the full Forge-X configuration, v0.14.8 (the same program but for its version number) held 6,108 KiB
shortly after a start. After tests with uploads and three web interfaces it held 9,476 KiB, and at most
10,496 KiB.

## PC

A cloud VM with four CPUs, Moonraker `73e8d797660c` on Python 3.12.11, an empty history and a stand-in for
Klipper.

| Process | Median idle KiB ↓ (trial range) | Maximum sampled load KiB ↓ |
| --- | ---: | ---: |
| phobos v0.15.0 | 6,088 (6,080 to 6,088) | 7,632 |
| Moonraker | 55,352 (55,220 to 55,400) | 57,380 |

![Memory on the PC: phobos v0.15.0 between 5.95 and 7.45 MiB, Moonraker between 54.1 and 56.0 MiB, idle and under four loads](perf/20261226-v0.15.0/pc/memory.png)

## Earlier releases

phobos does more than it did in October, and uses more memory for it. On the same printer v0.2.3 used
4,512 KiB when idle on 2026-10-23, and Moonraker 37,536. On a PC on 2026-12-25, v0.13.2 used 6,284 KiB and
v0.2.3 4,832. Of that difference of 1,452 KiB, 1,220 were pages of the program file. The archived trials of
[October](perf/optimization-20261023/METHOD.md) and of [2026-12-25](perf/idle-20261225.json) have the details.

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
pages was not changed. These trials used pinned cores but no isolated virtual machine. On ARM32 the stacks were 1 MiB already.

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
