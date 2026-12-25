# AGENTS.md: coding conventions for phobos

phobos is a memory-efficient Zig 0.17.1 reimplementation of Moonraker. Status: `TODO.md`, workflow: `DEVELOPMENT.md`, architecture: `docs/`, ledger: `docs/PROVENANCE.md`. This file is the per-session summary; `DEVELOPMENT.md`/`docs/STDLIB.md` are authoritative where they differ; fix drift here when you touch the area. Re-verify claims against the tree (paths, commands, APIs) before trusting a line.

> Load-bearing: `Core` is non-reentrant. Under it use `emitLocked`/`emitStatusLocked`, never `emit`, and never block on a network round-trip (§Concurrency). Never store per-request arena memory in long-lived state (§Ownership). Never weaken a gate to pass it (§Tests). No AI attribution (`DEVELOPMENT.md` §0).

## Project goals

- **Low memory use**: static musl binaries (primary target 32-bit ARM Cortex-A7; 8 release profiles, `scripts/build-release.sh`). Measurements in `docs/MEMORY.md` and `docs/PERFORMANCE.md`. Reproduce: `scripts/measure-memory.sh`.
  - fixed/stack/caller-provided buffers; `std.heap` only when the size is unbounded
  - per-request arena freed on return; no long-lived caches for cheap recomputation
  - bound every buffer/ring/queue; no unbounded growth
  - no per-item heap churn in hot paths; reuse, stream
  - a new dependency or large static table needs a memory justification

- **100% Moonraker API parity** (surface + behavior). Coverage gates + conformance oracle must stay green.

- **Idiomatic Zig**: `comptime`/`@typeInfo` for tables/dispatch; exhaustive `switch` on owned enums/tagged unions (no `else`); cross-enum maps keep an `else` arm (e.g. `fromHttp` in `src/server/enums.zig`); explicit error sets with `try`/`errdefer`; slices over pointers; `defer` cleanup.

## Zig 0.17.1 constraints

Absent in 0.17.1 (compiler-verified): `std.fs.cwd`, `std.posix.access`, `std.Thread.Mutex`, `std.Thread.sleep`, `std.net`, `@atomicLoad`/`@atomicStore`. `std.Thread.spawn`/`join` exist. `std.fs` keeps only deprecated `path` aliases.

- **I/O**: `std.Io.Dir.cwd().<op>(io, ...)` for files; `std.Io.net` for sockets; async/sleep and `std.Io.Mutex` via the threaded `io` handle; `std.atomic.Value(T)` for cross-thread flags.
- **Builtins**: stay on the stdlib/native forms already used under `src/` (e.g. `@typeInfo(T).@"struct".field_names`, `@import("builtin") as builtin`, `@memcpy`/`@memset`); atomics via `std.atomic.Value(T)` only (no `@atomicLoad`/`@atomicStore` in tree). Comptime tables/dispatch from tagged unions; `inline for` over spec arrays.
- **No raw OS**: no syscalls, no fork/exec, no `std.os`/`std.posix`/raw libc unless there is no Zig API. Platform exceptions stay behind local wrappers. The platform-adapter table in `docs/STDLIB.md` is authoritative, except for process-group kill, stdout FIFO probe, and listener socket setup. The exceptions: termios (`serial.zig`; test-only PTY fixture in `testutil/pty.zig`), system identity + V4L2 (`machine.zig`, `video_modes.zig`), CAN (`canbus.zig`), GPIO (`gpio_input.zig`), inotify (`file_observer.zig`), `ip -json` address enumeration (`machine.zig`), local WebSocket client masking (`ws_client.zig`), `statvfs`/`localtime` C shims (`disk_usage.c`, `local_time.c`), SQLite bindings (`sqlite_c.zig`), process-group kill (`util/process.zig`), stdout FIFO probe (`main.zig`, `std.c.statx`), SIGTERM handler (`main.zig`, `std.posix.sigaction`), raw listener socket setup including `TCP_NODELAY`+`TCP_USER_TIMEOUT`+`SO_REUSEADDR` (`transport/listener.zig`, via `std.c.socket`/`bind`/`listen`/`setsockopt`), non-blocking stream sends (`util/socket_deadline.zig`, `std.c.sendmsg`). `std.os.linux` constants/helpers inside those wrappers are fine; no new syscall surface outside.
- **Paths/addresses**: socket addresses from `socket.address`; file roots via `file_manager.Resolved` (mutate via checked handles, atomic replace; never open its lexical `abs`). Timestamps: `std.Io.Clock`; secrets: `io.randomSecure` (propagate errors). Pass startup `io` through constructors; store early `io` in a `clock_io` field (see `DEVELOPMENT.md` §8).
- **Timers**: `std.Io.Event.waitTimeout` with absolute deadline; loop on `error.Timeout` until the deadline passes (spurious wakes are possible, see `util/sleep.zig` `untilStopped`, which caps native deadlines at one day). Signal event before joining worker.
- **Stdlib**: use `std.mem.find*`/`findScalar` (not the `indexOf*` aliases). `std.mem.print`/`printSentinel` for fixed buffers, `Allocator.print` for owned strings; `std.fmt.allocPrint`/`bufPrint` exist in 0.17.1 but prefer those two; remaining uses are in `test {}` blocks. `std.heap` only when fixed buffers are insufficient. Prefer `@typeInfo(T).@"struct".field_names` over `std.meta.fieldNames(T)` in new code. `std.heap.DebugAllocator` is deprecated in favor of `std.heap.SafeAllocator` (used directly in tests; the startup allocator `init.gpa` is the checked allocator in Debug/ReleaseSafe); do not add new `DebugAllocator` uses. Choices + exceptions: `docs/STDLIB.md`.

