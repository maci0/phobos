# Moonraker API surface inventory

This page lists the API that Moonraker offers to other programs, and whose behavior phobos must
match. It is written by hand from the source code. The complete list for programs is
`api/api_surface.json`, which [`tools/api_scanner`](../../tools/api_scanner/README.md) generates.

- The source is `vendor/moonraker` at `73e8d797660c` (`__version__ = 0.11.1.dev11`,
  `API_VERSION = (1, 5, 0)`).
- It was compared with `vendor/moonraker/docs/external_api/*.md`.

[`CLIENT_API_COVERAGE.md`](CLIENT_API_COVERAGE.md) shows which client calls which method, and which
names phobos registers. It has one row for every JSON-RPC method and one column each for Moonraker,
phobos, Mainsail, Fluidd, KlipperScreen, GuppyScreen and HelixScreen.
[`tools/client_api_scanner`](../../tools/client_api_scanner/README.md) generates it with tree-sitter
from the TypeScript, Python and C++ source of the clients. Generate it again after every update of a
client or of Moonraker, so that a new requirement shows up as a diff.

This page describes that version of Moonraker. It does not say how complete phobos is, and that a
name is registered does not prove that the call behaves the same. See the
[differences per call](API_COVERAGE.md) and [what the coverage check proves](COVERAGE_HEATMAP.md).
The [build matrix](../BUILDS.md) has the checks for each CPU and ABI.

## 1. Core concepts

### 1.1 From registration to HTTP path and JSON-RPC method

Every endpoint is registered through `Server.register_endpoint` (alias of
`MoonrakerApp.register_endpoint` in `moonraker/components/application.py`). Signature:

```
register_endpoint(endpoint, request_types, callback,
                  transports=TransportType.all(), wrap_result=True,
                  content_type=None, auth_required=True, is_remote=False)
```

One registration makes an HTTP route and a JSON-RPC method (over WebSocket, MQTT and Unix socket),
unless `transports` restricts it.

- `RequestType` is the HTTP method: `GET`, `POST` or `DELETE`. `RequestType.all()` is all three.
- `TransportType` is `HTTP`, `WEBSOCKET`, `MQTT` or `INTERNAL`. `TransportType.all()` is all four.
- The HTTP path is the string `endpoint`, unchanged. Its first segment must be one of
  `ENDPOINT_PREFIXES = ["printer", "server", "machine", "access", "api", "debug"]` (checked only
  when the HTTP transport is enabled).

`APIDefinition.create` in `moonraker/common.py` derives the name of the JSON-RPC method:

- The leading `/` is dropped, and every other `/` becomes `.`. For example, `/server/files/list`
  becomes `server.files.list`.
- An endpoint with exactly one request type keeps this name without a prefix.
- An endpoint with more than one `RequestType` gets one method per type, and the last part of the
  path gets the prefix `get_`, `post_` or `delete_`.
  - `/server/files/directory` with `RequestType.all()` becomes `server.files.get_directory`,
    `server.files.post_directory` and `server.files.delete_directory`.
  - `/access/api_key` with GET and POST becomes `access.get_api_key` and `access.post_api_key`.
- Endpoints with `is_remote=True`, which Moonraker passes on to Klipper, are always below
  `/printer/...` and accept GET and POST. Each becomes one method with dots, without `get_` or
  `post_`.

### 1.2 Responses

HTTP responses (`DynamicRequestHandler`):

- With `wrap_result=True`, the default, the body is `{"result": <handler return value>}`.
- With `wrap_result=False` the body is `<handler return value>` itself. The endpoints of
  octoprint_compat and zeroconf use this.
- An error has an HTTP status and the body `{"error": {"code": <int>, "message": <str>, ...}}`.

JSON-RPC responses (`JsonRPC` in `moonraker/common.py`):

- A success is `{"jsonrpc":"2.0","result":<value>,"id":<id>}`.
- An error is `{"jsonrpc":"2.0","error":{"code":<int>,"message":<str>},"id":<id>}`.
- The standard error codes in use are `-32600` (Invalid Request), `-32601` (Method not found),
  `-32602` (Invalid params) and `-32700` (parse error). Internal status codes are passed on, for
  example 400, 401, 403, 404, 503 and 500.

### 1.3 Fixed HTTP routes without `register_endpoint`

`application.py` and `websockets.py` register these directly on the router:

| Path                       | Handler                | Notes |
|----------------------------|------------------------|-------|
| `/` (or `/<route_prefix>/?`) | `WelcomeHandler`     | HTML welcome page (GET) |
| `/server/redirect`         | `RedirectHandler`      | GET, redirects to a configured URL |
| `/server/jsonrpc`          | `RPCHandler`           | POST: JSON-RPC over plain HTTP |
| `/websocket`               | `WebSocket`            | Primary JSON-RPC WebSocket endpoint |
| `/klippysocket`            | `BridgeSocket`         | Raw bridge to Klippy's Unix socket |
| `/server/files/upload`     | `FileUploadHandler`    | multipart file upload (POST) |
| `/server/files/<root>/...` | `FileRequestHandler`   | static download of gcodes/config/logs |
| `moonraker.log`,`klippy.log` | `FileRequestHandler` | static log download (`/server/files/...`) |

The option `route_prefix` is put in front of every path. It is empty by default.

phobos ignores that option, so its page and its API are at `/` only.

phobos always answers `/server/redirect` with 400.

