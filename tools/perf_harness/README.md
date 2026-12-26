# Performance harness

These tools compare phobos with stock Moonraker on the same hardware, and show where
phobos spends its CPU time under load.

[`docs/PERFORMANCE.md`](../../docs/PERFORMANCE.md) and
[`docs/MEMORY.md`](../../docs/MEMORY.md) have the archived measurements and their limits.
The tables and charts of the report compare v0.15.0 with Moonraker on 2026-12-26. Older captures keep their original versions and are not part
of the current figures. Higher throughput is better. Lower latency, RSS and CPU time per
completed request are better.

The [current capture](../../docs/perf/20261226-v0.15.0/) comes from `printer_bench.py`, on a
printer and in a VM. The [capture of October](../../docs/perf/optimization-20261023/) has trials in a VM, with a
filled and with an empty print history, and trials on a real Forge-X printer. It records
the exact hashes of the binaries, sources and seed data. The
[capture method](../../docs/perf/optimization-20261023/METHOD.md) describes the exclusive
physical cores, the locked RAM, the guest steal time and the run-queue delay of the host.
These controls do not guarantee that the steal time is zero or that the hardware always
has the same speed. The VM study contacts no printer.

## Layout

| File | Purpose |
|---|---|
| `targets.txt` | The Vegeta targets: read endpoints that clients use often (info, config, system_info, database item, objects/query, history). The scripts replace `TARGET` with `host:port`. |
| `targets-fast.txt` | The targets that need no answer from Klippy (no `printer.objects.query`). They measure phobos itself without the shared round trip to Klippy. |
| `loadtest.sh` | `loadtest.sh <host:port> <label> [rate] [dur]` sends load to one server and prints a latency report and a histogram. |
| `compare.sh` | `compare.sh <hostA:portA> <labelA> <hostB:portB> <labelB> [rate] [dur]` sends the same load to two servers, one after the other. |
| `bench_local.sh` | Builds a ReleaseFast binary of its own, runs both servers with `klippy_stub.py` and writes a report below `.scratch/bench-*/`. |
| `klippy_stub.py` | Answers the Klipper API protocol with fixed data, so that the latency of Klippy is not part of the measurement. A number after the socket adds that many macros to its configuration. |
| `printer_bench.py` | Compares both servers on a printer, one after the other. Needs only Python 3.11 and writes the files that `plot_perf.py` reads. |
| `profile.sh` | Builds with `-Doptimize=ReleaseFast -Dprofile` (the LTO setting of a release, with symbols and frame pointers), sends load through the stub and draws an on-CPU flamegraph with `perf`, or with bpftrace when `USE_BPFTRACE=1`. |
| `plot_perf.py` | Draws charts of throughput, p99 latency, process RSS and CPU from a JSON file with measured trials. It writes only to the output directory that you name. |

