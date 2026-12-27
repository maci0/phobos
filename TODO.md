# phobos: status and open work

Zig 0.17 Moonraker reimplementation built as a static musl binary for 32-bit ARM Cortex-A7. Workflow and rules: [DEVELOPMENT.md](DEVELOPMENT.md), [AGENTS.md](AGENTS.md).

## What the checks prove

- `tools/coverage.sh` verifies 100% registration of endpoints, JSON-RPC methods, and notifications against `api/api_surface.json` (Moonraker `73e8d797660c`). Behavioral differences are tracked in the generated [per-call table](docs/api/API_COVERAGE.md); there is no completeness percentage.
- `src/oracle/replay.zig` checks response keys and error codes in-process; `conformance/replay.py` normalizes and replays `conformance/golden/capture.json` against a live server (config/hardware-dependent, not byte-parity proof elsewhere). Last recorded run (v0.8.0): 54/54 events vs fresh Moonraker `73e8d797660c` capture and committed capture (v0.2.0: 47/54; conditions in ledger).
- `scripts/test.sh Debug` and `scripts/test.sh ReleaseSafe` run full bounded-timeout test suites (real-Klippy test skips when socket absent). Per-commit test counts live in [docs/PROVENANCE.md](docs/PROVENANCE.md).

## Deliberate limits