The page at `/` is phobos's own (`src/transport/welcome.zig`). It answers 200 to every visitor, as
Moonraker's does. Without access to the API it shows only the visitor's own address, the requested host,
whether other websites may send requests, and how to get access. Moonraker shows such a visitor its
version, the state of Klipper, the warnings and the announcements too.

## 2. Summary table: all `register_endpoint` APIs

In the column Auth, `yes` means `auth_required=True`, the default, and `no` means
`auth_required=False`. The transports are all four (HTTP, WebSocket, MQTT and internal) unless the
column says otherwise.

| HTTP path | HTTP methods | JSON-RPC method(s) | Component (file) | Auth | Transports |
|-----------|--------------|--------------------|------------------|------|------------|
| `/server/info` | GET | `server.info` | server.py | yes | all |
| `/server/config` | GET | `server.config` | server.py | yes | all |
| `/server/restart` | POST | `server.restart` | server.py | yes | all |
| `/server/logs/rollover` | POST | `server.logs.rollover` | loghelper.py | yes | all |
| `/server/websocket/id` | GET | `server.websocket.id` | websockets.py | yes | WEBSOCKET only |
| `/server/connection/identify` | POST | `server.connection.identify` | websockets.py | no | WEBSOCKET only |
| `/server/temperature_store` | GET | `server.temperature_store` | data_store.py | yes | all |
| `/server/gcode_store` | GET | `server.gcode_store` | data_store.py | yes | all |
| `/server/files/list` | GET | `server.files.list` | file_manager | yes | all |
| `/server/files/metadata` | GET | `server.files.metadata` | file_manager | yes | all |
| `/server/files/metascan` | POST | `server.files.metascan` | file_manager | yes | all |
| `/server/files/thumbnails` | GET | `server.files.thumbnails` | file_manager | yes | all |
| `/server/files/roots` | GET | `server.files.roots` | file_manager | yes | all |
| `/server/files/directory` | GET/POST/DELETE | `server.files.get_directory`, `server.files.post_directory`, `server.files.delete_directory` | file_manager | yes | all |
| `/server/files/move` | POST | `server.files.move` | file_manager | yes | all |
| `/server/files/copy` | POST | `server.files.copy` | file_manager | yes | all |
| `/server/files/zip` | POST | `server.files.zip` | file_manager | yes | all |
| `/server/files/delete_file` | DELETE | `server.files.delete_file` | file_manager | yes | WEBSOCKET only |
| `/server/files/upload` | POST | (upload handler, no JSON-RPC) | application.py | yes | HTTP only |
| `/server/database/list` | GET | `server.database.list` | database.py | yes | all |
| `/server/database/item` | GET/POST/DELETE | `server.database.get_item`, `server.database.post_item`, `server.database.delete_item` | database.py | yes | all |
| `/server/database/backup` | POST/DELETE | `server.database.post_backup`, `server.database.delete_backup` | database.py | yes | all |
| `/server/database/restore` | POST | `server.database.restore` | database.py | yes | all |
| `/server/database/compact` | POST | `server.database.compact` | database.py | yes | all |
| `/debug/database/list` | GET | `debug.database.list` | database.py | yes | all (debug only) |
| `/debug/database/item` | GET/POST/DELETE | `debug.database.get_item`, `debug.database.post_item`, `debug.database.delete_item` | database.py | yes | all (debug only) |
| `/debug/database/table` | GET | `debug.database.table` | database.py | yes | all (debug only) |
| `/server/history/job` | GET/DELETE | `server.history.get_job`, `server.history.delete_job` | history.py | yes | all |
| `/server/history/list` | GET | `server.history.list` | history.py | yes | all |
| `/server/history/totals` | GET | `server.history.totals` | history.py | yes | all |
| `/server/history/reset_totals` | POST | `server.history.reset_totals` | history.py | yes | all |
| `/server/job_queue/job` | POST/DELETE | `server.job_queue.post_job`, `server.job_queue.delete_job` | job_queue.py | yes | all |
| `/server/job_queue/pause` | POST | `server.job_queue.pause` | job_queue.py | yes | all |
| `/server/job_queue/start` | POST | `server.job_queue.start` | job_queue.py | yes | all |
| `/server/job_queue/status` | GET | `server.job_queue.status` | job_queue.py | yes | all |
| `/server/job_queue/jump` | POST | `server.job_queue.jump` | job_queue.py | yes | all |
| `/server/announcements/list` | GET | `server.announcements.list` | announcements.py | yes | all |
| `/server/announcements/dismiss` | POST | `server.announcements.dismiss` | announcements.py | yes | all |
| `/server/announcements/update` | POST | `server.announcements.update` | announcements.py | yes | all |
| `/server/announcements/feed` | POST/DELETE | `server.announcements.post_feed`, `server.announcements.delete_feed` | announcements.py | yes | all |
| `/server/announcements/feeds` | GET | `server.announcements.feeds` | announcements.py | yes | all |
| `/server/webcams/list` | GET | `server.webcams.list` | webcam.py | yes | all |
| `/server/webcams/item` | GET/POST/DELETE | `server.webcams.get_item`, `server.webcams.post_item`, `server.webcams.delete_item` | webcam.py | yes | all |
| `/server/webcams/test` | POST | `server.webcams.test` | webcam.py | yes | all |
| `/server/notifiers/list` | GET | `server.notifiers.list` | notifier.py | yes | all |
| `/debug/notifiers/test` | POST | `debug.notifiers.test` | notifier.py | yes | all (debug only) |
| `/server/sensors/list` | GET | `server.sensors.list` | sensor.py | yes | all |
| `/server/sensors/info` | GET | `server.sensors.info` | sensor.py | yes | all |
| `/server/sensors/measurements` | GET | `server.sensors.measurements` | sensor.py | yes | all |
| `/server/spoolman/spool_id` | GET/POST | `server.spoolman.get_spool_id`, `server.spoolman.post_spool_id` | spoolman.py | yes | all |
| `/server/spoolman/proxy` | POST | `server.spoolman.proxy` | spoolman.py | yes | all |
| `/server/spoolman/status` | GET | `server.spoolman.status` | spoolman.py | yes | all |
| `/server/analysis/status` | GET | `server.analysis.status` | analysis.py | yes | all |
| `/server/analysis/estimate` | POST | `server.analysis.estimate` | analysis.py | yes | all |
| `/server/analysis/process` | POST | `server.analysis.process` | analysis.py | yes | all |
| `/server/analysis/dump_config` | POST | `server.analysis.dump_config` | analysis.py | yes | all |
| `/server/extensions/list` | GET | `server.extensions.list` | extensions.py | yes | all |
| `/server/extensions/request` | POST | `server.extensions.request` | extensions.py | yes | all |
| `/connection/register_remote_method` | POST | `connection.register_remote_method` | extensions.py | yes | WEBSOCKET only |
| `/connection/send_event` | POST | `connection.send_event` | extensions.py | yes | WEBSOCKET only |
| `/server/mqtt/publish` | POST | `server.mqtt.publish` | mqtt.py | yes | all except MQTT |
| `/server/mqtt/subscribe` | POST | `server.mqtt.subscribe` | mqtt.py | yes | all except MQTT |
| `/server/zeroconf/ssdp` | GET | (HTTP only, XML) | zeroconf.py | no | HTTP only, `content_type=application/xml`, `wrap_result=False` |
| `/printer/print/pause` | POST | `printer.print.pause` | klippy_apis.py | yes | all |
| `/printer/print/resume` | POST | `printer.print.resume` | klippy_apis.py | yes | all |
| `/printer/print/cancel` | POST | `printer.print.cancel` | klippy_apis.py | yes | all |
| `/printer/print/start` | POST | `printer.print.start` | klippy_apis.py | yes | all |
| `/printer/restart` | POST | `printer.restart` | klippy_apis.py | yes | all |
| `/printer/firmware_restart` | POST | `printer.firmware_restart` | klippy_apis.py | yes | all |
| `/machine/reboot` | POST | `machine.reboot` | machine.py | yes | all |
| `/machine/shutdown` | POST | `machine.shutdown` | machine.py | yes | all |
| `/machine/services/restart` | POST | `machine.services.restart` | machine.py | yes | all |
| `/machine/services/stop` | POST | `machine.services.stop` | machine.py | yes | all |
| `/machine/services/start` | POST | `machine.services.start` | machine.py | yes | all |
| `/machine/system_info` | GET | `machine.system_info` | machine.py | yes | all |
| `/machine/sudo/info` | GET | `machine.sudo.info` | machine.py | yes | all |
| `/machine/sudo/password` | POST | `machine.sudo.password` | machine.py | yes | all |
| `/machine/peripherals/serial` | GET | `machine.peripherals.serial` | machine.py | yes | all |
| `/machine/peripherals/usb` | GET | `machine.peripherals.usb` | machine.py | yes | all |
| `/machine/peripherals/canbus` | GET | `machine.peripherals.canbus` | machine.py | yes | all |
| `/machine/peripherals/video` | GET | `machine.peripherals.video` | machine.py | yes | all |
| `/machine/proc_stats` | GET | `machine.proc_stats` | proc_stats.py | yes | all |
| `/machine/update/moonraker` | POST | `machine.update.moonraker` | update_manager | yes | all |
| `/machine/update/klipper` | POST | `machine.update.klipper` | update_manager | yes | all |
| `/machine/update/system` | POST | `machine.update.system` | update_manager | yes | all |
| `/machine/update/client` | POST | `machine.update.client` | update_manager | yes | all |
| `/machine/update/full` | POST | `machine.update.full` | update_manager | yes | all |
| `/machine/update/upgrade` | POST | `machine.update.upgrade` | update_manager | yes | all |
| `/machine/update/status` | GET | `machine.update.status` | update_manager | yes | all |
| `/machine/update/refresh` | POST | `machine.update.refresh` | update_manager | yes | all |
| `/machine/update/recover` | POST | `machine.update.recover` | update_manager | yes | all |
| `/machine/update/rollback` | POST | `machine.update.rollback` | update_manager | yes | all |
| `/machine/device_power/devices` | GET | `machine.device_power.devices` | power.py | yes | all |
| `/machine/device_power/status` | GET | `machine.device_power.status` | power.py | yes | all |
| `/machine/device_power/on` | POST | `machine.device_power.on` | power.py | yes | all |
| `/machine/device_power/off` | POST | `machine.device_power.off` | power.py | yes | all |
| `/machine/device_power/device` | GET/POST | `machine.device_power.get_device`, `machine.device_power.post_device` | power.py | yes | all |
| `/machine/wled/strips` | GET | `machine.wled.strips` | wled.py | yes | all |
| `/machine/wled/status` | GET | `machine.wled.status` | wled.py | yes | all |
| `/machine/wled/on` | POST | `machine.wled.on` | wled.py | yes | all |
| `/machine/wled/off` | POST | `machine.wled.off` | wled.py | yes | all |
| `/machine/wled/toggle` | POST | `machine.wled.toggle` | wled.py | yes | all |
| `/machine/wled/strip` | GET/POST | `machine.wled.get_strip`, `machine.wled.post_strip` | wled.py | yes | all |
| `/machine/td1/data` | GET | `machine.td1.data` | td1.py | yes | all |
| `/machine/td1/reboot` | POST | `machine.td1.reboot` | td1.py | yes | all |
| `/access/login` | POST | `access.login` | authorization.py | no | HTTP+WEBSOCKET |
| `/access/logout` | POST | `access.logout` | authorization.py | yes | HTTP+WEBSOCKET |
| `/access/refresh_jwt` | POST | `access.refresh_jwt` | authorization.py | no | HTTP+WEBSOCKET |
| `/access/user` | GET/POST/DELETE | `access.get_user`, `access.post_user`, `access.delete_user` | authorization.py | yes | HTTP+WEBSOCKET |
| `/access/users/list` | GET | `access.users.list` | authorization.py | yes | HTTP+WEBSOCKET |
| `/access/user/password` | POST | `access.user.password` | authorization.py | yes | HTTP+WEBSOCKET |
| `/access/api_key` | GET/POST | `access.get_api_key`, `access.post_api_key` | authorization.py | yes | HTTP+WEBSOCKET |
| `/access/oneshot_token` | GET | `access.oneshot_token` | authorization.py | yes | HTTP+WEBSOCKET |
| `/access/info` | GET | `access.info` | authorization.py | no | HTTP+WEBSOCKET |
| `/api/version` | GET | (OctoPrint compat, no JSON-RPC) | octoprint_compat | yes | HTTP only, `wrap_result=False` |
| `/api/server` | GET | (OctoPrint compat) | octoprint_compat | yes | HTTP only, `wrap_result=False` |
| `/api/login` | POST | (OctoPrint compat) | octoprint_compat | yes | HTTP only, `wrap_result=False` |
| `/api/currentuser` | GET | (OctoPrint compat) | octoprint_compat | yes | HTTP only, `wrap_result=False` |
| `/api/settings` | GET | (OctoPrint compat) | octoprint_compat | yes | HTTP only, `wrap_result=False` |
| `/api/job` | GET | (OctoPrint compat) | octoprint_compat | yes | HTTP only, `wrap_result=False` |
| `/api/printer` | GET | (OctoPrint compat) | octoprint_compat | yes | HTTP only, `wrap_result=False` |
| `/api/printer/command` | POST | (OctoPrint compat) | octoprint_compat | yes | HTTP only, `wrap_result=False` |
| `/api/printerprofiles` | GET | (OctoPrint compat) | octoprint_compat | yes | HTTP only, `wrap_result=False` |
| `/api/files/local` | POST | (OctoPrint upload handler) | octoprint_compat | yes | HTTP only |
| `/api/files/moonraker/(?P<relative_path>.+)` | POST | (OctoPrint select-file) | octoprint_compat | yes | HTTP only, `wrap_result=False` |

