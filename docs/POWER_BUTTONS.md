# Power and GPIO buttons

## Upgrading from v0.10.0

Previously simulated devices require `enable_native_driver: true` (else report `error` and reject switching). Explicit HTTP URLs continue using the URL adapter; missing output URL cannot switch. GPIO, generic HTTP, Tasmota, and Shelly keep existing activation.

Invalid `[power]`/`[button]` sections skip with warnings in log and `server.info`. A `[power]` section with missing/unsupported `type` disables all power devices (Moonraker parity); `type: mqtt` requires `[mqtt]`. **Review target, `initial_state`, timers, bound services, and queue hooks before enabling** (initial states can switch hardware at startup).

```ini
[power desk_light]
type: homeassistant
address: automation.local
port: 8123
device: switch.desk_light
token: {secrets.homeassistant.token}
enable_native_driver: false
```

| Native type | Key options |
| --- | --- |
| `tplink_smartplug` | `address`, `port` (9999), `output_id`, `timer` |
| `homeseer` | `address`, `device`, `user`, `password` |
| `homeassistant` | `address`, `device`, `token`, `domain` (switch), `status_delay` |
| `loxonev1` | `address`, `output_id`, `user`, `password` |
| `smartthings` | `address`, `device`, `token` (HTTPS default) |
| `hue` | `address`, `user`, `device_id`, `device_type` (`light`/`group`) |
| `klipper_device` | `object_name` (`output_pin` or `gcode_macro` with `value`) |
| `rf` | `pin`, binary `on_code`/`off_code` (≤24 bits) |
| `uhubctl` | `location`, `port`, installed `uhubctl` |
| `mqtt` | `command_topic`, `command_payload`, `state_topic`, `state_response_template`, `query_topic`, `query_payload`, `query_after_command`, `retain_command_state`, `qos`, `state_timeout` |

HTTP/TP-Link/uhubctl accept `poll_interval` (≥1 s). Klippy devices subscribe to object `value`; MQTT keeps state subscription + bounded reply wait (disconnects invalidate cache). `gpio`/`rf` use sysfs GPIO (`gpioN`, line number, or `gpiochip0/gpioN`; other chips rejected). RF reports last transmitted state only.

```ini
[power lamp]
type: mqtt
enable_native_driver: false
command_topic: lamp/set
command_payload: {command}
state_topic: lamp/state
state_response_template: {payload|lower}
state_timeout: 2
```

## Shared behavior

Options: `off_when_shutdown`, `off_when_shutdown_delay`, `on_when_job_queued`, `bound_services`, `restart_klipper_when_powered`, `restart_delay`, `restrict_action_processing`, `timer` (deprecated `bound_service`, `on_when_upload_queued` accepted). Trailing `.service` stripped; duplicates run once per transition. Bindings validate before initial power states (invalid logs; server continues).

GPIO/RF switch to `initial_state` (default off) at startup. Network/Klipper/MQTT report `init` until first state (5 s retries), then apply `initial_state` unless acted on first (Klipper reapplies on every ready). Bound services run for configured `initial_state` even if matching, never on learning first state. Failed scheduled actions retry after 5 s. Timers: GPIO/RF/Klippy turn off; Shelly/Tasmota/TP-Link delay off via protocol (blank/0 = no timer; invalid decimal/int skips device with warning). Repeated same-state requests do not reset timer or repeat services.

Status refresh precedes toggle resolution and printing lock. External changes notify clients and run bound services/restarts when `restrict_action_processing` is false. Internal `set_device_power` accepts `force`; public endpoints cannot bypass printing lock.

`on_url`, `off_url`, `status_url`, `user`, `password`, `token` render templates with `secrets` (`http` sends Basic auth when both `user` and `password` set). `klipper_device` commands wait ≤1 s for confirmation.

Generic HTTP `request_template`/`response_template` context: `command`, `urls`, `http_request` (`send`, `last_response`, `set_method`, `set_url`, `set_body`, `add_header`, `set_headers`, `reset`), `async_sleep(seconds)`. `send` supports `method`, `url`, `body`, `headers` overrides (list/object → JSON). Responses expose `json()`, `text`, `content`, `status_code`, `url`, `has_error()`, `raise_for_status()` (no `headers`/`final_url`; methods read latest response, fields keep theirs). Failed request does not abort template; device fails if final response is an error. Limits: 3 attempts (1 s pause), 20 s/attempt, 4,096 B response, 64 KiB template state. Non-idempotent methods (POST/PATCH) are never retried on ambiguous failure (timeout/drop/truncation); idempotent methods (GET/HEAD/PUT/DELETE/OPTIONS/TRACE) and 4xx/connect-refusal always retry. Status queries without template run once per poll. Response template must render `on`/`off` (case-insensitive, stripped).

`[button <name>]` requires `pin` and `on_press` and/or `on_release` (invalid/unavailable skips with warning). `minimum_event_time` defaults 0; `debounce_period` defaults 0.05 s (≥0.01 s). Pins: `gpiochipN/gpioN`, `gpioN`, or line number, plus `!` (invert), `^`/`~` (pull bias). Uses Linux GPIO chardev edge ABI v1 via `std.Io`.

Button templates receive `event.{elapsed_time,received_time,render_time,pressed}`, persistent `user_data` (64 KiB cap via `__setitem__`), `call_method(name, **params)`, and `send_notification(aux)` (emits `notify_button_event` once per render). Bounces and sub-`minimum_event_time` events skip. Per-button templates serialize (queue ≤8); other buttons proceed independently. Templates naming `printer.emergency_stop` bypass the queue and run immediately (sees stored `user_data`; dynamic names like `'printer.' ~ x` are not recognized); other calls drop when 9 prior events are unfinished.

```mermaid
flowchart TD
    Edge[GPIO edge] --> Candidate[Update candidate state]
    Candidate --> Window{Debounce deadline set?}
    Window -->|no| Deadline[Set deadline from first edge]
    Window -->|yes| Wait[Keep existing deadline]
    Deadline --> Tick[Timer reaches deadline]
    Wait --> Tick
    Tick --> Changed{Candidate differs from stable state?}
    Changed -->|no| Discard[Discard bounce]
    Changed -->|yes| Stable[Commit stable state and elapsed time]
    Stable --> Minimum{Minimum time met and template configured?}
    Minimum -->|yes| Render[Render action template]
    Minimum -->|no| Skip[Skip action]
```

Shared template engine supports statements, expressions, `do`, `get`, native callbacks (64 KiB eval, 64 KiB output, 10,000 steps; full Jinja2 out of scope). Daemon starts timers/button readers; tests use synchronous ticks, local HTTP, fake event files, temp GPIO roots. Physical GPIO remains unverified.
