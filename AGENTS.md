# AGENTS.md: coding conventions for phobos

Phobos is a memory-efficient Zig 0.17.1 Moonraker reimplementation. Status: `TODO.md`, workflow: `DEVELOPMENT.md`, architecture: `docs/`, ledger: `docs/PROVENANCE.md`. Per-session summary; `DEVELOPMENT.md`/`docs/STDLIB.md` are authoritative on conflict; fix drift when touching an area. Re-verify claims (paths, commands, APIs) against the tree before trusting them.

> Load-bearing: `Core` is non-reentrant—under it use `emitLocked`/`emitStatusLocked`, never `emit`; never block on a network round-trip holding Core (§Concurrency). Never store per-request arena memory in long-lived state (§Ownership). Never weaken a gate (§Tests). No AI attribution (`DEVELOPMENT.md` §0).

## Documentation & comments

Apply when adding or editing Markdown or code comments (scope to affected content and dependencies; do not trigger repo-wide reviews):
- Minimize wording without changing meaning, intent, precision, scope, applicability, or precedence.
- Remove redundancy, filler, and unnecessary qualifiers; consolidate overlaps.
- Preserve all constraints, invariants, requirements, prohibitions, exceptions, commands, paths, references, statuses, decisions, ordering, dependencies, and normative terms (MUST/SHOULD/MAY).
- Keep functional code, machine-readable directives, annotations, and tooling-sensitive comments unchanged.
- When semantic equivalence is uncertain, leave the text unchanged. Stop once further cuts yield negligible benefit or risk loss.

## Project goals

- **Low memory use**: static musl binaries (primary target: 32-bit ARM Cortex-A7; 8 release profiles, `scripts/build-release.sh`). Measurements: `docs/MEMORY.md`, `docs/PERFORMANCE.md`; reproduce: `scripts/measure-memory.sh`.
  - Fixed/stack/caller-provided buffers; `std.heap` only for unbounded sizes.
  - Per-request arena freed on return; no long-lived caches for cheap recomputation.
  - Bound every buffer/ring/queue; no per-item heap churn in hot paths (reuse, stream).
  - New dependencies or large static tables require memory justification.

- **100% Moonraker API parity** (surface + behavior). Coverage gates and conformance oracle must stay green.

- **Idiomatic Zig**: `comptime`/`@typeInfo` for tables/dispatch; exhaustive `switch` on owned enums/tagged unions (no `else`; cross-enum maps keep `else`, e.g. `fromHttp` in `src/server/enums.zig`); explicit error sets with `try`/`errdefer`; slices over pointers; `defer` cleanup.

## Zig 0.17.1 constraints

Absent in 0.17.1 (compiler-verified): `std.fs.cwd`, `std.posix.access`, `std.Thread.Mutex`, `std.Thread.sleep`, `std.net`, `@atomicLoad`/`@atomicStore`. `std.Thread.spawn`/`join` exist. `std.fs` retains only deprecated `path` aliases.