**Dynamic Klipper-proxied endpoints** (registered at runtime from Klipper's endpoint list,
`klippy_connection.py::_request_endpoints`, `is_remote=True`): each becomes `/printer/<endpoint>`
(GET|POST) and JSON-RPC `printer.<dotted endpoint>`. The standard documented set
(`vendor/moonraker/docs/external_api/printer.md`) includes:

| JSON-RPC method | HTTP path |
|-----------------|-----------|
| `printer.info` | `/printer/info` |
| `printer.emergency_stop` | `/printer/emergency_stop` |
| `printer.objects.list` | `/printer/objects/list` |
| `printer.objects.query` | `/printer/objects/query` |
| `printer.objects.subscribe` | `/printer/objects/subscribe` |
| `printer.query_endstops.status` | `/printer/query_endstops/status` |
| `printer.gcode.script` | `/printer/gcode/script` |
| `printer.gcode.help` | `/printer/gcode/help` |

Moonraker skips the names in `RESERVED_ENDPOINTS`, so its own `/printer/print/*` and
`/printer/restart` take precedence.

phobos always registers the endpoints above. It adds the others that Klipper names in
`list_endpoints`, such as `bed_mesh/dump_mesh`, when Klipper connects. They answer 503 while it is
gone, as in Moonraker. phobos keeps at most 128 of them (`ExtraEndpoints` in
`src/components/printer.zig`), and they are not in `api/api_surface.json`. Over HTTP, phobos accepts
only POST for `/printer/emergency_stop`.

