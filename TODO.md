# phobos: status and open work

phobos is a Zig 0.17 Moonraker reimplementation for a static musl binary on
32-bit ARM Cortex-A7 hosts. Workflow and coding rules live in
[DEVELOPMENT.md](DEVELOPMENT.md) and [AGENTS.md](AGENTS.md).

## What the checks prove

`tools/coverage.sh` compares registered endpoint, JSON-RPC method and notification
names with `api/api_surface.json`, pinned to Moonraker `73e8d797660c`. The gate
requires full name coverage; a registered name can still have partial behavior.
The generated [per-call table](docs/api/API_COVERAGE.md) records those differences.
No implementation-completeness percentage is assigned.

`src/oracle/replay.zig` sends requests through the App dispatcher and checks
response keys and error codes. `conformance/replay.py` holds the normalization
rules and replays `conformance/golden/capture.json` against a running server.
The captured stream depends on its component configuration and host hardware;
it is not a portable proof of byte-identical behavior. The last recorded run
for v0.8.0 passed 54/54 events against a fresh Moonraker `73e8d797660c`
capture and the committed golden. An earlier v0.2.0 run passed 47/54 (see
the ledger for the capture conditions and the remaining differences then).

Run the full suites with `scripts/test.sh Debug` and
`scripts/test.sh ReleaseSafe`; each builds and runs its exact artifact under
timeouts. The real-Klippy test skips when its
socket is absent. Test totals belong with the verified commit in
[docs/PROVENANCE.md](docs/PROVENANCE.md), rather than an unversioned overview.

## Deliberate limits

- `machine.reboot` and `machine.shutdown` remain no-ops. The daemon does not
  execute apt or pip.
- `server.restart` is refused during a print. `server.logs.rollover` always
  reports a failure and the SSDP description is always 404.
- `notify_sudo_alert` and `notify_cpu_throttled` are never sent: phobos has no
  systemd installation check and does not read the Raspberry Pi firmware flags.
- The Python-version fields remain a stub; phobos does not claim to run CPython.
- CAN discovery returns an empty list when unavailable rather than copying a
  printer-specific missing-device 500 error.
- Full Jinja2, LDAP and Apprise are outside the project scope. Daemon
  estimator execution is opt-in. Package execution requires an injected runner.
- The API version remains 1.5.0 from the vendored Moonraker pin, and the default
  software version is `phobos`. These identify the implementation rather than
  imitating Forge-X's older API 1.4.0 and unknown software version.
- User creation requires a non-empty username without dots. `POST /access/user`
  returns 400 for a dotted name that Moonraker can store; phobos's generic store
  reserves dots for nested key paths. No username is silently renamed.
- Optional component implementations stay available when registered, even when
  a particular Forge-X configuration does not load them.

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
  login, refresh and info; PNG and JPEG downloads need authentication; `.ufp`
  files are refused; metadata records of files deleted while phobos was stopped stay
  stored; `OPTIONS` answers 204 on every path.
- An estimator that `[analysis]` cannot start still stops phobos at startup.
- Some incomplete options load without a warning: a GPIO power device without `pin`, an
  HTTP power device without its URLs, a sensor without a topic, and unknown option names.
- `notify_sudo_alert` and `notify_cpu_throttled` are never sent. The reasons are in the
  [API table](docs/api/API_COVERAGE.md).
- v0.13.2 runs on an AD5M. Updates from Feather's screen and a long print with heat are
  not tested.
- Failed requests give Moonraker's status and text, with these exceptions: numbers and
  lists are refused where Moonraker turns them into text; `printer.*` before Klipper
  connects answers 503 instead of 404; a login with an unknown user says "Invalid
  Password"; errors of Python itself have no counterpart; WLED devices report a failed
  switch where Moonraker says `ok`.
- Stricter than Moonraker on purpose: a logged-in user cannot list, create or delete users
  or read the API key, which needs a trusted address or the API key. Fluidd asks for both
  after a login from an untrusted address and gets 403. Requests over MQTT that need
  authentication are refused.
- Not taken over from Moonraker: the 32x32 thumbnail when the slicer wrote none, QOI
  thumbnails, webcam rotations other than 0, 90, 180 and 270, overwriting a database backup
  by name.
- Templates lack Jinja's macros, assignment to several names or to an attribute, changing a
  list in place (`l.append`), whole numbers over 64 bits, and the filters `batch`, `center`,
  `filesizeformat`, `groupby`, `indent`, `pprint`, `random`, `striptags`, `wordcount` and
  `wordwrap`. A tuple prints as a list.
- A connection that a logout left without a user may identify again. Moonraker refuses it.

Hardware-specific behavior still needs verification on the configured devices.
Unit, loopback, pseudo-terminal and temporary-filesystem fixtures do not replace
that check. The v0.2.1 printer probes exercise ARM32 builds on Cortex-A7 and
refresh bounded read-load measurements; they do not certify optional hardware
drivers or other printer models.
