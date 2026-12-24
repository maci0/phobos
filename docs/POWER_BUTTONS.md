# Power and GPIO buttons

## Upgrading from v0.10.0

Previously simulated devices require `enable_native_driver: true` in each
power section. Until activated, they report `error` and reject switching.
Explicit HTTP URLs continue to use the URL adapter. A missing output URL
cannot perform a switch. GPIO, generic HTTP, Tasmota and Shelly keep their
existing activation behavior.

An invalid `[power]` or `[button]` section is skipped, with a warning in the log
and in `server.info` that names the option; the server and the other sections
keep working. As in Moonraker, a `[power]` section with a missing or unsupported
`type` turns off all power devices, and `type: mqtt` needs an `[mqtt]` section.

**Review the target, initial state, timers, bound services and queue hooks
before activating a driver.** Initial states can switch real equipment at
startup. The following example leaves the new adapter disabled.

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
| `homeassistant` | `address`, `device`, `token`, optional `domain` (switch) and `status_delay` |
| `loxonev1` | `address`, `output_id`, `user`, `password` |
| `smartthings` | `address`, `device`, `token`, HTTPS by default |
| `hue` | `address`, `user`, `device_id`, `device_type` (light or group) |
| `klipper_device` | `object_name` naming an output_pin or gcode_macro with a value field |
| `rf` | `pin`, binary `on_code` and `off_code` up to 24 bits |
| `uhubctl` | `location`, optional `port`, installed uhubctl with access to the hub |
| `mqtt` | `command_topic`, `command_payload`, `state_topic`, optional `state_response_template`, `query_topic`, `query_payload`, `query_after_command`, `retain_command_state`, `qos` and `state_timeout` |

HTTP, TP-Link and uhubctl devices accept an optional `poll_interval`
in seconds (minimum 1). Klippy devices subscribe to the configured object's
`value`. MQTT devices keep a state subscription and use a bounded wait for
command replies. Use retained state or configure a query topic so a fresh
connection can establish the initial state. Klippy and MQTT initial commands
wait for their respective connections. Disconnects invalidate cached state.
`gpio` and `rf` outputs use the sysfs GPIO interface, which numbers lines across
all chips. They accept `gpioN`, a line number or `gpiochip0/gpioN`; a pin on
another chip is rejected.
RF reports the last transmitted state and cannot confirm receipt. Timing and
electrical behavior require device testing.

Example for a switch that accepts and reports plain `on` and `off` messages
with a configured MQTT broker. Choose the topics for your own device before
enabling the driver.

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

`[power <name>]` reads `off_when_shutdown`, `off_when_shutdown_delay`,
`on_when_job_queued`, `bound_services`, `restart_klipper_when_powered`,
`restart_delay`, `restrict_action_processing`, and `timer`. The deprecated
`bound_service` and `on_when_upload_queued` options are accepted. Bound service
names lose a trailing `.service` and duplicate names run once per transition.
Startup validates bindings before applying initial power states and logs an
invalid one; the server keeps running.

At startup GPIO lines and RF transmitters are switched to `initial_state`, or off
when it is not set. Network, Klipper and MQTT devices report `init` until their
first state arrives, retrying every 5 seconds, and `initial_state` is applied
after that. A request, a queued job or a shutdown rule that acts first replaces
it. Klipper devices apply it again on every Klippy ready. Bound services
follow a configured `initial_state` even when the device already matches it.
Learning the first state of a device never runs its service actions.
A scheduled action that fails is retried after 5 seconds.
GPIO, RF and Klippy timers turn an enabled device off. Shelly, Tasmota and TP-Link timers delay an
off command using their device protocols. For these three a blank or zero `timer` means no timer,
while Moonraker sends a zero delay to the device. A device whose `timer` is not a plain decimal
number (for TP-Link a whole number) is skipped with a warning. A repeated request for the current state
does not reset its timer or repeat its service actions.