## 3. Per-component detail

This section names the important parameters and results of each method. It is a summary of
`vendor/moonraker/docs/external_api/*.md`, which describes every field, and of the handlers in the
source.

### 3.1 server (server.py, loghelper.py, data_store.py)

- `server.info`: GET. Params: `raw` (bool). Returns klippy_connected, klippy_state, components[],
  failed_components[], registered_directories[], warnings[], websocket_count, moonraker_version,
  api_version (tuple), api_version_string, type.
- `server.config`: GET. Returns the whole configuration, with the original values and the sections
  of each file.
- `server.restart`: POST. Restarts the Moonraker service. Returns "ok".
- `server.logs.rollover`: POST. Params: optional `application` (moonraker|klipper). Starts new log
  files. Not possible during a print.
- `server.temperature_store`: GET. Params: `include_monitors` (bool). Returns per-sensor
  temperature/target/power history arrays.
- `server.gcode_store`: GET. Params: `count` (int). Returns recent gcode_store entries (message,
  time, type).

### 3.2 file_manager (file_manager/file_manager.py)

- `server.files.list`: GET. Params: `root` (default "gcodes"). Returns flat file list.
- `server.files.metadata`: GET. Params: `filename`. Returns G-code metadata.
- `server.files.metascan`: POST. Params: `filename`. Forces a metadata scan.
- `server.files.thumbnails`: GET. Params: `filename`. Returns thumbnail descriptors.
- `server.files.roots`: GET. Returns registered roots and their permissions.
- `server.files.get_directory` / `post_directory` / `delete_directory`: Params: `path` (relative to
  the root), `extended` (GET), `force` (DELETE). List, create and delete a directory.
