# AGENTS.md: coding conventions for phobos

Phobos is a memory-efficient Zig 0.17.1 reimplementation of Moonraker. Status: `TODO.md`, workflow: `DEVELOPMENT.md`, architecture: `docs/`, ledger: `docs/PROVENANCE.md`. This file is the per-session summary; `DEVELOPMENT.md`/`docs/STDLIB.md` are authoritative where they differ — fix drift here when you touch the area. Re-verify claims against the tree (paths, commands, APIs) before trusting a line.

> Load-bearing: `Core` is non-reentrant — under it use `emitLocked`/`emitStatusLocked`, never `emit`/`emitStatus`; never block on a network round-trip holding Core. Never store per-request arena memory in long-lived state. Never weaken a gate (coverage baseline, hash pin, test) to pass it. No AI attribution in commits, code comments, docs, or PRs (`DEVELOPMENT.md` §0). Details below; `DEVELOPMENT.md` §§4, 6 authoritative for concurrency and gates.

## Project goals

- **Low memory use**: static musl binaries (primary target 32-bit ARM Cortex-A7; 8 release profiles, `scripts/build-release.sh`). Measurements in `docs/MEMORY.md` and `docs/PERFORMANCE.md`. Reproduce: `scripts/measure-memory.sh`.
  - fixed/stack/caller-provided buffers; `std.heap` only when size unbounded
  - per-request arena freed on return; no long-lived caches for cheap recomputation
  - bound every buffer/ring/queue; no unbounded growth
  - no per-item heap churn in hot paths; reuse, stream
  - new dependency/large static table needs memory justification

- **100% Moonraker API parity** (surface + behavior). Coverage gates + conformance oracle must stay green.

- **Idiomatic Zig**: `comptime`/`@typeInfo` for tables/dispatch; exhaustive `switch` on owned enums/tagged unions (no `else`); cross-enum maps keep an `else` arm (e.g. `std.http.Method` → `RequestType` in `src/server/enums.zig`); explicit error sets with `try`/`errdefer`; slices over pointers; `defer` cleanup.

## Zig 0.17.1 constraints

Absent in 0.17.1 (compiler-verified): `std.fs.cwd`, `std.posix.access`, `std.Thread.Mutex`, `std.Thread.sleep`, `std.net`, `@atomicLoad`/`@atomicStore`. `std.Thread.spawn`/`join` exist. `std.fs` keeps only deprecated `path` aliases.

- **I/O**: `std.Io.Dir.cwd().<op>(io, ...)` for FS; `std.Io.net` for sockets; async/sleep via threaded `io` handle; `std.Io.Mutex` via `io` handle; `std.atomic.Value(T)` for cross-thread flags.
- **Builtins**: `@typeInfo(T).@"struct".field_names`, `@typeInfo`, `@TypeOf`, `@import("builtin")` as `builtin`, `@intCast`, `@fromBackingInt`, `@backingInt`, `@memcpy`, `@memset`; atomics via `std.atomic.Value(T)` (no `@atomicLoad`/`@atomicStore` use in tree). Comptime tables/dispatch from tagged unions; `inline for` over spec arrays.
- **No raw OS**: no syscalls, no fork/exec, no `std.os`/`std.posix`/raw libc unless no Zig API. Platform exceptions (behind local wrappers; `docs/STDLIB.md` platform-adapter table is authoritative, but it omits the last three): termios (`serial.zig`; test-only PTY fixture in `testutil/pty.zig`), system identity + V4L2 (`machine.zig`, `video_modes.zig`), CAN (`canbus.zig`), GPIO (`gpio_input.zig`), inotify (`file_observer.zig`), `ip -json` address enumeration (`machine.zig`), local WebSocket client masking (`ws_client.zig`), `statvfs`/`localtime` C shims (`disk_usage.c`, `local_time.c`), SQLite bindings (`sqlite_c.zig`), process-group kill (`util/process.zig`), stdout FIFO probe (`main.zig`, `std.c.statx`), `TCP_NODELAY`+`SO_REUSEADDR` (`transport/listener.zig`). `std.os.linux` constants/helpers inside those wrappers are fine; no new syscall surface outside.
- **Paths/addresses**: socket addresses from `socket.address`; file roots via `file_manager.Resolved` (mutate via checked handles, atomic replace; never open its lexical `abs`). Timestamps: `std.Io.Clock`; secrets: `io.randomSecure` (propagate errors). Pass startup `io` through constructors; store early `io` in a `clock_io` field (see `DEVELOPMENT.md` §4).
- **Timers**: `std.Io.Event.waitTimeout` with absolute deadline; loop on `error.Timeout` until the deadline passes (spurious wakes are possible — see `util/sleep.zig` `untilStopped`, which caps native deadlines at one day). Signal event before joining worker.
- **Stdlib**: use `std.mem.find*`/`findScalar` (`indexOf*` survives only in one test assertion — don't add more). `std.mem.print`/`printSentinel` for fixed buffers, `Allocator.print` for owned strings; `std.fmt.allocPrint`/`bufPrint` exist in 0.17.1 but prefer the former — current `bufPrint`/`allocPrint` uses are all in tests/testutil. `std.heap` only when fixed buffers insufficient. Prefer `@typeInfo(T).@"struct".field_names` over `std.meta.fieldNames(T)` in new code; `std.heap.DebugAllocator` is deprecated in favor of `std.heap.SafeAllocator` (repo's checked allocator) — do not add new uses. Choices + exceptions: `docs/STDLIB.md`.

