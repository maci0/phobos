# MQTT

With an `[mqtt]` section, phobos connects to the broker at `address`. `mqtt_protocol` is `v3.1.1` by
default and can be `v3.1` or `v5`.

An invalid option turns MQTT off. The log and `server.info` show a warning. MQTT sensors and MQTT power
devices are then left out too, because they need `[mqtt]`.

## Connection

MQTT 3.1 needs an alphanumeric `client_id` of 1 to 23 bytes. If it is missing or empty, phobos makes
up an ID of 22 bytes and keeps it until it exits, also when it reconnects. TLS uses the certificates
of the system and checks the host name of the broker.

The TCP connection, the TLS handshake and the broker's CONNACK share one deadline of 5 seconds. When
it passes, phobos tries again as after any other failed connection. The first retry comes after
500 ms, and the delay doubles up to 30 seconds. A connection that lasts 30 seconds resets it. If the
same error repeats, it is logged once.

When the broker refuses the connection, `server.info` lists `mqtt` in `failed_components` until a
restart, as Moonraker does. The retries go on.

On exit phobos has one second to publish its offline message, which the broker retains, and to send
DISCONNECT. Then it cancels waiting requests and closes the socket. If that is interrupted, the Last
Will tells the other clients that phobos is offline.

## Publish and subscribe

`server.mqtt.publish` waits for the broker: for PUBACK at QoS 1 and for PUBCOMP at QoS 2. At QoS 0 it
is done after the write. `timeout` limits the write and the acknowledgement together:

- Without `timeout`, the request waits until it is complete or the connection is lost.
- A timeout of zero or less expires at once.
- When a timeout expires, phobos closes the session, because its packet ID must not be used again.

`server.mqtt.subscribe` waits for one message. When the last request for a topic has returned, also
after a timeout or a cancellation, phobos unsubscribes from it at the broker. The subscriptions of the
sensors and of the API request topic stay active.

A `qos` of 0 means `default_qos`, as in Moonraker. For a `[sensor <name>]`, `qos` applies to the
subscription to its `state_topic`, and an absent value also means `default_qos`.

## Limits

- At most 32 packets wait for an acknowledgement.
- An incoming packet may have 8 MiB.
- If the broker accepts no byte of a packet for 5 seconds, the write fails and the connection closes.
- If the broker refuses a subscription, phobos logs it and keeps the connection.
- With MQTT 5, phobos also follows the broker's receive maximum and keepalive. Publishing fails if the
  message is larger or its QoS is higher than the broker accepts, or if it should be retained and the
  broker cannot do that.

## Credentials

`username` and `password` are templates, in the same limited language that sensors use. For example:

```ini
[mqtt]
address: broker.lan
username: {secrets.mqtt.username}
password: {secrets.mqtt.password}
```

The secrets come from `<data_path>/moonraker.secrets`. If that is not a regular file, phobos reads the
file named by `[secrets] secrets_path`. Both JSON objects and INI sections work. In an INI file the
keys are lowercase, sections inherit the values of `[DEFAULT]`, and `#` and `;` inside a line are
ordinary characters. A template can also use `secrets.get('key', default)`. Spaces around the finished
user name and password are removed. Full Jinja2 is not supported.

The older option `password_file` reads the password from a UTF-8 file and removes the spaces around
it. If both options are set, phobos checks the file first, but the `password` template wins. A
password without a user name is not sent. `~` and `~/...` mean the HOME directory at startup, and paths
to the home of another user are refused.

A credential file may have 1 MiB. Values inherited from `[DEFAULT]` may add up to 4,096 entries and
1 MiB of text. If the format of the secrets is invalid, phobos warns and continues with empty secrets,
as Moonraker does. If the file cannot be read, is too large or does not fit into memory, MQTT is
turned off, so the credentials are never dropped silently.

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

Each line of `status_objects` selects one object. Without an equals sign, all its fields are sent. An
equals sign with nothing after it selects no field.

`status_interval` is zero by default, which sends every update at once. If you set it, it must be more
than 0.25 seconds. phobos then collects the changed fields and sends them with the time of the last
event.

The first complete status is included. If it arrived before the broker was connected, phobos asks
Klipper for it once more. Later updates that arrive while MQTT is disconnected are lost. When the
connection to Klippy breaks, phobos sends what is still waiting. In a shutdown or error state Klippy
stays connected, and updates continue.

By default all objects go to the topic `<instance>/klipper/status` as
`{"eventtime": ..., "status": {...}}`, and the broker does not retain them. With
`publish_split_status: true`, each field has a retained topic
`<instance>/klipper/state/<object>/<field>` with `{"eventtime": ..., "value": ...}`. Both use
`default_qos`.

The selected fields are copied into a queue, and a separate worker sends them, so a slow broker does
not hold up other requests. These limits apply:

- 64 KiB for one status and for the collected changes
- 32 waiting updates with 256 KiB together, plus a mark for a lost connection. A refused update is
  logged.
- 128 topic filters with 64 KiB of text for sensors and power devices
- 16 requests at once that wait for a message
- one day for a request timeout; a longer one counts as one day

Tests with a broker on loopback cover all protocol versions, acknowledgements and timeouts, the end of
shared subscriptions, retained status topics, the first status, collected updates, the last updates
when Klippy disconnects, and shutdown within its time.

## Template expressions

Write a value in single braces, as in Moonraker, and control flow as `{% ... %}`. For the JSON message
`{"lamp":"ON","fan":"OFF"}`, this template reads the state of the lamp for a
[power device](POWER_BUTTONS.md):

```ini
state_response_template:
    {% set readings = payload|fromjson %}
    {% for name, value in readings.items() %}
        {% if name == "lamp" %}{value|lower}{% endif %}
    {% endfor %}
```

### Loops and variables

A loop has its own variables and `loop`. When an inner loop ends, the variables of the outer one are
back. A loop over an object gives its keys in the order in which they were added; use `keys()`,
`values()` or `items()` to choose keys, values or pairs. `set` assigns one plain name, and `for` one
or two. Other targets, such as `{% set ns.x = 1 %}`, are configuration errors.

The filters `list` and `tojson` convert lists and objects. A JSON null counts as defined and passes
`is none`. A missing name or key passes `is undefined` and takes the value given to `default`.

As in Jinja, text is not a number: `payload + 1` is an error, `payload|float + 1` works. A key or
index that does not exist is undefined, and looking further into it (`a.missing.b`) is an error.

### What is supported

- lists, tuples and dictionaries written out, and slices
- text formatting with `"%s" % value`, for `%s`, `%d`, `%i`, `%f`, `%.Nf` and `%%`, also with a width
- string methods such as `startswith`, `endswith`, `split`, `strip`, `lower`, `upper` and `replace`
- filters such as `urlencode`, `sort`, `sum`, `min` and `max`. Arguments go by position or by Jinja's
  names, as in `round(precision=1)`.
- tests with arguments, as in `is divisibleby(2)`
- `{%-`, `-%}`, `{-` and `-}`, which remove the spaces next to them
- `{% raw %}`, which keeps braces as text

### What is not

phobos checks every expression when it loads the configuration. Block `set`, `with`, macros, changing
a list in place and Jinja extensions are missing, and so are some filters: [TODO.md](../TODO.md) has
the list. An unknown filter or test is only an error when the template runs. Templates cannot run
Python code.
