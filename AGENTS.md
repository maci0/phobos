# AGENTS.md: coding conventions for phobos

phobos is a memory-efficient Zig 0.17.1 reimplementation of Moonraker. Status: `TODO.md`; workflow: `DEVELOPMENT.md`; architecture: `docs/`; ledger: `docs/PROVENANCE.md`. Per-session summary; `DEVELOPMENT.md` and `docs/STDLIB.md` are authoritative on conflict (fix drift here when touching an area). Re-verify claims against the tree (paths, commands, APIs) before relying on them.

> Load-bearing: `Core` is non-reentrant. Under it use `emitLocked`/`emitStatusLocked` (never `emit`) and never block on a network round-trip (§Concurrency). Never store per-request arena memory in long-lived state (§Ownership). Never weaken a gate to pass it (§Tests). No AI attribution (`DEVELOPMENT.md` §0).

## Project goals

- **Low memory**: static musl binaries (primary target: 32-bit ARM Cortex-A7; 8 release profiles in `scripts/build-release.sh`; measurements in `docs/MEMORY.md`, `docs/PERFORMANCE.md`; reproduce via `scripts/measure-memory.sh`). Use fixed/stack/caller-provided buffers (`std.heap` only for unbounded sizes), free per-request arenas on return, bound every buffer/ring/queue, avoid long-lived caches for cheap recomputation and per-item hot-path churn (reuse, stream), and justify any new dependency or large static table by memory cost.
- **100% Moonraker API parity** (surface + behavior); coverage gates and conformance oracle must stay green.
- **Idiomatic Zig**: `comptime`/`@typeInfo` for tables/dispatch; exhaustive `switch` on owned enums/tagged unions (no `else`); keep `else` on cross-enum maps (e.g. `fromHttp` in `src/server/enums.zig`); explicit error sets with `try`/`errdefer`; slices over pointers; `defer` cleanup.

## Documentation & comments

Evaluate all added or modified documentation and code comments before task completion, scoped to affected content and relevant dependencies (do not trigger unprompted repository-wide reviews):

- Maximize information density without altering meaning, intent, technical precision, scope, applicability, or precedence; prioritize accuracy, completeness, and clarity over brevity.
- Remove redundancy, filler, and verbose phrasing; consolidate overlapping statements.
- Preserve all constraints, invariants, requirements, prohibitions, exceptions, normative distinctions (`MUST`/`SHOULD`/`MAY`), qualifiers, ordering, dependencies, verification steps, paths, commands, references, statuses, and decisions.
- Preserve functional code, machine-readable directives, annotations, and tooling-sensitive comments unchanged.
- Never introduce assumptions, alter behavior, weaken requirements, or omit actionable information; leave content unchanged if semantic equivalence is uncertain or condensation yields negligible benefit.

## Zig 0.17.1 constraints

Absent in 0.17.1 (compiler-verified): `std.fs.cwd`, `std.posix.access`, `std.Thread.Mutex`, `std.Thread.sleep`, `std.net`, `@atomicLoad`/`@atomicStore`. `std.Thread.spawn`/`join` exist; `std.fs` keeps only deprecated `path` aliases.

