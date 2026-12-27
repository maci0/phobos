# phobos API Coverage

What phobos implements of each call in Moonraker's API, and where the two behave differently. This file is generated from the Moonraker baseline (`api/api_surface.json`), the output of `phobos --dump-api` and the reviewed notes. Do not edit it by hand. Change the notes in `tools/api_scanner/table.py` and run `PYTHONPATH=tools uv run --locked python -m api_scanner table`.

- Moonraker baseline: `0.11.1.dev11+g73e8d79` (commit `73e8d797660c`).
- Endpoints: 125 · JSON-RPC methods: 130 · notifications: 27 · remote methods: 14.

- ✅ Full: no difference is recorded.
- ⚠️ Partial: phobos behaves differently, as the note says.
- 🚫 No-op: phobos accepts the call and deliberately does nothing.
- ❌ Missing: phobos does not have the call or never sends it.

The statuses summarize the reviewed differences. That a name is registered does not prove that the call behaves as in Moonraker.

One difference applies to every call and has no note of its own: phobos refuses a number or a list as the value of a text parameter, where Moonraker turns it into text.

## HTTP endpoints

| Path | Verbs | Transports | Component | Status | Notes |
|---|---|---|---|---|---|
| `/access/api_key` | GET, POST | HTTP, WEBSOCKET | authorization | ⚠️ Partial | This call needs the API key or a trusted address. A user who only logged in gets 403, where Moonraker allows it. |
| `/access/info` | GET | HTTP, WEBSOCKET | authorization | ⚠️ Partial | An expired token in the request, or a proxy that is not trusted, gets 401. Moonraker ignores both here, because this call needs no login. LDAP is not supported. |
| `/access/login` | POST | HTTP, WEBSOCKET | authorization | ⚠️ Partial | LDAP is not supported. An unknown user gets the same error as a wrong password. Ten failures within five minutes block the user name or the address for that time with 429, also without `max_login_attempts`. An expired token in the request, or a proxy that is not trusted, gets 401. Moonraker ignores both here, because this call needs no login. |
| `/access/logout` | POST | HTTP, WEBSOCKET | authorization | ⚠️ Partial | Tokens from a login, one-time tokens, the API key and trusted addresses are checked. LDAP is not supported. A host name in `trusted_clients` is compared with the result of a reverse lookup through `getent`, which has a time limit. |
| `/access/oneshot_token` | GET | HTTP, WEBSOCKET | authorization | ⚠️ Partial | Tokens from a login, one-time tokens, the API key and trusted addresses are checked. LDAP is not supported. A host name in `trusted_clients` is compared with the result of a reverse lookup through `getent`, which has a time limit. |
| `/access/refresh_jwt` | POST | HTTP, WEBSOCKET | authorization | ⚠️ Partial | An expired token in the request, or a proxy that is not trusted, gets 401. Moonraker ignores both here, because this call needs no login. LDAP is not supported. |
| `/access/user` | GET, POST, DELETE | HTTP, WEBSOCKET | authorization | ⚠️ Partial | POST and DELETE need the API key or a trusted address. A user who only logged in gets 403, where Moonraker allows it. The name of a new user must not be empty or contain a dot. A name with a dot gets 400, because dots separate nested keys in phobos's database. Moonraker can store such names. phobos never changes a name. |
| `/access/user/password` | POST | HTTP, WEBSOCKET | authorization | ⚠️ Partial | Tokens from a login, one-time tokens, the API key and trusted addresses are checked. LDAP is not supported. A host name in `trusted_clients` is compared with the result of a reverse lookup through `getent`, which has a time limit. |
| `/access/users/list` | GET | HTTP, WEBSOCKET | authorization | ⚠️ Partial | This call needs the API key or a trusted address. A user who only logged in gets 403, where Moonraker allows it. |
| `/api/currentuser` | GET | HTTP | octoprint_compat | ✅ Full | No recorded behavior difference. |
| `/api/files/moonraker/(?P<relative_path>.+)` | POST | HTTP | octoprint_compat | ✅ Full | No recorded behavior difference. |
| `/api/job` | GET | HTTP | octoprint_compat | ✅ Full | No recorded behavior difference. |
| `/api/login` | POST | HTTP | octoprint_compat | ✅ Full | No recorded behavior difference. |
| `/api/printer` | GET | HTTP | octoprint_compat | ✅ Full | No recorded behavior difference. |
| `/api/printer/command` | POST | HTTP | octoprint_compat | ✅ Full | No recorded behavior difference. |
| `/api/printerprofiles` | GET | HTTP | octoprint_compat | ✅ Full | No recorded behavior difference. |
| `/api/server` | GET | HTTP | octoprint_compat | ✅ Full | No recorded behavior difference. |
| `/api/settings` | GET | HTTP | octoprint_compat | ✅ Full | No recorded behavior difference. |
| `/api/version` | GET | HTTP | octoprint_compat | ✅ Full | No recorded behavior difference. |
| `/connection/register_remote_method` | POST | WEBSOCKET | extensions | ⚠️ Partial | At most 256 agents, 256 methods and 32 waiting calls. Moonraker sets no limits. Agents register over a WebSocket or the local socket, and calls run in both directions. An agent can offer methods to Klipper and send events. When it disconnects, its methods are removed and callers that still wait for it get an error. |
| `/connection/send_event` | POST | WEBSOCKET | extensions | ⚠️ Partial | At most 256 agents, 256 methods and 32 waiting calls. Moonraker sets no limits. Agents register over a WebSocket or the local socket, and calls run in both directions. An agent can offer methods to Klipper and send events. When it disconnects, its methods are removed and callers that still wait for it get an error. |
| `/debug/database/item` | GET, POST, DELETE | HTTP, WEBSOCKET, INTERNAL | database | ⚠️ Partial | This call works only with `enable_database_debug: true` in `[database]`, and it needs the API key or a trusted address. The namespace `authorized_users` stays closed. Moonraker has this call only when it runs in debug mode, and then for every user. The key may be a string with dots or an array of strings. A dot inside an array element stays part of the name, and the answer repeats the key as it was sent. A key has at most 16 parts, none of them empty. Moonraker sets no limit on the number of parts. |
| `/debug/database/list` | GET | HTTP, WEBSOCKET, INTERNAL | database | ⚠️ Partial | This call works only with `enable_database_debug: true` in `[database]`, and it needs the API key or a trusted address. The namespace `authorized_users` stays closed. Moonraker has this call only when it runs in debug mode, and then for every user. |
| `/debug/database/table` | GET | HTTP, WEBSOCKET, INTERNAL | database | ⚠️ Partial | This call works only with `enable_database_debug: true` in `[database]`, and it needs the API key or a trusted address. The namespace `authorized_users` stays closed. Moonraker has this call only when it runs in debug mode, and then for every user. |
| `/debug/notifiers/test` | POST | HTTP, WEBSOCKET, INTERNAL | notifier | ⚠️ Partial | Lists the configured notifiers, but cannot send. A test fails with `AppriseNotAvailable`. Apprise and full Jinja2 templates are out of scope. |
| `/machine/device_power/device` | GET, POST | HTTP, WEBSOCKET, INTERNAL | power | ⚠️ Partial | All 14 device types of Moonraker work. Ten of them, which older versions only simulated, switch nothing until their section has `enable_native_driver: true`. See docs/POWER_BUTTONS.md for these types, for how the state is read, and for the limits of each device. |
| `/machine/device_power/devices` | GET | HTTP, WEBSOCKET, INTERNAL | power | ⚠️ Partial | All 14 device types of Moonraker work. Ten of them, which older versions only simulated, switch nothing until their section has `enable_native_driver: true`. See docs/POWER_BUTTONS.md for these types, for how the state is read, and for the limits of each device. |
| `/machine/device_power/off` | POST | HTTP, WEBSOCKET, INTERNAL | power | ⚠️ Partial | All 14 device types of Moonraker work. Ten of them, which older versions only simulated, switch nothing until their section has `enable_native_driver: true`. See docs/POWER_BUTTONS.md for these types, for how the state is read, and for the limits of each device. |
| `/machine/device_power/on` | POST | HTTP, WEBSOCKET, INTERNAL | power | ⚠️ Partial | All 14 device types of Moonraker work. Ten of them, which older versions only simulated, switch nothing until their section has `enable_native_driver: true`. See docs/POWER_BUTTONS.md for these types, for how the state is read, and for the limits of each device. |
| `/machine/device_power/status` | GET | HTTP, WEBSOCKET, INTERNAL | power | ⚠️ Partial | All 14 device types of Moonraker work. Ten of them, which older versions only simulated, switch nothing until their section has `enable_native_driver: true`. See docs/POWER_BUTTONS.md for these types, for how the state is read, and for the limits of each device. |
| `/machine/peripherals/canbus` | GET | HTTP, WEBSOCKET, INTERNAL | machine | ⚠️ Partial | Asks for Klipper and Katapult nodes without an id for two seconds. If the interface is not available, the answer is an empty list. Moonraker answers 500 then. |
| `/machine/peripherals/serial` | GET | HTTP, WEBSOCKET, INTERNAL | machine | ✅ Full | No recorded behavior difference. |
| `/machine/peripherals/usb` | GET | HTTP, WEBSOCKET, INTERNAL | machine | ✅ Full | Takes the names of vendors, products and classes from a cached `usb.ids` file, with built-in entries for OpenMoko and Klipper devices. The daemon downloads the file with a time and size limit, and uses it only when it is complete. |
| `/machine/peripherals/video` | GET | HTTP, WEBSOCKET, INTERNAL | machine | ⚠️ Partial | Lists the formats and the fixed resolutions of V4L2 devices, and the libcamera pipeline nodes. The libcamera nodes have no modes. |
| `/machine/proc_stats` | GET | HTTP, WEBSOCKET, INTERNAL | proc_stats | ⚠️ Partial | The field `throttled_state` is always null, because phobos does not read the Raspberry Pi firmware flags. |
| `/machine/reboot` | POST | HTTP, WEBSOCKET, INTERNAL | machine | ⚠️ Partial | Runs `sudo systemctl reboot` (or `sudo reboot` for `simple` and systems without `systemctl`), falling back to direct execution as root without `sudo`, and refuses inside containers. Moonraker's `systemd_dbus` tries D-Bus `logind` before falling back to the CLI. See docs/MACHINE.md. |
| `/machine/services/restart` | POST | HTTP, WEBSOCKET, INTERNAL | machine | ✅ Full | See machine.services.start. |
| `/machine/services/start` | POST | HTTP, WEBSOCKET, INTERNAL | machine | ✅ Full | Works only for allowed services and uses the configured provider. With systemd and supervisord, phobos polls the state of the services. The providers `simple` and `none` know only fixed names. See docs/MACHINE.md. |
| `/machine/services/stop` | POST | HTTP, WEBSOCKET, INTERNAL | machine | ✅ Full | See machine.services.start. |
| `/machine/shutdown` | POST | HTTP, WEBSOCKET, INTERNAL | machine | ⚠️ Partial | Runs `sudo systemctl <shutdown_action>` (or `sudo <shutdown_action>` for `simple` and systems without `systemctl`, defaulting to `poweroff`), falling back to direct execution as root without `sudo`, and refuses inside containers. Moonraker's `systemd_dbus` tries D-Bus `logind` before falling back to the CLI. See docs/MACHINE.md. |
| `/machine/sudo/info` | GET | HTTP, WEBSOCKET, INTERNAL | machine | ⚠️ Partial | The field `sudo_requested` is always false and `request_messages` is always empty, because no phobos component asks for the password. With `check_access`, the call needs the API key or a trusted address. A user who only logged in gets 403. |
| `/machine/sudo/password` | POST | HTTP, WEBSOCKET, INTERNAL | machine | ⚠️ Partial | This call needs the API key or a trusted address. A user who only logged in gets 403, where Moonraker allows it. |
| `/machine/system_info` | GET | HTTP, WEBSOCKET, INTERNAL | machine | ⚠️ Partial | Describes the host. The Python version fields are placeholders, because phobos does not run on Python. |
| `/machine/td1/data` | GET | HTTP, WEBSOCKET, INTERNAL | td1 | ✅ Full | Each device keeps its connection. phobos reads `errors.txt` from it, gives null until the first reading and scan times in UTC, and runs the exchange that changes the device's settings and restarts it. The timing was not checked on a real device. |
| `/machine/td1/reboot` | POST | HTTP, WEBSOCKET, INTERNAL | td1 | ✅ Full | Each device keeps its connection. phobos reads `errors.txt` from it, gives null until the first reading and scan times in UTC, and runs the exchange that changes the device's settings and restarts it. The timing was not checked on a real device. |
| `/machine/update/client` | POST | HTTP, WEBSOCKET, INTERNAL | update_manager | ✅ Full | No recorded behavior difference. |
| `/machine/update/full` | POST | HTTP, WEBSOCKET, INTERNAL | update_manager | ⚠️ Partial | Updates the configured Git, web and ZIP sources and restarts their services. The daemon cannot install packages. If a source needs that, the whole call is refused before it starts. The system packages are such a source, unless `[update_manager]` has `enable_system_updates: false`. See docs/UPDATES.md. |
| `/machine/update/klipper` | POST | HTTP, WEBSOCKET, INTERNAL | update_manager | ✅ Full | No recorded behavior difference. |
| `/machine/update/moonraker` | POST | HTTP, WEBSOCKET, INTERNAL | update_manager | ✅ Full | No recorded behavior difference. |
| `/machine/update/recover` | POST | HTTP, WEBSOCKET, INTERNAL | update_manager | ⚠️ Partial | With `hard`, phobos resets and cleans the existing repository. Moonraker clones it again. The parameter `update_deps` is accepted and ignored. |
| `/machine/update/refresh` | POST | HTTP, WEBSOCKET, INTERNAL | update_manager | ⚠️ Partial | See machine.update.status. |
| `/machine/update/rollback` | POST | HTTP, WEBSOCKET, INTERNAL | update_manager | ✅ Full | No recorded behavior difference. |
| `/machine/update/status` | GET | HTTP, WEBSOCKET, INTERNAL | update_manager | ⚠️ Partial | Combines what is installed with the cached state of the Git and release sources. The GitHub limits come from the last answer to a request for release data, and are null until there was one. For Git sources, `git_messages` and `corrupt` come from the record that Moonraker cached, never from the repository. So does `rollback_version`, until phobos has updated the source itself. |
| `/machine/update/system` | POST | HTTP, WEBSOCKET, INTERNAL | update_manager | ⚠️ Partial | Refused with the error `NoPackageProvider`, because the phobos daemon does not run a package manager. Only a program that embeds phobos can add the runner that this call needs. |
| `/machine/update/upgrade` | POST | HTTP, WEBSOCKET, INTERNAL | update_manager | ✅ Full | No recorded behavior difference. |
| `/machine/wled/off` | POST | HTTP, WEBSOCKET, INTERNAL | wled | ⚠️ Partial | If a strip with an HTTP address does not take the command, the answer is an error with the reason. Moonraker answers as if the strip had switched. |
| `/machine/wled/on` | POST | HTTP, WEBSOCKET, INTERNAL | wled | ⚠️ Partial | If a strip with an HTTP address does not take the command, the answer is an error with the reason. Moonraker answers as if the strip had switched. |
| `/machine/wled/status` | GET | HTTP, WEBSOCKET, INTERNAL | wled | ✅ Full | No recorded behavior difference. |
| `/machine/wled/strip` | GET, POST | HTTP, WEBSOCKET, INTERNAL | wled | ⚠️ Partial | If a strip with an HTTP address does not take the command, the answer is an error with the reason. Moonraker answers as if the strip had switched. |
| `/machine/wled/strips` | GET | HTTP, WEBSOCKET, INTERNAL | wled | ✅ Full | No recorded behavior difference. |
| `/machine/wled/toggle` | POST | HTTP, WEBSOCKET, INTERNAL | wled | ⚠️ Partial | If a strip with an HTTP address does not take the command, the answer is an error with the reason. Moonraker answers as if the strip had switched. |
| `/printer/firmware_restart` | POST | HTTP, WEBSOCKET, INTERNAL | klippy_apis | ✅ Full | No recorded behavior difference. |
| `/printer/print/cancel` | POST | HTTP, WEBSOCKET, INTERNAL | klippy_apis | ✅ Full | No recorded behavior difference. |
| `/printer/print/pause` | POST | HTTP, WEBSOCKET, INTERNAL | klippy_apis | ✅ Full | No recorded behavior difference. |
| `/printer/print/resume` | POST | HTTP, WEBSOCKET, INTERNAL | klippy_apis | ✅ Full | No recorded behavior difference. |
| `/printer/print/start` | POST | HTTP, WEBSOCKET, INTERNAL | klippy_apis | ✅ Full | No recorded behavior difference. |
| `/printer/restart` | POST | HTTP, WEBSOCKET, INTERNAL | klippy_apis | ✅ Full | No recorded behavior difference. |
| `/server/analysis/dump_config` | POST | HTTP, WEBSOCKET, INTERNAL | analysis | ⚠️ Partial | The estimator is off until the configuration enables it. phobos can then download a pinned version, write its configuration when Klipper is ready, and process files on upload or rescan. See docs/ANALYSIS.md for the setup and the limits. |
| `/server/analysis/estimate` | POST | HTTP, WEBSOCKET, INTERNAL | analysis | ⚠️ Partial | The estimator is off until the configuration enables it. phobos can then download a pinned version, write its configuration when Klipper is ready, and process files on upload or rescan. See docs/ANALYSIS.md for the setup and the limits. |
| `/server/analysis/process` | POST | HTTP, WEBSOCKET, INTERNAL | analysis | ⚠️ Partial | The estimator is off until the configuration enables it. phobos can then download a pinned version, write its configuration when Klipper is ready, and process files on upload or rescan. See docs/ANALYSIS.md for the setup and the limits. |
| `/server/analysis/status` | GET | HTTP, WEBSOCKET, INTERNAL | analysis | ⚠️ Partial | The estimator is off until the configuration enables it. phobos can then download a pinned version, write its configuration when Klipper is ready, and process files on upload or rescan. See docs/ANALYSIS.md for the setup and the limits. |
| `/server/announcements/dismiss` | POST | HTTP, WEBSOCKET, INTERNAL | announcements | ✅ Full | No recorded behavior difference. |
| `/server/announcements/feed` | POST, DELETE | HTTP, WEBSOCKET, INTERNAL | announcements | ✅ Full | No recorded behavior difference. |
| `/server/announcements/feeds` | GET | HTTP, WEBSOCKET, INTERNAL | announcements | ✅ Full | No recorded behavior difference. |
| `/server/announcements/list` | GET | HTTP, WEBSOCKET, INTERNAL | announcements | ✅ Full | No recorded behavior difference. |
| `/server/announcements/update` | POST | HTTP, WEBSOCKET, INTERNAL | announcements | ✅ Full | Loads the RSS feeds again. The requests are conditional, so an unchanged feed is not sent a second time. In development mode a feed is read from `<data_path>/development/announcements/<feed>.xml`. |
| `/server/config` | GET | HTTP, WEBSOCKET, INTERNAL | server | ⚠️ Partial | Passwords, tokens and keys are shown as `********`, also in `orig`. phobos finds them by the name of the option, and in URLs by their place. Moonraker shows the plain values. In a list with one entry per line, phobos also accepts commas between the entries. |
| `/server/connection/identify` | POST | WEBSOCKET | websockets | ⚠️ Partial | A connection that lost its user through a logout may identify again. Moonraker refuses that. In every other case both refuse a second call on the same connection. |
| `/server/database/backup` | POST, DELETE | HTTP, WEBSOCKET, INTERNAL | database | ⚠️ Partial | This call needs the API key or a trusted address. A user who only logged in gets 403, where Moonraker allows it. The name of an existing backup is refused, where Moonraker overwrites the file. After each backup only the 10 newest files are kept, and the answer names the deleted ones. See docs/BACKUP_RESTORE.md. |
| `/server/database/compact` | POST | HTTP, WEBSOCKET, INTERNAL | database | ⚠️ Partial | This call needs the API key or a trusted address. A user who only logged in gets 403, where Moonraker allows it. |
| `/server/database/item` | GET, POST, DELETE | HTTP, WEBSOCKET, INTERNAL | database | ⚠️ Partial | The key may be a string with dots or an array of strings. A dot inside an array element stays part of the name, and the answer repeats the key as it was sent. A key has at most 16 parts, none of them empty. Moonraker sets no limit on the number of parts. |
| `/server/database/list` | GET | HTTP, WEBSOCKET, INTERNAL | database | ✅ Full | No recorded behavior difference. |
| `/server/database/restore` | POST | HTTP, WEBSOCKET, INTERNAL | database | ⚠️ Partial | This call needs the API key or a trusted address. A user who only logged in gets 403, where Moonraker allows it. The current database is saved as a backup first. Moonraker restarts itself after a restore. phobos does not, so restart it before you use the restored users, webcams and job queue. See docs/BACKUP_RESTORE.md. |
| `/server/extensions/list` | GET | HTTP, WEBSOCKET, INTERNAL | extensions | ⚠️ Partial | At most 256 agents, 256 methods and 32 waiting calls. Moonraker sets no limits. Agents register over a WebSocket or the local socket, and calls run in both directions. An agent can offer methods to Klipper and send events. When it disconnects, its methods are removed and callers that still wait for it get an error. |
| `/server/extensions/request` | POST | HTTP, WEBSOCKET, INTERNAL | extensions | ⚠️ Partial | At most 256 agents, 256 methods and 32 waiting calls. Moonraker sets no limits. Agents register over a WebSocket or the local socket, and calls run in both directions. An agent can offer methods to Klipper and send events. When it disconnects, its methods are removed and callers that still wait for it get an error. |
| `/server/files/copy` | POST | HTTP, WEBSOCKET, INTERNAL | file_manager | ✅ Full | No recorded behavior difference. |
| `/server/files/delete_file` | DELETE | WEBSOCKET | file_manager | ✅ Full | No recorded behavior difference. |
| `/server/files/directory` | GET, POST, DELETE | HTTP, WEBSOCKET, INTERNAL | file_manager | ✅ Full | No recorded behavior difference. |
| `/server/files/list` | GET | HTTP, WEBSOCKET, INTERNAL | file_manager | ✅ Full | No recorded behavior difference. |
| `/server/files/metadata` | GET | HTTP, WEBSOCKET, INTERNAL | file_manager | ⚠️ Partial | Gives every slicer field that Moonraker gives, the start and end bytes, and the PNG or JPG thumbnails. phobos reads the first and the last 256 KiB of the file, and up to 1 MiB at the start if a thumbnail needs it. Moonraker reads 1 MiB at each end. QOI thumbnails are skipped, no 32x32 thumbnail is generated, and `file_processors` is always empty. See docs/FILE_MANAGEMENT.md. |
| `/server/files/metascan` | POST | HTTP, WEBSOCKET, INTERNAL | file_manager | ⚠️ Partial | See server.files.metadata. |
| `/server/files/move` | POST | HTTP, WEBSOCKET, INTERNAL | file_manager | ✅ Full | No recorded behavior difference. |
| `/server/files/roots` | GET | HTTP, WEBSOCKET, INTERNAL | file_manager | ✅ Full | No recorded behavior difference. |
| `/server/files/thumbnails` | GET | HTTP, WEBSOCKET, INTERNAL | file_manager | ⚠️ Partial | The PNG and JPG images in a G-code file are stored in a `.thumbs` folder next to it. The metadata and `thumbnail_path` name files under the `gcodes` root that clients can download. As in server.files.metadata, QOI thumbnails are skipped and no 32x32 thumbnail is generated. |
| `/server/files/zip` | POST | HTTP, WEBSOCKET, INTERNAL | file_manager | ⚠️ Partial | The archive is a ZIP32 file with DEFLATE or stored entries, and it appears only when it is complete. ZIP64 is refused. An archive can have at most 4096 files and 1 MiB of path names, and phobos examines at most 65536 directory entries for it. See docs/FILE_MANAGEMENT.md. |
| `/server/gcode_store` | GET | HTTP, WEBSOCKET, INTERNAL | data_store | ✅ Full | No recorded behavior difference. |
| `/server/history/job` | GET, DELETE | HTTP, WEBSOCKET, INTERNAL | history | ✅ Full | No recorded behavior difference. |
| `/server/history/list` | GET | HTTP, WEBSOCKET, INTERNAL | history | ✅ Full | No recorded behavior difference. |
| `/server/history/reset_totals` | POST | HTTP, WEBSOCKET, INTERNAL | history | ✅ Full | No recorded behavior difference. |
| `/server/history/totals` | GET | HTTP, WEBSOCKET, INTERNAL | history | ✅ Full | No recorded behavior difference. |
| `/server/info` | GET | HTTP, WEBSOCKET, INTERNAL | server | ⚠️ Partial | By default the answer names phobos as the software and 1.5.0 as the API version. Forge-X reports older values. A section for `ldap`, `simplyprint` or `zeroconf`, which phobos does not implement, or of an unknown type is listed in `failed_components` and `warnings`. So is an optional component with a bad option, and its endpoints answer 404. `warnings` holds the first 32 problems of the configuration and a broker that refuses the MQTT connection, and nothing else. |
| `/server/job_queue/job` | POST, DELETE | HTTP, WEBSOCKET, INTERNAL | job_queue | ✅ Full | No recorded behavior difference. |
| `/server/job_queue/jump` | POST | HTTP, WEBSOCKET, INTERNAL | job_queue | ✅ Full | No recorded behavior difference. |
| `/server/job_queue/pause` | POST | HTTP, WEBSOCKET, INTERNAL | job_queue | ✅ Full | No recorded behavior difference. |
| `/server/job_queue/start` | POST | HTTP, WEBSOCKET, INTERNAL | job_queue | ✅ Full | No recorded behavior difference. |
| `/server/job_queue/status` | GET | HTTP, WEBSOCKET, INTERNAL | job_queue | ✅ Full | No recorded behavior difference. |
| `/server/logs/rollover` | POST | HTTP, WEBSOCKET, INTERNAL | loghelper | ⚠️ Partial | Reports a failure for both applications, because phobos writes no log file and detects no Klipper service unit. |
| `/server/mqtt/publish` | POST | <dynamic> | mqtt | ⚠️ Partial | Supports MQTT 3.1, 3.1.1 and 5, TLS, reconnects, QoS acknowledgements, temporary subscriptions that are cleaned up, and Klippy status messages. An API request over MQTT runs only if the call needs no login. The templates for the credentials support a part of Jinja2, with limits. See docs/MQTT.md. |
| `/server/mqtt/subscribe` | POST | <dynamic> | mqtt | ⚠️ Partial | Supports MQTT 3.1, 3.1.1 and 5, TLS, reconnects, QoS acknowledgements, temporary subscriptions that are cleaned up, and Klippy status messages. An API request over MQTT runs only if the call needs no login. The templates for the credentials support a part of Jinja2, with limits. See docs/MQTT.md. |
| `/server/notifiers/list` | GET | HTTP, WEBSOCKET, INTERNAL | notifier | ⚠️ Partial | Lists the configured notifiers, but cannot send. A test fails with `AppriseNotAvailable`. Apprise and full Jinja2 templates are out of scope. |
| `/server/restart` | POST | HTTP, WEBSOCKET, INTERNAL | server | ⚠️ Partial | Refused with 409 during a print, also while it is paused, and with 503 while an update runs. Moonraker restarts in these cases. The process id stays the same after a restart. |
| `/server/sensors/info` | GET | HTTP, WEBSOCKET, INTERNAL | sensor | ⚠️ Partial | Loads the settings for parameters and history, replaces the readings with each message, samples and notifies every second, and records an error when MQTT disconnects. The templates support a part of Jinja2, with limits. |
| `/server/sensors/list` | GET | HTTP, WEBSOCKET, INTERNAL | sensor | ⚠️ Partial | Loads the settings for parameters and history, replaces the readings with each message, samples and notifies every second, and records an error when MQTT disconnects. The templates support a part of Jinja2, with limits. |
| `/server/sensors/measurements` | GET | HTTP, WEBSOCKET, INTERNAL | sensor | ⚠️ Partial | Loads the settings for parameters and history, replaces the readings with each message, samples and notifies every second, and records an error when MQTT disconnects. The templates support a part of Jinja2, with limits. |
| `/server/spoolman/proxy` | POST | HTTP, WEBSOCKET, INTERNAL | spoolman | ✅ Full | A request to Spoolman ends after ten seconds. The first response format passes on Spoolman's status and reason text. With `use_v2_response`, the text comes from the `message` field of its JSON. The text and the nesting depth of an answer are checked. A WebSocket to Spoolman shows whether it can be reached and whether a spool was deleted. |
| `/server/spoolman/spool_id` | GET, POST | HTTP, WEBSOCKET, INTERNAL | spoolman | ✅ Full | No recorded behavior difference. |
| `/server/spoolman/status` | GET | HTTP, WEBSOCKET, INTERNAL | spoolman | ✅ Full | Gives the connection state, the active spool and the filament use that is not reported yet. A failed report is kept and sent again at `sync_rate`, unless Spoolman may have counted it. After a reconnect, phobos checks that the active spool still exists. |
| `/server/temperature_store` | GET | HTTP, WEBSOCKET, INTERNAL | data_store | ⚠️ Partial | The store gets one sample per second. The samples that are due are added when a reading changes or the store is read. After the process was suspended for N seconds, N samples are added, where Moonraker's timer adds one. |
| `/server/webcams/item` | GET, POST, DELETE | HTTP, WEBSOCKET, INTERNAL | webcam | ⚠️ Partial | The rotation must be 0, 90, 180 or 270. Moonraker checks this only for a new webcam. phobos also checks it when an existing webcam is changed. |
| `/server/webcams/list` | GET | HTTP, WEBSOCKET, INTERNAL | webcam | ✅ Full | No recorded behavior difference. |
| `/server/webcams/test` | POST | HTTP, WEBSOCKET, INTERNAL | webcam | ✅ Full | Completes a relative URL with the public address of the host. A local web server that listens on all interfaces is asked over loopback. Only the snapshot URL is tested. The DNS lookup and the snapshot request may take two seconds each, and other requests do not wait for them. |
| `/server/websocket/id` | GET | WEBSOCKET | websockets | ✅ Full | No recorded behavior difference. |
| `/server/zeroconf/ssdp` | GET | HTTP | zeroconf | ⚠️ Partial | Always answers 404, because phobos does not advertise itself over SSDP or mDNS. |
| `<dynamic>` | <dynamic> | <dynamic> | application | ✅ Full | Dynamic endpoint registration: the function that Moonraker's components call to add a route. It is no endpoint of its own. |
| `<dynamic>` | GET, POST | HTTP, WEBSOCKET, INTERNAL | klippy_connection | ⚠️ Partial | Dynamic endpoint registration: Moonraker adds a route for each endpoint that Klipper names when it connects. phobos does the same for at most 128 of them, and has fixed routes for the usual ones, such as `/printer/info` and `/printer/objects/query`. Before Klipper connects, these answer 503, where Moonraker answers 404. `/printer/emergency_stop` accepts only POST, where Moonraker also accepts GET. |

