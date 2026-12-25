# Power and GPIO buttons

A `[power <name>]` section describes a device that phobos can switch, for example a smart plug, a
relay on a GPIO pin or an output of Klipper. A `[button <name>]` section describes a button on a GPIO
pin and what happens when it is pressed or released.

**Check the target, the initial state, the timers, the bound services and the queue options before you
turn a device on in the configuration.** An initial state can switch real equipment as soon as phobos
starts.

## Turning on a device

The types in the table below only do something with `enable_native_driver: true` in their section.
Until then the device reports `error` and refuses to switch. phobos up to v0.10.0 only simulated
these types, so after an upgrade from there you have to add the option to each section.

These work without it: `gpio`, `http`, `tasmota` and `shelly`, and a section that names its own URLs.
Such a section uses the URLs, and cannot switch in a direction whose URL is missing.

This example leaves the driver off:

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

An invalid `[power]` or `[button]` section is skipped. The log and `server.info` show a warning that
names the option, and the server and the other sections keep working. As in Moonraker, there is one
exception: when the `type` of one `[power]` section is missing or unknown, phobos loads no power
device at all.
`type: mqtt` needs an `[mqtt]` section.

## How phobos learns the state

HTTP, TP-Link and uhubctl devices are asked. With the option `poll_interval`, phobos asks again after
that many seconds, at least 1.

For a Klipper device, phobos subscribes to the `value` of the configured object. For an MQTT device it
keeps a subscription to the state topic and waits a limited time for the answer to a command. Use
retained state messages or set a query topic, so that a new connection learns the state at once. The
first commands to Klipper and MQTT devices wait for the connection. When it is lost, the known state
no longer counts.

`gpio` and `rf` use the GPIO interface in sysfs, which numbers the lines of all chips together. They
accept `gpioN`, a line number or `gpiochip0/gpioN`. A pin on another chip is refused. An RF device
reports what was sent last and cannot confirm that it arrived. Test the timing and the electrical
behavior on the real device.

This MQTT example is for a switch that accepts and reports plain `on` and `off` messages. It needs a
configured broker. Set the topics of your own device before you turn the driver on.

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

`[power <name>]` reads `off_when_shutdown`, `off_when_shutdown_delay`, `on_when_job_queued`,
`bound_services`, `restart_klipper_when_powered`, `restart_delay`, `restrict_action_processing`,
`locked_while_printing` and `timer`. The older names `bound_service` and `on_when_upload_queued` still
work. With `locked_while_printing`, requests to switch the device are refused during a print.

A trailing `.service` in a bound service name is dropped, and a name that is listed twice runs once
per change. phobos checks these names before it sets the first power states. An invalid one is
logged, and the server keeps running.

### At startup

GPIO and RF devices are switched to `initial_state`, or off if it is not set.

Network, Klipper and MQTT devices report `init` until their first state arrives. phobos retries every
5 seconds and applies `initial_state` after that. A request, a queued job or a shutdown rule that
acts first takes its place. Klipper devices get the initial state again each time Klippy becomes
ready.

Bound services follow a configured `initial_state` even if the device is already in it. Learning the
first state of a device never runs its service actions.

### Timers

For GPIO, RF and Klipper devices, `timer` turns the device off again after it was turned on. For
Shelly, Tasmota and TP-Link devices it delays an off command, in the way the device itself does it.
For these three, a blank or zero `timer` means no timer, while Moonraker sends a zero delay to the
device. A device is skipped with a warning if its `timer` is not a plain decimal number, or for
TP-Link a whole number.

A scheduled action that fails is retried after 5 seconds. Asking for the state that the device already
has does not restart its timer or repeat its service actions.

### Requests

phobos reads the current state before it decides what a toggle does and before it checks whether a
print locks the device. The method `set_device_power` accepts `device`, `state` and `force`, but only
inside phobos. The public power endpoints cannot get around the lock during a print. If a request for
one device fails, the answer names the state that phobos tried to set and a safe error name.

When something else switches the device, all clients are notified. If `restrict_action_processing` is
false, the bound services and restarts run as well.

