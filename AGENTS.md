# AGENTS.md: coding conventions for phobos

Phobos is a memory-efficient Zig 0.17.1 reimplementation of Moonraker. Status: `TODO.md`, workflow: `DEVELOPMENT.md`, architecture: `docs/`, ledger: `docs/PROVENANCE.md`. This file is the per-session summary; `DEVELOPMENT.md`/`docs/STDLIB.md` are authoritative where they differ — fix drift here when you touch the area.

> Load-bearing: `Core` is non-reentrant — under it use `emitLocked`/`emitStatusLocked`, never `emit`/`emitStatus`; never block on a network round-trip holding Core. Never store per-request arena memory in long-lived state. Never weaken a gate (coverage baseline, hash pin, test) to pass it. Details below; `DEVELOPMENT.md` §4 is authoritative.

## Project goals

- **Low memory use**: static musl binary on 32-bit ARM Cortex-A7. Measurements in `docs/MEMORY.md` and `docs/PERFORMANCE.md`. Reproduce: `scripts/measure-memory.sh`.
  - fixed/stack/caller-provided buffers; `std.heap` only when size unbounded
  - per-request arena freed on return; no long-lived caches for cheap recomputation
  - bound every buffer/ring/queue; no unbounded growth
  - no per-item heap churn in hot paths; reuse, stream
  - new dependency/large static table needs memory justification

- **100% Moonraker API parity** (surface + behavior). Coverage gates + conformance oracle must stay green.

- **Idiomatic Zig**: `comptime`/`@typeInfo` for tables/dispatch; exhaustive `switch` on enums/tagged unions (no `else`); explicit error sets with `try`/`errdefer`; slices over pointers; `defer` cleanup; move work to comptime.

## Zig 0.17.1 constraints

Absent in 0.17.1 (compiler-verified): `std.fs.cwd`, `std.posix.access`, `std.Thread.Mutex`, `std.Thread.sleep`, `std.net`, `@atomicLoad`/`@atomicStore`. Use `std.Io.Mutex`, `std.atomic.Value(T)`. `std.Thread.spawn`/`join` and `std.Io.Dir.cwd()` exist. `std.fs` keeps only deprecated `path` aliases; use `std.Io.Dir.cwd()`.

