# Moonraker test coverage map

Maps upstream Moonraker's own tests (not phobos's). API-name gate ([COVERAGE_HEATMAP.md](api/COVERAGE_HEATMAP.md)) and [build matrix](BUILDS.md) are separate and assign no behavioral parity percentage.

Sources: `vendor/moonraker/moonraker/` and `vendor/moonraker/tests/` (gitignored, absent from fresh clones). LOC = `wc -l` at vendored commit `900848584374`.

## Status

- Recorded run (2026-06-01): 473 tests across 4 files (`test_config.py`, `test_database.py`, `test_klippy_connection.py`, `test_server.py`).
- Moonraker CI (`.github/workflows/test_code.yaml`) runs only flake8 + mypy, never pytest.
- Run result: 1 passed, 6 failed, 466 fixture setup errors (`conftest.py` `event_loop` / `EventLoop` drift vs asyncio; see [`TEST_RUN_FINDINGS.md`](TEST_RUN_FINDINGS.md)). Tables reflect intended coverage, not passing behavior.

## Classification

- **Direct**: test file imports module and references its symbols.
- **Indirect**: instantiated only by test server via `CORE_COMPONENTS` (`moonraker/server.py:61`) or `assets/moonraker/base_server.conf` (`[database] [machine] [file_manager] [secrets]`); runs only `__init__`, `component_init`, `close` with no behavioral assertions.
- **Untested**: never loaded or referenced.

`CORE_COMPONENTS`: `dbus_manager, database, file_manager, authorization, klippy_apis, machine, data_store, shell_command, proc_stats, job_state, job_queue, history, http_client, announcements, webcam, extensions`.

## Top-level modules (`moonraker/`)

| Module | LOC | Tested? | By | Notes |
|---|---|---|---|---|
| `server.py` | 735 | Direct | all 4 | Instantiation, `load_component`/`lookup_component`, `CORE_COMPONENTS`, `API_VERSION`, events, remote methods, `main`, config backup/restore. |
| `confighelper.py` | 1126 | Direct | test_config, test_server | `ConfigError`, `ConfigHelper` typed/template/gpio getters, deprecations, supplemental/backup config. Heaviest unit coverage. |
| `common.py` | 1299 | Indirect | (via server) | Loaded transitively (`RequestType`, `WebRequest`, `JsonRPC`, `BaseRemoteConnection`, …); no direct assertions. |
| `eventloop.py` | 222 | Direct | test_server, conftest | `event_loop` fixture + test_server; API drift here breaks the suite. |
| `loghelper.py` | 214 | Indirect | (via server) | `LogManager` in conftest bootstrap; `test_server` `test_file_logger`. |
| `moonraker.py` | 17 | Untested | | Entry shim. |
| `__main__.py` | 9 | Untested | | Entry shim. |
| `__init__.py` | 5 | Untested | | |
| `__version__.py` | 1 | Untested | | |

### `moonraker/utils/`

| Module | LOC | Tested? | By | Notes |
|---|---|---|---|---|
| `utils/__init__.py` | 277 | Direct | all 4 | `ServerError` widely referenced; other helpers indirect. |
| `utils/exceptions.py` | 18 | Indirect | (via utils) | Defines/re-exports `ServerError`. |
| `utils/source_info.py` | 193 | Indirect | (via server init) | |
| `utils/json_wrapper.py` | 33 | Indirect | (via server/db) | |
| `utils/async_serial.py` | 157 | Untested | | Serial transport (paneldue/td1). |
| `utils/cansocket.py` | 198 | Untested | | CAN bus. |
| `utils/filelock.py` | 111 | Untested | | |
| `utils/ioctl_macros.py` | 77 | Untested | | |
| `utils/pip_utils.py` | 309 | Untested | | `update_manager` `python_deploy`. |
| `utils/sysdeps_parser.py` | 185 | Untested | | `update_manager`/`machine`. |
| `utils/sysfs_devs.py` | 467 | Untested | | |
| `utils/versions.py` | 420 | Untested | | Git/version parsing for `update_manager`. |

## Components (`moonraker/components/`)