## Ownership & allocators

- A function that allocates documents who frees.
- `App.setParsedConfig` consumes the parser even on error (components borrow config strings).
- Caller-provided buffers for hot paths/config serialization.
- `defer`/`errdefer` throughout.
- Known bug patterns:
  - a `StringHashMap` key and a struct field from the same source need separate allocations, or `deinit` double-frees
  - a setter that replaces an owned slice must free the old one
  - the `*Locked` emit variants (`NotifyBus.emitLocked`/`emitStatusLocked`) assume that the Core lock is held

- **Allocator lifetime** (main UAF/leak source):
  - never store per-request/per-message arena memory in long-lived structures (maps, caches, `last_value`). Dupe into the stable owner (`self.gpa`).
  - the caller owns deep-copy results: free the result of `json_value.deepCopy(alloc, v)` with `json_value.free(alloc, copy)` (depth-guard untrusted input first; both in `src/json/value.zig`). `Sensor.replaceMeasurements`, `snapshotValues` and `deinit` free the previous keys with the allocator they are given: always pass the owning `SensorCtx.gpa`.
  - free map keys/values with their allocator. When a snapshot map aliases another map's entries, don't `clearRetainingCapacity` (leaks); deep-copy and free, or free entries explicitly.

- **Slices**: `[]const u8`/`[]u8` internally; `[*:0]const u8` only at C boundaries; `std.mem.span()` only there (in shipped code, `sqlite_store.zig` uses it to copy a SQLite column name and bounds another via `[0..key_len]`).
- **Enums**: no shared `count`/`toIndex`/`fromIndex`/`toStr`/`label` convention exists; follow the enum's own methods (e.g. `RequestType.prefix()`/`fromHttp()` in `src/server/enums.zig`); out-of-range must return a safe default or null, never panic.
- **Errors**: return `!T`/`!void`; `catch return` on non-critical paths. `catch {}` only for best-effort teardown/cleanup (shutdown, cancel/join, socket/process kill, close, log/error-response writes), fire-and-forget notification/handle calls whose failure is already logged internally, and tests/fuzz drivers; shipped logic otherwise propagates or logs; no empty catch as a default in new shipped logic.

## Concurrency