_Endpoints: 59 full, 66 partial, 0 no-op, 0 missing._

Some routes are not in Moonraker's list of endpoints. They differ as follows:

- `/server/redirect` always answers 400. Moonraker redirects to the given URL if it matches `cors_domains`, or if that option is set and the URL has the address of a trusted client.
- PNG and JPG images below `/server/files/` need the same login as other files. Moonraker sends them without one.
- An uploaded `.ufp` file is stored as it is. Moonraker unpacks its G-code.
- `OPTIONS` answers 204 on every path. Moonraker does so only for known paths and allowed origins.

## JSON-RPC methods

| Method | Component | Status | Notes |
|---|---|---|---|
| `access.delete_user` | authorization | ⚠️ Partial | This call needs the API key or a trusted address. A user who only logged in gets 403, where Moonraker allows it. |
| `access.get_api_key` | authorization | ⚠️ Partial | This call needs the API key or a trusted address. A user who only logged in gets 403, where Moonraker allows it. |
| `access.get_user` | authorization | ⚠️ Partial | Tokens from a login, one-time tokens, the API key and trusted addresses are checked. LDAP is not supported. A host name in `trusted_clients` is compared with the result of a reverse lookup through `getent`, which has a time limit. |
| `access.info` | authorization | ⚠️ Partial | An expired token in the request, or a proxy that is not trusted, gets 401. Moonraker ignores both here, because this call needs no login. LDAP is not supported. |
| `access.login` | authorization | ⚠️ Partial | LDAP is not supported. An unknown user gets the same error as a wrong password. Ten failures within five minutes block the user name or the address for that time with 429, also without `max_login_attempts`. An expired token in the request, or a proxy that is not trusted, gets 401. Moonraker ignores both here, because this call needs no login. |
| `access.logout` | authorization | ⚠️ Partial | Tokens from a login, one-time tokens, the API key and trusted addresses are checked. LDAP is not supported. A host name in `trusted_clients` is compared with the result of a reverse lookup through `getent`, which has a time limit. |
| `access.oneshot_token` | authorization | ⚠️ Partial | Tokens from a login, one-time tokens, the API key and trusted addresses are checked. LDAP is not supported. A host name in `trusted_clients` is compared with the result of a reverse lookup through `getent`, which has a time limit. |
| `access.post_api_key` | authorization | ⚠️ Partial | This call needs the API key or a trusted address. A user who only logged in gets 403, where Moonraker allows it. |
| `access.post_user` | authorization | ⚠️ Partial | This call needs the API key or a trusted address. A user who only logged in gets 403, where Moonraker allows it. The name must not be empty or contain a dot. A name with a dot gets 400, because dots separate nested keys in phobos's database. Moonraker can store such names. phobos never changes a name. |
| `access.refresh_jwt` | authorization | ⚠️ Partial | An expired token in the request, or a proxy that is not trusted, gets 401. Moonraker ignores both here, because this call needs no login. LDAP is not supported. |
| `access.user.password` | authorization | ⚠️ Partial | Tokens from a login, one-time tokens, the API key and trusted addresses are checked. LDAP is not supported. A host name in `trusted_clients` is compared with the result of a reverse lookup through `getent`, which has a time limit. |
| `access.users.list` | authorization | ⚠️ Partial | This call needs the API key or a trusted address. A user who only logged in gets 403, where Moonraker allows it. |
| `connection.register_remote_method` | extensions | ⚠️ Partial | At most 256 agents, 256 methods and 32 waiting calls. Moonraker sets no limits. Agents register over a WebSocket or the local socket, and calls run in both directions. An agent can offer methods to Klipper and send events. When it disconnects, its methods are removed and callers that still wait for it get an error. |
| `connection.send_event` | extensions | ⚠️ Partial | At most 256 agents, 256 methods and 32 waiting calls. Moonraker sets no limits. Agents register over a WebSocket or the local socket, and calls run in both directions. An agent can offer methods to Klipper and send events. When it disconnects, its methods are removed and callers that still wait for it get an error. |
| `debug.database.delete_item` | database | ⚠️ Partial | This call works only with `enable_database_debug: true` in `[database]`, and it needs the API key or a trusted address. The namespace `authorized_users` stays closed. Moonraker has this call only when it runs in debug mode, and then for every user. The key may be a string with dots or an array of strings. A dot inside an array element stays part of the name, and the answer repeats the key as it was sent. A key has at most 16 parts, none of them empty. Moonraker sets no limit on the number of parts. |
| `debug.database.get_item` | database | ⚠️ Partial | This call works only with `enable_database_debug: true` in `[database]`, and it needs the API key or a trusted address. The namespace `authorized_users` stays closed. Moonraker has this call only when it runs in debug mode, and then for every user. The key may be a string with dots or an array of strings. A dot inside an array element stays part of the name, and the answer repeats the key as it was sent. A key has at most 16 parts, none of them empty. Moonraker sets no limit on the number of parts. |
| `debug.database.list` | database | ⚠️ Partial | This call works only with `enable_database_debug: true` in `[database]`, and it needs the API key or a trusted address. The namespace `authorized_users` stays closed. Moonraker has this call only when it runs in debug mode, and then for every user. |
| `debug.database.post_item` | database | ⚠️ Partial | This call works only with `enable_database_debug: true` in `[database]`, and it needs the API key or a trusted address. The namespace `authorized_users` stays closed. Moonraker has this call only when it runs in debug mode, and then for every user. The key may be a string with dots or an array of strings. A dot inside an array element stays part of the name, and the answer repeats the key as it was sent. A key has at most 16 parts, none of them empty. Moonraker sets no limit on the number of parts. |
| `debug.database.table` | database | ⚠️ Partial | This call works only with `enable_database_debug: true` in `[database]`, and it needs the API key or a trusted address. The namespace `authorized_users` stays closed. Moonraker has this call only when it runs in debug mode, and then for every user. |
| `debug.notifiers.test` | notifier | ⚠️ Partial | Lists the configured notifiers, but cannot send. A test fails with `AppriseNotAvailable`. Apprise and full Jinja2 templates are out of scope. |
| `machine.device_power.devices` | power | ⚠️ Partial | All 14 device types of Moonraker work. Ten of them, which older versions only simulated, switch nothing until their section has `enable_native_driver: true`. See docs/POWER_BUTTONS.md for these types, for how the state is read, and for the limits of each device. |
| `machine.device_power.get_device` | power | ⚠️ Partial | All 14 device types of Moonraker work. Ten of them, which older versions only simulated, switch nothing until their section has `enable_native_driver: true`. See docs/POWER_BUTTONS.md for these types, for how the state is read, and for the limits of each device. |
| `machine.device_power.off` | power | ⚠️ Partial | All 14 device types of Moonraker work. Ten of them, which older versions only simulated, switch nothing until their section has `enable_native_driver: true`. See docs/POWER_BUTTONS.md for these types, for how the state is read, and for the limits of each device. |
| `machine.device_power.on` | power | ⚠️ Partial | All 14 device types of Moonraker work. Ten of them, which older versions only simulated, switch nothing until their section has `enable_native_driver: true`. See docs/POWER_BUTTONS.md for these types, for how the state is read, and for the limits of each device. |
| `machine.device_power.post_device` | power | ⚠️ Partial | All 14 device types of Moonraker work. Ten of them, which older versions only simulated, switch nothing until their section has `enable_native_driver: true`. See docs/POWER_BUTTONS.md for these types, for how the state is read, and for the limits of each device. |
| `machine.device_power.status` | power | ⚠️ Partial | All 14 device types of Moonraker work. Ten of them, which older versions only simulated, switch nothing until their section has `enable_native_driver: true`. See docs/POWER_BUTTONS.md for these types, for how the state is read, and for the limits of each device. |
| `machine.peripherals.canbus` | machine | ⚠️ Partial | Asks for Klipper and Katapult nodes without an id for two seconds. If the interface is not available, the answer is an empty list. Moonraker answers 500 then. |
| `machine.peripherals.serial` | machine | ✅ Full | No recorded behavior difference. |
| `machine.peripherals.usb` | machine | ✅ Full | Takes the names of vendors, products and classes from a cached `usb.ids` file, with built-in entries for OpenMoko and Klipper devices. The daemon downloads the file with a time and size limit, and uses it only when it is complete. |
| `machine.peripherals.video` | machine | ⚠️ Partial | Lists the formats and the fixed resolutions of V4L2 devices, and the libcamera pipeline nodes. The libcamera nodes have no modes. |
| `machine.proc_stats` | proc_stats | ⚠️ Partial | The field `throttled_state` is always null, because phobos does not read the Raspberry Pi firmware flags. |
| `machine.reboot` | machine | ⚠️ Partial | Runs `sudo systemctl reboot` (or `sudo reboot` for `simple` and systems without `systemctl`), falling back to direct execution as root without `sudo`, and refuses inside containers. Moonraker's `systemd_dbus` tries D-Bus `logind` before falling back to the CLI. See docs/MACHINE.md. |
| `machine.services.restart` | machine | ✅ Full | See machine.services.start. |
| `machine.services.start` | machine | ✅ Full | Works only for allowed services and uses the configured provider. With systemd and supervisord, phobos polls the state of the services. The providers `simple` and `none` know only fixed names. See docs/MACHINE.md. |
| `machine.services.stop` | machine | ✅ Full | See machine.services.start. |
| `machine.shutdown` | machine | ⚠️ Partial | Runs `sudo systemctl <shutdown_action>` (or `sudo <shutdown_action>` for `simple` and systems without `systemctl`, defaulting to `poweroff`), falling back to direct execution as root without `sudo`, and refuses inside containers. Moonraker's `systemd_dbus` tries D-Bus `logind` before falling back to the CLI. See docs/MACHINE.md. |
| `machine.sudo.info` | machine | ⚠️ Partial | The field `sudo_requested` is always false and `request_messages` is always empty, because no phobos component asks for the password. With `check_access`, the call needs the API key or a trusted address. A user who only logged in gets 403. |
| `machine.sudo.password` | machine | ⚠️ Partial | This call needs the API key or a trusted address. A user who only logged in gets 403, where Moonraker allows it. |
| `machine.system_info` | machine | ⚠️ Partial | Describes the host. The Python version fields are placeholders, because phobos does not run on Python. |
| `machine.td1.data` | td1 | ✅ Full | Each device keeps its connection. phobos reads `errors.txt` from it, gives null until the first reading and scan times in UTC, and runs the exchange that changes the device's settings and restarts it. The timing was not checked on a real device. |
| `machine.td1.reboot` | td1 | ✅ Full | Each device keeps its connection. phobos reads `errors.txt` from it, gives null until the first reading and scan times in UTC, and runs the exchange that changes the device's settings and restarts it. The timing was not checked on a real device. |
| `machine.update.client` | update_manager | ✅ Full | No recorded behavior difference. |
| `machine.update.full` | update_manager | ⚠️ Partial | Updates the configured Git, web and ZIP sources and restarts their services. The daemon cannot install packages. If a source needs that, the whole call is refused before it starts. The system packages are such a source, unless `[update_manager]` has `enable_system_updates: false`. See docs/UPDATES.md. |
| `machine.update.klipper` | update_manager | ✅ Full | No recorded behavior difference. |
| `machine.update.moonraker` | update_manager | ✅ Full | No recorded behavior difference. |
| `machine.update.recover` | update_manager | ⚠️ Partial | With `hard`, phobos resets and cleans the existing repository. Moonraker clones it again. The parameter `update_deps` is accepted and ignored. |
| `machine.update.refresh` | update_manager | ⚠️ Partial | See machine.update.status. |
| `machine.update.rollback` | update_manager | ✅ Full | No recorded behavior difference. |
| `machine.update.status` | update_manager | ⚠️ Partial | Combines what is installed with the cached state of the Git and release sources. The GitHub limits come from the last answer to a request for release data, and are null until there was one. For Git sources, `git_messages` and `corrupt` come from the record that Moonraker cached, never from the repository. So does `rollback_version`, until phobos has updated the source itself. |
| `machine.update.system` | update_manager | ⚠️ Partial | Refused with the error `NoPackageProvider`, because the phobos daemon does not run a package manager. Only a program that embeds phobos can add the runner that this call needs. |
| `machine.update.upgrade` | update_manager | ✅ Full | No recorded behavior difference. |
| `machine.wled.get_strip` | wled | ✅ Full | No recorded behavior difference. |
| `machine.wled.off` | wled | ⚠️ Partial | If a strip with an HTTP address does not take the command, the answer is an error with the reason. Moonraker answers as if the strip had switched. |
| `machine.wled.on` | wled | ⚠️ Partial | If a strip with an HTTP address does not take the command, the answer is an error with the reason. Moonraker answers as if the strip had switched. |
| `machine.wled.post_strip` | wled | ⚠️ Partial | If a strip with an HTTP address does not take the command, the answer is an error with the reason. Moonraker answers as if the strip had switched. |
| `machine.wled.status` | wled | ✅ Full | No recorded behavior difference. |
| `machine.wled.strips` | wled | ✅ Full | No recorded behavior difference. |
| `machine.wled.toggle` | wled | ⚠️ Partial | If a strip with an HTTP address does not take the command, the answer is an error with the reason. Moonraker answers as if the strip had switched. |
| `printer.firmware_restart` | klippy_apis | ✅ Full | No recorded behavior difference. |
| `printer.print.cancel` | klippy_apis | ✅ Full | No recorded behavior difference. |
| `printer.print.pause` | klippy_apis | ✅ Full | No recorded behavior difference. |
| `printer.print.resume` | klippy_apis | ✅ Full | No recorded behavior difference. |
| `printer.print.start` | klippy_apis | ✅ Full | No recorded behavior difference. |
| `printer.restart` | klippy_apis | ✅ Full | No recorded behavior difference. |
| `server.analysis.dump_config` | analysis | ⚠️ Partial | The estimator is off until the configuration enables it. phobos can then download a pinned version, write its configuration when Klipper is ready, and process files on upload or rescan. See docs/ANALYSIS.md for the setup and the limits. |
| `server.analysis.estimate` | analysis | ⚠️ Partial | The estimator is off until the configuration enables it. phobos can then download a pinned version, write its configuration when Klipper is ready, and process files on upload or rescan. See docs/ANALYSIS.md for the setup and the limits. |
| `server.analysis.process` | analysis | ⚠️ Partial | The estimator is off until the configuration enables it. phobos can then download a pinned version, write its configuration when Klipper is ready, and process files on upload or rescan. See docs/ANALYSIS.md for the setup and the limits. |
| `server.analysis.status` | analysis | ⚠️ Partial | The estimator is off until the configuration enables it. phobos can then download a pinned version, write its configuration when Klipper is ready, and process files on upload or rescan. See docs/ANALYSIS.md for the setup and the limits. |
| `server.announcements.delete_feed` | announcements | ✅ Full | No recorded behavior difference. |
| `server.announcements.dismiss` | announcements | ✅ Full | No recorded behavior difference. |
| `server.announcements.feeds` | announcements | ✅ Full | No recorded behavior difference. |
| `server.announcements.list` | announcements | ✅ Full | No recorded behavior difference. |
| `server.announcements.post_feed` | announcements | ✅ Full | No recorded behavior difference. |
| `server.announcements.update` | announcements | ✅ Full | Loads the RSS feeds again. The requests are conditional, so an unchanged feed is not sent a second time. In development mode a feed is read from `<data_path>/development/announcements/<feed>.xml`. |
| `server.config` | server | ⚠️ Partial | Passwords, tokens and keys are shown as `********`, also in `orig`. phobos finds them by the name of the option, and in URLs by their place. Moonraker shows the plain values. In a list with one entry per line, phobos also accepts commas between the entries. |
| `server.connection.identify` | websockets | ⚠️ Partial | A connection that lost its user through a logout may identify again. Moonraker refuses that. In every other case both refuse a second call on the same connection. |
| `server.database.compact` | database | ⚠️ Partial | This call needs the API key or a trusted address. A user who only logged in gets 403, where Moonraker allows it. |
| `server.database.delete_backup` | database | ⚠️ Partial | This call needs the API key or a trusted address. A user who only logged in gets 403, where Moonraker allows it. |
| `server.database.delete_item` | database | ⚠️ Partial | The key may be a string with dots or an array of strings. A dot inside an array element stays part of the name, and the answer repeats the key as it was sent. A key has at most 16 parts, none of them empty. Moonraker sets no limit on the number of parts. |
| `server.database.get_item` | database | ⚠️ Partial | The key may be a string with dots or an array of strings. A dot inside an array element stays part of the name, and the answer repeats the key as it was sent. A key has at most 16 parts, none of them empty. Moonraker sets no limit on the number of parts. |
| `server.database.list` | database | ✅ Full | No recorded behavior difference. |
| `server.database.post_backup` | database | ⚠️ Partial | This call needs the API key or a trusted address. A user who only logged in gets 403, where Moonraker allows it. The name of an existing backup is refused, where Moonraker overwrites the file. After each backup only the 10 newest files are kept, and the answer names the deleted ones. See docs/BACKUP_RESTORE.md. |
| `server.database.post_item` | database | ⚠️ Partial | The key may be a string with dots or an array of strings. A dot inside an array element stays part of the name, and the answer repeats the key as it was sent. A key has at most 16 parts, none of them empty. Moonraker sets no limit on the number of parts. |
| `server.database.restore` | database | ⚠️ Partial | This call needs the API key or a trusted address. A user who only logged in gets 403, where Moonraker allows it. The current database is saved as a backup first. Moonraker restarts itself after a restore. phobos does not, so restart it before you use the restored users, webcams and job queue. See docs/BACKUP_RESTORE.md. |
| `server.extensions.list` | extensions | ⚠️ Partial | At most 256 agents, 256 methods and 32 waiting calls. Moonraker sets no limits. Agents register over a WebSocket or the local socket, and calls run in both directions. An agent can offer methods to Klipper and send events. When it disconnects, its methods are removed and callers that still wait for it get an error. |
| `server.extensions.request` | extensions | ⚠️ Partial | At most 256 agents, 256 methods and 32 waiting calls. Moonraker sets no limits. Agents register over a WebSocket or the local socket, and calls run in both directions. An agent can offer methods to Klipper and send events. When it disconnects, its methods are removed and callers that still wait for it get an error. |
| `server.files.copy` | file_manager | ✅ Full | No recorded behavior difference. |
| `server.files.delete_directory` | file_manager | ✅ Full | No recorded behavior difference. |
| `server.files.delete_file` | file_manager | ✅ Full | No recorded behavior difference. |
| `server.files.get_directory` | file_manager | ✅ Full | No recorded behavior difference. |
| `server.files.list` | file_manager | ✅ Full | No recorded behavior difference. |
| `server.files.metadata` | file_manager | ⚠️ Partial | Gives every slicer field that Moonraker gives, the start and end bytes, and the PNG or JPG thumbnails. phobos reads the first and the last 256 KiB of the file, and up to 1 MiB at the start if a thumbnail needs it. Moonraker reads 1 MiB at each end. QOI thumbnails are skipped, no 32x32 thumbnail is generated, and `file_processors` is always empty. See docs/FILE_MANAGEMENT.md. |
| `server.files.metascan` | file_manager | ⚠️ Partial | See server.files.metadata. |
| `server.files.move` | file_manager | ✅ Full | No recorded behavior difference. |
| `server.files.post_directory` | file_manager | ✅ Full | No recorded behavior difference. |
| `server.files.roots` | file_manager | ✅ Full | No recorded behavior difference. |
| `server.files.thumbnails` | file_manager | ⚠️ Partial | The PNG and JPG images in a G-code file are stored in a `.thumbs` folder next to it. The metadata and `thumbnail_path` name files under the `gcodes` root that clients can download. As in server.files.metadata, QOI thumbnails are skipped and no 32x32 thumbnail is generated. |
| `server.files.zip` | file_manager | ⚠️ Partial | The archive is a ZIP32 file with DEFLATE or stored entries, and it appears only when it is complete. ZIP64 is refused. An archive can have at most 4096 files and 1 MiB of path names, and phobos examines at most 65536 directory entries for it. See docs/FILE_MANAGEMENT.md. |
| `server.gcode_store` | data_store | ✅ Full | No recorded behavior difference. |
| `server.history.delete_job` | history | ✅ Full | No recorded behavior difference. |
| `server.history.get_job` | history | ✅ Full | No recorded behavior difference. |
| `server.history.list` | history | ✅ Full | No recorded behavior difference. |
| `server.history.reset_totals` | history | ✅ Full | No recorded behavior difference. |
| `server.history.totals` | history | ✅ Full | No recorded behavior difference. |
| `server.info` | server | ⚠️ Partial | By default the answer names phobos as the software and 1.5.0 as the API version. Forge-X reports older values. A section for `ldap`, `simplyprint` or `zeroconf`, which phobos does not implement, or of an unknown type is listed in `failed_components` and `warnings`. So is an optional component with a bad option, and its endpoints answer 404. `warnings` holds the first 32 problems of the configuration and a broker that refuses the MQTT connection, and nothing else. |
| `server.job_queue.delete_job` | job_queue | ✅ Full | No recorded behavior difference. |
| `server.job_queue.jump` | job_queue | ✅ Full | No recorded behavior difference. |
| `server.job_queue.pause` | job_queue | ✅ Full | No recorded behavior difference. |
| `server.job_queue.post_job` | job_queue | ✅ Full | No recorded behavior difference. |
| `server.job_queue.start` | job_queue | ✅ Full | No recorded behavior difference. |
| `server.job_queue.status` | job_queue | ✅ Full | No recorded behavior difference. |
| `server.logs.rollover` | loghelper | ⚠️ Partial | Reports a failure for both applications, because phobos writes no log file and detects no Klipper service unit. |
| `server.mqtt.publish` | mqtt | ⚠️ Partial | Supports MQTT 3.1, 3.1.1 and 5, TLS, reconnects, QoS acknowledgements, temporary subscriptions that are cleaned up, and Klippy status messages. An API request over MQTT runs only if the call needs no login. The templates for the credentials support a part of Jinja2, with limits. See docs/MQTT.md. |
| `server.mqtt.subscribe` | mqtt | ⚠️ Partial | Supports MQTT 3.1, 3.1.1 and 5, TLS, reconnects, QoS acknowledgements, temporary subscriptions that are cleaned up, and Klippy status messages. An API request over MQTT runs only if the call needs no login. The templates for the credentials support a part of Jinja2, with limits. See docs/MQTT.md. |
| `server.notifiers.list` | notifier | ⚠️ Partial | Lists the configured notifiers, but cannot send. A test fails with `AppriseNotAvailable`. Apprise and full Jinja2 templates are out of scope. |
| `server.restart` | server | ⚠️ Partial | Refused with 409 during a print, also while it is paused, and with 503 while an update runs. Moonraker restarts in these cases. The process id stays the same after a restart. |
| `server.sensors.info` | sensor | ⚠️ Partial | Loads the settings for parameters and history, replaces the readings with each message, samples and notifies every second, and records an error when MQTT disconnects. The templates support a part of Jinja2, with limits. |
| `server.sensors.list` | sensor | ⚠️ Partial | Loads the settings for parameters and history, replaces the readings with each message, samples and notifies every second, and records an error when MQTT disconnects. The templates support a part of Jinja2, with limits. |
| `server.sensors.measurements` | sensor | ⚠️ Partial | Loads the settings for parameters and history, replaces the readings with each message, samples and notifies every second, and records an error when MQTT disconnects. The templates support a part of Jinja2, with limits. |
| `server.spoolman.get_spool_id` | spoolman | ✅ Full | No recorded behavior difference. |
| `server.spoolman.post_spool_id` | spoolman | ✅ Full | No recorded behavior difference. |
| `server.spoolman.proxy` | spoolman | ✅ Full | A request to Spoolman ends after ten seconds. The first response format passes on Spoolman's status and reason text. With `use_v2_response`, the text comes from the `message` field of its JSON. The text and the nesting depth of an answer are checked. A WebSocket to Spoolman shows whether it can be reached and whether a spool was deleted. |
| `server.spoolman.status` | spoolman | ✅ Full | Gives the connection state, the active spool and the filament use that is not reported yet. A failed report is kept and sent again at `sync_rate`, unless Spoolman may have counted it. After a reconnect, phobos checks that the active spool still exists. |
| `server.temperature_store` | data_store | ⚠️ Partial | The store gets one sample per second. The samples that are due are added when a reading changes or the store is read. After the process was suspended for N seconds, N samples are added, where Moonraker's timer adds one. |
| `server.webcams.delete_item` | webcam | ✅ Full | No recorded behavior difference. |
| `server.webcams.get_item` | webcam | ✅ Full | No recorded behavior difference. |
| `server.webcams.list` | webcam | ✅ Full | No recorded behavior difference. |
| `server.webcams.post_item` | webcam | ⚠️ Partial | The rotation must be 0, 90, 180 or 270. Moonraker checks this only for a new webcam. phobos also checks it when an existing webcam is changed. |
| `server.webcams.test` | webcam | ✅ Full | Completes a relative URL with the public address of the host. A local web server that listens on all interfaces is asked over loopback. Only the snapshot URL is tested. The DNS lookup and the snapshot request may take two seconds each, and other requests do not wait for them. |
| `server.websocket.id` | websockets | ✅ Full | No recorded behavior difference. |