## Ownership & allocators

- Function allocating → documents who frees.
- `App.setParsedConfig` consumes parser even on error (components borrow config strings).
- Caller-provided buffers for hot paths/config serialization.
- `defer`/`errdefer` throughout.
- Known bug patterns:
  - `StringHashMap` key + struct field from same source → separate allocations or `deinit` double-frees
  - setter replacing owned slice → free old one
  - `*Locked` emit variants (`NotifyBus.emitLocked`/`emitStatusLocked`) assume Core lock held

- **Allocator lifetime** (main UAF/leak source):
  - never store per-request/per-message arena memory in long-lived structures (maps, caches, `last_value`). Dupe into stable owner (`self.gpa`).
  - caller owns deep-copy results: `json_value.deepCopy(alloc, v)` → free with `json_value.free(alloc, copy)` (depth-guard untrusted input first; both in `src/json/value.zig`). `Sensor.setMeasurement(self, alloc, param, value)` (tests only — shipped MQTT updates use `replaceMeasurements(self.gpa, values)`, which reuses existing keys when `alloc` is the map allocator) dupes only new keys into `last_measurements` with `alloc` (existing keys keep their original allocator); `snapshotValues` re-dupes with its `alloc` and frees old `last_value` keys with that same `alloc` (`emitSensorUpdate` passes `self.gpa`). Pass the Sensor's stable allocator consistently; `Sensor.deinit` frees that state with it — never free it twice.
  - free map keys/values with their allocator. Snapshot map aliasing another map's entries → don't `clearRetainingCapacity` (leaks); deep-copy and free, or free entries explicitly.

- **Slices**: `[]const u8`/`[]u8` internally; `[*:0]const u8` only at C boundaries; `std.mem.span()` only there.
- **Enums**: no shared `count`/`toIndex`/`fromIndex`/`toStr`/`label` convention exists — follow the enum's own methods (e.g. `RequestType.prefix()`/`fromHttp()` in `src/server/enums.zig`); out-of-range must return a safe default or null, never panic.
- **Errors**: return `!T`/`!void`; `catch return` on non-critical paths. `catch {}` only for best-effort teardown/cleanup (shutdown, cancel/join, socket close, log/error-response writes) and in tests/fuzz drivers; shipped logic propagates or logs — no empty catch as a default in new shipped logic.

## Concurrency