- **I/O**: `std.Io.Dir.cwd().<op>(io, ...)` (FS); `std.Io.net` (sockets); async/sleep and `std.Io.Mutex` via `io`; `std.atomic.Value(T)` for cross-thread flags.
- **Builtins**: match existing forms under `src/` (`@typeInfo(T).@"struct".field_names`, `@import("builtin") as builtin`, `@memcpy`/`@memset`); atomics via `std.atomic.Value(T)` only. Comptime tables/dispatch from tagged unions; `inline for` over spec arrays.
- **No raw OS**: no syscalls, fork/exec, `std.os`/`std.posix`/raw libc unless no Zig API exists. Exceptions (local wrappers; `docs/STDLIB.md` table is authoritative except process-group kill, stdout FIFO probe, listener socket setup): termios (`serial.zig`; test-only PTY `testutil/pty.zig`), system identity + V4L2 (`machine.zig`, `video_modes.zig`), CAN (`canbus.zig`), GPIO (`gpio_input.zig`), inotify (`file_observer.zig`), `ip -json` (`machine.zig`), WS client masking (`ws_client.zig`), `statvfs`/`localtime` C shims (`disk_usage.c`, `local_time.c`), SQLite (`sqlite_c.zig`), process-group kill (`util/process.zig`), stdout FIFO probe (`main.zig`, `std.c.statx`), SIGTERM handler (`main.zig`, `std.posix.sigaction`), raw listener socket + `TCP_NODELAY`/`TCP_USER_TIMEOUT`/`SO_REUSEADDR` (`transport/listener.zig`, `std.c.socket`/`bind`/`listen`/`setsockopt`), non-blocking sends (`util/socket_deadline.zig`, `std.c.sendmsg`). `std.os.linux` constants/helpers stay inside those wrappers; no new syscall surface outside.
- **Paths/addresses**: addresses from `socket.address`; file roots via `file_manager.Resolved` (checked handles, atomic replace; never open lexical `abs`). Timestamps: `std.Io.Clock`; secrets: `io.randomSecure` (propagate errors). Pass startup `io` through constructors; store early `io` in `clock_io` (`DEVELOPMENT.md` §8).
- **Timers**: `std.Io.Event.waitTimeout` with absolute deadline; loop on `error.Timeout` until elapsed (spurious wakes possible; `util/sleep.zig` `untilStopped` caps native deadlines at 1 day). Signal event before joining worker.
- **Stdlib**: `std.mem.find*`/`findScalar` (not `indexOf*`); `std.mem.print`/`printSentinel` (fixed buffers) and `Allocator.print` (owned strings; `std.fmt.allocPrint`/`bufPrint` exist in 0.17.1—remaining uses are in `test {}`). `std.heap` only when fixed buffers are insufficient. Prefer `@typeInfo(T).@"struct".field_names` over `std.meta.fieldNames(T)` in new code. `std.heap.DebugAllocator` is deprecated—use `std.heap.SafeAllocator` (used directly in tests; `init.gpa` is checked in Debug/ReleaseSafe); add no new `DebugAllocator` uses. Details/exceptions: `docs/STDLIB.md`.

## Ownership & allocators

- Allocating functions document who frees.
- `App.setParsedConfig` consumes parser even on error (components borrow config strings).
- Caller-provided buffers for hot paths/config serialization; `defer`/`errdefer` throughout.
- Known bug patterns: `StringHashMap` key + struct field sharing an allocation (`deinit` double-free); setter replacing owned slice without freeing old one; `*Locked` emits (`NotifyBus.emitLocked`/`emitStatusLocked`) called without Core held.
- **Allocator lifetime** (main UAF/leak source):
  - Never store per-request/per-message arena memory in long-lived state (maps, caches, `last_value`); dupe into stable owner (`self.gpa`).
  - Caller owns `json_value.deepCopy(alloc, v)` → free via `json_value.free(alloc, copy)` (depth-guard untrusted input first; `src/json/value.zig`). `Sensor.replaceMeasurements`, `snapshotValues`, and `deinit` free prior keys with the passed allocator: always pass owning `SensorCtx.gpa`.
  - Free map keys/values with their allocator. For snapshot maps aliasing another map's entries, do not call `clearRetainingCapacity` (leaks); deep-copy or free entries explicitly.
- **Slices**: `[]const u8`/`[]u8` internally; `[*:0]const u8` and `std.mem.span()` only at C boundaries (shipped `sqlite_store.zig` copies one column name via `span` and bounds another via `[0..key_len]`).
- **Enums**: no shared `count`/`toIndex`/`fromIndex`/`toStr`/`label` convention; follow each enum's methods (e.g. `RequestType.prefix()`/`fromHttp()` in `src/server/enums.zig`); out-of-range returns a safe default or null, never panics.
- **Errors**: return `!T`/`!void`; `catch return` on non-critical paths. `catch {}` only for best-effort teardown/cleanup (shutdown, cancel/join, socket/process kill, close, log/error-response writes), fire-and-forget calls already logged internally, and tests/fuzz drivers; shipped logic otherwise propagates or logs.

## Concurrency