## Notifications

| Notification | Component | Status | Notes |
|---|---|---|---|
| `notify_active_spool_set` | spoolman | ✅ Full | No recorded behavior difference. |
| `notify_agent_event` | extensions | ✅ Full | Sent to the other connections when an agent connects, disconnects or sends an event of its own. |
| `notify_announcement_dismissed` | announcements | ✅ Full | Sent 50 ms after an announcement was dismissed. |
| `notify_announcement_update` | announcements | ✅ Full | Sent 50 ms after a request that updated the announcements. |
| `notify_announcement_wake` | announcements | ✅ Full | No recorded behavior difference. |
| `notify_button_event` | button | ✅ Full | Sent when the template of a GPIO button asks for it, at most once per run. It has the button's name, the fields of the event and the extra value. |
| `notify_cpu_throttled` | proc_stats | ❌ Missing | Never sent, because phobos does not read the Raspberry Pi firmware flags. See machine.proc_stats. |
| `notify_filelist_changed` | file_manager | ✅ Full | No recorded behavior difference. |
| `notify_gcode_response` | server | ✅ Full | No recorded behavior difference. |
| `notify_history_changed` | history | ✅ Full | No recorded behavior difference. |
| `notify_job_queue_changed` | job_queue | ✅ Full | No recorded behavior difference. |
| `notify_klippy_disconnected` | server | ✅ Full | No recorded behavior difference. |
| `notify_klippy_ready` | server | ✅ Full | No recorded behavior difference. |
| `notify_klippy_shutdown` | server | ✅ Full | No recorded behavior difference. |
| `notify_power_changed` | power | ✅ Full | No recorded behavior difference. |
| `notify_proc_stat_update` | proc_stats | ✅ Full | No recorded behavior difference. |
| `notify_sensor_update` | sensor | ✅ Full | No recorded behavior difference. |
| `notify_service_state_changed` | machine | ✅ Full | Sent after a service call succeeded, and when phobos finds a change while it polls the provider. |
| `notify_spoolman_status_changed` | spoolman | ✅ Full | No recorded behavior difference. |
| `notify_status_update` | common | ✅ Full | No recorded behavior difference. |
| `notify_sudo_alert` | machine | ❌ Missing | Never sent. Moonraker sends it when the check of its systemd installation needs the sudo password. phobos has no such check. |
| `notify_update_refreshed` | update_manager | ✅ Full | No recorded behavior difference. |
| `notify_update_response` | update_manager | ✅ Full | No recorded behavior difference. |
| `notify_user_created` | authorization | ⚠️ Partial | Sent before the answer to the request. Moonraker sends it 5 ms after. |
| `notify_user_deleted` | authorization | ⚠️ Partial | Sent before the answer to the request. Moonraker sends it 5 ms after. |
| `notify_user_logged_out` | authorization | ⚠️ Partial | Sent before the answer to the request. Moonraker sends it 5 ms after. |
| `notify_webcams_changed` | webcam | ✅ Full | No recorded behavior difference. |

