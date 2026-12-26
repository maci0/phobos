# Power and GPIO buttons

`[power <name>]` configures switchable devices (smart plugs, GPIO relays, Klipper outputs); `[button <name>]` configures GPIO buttons and press/release actions.

**Verify target, `initial_state`, timers, bound services, and queue options before enabling** — `initial_state` can switch real hardware immediately at startup.

## Turning on a device

The types below report `error` and refuse to switch unless `enable_native_driver: true` is set (versions <=v0.10.0 only simulated them; add this option when upgrading). `gpio`, `http`, `tasmota`, `shelly`, and sections defining their own URLs work without it (missing direction URL disables that direction).

Example (driver off):

```ini
[power desk_light]
type: homeassistant
address: automation.local
port: 8123
device: switch.desk_light
token: {secrets.homeassistant.token}
enable_native_driver: false
```

| Native type | Main configuration |
| --- | --- |
| `tplink_smartplug` | `address`, optional `port` (9999), child `output_id`, countdown `timer` |
| `homeseer` | `address`, `device`, `user`, `password` |
| `homeassistant` | `address`, `device`, `token`, optional `domain` (`switch`), `status_delay` |
| `loxonev1` | `address`, `output_id`, `user`, `password` |
| `smartthings` | `address`, `device`, `token` (HTTPS default) |
| `hue` | `address`, `user`, `device_id`, `device_type` (`light` or `group`) |
| `klipper_device` | `object_name` (`output_pin` or `gcode_macro` with `value`) |
| `rf` | `pin`, binary `on_code`/`off_code` (<=24 bits) |
| `uhubctl` | `location`, optional `port`, installed `uhubctl` with hub access |
| `mqtt` | `command_topic`, `command_payload`, `state_topic`, optional `state_response_template`, `query_topic`, `query_payload`, `query_after_command`, `retain_command_state`, `qos`, `state_timeout` |

Invalid `[power]`/`[button]` sections log a warning (naming the option) in log and `server.info` and are skipped. Exception (matching Moonraker): missing or unknown `type` in any `[power]` section disables all power devices. `type: mqtt` requires `[mqtt]`.

## How phobos learns the state

- HTTP, TP-Link, uhubctl: polled on demand and every `poll_interval` seconds (>=1).
- Klipper: subscribes to configured object's `value`.
- MQTT: subscribes to `state_topic` and waits boundedly for command replies (use retained state or `query_topic` for immediate state on connect). Initial Klipper/MQTT commands wait for connection; disconnect invalidates known state.
- `gpio`/`rf`: Linux sysfs global line numbering; accepts `gpioN`, line number, or `gpiochip0/gpioN` (other chips refused). RF reports last sent state only (no confirmation); verify timing/electrical behavior on hardware.

MQTT switch example (plain `on`/`off`, requires broker; set real topics before enabling):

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

## What switches a device

### Options

`off_when_shutdown`, `off_when_shutdown_delay`, `on_when_job_queued`, `bound_services`, `restart_klipper_when_powered`, `restart_delay`, `restrict_action_processing`, `locked_while_printing`, `timer` (legacy aliases `bound_service`, `on_when_upload_queued` supported). `locked_while_printing` rejects switch requests during prints.

Bound service names strip trailing `.service`, deduplicate per change, and validate before initial power states (invalid names log without stopping startup).

### At startup

GPIO/RF switch immediately to `initial_state` (default `off`). Network/Klipper/MQTT report `init` until first state arrives (retrying every 5 s), then apply `initial_state` unless superseded by a request, queued job, or shutdown rule. Klipper devices reapply `initial_state` on every Klippy ready. Configured `initial_state` runs bound services even if already in that state; passively learning initial state never runs service actions.

### Timers

- GPIO/RF/Klipper: `timer` auto-offs after turning on.
- Shelly/Tasmota/TP-Link: delays an off command natively; blank/0 disables timer (Moonraker sends 0). Non-decimal `timer` (or non-integer for TP-Link) skips the device with a warning.
- Failed scheduled actions retry after 5 s; requesting the current state does not restart timers or rerun bound services.

### Requests

Reads current state before resolving toggle or `locked_while_printing`. Internal-only `set_device_power(device, state, force)` bypasses print lock (public endpoints cannot). Single-device failures report attempted state and a safe error name. External state changes broadcast notifications and (if `restrict_action_processing: false`) trigger bound services/restarts. `klipper_device` commands wait <=1 s for object value update.

## HTTP devices and their templates

`on_url`, `off_url`, `status_url`, `user`, `password`, and `token` are templates with `secrets` access. `http` devices send Basic auth when both `user` and `password` are set.

`request_template` / `response_template` (must yield case/space-insensitive `on` or `off`) expose:
- `command`, `urls`, `async_sleep(seconds)`
- `http_request`: `send(method, url, body, headers)` (list/object body sent as JSON), `last_response`, `set_method`, `set_url`, `set_body`, `add_header`, `set_headers`, `reset`
- Response object: `json()`, `text`, `content`, `status_code`, `url`, `has_error()`, `raise_for_status()` (omits Moonraker's `headers`/`final_url`; the 3 methods always read the latest response even on saved older response objects, while fields keep older values).

Failed HTTP calls do not abort `request_template`; device fails if the final response errored.

### Retries and limits

On/off and template requests: <=3 attempts, 1 s apart, 20 s/attempt, <=4,096 B response, <=64 KiB combined template settings+responses. Plain status polls send once.

After timeout, disconnect, truncation, or 5xx, non-idempotent methods (e.g. POST/PATCH) do not retry (at-most-once); GET/HEAD/PUT/DELETE/OPTIONS/TRACE retry. All methods retry on 4xx or refused connection.

## Buttons

`[button <name>]` requires `pin` and >=1 of `on_press`/`on_release`; invalid options or unavailable GPIO lines log and skip.

`pin`: `gpiochipN/gpioN`, `gpioN`, or line number; prefix `!` inverts, `^`/`~` sets pull bias. `minimum_event_time` defaults to 0; `debounce_period` defaults to 0.05 s (min 0.01 s). Edges read via Linux GPIO char device ABI v1 over `std.Io`.

### Button templates

Expose:
- `event.{elapsed_time, received_time, render_time, pressed}`
- `user_data` (persists across events, not restarts; `user_data.__setitem__(key, value)`, <=64 KiB total)
- `call_method(name, **params)` (internal API)
- `send_notification(aux)` (emits `notify_button_event` with name, type, event fields, `aux`; <=1 per run)

Bounces and presses shorter than `minimum_event_time` are ignored. One button's templates serialize (<=8 queued) without blocking other buttons.

Unlike Moonraker, a template referencing `printer.emergency_stop` literally starts immediately (bypassing earlier queued templates, seeing current `user_data`); its other `call_method` calls still queue and drop if 9 earlier events are pending. Dynamically built names (`'printer.' ~ x`) are not recognized.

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

## The template engine

Shared across power, buttons, and sensors: statements, expressions, `do`, object `get`, internal calls, preserving sensor-template compatibility. Limits per run: 64 KiB eval memory, 64 KiB output, 10,000 steps. Full Jinja2 out of scope; syntax in [MQTT.md](MQTT.md#template-expressions).

## What was tested

Daemon starts power timers and button readers; tests use manual clocks, local HTTP servers, fake event files, and temp GPIO dirs. Shutdown cancels and joins workers before freeing resources. Physical GPIO pins are untested.
