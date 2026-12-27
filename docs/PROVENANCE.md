# Change and verification ledger

Append dated entries. Record the request, change, source evidence, verification
and unperformed checks. Corrections are new entries; do not rewrite an earlier
result as if it had been measured differently.

## 2026-10-22: private security reporting contact

Requested by the user for security scanner enrollment. Added `SECURITY.md`
with the maintainer mailbox and linked it from `README.md`. Verified the
mailbox against the existing enrollment contact and checked the documentation
diff. Runtime code is unchanged; live printer checks do not apply to this edit.

## 2026-10-20: source review and documentation reconciliation

Requested by the user: finish the whole-codebase review and the unfinished
implementation and documentation work. The source at `2ab11b8` contains 69
commits after released `db010e3` (`git rev-list --count db010e3..2ab11b8`).
That range includes native I/O and ownership changes; its commit log records
the individual changes. This entry does not retrospectively certify every
earlier verification claim.

The documentation now separates API-name registration from behavior, removes
unmeasured implementation-completeness grades and stale server-spine plans,
keeps the newer per-call deltas, and identifies historical measurements and
their limits. Source evidence: `src/main.zig`, `src/oracle/replay.zig`,
`conformance/replay.py`, `tools/api_scanner/table.py`,
`src/components/{analysis,extensions,file_manager,mqtt}.zig`, and Moonraker
`900848584374`. The deleted Zig normalizer stays deleted; the Python replay
manifest remains the normalization implementation. Client scanner prose no
longer claims to have tested missing-plugin fallback behavior.

Verification on the `2ab11b8` source with the documentation candidate:

- `zig build test-artifact -Doptimize=Debug`, then the newly built standalone
  artifact with `--cache-dir=./.zig-cache`: 1283 passed, 1 skipped, 0 failed;
  226 fuzz tests. The skipped case requires a real Klippy socket.
- `zig build -Doptimize=Debug`: native daemon built.
- `phobos --dump-api`, followed by `api_scanner coverage` against
  `api/api_surface.json`: endpoints 123/123, methods 130/130 and notifications
  27/27. Reviewed prose changes in the API table generator were regenerated;
  no delta classifications changed.
- Both scanner test directories, run with pytest, tree-sitter and the Python,
  TypeScript and C++ grammars: 78 passed. Regenerating the client matrix from
  checked-in inputs reports 9 known unregistered method names and exits 1 as
  designed. The matrix rows did not change.
- `git diff --check`: clean.

No physical printer, live database, service deployment, privileged profiling,
fresh memory measurement or external update source was used for this entry.
Further implementation commits need their own verification entries.

## 2026-10-20: isolate measurement helpers

Requested by the user as part of finishing the source review. The local
comparison, profiling, load and memory helpers previously reused `/tmp` paths;
profiling rebound a shared Klippy socket, and memory cleanup could signal PID 0
if startup failed. They now keep configurations, fresh databases, sockets,
captures and build prefixes in unique project-local scratch directories. Only
recorded child PIDs can be stopped; teardown bounds its TERM wait before KILL.
Port checks reject invalid values, production port 7125 and an existing HTTP
listener. Python formatting and interpreter sampling live in Python files run
through `uv`, with absent measurements reported as errors.

Source evidence: `scripts/measure-memory.sh`, `scripts/python-memory.py`,
`tools/perf_harness/{common,bench_local,profile,loadtest}.sh`, `report.py` and
`klippy_stub.py`. The stub advertises proxy endpoints for stock Moonraker,
requires an unused explicit socket path and preserves existing files. Local
server fixtures disable announcement fetches and update refresh; the Moonraker
fixture carries an empty USB-ID file to prevent its automatic download.

Verification:

- `timeout 90 bash tools/perf_harness/tests/smoke.sh`: command-double checks
  passed for capture locations, both profiler branches, metric formatting,
  failed builds and loads, invalid/busy/production ports, unowned PID refusal
  and TERM-resistant child cleanup.
- Python helper tests: 10 passed, including malformed-frame recovery over a
  socket pair and refusal to replace an existing Unix path. Scanner tests
  remain 78 passed. Test temporary files were directed below `.scratch/`.
- `bash -n` and ShellCheck passed for the changed shell helpers; Ruff lint and
  formatting passed for the changed Python helpers. Strict mypy passed for
  `klippy_stub.py`, `report.py` and `scripts/python-memory.py`.
- Native Debug phobos connected to the isolated stub. Stock Moonraker
  `900848584374` then reached Klippy-ready and its HTTP objects query returned
  the stub heater temperature 24.31. Both used new scratch datadirs and were
  stopped; no owned process remained. Earlier stock smoke attempts failed on
  an overlong absolute Unix socket path; one also downloaded `usb.ids` into
  its scratch datadir before the fixture was corrected.
- Full standalone Zig suite on the unchanged `2ab11b8` source: 1283 passed,
  1 skipped, 0 failed; 226 fuzz tests. `git diff --check` passed.

No real load run, privileged profiler, printer or live database was used. The
historical performance and memory numbers were not remeasured. Black could not
run because it was absent from the offline package cache; Ruff formatting was
checked without fetching packages.

## 2026-10-20: shared request conversion and source-backed status

Requested by the user: finish the codebase review and use Zig's standard
facilities where they fit. Commit `69cf20c` replaces duplicated handler getters
with `src/json/params.zig`, using `std.fmt` numeric parsers, `std.ascii` and
`std.mem`. The vendor references are Moonraker `900848584374`
`common.py:WebRequest._get_converted_arg` and `_parse_list`. Defaults apply to
absent keys, while a present invalid typed value returns a 400 handler error.

The observable input changes are:

| Handler families and arguments | Before | Current conversion |
| --- | --- | --- |
| Boolean flags: file `extended`/`force`, history `all`, queue `reset`/`all`, webcam flags, update `refresh`/`hard`, MQTT `retain`/`use_prefix`, temperature `include_monitors`, announcements `include_dismissed`, Spoolman `use_v2_response`, server-info `raw` | Several getters accepted integer truthiness or `"1"`, treated other strings as false, or used the default for null. | JSON booleans and case-insensitive `"true"`/`"false"` only, as vendor `get_boolean`; invalid present values fail. |
| Numeric arguments: history pagination/timestamps, gcode count, announcement wake time, webcam FPS/rotation, WLED controls/colors, MQTT QoS/timeout, HTTP spool ID | Invalid strings and null could silently become defaults, zero, or a cleared spool; conversions varied by component. | Decimal conversion with standard parsers; booleans become 0/1 and floats truncate for integer arguments. Signed strings allow surrounding ASCII whitespace and underscores between digits. Invalid values and integers outside i64 fail. Handler bounds still apply; MQTT rejects invalid/non-finite timeouts before I/O. |
| Text arguments: auth credentials/source, database namespace/key, file paths, device/sensor/strip names, update source and proxy/webcam strings | Optional getters sometimes treated wrong types or null as absent; required getters usually rejected them. | Present text arguments must be strings, including optional arguments. phobos deliberately does not reproduce Python `str()` representations such as `None`, `True`, lists or objects. |
| Queue `filenames`/`job_ids` and announcement `subscriptions` | Queue arguments were array-only; missing filenames could act as an empty request and mixed array items were ignored. | Arrays must contain strings. Comma-separated strings are split, trimmed and stripped of empty items; array strings stay unchanged, as vendor `get_list`. Queue `filenames` is required. |
| Raw database `value` and optional read `key` | Null carried data or selected the namespace. | Raw readers preserve that behavior. A stored null is valid; a null read key still selects the namespace. |
| Active spool HTTP and Klipper remote method | Invalid HTTP values could clear the active spool; malformed remote values could do the same. | HTTP POST with no `spool_id` clears it; explicit null or malformed typed input returns 400 without changing it. The remote method explicitly accepts integer/null and rejects other types. HTTP boolean/numeric conversion follows vendor `get_int`; the remote method does not use that conversion. |

Source checks: `core/methods.zig:serverInfoHandler`, the affected component
handlers, `spoolman.zig:handleSpoolId` and `handleSetActiveSpool`, plus the old
getter implementations at `69cf20c^`. The standalone parameter module passed
18 tests with 4 fuzz tests. Integrated handler verification is recorded in the
final gate entry rather than inferred from the helper tests.

User creation also has an explicit storage limit:
`authorization.zig:validateUsername` rejects an empty or dotted username.
`POST /access/user` therefore returns 400 for a dotted name that Moonraker's
SQL user table can store. DataStore dots denote nested paths; names are neither
rewritten nor accepted as nested user records. Loading an invalid persisted
user fails rather than silently omitting it.

The status documentation was checked against integrated source `8d32c78` and
the completed revocation change `84a5609`. Fixed subscription replacement,
Spoolman proxy errors/deadlines and update locking are no longer listed as open
gaps. Full updates execute Git work; web/zip installation and service restarts
remain absent. Analysis reports configured paths but has no executable runner.
Persisted logout/deletion invalidates matching named WebSocket sessions through
`App.onUserLogout` and `Connections.invalidateUser`; protected methods and
notifications remain blocked until reauthentication.

Only reviewed rows in the API generator changed: user creation, zip creation,
announcement refresh/timing, analysis, service actions, full updates, sensor
sampling, MQTT acknowledgments, webcam URL resolution and Spoolman reports and
proxy behavior. Remaining missing features are documented as partial behavior;
they are not claimed as implemented or as new regressions. API registration
coverage remains a separate name check. Printer behavior and historical
performance measurements were not rechecked for this documentation entry.

Documentation verification: native Debug built from `8d32c78`; its API dump
passed the registration gate (123/123 endpoints, 130/130 methods, 27/27
notification names). The per-call table was regenerated after reviewing the
changed deltas, and `api_scanner table --check` passed. The fresh dump also
includes the registered `notify` remote method; both the per-call table and
client method-set artifacts now record it. The Moonraker client-matrix input was
also stale: it used collapsed multi-verb names such as `access.user` and
`server.database.item`. It now uses the pinned baseline's 130 derived method
names, including `get_`/`post_`/`delete_` variants. The client matrix still reports its
9 known unregistered plugin/client methods and exits 1 as designed. The two
scanner suites and measurement helper tests passed together: 88 tests.
No unchanged full Zig suite was repeated for this documentation-only change;
the integrated source gate is recorded separately.

## 2026-10-20: queue locking before notifications and stable start responses

Requested by the user: finish the codebase review and fix the confirmed bugs.
`src/components/job_queue.zig:lockJobs` and `unlockJobs` now use constructor
`clock_io`, matching the dispatch worker's lifetime. Optional notification I/O
no longer disables synchronization. The existing concurrent queue stress test
now runs with notification I/O unset and joins its thread on error paths too.

`handleStart` allocates its accepted response before changing the paused state
or launching a worker. The response remains `loading` when the worker has
already entered `starting`; a failed worker launch returns `paused` and retains
the queued job. This follows the response-before-delayed-callback ordering in
Moonraker `900848584374`, `job_queue.py:start_queue` and `_handle_start_queue`.

The dispatch regression blocks the real owned worker with `std.Io.Event` until
the loading response is checked, then releases and joins it. Separate handler
tests cover every response allocation failure and a zero concurrency limit.
Actual asynchronous queue fixtures use the thread-safe allocator and stateless
store; request arenas remain caller-owned. Cancellation fixtures join before
reading dispatch results.

Verification: the filtered queue run passed 55 tests, including 9 fuzz
harnesses. The broader focused start/timer run passed 15 tests with 2 fuzz
harnesses. `zig fmt --check src/components/job_queue.zig` and `git diff --check`
passed. The Debug standalone suite built with `zig build test-artifact
-Doptimize=Debug` passed in 120.9 seconds: 1424 passed, 1 skipped, 0 failed,
with 262 fuzz harnesses. Printer access and deployment were outside this change.

## 2026-10-20: completed source review and aggregate verification

Requested by the user: take over the interrupted whole-codebase Zig review,
including its parallel work, and finish the fixes. The final source checkpoint
is `6687e3bf999201d66347057d25160e4823de2ad6`. The integrated range
`2ab11b8..6687e3b` contains 41 commits; the earlier 69-commit range is recorded
above. Changes and their evidence include:

- `src/json/params.zig` uses standard numeric, ASCII and slice helpers across
  handlers. The input changes are listed above. Native JSON parsing already
  preserves overflowing exponents as `number_string`; round-trip tests
  disproved the proposed overflow defect, so no extra JSON validator was added.
- `src/util/{process,socket_deadline,deadline_writer}.zig`,
  `components/{klippy_connection,http_get,ws_client}.zig` and `transport/ws.zig`
  use native cancellation, clocks and vectored writes. Process deadlines cover
  final child completion, a WebSocket frame shares one absolute write deadline,
  Klippy releases Core before blocking writes, and shutdown joins owned work.
  Incomplete HTTP response cancellation no longer reaches the standard
  client's `bodyErr().?` failure path. `docs/STDLIB.md` records checked native
  APIs and the remaining platform adapters.
- `src/{http_transport,jsonrpc}.zig` and `server/{connections,notify}.zig`
  serialize borrowed results under Core, screen each batch item, preserve
  upstream errors, replace subscriptions and filter requested fields.
  Pending-auth clients cannot receive protected notifications.
  `components/authorization.zig` rejects untrusted proxy identity, validates
  persisted records, preserves credentials on failed persistence and revokes
  named WebSocket sessions after logout or deletion. The earlier reference
  `84a5609` was integrated as `b1cf22d`; regression tests exercise real local
  WebSocket connections, revocation and reauthentication.
- `src/app.zig`, `config/confighelper.zig`, `store/sqlite_store.zig` and
  `components/{data_store,history,job_queue}.zig` reject invalid startup input,
  keep backend defaults in one place, check SQLite bindings and preserve
  migrated records during nested mutations. History failures propagate;
  queue snapshots own their strings, saves serialize, and queue locks do not
  depend on notification setup. Allocation and scheduling failures preserve
  accepted queue state. Configuration globs use a bounded iterative matcher.
- `components/file_manager.zig` follows safe directory links with recursion
  bounds, keeps linked files read-only and unlocks files after Klippy shutdown.
  Its metadata parser frees per-file scratch before returning owned results.
  The eight-file fixture retained 3,355,620 bytes before the fix and less than
  128 KiB afterward; this measures retained host allocations, not printer RSS.
- `components/{mqtt,mqtt_proto,spoolman,notifier}.zig` bound transport shutdown
  and request waits, validate wire topics, UTF-8 and persisted input, preserve
  scalar payloads and report upstream errors. MQTT echo screening retains
  bounded fingerprints instead of payload copies. Native big integers preserve
  numeric equality without the direct wide-integer cast that failed ARM code
  generation. Spoolman cancellation joins its request worker.
- `components/{machine,update_manager,feather_updates}.zig` serialize Git work
  outside Core, reject competing or printing-time mutations, isolate inherited
  repository overrides and validate Git output. Service failures now reach
  callers without changing reported state. Before-fix probes reproduced both
  a successful response after a failed service command and timestamp overflow
  from an enormous finite timeout; regressions cover both paths.
- `components/{sensor_template,power,webcam,td1,announcements,rss}.zig` bound
  template work, replacement sizes and scan time; honor worker stop requests;
  retain batch results; escape URL credentials; stream UUID name hashing; and
  validate external text before JSON serialization.
- Fresh checkouts now contain the pinned SQLite amalgamation. The version,
  source ID, checksums and absence of local patches are recorded in
  `vendor/sqlite/README.md`; `sha256sum` matches both tracked sources. No binary
  build artifact is tracked. Documentation distinguishes API registration
  from behavior, and `TODO.md` lists remaining feature-sized gaps.

Verification at the final source checkpoint:

- Native Debug built with `zig build -Doptimize=Debug`; `zig-out/bin/phobos`
  is again a static x86-64 Debug binary.
- `zig build -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7
  -Doptimize=ReleaseSafe --prefix .scratch/takeover/arm-final` passed. `file`
  reports a stripped, statically linked ARM EABI5 executable.
- A fresh local clone of `6687e3b` built native Debug with its tracked SQLite
  sources, without a vendor symlink or the Moonraker reference checkout. Its
  working tree stayed clean.
- The native `--dump-api` passed `api_scanner coverage`: endpoints 123/123,
  methods 130/130 and notifications 27/27. `api_scanner table --check` passed.
  These are registered-name checks, not a claim of complete behavior parity.
- The two scanner test directories and measurement-helper tests passed
  together: 88 tests. The shell helper smoke test passed. ShellCheck, Ruff lint
  and formatting, and strict mypy passed for the changed helpers. Python tests
  used a project-local scratch base directory.
- `zig fmt --check build.zig build.zig.zon src` and `git diff --check` passed.
  Commit messages in the unpublished range passed the attribution-text check.

Black was unavailable in the offline package cache. `graphify-out/graph.json`
exists, but `graphify` is absent from PATH, so its update was skipped. No real
load run, privileged profiler, new target memory measurement or physical
printer validation was performed. The final gates use owned local fixtures;
the earlier automatic USB-ID download is recorded above. The printer, its
services, live database, configuration and golden images were untouched during
this takeover. No QEMU, printer restart, deployment, release tag or push was
performed. Hardware transport behavior remains unverified by these host tests;
the remaining feature limitations are documented in `TODO.md`.

Final host gate: `zig build test-artifact -Doptimize=Debug`, then only the newly
built standalone artifact with `--cache-dir=./.zig-cache` under a 600-second
timeout, passed at `6687e3b`: 1428 passed, 1 skipped, 0 failed; 262 bounded fuzz
harnesses. The skip requires a real Klippy socket. This ran without a runtime
test filter. Fuzz harness registration and deterministic execution are not a
sustained fuzzing campaign. No source changed after this gate; the final commit
only appends this verification record.

## 2026-10-20: queue startup and shared Klippy events

Requested by the user: finish the remaining TODOs. `JobQueueCtx.onKlippyReady`
loads a queued job after the vendor's one-second startup delay when
`load_on_startup` is enabled. `onKlippyShutdown` pauses and joins dispatch without
changing `pause_requested`. App configuration now reads and validates the flag.
Evidence: Moonraker `900848584374`, `job_queue.py:_handle_ready` and
`_handle_shutdown`; `src/components/job_queue.zig` and `src/app.zig:onKlippyState`.

`KlippyCtx` now exposes borrowed state, status and gcode callbacks under Core.
Initial subscribed snapshots also reach the status callback. Component callbacks
must queue blocking work. `refreshSubscriptions` refreshes the aggregate after
internal objects are added, outside Core and under the subscription mutex.
The App currently connects the queue lifecycle; subsequent component changes
will add their own consumers.

Verification: new feature tests first failed to compile because the lifecycle
API and event fields were absent. After implementation, the complete standalone
Debug suite passed: 1431 passed, 1 skipped, 0 failed; 262 bounded fuzz harnesses.
Tests cover delayed startup dispatch, shutdown cancellation with both pause
states, seeded/pushed status and gcode callbacks, and a real local third
subscription refresh retaining the client's current objects. `zig fmt` and
`git diff --check` passed. The skipped test requires real Klippy. ARM and physical
runtime verification were not performed for this slice; no printer was contacted.

## 2026-10-21: transport limits, serial deadlines and provider polling

Requested by the user: finish all remaining TODOs. The first integrated group
ends at `bb4d666`, after the queue lifecycle change. It includes:

- `7da97d4`: `util/ws_message.zig` grows the native WebSocket reader lazily to
  10 MiB, rejects larger announced lengths before allocation and restores the
  small buffer afterward. Both regular and raw Klippy bridge sockets use it.
- `c5f257d`: HTTP heads, including partial and keepalive requests, share an
  absolute receive deadline. The deadline is removed before bodies and upgrades.
  Configured CORS domains also allow trusted Origin IPv4 addresses, matching
  the pin's fallback without accepting userinfo or hostname lookalikes.
- `e8aba80`: serial read/write deadlines use native selection, cancellation and
  joining. The PTY fixture verifies silent reads, stalled writes and subsequent
  byte-exact reads without touching physical serial devices.
- `da28b4b`: the existing bounded template evaluator renders text and supports
  injected native positional/keyword callbacks. Full Jinja2 remains excluded.
- `dd67e84`: provider service queries and actions release Core for I/O and
  provider-lock waits. Supervisord substates match the lowercased vendor state;
  periodic polling publishes only changes. `docs/MACHINE.md` records the API.
- `bb4d666`: MQTT owns the startup HOME value before credential rendering,
  preserves the old value on allocation failure and releases replacements.

Evidence: the integrated commits and their regression tests; Moonraker
`900848584374`, authorization, machine/provider and component implementations;
the installed Zig 0.17 HTTP codec and `std.Io` cancellation APIs.

The complete merged Debug suite at `bb4d666` passed: 1450 passed, 1 skipped,
0 failed; 268 bounded fuzz harnesses. The individual transport and serial slices
also built static ARM. No physical printer or external broker was used. Native
WebSocket framing retains its existing fragmented-message limitation; hardware
runtime validation is still outstanding.

During later button development, one lifecycle test omitted its temporary GPIO
root and briefly requested line 2 on host `/dev/gpiochip0` as an input. Closing
the request released it; no output value was sent. The fixture now assigns its
temporary root before startup. The remaining GPIO tests were checked: adapter
opens use temporary roots, and fake event, allocation-failure and fuzz tests do
not open physical GPIO devices. This exception was reported to the user; it is
not included in a claim that all host hardware was untouched.

## 2026-10-21: startup, peripheral queries, thumbnails and update services

Requested by the user: finish the TODO list. Integrated sources through
`205bf4b` add the following behavior:

- `edc92a6`: startup loads one ConfigParser before opening storage, derives
  bind/backend/path from it, then transfers ownership to App. HOME is copied
  before MQTT configuration. Parse and allocation failures retain one owner.
- `1326399`: webcam URLs resolve against native local network state; UDP
  connect obtains the selected source address without sending a packet.
  Wildcard local listeners and bounded DNS support `convert_local`, preserving
  URI credentials, query and fragment. No route-text parser was added.
- `f89beb9`: update refresh windows use local civil time, including future DST.
  The installed `std.Tz` cannot evaluate POSIX footer rules, so C owns the
  `localtime_r` ABI. Isolated child environments test timezone behavior without
  changing the test process environment.
- `500efde` and `b0b6013`: typed V4L2 format/resolution enumeration and bounded
  CAN unassigned-node queries. Transfers, ioctl operations, cancellation and
  close use native I/O; only CAN socket creation/binding lacks a native address
  API. Missing CAN remains an empty result. Service discovery now retries a
  failed initial provider query.
- `65b6b4b`: decoded thumbnail files are replaced atomically under checked
  `.thumbs` paths. Metadata and listings advertise image paths; the HTTP route
  serves exact image bytes with the image MIME type. Base64 payloads no longer
  remain in metadata cache entries.
- `205bf4b`: changed Git sources and successful recovery/rollback restart their
  configured managed services through the validated machine API. Unchanged
  clean sources do not restart. Package runners remain uninjected in the daemon.

Daemon startup enables service polling. A Core-held Klippy startup callback now
precedes initial subscription snapshots, while final readiness remains after
handshake completion. The callback regression checks this startup event too.
The TODO entries above were removed or narrowed to their remaining work.
Owning documents are linked from README. The existing GPL-3.0-only choice now
has its license text copied verbatim from the pinned Moonraker LICENSE.

Verification: the combined standalone Debug suite passed with the daemon/hook
wiring: 1473 passed, 1 skipped, 0 failed; 274 bounded fuzz harnesses. Individual
slices passed static ARM builds and local HTTP, temporary-repository, injected
device-I/O or child-process fixtures. Startup bounded LLVM fuzzing completed
523 runs (29 unique inputs), webcam fuzzing 138 runs (19 unique inputs), both
with `--fuzz=100`; separately compiled uninstrumented C objects avoided the
installed native fuzz backend's sanitizer-link failure. No physical printer,
real update, service restart, camera or CAN interface was used in these checks.

## 2026-10-21: retain published configuration on application errors

Requested by the user while finishing TODOs. New strict component options
exposed an ownership defect: `App.setConfig` published its parser, but a later
error still ran the caller's parser cleanup. App retained a dangling pointer
and could free it again during teardown. Clearing that pointer alone would
leave borrowed component strings dangling too.

`setParsedConfig` now consumes its parser on every call. Errors before
publication free it immediately; errors afterward retain the parser until App
teardown. A failed component application requires discarding App. `setConfig`
limits parse cleanup to its lexical parse block, and `StartupConfig.createApp`
clears its owner before transfer. This supersedes the success-only ownership
contract recorded for `edc92a6`.

Evidence: `src/app.zig:setConfig`, `setParsedConfig`, the late-invalid-option
regression and path-allocation failure regression; `src/main.zig:createApp`.
The before-fix regression failed on the stale published parser. After the fix,
98 config-focused tests passed with 10 bounded fuzz harnesses. The full Debug
standalone suite passed: 1474 passed, 1 skipped, 0 failed; 274 bounded fuzz
harnesses. `zig fmt` and `git diff --check` passed. No printer was contacted.

## 2026-10-21: remaining component and file workflows

Requested by the user: finish the TODO list. The integrated source through
`a62f570` adds these component behaviors and their regression tests:

- Extension agents register connections, exchange correlated requests and
  events, and forward dynamically registered Klippy methods. Requests use
  connection IDs, deadlines and disconnect cleanup. Remote Klippy calls now
  have 16 active tasks and a separate 16-entry pending queue; shutdown cancels,
  joins and frees both. WebSocket fragment assembly now accepts bounded
  fragmented messages, including interleaved control frames. This supersedes
  the fragmented-message limitation recorded above.
- MQTT supports 3.1, 3.1.1 and 5, selected Klippy status topics, credential
  templates and password files, acknowledged QoS publication, unsubscribe on
  the final waiter, reconnect subscription windows and bounded offline writes.
  Sensors replace message readings, expose configured parameter/history
  metadata and sample at 1 Hz. Announcements read local development feeds and
  schedule notifications after 50 ms. Their workers have explicit ownership.
- Spoolman tracks extrusion high-water marks and tool changes, validates the
  active spool on connection and reports bounded pending usage with retries.
  Pending reports remain memory-only; a lost response can cause a retry after
  the remote service accepted a report, matching the vendor's limitation.
- Power options, bounded HTTP templates, GPIO buttons, service binding
  validation and timer APIs are implemented. WLED queries state before
  initialization, retries failed initialization and retains serial readers.
  TD1 performs the errors-file handshake and retains one reader per device,
  with device reboot handshakes and UTC timestamps. PanelDue has a serial
  command queue, responses, file listings, macros and status updates.
- File ZIP creation streams CRC-checked stored or DEFLATE ZIP32 entries into
  an atomic destination. Native directory observation reports external changes
  and invalidates metadata. Requested uploads and OctoPrint selections can
  queue busy jobs, and uploads recheck the loaded-file guard before replacement.
  ZIP size/entry limits, shallow directory selection and fail-closed observer
  exhaustion are documented in `docs/FILE_MANAGEMENT.md` and `docs/STDLIB.md`.
- Web update archives download into private bounded staging, validate paths,
  types and CRCs, then replace or roll back source directories. Persistent files
  survive replacement, and dotted updater names have distinct encoded cache
  keys. Rollback failures complete progress notifications. The two-rename
  replacement gap is documented; it is not a power-loss transaction.
- USB names resolve from a bounded, conditional `usb.ids` cache, including
  Latin-1 input and class names. Cache metadata fingerprints prevent a partial
  write from authorizing an incorrect 304 response. Downloads start only from
  daemon startup. Service bindings reject unavailable and self-owned services.

Evidence: commits `74e9c4d` through `a62f570`, the pinned component sources,
and native HTTP/WebSocket, temporary filesystem/repository, PTY, injected
service/GPIO and allocation-failure fixtures. The merged suite first exposed
one stale PanelDue test expecting the earlier configuration ownership rule;
the assertion now checks that the rejected parser and borrowed values remain
readable until teardown. Two stale source comments were corrected too.

The corrected full Debug suite passed: 1686 passed, 1 skipped, 0 failed;
318 bounded fuzz harnesses. Python scanner/client/helper tests passed 88/88;
measurement helper smoke tests, ShellCheck, helper Ruff and mypy passed.
`zig fmt --check` and `git diff --check` passed. Each component also passed
its isolated host suite and static ARM build; final daemon integration and
the independent clean-checkout gate are recorded separately below.

GPIO exception clarification: the earlier host line-2 request configured
input with both-edge detection and read its value before closing the handle.
No output-value write was issued; physical effects were not measured. Later
GPIO tests use temporary roots or injected events. No printer, external broker,
real update, board restart, deployment or live printer database was used.

## 2026-10-21: complete daemon integration and final verification

Requested by the user: finish all listed TODOs. Source checkpoint `f5f2dd4`
includes injected estimator execution (`6234999`) and the final daemon wiring.
The estimator serializes native cancellable calls outside Core, snapshots
inputs into a private workspace and rechecks the source before atomic
replacement. No default runner, download, automatic metadata analysis or
ready-triggered config dump was added. `docs/ANALYSIS.md` states those limits.

Klippy state, status and gcode callbacks now reach MQTT, Spoolman, power,
PanelDue and analysis readiness. MQTT selectors join the aggregate Klippy
subscription; initial snapshots seed reporting before final readiness. Queue
commits notify power outside the queue mutex. Internal power calls preserve
`force`; button calls enforce internal transport and the handler's Core
requirements. Daemon startup validates service bindings before initial power
states, then starts the owned power/button, sampling, announcement, USB and
observer workers. Teardown joins callback producers and dispatchers before
freeing consumers, and closes storage after its users.

An independent regular-file CLI check exposed a separate stdout defect:
constructing a positional writer for each chunk overwrote earlier chunks.
The shared output helper now uses `std.Io.File.writerStreaming`. A real-file
unit/fuzz regression and compiled CLI checks cover the fix. API dumps also
honor an explicit `-d`, so development checks keep their files under `.scratch`.

`b9e1f46` reconciles TODO, owning documents and curated API deltas with the
implemented source. Only the per-call table and affected client method sets
were regenerated; the pinned API baseline was retained. The client set now
contains 147 methods, including the two internal helpers. Its nine existing
plugin/nonstandard gaps are unchanged. Name coverage is not a claim of full
behavioral conformance. Video/libcamera, rate-limit telemetry, partial power
backends, reverse-DNS authorization and the deliberate exclusions remain
explicit in TODO and the generated table.

Final evidence and checks:

- The working tree and an independent clean checkout of `f5f2dd4` each passed
  the full standalone Debug suite: 1714 passed, 1 skipped, 0 failed;
  324 bounded fuzz harnesses. The skipped test requires real Klippy.
