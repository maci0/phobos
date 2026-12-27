# Machine providers and peripherals

Controls services and host power via the configured provider. Services are restricted to allow-listed names (`<data_path>/moonraker.asvc`, else built-in list; systemd/supervisord also allow `moonraker*`/`klipper*` if known to the provider).

`machine.reboot` and `machine.shutdown` (plus Klipper remote methods `reboot_machine`/`shutdown_machine`) refuse inside containers and run the provider CLI command (`sudo systemctl reboot|poweroff|halt` for systemd, `sudo reboot|poweroff|halt` for Forge-X `simple` so `sudo-shim` intercepts them, or `systemctl` when present for `supervisord`/`none`), using `sudo -S` when a sudo password is stored and falling back to direct execution as root when `sudo` is absent. `[machine] shutdown_action` selects `poweroff` (default) or `halt`. Test binaries (`builtin.is_test`) block real host power commands unless a mock `RunCmdFn` is installed.

## Services

While WebSocket clients are connected, systemd/supervisord are polled every 2 ticks of the 1 s stats worker. State changes clear cached `system_info` and emit `notify_service_state_changed` with a 1-element service array. With no clients, polling pauses and cached `system_info` is cleared so the next request queries live state.

If service listing fails (e.g. `systemctl` without systemd), polling backs off to 60 s; direct service requests run immediately.

### supervisord

Sub-states stay lowercase (`running` -> active, `stopping` -> deactivating, others -> inactive). `supervisorctl status` exit code 3 is accepted (stopped programs). `[machine] supervisord_config_path` passes `-c <path>` as a single argv entry (no shell) for listing, actions, and polling.

### Internal component API

- Daemon calls `MachineCtx.startServicePolling` after I/O init; tests call `pollServices` with a mock runner.
- `MachineCtx.serviceAction` (acquires Core, for off-dispatcher callers) and `serviceActionLocked` (caller holds Core after runtime start) take `ServiceAction` and enforce identical allow-list checks. Core is released during provider execution and while waiting on the separate provider mutex that serializes actions and polls.
- `validateBoundService` validates power-bound services at startup (acquires Core, rejects unknown names and machine's own `unit_name`; `simple`/`none` reject all bindings; performs no actions/notifications). Custom `unit_name` must outlive `MachineCtx` and appears in `system_info.instance_ids`.

## Statistics and system information

Samples own CPU/memory every 1 s; reads host CPU/memory/network/temperature only while clients are connected.

`machine.proc_stats` reuses samples <0.9 s old, else samples fresh. CPU % and bandwidth delta from the prior sample (first sample has empty CPU rows and 0 bandwidth). Notifications carry the latest `moonraker_stats` entry; the endpoint returns up to 30.

`system_info` caches <=10 s (matching Moonraker's network refresh). Network address enumeration and USB/serial/video/sudo queries run off Core; a mutex serializes sudo checks.

## USB devices

Streams `<data_path>/misc/usb.ids` (not retained in memory) for vendor, product, class, subclass, and protocol names (falls back to built-in OpenMoko/Klipper entries; unknown class fields are `null`).

Daemon auto-downloads if absent (setup/test servers do not): 20 s timeout, 8 MiB max, full validation, atomic replace. Forced updates request conditional newer content only.

## Video devices

Enumerates formats and fixed resolutions via `VIDIOC_ENUM_FMT`, `VIDIOC_ENUM_FRAMESIZES`, and `std.Io.operate(.device_io_control)` (capped at 128 entries each, matching Moonraker). Omits modes without fixed resolutions; requires UTF-8 descriptions and drops non-ASCII fourcc bytes.

Devices whose sysfs `name` differs from `QUERYCAP` card name go to `libcamera_devices` (same object shape as `enumVideo`, empty `modes`; modes not queried because libcamera owns the sensor).

## CAN devices

Broadcasts Klipper unassigned-node query (admin ID `0x3f0`, cmd `0x00`), collecting up to 256 replies over 2 s and returning UUID + application (`Klipper`, `Katapult`, or `Unknown`). Serialized off Core; returns `[]` if interface unavailable.

Only SocketCAN socket creation and bind use libc (`sockaddr_can`, unsupported in Zig 0.17); interface index uses `std.Io.net.Interface.Name.resolve`, and read/write/deadline/close use `std.Io`. Unit tests exchange CAN frames over loopback datagrams (no live CAN hardware tested).
