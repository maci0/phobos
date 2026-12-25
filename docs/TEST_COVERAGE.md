# Moonraker test coverage map

This page maps the tests of Moonraker itself, not those of phobos. The
[API name gate](api/COVERAGE_HEATMAP.md) and the [build matrix](BUILDS.md) describe separate
checks of registration and targets. They do not assign a percentage to behavioral parity.

The sources are in `vendor/moonraker/moonraker/` and the tests in `vendor/moonraker/tests/`.
Both belong to the Moonraker checkout: `vendor/moonraker/` is gitignored and absent from a
fresh phobos checkout. Line counts (LOC) are `wc -l` at the vendored commit `900848584374`.

## Status

- The recorded run of 2026-06-01 collected 473 tests in 4 files (`test_config.py`,
  `test_database.py`, `test_klippy_connection.py` and `test_server.py`).
- Moonraker's CI does not run them. `.github/workflows/test_code.yaml` runs only flake8 and
  mypy.
- That run had 1 pass, 6 failures and 466 fixture setup errors. The `event_loop` fixture in
  `conftest.py` and the use of `EventLoop` no longer match the asyncio API that the source
  calls. See [`TEST_RUN_FINDINGS.md`](TEST_RUN_FINDINGS.md).
- The failed run does not measure behavioral coverage. The tables record what the suite is
  meant to test, not what passes.

## Classification

- Direct: a test file imports the module and references its symbols.
- Indirect: no test imports the module, but a test server instantiates it, either because it
  is in `CORE_COMPONENTS` (`moonraker/server.py:61`) or because
  `assets/moonraker/base_server.conf` declares its section
  (`[database] [machine] [file_manager] [secrets]`). It runs only through construction,
  `component_init` and `close`, with no behavioral assertions.
- Untested: no test loads or references it.

`CORE_COMPONENTS` (always loaded by `load_components()`):
`dbus_manager, database, file_manager, authorization, klippy_apis, machine, data_store, shell_command, proc_stats, job_state, job_queue, history, http_client, announcements, webcam, extensions`.

## Top-level modules (`moonraker/`)

| Module | LOC | Tested? | By which test | Notes |
|---|---|---|---|---|
| `server.py` | 735 | Direct | test_server, test_config, test_database, test_klippy_connection | Core target of test_server: instantiation, `load_component`/`lookup_component`, `CORE_COMPONENTS`, `API_VERSION`, event registration/dispatch, remote methods, `main`, config backup/restore. Imported everywhere. |
| `confighelper.py` | 1126 | Direct | test_config, test_server | `ConfigError`, `ConfigHelper` getters (str/int/float/bool/list/dict/template/gpio), deprecation warnings, supplemental config, backup config. Heaviest unit coverage in the suite. |
| `common.py` | 1299 | Indirect | (via server) | Loaded transitively (RequestType, WebRequest, JsonRPC, BaseRemoteConnection, etc.). No direct assertions. |
| `eventloop.py` | 222 | Direct | test_server, conftest | Imported by conftest `event_loop` fixture and test_server; the API drift here is what breaks the suite. |
| `loghelper.py` | 214 | Indirect | (via server `main`/`LogManager`) | `LogManager` constructed in conftest server bootstrap; test_server `test_file_logger`. |
| `moonraker.py` | 17 | Untested |  | Thin entry shim. |
| `__main__.py` | 9 | Untested |  | Entry shim. |
| `__init__.py` | 5 | Untested |  |  |
| `__version__.py` | 1 | Untested |  |  |

### `moonraker/utils/` subpackage

| Module | LOC | Tested? | By which test | Notes |
|---|---|---|---|---|
| `utils/__init__.py` | 277 | Direct | all 4 tests import `ServerError` / `utils` | `ServerError` is referenced widely; broader util fns only indirectly. |
| `utils/exceptions.py` | 18 | Indirect | (via utils) | `ServerError` lives here / re-exported. |
| `utils/source_info.py` | 193 | Indirect | (via server init) |  |
| `utils/json_wrapper.py` | 33 | Indirect | (via server/db) |  |
| `utils/async_serial.py` | 157 | Untested |  | Serial transport (paneldue/td1). |
| `utils/cansocket.py` | 198 | Untested |  | CAN bus. |
| `utils/filelock.py` | 111 | Untested |  |  |
| `utils/ioctl_macros.py` | 77 | Untested |  |  |
| `utils/pip_utils.py` | 309 | Untested |  | Used by update_manager python_deploy. |
| `utils/sysdeps_parser.py` | 185 | Untested |  | Used by update_manager/machine. |
| `utils/sysfs_devs.py` | 467 | Untested |  |  |
| `utils/versions.py` | 420 | Untested |  | Git/version parsing for update_manager. |

## Components (`moonraker/components/`)

