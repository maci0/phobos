# MQTT

Configured via `[mqtt]` (`address`; `mqtt_protocol` defaults to `v3.1.1`, accepts `v3.1` or `v5`). Invalid options disable MQTT with log + `server.info` warning, also skipping MQTT sensors and power devices.

## Connection

MQTT 3.1 requires alphanumeric `client_id` (1..23 B); if omitted/empty, generates a 22 B ID retained across reconnects until exit. TLS uses system CAs and verifies broker hostname.

TCP connect + TLS handshake + CONNACK share a 5 s deadline. Retry backoff starts at 500 ms, doubling to 30 s, resetting after 30 s connected; repeated identical errors log once. Broker refusal lists `mqtt` in `server.info` `failed_components` until restart (matching Moonraker) while retries continue.

Shutdown allows 1 s to publish retained offline message and send `DISCONNECT`, then cancels waiters and closes the socket (Last Will covers interrupted exits).

## Publish and subscribe

`server.mqtt.publish` waits for `PUBACK` (QoS 1) or `PUBCOMP` (QoS 2); QoS 0 returns after write. `timeout` bounds write + ack combined (omitted = wait until completion/disconnect; <=0 expires immediately; expiration closes the session to prevent packet-ID reuse).

`server.mqtt.subscribe` waits for one message and unsubscribes once the last waiter returns (including timeout/cancel); sensor and API-request subscriptions remain active.

`qos: 0` uses `default_qos` (matching Moonraker); `[sensor <name>] qos` applies to `state_topic` and defaults to `default_qos`.

## Limits

- <=32 unacknowledged in-flight packets; <=8 MiB incoming packet; 5 s write-stall timeout closes connection.
- Refused subscriptions log and keep the connection open.
- MQTT 5 honors broker receive maximum and keepalive, rejecting messages exceeding broker max size, max QoS, or retain capability.

## Credentials

`username` and `password` are templates (same subset as sensors):

```ini
[mqtt]
address: broker.lan
username: {secrets.mqtt.username}
password: {secrets.mqtt.password}
```

Secrets load from `<data_path>/moonraker.secrets`, falling back to `[secrets] secrets_path` if not a regular file. Supports JSON objects and INI (lowercase keys, `[DEFAULT]` inheritance, inline `#`/`;` literal) and `secrets.get('key', default)`; outer whitespace trimmed. Full Jinja2 unsupported.

Legacy `password_file` loads trimmed UTF-8 password (validated even when `password` template overrides it). Password without username is not sent. `~`/`~/...` expand to startup `$HOME`; `~otheruser` rejected.

Limits: 1 MiB credential file; `[DEFAULT]` inheritance <=4,096 entries and 1 MiB text. Malformed secrets warn and continue empty (matching Moonraker); read errors, oversize files, or OOM disable MQTT so credentials are never silently dropped.

## Klippy status

```ini
[mqtt]
address: broker.lan
status_objects:
  extruder=temperature,target
  heater_bed
status_interval: 0.5
publish_split_status: false
```

Each `status_objects` line selects one object (no `=` = all fields; empty RHS = no fields). `status_interval` defaults to 0 (immediate); non-zero must be >0.25 s and coalesces changes with the latest event time.

Initial full status is published (re-requested from Klippy if it arrived before broker connect); subsequent updates during MQTT disconnect are dropped. Klippy disconnect flushes pending updates; Klippy shutdown/error keeps publishing.

Default topic: `<instance>/klipper/status` (`{"eventtime": ..., "status": {...}}`, non-retained). `publish_split_status: true` publishes retained `<instance>/klipper/state/<object>/<field>` (`{"eventtime": ..., "value": ...}`). Both use `default_qos`.

A background worker drains copied updates off Core. Limits:
- 64 KiB per single status or coalesced batch
- 32 queued updates (256 KiB total) + disconnect marker; drops are logged
- 128 topic filters (64 KiB text) for sensors/power devices
- 16 concurrent message-waiting requests
- Request timeout capped at 1 day

Loopback-broker tests cover all 3 protocol versions, acks/timeouts, shared-subscription teardown, retained split topics, initial/coalesced/disconnect flush, and bounded shutdown.

## Template expressions

Single braces `{...}` for expressions and `{% ... %}` for control flow (matching Moonraker), e.g. reading `"lamp"` from `{"lamp":"ON","fan":"OFF"}` for a [power device](POWER_BUTTONS.md):

```ini
state_response_template:
    {% set readings = payload|fromjson %}
    {% for name, value in readings.items() %}
        {% if name == "lamp" %}{value|lower}{% endif %}
    {% endfor %}
```

### Loops and variables

Loops scope their own variables and `loop` (restored on exit). Iterating objects yields insertion-ordered keys (`keys()`, `values()`, `items()` supported). `set` takes 1 plain name, `for` 1 or 2; other targets (`{% set ns.x = 1 %}`) fail config load.

`list` and `tojson` convert lists/objects. JSON `null` is defined and matches `is none`; missing names/keys match `is undefined` and trigger `default`. No implicit string-to-number coercion (`payload + 1` errors; use `payload|float + 1`). Missing key/index is undefined; chained access (`a.missing.b`) errors.

### What is supported

- List/tuple/dict literals and slices
- `"%s" % value` formatting (`%s`, `%d`, `%i`, `%f`, `%.Nf`, `%%`, with width)
- String methods (`startswith`, `endswith`, `split`, `strip`, `lower`, `upper`, `replace`, …)
- Filters (`urlencode`, `sort`, `sum`, `min`, `max`, …) with positional or Jinja keyword args (`round(precision=1)`)
- Tests with args (`is divisibleby(2)`)
- Whitespace trimming (`{%-`, `-%}`, `{-`, `-}`) and `{% raw %}`

### What is not

All expressions are validated at config load. Unsupported: block `set`, `with`, macros, in-place list mutation, Jinja extensions, and missing filters listed in [TODO.md](../TODO.md). Unknown filters/tests error at evaluation time. No arbitrary Python execution.