| Component | LOC | Tested? | By | Notes |
|---|---|---|---|---|
| `database.py` | 1743 | Direct | test_database | Thorough CRUD, batch, nested keys, namespaces, threaded variants, encode/decode errors, drop (`base_server.conf`). |
| `klippy_connection.py` | 852 | Direct | test_klippy_connection, test_server | `KlippyRequest`, connect/reconnect/shutdown, UDS/read/write errors, cancel, invalid/unknown requests, remote method, missing reqs. |
| `klippy_apis.py` | 302 | Direct | test_server, test_klippy_connection | Direct import; status updates via `klippy_connection.klippy_apis`. |
| `gpio.py` | 275 | Direct | test_config | GPIO-out config parsing vs `MockGpiod`. |
| `websockets.py` | 498 | Direct | test_server | Lookup, registration check, WS `server.info`/`server.config` via `WebsocketClient`. |
| `application.py` | 1185 | Direct (lookup) | test_server | Lookup, HTTP/SSL server presence, `/server/info` & `/server/config` registration (not in CORE; loaded as HTTP app). |
| `authorization.py` | 941 | Indirect | (CORE) | No auth assertions. |
| `machine.py` | 2172 | Indirect | (CORE + conf) | No behavior asserted. |
| `file_manager/file_manager.py` | 2649 | Indirect | (CORE + conf) | No file ops/uploads/metadata/roots tested. |
| `file_manager/metadata.py` | 1467 | Untested | | Slicer metadata parser. |
| `secrets.py` | 90 | Indirect | (conf) | `[secrets]` in `base_server.conf`; assets present, no assertions. |
| `data_store.py` | 174 | Indirect | (CORE) | |
| `shell_command.py` | 440 | Indirect | (CORE) | |
| `proc_stats.py` | 418 | Indirect | (CORE) | |
| `job_state.py` | 135 | Indirect | (CORE) | |
| `job_queue.py` | 357 | Indirect | (CORE) | Queue untested. |
| `history.py` | 654 | Indirect | (CORE) | History logic untested. |
| `http_client.py` | 531 | Indirect | (CORE) | Separate from tornado test `HttpClient` fixture. |
| `announcements.py` | 556 | Indirect | (CORE) | |
| `webcam.py` | 466 | Indirect | (CORE) | |
| `extensions.py` | 257 | Indirect | (CORE) | |
| `dbus_manager.py` | 150 | Indirect | (CORE) | |
| `analysis.py` | 546 | Untested | | |
| `button.py` | 125 | Untested | | |
| `ldap.py` | 147 | Untested | | Out of scope for phobos. |
| `mqtt.py` | 883 | Untested | | Entire MQTT transport untested. |
| `notifier.py` | 217 | Untested | | |
| `octoprint_compat.py` | 413 | Untested | | OctoPrint shim. |
| `paneldue.py` | 742 | Untested | | |
| `power.py` | 1693 | Untested | | Large device-control surface. |
| `sensor.py` | 345 | Untested | | |
| `simplyprint.py` | 1671 | Untested | | |
| `spoolman.py` | 427 | Untested | | |
| `td1.py` | 309 | Untested | | |
| `template.py` | 113 | Untested | | Jinja templates hit via `confighelper.get_template`; component itself unloaded. |
| `wled.py` | 635 | Untested | | |
| `zeroconf.py` | 420 | Untested | | |

### `update_manager/` (all untested)

| Module | LOC | Tested? |
|---|---|---|
| `update_manager/update_manager.py` | 756 | Untested |
| `update_manager/git_deploy.py` | 1307 | Untested |
| `update_manager/system_deploy.py` | 558 | Untested |
| `update_manager/net_deploy.py` | 502 | Untested |
| `update_manager/app_deploy.py` | 470 | Untested |
| `update_manager/python_deploy.py` | 437 | Untested |
| `update_manager/base_deploy.py` | 119 | Untested |
| `update_manager/common.py` | 113 | Untested |

## Summary per test file

- **`test_config.py` (496 LOC, 79 tests)**: `ConfigHelper`/`ConfigError` (+ `gpio`, `Server`): section lookup/`get_name`/`has_option`/`__contains__`/hash; typed getters (str/int/float/bool/list/intlist/floatlist/lists/dict) with pass/fail/default/min/max/deprecation; `get_template`/async render/failure/`load_template`; `TestGetGpioOut` vs `MockGpiod`; supplemental config (`supplemental.conf`, prefixed sections, errors); `get_configuration` error cases; `.moonraker.conf.bkp` find/create/skip.
- **`test_database.py` (1461 LOC, 310 tests)**: `MoonrakerDatabase` (`ThreadedTest`, `BaseTest`): init state, invalid namespace wrappers, encode/decode errors, `None` insert; insert/get/update/delete (single, nested, batch, overwrite, defaults, key lists, last-nested delete, DB drop, failures); preloaded/core state, disallowed-method registration guard, namespace wrappers. Includes legacy LMDB fixtures (pinned Moonraker uses SQLite with LMDB migration; phobos supports SQLite + file backend).
- **`test_klippy_connection.py` (260 LOC, 24 tests)**: `KlippyConnection`/`KlippyRequest` vs real `KlippyProcess`: startup, G-code replies, shutdown, reconnect, status updates (`klippy_apis`), error state, missing reqs, double-close, connect/UDS/read/write errors and cancels, decode errors, unknown/invalid requests, remote method calls.
- **`test_server.py` (518 LOC, 60 tests)**: `Server`, `application`, `websockets`: bad config, warnings, unparsed options, file logger, signal handler; `TestInstantiation`, `TestLoadComponent`, `TestCoreServer`, `TestServerInit`, `TestServerStart`, `TestSecureServerStart` (`ssl_certs`, `base_server_ssl.conf`); `TestEndpoints` (`/server/info`, `/server/config` over HTTP/WS/JSON-RPC); `main` (normal, config error, `.moonraker.conf.bkp` restore); sync/async events, remote methods; server/WS restarts.

