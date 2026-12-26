# Development Guide

Build, test, and extension guide for phobos. Current status and open work: [`TODO.md`](TODO.md).

## 0. Non-negotiable rules

1. **No AI attribution** in commits, code comments, docs, or PRs. Commit with `git -c user.name='maci' -c user.email='maci.stgn@gmail.com' commit`.
2. **Unit + fuzz tests for every function**, written alongside implementation in module-bottom `test {}` blocks.
3. **TDD**: write failing test -> verify failure -> write minimal implementation -> verify pass -> commit. Small, frequent commits.
4. **Stdlib I/O**: `std.Io.net` and `std.Io.Threaded` for sockets; `std.http` for HTTP/WebSocket servers. Masked WebSocket client frames remain in `components/ws_client.zig` (no stdlib WS client).
5. **Exact upstream parity**: match endpoint paths, params, response shapes, and error semantics of `vendor/moonraker/moonraker/components/<name>.py`.

## 1. Toolchain

- **Zig 0.17.1** (`minimum_zig_version` in `build.zig.zon`; `std.Io` API).
- Python 3 and `uv` for `api_scanner` and release/perf tools.
- Gitignored Moonraker source (restore when needed):
  ```sh
  git clone https://github.com/Arksine/moonraker vendor/moonraker
  git -C vendor/moonraker checkout 73e8d797660c
  ```
- `vendor/sqlite/`: pinned SQLite 3.54.1 amalgamation compiled by default. Its manifest records upstream version, source ID, archive/file hashes, and zero local patches.

## 2. Building & testing

> **Host quirk:** some hosts cannot link system glibc with Zig (GCC 16 `.sframe` relocations). `build.zig` defaults native builds to **musl** (matching deploy target). **Never run a plain glibc `zig build`.**

```sh
# Full suite (first SQLite amalgamation compile is slow; wrap in a timeout)
scripts/test.sh Debug
scripts/test.sh ReleaseSafe
scripts/test.sh ReleaseFast

# Substring-filtered tests (any file, including src/components/)
zig build test --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug -Dtest-filter="parseBool: true spellings"

# Single-file test (no ../ in file or transitive imports; verified: jsonrpc, util/{alloc,b64,cold,rounding,sleep,sort,sort_strings}, server/{core,enums}, store/datastore, json/{raw_scan,value})
zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target x86_64-linux-musl src/jsonrpc.zig
zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target x86_64-linux-musl --test-filter "unknown method" src/jsonrpc.zig
zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target x86_64-linux-musl --test-filter "formatRequestId renders" src/jsonrpc.zig
# NOT single-file-capable ("import of file outside module path"): src/config/backend.zig, src/config/confighelper.zig, src/json/params.zig (../util/unicode_case.zig), src/store/file_store.zig (../util/dir_sync.zig), src/components/*, src/server/{connections,methods,notify,registry}.zig, src/store/sqlite_store.zig, src/oracle/*, src/testutil/*, src/transport/*. Use `zig build test -Doptimize=Debug -Dtest-filter=...`. Re-verify before trusting: a new transitive ../ breaks it.

# Cross-compile deploy binary (isolated prefix keeps zig-out intact)
zig build --seed=0 --cache-dir .scratch/zig-cache -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7 -Doptimize=ReleaseFast --prefix .scratch/cortex-a7
file .scratch/cortex-a7/bin/phobos   # -> ELF 32-bit ARM, statically linked

# Eight static Linux release profiles with isolated prefixes and ELF/ABI checks
scripts/build-release.sh
scripts/build-release.sh --verify-only
```

### Test filters

- `zig build test -Doptimize=Debug -Dtest-filter=<text>` matches test names by substring (same as `zig test --test-filter`).
- The standalone `phobos-tests` binary rejects `--test-filter` at runtime; filter at build time.
- Files with direct or transitive `../` imports require `zig build test -Doptimize=Debug` (module root `src/main.zig`); single-file `zig test` fails with "import of file outside module path".

### Scripts

- `scripts/test.sh` builds, installs, and runs `.scratch/tests-<mode>/bin/phobos-tests` with build and run timeouts (`zig build test-artifact` installs `bin/phobos-tests` under its prefix).
- Missing `openssl`, `socat`, or `ffmpeg` warns and skips those tests locally (exits 0). Strict mode (`CI=true` or `PHOBOS_TEST_STRICT=1`) fails naming the missing tool, and fails if skip count exceeds real-Klippy tests or if the runner summary/skip count is missing or unparseable.
- `scripts/check.sh` mirrors CI's `checks` job (shellcheck, `zig fmt --check`, build-policy tests, SQLite hashes, Python tests/lint, perf smoke test, both coverage gates). Run before pushing. Uncovered jobs (full multi-mode Zig tests, release builds): `docs/CI.md`.
- Cross builds use `--prefix .scratch/...` so host `zig-out/bin/phobos` stays intact.