- Native static Debug and Cortex-A7 static ARM ReleaseSmall builds passed
  from tracked SQLite sources. ARM was built into an isolated scratch prefix;
  `zig-out/bin/phobos` remains the native Debug binary. ARM execution was not
  performed. The independent ARM SHA-256 is
  `448279ff575048bc442b5eb1ef48a6c4bcb280ceb78ea3ca54b05e2dd85ba3eb`.
- Compiled CLI output was checked for exact text or parsed JSON, through both
  regular-file redirection and pipes: version, JSON version, CLI Spec, help
  and API dump with an explicit scratch datadir.
- API coverage passed: 123/123 endpoints, 130/130 baseline methods and 27/27
  notifications. The reviewed generated table passed `table --check`.
- Four bounded LLVM-guided WebSocket/MQTT targets passed 70,334 actual runs:
  WebSocket 20,201/135 unique inputs, MQTT parser 30,098/103, malformed
  fragments 10,031/4 and MQTT encoder 10,004/0. Their production source blobs
  are identical at the final source checkpoint.
- Python scanner/client/helper tests passed 88/88. Strict checking with the
  installed tree-sitter types exposed two scanner annotation gaps; `_text`
  now asserts its retained-source invariant, and tuple-router extraction
  reuses the checked function node. The extractor also uses built-in collection
  and optional annotations, as required by its lint rules. Tests and mypy
  passed afterward.
- Helper smoke tests, ShellCheck, Ruff, the table formatter check, mypy,
  `zig fmt --check` and `git diff --check` passed. Black was unavailable in the
  offline cache; Ruff checked the edited table's formatting. Graphify was
  unavailable, so its existing generated graph was not updated.

Commands: `zig build test-artifact -Doptimize=Debug`, the standalone artifact
with `--cache-dir=./.zig-cache`, `zig build -Doptimize=Debug`, and
`zig build -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7 -Doptimize=ReleaseSmall`.
Guided runs used the production modules, LLVM and `--fuzz=10K` with recorded
seeds. API generation and Python checks used the project scratch datadir and
cached dependencies. No physical printer was contacted, restarted or deployed
to; no real update, live database, golden image, QEMU, push or tag was used.
Hardware timing, ARM runtime and performance measurements remain unverified
for these changes. The earlier host GPIO input exception is recorded above.

## 2026-10-21: real printer USB cache compatibility

Requested by the user: check the completed work on the printer. Production
phobos v0.1.2 remained on 7125, PID 6532. Its last print was complete, Klippy
ready and both heater targets zero. The new static ARM binary ran separately
inside the Forge-X 1.4.2 chroot, bound only to `127.0.0.1:7126`. Writable data,
database/WAL copies, metadata fixtures and archives stayed under the owned
`/data/.phobos-check-b7ab325-20261021` directory. The database/WAL source
hashes were stable across copying. The live database was not opened through
SQLite. Announcement feeds used local development mode, update refresh was
disabled and the existing USB cache was copied, avoiding external downloads.
The board's `/tmp` had only 3.3 MiB free, so probe files used the data partition.

The first hardware pass found `/machine/peripherals/usb` returning 500 with
the printer's 730590-byte `usb.ids` cache, version 2026.06.10. The parser
mistook `BIAS` for a vendor because it checked only the first character of a
four-character token. Classification now reuses the complete four-digit hex
validator. A minimal file-backed lookup regression failed with `InvalidUsbIds`
before the fix and passed afterward; the selected-record fuzz case now includes
the auxiliary section too. All 19 USB-focused tests passed, including two
bounded fuzz harnesses. The full host suite passed: 1715 passed, 1 skipped,
0 failed; 324 bounded fuzz harnesses. Static ARM ReleaseSmall and restored
native Debug builds passed. Corrected ARM SHA-256:
`644a1d5cd6a0922730cfd6479ce8546e8a65f4124f61e300cce0ebf78f0e8b6f`.

The corrected binary passed the steady-state hardware checks: matching
26-component sets, real ARM/Forge-X identity, canonical roots, config/gcodes
directory capacity, seven USB devices, camera formats/resolutions, three UARTs,
100 HTTP reads at concurrency two, status subscription pushes, a fragmented
64 KiB WebSocket request, raw Klippy object listing, extension-agent RPC/events
and disconnect cleanup, owned thumbnail/ZIP operations and expected error codes.
All four temperature stores gained four samples over 4.2 seconds. A 3376096-byte
G-code download matched production's length and SHA-256. This compared the new
binary with deployed phobos, not a running vendor Moonraker.

An isolated observer fixture exited with `ObserverUnavailable`. The real kernel
reports `# CONFIG_INOTIFY_USER is not set`; the actual Forge-X configuration
already selects `none`. This is an environment limitation, now documented in
`docs/FILE_MANAGEMENT.md`, rather than a code parsing or ABI failure. A separate
startup readiness race was observed and is verified in the next entry. No
motion, heating, print start, printer restart, firmware restart, power/service
action, real update or production replacement was performed. Probe stops so
far preserved boot ID `6213a6c1-a3b6-4b38-b637-5aa9a116a117`.

## 2026-10-21: Klippy readiness and final printer checks

Requested by the user: check the new code on the real printer. A fresh probe
reported `server.info` ready before the handshake opened the proxy request
gate, so its first object query returned 503. `KlippyCtx.setState` now publishes
startup while its internal ready state seeds subscriptions. Handshake completion
republishes ready after the existing atomic proxy gate opens. State-change return
values and startup/shutdown connection semantics are retained. The behavior is
documented in `DEVELOPMENT.md`.

A deterministic Unix-peer regression pauses the gcode-output subscription. It
failed before the fix because HTTP reported ready during the pause; afterward
it verifies startup with a gated proxy, then ready with a successful object
query. Unit assertions cover republishing an unchanged internal state, and a
bounded fuzz test checks state publication across gate changes. The combined
USB/readiness source passed the full standalone Debug suite in an isolated
checkout: 1717 passed, 1 skipped, 0 failed; 325 bounded fuzz harnesses. The skip
requires the separately gated real-Klippy fixture. Source and build files were
compared with the integration tree before building its hardware artifact.

Native Debug and static Cortex-A7 ARM ReleaseSmall builds passed. The independent
and integration ARM artifacts have the same SHA-256:
`98ee29e4a7f044924e1eb2f3b7a30c633393f896c23c14893029084adb70d67b`.
The integration artifact ran inside the Forge-X chroot on loopback port 7126,
using the copied database and owned data described above. A cold-start poll
observed startup at 1.535 seconds and ready at 2.346 seconds; the first object
query after ready succeeded without retrying a 503. Times include probe launch
and polling and are not a performance comparison.

All 11 final hardware check groups passed: readiness/component sets, system
identity and directory capacity, USB/video/serial/CAN enumeration, 100 concurrent
reads at concurrency two, four temperature stores, normal/fragmented/raw
WebSockets, extension-agent RPC/events/cleanup, owned thumbnail/ZIP fixtures,
error responses, a real G-code download and final readiness. The download again
matched production's 3376096 bytes and SHA-256. The probe log contained startup
messages only. An end-of-run process snapshot showed 3436 KiB RSS, 18928 KiB
virtual size and 12 threads; this is one snapshot, not a memory benchmark.

API 1.5.0, the phobos identity and the non-Python version string remain intentional.
Missing CAN still returns an empty list. The kernel's missing inotify support is
an environment limit; its actual configuration selects observer `none`. Optional
hardware integrations absent from the real 26-component configuration were not
physically exercised. No vendor Moonraker comparison or update refresh was run.
API name coverage passed at 123/123 endpoints, 130/130 methods and 27/27
notifications. Native Debug was restored, formatting and diff checks passed,
and unavailable Graphify was skipped without changing its generated graph.

The owned probe was stopped, its three live-root symlinks were explicitly
unlinked before removing its private directory, and the SSH tunnel was closed.
Port 7126 had no listener. Production PID 6532 remained ready on 7125, with
26 components, no warnings or failures, last print complete and heater targets
zero (extruder 30.55 C, bed 29.44 C). Boot ID remained
`6213a6c1-a3b6-4b38-b637-5aa9a116a117`. The already-running executable and the
installed executable both report package 0.1.2 but have different hashes; neither
was changed here and restart behavior was not tested. `/tmp` still had 3.3 MiB
free. No production replacement, restart, motion, heating, print start, power
action, real update, live database write, push or tag was performed.

## 2026-10-21: package v0.1.5

Requested by the user: cut a new release after the printer checks. Version
`0.1.5` follows the existing annotated `v0.1.x` tags and the repository's existing
GitHub release convention. `build.zig.zon`, README and TODO point to the new
version; `docs/releases/v0.1.5.md` describes the review and integration changes
through `df89cf4`, their checks and retained limits. Packaging changed no source
under `src/` or the build graph. The package version changes generated CLI
metadata; the reported API and implementation identity remain unchanged.

The bumped version passed the complete standalone Debug suite: 1717 passed,
1 skipped, 0 failed; 325 bounded fuzz harnesses. The artifact was built with
`zig build test-artifact -Doptimize=Debug` and run with
`--cache-dir=./.zig-cache`, without a runtime filter. The existing skip requires
the separate host real-Klippy fixture. The preceding 11-group real-printer pass
and cold-start regression are recorded above; the version-bumped artifact was
not redeployed or rerun on the printer.

Zig 0.17.0 built stripped static musl ReleaseSmall binaries for
`arm-linux-musleabihf` with `cortex_a7` and `x86_64-linux-musl` with `baseline`.
The ARM ELF reports Cortex-A7, ARMv7 and hard-float EABI. The native release
binary reports JSON package version `0.1.5`; its compiled API dump passes
123/123 endpoints, 130/130 methods and 27/27 notifications. Native Debug was
rebuilt and restored in `zig-out/bin/phobos`, also reporting `0.1.5`. Formatting
and diff checks passed. No API documents or unavailable Graphify output were
regenerated.

Release assets are held in the ignored `.scratch/releases/v0.1.5/assets/`
directory, with a verified `SHA256SUMS` file:

- `phobos-v0.1.5-arm-linux-musleabihf`, 2583596 bytes:
  `809436f960a25ba5f2d35e9a5cd15b57901b4a46426eb37e8875d22eb279cd8a`.
- `phobos-v0.1.5-x86_64-linux-musl`, 2708392 bytes:
  `c511eab7a693785340b4a46266281e922f6d872ba1833bdcd7b634cce83202e2`.

Remote main was fetched and confirmed to be an ancestor before publication.
Release publication uses an annotated tag and a normal fast-forward push. No
printer deployment, restart, control action, live database access or image
mutation was part of packaging. Optional hardware, current performance and
production restart behavior retain the verification limits recorded above.

## 2026-10-21: integration audit and minor release v0.2.0

Requested by the user: integrate local branches and clones, preserve drafts,
clean obsolete workspaces, and cut a minor release. The current published
checkpoint was v0.1.5 (`861c6af`); its push and release assets were already
complete. This release changes package metadata and documentation only.
The reviewed daemon source remains unchanged from that checkpoint.

Forty scratch repositories were inventoried. Their intended changes were already
incorporated or superseded by the reviewed source and ledger entries above.
All repository refs were preserved in verified Git bundles; non-cache working
files were also archived with SHA-256 manifests before 38 inactive clones were
removed. The intentionally dirty `deadline-before` negative fixture and the
small Git probe fixture remain in place. Vendored sources and active/shared
workspaces were retained. Preservation records live outside the repository at
`../.integration-archive/20261021/preservation.json`.

Verification: the version-matched standalone Debug artifact passed 1717 tests,
with one hardware-gated skip, zero failures and 325 discovered bounded fuzz
harnesses. The ordinary build runner timed out at its documented 220-second
limit. A separate run of the prior v0.1.5 test artifact had one simulated-Klippy
connection failure; the version-matched full run passed. The scanner and
measurement suites passed 88 Python tests with all three language grammars.
Formatting and diff checks passed. The release API dump registers 123/123
endpoints, 130/130 methods and 27/27 notifications.

The external 54-event golden replay reports seven mismatches on both v0.2.0
and the published v0.1.5 binary. Detailed comparison identifies two intentionally
registered optional components (`octoprint_compat`, `update_manager`), the
harness's checkout-prefix path normalization, and a USB device count of 26
instead of the captured 32 with identical key schemas. The strict oracle and
original capture were retained; this replay is not reported as passing.
Graphify is unavailable. No fresh performance measurement or physical optional
device test is claimed.

Static ReleaseSmall binaries built for x86-64 Linux musl and Cortex-A7
ARM hard-float. JSON package identity is `0.2.0`. Checksums:

- ARM: `5bb67a878c91f5fe16676460785ddafe61e42ab7b7e3bc75d0d587e75c58d370`.
- x86-64: `003602f417a90d8146267f5e95d6c6aad7e9e2c10bed21bdf53adf07971ac626`.

The exact ARM release binary passed a read-only probe in the existing printer
chroot on loopback port 7126, using a consistent SQLite backup and private
writable data. Klippy reached ready; twenty read requests succeeded; no
components failed; the last print was complete and both heater targets were
zero. The private probe was stopped before production installation.

## Production installation

v0.2.0 now serves `http://192.168.0.150:7125` through the existing
`/data/phobos-run.sh` launcher. Before replacement, the exact running v0.1.2
executable, previously installed binary, launcher and stopped database including
WAL/SHM files were preserved at `/data/phobos-backups/v0.2.0-20261021/`.
The launcher was replaced atomically; printer configuration and init scripts
were unchanged. Production PID 10891 maps the ARM asset checksum above.

Twenty read requests plus HTTP and WebSocket readiness/object queries passed.
No components failed; the last print remained complete and both heater targets
remained zero. The board boot ID is unchanged. Only the Phobos daemon was
restarted. The private probe and its copied data were removed. Reboot
persistence was not tested; no board reboot or printer control command was sent.
## 2026-10-21: SQLite 3.54.1 and version-matched test setup

Requested by the user: update SQLite to the latest stable version while adding
ARM variants and refreshing performance evidence. The official download and
release-history pages list 3.54.1, released 2026-10-16. The unpatched amalgamation
replaces 3.47.0. Its source ID, archive URL, archive/source SHA3-256 and file
SHA-256 values are recorded in `vendor/sqlite/README.md`. Both official SHA3
values were checked before copying the source and header into the vendor tree.
The upstream C file retains its original trailing whitespace at line 23 so its
published hash remains verifiable; first-party diff checks exclude that file.

The package version advances to 0.2.1 for these new runtime assets rather than
replacing the published 0.2.0 binaries. A regression queries the linked library's
`sqlite_version()` and `sqlite_source_id()` through the existing C bindings.
All store, migration, rollback, malformed-record and persistence tests pass.

The first complete run exposed an existing simulator setup race: the peer's
handshake signal could precede the bridge's proxy gate, causing the immediate
internal PanelDue/power test to fail with `KlippyDisconnected`. The shared test
constructor now waits for that existing gate after the simulator signal, using
its bounded connection helper. No production handshake behavior was changed.
The repeated complete standalone Debug suite passed 1718 tests, with one gated
real-Klippy skip, zero failures and 325 bounded fuzz harnesses. Commands were
`zig build test-artifact -Doptimize=Debug` and the selected standalone artifact
with `--cache-dir=./.zig-cache`, under a timeout and without a runtime filter.

Static ReleaseSmall builds passed for Cortex-A7 ARM hard-float and baseline
AArch64. The Cortex-A7 candidate SHA-256 is
`5f878845076f575756b0ba2239a82ba5e00b30ff22d6ec7634790836673957cf`.
Native Debug was rebuilt after the cross-builds. Architecture-matrix checks,
fresh host/printer performance measurements and final release evidence follow
in later entries. No deployment, live database write, printer control action,
board reboot, image mutation or QEMU execution was used for this change.

## 2026-10-21: release profiles, measured performance and v0.2.1

Requested by the user: build common ARM floating-point variants and AArch64,
refresh owned documentation/API coverage, run independent host load tests and
real-printer benchmarks, then publish a new release. The SQLite runtime update
is recorded above. Existing v0.2.0 release assets and the production installation
are preserved.

`scripts/build-release.sh` builds seven static musl ReleaseSmall profiles in
isolated scratch prefixes: ARMv6/VFPv2 hardfp, ARMv7 pure software float,
ARMv7 mixed C softfp, generic ARMv7/VFPv3-D16 hardfp, Cortex-A7 hardfp,
baseline AArch64 and baseline x86-64. ELF class, endian/machine, static linkage,
ARM argument ABI and FPU/SIMD attributes are validated, then checksums checked.
Negative checks rejected incompatible build options, wrong ELF/ABI/dynamic
artifacts, damaged checksums and output outside the scratch root. The helper
does not deploy or execute foreign targets. Native Debug was restored afterward.

The pinned compiler lowers Zig `musleabi` math through software helpers.
`-Dsoftfp=true` applies `-mfloat-abi=softfp` to all C sources, including the C
test fixture, and requires VFPv3-D32. During physical history comparisons the
initial mixed build returned zero for SQLite REAL columns. A five-case C/Zig
probe reproduced a full-LTO calling-convention mismatch: C used VFP registers
while Zig still used the base integer-register ABI. The LTO probe failed all
five bit-pattern comparisons; the no-LTO probe passed all five on the printer.
Only the mixed softfp release profile now disables LTO. The opt-in
`float-abi-probe` build step preserves that executable regression check without
building it during ordinary application builds. Its corrected probe passed
on Cortex-A7 and native x86-64. Four build-policy tests pass, including two
bounded fuzz harnesses. Six existing matrix hashes stayed byte-identical.
The corrected softfp asset is 2,803,364 bytes, SHA-256
`cec0c671958159744d421705c4afdf92cd267b52e5fa26fb02b285c4e914ce99`.

The exact Cortex-A7 and portable x86-64 asset hashes are respectively
`5f878845076f575756b0ba2239a82ba5e00b30ff22d6ec7634790836673957cf`
and `ce21f105069d049e42ce5d40b8bc12b4fb6d9ba1ebb75e27588ced86165c1a93`.
The latter matches an independent build from the SQLite candidate source.
All seven final assets passed the helper's verify-only mode and SHA-256 checks.
The five ARM32 assets also passed startup, real object queries, 20 actual
copied history rows and floating-point totals/field equality, directory
capacity and JSON package-version checks inside the Forge-X chroot. ARMv6
execution on ARMv7 is not a native ARMv6 certification. AArch64 was not run.
Exact profile hashes and hardware scope are in `docs/perf/arm32-smoke-v0.2.1.json`.

Fresh native API registration coverage remains 123/123 literal paths,
130/130 JSON-RPC methods and 27/27 notifications. The source contains 125
endpoint registration records, including two dynamic callsites; 117 records
enable HTTP, with 116 literal HTTP paths. Documentation now distinguishes
those counts from target/runtime support. Table generation/check passed;
generated API and client artifacts are byte-identical, so none was rewritten.
The client matrix retains its nine plugin/nonstandard gaps rather than
claiming behavioral completeness. Moonraker pin `900848584374` is unchanged.
The complete daemon suite is 1718 passed, one gated real-Klippy skip, zero
failed and 325 bounded fuzz harnesses, as recorded in the preceding entry.
All 100 Python scanner/measurement tests pass with the documented language
grammars installed. An initial combined invocation omitted the TypeScript/C++
grammars; that was a test-command dependency error, not a scanner code failure.
Ruff, Black, explicit-package-base type checks and the complete shell-helper
smoke checks pass. Zig formatting and first-party whitespace checks pass.

Fresh host benchmarks used the exact portable x86-64 ReleaseSmall asset and
full pinned Moonraker on Python 3.12.12/Tornado 6.5.5/SQLite 3.50.4, sharing
one Klippy stub and equivalent seeded independent SQLite fixtures. The host
was Ryzen 9 9950X, 16 cores/32 logical CPUs, CachyOS Linux 7.2.10-1-cachyos.
No cross-compile or printer load generator ran during this quiet window.
Thirty ten-second measured trials all returned successful HTTP status,
3,796,280 requests total. Unlimited eight-worker server-info throughput had
trial medians 109,645.7/s for phobos and 11,065.6/s for Moonraker. At matched
5,000/s the median trial p99 was 0.178 ms and 0.833 ms. Those are complete
loopback workloads with different response sizes, not server-only ceilings.
The independent mix excludes Klippy; a separate query workload exercises the
stub round trip. Idle RSS was 6,112 KiB for SQLite phobos, 5,448 KiB for its
file backend and 59,468 KiB for full Moonraker. Samples and limitations are
in the current PERFORMANCE/MEMORY reports and checked-in JSON summaries.

The first host attempt exposed a report-format bug: actual Vegeta 12.13 uses
`50th`/`99th` percentile keys, while the formatter and fake fixture expected
`50`/`99`. The formatter and fixtures now use the real schema, with a regression
test. The incomplete attempt was discarded from comparison, and all 30 trials
were restarted. The plotter now accepts measured JSON, validates matched
workloads/repetitions, shows trial ranges and writes portable input hashes.
Old hardcoded graphs and unresolved-symbol flamegraphs were removed from the
current report; Git history retains them. Five new figures were visually checked.

The physical comparison ran published v0.2.0 and the exact v0.2.1 Cortex-A7
asset sequentially on loopback 7126 inside Forge-X 1.4.2/Linux 5.4.61, two
Cortex-A7 cores and 110,404 KiB RAM. Production v0.2.0 stayed on port 7125.
Independent database/WAL copies were made from a stable snapshot without
opening the live database for write. Automatic queue loading/transition and
update refresh were disabled. Forty-two eight-second read trials completed
with 100% HTTP success. The controller used SSH/WiFi, so timings include that
transport; the bounded eight-worker mix at requested 100/s reached about 83/s.
No speedup/regression claim is made from these short networked trials.
Candidate idle RSS was 3,100 KiB, sampled peak load RSS 5,056 KiB; board
MemAvailable remained at least 49,540 KiB. Production readiness, print state,
heater targets and a 16 MiB available-memory floor were checked throughout.
No second full Moonraker was started on this small board.

The private printer directory, copied databases and owned binaries were removed
after stopping all probe/sampler processes; the SSH tunnel was closed. No 7126
listener remains. Production PID 10891 still maps `/data/phobos-v0.2.0`.
Final HTTP checks report Klippy ready, no failed components or warnings, last
print complete, extruder 31.27 C/target 0 and bed 30.23 C/target 0. Boot ID
`6213a6c1-a3b6-4b38-b637-5aa9a116a117` is unchanged. No motion, heating,
print start, update, Klipper restart, firmware restart, host power action,
board reboot, live configuration change, golden-image mutation or QEMU was used.

Remaining differences are documented as identity (API 1.5.0, phobos software
version and Python stub), deliberate behavior (empty CAN discovery, optional
registered components and no-op power actions), or environment (host CPU,
kernel, device set and filesystem). The mixed-softfp ABI mismatch and Vegeta
formatter failure were code/build bugs and are fixed. Feature limits remain
listed in TODO and the release notes. Long soaks, large transfers and optional
peripheral hardware were not benchmarked anew. `graphify-out/graph.json` exists,
but `graphify` is absent from PATH, so its update was skipped; that directory
is not a release deliverable. v0.2.1 contains these verified changes and seven
binary profiles; it is not installed on the printer.

The user additionally requested explicit better-direction labels. Every new
figure now says higher is better for throughput, lower is better for latency
and RSS, or lower at matched throughput is better for CPU. Tables repeat those
directions and identify measured host winners. Printer results explicitly state
that the short transport-sensitive comparison has no clear overall winner.
The 22 measurement-tool tests pass after the label update.

## 2026-10-21: production v0.2.1 and hosted build/release checks

Requested by the user: deploy v0.2.1 and provide CI for builds and releases.
The printer was ready, the last print complete and both heater targets zero
immediately before installation. The exact downloaded Cortex-A7 release asset
was checked against SHA-256
`5f878845076f575756b0ba2239a82ba5e00b30ff22d6ec7634790836673957cf`.
The previous running executable and launcher were copied to
`/data/phobos-backups/v0.2.1-20261021T040155Z/`. After the old daemon stopped,
the database and any remaining WAL/SHM files were copied through the chroot
paths. The new executable and launcher were installed by rename. No printer
configuration or init script was changed, and no board/firmware/Klipper restart
was sent. PID 2243 now serves port 7125 from `/data/phobos-v0.2.1`; its hash
matches the published asset. Twenty read-only HTTP checks and three WebSocket
checks passed, including live objects and directory capacity. Klippy is ready,
there are no failed components or warnings, the last print remains complete,
heater targets are zero and boot ID `6213a6c1-a3b6-4b38-b637-5aa9a116a117`
is unchanged. Boot persistence was not tested.

The repository had no hosted workflows. `.github/workflows/ci.yml` now checks
main pushes, pull requests, annotated version tags and manual dispatches.
Compiler archives are pinned to Zig 0.17.0 and official SHA-256 values for
x86-64/AArch64 Linux. Python 3.12 development dependencies and transitive
hashes are locked by `uv.lock`. Workflow actions use full commit references;
ordinary jobs have read-only repository access and checkout does not retain
credentials. Only the final tag publisher can write repository contents.

CI runs formatting, build-policy tests, vendored SQLite source hashes, all
Python tool tests, API registration and generated-table checks. It runs the
complete daemon suite in x86-64 Debug/ReleaseSafe and native AArch64
ReleaseSafe. Each of the seven release profiles builds and validates separately.
Exact x86-64/AArch64 assets and C/Zig floating-point probes execute natively.
All profile artifacts are combined into a checked release bundle. Tag
publication requires matching package/versioned notes, an annotated tag at
the checked commit and reachability from main. Only a tag-push event publishes.
The publisher first uploads a draft, downloads its assets, checks ELF/checksums
and both manifests, then publishes. Existing releases are never clobbered.
CI has no printer credentials and performs no physical deployment or QEMU work.

The test-artifact build step now installs `bin/phobos-tests` under its chosen
prefix. `scripts/test.sh` runs that exact artifact under a timeout instead of
selecting a cached file by modification time or using the build-listen runner.
Local Debug verification passed 1718 tests, one gated skip, zero failures and
325 bounded fuzz harnesses. Four build-policy tests pass, including two fuzz
harnesses. All 109 Python tests pass, including nine new release preparation
checks for complete assembly, corrupt/missing data, profile/version/name
validation, output containment and release-note targets. The tests caught an
asset-name regex that omitted the x86-64 underscore and an invalid dotted
repository owner; both were fixed before CI publication.

Local release preparation assembled the seven exact published artifacts and
passed the existing ELF/ABI/checksum verifier. Zig formatting, Bash syntax,
ShellCheck/actionlint, Ruff, Black and the changed Python tools' type checks
passed. The CI installer downloaded and verified the official x86-64 compiler
archive successfully. Hosted workflow results are verified after pushing these
workflow files; these local checks do not claim hosted execution in advance.

The first hosted check passed all 109 Python tests and lint/type gates, then
failed the shell smoke step because the Ubuntu image lacked `rg`. The checks
job now installs ripgrep and ShellCheck explicitly and lints the shell helpers;
the smoke requirement was preserved.

## 2026-10-21: hosted fixture progress and failure cleanup

Continuing the requested build/release CI verification, hosted run 39544079023
exposed two fixture bugs. Bash 5.2 inherited the failed measurement's exit status
through a bare `return` in `stop_child`, so errexit stopped cleanup after the
first child. Returning explicit success preserves cleanup of the remaining
owned children. A focused two-child EXIT-failure fixture now runs in the smoke
suite. The full smoke suite passes with Ubuntu's Bash 5.2.21 as well as the host
shell; ShellCheck and actionlint pass. Expensive CI tests now depend on the fast
checks job, and every shell fixture is included in ShellCheck.

All three hosted daemon suites timed out at the MQTT HTTP integration test.
`Io.async` can run inline after the CPU-based async worker budget is exhausted;
the fixture's blocking accept loop therefore prevented initialization from
returning on two-core runners with MQTT workers already active. The HTTP fixture
now requests `Io.concurrent`, closes its listener if scheduling fails, and sets
its async budget to zero so this mistake cannot be hidden by a larger host.
Its WebSocket emitter also requests concurrent progress. The existing MQTT HTTP
test reproduced the old hang under `taskset -c 0,1` with an eight-second timeout;
the fixed fixture passed the same compiler-filtered test under two CPUs.

Full-suite execution also exposed nondeterministic allocation counts in the
MQTT status failure fixture. An outer `FailingAllocator` rejects resizing and
remapping so arena growth must allocate consistently. The test still injects
each allocation failure and checks all releases through the testing allocator;
the ReleaseSafe compiler-filtered regression passes. No production MQTT logic
or CI gate was disabled.

## 2026-10-21: bounded temperature-store allocations

Requested by the user: reduce memory further and assess the local MISRA-Zig
rules. `DataStoreCtx.ensureSensor` now allocates target, power and speed rings
only when those fields are reported or already tracked. `putRing` reserves the
exact JSON array length and reads chronological deque entries directly. The
handler's full-capacity floating-point scratch allocation and repeated array
growth are removed. Sampling cadence, configured capacity, rounding, late-field
history and optional response fields are preserved.

Two allocation regressions were run before the fix and failed, along with the
new unused-buffer assertion in the existing bounded fuzzer. Identical x86-64
inputs under `std.testing.FailingAllocator` requested 39,909 bytes before and
11,109 after for a plain sensor. A wrapped full 1,200-value response retained
135,816 bytes before and 100,872 after in its request arena. The regression
budget is architecture-aware and also checks first/last samples and late fields.
The Forge-X field layout removes eight unused 1,200-element f64 rings, a
calculated 76,800 bytes of payload. These allocation figures are not RSS claims.

The static Cortex-A7 ReleaseSmall candidate SHA-256 is
`999bcbe75d4bd73f01009f3d76af537e47fb59918267dbe35160b4af2eb51503`.
It and the published v0.2.1 asset ran separately inside the Forge-X 1.4.2 chroot
on loopback 7126, using separate copies of the existing probe database, equal
settings and disabled automatic updates/queue actions. Each matched 20-second
read probe returned all four expected sensor field sets, about 20 new samples
and valid directory capacity. Median RSS over the final ten of 21 samples was
2,984 KiB baseline and 2,712 KiB candidate. This is one short pair, not a general
RSS guarantee or a full-window hardware soak. Exact sample/field counts and
hashes are in `docs/perf/temperature-memory-20261021.json`.

Both private probes stopped and their owned data directory was removed after
capturing logs. Production v0.2.1 PID 2243 stayed on 7125 with its published hash,
Klippy ready, no failed components or warnings, the last print complete and
both heater targets zero. The board boot ID remained
`6213a6c1-a3b6-4b38-b637-5aa9a116a117`. No printer controls, board restart,
live-database connection or production configuration changes were used.

The local MISRA-Zig handbook's rules 21.3/22.1/22.2 support explicit allocator
ownership and balanced resource release. Its checker failed to compile with
Zig 0.17 at `tools/misra_lint.zig:480` (`asterisk_asterisk` token), so the review
was manual and claims no compliance. No files in that project were changed.
History's load-all-before-pagination path remains a measured-next candidate;
its backend semantics were not changed without a matching fixture.

