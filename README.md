[![The word phobos standing on the horizon of Mars. Behind it the moon Phobos crosses the Sun.](assets/banner.png)](https://maci0.github.io/phobos/)

# phobos

phobos is an API server for [Klipper](https://www.klipper3d.org/) 3D printers. It does the job of
[Moonraker](https://github.com/Arksine/moonraker) in one static binary, for printers with little
memory. Fluidd and Mainsail connect to it as they are, and the printer needs no Python for it.

The [website](https://maci0.github.io/phobos/) has a
[guided installation](https://maci0.github.io/phobos/install.html) and an
[API browser](https://maci0.github.io/phobos/api.html). The same installation steps are below, under
[Printer installation](#printer-installation), and the guides are listed under
[Documentation](#documentation).

## Does it run on your printer?

- FlashForge Adventurer 5M and 5M Pro (AD5M) with Forge-X: yes. phobos runs in production on a real
  Adventurer 5M.
- Adventurer 5M and 5M Pro with Z-Mod: only as a read-only trial beside Moonraker. The trial has not
  been run on that firmware yet.
- AD5X with Z-Mod: there is an experimental build. It has never run on the printer.
- Other Klipper hosts: there are static Linux builds for ARM and x86-64. Choose one
  [by CPU](docs/BUILDS.md) and check your firmware yourself.

## Why it is small

The picture above is to scale. The disc is Moonraker's idle memory on an Adventurer 5M, 36,608 KiB,
and the moon is phobos v0.15.0 with 6,096 KiB, [measured on 2026-12-26](docs/MEMORY.md). On a PC,
idle, it was 55,352 KiB against 6,088.

| On the Adventurer 5M | phobos v0.15.0 | Moonraker |
| --- | ---: | ---: |
| Memory when idle | 6,096 KiB | 36,608 KiB |
| Highest memory under load | 8,436 KiB | 37,340 KiB |
| CPU time for one `/server/info` | 0.37 ms | 6.28 ms |
| CPU time for one page of the print history | 5.83 ms | 21.2 ms |
| Slowest of 100 mixed requests (p99) | 8.69 ms | 24.9 ms |

[PERFORMANCE.md](docs/PERFORMANCE.md) has all workloads, and the one result in which Moonraker was
faster.

Moonraker is about 36,000 lines of Python on asyncio. phobos is written in Zig 0.17, links musl
statically and limits the size of its buffers, because its main target is a 32-bit ARM Cortex-A7.
The [API coverage table](docs/api/API_COVERAGE.md) lists where the two behave differently.

> Phobos is the larger and faster of Mars's two moons, and still only about 26 km long.

## Status

Latest release: [v0.15.1](docs/releases/v0.15.1.md).

An automatic check compares the names of the endpoints, JSON-RPC methods and notifications in phobos
with those of Moonraker `73e8d797660c`. It does not prove that they behave the same. The
[coverage table](docs/api/API_COVERAGE.md) and [TODO.md](TODO.md) list the known differences.

phobos has:

- the connection to Klipper, the SQLite database, and the HTTP and WebSocket interfaces
- MQTT 3.1, 3.1.1 and 5, Spoolman and RSS feeds
- GPIO buttons, PanelDue and extension agents
- all 14 of Moonraker's power device types, WLED and TD-1
- updates from Git, web and ZIP sources

Its limits:

- Rebooting or shutting down the host answers `ok` and does nothing.
- phobos never runs `apt` or `pip`. It does not include the runner that package updates need.
- The notifications `notify_sudo_alert` and `notify_cpu_throttled` are never sent.
- Full Jinja2, LDAP and Apprise are out of scope.

With `--compat forge-x`, phobos converts Forge-X uploads, starts prints with the stock print macros
and follows Forge-X's update behavior. Without it, the profile is `moonraker`. The built-in
[timelapse](docs/TIMELAPSE.md) and the support for Forge-X's Feather screen load from their own
configuration sections. [FORGE_X.md](docs/api/FORGE_X.md) lists what is implemented and which checks
on the printer are still open.

### Upgrading

From v0.11.0 or older, read the [upgrade notes](docs/releases/v0.12.0.md#upgrade-notes) first:

- An invalid option in an optional section now turns off only that component. Before, phobos did not
  start.
- When one power section has a missing or unknown `type`, phobos loads no power device at all.
- Git updates refuse a checkout with local changes.
- `channel: dev` no longer takes prereleases.
- After the upgrade, look at `failed_components` and `warnings` in `/server/info`.

From v0.10.0 or older, also:

- Power devices that were only simulated before report `error` until their section has
  `enable_native_driver: true`. Read [POWER_BUTTONS.md](docs/POWER_BUTTONS.md) first.
- The print time estimator does not run and is not downloaded unless you turn it on
  ([ANALYSIS.md](docs/ANALYSIS.md)).

## Printer installation

phobos is added to a printer that already has one of these firmwares. Klipper and the web interface
stay as they are. On Forge-X, [one command](#run-on-a-forge-x-printer) installs it. Choose the guide
for your firmware and model:

| Firmware and printer | Status | Guide |
| --- | --- | --- |
| Forge-X, AD5M / AD5M Pro | Production deployment and API service startup checked on a real AD5M | [Install and select phobos at boot](#run-on-a-forge-x-printer) |
| Z-Mod, AD5M / AD5M Pro | Experimental read-only trial; production compatibility incomplete | [Isolated Z-Mod trial](#try-on-a-z-mod-ad5m-printer) |
| Z-Mod, AD5X | Experimental MIPS build; hardware and production compatibility unverified | [Build the AD5X binary](#build-for-a-z-mod-ad5x) |

On other models, check the CPU, the kernel and the firmware yourself. The camera, parking and print
macro functions have the limits listed in the [Forge-X tracker](docs/api/FORGE_X.md).

### Download the AD5M binary

Both guides for the FlashForge Adventurer 5M and 5M Pro use the Cortex-A7 file
`phobos-v0.15.1-arm-linux-musleabihf`. For other Klipper hosts, find the file for your processor in
the [build guide](docs/BUILDS.md). SQLite is inside the file, and the printer needs neither a Zig
compiler nor Python for it. Timelapse videos need an installed FFmpeg; see
[timelapse](docs/TIMELAPSE.md).

Download and check the release on your computer. Then follow the guide for your firmware, which
copies it to the printer. Keep the files on persistent storage there: `/tmp` is a small RAM
filesystem on these printers.

```sh
mkdir -p ~/phobos-v0.15.1 &&
cd ~/phobos-v0.15.1 &&
curl -fLO https://github.com/maci0/phobos/releases/download/v0.15.1/phobos-v0.15.1-arm-linux-musleabihf &&
curl -fLO https://github.com/maci0/phobos/releases/download/v0.15.1/SHA256SUMS &&
grep '  phobos-v0.15.1-arm-linux-musleabihf$' SHA256SUMS | sha256sum --check -
```

macOS and BSD have no `sha256sum`. Use this as the last command there:

```sh
grep '  phobos-v0.15.1-arm-linux-musleabihf$' SHA256SUMS | shasum -a 256 --check -
```

`SHA256SUMS` comes from the same release as the binary, so this check only proves that the download
is not damaged. With the GitHub CLI `gh` you can also verify the build attestation of both files.
That signature ties them to the tagged CI build:

```sh
gh attestation verify phobos-v0.15.1-arm-linux-musleabihf --repo maci0/phobos
gh attestation verify SHA256SUMS --repo maci0/phobos
```

### Run on a Forge-X printer

One command on your computer installs the latest release, or updates an older phobos. Use the address
of your printer:

```sh
ssh root@192.168.0.150 "chroot /data/.mod/.forge-x curl -fsSL https://maci0.github.io/phobos/install.sh | sh"
```

[The script](site/install.sh) stops if the printer prints or heats, checks the SHA-256 of the
download, and saves the database and the old program in `/data/phobos-backup-<date>`. Then it starts
phobos, now and at every boot. If phobos does not answer, the old server comes back. With
`sh -s -- vX.Y.Z` in place of the last `sh` it installs that release, and with `sh -s -- --remove` it
goes back to Moonraker.

The rest of this section does the same by hand.

phobos runs with `--compat forge-x` inside the Forge-X chroot, the Linux system that Forge-X keeps in
`/data/.mod/.forge-x` on the printer. Forge-X's update scripts need Git and curl from that chroot for
their checks. A Forge-X update restarts the printer to apply the new checkout.

Go to the directory with the [verified download](#download-the-ad5m-binary) and copy the file to the
printer. Replace the SSH address with the address of your printer. If you installed the release ZIP
in `/data/phobos`, skip this copy and use `/data/phobos/phobos` as the executable in the commands
below.

```sh
cat phobos-v0.15.1-arm-linux-musleabihf | ssh root@192.168.0.150 \
  'test ! -e /data/phobos-v0.15.1 && cat > /data/phobos-v0.15.1.new && chmod 755 /data/phobos-v0.15.1.new && mv /data/phobos-v0.15.1.new /data/phobos-v0.15.1'
```

Wait until printing and calibration have finished and the heater targets are zero. Then stop the
server that runs now. Two servers cannot share port 7125, and phobos exits with `AddressInUse` while
another process listens there.

- On an unmodified Forge-X installation, stop only Moonraker:
  `chroot /data/.mod/.forge-x /opt/config/mod/.root/S65moonraker stop`.
- For an existing phobos installation, stop its supervisor, or send SIGTERM to the daemon after
  checking its PID, and wait for it to exit.

Check that nothing answers on the port any more. Do not use the `.root/forge-x restart` action for
this: it reboots the printer.

While the server is stopped, make a backup in a new directory on persistent storage. Copy these:

- the old executable and its launcher
- `moonraker-sql.db` and any `-wal` and `-shm` files beside it, from
  `/root/printer_data/database/` inside the chroot
- the configuration, which may contain passwords, so keep the backup private

Never run two servers on this database.

Start phobos from an SSH session on the printer:

```sh
chroot /data/.mod/.forge-x /data/phobos-v0.15.1 \
  --compat forge-x -d /root/printer_data
```

phobos loads `/root/printer_data/config/moonraker.conf` with its includes, opens
`/root/printer_data/database/moonraker-sql.db` and uses the host and port from the configuration.
Keep Forge-X's `[file_manager] file_system_observer: none`, because its kernel lacks inotify, and
keep the authorization settings. Fluidd keeps using phobos at `http://<printer-address>:7125`.

This command runs phobos in the foreground of your SSH session. Some installations use a launcher,
`/data/phobos-run.sh`, to run it in the background. Its content is:

```sh
#!/bin/sh
exec /data/phobos-v0.15.1 --compat forge-x -d /root/printer_data >> /data/logFiles/phobos.log 2>&1
```

To use it, stop the phobos that runs in the foreground, then start the launcher with
`nohup chroot /data/.mod/.forge-x /data/phobos-run.sh </dev/null >/data/phobos-start.log 2>&1 &`.
phobos then runs until the printer restarts. The [boot script](#start-phobos-at-boot) below starts it
at every boot.

Open `http://<printer-address>:7125/server/info`. It must show `klippy_state: "ready"`, no failed
components and no warnings.
Then look at the temperatures, the files and the console in Fluidd. The launcher and the boot script
below write the log to `/data/logFiles/phobos.log`. It has a line in Moonraker's format for every
HTTP request that is not answered with 200, 204, 206 or 304:
`404 GET /path (client[ via proxy]) [user] 1.23ms`. To see which version is installed, run the
executable with `-o json --version`.

#### Start phobos at boot

First turn on **Disable Moonraker** in the Forge-X settings. Newer versions call it **Moonraker API**:
choose `USER_DEFINED`. The setting takes effect at the next reboot.

When Forge-X starts, it runs the executable `S*` scripts in `/etc/init.d` of the chroot. In a shell
on the printer, outside the chroot, save the script below as
`/data/.mod/.forge-x/etc/init.d/S90phobos`. Create the directory if it is missing, and back up a
service script that is already there. Set `DAEMON` to your executable.

```sh
#!/bin/sh
PID_FILE=/run/phobos.pid
DAEMON=/data/phobos-v0.15.1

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

Make the script executable. When the old server is stopped and its port is free, start the service
over SSH and check `/server/info` again.

```sh
chmod 755 /data/.mod/.forge-x/etc/init.d/S90phobos
chroot /data/.mod/.forge-x /etc/init.d/S90phobos start
```

Always run the service commands through the chroot, because its `start-stop-daemon` has the `-O`
option for the log. The path of the executable contains the version, so change it in the boot script
and in a launcher of your own at every upgrade.

`stop` returns before phobos has exited, and `start` does nothing while the old process still runs, so
wait a moment between the two. Before it exits, phobos records the running job. That takes well under
a second, and up to five seconds more for each client that has stopped reading.

#### Roll back

1. Stop the service with `chroot /data/.mod/.forge-x /etc/init.d/S90phobos stop`. If you started
   phobos by hand, send SIGTERM to its process after checking the PID. Wait for it to exit.
2. Put the saved executable and the launcher or boot script back.
3. To return to Moonraker, move `S90phobos` out of `/etc/init.d` of the chroot and turn off
   **Disable Moonraker**, or set **Moonraker API** to `MOONRAKER`. That takes effect at the next reboot.
4. Start the previous server.

The database only has to go back if it is damaged. Stop both servers and save the current database
files first. Then restore the backup together with its own WAL and SHM files. The whole procedure is
in [Backup and restore](docs/BACKUP_RESTORE.md): the backup API, a restore on a new disk, and how to
verify a backup.

### Try on a Z-Mod AD5M printer

This guide sets up an isolated, read-only trial on an AD5M or AD5M Pro. It was worked out by
inspecting [Z-Mod 1.7.4](https://github.com/ghzserg/zmod/releases/tag/1.7.4) and has not been run on
a printer with Z-Mod. Z-Mod's chroot is `/data/.mod/.zmod` on the AD5M, according to its
[official instructions](https://wiki.zmod.link/Plugin/#example-installing-led_effect), and not
Forge-X's `.forge-x` directory. The AD5X has a different path and needs MIPS binaries, so do not
install an ARM file there.

phobos cannot take Moonraker's place on Z-Mod yet:

- Z-Mod starts a print with `_PRINT_FILE` or `_ZSDCARD_PRINT_FILE`, depending on its screen mode.
  phobos chooses differently.
- `--compat forge-x` does not implement Z-Mod's behavior, and there is no `--compat zmod` profile.
- Z-Mod's plugin, timelapse, update and service functions still have to be checked.
- phobos cannot load Python components written for Moonraker.

Wait until printing and calibration have finished and the heater targets are zero. Leave Z-Mod's
Moonraker running on 7125. The trial listens on port 7126 of the printer itself (loopback) and has
its own new database. Do not point it at `/root/printer_data` or the live database. Do not print,
move axes, heat, update firmware or switch the printer's power through the trial.

Do the [download and checksum step](#download-the-ad5m-binary) first. Then go to the directory with
the verified file and copy it with this command:

```sh
cat phobos-v0.15.1-arm-linux-musleabihf | ssh root@192.168.0.150 '
  set -eu
  case "$(uname -m)" in armv7l) ;; *) echo "AD5M ARMv7 required" >&2; exit 1 ;; esac
  trial=/data/.mod/.zmod/root/phobos-trial-v0.15.1
  test -x /data/.mod/.zmod/bin/sh
  test ! -e "$trial"
  mkdir -m 700 "$trial"
  cat > "$trial/phobos"
  chmod 700 "$trial/phobos"
'
```

Replace the SSH address with the address of your printer. Check the free disk space before you copy.
The file goes to the chroot on persistent storage and not to `/tmp`, which is a small RAM
filesystem. Then open an SSH session on the printer, write the private configuration and run the
trial in the foreground:

```sh
zmod_root=/data/.mod/.zmod
trial=/root/phobos-trial-v0.15.1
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
path: /root/phobos-trial-v0.15.1/database/moonraker-sql.db
CFG
chroot "$zmod_root" "$trial/phobos" --compat moonraker \
  -c "$trial/probe.cfg" -d "$trial"
```

Open a second terminal on your computer and send two requests over SSH. They only read, and the
printer needs `wget` for them:

```sh
ssh root@192.168.0.150 'wget -q -T 5 -O - http://127.0.0.1:7126/server/info'
ssh root@192.168.0.150 'wget -q -T 5 -O - "http://127.0.0.1:7126/printer/objects/query?print_stats=state&extruder=target&heater_bed=target"'
```

Check that Klippy is ready, that the status matches your normal web interface, and that there are no
failed components or warnings. Then press Ctrl+C in the terminal of the trial and wait for phobos to
exit. Make sure that 7126 no longer answers and that Moonraker still works on 7125. After that you
can delete the trial directory. The printer's configuration and database need no restore.

Do not copy the Forge-X boot script to Z-Mod. Z-Mod uses a different service path and does other
work at startup, including its SQLite setup. Its
[configuration guidance](https://wiki.zmod.link/FAQ/#configuration-storage) also warns that edits to
vendor or plugin files can break updates. Leave its boot service and live database alone until the
missing parts are implemented and verified.

### Build for a Z-Mod AD5X

The `ad5x-mipsel` profile is for little-endian MIPS32r5 with the o32 hard-float ABI, 64-bit FPU
registers and NaN2008. That matches the ELF ABI attributes of the AD5X executables in Z-Mod 1.7.4.
Build it from the current source with Zig 0.17.1:

```sh
scripts/build-release.sh --output .scratch/ad5x-build ad5x-mipsel
scripts/build-release.sh --verify-only --output .scratch/ad5x-build ad5x-mipsel
```

The result is `.scratch/ad5x-build/phobos-v0.15.1-mipsel-linux-musleabihf`, with `SHA256SUMS` and
`profiles.tsv`. Releases contain this profile too, as a binary and as a Moonraker ZIP package. The
[build guide](docs/BUILDS.md#ad5x-mips) has a direct Zig command and says what was verified.

phobos has never run on an AD5X. The missing print macros and integrations listed for Z-Mod above
apply here too. The chroot is `/usr/data/.mod/.zmod`, so the paths and the ARM download of the AD5M
trial do not fit. Leave the printer's Moonraker, its boot service and its live database as they are
until an isolated trial on a real AD5X has passed.

## Configuration

phobos reads one INI file in Moonraker's format. That is the file given with `-c <path>`, or else
`<data-path>/config/moonraker.conf` when `-d` names the data directory. Without either, it uses only
its built-in defaults. It takes no settings from environment variables.

The file wins over the defaults. An `[include ...]` line adds other files, and the later of two
values wins.

An invalid value has one of these effects:

- For an option that is checked, for example `[server] port`, `[authorization] force_logins`,
  `enable_api_key` or `login_timeout`, or `[database] backend`, phobos does not start. An option that
  is absent keeps its documented default.
- In the section of an optional component, for example `[mqtt]`, `[spoolman]` or `[power <name>]`,
  only that component or section is turned off. The log and `server.info` show a warning.
- An unknown option name is ignored, as in Moonraker, so check the spelling.

By default phobos listens on `127.0.0.1:7125`, which only programs on the same machine can reach, and
allows no CORS origins. [`examples/moonraker.conf.example`](examples/moonraker.conf.example) has every
common option with its default. Keep passwords out of this file and in the separate secrets file; see
[`docs/MQTT.md`](docs/MQTT.md).

### Trusted hostnames

`[authorization] trusted_clients` accepts IP addresses, CIDR ranges and exact hostnames. As in
Moonraker, an `[authorization]` section without this option trusts nobody. Add `127.0.0.1` if
programs on the same machine connect without credentials. Loopback is trusted by default only when
the whole section is missing.

phobos asks `getent hosts <IP>` for the canonical name of a client and compares it without regard to
case. Use hostnames only on networks where you control the resolver and the reverse records. When
the tool is missing, or the lookup fails or times out, the client is not trusted.

There can be 64 names. At most four lookups run at once, each with a deadline of five seconds, and 32
results are cached: a match for 84,000 seconds, a miss for 30 seconds. IP addresses and CIDR ranges
need no external command.

### Behind a reverse proxy

A proxy such as Caddy can put HTTPS in front of the web interface. If the interface loads but saving
fails with "Cross origin requests not allowed" (Fluidd: "Unable to upload"), phobos took the page for
another website. That happens when the interface and phobos have different names and `cors_domains`
does not name the interface. One of these settings is enough:

- In Caddy, send the name of the interface as `Host`:

  ```
  moonraker.example.com {
      reverse_proxy 192.168.0.2:7125 {
          header_up Host fluidd.example.com
      }
  }
  ```

- In `moonraker.conf` (on Forge-X `mod_data/user.moonraker.conf`), name the interface below an
  existing `*`, then restart phobos:

  ```ini
  [authorization]
  cors_domains:
    *
    https://fluidd.example.com
  ```

Since v0.15.1 neither is needed in these cases:

- The browser reaches the interface and phobos under one name, over HTTPS.
- `cors_domains` is `*`, as on Forge-X, and both are subdomains of one domain, over HTTPS.
- `cors_domains` is `*`, and the name of the interface ends in `.lan`, `.local`, `.home`, `.home.arpa`,
  `.internal` or `.localdomain`.

As in Moonraker, `*` also lets every website open a WebSocket. If `trusted_clients` trusts your
computer, such a website can send commands to the printer. To prevent that, name the interface
instead of `*`.

## Architecture

phobos uses `std.Io.net` on the `std.Io.Threaded` backend, the only standard I/O backend available on
32-bit ARM. The listener starts a task for each connection, and `std.http` handles HTTP and WebSocket
on those streams. All transports share one JSON-RPC dispatcher with a runtime method table.

The Core mutex serializes shared state and the sending of notifications. Blocking network and process
work runs outside Core, and concurrent reads use locks of their component.

The database is a vendored SQLite in Moonraker's `moonraker-sql.db` format. `[database] backend` can
select a file backend written in Zig instead. See [`DEVELOPMENT.md`](DEVELOPMENT.md).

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

## Build from source

You need Zig 0.17.1, and `uv` for the Python tools. The default build compiles SQLite 3.54.1 from
the verified amalgamation in `vendor/sqlite/`.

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

The build targets musl, because Zig 0.17 cannot link the system glibc on some hosts, the printer
included. Do not run a glibc `zig build`. The [build guide](docs/BUILDS.md) lists the files for
ARMv6, ARMv7 with its floating-point variants, Cortex-A7, AArch64, x86-64 and the AD5X (MIPS), with
their CPU requirements and what was verified.

## Tracking Moonraker

phobos follows Moonraker 73e8d79 (v0.11.0-11). The checkout in `vendor/moonraker` is not part of the
repository. After moving it to a newer version, run the drift check. It exits with 1 if the API
changed:

```sh
git clone https://github.com/Arksine/moonraker vendor/moonraker
git -C vendor/moonraker checkout 73e8d797660c
PYTHONPATH=tools uv run --locked \
  python -m api_scanner diff --source vendor/moonraker/moonraker --baseline api/api_surface.json
```

## Documentation

Guides for using phobos:

- [`docs/UPDATES.md`](docs/UPDATES.md): updating phobos, Forge-X and web clients, and going back.
- [`docs/POWER_BUTTONS.md`](docs/POWER_BUTTONS.md): power devices, HTTP templates and GPIO buttons.
- [`docs/TIMELAPSE.md`](docs/TIMELAPSE.md): timelapse videos on Forge-X.
- [`docs/MQTT.md`](docs/MQTT.md): protocols, credentials, QoS and Klippy status topics.
- [`docs/FILE_MANAGEMENT.md`](docs/FILE_MANAGEMENT.md): uploads, thumbnails, metadata and archives.
- [`docs/ANALYSIS.md`](docs/ANALYSIS.md): the optional print time estimator.
- [`docs/BACKUP_RESTORE.md`](docs/BACKUP_RESTORE.md): database backup, restore and verification.
- [`docs/MACHINE.md`](docs/MACHINE.md): services, USB, video and CAN devices.
- [`docs/BUILDS.md`](docs/BUILDS.md): the Linux builds and which one fits a host.

Measurements and comparison with Moonraker:

- [`docs/MEMORY.md`](docs/MEMORY.md), [`docs/PERFORMANCE.md`](docs/PERFORMANCE.md): measurements and
  how to reproduce them.
- [`docs/api/API_SURFACE.md`](docs/api/API_SURFACE.md): the Moonraker API that phobos must match.
- [`docs/api/COVERAGE_HEATMAP.md`](docs/api/COVERAGE_HEATMAP.md): how coverage is counted and what it
  does not prove.
- [`docs/TEST_RUN_FINDINGS.md`](docs/TEST_RUN_FINDINGS.md): why Moonraker's own test suite cannot
  prove parity.
- [`docs/TEST_COVERAGE.md`](docs/TEST_COVERAGE.md): what Moonraker's Python tests cover.

For work on phobos itself:

- [`DEVELOPMENT.md`](DEVELOPMENT.md): building, testing and adding a component.
- [`TODO.md`](TODO.md): what is implemented, what differs and what is open.
- [`docs/CI.md`](docs/CI.md): automated tests, builds and releases from tags.
- [`docs/STDLIB.md`](docs/STDLIB.md): the Zig 0.17 std APIs in use and where local code remains.
- [`docs/THREAT_MODEL.md`](docs/THREAT_MODEL.md): what is trusted, what is exposed and what protects it.
- [`docs/SITE.md`](docs/SITE.md): the website, its pages and how to build it.
- [`docs/BRAND.md`](docs/BRAND.md): the mark, colors and type, and how to redraw them.
- [`docs/PROVENANCE.md`](docs/PROVENANCE.md): the record of every change, with its reason and evidence.

## License

[GPL-3.0-only](LICENSE), like Moonraker. SQLite is in the public domain.

Report security problems privately, as described in [SECURITY.md](SECURITY.md).
