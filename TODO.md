# phobos: status and open work

phobos reimplements Moonraker in Zig 0.17, as a static musl binary for 32-bit ARM Cortex-A7 hosts. How
to work on it and the rules for the code are in [DEVELOPMENT.md](DEVELOPMENT.md) and
[AGENTS.md](AGENTS.md).

## What the checks prove

`tools/coverage.sh` compares the names of the registered endpoints, JSON-RPC methods and notifications
with `api/api_surface.json`, which is pinned to Moonraker `73e8d797660c`. Every name must be there. A
registered name can still behave differently in part, and the generated
[per-call table](docs/api/API_COVERAGE.md) records those differences. There is no percentage for how
complete phobos is.

`src/oracle/replay.zig` sends requests through the App dispatcher and checks response keys and error
codes. `conformance/replay.py` has the normalization rules and replays
`conformance/golden/capture.json` against a running server. The capture depends on the configuration
and the hardware it was made with, so it cannot prove identical bytes elsewhere. The last recorded run,
for v0.8.0, passed 54/54 events against a fresh capture of Moonraker `73e8d797660c` and against the
committed one. An earlier run for v0.2.0 passed 47/54. The ledger has the conditions of that capture
and the differences that remained then.

`scripts/test.sh Debug` and `scripts/test.sh ReleaseSafe` run the full test suites. Each builds and runs
its own test program, with time limits. The test with a real Klippy is skipped when its socket is
missing. The number of tests is recorded with each verified commit in
[docs/PROVENANCE.md](docs/PROVENANCE.md) and not here.

## Deliberate limits

- `machine.reboot` and `machine.shutdown` do nothing. The daemon never runs apt or pip.
- `server.restart` is refused during a print. `server.logs.rollover` always reports a failure, and the
  SSDP description is always 404.
- `notify_sudo_alert` and `notify_cpu_throttled` are never sent. phobos does not check for a systemd
  installation and does not read the firmware flags of the Raspberry Pi.
- The fields for the Python version are only placeholders. phobos does not claim to run CPython.
- CAN discovery returns an empty list when CAN is not available. It does not copy the 500 error that
  one printer gives for a missing device.
- Full Jinja2, LDAP and Apprise are out of scope. The daemon runs the estimator only if you turn it on.
  Package updates need an injected runner.
- The API version is 1.5.0, that of the vendored Moonraker, and the software version is `phobos` by
  default. phobos does not pretend to have Forge-X's older API 1.4.0 and unknown software version.
- A new user needs a name that is not empty and has no `.`, `/`, `\` or control character.
  `POST /access/user` returns 400 for a name with a dot, which Moonraker can store, because the store of
  phobos uses dots for nested keys. phobos never renames a user silently.
- An optional component that is registered stays available even if a Forge-X configuration does not load
  it.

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
[v0.13.1](docs/releases/v0.13.1.md),
[v0.13.2](docs/releases/v0.13.2.md),
[v0.14.0](docs/releases/v0.14.0.md),
[v0.14.1](docs/releases/v0.14.1.md) (unpublished),
[v0.14.2](docs/releases/v0.14.2.md) (unpublished),
[v0.14.3](docs/releases/v0.14.3.md) (unpublished),
[v0.14.4](docs/releases/v0.14.4.md) (unpublished),
[v0.14.5](docs/releases/v0.14.5.md) (unpublished),
[v0.14.6](docs/releases/v0.14.6.md) (unpublished),
[v0.14.7](docs/releases/v0.14.7.md),
[v0.14.8](docs/releases/v0.14.8.md),
[v0.15.0](docs/releases/v0.15.0.md), and
[v0.15.1](docs/releases/v0.15.1.md).

Measurements of memory and load, each with its version, for a PC and for the printer, are in
[MEMORY.md](docs/MEMORY.md) and [PERFORMANCE.md](docs/PERFORMANCE.md). The
[Linux build guide](docs/BUILDS.md) lists the release profiles and what was verified on hardware. The
default database is the built-in SQLite 3.54.1.

## Implemented review work

The points of an earlier review are implemented in the files below. The entries describe code that
tests cover. They are not a new test on a physical printer.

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

- Power types that were only simulated before need `enable_native_driver: true`. Their electrical
  timing and the answers of particular firmware still need tests on hardware. See
  [power and buttons](docs/POWER_BUTTONS.md).
- Trust by hostname needs a system resolver and `getent hosts`. IP and CIDR entries do not depend on
  them.
- Automatic processing of G-code covers uploads and explicit rescans. [Analysis](docs/ANALYSIS.md)
  describes the installation and how files are handled.
- The template engine implements only a part of Jinja. [MQTT](docs/MQTT.md) and
  [power and buttons](docs/POWER_BUTTONS.md) describe where templates work and their limits.

## Open work

- A move between filesystems deletes its source while it holds Core. How long that takes for a folder of
  thousands of files has not been measured.
- These differences stay as they are:
  - An expired JWT or an untrusted proxy gets 401 on login, refresh and info.
  - PNG and JPEG downloads need authentication.
  - An uploaded `.ufp` file is stored as it is. Moonraker unpacks its G-code.
  - The metadata records of files that were deleted while phobos was stopped stay stored.
  - `OPTIONS` answers 204 on every path.
  - A POST, PUT, PATCH or DELETE from another website gets 403. Moonraker runs it. See
    [Behind a reverse proxy](README.md#behind-a-reverse-proxy).
- An estimator that `[analysis]` cannot start still stops phobos at startup.
- Some incomplete settings load without a warning: a GPIO power device without `pin`, an HTTP power device
  without its URLs, a sensor without a topic, and unknown option names.
- `notify_sudo_alert` and `notify_cpu_throttled` are never sent. The
  [API table](docs/api/API_COVERAGE.md) gives the reasons.
- v0.15.1 runs on our AD5M, where no version after v0.13.2 has printed. A user reported a real print with v0.14.7.
  Updates from Feather's screen and a long print with heat are not tested by us.
- Failed requests give Moonraker's status and text, with these exceptions:
  - Numbers and lists are refused where Moonraker turns them into text.
  - `printer.*` answers 503 instead of 404 before Klipper connects.
  - A login with an unknown user says "Invalid Password".
  - Errors of Python itself have no counterpart.
  - WLED devices report a failed switch where Moonraker says `ok`.
- phobos is stricter than Moonraker on purpose. A logged-in user cannot list, create or delete users or
  read the API key: that needs a trusted address or the API key. Fluidd asks for both after a login from
  an untrusted address and gets 403. Requests over MQTT that need authentication are refused.
- Not taken over from Moonraker:
  - the 32x32 thumbnail when the slicer wrote none, and QOI thumbnails
  - webcam rotations other than 0, 90, 180 and 270, when an existing webcam is changed
  - overwriting a database backup by name
- Templates lack Jinja's macros, assignment to several names or to an attribute, changing a list in place
  (`l.append`) and whole numbers over 64 bits. These filters are missing: `batch`, `center`,
  `filesizeformat`, `groupby`, `indent`, `pprint`, `random`, `striptags`, `wordcount` and `wordwrap`. A
  tuple prints as a list.
- A connection that a logout left without a user may identify again. Moonraker refuses it.

Behavior that depends on hardware still has to be verified on the devices themselves. Unit tests and
tests on loopback, pseudo-terminals and temporary filesystems do not replace that. The probes of v0.2.1
on the printer ran ARM32 builds on a Cortex-A7 and repeated the measurements of a limited read load.
They prove nothing about optional hardware drivers or other printer models.