Status refresh precedes toggle resolution and the printing lock. External state
changes notify clients; they also run bound service and restart actions when
`restrict_action_processing` is false. The internal-only `set_device_power`
method accepts `device`, `state`, and `force`; public power endpoints cannot
bypass the printing lock. Failed single-device requests name the resolved state
and a sanitized error name.

`on_url`, `off_url`, `status_url`, `user`, `password` and `token` are templates
that can read `secrets`. `http` devices send Basic credentials when both `user`
and `password` are set. A `klipper_device` command waits up to one second for the
object to report the requested value.

Generic HTTP power devices can use `request_template` and `response_template`
with the bounded template engine. Context variables are `command`, `urls`, and
`http_request`. Request methods are `send`, `last_response`, `set_method`,
`set_url`, `set_body`, `add_header`, `set_headers`, and `reset`. `send` accepts
`method`, `url`, `body` and `headers` keyword overrides for that one request. A
list or object as body is sent as JSON with its content type. Responses expose
`json()`, `text`, `content`, `status_code`, `url`, `has_error()` and
`raise_for_status()`, but not Moonraker's `headers` and `final_url`. The three
methods read the latest answer, the fields keep theirs. A failed
request does not end the request template: the device fails if the last response
is an error when the template ends. `async_sleep(seconds)` is available. On and
off requests and template requests have up to three attempts, a one-second retry pause, a 20-second deadline per
attempt, a 4096-byte response limit, and 64 KiB for the settings and answers of one request template.
Retries never re-send a non-idempotent method (such as POST/PATCH) when the
outcome is ambiguous: after a timeout, a lost connection, or a truncated body the
device may already have acted, so such a request is delivered at most once. Idempotent methods (GET/HEAD/PUT/DELETE/OPTIONS/TRACE) retry, and any
method retries after a 4xx answer or a connect refusal. Status queries without a
template are sent once per poll.
The response template must render `on` or `off`, ignoring case and surrounding
whitespace.

`[button <name>]` requires `pin` and at least one of `on_press` or `on_release`.
A button with an invalid option or an unavailable GPIO line is logged and skipped.
`minimum_event_time` defaults to zero; `debounce_period` defaults to 0.05 seconds
and must be at least 0.01 seconds. Pins accept `gpiochipN/gpioN`, `gpioN`, or a
line number, plus `!` inversion and `^`/`~` pull bias. Input uses the Linux GPIO
character-device edge API (ABI v1); reads and cancellation use `std.Io`.

Button templates receive `event.elapsed_time`, `event.received_time`,
`event.render_time`, `event.pressed`, and persistent in-memory `user_data`.
`user_data.__setitem__(key, value)` stores data across events, bounded to 64 KiB.
`call_method(name, **params)` calls an internal API method.
`send_notification(aux)` sends `notify_button_event` with the button name, type,
event fields, and auxiliary value, at most once per rendered template. Events
that bounce back to the previous state or arrive below `minimum_event_time`
do not render an action. Templates of one button run one at a time; up to 8
events wait meanwhile. Other buttons are not held back. A template that names
`printer.emergency_stop` differs from Moonraker: it starts at once, even while an
earlier template of its button waits on a gcode script, and sees the `user_data`
stored so far. Its other `call_method` calls still wait for the earlier
templates, and are dropped when 9 earlier events are unfinished. A method name
built inside the template (`'printer.' ~ x`) is not recognized.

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

The shared engine supports statements, expressions, `do`, object `get`, and
native callbacks; it keeps the existing sensor template API. Each render has a
64 KiB evaluation limit, 64 KiB output limit, and 10,000 execution steps. Full
Jinja2 remains outside scope.

Daemon startup explicitly starts the power timer and button readers. Tests use
synchronous clock ticks, local HTTP servers, fake event files, and temporary
GPIO roots. Teardown cancels and joins workers before freeing services,
connections, templates, or input files. Physical GPIO behavior remains unverified.
