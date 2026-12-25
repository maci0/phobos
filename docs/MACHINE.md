# Machine providers and peripherals

phobos starts, stops and restarts services through the configured provider. It only touches services on
the allow-list: the file `moonraker.asvc` in the data directory or, without it, a built-in list. With
systemd and supervisord, names that start with `moonraker` or `klipper` are allowed too, and the
provider must know the service. `machine.reboot` and `machine.shutdown` do nothing.

## Services

While a WebSocket client is connected, phobos polls systemd or supervisord every two rounds of the
statistics worker, which runs once a second. When a state has changed, it drops the cached system
information and sends `notify_service_state_changed` with one service object in the params array.
Without a client it runs no provider command and drops the cached system information, so the next
request asks the provider.

If the command that lists the services fails, as `systemctl` does without systemd, polling repeats it
once a minute. A request that needs the services runs it at once.

### supervisord

Sub-state names are kept in lower case. `running` means active, `stopping` means deactivating, and
every other state means inactive. Exit code 3 of `supervisorctl status` is accepted, because it occurs
with stopped programs.

`[machine] supervisord_config_path` adds `-c <path>` to `supervisorctl` for listing, actions and
polling. The path is passed as one argument and never goes through a shell.

### Functions for other components

The daemon calls `MachineCtx.startServicePolling` once its I/O is ready. Tests call `pollServices`
directly, with a replacement for the command runner.

`MachineCtx.serviceAction` takes Core itself, for callers outside the dispatcher.
`serviceActionLocked` needs a caller that holds Core once the runtime has started. Both take a
`ServiceAction` and check the service in the same way as the HTTP endpoints. Core is free while a
provider command runs. A separate provider mutex puts actions and polls in order, and waiting for that
mutex also releases Core, so that another action can finish.

`validateBoundService` checks the services bound to power devices at startup. It takes Core itself,
reads the allowed services, and refuses a missing service and the machine's own `unit_name`. The
providers simple and none offer no services and refuse every binding. The check never runs an action
and sends no notification. A custom unit name must stay in memory as long as the machine context. It is
reported in `system_info.instance_ids`.

## Statistics and system information

phobos samples its own CPU and memory use every second. It reads the CPU, memory, network and
temperature files of the host only while a client is connected.

`machine.proc_stats` returns a reading younger than 0.9 seconds again and otherwise takes a new one.
CPU percentages and bandwidth cover the time since the previous reading, so the first one has no CPU
rows and zero bandwidth. The notification carries the newest `moonraker_stats` sample, and the
endpoint returns up to 30.

`system_info` is cached for at most 10 seconds, which is how often Moonraker refreshes the network.
The check of the network addresses and the USB, serial, video and sudo requests run outside Core. A
mutex lets only one sudo check run at a time.

## USB devices

phobos looks up names in `<data_path>/misc/usb.ids` and reads the file as a stream, so the table does
not stay in memory. A result has the vendor, product, class, subclass and protocol names that the file
contains. Without the file, phobos uses its built-in OpenMoko and Klipper entries. Unknown class fields
are null.

The daemon downloads the file if it is missing. Setup and test servers do not. A download has 20
seconds and 8 MiB, is checked completely and then replaces the old file atomically. A forced update
asks the server only for a newer version of the content that is already there.

## Video devices

phobos lists the formats and the fixed resolutions of each device, through `VIDIOC_ENUM_FMT`,
`VIDIOC_ENUM_FRAMESIZES` and `std.Io.operate(.device_io_control)`. As in Moonraker, each list ends
after 128 entries. A mode without fixed resolutions is left out. Descriptions must be UTF-8, and
non-ASCII bytes in a fourcc code are dropped, as Moonraker does.

Devices that belong to libcamera appear in `libcamera_devices`, in the same object format as
`enumVideo` and with empty `modes`. phobos recognizes them because their `name` in sysfs differs from
the card name that QUERYCAP gives. Their sensor belongs to the libcamera pipeline, so phobos does not
ask them for modes.

## CAN devices

phobos sends Klipper's query for nodes without an ID (admin ID `0x3f0`, command `0x00`) and collects
answers for two seconds, 256 at most. It returns the UUID and the name of the application: Klipper,
Katapult or Unknown. The calls run one at a time, outside Core. If the interface is not available, the
list is empty.

Zig 0.17 has no way to create a SocketCAN socket. Only creating and binding the socket therefore use
libc, with the Linux type `sockaddr_can`. `std.Io.net.Interface.Name.resolve` finds the interface
index, and `std.Io` reads, writes, keeps the deadline and closes. Unit tests exchange real CAN frames
over loopback datagrams. No test opens a CAN interface.