- Teardown mutexes with `lockUncancelable` (not `lock(io) catch {}`).
- `Core` mutex (`src/server/core.zig`) serializes handlers + notification fan-out; background tasks run outside. **Non-reentrant**: under Core use `emitLocked`/`emitStatusLocked`, never `emit`/`emitStatus`. Inbound background work mutating shared state/emitting → `core.run(io, fn, args)`.
- Klippy callbacks (`on_state`, `on_status`, `on_gcode`) run under Core on the reader (`dispatchFrame` enters via `core.run(io, dispatchRemoteMethod, ...)` for method frames; `*Locked` helpers enter the same way for state/status seeding; replies bypass Core to per-id waiters). Copy borrowed values or enqueue; no Klippy round-trips from callbacks. Internal subscription refresh is off Core (`refreshSubscriptions` calls `call(..., null, ...)`; caller must be off Core).
- Fan-out over concurrently removable connections: don't hold registry lock across blocking writes. Pin (refcount++), release, write, re-lock, drop refs; `remove` defers free while pinned. See `Connections.broadcast` (`src/server/connections.zig`).
- Never select-then-act across dropped lock without pinning (UAF).
- Store every spawned thread/future referencing ctx state; join before freeing that state. Stop with atomic flag; `shutdown(.recv)` unblocks a read before join; signal the stop event (`util/sleep.zig` `untilStopped`) before joining.
- **Never block on a network round-trip while holding Core** (deadlock). Klippy bridge: persistent reader drains socket continuously, routes replies to per-id waiters; `KlippyCtx.request` (holding Core) calls private `call(method, params_json, self.bus.core, timeout, alloc)` — `release` is the third positional argument, not a named Zig argument (source: `src/components/klippy_connection.zig` (`call`, `request*`)), which unlocks Core for write+wait and relocks before returning; off-Core callers use `requestOffCore`/`requestQuiet` passing `null` as `release`. Reuse this pattern.
- Background threads: default stack is 16 MiB — wasteful on Cortex-A7. Pass `.{ .stack_size = 1 << 20 }` to `std.Thread.spawn`.

## Process spawning

- Prefer `util/process.zig` `run` for subprocesses in shipped paths (bounds output; deadline includes pipe-close time — raw `std.process.run` waits unbounded after pipes close). Direct `std.process.run`/`std.process.spawn` in shipped code: none — remaining direct uses are `util/process.zig` internals (`spawn`), `analysis.zig` test-only `NativeFixture.run`, and test-only openssl/socat fixtures (`ws_client.zig`/`mqtt_client.zig`, both `run`+`spawn`). Timelapse render goes through its injected `RunFn` (`runProcess` → `process.run`) raced against cancellation (`runCancelable`); test code may use `process.run`. One shipped exception: `machine.zig` `runPasswordCheck` (`std.process.spawn` with piped stdin/stdout, own process group) to feed a password on stdin (stdout drain raced against `cmd_timeout_s` via `Io.Select`) — keep that pattern; don't copy raw spawn elsewhere.
- Mockable command runner (`machine.zig` `RunCmdFn`) for unit testing; tests must install it (see `src/testutil/server.zig`) so no real `systemctl` runs.
- `/machine/reboot` and `/machine/shutdown` are deliberate no-ops returning `ok` (`machine.zig`) — never wire `systemctl reboot/poweroff`, `shutdown` or `reboot` behind a flag. `apt-get`/`pip` run only through an installed `update_ctx.shell` runner (null by default → `NoPackageProvider`); never invoke them directly.

## Tests

