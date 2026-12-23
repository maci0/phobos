# Machine providers and peripherals

Service operations use the configured provider and its discovered allow-list.
`machine.reboot` and `machine.shutdown` remain no-ops.

The daemon calls `MachineCtx.startServicePolling` after runtime I/O is wired.
While a WebSocket client is connected, the proc-stat worker polls systemd and
supervisord every two ticks, invalidates cached system information on a change,
and emits `notify_service_state_changed` with one service object in the params
array. Without a client it runs no provider command and drops the cached system
information, so the next request queries the provider.
Tests call `pollServices` synchronously with an injected command runner.

`MachineCtx.serviceAction` acquires Core for callers outside the dispatcher.
`serviceActionLocked` requires its caller to hold Core after runtime starts.
Provider commands release Core while waiting. A separate provider mutex orders
actions and polls; acquiring it also releases Core so another action can finish.
Both APIs accept the typed `ServiceAction` enum and enforce the same service
validation as the HTTP endpoints.

`validateBoundService` is the read-only startup validator for power bindings.
It takes Core internally, discovers allowed services, and rejects missing
services or the machine's own `unit_name`. Simple and none providers advertise
no available services and reject bindings. Validation never runs an action or
emits a state notification. A custom startup unit name must remain alive for
the machine context's lifetime and is reported in `system_info.instance_ids`.

The supervisord provider preserves lowercased sub-state names. `running` is
active, `stopping` is deactivating, and other reported states are inactive.
`supervisorctl status` exit code 3 is accepted for stopped programs.
`[machine] supervisord_config_path` supplies `supervisorctl -c <path>` for
discovery, actions, and polling. The path is one argv entry, never shell text.
When the discovery command fails, as `systemctl` does without systemd, polling
repeats it once a minute; a request that needs services runs it at once.

The proc-stat worker samples its own CPU and memory use every second. It reads
host CPU, memory, network and temperature files only while a client is connected.
`machine.proc_stats` reuses a reading younger than 0.9 seconds and takes a new one
otherwise. CPU percentages and bandwidth cover the time since the previous reading,
so the first one reports no CPU rows and zero bandwidth. The notification carries
the newest `moonraker_stats` sample; the endpoint returns up to 30.

`system_info` is cached for at most 10 seconds, Moonraker's network refresh
interval. The address probe runs outside Core. USB, serial, video and sudo
requests also run outside Core; a mutex serializes sudo checks.

USB lookups stream `<data_path>/misc/usb.ids` without retaining the table.
The daemon starts an owned task that downloads a missing cache; setup and test
servers do not start downloads. A forced update uses conditional request metadata
bound to the existing content digest. Downloads have a 20-second deadline and an
8 MiB limit, validate the complete table, and replace the cache atomically.
Lookup results include vendor, product, class, subclass and protocol names when
the database supplies them. Missing files use
the built-in OpenMoko/Klipper entries; unknown class fields remain null.

Video devices enumerate formats and discrete resolutions with typed
`VIDIOC_ENUM_FMT` and `VIDIOC_ENUM_FRAMESIZES` structures through
`std.Io.operate(.device_io_control)`. Each list is capped at Moonraker's 128
entries. Modes with no discrete resolutions are omitted. Descriptions must be
UTF-8; the fourcc decoder drops non-ASCII bytes like Moonraker. Libcamera
pipeline nodes (sysfs `name` differing from the QUERYCAP card name) appear
in `libcamera_devices` with the `enumVideo` object shape and empty `modes`
(the pipeline owns the sensor; no mode ioctl runs).

CAN discovery sends Klipper's unassigned-node query (admin ID `0x3f0`, command
`0x00`) and collects replies for two seconds. It returns UUIDs and Klipper,
Katapult, or Unknown application names, up to 256 replies. Calls are serialized
and run outside Core. Unavailable interfaces still return an empty list.

`std.Io.net.Interface.Name.resolve` finds the interface index. Zig 0.17 exposes
no SocketCAN constructor or address variant, so only socket creation and bind
use libc with the typed Linux `sockaddr_can` layout. Reads, writes, deadlines,
and close use `std.Io`. Unit tests exchange the native CAN frames over loopback
datagrams; no test opens a hardware CAN interface.