Final local Debug and ReleaseSafe standalone suites each passed 1,720 tests,
one existing real-Klippy skip, zero failures and 325 bounded fuzz harnesses.
Four build-policy tests and all 109 Python tests pass. The host Debug executable
was rebuilt after the isolated ARM build. Formatting, ShellCheck, actionlint,
the Ubuntu Bash 5.2 smoke suite and the fresh API/table checks pass: 123/123
endpoints, 130/130 methods and 27/27 notifications. Generated coverage docs
needed no edits. `graphify-out/graph.json` exists but `graphify` is unavailable,
so no graph update was run or treated as a deliverable. Hosted CI is rerun on
the pushed fixes; publication remains restricted to a future annotated tag.

The next hosted run (39546487029) passed checks and both x86-64 suites, but its
ReleaseSafe log showed 1,718 passed and three skipped: the real-Klippy fixture
plus the two TLS fixtures because socat was absent. The daemon jobs now install
OpenSSL and socat explicitly, preserving execution of certificate/hostname and
MQTT TLS checks. Local suites already had these peers and passed those tests.
This dependency correction changes no daemon code or skip conditions.

The AArch64 daemon suite also passed 1,718 tests with the same three skips;
the job failed afterward because setup-uv tried to save a dependency cache
that a Zig-only job had never created. Dependency caching is disabled in the
shared setup action so Zig-only jobs have no Python cache post-step dependency.
Actionlint passes after both workflow corrections. Native AArch64 execution
found no daemon failures in that run.

Hosted run 39547485348 executed both TLS fixtures successfully on x86-64 and
AArch64. ReleaseSafe on both architectures exposed a file-listing fixture that
assumed the real directory was visited before its in-root alias. `RootWalker`
deliberately keeps the first canonical directory it encounters, as the adjacent
linked-directory test already permits. The fixture now accepts either complete
representative path set while still asserting exact count, sorted paths,
deduplication, every file size and linked-file permissions. Escaping/dangling
link checks and copy-content checks are preserved. The ReleaseSafe
compiler-filtered regression passes locally. Production traversal is unchanged.

Profile builds now run independently of daemon suites after checks pass, so
cross-compilation does not wait on unrelated test compilation. Packaging has an
explicit dependency on all suites as well as builds and native smoke checks;
any failure still blocks both the combined bundle and tag publication.
Actionlint validates the revised dependency graph.

## 2026-10-21: history-page and encoded-record allocation reduction

Continuing the user's memory/performance goal, the copied printer database has
266 legacy history rows. An exploratory optimized, symbolized host CPU profile
of the independent read mix found allocation, resizing and copying dominating
the populated-history path. Unfiltered SQLite history pages now order scalar
IDs first and decode only selected records. KV shadows preserve migrated-row
precedence. Noncanonical/non-object KV data, time filters and other backends
retain the namespace path. SQLite record reads decode the column before
finalization rather than retaining a duplicate encoded blob; the returned JSON
owns its strings. No database schema or wire format changed.

Both allocation regressions failed before the fixes. The 20-job page from 200
KV jobs with 4 KiB payloads retained 1,396,192 bytes before and 235,698 after;
one 64 KiB JSON read retained 393,638 before and 149,834 after. These are native
request-arena bytes, not RSS. The SQLite read fixture verifies owned payloads
after replacing the database record. Real-handler differential tests exercise
legacy/KV precedence, filters, both orders, negative/large offsets, unlimited
queries, noncanonical keys, non-object values and corrupt JSON. The new store
operation also passes allocation-failure injection and bounded differential
fuzzing. Debug and ReleaseSafe each pass 1,725 tests, one real-Klippy skip and
zero failures, with 326 fuzz harnesses. API registration remains 123/123
endpoints, 130/130 methods and 27/27 notifications.

The profiling build flag previously suppressed LTO with symbols. It now retains
the selected release LTO policy, including the existing mixed softfp exception;
Debug still disables LTO. Four build-policy tests, including two fuzz harnesses,
pass across all optimization modes. The profile helper now uses ReleaseSmall,
user-space cycle sampling, a load warmup, load-process completion and a nonempty
100%-success gate. It retains load reports, flat CPU reports, raw/folded stacks
and the SVG. Smoke tests cover both profiler branches and rejection of failed
loads/requests; ShellCheck and the full smoke suite pass.

A private Forge-X Moonraker smoke probe reached Klippy-ready on loopback 7126
and returned 20 history records using a copy of the existing probe database.
Its RSS was about 35 MiB and board available memory remained above 16 MiB.
The probe used owned config/log/gcode directories, no update components and
disabled queue transitions. Its chroot Python symlink initially prevented the
owned-process stop check; resolving that symlink inside the chroot corrected
cleanup and the probe stopped. Production phobos stayed ready on 7125 and the
boot ID was unchanged. `/proc/config.gz` reports `CONFIG_PERF_EVENTS` disabled,
so hardware comparisons use process CPU/RSS counters; resolved CPU sampling is
performed on the host. Final matched load measurements follow these fixes.

The host permits self-launched user-cycle counters but restricts attachment to
another process. `PERF_SUDO=1` therefore elevates only perf collection/decoding;
the owned server and generator keep the caller's identity. No host profiling
sysctl or capability was changed. The helper documents this mode and its smoke
fixture uses a sudo command double to check argument forwarding and cleanup.
ShellCheck and the complete helper smoke suite pass with the new mode.

## 2026-10-21: avoid preparing JSON validation for empty history

The controlled memory/performance study exposed avoidable SQL preparation in
the page path even without KV history. The query now selects key/value only;
`std.json.validate` checks actual KV bytes before selecting the fast path.
The malformed-record differential test remains, and the allocation-failure
fixture now includes a nested KV record as well as migrated rows. Debug and
ReleaseSafe each pass 1,725 tests, one real-Klippy skip and zero failures,
including 326 bounded fuzz harnesses. The 200-KV-job allocation fixture retains
235,146 bytes in Debug and 235,578 in ReleaseSafe; the 64 KiB read retains
149,834 in both. Formatting and diff checks pass.

Following the user's MISRA-Zig suggestion, the current local checker compiled
with Zig 0.17 and scanned all 80 source files. Its 2,339 syntax findings include
tests and arena-owned allocations. The handbook's explicit ownership, bounded
input and matching-free rules informed this review; syntax findings were not
treated as confirmed bugs or a compliance score. Memory documentation records
the checker update, allocation measurements and the remaining full-history
fallback costs. No unrelated rule rewrites were made.

## 2026-10-21: preserve nullable migrated history end times

The real-printer comparison found two records in the first 20 whose SQL NULL
end times became zero. The shared SQLite row mapper now checks the column's
storage class before reading a double. The existing minimal SQLite binding
adds `SQLITE_NULL` and `sqlite3_column_type`, matching the vendored header at
lines 5408 and 5638. No schema or stored value changed.

The new regression failed with `0` instead of `null` before the fix. It checks
NULL, real zero and a fractional timestamp through single reads, namespace
reads, pages and the public history filter handler. The bounded differential
fuzzer now includes nullable times and `before` filters. Debug and ReleaseSafe
each pass 1,726 tests, one real-Klippy skip and zero failures, with 326 fuzz
harnesses. Formatting and API coverage pass (123/123 endpoints, 130/130 methods,
27/27 notifications). The host Debug executable was restored after the isolated
Cortex-A7 ReleaseSmall build.

The final static ARM binary has SHA256
`c3afd1bcdb905ccb2661689d2e1762550c4dc67fa3670ecfd61bf0c5388cb755`.
Private chroot probes on loopback 7126 match the actual Forge-X Moonraker in
seven semantic response comparisons: default and ascending pages, a huge
offset, `since`, `before`, all 266 jobs and one unfinished job. All seven null
end times survive; `before` returns 259 completed rows. The portable parity
record stores counts and response hashes, not private job payloads. Both
probes stopped, production remained ready with zero heater targets, and the
board boot ID stayed unchanged. A final load comparison follows this fix;
the earlier optimized host CPU profile remains tied to commit a6a3aef.

## 2026-10-21: final memory, load and profiling report

The user's memory/performance goal now has a final-build Cortex-A7 comparison
with actual Forge-X Moonraker, and separate versioned host/profile captures.
The final f34d601 printer study contains 45 eight-second trials, 12,240
successful requests and three fresh-process repetitions per backend. The
75/s independent mix uses 4.883 ms CPU/request versus 10.783 in 39386ca and
12.050 in Moonraker, reductions of 54.7% and 59.5%. Maximum sampled load RSS
is 3,532 KiB versus 4,792 and 37,080. Each process starts from the same private
266-job seed and 64 KiB record, common core config and disabled queue actions.
Minimal-config component/default differences, the stronger credential-list
policy, Python/API identity and private-path warnings are explicitly classified.
The final candidate matches Moonraker's history responses in every repetition;
the baseline retains its documented nullable-time bug.

The a6a3aef host study retains all 57 trials and 803,711 successful requests,
including three under-rate trials and unfavorable empty-store CPU results.
External desktop contention prevents an isolated-host performance verdict.
The earlier adaptive same-binary control is recorded as a different protocol,
not used as an uncertainty bound. Both matched ReleaseSmall/LTO CPU profiles
use the same populated fixture at 1,200/s, frame pointers, 1,999 Hz user-cycle
sampling and a 30-second window. There are zero lost samples; unknown leaf
cycle weights remain 2.08% and 1.98%. Flat reports, SVGs, hashes and load
reports accompany the summaries. The real maintained profile helper also
completed its five-second capture with 10,800 successful requests and cleanup.
The embedded FlameGraph plotting code retains its CDDL notice/license.

Memory/performance docs now identify source commits, units, better-direction
labels, repetition ranges, actual rates, CPU/request, sampler resolution,
smaller probe configuration and retained limitations. README links to those
versioned results; TODO names the exact test-artifact runner. The harness
documents owned private Moonraker setup and its initial-refresh behavior.
Portable JSON, figures and mismatch classifications are published without
database files, private job bodies, raw load binaries or perf.data. JSON,
success/count/parity checks, plot-input hashes, PNG signatures, Markdown links,
formatting and diff checks pass. Plots and flamegraphs were visually inspected.
The final local MISRA checker scan covers 80 files with 2,342 syntax findings;
it is a memory-review input, not a compliance or defect-count claim.

The code CI run https://github.com/maci0/phobos/actions/runs/39571925685 passed
all suites, seven build profiles, native x86-64/AArch64 smoke and packaging.
Debug and ReleaseSafe each pass 1,726 tests, one real-Klippy skip and zero
failures, with 326 bounded fuzz harnesses; API coverage remains complete.
No further source edits followed those gates. The host Debug binary is restored.

All private probes, samplers and tunnels stopped. The owned printer work
directory was removed after verifying its marker, absent PIDs, closed 7126
listener and unchanged boot ID. Eight production reads passed at final verification.
The final counter snapshot records 62,040 KiB available board memory and
production VmRSS/VmSwap of 2,712/1,192 KiB; board free swap reached zero during
the final study. Probe-only RSS is not a claim that the board or production
stayed fully resident. No swap settings changed. Production remains the
published v0.2.1 executable as PID 2243, with matching SHA256, Klippy ready,
print complete and zero heater targets. No printer-control action, live
database mutation, configuration change or experimental deployment occurred.

`graphify-out/graph.json` exists, but `graphify` is not on PATH, so its update
step was skipped. The graph output is not part of the deliverable.

## 2026-10-21: tuning round 1, reuse the page's legacy-row lookup

First of the user's three additional tuning rounds. The profile's remaining
SQL preparation work corresponds to repeated KV misses, table-existence checks
and legacy-row statement preparation for every selected table job. The page
reader already knows each selected job's source under its store lock. It now
reuses one lazily prepared table lookup for the page and uses the mapped row's
existing key. The statement is reset between rows and finalized on every exit;
KV reads retain their existing path. No persistent cache or schema change was
added. `sqlite3_reset` matches the vendored header at line 5705.

A mixed KV/table regression verifies all response payloads after statement
resets and subsequent database replacement. The differential fuzzer includes
several legacy rows, KV shadows and nullable times; allocation-failure coverage
now crosses two legacy rows. Debug and ReleaseSafe each pass 1,727 tests,
one real-Klippy skip and zero failures, with 326 fuzz harnesses. Formatting and
diff checks pass. Portable x86-64 and Cortex-A7 ReleaseSmall builds complete in
isolated prefixes. Baseline runtime is 0ec73fa; matched measurements follow this
verified code change and will retain the build hashes and actual source commits.

## 2026-10-21: tuning round 2, retain scalar history keys

The user requested three further rounds after the interrupted tuning session.
This first resumed round replaces duplicated canonical KV key strings in the
history index with numeric IDs and a source flag. Selected keys alone are
formatted. The 1,028-record allocation regression failed before the change
(186,830 retained bytes) and passes afterward (95,326). Zero, signed-range
boundaries and maximum unsigned IDs are checked; the differential fuzzer now
also includes the maximum unsigned key. Existing allocation-failure coverage
crosses both sources.

The interrupted Debug log ended with a login timeout without a final summary.
The isolated wrong-password test passes, and a complete rerun passes without
changing authentication or deadlines. Debug and ReleaseSafe each pass 1,728
tests, one existing real-Klippy skip, zero failures and 326 fuzz harnesses.
The interrupted timeout's cause remains unconfirmed. Matched portable and
Cortex-A7 ReleaseSmall binaries are frozen for the subsequent measurements.

## 2026-10-21: tuning round 3, reserve legacy row fields

Second resumed round requested by the user. `mapJobRow` now reserves its 11
known fields through `ObjectMap.ensureTotalCapacity` before allocating column
strings and metadata. No field, ownership rule or SQLite operation changes.
The 200-row regression checks all IDs, field counts, payloads and SQL nulls.
Its 768 KiB budget fails before the change at 858,758 bytes and passes afterward
at 517,988 bytes. Existing page allocation-failure injection and the differential
fuzzer cover the new reservation failure.

Debug and ReleaseSafe each pass 1,729 tests, one real-Klippy skip, zero failures
and 326 fuzz harnesses. Portable and Cortex-A7 ReleaseSmall builds complete.
Formatting and diff checks pass. Matched timing measurements follow this
verified source commit; production remains unchanged.

## 2026-10-21: tuning round 4, reuse SQLite's override index

Third resumed round requested by the user. The history page reader no longer
duplicates canonical KV IDs in a hash map. With KV rows present, its legacy ID
query excludes overridden rows through the existing namespace/key primary key.
Legacy-only pages retain the original simple query. SQL `%06llX` matches the
canonical key format without truncating 64-bit legacy IDs. A new regression
checks overrides above 32 bits and at the signed maximum; the differential
fuzzer includes a maximum signed table ID with optional KV replacement. Existing
allocation-failure injection covers both query paths. The 64 KiB key-index
budget fails before the change at 95,326 bytes and passes at 43,992 bytes.

Earlier response-container experiments were rejected. The 200-row response
retained 1,196,070 bytes before, 1,196,412 with `ObjectMap.clone`, 1,196,640 with
exact field reservation and 1,196,070 with an exact response-array reservation.
None reduced arena backing storage for that fixture; none of those source
changes is retained.

Debug and ReleaseSafe each pass 1,730 tests, one real-Klippy skip, zero failures
and 326 fuzz harnesses. Portable and Cortex-A7 ReleaseSmall builds complete;
the ARM binary is static ELF32 ARM EABI5 with hard-float ABI. Formatting and
diff checks pass. Timing, mixed-store and physical validation follow this
verified source commit. Production remains unchanged.

## 2026-10-21: verify and publish three resumed tuning rounds

The user's three further rounds are complete: scalar key selection `68a36ef`,
legacy JSON field reservation `720f5c1` and indexed override exclusion
`296526e`. `docs/PERFORMANCE.md` and `docs/MEMORY.md` distinguish deterministic
arena reductions from variable CPU, latency and RSS measurements. Retained
key-index storage falls 186,830 → 95,326 → 43,992 bytes; the separate legacy-row
fixture falls 858,758 → 517,988. Rejected response-container experiments remain
recorded above.

Matched ReleaseSmall host runs cover 102 trials and 723,560 requests for these
three rounds, all successful, with six-query parity preflights at every
startup. The first R2 KV timing regression is retained alongside its stable
six-trial repeat. R4 mixed-store CPU medians are equal; latency and RSS
regressions are retained. The preceding statement-reuse round's 30 trials are
also archived. Source commits, executable hashes, seed hashes, CPU affinity,
load reports and full metric ranges are stored under
`docs/perf/history-tuning-20261021/`. SVG/PNG charts were inspected; all metric
directions are labeled. These are allocation improvements, not universal CPU,
RSS or latency wins.

Physical validation runs the four frozen ARM executables in the Forge-X
chroot, bound only to loopback 7126, against copied data. All 36 trials and
12,960 requests succeed; all 72 history comparisons match. A report-label bug
in the scratch harness was fixed, and saved responses were independently
compared after the completed captures. An additional mixed-store seed initially
copied stale main-file contents while its edits remained in a WAL sidecar.
Closing the private SQLite connection before copying and checking the remote
file hash corrected the harness. The corrected ARM check passes all 12
comparisons, including wide IDs and 268 expected visible jobs. Neither harness
failure changed production or required a phobos code change.

The 16 MiB memory floor and ready/idle/zero-target guards remained satisfied.
Minimum sampled available memory is 57,088 KiB; probes report no swapped pages.
Existing production swap is reported separately. Owned probes and their
directory are removed. Final production remains v0.2.1 as PID 2243 with the
same executable hash and boot ID, ready, print complete and both heater targets
zero. Port 7126 has no listener. No reboot, printer control, live database
mutation, swap adjustment or experimental deployment occurred.

Final Debug and ReleaseSafe each pass 1,730 tests, one existing real-Klippy skip,
zero failures and 326 fuzz harnesses. The host Debug binary is restored after
cross-compilation. API coverage passes at 123/123 endpoints, 130/130 methods and
27/27 notifications; the generated table check passes without regeneration.
Formatting and diff checks pass. `graphify` remains unavailable, so its update
is skipped and graph output is excluded.

## 2026-10-21: prepare v0.2.2

The user requested a new release and printer installation. Advance the package
version and README release link to v0.2.2 and add versioned notes for changes
since v0.2.1: lazy temperature fields, paged history reads, owned JSON decoding,
nullable legacy end times, scoped statement reuse, scalar keys, field-map
reservation and indexed override exclusion. Notes retain identity differences,
feature limits and measured timing/RSS regressions. SQLite, compiler and
Moonraker pins do not change.

Source commit `7b70f96` passed local Debug/ReleaseSafe (1,730 passed, one skip,
326 fuzz harnesses), API/table gates and complete CI run 39604186802, including
all seven profiles, three native suites and both native release-asset smoke
checks. Release metadata and packaging checks are repeated for the new version
before the annotated tag. Initial production inspection finds v0.2.1 ready,
print standby and both targets zero, with boot ID unchanged. Deployment will
use the published Cortex-A7 asset, preserve the old executable/launcher and
copy the stopped database before replacing the daemon. No board or Klipper
restart is part of installation.

The version-matched host Debug binary reports 0.2.2. Fresh API coverage remains
100%, the generated-table check passes, and all nine release-helper tests pass.
Relative release-note links resolve through the packaging helper. Formatting
and diff checks pass. Full native suites and all release profiles are required
again by main/tag CI before publication.

## 2026-10-21: publish and install v0.2.2

At the user's request, release commit
`b079b773823c0d655823f91c1d08f0f96a67ad39` and annotated tag `v0.2.2` were
pushed without rewriting history. Main CI 39612767322 passed; tag workflow
39614476733 completed its required checks, builds, native suites, native
asset smoke tests, packaging and publication. The public release contains
seven static Linux assets plus profiles and checksums. All downloaded assets
pass `scripts/build-release.sh --verify-only`; the official Cortex-A7 asset
matches the tag-produced executable already exercised inside the chroot.
Release source validation is 1,730 passed, one gated real-Klippy skip, zero
failures and 326 fuzz harnesses in Debug/ReleaseSafe; API/table gates remain
123/123 paths, 130/130 methods and 27/27 notifications. No API regeneration or
runtime code change is part of the later documentation update.

The user authorized installation on 7125 and use of the normal database.
Before switching, readiness/standby/zero-target and queue guards passed.
The exact old running binary and launcher were saved; after terminating only
the verified old daemon, its stopped database and any WAL/SHM files were
copied under `/data/phobos-backups/v0.2.2-20261021T142806Z/`. The new launcher
executes `/data/phobos-v0.2.2`, the official Cortex-A7 SHA256
`94737315462468de6ec1fa54cb86c46c4127f5918b452c532c0311606ed56290`.
PID 29180 owns the production listener on 7125. It passes 29 HTTP and six
WebSocket reads, including directory capacity, history filters/order, persisted
floats, temperature and console stores. All 26 components are healthy with
no warnings, 270 jobs and seven nullable end times. The board boot ID remains
`6213a6c1-a3b6-4b38-b637-5aa9a116a117`. No board or Klipper restart was used.
The private installation probe on 7126 was stopped and its owned directory
removed. Release/build docs now distinguish current validation from older
ARM32 smoke evidence. Public release notes link to current documentation on
main; the release tag and binary assets are unchanged.

## 2026-10-21: current benchmarks compare v0.2.2 with Moonraker

The user requested that current benchmark tables and graphics contain only
the latest release and Moonraker. `docs/PERFORMANCE.md`, `docs/MEMORY.md`, the
README, build/release notes and harness guide now point to a fresh versioned
capture under `docs/perf/v0.2.2/`. Earlier captures remain unchanged archives,
including negative results, and are excluded from current figures. All twelve
figures use the maintained plotter and record their input hashes. Higher
throughput and lower latency/RSS/CPU per request are explicitly labeled.

Both phobos executables are unmodified published ReleaseSmall assets. The
x86-64 SHA256 is `f81657748202cec356e841b7409371de4d74104cdac95e39c99c2a739079022d`;
the physical Cortex-A7 hash is the installed hash above. Host Moonraker stays
at pin `9008485843740c93e0154ccbdac1fc2b02b03aaa` on Python 3.12.12. The printer
reference is the actual Forge-X 1.4.2 Moonraker on Python 3.11.10, whose entry,
history and database module hashes were reread. Config and seed hashes, process
sampling periods, worker limits and repetition order accompany each capture.
Every backend restores independent inputs. The populated seed has 266 legacy
jobs plus the same 64 KiB item; empty host stores contain the item only.

Forty-two eight-second host trials produce 643,189 successful requests; thirty
eight-second printer trials produce 8,159 successful requests. Three fresh
process repetitions alternate backend order and reverse workload order in the
middle repetition. No compilation or simultaneous benchmark ran during timed
host capture. Servers/generator/stub/controller have fixed host affinity, but
the shared desktop CPUs are not exclusive. Host preflights include unlimited
history before idle measurement. Seventy-two host history checks and all 24
physical history comparisons pass. Fresh seven-endpoint physical preflights
retain only the documented identity, capability/default, namespace-policy and
private-path warning differences; no new code bug is observed in that scope.

Printer median idle RSS is 3,044 KiB for v0.2.2 and 36,696 KiB for Moonraker;
maximum sampled load RSS is 3,500 and 36,816 KiB. At 75/s, median CPU time per
request is 3.017 versus 11.850 ms (74.5% lower). One phobos 64 KiB trial delivers
8.96/s against 10/s despite all requests succeeding. Host populated 1,200/s
mix median p99 is worse for phobos (1.58 versus 0.96 ms); all trial ranges
remain visible. Available board memory stays above 23,960 KiB with the 16 MiB
stop guard. Probe swap stays zero, board SwapFree ranges 3,072 to 11,552 KiB,
and production VmSwap ranges 0 to 428 KiB. No swap control or cache adjustment
was used. The printer kernel has no perf events; no sampled device CPU profile
or isolated-host/long-soak guarantee is claimed.

After removing the owned benchmark probes/directory and SSH tunnel, the final
29 HTTP/six WebSocket production checks pass again. PID, release hash and boot
ID are unchanged; ready, standby, targets zero, no 7126 listener. The final
record reports 3,352 KiB production RSS, 140 KiB production swap, 57,612 KiB
board MemAvailable and 3,328 KiB SwapFree. No benchmark opened the live database
or sent printer-control commands. The rollback snapshot remains available.

Verification: all 31 performance/release Python tests and measurement-helper
smoke tests pass. Independent checks validate all 72 trials and 651,348
successful requests, aggregate calculations, exact executable and plot-input
hashes, parity records, twelve current graphic links, document targets and final
printer state. Representative plots were visually inspected. `git diff --check`
passes. Graph output is excluded because `graphify` is unavailable. No source
change or additional release tag is needed for these measured documentation
updates; the post-release documentation update is prepared for a fast-forward
push on main.

## 2026-10-22: independent KVM benchmarks on the second PC

The user requested VM benchmarks with guaranteed performance and no CPU steal,
offered the Ryzen 9 5950X PC at 192.168.0.99, authorized QEMU installation and
temporary sudo access, and prohibited printer access. No printer was contacted.
`docs/PERFORMANCE.md`, `docs/MEMORY.md`, release/build notes, README and the
harness guide now use the complete second-PC capture for active x86-64 figures.
The versioned `VM_METHOD.md` records inputs, configuration and counter definitions.
Published v0.2.2 assets, source, tag and API coverage are unchanged.

QEMU 11.1.2 uses KVM, four FIFO vCPUs on exclusive physical cores, unused SMT
siblings, an isolated complete L3 group, 4 GiB preallocated locked RAM, no NIC
and no VM swap. Both daemons use the same guest CPU, local Klippy stub and
independent copies of populated/empty history. Forty-two matched twenty-second
trials, three fresh-process repetitions per case, produce 1,607,980 successful
requests. All 72 parsed-history checks match. The stopped guest's extracted
phobos binary matches the published x86-64 SHA256; its kernel hash also matches.

The strict zero-steal/guaranteed-performance request is not established. The
aggregate guest counter records two steal ticks; individual CPU counters round
to zero. All raw deltas remain. Maximum server-vCPU host run-queue delay is
0.0011543543221001374% of its observed boundary interval, maximum any-vCPU delay
0.001168089124419008%. Frequencies vary. No trial is discarded for interference.
Phobos uses less CPU per request in four of five populated workloads, but the
history page uses 3.0% more CPU than Moonraker. Moonraker has lower median p99
for history and the 600/s mix. Phobos has lower sampled RSS throughout.

The first PC's 30 complete rich-history trials remain in `vm-local-partial/`,
including nonzero interference and the later private-disk capacity failure.
Its incomplete empty-history case has no result row. Second-PC CPU-incompatible
setup utilities were replaced before measurement; generator smoke preflights
then passed. The complete run uses a 16 GiB private disk and a free-space guard.
Earlier shared-host and printer captures remain unchanged. Printer states in
the active reports are explicitly historical.

Cleanup stops the owned VM, removes its partition, restores user/system slices
to CPUs 0-31, verifies unchanged frequency policies, releases both PCs' owned
sleep inhibitors and removes the temporary sudo rule. QEMU, BusyBox and Vegeta
packages remain installed. No existing VM or golden image was changed.

Verification: all 31 performance/release Python tests and measurement-helper
shell smoke checks pass. Independent assertions validate all 42 rows, request
totals, matched repetitions, guest/host counter arithmetic, affinity, no quota
throttling, locked-memory/swap samples, parity, asset and plot hashes, twelve
active charts and documentation links. Representative figures were visually
inspected. `git diff --check` passes. Source suites are not rerun for these
measurement/documentation-only changes. `graphify` is unavailable, so graph
output is excluded.

## 2026-10-22: Fluidd startup subscriptions and database array keys

The user reported Invalid params immediately on opening Fluidd and missing
console output. Read-only replay of Fluidd 1.37.7-b2edab5's served startup code
against production reproduces a 400 from `printer.objects.subscribe`: the
Forge-X configuration exposes 262 objects after Fluidd's menu exclusion, while
`Connections.replaceSubscriptions` allowed 256. Fluidd enables notifications
and loads `server.gcode_store` only after that subscription succeeds. Existing
console responses were already present in the production store.

Raise the bounded subscription allowance to 1,024, retaining the name and frame
limits and allocating only requested map entries. A boundary regression accepts
262 and 1,024 objects, then rejects 1,025 without replacing the previous set.
A full WebSocket test subscribes 262 objects, receives a simulated Klippy console
response and reads the same response from the console store. The simulator returns
the actual objects/subscribe result fields instead of null.

Fluidd's settings code also uses array database keys. The shared item path now
accepts dotted strings or literal string segments, preserving embedded dots
and the original request key in responses. Both SQLite and file backends use
the same parser, retain the 16-segment bound and reject empty or non-string
segments. Public and debug handlers share validation and access checks. The
storage format is unchanged. DEVELOPMENT.md documents these limits; the
generated API table records the database path bound as partial behavior parity.

Verification: failing regressions first reproduced the string-only database
parser and the 256-object cap. Complete standalone Debug and ReleaseSafe suites
each pass 1,735 tests with one real-Klippy skip, zero failures and 327 fuzz tests.
Both include the new WebSocket console test. All 109 Python tool tests pass;
format, lint, type and diff checks pass. Surface coverage remains 123/123
endpoints, 130/130 methods and 27/27 notifications; the generated table check
passes. Independent local daemons match Moonraker for six HTTP/WebSocket array
key write/read/delete responses, including literal dotted segments. Malformed
common keys return 400 on both daemons. Both private daemons were stopped.

The 54-event older conformance capture reports the same seven failures against
the published v0.2.2 binary and this build: server.info, file-root paths and USB
details. Those pre-existing capture/configuration differences are retained,
not reported as a passing replay. No API identity, Python stub, reboot no-op or
optional component behavior changes. The native Debug binary remains installed
in zig-out. The static ARM Cortex-A7 ReleaseSmall build has SHA256
`a224e2699893895523acda2e95af90699abbae13e9ecd85a4a337281fcb97944`.

The user requires deployment after the current print. No running printer
service has been restarted during these checks; the completed print still has
a nonzero nozzle target at this entry. Printer staging uses a unique executable
and private probe directory. Browser automation is unavailable, so no visual
Fluidd result is claimed. Graph output is excluded because graphify is absent.

## 2026-10-22: deploy the Fluidd compatibility fixes after calibration

The user authorized a phobos restart after printing, then clarified that bed-mesh
calibration must finish first. The initial probe launch was rejected by its
preflight when a new 60-degree bed target appeared; no probe or restart occurred
then. Read-only checks subsequently observed Mesh Bed Leveling Complete, profile
`auto`, inactive motion, completed print state and zero heater targets.