- Python tests: pass `--basetemp=.scratch/<name>` (pytest's default temp tree can escape the repo / exceed socket-path limits); captures/data/build prefixes under `.scratch/`; terminate only created child PIDs.
- Temperature sampling + auto-refresh start only in daemon entry (`src/main.zig` calls `data_store_ctx.startSampler()`/`sensor_ctx.startSampler()`/`update_ctx.startAutoRefresh()`); tests tick synchronously (`sampleTemperatures` on DataStoreCtx, `tickAutoRefresh` on UpdateCtx); no sampler uses testing allocator.
- Never weaken a quality gate to pass it: do not lower coverage baselines, re-pin hashes, or skip failing tests instead of fixing the code. Regenerate a baseline only after implementing the upstream delta (`DEVELOPMENT.md` §6).
- Tests at module bottom (`test { ... }` blocks). **Every function: unit + fuzz test** (project rule; `DEVELOPMENT.md` §0/§7). Pure tests for parsers/helpers; fuzz harnesses deterministic + bounded.
- Tests under `std.testing.allocator` (catches leaks/double-frees); exercise allocation paths with it (arenas hide bugs).
- Update tests: local temp repos only; never checkout's `origin` or real deployment.
- Fixtures (datadirs, configs, sockets, fake sysfs, missing paths): `std.testing.tmpDir` (never fixed `/tmp`/cwd; datadirs must be absolute — `App.init(alloc, io, data_path)` rejects relative). Path strings into a tmp dir (sockets, configs, device paths) come from `src/testutil/tmp_path.zig` `path(buf, &tmp, name)`, which stays cwd-relative so a socket fits the 108-byte `sun_path`; never build them from the deprecated `TmpDir.parent_dir_path`. Every wait has deadline.
- Klippy sim (`src/testutil/klippy_sim.zig`) doesn't reproduce continuous status flood/backpressure → hides bridge concurrency bugs. Validate on real printer: cross-compile, deploy via SSH, symlink `/tmp/klippy_uds -> /tmp/uds`, run on port ≠ 7125, read-only requests, kill + remove symlink. Diagnose hangs: `/proc/<pid>/task/*/wchan` (`unix_stream_read_generic` = blocked read, `futex_wait_queue_me` = lock contention).
- **Single-file `zig test` only works when the file (and its transitive imports) contains no `../` imports** — verified single-file-capable: `src/util/sleep.zig`, `src/jsonrpc.zig`, `src/server/core.zig`, `src/store/datastore.zig`, `src/json/value.zig`, `src/server/enums.zig` (full capable/not-capable lists: `DEVELOPMENT.md` §2). For other files use `zig build test` (optionally `-Dtest-filter="<text>"`, substring match); for capable files `zig test -target x86_64-linux-musl --test-filter "<text>" <file>` (pin musl; plain `zig test <file>` defaults to the host ABI). The prebuilt `phobos-tests` artifact (`scripts/test.sh`) takes no filter flag at runtime (rejects `--test-filter`) — filter at build time instead. Re-verify a file's status before trusting any list (a transitive `../` import added later silently breaks it).

## Build

- `build.zig` defaults the native target to musl (`standardTargetOptions(.{ .default_target = .{ .abi = .musl } })`), so plain `zig build` works on a musl-capable host; never force a glibc target.
- Reproducible builds: scripts pass `--seed=0` and `.scratch/` prefixes (`scripts/test.sh`, `scripts/build-release.sh`); don't add ad-hoc build dirs.

## Quick reference

- **DataStore**: `[database] backend` = `sqlite` (default, compiles `vendor/sqlite/`) | `file` (pure-Zig JSON via Zig I/O; binary still links SQLite).
- **Test suite**: `scripts/test.sh Debug|ReleaseSafe|ReleaseFast` (`phobos-tests` under `.scratch/tests-<mode>/`; no runtime filter — see Tests). Full CI locally: `scripts/check.sh`.
- **CI**: `.github/workflows/ci.yml` (`docs/CI.md`); Python via `uv sync --locked`.
- **CLI**: see `src/main.zig` `usage_text`/`renderSchema` (authoritative; do not duplicate here). Non-obvious bits: `schema [command]` takes no config/data-path/socket; `-o/--output` (`auto`=text even piped) is read wherever it appears; `--config`+`--dump-api` is a usage error; `-h` wins over argument errors; listener sets SO_REUSEADDR only, so a port in use fails at startup. Exit 2=usage, 1=failure; with `-o json` errors are one `{"error":{...}}` line (see `main.zig` for shape).
- **Coverage gates** (100%, both profiles + generated table): `tools/coverage.sh`. Manual equivalent and rationale: `DEVELOPMENT.md` §6 / `scripts/check.sh`.
- **Release** (LTO, stripped): `-Doptimize=ReleaseFast` (full LTO except Debug and `-Dsoftfp` builds — see `releaseLtoMode` in `build.zig`).
- **Cross-compile**: `zig build --seed=0 --cache-dir .scratch/zig-cache -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7 -Doptimize=ReleaseFast --prefix .scratch/cortex-a7` (explicit prefix: a bare build installs into `zig-out/`, overwriting the host binary people launch from there).
- **Release matrix**: `scripts/build-release.sh` (8 static profiles, musl, cortex_a7 etc.; ELF/ABI/checksums); `--verify-only` validates without compiling. `docs/BUILDS.md` for CPU/kernel reqs and C-only `-Dsoftfp`. Never execute foreign artifacts on build host.
- **Vendor oracle**: `vendor/moonraker/` is gitignored; restore the pinned checkout (`73e8d797660c`, `DEVELOPMENT.md` §1) before coverage/drift gates.
- **Conformance**: `conformance/replay.py` vs `conformance/golden/`.
- **Real-Klippy integration**: `.testenv/run-klippy.sh` (gitignored; native Linux MCU + Klippy via uv). Skips if `/tmp/klippy_uds` absent.