| Component | LOC | Tested? | By which test | Notes |
|---|---|---|---|---|
| `database.py` | 1743 | Direct | test_database | Most thorough behavioral suite: insert/get/update/delete/batch, nested keys, namespaces, threaded variants, encode/decode errors, drop. `MoonrakerDatabase` exercised heavily (also configured in base_server.conf). |
| `klippy_connection.py` | 852 | Direct | test_klippy_connection, test_server | `KlippyRequest`, connect/reconnect/shutdown, UDS access errors, read/write errors+cancel, process unknown/invalid request, remote method call, missing requirements. Strong nominal coverage. |
| `klippy_apis.py` | 302 | Direct | test_server, test_klippy_connection | `KlippyAPI` imported directly; used via `klippy_connection.klippy_apis` for status updates. |
| `gpio.py` | 275 | Direct | test_config | Imported directly; gpio-out config parsing tested against `MockGpiod`. |
| `websockets.py` | 498 | Direct | test_server | `lookup_component("websockets")`, endpoint registration check, websocket server.info/server.config requests via WebsocketClient fixture. |
| `application.py` | 1185 | Direct (lookup) | test_server | `lookup_component("application")`, http/ssl server presence, endpoint registration (`/server/info`, `/server/config`). Not in CORE list but loaded as the HTTP app. |
| `authorization.py` | 941 | Indirect | (CORE) | Loaded as core; no auth behavior asserted. |
| `machine.py` | 2172 | Indirect | (CORE + configured) | Loaded; no behavior asserted. |
| `file_manager/file_manager.py` | 2649 | Indirect | (CORE + configured) | Loaded; no file ops, upload, metadata, or roots tested. |
| `file_manager/metadata.py` | 1467 | Untested |  | Slicer metadata parser, never invoked by tests. |
| `secrets.py` | 90 | Indirect | (configured) | `[secrets]` in base_server.conf; assets `secrets.ini`/`secrets.json` present but no assertions. |
| `data_store.py` | 174 | Indirect | (CORE) |  |
| `shell_command.py` | 440 | Indirect | (CORE) |  |
| `proc_stats.py` | 418 | Indirect | (CORE) |  |
| `job_state.py` | 135 | Indirect | (CORE) |  |
| `job_queue.py` | 357 | Indirect | (CORE) | Loaded; queue behavior untested. |
| `history.py` | 654 | Indirect | (CORE) | Loaded; job history logic untested. |
| `http_client.py` | 531 | Indirect | (CORE) | Loaded; the test `HttpClient` fixture is a separate tornado client, not this component. |
| `announcements.py` | 556 | Indirect | (CORE) |  |
| `webcam.py` | 466 | Indirect | (CORE) |  |
| `extensions.py` | 257 | Indirect | (CORE) |  |
| `dbus_manager.py` | 150 | Indirect | (CORE) |  |
| `analysis.py` | 546 | Untested |  |  |
| `button.py` | 125 | Untested |  |  |
| `ldap.py` | 147 | Untested |  | Non-goal: phobos does not implement the LDAP auth source. |
| `mqtt.py` | 883 | Untested |  | Entire MQTT transport untested. |
| `notifier.py` | 217 | Untested |  |  |
| `octoprint_compat.py` | 413 | Untested |  | OctoPrint API shim. |
| `paneldue.py` | 742 | Untested |  |  |
| `power.py` | 1693 | Untested |  | Large device-control surface, untested. |
| `sensor.py` | 345 | Untested |  |  |
| `simplyprint.py` | 1671 | Untested |  |  |
| `spoolman.py` | 427 | Untested |  |  |
| `td1.py` | 309 | Untested |  |  |
| `template.py` | 113 | Untested |  | Jinja templates exercised indirectly through confighelper `get_template` tests, but the component file itself isn't loaded by tests. |
| `wled.py` | 635 | Untested |  |  |
| `zeroconf.py` | 420 | Untested |  |  |

### `update_manager/` subpackage (all untested)

| Module | LOC | Tested? | Notes |
|---|---|---|---|
| `update_manager/update_manager.py` | 756 | Untested |  |
| `update_manager/git_deploy.py` | 1307 | Untested |  |
| `update_manager/system_deploy.py` | 558 | Untested |  |
| `update_manager/net_deploy.py` | 502 | Untested |  |
| `update_manager/app_deploy.py` | 470 | Untested |  |
| `update_manager/python_deploy.py` | 437 | Untested |  |
| `update_manager/base_deploy.py` | 119 | Untested |  |
| `update_manager/common.py` | 113 | Untested |  |

## Summary per test file

### `test_config.py` (496 LOC, 79 tests)

It tests `confighelper.ConfigHelper` and `confighelper.ConfigError`, and imports
`moonraker.components.gpio` and `moonraker.server.Server` directly. It covers:

- general accessors: section lookup, `get_name`, `has_option`, `__contains__` and get_hash;
- typed getters for string, int, float, boolean, list, int-list, float-list, multi-list and
  dict, each with pass, fail, default, min/max and deprecation;
- template getters: `get_template`, async render, a failing render, `load_template` and
  deprecation;
- GPIO outputs (`TestGetGpioOut`) against the mock `MockGpiod`: chip, inversion, initial value
  and invalid values;
- supplemental configuration (`supplemental.conf`, sections with a prefix), and how missing
  files and errors are handled;
- `get_configuration` for a file that does not exist, cannot be read or has no server section;
- the backup of the configuration (`.moonraker.conf.bkp`): finding, creating and skipping it.

### `test_database.py` (1461 LOC, 310 tests)

It tests `MoonrakerDatabase`, the database component, in classes with and without threads
(`ThreadedTest`, `BaseTest`), from inserting to deleting:

- the first state after creation, invalid namespace wrappers, encoding and decoding errors,
  and inserting None;
- insert: a record, a nested record, an invalid nested assignment, a failing reduce,
  overwriting, a batch, and a batch that overwrites;
- get: a record, a namespace (also failing and with a default), a nested record (also without
  the key and with a default), a list of keys, and an invalid key or type;
- update: a record, a nested record, replacing a nested value or dict, and failures of
  namespace, record and key;
- delete: a nested item, a nested dict, a record, the last nested item, the whole database,
  and failures;
- the state with loaded core components and with preloaded data, the guard against registering
  methods that are not allowed, and namespace wrappers.

The fixtures include old lmdb assets. The pinned Moonraker source uses SQLite and can migrate
from lmdb. phobos supports SQLite and its file backend.

### `test_klippy_connection.py` (260 LOC, 24 tests)

It tests `klippy_connection.KlippyConnection` and `KlippyRequest` against a real Klipper
process (the fixture `KlippyProcess`). It covers:

- startup, G-code responses, shutdown, reconnect, and status updates (via `klippy_apis`);
- the error state of Klippy, and missing requirements;
- closing a connection twice, an error at the start, and failures to connect or to wait for
  the connection;
- a Unix socket that is missing or not accessible (`_do_connect`);
- writing without a connection, a write error and a cancellation;
- a read error, a cancellation and a decoding error;
- an unknown method, an unknown request, an invalid request, and a call to a remote method.

### `test_server.py` (518 LOC, 60 tests)

It tests the life of `server.Server`, `application` (HTTP) and `websockets`. It covers:

- a bad configuration, warnings about configuration and log, and items of the configuration
  that nothing parsed;
- the file logger and the signal handler;
- `TestInstantiation`: app arguments, API version, pending tasks, the information, state and
  host information of Klippy, the presence of klippy_connection, the list of loaded
  components, the check for registered endpoints, and the dispatch of notifications;
- `TestLoadComponent`: load and lookup with success and failure, defaults, the set of failed
  components, and component_attr;
- `TestCoreServer` and `TestServerInit`: running HTTP servers, warnings, failed components,
  lookups of all core and loaded components, and the registration of remote methods;
- `TestServerStart` and `TestSecureServerStart`: the start of a plain and of an SSL server
  (with the generated `ssl_certs` fixture and `base_server_ssl.conf`);
- `TestEndpoints`: `/server/info` and `/server/config` over HTTP (`HttpClient`) and over
  WebSocket (`WebsocketClient`), and server.info and server.config over JSON-RPC;
- `main`: a normal start, a configuration error, and restoring the configuration
  (`.moonraker.conf.bkp`);
- events: registering and sending synchronous and asynchronous events, and running a remote
  method;
- restarts of the server and of the WebSocket.

## Important components without behavioral coverage

The list is ordered by importance for a faithful reimplementation, that is by the size of the
API, by how much clients rely on it, and by the complexity of the logic. "Loaded only" means
that a test server constructs the module and no test checks its behavior, so this is a gap in
conformance. The numbers in parentheses are lines.

1. `file_manager/file_manager.py` (2649) creates, reads, changes and deletes files and
   directories, and handles uploads, the G-code roots, inotify, moves and copies. Every client
   with a user interface depends on it. Loaded only, no behavior tested.
2. `file_manager/metadata.py` (1467) extracts slicer metadata: thumbnails, print time and
   filament. Clients use its output unchanged. Untested.
3. `update_manager/*` (4277 in total) deploys from git, apps, Python, the system and the
   network, and coordinates that. It is large, keeps state and matters for security. Untested.
4. `power.py` (1693) controls power devices with many backends, among them gpio, tasmota,
   shelly, http and mqtt. It has a large API that clients use a lot. Untested.