The load needs [`vegeta`](https://github.com/tsenart/vegeta) and the profiler needs `perf`
or `bpftrace`. The scripts also use `curl`, `jq`, `uv` and Zig. `profile.sh` needs
[FlameGraph](https://github.com/brendangregg/FlameGraph) at `$FLAMEGRAPH_DIR`, which has
no default. `bench_local.sh` needs an existing Moonraker environment. Set
`MOONRAKER_PYTHON` to its Python, or use the default `vendor/moonraker/.venv/bin/python`.
The scripts do not install dependencies.

## Running it

```sh
tools/perf_harness/bench_local.sh
tools/perf_harness/profile.sh /server/info 4000 10
tools/perf_harness/loadtest.sh 127.0.0.1:7140 local 200 15s
```

Each run creates its own directory below `.scratch/` for the configurations, databases,
sockets, logs and captures. The local comparison gives each server a new database, sets
`dev_mode` for announcements, turns off the update refresh and uses an empty local file of
USB IDs. The scripts do not touch the installed binary or a Klippy socket that something
else uses. At the end they stop only the processes that they started, and wait a limited
time after TERM.

The comparison uses port 7140 and the profiler 7141. `PHOBOS_PERF_PORT` sets another port.
The scripts refuse port 7125 and any port that already serves HTTP. `ZIG` selects the
compiler. The Unix sockets have short names in the directory of the run. The comparison
with Moonraker refuses paths that are longer than the 107 bytes that Linux allows for a
socket.

The load starts only when the server reports that Klippy is ready. The stub answers
requests and lists the endpoints that a server passes on to Klippy. It does not send
floods of status updates.

`loadtest.sh` keeps its binary capture below `.scratch/load-*/`. The label is only text to
show and not a file name.

### Profiling

`profile.sh` takes an endpoint, a rate, a number of seconds and an optional path for the
SVG. Without a path the SVG stays in the directory of the run. The profile starts after
two seconds of load. The script then waits for the load to end, and fails if a request
failed or if there were no requests.

The capture has the JSON report of Vegeta and the folded stacks. With perf it also has
the raw stacks and a flat CPU report. With `USE_BPFTRACE=1`, bpftrace samples for the
given time instead.

perf samples user-space cycles. The frame pointers change the generated code, so do not
use a profiling run for comparisons of latency or CPU time.

If the system does not let you attach perf, set `PERF_SUDO=1`. Only the perf commands
then run through `sudo -n`, while the server and the load generator run as your user. By
default perf is called directly.

### What the load measures

All load commands use `-max-body=0`, so that large replies do not fill the capture files
or the memory of the generator. Vegeta still reads each reply to the end before it counts
the time. Its `bytes_in` counts only the bytes that it keeps, so zero there does not mean
that no data was sent. The scripts measure status codes and times. Check the contents of
the replies separately, before the load.

### Charts

```sh
uv run --locked tools/perf_harness/plot_perf.py --input <capture>/summary.json --output-dir <capture>/plots
```

Each trial in `summary.json` has the fields `backend`, `workload`, `repetition`,
`requested_rate` and `duration_seconds`, the JSON report of Vegeta in `vegeta`, and the
process samples in `process` (`cpu_percent_one_core`, `rss_kib_max`). Both backends must
have the same workloads, rates, durations and repetitions. The files `phobos/idle.json`
and `moonraker/idle.json` next to `summary.json` give `rss_kib_median` and
`cpu_percent_one_core`.

The script refuses missing or invalid measurements. It draws the lowest and highest value
of the trials as a range, and writes the SHA-256 of each input file next to the four PNG
files. It contains no old measurements and does not write to `docs/` by itself. Run it
with `uv run --locked`, so that it gets the matplotlib version of this project.

## On-printer method

`printer_bench.py` needs no packages, so it runs with the Python of the Moonraker on the
printer. The normal server must not run at the same time:

```sh
/etc/init.d/S90phobos stop
/root/moonraker-env/bin/python3 printer_bench.py --subscriptions \
  --phobos ./phobos --python /root/moonraker-env/bin/python3 \
  --moonraker /root/moonraker-env/moonraker/moonraker.py --klippy /tmp/uds \
  --make-seed /root/printer_data/database/moonraker-sql.db --out results --work work
/etc/init.d/S90phobos start
```

It takes about 14 minutes. Each trial starts a new process on port 7126, with a minimal
configuration and its own copy of the database. The server runs on CPU 1 and the load on
CPU 0. The requests only read, except for one database item in the copy. Before each load
the script checks that the printer is idle with all targets at zero and that 16 MiB of
memory are free, and stops if not. It refuses port 7125. The files with the results have
no job names, but the logs can have some.

If you measure another way, keep these rules.

Use the same copied inputs, rates, durations and collectors for each backend. Read the
user and system CPU ticks of the process before and after each trial and divide them by
the number of completed requests. When a run with a fixed rate falls behind, keep the
throughput that it really had. Record the available memory and swap of the board together
with the RSS. To protect the board that both services share, check that the production
service is ready and idle, and use a guard that stops the test. Stop only the process that
you started, by its PID.

Leave the update components out of the configuration of a private Moonraker if it must not
refresh over the network. `enable_auto_refresh: false` turns off the regular refresh but
not the first one. Keep the configuration, logs, sockets and database of the test apart
from production. The [report](../../docs/PERFORMANCE.md) has the comparison that was made
on Forge-X, and notes that the kernel there has perf events disabled.

## Helper checks

`timeout 90 bash tools/perf_harness/tests/smoke.sh` checks the setup, the paths of the
captures, that failures are reported and that the started processes are stopped. BSD and
macOS may not have `timeout`; use `gtimeout` from Homebrew coreutils there. The test
replaces the real commands with fakes and runs no load and no profiler with special
rights.

The Python tests are
`uv run --locked python -m pytest tools/perf_harness/tests --basetemp=.scratch/metrics-tests`.