- Teardown mutexes with `lockUncancelable` (not `lock(io) catch {}`).
- `Core` mutex (`src/server/core.zig`) serializes handlers + notification fan-out; background tasks run outside. **Non-reentrant**: under Core use `emitLocked`/`emitStatusLocked`, never `emit`. Background work mutating shared state/emitting → `core.run(io, fn, args)`. Tasks cancelled and joined by a Core holder take Core via `lockCancelable`, never `lock`/`run`.
- Klippy callbacks (`on_state`, `on_status`, `on_gcode`) run under Core on the reader (method frames enter via `core.run(io, dispatchRemoteMethod, ...)`; `on_status` re-enters via `core.run` in `App.onKlippyStatus`; replies bypass Core to per-id waiters). Copy borrowed values or enqueue; no Klippy round-trips in callbacks. `refreshSubscriptions` runs off Core (`call(..., null, ...)`).
- WebSocket frames go through `Outbox` (`src/server/outbox.zig`): `.queue` under Core (never waits on client); `.wait` for replies off Core. Pin connections used without the registry mutex (`Connections.pin`/`unpin`); `remove` defers free. Lock order: registry mutex, then outbox mutex.
- Never select-then-act across a dropped lock without pinning (UAF).
- Store and join every spawned thread/future referencing ctx state before freeing that state. Stop with atomic flag; `shutdown(.recv)` unblocks reads before join; signal stop event (`util/sleep.zig` `untilStopped`) before joining.
- **Never block on a network round-trip holding Core** (deadlock). Klippy pattern (`src/components/klippy_connection.zig`): `request` (Core held) calls `call(method, params_json, .{ .release = self.bus.core }, alloc)` (unlocks Core for write+wait, relocks on return); off-Core callers use `requestOffCore`/`requestQuiet` (`release` null). Reuse it.
- Per-WebSocket requests start in order; the next starts when the running one finishes or calls `turn.pass()` (`src/server/turn.zig`). Klippy requests pass after writing their frame; off-Core handlers pass at start unless `ApiDef.brief`. Set `brief` when later requests may depend on the effect, and pass once started (own lock/ticket taken, request sent) before slow work. Long-waiting handlers must pass too. `printer.emergency_stop` overtakes all requests and must never wait on Core, a client socket, or a limit.
- Background threads: pass `.{ .stack_size = 1 << 20 }` to `std.Thread.spawn` (default 16 MiB wastes memory on Cortex-A7).

## Process spawning