5. `machine.py` (2172) controls the system and its services: shutdown, reboot, sudo, and the
   detection of the provider. Loaded only.
6. `authorization.py` (941) handles API keys, JWTs and trusted networks, and guards every
   endpoint. Loaded only, no login is tested.
7. `mqtt.py` (883) is the MQTT transport and bridge, a complete second way to use the API.
   Untested.
8. `history.py` (654) stores the job history and its totals. Loaded only.
9. `job_queue.py` (357) orders the print queue and moves between jobs. Loaded only.
10. `http_client.py` (531) sends the HTTP requests of many components. The test fixture
    `HttpClient` has nothing to do with it, it is a tornado test client. Loaded only.
11. `websockets.py` (498) is covered only for requests to `server.info` and `server.config`.
    Subscriptions, notifications and the management of connections are untested.
12. `announcements.py` (556), `webcam.py` (466) and `extensions.py` (257) are loaded as core
    components, and their behavior is untested.
13. `spoolman.py` (427), `sensor.py` (345), `notifier.py` (217), `octoprint_compat.py` (413),
    `simplyprint.py` (1671), `wled.py` (635), `zeroconf.py` (420), `ldap.py` (147),
    `paneldue.py` (742), `td1.py` (309), `analysis.py` (546) and `button.py` (125) are
    optional and completely untested.

Behavioral tests exist on paper only for `database`, `klippy_connection` and `klippy_apis`,
`confighelper`, the life of `server`, `application` and `websockets` (server.info and
server.config only), and the parsing of `gpio`. Everything else is only loaded, or untested.

## Test fixtures and mocks (`tests/`)

### `tests/conftest.py` (244 lines)

- `ssl_certs` (session, autouse) generates a self-signed certificate and key for the SSL
  tests.
- `event_loop` (class) provides the asyncio loop. It causes the 466 setup errors.
- `session_args` (session) copies configuration assets into a temporary tree and returns a map
  of paths (`moonraker.conf`, `moonraker.log`, the path of the database and others).
- `klippy_session` (session) and `klippy` (class) start a real `KlippyProcess`.
- `path_args` (class) is a map of paths per class and respects `@pytest.mark.run_paths(...)`.
- `base_server` (class) constructs a `Server` without loading components.
- `full_server` (class) is `base_server` with `load_components()`.
- `ready_server` (class) is `full_server` with a connected `klippy`.
- `http_client` and `websocket_client` (async) provide the client fixtures below.
- `core_server`, which is in test_server, loads only CORE_COMPONENTS.

### `tests/fixtures/`

- `klippy_process.py` has `KlippyProcess`, which starts a real Klipper with
  `assets/klipper/*.cfg` and `klipper.dict` and offers
  `start/stop/restart/send_gcode/get_paths`. It needs a Klipper checkout with its virtual
  environment.
- `http_client.py` has `HttpClient`, a wrapper around tornado's `AsyncHTTPClient` with
  `get/post/delete/_do_request`, which keeps the response headers. It is a test client and not
  the `http_client` component.
- `websocket_client.py` has `WebsocketClient`, a client for JSON-RPC over WebSocket with
  `connect(token)`, `request(method, params)`, callbacks for notifications, and decoding of
  `WebsocketError`. The WebSocket tests of `server.info` and `server.config` use it.

### `tests/mocks/`

- `mock_gpio.py` has `MockGpiod` with `MockChip`, `MockLine`, `MockLineEvent` and
  `MockChipWrapper`. It replaces libgpiod in memory: request, release, set and read values,
  and simulate line events. With it the tests of `gpio` and of GPIO outputs in the
  configuration need no hardware.

### `tests/assets/`

- `klipper/`: `base_printer.cfg`, `error_printer.cfg`, `missing_reqs.cfg` and `klipper.dict`.
- `moonraker/`: `base_server.conf`, `base_server_ssl.conf`, `invalid_config.conf`,
  `unparsed_server.conf`, `supplemental.conf`, `secrets.ini`, `secrets.json`, and the lmdb
  assets `data.mdb`, `lock.mdb` and `bare_db.cdb`.

## Totals

These are the counts of the module rows in the tables above. The tables omit the package
`__init__.py` files of `components/`, `file_manager/` and `update_manager/`, so the vendored
tree has 69 `.py` files and the tables list 66.

| Classification | Modules |
|---|---|
| Direct | 10: `server`, `confighelper`, `eventloop`, `utils/__init__`, `database`, `klippy_connection`, `klippy_apis`, `gpio`, `websockets`, `application` |
| Indirect | 20: the `CORE_COMPONENTS` set not directly tested, configured `secrets`, `common`, `loghelper`, and three `utils/` modules |
| Untested | 36: the whole `update_manager/` subpackage, `file_manager/metadata`, `power`, `mqtt`, and most optional integrations |