- `server.files.move`: POST. Params: `source`, `dest`.
- `server.files.copy`: POST. Params: `source`, `dest`.
- `server.files.zip`: POST. Params: `dest`, `items[]`, `store_only`.
- `server.files.delete_file`: DELETE, over WebSocket only. Params: `path`.
- Upload: `POST /server/files/upload` (multipart, HTTP only). Fields: `file`, `root`, `path`,
  `checksum`, `print` (start the print). Returns item and print_started. Answers 201 with a
  `Location` header; the JSON is not wrapped in `result`. phobos keeps the file aside until the
  whole form and the destination are checked. `print=true` can start or queue the upload, and the
  answer to a G-code upload has `print_started` and `print_queued`. A wrong `checksum` (SHA-256)
  answers 422. [File management](../FILE_MANAGEMENT.md) describes the conversion and the settings of
  the queue.
- Download: `GET /server/files/<root>/<path>` via `FileRequestHandler`
  (`register_static_file_handler` registers one per root). A request with a single
  `Range: bytes=...` gets 206 with `Content-Range`, or 416 if the range is outside the file. Other
  units and several ranges are ignored, and the whole file follows with 200. The answer names the
  file in `Content-Disposition` and has `Last-Modified`. `If-Modified-Since` with that value gets
  304, `If-Range` with another value gets the whole file, and `HEAD` gets only the headers.

### 3.3 database (database.py)

- `server.database.list`: GET. Returns namespace list.
- `server.database.get_item` / `post_item` / `delete_item`: Params: `namespace`, `key`, `value`
  (post). Read, write and delete an entry of the database.
- `server.database.post_backup` / `delete_backup`: Params: `filename`. Create and delete a backup.
- `server.database.restore`: POST. Params: `filename`. Restores a backup.
- `server.database.compact`: POST. Compacts the SQLite database.
- Only when Moonraker runs with `--debug`: `debug.database.list`, `debug.database.get_item`,
  `debug.database.post_item`, `debug.database.delete_item` and `debug.database.table`. They reach
  protected and forbidden namespaces. In phobos, `[database] enable_database_debug` turns on the
  same methods. It has no option `--debug`.

### 3.4 history (history.py)

- `server.history.get_job` / `delete_job`: Params: `uid` (or `all` for delete).
- `server.history.list`: GET. Params: `limit`, `start`, `since`, `before`, `order`.
- `server.history.totals`: GET. Returns aggregate job totals.
- `server.history.reset_totals`: POST. Resets totals; returns previous totals.
- A job's `user` is who started the print, uploaded it with `print`, or queued it. It is `No User`
  for a print that Klipper started itself, and in phobos also for a job queued before a restart,
  because Moonraker's queue does not survive one.

The SQLite backend of phobos reads the tables `job_history` and `job_totals` of an existing
Moonraker database and merges them with its own records. Its own record of a job takes precedence
over the one in the table, and all other jobs of the table stay visible. The history and totals of
an imported `moonraker-sql.db` therefore stay available after phobos has saved records of its own.

### 3.5 job_queue (job_queue.py)

- `server.job_queue.post_job` / `delete_job`: Params: `filenames[]`, `reset` (post), `job_ids[]` or
  `all` (delete).
- `server.job_queue.pause` / `start`: POST. Stop and continue the queue.
- `server.job_queue.status`: GET. Returns queued_jobs[] and queue_state.
- `server.job_queue.jump`: POST. Params: `job_id`. Moves a job to the front.

### 3.6 machine (machine.py)

- `machine.reboot`, `machine.shutdown`: POST.
- `machine.services.restart` / `stop` / `start`: POST. Params: `service`.
- `machine.system_info`: GET. Returns system_info (CPU, distribution, network and more).
- `machine.sudo.info`: GET (params: `check_access`); `machine.sudo.password`: POST (params:
  `password`).
- `machine.peripherals.serial` / `usb` / `canbus` (params: `interface`) / `video`: GET.
- Remote methods for Klipper: `shutdown_machine`, `reboot_machine`.

### 3.7 power (power.py)

- `machine.device_power.devices`: GET. Lists configured power devices.
- `machine.device_power.status`: GET. Params: device names as keys. Returns states.
- `machine.device_power.on` / `off`: POST. Params: device names as keys.
- `machine.device_power.get_device` / `post_device`: Params: `device`, `action` (post:
  on|off|toggle).

### 3.8 update_manager (update_manager/update_manager.py)