## High-priority untested / load-only components (LOC)

Ordered by API size, client reliance, and complexity:
1. `file_manager/file_manager.py` (2649, loaded only): files/dirs, uploads, roots, inotify, move/copy.
2. `file_manager/metadata.py` (1467, untested): slicer metadata/thumbnails/estimates.
3. `update_manager/*` (4277, untested): git/app/python/system/net deploys (security-sensitive).
4. `power.py` (1693, untested): power backends (gpio/tasmota/shelly/http/mqtt/…).
5. `machine.py` (2172, loaded only): services, reboot/shutdown, sudo, provider detection.
6. `authorization.py` (941, loaded only): API keys, JWTs, trusted networks, auth guards.
7. `mqtt.py` (883, untested): MQTT transport/bridge.
8. `history.py` (654, loaded only): job history/totals.
9. `job_queue.py` (357, loaded only): print queue.
10. `http_client.py` (531, loaded only; distinct from tornado `HttpClient` fixture).
11. `websockets.py` (498): only `server.info`/`server.config` covered; subscriptions/notifications/connection lifecycle untested.
12. `announcements.py` (556), `webcam.py` (466), `extensions.py` (257): loaded only.
13. Optional components (all untested): `spoolman` (427), `sensor` (345), `notifier` (217), `octoprint_compat` (413), `simplyprint` (1671), `wled` (635), `zeroconf` (420), `ldap` (147), `paneldue` (742), `td1` (309), `analysis` (546), `button` (125).

Nominal behavioral coverage exists only for `database`, `klippy_connection`/`klippy_apis`, `confighelper`, `server` lifecycle, `application`/`websockets` (`server.info`/`server.config`), and `gpio` config parsing.

## Test fixtures and mocks (`tests/`)

- **`tests/conftest.py` (244 LOC)**: `ssl_certs` (session, autouse), `event_loop` (class — causes the 466 setup errors), `session_args` (temp config paths), `klippy_session`/`klippy` (real `KlippyProcess`), `path_args` (`@pytest.mark.run_paths`), `base_server`, `full_server`, `ready_server`, `http_client`, `websocket_client`; `core_server` (`test_server.py`) loads `CORE_COMPONENTS` only.
- **`tests/fixtures/`**: `klippy_process.py` (`KlippyProcess` with `assets/klipper/*.cfg` + `klipper.dict`; needs Klipper venv), `http_client.py` (tornado `AsyncHTTPClient` wrapper), `websocket_client.py` (JSON-RPC WS client).
- **`tests/mocks/mock_gpio.py`**: `MockGpiod`/`MockChip`/`MockLine`/`MockLineEvent`/`MockChipWrapper` (in-memory libgpiod replacement).
- **`tests/assets/`**: `klipper/` (`base_printer.cfg`, `error_printer.cfg`, `missing_reqs.cfg`, `klipper.dict`); `moonraker/` (`base_server.conf`, `base_server_ssl.conf`, `invalid_config.conf`, `unparsed_server.conf`, `supplemental.conf`, `secrets.ini`, `secrets.json`, LMDB `data.mdb`/`lock.mdb`/`bare_db.cdb`).

## Totals

66 listed modules (omitting 3 `__init__.py` files in `components/`, `file_manager/`, `update_manager/` out of 69 `.py` files):

| Classification | Modules |
|---|---|
| Direct | 10: `server`, `confighelper`, `eventloop`, `utils/__init__`, `database`, `klippy_connection`, `klippy_apis`, `gpio`, `websockets`, `application` |
| Indirect | 20: untested `CORE_COMPONENTS`, `secrets`, `common`, `loghelper`, 3 `utils/` modules |
| Untested | 36: `update_manager/*`, `file_manager/metadata`, `power`, `mqtt`, most optional integrations |