- **I/O & atomics**: `std.Io.Dir.cwd().<op>(io, ...)` for files; `std.Io.net` for sockets; async/sleep and `std.Io.Mutex` via the threaded `io` handle; `std.atomic.Value(T)` for cross-thread flags/atomics.
- **Builtins**: stay on forms already used under `src/` (`@typeInfo(T).@"struct".field_names`, `@import("builtin") as builtin`, `@memcpy`/`@memset`); comptime tables/dispatch from tagged unions; `inline for` over spec arrays.
- **No raw OS**: no syscalls, fork/exec, `std.os`/`std.posix`, or raw libc unless no Zig API exists; isolate platform exceptions behind local wrappers. `docs/STDLIB.md`'s platform-adapter table is authoritative except for process-group kill, stdout FIFO probe, and listener socket setup. Exceptions: termios (`serial.zig`; test-only PTY in `testutil/pty.zig`), system identity + V4L2 (`machine.zig`, `video_modes.zig`), CAN (`canbus.zig`), GPIO (`gpio_input.zig`), inotify (`file_observer.zig`), `ip -json` address enumeration (`machine.zig`), local WebSocket client masking (`ws_client.zig`), `statvfs`/`localtime` C shims (`disk_usage.c`, `local_time.c`), SQLite bindings (`sqlite_c.zig`), process-group kill (`util/process.zig`), stdout FIFO probe (`main.zig`, `std.c.statx`), SIGTERM handler (`main.zig`, `std.posix.sigaction`), raw listener socket setup including `TCP_NODELAY`+`TCP_USER_TIMEOUT`+`SO_REUSEADDR` (`transport/listener.zig`, `std.c.socket`/`bind`/`listen`/`setsockopt`), non-blocking stream sends (`util/socket_deadline.zig`, `std.c.sendmsg`). `std.os.linux` constants/helpers inside those wrappers are allowed; add no syscall surface outside.
- **Paths/addresses/time/secrets**: socket addresses from `socket.address`; file roots via `file_manager.Resolved` (mutate via checked handles, atomic replace; never open its lexical `abs`). Timestamps: `std.Io.Clock`; secrets: `io.randomSecure` (propagate errors). Pass startup `io` through constructors; store early `io` in `clock_io` (`DEVELOPMENT.md` §8).
- **Timers**: `std.Io.Event.waitTimeout` with absolute deadline; loop on `error.Timeout` until the deadline passes (spurious wakes possible; see `util/sleep.zig` `untilStopped`, capping native deadlines at one day). Signal event before joining worker.
- **Stdlib**: use `std.mem.find*`/`findScalar` (not `indexOf*`). Prefer `std.mem.print`/`printSentinel` (fixed buffers) and `Allocator.print` (owned strings) over `std.fmt.bufPrint`/`allocPrint` (remaining uses are in `test {}`). Prefer `@typeInfo(T).@"struct".field_names` over `std.meta.fieldNames(T)` in new code. `std.heap.DebugAllocator` is deprecated in favor of `std.heap.SafeAllocator` (used directly in tests; startup `init.gpa` is checked in Debug/ReleaseSafe); add no new `DebugAllocator` uses. Full list/exceptions: `docs/STDLIB.md`.

## Ownership & allocators

- Document who frees every allocated return; use `defer`/`errdefer` and caller-provided buffers for hot paths/config serialization.
- `App.setParsedConfig` consumes the parser even on error (components borrow config strings).
- Known bug patterns:
  - A `StringHashMap` key and struct field from the same source need separate allocations to avoid double-free in `deinit`.
  - Setters replacing owned slices must free the previous slice.
  - `*Locked` emits (`NotifyBus.emitLocked`/`emitStatusLocked`) assume Core is held.
- **Allocator lifetime** (main UAF/leak source):
  - Never store per-request/per-message arena memory in long-lived state (maps, caches, `last_value`); dupe into the stable owner (`self.gpa`).
  - Caller frees `json_value.deepCopy(alloc, v)` with `json_value.free(alloc, copy)` (depth-guard untrusted input first; both in `src/json/value.zig`). Pass the owning `SensorCtx.gpa` to `Sensor.replaceMeasurements`, `snapshotValues`, and `deinit`.
  - Free map keys/values with their allocator. On snapshot maps aliasing another map's entries, do not `clearRetainingCapacity` (leaks); deep-copy and free, or free entries explicitly.
- **Slices**: `[]const u8`/`[]u8` internally; `[*:0]const u8` and `std.mem.span()` only at C boundaries (shipped code: `sqlite_store.zig` copies a SQLite column name and bounds another via `[0..key_len]`).
- **Enums**: no shared `count`/`toIndex`/`fromIndex`/`toStr`/`label` convention; follow each enum's methods (e.g. `RequestType.prefix()`/`fromHttp()` in `src/server/enums.zig`); out-of-range must return a safe default or null, never panic.
- **Errors**: return `!T`/`!void`; `catch return` on non-critical paths. Allow `catch {}` only for best-effort teardown/cleanup (shutdown, cancel/join, socket/process kill, close, log/error-response writes), fire-and-forget notification/handle calls already logged internally, and tests/fuzz drivers; shipped logic otherwise propagates or logs.

## Concurrency

