# Development Guide

How to build, test and extend phobos. [`TODO.md`](TODO.md) has the current status and
the open work.

## 0. Non-negotiable rules

1. **No AI attribution** in commits, code comments, docs, or PRs.
   Commit with `git -c user.name='maci' -c user.email='maci.stgn@gmail.com' commit`.
2. **Every function gets a unit test and a fuzz test**, written with the
   implementation, in the same file as `test {}` blocks.
3. **TDD**: write the failing test, watch it fail, write the minimal
   implementation, watch it pass, commit. Make small, frequent commits.
4. **Standard library I/O**: use `std.Io.net` and `std.Io.Threaded` for sockets, and
   `std.http` for the HTTP and WebSocket servers. The standard library has no
   WebSocket client, so masked client frames stay in `components/ws_client.zig`.
5. **Match upstream exactly**: each component copies the endpoint paths, params,
   response shapes and error semantics of
   `vendor/moonraker/moonraker/components/<name>.py`. Observable behavior must
   be identical.

## 1. Toolchain

- **Zig 0.17.1**, pinned by `minimum_zig_version` in `build.zig.zon`. The code uses
  the `std.Io` API.
- Python 3 and `uv` for the `api_scanner` tooling.
- The Moonraker source, which is gitignored. Restore it with:
  ```sh
  git clone https://github.com/Arksine/moonraker vendor/moonraker
  git -C vendor/moonraker checkout 73e8d797660c
  ```
- `vendor/sqlite/` contains the pinned amalgamation that the default build compiles,
  currently SQLite 3.54.1. Its manifest records the upstream version, the source ID,
  the hashes of the archive and the files, and that there are no local patches.

## 2. Building & testing

> **Host quirk:** on some hosts Zig cannot link the system glibc (GCC 16 `.sframe`
> relocations). The deploy target is musl anyway, so `build.zig` makes **musl** the
> default for the native target, and the commands below work. **Never run a plain glibc
> `zig build`.**

```sh
# Full suite (the first compile of the SQLite amalgamation is slow, so wrap in a timeout)
scripts/test.sh Debug
scripts/test.sh ReleaseSafe
scripts/test.sh ReleaseFast

# Run only the tests whose name contains this text (any file, incl. src/components/):
zig build test --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug -Dtest-filter="parseBool: true spellings"

# A single file with no ../ imports in its transitive imports (verified: jsonrpc, util/sleep, server/core, store/datastore, json/value, server/enums):
zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target x86_64-linux-musl src/jsonrpc.zig
zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target x86_64-linux-musl --test-filter "unknown method" src/jsonrpc.zig
zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target x86_64-linux-musl --test-filter "formatRequestId renders" src/jsonrpc.zig
# NOT single-file-capable (fail "import of file outside module path"): src/config/backend.zig, src/config/confighelper.zig, src/json/params.zig (transitively import ../util/unicode_case.zig), src/store/file_store.zig (../util/dir_sync.zig), src/components/*, src/server/{connections,methods,notify,registry}.zig, src/store/sqlite_store.zig, src/oracle/*, src/testutil/*, src/transport/*; use `zig build test -Doptimize=Debug -Dtest-filter=...` for those. Re-verify before trusting: a transitive ../ import added later silently breaks single-file use.

# Cross-compile the deploy binary (own prefix, zig-out unchanged):
zig build --seed=0 --cache-dir .scratch/zig-cache -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7 -Doptimize=ReleaseFast --prefix .scratch/cortex-a7
file .scratch/cortex-a7/bin/phobos   # -> ELF 32-bit ARM, statically linked

# Eight static Linux release profiles, with isolated prefixes and ELF/ABI checks:
scripts/build-release.sh
scripts/build-release.sh --verify-only
```

### Test filters

- `zig build test -Doptimize=Debug -Dtest-filter=<text>` runs only the tests whose name
  contains `<text>`. This is the same substring match as `zig test --test-filter`.
- The standalone test binary rejects `--test-filter` at runtime. Filter at build time.
- Files under `src/components/`, `src/testutil/`, `src/transport/` and `src/oracle/`, plus
  `src/server/{connections,methods,notify,registry}.zig` and `src/store/sqlite_store.zig`,
  use `../` imports and **build only via `zig build test -Doptimize=Debug`**, because the
  module root is `src/main.zig`. A single-file `zig test` fails on them with "import of file
  outside module path". As a rule, a single-file `zig test` works only when no file that it
  imports, directly or indirectly, contains a `../` import.