- `machine.update.status`: GET. Params: `refresh`. Returns version_info per item.
- `machine.update.moonraker|klipper|system|client`: POST (client params: `name`).
- `machine.update.full`: POST. Update all.
- `machine.update.upgrade`: POST. Params: `name`. The same handler as `client`: without `name` both
  update everything.
- `machine.update.refresh`: POST. Params: `name`.
- `machine.update.recover`: POST. Params: `name`, `hard`.
- `machine.update.rollback`: POST. Params: `name`.

### 3.9 announcements (announcements.py)

- `server.announcements.list`: GET. Params: `include_dismissed`.
- `server.announcements.dismiss`: POST. Params: `entry_id`, `wake_time`.
- `server.announcements.update`: POST. Params: `subscriptions[]`. Loads the feeds again.
- `server.announcements.post_feed` / `delete_feed`: Params: `name`.
- `server.announcements.feeds`: GET. List configured feeds.

### 3.10 webcam (webcam.py)

- `server.webcams.list`: GET.
- `server.webcams.get_item` / `post_item` / `delete_item`: Params: `name`/`uid` (and the fields of
  the webcam on post).
- `server.webcams.test`: POST. Params: `name`/`uid`. Tests the URLs of stream and snapshot.

### 3.11 notifier (notifier.py)

- `server.notifiers.list`: GET.
- `debug.notifiers.test`: POST (debug only). Params: `name`.

### 3.12 sensor (sensor.py)

- `server.sensors.list`: GET. Params: `extended`.
- `server.sensors.info`: GET. Params: `sensor`, `extended`.
- `server.sensors.measurements`: GET. Params: `sensor` (optional).

### 3.13 spoolman (spoolman.py)

- `server.spoolman.get_spool_id` / `post_spool_id`: Params: `spool_id` (post).
- `server.spoolman.proxy`: POST. Params: `request_method`, `path`, `query`, `body`,
  `use_v2_response`. Passes the request on to the Spoolman server.
- `server.spoolman.status`: GET. Returns connection status.

### 3.14 analysis (analysis.py)

- `server.analysis.status`: GET.
- `server.analysis.estimate`: POST. Params: `filename`, `estimator_config`.
- `server.analysis.process`: POST. Params: `filename`, `force`, `estimator_config`.
- `server.analysis.dump_config`: POST. Params: `dest_config`.

### 3.15 extensions (extensions.py)

- `server.extensions.list`: GET. Lists connected agents.
- `server.extensions.request`: POST. Params: `agent`, `method`, `arguments`. Forwards a method call
  to a connected agent.
- `connection.register_remote_method`: POST, over WebSocket only. Params: `method_name`. An agent
  registers a method that Klipper can call.
- `connection.send_event`: POST, over WebSocket only. Params: `event`, `data`. An agent sends
  `agent_event`.

### 3.16 klippy_apis (klippy_apis.py), Moonraker-side print control

- `printer.print.pause|resume|cancel`: POST.
- `printer.print.start`: POST. Params: `filename`.
- `printer.restart`, `printer.firmware_restart`: POST.

They replace or add to the `/printer/*` endpoints that come from Klipper.

### 3.17 authorization (authorization.py)

See §5.

### 3.18 mqtt (mqtt.py)

See §6.

### 3.19 zeroconf (zeroconf.py)

- `GET /server/zeroconf/ssdp`: HTTP only, XML, no login. The description of the device for SSDP.

### 3.20 td1 (td1.py)

- `machine.td1.data`: GET; `machine.td1.reboot`: POST (params: `serial`). For the filament sensor
  TD-1.

### 3.21 octoprint_compat (octoprint_compat.py)

These endpoints imitate OctoPrint over HTTP. They have no JSON-RPC method and use
`wrap_result=False`: `/api/version`, `/api/server`, `/api/login`, `/api/currentuser`,
`/api/settings`, `/api/job`, `/api/printer`, `/api/printer/command`, `/api/printerprofiles`,
`/api/files/local` (upload), `/api/files/moonraker/<relative_path>` (select).

## 4. Notifications from the server to clients

Notifications are JSON-RPC requests with no `id`:
`{"jsonrpc":"2.0","method":"notify_<name>","params":[...]}`.
`WebsocketManager.notify_clients(name, data)` sends them to all authenticated WebSocket and MQTT
clients, with the method `"notify_" + name`.
`Server.register_notification(event_name, notify_name=None)` registers them. Without `notify_name`,
the name is the part of `event_name` after the last `:`.