- Daemon never runs `apt`/`pip`; `machine.reboot`/`machine.shutdown` run provider CLI commands (`sudo systemctl`/`sudo reboot|poweroff|halt`) rather than D-Bus `logind` and refuse inside containers.
- `server.restart` refused during prints; `server.logs.rollover` always reports failure; SSDP description always 404.
- `notify_sudo_alert` and `notify_cpu_throttled` never emitted (no systemd-install check or Raspberry Pi firmware flag reads).
- Python version fields are placeholders (does not claim CPython).
- CAN discovery returns `[]` when unavailable (does not mirror one printer's 500 error).
- Full Jinja2, LDAP, and Apprise are out of scope; estimator runs only if enabled; package updates require an injected runner.
- Defaults to API version 1.5.0 (vendored Moonraker) and software version `phobos` (does not impersonate Forge-X's 1.4.0/unknown).
- Usernames must be non-empty and exclude `.`, `/`, `\`, and control chars (`POST /access/user` returns 400 on dotted names because store keys are dot-delimited; never silently renames).
- Registered optional components stay available even when a Forge-X config omits them.

Release notes: [v0.1.0](docs/releases/v0.1.0.md), [v0.1.1](docs/releases/v0.1.1.md), [v0.1.2](docs/releases/v0.1.2.md), [v0.1.3](docs/releases/v0.1.3.md), [v0.1.4](docs/releases/v0.1.4.md), [v0.1.5](docs/releases/v0.1.5.md), [v0.2.0](docs/releases/v0.2.0.md), [v0.2.1](docs/releases/v0.2.1.md), [v0.2.2](docs/releases/v0.2.2.md), [v0.2.3](docs/releases/v0.2.3.md), [v0.3.0](docs/releases/v0.3.0.md), [v0.4.0](docs/releases/v0.4.0.md) (unpublished), [v0.4.1](docs/releases/v0.4.1.md), [v0.4.2](docs/releases/v0.4.2.md), [v0.4.3](docs/releases/v0.4.3.md), [v0.4.4](docs/releases/v0.4.4.md), [v0.4.5](docs/releases/v0.4.5.md), [v0.5.0](docs/releases/v0.5.0.md), [v0.6.0](docs/releases/v0.6.0.md), [v0.6.1](docs/releases/v0.6.1.md), [v0.6.2](docs/releases/v0.6.2.md), [v0.7.0](docs/releases/v0.7.0.md), [v0.8.0](docs/releases/v0.8.0.md), [v0.9.0](docs/releases/v0.9.0.md), [v0.10.0](docs/releases/v0.10.0.md), [v0.11.0](docs/releases/v0.11.0.md), [v0.12.0](docs/releases/v0.12.0.md), [v0.13.0](docs/releases/v0.13.0.md), [v0.13.1](docs/releases/v0.13.1.md), [v0.13.2](docs/releases/v0.13.2.md), [v0.14.0](docs/releases/v0.14.0.md), [v0.14.1](docs/releases/v0.14.1.md) (unpublished), [v0.14.2](docs/releases/v0.14.2.md) (unpublished), [v0.14.3](docs/releases/v0.14.3.md) (unpublished), [v0.14.4](docs/releases/v0.14.4.md) (unpublished), [v0.14.5](docs/releases/v0.14.5.md) (unpublished), [v0.14.6](docs/releases/v0.14.6.md) (unpublished), [v0.14.7](docs/releases/v0.14.7.md), [v0.14.8](docs/releases/v0.14.8.md), [v0.15.0](docs/releases/v0.15.0.md), [v0.15.1](docs/releases/v0.15.1.md), [v0.16.0](docs/releases/v0.16.0.md), [v0.17.0](docs/releases/v0.17.0.md), [v0.18.0](docs/releases/v0.18.0.md).

Versioned PC/printer benchmarks: [MEMORY.md](docs/MEMORY.md), [PERFORMANCE.md](docs/PERFORMANCE.md). Release profiles and hardware verification: [BUILDS.md](docs/BUILDS.md). Default DB: embedded SQLite 3.54.1.

## Implemented review work

Test-covered implementations of earlier review items (not a fresh physical-printer test):

| Area | Implemented behavior and source |
| --- | --- |
| Announcements | Local dev feeds and delayed handler notifications ([`announcements.zig`](src/components/announcements.zig)). |
| Sensors | Parameter/history metadata, per-message replacement, 1 s sampling, disconnect errors ([`sensor.zig`](src/components/sensor.zig)). |
| MQTT | 3.1/3.1.1/5, QoS acks, temp-subscription cleanup, credential templates, Klippy status publishing ([MQTT](docs/MQTT.md)). |
| Spoolman | Extrusion accounting, retained failed reports, configured sync intervals, reconnect active-spool validation ([`spoolman.zig`](src/components/spoolman.zig)). |
| Updates | Staged Web/ZIP install, rollback, managed-service restarts ([updates](docs/UPDATES.md)). |
| Machine | Cached `usb.ids` lookup/download, V4L2 modes, CAN queries, provider polling ([machine](docs/MACHINE.md)). |
| Power & buttons | Shutdown/queue hooks, services, timers, HTTP templates, forced internal calls, GPIO button actions ([power & buttons](docs/POWER_BUTTONS.md)). |
| WLED | State queries, startup retries, 3 HTTP attempts, retained serial connections ([`wled.zig`](src/components/wled.zig)). |
| TD-1 | Persistent readers, errors-file/device-reboot handshakes, nullable initial readings, UTC timestamps ([`td1.zig`](src/components/td1.zig)). |
| Device errors | Resolved power states and WLED error details ([`power.zig`](src/components/power.zig), [`wled.zig`](src/components/wled.zig), [`jsonrpc.zig`](src/jsonrpc.zig)). |
| Remote calls & agents | Owned remote tasks (16 active, 16 queued); agent registration, bidirectional requests, remote methods/events ([`app.zig`](src/app.zig), [`extensions.zig`](src/components/extensions.zig)). |
| PanelDue | Serial I/O, bounded command queues, Klippy state, panel responses ([`paneldue.zig`](src/components/paneldue.zig)). |
| Analysis | Optional daemon runner, pinned downloads, ready-time config dump, auto-process on upload/rescan ([analysis](docs/ANALYSIS.md)). |
| Files | Thumbnails, atomic ZIP creation, external-change observer, upload/OctoPrint print queueing ([file management](docs/FILE_MANAGEMENT.md)). |
| Startup & webcams | Single parsed config transferred to App; routed public-address URL resolution, local-listener conversion ([`main.zig`](src/main.zig), [`app.zig`](src/app.zig), [`webcam.zig`](src/components/webcam.zig)). |
| Forge-X | Explicit startup profile, native timelapse/3MF uploads, service allowlists/preflight, Feather progress ([tracker](docs/api/FORGE_X.md), [timelapse](docs/TIMELAPSE.md)). |

## Remaining behavior limits

- Previously simulated power types require `enable_native_driver: true`; electrical timing and device-firmware responses need hardware testing ([POWER_BUTTONS.md](docs/POWER_BUTTONS.md)).
- Hostname trust requires system resolver + `getent hosts` (IP/CIDR do not).
- Auto G-code analysis runs on uploads and explicit rescans ([ANALYSIS.md](docs/ANALYSIS.md)).
- Template engine implements a Jinja subset ([MQTT.md](docs/MQTT.md), [POWER_BUTTONS.md](docs/POWER_BUTTONS.md)).

## Open work

- Cross-filesystem move deletes source while holding Core; duration on folders with thousands of files is unmeasured.
- Intentional permanent differences:
  - Expired JWT or untrusted proxy returns 401 on login, refresh, and info.
  - PNG/JPEG downloads require authentication.
  - Uploaded `.ufp` files are stored as-is (Moonraker unpacks G-code).
  - Metadata for files deleted while stopped remains stored.
  - `OPTIONS` returns 204 on all paths.
  - Cross-origin POST/PUT/PATCH/DELETE returns 403 (Moonraker executes it; see [Behind a reverse proxy](README.md#behind-a-reverse-proxy)).
- Unstartable `[analysis]` estimator still blocks startup.
- Incomplete settings loaded without warning: GPIO power without `pin`, HTTP power without URLs, sensor without topic, unknown option names.
- `notify_sudo_alert` and `notify_cpu_throttled` never emitted (reasons in [API table](docs/api/API_COVERAGE.md)).
- v0.15.1 runs on our AD5M, where no version after v0.13.2 has printed (a user reported a real print with v0.14.7); Feather-screen updates and long heated prints remain untested by us.
- Failed requests match Moonraker status/text except:
  - Numbers/lists refused for text parameters (Moonraker stringifies).
  - `printer.*` returns 503 (not 404) before Klipper connects.
  - Unknown-user login returns "Invalid Password".
  - Python-runtime errors have no counterpart.
  - WLED reports failed switches (Moonraker returns `ok`).
- Deliberately stricter auth: regular logged-in users get 403 for user listing/creation/deletion and reading the API key (requires trusted IP or API key; Fluidd requests both from untrusted logins and receives 403). Auth-required MQTT requests are refused.
- Omitted Moonraker features: auto-generated 32x32 thumbnails and QOI thumbnails; webcam rotations outside {0, 90, 180, 270} on update; overwriting database backups by name.
- Template gaps: Jinja macros, multi-target/attribute assignment, in-place list mutation (`l.append`), integers >64 bits; missing filters `batch`, `center`, `filesizeformat`, `groupby`, `indent`, `pprint`, `random`, `striptags`, `wordcount`, `wordwrap`; tuples render as lists.
- A logged-out connection may re-identify (Moonraker refuses).

Hardware-dependent behavior requires real-device validation beyond unit/loopback/PTY/tmpfs tests. The v0.2.1 printer probes exercised ARM32 builds on Cortex-A7 under limited read load and do not certify optional drivers or other printer models.