### Scripts

- `scripts/test.sh` builds, installs and runs the standalone test binary
  `.scratch/tests-<mode>/bin/phobos-tests`, with time limits for the build and the run. A
  manual `zig build test-artifact` installs `bin/phobos-tests` under its prefix.
- `scripts/test.sh` warns when `openssl`, `socat` or `ffmpeg` is missing. The tests that need
  them are then skipped, and the runner still exits 0. In strict mode, which is on under CI
  (`CI=true`) or with `PHOBOS_TEST_STRICT=1`, the script fails and names the missing tool. Strict
  mode also fails when more tests were skipped than the tests against a real Klippy, and when
  the summary line of the runner is missing or its skip count cannot be read.
- `scripts/check.sh` runs what the `checks` job in CI runs: shellcheck, `zig fmt --check`, the
  build-policy tests, the SQLite hashes, the Python tests and lint, a perf smoke test, and both
  coverage gates. Run it before you push. `docs/CI.md` lists what it does not cover, which is the
  full Zig suite in its modes and the release builds.
- Cross builds use their own `--prefix .scratch/...`, as above. They never overwrite the host
  binary `zig-out/bin/phobos`, so you do not have to build it again afterwards.

### Tests with sockets and Klippy

- Run socket and WebSocket tests under a `timeout`. A deadlock otherwise hangs the suite.
- `TestServer.startKlippyBridge` waits for the simulator and for the proxy gate of the bridge
  before it returns. A printer request sent right after it uses the finished handshake.

### Related guides

- `[database] backend` selects the DataStore: vendored SQLite (default) or the file backend in
  pure Zig.
- [Linux build profiles](docs/BUILDS.md) describes the release matrix, the CPU and kernel
  requirements, and the C-only `-Dsoftfp` option. Building or validating a file does not install
  it, and does not prove that it works on every printer.
- [Performance](docs/PERFORMANCE.md) and [memory](docs/MEMORY.md) record the versioned VM
  measurements and earlier printer measurements. The VM method records the CPU reservation and
  the scheduling interference that was measured. The plots are drawn from measured JSON
  summaries in the repository. Raw captures and private configurations stay in `.scratch/`.
- [CI and releases](docs/CI.md) describes the hosted test and build matrix, `uv.lock`, the tag
  requirements, the publication of verified drafts, and the local commands.

## 3. Zig 0.17 cheat sheet (checked against the installed std)

These differ from older Zig docs:

- **Allocator**: use `std.process.Init.gpa` at startup and pass `std.mem.Allocator` into
  components. Debug and ReleaseSafe use the checked startup allocator. This program links musl,
  so its ReleaseFast build uses the libc allocator. `GeneralPurposeAllocator` is gone. Tests use
  `std.testing.allocator`. The owned `Threaded.init` backends need a thread-safe allocator, such
  as `std.heap.smp_allocator`.
- **ArrayList is unmanaged**: `var xs: std.ArrayList(T) = .empty;` then
  `try xs.append(alloc, item)`, `xs.deinit(alloc)`, `xs.items`.
- **Fuzzing**: `try std.testing.fuzz(ctx, testOne, .{});` where
  `testOne: fn(@TypeOf(ctx), smith: *std.testing.Smith) anyerror!void`. Fill bytes with
  `smith.bytesWithHash(&buf, 0)`, and get bounded ints with
  `smith.valueRangeAtMostWithHash(u8, 0, 255, 0)`. The input is a `*Smith`, not a
  byte slice.
- **Networking**: `std.Io.net` over `std.Io.Threaded`. Bound and accepted sockets have their
  address in `socket.address`; `getPort()` also returns ephemeral ports. The address of an
  accepted socket is the peer. `IpAddress.parse` handles both IP families, and
  `HostName.connect` resolves DNS.
- **HTTP/WS**: `std.http.Server.init(reader, writer)` over a `std.Io.net.Stream`;
  `receiveHead()`, `request.respond(body, .{...})`, `request.respondWebSocket(...)`,
  `ws.readSmallMessage()` / `ws.writeMessage(bytes, .text)`. The client is
  `std.http.Client.fetch(...)`. The secure WebSocket and MQTT clients share the
  `std.crypto.tls.Client` state in `util/tls.zig`, which stays at one heap address.
