# MQTT

`[mqtt]` connects to `address` (`mqtt_protocol: v3.1.1` default; also `v3.1`, `v5`). Invalid options disable MQTT (plus MQTT sensors/power devices) with warnings in log and `server.info`. MQTT 3.1 requires 1–23 byte alphanumeric `client_id` (empty/omitted generates a stable 22-byte ID per process). TLS uses system CA bundle and verifies hostname. 5 s deadline covers TCP connect + TLS handshake + CONNACK; reconnect backoff doubles 500 ms→30 s (resets after 30 s connected; duplicate connect errors suppressed). Broker refusal adds `mqtt` to `failed_components` until restart while retries continue.

- **Publish/subscribe**: `server.mqtt.publish` waits for PUBACK (QoS 1) or PUBCOMP (QoS 2); QoS 0 completes on write. Omitted `timeout` waits until done/disconnect; ≤0 expires immediately; finite timeout covers write+ack and closes session on expiry. `server.mqtt.subscribe` unsubscribes when last request returns (incl. timeout/cancel); sensor and API subscriptions stay active. `[sensor <name>] qos` of 0/absent uses `default_qos`.
- **Limits**: 32-packet ack window, 8 MiB max inbound packet, 5 s write-stall timeout (closes connection). MQTT 5 honors broker receive maximum, max QoS, retain availability, max packet size, and server keepalive. Refused subscriptions log without closing. Shutdown grants 1 s for retained offline publish + DISCONNECT, then cancels/closes (LWT covers interrupted close).

## Credentials

`username`/`password` use the bounded template engine (`{secrets.mqtt.username}`, `{secrets.mqtt.password}`). Secrets load from `<data_path>/moonraker.secrets`, falling back to `[secrets] secrets_path` if not a regular file. Supports JSON objects and INI sections (lowercase keys, `[DEFAULT]` inheritance, literal inline `#`/`;`, `secrets.get('key', default)`). Credentials are stripped; full Jinja2 is unsupported.

Deprecated `password_file` reads/strips UTF-8 (`password` template takes precedence when both exist). Password without username is omitted from CONNECT. `~`/`~/` expands from startup `HOME`; named-user homes rejected. Limits: 1 MiB file, 4,096 INI default entries, 1 MiB copied INI text. Invalid secrets format warns and yields empty secrets; read/size/alloc errors disable MQTT.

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

Lines select objects (`obj` = all fields; `obj=` = none). `status_interval` defaults to `0` (immediate); explicit values must be `> 0.25` s. Timed updates merge changed fields with last event time. Initial snapshot is included; physical Klippy disconnect flushes pending status (shutdown/error states keep publishing while connected); updates while MQTT disconnected drop.

- Combined mode (default): `<instance>/klipper/status`, `{"eventtime": ..., "status": {...}}`, unretained.
- Split mode (`publish_split_status: true`): retained `<instance>/klipper/state/<object>/<field>`, `{"eventtime": ..., "value": ...}`. Both use `default_qos`.

Status copies fields into a queue consumed off Core by a joined worker. Bounds: 64 KiB/snapshot and merged cache, 32 queued updates / 256 KiB (+ disconnect marker), 128 persistent filters / 64 KiB topic text, 16 concurrent one-shot subscription waits; finite timeouts >1 day capped. Loopback broker tests cover all versions, QoS, cleanup, status modes, and shutdown.

## Template expressions

Moonraker single braces for values, `{% ... %}` for control flow:
```ini
state_response_template:
    {% set readings = payload|fromjson %}
    {% for name, value in readings.items() %}
        {% if name == "lamp" %}{value|lower}{% endif %}
    {% endfor %}
```

Supports scoped loops (`loop`, nested loops, insertion-ordered object iteration, `keys()`, `values()`, `items()`), `list`/`tojson`/`urlencode` filters, `is none` (explicit JSON null), `is undefined` (`default` fallback), literals (list/tuple/dict), `%` formatting (`%s`, `%d`, `%i`, `%f`, `%.Nf`, `%%`), string methods (`startswith`, `endswith`, `split`, `strip`, `lower`, `upper`, `replace`), positional/named filter args (`round(precision=1)`), whitespace stripping (`{%-`, `-%}`, `{-`, `-}`), and `{% raw %}`. `set` takes one plain name; `for` takes 1–2 (no tuple/attribute targets). Text is not auto-coerced to numbers (`payload|float + 1`). Missing key/index is undefined (`a.missing.b` errors).

Expressions validate at config load. Unsupported: slices, block `set`, `with`, tests with args (`is divisibleby(2)`), format widths, `sort`/`sum`/`min`/`max`, arbitrary Python, Jinja extensions. Unknown filters/tests error at evaluation.