### Tests with sockets and Klippy

- Run socket/WebSocket tests under `timeout` so deadlocks fail fast.
- `TestServer.startKlippyBridge` waits for the simulator and proxy gate before returning, so immediate printer requests use the completed handshake.

### Related guides

- `[database] backend`: vendored SQLite (default) or pure-Zig file backend.
- [Linux build profiles](docs/BUILDS.md): release matrix, CPU/kernel reqs, C-only `-Dsoftfp` (building/validating does not install or prove printer compatibility).
- [Performance](docs/PERFORMANCE.md) & [memory](docs/MEMORY.md): versioned VM and printer measurements, CPU reservation/interference, JSON-backed plots (raw captures/private configs stay in `.scratch/`).
- [CI and releases](docs/CI.md): test/build matrix, `uv.lock`, tag gates, draft publication, local commands.

## 3. Zig 0.17 cheat sheet (verified against installed std)

Differences from older Zig docs:

- **Allocator**: Debug/ReleaseSafe startup `std.process.Init.gpa` is checked; shipped release builds use `CompactAllocator` (`src/util/alloc.zig`, wired into SQLite; `GeneralPurposeAllocator` removed). Tests use `std.testing.allocator`; owned `Threaded.init` backends need a thread-safe allocator (`util_alloc.gpa` / `std.heap.smp_allocator`).
- **Unmanaged ArrayList**: `var xs: std.ArrayList(T) = .empty;`, `try xs.append(alloc, item)`, `xs.deinit(alloc)`, `xs.items`.
- **Fuzzing**: `try std.testing.fuzz(ctx, testOne, .{});` with `testOne: fn(@TypeOf(ctx), smith: *std.testing.Smith) anyerror!void` (`smith.bytesWithHash(&buf, 0)`, `smith.valueRangeAtMostWithHash(u8, 0, 255, 0)`). Input is `*Smith`, not a byte slice.
- **Networking**: `std.Io.net` over `std.Io.Threaded`. Bound/accepted address is in `socket.address` (`getPort()` returns ephemeral ports; accepted socket's address is the peer). `IpAddress.parse` handles IPv4/IPv6; `HostName.connect` resolves DNS.
- **HTTP/WS**: `std.http.Server.init(reader, writer)` over `std.Io.net.Stream`; `receiveHead()`, `request.respond(...)`, `request.respondWebSocket(...)`, `ws.readSmallMessage()`/`ws.writeMessage(bytes, .text)`. Client: `std.http.Client.fetch(...)`. Secure WS/MQTT clients share heap-pinned `std.crypto.tls.Client` state in `util/tls.zig`.
- **JSON**: `std.json.parseFromSlice(std.json.Value, alloc, src, .{})` and `std.json.Stringify`. `Value.object` is an insertion-ordered `StringArrayHashMap`. `ObjectMap` is unmanaged (`.empty`, `put(alloc, k, v)`); `Array` is managed (`.init(alloc)`, `append(v)`).
- **Mutex**: no `std.Thread.Mutex`; use `std.Io.Mutex` (`lockUncancelable(io)` for infallible critical sections).
- **Filesystem**: no `std.fs.cwd()`; pass `std.Io.Dir`/`std.Io.File` and live `io`. Stream virtual files (`/proc`, `/sys`, reported size 0) to EOF instead of size-based `allocRemaining`. Use checked handles from `file_manager.Resolved` (never open lexical `abs`). Symlinks, atomic writes, and platform adapters: [`docs/STDLIB.md`](docs/STDLIB.md).
- **Raw Linux errno**: `std.os.linux.errno(rc)` -> `std.os.linux.E`.

## 4. The concurrency model (read before touching handlers or notifications)

### Core

- Stateful handlers serialize on the **single Core mutex**; selected read handlers use component locks. Release Core around blocking network/process I/O and reacquire before touching shared state.
- Core is **non-reentrant**; re-acquiring it from a handler **deadlocks**.
- Emit notifications from handlers with **`NotifyBus.emitLocked`** (never `NotifyBus.emit`, which takes Core and deadlocks).
- `Connections.add` and `nextId` acquire Core for monotonic IDs; never call them while holding Core (including in unit tests).
- Per-connection `Outbox` (`src/server/outbox.zig`) serializes frames so notifications and JSON-RPC replies never interleave and slow readers never stall others.

### Klippy start

Klippy stays internally ready while phobos establishes initial subscriptions. During ready handshake, `server.info` reports startup until proxy requests are available, then publishes ready. Its `connected` flag covers startup and shutdown.

### MQTT

- MQTT publish/subscribe handlers cannot be invoked over MQTT itself (reader must stay free for subscription replies).
- Shutdown wakes subscribers before joining workers and allows <=1 s for the offline message.
- Unanswered `PINGREQ` closes the connection after one keepalive interval.
- After method validation, the dispatcher strips `mqtt_timestamp` and deduplicates every request and batch entry using the last 20 SHA-256 fingerprints (640 B). Equivalent numbers and reordered object keys match identically; no request arena is retained.

### Users and trusted clients

- Forwarded addresses count only from trusted socket peers, even on optional-auth endpoints.
- Unreadable/malformed auth records fail startup.
- User creation, key rotation, password reset, logout, and deletion persist before updating live credentials. Post-logout/deletion connection revocations run after releasing the auth mutex.
- Usernames must be non-empty and exclude `.`, `/`, `\`, and control chars (store record keys); invalid names return 400 with no state change.

## 5. Adding (or completing) a component

Templates: `src/components/power.zig` (notifications), `src/components/database.zig` (store access).

1. **Read upstream**: `vendor/moonraker/moonraker/components/<name>.py`; capture paths, HTTP methods, params, response/error shapes, and `notify_*` payloads.
2. **Create `src/components/<name>.zig`**:
   - `Ctx` holding dependencies (`DataStore`, `*NotifyBus`, config; add `io: ?std.Io` + `pub fn setIo(self, io)` if emitting).
   - Endpoint handlers: `fn handleX(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value` building results in `alloc`.
   - Emit via `NotifyBus.emitLocked`; handle allocation/transport errors explicitly (no default `catch {}`).
   - `pub fn registerX(app/registry, ctx)` calling `Registry.registerEndpoint` with exact `ApiDef` (path, methods, transports, `wrap_result`, `auth_required`; registry derives JSON-RPC method names).
3. **Wire in `src/app.zig`**: add `Ctx` to `App`, init/deinit, call `registerX` in `registerAll()`, and `ctx.setIo(io)` in `httpServer()` if emitting.
4. **Tests in same file**: `TestServer` integration tests (exact result/error shapes), pure helper unit tests, one fuzz harness per function, and bounded-deadline **socket-level** tests for every emitting handler.
5. **Verify**:
   ```sh
   timeout 220 zig build test --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug
   tools/coverage.sh            # 100% name registration
   ```
   Pass `-Doptimize=Debug` explicitly (so logs show mode) and `--cache-dir .scratch/zig-cache` (hermetic; avoids `~/.cache/zig`). `zig build test` installs nothing (no `--prefix`).
6. **Commit** with Conventional Commits, no AI attribution.

For absent subsystems (Klippy, MQTT broker, real hardware), register endpoints with exact Moonraker shapes/errors and comment the stub; never invent behavior or omit endpoints.

## 6. API coverage and drift tooling

`tools/api_scanner/` extracts Moonraker's API via AST; keep it green.

```sh
# Regenerate baseline after bumping vendor/moonraker:
PYTHONPATH=tools uv run --locked python -m api_scanner baseline --source vendor/moonraker/moonraker

# Drift gate (exit 1 on surface change vs committed baseline):
PYTHONPATH=tools uv run --locked python -m api_scanner diff --source vendor/moonraker/moonraker \
  --baseline api/api_surface.json

# Registered names vs baseline (exit 0 = 100%):
tools/coverage.sh

# Scanner tests:
uv run --locked python -m pytest tools/api_scanner/tests -q \
  --basetemp=.scratch/api-scanner-tests
```

Known differences live in `DELTAS` (`tools/api_scanner/table.py`), which generates `docs/api/API_COVERAGE.md`. `table --check` also fails on declared-but-unemitted notifications unless explained in `DELTAS`.

On Moonraker changes, implement what `diff` reports, regenerate the baseline, and re-verify 100% coverage.

Forge-X uses [`api/forge_x_surface.json`](api/forge_x_surface.json) and [behavior tracker](docs/api/FORGE_X.md) (pass explicitly; never overwrite upstream baseline; name coverage does not prove behavioral parity). `--compat` profile appears in `--dump-api`. Forge-X timelapse config/limits: [TIMELAPSE.md](docs/TIMELAPSE.md). CI installs FFmpeg for real encode/decode fixtures alongside injected-runner and loopback tests.

## 7. Definition of done

Append change, requester, source evidence, verification, and any unperformed checks to [`docs/PROVENANCE.md`](docs/PROVENANCE.md).

- Suite green (`zig build test --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug` or `scripts/test.sh`).
- `tools/coverage.sh` exits 0.
- New/changed functions have unit + fuzz tests; emitting handlers have socket-level notification tests.
- No AI attribution; Conventional Commit message.
- New stubs/limitations noted in code and `TODO.md`.

## 8. Runtime ownership and native I/O

APIs and platform adapters: [`docs/STDLIB.md`](docs/STDLIB.md).

### Clocks, secrets and workers

Pass startup `std.Io` through constructors (`clock_io` keeps clocks usable before optional workers/notifications start). Use `std.Io.Clock` for timestamps and `io.randomSecure` for secrets (propagate errors). Timer workers wait on an owned `std.Io.Event` (signal before join). Network-handshake workers use an owned `std.Io.Future` so teardown can cancel them.

### State that outlives a request

Retained JSON snapshots deep-copy request/message data into their stable owner. Print stats alternate between two reusable arenas; callers borrow until the next update. Cross-thread print-active checks use an atomic flag. Background Klippy pushes enter Core before mutating state; response matching stays off Core so pending requests finish.

### Files

Use `createDirPathOpen` for data roots and DB parents that may be directory symlinks (`createDirPath` in the threaded backend rejects a trailing symlink).

File backend namespace replacement: `Dir.createFileAtomic` -> fsync temp file -> atomic replace -> fsync store dir (power-loss durable; see `docs/BACKUP_RESTORE.md`).

### Startup and configuration

Startup parses config once and resolves bind/datastore settings before opening the datastore; read/parse/unknown-backend errors fail before DB creation. Config and all included files must be valid UTF-8.

`App.setConfig` loads a file; `App.setParsedConfig` consumes an existing parser even on error. After a component config error, tear down `App` (published config strings are borrowed until teardown). Reloading is rejected.

Config wildcard matching retries iteratively from the last `*` (no recursion stack exhaustion or exponential backtracking).

### Database

- Only explicit `[database] path` overrides datadir defaults (`database/moonraker-sql.db` for SQLite; `database` for file backend). Legacy file-backend installs can keep the old path via `[database] path: <data>/database/moonraker-sql.db`.
- SQLite scalars require exact encoded lengths and valid UTF-8; corrupt values return backend errors (no fallback).
- SQLite paths containing NUL are rejected before creating parent dirs or calling C APIs.
- Keys are dotted strings or arrays of literal segments (preserving dots, e.g. Fluidd settings). Both backends cap keys at 16 segments and reject empty segments.
- `GET` with absent/null key returns the namespace; responses preserve original key type.
- Internal callers pass strings or `datastore.Key` to the same item methods; parsed segments borrow for the call.
- KV records shadow table records; deleting the last shadow field clears the backing row in the same transaction.

### History

- Reads and dotted mutations share the loader for migrated history/totals records.
- Deleting a migrated job commits table row and KV shadow removal in one transaction.
- Totals and auxiliary fields propagate allocation/store failures; reset builds the response before mutating persisted/auxiliary totals.

### Job queue

- Unreadable persisted queues fail init (never replaced with partial/empty queue).
- Enqueue allocates all new jobs before mutating the queue.
- Queue snapshots own filename/id strings. Snapshot and persistence share a save mutex so concurrent updates cannot commit an older snapshot last; callers release the jobs mutex before saving, and backend I/O holds only the save mutex.

### Subscriptions

WebSocket subscriptions allow 1,024 objects/client and 1,024 fields/object (names <=256 B, within transport frame limits), allocating only requested entries. Fluidd subscribes to all objects (Forge-X has 262, exceeding the old 256 cap) and only enables notifications/console history after subscription succeeds.

### HTTP

Request heads use an absolute deadline: default 60 s, `[server] http_header_timeout` 1..3600 s (out-of-range fails startup). Tornado's 3600 s idle default is the cap, not default, mitigating slowloris. Bodies and upgraded sockets have separate I/O limits.

CORS falls back to trusted IPv4 `Origin` hosts only when `cors_domains` is non-empty.

### Extension agents

- Agents identify over WebSocket and own registered Klippy methods until disconnect.
- Agent events are not echoed to the originating connection.
- Transport replaces `_connection_id` and injects the real connection only on `connection.*` calls.
- Replies match `(request_id, connection_id)` and continue processing while an extension request waits off Core.
- Limits: 20 s total request deadline; <=32 global waiters; <=16 owned request tasks per WebSocket; <=256 B agent/method names; <=256 agents; <=256 dynamic methods.
- Disconnect cancels/joins tasks, wakes external callers, and removes the agent's methods.