- **JSON**: parse with `std.json.parseFromSlice(std.json.Value, alloc, src, .{})` and
  serialize with `std.json.Stringify`. `Value.object` is a `StringArrayHashMap` that keeps the
  order of insertion. `ObjectMap` is unmanaged (`.empty`, `put(alloc, k, v)`), and `Array` is
  managed (`.init(alloc)`, `append(v)`).
- **Mutex**: `std.Thread.Mutex` does not exist. Use `std.Io.Mutex`, which works with the Threaded
  scheduler. `lockUncancelable(io)` gives a critical section that cannot return an error.
- **Filesystem**: `std.fs.cwd()` is gone. File operations take a `std.Io.Dir` or `std.Io.File` and a
  live `io`. Virtual files (`/proc`, `/sys`) report size 0, so stream them to EOF instead of using
  a size-based `allocRemaining`. Operations on file roots get checked handles from
  `file_manager.Resolved`; never open its lexical `abs` path. [`docs/STDLIB.md`](docs/STDLIB.md)
  covers symlinks, atomic writes, and the remaining platform adapters.
- **errno on raw Linux syscalls**: `std.os.linux.errno(rc)` returns `std.os.linux.E`.

## 4. The concurrency model (read before touching handlers or notifications)

### Core

- Stateful handlers run through the **single Core mutex**. Selected read handlers use their own
  synchronization. Blocking network and process work must release Core, and must take it again
  before it reads or changes shared component state.
- The Core mutex is **non-reentrant**. Anything a handler calls that takes it again **deadlocks
  the server**.
- To emit a notification from a handler, use **`NotifyBus.emitLocked`**, which does not take the
  Core lock. Never use `NotifyBus.emit` there, because it takes the lock and deadlocks.
- `Connections.add` and `nextId` take the Core lock to share the monotonic sequence. Do not call
  them from a handler that holds the lock. In a unit test, do not hold the Core lock while you call
  code that takes it again.
- Each WebSocket connection sends its frames through one queue (`src/server/outbox.zig`). A
  notification and a JSON-RPC response therefore cannot interleave on one socket, and a client that
  does not read holds up nobody.

### Klippy start

Klippy keeps its internal ready state while phobos sets up the first subscriptions. During a ready
handshake, `server.info` reports startup until proxy requests are available, and then publishes ready.
Its connected flag includes startup and shutdown.

### MQTT

- The publish and subscribe handlers of MQTT cannot be called over MQTT itself, because the MQTT
  reader must stay free to receive the subscription responses.
- Shutdown wakes subscribers before it joins the workers, and allows at most one second for the
  offline message.
- A PINGREQ without an answer closes the connection after one keepalive interval.
- The dispatcher removes `mqtt_timestamp` and checks for duplicates after it validated the method,
  for every request and every entry of a batch. The last 20 timestamps are kept as SHA-256
  fingerprints in 640 bytes. Equal numbers and a different order of object keys still count as the
  same, and no request arena has to stay alive.

### Users and trusted clients

- A forwarded address counts only when the socket peer is trusted, also on endpoints where
  authentication is optional.
- Authentication records that are unreadable or malformed stop the startup.
- User creation, key rotation, password reset, logout and deletion are saved before the live
  credentials change. After a successful logout or deletion, connections are revoked once the auth
  mutex is released.