- Prefer `util/process.zig` `run` in shipped paths (bounded output; deadline includes pipe-close; raw `std.process.run` waits unbounded after pipes close). No direct `std.process.run`/`spawn` in shipped code except `machine.zig` `runPasswordCheck` (piped stdin/stdout, own process group, stdout drain raced via `Io.Select`—keep that pattern, don't copy raw spawn elsewhere); other uses are `util/process.zig` internals, `NativeFixture.run` (`analysis.zig`, test-only), and test-only openssl/socat fixtures (`ws_client.zig`/`mqtt_client.zig`). Timelapse render uses injected `RunFn` (`runProcess` → `process.run`) raced via `runCancelable`.
- `server.restart` replaces the process via `std.process.replace` (`exitAfterStop` in `src/main.zig`), refused during a print or update. Open every fd close-on-exec (`tools/release/restart_smoke.py` checks).
- Mockable runner (`machine.zig` `RunCmdFn`) for unit tests; tests must install it (`src/testutil/server.zig`) so no real `systemctl` runs.
- `/machine/reboot` and `/machine/shutdown` are deliberate no-ops returning `ok` (`machine.zig`); never wire `systemctl reboot/poweroff`, `shutdown`, or `reboot` behind a flag. `apt-get`/`pip` run only through an installed `update_ctx.shell` runner (null by default → `NoPackageProvider`).

## Tests

- Python tests: pass `--basetemp=.scratch/<name>`. Captures/data/build prefixes stay under `.scratch/`; kill only created child PIDs.
- Temperature sampling + auto-refresh start only in `src/main.zig` (`data_store_ctx.startSampling(io)`/`sensor_ctx.startSampler()`/`update_ctx.startWorkers()`); tests tick synchronously (`addSamples`, `tickAutoRefresh`); no sampler uses the testing allocator. The temperature store has no thread—updates/reads add due samples since the last call.
- Never weaken a quality gate (no lowering coverage baselines, re-pinning hashes, or skipping failing tests). Regenerate a baseline only after implementing the upstream delta (`DEVELOPMENT.md` §6).
- Tests at module bottom (`test { ... }`). **Every function: unit + fuzz test** (`DEVELOPMENT.md` §0/§7); fuzz harnesses deterministic + bounded. Run under `std.testing.allocator` (arenas hide leaks/double-frees).
- Update tests: local temp repos only; never checkout's `origin` or real deployments.
- Fixtures (datadirs, configs, sockets, fake sysfs, missing paths): `std.testing.tmpDir` (never fixed `/tmp`/cwd; `App.init(alloc, io, data_path)` requires absolute `data_path`). Build tmp-dir path strings via `src/testutil/tmp_path.zig` `path(buf, &tmp, name)` (cwd-relative to fit 108-byte `sun_path`; never use deprecated `TmpDir.parent_dir_path`). Every wait has a deadline.
- Klippy sim (`src/testutil/klippy_sim.zig`) hides status-flood/backpressure bugs. Validate on real printer: cross-compile, SSH deploy, symlink `/tmp/klippy_uds -> /tmp/uds`, run on port ≠ 7125, read-only requests, kill + remove symlink. Diagnose hangs: `/proc/<pid>/task/*/wchan` (`unix_stream_read_generic` = blocked read, `futex_wait_queue_me` = lock contention).
- **Single-file `zig test`** works only when the file and its transitive imports have no `../` imports (verified: `src/util/sleep.zig`, `src/jsonrpc.zig`, `src/server/core.zig`, `src/store/datastore.zig`, `src/json/value.zig`, `src/server/enums.zig`; full list: `DEVELOPMENT.md` §2). Re-verify before trusting. Run via `zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target x86_64-linux-musl --test-filter "<text>" <file>`; otherwise use `zig build test` (optional `-Dtest-filter="<text>"`). `phobos-tests` (`scripts/test.sh`) takes no runtime filter flag.

## Build

- `build.zig` defaults native target to musl (`standardTargetOptions(.{ .default_target = .{ .abi = .musl } })`); never force glibc.
- Reproducible builds: scripts pass `--seed=0` and `.scratch/` prefixes (`scripts/test.sh`, `scripts/build-release.sh`); don't add ad-hoc build dirs.

## Quick reference

- **DataStore**: `[database] backend` = `sqlite` (default, `vendor/sqlite/`) | `file` (pure-Zig JSON via Zig I/O; binary still links SQLite).
- **Test suite**: `scripts/test.sh Debug|ReleaseSafe|ReleaseFast` (`.scratch/tests-<mode>/phobos-tests`; build-time filtering only). Full CI locally: `scripts/check.sh`.
- **CI**: `.github/workflows/ci.yml` (`docs/CI.md`); Python via `uv sync --locked`.
- **CLI**: `src/main.zig` `usage_text`/`renderSchema` (authoritative). Non-obvious: `schema [command]` takes no config/data-path/socket; `-o/--output` (`auto`=text even piped) read anywhere; `--config`+`--dump-api` is a usage error; `-h` wins over arg errors; listener sets `SO_REUSEADDR` only (no `SO_REUSEPORT`). Exit 2=usage, 1=failure; `-o json` errors emit one `{"error":{...}}` line.
- **Coverage gates** (100%, both profiles + generated table): `tools/coverage.sh` (`DEVELOPMENT.md` §6 / `scripts/check.sh`).
- **Release** (LTO, stripped): `-Doptimize=ReleaseFast` (full LTO except Debug and `-Dsoftfp`; see `releaseLtoMode` in `build.zig`).
- **Cross-compile**: `zig build --seed=0 --cache-dir .scratch/zig-cache -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7 -Doptimize=ReleaseFast --prefix .scratch/cortex-a7` (explicit prefix avoids overwriting `zig-out/`).
- **Release matrix**: `scripts/build-release.sh` (8 static musl profiles; ELF/ABI/checksums; `--verify-only` skips compiling). CPU/kernel reqs + C-only `-Dsoftfp`: `docs/BUILDS.md`. Never execute foreign artifacts on build host.
- **Vendor oracle**: `vendor/moonraker/` (gitignored; pinned `73e8d797660c`, `DEVELOPMENT.md` §1) is needed only to regenerate the API baseline (`DEVELOPMENT.md` §6), not for `tools/coverage.sh` or `diff`.
- **Conformance**: `conformance/replay.py` vs `conformance/golden/`.
- **Real-Klippy integration**: `.testenv/run-klippy.sh` (gitignored; skips if `/tmp/klippy_uds` absent).