## phobos methods/notifications beyond the static baseline

phobos registers these names, and the lists of the static baseline do not have them. Most belong to Moonraker functions that are registered as remote methods, or that Klipper registers at run time (is_remote). Names that exist only in phobos are marked "phobos-internal shim".

| JSON-RPC method | Classification |
|---|---|
| `machine.timelapse.get_settings` | Forge-X timelapse extension |
| `machine.timelapse.lastframeinfo` | Forge-X timelapse extension |
| `machine.timelapse.post_settings` | Forge-X timelapse extension |
| `machine.timelapse.render` | Forge-X timelapse extension |
| `machine.timelapse.saveframes` | Forge-X timelapse extension |
| `notify` | Klipper remote method (also exposed as JSON-RPC) |
| `paneldue_beep` | Klipper remote method (clients cannot call it) |
| `pause_job_queue` | Klipper remote method (also exposed as JSON-RPC) |
| `printer.emergency_stop` | Klipper-proxied (is_remote) endpoint. Over HTTP it accepts only POST, where Moonraker also accepts GET. |
| `printer.gcode.help` | Klipper-proxied (is_remote) endpoint |
| `printer.gcode.script` | Klipper-proxied (is_remote) endpoint |
| `printer.info` | Klipper-proxied (is_remote) endpoint |
| `printer.objects.list` | Klipper-proxied (is_remote) endpoint |
| `printer.objects.query` | Klipper-proxied (is_remote) endpoint |
| `printer.objects.subscribe` | Klipper-proxied (is_remote) endpoint |
| `printer.query_endstops.status` | Klipper-proxied (is_remote) endpoint |
| `server.mqtt.publish_mqtt_topic` | Klipper remote method (also exposed as JSON-RPC) |
| `set_device_power` | Klipper remote method (clients cannot call it) |
| `set_wled` | Klipper remote method (also exposed as JSON-RPC) |
| `set_wled_state` | Klipper remote method (also exposed as JSON-RPC) |
| `spoolman_set_active_spool` | Klipper remote method (also exposed as JSON-RPC) |
| `start_job_queue` | Klipper remote method (also exposed as JSON-RPC) |