The static ARM build recorded above ran inside the Forge-X chroot on loopback
7126 with a private data directory and fresh database. Its minimal configuration
exposes 268 objects because it omits production's six hidden-object exclusions.
The full subscription returns all 268 statuses, both literal array-key
write/read/delete paths pass, and the config directory's filesystem usage is
valid. Those writes touched only the private probe database. The probe was
stopped before deployment.

Only the owned production phobos PID was stopped. While it was stopped, the
database, WAL and SHM were copied with the old executable and launcher into
`/data/phobos-backups/fluidd-20261021T180219Z`. The snapshot database SHA256 is
`d6bca7b80e685f0048eee93f4767f73ab9e8073ce3f06c2c9bf3b092f2b26b15`.
The launcher now executes `/data/phobos-fluidd-20261022`, a patched v0.2.2 build
from commit e0b9bf7. Published v0.2.2 assets and its tag are unchanged. The running
executable matches ARM SHA256
`a224e2699893895523acda2e95af90699abbae13e9ecd85a4a337281fcb97944`.

Before/after checks replay the same production Fluidd subscription: 262 objects
returned 400 before and all 262 statuses after deployment. All 26 production
components remain loaded, without failed components or warnings. Existing
Fluidd uiSettings read identically through dotted and array keys, with the array
key echoed intact. Directory stat succeeds. The console store starts empty after
the daemon restart; live console fan-out is covered by the host WebSocket test,
but no printer gcode was sent to manufacture a console event or a visual result.

Klippy remains ready, mesh profile auto is intact and both heater targets remain
zero at verification. The board boot ID is unchanged. No Klippy restart, board
restart, movement or heater command was sent. Probe port 7126 is closed and its
owned scratch directory is removed; production serves 7125. The normal host
Debug binary was rebuilt successfully. The fixes were fast-forward pushed to
main; CI checks, all seven build profiles, native x86-64/AArch64 smoke tests and
the x86-64 Debug suite pass at this entry. Remaining CI suites are still running.