- Teardown mutexes with `lockUncancelable` (not `lock(io) catch {}`).
- `Core` (`src/server/core.zig`) serializes handlers and notification fan-out; background tasks run outside. **Non-reentrant**: under Core use `emitLocked`/`emitStatusLocked`, never `emit`. Inbound background work mutating shared state or emitting uses `core.run(io, fn, args)`. Tasks a Core holder cancels and joins must acquire Core with `lockCancelable`, never `lock`/`run`.
- Klippy callbacks (`on_state`, `on_status`, `on_gcode`) run under Core on the reader (method frames enter via `core.run(io, dispatchRemoteMethod, ...)`; `on_status` re-enters via `core.run` in `App.onKlippyStatus`; replies bypass Core to per-id waiters). Copy borrowed values or enqueue; no Klippy round-trips from callbacks. `refreshSubscriptions` is off Core (`call(..., null, ...)`; caller must be off Core).
- WebSocket frames go through each client's `Outbox` (`src/server/outbox.zig`): `.queue` under Core (never waits on client), `.wait` for off-Core replies. Pin connections used outside the registry mutex (`Connections.pin`/`unpin`); `remove` defers free. Lock order: registry mutex -> outbox mutex. Never select an entry, drop the lock, and act without pinning (UAF).
- Store and join every spawned thread/future referencing ctx state before freeing it. Stop via atomic flag; `shutdown(.recv)` unblocks reads before join; signal stop event (`util/sleep.zig` `untilStopped`) before join.
- **Never block on a network round-trip while holding Core** (deadlock). Reuse the Klippy bridge pattern (`src/components/klippy_connection.zig`): `request` (Core held) calls private `call(method, params_json, .{ .release = self.bus.core }, alloc)`, unlocking Core for write+wait and relocking before return; off-Core callers use `requestOffCore`/`requestQuiet` (`release = null`).
- Per-WebSocket requests start in order; the next starts when the running one ends or calls `turn.pass()` (`src/server/turn.zig`). Klippy requests pass after frame write; off-Core handlers pass at start unless `ApiDef.brief`. Set `brief` when later requests depend on the effect, passing once started (own lock/ticket taken, request sent) before slow work; long-waiting handlers must pass too. `printer.emergency_stop` overtakes all requests and must never wait for Core, a client socket, or a limit.
- Background threads: pass `.{ .stack_size = 1 << 20 }` to `std.Thread.spawn` (default 16 MiB wastes memory on Cortex-A7).

## Process spawning

- Use `util/process.zig` `run` for shipped subprocesses (bounds output; deadline covers pipe-close, unlike raw `std.process.run`). No direct `std.process.run`/`spawn` in shipped code except `machine.zig` `runWithStdin` (`runPasswordCheck` and `sudo -S` host power commands; piped stdin/stdout, own process group, stdout drain raced via `Io.Select`; keep, do not copy elsewhere). Other direct uses are `util/process.zig` internals (`spawn`) and test-only fixtures (`NativeFixture.run` in `analysis.zig`, openssl/socat in `ws_client.zig`/`mqtt_client.zig`). Timelapse render uses injected `RunFn` (`runProcess` -> `process.run`), raced via `runCancelable`; tests may use `process.run`.
- `server.restart` replaces the process image via `std.process.replace` (`exitAfterStop` in `src/main.zig`), refused during a print or update. Open all descriptors close-on-exec (`tools/release/restart_smoke.py` verifies).
- Tests must install mockable `machine.zig` `RunCmdFn` (see `src/testutil/server.zig`) so no real `systemctl`/`reboot`/`poweroff` runs; `builtin.is_test` also blocks real host power spawns in `machine.zig` (`performHostPowerAction`, `runCmd`, `runWithStdin`).
- `/machine/reboot` and `/machine/shutdown` run via the configured provider (`machine.zig`, refusing inside containers; `[machine] shutdown_action: poweroff|halt`). `apt-get`/`pip` run only via an installed `update_ctx.shell` runner (null by default -> `NoPackageProvider`); never invoke directly.

## Tests

