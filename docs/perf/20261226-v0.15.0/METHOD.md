# phobos v0.15.0 against Moonraker, 2026-12-26

Both runs used [`printer_bench.py`](../../../tools/perf_harness/printer_bench.py), which follows the
printer method of [2026-10-23](../optimization-20261023/METHOD.md). The phobos programs are the ones
that CI built for the tag v0.15.0:

| Program | SHA-256 |
| --- | --- |
| `phobos-v0.15.0-arm-linux-musleabihf` | `640f88cfa594e2a8bd1889b3a77540e8cabfec2d4389d7b4f91a255ba4a71958` |
| `phobos-v0.15.0-x86_64-linux-musl` | `c68ba086233534d18ff034c26762bbcd8370bbd75369a6267f11e4a241da0836` |

## Both runs

There were three repetitions, and the order of the two servers alternated. Each trial started a new
process with the same minimal configuration, a new data directory and a private copy of the database.
Then came:

1. a write and a read of a 64 KiB database item, and six requests for the history whose answers must be
   equal for both servers (numbers are compared by value, so 220 equals 220.0)
2. two seconds of rest and six seconds idle, with a sample every 250 ms
3. two seconds of warm-up
4. the workloads, in a different order in each repetition, with a sample every 100 ms

Requests start at fixed times. The latency counts from the planned start, so it includes waiting. Eight
workers keep their connections open, and a request fails after three seconds. The load generator is
written in Python and adds its own time to every latency, for both servers alike. CPU time is that of the
process, in ticks of 10 ms, divided by the number of requests.

`independent` cycles through server info, config, system info, database list, 20 jobs of the history and
access info. `klippy-config` asks for the object `configfile`, so its reply passes through Klipper.

## Printer

FlashForge Adventurer 5M with two Cortex-A7 cores, 117,664 KiB of memory and Linux 5.4.61. The servers ran
in the chroot of Forge-X 1.4.2. Moonraker is the one that Forge-X installs (API 1.4.0), on Python 3.11.10
and SQLite 3.44.2, with `MALLOC_ARENA_MAX=2` as Forge-X sets it. The server had CPU 1 and the load CPU 0.
The database was a copy of the printer's own, with 169 jobs. Klipper was the real one, with 280 objects.
Its configuration makes a reply of about 350 KB.

The normal server was stopped during the run and started again afterwards. Before each workload the script
checked that the printer was idle, that all targets were zero and that 16 MiB of memory were free. Nothing
was printed, moved or heated.

At the end of each trial, 21 new WebSocket connections subscribed to all objects, at 1.75 per second with
two workers. `after_snapshot_ms` is the time from Klipper's `eventtime` to the decoded reply.

## PC

A cloud VM with four CPUs of an Intel Xeon, 16 GB of memory and Linux 6.12. Moonraker `73e8d797660c` ran on
Python 3.12.11 with msgspec 0.23.0 and uvloop 0.24.0. The server had CPU 1, the load CPU 2, and
`klippy_stub.py` with 145 macros (a reply of about 336 KB) CPU 0. The history was empty.

The VM shares its hardware with others, and neither its clock frequency nor stolen time was controlled.
Compare the two servers with each other, and not these times with those of the isolated VM of October.

## Files

`summary.json` has every trial, `idle-trials.json` the idle samples, `checks.json` the comparisons of the
history and, for the printer, `subscriptions.json` every subscription. The logs and the database are not
published. The charts come from:

```sh
uv run --locked python tools/perf_harness/plot_perf.py \
  --input docs/perf/20261226-v0.15.0/printer/summary.json \
  --output-dir docs/perf/20261226-v0.15.0/printer \
  --title 'phobos v0.15.0 vs Moonraker, Forge-X Cortex-A7'
```