Subsequent [CI run 39648295675](https://github.com/maci0/phobos/actions/runs/39648295675)
passes for source commit e0b9bf7: all seven static build profiles, both native
smoke jobs, packaging, x86-64 Debug/ReleaseSafe and native AArch64 ReleaseSafe.
Each test job reports 1,735 passed, one skipped, zero failed and 327 fuzz tests.
Publication is skipped because this is a main-branch fix, not a release tag.
A read-only 60-second production WebSocket observation also accepts the exact
262-object subscription; no natural console event occurs during that idle
window, so it adds no claim of real-printer console event or visual verification.

## 2026-10-22: visual Fluidd verification and startup timings

The user authorized browser testing against the real printer and reported slow
initial data loading. Fluidd 1.37.7-b2edab5 was opened against the running patched
phobos. Rendered Chromium screenshots verify the dashboard, temperature graph,
console, Jobs, History, Configuration and System pages. The console displays 130
real stored entries from the printer. No Invalid params or disconnected banner,
API response error, browser exception or blocked mutating request occurs in the
captured runs. This visual evidence supersedes the earlier unavailable-browser
limitation; it does not claim a new live console event during this test.

Three fresh browser profiles load heater/job data and console history in
1.504, 1.502 and 1.401 seconds. The complete 262-object subscription returns
about 369 KB and takes 386, 493 and 317 milliseconds respectively. Browser-side
timings run from request send to response delivery, including queueing, transfer
and parsing; they are not measurements of server CPU time. Reopening the cached
profile takes 1.180 seconds, followed by two warm reloads at 0.904 and 0.901
seconds. The temperature graph also renders after its deferred component loads.
No longer stall is reproduced. These observations use an already-running
daemon, not a cold server or a controlled load-independent benchmark.

Evidence is retained in ignored `.scratch/fluidd-visual/`: asserted browser
checks, request timings, cold/warm JSON captures and screenshots. Request
instrumentation observes responses without replacing them and guards printer,
file and database mutations. Only navigation links were clicked; no printer
control or console command was used. Browser sessions are closed. The printer
remains idle with zero heater targets, the same executable and board boot ID,
and no listener on probe port 7126. No daemon restart, configuration edit or
source change was needed. Verification for this evidence-only update is the
browser assertions, image inspection and `git diff --check`; source suites and
published performance graphics are unchanged.

## 2026-10-22: measured reply and serialization optimizations

Requested by the user: profile optimized code, improve speed and allocation
work, benchmark on the physical printer first and then the isolated benchmark
PC, and keep that PC awake. Production could be stopped for printer tests.

`src/json/value.zig` adds a portable vector scan for long plain ASCII API
strings. Escaping, Unicode, punctuation, options and scalar formatting remain
in `std.json`. HTTP and JSON-RPC results use the same wrapper. Differential
tests cover all byte values around vector boundaries, nested values, options,
writer failures, allocation failures and bounded fuzz input. The Cortex-A7
disassembly contains NEON loads/comparisons for this path.

`history.zig` reserves known response map/array sizes; `sqlite_store.zig`
uses the already-reserved row capacity. Field-preservation and allocation-failure
tests accompany a capacity-boundary fuzz test. `klippy_connection.zig` routes
replies through a typed envelope without constructing a second result tree.
The waiter keeps one owned payload and decodes the result once. Notifications
still receive full parsing and depth validation. Tests cover ownership after
source clobbering, invalid skipped JSON, escaped keys, present-null methods and
reply IDs. A 256 KiB reply must route with less than payload-size plus 4 KiB
of allocation.

TCP listeners set TCP_NODELAY through typed libc because the installed
`std.Io.net` has no socket-option setter. IPv4/IPv6 inheritance and failure
tests plus a bounded fuzz test cover the adapter; the accepted-socket test
also passes on the physical ARM printer. Transfers and cancellation stay in
`std.Io`. `AGENTS.md` and `docs/STDLIB.md` record the checked exception.

The existing load/profile tools disable response-body retention. An initial
VM study filled its private 8 GiB capture disk during the last populated-history
trial; all 44 completed trials and the exact storage failure remain archived.
The fresh accepted study uses 16 GiB, a 2 GiB free-space floor and identical
ten-second/body-retention settings for every backend. A regression test drives
the real load script against 128 KiB loopback replies and checks successful
delivery with bounded capture size. A separate 50-request check transfers
6,553,600 bytes while retaining an 8,154-byte capture. Retained-byte counters
are explicitly distinguished from uncollected wire throughput.

The [capture directory](perf/optimization-20261022/) records exact source blobs,
executable hashes, fixtures, all trials, scheduling and cleanup. A frozen
baseline at `7764f3697a04` is retained for before/after comparisons; rebuilding
it with explicit x86-64 baseline CPU settings reproduces the measured hash.
Active tables and 12 graphics show only the current 0.2.2 development build
and Moonraker. Published v0.2.2 captures remain archived unchanged. The
performance, memory and harness docs distinguish the development build from
published release assets and label which metric direction is better.

The printer completes 36 twelve-second HTTP trials, 15,660 requests, 108 full
268-object subscriptions and 54 exact history comparisons. Compared with the
pre-change build, median CPU falls 7.2% for the 64 KiB response and 16.8% for a
full subscription. Info p99 worsens with overlapping trial ranges; it is
reported rather than omitted. Earlier host-forwarded and interrupted runs
remain archived, including an unexplained host monitoring timeout. The final
study moves timed health checks onto the printer. No new behavior bug is
observed in the tested reads; retained identity/default/policy/environment
differences are listed in `mismatches.json`.

The isolated four-vCPU KVM run completes 54 ten-second trials and 706,480
successful requests with 108 matching history checks. The 64 KiB and synthetic
config reply CPU medians fall 6.9% and 3.1% respectively. Moonraker remains
faster for history and the synthetic config reply. Resident-memory changes
over baseline are inconsistent; no universal reduction is claimed. Guest
aggregate steal increases one exported tick, with zero per-CPU tick deltas.
Maximum host server-vCPU run-queue delay is 0.000608% of its window. Locked RAM
stays at least 4,838,436 KiB; VM/cgroup swap and quota throttling stay zero.
These controls do not prove literal zero steal or fixed physical performance.

Verification: Debug and ReleaseSafe each pass 1,745 tests, skip the gated local
real-Klippy test and find 331 fuzz tests. API surface coverage remains 123/123
HTTP endpoints, 130/130 RPC methods and 27/27 notifications; generated API
coverage docs need no regeneration. All seven static profiles pass ELF/ABI and
checksum verification. The harness passes 23 Python tests, failure/cleanup
smoke tests, shell syntax and shellcheck, Black, Ruff, mypy, Zig formatting and
`git diff --check`. Plot-input hashes, source blobs and trial counts are checked;
representative graphics are visually inspected.

Production is restored with its original executable hash on port 7125,
PID 27309, ready, print complete/idle and both heater targets zero. The board
boot ID is unchanged, port 7126 is closed and owned probe files are removed.
No candidate is installed, no live database is opened by a probe and no hardware
control, board restart or swap adjustment is used. The VM is stopped, exact
prior CPU slice limits/frequency policies restored, owned partitions/disks
removed, and remote sleep inhibition and temporary sudo access released.

Unperformed: printing, uploads, long soaks, notification-flood throughput and
physical testing of the other release architectures. The native optimized
profile guides hot-path selection; shared-host timing is excluded from the
comparison. `graphify-out/graph.json` exists but the executable is absent, so
graph updates are skipped and that directory is not a deliverable.

## 2026-10-22: install the verified optimization build

The user's earlier production-deployment authorization and printer takeover
instruction cover installing the tested ARM binary after the idle benchmarks.
Source commit `00ba70f14869` is installed as `/data/phobos-speed-20261022`,
SHA256 `a31858612a226140fdc435f61b17c773360f4a0d2d61b322cc7fda7bb1890ad8`.
It remains a 0.2.2 development build, not a new published release.

The old executable and launcher are backed up under
`/data/phobos-backups/speed-20261022T102807Z`. The production database and any
sidecars are copied only after the old daemon stops; the backup directory is
mode 0700. The launcher points to the new binary and starts it inside the
Forge-X chroot on 7125. A failure trap restores the previous database/launcher
and daemon if startup validation fails. No board or Klippy restart is used.

Immediate and later read-only checks pass: ready, 26 components, no failures
or warnings, all 262 requested subscription objects returned without an RPC
error, directory disk usage valid, print complete, idle and both heater targets
zero. The console store endpoint returns its expected list; it has no new
entries after the daemon restart and no gcode is issued to manufacture output.
New PID 27463 and the executable hash match. The board boot ID remains
`6213a6c1-a3b6-4b38-b637-5aa9a116a117`. The
[deployment record](perf/optimization-20261022/deployment.json) is separate
from the earlier benchmark cleanup state.

## 2026-10-22: remove the remaining measured read bottlenecks

The user requested fixes for the cases where Moonraker remained faster, including
the largest Klippy config-reply gap, and updated measurements on the printer and
isolated VM. The development version remains 0.2.2; no published asset or tag is
replaced. Source parent is `40ff6db18306`; exact candidate source blobs and binary
hashes are recorded in `perf/optimization-20261022-2/`.

Klippy replies now receive one full standard JSON parse and depth check. The
waiter owns that parsed arena until it copies the result to its caller. A 64 KiB
standard reader reduces socket-read overhead. Long valid UTF-8 JSON strings use
a 1 KiB output buffer, portable vector comparisons and mask/ctz scans. A 896-byte
escape table is generated at compile time by the standard JSON encoder;
nondefault options and invalid UTF-8 retain its runtime encoder. No parser or
dependency is added. CPU microbenchmarks on both native and physical ARM support
the selected vector path; slower parser/inlining and vector alternatives remain
in the experiment archive.

Legacy job-history pages without KV overrides use ordered SQL LIMIT/OFFSET,
preserving negative-ID exclusion, ordering, offsets, unlimited semantics and
null end times. Mixed/noncanonical histories retain their validation/fallback.
A 10,000-job, one-row-page regression fails before this change and passes after,
checking content and request allocation below 64 KiB. Each incoming Klippy status
push now becomes one notification per interested client after object/field
filtering. A regression fails before batching and verifies one frame, exact
masks, unauthenticated/unsubscribed exclusion and unchanged input afterward.
Connection references, Core ordering and write deadlines stay intact.

The entry point now uses `std.process.Init.gpa`, whose selection in installed
Zig 0.17 `lib/std/start.zig:780` uses a checked allocator in Debug/ReleaseSafe
and libc for this linked ReleaseFast program. The prior comment incorrectly
described all startup modes as debug allocation and overrode release modes
with SMP. Focused comparisons retain their overlapping RSS ranges. The larger
parsed-reply arena is a documented peak-memory tradeoff, not an RSS reduction.
The 256 KiB reply test observes 594,223 allocation bytes, below 2.5 times wire
size plus 4 KiB, and checks ownership after overwriting input.

The release helper and documented deployment/memory/profile builds now use
ReleaseFast; published v0.2.2 assets remain ReleaseSmall. Hosted CI adds full
ReleaseFast suites on x86-64 and native AArch64 and runs floating-point ABI
probes in the shipped mode. Two existing allocation-failure tests use the
existing no-remap test allocator pattern to make every failpoint reproducible
under optimized execution; no failpoint is skipped.

Verification on the selected source: Debug, ReleaseSafe and ReleaseFast each
pass 1,750 tests, skip the gated local real-Klippy fixture and find 331 fuzz
tests. The local real-printer substitute is verified separately on hardware.
All seven static profiles pass ELF/ABI/hash checks. All five compatible ARM32
floating-point profiles run on the printer and pass five C/Zig return/addition
checks each; the native probe also passes. Build-policy tests pass four cases
including two fuzz tests. Python scanner/client/harness/release tests pass 110.
The current Debug CLI API gate remains 123/123 HTTP endpoints, 130/130 RPC methods
and 27/27 notifications. Generated coverage documentation is already current
and is not regenerated. Zig formatting, shell syntax, shellcheck -x, Black,
Ruff, mypy, harness failure/cleanup smoke and `git diff --check` pass.

The local corroborating KVM study completes 54 trials and 719,983 successful
requests, with 108 matching history comparisons. Each trial lasts at least
10 seconds and offers at least 2,000 requests; config trials last 40 seconds.
Phobos has lower median CPU, p99 and sampled RSS for every measured workload;
the closest config p99 result is only 0.8% lower, with overlapping ranges.
Aggregate guest steal sums to 18 exported ticks; maximum host server-vCPU
run-queue delay is 0.047250% of its window. Locked memory stays at least
4,838,196 KiB, with no VM/cgroup swap or quota throttling. CPU limits are restored
and the owned VM stops. No literal zero-steal or fixed-frequency guarantee is
made. A separate local FIFO/idle-poll trial was invalidated after starving a
host kernel worker; none of the accepted studies uses either setting.

The physical printer completes 24 HTTP trials, 10,440 successful requests,
126 full subscriptions and 36 matching history comparisons. Subscription
arrivals sample seven phases of live Klippy's 250 ms timer at 1.75/s. Klippy
uses CLOCK_MONOTONIC_RAW; an earlier mixed-clock harness assertion and transient
startup restoration check are corrected against live source hashes. Earlier
completed/negative results and both harness failures are retained. The old
production binary is restored afterward, ready on 7125 with 26 components,
262/262 subscription objects, valid console/disk-usage responses, print complete,
idle and zero heater targets. Boot ID is unchanged and 7126 is closed. No
hardware command, board/Klippy restart or production database probe is used.

The user explicitly requested retaining the remote sudo rule and preventing
sleep. `/etc/sudoers.d/phobos-bench` is retained on 192.168.0.99; the
`phobos-benchmark-awake` systemd service blocks sleep/idle there. The controller
also remains inhibited during the work. Cleanup must not remove the sudo rule
or the remote inhibitor. `graphify-out/graph.json` exists but the executable is
absent, so graph updates are skipped and that directory is not a deliverable.

The subsequent remote KVM study on 192.168.0.99 completes 54 trials and 719,980
successful requests, with 108 matching history checks. Aggregate guest steal
is one tick (CPU 0); server/generator per-CPU steal deltas are zero at exported
counter resolution. Maximum server-vCPU host run-queue delay is 0.000693% of its
window, locked RAM stays at least 4,837,408 KiB and VM/cgroup swap/throttling stay
zero. The remote disk is 8 GiB, the local disk 16 GiB; body retention is disabled
for both and each backend receives matched controls. Cleanup restores CPU limits.

The remote config CPU median falls from the retained baseline's 3.185 to
1.525 ms, but remains above Moonraker's 0.995 ms; p99 is 3.020 versus 2.679 ms.
All other measured remote workloads favor phobos for median CPU, p99 and sampled
RSS. The remote config result is a remaining performance gap, not excluded as
noise. The user then requested ten further bpftrace profiling/optimization rounds,
including memory improvements. This capture is their starting baseline; deployment
of the new build is deferred until those rounds finish. Current performance and
memory reports, twelve current-versus-Moonraker graphics, all trial statistics,
negative experiments and verification evidence are updated from measured JSON.

### 2026-10-22: profiling rounds 1 through 4

At the user's request for ten profiling rounds and lower memory use, optimized
symbol builds are sampled with bpftrace on owned local and remote fixture
processes. Timing comparisons run separately without instrumentation, with
matched private databases and alternating binary order. The remote sudo rule
and sleep/idle inhibitor are retained; both hosts' blockers are rechecked.
Final isolated VM and physical-printer verification remains pending.

Round 1 replaces repeated growth of long ASCII value tokens with one bounded
allocation in `json/parse.zig`, keeping the standard JSON token parser and
Unicode/key fallback. Klippy uses that adapter. Differential malformed/byte/fuzz,
decoded-length, ownership and every-allocation-failure tests pass; the 256 KiB
reply budget tightens to twice wire size plus 4 KiB. Three remote trials reduce
median config CPU from 1.2833 to 1.0283 ms/request and p99 from 2.2047 to
1.8695 ms. RSS does not improve in those trials and is not claimed as a gain.

Round 2 writes encoded string vectors directly into `std.Io.Writer` capacity,
retaining the small/unbuffered fallback. Exact-size writer tests first expose an
over-reservation error, then pass with the corrected bound. Full writer options,
UTF-8, failures and nested-value fuzz checks remain. Remote median API CPU moves
from 1.025 to 1.0167 ms/request; standalone encoder improvements are larger and
are not substituted for request timings. A further batching prototype stays out.

Round 3 rejects a direct SMP startup allocator after a 3.6% CPU regression.
The daemon instead owns a native I/O backend with the existing 1 MiB handler
stack bound and actual startup environment on all architectures. A real child
process reproduces the omitted-environment defect before the fix. Native median
trial-maximum RSS falls from 10,016 to 5,952 KiB, with CPU rising from 1.020 to
1.0633 ms/request and p99 from 1.8615 to 1.9165 ms. Post-load smaps identify
anonymous huge pages as the discrete baseline RSS steps; allocator slab sizes
are not their cause. Host huge-page policy is unchanged. The memory goal
justifies this measured tradeoff pending final combined verification.

Round 4 samples an independent six-route mix, 45,600 successful requests per
profile. Local SQLite preparation accounts for 13.4% inclusive samples.
`SqliteStore` now retains two prepared statements under its existing mutex,
resets execution on success/failure, clears copied table-name bindings and
finalizes before closing. Query results remain fresh. The preparation-count
test fails before the change; namespace writes, schema create/drop, bounded
schema fuzz and allocation-failure recovery pass afterward. Three alternating
remote trials complete 108,000 requests: median CPU 0.105 to 0.102778 ms/request,
p99 0.623953 to 0.611397 ms and sampled maximum RSS 5,772 to 5,768 KiB. Final
Debug and ReleaseFast suites each pass 1,763 tests, skip one local real-Klippy
fixture and find 334 fuzz tests. Earlier stages' full suites also pass before
the next source change. Diagnostic logs, raw profiles, binary/source snapshots
and per-trial statistics are retained in `.scratch/speed28/`; the current
published benchmark tables still identify their unchanged `b381577` baseline.

### 2026-10-22: profiling round 5

The large-record profile samples 4,220 stacks: JSON decoding accounts for 37%
inclusive samples and `pread` for 16.5% leaf samples. SQLite JSON records and
history columns now use the long-token adapter's caller-arena entry point.
Its 256 KiB record test fails the allocation budget before the change and
passes after, also checking ownership after the input is overwritten. Both
entry points participate in differential byte/malformed/fuzz and every-allocation
failure checks. Short documents delegate directly to the standard parser;
validated plain strings bulk-copy once without running the escape loop.

The first extension regresses history CPU by 5.9% and large-record CPU by 2.7%.
A later variant improves large records but regresses config CPU by 11.6%.
That config profile samples a generic `mem.findPos` search at 23.45% leaf CPU;
disassembly confirms its call in `Source.nextAllocMax`. Moving the plain return
alone does not correct it. Replacing the Unicode-escape substring search with
standard scalar searches and a preceding-byte check removes that sampled call.
All rejected variants and their measurements remain private scratch evidence.

Final alternating remote comparisons use three trials per binary and workload,
without instrumentation. Config median CPU falls from 1.010 to 0.888333 ms/request
and p99 from 1.850391 to 1.723567 ms; sampled maximum RSS medians are both
5,948 KiB. Large-record CPU falls from 0.165556 to 0.136674 ms and p99 from
0.450576 to 0.352772 ms; RSS is 5,152 versus 5,156 KiB. History CPU is 0.460
versus 0.461667 ms and p99 0.520052 versus 0.521906 ms, with identical 5,360 KiB
RSS medians. The small history regression is retained rather than omitted.
These pinned-host diagnostics make no isolated-VM or universal-win claim.

Debug and ReleaseFast each pass 1,764 tests, skip one gated local real-Klippy
fixture and find 334 fuzz tests on the final scalar-search source. The six
standalone parser tests also pass in ReleaseFast. Source is preserved under
`.scratch/speed28/source-round05/`, with raw profiles, rejected binaries and
the three accepted `round05-scalar-*-ab/trials.json` captures beside it.
The published benchmark tables remain the earlier baseline pending all ten
rounds and final isolated/printer verification.

### 2026-10-23: profiling round 6

The owned fixture populates files named by its 266 history rows, then checks
history `exists` fields before load. A mixed history/directory profile places
`statx` at 21.4% leaf samples and file existence at 11.4% inclusive samples.
Existence now uses `Resolved.stat` and its regular-file kind, preserving the
checked root/component/symlink traversal while avoiding file-data open, fstat
and close. Vendor `file_manager.py:386` uses `Path.is_file`, supporting this
metadata-only behavior. No filesystem result cache is introduced.

The data-open-denied regression fails before the change. In-root aliases,
escaping links/traversal, directories, missing files and generated file
creation/deletion pass afterward. Debug and ReleaseFast each pass 1,766 tests,
skip one gated local real-Klippy fixture and find 335 fuzz tests.
Three alternating remote trials per binary complete 36,000 requests: median
CPU 0.485 to 0.450 ms/request, p99 0.604563 to 0.540922 ms and sampled maximum
RSS 5,612 to 5,604 KiB. Raw profiles, per-trial data and exact source remain in
`.scratch/speed28/round06-*` and `source-round06/`. Isolated and physical
verification of the combined candidate remains pending.

### 2026-10-23: profiling rounds 7 through 10

The user requested ten profiling rounds with CPU and memory improvements.
Round 7 profiles a private fake-Klippy fixture containing 1,000 console entries
and two 32-sample temperature stores. Console snapshots now read the deque
directly, reserve only the requested array length and use exact three-field
standard map storage. The old handler fails the one-entry 8 KiB allocation
budget; the first growth-slack variant fails the full 512 KiB budget. The
retained exact-capacity variant passes both, wrapped FIFO, count edge cases
and every request allocation failure. Three alternating remote pairs complete
27,000 requests: median CPU 0.226667 to 0.180000 ms/request, p99 0.467676 to
0.406977 ms and sampled maximum RSS 5,764 to 5,564 KiB. These pinned-host
diagnostics are not isolated release measurements.

Round 8 audits subscription masking and fanout without another source change.
At 100 fresh subscriptions/s, 3,800 sessions validate 22,664 notifications.
The default 50-connection limit rejects the 200/s diagnostic with HTTP 503;
those failed runs are excluded from timings. A private 100-connection limit
then accepts all 7,600 sessions and 45,535 notifications. The C allocation
trace records 63,538 calls and 50,269,838 requested bytes in its 20-second
window. Requested bytes and mmap sizes are not RSS. Subscription copies must
remain connection-owned rather than borrowing request arenas.

Round 9 completes 3,800 fresh WebSocket config sessions, checking the entire
328 KiB reply. Its 1,379 CPU samples distribute work among copies, decoding,
encoding and socket writes. No speculative streaming/ownership rewrite is
retained. Existing outbound TLS certificate/hostname and allocation-failure
tests pass; TLS is not separately profiled and inbound TLS is not implemented.
The WebSocket limit remains 10 MiB; the Klippy ETX frame limit is 20 MiB.

Round 10 completes all 34,200 requests across nine paths with populated history,
console and heater fixtures. Its 3,968 samples identify remaining copies,
sendmsg, parsing, encoding and SQLite/history work. Compilation runs alongside
this diagnostic, so its absolute timing is not release comparison evidence.
No further source change is justified by these last three audits.

Evidence is retained in `.scratch/speed28/round07-exact-*`,
`round08-subscriptions-*`, `round09-websocket-config/`,
`round10-combined/` and `rounds.json`. Combined source passes Debug,
ReleaseSafe and ReleaseFast: 1,768 passed, one gated local real-Klippy skip,
zero failures and 335 fuzz tests. On the user's fresh release request, the
package becomes 0.2.3 and all seven ReleaseFast assets are rebuilt before
isolated measurements, physical validation and publication. The remote sudo
rule and both hosts' sleep blockers remain in place at the user's request.

### 2026-10-23: v0.2.3 final measurements, printer installation and release

The user requested refreshed graphics, a release, physical testing and
publication. All seven static ReleaseFast profiles pass ELF, ABI and checksum
validation. The native benchmark executable is byte-identical to the matrix
asset. Final Debug, ReleaseSafe and ReleaseFast each pass 1,768 tests, one
gated local real-Klippy skip, zero failures and 335 fuzz tests. All 110 Python
tooling tests, four build-policy tests, formatting, shell checks, lint/type
checks and harness cleanup smoke checks pass. SQLite source hashes match.
API registration remains 123/123 endpoints, 130/130 methods and 27/27
notifications; the generated API table passes its freshness check unchanged.

Independent local and remote KVM studies each complete 36 trials and 72 history
comparisons. They complete 479,975 and 479,993 successful requests respectively.
Each uses the actual stripped v0.2.3 asset, matched rich/empty seeds, at least
2,000 offered requests per trial, locked 4 GiB RAM, an isolated physical L3
group, pinned vCPUs and no guest NIC. Local aggregate guest steal is six ticks;
remote steal counters remain zero. Maximum server-vCPU host run-queue delays
are 0.050139% locally and 0.002091% remotely. Neither VM swaps or encounters
quota throttling. CPU partitions are removed, prior slice limits restored and
frequency policies left unchanged. The remote sudo rule and sleep inhibitor
are retained, as requested. Literal zero scheduling delay and fixed physical
frequency are not claimed.

The Forge-X chroot study completes all 24 HTTP trials, 10,440 requests,
126 full 268-object subscriptions and 36 matching history comparisons using
private databases on loopback 7126. Production is paused during load and
restored afterward. Every measured HTTP case has lower median p99 and sampled
RSS with phobos. Remote large-config CPU remains 2.0% above Moonraker,
1.025 versus 1.005 ms/request; every other HTTP workload CPU median favors
phobos. Subscription latency ranges overlap. All twelve active graphics now
show only v0.2.3 and Moonraker, with metric directions and trial ranges.
Numeric sources, executable/source hashes, isolation windows, rejected
experiments and limits are under `docs/perf/optimization-20261023/`.

All five compatible ARM32 daemon assets then pass against real Klippy using
the full Forge-X config, private copied seeds, disabled automatic updates and
disabled job-queue startup. Each verifies all 26 production components,
262/262 requested objects, directory capacity, Fluidd array keys, config/history
reads and all four temperature stores advancing. All five C/Zig floating-point
probes pass. Only this Cortex-A7 board is physically certified. Native AArch64
execution is delegated to the existing hosted CI. Probe processes and owned
printer scratch files are removed afterward.

The authorized production switch installs `/data/phobos-v0.2.3`, SHA256
`ea85ea002a5c138821951f646f56deddf2aa6e001a84eef22c0f549a7fc2372d`,
as PID 13619 on 7125. The launcher, running executable and stopped database
with WAL/SHM sidecars are saved in
`/data/phobos-backups/v0.2.3-20261022T164357Z/`, with rollback guards. Production
is ready and idle, both targets zero, all 26 components healthy and all 262
subscription objects returned. No probe listens on 7126. Board boot ID stays
`6213a6c1-a3b6-4b38-b637-5aa9a116a117`. No hardware command, board reboot,
Klipper restart or firmware restart is used.

Post-install checks match all 273 history job IDs and seven null end times
against an owned copy of the stopped backup, including its WAL. An initial
backup check omitted sidecars and saw only 266 legacy rows; copying the saved
WAL/SHM exposes the seven KV jobs and makes the check pass. Another check
incorrectly expected the default database path in config output; descriptor
inode comparison verifies the actual open database without opening its live
file. Both are corrected harness assumptions, not daemon failures. Deployment
and preservation JSON remain separate from benchmark snapshots. All four
production temperature stores advance; sampled production RSS is 5,876 KiB
with zero process swap after the read checks, not a matched benchmark value.

Package version and release notes become 0.2.3. README, build, standard-library,
memory, performance and harness documentation are updated. The local release
assembler validates all seven assets and versioned note links before commit.
Graphify is skipped because its executable is absent; `graphify-out` is not a
deliverable. Long soaks, printing/uploads, maximum capacity, file-backend
performance and other physical printer models remain unchecked. Main CI and
tag publication follow this verified source commit; their run IDs are reported
with publication rather than asserted in advance.

### 2026-10-23: MQTT test synchronization after native AArch64 CI

Main CI run 39817668216 passes every profile build, both native asset smoke
checks, all x86-64 suites and AArch64 ReleaseSafe. AArch64 ReleaseFast catches
the existing reconnect test asserting 130 subscriptions when the broker has
observed only 100. `MqttCtx.connectBroker` queues subscription writes before
calling its connection hook; the hook does not promise broker receipt. The
test awaited that hook and immediately inspected the independently running
broker. It now also waits for the broker's full count using the existing
bounded wait, retaining the exact assertion. No production code or timeout
is changed. Publication stops before any tag is created.

After correction, Debug, ReleaseSafe and ReleaseFast each pass 1,768 tests,
one skip, zero failures and 335 fuzz tests. Rebuilt native and Cortex-A7 assets
are byte-identical to the measured/printer-tested matrix, so no deployment
restart or replacement measurements are needed. Other captured source blobs
match commit 15370cd8b9f474b15f6aa1225643c51b46b56b03. The capture verification
now names that immutable commit and records the test-only change separately.
This release's publication procedure also downloads and compares all seven
main-CI assets with the measured matrix before creating its annotated tag.
Evidence is `docs/perf/optimization-20261023/post-capture-verification.json`,
the failed hosted run and `.scratch/speed28/mqtt-sync-*` logs/binaries.

### 2026-10-23: publication and live temperature-store verification

The user-authorized release is published at https://github.com/maci0/phobos/releases/tag/v0.2.3.
Annotated tag v0.2.3 points to c1dfde028063656e5e6a5a23e7c31179c8877ea6; main and tag pushes succeed.
Main CI 39820286081 and tag CI 39822018131 pass every build, native suite,
asset smoke, packaging and publication check. Before tagging, all seven main-CI
binaries match the measured matrix byte for byte. After publication, the seven
downloaded binaries and both manifests also match. No asset or tag is moved or
overwritten. The initial failed CI remains recorded with its test-race fix.

The installed Cortex-A7 hash matches the published asset. A read-only live
check confirms Klippy ready, 26 components, all four temperature stores at
1,200 samples, an unchanged board boot ID and no probe listener on 7126.
The stopped backup preserves all 273 job IDs and seven null end times, as
recorded separately. The test-only synchronization change requires no second
printer restart. Both owned VM images/guest trees are removed after copying
their captures and harness; templates and frequency policies are untouched,
CPU reservations are restored, and the sudo rule and sleep blockers remain.

Evidence is `docs/perf/optimization-20261023/publication.json`,
`printer/post-publication-state.json`, the linked hosted runs and
`.scratch/speed28/publication.json`. This documentation follow-up changes no
runtime source, measured data, release assets or annotated tag.

GitHub's aggregate tag-workflow status remains in progress despite all 17
job records showing completed/success and successful public publication.
Independent downloads and checksum/byte comparisons complete without
fabricating a workflow conclusion. The actual aggregate and job states are
retained in the publication JSON.

## 2026-10-24: track Forge-X API and behavior separately

Requested: compare upstream and Forge-X Moonraker and assess a startup flag for
selecting compatibility behavior. Added `api/forge_x_surface.json` and
`docs/api/FORGE_X.md`, with the source revisions, registered API differences,
behavior gaps, current Phobos evidence and an explicitly unimplemented startup
profile proposal. Updated the scanner guide and development guide; corrected
the scanner guide's stale statement that no CI workflow existed.

Compared Phobos's unchanged Moonraker pin
`9008485843740c93e0154ccbdac1fc2b02b03aaa` with Forge-X's `1.4.2` branch at
`f2c3f272d6e27400818a514d9d31d754eeb1b5e3`, downloaded by full revision. Forge-X
`main` is a different release line. Neither the local beta checkout at
`95d1771d8161df5e93eacdf3ec501861e607e202` nor the vendor checkout was changed.
The archive hashes are recorded in the tracker. Ignoring caches, bytecode and
generated version files, 55 source paths differ. A dated upstream reference,
`d4d2074466c834532b46c965beb233f6341e493a`, reduces that inventory to 19 paths;
it is not asserted to be Forge-X's exact fork point. Version drift is kept
separate from custom behavior. Full source/API diff captures and the comparison
script are private scratch artifacts under `.scratch/forgex-compat-20261024/`.

The comparison reproduced two tooling bugs: legacy string-list request verbs
became dynamic names, and literal remote registrations were compared using
their unmounted paths. Added three tests and confirmed they failed for those
reasons before fixing the shared extractor and coverage path normalization.
Unknown list elements remain dynamic. The pinned upstream scan and generated
coverage table remain unchanged.

Verification: all 113 Python tooling tests passed, including 75 API-scanner
tests and its bounded fuzz cases. The focused undefined-name/syntax Ruff check
and `git diff --check` passed. The Forge-X snapshot has no API drift against
its new baseline. The v0.2.3 native dump retains upstream coverage of 123/123
paths, 130/130 RPC names and 27/27 notifications. Separate Forge-X coverage is
117/121 paths, 124/129 RPC names and 27/28 notifications; its expected nonzero
result records the missing timelapse implementation. Four additional timelapse
Klippy remote methods are missing outside that coverage score. The tracker
also records existing-route differences, including print-start macros, upload
dialogs, service preflight, Feather events and object-filtering scope.

No daemon behavior, package version, release, deployment or printer state was
changed. No new runtime flag or WASM integration is claimed. Native Zig suites,
physical-printer workflows and third-party integrations were not rerun for
this tooling/documentation change.

## 2026-10-24: Native Forge-X compatibility

Requested: implement the missing Forge-X features identified by the separate
source/API comparison. Reference: Forge-X `1.4.2`,
`f2c3f272d6e27400818a514d9d31d754eeb1b5e3`, with the upstream vendor pin and both
API baselines unchanged.

Added the validated startup profile `--compat moonraker|forge-x`, CLI schema/help
and API-dump identity. The Forge-X profile selects packaged G-code conversion,
stock print macros, object-query scope, updater service verification and
automatic-refresh skip markers. Standard `moonraker.asvc` loading is shared.
Native timelapse loads from configuration, with bounded HTTP capture, persisted
settings, quiet macro acknowledgements, print-session/final-frame handling,
generation cancellation, ZIP export and FFmpeg video/preview output. Feather
status refresh and active-token progress/failure forwarding are implemented.
See `docs/api/FORGE_X.md`, `docs/TIMELAPSE.md` and `docs/FILE_MANAGEMENT.md` for
behavior and limits.

Upload tests exposed a write-only atomic staging descriptor being reused as a
reader. Conversion now reopens the checked temporary name and verifies its inode;
ordinary uploads retain single-file staging when their destination is unchanged.
Truncated forms cannot publish. Update-progress temporary JSON now uses a scoped
arena; service allowlist parsing preserves state on invalid/allocation-failed
replacement. Capture/output publication checks its generation, and parked
acknowledgements cannot release a later generation. Git conflict paths are
bounded, deduplicated and UTF-8 safe.

Verification: `scripts/test.sh Debug`, `ReleaseSafe` and `ReleaseFast` each
completed with 1,803 passed, one physical-Klippy skip and zero failures, including
342 bounded fuzz tests. Native FFmpeg encoded and decoded an MP4 and generated a
rotated JPEG preview. Loopback HTTP tests exercised snapshot size limits and
multipart fields arriving after a 3MF archive. Service tests used injected
runners; Git refresh/update fixtures used owned local repositories. All four
build-policy tests and their two fuzz tests passed. All 114 Python tooling tests,
the focused Ruff syntax/undefined-name check, Zig formatting and whitespace
checks passed.

Both source scans have no API drift. Runtime dumps retain upstream coverage of
123/123 paths, 130/130 RPC names and 27/27 notifications, and now cover Forge-X
121/121 paths, 129/129 RPC names and 28/28 notifications. The generated table was
updated from the verified dump and its check passes. These are name counts,
not a claim of complete behavioral equivalence. CI has separate coverage gates
and installs FFmpeg for native encoding fixtures; hosted CI was not run here.

Static ARM32 Cortex-A7 ReleaseSafe/ReleaseSmall and AArch64 Cortex-A53
ReleaseSmall builds succeeded. An isolated ARM ReleaseSmall probe inside the
printer chroot on `127.0.0.1:7126` returned ready state, live print/heater status
and filesystem-capacity/directory results. It used a private data directory and
only read-only requests. The first copy exhausted the printer's small temporary
filesystem; only this attempt's files were removed before using the smaller
binary. Probe configuration preserved Forge-X's required
`file_system_observer: none` on its kernel without inotify and trusted only
loopback. The probe was stopped, port 7126 checked clear and its files removed.
Production on 7125 remained ready, with the print complete and both heater
targets zero. No production binary/config/database was replaced or directly
opened, and no motion, heater, update, reboot or shutdown action was requested.
The native Debug host binary was restored after cross builds.

Real camera optics, parked motion, macro/UI dialogs, service updates and
third-party integrations remain hardware/integration checks, not fixture-proven
claims. The package version is unchanged; no release or production deployment
was performed. Python-version identity, API 1.5.0, missing-CAN empty results,
optional components and existing safety no-ops remain deliberate. Full Python
component loading, Jinja2, LDAP, Apprise and a WASM extension host were not added.
`graphify-out/graph.json` exists, but `graphify` is not installed, so its update
was skipped and no graph artifact was changed.

## 2026-10-24: Prepare v0.3.0

Requested: a new minor release, deployment to the existing Forge-X printer and
README instructions for running it. Bumped the package from 0.2.3 to 0.3.0 and
added release notes for the native Forge-X implementation and separate API
tracker. The README now documents the Cortex-A7 asset, checksum verification,
persistent storage, chroot/config/database paths, explicit compatibility profile,
launcher, safe stopped-database backups and rollback. Existing v0.2.3 benchmark
results keep their measured version. Publication and deployment results follow
after verification; no deployment success is claimed by this preparation entry.

Preparation checks pass: native package identity reports 0.3.0; upstream and
Forge-X registration coverage remain 100%, and the generated API table passes
its freshness check. All 114 Python tooling tests, four build-policy tests,
Python lint/format/type checks, measurement smoke tests, Zig formatting,
SQLite source hashes and whitespace checks pass. Complete daemon suites and
the seven-profile release matrix are running before tag publication.

The new-version Debug suite passes 1,803 tests with one skip and 342 fuzz tests.
The README download block stops on any failed download or checksum before
copying an executable. The read-only production baseline is ready with all
26 components healthy, all 262 requested subscription objects present, valid
directory capacity and both heater targets zero. Production is still v0.2.3.

## 2026-10-24: v0.3.0 publication and deployment

Annotated tag `v0.3.0` points to
`b6f56018c9ae789f031125c5cd1d1eb1123a3f12`. Commits and tag were pushed
normally to origin; no force push or verification bypass was used.
[Main CI](https://github.com/maci0/phobos/actions/runs/40071654973) and
[tag CI](https://github.com/maci0/phobos/actions/runs/40072436851) completed
successfully. The publication job verified its uploaded files before publishing
the [release](https://github.com/maci0/phobos/releases/tag/v0.3.0).

Fresh local Debug, ReleaseSafe and ReleaseFast suites each pass 1,803 tests,
with one gated real-Klippy skip, zero failures and 342 fuzz tests. All seven
local static ReleaseFast profiles build and pass ELF/ABI/checksum validation.
Every local release checksum and profile entry matches the green main-CI bundle
and the subsequently downloaded public release. The earlier preparation checks
also cover 114 Python tooling tests, four build-policy tests, both 100% API
registration gates, generated-table freshness, formatting/lint/type checks,
measurement smoke tests and SQLite source hashes. The native Debug host binary
was restored and reports package version 0.3.0. No new performance comparison
is claimed; v0.2.3 measurements retain their original labels.

Deployment used the Cortex-A7 asset from the green main-CI bundle while tag CI
ran. It matches the published binary byte for byte, SHA256
`0069056fcff9baf8c1edc612869180e863883eba2808b7805a88b1a84a2f30ef`.
Before stopping the exact verified v0.2.3 PID, a fresh check confirmed print
complete, idle, ready and both heater targets zero. Preserved the running old
executable, launcher and configuration in the private backup directory
`/data/phobos-backups/v0.3.0-20261024T070206Z/`. After phobos stopped, copied
its database and any WAL/SHM files there. No external database tool opened the
live database. The saved database SHA256 is
`d6bca7b80e685f0048eee93f4767f73ab9e8073ce3f06c2c9bf3b092f2b26b15`.
The replacement was staged on persistent storage and the launcher replaced
atomically, with automatic rollback available on failed health checks.

Production PID 16706 runs `/data/phobos-v0.3.0 --compat forge-x -d
/root/printer_data` inside `/data/.mod/.forge-x`, serving 7125. Its package
identity and executable hash match the release. The final check reports Klippy
ready, no failed components or warnings, all 26 production components and
262/262 requested subscription objects. All 273 history jobs remain. Directory
capacity is valid. The four temperature stores advance from two samples after
startup to 659 each at final capture. Fluidd subscription parameters, an
existing saved settings array-key read and HTTP 200 page retrieval pass without
writing settings or issuing hardware commands. A missing nested settings key
returns the expected not-found response, not invalid params. The empty console
store is readable; visible console event delivery was not newly exercised.
The C/Zig floating-point probe also passed on the physical Cortex-A7.

The printer remains idle with both heater targets zero. Board boot ID
`6213a6c1-a3b6-4b38-b637-5aa9a116a117` is unchanged. No board/firmware/Klipper
restart, motion, heating, real update or system power action was requested.
No probe listens on 7126. Owned deployment-check files were removed; the
rollback backup and installed executable remain. Existing boot integration was
left unchanged, and no reboot was used to test startup persistence.

The session had no available browser, so Fluidd was checked through HTTP and
WebSocket requests rather than visually. Real camera/parking/print-macro and
managed-update workflows retain their documented hardware/integration limits.
API/software/Python identity, missing-CAN results and safety no-ops remain
deliberate. `graphify` remains unavailable, so no graph refresh was performed.

## 2026-10-24: Check the user-initiated reboot

The delayed response to the earlier connectivity question arrived after v0.3.0
had already been deployed. The user rebooted the printer. Its new boot ID is
`68cde3ec-7565-4002-8cf5-74df2701d63f`. The unchanged Forge-X boot service
started Python Moonraker as PID 2078; it became ready, idle, with both heater
targets zero and 273 history jobs. This confirms that updating the manual
`/data/phobos-run.sh` launcher alone does not select phobos at boot.

After checking the exact Python executable, command line, chroot and PID file,
stopped only that API daemon. Saved its service script and manual launcher and,
after it stopped, copied the database and any WAL/SHM files into the private
backup `/data/phobos-backups/post-reboot-v0.3.0-20261024T094348Z/`. Started the
already-published v0.3.0 through Forge-X's existing `start-stop-daemon`, with
PID tracking in `/run/moonraker.pid`. Production PID 2326 is phobos, ready with
26 healthy components, all 273 history jobs, idle and both heater targets zero.
The binary checksum still matches the release. No further board or Klipper
restart, motion, heating or update was requested.

Prepared a one-line service change and updated the README's boot instructions.
The actual BusyBox helper matches `/proc/PID/cmdline`, so its executable matcher
must use `/data/phobos-v0.3.0` directly. A shell launcher replaces itself and
cannot be matched afterward. Non-mutating process-match checks confirm that
difference. The proposed direct-binary launch with `-o` passes a live repeated
start test: the PID stays 2326, the helper returns success and the API remains
ready. Shell syntax and whitespace checks pass. Daemon source and release
assets did not change, so the complete suites were not repeated.

The service file `/opt/config/mod/.root/S65moonraker` remains unchanged while
approval is pending: the user's earlier restriction protects `/opt/config`.
The proposed edit selects the installed binary, keeps logging and compatibility
arguments, and preserves the existing Forge-X setup and stop/PID-file handling.
It does not require a board reboot. Startup on a subsequent reboot remains
unverified and will still select Moonraker until that service change is applied.

## 2026-10-24: Apply the approved Forge-X startup fix

The user explicitly approved the startup change to
`/opt/config/mod/.root/S65moonraker`. Rechecked the installed v0.3.0 binary
checksum, exact service-file checksum, current phobos PID 2326, ready/idle state
and zero heater targets. Saved the original service, launcher, configuration
and, after stopping phobos, the database and any WAL/SHM files under the private
backup `/data/phobos-backups/startup-v0.3.0-20261024T102504Z/`.

Replaced only the service's daemon launch line, using a staged file and atomic
rename. It now launches `/data/phobos-v0.3.0 --compat forge-x -d
/root/printer_data` directly, with the existing PID file, append logging and
`-o` for successful repeated starts. All surrounding Forge-X configuration setup
and stop/PID handling are unchanged. The installed script matches the prepared
file byte for byte, SHA256
`b5651f981ae7e1ed76ebb2cd6a6855ee8376c806b5a190aa12203518288a08e7`.
Both saved configuration files remain byte-identical after service startup.

Verified the actual service through an API-only stop/start and then another
start. PID 2467 runs the published binary, and the second start retains that
PID and reports success. Klippy is ready with no failures/warnings, 26 healthy
components, 262/262 requested subscription objects and all 273 history jobs.
The four temperature stores each contain 84 samples at final capture. Directory
capacity is valid; the printer is idle with both heater targets zero. Port 7126
is clear. The board boot ID remains
`68cde3ec-7565-4002-8cf5-74df2701d63f`; no additional board or Klipper restart,
motion, heating or real update was requested.

The approved boot-service change is applied, replacing the pending state above.
Actual boot after this edit was not exercised. A Forge-X update may restore
the vendor script, and future phobos upgrades must update both versioned launch
paths as documented in the README. No daemon source or release asset changed;
the existing v0.3.0 suites and release CI remain the binary verification. Shell
syntax, shell lint, live service checks and whitespace validation cover this
deployment change. Temporary owned verification files were removed after the
checks; the private rollback backup remains.

## 2026-10-25: Document Forge-X and Z-Mod installation scope

Requested: README installation instructions for both Forge-X and Z-Mod.
Grouped the existing verified Forge-X procedure under printer installation,
with shared AD5M asset download/checksum steps and explicit model/status links.
Preserved its chroot execution, stopped-database backup, boot-service selection,
configuration and rollback guidance. Existing Forge-X section anchors remain
unchanged.

Added a source-inspected, experimental AD5M/AD5M Pro Z-Mod trial. It checks
ARMv7 before copying, uses `/data/.mod/.zmod`, keeps its binary/config/database
in a new private directory, binds only loopback 7126 and leaves production
Moonraker on 7125. The guide includes read-only SSH queries, foreground shutdown
and cleanup. It does not install a Z-Mod boot override or open the live database.
It explicitly records the missing Z-Mod print-start selection, other unverified
integrations and the lack of a Z-Mod compatibility profile. Production use is
not claimed. AD5X is excluded because its MIPS format has no current release
asset; other models require separate verification.

Primary references: [Z-Mod 1.7.4 release](https://github.com/ghzserg/zmod/releases/tag/1.7.4),
[chroot/plugin documentation](https://wiki.zmod.link/Plugin/),
[configuration guidance](https://wiki.zmod.link/FAQ/#configuration-storage) and
the published release archive contents. The inspected AD5M archive SHA256 is
`2a61693d7f83de847805faf1e67c74e283c1aa590fe147c6d6db092e7a0aee93`;
the inspected AD5X archive SHA256 is
`6f230debd47343a3bec1284e009ea341f34f8d2cdd96b896588349eef4e7f565`.
Their packaged BusyBox executables identify as ARM EABI5 and MIPS32 release 2,
respectively. Z-Mod's packaged `components/klippy_apis.py` selects `_PRINT_FILE`
or `_ZSDCARD_PRINT_FILE` using `display_off.cfg`; neither existing phobos profile
selects those commands. Its packaged service also performs SQLite setup, so
the Forge-X boot edit must not be copied across. Older public configuration
branches have different source paths; the guide uses the released 1.7.4
layout and documented chroot rather than guessing interchangeability.

Verification: all ten README shell blocks pass `sh -n`; the three new Z-Mod
blocks pass ShellCheck with the POSIX shell selected. The exact private INI
template starts the native v0.3.0 daemon with no component failures or warnings
and creates its private SQLite file. That check substitutes an ephemeral
loopback port, an owned scratch directory and an absent private Klippy socket,
then terminates and waits for only its own daemon. It does not establish Z-Mod
hardware/UDS compatibility. Whitespace checks pass. No daemon source, build,
API baseline or release asset changed, so complete suites were not repeated.
Archives and extracted inspection files remain ignored scratch data; no image
was mounted or modified, no VM was started and no printer was contacted or
changed for this documentation task.

## 2026-10-25: AD5X MIPS build profile

Added `ad5x-mipsel` to the shared release-profile list, which also drives the CI
build matrix and release-bundle validation. It selects
`mipsel-linux-musleabihf`, `mips32r5+fp64+nan2008`, ReleaseFast and full LTO.
The CPU and ABI requirements come from the packaged BusyBox ELF in the official
Z-Mod 1.7.4 AD5X archive identified in the preceding entry. Its MIPS ABI
attributes require MIPS32r5, o32, NaN2008 and hard float with 64-bit FPU
registers. The ELF header's MIPS32r2 family label alone is insufficient.
The release helper now checks these requirements, rejects ISA extensions and
retains static-link and checksum checks. README, build and CI docs describe
the experimental profile and distinguish source builds from the unchanged
published v0.3.0 assets.

The first daemon cross-build exposed unconditional `termios.ispeed` and
`ospeed` writes in the shared serial adapter. MIPS's typed Linux structure has
neither field. Removed those redundant writes: Linux `tcsetattr` uses the baud
bits already set in `cflag`, as does musl's speed setter. Extended the real
pseudo-terminal test to exercise 9600, 57600, 115200 and 230400 baud, raw 8N1
and bounded silent reads. TD-1, WLED and PanelDue retain the same shared path.

The standard helper built and independently reverified
`.scratch/ad5x-build/phobos-v0.3.0-mipsel-linux-musleabihf`, 6,633,348 bytes,
SHA256 `093991b5ae2e140286898abb9d66adccef4bbb432ae816ae597703870b444672`.
The actual daemon has ELF32 little-endian/o32/NaN2008 flags, MIPS32r5 and FP64
hard-float ABI attributes, no ISA extensions, no interpreter and no dynamic
dependencies. The C/Zig floating-point probe also cross-builds with the same
target, CPU and LTO policy and reports matching ELF attributes. Neither MIPS
executable was run on this host or on a printer.

Verification: native Debug and ReleaseFast suites each report 1803 passed,
one existing real-Klippy skip, zero failures and 342 bounded fuzz tests.
All 120 Python tool tests pass, including
six real MIPS ELF fixtures that accept the intended profile and reject wrong
byte order, legacy NaNs, software float, MIPS32r2 and MSA. Release assembly
checks include all eight profiles. Four build-policy tests pass. Ruff, Black,
mypy, ShellCheck, Zig formatting and whitespace checks pass. Upstream and
Forge-X API coverage remain 100%; the generated API coverage table is current.
The native Debug daemon was rebuilt under `zig-out/bin/`.

No AD5X hardware or kernel execution is certified. Z-Mod print macros and
third-party integrations remain separate compatibility work; no Z-Mod profile
or production-install claim was added. No printer was contacted, no VM or
foreign executable was started, and no image or live database was opened or
changed. Existing releases were not retagged or overwritten. Graphify is absent
from PATH, so the optional graph update was skipped.

### 2026-10-29 — native ZIP release packaging

Added deterministic, platform-specific Moonraker ZIP packages to the verified
release assembler. ZIP payloads retain the source-built executable bytes and
include executable permissions, GPLv3 licensing, version/repository metadata and
a stable architecture-specific `asset_name` used by Phobos's own ZIP updater.
The release manifest now covers raw binaries and ZIPs. Packaging tests check
metadata, permissions, deterministic output and refusal to overwrite artifacts.

For the v0.3.0 Forge-X package, the retained Cortex-A7 source-build output was
checked against the existing published SHA256SUMS (binary SHA256
`0069056fcff9baf8c1edc612869180e863883eba2808b7805a88b1a84a2f30ef`).
The ZIP repackages that exact published payload. A redundant fresh tag rebuild
reached the build helper's 600-second timeout; it was not used as package evidence.

## 2026-11-10: v0.4.0 release and pre-staged deployment

Bumped package version from 0.3.0 to 0.4.0 in `build.zig.zon`. This minor release
incorporates the `ad5x-mipsel` release profile for the FlashForge Adventurer 5X
(MIPS32r5, o32 hard float, 64-bit FPU registers, NaN2008), portable serial termios
handling, deterministic Moonraker ZIP package generation in `tools/release/prepare.py`,
firmware-specific installation guides for Forge-X and Z-Mod in `README.md`, and
streamlined rules.

Verification:
- Fresh local Debug, ReleaseSafe, and ReleaseFast suites each pass 1,803 tests,
  one gated real-Klippy skip, zero failures, and 342 bounded fuzz tests.
- All 121 Python tooling tests pass (including 16 release assembly and MIPS ELF
  validation tests).
- Four build-policy tests pass.
- Ruff, Black, mypy, ShellCheck, Zig formatting, and SQLite amalgamation source
  hashes pass cleanly.
- Upstream and Forge-X API coverage remain 100% (123/123 endpoints, 130/130 methods,
  27/27 notifications upstream; 121/121 endpoints, 129/129 methods, 28/28 notifications
  Forge-X). The generated API coverage table is current.
- The full 8-profile release matrix builds in ReleaseFast with full LTO and passes
  ELF/ABI/checksum verification:
  - `phobos-v0.4.0-armv6-linux-musleabihf`
  - `phobos-v0.4.0-armv7-linux-musleabi-soft`
  - `phobos-v0.4.0-armv7-linux-musleabi-softfp-c`
  - `phobos-v0.4.0-armv7-linux-musleabihf`
  - `phobos-v0.4.0-arm-linux-musleabihf`
  - `phobos-v0.4.0-aarch64-linux-musl`
  - `phobos-v0.4.0-x86_64-linux-musl`
  - `phobos-v0.4.0-mipsel-linux-musleabihf`
- Moonraker ZIP packaging generates deterministic `.zip` packages for all eight
  profiles, verified against `profiles.tsv` and `SHA256SUMS`.
- The native host Debug daemon was restored under `zig-out/bin/` and reports
  package version 0.4.0.

Production inspection and staging:
- Production printer 192.168.0.150 was inspected: actively printing
  `MitoX Case Settings_PLA_31m29s.gcode` (~47% progress, extruder target 220°C,
  bed target 55°C, boot ID `d2cb8328-e874-4828-a032-3ea235878fe8`).
- Per documented safety constraints, no active print or running daemon was
  interrupted.
- The verified Cortex-A7 release binary (`0b3d848374e413f37d0906a4873b34b6055e9c1280f554bc966dc5362d167212`)
  was pre-staged to `/data/phobos-v0.4.0` on persistent storage and verified by
  SHA256. Final daemon swap and backup will take place once printing completes
  and heaters reach zero.

## 2026-11-10: Git update status follows the repository, not the cached record

Requested: fix the stale update status seen on printer 192.168.0.150. With
phobos v0.3.0 serving, `POST /machine/update/refresh?name=forge-x` fetched
`origin/1.4.2` at `febe6f5d` (`.git/refs/remotes/origin/1.4.2` on the printer),
yet the response and `/machine/update/status` still reported `remote_hash`
`2beb3213` and `commits_behind_count` 0.

Cause: `buildStatusPayload` in `src/components/update_manager.zig` returned
Moonraker's cached `update_manager` database record for a git source whenever
one existed, and nothing in phobos rewrites that record.

Change: when the record exists and `git rev-parse HEAD` succeeds in the
repository, `overlayLiveGit` replaces the fields in `live_git_fields` with
`buildGitStatus` output, keeping the cached short version form.
`rollback_version` and the other cached fields are unchanged. An unreadable
repository keeps the cached record. `docs/UPDATES.md` describes the behavior.

Verification:
- New test `status reports the live repository over a stale cached git record`
  failed before the change (found cached `69663338`, expected the fixture HEAD)
  and passes after it. A fuzz test covers `overlayLiveGit`.
- `scripts/test.sh Debug` and `scripts/test.sh ReleaseSafe`: 1,805 passed, one
  gated real-Klippy skip, zero failed, 343 fuzz tests found.
- Not run: ReleaseFast suite, cross-compiled build, and a check on the printer.

## 2026-11-10: v0.4.1 patch release and release upload fix

Requested: push the Git status fix and cut a patch release.

The v0.4.0 tag run (GitHub Actions run 42770382191) passed every job except
`publish`: `gh release create` uploaded `.scratch/bundle/phobos-v*`, which does
not match the `phobos-<target>.zip` packages named in
`tools/release/prepare.py`, so `scripts/build-release.sh --verify-only` on the
downloaded draft reported eight unreadable files. v0.4.0 stayed a draft. The
glob in `.github/workflows/ci.yml` is now `phobos-*`, and `docs/CI.md` lists the
ZIP packages.

Bumped `build.zig.zon` from 0.4.0 to 0.4.1, moved the README install commands to
v0.4.1, corrected the MIPS note in `docs/BUILDS.md`, and added
`docs/releases/v0.4.1.md`.

Verification:
- `scripts/test.sh` in Debug, ReleaseSafe and ReleaseFast: 1,805 passed, one
  gated real-Klippy skip, zero failed, 343 fuzz tests found, on the 0.4.1 tree.
- `uv run --locked python -m pytest tools/release/tests`: 16 passed.
- `zig fmt --check src build.zig` exits 0.
- Not run locally: the eight-profile release matrix and the publish step, which
  only a tag push exercises.

## 2026-11-12: v0.4.2 keeps Klipper's error text

Reported: Orca Slicer showed `HTTP 400: Klippy request failed` at the same time
the printer console showed `!! SD busy`.

Cause: `KlippyCtx.call` discarded a Klippy error result, and `errorReply`
mapped `KlippyRequestFailed` to the fixed string `Klippy request failed`.
Moonraker returns Klipper's `error.message` as the HTTP 400 body
(`klippy_connection.py` `_process_command`).

Change: `call` keeps that message, and the printer handlers attach it to the
client request. HTTP and JSON-RPC then return it. A missing message stays
`Malformed Klippy Response`. `build.zig.zon` is 0.4.2. The README install
commands and `docs/releases/v0.4.2.md` match.

Verification:
- New test `printer: a Klippy SD busy error keeps Klipper's message` checks the
  HTTP and JSON-RPC bodies. `klippy error messages follow Moonraker` checks the
  message shapes.
- `scripts/test.sh` in Debug, ReleaseSafe and ReleaseFast: 1,807 passed, one
  gated real-Klippy skip, zero failed, 343 fuzz tests found.
- Not run: a slicer upload on the printer. The console line and the Orca dialog
  were reported from an AD5M running phobos.

The first `v0.4.2` tag, `c27dd93`, failed CI in `checks`.
`test_assemble_copies_every_asset_and_combines_manifests` requires the packaged
notes to contain a `blob/v0.4.2/` link, which `prepare.release_notes` only
writes when the notes have a relative link. The notes now link
[v0.4.1](releases/v0.4.1.md). The tag had not published a release, so it was
moved to the commit that adds the link.

## 2026-11-15: v0.4.3 drops the repeat print start

Reported: the console showed `!! SD busy` at the same moment `START_PRINT`
ran for `bracket_PETG_20m39s.gcode`.

The gcode store had two commands 57 ms apart. The first was
`SDCARD_PRINT_FILE FILENAME="bracket_PETG_20m39s.gcode"`, answered by
`File opened` and `File selected`. The second was
`SDCARD_PRINT_FILE FILENAME="bracket_PETG_20m39s.gcode.3mf"`, answered by
`!! SD busy`. `printer.log` rolled over at that second and records
`Starting SD card print (position 0)` before `SD busy`. The first job
continued into homing.

Cause: the upload starts the extracted gcode, then a second client starts the
archive name. `print_stats` is still `complete` until the virtual SD timer
runs, so nothing treated the second name as the print already opened.

Change: Forge-X mode redirects `name.gcode.3mf` to `name.gcode` when the
extracted file exists and the archive does not. `startPrint` remembers the
accepted filename for two seconds and returns HTTP 409 `Printer is busy` for
that file or its archive name. A printing or paused `print_stats` state also
refuses the start. `build.zig.zon` is 0.4.3.

Verification:
- New test `printer: a second start of an extracted 3MF is not sent to Klipper`.
- `scripts/test.sh` in Debug, ReleaseSafe and ReleaseFast: 1,809 passed, one
  gated real-Klippy skip, zero failed, 343 fuzz tests found. The prepare tests
  passed, 10 of 10.
- Not run: the printer. This session cannot SSH to it.

## 2026-11-16: v0.4.4 sees Forge-X clients inside the chroot

Reported: the update screen marked Fluidd, Mainsail and Guppy Screen invalid.
Forge-X, Klipper and Moonraker were up to date.

`/machine/update/status` returned `is_valid: false` for the three clients, with
their cached versions. Their `release_info.json` files exist inside the
Forge-X chroot. Phobos PID 22440 runs on the host, where `/root/www/fluidd`,
`/root/www/mainsail` and `/root/guppyscreen` do not exist. The config uses the
chroot paths because Moonraker runs there.

Change: `hostPath` uses an absolute configured path when it exists and
otherwise the same path under `/data/.mod/.forge-x`. Git commands and web or
ZIP targets use it. `build.zig.zon` is 0.4.4.

Verification:
- New test `a missing host path resolves inside the Forge-X chroot`.
- `scripts/test.sh` in Debug, ReleaseSafe and ReleaseFast: 1,810 passed, one
  gated real-Klippy skip, zero failed, 343 fuzz tests found.
- Installed on the idle AD5M. Status then reported the three clients valid:
  Fluidd v1.38.0, Mainsail v2.19.0, Guppy Screen 0.1.0. Klippy was ready.

## 2026-11-16: a repeated print start of the running file succeeds

Orca showed HTTP 409 `Printer is busy` after sending `back_PLA_1h51m`. The
gcode store has one `SDCARD_PRINT_FILE` for `back_PLA_1h51m.gcode`, answered
by `File opened` and `START_PRINT`. `print_stats` is `printing`. The 409 is
`repeatPrint`: the upload starts the extracted file, then Orca starts the
same name again. v0.4.3 returned a conflict so Klipper would not see a second
`SDCARD_PRINT_FILE`. Orca treats that conflict as a failed upload.

Change: a start of the file accepted in the last two seconds, or of the file
that is already printing or paused, returns `ok` and sends nothing to Klipper.
A different file while a job is active is still HTTP 409.

The printer was printing when this was written, so the daemon was not restarted.
`build.zig.zon` is 0.4.5.

Verification:
- `printer: a second start of an extracted 3MF is not sent to Klipper` expects
  `ok` from the second start.
- `scripts/test.sh` in Debug, ReleaseSafe and ReleaseFast: 1,810 passed, one
  gated real-Klippy skip, zero failed, 343 fuzz tests found.

The first `v0.4.4` tag, `451385a`, failed CI. The new test used `/root/www/fluidd`,
which exists and is unreadable on the Ubuntu runner, so the lookup returned
`AccessDenied` before the chroot fallback. The test now uses `/phobos-missing`,
which is absent. The tag had not published a release, so it moves to this commit.


## 2026-11-12: documentation accuracy and history review

Documentation only. `scripts/build-release.sh` builds eight profiles.
`machine.timelapse.*` in the client matrix is a pinned input set; native
timelapse registers those names, and capture still needs configuration and
Forge-X macros. Video encoding needs FFmpeg; a missing executable disables
autorender without disabling capture. CI's Forge-X coverage gate is separate from the
upstream gate.

Uploads stay staged until the form, destination and conversion validate
(`file_manager.zig` `finishUpload` / `prepareUpload`). `publishUpload` replaces
the destination, then writes gcode metadata. A metadata error can fail the
upload before `finishUpload` returns, but leaves the published file in place.
A later print-start error also does not undo replacement.

v0.2.3 memory and performance figures, and the 2026-06-01 Moonraker test-run
notes, are historical. Release-note links run through v0.4.2. Checked against
those sources and local links. No build, device command or benchmark was run.


## 2026-11-13: maintained-guide and API inventory review

The manual API inventory now identifies its Moonraker pin, describes upload print/queue
handling and mixed SQLite/KV history correctly, and records GET for
`debug.database.table`. The duplicated method list was replaced with links to
the scanner baseline and generated per-call table; dynamic Klippy methods stay
separate. The pinned upstream notification guide omits `notify_power_changed`,
not `notify_button_event`. Test-scope detail now links to the dedicated upstream
coverage map and historical run rather than repeating an incomplete list.

Evidence: `api/api_surface.json`, the pinned vendor notification guide,
`src/http_transport.zig`, `src/components/file_manager.zig` and
`src/store/sqlite_store.zig`. Tool guidance includes router registrations, all
eight release asset names and the project-local pytest temporary directory.
The Forge-X comparison describes its local checkout at the recorded comparison
date. Historical captures, release notes and generated coverage tables were
preserved. Checks were static; no device, build or benchmark was run.

## 2026-12-02: build with Zig 0.17.1

Requested: check the Zig 0.17.1 changes and keep phobos idiomatic. Zig
published no 0.17.1 release notes (the download page links 0.17.0's), so the
reference is a file diff of the installed 0.17.0 and 0.17.1 `lib/std`, plus
`https://ziglang.org/download/index.json` for the archive checksums.

`std.http.Reader` gained a required `side` field: a request without
Content-Length or Transfer-Encoding now has no body (RFC 7230), and a
response still reads to EOF. The three hand-built readers (`ws_client.zig`,
`testutil/ws_client.zig`, `spoolman.zig` test peer) parse server responses and
set `.side = .response`. `readBody` in `http_transport.zig` already returned an
empty body without those headers, so request handling is unchanged.
`Io.Event.waitTimeout` now returns `error.Timeout` only after the deadline; the
usb.ids worker's spurious-wake retry loop is removed. `util/sleep.zig` keeps
its loop because it caps each wait at one day for 32-bit timespecs.
`minimum_zig_version`, `scripts/setup-ci-zig.sh` (archive and SHA-256 from the
index; its 0.17.0 checksum matched the previous pin), README, DEVELOPMENT.md
and the AGENTS.md timer rule now name 0.17.1.

0.17.1's `checkAllAllocationFailures` also fails in-place resizes. That exposed
`Connections.broadcastExcept` swallowing allocation failure (`catch {}` on the
target reservation, `catch continue` on status filtering), which the extensions
agent test reported as `SwallowedOutOfMemoryError`. Broadcast now returns
`error.OutOfMemory` before writing any frame, releasing every pin; target
appends use the reserved capacity. `NotifyBus.fanout` and the extensions event
propagate it. A new connections test fails each allocation in turn and checks
refs and written frames.

Verified with Zig 0.17.1: `zig fmt --check src`, `zig build`, and
`scripts/test.sh Debug` (1814 passed, 1 skipped, 0 failed). Not run: ReleaseSafe,
ReleaseFast, cross-compiled release matrix, device.

## 2026-12-02: replace std APIs deprecated in Zig 0.17.1

Requested: keep phobos idiomatic Zig. The compiler does not report deprecated
declarations (std has no `@deprecated` uses), so the census came from every
public std declaration whose doc comment says deprecated, matched against
`src`. All replacements are the targets those comments name:
`std.mem.indexOf*`/`lastIndexOf*` → `find*` (446 renames together with
`std.fmt.bufPrint*` → `std.mem.print*`), `std.fmt.allocPrint*(a, ...)` →
`a.print*(...)` (210), `std.meta.fieldNames(T)` →
`@typeInfo(T).@"struct".field_names` (20; std marks it for removal after
0.17.0), `std.heap.DebugAllocator` → `SafeAllocator` on `smp_allocator` as in
`app.zig`'s existing tests (4), `std.{Auto,String}ArrayHashMapUnmanaged` →
`std.array_hash_map.{Auto,String}` (4), `std.mem.copyForwards` → `@memmove`
with equal-length slices (5; two destinations were longer than their
sources), `std.unicode.utf8Decode` used only as a validity check →
`utf8ValidateSlice` (2), `std.fs.path.resolve` → `resolveAlloc` (2),
`std.fs.max_path_bytes` → `std.Io.Dir.max_path_bytes` (1), and a defaulted
`ArenaAllocator.State` → `.init` (1). The fmt, mem and path aliases are plain
forwarders in 0.17.1, so behavior is unchanged. `std.testing.TmpDir.parent_dir_path`
stays: std names no replacement and still uses it. AGENTS.md lists the
replacements.

Verified with Zig 0.17.1: `zig fmt --check src build.zig`, `zig build`, the
deprecation census (only name collisions and `parent_dir_path` remain), and
`scripts/test.sh Debug` (1814 passed, 1 skipped, 0 failed).

## 2026-12-02: refuse a listener port that is already in use

Found while checking CLI error output: a second `phobos -d <same data>` bound
the same 127.0.0.1 port and shared the database (`ss -ltnp` showed two
listeners). `std.Io.net.IpAddress.listen` with `reuse_address` sets
SO_REUSEPORT as well as SO_REUSEADDR (`lib/std/Io/Threaded.zig`
`netListenIpPosix`). Clearing SO_REUSEPORT after `listen` did not stop a later
bind, so `io.zig` `listenExclusive` now creates the socket with typed libc and
sets SO_REUSEADDR only, as Moonraker's Tornado listener does. A second bind
fails with `error.AddressInUse`, which the CLI reports with a hint.

Verified: a new `io.zig` test failed before the change (second bind succeeded)
and passes after, on 127.0.0.1 and ::1; all `io.zig` tests pass; a duplicate
daemon exits 1 with the AddressInUse message; a restart while the port held
three FIN-WAIT-2 sockets and one TIME-WAIT socket bound and answered
`/server/info` with HTTP 200. The duplicate still opens the database and
starts workers before its bind fails, as the listener binds last.

## 2026-12-02: CLI errors, version and schema follow clig.dev and CLI Spec 0.3

Requested: adherence to https://clig.dev/ and https://clispec.dev/ (v0.3,
candidate). Before: text `--version` printed the `moonraker_version` build
option (`phobos` by default, no version); a usage error dumped the whole help
with the error at the top; the JSON envelope said only "invalid arguments" or
"command failed" and was missing when `-o json` followed the bad argument;
`schema nope` printed its error twice; a missing config file failed as a bare
`error: ParseError` with a stack trace; `serve` and `dump-api` declared no
arguments in the schema.

`main.zig` now parses with `parseArgs` (every argument read first, so `-o` and
`-h` apply anywhere; help wins over errors; `--config=`/`--data-path=` forms)
and reports through `writeFailure`: `phobos: error: <message>: '<subject>'
(<cause>)` and a hint line, or one `{"error":{"kind","message","hint",
"details"}}` line with `-o json`, exit 2 for `usage` and 1 for `failure`.
Config load and listener bind failures name the path or host and a fix.
`--version` prints `phobos <version>`; nothing parsed the old text (CI uses
`-o json --version`). Help gains a commands section, examples and the
project link. The schema declares `--config`/`--data-path` on `serve` and
`--data-path` on `dump-api`, and still validates against
`https://clispec.dev/schema/v0.3.json` with 0 errors. `ConfigError` still
reports a missing file as `ParseError` (tests in `main.zig` require it), so
the message says "cannot read or parse".

Not changed: CLI Spec command names `serve`, `version` and `dump-api` are
reached through flags, not typed words, because launchers and CI use the
flags; their descriptions say so.

Verified: the new `main.zig` unit and fuzz tests, `zig fmt --check`, schema
validation, the manual cases above, and `scripts/test.sh Debug` (1820 passed,
1 skipped, 0 failed).

## 2026-12-02: release v0.6.0

Requested: a minor release of the merged `main`. No other local or remote
branches or linked worktrees existed, so nothing was merged. `build.zig.zon`
moves from 0.5.0 to 0.6.0; `docs/releases/v0.6.0.md` (read by
`tools/release/prepare.py` for the GitHub release) summarizes the commits
since v0.5.0, and the README links it as the latest release. The README
install and deployment steps stay on v0.5.0, the release they were verified
with on the printer.

Verified: `scripts/test.sh Debug` with Zig 0.17.1 (1820 passed, 1 skipped,
0 failed) and the CI Python suites (`uv run --locked python -m pytest
tools/api_scanner/tests tools/client_api_scanner/tests tools/perf_harness/tests
tools/release/tests`, 121 passed). Release assets are built and published by
the CI `publish` job on the tag push. No printer deployment was made.

## 2026-12-02: release v0.6.1

Requested: clean the tree, ignore what should be ignored, merge, and cut a
patch release. No other branches, worktrees or open pull requests existed, so
nothing was merged. `.gitignore` now lists `.mypy_cache/` and `.ruff_cache/`
(CI runs both tools through uv; the caches were hidden only by the
self-ignore files the tools write). Personal tool paths stay in
`.git/info/exclude`. `build.zig.zon` moves from 0.6.0 to 0.6.1 and
`docs/releases/v0.6.1.md` states that there are no functional changes.

Verified: `scripts/test.sh Debug` with Zig 0.17.1 (1820 passed, 1 skipped,
0 failed). No printer deployment was made.

## 2026-12-02: deploy v0.6.1 to the Forge-X printer

Requested: deploy on the printer (192.168.0.150, Forge-X 1.4.2-beta-4-104).
The printer was idle (`print_stats` complete, heater targets 0, idle timeout
Idle). The published `phobos-arm-linux-musleabihf.zip` matched `SHA256SUMS`;
its files were staged in `/data/phobos/.stage-v0.6.1`, rehashed on the
printer and the staged binary reported `{"version":"0.6.1"}`. `/data/phobos`
and the chroot's `/data/phobos` are one directory (same inode, `/data` bind
mount). `S90phobos stop` ended v0.5.0 (PID 1643); the executable, `.version`,
`release_info.json`, `LICENSE`, `S90phobos` and the database with its WAL and
SHM files were copied to `/data/phobos/.backup-before-v0.6.1.20261202155052`;
the v0.6.1 files replaced them and `S90phobos start` launched PID 3464.

Verified after start: `/server/info` reports `klippy_state` ready, 26
components, no failed components or warnings; printer objects return live
temperatures; `/server/files/list?root=gcodes` lists 79 entries; a WebSocket
upgrade on `/websocket` returns 101; Fluidd's page returns 200;
`/data/phobos/phobos -o json --version` reports 0.6.1. The announcements
`NameServerFailure` log lines predate this release (45 earlier occurrences).
Rollback: stop `S90phobos`, copy the backup files back, start `S90phobos`.

## 2026-12-12: Moonraker pin 9008485 to 73e8d79

Requested by the owner: port the upstream behavior changes before v0.7.0.
`vendor/moonraker` moves to `73e8d797660c157ba5740820bef4238c5537e731`
(`v0.11.0-11-g73e8d79`, generated `__version__.py` `0.11.1.dev11+g73e8d79`,
the pdm-backend SCM form the previous `0.10.1.dev20+g9008485` used).
`api_scanner diff` reported no registered-name drift; `api_scanner baseline`
rewrote only the commit, version and `source` line numbers in
`api/api_surface.json`.

Ported, from `diff -ru` of the two `moonraker/` trees:

- `git_deploy.py` `get_repo_status` `repo_detected`, its "No git repo detected
  at configured path" warning, and the `is_valid` known branch/remote/upstream
  commit terms (`buildGitStatus`). Detection uses `git rev-parse --show-prefix`
  being empty, matching `_detect_git_dir`'s `.git` entry at the configured path.
  The dirty/detached/diverged `is_valid` terms stay unported (recorded on
  `machine.update.status`).
- `net_deploy.py` `remote_version` from the release `tag_name`, else `name`
  (`update_net.parseRelease`).
- `metadata.py` `parsing_errors`: always an empty list, because the 100-entry
  and 10 KiB limits apply to fields phobos does not extract (recorded on
  `server.files.metadata`). The 5 MiB record cap needs no code: phobos records
  hold thumbnail paths, not image data.

Already present before this entry: `enable_moonlight`, `use_xheaders`, proxy
trust checks, constant-time credential comparison, the PanelDue script trim and
the Spoolman E-position initialization. Not applicable: the `(no branch)`
detached-HEAD parse (phobos reads `git symbolic-ref`). Not ported: access-log
format, the `metadata.py` object-height and filament-weight regex changes
(phobos parses those fields with its own scanners) and internal refactors.

`conformance/golden/capture.json` stays the 9008485 capture it records; none
of its captured calls is an update-status or metadata response.

Verified: Debug `-Dtest-filter=update` (158 passed) and `metadata` (94 passed);
`api_scanner coverage` 100%; `api_scanner table` regenerated
`docs/api/API_COVERAGE.md`.

## 2026-12-12: v0.7.0 release gate fixes

Owner asked to get main CI green and run the full gate before tagging v0.7.0.
CI run evidence: `gh run view --job <id> --log-failed` on runs 48912949330,
48914225167 and 48926989943.

- `src/testutil/pty.zig`: `Pty.init` sets raw termios. 7a19651 replaced the
  raw-configured `Serial` master with a plain file, so the slave echoed and
  waited for a newline (local Debug fail plus fuzz hang).
- `.github/actions/setup/action.yml`: setup-uv v10 input is `version`;
  `uv-version` was ignored with a warning and latest uv installed.
- `src/components/analysis.zig`: the runner test compares allocator vtables;
  `std.heap.smp_allocator.ptr` is `undefined` (std/heap.zig:352), so the ptr
  compare failed in ReleaseSafe/ReleaseFast.
- `tools/client_api_scanner/tests/test_scan.py`: grammar-failure test uses
  `monkeypatch` and `pytest.raises`; ty rejected the untyped `scan._lang`
  assignment.
- `src/testutil/server.zig`: `cpu_desc` is expected non-empty only when the
  host `/proc/cpuinfo` has `model name`; aarch64 lacks it (arm runners).
- `scripts/check.sh`: the Python test-file inventory lists files through
  `git ls-files`, skipping gitignored `.scratch/` and `.testenv/`; CI count
  unchanged (11 files, 125 tests).
- `tools/perf_harness/tests/smoke.sh`: unsets `ZIG` so the fake zig on PATH
  is used; with `ZIG` set the real compiler ran past the 90 s budget.
- `scripts/verify-backup-restore.sh`: scratch connection opened with
  `uri=True` so `ATTACH` parses the immutable `file:` URI on SQLite builds
  without `SQLITE_USE_URI` (host SQLite 3.54.1).

Verified at 9fad312: CI run 48928377526 all jobs success (publish skipped,
untagged); local `scripts/check.sh` passed with pinned uv 0.13.14 and vegeta
12.13.0 in `.scratch/toolchains/` (sha256 checked); `scripts/test.sh`
Debug/ReleaseSafe/ReleaseFast 2040 passed, 1 skipped (real Klippy socket
absent); `scripts/build-release.sh` and `--verify-only` passed.

## 2026-12-12: v0.7.0 deferred items, Forge-X main, VM verification

Owner asked to close the items v0.7.0 deferred, port the dirty/detached/diverged
`is_valid` terms and the metadata object-height and filament-weight patterns,
report `update_manager`/`octoprint_compat` only when configured, bring Forge-X
compatibility up to date, and verify on a sortie VM rather than the host. The
owner chose plain sortie VMs over the `ghrunner` profile because the repository
is public.

- 3da6e86 `buildGitStatus`: `is_valid` also requires not dirty
  (`git describe --dirty`), not detached and not diverged
  (`git merge-base --is-ancestor HEAD origin/<branch>`), with Moonraker's
  warnings and anomalies (`git_deploy.py` at 73e8d79).
- 365e206 `gcode_metadata.zig`/`file_manager.zig`: `;LAYER_CHANGE`/`;Z:`
  object height, `filament_weights`, and the 100-entry `parsing_errors` limit
  (`metadata.py` at 73e8d79).
- f29c9d2 `transport/http.zig`: Moonraker's access-log line for non-success
  statuses.
- 08df95e `mqtt_client.zig`: one 5 s deadline covers TCP connect, TLS and
  CONNACK; the TCP connect was unbounded.
- 280999d tests: `testutil/tmp_path.zig` replaces the deprecated
  `TmpDir.parent_dir_path`.
- 535ac02 `server.config` reports `announcements.enable_moonlight` and
  `server.use_xheaders` (73e8d79 defaults).
- 2cd86ba capture harness and scanner text name moonraker 73e8d79.
- 70bea52 `scripts/setup-ci-zig.sh` sends sha256sum's `OK` line to stderr. On a
  fresh checkout `$(scripts/setup-ci-zig.sh)` captured two lines and every
  build step on the VM failed with "zig not found".
- ea42a97 `conformance/capture.py` waits for the reply id on a websocket
  request. A `notify_proc_stat_update` arriving first was recorded as the
  `server.info` golden; `replay.py` already skipped notifications.
- 98cb272 `conformance/golden/capture.json` recaptured on the VM against
  73e8d79. It holds only loopback addresses and VM paths, and drops the old
  capture's LAN address and MAC.
- ecf1cc8 `server.info` lists `update_manager` and `octoprint_compat` only
  when their sections exist, as Moonraker loads them. This was the only
  conformance replay difference (events 1, 26, 49), present against the old
  golden too.
- cd4a67b Forge-X: the `1.4.2` release tag `daa334b` has the same
  `.root/moonraker` as the tracked branch head `3e379e2`. Unreleased `main`
  `0a37a1a` (archive SHA256 `ef7bc4d1...ce97`) adds ZIP recovery (`d8c38d6`),
  ported for `--compat forge-x` (`recoverNet`, `net_update.install` `recover`).
  `api_scanner diff` against `api/forge_x_surface.json`: no drift. The other
  `main` commits change Feather screen plugins and macros, not Moonraker.

Verified at 70bea52 on sortie VM 20261212-060158 (Ubuntu noble, 4 CPU): CI run
48939722408 all jobs success; `scripts/check.sh`, `scripts/test.sh`
Debug/ReleaseSafe/ReleaseFast, `scripts/build-release.sh` (8 profiles) and
`--verify-only` passed. With socat installed at ea42a97, each test mode reported
2050 passed, 1 skipped (real Klippy socket absent). Conformance replay at
ea42a97 failed only the 3 `server.info` events that ecf1cc8 addresses. Locally:
Debug `-Dtest-filter=update` 161 passed, `setConfig` 27, `Forge-X` 11.

Verified at cd4a67b: CI run 48946470656 all jobs success (publish skipped,
untagged). On the same VM with socat: `scripts/check.sh` passed (every stage,
warm build cache); `scripts/test.sh` Debug/ReleaseSafe/ReleaseFast each 2052
passed, 1 skipped (real Klippy socket absent); `scripts/build-release.sh` (8
profiles) and `--verify-only` passed; conformance replay against a fresh
73e8d79 capture and against the committed golden: all 54 events equal.

## 2026-12-12: v0.8.0 release

Owner asked for a minor release after the cleanup pass. No other local or
remote branches or worktrees existed, so nothing was merged. `build.zig.zon`
moves 0.7.0 to 0.8.0; the README install examples and latest-release link,
and the TODO release list, name v0.8.0; `docs/releases/v0.8.0.md` covers the
13 commits since v0.7.0. Verified: `scripts/test.sh Debug` on f2b3fda 2052
passed, 1 skipped (real Klippy socket absent); the Debug build reports 0.8.0.

## 2026-12-13: main CI back to green, v0.9.0 release

Owner asked to pull, fix every failure and cut the release. `build.zig.zon`
already said 0.9.0 with `docs/releases/v0.9.0.md` written and no `v0.9.0`
tag, so this release is v0.9.0. No other branches, worktrees or gauntlet
data existed. Every main CI run had failed since the 0.9.0 work landed.

- 9c77dfa `scripts/test.sh`: socat's version is on the second `socat -V`
  line; the first-line match never passed, so strict mode failed every
  test job.
- 2fd6260 release notes: commit count, the `*.example.com` CORS and
  `backup-offdevice.sh` database-only breaks, URL credential redaction,
  and the restore-prune, keyed-copy and credential-file fixes that
  landed after the notes were written.
- 2d8d9a5 `machine.zig`: `sudo_check_argv` replaces the hard-coded
  `sudo -S -l`; the undetermined-check test ran the host's sudo, which
  accepts any password on CI runners. `test.sh` greps its log with `-a`
  (`LC_ALL=C` made one non-ASCII byte turn the log binary).
  `test_dependency_manifest.py` classified non-building in `check.sh`.
- 6a1fb39 `zig fmt` on `datastore.zig`; `test.sh` prefixes echoed
  summary/SKIP lines and the baseline-width lanes write `lanes.log`, so
  CI's per-test tabulator counts each test once; quoted the skipped-lane
  echo whose bare `;` ran `it` as a command.
- b7768b3 `test_backup_offdevice.py`: Ruff quote fixes and a helper that
  brings `_run` under the complexity limit.

Verified: CI run 49082579732 on b7768b3 all jobs success (publish
skipped, untagged). A sortie VM gate on b7768b3 was removed mid-run by
something other than this session (its log stops inside `check.sh`), so
it is not counted. A local `check.sh` copy without the ripgrep/jq/
shellcheck version gates and shellcheck stage passed every other stage.

## 2026-12-13 — API scanner route extraction

Requested by the user as part of the production line-count reduction.
Direct Tornado registrations, unpacked router loops and WebSocket
registrations now share path and handler resolution. The scanner preserves
the original arity rules, route order, component and source locations.
The published release-note count check uses the release tag as its history
endpoint. Untagged release notes still track HEAD.

The new characterization test passed before and after the refactor.
All 163 Python tests, the relevant Ruff, Black and ty checks, and both API
coverage profiles passed. The pinned Moonraker scan produced identical
serialized records in 20 alternating trials. Small, large, missing-argument
and dynamic-argument cases also matched across 20 pairs each. Median paired
CPU differences were within the baseline variation or favored the candidate.
This tooling change does not affect the daemon executable.

## 2026-12-13 — API scan diffs

Requested by the user as part of the production line-count reduction.
The diff indexes registrations with the same last-record-wins rule and
only creates an intersection for sections with fields to compare.
The renderer uses the presence of report lines to detect drift.

The duplicate-registration and sorted-change test passed before and after
the refactor. All 83 scanner tests and scanner ty and Ruff checks passed.
The pinned Moonraker diff reported no drift. Twenty paired runs each of
empty, identical, changed and 10,000-method inputs matched their original
structured data and report text, with lower median CPU time in each case.

## 2026-12-13 — Off-device backup credential staging

Requested by the user as part of the production line-count reduction.
The off-device backup example shares path validation, duplicate detection,
staging and archive append for the secrets and password overrides. The
fixture checks that a symlink to a covered datadir file is deduplicated and
that separately staged credentials retain their archive order and bytes.

All 21 off-device backup tests passed before and after the change.
Bash syntax, pinned ShellCheck and both backup formats passed verification.
Alternating trials matched exit status, diagnostics, member order, modes
and contents for absent, staged, duplicate, large and missing overrides.
The 68-pair repeat of the 1 MiB case measured a median paired difference
of -0.58 ms CPU and -3.96 ms elapsed time. Transfer used the repository's
loopback fixture and SCP stand-in.

## 2026-12-13 — Scanner string resolution

Requested by the user as part of the production line-count reduction.
A present parser node always resolves to a string or the scanner's
dynamic marker. The endpoint handler preserves null for omitted media
types. Empty literals and named constants stay distinct from both.

The characterization test passed before and after the change. All 84
scanner tests and ty passed. The pinned Moonraker catalog was byte-identical
to the starting revision. Fifty alternating scan pairs and twenty pairs
per synthetic case showed differences within baseline variation.

## 2026-12-13 — API dump serialization

Requested by the user as part of the production line-count reduction.
The API dump gives endpoint objects and lists to Zig's JSON writer
directly and removes the duplicated path from the endpoint map value.

The existing dump tests and fuzz harness passed. Both compatibility
profiles produced byte-identical output in ReleaseFast and passed the
coverage and generated-table checks. Across 200 alternating pairs per
profile and data-directory state, median elapsed changes ranged from
-3.8 to -0.06 microseconds.

## 2026-12-13 — Numeric separator validation

Requested by the user as part of the production line-count reduction.
INI and JSON use the same Unicode decimal-digit adjacency check and
retain their respective parser errors. The scanner uses the code point
already decoded while finding the character boundary.

The separator tests passed on both revisions. The new unit and fuzz
tests cover Unicode and malformed separators and compare ASCII inputs
with a digit-adjacency reference. The optimized differential probe
matched 100,000 deterministic byte strings and explicit boundary cases.
Across 20 alternating pairs per workload, median elapsed time fell
for ASCII, Unicode, malformed and long numeric inputs.

## 2026-12-13 — Stable byte-string ordering

Requested by the user as part of the production line-count reduction.
Production callers share Zig's existing stable byte-string sort and
lexicographic byte comparison. Existing unstable sorts keep their
separate algorithm. The unit test checks prefix and unsigned-byte
ordering and the stability of duplicate values. The fuzz test compares
content and pointer order against stable insertion sort.

Debug, ReleaseSafe and ReleaseFast passed with the pinned peers.
The separately provisioned native Klippy test passed on both revisions.
CI checks and release verification passed for all eight profiles, and
both compatibility dumps matched on each profile. The conformance suite
passed 54 events on both builds using an Ubuntu fixture with the capture's
username and device inventory. Host conformance differed on those
environment-dependent values.

Twelve alternating ReleaseFast pairs matched database and file-list
responses under serial and four-client load. Paired startup, throughput,
latency, CPU and peak RSS differences stayed within baseline self-test
variation. The optimized x86_64 executables had the same section sizes.
Instruction addresses and opcodes matched and the differing instruction
operands pointed at moved read-only data.

## 2026-12-13 — API dump refactor withdrawn

The final comparison found higher resident daemon memory even though the
CLI dump output and timings held. The standalone dump change reproduced
a median paired increase of 116 KiB in file-backed proportional set size
after database and file-list requests. The unchanged-binary controls
and the standalone sort change each measured a median difference of zero.
The API dump refactor was withdrawn to preserve daemon memory use.

## 2026-12-13 — Numeric separator refactor withdrawn

After removing the dump refactor, paired daemon requests still showed
a median increase of 60 KiB in file-backed proportional set size.
Unchanged-binary controls showed no paired increase, and the sort-only
comparison remained at zero. The numeric parser speedup was withdrawn
because the cumulative result increased resident daemon memory.

## 2026-12-14 — uv 0.13.15, ruff 0.17.7, ty 1.4.0

Requested by the owner: update uv, ruff and ty. `pyproject.toml` pins ruff
0.17.7 (was 0.17.6) and ty 1.4.0 (was 1.3.0); `uv.lock` refreshed with
`uv lock --upgrade-package ruff --upgrade-package ty`. The uv pin moved from
0.13.14 to 0.13.15 in `.github/actions/setup/action.yml`, `scripts/check.sh`,
`scripts/setup-ci-uv.sh`, `tools/coverage.sh`,
`tools/perf_harness/common.sh`, `CONTRIBUTING.md` and
`docs/THREAT_MODEL.md`. `astral-sh/setup-uv` moved from v10.3.0 to v10.4.2
(commit 36300bab3f61b84e19f32b6bd26b7897f3c7e951).

The four archive checksums in `scripts/setup-ci-uv.sh` come from the asset
digests of the astral-sh/uv 0.13.15 GitHub release
(`gh release view 0.13.15 -R astral-sh/uv --json assets`) and matched both
the published `.sha256` files and `sha256sum` of each downloaded archive.

Verified: `scripts/check.sh` passed with uv 0.13.15 and the CI tool pins
(ripgrep 14.1.0, shellcheck 0.9.0, jq 1.7.1, vegeta v12.13.0) first on
PATH; Ruff, Black and ty reported no findings.

## 2026-12-16 — v0.11.0 review and verification

The requested review covered the maintained Zig code, transports, persistence,
Python tools and release automation. Reference behavior came from Moonraker
`73e8d797660c`. Changes through `fd6bf67` include queue retry and allocation
handling, owned G-code windows, temperature reconciliation, template scope
and null handling, bounded reverse lookups, the opt-in estimator and power
adapters. See the [release notes](releases/v0.11.0.md) for upgrade steps.
The ten previously simulated types require explicit activation. Reboot
and shutdown remain unconditional no-ops.

Verification used Ubuntu 24.04 KVM guests with disposable disks, no printer
or hardware passthrough, Zig 0.17.1 and locked Python dependencies. The
package version was set to 0.11.0 for the builds. Loopback and temporary
fixtures covered HTTP devices, MQTT replies and discarded messages, Klippy
status, GPIO and RF, TP-Link child selection, uhubctl port selection, and
estimator staging, version and digest failures, configuration and processing.
The estimator download fixture supplied the bytes locally. No third-party
estimator binary was installed on a host or downloaded from a live release.

`scripts/check.sh` passed, including 166 Python tests, Ruff, Black, ty,
sample restore checks for both persistence backends and generated coverage
verification. Upstream and Forge-X reached 100% registration coverage.
The x86-64 release executable passed 54 of 54 events against a fresh capture
and 54 of 54 against the committed golden in a guest with one serial port.
The first guest exposed more serial ports than the committed recording.
No expected events or coverage baselines were changed. All eight static
musl profiles passed ELF, ABI and checksum checks. Bundle preparation and
checksum verification covered the binaries, ZIPs and license notice.

Physical Klippy, RF timing, electrical operation, device-specific firmware
and execution on 32-bit ARM and MIPS remain hardware checks. Registration
coverage and the capture sample do not establish full behavioral parity.

Strict Debug, ReleaseSafe and ReleaseFast each reported 2,234 passes,
424 fuzz tests collected, zero failures and one skip for the absent real
Klippy socket. The local release bundle contained eight binaries and eight
ZIP archives. All tests used isolated fixtures. No reboot or shutdown
command was connected to a host service.

### VM comparison with v0.10.0

The previous x86-64 build matched the published v0.10.0 binary digest.
The ReleaseFast executable grew from 6,357,800 to 6,492,968 bytes. Each
trial used a fresh data directory, a six-second warmup and five read-only
endpoints at 200 requests per second for ten seconds. The same KVM guest
ran both versions. These are short x86-64 measurements, not printer figures.

With concurrent builds in another guest, median idle RSS was 4,840 KiB
for v0.10.0 and 5,092 KiB for v0.11.0. Median trial p95 latency increased
from 306.5 to 395.7 microseconds. All 12,000 requests succeeded.

Repeating the six trials in reverse order after compilation, median idle
RSS was 4,840 versus 5,100 KiB. Median post-load RSS was 5,104 versus
5,408 KiB. Median p95 was 239.7 versus 225.7 microseconds with trial
ranges of 231.2–268.0 and 224.3–236.3 respectively. All 12,000 requests
succeeded. The memory increase persisted. The latency difference changed
direction between runs, so these results do not establish a speedup.

## 2026-12-24: review, correction and measurement of the code after v0.11.0

Requested by the user: review the whole code base, fix every bug and smaller fault
found, reduce code, improve speed and power use, and repeat until a review finds
nothing. Later: finish, document and push the work, and bring the branches back
together. All builds and tests ran on virtual machines, none on the workstation.

The range is the 461 commits after `706a6bf`, this entry included. Each commit message holds the fault, the reason and
the reference behavior (Moonraker `73e8d797660c`). The [release notes](releases/v0.12.0.md)
list what changes for users. Changes were written on separate branches, read by a
second reviewer, combined on one branch, and pushed as a fast-forward after the gates
passed on that commit.

### Corrections to earlier statements

- The message of `5146b4a` says that a blank `timer` switched relays. It did not: the
  power device was skipped at start.
- `ff05f43`, on `main` as `184e582`, held the lock for file transfers while an
  upload was scanned and estimated, up to 600 s. The wrong one of two commits had been
  approved. `d98ecd2` corrects it. No release contains the fault.
- Two faults in unpublished commits were found by the second reviewer after a first
  approval: a use after free when a request task was started, and a listing that
  overtook the creation of its directory. Both have a test.

### Results

Benchmark of v0.11.0 against `aad9d60`, both ReleaseFast for x86-64, on one KVM guest
with nothing else running: five alternating pairs, a new process and data directory
for each trial, server on one CPU, load on two others, a simulated Klippy. Medians;
"separate" means that the ranges of the five trials do not overlap.

| Metric | v0.11.0 | now | Ranges |
| --- | ---: | ---: | --- |
| Idle CPU, µs per s | 121 | 36.7 | separate |
| Idle wakeups per s | 4 | 1 | separate |
| Threads | 12 | 10 | separate |
| `server.config` CPU, µs | 89.7 | 62.1 | separate |
| Wakeups per status push at 4 Hz | 2.0 | 1.2 | separate |
| Idle RSS, KiB | 5,696 | 5,892 | separate, worse |
| RSS after load, KiB | 6,476 | 6,892 | overlap |
| Binary, bytes | 6,492,968 | 6,469,160 | |

CPU and latency of `server.info`, system info, a 64 KiB database item, object
queries, the history list, the file list and status pushes at 200 Hz differ by less than
their ranges. v0.11.0 ended by the signal on SIGTERM; phobos now exits with 0.
The file list was 3.4% slower with overlapping ranges; an earlier comparison had shown 6%.
No printer was measured. `aad9d60` is not on `main`: its shipped code is that of
`37d31a8` without the final correction in `src/util/process.zig`. The later changes to
the configuration, the account notifications and the connection limit were not measured.

Earlier measurements during the work, each on its own fixture: an emergency stop sent
behind a pending script reached Klippy after 0.113 ms instead of 2,000 ms; a filtered
history list of 5,000 jobs took 54 ms instead of 174 ms; idle context switches with
power, button, PanelDue, MQTT and Spoolman sections fell from 190 to 3.15 per s; a
listing of 300 files with the file backend had used 435 MB. A cross-filesystem move of
8,000 files that failed late lost about 1,050 files in two of two runs before the fix.

Production code counted without comments and blank lines went from 44,798 to 45,457
lines, in-file tests from 42,971 to 51,944. The production code did not shrink: the
refactorings were offset by the corrections and the restored Moonraker behavior.

Gates on virtual machines, x86-64, strict mode: on `3da2ec8`, Debug, ReleaseSafe and
ReleaseFast each reported 2,545 passed, 0 failed and 1 skipped for the absent real
Klippy socket; on `90a4860`, 2,553 passed, 0 failed and the same skip. `scripts/check.sh`
and the 32-bit ARM build passed on both. GitHub CI passed for `3da2ec8`, including the
native ARM64 suites.

One gate run on the combined branch failed in ReleaseFast. The new cleanup of canceled
commands closed the output pipe when the first process of a group ended, so another
one could be ended by SIGPIPE before it removed its lock file. The pipes now stay open
until the group has ended. The test fails with the old code each time and passed 16 of
16 runs with the new one.

The gates on the later commits failed twice. Ruff refused five lines of the new
notification check. ReleaseSafe and ReleaseFast failed a new test that identified a
handler by its address, because an optimized build can give functions with the same
body one address. The test now compares each handler with that of an unchanged
instance.

### Not verified

- No printer, GPIO line, relay, serial panel or RF device was used. The Klippy side
  was a fixture. The 32-bit ARM tests were compiled in every gate run and executed
  under an emulator only for an earlier commit, where two tests failed because of the
  emulator.
- Mainsail 2.20.0 and Fluidd 1.39.0 were run in a browser against phobos with
  simulated devices for the component list. KlipperScreen was read from source.
- The review did not end with a round that found nothing: the last complete round
  found one fault (`84dea3c`). The remaining work is in [TODO.md](../TODO.md).

## 2026-12-24: server.restart and release 0.12.0

Decided by the owner: `server.restart` restarts phobos and is refused during a print,
and the work since v0.11.0 is released. It is a minor version because the
[notes](releases/v0.12.0.md) name changes of behavior.

`server.restart` runs through the SIGTERM path and then replaces the process image. An
exit was rejected because the documented Forge-X installation has no service manager to
start phobos again. The refusal while an update runs was added by the implementer: a
restart would leave the Git or install step running beside the new process.

`tools/release/restart_smoke.py` restarted a ReleaseSafe and a Debug x86-64 build twice
each: the process id stayed the same, only the standard streams passed the exec, and a
SIGTERM sent right after a third request ended the process with status 0. Commands that
phobos started, such as a timelapse render, are not ended by a restart. Neither the
restart nor the release was tried on a printer.

## 2026-12-24: uv 0.14.0

Requested by the owner: move every repository that uses uv to the latest
release. The uv pin moved from 0.13.15 to 0.14.0 in
`.github/actions/setup/action.yml`, `scripts/check.sh`,
`scripts/setup-ci-uv.sh`, `tools/coverage.sh`, `tools/perf_harness/common.sh`,
`CONTRIBUTING.md` and `docs/THREAT_MODEL.md`. The four archive checksums in
`scripts/setup-ci-uv.sh` come from the release's `.sha256` assets. `uv.lock` is
unchanged. Verified with `scripts/check.sh` on uv 0.14.0.

## 2026-12-24: a client that does not read delays nobody

Requested by the owner, who asked to close the open item "Stops behind a slow client".

Broadcasts wrote to every WebSocket client while they held Core. A client that stopped
reading could hold up whatever needs Core, such as an emergency stop from a GPIO button
or PanelDue, until the write limit of 5 s. Each client now has a queue
(`src/server/outbox.zig`). A broadcast writes what the socket takes at once and queues
the rest, which a task sends while frames wait. The queue is limited to 256 KiB per
client, and to 1 MiB over all clients with 32 KiB kept for each. A client that exceeds
its limit or takes nothing for 5 s is disconnected.

Measured on an x86-64 virtual machine with the published v0.12.0 binary and a
ReleaseFast build of this change, one run each: a fake Klippy sent a 30 kB status ten
times per second to a subscribed client that never read, while another client sent
requests for 30 s. The longest answer took 4,992 ms with v0.12.0 and 0.6 ms with the
change. Peak RSS was 6,896 KiB and 6,964 KiB.

A test in `src/transport/ws.zig` sends 32 MiB to a client that does not read and calls
the emergency stop with Core held, as a button does. Both must finish within 3 s, and
the stop must reach Klippy. No printer, button or serial panel was used.

Repeated runs found two faults in the new tests, none in the queue. One test expected
the queue's memory to be freed as soon as the client had the last frame, which can be a
moment earlier. It now waits for the queue to end. With a 50 ms delay added after each
queued write, the old test failed and the new one passed. Another test slept with the
queue locked, so the reply it waited for could take many seconds to get in.

Four alternating runs against v0.12.0 with clients that do read showed no difference
beyond the run-to-run range in request latency, CPU time or wakeups. The medians for RSS
were 5,934 and 5,916 KiB idle, 6,962 and 6,858 KiB loaded.

## 2026-12-24: release 0.13.0

Decided by the owner: the fix for the delay by a client that does not read is released
as a minor version. The [notes](releases/v0.13.0.md) name the new limit at which a slow
client is disconnected. The configuration, the API and the database format did not
change.

## 2026-12-24: note on Moonraker's Klippy relay, and stale write descriptions

The owner asked to record in this repository that Moonraker keeps `/klippysocket`
connections open after a logout. The [threat model](THREAT_MODEL.md) has the note.

Reproduced on a virtual machine with Moonraker `50a2441acf64`, `force_logins: True` and
a fake Klippy socket. Two users each opened a relay and sent `info`. One then logged out
and the other was deleted. The token of each was refused with 400, and the relay of each
still answered `info`. No other Klippy request was tried. In `73e8d797660c` the same
code was read, not run.

`docs/STDLIB.md`, `DEVELOPMENT.md` and a comment in `src/util/deadline_writer.zig` still
described the write mutex that the frame queue replaced. They are corrected. No behavior
changed.

## 2026-12-24: v0.13.0 on a printer

Requested by the owner. The published ARM binary (checksum and attestation verified) ran
on a FlashForge AD5M with Forge-X, Linux 5.4.61 and 117 MB of RAM. The installed
phobos v0.6.2 kept serving port 7125. The trial used loopback port 7126, the real Klippy
socket, private directories and the printer's configuration without `[feather_updates]`,
`[authorization]` and the included user file. `[update_manager]` was used only in the
run with the database copy. The printer was idle and cold.

- phobos was ready after 0.7 to 0.9 s with no failed components or warnings.
- With a subscribed client that did not read, the longest of the other client's
  requests took 13.2 ms. The same test took 4,984.8 ms with v0.12.0. One run each.
- On a copy of the database, history, all namespaces, users and the update status
  equaled those of v0.6.2. Backup, compaction and a write worked on the copy.
- Upload, download, range, copy, folder move, zip and deletion worked. Object heights
  are 50.0 and 12.6 mm for two OrcaSlicer files, as Moonraker's parser reports. v0.6.2
  reports 50.4 and 13.
- Login, refresh and logout worked, and logout ended the user's Klippy relay.
- `server.restart` kept the process id, and SIGTERM ended every run with status 0.
- Ten minutes with four subscribed clients, a connection every 0.5 s and steady requests
  gave no failed request. The slowest took 238 ms. RSS stayed at 6,324 KiB for the last
  five minutes, and CPU time was 2.0 % of one core.

`usb.ids` could not be fetched because the certificate of `www.linux-usb.org` has
expired; `curl` refuses it as well. USB devices then have no names from that list. An
upload that seemed to delay status requests for 6.5 s was caused by the memory use of
the test client. With a client that streams the file, no request to phobos took more
than 19 ms.

Heating, motion, a print, an emergency stop, Feather updates and an installation in place
of v0.6.2 were not tested. The trial directory was removed from the printer afterwards.

## 2026-12-24: v0.13.0 installed on the printer, heat, motion and a print

The owner asked for the installation in place of v0.6.2 and for the physical tests, with
someone next to the printer and the bed clear. The program and the database were copied
first. The API was down for about 2 s, and no component failed.

- The 305 history jobs, the totals, the namespaces and the web interface settings
  equaled the answers of v0.6.2 before the installation.
- Heating to 60 °C and 38 °C, homing and small moves worked. A move out of range
  returned 400 with Klipper's message.
- A job of cold moves started with its upload. During the job `server.restart` returned
  409 and the deletion of its file 403. Pause and cancel worked.
- A PETG frame (30 x 30 x 2.4 mm, 12 layers, 240 °C) printed to the end with a pause and
  a resume. History kept the file's metadata, which v0.6.2 did not store. The longest
  gap between two status updates was 0.67 s.
- `printer.emergency_stop` during a move, with a client that did not read, stopped both
  controllers. The reply came after 194 ms and the other clients had
  `notify_klippy_shutdown` after 246 ms. Idle, a stop took 47 ms over the network, and
  28 ms on Klipper's own socket on the printer. One run each.
- After `printer.firmware_restart` the printer was ready in 8.1 to 8.4 s, three times.
- `server.restart` kept the process id. RSS was 5,960 KiB after it.

Not tested: a reboot of the printer, Feather updates, and a print longer than seven
minutes. The test jobs and files were deleted; the history totals still count both jobs.

## 2026-12-24: Status updates follow the subscribe reply

Found during the tests above, from a test client that stopped while it subscribed. The
cause of that stop was not proven, and 202 later subscriptions did not repeat it. The
code did show a fault: a connection received updates from the moment it asked for a
subscription. An update newer than the values in the reply could arrive before it. The
client then kept the older value until the next change, because Klipper reports a change
once. Moonraker adds the subscription after Klipper's answer.

A connection now gets no status update until Klipper has answered. Later ones are held
until the reply is sent. A client that misses 64 of them is disconnected.

A new end-to-end test sends an update before and two after Klipper's answer. It fails
without the change. 2,567 tests passed and one was skipped in Debug, ReleaseSafe and
ReleaseFast, and `scripts/check.sh` passed, on virtual machines. The change is not in a
release and does not run on the printer.

## 2026-12-24: release 0.13.1

The owner approved this release and its installation on the printer. It is a patch
version: the only change to the program since v0.13.0 is the order of status updates
around a subscribe reply. The [notes](releases/v0.13.1.md) say that the fault was found
in the code and not seen on a printer.

## 2026-12-24: v0.13.1 installed on the printer

Approved by the owner with the release. The published ARM package (checksum and
attestation verified) replaced v0.13.0 on the FlashForge AD5M while it was idle, after a
copy of the program and the database. phobos was healthy after 1 s with no failed
component or warning. History, totals, namespaces, web interface settings and webcams
were unchanged.

In 40 s, 161 clients subscribed, four at a time, each with two more requests in flight.
Every request was answered, no status update came before a subscribe reply, and every
client received updates after it. v0.13.0 had shown no early update in 202 tries either,
so this does not prove the fix; the end-to-end test does. The physical tests were not
repeated.

## 2026-12-25: more tests on the AD5M and five fixes

The owner asked for more tests on the printer and for fixes of what they find. The
printer had just been switched on, and v0.13.1 was running.

Found and fixed:

- `.css` and `.svg` files were sent as `application/octet-stream` with `nosniff`, so
  browsers refused the custom themes of Fluidd and Mainsail. Downloads now name the type
  of known files. HTML and JavaScript do not get one.
- `server.files.list` took 1.1 to 1.3 s. The gcodes root of this printer is `/data`, and
  the listing walked the excluded `.mod` tree before leaving it out. It no longer enters
  excluded directories and takes 12 to 31 ms.
- `server.webcams.test` called both Forge-X cameras unreachable. Port 80 is an IPv6
  socket, and Zig's HTTP client refuses `[::1]` as a host name. Plain HTTP requests to
  IPv6 addresses now work, for Spoolman and power devices too. HTTPS to such an address
  still fails.
- Creating a folder that exists and deleting one with content both said "Invalid
  params". They now say "File exists" and "Directory not empty".
- `/server/files/klippy.log` and `/server/files/moonraker.log`, which Fluidd and Mainsail
  offer as log downloads, returned 400. They now return Klipper's log and phobos's own.

Tested without a fault:

- phobos started with the printer and was ready together with Klipper after 18 s. The
  clock then jumped by 4 h 40 min.
- A job of cold moves ran to its end in 27.6 min. For 14 minutes of it, four clients and
  6,130 requests gave no error and no reply over 0.33 s. An earlier minute had one 7 s
  pause for all clients. It did not come back, and its cause is not known.
- Broken HTTP and WebSocket input, 40 half-open connections, 30 aborted subscriptions, an
  aborted upload and a 20 MB upload during the job: clean refusals, no open file left
  over, peak RSS 11,272 KiB.
- Moonraker from Forge-X ran next to phobos with its own data directory. About 100
  answers were compared by status and fields. Besides the logs above, the differences
  were numbers without `.0`, shorter error texts, and 404 where Moonraker answers 400 for
  a missing file.
- Metadata of the five real G-code files matched Moonraker's parser, except for the
  missing 32x32 image and the estimated time, which Moonraker reads as 0.
- Fluidd was updated from v1.38.2 to v1.39.0 and rolled back. Its files equaled those
  before. The version kept for a rollback is now v1.39.0 instead of v1.38.1.
- Users, tokens, webcams, the database, the job queue, file operations, a Klipper restart
  (8.4 s) and the pages of both web interfaces.

The build of commit `8d82b3a` runs on the printer in place of v0.13.1 and still calls
itself 0.13.1. The fixes were checked there, and the log downloads and both themes in a
browser or by request. Settings, history and webcams were unchanged. All CI jobs passed
for that commit. The changes are not in a release. Feather's own update screen and a
long print with heat were not tested. The test job and its file were deleted; the
history totals still count the job.

## 2026-12-25: release 0.13.2

The owner approved this release. It is a patch version with the five fixes above. The
[notes](releases/v0.13.2.md) list them. The program differs from the checked build
`8d82b3a` only in its version.

## 2026-12-25: v0.13.2 installed on the printer, more tests

The owner asked for the installation and for more tests. The printer runs the published
package. Its checksum and attestation were verified, and the SHA-256 of the installed
program (`49c312e7…d310`) equals that of the package. Klipper was ready afterwards, no
component failed, and history, totals, webcams, UI settings and the file list were
unchanged. The previous program and database are in `/data/phobos/.backup-before-v0.13.2`.

On v0.13.2:

- 888 HTTP requests from three clients and four WebSocket subscriptions in 50 seconds: no
  error, slowest request 227 ms, longest gap between status updates 1.14 s. Resident
  memory was 8.9 MB with a peak of 9.5 MB, and the open files went back to 10.
- `server.restart`: listening again and Klipper ready within the same second in the log.
- Nine pages of Fluidd and Mainsail loaded. The only failed request was Mainsail's
  `/img/sidebar-background.svg`, which goes to the web server on port 80, not to phobos.

On the earlier test build `8d82b3a`, which differs only in its version:

- Moonraker from Forge-X ran next to phobos with its own data directory. A WebSocket
  client of each sent 44 calls and nine G-code commands. Both sent 93 status updates with
  the same fields and the same console lines, and no value was stale afterwards.
- Differences: a second `server.connection.identify` is an error in Moonraker and
  succeeds in phobos, `printer.objects.query` without `objects` likewise, and some error
  texts are shorter.
- `kill -9` during writes, three times, about 2,700 writes: every confirmed value was in
  the database afterwards. phobos was ready again after 0.8 s.
- Feather's automatic update check ran after a Klipper restart, without an error in its
  log. Its log also shows an update of Forge-X started from the screen on 2026-12-24,
  while v0.6.2 was running. An installation from the screen is not tested since.
- Moonraker's local socket `comms/moonraker.sock` is not implemented. The
  [API surface](api/API_SURFACE.md) describes it, and nothing said that it is missing.

## 2026-12-25: differences from Moonraker

The owner asked for more tests and for the differences to be fixed. Moonraker `73e8d79` and
phobos ran next to each other on the same requests, with a simulated Klipper, MQTT broker,
Spoolman, WLED and power devices. The test programs are not in the repository.

| Comparison | v0.13.2 | Afterwards |
| --- | --- | --- |
| 1,014 JSON-RPC requests, lines of differences | 898 | 283 |
| 245 HTTP requests, differences | 141 | 61 |
| Printing, files and state changes: answers and events only in Moonraker, of about 380 | 86 | 35 to 45 |
| Logins, power devices and MQTT: steps with a difference, of 190 | 126 | 56 |
| 203 template expressions, mismatches | 93 | 16 |
| 960 random template expressions, mismatches where Jinja gives a value | 84 of 600 | 6 of 600 |

The rest was read one by one. It is timing, wording, a deliberate limit listed in
[TODO](../TODO.md), or a Python error in Moonraker. The rows about printing and logins vary
by a few with the load of the computer.

Changed:

- Error replies give Moonraker's reason and code. Uploads, wrong verbs, folders and
  `printer.objects.query` without `objects` answer as Moonraker does.
- phobos serves Moonraker's local socket `comms/moonraker.sock`, all of Klipper's endpoints
  under `/printer`, and HTTPS to IPv6 addresses. A second `server.connection.identify` is
  refused.
- History names the user who started a print and, with `[spoolman]`, the spools used. A
  print can be started again after a shutdown of Klipper.
- **Changed default**: `[authorization]` without `trusted_clients` trusts nobody, as in
  Moonraker. Before, phobos trusted the machine it runs on (loopback) then. Without the
  section, or with `trusted_clients`, nothing changes.
- A logged-in user on an untrusted address gets one-time tokens, which Fluidd needs for
  every upload and download. `max_login_attempts` is enforced.
- Power devices are listed in configuration order. MQTT publishes Klipper's first status
  when the broker connects after it.
- Users and the API key of a Moonraker database are taken over. phobos ignored them before.
  With the database of an older Moonraker, which stored the key under another name, phobos
  did not start.
- Klipper macros can call `start_job_queue`, `pause_job_queue`, `shutdown_machine` and
  `reboot_machine`. phobos had not registered them, so Klipper refused the macro. The last
  two still do nothing on the host.
- IceSL names lose their leading spaces, and Simplify3D temperatures may have spaces.
  1,320 generated G-code files of 11 slicers were compared with Moonraker's parser. The
  other differences come from values that no slicer writes.
- `server.config` lists every included file with its sections, and the options of
  `[update_manager]`, `[octoprint_compat]` and `[webcam <name>]` with their types and
  defaults. Both programs read a configuration of 17 sections with odd spacing, comments,
  line ends and includes to the same values. phobos also accepts commas between the entries
  of a list, and hides values whose names look like credentials.
- The configuration parser reads continuation lines indented with non-breaking spaces, which
  it refused, section names with brackets (`[power relay[1]]`), and the rarer line separators
  as Moonraker does. Found with 1,600 random files. Spaces inside the brackets, as in
  `[server ]`, are still ignored, where Moonraker takes them as part of the name.
- Templates of sensors, power devices, notifiers and buttons take slices, tests with
  arguments (`is divisibleby 5`, `is true`), the filters `sort`, `min`, `max`, `sum`,
  `unique`, `reverse`, `dictsort`, `map`, `select`, `reject`, `selectattr`, `rejectattr`,
  `format`, `truncate` and `escape`, `str.format`, and nine more string methods. phobos
  refused them. `2 * x is gt 3` groups as in Jinja, and `tojson` writes the same text. Found
  with 203 written and 1,440 random expressions, compared with Moonraker's Jinja environment.
- A configuration that phobos refuses is reported with the file, the line and the reason, or
  with the section and the option. Before, the message was "ParseError" or "the server
  stopped (InvalidValue)".

On the AD5M, the build of commit `5b035a6` ran next to the installed v0.13.2 on its own port
and data directory: 20 of 21 reads had the same status and fields, and the other had
a different number of samples. 180 requests from three clients had no error. The local
socket passed 10 calls and status updates, also after `kill -9`. A 20 MB upload took 2.7 s
with a peak of 6.3 MB of memory. One call of the test was not a read: it paused the idle
printer. Nothing moved or heated, and the pause and the idle timeout were reset. The build
of the last code commit passed the same reads and 180 requests again, without that call, with
a peak of 11.6 MB of memory while all 278 objects were queried. The test files were removed,
and v0.13.2 stays installed.

CI run 51734304809 of the last code commit passed all tests, checks, builds and smoke tests.


## 2026-12-25: new design, website and text pass

Requested by the user: a better design for the brand, the website and everything visible, a
GitHub Pages site, and the humanizer and unslop rules applied to all text. The maintainer decided
on the scope; the design was made for this change.

Changed:

- Mark, colors and type: [BRAND.md](BRAND.md). `tools/site/mark.py` draws the files in
  `assets/brand/`, the banner, the icons and the link preview, and `--check` compares them with the
  drawing. `assets/logo.svg` is gone.
- Website in `site/`, built by `tools/site/build.py` without dependencies and published by
  `.github/workflows/pages.yml`: [SITE.md](SITE.md). It loads nothing from other hosts.
- The hero and the banner are to scale: the moon has 12.02 % of the area of the disc, as phobos
  v0.2.3 (4,512 KiB) against Moonraker (37,536 KiB) in [MEMORY.md](MEMORY.md).
- The shape of the moon comes from the USGS release of the Mars Express HRSC elevation model and
  image mosaic (public domain), reduced by `tools/site/moon.py`. Two faulty columns at longitude
  180 are replaced there. The fonts are Geologica and Martian Mono under OFL 1.1. [NOTICE](../NOTICE)
  names both sources.
- The charts in `docs/perf/optimization-20261023/` are redrawn. All 92 bars have their old values,
  and `plot-inputs.json` is unchanged.
- **Changed meaning**: `docs/api/coverage_heatmap.png` counts the statuses of the per-call table.
  The old picture showed depth scores assigned by hand.
- Correction: the README called Phobos the smaller moon of Mars. It is the larger one.
- The README's download commands are chained with `&&`. `set -eu` closed the terminal of a reader who
  pasted them when a checksum failed.
- Text of the guides, the reference, the release notes, the tools and the comments in `src/` was
  rewritten in plain words. This ledger keeps its old entries as they were. Afterwards every
  rewritten document was compared with its old version and with the code. That found 30 wrong
  statements, among them some that the old text had too, and they are corrected. In code, only
  messages changed.
- The API table counts 139 calls that differ from Moonraker, up from 94. The code did not change:
  the notes of 45 calls already named a difference. "Klipper remote method (clients cannot call
  it)" replaces a label that said clients could.
- Comments in 39 files of `src/` were left as they were, apart from 25 dashes, because other
  uncommitted work touches these files.
- Correction: the second benchmark PC is a Ryzen 9 9950X. Two method records said 5950X.
- `docs/BACKUP_RESTORE.md` and the website say that releases up to v0.13.2 do not take over the
  user accounts and the API key of Moonraker.

Measured for the website, on a PC and not on a printer:

- `GET /server/info` of the published v0.13.2 and of Moonraker `73e8d79` with one configuration:
  the same 11 fields and the same 23 components in another order. The version differs.
- Idle memory, median of three starts: v0.13.2 6,284 KiB, v0.2.3 4,832 KiB, Moonraker 56,744 KiB
  ([trials](perf/idle-20261225.json)).

## 2026-12-25: a page at `/`

Part of the same request. Moonraker shows a welcome page at `/` (`WelcomeHandler`). phobos answered
404 there, so somebody who opened the printer's address with the port saw a JSON error.

phobos now serves one HTML document (`src/transport/welcome.zig`, `welcome.html`) without a script, a
font or a request to anything else. It says in one sentence whether Klipper is ready, and otherwise
what to do. Below are failed components, warnings, addresses, versions and up to five announcements.
For the page, the connection to Klippy keeps the last `state_message`, up to 1,024 bytes.

Differences from Moonraker:

- A visitor without access sees its own address, the requested host, whether other websites may send
  requests, and the `trusted_clients` lines to add, or the advice to sign in where a login is
  required. The page says to list 127.0.0.1 too when the section is new, because a list replaces
  the trust in loopback. Moonraker also shows the version, the state of Klipper, warnings, announcements and the
  names of its Linux user and service. The API of both servers refuses these to the same visitor.
- There is no form for the sudo password.
- Other methods get 405 with `Allow` as JSON, and OPTIONS gets 204.
- phobos ignores `route_prefix`, for the page as for the API. Nothing said so before; the
  [API surface](api/API_SURFACE.md) now does.

The page has 6.2 to 6.8 KB. Eight states were looked at in Chromium at 390x844 and 1280x800, with a
scripted Klippy. The Cortex-A7 release build grows by 30,720 bytes to 7,401,848. Not checked: a real
printer, a screen reader and other browsers.

Checked for both entries: 244 Python tests, the linters and Biome passed on this tree. `scripts/check.sh`
and the ReleaseSafe tests (2,648 passed, 1 skipped) passed on a virtual machine before the page at `/`
was added. The Debug tests with the page had 2,662 passed, 1 skipped and 1 failed: changing a password
took 5.6 s on that slow machine, longer than the test waits. The user asked to push without waiting
for CI, so run 51751411755 was still going at the time of the push.

## 2026-12-25: review fixes merged

The owner asked to merge all local work and to release it. The fixes come from a separate review of
v0.13.2 and were ported to the current code. Where both had changed the same lines, the current
behavior was kept: the reply and the `Location` header of an upload, and the refusal of a second
`server.connection.identify`.

- Uploads take the form fields in any order. A nested file name before `root` no longer creates a
  folder in the wrong root. Field names, quoting and the boundary are read as in RFC 2046 and 7578. The
  answer to an upload that starts a print comes after 20 seconds at the latest, even when the start
  macro still runs.
- A token must be signed with the key of the user it names. Before, one user's key could sign a token
  for another user. Only somebody who already had such a key could have used it.
- A host name in `trusted_clients` counts only when it resolves back to the address of the client.
- The file observer sets up its watches again without holding up other requests. It leaves out only
  the roots with too many directories, where it used to stop altogether.
- File listings no longer hold up later requests of the same connection. A change still waits for the
  reads requested before it.
- An older subscribe request does not release the status updates held for a newer one. An agent whose
  registration failed may identify again.
- A client may have 512 KiB of unread messages, all clients together 2 MiB. Before, a long file list on
  slow Wi-Fi could end the connection at 256 KiB. The metadata cache holds 1,024 files or 1 MiB, before
  256 files or 512 KiB. Memory use after these two changes was not measured.
- An `Origin` with the default port, or with the IPv6 address of a trusted client, is accepted. Refused
  requests of other websites are logged.
- Forge-X prints start when `printer.cfg` or `variables.cfg` is missing. PanelDue and the OctoPrint
  interface no longer take `extruder_stepper` for an extruder.
- The same update cannot be queued twice. Redirects of redirects keep their host. The Spoolman proxy
  refuses `%2f` in paths. `login_timeout`, `refresh_interval` and `targetlength` have upper limits.

The condensed documents and the first drafts of the website from the same checkout are in the history,
but the versions on `main` replace them. Not checked: the printer.

## 2026-12-25: release 0.14.0

The owner asked for a minor release after the merge. On a virtual machine the Debug tests of the merged
code had 2,681 passed and 1 skipped, the test against a real Klipper. CI run 51753792485 covers the same
commit in all modes. The README, the guides and the website name the new version, and no longer say
that accounts have to be created again. No build of the merged code has run on a printer.

## 2026-12-25: release 0.14.1

Two commits (`9d0b5e4` and `9a6e553`) reduced idle syscalls over 10 s from 73 to 13 (-82.2%),
idle futex wakeups from 10 to 2 (-80.0%), binary size from 6,844,712 to 6,809,640 bytes, and
cold startup from 66.6 to 45.3 ms on the x86_64 KVM test VM (RAPL/cpuidle/battery unavailable).
ReleaseSafe tests: 2,683 passed, 2 skipped (real Klippy, ffmpeg), 0 failed; 514 fuzz tests.
Both API coverage gates passed at 100% (123/123 upstream, 121/121 Forge-X). Not run on a printer.

## 2026-12-25: release 0.14.2

Commit `0761fe1` added a short-string ASCII fast path in `json/value.zig`, activity-based
WebSocket keepalive reset in `ws_client.zig`, zero-alloc query token scanning in `http.zig`,
`pollInfo` backoff in `klippy_connection.zig`, single-lock `proc_stat` and metadata cache
improvements, and shared helpers (-5 net prod LoC overall, -71 in `src/components/`).
Binary size: 6,808,232 bytes (-36,480 B vs v0.14.0). ReleaseSafe tests: 2,687 passed,
2 skipped (real Klippy, ffmpeg), 0 failed; 516 fuzz tests. API coverage: 100% on both
profiles. Not run on a printer.

## 2026-12-25: release 0.14.3

Commit `ec52f88` replaced per-request config default JSON parsing with comptime tables in
`server/methods.zig`, eliminated N+1 queries in `SqliteStore.getHistoryPage` (51 → 1), kept
one `O_CLOEXEC` `/proc/self/statm` handle in `machine.zig` (10 s idle syscalls: 73 → 13 → 7,
-90.4%; kernel time: 2.064 → 0.322 ms, -84.4%), stack-formatted Klippy RPC frames, and added
raw ASCII JSON encoding and zero-alloc `printer.zig` fast scans. ReleaseSafe tests: 2,687
passed, 2 skipped (real Klippy, ffmpeg), 0 failed; 516 fuzz tests. API coverage: 100% on
both profiles. Not run on a printer.

## 2026-12-25: release 0.14.4

Commit `6327b59` added raw-JSON passthrough for startup-cached `server.config`
(`0.165 → 0.040 ms/req`, 4.1× faster) and unfiltered Klippy RPC replies, compressed
`unicode_case.zig` tables (`.rodata` -24,240 B, `.data.rel.ro` -3,552 B, `.rela.dyn`
-3,528 B; binary 6,803,368 B, -41,344 B vs v0.14.0), and trimmed store/HTTP/WS allocations.
ReleaseSafe tests: 2,691 passed, 2 skipped (real Klippy, ffmpeg), 0 failed; 518 fuzz tests.
API coverage: 100% on both profiles. Not run on a printer.

## 2026-12-25: release 0.14.5

Commit `ad7ad60` added single-pass zero-alloc `scanRawReply` in `klippy_connection.zig`,
cached `system_info_json` (`0.0645 → 0.0325 ms/req`, 31,161 rps), direct-JSON `server.info`
(`0.0295 ms/req`, 30,898 rps), zero-copy `raw_cached` HTTP `server.config`, 11 unused
SQLite `OMIT` flags (stripped binary 6,742,696 B, -102,016 B vs v0.14.0), `swapRemove` in
`history.zig`, and monotonic `+0%..+20%` jitter in `sleep.zig`. ReleaseSafe tests (before
the 1-line `sleep.zig` fix, verified separately with `zig test src/util/sleep.zig`): 2,694
passed, 2 skipped, 1 jitter flake; 520 fuzz tests. API coverage: 100% on both profiles.
Not run on a printer.

## 2026-12-25: release 0.14.6

Commit `2927ead` fixed 32-bit ARM Cortex-A7 compilation by changing `policy_gen` atomics
from `u64` to `u32`, added `RawReply.raw_wrapped` (zero extra alloc/copy on HTTP
`/server/info`, `/printer/info`, `/printer/objects/query`), moved `/server/history/list`
off `Core` (`.off_core = true, .brief = true`) with `.raw_cached` empty fast path and
`PRAGMA schema_version`-gated `has_job_history` cache, and trimmed HTTP/Klippy framing
overhead. Back-to-back Go saturation benchmark improved all 6 endpoints vs both v0.14.0
and v0.14.5. ARM Cortex-A7 ReleaseFast cross-compile succeeded (`7.1M` static-pie).
ReleaseSafe tests: 2,694 passed, 2 skipped, 1 `.brief` WS test (fixed in `2927ead` and
re-verified). API coverage: 100% on both profiles. Not run on a printer.

## 2026-12-26: release 0.14.7

Decision: maintainer, who asked for binaries on the latest release. The tags v0.14.1 to v0.14.6
have no GitHub release: their CI failed, and the publish job runs only when every check passes. In
v0.14.6 two release text checks failed: the README named v0.14.0 as the latest release, and the
notes did not state the number of commits. Published tags stay where they are, so v0.14.7 is a new
version with the same program. The README, TODO.md and the notes now name it, and TODO.md marks the
six versions as unpublished. Not run on a printer.

## 2026-12-26: a page on the printer's host name can save

Decision: maintainer. Fluidd answered "Unable to upload mod_data/user.cfg" on an AD5M with Forge-X.
Forge-X serves the web interfaces on port 80 and sets `cors_domains: *`, and the check for changes
from other websites skipped every pattern that names no host. A page opened by IP address passed
because Forge-X trusts all addresses, a page opened by host name got 403. The released v0.13.2 did
so on the printer (`Origin: http://kunos.local`: 403, `http://192.168.0.150`: 200), and v0.14.7 on
x86_64.

Such a pattern now also admits POST, PUT, DELETE and PATCH from a page on the host name of the
request, whatever the ports. Without `cors_domains`, and for websites on other hosts, nothing
changed. A website that points its own host name at the printer passes the check, as it did before
from the port of phobos. [THREAT_MODEL.md](THREAT_MODEL.md#t7-requests-from-other-websites) says so.

## 2026-12-26: release 0.14.8

Decision: maintainer. The ARM build of the release branch ran on the AD5M on loopback port 7126 with
folders of its own, `trusted_clients: 0.0.0.0/0`, `cors_domains: *` and no Klipper. Uploads to
`mod_data` from `http://kunos.local`, `http://kunos` and `http://192.168.0.150` answered 201, a
deletion from `http://kunos.local` 200, and an upload from `http://evil.example` 403. The trial was
removed afterwards, and the installed v0.13.2 kept running. Printing was not tested.

## 2026-12-26: v0.14.8 installed on the printer

Decision: maintainer, who asked for a test. The published package replaced v0.13.2 on the AD5M, after
its checksum and attestation were verified. The SHA-256 of the installed program (`1ea61e16…4b14`)
equals that of the package. Klipper was ready, no component failed, and history, totals, webcams, UI
settings and the file list were unchanged. `/server/config` has more default values than before. The
previous program and database are in `/data/phobos/.backup-before-v0.14.8`.

A Chromium browser opened the web interfaces as `http://kunos.local` and saved
`mod_data/user.cfg` in the editor:

- With v0.13.2, Fluidd v1.39.0 said "Unable to upload mod_data/user.cfg" and the upload answered 403.
  Fluidd v1.38.2, the copy on the printer, got the same 403 and showed no message.
- With v0.14.8, both Fluidd versions and Mainsail v2.19.0 saved, and the file had the new text. By IP
  address Fluidd v1.38.2 saved too.
- A 3 MB G-code file could be uploaded, read back and deleted by host name. Requests to upload, scan
  and delete with `Origin: http://evil.example` answered 403.

`user.cfg` was restored afterwards. Resident memory was 9,476 kB, at most 10,496 kB. Heating, motion
and printing were not tested.

## 2026-12-26: release 0.15.0

Decision: maintainer, who asked for a cleanup and a minor release. There was no branch or worktree
left to merge. The program is the one of v0.14.8 with a new version number. The whole CI had passed on
the commit before (`950eae8`). Caches and two leftover journal files of a test database were removed
from the checkout. The printer keeps v0.14.8.

## 2026-12-26: a benchmark that runs on a printer

Decision: maintainer, who asked for current figures in the README and on the website. The program that
drove the printer in the measurements of 2026-10-23 was never added to the repository.
`tools/perf_harness/printer_bench.py` replaces it, with the same method and only the Python standard
library. `klippy_stub.py` can now have a configuration with many macros. The tests of both pass.

## 2026-12-26: v0.15.0 measured against Moonraker

Decision: maintainer, who asked for current benchmarks and numbers in the README and on the website. The
Cortex-A7 file that CI built for v0.15.0 (SHA-256 `640f88cf…1958`) and the Moonraker of Forge-X ran in turn on
the AD5M, and the x86-64 file and Moonraker `73e8d797660c` in a cloud VM. The
[method and all trials](perf/20261226-v0.15.0/METHOD.md) are recorded.

- Idle on the printer phobos used 6,096 KiB and Moonraker 36,608, a sixth. v0.2.3 used 4,512 KiB in October, an
  eighth of Moonraker's 37,536.
- phobos needed less CPU time in every HTTP workload. After Klipper's snapshot of all objects, Moonraker answered a
  subscription sooner, in 123 ms against 131.
- All 100,800 requests succeeded, and the 72 comparisons of the history matched.

README, website, brand pictures, [MEMORY.md](MEMORY.md), [PERFORMANCE.md](PERFORMANCE.md) and the page that phobos
shows at `/` have the new numbers. The moon in the logo is to scale, so it grew from 12.02% to 16.65% of its disc.
The page at `/` changes with the next release. The normal server of the printer was stopped during the run and
answered afterwards: Klipper ready, no failed component, standby, targets zero. The test files were removed.

The tag run of v0.15.0 had stopped at `apt-get` in one test job until it was cancelled and run again.
`scripts/ci-apt.sh` now limits the download and tries it three times.

## 2026-12-26: installation with one command

Decision: maintainer, who asked for it. `site/install.sh` installs or updates phobos on Forge-X through SSH, and
goes back to Moonraker with `--remove`. Its tests run it against a printer made of files. On the AD5M it updated
v0.14.8 in 4 seconds, went back to Moonraker, and installed v0.14.8 over it: Klipper ready, no failed component,
no warning. The boot script of the owner was kept in the update. The Forge-X setting `moonraker_api` was put back to
`DISABLED` afterwards. The printer was not restarted.

## 2026-12-26: v0.15.0 published and installed on the printer

Decision: maintainer. The release has 21 files, their checksums match and all eight programs have an attestation. The
Cortex-A7 and x86-64 files are the ones that were measured. The command from the website, run against its public
address, updated the AD5M from v0.14.8 to v0.15.0: Klipper ready, no failed component, no warning, standby, targets
zero. The previous program and the database are in `/data/phobos-backup-20261226-125828`.

## 2026-12-26: saving behind an HTTPS reverse proxy

Decision: maintainer, who asked for the proxy case to work and to be tested. A user of v0.14.8 and v0.15.0 could not
save from Fluidd behind Caddy, where Fluidd and Moonraker have a name each. With Caddy 2.11.9, Chromium and the
released v0.15.0, reads and the WebSocket worked and an upload got 403 in two cases: Caddy replaced `Host` with the
address of the printer, or the page and the API had different names. Moonraker does not check the origin of HTTP
requests.

phobos now also reads `Sec-Fetch-Site`, which browsers send over HTTPS and pages cannot forge. `same-origin` may
always change things, `same-site` only with a wildcard in `cors_domains`. Other websites still get 403, because a
simple POST can start G-code on a printer that trusts every address. For unrelated names the README gives a Caddy
setting and a phobos setting. Both let an upload and a deletion through on v0.15.0.

The test sends the headers that Caddy passed on, with and without `cors_domains: *`. The page at `/` no longer names a
version to visitors without access. A test had failed because of it.

## 2026-12-26: two home network names behind a proxy

Decision: maintainer, who wants the check kept and this user's setup to work without a setting. Browsers call
`fluidd.lan` and `moonraker.lan` unrelated websites, so `Sec-Fetch-Site` does not help there. With a wildcard in
`cors_domains`, phobos now lets pages change things whose name ends in `.lan`, `.local`, `.home`, `.home.arpa`,
`.internal` or `.localdomain`. No public website can have such a name. Without the wildcard nothing changes.

## 2026-12-26: release 0.15.1

Decision: maintainer, so that users behind a reverse proxy get the fix. The tag follows once the whole CI has passed
on this commit and its x86-64 file has been tried behind Caddy with a browser.

## 2026-12-26: v0.15.1 behind Caddy, and what the check does not stop

The x86-64 file of the CI run for `e6ebfc3` was tried behind Caddy 2.11.9 with Chromium. Upload, reading back and
deletion worked from `fluidd.example.com` to `moonraker.example.com`, from `fluidd.lan` to `moonraker.lan`, under one
name, and with a replaced `Host`. A foreign website got 403 for upload and deletion.

With `cors_domains: *` and every address trusted, the same website could open the WebSocket, write to the database and
send G-code (which failed only because no Klipper was connected). Moonraker allows this too. The entry above and the
notes of v0.14.8, "Websites on other hosts still cannot change anything", hold only for HTTP requests. README and the
notes of v0.15.1 now say so.

## 2026-12-26: v0.15.1 published and installed on the printer

Decision: maintainer. The release has 21 files, their checksums match and all eight programs have an attestation. The
command from the website updated the AD5M from v0.15.0: Klipper ready, no failed component, no warning, standby,
targets zero. With the headers that Caddy passes on, an upload from `fluidd.example.com` to `moonraker.example.com` and
its deletion worked there, and an upload from a foreign website got 403. The test file was removed. The previous
program and the database are in `/data/phobos-backup-20261226-135108`.

The WebSocket was to follow the same rule in a later version. The maintainer dropped that: Chromium 159 sends no
`Sec-Fetch-Site` for a WebSocket, so proxies that work today could have lost their connection.

## 2026-12-26: a user printed with v0.14.7

Source: the maintainer passed on the report of a user. The printer model, the file and the length of the print are not
known, and there is no log. The notes of v0.14.8, v0.15.0 and v0.15.1 say that no version after v0.13.2 has printed.
That holds only for our own AD5M. The published notes were not changed.

## 2026-12-26: release notes corrected about printing

Decision: maintainer. The notes of v0.14.7, v0.14.8, v0.15.0 and v0.15.1 now say that a user reported a print with
v0.14.7, and that our own printer has not printed with a version after v0.13.2. Only this sentence changed, here and in
the published releases. Tags and files are the same. This replaces "The published notes were not changed" above.

## 2026-12-26: CPU optimization (`db176e8`) and matched printer/PC benchmarks

Requested by the user: reduce CPU cycles up to ~90%, verify on `sortie` VMs and real AD5M (`192.168.0.150`), and refresh all benchmarks, figures, docs, brand marks, and website.

Changes (`db176e8`): 16-byte SIMD zero-alloc JSON scanner (`src/json/raw_scan.zig`); zero-DOM raw JSON paths for database get/list, history list (with SQLite `since`/`before` `WHERE` pushdown), gcode directory metadata splicing, gcode/temperature stores, access info, and Klippy query/subscribe filtering; fast boot SQL probe `hasInProgressHistoryJobs` and `getFileMetadataJobs` projection; bounded 16-slot SHA-256 verified JWT cache on `AuthCtx`; bounded 16-slot 64 KiB-step large-block reuse cache in `CompactAllocator` (purged post-startup and post-handshake) + 512 KiB HTTP keep-alive arena retention + 16 KiB Klippy reader buffer; regenerated hot/cold linker scripts (`src/linux-x86_64.ld`, `src/linux-arm.ld`).

Verification:
- `scripts/test.sh Debug`, `ReleaseSafe`, `ReleaseFast`: 2,724 passed, 1 skipped (real Klippy absent), 0 failed (531 fuzz tests) across all three modes.
- `scripts/check.sh` on 4-CPU Linux VM: all CI checks passed (123/123 upstream + 121/121 Forge-X endpoints = 100%, 266/266 Python tests, 115/115 Zig test files reachable, cross-target JSON SIMD/scalar lanes, ShellCheck, Ruff/Black/ty, backup-restore, SBOM, hardening).
- `scripts/build-release.sh`: all 8 static musl profiles built and ELF/ABI/hardening/checksum verified (`phobos-v0.15.1-arm-linux-musleabihf` `0dfd1150...`, `phobos-v0.15.1-x86_64-linux-musl` `2212a2e0...`).
- Matched 3-repetition `printer_bench.py` studies (`docs/perf/20261226-db176e8/`):
  - Real AD5M (`192.168.0.150`, Forge-X 1.4.2, live Klipper 280 objects, 10,800 HTTP reqs + 126 WS subscriptions, 0 errors, 36/36 parity): idle RSS 4,088 vs 28,064 KiB (+3,928 KiB Moonraker swap; phobos 0 swap); peak load 8,868 vs 32,828 KiB (+5,408 KiB swap); HTTP CPU `info-50` 0.37 vs 6.22 ms (17.0×), `independent-75` 0.98 vs 8.99 ms (9.2×), `database64k-10` 2.00 vs 11.3 ms (5.6×), `history-10` 3.92 vs 21.3 ms (5.4×), `klippy-config-2` 8.33 vs 43.2 ms (5.2×); 280-object WS subscribe CPU 35.2 vs 72.9 ms (2.1×), post-snapshot p50 111 vs 122 ms (p99 115 vs 418 ms). Production `S90phobos` restored and verified `klippy_state: "ready"`; scratch dir removed. No motion, heat, or print occurred.
  - 4-CPU PC VM (`73e8d797660c` Moonraker on Python 3.12.11 + `msgspec` + `uvloop`, 90,000 reqs, 0 errors, 36/36 parity): idle RSS 4,904 vs 55,592 KiB; peak load 9,316 vs 61,692 KiB; HTTP CPU `info-1000` 0.022 vs 0.284 ms (12.9×), `independent-300` 0.033 vs 0.443 ms (13.3×), `database64k-100` 0.130 vs 0.660 ms (5.1×), `klippy-config-50` 0.440 vs 1.92 ms (4.4×). Temporary VM destroyed.
- Regenerated all 8 perf charts, all brand SVGs/PNGs (`mark.py --pictures`), website, welcome page, and docs; verified `mark.py --check`, `biome lint --error-on-warnings site`, `site/build.py`, `pytest`, `welcome` Zig tests, `zig fmt --check`, and `ruff`/`black`.

## 2026-12-26: release 0.16.0

Decision: maintainer requested a minor release (`0.16.0`) after the memory/CPU optimization series and benchmark refresh. Fixed an asymmetric (`mid > right_count`) in-place rotation merge bug in `src/util/sort.zig` caught by CI `ReleaseFast` (`f35b552`). Bumped `build.zig.zon`, added `docs/releases/v0.16.0.md`, and updated `README.md` and `TODO.md`. Verified `scripts/test.sh Debug`, `util/sort.zig` Debug and ReleaseFast tests, `pytest` (`tools/site/tests`, `tools/perf_harness/tests`, `tools/release/tests`), `mark.py --check`, and `biome lint`.

## 2026-12-26: condensed documentation checked against the originals

Decision: maintainer asked for a condensing pass over all Markdown files and code comments. `0f1956d` had done it, so its result was compared with the text before it, and only errors were changed.

- `docs/THREAT_MODEL.md`: `Sec-Fetch-Site: same-origin` passes without the `cors_domains` wildcard (T7). Deleting a backup is not refused during a print (T13; `handleDeleteBackup` has no `printingRefusal`). Restored: limits of URL password redaction (T10), refusal of a second `identify` before its credentials are read, and relay clients stalled by a hung Klippy socket (T8).
- Restored the rule for taking over Forge-X changes (`docs/api/FORGE_X.md`), the limits of the isolation controls (`tools/perf_harness/README.md`), and the `--config` exception in a comment of `examples/backup-offdevice.sh`.
- `AGENTS.md`, `DEVELOPMENT.md`, `docs/STDLIB.md`: allocator, reader buffer, thread stacks, and single-file test list match v0.16.0.
- Em dashes that the condensing added to docs and comments were replaced.

Verification: with comments removed, code is identical before and after. No behavior changed. The Zig tests were not run again.

## 2026-12-26: old documents removed

Decision: maintainer asked to drop old, useless documents. Removed `docs/TEST_COVERAGE.md` and `docs/TEST_RUN_FINDINGS.md` (one run of Moonraker's own test suite; its result is now in `docs/api/API_SURFACE.md`) and the raw benchmark data from before v0.2.3 in `docs/perf/`: `history-memory-20261021/`, `history-tuning-20261021/`, `host-v0.2.1/`, `optimization-20261022/`, `optimization-20261022-2/`, `v0.2.2/`, `printer-v0.2.1*`, and `temperature-memory-20261021.json`. Also removed the retired `tools/coverage_heatmap.py`; `tools/heatmap_png.py` replaced it.

Every removed file is in tag `v0.16.0`; paths and links to them in older entries refer to that tag. Links in current documents were changed to it. Release notes and the captures of 2026-10-23 and later stay.

## 2026-12-26: Forge-X init hardening and ZIP self-restart

Requested by the user after checking Forge-X (`DrA1ex/ff5m` `main` `ef6988b861` / `63e9dee312` `moonraker_api=USER_DEFINED`): implement all four Forge-X integration improvements.

Changes:
- `site/install.sh`, `README.md`, `site/install.html`: upgraded `S90phobos` to gate `start` on Forge-X `moonraker_api` (`USER_DEFINED`/`DISABLED`, falling back to legacy `disable_moonraker=1`), add `force-start`/`restart`/`try-restart`, wait up to 30 s via `start-stop-daemon -K -t -q` before removing `/run/phobos.pid`, and rotate `/data/logFiles/phobos.log` -> `phobos.log.1` at 2 MiB. `install.sh` uses `force-start` during first install before `choose_at_boot phobos` updates `variables.cfg`.
- `src/components/update_source.zig`, `src/components/update_manager.zig`, `src/components/server_misc.zig`, `src/app.zig`: `[update_manager phobos]` (`type: zip`) defaults `managed_services` to `phobos` unless `is_system_service: false` and routes `"phobos"` restarts through `ServerMiscCtx.scheduleRestartForUpdate` (delayed `std.process.replace` bypassing `update_busy`, respecting active prints, deferred until all sources finish in full updates).
- `docs/UPDATES.md`, `docs/api/FORGE_X.md`: documented the 2026-12-26 Forge-X check, `S90phobos` contract, and `[update_manager phobos]` self-restart.

Verification:
- Live read-only AD5M (`192.168.0.150`, Forge-X `1.4.2-16-gef6988b8`, `moonraker_api = 'DISABLED'`, BusyBox v1.37.0 chroot): verified `/server/info` (`klippy_state: "ready"`, no failed components/warnings), `/server/webcams/list` (`4gx_camera`), `/machine/timelapse/lastframeinfo`, `/machine/update/status`, `/opt/config/mod/mod_params.json`, `zconf.sh` output, `wc -c`, and `start-stop-daemon -K -t -q` flags. No production files were modified; no motion, heat, restart, or print occurred.
- Automated suites: full Debug Zig tests (`scripts/test.sh Debug`), `tools/coverage.sh` (upstream + Forge-X 100%), `shellcheck site/install.sh`, `biome lint --error-on-warnings site`, `mark.py --check`, `ruff`/`black`, and `pytest` (`tools/site/tests`, `tools/release/tests`, including mock-root `S90phobos` mode-gate/rotation/exit-wait test). Live ZIP self-update and reboot-mode switching on hardware were not executed.

## 2026-12-27: installer replaces the old Forge-X boot script; printer test

The maintainer left the open printer test to the implementer. It showed that `site/install.sh` never updated an existing `S90phobos`, so an updated printer kept the boot script without the `moonraker_api` check.

Change: `write_service` in `site/install.sh` replaces a script that is byte-identical to the one it wrote until v0.16.0 (compared by SHA-256, with the `DAEMON` path normalized) and keeps one that the owner changed. `test_updates_only_an_unchanged_service_script` covers both cases.

Verification on the AD5M (`192.168.0.150`, Forge-X, idle, heaters off, `moonraker_api = 'DISABLED'`):

- The changed installer updated v0.15.1 to v0.16.0 and replaced the boot script.
- `start` while running keeps the process. `restart` and `try-restart` replace it, and the API reports Klipper `ready` afterwards. `stop` ends it, closes port 7125, and removes the PID file. `try-restart` and `stop` while stopped do nothing and return 0.
- A temporary copy of the script with its own settings file does not start phobos for `MOONRAKER` or with no setting, and does for `USER_DEFINED`, `DISABLED`, and `disable_moonraker = 1` alone.
- After one reboot phobos started by itself and Klipper was `ready` after 48 s, with no failed components. `moonraker_api` was unchanged.

Not tested: the self-restart after a ZIP update of phobos, which v0.16.0 does not contain, and log rotation on the printer.

## 2026-12-27: release 0.17.0

Decision: maintainer requested a minor release (`0.17.0`) after the Forge-X boot-script hardening, ZIP self-update self-restart, and documentation cleanup commits. Bumped `build.zig.zon`, added `docs/releases/v0.17.0.md`, and updated `README.md` and `TODO.md`. Verified `scripts/test.sh Debug` (2,728 passed, 1 skipped, 0 failed, 533 fuzz tests), `pytest` (`tools/site/tests`, `tools/release/tests`, `tools/perf_harness/tests`: 168 passed), `tools/release/prepare.py` release notes validation, `shellcheck`, `biome lint`, `mark.py --check`, and `zig fmt --check`.

## 2026-12-27: release 0.18.0

Decision: cut minor release `0.18.0` after implementing provider-backed `machine.reboot` / `machine.shutdown` (with `[machine] shutdown_action`, container refusal, Forge-X `sudo-shim` compatibility, and compile-time `builtin.is_test` host-reboot guards), fixing `ws.zig` `isImmediate` fallback scheduling, and emitting `notify_klippy_shutdown` on mid-handshake shutdown transitions. Bumped `build.zig.zon`, added `docs/releases/v0.18.0.md`, and updated `README.md` and `TODO.md`. Verified locally (`scripts/test.sh Debug` 2,731 passed / 0 failed / 534 fuzz tests, `tools/coverage.sh` 100%, `pytest` 261 passed, `zig fmt --check`, `tools/release/prepare.py` release notes validation) and live on AD5M Forge-X (`192.168.0.150`) through Fluidd WebUI including Emergency Stop -> Firmware Restart recovery, Restart Klipper, and Host Reboot with `S90phobos` boot-to-ready in 33.7 s.
