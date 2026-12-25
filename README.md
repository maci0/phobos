[![The word phobos standing on the horizon of Mars. Behind it the moon Phobos crosses the Sun.](assets/banner.png)](https://maci0.github.io/phobos/)

# phobos

phobos is an API server for [Klipper](https://www.klipper3d.org/) 3D printers. It does the job of
[Moonraker](https://github.com/Arksine/moonraker) in one static binary, for printers with little
memory. Fluidd and Mainsail connect to it as they are, and the printer needs no Python for it.

- **Website:** <https://maci0.github.io/phobos/>
- **Install:** [guides by printer and firmware](#printer-installation)
- **API browser:** <https://maci0.github.io/phobos/api.html>
- **Documentation:** [list of guides](#documentation)

**Does it run on your printer?**

- **FlashForge Adventurer 5M and 5M Pro with Forge-X:** yes. It runs in production on a real
  Adventurer 5M.
- **Adventurer 5M and 5M Pro with Z-Mod:** as a read-only trial beside Moonraker, not yet run on
  that firmware.
- **AD5X with Z-Mod:** there is an experimental build that has never run on the hardware.
- **Other Klipper hosts:** there are static Linux builds for ARM and x86-64. Choose one
  [by CPU](docs/BUILDS.md) and check your firmware yourself.

The picture is to scale. The disc is Moonraker's idle memory on an Adventurer 5M, 37,536 KiB, and
the moon is phobos v0.2.3 with 4,512 KiB, [measured on 2026-10-23](docs/MEMORY.md). Later releases
do more and were not measured the same way.

phobos is written in Zig 0.17, links musl statically and bounds its buffers for 32-bit ARM Cortex-A7
hosts. Moonraker is about 36,000 lines of Python on asyncio. The
[API coverage table](docs/api/API_COVERAGE.md) lists where the two behave differently.

> Phobos is the larger and faster of Mars's two moons, and still only about 26 km long.

## Status

Latest release: [v0.13.2](docs/releases/v0.13.2.md).

**API.** The coverage gate checks registered endpoint paths, JSON-RPC methods and notifications
against Moonraker `73e8d797660c`. It does not prove that they behave the same: see
[API_COVERAGE.md](docs/api/API_COVERAGE.md) and [TODO.md](TODO.md).

**Implemented:**

- Klippy bridge, SQLite persistence, HTTP and WebSocket transports
- MQTT 3.1, 3.1.1 and 5, Spoolman, RSS feeds
- GPIO buttons, PanelDue, extension agents
- All 14 upstream power types, WLED, TD-1
- Git, Web and ZIP updates

**Limits:**

- Host reboot and shutdown return `ok` and do nothing.
- Package execution requires an injected runner.
- Full Jinja2, LDAP and Apprise are out of scope.

**Forge-X.** `--compat forge-x` turns on Forge-X upload conversion, stock print macros and update
behavior. The default profile is `moonraker`. Native [timelapse](docs/TIMELAPSE.md) and Feather load
from their config sections. See [FORGE_X.md](docs/api/FORGE_X.md).

**Measurements.** Archived benchmarks of v0.2.3 against Moonraker, 2026-10-23:
[MEMORY.md](docs/MEMORY.md) and [PERFORMANCE.md](docs/PERFORMANCE.md).

### Upgrading

From v0.11.0 or older, read the [upgrade notes](docs/releases/v0.12.0.md#upgrade-notes):

- An invalid option in an optional section turns off only that component. It no longer aborts startup.
- A missing or unknown power `type` turns off all power devices.
- Git updates refuse dirty checkouts.
- `channel: dev` excludes prereleases.
- After the upgrade, check `failed_components` and `warnings` in `/server/info`.

From v0.10.0 or older, also:

- Power devices that were simulated before report `error` until you enable them explicitly
  ([POWER_BUTTONS.md](docs/POWER_BUTTONS.md)).
- Estimator execution and downloads are off by default ([ANALYSIS.md](docs/ANALYSIS.md)).

### Trusted hostnames

`[authorization] trusted_clients` accepts exact hostnames alongside IP/CIDR entries (a domain-only list replaces default loopback, so include `127.0.0.1` explicitly if needed). Matches canonical name from `getent hosts <IP>` case-insensitively; use only with trusted resolvers/reverse DNS. Missing tool/error/timeout grants no trust. Limits: 4 concurrent lookups (5 s deadline), 64 names, 32 cached results (84,000 s hit / 30 s miss TTL). IP/CIDR checks need no external command.

## Architecture

Uses `std.Io.net` on `std.Io.Threaded` (task per connection) and `std.http` for HTTP/WS. All transports share one JSON-RPC dispatcher and runtime method table. The Core mutex serializes shared state and notification fan-out; blocking network/process work runs off Core. Storage defaults to vendored SQLite (`moonraker-sql.db`); `[database] backend` also supports pure-Zig JSON files. Details: [`DEVELOPMENT.md`](DEVELOPMENT.md).

## Repository layout

```
build.zig                 build graph (musl by default, cross-target options)
src/
  main.zig                entry point, --dump-api, schema
  app.zig                 App: wires components; registerAll() registers methods
  jsonrpc.zig             JSON-RPC 2.0 dispatcher and error codes
  transport/http.zig      HTTP/REST and /server/jsonrpc over std.http
  transport/ws.zig        WebSocket transport over std.http
  transport/listener.zig  std.Io.Threaded listener and accept loop
  server/                 serialized core, connections, notify bus, registry,
                          core methods (server.info, server.config)
  config/                 confighelper-compatible parser
  store/                  DataStore interface, SQLite and atomic-rename file backends
  components/             one module per Moonraker component
  oracle/                 in-process response-key and error-code checks
  testutil/               TestServer, HTTP and WebSocket test clients
vendor/sqlite/            pinned SQLite amalgamation
vendor/moonraker/         gitignored Moonraker reference checkout
api/api_surface.json      generated Moonraker API baseline
conformance/              golden captures, normalization and replay against Moonraker
tools/api_scanner/        Moonraker API extractor, drift and coverage checks
tools/client_api_scanner/ client call scanner (Mainsail, Fluidd, KlipperScreen, GuppyScreen, HelixScreen)
tools/perf_harness/       phobos vs Moonraker load tests and profiling
scripts/                  release matrix and memory measurement
docs/                     API surface, coverage, memory, performance, release notes
TODO.md                   status and remaining work
```

## Quick start

Requires Zig 0.17.1, plus `uv` for the Python tooling. The default build compiles
SQLite 3.54.1 from the verified amalgamation in `vendor/sqlite/`.

```sh
# Test suite (musl-static by default)
scripts/test.sh Debug

# Print the API surface phobos registers (own prefix: a bare build into
# zig-out would overwrite a ReleaseFast binary you launch from there)
zig build --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug --prefix .scratch/api-dump && .scratch/api-dump/bin/phobos --data-path "$PWD/.scratch/api-dump-data" --dump-api | less
.scratch/api-dump/bin/phobos schema

# API coverage against the Moonraker baseline (exit 0: every name is registered)
tools/coverage.sh

# Everything CI's checks job runs, locally (see CONTRIBUTING.md)
scripts/check.sh

# Static binary for the Cortex-A7 target (own prefix, zig-out unchanged)
zig build --seed=0 --cache-dir .scratch/zig-cache -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7 -Doptimize=ReleaseFast --prefix .scratch/cortex-a7

# Build and validate the Linux release matrix in isolated scratch prefixes
scripts/build-release.sh
```

Some hosts, the deploy target included, cannot link their system glibc with Zig 0.17, so
the build targets musl. Do not run a glibc `zig build`.
The [build guide](docs/BUILDS.md) lists ARMv6, ARMv7 floating-point variants,
Cortex-A7, AArch64, x86-64 and AD5X MIPS assets, their CPU requirements and verification scope.

## Printer installation

Start with an existing firmware installation and keep its Klipper and web UI.
Choose the guide for your firmware and model:

| Firmware and printer | Status | Guide |
| --- | --- | --- |
| Forge-X, AD5M / AD5M Pro | Production deployment and API service startup checked on a real AD5M | [Install and select phobos at boot](#run-on-a-forge-x-printer) |
| Z-Mod, AD5M / AD5M Pro | Experimental read-only trial; production compatibility incomplete | [Isolated Z-Mod trial](#try-on-a-z-mod-ad5m-printer) |
| Z-Mod, AD5X | Experimental MIPS build; hardware and production compatibility unverified | [Build the AD5X binary](#build-for-a-z-mod-ad5x) |

Other models need their CPU/kernel and firmware integration checked separately.
Native camera/parking/print-macro workflows retain the limits in the
[Forge-X tracker](docs/api/FORGE_X.md).

### Download the AD5M binary

For the FlashForge Adventurer 5M/5M Pro in either guide, use the Cortex-A7
asset `phobos-v0.13.2-arm-linux-musleabihf`. Other Klipper hosts should select
their architecture from the [build guide](docs/BUILDS.md). The binary includes
SQLite and needs no Zig compiler or Python runtime on the printer. Native
timelapse rendering needs an installed FFmpeg; see [timelapse](docs/TIMELAPSE.md).

Download and verify the release on your computer, then follow your firmware's
transfer instructions below. Keep files on persistent storage; `/tmp` is a
small RAM filesystem on these printers.

```sh
mkdir -p .scratch/install-v0.13.2 &&
cd .scratch/install-v0.13.2 &&
curl -fLO https://github.com/maci0/phobos/releases/download/v0.13.2/phobos-v0.13.2-arm-linux-musleabihf &&
curl -fLO https://github.com/maci0/phobos/releases/download/v0.13.2/SHA256SUMS &&
grep '  phobos-v0.13.2-arm-linux-musleabihf$' SHA256SUMS | sha256sum --check -
```

macOS and BSD have no `sha256sum`. Use this as the last command there:

```sh
grep '  phobos-v0.13.2-arm-linux-musleabihf$' SHA256SUMS | shasum -a 256 --check -
```

`SHA256SUMS` comes from the same release as the binary, so the check above
only proves the download was not corrupted in transit. When `gh` is
available, also verify the build attestation for both files against the
repository; that is the signature that ties them to the tagged CI build:

```sh
gh attestation verify phobos-v0.13.2-arm-linux-musleabihf --repo maci0/phobos
gh attestation verify SHA256SUMS --repo maci0/phobos
```

### Run on a Forge-X printer

Run Phobos inside the Forge-X chroot with `--compat forge-x`. The updater's
service scripts use the chroot's Git and curl for verification. A Forge-X
update restarts the printer to apply the new checkout.

From the directory containing the [verified download](#download-the-ad5m-binary),
copy it to the printer. Replace the example SSH address with your printer's
address. If you installed the release ZIP in `/data/phobos`, use
`/data/phobos/phobos` as the executable in the commands below.

```sh
cat phobos-v0.13.2-arm-linux-musleabihf | ssh root@192.168.0.150 \
  'test ! -e /data/phobos-v0.13.2 && cat > /data/phobos-v0.13.2.new && chmod 755 /data/phobos-v0.13.2.new && mv /data/phobos-v0.13.2.new /data/phobos-v0.13.2'
```

Wait until printing and calibration finish and heater targets are zero. Stop
the existing API daemon before using port 7125 or its database; phobos exits
with `AddressInUse` while another process listens on its port. On an unmodified
Forge-X installation, stop only Moonraker with
`chroot /data/.mod/.forge-x /opt/config/mod/.root/S65moonraker stop`.
For an existing phobos installation, stop its supervisor or send SIGTERM to its
verified daemon PID and wait for it to exit. Confirm the old listener has stopped.
The `.root/forge-x restart` action reboots the printer.

With the API daemon stopped, preserve its executable and launcher, and copy
`moonraker-sql.db` plus any `-wal` and `-shm` files from
`/root/printer_data/database/` inside the chroot to a new backup directory on
persistent storage. Keep the configuration backup private because it may
contain credentials. Do not run two daemons against this database.

Run phobos from an SSH session on the printer:

```sh
chroot /data/.mod/.forge-x /data/phobos-v0.13.2 \
  --compat forge-x -d /root/printer_data
```

This loads `/root/printer_data/config/moonraker.conf`, follows its includes,
opens `/root/printer_data/database/moonraker-sql.db` and uses the configured
host and port. Preserve Forge-X's `[file_manager] file_system_observer: none`:
its kernel lacks inotify. Keep the existing authorization settings. Fluidd
continues to use `http://<printer-address>:7125`.

For the existing `/data/phobos-run.sh` installation, its launcher body is:

```sh
#!/bin/sh
exec /data/phobos-v0.13.2 --compat forge-x -d /root/printer_data >> /data/logFiles/phobos.log 2>&1
```

Run that launcher with
`nohup chroot /data/.mod/.forge-x /data/phobos-run.sh </dev/null >/data/phobos-start.log 2>&1 &`
after stopping the foreground instance. This starts Phobos for the current boot.
Check `/server/info` for `klippy_state: "ready"`, no failed components and no
warnings, then check Fluidd's temperatures, files and console. Logs are in
`/data/logFiles/phobos.log`; `-o json --version` reports the package version.
Each HTTP request that does not answer 200, 204, 206 or 304 logs Moonraker's
access line, `404 GET /path (client[ via proxy]) [user] 1.23ms`.

#### Start Phobos at boot

Turn on **Disable Moonraker** in Forge-X settings before enabling the Phobos
boot service. The setting takes effect on reboot. Forge-X runs executable
`S*` scripts in the chroot's `/etc/init.d` when it starts. Save this script as
`/data/.mod/.forge-x/etc/init.d/S90phobos` from the printer's host shell.
Create the directory if needed. Back up any existing service script and set
`DAEMON` to your installed executable.

```sh
#!/bin/sh
PID_FILE=/run/phobos.pid
DAEMON=/data/phobos-v0.13.2

case "$1" in
  start)
    /usr/sbin/start-stop-daemon -S -o -b -m -p "$PID_FILE" -x "$DAEMON" \
      -O /data/logFiles/phobos.log -- --compat forge-x -d /root/printer_data
    ;;
  stop)
    /usr/sbin/start-stop-daemon -K -o -p "$PID_FILE" -x "$DAEMON" || exit 1
    rm -f "$PID_FILE"
    ;;
  *) exit 1 ;;
esac
```

Make the script executable. With the existing API daemon stopped and its
listener closed, start the service from SSH and check `/server/info` again.

```sh
chmod 755 /data/.mod/.forge-x/etc/init.d/S90phobos
chroot /data/.mod/.forge-x /etc/init.d/S90phobos start
```

Use the chroot for service commands. Its `start-stop-daemon` supports the
`-O` log option. A versioned executable path needs to be updated in the
boot script and any manual launcher on each Phobos upgrade.

`stop` returns before the daemon has exited, and `start` does nothing while it
still runs. The daemon first records the running job, which takes well under a
second unless a client has stopped reading; each such client can add five seconds.

#### Roll back

Stop the Phobos service with
`chroot /data/.mod/.forge-x /etc/init.d/S90phobos stop`, or send SIGTERM to
the verified PID of a manually started daemon. Wait for it to exit, restore
the saved executable and launcher or boot script, then start the previous API
daemon. To return to Moonraker, move `S90phobos` out of the chroot's
`/etc/init.d` and turn off **Disable Moonraker**.

If database rollback is needed, first preserve the current database files,
then restore the backup and its matching WAL/SHM files together while both
API daemons are stopped. See [Backup and restore](docs/BACKUP_RESTORE.md)
for the full procedure (API backup/restore, bare-metal steps, and
verification).

### Try on a Z-Mod AD5M printer

This is an isolated read-only installation for **AD5M / AD5M Pro**, based on
inspection of [Z-Mod 1.7.4](https://github.com/ghzserg/zmod/releases/tag/1.7.4).
It has not been run on Z-Mod hardware. The [official chroot instructions](https://wiki.zmod.link/Plugin/#example-installing-led_effect)
use `/data/.mod/.zmod` on AD5M, rather than Forge-X's `.forge-x` directory.
AD5X uses a different path and MIPS binaries; do not install an ARM asset there.

Production replacement is not supported yet. Z-Mod selects `_PRINT_FILE` or
`_ZSDCARD_PRINT_FILE` according to its screen mode; phobos has different
print-start selection. `--compat forge-x` does not implement Z-Mod behavior,
and there is no `--compat zmod` profile. Its plugin, timelapse, update and
service integrations also need separate validation. Existing in-process
Moonraker Python components cannot be loaded by phobos.

Wait for printing/calibration to finish and heater targets to reach zero. Keep
Z-Mod's Moonraker running on 7125. The trial uses loopback 7126 and a new private
database; do not point it at `/root/printer_data` or the live database. Do not
start a print, move axes, heat, update firmware or use printer power actions
through the trial.

Complete the shared [download and checksum step](#download-the-ad5m-binary).
From the directory containing that verified file, use this Z-Mod transfer
command:

```sh
cat phobos-v0.13.2-arm-linux-musleabihf | ssh root@192.168.0.150 '
  set -eu
  case "$(uname -m)" in armv7l) ;; *) echo "AD5M ARMv7 required" >&2; exit 1 ;; esac
  trial=/data/.mod/.zmod/root/phobos-trial-v0.13.2
  test -x /data/.mod/.zmod/bin/sh
  test ! -e "$trial"
  mkdir -m 700 "$trial"
  cat > "$trial/phobos"
  chmod 700 "$trial/phobos"
'
```

Replace the SSH address with your printer's address. Check free disk space
first; this uses persistent chroot storage rather than the printer's small
`/tmp` RAM filesystem. In an SSH session on the printer, create the private
configuration and run the trial in the foreground:

```sh
zmod_root=/data/.mod/.zmod
trial=/root/phobos-trial-v0.13.2
cat > "$zmod_root$trial/probe.cfg" <<'CFG'
[server]
host: 127.0.0.1
port: 7126
klippy_uds_address: /tmp/uds

[file_manager]
file_system_observer: none

[authorization]
trusted_clients: 127.0.0.1

[database]
path: /root/phobos-trial-v0.13.2/database/moonraker-sql.db
CFG
chroot "$zmod_root" "$trial/phobos" --compat moonraker \
  -c "$trial/probe.cfg" -d "$trial"
```

From a second terminal on your computer, make read-only requests through SSH
(the printer needs `wget`):

```sh
ssh root@192.168.0.150 'wget -q -T 5 -O - http://127.0.0.1:7126/server/info'
ssh root@192.168.0.150 'wget -q -T 5 -O - "http://127.0.0.1:7126/printer/objects/query?print_stats=state&extruder=target&heater_bed=target"'
```

Check that Klippy is ready, the status matches the production UI, and there are
no failed components or warnings. Stop with Ctrl+C in the foreground session
and wait for phobos to exit. Confirm 7126 no longer responds and production
Moonraker still works on 7125. The private trial directory can then be removed;
no production configuration or database restore is needed.

Do not copy the Forge-X boot-service edit to Z-Mod. Its service path and startup
work differ, including SQLite setup. Z-Mod's [configuration guidance](https://wiki.zmod.link/FAQ/#configuration-storage)
also warns that edits to vendor/plugin files can break updates. Keep its boot
service and live database untouched until the missing compatibility work is
implemented and verified.

### Build for a Z-Mod AD5X

The `ad5x-mipsel` profile targets little-endian MIPS32r5 with the o32 hard-float
ABI, 64-bit FPU registers and NaN2008. These requirements match the ELF ABI
attributes of Z-Mod 1.7.4's AD5X executables. Build from the current source with
Zig 0.17.1:

```sh
scripts/build-release.sh --output .scratch/ad5x-build ad5x-mipsel
scripts/build-release.sh --verify-only --output .scratch/ad5x-build ad5x-mipsel
```

The output is `.scratch/ad5x-build/phobos-v0.13.2-mipsel-linux-musleabihf`, with
`SHA256SUMS` and `profiles.tsv`. CI and release packaging include this profile,
with both raw binary and Moonraker ZIP packages. See the [build guide](docs/BUILDS.md#ad5x-mips)
for a direct Zig command and verification limits.

No AD5X hardware run has been performed. The Z-Mod print-macro and integration
gaps above still apply. Its chroot is `/usr/data/.mod/.zmod`, so the AD5M trial
paths and ARM download commands do not apply. Keep its production Moonraker,
boot service and live database unchanged until an isolated hardware trial passes.

## Tracking Moonraker

phobos tracks Moonraker 73e8d79 (v0.11.0-11), checked out in `vendor/moonraker` (gitignored). After
bumping that checkout, the drift check exits 1 if the API changed:

```sh
git clone https://github.com/Arksine/moonraker vendor/moonraker
git -C vendor/moonraker checkout 73e8d797660c
PYTHONPATH=tools uv run --locked \
  python -m api_scanner diff --source vendor/moonraker/moonraker --baseline api/api_surface.json
```

## Configuration

Phobos loads one Moonraker-style INI file: `-c <path>`, else
`<data-path>/config/moonraker.conf` (with `-d`), else no file and built-in
defaults only. There is no environment-variable configuration surface.
Precedence is file (including `[include ...]`, later writes win) over
built-in defaults. A present-but-invalid value for a validated key (for
example `[server] port`, `[authorization] force_logins`/`enable_api_key`/
`login_timeout`, `[database] backend`) fails startup; an absent key keeps
its documented default. In the section of an optional component, for example
`[mqtt]`, `[spoolman]` or `[power <name>]`, it turns off only that component or
section, with a warning in the log and in `server.info`. Unknown keys are ignored (Moonraker parity), so
check spelling. Defaults bind loopback `127.0.0.1:7125` with no CORS
origins; see [`examples/moonraker.conf.example`](examples/moonraker.conf.example)
for every common key and its default, and keep secrets in the separate
secrets file (see [`docs/MQTT.md`](docs/MQTT.md)), never in this config.

## Documentation

History: [`docs/PROVENANCE.md`](docs/PROVENANCE.md).

- [`TODO.md`](TODO.md): implemented work and remaining behavior limits.
- [`DEVELOPMENT.md`](DEVELOPMENT.md): building, testing, adding a component.
- [`docs/BUILDS.md`](docs/BUILDS.md): static Linux release profiles and host selection.
- [`docs/CI.md`](docs/CI.md): automated tests, native/cross builds and tag-based releases.
- [`docs/api/API_SURFACE.md`](docs/api/API_SURFACE.md): the Moonraker API phobos must match.
- [`docs/api/COVERAGE_HEATMAP.md`](docs/api/COVERAGE_HEATMAP.md): coverage method and verification limits.
- [`docs/MEMORY.md`](docs/MEMORY.md), [`docs/PERFORMANCE.md`](docs/PERFORMANCE.md): measurements and how to reproduce them.
- [`docs/STDLIB.md`](docs/STDLIB.md): Zig 0.17 std APIs in use and where local code remains.
- [`docs/FILE_MANAGEMENT.md`](docs/FILE_MANAGEMENT.md): file and thumbnail contracts.
- [`docs/MACHINE.md`](docs/MACHINE.md): service providers and peripheral queries.
- [`docs/UPDATES.md`](docs/UPDATES.md): managed services, release installation and rollback.
- [`docs/MQTT.md`](docs/MQTT.md): protocols, credentials, QoS and Klippy status topics.
- [`docs/POWER_BUTTONS.md`](docs/POWER_BUTTONS.md): power hooks, HTTP templates and GPIO buttons.
- [`docs/ANALYSIS.md`](docs/ANALYSIS.md): optional estimator execution, ownership and file safety.
- [`docs/BACKUP_RESTORE.md`](docs/BACKUP_RESTORE.md): database backup, restore and verification.
- [`docs/TEST_RUN_FINDINGS.md`](docs/TEST_RUN_FINDINGS.md): why Moonraker's own test suite cannot be the parity oracle.
- [`docs/TEST_COVERAGE.md`](docs/TEST_COVERAGE.md): Moonraker's Python test coverage.
- [`docs/THREAT_MODEL.md`](docs/THREAT_MODEL.md): trusted boundaries, exposure and mitigations.
- [`docs/SITE.md`](docs/SITE.md): the website, its pages and how to build it.
- [`docs/BRAND.md`](docs/BRAND.md): the mark, colours and type, and how to redraw them.

## License

[GPL-3.0-only](LICENSE), matching Moonraker. SQLite is public domain.

For private vulnerability reports, see [SECURITY.md](SECURITY.md).