| Notification | Classification |
|---|---|
| `notify_timelapse_event` | Forge-X timelapse extension |

## Klipper→Moonraker remote methods

| Remote method | Component | Status | Notes |
|---|---|---|---|
| `<dynamic>` | server | ✅ Full | No recorded behavior difference. |
| `notify` | notifier | ⚠️ Partial | Finds the configured notifier by its name and then fails with `AppriseNotAvailable`. Sending through Apprise is out of scope. |
| `paneldue_beep` | paneldue | ✅ Full | Passes the beep on to the PanelDue at the configured serial port. |
| `pause_job_queue` | job_queue | ✅ Full | No recorded behavior difference. |
| `process_gcode_response` | klippy_connection | ✅ Full | No recorded behavior difference. |
| `process_status_update` | klippy_connection | ✅ Full | No recorded behavior difference. |
| `publish_mqtt_topic` | mqtt | ✅ Full | No recorded behavior difference. |
| `reboot_machine` | machine | ✅ Full | Invokes machine.reboot. |
| `set_device_power` | power | ✅ Full | Accepts `force`, which also switches a device that is locked during a print. The public calls cannot do that. If a call fails, the error names the state it tried to set, also for `toggle`. |
| `set_wled` | wled | ✅ Full | No recorded behavior difference. |
| `set_wled_state` | wled | ✅ Full | No recorded behavior difference. |
| `shutdown_machine` | machine | ✅ Full | Invokes machine.shutdown. |
| `spoolman_set_active_spool` | spoolman | ✅ Full | No recorded behavior difference. |
| `start_job_queue` | job_queue | ✅ Full | No recorded behavior difference. |