- Teardown mutexes with `lockUncancelable` (not `lock(io) catch {}`).
- The `Core` mutex (`src/server/core.zig`) serializes handlers + notification fan-out; background tasks run outside. **Non-reentrant**: under Core use `emitLocked`/`emitStatusLocked`, never `emit`. Inbound background work that mutates shared state or emits uses `core.run(io, fn, args)`. A task that a Core holder cancels and joins takes Core with `lockCancelable`, never `lock`/`run`.
- Klippy callbacks (`on_state`, `on_status`, `on_gcode`) run under Core on the reader (method frames enter via `core.run(io, dispatchRemoteMethod, ...)`; `on_status` re-enters via `core.run` in `App.onKlippyStatus`; replies bypass Core to per-id waiters). Copy borrowed values or enqueue; no Klippy round-trips from callbacks. `refreshSubscriptions` is off Core (`call(..., null, ...)`; caller must be off Core).
- Frames to a WebSocket client go through its `Outbox` (`src/server/outbox.zig`). Under Core use `.queue`, which never waits for the client; `.wait` is for replies off Core. A connection used without the registry mutex is pinned (`Connections.pin`/`unpin`); `remove` defers the free. Lock order: registry mutex, then outbox mutex.
- Never select an entry, drop the lock and then act on the entry without pinning it (UAF).
- Store every spawned thread/future referencing ctx state; join before freeing that state. Stop with atomic flag; `shutdown(.recv)` unblocks a read before join; signal the stop event (`util/sleep.zig` `untilStopped`) before joining.
- **Never block on a network round-trip while holding Core** (deadlock). Klippy bridge pattern (`src/components/klippy_connection.zig`): `request` (Core held) calls the private `call(method, params_json, .{ .release = self.bus.core }, alloc)`, which unlocks Core for write+wait and relocks before it returns; off-Core callers use `requestOffCore`/`requestQuiet`, which leave `release` null. Reuse it.
- Requests of one WebSocket start in order; the next one starts when the running one ends or calls `turn.pass()` (`src/server/turn.zig`). Klippy requests pass after their frame is written, off-Core handlers pass at the start unless `ApiDef.brief`. Set `brief` when later requests may depend on the effect, and pass once that has started (own lock or ticket taken, request sent), before slow work. A handler that waits long for anything else must pass too. `printer.emergency_stop` overtakes all of them and must never wait for Core, a client socket or a limit.
- Background threads: default stack is 16 MiB, wasteful on Cortex-A7. Pass `.{ .stack_size = 1 << 20 }` to `std.Thread.spawn`.

## Process spawning

- Prefer `util/process.zig` `run` for subprocesses in shipped paths (bounds output; deadline includes pipe-close; raw `std.process.run` waits unbounded after pipes close). There is no direct `std.process.run`/`spawn` in shipped code, with one exception below; the remaining direct uses are `util/process.zig` internals (`spawn`), `NativeFixture.run` in `analysis.zig` (test-only), and test-only openssl/socat fixtures (`ws_client.zig`/`mqtt_client.zig`). Timelapse render goes through the injected `RunFn` (`runProcess` calls `process.run`), raced via `runCancelable`; tests may use `process.run`. One shipped exception: `machine.zig` `runPasswordCheck` (piped stdin/stdout, own process group, stdout drain raced via `Io.Select`). Keep that pattern; don't copy raw spawn elsewhere.
- `server.restart` replaces the process image with `std.process.replace` (`exitAfterStop` in `src/main.zig`), refused during a print or an update. Open every descriptor close-on-exec; `tools/release/restart_smoke.py` checks it.
- Mockable command runner (`machine.zig` `RunCmdFn`) for unit testing; tests must install it (see `src/testutil/server.zig`) so no real `systemctl` runs.
- `/machine/reboot` and `/machine/shutdown` are deliberate no-ops returning `ok` (`machine.zig`); never wire `systemctl reboot/poweroff`, `shutdown` or `reboot` behind a flag. `apt-get`/`pip` run only through an installed `update_ctx.shell` runner (null by default, which gives `NoPackageProvider`); never invoke them directly.

## Tests