- User names must not be empty and must not contain `.`, `/`, `\` or control characters, because
  names are record keys in the store. An unsupported name returns 400 before any state changes.

## 5. Adding (or completing) a component

Every component has the same layout. Use `src/components/power.zig` as the template for
notifications and `src/components/database.zig` as the template for reading and writing the store.

1. **Read the source of truth**: `vendor/moonraker/moonraker/components/<name>.py`.
   Record the path, HTTP methods, params, response shape and error responses of every
   endpoint, and each `notify_*` that it emits with its exact payload.
2. **Create `src/components/<name>.zig`** with:
   - A `Ctx` struct that holds its dependencies: `DataStore`, `*NotifyBus` and config. If it
     emits notifications, add `io: ?std.Io` and `pub fn setIo(self, io)`.
   - One handler per endpoint:
     `fn handleX(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value`.
     Cast `ctx`, do the work, and build the result `std.json.Value` in `alloc`.
   - Notifications from handlers with `NotifyBus.emitLocked`. Handle allocation and transport
     failures as the component requires. Do not add an empty catch as a default.
   - A `pub fn registerX(app/registry, ctx)` that registers each endpoint via
     `Registry.registerEndpoint` with the correct `ApiDef` (path, methods, transports,
     `wrap_result`, `auth_required`). The registry derives the JSON-RPC method name.
3. **Wire it into `src/app.zig`**: add the `Ctx` to `App`, init and deinit it, and call
   `registerX` from `registerAll()`. If it emits, call `ctx.setIo(io)` in `httpServer()`.
4. **Write the tests** in the same file:
   - `TestServer` integration tests that call each endpoint and check the exact shapes of
     results and errors
   - unit tests for pure helpers
   - a fuzz harness per function
   - for each handler that emits, a **socket-level** test that sends a real request and waits a
     limited time for the notification, so that a deadlock fails fast
5. **Verify**:
   ```sh
   timeout 220 zig build test --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug
   tools/coverage.sh            # every name registered
   ```
   Name the mode explicitly. A bare `zig build test` also uses Debug, but the next editor cannot
   see which mode the step ran. The hermetic cache keeps the build away from the
   `~/.cache/zig` of the host. `zig build test` never installs anything, so it needs no
   `--prefix`.
6. **Commit** with a Conventional Commits message, no AI attribution.

When a subsystem is absent (Klippy, an MQTT broker, real hardware), register the endpoints with
Moonraker's exact shapes or its exact error, and note the stub in a code comment. Do not invent
behavior and do not skip the endpoint.

## 6. API coverage and drift tooling

`tools/api_scanner/` reads Moonraker's API surface from its source (AST). Keep it green.

```sh
# regenerate the baseline after bumping vendor/moonraker:
PYTHONPATH=tools uv run --locked python -m api_scanner baseline --source vendor/moonraker/moonraker

# drift gate: exit 1 if the surface changed vs the committed baseline
PYTHONPATH=tools uv run --locked python -m api_scanner diff --source vendor/moonraker/moonraker \
  --baseline api/api_surface.json

# names phobos registers vs the baseline (exit 0: all of them)
tools/coverage.sh

# scanner's own tests
uv run --locked python -m pytest tools/api_scanner/tests -q \
  --basetemp=.scratch/api-scanner-tests
```

Known differences are in `DELTAS` in `tools/api_scanner/table.py`. `docs/api/API_COVERAGE.md` is
generated from it. `table --check` also fails for a notification that is declared but never sent,
unless `DELTAS` gives the reason.

When Moonraker adds or changes endpoints, `diff` lists what moved. Implement the difference,
regenerate the baseline, and confirm that every name is covered again.

Forge-X has its own [`api/forge_x_surface.json`](api/forge_x_surface.json) baseline and
[behavior tracker](docs/api/FORGE_X.md). Pass that baseline explicitly for Forge-X checks. Do not
replace the upstream baseline with it, and do not conclude from covered endpoint names that the
behavior matches. The selected `--compat` profile appears in the API dump. The Forge-X timelapse
configuration and its resource limits are in [TIMELAPSE.md](docs/TIMELAPSE.md). CI installs FFmpeg
so that it can run the encoding and decoding fixture as well as the injected-runner and loopback
tests.

## 7. Definition of done

Append the change, who asked for it, the source evidence and the verification to
[`docs/PROVENANCE.md`](docs/PROVENANCE.md). Record checks that you did not perform explicitly.

- The suite is green: `zig build test --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug`,
  or the standalone test binary via `scripts/test.sh`.
- `tools/coverage.sh` exits 0.
- New and changed functions have unit and fuzz tests.
- Handlers that emit have a socket-level notification test.
- There is no AI attribution, and the commit message is conventional and human.
- A new stub or known limitation is noted in the code and in `TODO.md`.

## 8. Runtime ownership and native I/O

[`docs/STDLIB.md`](docs/STDLIB.md) lists the APIs and platform adapters.

### Clocks, secrets and workers

Pass the startup `std.Io` handle through component constructors. `clock_io` keeps clocks available
before optional workers and notifications start. Use `std.Io.Clock` for timestamps and
`io.randomSecure` for secrets, and pass on its errors. Timer workers wait on an owned
`std.Io.Event`; signal it before joining. Workers that can block in a network handshake use an owned
`std.Io.Future`, so that teardown can cancel the operation.

### State that outlives a request

JSON snapshots that are kept deep-copy request and message data into their stable owner. Print
statistics alternate between two reusable arenas, and callers borrow the snapshot until the next
update. Checks for a running print from other threads use the atomic flag. Klippy pushes in the
background enter Core before they change component state. Matching responses to requests stays
outside Core, so that pending requests can complete.

### Files

Use `createDirPathOpen` for data roots and database parents that may already be symlinks to
directories. In the installed threaded backend, `createDirPath` rejects an existing symlink as the
last component.

The file backend replaces a namespace in this order: write with `Dir.createFileAtomic`, sync the
complete temporary file, replace the previous namespace, fsync the store directory. A published
namespace therefore survives power loss (see docs/BACKUP_RESTORE.md).

### Startup and configuration

Startup parses the configuration once and resolves the bind and datastore settings before it opens
the datastore. File-read errors, parse errors and unknown backends fail before a database is
created. Configuration text, including every included file, must be valid UTF-8.

`App.setConfig` is the entry point that loads a file. `App.setParsedConfig` consumes an existing
parser, also when it returns an error. After an error in a component's configuration, App must be
torn down, because published configuration strings are borrowed until then. A second load is
rejected.

Matching configuration wildcards uses an iterative retry from the last star. Repeated wildcards
therefore cannot use up the stack by recursion or cause exponential retry work.

### Database

- Only an explicit `[database] path` overrides the backend defaults under the datadir:
  `database/moonraker-sql.db` for SQLite, `database` for the file backend. Installations with the
  file backend that used the previous default directory can keep it by setting `[database] path` to
  `<data>/database/moonraker-sql.db`.
- SQLite scalar records need their exact encoded length and UTF-8 strings. A corrupt value gives a
  backend error and is not replaced by another value.
- SQLite paths with an embedded NUL are rejected before parents are created or the C API is called.
- Database item keys are dotted strings or arrays of literal string segments. Array segments keep
  dots in property names, for example in the settings keys of Fluidd. Both backends allow at most
  16 segments and reject empty ones.
- GET with an absent or null key returns the namespace. Responses keep the original key type.
- Internal callers pass a string or `datastore.Key` through the same item methods. Parsed segments
  borrow from their caller for that store call.
- KV records shadow complete table records. Deleting the last shadow field clears the backing row in
  the same transaction, so it cannot reappear.

### History

- Reads and dotted mutations share the loader for migrated history and totals records.
- Deleting a migrated history job commits its table row and its KV shadow in one transaction.
- History totals and auxiliary fields pass on allocation and store failures. A reset builds the
  response before it changes the persisted or the auxiliary totals.

### Job queue

- A persisted queue that cannot be read fails initialization. phobos does not replace it with a
  partial or empty queue.
- Enqueue allocates every new job before it changes the existing queue.
- Queue snapshots own their filename and id strings. Snapshot and persistence share a save mutex, so
  concurrent changes cannot commit an older snapshot last. Callers release the jobs mutex before
  saving, and backend I/O holds only the save mutex.

### Subscriptions

WebSocket subscriptions allow 1,024 objects per client and 1,024 fields per object, with names up to
256 bytes and the existing transport frame limits. The maps allocate only the requested entries.
Fluidd subscribes to every object, and the Forge-X configuration has 262, which exceeded the previous
cap of 256 objects. Fluidd turns on notifications and loads the console history only after the
subscription succeeds, so rejecting that request also leaves its console empty.

### HTTP

Each request head has its own absolute deadline. The default is 60 seconds, and
`[server] http_header_timeout` accepts 1 to 3600 seconds. A value outside that range fails startup.
The 3600-second idle default of Tornado is the maximum here and not the default, so a client that
sends its head byte by byte (slow loris) cannot hold a connection slot for an hour. Bodies and
upgraded sockets have their own I/O limits.

CORS falls back to trusted IPv4 Origin hosts only when `cors_domains` is not empty.

### Extension agents

- Agents identify over WebSocket and own their registered Klippy methods until they disconnect.
- Agent events are not sent to the connection that caused them.
- Transport code replaces `_connection_id` and adds the actual connection only to `connection.*`
  calls.
- Agent replies are matched on the request and the connection id. Responses are still handled while
  an extension request waits outside Core.
- A request has a total deadline of twenty seconds. There are at most 32 waiters globally and 16
  owned request tasks per WebSocket.
- A disconnect cancels and joins those tasks, wakes external callers, and removes the methods of the
  agent.
- Agent and method names have at most 256 bytes. There are at most 256 agents and 256 dynamic
  methods.