- Python tests: pass `--basetemp=.scratch/<name>` (default temp escapes repo / exceeds socket-path limits); keep captures/data/build prefixes under `.scratch/`; kill only created child PIDs.
- Temperature sampling and auto-refresh start only in daemon entry (`src/main.zig`: `data_store_ctx.startSampling(io)`, `sensor_ctx.startSampler()`, `update_ctx.startWorkers()`); tests tick synchronously (`addSamples` in `data_store.zig`, `tickAutoRefresh` on `UpdateCtx`); no sampler uses the testing allocator. Temperature store has no thread: updates/reads add due samples lazily.
- Never weaken a quality gate (no lowering coverage baselines, re-pinning hashes, or skipping failing tests). Regenerate a baseline only after implementing the upstream delta (`DEVELOPMENT.md` §6).
- Module-bottom `test {}` blocks. **Every function: unit + fuzz test** (`DEVELOPMENT.md` §0/§7); pure tests for parsers/helpers; deterministic, bounded fuzz harnesses.
- Exercise allocation paths with `std.testing.allocator` (arenas hide leaks/double-frees).
- Update tests: local temp repos only; never checkout `origin` or real deployments.
- Fixtures (datadirs, configs, sockets, fake sysfs, missing paths): `std.testing.tmpDir` (never fixed `/tmp`/cwd; datadirs must be absolute since `App.init(alloc, io, data_path)` rejects relative). Build tmp-dir path strings via `src/testutil/tmp_path.zig` `path(buf, &tmp, name)` (cwd-relative so sockets fit 108-byte `sun_path`; never use deprecated `TmpDir.parent_dir_path`). Bound every wait with a deadline.
- Klippy sim (`src/testutil/klippy_sim.zig`) omits continuous status flood/backpressure and hides bridge concurrency bugs. Validate on a real printer: cross-compile, deploy via SSH, symlink `/tmp/klippy_uds -> /tmp/uds`, run on a non-7125 port, send read-only requests, then kill and remove the symlink. Diagnose hangs with `/proc/<pid>/task/*/wchan` (`unix_stream_read_generic` = blocked read, `futex_wait_queue_me` = lock contention).
- **Single-file `zig test`** requires no `../` imports in the file or its transitive imports. Verified capable: `src/util/{alloc,b64,cold,rounding,sleep,sort,sort_strings}.zig`, `src/jsonrpc.zig`, `src/server/{core,enums}.zig`, `src/store/datastore.zig`, `src/json/{raw_scan,value}.zig` (full lists: `DEVELOPMENT.md` §2; re-verify before trusting since a transitive `../` breaks it). Command: `zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target x86_64-linux-musl --test-filter "<text>" <file>` (pin musl + hermetic caches; plain `zig test` uses host ABI/ambient cache). All other files: `zig build test` (optional `-Dtest-filter="<text>"`, substring match). Prebuilt `phobos-tests` (`scripts/test.sh`) rejects `--test-filter` at runtime; filter at build time.

## Build

- `build.zig` defaults native target to musl (`standardTargetOptions(.{ .default_target = .{ .abi = .musl } })`); never force glibc.
- Reproducible builds: scripts pass `--seed=0` and `.scratch/` prefixes (`scripts/test.sh`, `scripts/build-release.sh`); avoid ad-hoc build dirs.

## Quick reference

- **DataStore**: `[database] backend` = `sqlite` (default, `vendor/sqlite/`) | `file` (pure-Zig JSON; binary still links SQLite).
- **Tests / CI**: `scripts/test.sh Debug|ReleaseSafe|ReleaseFast` (`.scratch/tests-<mode>/bin/phobos-tests`); full local CI: `scripts/check.sh`. CI config: `.github/workflows/ci.yml` (`docs/CI.md`); Python via `uv sync --locked`.
- **CLI**: authoritative spec in `src/main.zig` `usage_text`/`renderSchema` (do not duplicate). Non-obvious: `schema [command]` takes no config/data-path/socket; `-o/--output` (`auto` = text even piped) parsed anywhere; `--config`+`--dump-api` is a usage error; `-h` overrides argument errors; listener sets `SO_REUSEADDR` only (no `SO_REUSEPORT`), failing on in-use port. Exit 2 = usage, 1 = failure; `-o json` errors emit one `{"error":{...}}` line.
- **Coverage gates** (100%, both profiles + generated table): `tools/coverage.sh` (manual commands/rationale: `DEVELOPMENT.md` §6, `scripts/check.sh`).
- **Release** (stripped; full LTO except Debug and `-Dsoftfp`, see `releaseLtoMode` in `build.zig`): `-Doptimize=ReleaseFast`.
- **Cross-compile**: `zig build --seed=0 --cache-dir .scratch/zig-cache -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7 -Doptimize=ReleaseFast --prefix .scratch/cortex-a7` (explicit prefix avoids overwriting host `zig-out/`).
- **Release matrix**: `scripts/build-release.sh` (8 static musl profiles; ELF/ABI/checksums); `--verify-only` skips compile. CPU/kernel reqs and C-only `-Dsoftfp`: `docs/BUILDS.md`. Never execute foreign artifacts on the build host.
- **Vendor oracle**: `vendor/moonraker/` is gitignored; restore pinned `73e8d797660c` (`DEVELOPMENT.md` §1) before regenerating API baseline (`DEVELOPMENT.md` §6). `tools/coverage.sh` and `diff` run from the committed baseline without it.
- **Conformance**: `conformance/replay.py` vs `conformance/golden/`.
- **Real-Klippy integration**: `.testenv/run-klippy.sh` (gitignored; native Linux MCU + Klippy via uv); skips if `/tmp/klippy_uds` absent.
