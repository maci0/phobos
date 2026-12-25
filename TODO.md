# phobos: status and open work

Zig 0.17 Moonraker reimplementation targeting static musl on 32-bit ARM Cortex-A7. Workflow/rules: [DEVELOPMENT.md](DEVELOPMENT.md), [AGENTS.md](AGENTS.md).

## What the checks prove

- `tools/coverage.sh`: checks registered endpoint, JSON-RPC, and notification names against `api/api_surface.json` (Moonraker `73e8d797660c`). Full name coverage does not guarantee full behavior; see [API_COVERAGE.md](docs/api/API_COVERAGE.md). No completeness percentage is assigned.
- `src/oracle/replay.zig`: in-process App dispatch checks for response keys and error codes.
- `conformance/replay.py`: replays `conformance/golden/capture.json` against a running server (depends on component config/hardware). v0.8.0 passed 54/54 events vs fresh Moonraker `73e8d797660c` capture and golden; v0.2.0 passed 47/54 (see ledger for conditions).
- `scripts/test.sh Debug` and `ReleaseSafe`: run standalone artifacts under timeouts (real-Klippy test skips when socket absent). Versioned test totals live in [docs/PROVENANCE.md](docs/PROVENANCE.md).

## Deliberate limits

- `machine.reboot`/`machine.shutdown` are no-ops; daemon does not invoke `apt`/`pip` (package execution requires an injected runner).
- `server.restart` is refused during a print; `server.logs.rollover` always fails; SSDP description is always 404.
- `notify_sudo_alert`/`notify_cpu_throttled` are never sent (no systemd check or RPi firmware flags).
- Python-version fields remain stubs.
- CAN discovery returns `[]` when unavailable (not a printer-specific 500).
- Full Jinja2, LDAP, and Apprise are out of scope; daemon estimator execution is opt-in.
- API version stays `1.5.0` (vendored Moonraker pin); default software version is `phobos` (not Forge-X's 1.4.0 / unknown).
- Usernames must be non-empty without dots (`POST /access/user` returns 400 on dotted names; store reserves dots for nested paths; never silently renamed).
- Registered optional components remain available even when a Forge-X config omits them.

Release notes: [v0.1.0](docs/releases/v0.1.0.md),
[v0.1.1](docs/releases/v0.1.1.md),
[v0.1.2](docs/releases/v0.1.2.md), [v0.1.3](docs/releases/v0.1.3.md),
[v0.1.4](docs/releases/v0.1.4.md), [v0.1.5](docs/releases/v0.1.5.md),
[v0.2.0](docs/releases/v0.2.0.md), [v0.2.1](docs/releases/v0.2.1.md),
[v0.2.2](docs/releases/v0.2.2.md), [v0.2.3](docs/releases/v0.2.3.md),
[v0.3.0](docs/releases/v0.3.0.md), [v0.4.0](docs/releases/v0.4.0.md)
(unpublished), [v0.4.1](docs/releases/v0.4.1.md), [v0.4.2](docs/releases/v0.4.2.md),
[v0.4.3](docs/releases/v0.4.3.md), [v0.4.4](docs/releases/v0.4.4.md),
[v0.4.5](docs/releases/v0.4.5.md), [v0.5.0](docs/releases/v0.5.0.md),
[v0.6.0](docs/releases/v0.6.0.md), [v0.6.1](docs/releases/v0.6.1.md), [v0.6.2](docs/releases/v0.6.2.md),
[v0.7.0](docs/releases/v0.7.0.md),
[v0.8.0](docs/releases/v0.8.0.md),
[v0.9.0](docs/releases/v0.9.0.md),
[v0.10.0](docs/releases/v0.10.0.md),
[v0.11.0](docs/releases/v0.11.0.md),
[v0.12.0](docs/releases/v0.12.0.md),
[v0.13.0](docs/releases/v0.13.0.md),
[v0.13.1](docs/releases/v0.13.1.md), and
[v0.13.2](docs/releases/v0.13.2.md).

Versioned host and printer footprint/load measurements live
in [MEMORY.md](docs/MEMORY.md) and [PERFORMANCE.md](docs/PERFORMANCE.md).
The [Linux build guide](docs/BUILDS.md) records release profiles and their
hardware verification scope. The default database embeds SQLite 3.54.1.

## Implemented review work

The former audit items are implemented in the source below. These entries describe
code and fixture coverage, not a new physical-printer conformance run.

| Area | Implemented behavior and source |
| --- | --- |
| Announcements | Local development feeds and delayed handler notifications in [`announcements.zig`](src/components/announcements.zig). |
| Sensors | Parameter and history metadata, per-message replacement, one-second sampling and disconnect errors in [`sensor.zig`](src/components/sensor.zig). |
| MQTT | MQTT 3.1, 3.1.1 and 5, QoS acknowledgements, temporary subscription cleanup, credential templates and Klippy status publishing. See [MQTT](docs/MQTT.md). |
| Spoolman | Extrusion accounting, retained failed reports, configured sync intervals and active-spool validation on reconnect in [`spoolman.zig`](src/components/spoolman.zig). |
| Updates | Staged Web/ZIP installation, rollback and managed-service restarts. See [updates](docs/UPDATES.md). |
| Machine | Cached `usb.ids` lookup/download, V4L2 mode enumeration, CAN queries and provider polling. See [machine providers and peripherals](docs/MACHINE.md). |
| Power and buttons | Shutdown/queue hooks, services, timers, HTTP templates, forced internal calls and GPIO button actions. See [power and buttons](docs/POWER_BUTTONS.md). |
| WLED | State queries, startup retries, three HTTP attempts and retained serial connections in [`wled.zig`](src/components/wled.zig). |
| TD-1 | Persistent readers, errors-file and device-reboot handshakes, nullable initial readings and UTC timestamps in [`td1.zig`](src/components/td1.zig). |
| Device errors | Resolved power states and WLED error details in [`power.zig`](src/components/power.zig), [`wled.zig`](src/components/wled.zig) and [`jsonrpc.zig`](src/jsonrpc.zig). |
| Remote calls and agents | Independent owned remote tasks with 16 active calls and a 16-request queue; agent registration, bidirectional requests, remote methods and events in [`app.zig`](src/app.zig) and [`extensions.zig`](src/components/extensions.zig). |
| PanelDue | Serial I/O, bounded command queues, Klippy state and panel responses in [`paneldue.zig`](src/components/paneldue.zig). |
| Analysis | Optional daemon runner, pinned downloads, ready-time config generation and automatic processing on upload and rescan. See [analysis](docs/ANALYSIS.md). |
| Files | Thumbnail files, atomic ZIP creation, external-change observation and upload/OctoPrint print queueing. See [file management](docs/FILE_MANAGEMENT.md). |
| Startup and webcams | One parsed configuration transferred to App; routed public-address URL resolution and local-listener conversion in [`main.zig`](src/main.zig), [`app.zig`](src/app.zig) and [`webcam.zig`](src/components/webcam.zig). |
| Forge-X compatibility | Explicit startup profile, native timelapse and 3MF uploads, service allowlists/preflight and Feather progress. See [tracker](docs/api/FORGE_X.md) and [timelapse](docs/TIMELAPSE.md) for fixture coverage and hardware limits. |

## Remaining behavior limits

- Previously simulated power types require explicit activation. Hardware tests
  are still needed for electrical timing and firmware-specific replies. See [power and buttons](docs/POWER_BUTTONS.md).
- Hostname trust requires an available system resolver and `getent hosts`.
  IP and CIDR entries remain independent of the resolver.
- Automatic processing covers uploads and explicit rescans. See
  [analysis](docs/ANALYSIS.md) for installation and file handling.
- The template engine implements a bounded subset. See [MQTT](docs/MQTT.md) and
  [power and buttons](docs/POWER_BUTTONS.md) for the supported contexts and limits.

## Open work

- A move between filesystems deletes its source with Core held. The time for a folder
  of thousands of files has not been measured.
- Differences left as they are: an expired JWT or an untrusted proxy gets 401 on
  login, refresh and info; PNG and JPEG downloads need authentication; uploads answer
  200, not 201 with `Location`; `.ufp` files are refused; metadata records of files
  deleted while phobos was stopped stay stored.
- An estimator that `[analysis]` cannot start still stops phobos at startup.
- Some incomplete options load without a warning: a GPIO power device without `pin`, an
  HTTP power device without its URLs, a sensor without a topic, and unknown option names.
- `notify_sudo_alert` and `notify_cpu_throttled` are never sent. The reasons are in the
  [API table](docs/api/API_COVERAGE.md).
- Commit `8d82b3a` runs on an AD5M. Updates from Feather's screen and a long print with
  heat are not tested. HTTPS requests to an IPv6 address fail, and some error texts are
  shorter than Moonraker's.

Hardware-specific behavior still needs verification on the configured devices.
Unit, loopback, pseudo-terminal and temporary-filesystem fixtures do not replace
that check. The v0.2.1 printer probes exercise ARM32 builds on Cortex-A7 and
refresh bounded read-load measurements; they do not certify optional hardware
drivers or other printer models.