A command to a `klipper_device` waits up to one second for the object to report the new value.

## HTTP devices and their templates

`on_url`, `off_url`, `status_url`, `user`, `password` and `token` are templates that can read
`secrets`. An `http` device sends Basic credentials when both `user` and `password` are set.

`request_template` and `response_template` control what a generic HTTP device sends and how the answer
is read. The response template must give `on` or `off`. Case and surrounding spaces do not matter.
Templates can use:

- `command` and `urls`
- `async_sleep(seconds)`
- `http_request`, with the methods `send`, `last_response`, `set_method`, `set_url`, `set_body`,
  `add_header`, `set_headers` and `reset`

`send` accepts `method`, `url`, `body` and `headers` for that one request. A list or an object as body
is sent as JSON with its content type.

An answer has `json()`, `text`, `content`, `status_code`, `url`, `has_error()` and
`raise_for_status()`. Moonraker's `headers` and `final_url` are missing. The three methods always read
the latest answer, also on an older answer that the template kept. The fields of an older answer keep
their values.

A failed request does not end the request template. The device fails if the last answer is an error
when the template ends.

### Retries and limits

On and off requests and template requests get up to three attempts, one second apart. Each attempt has
20 seconds, and an answer may have 4096 bytes. The settings and answers of one request template may
take 64 KiB together. A status query without a template is sent once per poll.

After a timeout, a lost connection, a truncated answer or a 5xx answer, the device may already have
switched. A method such as POST or PATCH is then not sent again, so it arrives at most once. GET, HEAD,
PUT, DELETE, OPTIONS and TRACE are repeated. After a 4xx answer or a refused connection, every method
is repeated.

## Buttons

`[button <name>]` needs a `pin` and at least one of `on_press` and `on_release`. A button with an
invalid option or an unavailable GPIO line is logged and skipped.

`pin` accepts `gpiochipN/gpioN`, `gpioN` or a line number. Put `!` in front to invert it, and `^` or
`~` to set the pull bias. `minimum_event_time` is zero by default. `debounce_period` is 0.05 seconds by
default and must be at least 0.01 seconds. phobos reads the edges from the GPIO character device of
Linux (ABI v1) through `std.Io`.

### Button templates

`on_press` and `on_release` are templates. They can use:

- `event.elapsed_time`, `event.received_time`, `event.render_time` and `event.pressed`
- `user_data`, which lasts between events but not over a restart.
  `user_data.__setitem__(key, value)` stores a value, 64 KiB in total.
- `call_method(name, **params)`, which calls an internal API method
- `send_notification(aux)`, which sends `notify_button_event` with the name and type of the button, the
  event fields and `aux`, at most once each time the template runs

A press that bounces back to the previous state, or that is shorter than `minimum_event_time`, runs
nothing. The templates of one button run one at a time, and up to 8 events wait. Other buttons are not
held up.

A template that names `printer.emergency_stop` is treated differently than in Moonraker. It starts at
once, even while an earlier template of its button waits for a G-code script, and it sees the
`user_data` stored so far. Its other `call_method` calls still wait for the earlier templates, and are
dropped when 9 earlier events are unfinished. phobos does not recognize a method name that the
template puts together, such as `'printer.' ~ x`.

The diagram shows how phobos turns the edges on a pin into a press or a release. The candidate state is
the level after the latest edge. The stable state is the last one that phobos accepted.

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

Power devices, buttons and sensors share one engine. It has statements, expressions, `do`, `get` on
objects and calls into phobos, and it keeps the interface that sensor templates had. Each run is
limited to 64 KiB of evaluation memory, 64 KiB of output and 10,000 steps. Full Jinja2 is out of
scope. [MQTT.md](MQTT.md#template-expressions) describes the syntax.

## What was tested

The program itself starts the power timer and the button readers. Tests use a clock that they move by
hand, local HTTP servers, fake event files and temporary GPIO directories. On exit phobos cancels the
workers and waits for them before it frees services, connections, templates or input files. Physical
GPIO pins have not been verified.