- **I/O**: `std.Io.Dir.cwd().<op>(io, ...)` for FS; `std.Io.net` for sockets; async/sleep via threaded `io` handle. No `std.fs.cwd()`, `std.net` (deleted in 0.17), `std.Thread.sleep`, `std.Thread.Mutex`.
- **Builtins**: `@typeInfo(T).@"struct".field_names`, `@typeInfo`, `@TypeOf`, `@import("builtin")` as `builtin`, `@intCast`, `@fromBackingInt`, `@backingInt`, `@memcpy`, `@memset`; atomics via `std.atomic.Value(T)` (no `@atomicLoad`/`@atomicStore` use in tree). Comptime tables/dispatch from tagged unions; `inline for` over spec arrays.
- **No raw OS**: no syscalls, no fork/exec, no `std.os`/`std.posix`/raw libc unless no Zig API. Platform exceptions (behind local wrappers): termios (`serial.zig`), system identity (`machine.zig`), V4L2 (`machine.zig`, `video_modes.zig`), CAN (`canbus.zig`), GPIO (`gpio_input.zig`), inotify (`file_observer.zig`), `statvfs`/`localtime` C shims, `TCP_NODELAY`+`SO_REUSEADDR` (`transport/listener.zig`). See `docs/STDLIB.md` (platform-adapter table is authoritative; choices + exceptions there).
- **Paths/addresses**: socket addresses from `socket.address`; file roots via `file_manager.Resolved` (mutate via checked handles, atomic replace; never open its lexical `abs`). Timestamps: `std.Io.Clock`; secrets: `io.randomSecure` (propagate errors). Pass startup `io` through constructors; `clock_io` for early clocks.
- **Timers**: `std.Io.Event.waitTimeout` with absolute deadline; loop on `error.Timeout` until the deadline passes (spurious wakes are possible — see `util/sleep.zig` `untilStopped`, which caps native deadlines at one day). Signal event before joining worker.
- **Stdlib**: prefer `std.mem.find*`/`findScalar`/`indexOfScalar` (0.17 keeps `indexOf*` as deprecated aliases of `find*` — new code uses `find*`), `std.mem.print`/`printSentinel` (fixed buffers), `Allocator.print` (owned strings) or `std.fmt.allocPrint`/`bufPrint` (both still exist in 0.17.1 and are used in tree), `std.testing` (tests), `std.heap` only when fixed buffers insufficient. `std.meta.fieldNames(T)` still exists (prefer `@typeInfo(T).@"struct".field_names` in new code); `std.heap.DebugAllocator` is deprecated in favor of `std.heap.SafeAllocator` (this repo's checked allocator) — do not add new uses. Choices + exceptions: `docs/STDLIB.md`.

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
  - caller owns deep-copy results: `json_value.deepCopy(alloc, v)` → free with `json_value.free(alloc, copy)` (depth-guard untrusted input first; both in `src/json/value.zig`). `Sensor.setMeasurement(self, alloc, param, value)` dupes only new keys into `last_measurements` with `alloc` (existing keys keep their original allocator); `snapshotValues` likewise re-dupes with its `alloc` and frees old `last_value` keys with that same `alloc` (see `snapshotValues`/`emitSensorUpdate` in `sensor.zig`, which pass `self.gpa`) — caller must pass the Sensor's stable allocator consistently, keeps nothing and frees nothing; sensor state is freed by `Sensor.deinit` with that allocator, so never free it twice.
  - free map keys/values with their allocator. Snapshot map aliasing another map's entries → don't `clearRetainingCapacity` (leaks); deep-copy and free, or free entries explicitly.

- **Slices**: `[]const u8`/`[]u8` internally; `[*:0]const u8` only at C boundaries; `std.mem.span()` only there.
- **Enums**: no shared `count`/`toIndex`/`fromIndex`/`toStr`/`label` convention exists — follow the enum's own methods (e.g. `RequestType.prefix()`/`fromHttp()` in `server/enums.zig`); out-of-range must return a safe default or null, never panic.
- **Errors**: return `!T`/`!void`; `catch return` on non-critical paths; no silent `catch {}` outside known best-effort (e.g., hardware writes after state commit).

## Concurrency

- `std.Io.Mutex` via `io` handle (`lockUncancelable(io)`/`unlock(io)`); `std.atomic.Value(T)` for cross-thread flags. Teardown: `lockUncancelable` (not `lock(io) catch {}`).
- `Core` mutex (`src/server/core.zig`) serializes handlers + notification fan-out; background tasks run outside. **Non-reentrant**: under Core use `emitLocked`/`emitStatusLocked`, never `emit`/`emitStatus`. Inbound background work mutating shared state/emitting → `core.run(io, fn, args)`.
- Klippy callbacks (`on_state`, `on_status`, `on_gcode`) run under Core on reader. Copy borrowed values or enqueue; no round trips. Internal subscription refresh off Core.
- Fan-out over concurrently removable connections: don't hold registry lock across blocking writes. Pin (refcount++), release, write, re-lock, drop refs; `remove` defers free while pinned. See `Connections.broadcast` (`src/server/connections.zig`).
- Never select-then-act across dropped lock without pinning (UAF).
- Store every spawned thread/future referencing ctx state; join before freeing that state. Stop with atomic flag; `shutdown(.recv)` unblocks a read before join; signal the stop event (`util/sleep.zig` `untilStopped`) before joining.
- **Never block on a network round-trip while holding Core** (deadlock). Klippy bridge: persistent reader drains socket continuously, routes replies to per-id waiters; `KlippyCtx.request` (holding Core) calls private `call(..., release = self.bus.core, ...)` (source: `src/components/klippy_connection.zig` (`call`, `request*`)), which unlocks Core for write+wait and relocks before returning; off-Core callers use `requestOffCore`/`requestQuiet` with `release = null`. Reuse this pattern.
- Background threads: default stack is 16 MiB — wasteful on Cortex-A7. Pass `.{ .stack_size = 1 << 20 }` to `std.Thread.spawn`.

## Process spawning

- Prefer `util/process.zig` `run` for subprocesses (bounds output; deadline includes pipe-close time — raw `std.process.run` waits unbounded after pipes close). Direct `std.process.run` in shipped (non-test) paths: none — only `util/process.zig` itself and `analysis.zig`'s test-only `NativeFixture.run` (reachable only from tests; do not copy it into shipped paths). Tests may use raw `std.process.run` (e.g. `ws_client.zig`/`mqtt_client.zig` openssl generation).
- Mockable command runner (`machine.zig` `RunCmdFn`) for unit testing; tests must install it (see `testutil/server.zig`) so no real `systemctl` runs.
- `/machine/reboot` and `/machine/shutdown` are deliberate no-ops returning `ok` (`machine.zig`) — never wire `systemctl reboot/poweroff`, `shutdown` or `reboot` behind a flag. `apt-get`/`pip` run only through an installed `update_ctx.shell` runner (null by default → `NoPackageProvider`); never invoke them directly.

## Tests

- Python tests: pass `--basetemp=.scratch/<name>` (pytest's default temp tree can escape the repo / exceed socket-path limits); captures/data/build prefixes under `.scratch/`; terminate only created child PIDs.
- Temperature sampling + auto-refresh start only in daemon entry (`main.zig` calls `data_store_ctx.startSampler()`/`sensor_ctx.startSampler()`/`update_ctx.startAutoRefresh()`); tests tick synchronously (`sampleTemperatures` on DataStoreCtx, `tickAutoRefresh` on UpdateCtx); no sampler uses testing allocator.
- Never weaken a quality gate to pass it: do not lower coverage baselines, re-pin hashes, or skip failing tests instead of fixing the code. Regenerate a baseline only after implementing the upstream delta (`DEVELOPMENT.md` §6).
- Tests at module bottom (`test { ... }` blocks). **Every function: unit + fuzz test** (project rule; `DEVELOPMENT.md` §0/§7). Pure tests for parsers/helpers; fuzz harnesses deterministic + bounded.
- Tests under `std.testing.allocator` (catches leaks/double-frees); exercise allocation paths with it (arenas hide bugs).
- Update tests: local temp repos only; never checkout's `origin` or real deployment.
- Fixtures (datadirs, configs, sockets, fake sysfs, missing paths): `std.testing.tmpDir` (never fixed `/tmp`/cwd; datadirs must be absolute — `App.init(alloc, io, data_path)` rejects relative). Unix sockets: build the path as `{TmpDir.parent_dir_path}/{tmp.sub_path}/<name>` (i.e. `.zig-cache/tmp/<sub_path>/<name>`, fits 108-byte `sun_path`); never use the absolute tmp path for a socket. Every wait has deadline.
- Klippy sim (`src/testutil/klippy_sim.zig`) doesn't reproduce continuous status flood/backpressure → hides bridge concurrency bugs. Validate on real printer: cross-compile, deploy via SSH, symlink `/tmp/klippy_uds -> /tmp/uds`, run on port ≠ 7125, read-only requests, kill + remove symlink. Diagnose hangs: `/proc/<pid>/task/*/wchan` (`unix_stream_read_generic` = blocked read, `futex_wait_queue_me` = lock contention).
- **Single-file `zig test` only works when the file (and its transitive imports) contains no `../` imports** — e.g. `src/config/backend.zig`, `src/util/sleep.zig`, `src/jsonrpc.zig`, `src/server/core.zig`, `src/store/datastore.zig` work (also `src/config/confighelper.zig`, `src/server/enums.zig`, `src/json/{value,params}.zig`); `src/components/*`, `src/server/{connections,methods,notify,registry}.zig`, `src/store/{sqlite_store,file_store}.zig`, `src/oracle/*`, `src/testutil/*`, `src/transport/*` fail with "import of file outside module path". For those use `zig build test` (optionally `-Dtest-filter="<text>"`, substring match) or `zig test --test-filter "<text>" <file>` for single-file-capable files (`zig test -target x86_64-linux-musl src/<f.zig>` for files with no `../` imports; musl target not required when host default works). The prebuilt `phobos-tests` artifact (`scripts/test.sh`) takes no filter flag at runtime (rejects/panics on `--test-filter`) — filter at build time instead.

## Build

- Explicit link/backend choices.
- `build.zig` defaults the native target to musl (`standardTargetOptions(.{ .default_target = .{ .abi = .musl } })`), so plain `zig build` works on a musl-capable host; never force a glibc target.
- Project-local cache/config for reproducible tests.

## Quick reference

- **DataStore**: `[database] backend` = `sqlite` (default, compiles `vendor/sqlite/`) | `file` (pure-Zig JSON via Zig I/O; binary still links SQLite).
- **Test suite**: `scripts/test.sh Debug|ReleaseSafe|ReleaseFast` (`phobos-tests` under `.scratch/tests-<mode>/`; no runtime filter — see Tests). Full CI locally: `scripts/check.sh`.
- **CI**: `.github/workflows/ci.yml` (`docs/CI.md`); Python via `uv sync --locked`.
- **CLI** (`src/main.zig` `usage_text`/`renderSchema` — verify there, not here): `schema [command]` (CLI Spec 0.3, no config/data-path/socket; command `schema|version|dump-api|serve`, wrong path = usage error); `-o/--output` = `auto|text|json` (`auto`=text on pipe, stays text piped), read wherever it appears; `--compat` = `moonraker|forge-x` (default `moonraker`); `--dump-api`=API JSON doc to stdout (`--config`+`--dump-api` = usage error); `--version`=`phobos <version> (<build mode>)`, `-o json --version`=`{"version":...}` (build mode also in startup log). Errors: stderr `phobos: error: ...` + hint line, or with `-o json` one `{"error":{"kind","message","hint","details"}}` line (`details` omitted when empty); exit 2=`usage`, 1=`failure`. `-h` wins over argument errors. Listener sets SO_REUSEADDR only, so a port in use fails at startup.
- **Coverage gates** (100%, both profiles + generated table): `tools/coverage.sh` (builds Debug into `.scratch/coverage-build`, dumps both profiles to `.scratch/api-dump.json` / `.scratch/forge-x-dump.json`, runs both `api_scanner coverage` gates and `api_scanner table --check`). Manual equivalent: `mkdir -p .scratch && zig build -Doptimize=Debug && zig-out/bin/phobos -d "$PWD/.scratch/api-dump-data" --dump-api > .scratch/api-dump.json && zig-out/bin/phobos --compat forge-x -d "$PWD/.scratch/forge-x-data" --dump-api > .scratch/forge-x-dump.json && PYTHONPATH=tools uv run --locked python -m api_scanner coverage --baseline api/api_surface.json --phobos .scratch/api-dump.json && PYTHONPATH=tools uv run --locked python -m api_scanner coverage --baseline api/forge_x_surface.json --phobos .scratch/forge-x-dump.json && PYTHONPATH=tools uv run --locked python -m api_scanner table --phobos .scratch/api-dump.json --check` (`scripts/check.sh` runs the same gates plus the generated-table check).
- **Release** (LTO, stripped): `-Doptimize=ReleaseFast` (full LTO except Debug and `-Dsoftfp` builds — see `releaseLtoMode` in `build.zig`).
- **Cross-compile**: `zig build -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7 -Doptimize=ReleaseFast`.
- **Release matrix**: `scripts/build-release.sh` (8 static profiles, musl, cortex_a7 etc.; ELF/ABI/checksums); `--verify-only` validates without compiling. `docs/BUILDS.md` for CPU/kernel reqs and C-only `-Dsoftfp`. Never execute foreign artifacts on build host.
- **Conformance**: `conformance/replay.py` vs `conformance/golden/`.
- **Real-Klippy integration**: `.testenv/run-klippy.sh` (gitignored; native Linux MCU + Klippy via uv). Skips if `/tmp/klippy_uds` absent.