| notify_ method | Source event | Component |
|----------------|--------------|-----------|
| `notify_klippy_ready` | `server:klippy_ready` | server.py |
| `notify_klippy_shutdown` | `server:klippy_shutdown` | server.py |
| `notify_klippy_disconnected` | `server:klippy_disconnect` (override) | server.py |
| `notify_gcode_response` | `server:gcode_response` | server.py |
| `notify_status_update` | printer object subscription updates | klippy_connection / data_store |
| `notify_filelist_changed` | `file_manager:filelist_changed` | file_manager |
| `notify_history_changed` | `history:history_changed` | history.py |
| `notify_job_queue_changed` | `job_queue:job_queue_changed` | job_queue.py |
| `notify_update_response` | `update_manager:update_response` | update_manager |
| `notify_update_refreshed` | `update_manager:update_refreshed` | update_manager |
| `notify_cpu_throttled` | `proc_stats:cpu_throttled` | proc_stats.py |
| `notify_proc_stat_update` | `proc_stats:proc_stat_update` | proc_stats.py |
| `notify_button_event` | `button:button_event` | (gpio buttons) |
| `notify_power_changed` | `power:power_changed` | power.py |
| `notify_webcams_changed` | `webcam:webcams_changed` | webcam.py |
| `notify_sensor_update` | `sensors:sensor_update` | sensor.py |
| `notify_active_spool_set` | `spoolman:active_spool_set` | spoolman.py |
| `notify_spoolman_status_changed` | `spoolman:spoolman_status_changed` | spoolman.py |
| `notify_service_state_changed` | `machine:service_state_changed` | machine.py |
| `notify_sudo_alert` | `machine:sudo_alert` | machine.py |
| `notify_announcement_dismissed` | `announcements:dismissed` | announcements.py |
| `notify_announcement_update` | `announcements:entries_updated` | announcements.py |
| `notify_announcement_wake` | `announcements:dismiss_wake` | announcements.py |
| `notify_user_created` | `authorization:user_created` | authorization.py |
| `notify_user_deleted` | `authorization:user_deleted` (logout side-effect) | authorization.py |
| `notify_user_logged_out` | `authorization:user_logged_out` (logout side-effect) | authorization.py |
| `notify_agent_event` | agent `connection/send_event` | extensions.py |

There are 27 notifications: 26 come from `register_notification`, and the code for subscriptions
sends `notify_status_update` itself. Moonraker's document
`vendor/moonraker/docs/external_api/jsonrpc_notifications.md` lists 26. It has `notify_button_event`
and lacks `notify_power_changed`.

`notify_user_deleted` and `notify_user_logged_out` also make the server log out the connections of
that user (`event_type="logout"`).

## 5. Authentication (authorization.py)

The component `[authorization]` is optional. Without it, Moonraker allows every request.
`authenticate_request(request, auth_required)` checks in this order:

1. An OPTIONS request needs no login, because it is a CORS preflight.
2. A JSON Web Token (JWT) in the header `X-Access-Token: <jwt>` or `Authorization: Bearer <jwt>`, or
   in the query as `?access_token=<jwt>`. It is checked with the EdDSA key (Ed25519) of the user. An
   access token is valid for 1 hour (`JWT_EXP_TIME`), and the refresh token is separate. The JWK id
   and jwt_secret are stored per user.
3. A oneshot token in the query, `?token=<token>`. It comes from `access.oneshot_token`, works once
   and for a short time, and only from the same IP address. It is useful for `<img>` and download
   URLs.
4. The API key in the header `X-Api-Key: <key>`, if `enable_api_key` is true, which is the default.
   There is one key, that of the user `_API_KEY_USER`. `access.get_api_key` reads it and
   `access.post_api_key` changes it.
5. With `force_logins` and at least one real user, a trusted IP address no longer counts, and a
   request to a protected endpoint without a login gets 401.
6. A trusted client. The IP address is compared with `trusted_clients`: `trusted_ips`,
   `trusted_ranges` (CIDR) and `trusted_domains` (reverse DNS). Such a connection acts as the
   built-in trusted user.
7. Everything else gets `401 Unauthorized`, unless the endpoint has `auth_required=False`.

Endpoints with `auth_required=False`: `/access/login`, `/access/refresh_jwt`, `/access/info`,
`/server/connection/identify`, `/server/zeroconf/ssdp`.

The JSON-RPC methods below `access.`:

| Method | Purpose |
|--------|---------|
| `access.login` | User name and password for a JWT access and refresh token. |
| `access.logout` | Invalidate current user session. |
| `access.refresh_jwt` | Exchange refresh token for a new access token. |
| `access.get_user` / `post_user` / `delete_user` | Read current / create / delete user. |
| `access.users.list` | List users. |
| `access.user.password` | Change current user's password. |
| `access.get_api_key` / `post_api_key` | Read / regenerate the API key. |
| `access.oneshot_token` | Issue a single-use, IP-bound token. |
| `access.info` | Auth capabilities + default source + login requirement (no auth). |

phobos differs in these points:

- Without the section, only loopback is trusted. Moonraker lets everybody in then. With the section,
  `trusted_clients` alone decides, as in Moonraker.
- A user who logged in gets 403 for creating or deleting users, the user list and the API key.
  Moonraker allows all of that.
- A oneshot token ends with the login of its user.
- `max_login_attempts` locks an address out until a restart, as in Moonraker. Without it, ten
  failures within five minutes refuse a user name or address for that time (429).

### CORS

Moonraker reads `cors_domains`, and `check_cors(origin)` in the request handlers compares the origin
with its patterns. A pattern with a wildcard in the top-level domain, or with a slash at the end, is
ignored with a warning.

