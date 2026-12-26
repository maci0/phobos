[![The word phobos standing on the horizon of Mars. Behind it the moon Phobos crosses the Sun.](assets/banner.png)](https://maci0.github.io/phobos/)

# phobos

Static single-binary [Klipper](https://www.klipper3d.org/) API server implementing [Moonraker](https://github.com/Arksine/moonraker) for low-memory printers. Fluidd and Mainsail connect directly; no Python required on the printer.

[Website](https://maci0.github.io/phobos/): [guided install](https://maci0.github.io/phobos/install.html) and [API browser](https://maci0.github.io/phobos/api.html). Local guides: [Printer installation](#printer-installation), [Documentation](#documentation).

## Does it run on your printer?

- **FlashForge Adventurer 5M / 5M Pro (AD5M) with Forge-X**: yes; runs in production on a real AD5M.
- **AD5M / 5M Pro with Z-Mod**: isolated read-only trial beside Moonraker only (not yet run on Z-Mod).
- **AD5X with Z-Mod**: experimental MIPS build (never run on hardware).
- **Other Klipper hosts**: static Linux ARM/x86-64 builds; pick [by CPU](docs/BUILDS.md) and verify firmware compatibility yourself.

## Why it is small

The banner above is to scale: disc = Moonraker idle memory on AD5M (28,064 KiB, plus 3,928 KiB swapped out), moon = phobos v0.16.0 (`db176e8`, 4,088 KiB, 0 KiB swap), [measured 2026-12-26](docs/MEMORY.md). PC idle: 55,592 KiB vs 4,904 KiB.

| On the Adventurer 5M | phobos v0.16.0 | Moonraker |
| --- | ---: | ---: |
| Idle memory | 4,088 KiB | 28,064 KiB (+3,928 KiB swap) |
| Peak memory under load | 8,868 KiB | 32,828 KiB (+5,408 KiB swap) |
| CPU time per `/server/info` | 0.37 ms | 6.22 ms |
| CPU time per print-history page | 3.92 ms | 21.3 ms |
| Mixed-request p99 latency | 6.85 ms | 24.8 ms |
| 280-object WS subscribe (CPU / post-snapshot) | 35.2 ms / 111 ms | 72.9 ms / 122 ms |

All workloads and spreads (phobos leads every workload on printer and PC): [PERFORMANCE.md](docs/PERFORMANCE.md).

Moonraker is ~36,000 lines of Python/asyncio; phobos is Zig 0.17, statically linked with musl and bounded buffers for 32-bit ARM Cortex-A7. Behavioral differences: [API coverage table](docs/api/API_COVERAGE.md).

> Phobos is the larger and faster of Mars's two moons, and still only about 26 km long.

## Status

Latest release: [v0.16.0](docs/releases/v0.16.0.md).

Automated checks match registered endpoint, JSON-RPC method, and notification names against Moonraker `73e8d797660c` (does not prove behavioral parity; known differences in [coverage table](docs/api/API_COVERAGE.md) and [TODO.md](TODO.md)).

Implemented:
- Klipper bridge, SQLite database, HTTP and WebSocket transports
- MQTT 3.1/3.1.1/5, Spoolman, RSS feeds
- GPIO buttons, PanelDue, extension agents
- All 14 Moonraker power device types, WLED, TD-1
- Git, web, and ZIP updates

Deliberate limits:
- Host reboot/shutdown return `ok` as no-ops.
- Never runs `apt` or `pip` (no package-update runner included).
- `notify_sudo_alert` and `notify_cpu_throttled` are never emitted.
- Full Jinja2, LDAP, and Apprise are out of scope.

`--compat forge-x` enables Forge-X upload conversion, stock print macros, and Forge-X update behavior (default profile: `moonraker`). Built-in [timelapse](docs/TIMELAPSE.md) and Forge-X Feather support load from their own config sections. Status and open hardware checks: [FORGE_X.md](docs/api/FORGE_X.md).

### Upgrading

From v0.11.0 or older ([upgrade notes](docs/releases/v0.12.0.md#upgrade-notes)):
- Invalid options in optional sections now disable only that component (previously blocked startup).
- Any power section with missing/unknown `type` disables all power devices.
- Git updates refuse dirty checkouts.
- `channel: dev` excludes prereleases.
- Inspect `failed_components` and `warnings` in `/server/info` after upgrading.

From v0.10.0 or older, also:
- Previously simulated power devices report `error` until `enable_native_driver: true` is set ([POWER_BUTTONS.md](docs/POWER_BUTTONS.md)).
- Print-time estimator is off and not downloaded unless enabled ([ANALYSIS.md](docs/ANALYSIS.md)).

## Printer installation

Installs alongside existing Klipper and web UIs. On Forge-X, [one command](#run-on-a-forge-x-printer) installs it.

| Firmware and printer | Status | Guide |
| --- | --- | --- |
| Forge-X, AD5M / AD5M Pro | Production deployment and boot startup verified on real AD5M | [Install and select phobos at boot](#run-on-a-forge-x-printer) |
| Z-Mod, AD5M / AD5M Pro | Experimental read-only trial; production compatibility incomplete | [Isolated Z-Mod trial](#try-on-a-z-mod-ad5m-printer) |
| Z-Mod, AD5X | Experimental MIPS build; hardware and production compatibility unverified | [Build the AD5X binary](#build-for-a-z-mod-ad5x) |

On other models, verify CPU, kernel, and firmware yourself. Camera, parking, and print-macro limits: [Forge-X tracker](docs/api/FORGE_X.md).

### Download the AD5M binary

AD5M / 5M Pro guides use Cortex-A7 `phobos-v0.16.0-arm-linux-musleabihf` (other CPUs: [BUILDS.md](docs/BUILDS.md)). SQLite is bundled; neither Zig nor Python is needed on the printer. Timelapse requires FFmpeg ([TIMELAPSE.md](docs/TIMELAPSE.md)).

Download and verify on your workstation, then copy to persistent storage on the printer (`/tmp` is a small RAM filesystem):

```sh
mkdir -p ~/phobos-v0.16.0 &&
cd ~/phobos-v0.16.0 &&
curl -fLO https://github.com/maci0/phobos/releases/download/v0.16.0/phobos-v0.16.0-arm-linux-musleabihf &&
curl -fLO https://github.com/maci0/phobos/releases/download/v0.16.0/SHA256SUMS &&
grep '  phobos-v0.16.0-arm-linux-musleabihf$' SHA256SUMS | sha256sum --check -
```

macOS/BSD (`shasum` instead of `sha256sum`):

```sh
grep '  phobos-v0.16.0-arm-linux-musleabihf$' SHA256SUMS | shasum -a 256 --check -
```

`SHA256SUMS` checks integrity only; verify CI build provenance with `gh`:

```sh
gh attestation verify phobos-v0.16.0-arm-linux-musleabihf --repo maci0/phobos
gh attestation verify SHA256SUMS --repo maci0/phobos
```

### Run on a Forge-X printer

One-command install/update from your workstation (substitute printer IP):

```sh
ssh root@192.168.0.150 "chroot /data/.mod/.forge-x curl -fsSL https://maci0.github.io/phobos/install.sh | sh"
```

[`site/install.sh`](site/install.sh) aborts if printing or heating, verifies SHA-256, backs up the database and previous binary to `/data/phobos-backup-<date>`, enables boot startup, and rolls back if phobos does not answer. Replace the trailing `sh` with `sh -s -- vX.Y.Z` to pin a release or `sh -s -- --remove` to restore Moonraker.

Manual equivalent below.

phobos runs with `--compat forge-x` inside `/data/.mod/.forge-x` (Forge-X's chroot, providing Git/curl for Forge-X update scripts; Forge-X updates reboot the printer).

From your [verified download](#download-the-ad5m-binary) directory, copy to the printer (if using the release ZIP unpacked in `/data/phobos`, skip copying and use `/data/phobos/phobos` below):

```sh
cat phobos-v0.16.0-arm-linux-musleabihf | ssh root@192.168.0.150 \
  'test ! -e /data/phobos-v0.16.0 && cat > /data/phobos-v0.16.0.new && chmod 755 /data/phobos-v0.16.0.new && mv /data/phobos-v0.16.0.new /data/phobos-v0.16.0'
```

Wait until printing/calibration stops and heater targets are zero, then stop the running server (phobos exits with `AddressInUse` if port 7125 is occupied):

- Stock Forge-X Moonraker: `chroot /data/.mod/.forge-x /opt/config/mod/.root/S65moonraker stop`
- Existing phobos: stop its supervisor, or verify PID and send SIGTERM; wait for exit.

Verify port 7125 is closed. Never use `.root/forge-x restart` (reboots the printer).

While stopped, back up to a new persistent directory:
- old binary and launcher
- `moonraker-sql.db` plus any `-wal`/`-shm` from `/root/printer_data/database/` (inside chroot)
- config files (keep private; may contain passwords)

Never run two servers against one database.

Start phobos in the foreground over SSH:

```sh
chroot /data/.mod/.forge-x /data/phobos-v0.16.0 \
  --compat forge-x -d /root/printer_data
```

Loads `/root/printer_data/config/moonraker.conf` (with includes), opens `/root/printer_data/database/moonraker-sql.db`, and binds config host/port. Keep `[file_manager] file_system_observer: none` (Forge-X kernel lacks inotify) and existing auth settings. Fluidd stays at `http://<printer-address>:7125`.

Optional background launcher `/data/phobos-run.sh`:

```sh
#!/bin/sh
exec /data/phobos-v0.16.0 --compat forge-x -d /root/printer_data >> /data/logFiles/phobos.log 2>&1
```

Stop foreground phobos, then launch until reboot with `nohup chroot /data/.mod/.forge-x /data/phobos-run.sh </dev/null >/data/phobos-start.log 2>&1 &` (or use [Start phobos at boot](#start-phobos-at-boot)).

Verify `http://<printer-address>:7125/server/info` shows `klippy_state: "ready"` with no failed components or warnings, and check temperatures, files, and console in Fluidd. Logs in `/data/logFiles/phobos.log` record non-200/204/206/304 HTTP requests as `404 GET /path (client[ via proxy]) [user] 1.23ms`. Check version via `-o json --version`.

#### Start phobos at boot

In Forge-X settings, enable **Disable Moonraker** (or set **Moonraker API** to `USER_DEFINED` on newer versions); takes effect on reboot.

Forge-X runs executable `S*` scripts in the chroot's `/etc/init.d`. Outside the chroot, save `/data/.mod/.forge-x/etc/init.d/S90phobos` (create dir / back up existing script as needed; set `DAEMON`):

```sh
#!/bin/sh
PID_FILE=/run/phobos.pid
DAEMON=/data/phobos-v0.16.0
LOG_FILE=/data/logFiles/phobos.log

should_start() {
  cfg=/opt/config/mod/.shell/commands/zconf.sh
  vars=/opt/config/mod_data/variables.cfg
  [ -x "$cfg" ] && [ -f "$vars" ] || return 0
  if grep -q '"moonraker_api"' /opt/config/mod/mod_params.json 2>/dev/null; then
    mode=$("$cfg" "$vars" --get moonraker_api __MISSING 2>/dev/null || echo __MISSING)
    case "$mode" in
      USER_DEFINED|DISABLED) return 0 ;;
      __MISSING)
        [ "$("$cfg" "$vars" --get disable_moonraker 0 2>/dev/null || echo 0)" = 1 ]
        return $?
        ;;
      *) return 1 ;;
    esac
  fi
  [ "$("$cfg" "$vars" --get disable_moonraker 0 2>/dev/null || echo 0)" = 1 ]
}

rotate_log() {
  if [ -f "$LOG_FILE" ] && [ "$(wc -c < "$LOG_FILE" 2>/dev/null || echo 0)" -ge 2097152 ]; then
    mv -f "$LOG_FILE" "$LOG_FILE.1" 2>/dev/null || true
  fi
}

start_daemon() {
  rotate_log
  /usr/sbin/start-stop-daemon -S -o -b -m -p "$PID_FILE" -x "$DAEMON" \
    -O "$LOG_FILE" -- --compat forge-x -d /root/printer_data
}

stop_daemon() {
  [ -f "$PID_FILE" ] || return 0
  /usr/sbin/start-stop-daemon -K -o -p "$PID_FILE" -x "$DAEMON" || return 1
  i=0
  while [ "$i" -lt 30 ] && /usr/sbin/start-stop-daemon -K -t -q -p "$PID_FILE" -x "$DAEMON" 2>/dev/null; do
    sleep 1
    i=$((i + 1))
  done
  rm -f "$PID_FILE"
}

case "$1" in
  start) should_start || exit 0; start_daemon ;;
  force-start) start_daemon ;;
  stop) stop_daemon ;;
  restart) stop_daemon; should_start || exit 0; start_daemon ;;
  try-restart)
    if [ -f "$PID_FILE" ] && /usr/sbin/start-stop-daemon -K -t -q -p "$PID_FILE" -x "$DAEMON" 2>/dev/null; then
      stop_daemon; should_start || exit 0; start_daemon
    fi
    ;;
  *) exit 1 ;;
esac
```

Make executable, ensure old server is stopped and port free, start via chroot (chroot's `start-stop-daemon` provides `-O`), and re-check `/server/info`:

```sh
chmod 755 /data/.mod/.forge-x/etc/init.d/S90phobos
chroot /data/.mod/.forge-x /etc/init.d/S90phobos start
```

Update `DAEMON` in `S90phobos` (and any custom launcher) on every upgrade. `start` skips launch if Forge-X is set to `MOONRAKER` (use `force-start` to bypass before updating Forge-X settings) and rotates `phobos.log` to `phobos.log.1` at 2 MiB; `stop` waits up to 30 s for exit (shutdown saves the active job in <1 s, plus up to 5 s per stalled reader).

With versions after v0.16.0, for one-click Fluidd/Mainsail updates on ZIP-installed phobos (including the installer's `/data/phobos/phobos` layout), add to `moonraker.conf`:

```ini
[update_manager phobos]
type: zip
repo: maci0/phobos
path: /data/phobos
```

`[update_manager phobos]` defaults `managed_services` to `phobos` (disable with `is_system_service: false`) and self-restarts in place (`std.process.replace`, keeping its PID) once the update finishes.

#### Roll back

1. Stop phobos (`chroot /data/.mod/.forge-x /etc/init.d/S90phobos stop`, or verify PID + SIGTERM) and wait for exit.
2. Restore saved binary and launcher/boot script.
3. To return to Moonraker, remove `S90phobos` from chroot `/etc/init.d` and turn off **Disable Moonraker** (or set **Moonraker API** to `MOONRAKER`, effective next reboot).
4. Start the previous server.

Restore the database only if damaged: stop both servers, save current DB files, then restore backup with its `-wal`/`-shm` files. Full procedures: [Backup and restore](docs/BACKUP_RESTORE.md).

### Try on a Z-Mod AD5M printer

Isolated, read-only AD5M/5M Pro trial derived from [Z-Mod 1.7.4](https://github.com/ghzserg/zmod/releases/tag/1.7.4) (untested on hardware). Z-Mod's AD5M chroot is `/data/.mod/.zmod` ([official docs](https://wiki.zmod.link/Plugin/#example-installing-led_effect)), not `.forge-x`. AD5X uses a different path and MIPS binaries: do not install ARM binaries there.

Why phobos cannot replace Moonraker on Z-Mod yet:
- Z-Mod starts prints via `_PRINT_FILE` or `_ZSDCARD_PRINT_FILE` depending on screen mode; phobos chooses differently.
- `--compat forge-x` does not cover Z-Mod; no `--compat zmod` profile exists.
- Z-Mod plugins, timelapse, updates, and services are unverified.
- phobos cannot load Python Moonraker components.

Wait until idle with zero heater targets. Keep Moonraker running on 7125; the trial binds loopback `127.0.0.1:7126` with a fresh DB. Never point it at `/root/printer_data` or the live DB, and never print, move, heat, update, or toggle power through it.

After [downloading and verifying](#download-the-ad5m-binary), check free disk space and copy into persistent storage inside the chroot (not `/tmp`):

```sh
cat phobos-v0.16.0-arm-linux-musleabihf | ssh root@192.168.0.150 '
  set -eu
  case "$(uname -m)" in armv7l) ;; *) echo "AD5M ARMv7 required" >&2; exit 1 ;; esac
  trial=/data/.mod/.zmod/root/phobos-trial-v0.16.0
  test -x /data/.mod/.zmod/bin/sh
  test ! -e "$trial"
  mkdir -m 700 "$trial"
  cat > "$trial/phobos"
  chmod 700 "$trial/phobos"
'
```

Over SSH on the printer, write a private config and run in the foreground:

```sh
zmod_root=/data/.mod/.zmod
trial=/root/phobos-trial-v0.16.0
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
path: /root/phobos-trial-v0.16.0/database/moonraker-sql.db
CFG
chroot "$zmod_root" "$trial/phobos" --compat moonraker \
  -c "$trial/probe.cfg" -d "$trial"
```

From a second terminal, run two read-only probes (requires `wget` on the printer):

```sh
ssh root@192.168.0.150 'wget -q -T 5 -O - http://127.0.0.1:7126/server/info'
ssh root@192.168.0.150 'wget -q -T 5 -O - "http://127.0.0.1:7126/printer/objects/query?print_stats=state&extruder=target&heater_bed=target"'
```

Confirm Klippy is ready, status matches your web UI, and no failed components/warnings appear. Stop with Ctrl+C, confirm 7126 is closed and 7125 still works, then delete the trial dir (no config/DB restore needed).

Do not copy the Forge-X boot script to Z-Mod (different service paths, SQLite startup, and [Z-Mod warns](https://wiki.zmod.link/FAQ/#configuration-storage) that editing vendor/plugin files breaks updates).

### Build for a Z-Mod AD5X

`ad5x-mipsel` targets little-endian MIPS32r5, o32 hard-float, FP64, NaN2008 (matching Z-Mod 1.7.4 AD5X ELF ABI attributes). Build with Zig 0.17.1:

```sh
scripts/build-release.sh --output .scratch/ad5x-build ad5x-mipsel
scripts/build-release.sh --verify-only --output .scratch/ad5x-build ad5x-mipsel
```

Produces `.scratch/ad5x-build/phobos-v0.16.0-mipsel-linux-musleabihf`, `SHA256SUMS`, and `profiles.tsv` (also shipped in releases as binary + Moonraker ZIP). Direct Zig command and verification scope: [BUILDS.md#ad5x-mips](docs/BUILDS.md#ad5x-mips).

Untested on AD5X hardware; all Z-Mod gaps above apply. AD5X chroot is `/usr/data/.mod/.zmod` (AD5M paths/ARM binary do not apply). Do not replace Moonraker, boot services, or live DB until an isolated AD5X trial passes.

## Configuration

Reads one Moonraker-format INI file: `-c <path>`, else `<data-path>/config/moonraker.conf` when `-d` is given, else built-in defaults only. Ignores environment variables. `[include ...]` merges additional files (later values win).

Invalid values:
- Validated core options (e.g. `[server] port`, `[authorization] force_logins`/`enable_api_key`/`login_timeout`, `[database] backend`): fail startup (absent options keep defaults).
- Optional component sections (e.g. `[mqtt]`, `[spoolman]`, `[power <name>]`): disable only that component/section with log + `server.info` warning.
- Unknown option names: ignored (matching Moonraker).

Defaults: bind `127.0.0.1:7125`, no CORS origins. Common options and defaults: [`examples/moonraker.conf.example`](examples/moonraker.conf.example). Keep passwords in the secrets file ([`docs/MQTT.md`](docs/MQTT.md)).

### Trusted hostnames

`[authorization] trusted_clients` accepts IPs, CIDRs, and exact hostnames. Like Moonraker, an `[authorization]` section omitting `trusted_clients` trusts nobody (add `127.0.0.1` for local unauthenticated clients); loopback is trusted by default only if the section is absent.

Hostnames resolve via `getent hosts <IP>` (case-insensitive canonical name match). Use only where you control the resolver and PTR records; missing tool, error, or timeout denies trust. Limits: 64 names, <=4 concurrent lookups (5 s deadline each), 32-entry cache (hit 84,000 s, miss 30 s). IPs/CIDRs require no subprocess.

### Behind a reverse proxy

If a reverse proxy (e.g. Caddy) serves HTTPS under a different hostname than phobos and saving fails with "Cross origin requests not allowed" (Fluidd: "Unable to upload"), apply either:

- Forward the UI hostname in Caddy's `Host` header:

  ```
  moonraker.example.com {
      reverse_proxy 192.168.0.2:7125 {
          header_up Host fluidd.example.com
      }
  }
  ```

- Add the UI origin below `*` in `moonraker.conf` (Forge-X: `mod_data/user.moonraker.conf`) and restart phobos:

  ```ini
  [authorization]
  cors_domains:
    *
    https://fluidd.example.com
  ```

Since v0.15.1, neither is needed when:
- Browser reaches UI and phobos on the same hostname over HTTPS.
- `cors_domains` includes `*` (as on Forge-X) and both are HTTPS subdomains of one domain.
- `cors_domains` includes `*` and the UI hostname ends in `.lan`, `.local`, `.home`, `.home.arpa`, `.internal`, or `.localdomain`.

As in Moonraker, `*` allows any website to open a WebSocket (so if `trusted_clients` trusts your machine, any website can send printer commands); list the UI origin explicitly to prevent that.

## Architecture

Uses `std.Io.net` on `std.Io.Threaded` (the only std I/O backend on 32-bit ARM): one task per connection, `std.http` for HTTP/WebSocket, shared runtime-table JSON-RPC dispatcher. `Core` mutex serializes shared state and notification fan-out; blocking network/process work runs off Core; concurrent reads use component locks. Database defaults to vendored SQLite (`moonraker-sql.db` format); `[database] backend` can select the pure-Zig file backend ([`DEVELOPMENT.md`](DEVELOPMENT.md)).

## Repository layout

```
build.zig                 build graph (musl default, cross-target options)
src/
  main.zig                entry point, --dump-api, schema
  app.zig                 App: component wiring and registerAll()
  jsonrpc.zig             JSON-RPC 2.0 dispatcher and error codes
  transport/http.zig      HTTP/REST and /server/jsonrpc over std.http
  transport/ws.zig        WebSocket transport over std.http
  transport/listener.zig  std.Io.Threaded listener and accept loop
  server/                 Core mutex, connections, notify bus, registry, core methods
  config/                 confighelper-compatible parser
  store/                  DataStore interface, SQLite and atomic-rename file backends
  components/             one module per Moonraker component
  oracle/                 in-process response-key and error-code checks
  testutil/               TestServer, HTTP and WebSocket test clients
vendor/sqlite/            pinned SQLite amalgamation
vendor/moonraker/         gitignored Moonraker reference checkout
api/api_surface.json      generated Moonraker API baseline
conformance/              golden captures, normalization, replay vs Moonraker
tools/api_scanner/        Moonraker API extractor, drift and coverage checks
tools/client_api_scanner/ client call scanner (Mainsail, Fluidd, KlipperScreen, GuppyScreen, HelixScreen)
tools/perf_harness/       phobos vs Moonraker load tests and profiling
scripts/                  release matrix and memory measurement
docs/                     API surface, coverage, memory, performance, release notes
TODO.md                   status and remaining work
```

## Build from source

Requires Zig 0.17.1 and `uv` (Python tools). Default build compiles verified SQLite 3.54.1 from `vendor/sqlite/`.

```sh
# Test suite (musl-static default)
scripts/test.sh Debug

# Dump registered API and CLI schema (isolated prefix preserves zig-out/)
zig build --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug --prefix .scratch/api-dump && .scratch/api-dump/bin/phobos --data-path "$PWD/.scratch/api-dump-data" --dump-api | less
.scratch/api-dump/bin/phobos schema

# API coverage vs Moonraker baseline (exit 0 = 100% registered)
tools/coverage.sh

# Full local CI checks job (see CONTRIBUTING.md)
scripts/check.sh

# Cortex-A7 static binary (isolated prefix preserves zig-out/)
zig build --seed=0 --cache-dir .scratch/zig-cache -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7 -Doptimize=ReleaseFast --prefix .scratch/cortex-a7

# Build and verify all 8 Linux release profiles under .scratch/
scripts/build-release.sh
```

Never run a glibc `zig build` (Zig 0.17 cannot link system glibc on some hosts). Profiles (ARMv6, ARMv7 soft/softfp/hardfp, Cortex-A7, AArch64, x86-64, AD5X MIPS), CPU requirements, and verification: [BUILDS.md](docs/BUILDS.md).

## Tracking Moonraker

Tracks Moonraker `73e8d79` (v0.11.0-11). Restore gitignored `vendor/moonraker` and run the drift check (exits 1 on API change):

```sh
git clone https://github.com/Arksine/moonraker vendor/moonraker
git -C vendor/moonraker checkout 73e8d797660c
PYTHONPATH=tools uv run --locked \
  python -m api_scanner diff --source vendor/moonraker/moonraker --baseline api/api_surface.json
```

## Documentation

User guides:
- [`docs/UPDATES.md`](docs/UPDATES.md): updating phobos, Forge-X, web clients, and rollback.
- [`docs/POWER_BUTTONS.md`](docs/POWER_BUTTONS.md): power devices, HTTP templates, GPIO buttons.
- [`docs/TIMELAPSE.md`](docs/TIMELAPSE.md): Forge-X timelapse videos.
- [`docs/MQTT.md`](docs/MQTT.md): protocols, credentials, QoS, Klippy status topics.
- [`docs/FILE_MANAGEMENT.md`](docs/FILE_MANAGEMENT.md): uploads, thumbnails, metadata, archives.
- [`docs/ANALYSIS.md`](docs/ANALYSIS.md): optional print-time estimator.
- [`docs/BACKUP_RESTORE.md`](docs/BACKUP_RESTORE.md): database backup, restore, verification.
- [`docs/MACHINE.md`](docs/MACHINE.md): services, USB, video, CAN devices.
- [`docs/BUILDS.md`](docs/BUILDS.md): Linux release profiles and host selection.

Measurements and Moonraker comparison:
- [`docs/MEMORY.md`](docs/MEMORY.md), [`docs/PERFORMANCE.md`](docs/PERFORMANCE.md): benchmarks and reproduction.
- [`docs/api/API_SURFACE.md`](docs/api/API_SURFACE.md): target Moonraker API inventory.
- [`docs/api/COVERAGE_HEATMAP.md`](docs/api/COVERAGE_HEATMAP.md): coverage counting and limits.

Contributor & internals:
- [`DEVELOPMENT.md`](DEVELOPMENT.md): building, testing, adding components.
- [`TODO.md`](TODO.md): status, differences, open work.
- [`docs/CI.md`](docs/CI.md): automated tests, builds, tag releases.
- [`docs/STDLIB.md`](docs/STDLIB.md): Zig 0.17 stdlib usage and local adapters.
- [`docs/THREAT_MODEL.md`](docs/THREAT_MODEL.md): trust boundaries, exposure, mitigations.
- [`docs/SITE.md`](docs/SITE.md): website pages and build.
- [`docs/BRAND.md`](docs/BRAND.md): mark, colors, typography, regeneration.
- [`docs/PROVENANCE.md`](docs/PROVENANCE.md): change, rationale, and verification ledger.

## License

[GPL-3.0-only](LICENSE), matching Moonraker. SQLite is public domain.

Report security issues privately per [SECURITY.md](SECURITY.md).