- Python tests: pass `--basetemp=.scratch/<name>` (pytest's default temp tree can escape the repo / exceed socket-path limits); captures/data/build prefixes under `.scratch/`; terminate only created child PIDs.
- Temperature sampling and auto-refresh start only in the daemon entry (`src/main.zig` calls `data_store_ctx.startSampling(io)`/`sensor_ctx.startSampler()`/`update_ctx.startWorkers()`); tests tick synchronously (`addSamples` in `data_store.zig`, `tickAutoRefresh` on UpdateCtx); no sampler uses the testing allocator. The temperature store has no thread: updates and reads add the samples due since the last one.
- Never weaken a quality gate to pass it: do not lower coverage baselines, re-pin hashes, or skip failing tests instead of fixing the code. Regenerate a baseline only after implementing the upstream delta (`DEVELOPMENT.md` §6).
- Tests at module bottom (`test { ... }` blocks). **Every function: unit + fuzz test** (project rule; `DEVELOPMENT.md` §0/§7). Pure tests for parsers/helpers; fuzz harnesses deterministic + bounded.
- Run tests under `std.testing.allocator` (catches leaks/double-frees) and exercise allocation paths with it (arenas hide bugs).
- Update tests: local temp repos only; never the checkout's `origin` or a real deployment.
- Fixtures (datadirs, configs, sockets, fake sysfs, missing paths): `std.testing.tmpDir` (never fixed `/tmp`/cwd; datadirs must be absolute: `App.init(alloc, io, data_path)` rejects relative). Path strings into a tmp dir (sockets, configs, device paths) come from `src/testutil/tmp_path.zig` `path(buf, &tmp, name)`, which stays cwd-relative so a socket fits the 108-byte `sun_path`; never build them from the deprecated `TmpDir.parent_dir_path`. Every wait has a deadline.
- The Klippy sim (`src/testutil/klippy_sim.zig`) doesn't reproduce continuous status flood/backpressure, so it hides bridge concurrency bugs. Validate on a real printer: cross-compile, deploy via SSH, symlink `/tmp/klippy_uds -> /tmp/uds`, run on a port other than 7125, send read-only requests, then kill it and remove the symlink. Diagnose hangs: `/proc/<pid>/task/*/wchan` (`unix_stream_read_generic` = blocked read, `futex_wait_queue_me` = lock contention).
- **Single-file `zig test` only works when the file (and its transitive imports) contains no `../` imports**. Verified single-file-capable: `src/util/sleep.zig`, `src/jsonrpc.zig`, `src/server/core.zig`, `src/store/datastore.zig`, `src/json/value.zig`, `src/server/enums.zig` (full capable/not-capable lists: `DEVELOPMENT.md` §2). For other files use `zig build test` (optionally `-Dtest-filter="<text>"`, substring match); for capable files `zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target x86_64-linux-musl --test-filter "<text>" <file>` (pin musl + hermetic caches; plain `zig test <file>` defaults to the host ABI and ambient caches). The prebuilt `phobos-tests` artifact (`scripts/test.sh`) takes no filter flag at runtime (rejects `--test-filter`); filter at build time instead. Re-verify a file's status before trusting any list (a transitive `../` import added later silently breaks it).

## Build

- `build.zig` defaults the native target to musl (`standardTargetOptions(.{ .default_target = .{ .abi = .musl } })`), so plain `zig build` works on a musl-capable host; never force a glibc target.
- Reproducible builds: scripts pass `--seed=0` and `.scratch/` prefixes (`scripts/test.sh`, `scripts/build-release.sh`); don't add ad-hoc build dirs.

## Quick reference

- **DataStore**: `[database] backend` = `sqlite` (default, compiles `vendor/sqlite/`) | `file` (pure-Zig JSON via Zig I/O; binary still links SQLite).
- **Test suite**: `scripts/test.sh Debug|ReleaseSafe|ReleaseFast` (`phobos-tests` under `.scratch/tests-<mode>/`; no runtime filter, see Tests). Full CI locally: `scripts/check.sh`.
- **CI**: `.github/workflows/ci.yml` (`docs/CI.md`); Python via `uv sync --locked`.
- **CLI**: see `src/main.zig` `usage_text`/`renderSchema` (authoritative; do not duplicate). Non-obvious: `schema [command]` takes no config/data-path/socket; `-o/--output` (`auto`=text even piped) read wherever it appears; `--config`+`--dump-api` is a usage error; `-h` wins over argument errors; listener sets SO_REUSEADDR only (no SO_REUSEPORT), so a port in use fails at startup. Exit 2=usage, 1=failure; `-o json` errors are one `{"error":{...}}` line (see `main.zig`).
- **Coverage gates** (100%, both profiles + generated table): `tools/coverage.sh`. Manual equivalent and rationale: `DEVELOPMENT.md` §6 / `scripts/check.sh`.
- **Release** (LTO, stripped): `-Doptimize=ReleaseFast` (full LTO except Debug and `-Dsoftfp` builds, see `releaseLtoMode` in `build.zig`).
- **Cross-compile**: `zig build --seed=0 --cache-dir .scratch/zig-cache -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7 -Doptimize=ReleaseFast --prefix .scratch/cortex-a7` (explicit prefix: a bare build installs into `zig-out/`, overwriting the host binary people launch from there).
- **Release matrix**: `scripts/build-release.sh` (8 static profiles, musl, cortex_a7 etc.; ELF/ABI/checksums); `--verify-only` validates without compiling. `docs/BUILDS.md` for CPU/kernel reqs and C-only `-Dsoftfp`. Never execute foreign artifacts on the build host.
- **Vendor oracle**: `vendor/moonraker/` is gitignored; restore the pinned checkout (`73e8d797660c`, `DEVELOPMENT.md` §1) before regenerating the API baseline (`DEVELOPMENT.md` §6). `tools/coverage.sh` and the `diff` gate run from the committed baseline and need no vendor checkout.
- **Conformance**: `conformance/replay.py` vs `conformance/golden/`.
- **Real-Klippy integration**: `.testenv/run-klippy.sh` (gitignored; native Linux MCU + Klippy via uv). Skips if `/tmp/klippy_uds` absent.