In phobos, `[authorization] cors_domains` takes Moonraker's patterns (`*` matches any text, as in
`*://app.example.com`), and also a bare host, `host:port` or `*.domain` for any scheme and port. A
matching `Origin` is repeated in the answer with
`Access-Control-Allow-Origin/-Credentials/-Methods/-Headers`, and an `OPTIONS` preflight gets `204`
with those headers and no login. Patterns that name no host (`*`, `*://*`) grant no credentials, and
permit a POST or DELETE only from a page on the same host name, with a name of the home network
(such as `fluidd.lan`) or, over HTTPS, of the same site.
Moonraker runs such requests from every website. For a web interface behind a proxy see
[Behind a reverse proxy](../../README.md#behind-a-reverse-proxy).

### Users

The database stores a `UserInfo` for each user: username, password hash, salt, source (`moonraker`
or `ldap`), jwt_secret, jwk_id and groups, with the default group `admin`.

phobos does not implement the source `ldap`, which is out of scope. Only `source: "moonraker"`
works, and a login with `source: "ldap"` is refused. The field `source` exists only so that the
records look the same.

## 6. Transports

All transports use the same `JsonRPC` dispatcher (`moonraker/common.py`). It finds the
`APIDefinition` for a `method_name` and calls the registered function with a `WebRequest`. An
`APITransport` holds `transport_type` and `user_info`.

| Transport | Entry point | Notes |
|-----------|-------------|-------|
| HTTP REST | `DynamicRequestHandler` per route | Path+verb mapped to method; params from query + JSON body + path kwargs. Response `{"result": ...}`. |
| HTTP JSON-RPC | `POST /server/jsonrpc` (`RPCHandler`) | Plain-HTTP JSON-RPC envelope; same dispatcher. |
| WebSocket | `GET /websocket` (`WebSocket` ← `BaseRemoteConnection`) | Bidirectional JSON-RPC; receives requests, pushes `notify_*`. Auth via query token / API key on the upgrade request. |
| Klippy bridge | `GET /klippysocket` (`BridgeSocket`) | Raw passthrough to Klippy's Unix domain socket (not JSON-RPC-wrapped). |
| MQTT | `mqtt.py` | Subscribes `<instance>/moonraker/api/request`, replies on `<instance>/moonraker/api/response`. Publishes status on `<instance>/moonraker/status`, klipper status `<instance>/klipper/status`, state `<instance>/klipper/state/*`. JSON-RPC envelope. `server.mqtt.publish`/`subscribe` are not exposed over the MQTT transport (redundant). |
| Unix socket | `extensions.py` (`UnixSocketClient`) | `comms/moonraker.sock` under the data path. The JSON-RPC messages of the WebSocket, each ended by the byte `0x03`, with notifications and agents. The permissions of the file decide who may connect; there is no login. phobos: `src/transport/local_socket.zig`, without Moonraker's `-u` option for another path. |
| INTERNAL | `internal_transport` component | In-process callers; bypasses auth. |

- `register_endpoint(transports=...)` controls which transports expose a given method. Endpoints
  that only exist over WebSocket (for example `server.files.delete_file`, `connection.*`,
  `server.websocket.id`, `server.connection.identify`) have no HTTP route.
- Endpoints that only exist over HTTP (octoprint_compat, SSDP of zeroconf) have no JSON-RPC method.

## 7. What Moonraker's own tests cover

Moonraker's tests mainly check the configuration, the database, the life of the server and the
connection to Klippy. Most optional components, and the work with files and updates, have no test of
their behavior. In the recorded run most tests failed in their fixtures, so what a test is meant to
check does not prove that it passes.

The [coverage map](../TEST_COVERAGE.md) lists the scope of each module, and the
[findings of the run](../TEST_RUN_FINDINGS.md) explain the failures. Both describe the tests of
Moonraker, not those of phobos.

## 8. Counts

- There are 125 registered endpoints, two of them with paths that only exist at run time. The name
  check covers the 123 different fixed paths over all transports.
- 117 of them are available over HTTP: 116 fixed paths and the registration at run time for Klippy.
  The fixed routes of the router and the routes for static files and uploads are counted separately.
- 130 JSON-RPC names in the baseline follow from the endpoints, with one name per verb and without
  duplicates. The 14 remote methods are a separate category, and the methods that come from Klippy
  depend on its list of endpoints.
- There are 27 notifications (`notify_*`).
- The API version is `1.5.0`, and the version of the program is `0.11.1.dev11+g73e8d79`.

### Method lists

The complete list of these 130 names is `jsonrpc_methods` in
[`api/api_surface.json`](../../api/api_surface.json). The [generated table](API_COVERAGE.md) shows
them next to what phobos registers. §2 lists the methods that come from Klippy, which the scanner
does not count. The method `moontest.hello_world` from the tutorial is not part of Moonraker.

## 9. Where Moonraker's documentation and code disagree

1. `machine.td1.data` and `machine.td1.reboot` (`td1.py`) exist in the code and are missing in
   `vendor/moonraker/docs/external_api/*`. phobos has to implement them.
2. `power.py` registers `power_changed`, and the component for GPIO buttons registers
   `button_event`. The documentation of the notifications has `notify_button_event` and lacks
   `notify_power_changed`. Both depend on optional components.
3. `moontest.hello_world` appears in the documentation (the tutorial in `extensions.md`). It is an
   example of a method of an agent and no built-in endpoint.
4. The `/debug/*` endpoints (`debug.database.*`, `debug.notifiers.test`) exist only when Moonraker
   runs with `--debug` (`is_debug_enabled()`). phobos uses `[database] enable_database_debug` for
   `debug.database.*`. It always has `debug.notifiers.test`, which fails with `AppriseNotAvailable`.
5. The `printer.*` methods that come from Klipper exist only after Klippy has connected and sent its
   list of endpoints. The documentation has the standard ones. More `printer.*` methods appear when
   Klipper modules are installed.
6. The answer of `server.config` has the parsed configuration and the original sections of the
   files. The documentation shows the merged result.
